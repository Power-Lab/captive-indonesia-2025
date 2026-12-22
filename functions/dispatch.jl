# dispatch.jl
#
# Dispatch-only mode: take the capacities of a finished capacity-expansion run
# and operate them hour by hour through one chronological year (8760 h).
#
# The operating constraints are those of optimizer.jl (balances, unit commitment,
# ramps, up/down times, storage). What differs:
#   * capacity is data, so there are no investment variables and no fixed costs;
#   * the year is a sequence of hours built by copying the representative weeks
#     (year_calendar), each hour weighted 1, instead of 8 weighted weeks;
#   * weeks are linked: unit commitment, output and storage carry over from one
#     week to the next instead of wrapping within each representative week;
#   * the year is solved as a rolling horizon (default: 24 h kept, 24 h of
#     look-ahead), and parks that do not trade with the grid are solved one by one.
# Annual limits (CO2 caps, renewable share) cannot be imposed on a rolling
# horizon; they are evaluated afterwards and a breach raises a warning.

const YEAR_HOURS = 8760
const CAP_TOL = 1e-3          # MW or MWh; smaller capacities are treated as not built
const STATE_TOL = 1e-3        # MW; slack on ramps from the previous window (solver tolerance)

const DISPATCH_DEFAULTS = Dict{String,Any}(
    # "weights": each representative week is copied as often as its Sub_Weights
    #            says (12, 3, 1, 15, 9, 5, 2, 5 = 52), so annual totals are
    #            comparable with the expansion run
    # "cycle":   weeks 1-8 repeated in file order until the year is full
    "dispatch_year"        => "weights",
    # "captive": industrial parks only; "system": parks and grid;
    # "auto":    system when parks can import from the grid (or there are none)
    "dispatch_scope"       => "auto",
    # hours kept from each solve, and further hours it sees and then discards. With
    # HiGHS, 24 + 24 reaches a 1 % gap in seconds for a park of 14 coal units; 168 + 48
    # does not in a minute. Longer windows are for Gurobi (8760 = one solve for the year)
    "dispatch_window_h"    => 24,
    "dispatch_lookahead_h" => 24,
    "dispatch_window_time_limit" => 600.0,   # seconds per solve (and never above time_limit)
)

function resolve_dispatch_options(cfg::AbstractDict)
    o = copy(DISPATCH_DEFAULTS)
    for k in keys(o)
        haskey(cfg, k) && (o[k] = cfg[k])
    end
    o["dispatch_year"] in ("weights", "cycle") || error("dispatch_year must be \"weights\" or \"cycle\", got $(o["dispatch_year"])")
    o["dispatch_scope"] in ("auto", "captive", "system") || error("dispatch_scope must be \"auto\", \"captive\" or \"system\", got $(o["dispatch_scope"])")
    o["dispatch_window_h"] >= 1 || error("dispatch_window_h must be >= 1")
    o["dispatch_lookahead_h"] >= 0 || error("dispatch_lookahead_h must be >= 0")
    return o
end

# --- the year --------------------------------------------------------------

"""
    year_calendar(W, hours_per_period; order, source_week, hours)

Sequence of representative periods that fills `hours` hours. Returns one row per
hour: `slot` (week of the year), `period` (representative week) and `row`
(position in the input time series). With order "weights" the copies of a week
are consecutive and weeks are placed in the calendar order of the week they were
sampled from (`corresponding_week`). Hours beyond the last full week (day 365)
repeat the start of the week that comes next in the pattern.
"""
function year_calendar(W, hpp::Integer; order::AbstractString = "weights",
                       source_week = nothing, hours::Integer = YEAR_HOURS)
    nP = length(W)
    slots = hours ÷ hpp
    if order == "weights"
        # largest remainder: copies proportional to the weights, summing to `slots`
        quota = W ./ sum(W) .* slots
        copies = floor.(Int, quota)
        for p in sortperm(quota .- copies; rev = true)[1:(slots - sum(copies))]
            copies[p] += 1
        end
        first_to_last = source_week === nothing ? collect(1:nP) : sortperm(source_week)
        seq = vcat([fill(p, copies[p]) for p in first_to_last]...)
        hours > slots * hpp && push!(seq, seq[end])
    else
        seq = [mod1(s, nP) for s in 1:cld(hours, hpp)]
    end
    slot = [(h - 1) ÷ hpp + 1 for h in 1:hours]
    return (slot = slot, period = seq[slot],
            row = [(seq[slot[h]] - 1) * hpp + mod1(h, hpp) for h in 1:hours])
end

# --- capacities from an expansion run --------------------------------------

"Column `col` of a result table as ID => value, checked against the inputs it is used with."
function _capacity_column(dir, file, col, ids, resources)
    isempty(ids) && return Dict{Int,Float64}()
    path = joinpath(dir, file)
    isfile(path) || error("dispatch_from: $(path) not found; it must be the results folder of a finished run")
    t = DataFrame(CSV.File(path))
    col in names(t) || error("dispatch_from: no column $(col) in $(path)")
    out = Dict(Int(r.ID) => Float64(r[col]) for r in eachrow(t))
    Set(keys(out)) == Set(ids) ||
        error("dispatch_from: the IDs in $(path) are not those of the input data; were the inputs changed since that run?")
    if resources !== nothing && "Resource" in names(t)
        for r in eachrow(t)
            isequal(string(r.Resource), string(resources[r.ID])) ||
                error("dispatch_from: ID $(r.ID) is $(r.Resource) in $(path) but $(resources[r.ID]) in the inputs")
        end
    end
    return out
end

"""
    read_capacities(dir, inputs)

Capacities (MW, MWh) from the result CSVs in `dir`. The capacity of a unit under
unit commitment is at most its `Existing_Cap_MW`, the unit size that limits its
output in the expansion model. A partly retired unit becomes one smaller unit.
"""
function read_capacities(dir::AbstractString, inputs)
    g, ipg = inputs.generators, inputs.ip_generators
    clean!(d) = (for (k, v) in d; d[k] = v < CAP_TOL ? 0.0 : v; end; d)
    cap   = clean!(_capacity_column(dir, "generator_results.csv", "Total_MW", inputs.G, g.Resource))
    ecap  = clean!(_capacity_column(dir, "storage_results.csv", "Total_Storage_MWh", inputs.STOR, g.Resource))
    tcap  = clean!(_capacity_column(dir, "transmission_results.csv", "Total_Transfer_Capacity", inputs.L, nothing))
    ipcap  = clean!(_capacity_column(dir, "ip_generator_results.csv", "Total_MW", inputs.IP_G, ipg.Resource))
    ipecap = clean!(_capacity_column(dir, "ip_storage_results.csv", "Total_Storage_MWh", inputs.IP_STOR, ipg.Resource))
    partial = 0
    for (d, uc, size) in ((cap, inputs.UC, g.Existing_Cap_MW), (ipcap, inputs.IP_UC, ipg.Existing_Cap_MW))
        for u in uc
            s = Float64(size[u])
            if d[u] >= s * (1 - 1e-5)      # solver tolerance on "kept in full"
                d[u] = s
            elseif d[u] > 0
                partial += 1
            end
        end
    end
    partial > 0 && @info "dispatch: $(partial) unit(s) were partly retired or partly built in the source run; each is dispatched as one unit of the remaining size"
    # connection capacity: absent in v1 results, where imports were not limited by it
    conn = nothing
    f = joinpath(dir, "ip_import_results.csv")
    if inputs.opts["connection_cost"] && !isempty(inputs.IP) && isfile(f) &&
       "Connection_MW" in names(DataFrame(CSV.File(f; limit = 1)))
        conn = clean!(_capacity_column(dir, "ip_import_results.csv", "Connection_MW", inputs.IP, nothing))
    end
    return (CAP = cap, E_CAP = ecap, T_CAP = tcap, IP_CAP = ipcap, IP_E_CAP = ipecap, IP_CONN = conn)
end

# --- one window ------------------------------------------------------------

# Hourly results, one column per ID (or zone, line, park, by position)
function _result_arrays(inputs, hours)
    a(n) = zeros(Float64, hours, n)
    nG, nI = nrow(inputs.generators), nrow(inputs.ip_generators)
    return (gen = a(nG), commit = a(nG), start = a(nG), shut = a(nG), charge = a(nG), soc = a(nG),
            flow = a(isempty(inputs.L) ? 0 : maximum(inputs.L)), nse = a(maximum(inputs.Z)), nse_cost = a(maximum(inputs.Z)),
            ip_gen = a(nI), ip_heat = a(nI), ip_load = a(nI), ip_commit = a(nI), ip_start = a(nI), ip_shut = a(nI),
            ip_charge = a(nI), ip_soc = a(nI), ip_import = a(length(inputs.IP)),
            ip_nse = a(length(inputs.IP)), ip_nse_heat = a(length(inputs.IP)), ip_nse_cost = a(length(inputs.IP)))
end

# first and last hours: `wrap` ties hour 1 to the last hour of the window (as in
# the expansion model, used by the tests); otherwise hour 1 follows hour h0-1 of
# the results so far, or nothing at the start of the year.
_prev(k, nK, wrap) = k > 1 ? k - 1 : (wrap ? nK : 0)

"Unit commitment constraints of optimizer.jl for the units `U` of table `tab`; `load[k, u]` is what the unit's limits apply to."
function _add_unit_commitment!(m, nK, U, load, tab, cap, h0, wrap, past, strict_down)
    commit = @variable(m, [1:nK, U], Bin)
    start  = @variable(m, [1:nK, U], Bin)
    shut   = @variable(m, [1:nK, U], Bin)
    for u in U
        c = cap[u]
        pmin, ru, rd = tab.Min_Power_MW[u] * c, tab.Ramp_Up_Percentage[u] * c, tab.Ramp_Dn_Percentage[u] * c
        for k in 1:nK
            @constraint(m, load[k, u] <= c * commit[k, u])
            @constraint(m, load[k, u] >= pmin * commit[k, u])
            p = _prev(k, nK, wrap)
            if p > 0 || h0 > 1
                before, on, slack = p > 0 ? (load[p, u], commit[p, u], 0.0) :
                                            (past.load[h0-1, u], past.commit[h0-1, u], STATE_TOL)
                @constraint(m, load[k, u] - before <= ru * (commit[k, u] - start[k, u]) + max(pmin, ru) * start[k, u] - pmin * shut[k, u] + slack)
                @constraint(m, before - load[k, u] <= rd * (commit[k, u] - start[k, u]) + max(pmin, rd) * shut[k, u] - pmin * start[k, u] + slack)
                @constraint(m, commit[k, u] == on + start[k, u] - shut[k, u])
            else
                fix(start[k, u], 0.0; force = true)     # first hour of the year: state is free
                fix(shut[k, u], 0.0; force = true)
            end
            # up and down times, as in optimizer.jl (a fractional time gives no hours there either)
            for (lag, x, xpast, rhs) in ((tab.Up_Time[u], start, past.start, commit[k, u]), (tab.Down_Time[u], shut, past.shut, strict_down ? 1 - commit[k, u] : 1.0))
                isinteger(lag) || continue
                lo = k - Int(lag)
                inside = sum(x[kk, u] for kk in max(1, lo):k)
                earlier = sum((xpast[h0-1+kk, u] for kk in lo:0 if h0 - 1 + kk >= 1); init = 0.0)
                @constraint(m, inside + earlier <= rhs)
            end
        end
    end
    return commit, start, shut
end

"Storage constraints for `S`; discharge is `gen`. Storage starts the year half full."
function _add_storage!(m, nK, S, gen, tab, cap, ecap, h0, wrap, soc_past, no_dump)
    charge = @variable(m, [1:nK, S], lower_bound = 0)
    soc    = @variable(m, [1:nK, S], lower_bound = 0)
    for s in S, k in 1:nK
        set_upper_bound(charge[k, s], cap[s])
        set_upper_bound(soc[k, s], ecap[s])
        no_dump && @constraint(m, charge[k, s] + gen[k, s] <= cap[s])
        p = _prev(k, nK, wrap)
        before = p > 0 ? soc[p, s] : h0 > 1 ? soc_past[h0-1, s] : 0.5 * ecap[s]
        @constraint(m, soc[k, s] == before + tab.Eff_Up[s] * charge[k, s] - gen[k, s] / tab.Eff_Down[s])
    end
    return charge, soc
end

"Availability and ramp limits of units without commitment (renewables, hydro)."
function _add_economic!(m, nK, E, gen, tab, cap, avail, h0, wrap, gen_past)
    for e in E, k in 1:nK
        set_upper_bound(gen[k, e], max(0.0, avail[k, e] * cap[e]))
        p = _prev(k, nK, wrap)
        (p > 0 || h0 > 1) || continue
        before, slack = p > 0 ? (gen[p, e], 0.0) : (gen_past[h0-1, e], STATE_TOL)
        @constraint(m, gen[k, e] - before <= tab.Ramp_Up_Percentage[e] * cap[e] + slack)
        @constraint(m, before - gen[k, e] <= tab.Ramp_Dn_Percentage[e] * cap[e] + slack)
    end
end

"""
    solve_window!(m, D, block, h0, rows, wrap)

Dispatch `block = (parks, grid)` over the hours whose input rows are `rows`,
starting at hour `h0` of the year. `m` is an empty model that is reused between
windows so that a Gurobi run keeps one environment (one licence token).
"""
function solve_window!(m, D, block, h0, rows, wrap)
    inputs, cap, R = D.inputs, D.cap, D.R
    set_string_names_on_creation(m, false)
    nK = length(rows)
    ip, g = inputs.ip_generators, inputs.generators
    parks = block.parks
    pos = Dict(p => j for (j, p) in enumerate(inputs.IP))
    built(x) = cap.IP_CAP[x] > 0
    in_block(x) = !ismissing(ip.Industrial_Park[x]) && ip.Industrial_Park[x] in parks
    strict_down = inputs.opts["enforce_min_down_time"]
    no_dump = Float64(inputs.opts["storage_min_duration_h"]) > 0

    # --- parks (which units may serve electricity follows the scenario, as in optimizer.jl)
    pUC = [x for x in inputs.IP_UC if in_block(x) && built(x)]
    re_allowed = D.Captive || D.NoCoal
    pED = re_allowed ? [x for x in inputs.IP_ED if in_block(x) && built(x)] : Int[]
    pST = re_allowed ? [x for x in inputs.IP_STOR if in_block(x) && built(x) && cap.IP_E_CAP[x] > 0] : Int[]
    pG  = vcat(pUC, pED, pST)
    @variable(m, pgen[1:nK, pG] >= 0)
    @variable(m, pheat[1:nK, pUC] >= 0)
    @expression(m, pload[k in 1:nK, u in pUC], pgen[k, u] + inputs.ip_heat_factor[u] * pheat[k, u])
    pcommit, pstart, pshut = _add_unit_commitment!(m, nK, pUC, pload, ip, cap.IP_CAP, h0, wrap,
        (load = R.ip_load, commit = R.ip_commit, start = R.ip_start, shut = R.ip_shut), strict_down)
    _add_economic!(m, nK, pED, pgen, ip, cap.IP_CAP, view(inputs.ip_variability, rows, :), h0, wrap, R.ip_gen)
    pcharge, psoc = _add_storage!(m, nK, pST, pgen, ip, cap.IP_CAP, cap.IP_E_CAP, h0, wrap, R.ip_soc, no_dump)
    @variable(m, pimport[1:nK, parks] >= 0)
    @variable(m, pnse[1:nK, inputs.IP_S, parks] >= 0)
    @variable(m, pnse_heat[1:nK, inputs.IP_S, parks] >= 0)
    for p in parks
        j = pos[p]
        mine(U) = [u for u in U if ip.Industrial_Park[u] == p]
        serve, uc, st = mine(D.NoCoal ? vcat(pED, pST) : pG), mine(pUC), mine(pST)
        for k in 1:nK
            el, ht = Float64(inputs.ip_demand[rows[k], j]), Float64(inputs.ip_demandheat[rows[k], j])
            for s in inputs.IP_S
                set_upper_bound(pnse[k, s, p], inputs.ip_nse.NSE_Max[s] * el)
                set_upper_bound(pnse_heat[k, s, p], inputs.ip_nse.NSE_Max[s] * ht)
            end
            if !D.Grid
                fix(pimport[k, p], 0.0; force = true)
            elseif cap.IP_CONN !== nothing
                set_upper_bound(pimport[k, p], cap.IP_CONN[p])
            end
            @constraint(m, sum(pgen[k, u] for u in serve; init = AffExpr(0.0)) + pimport[k, p] +
                           sum(pnse[k, s, p] for s in inputs.IP_S) - sum(pcharge[k, u] for u in st; init = AffExpr(0.0)) == el)
            @constraint(m, sum(pheat[k, u] for u in uc; init = AffExpr(0.0)) + sum(pnse_heat[k, s, p] for s in inputs.IP_S) == ht)
        end
    end
    @expression(m, park_cost,
        sum(ip.Var_Cost[u] * pgen[k, u] for k in 1:nK, u in vcat(pUC, pED)) +
        sum(ip.Var_Cost_Heat[u] * pheat[k, u] for k in 1:nK, u in pUC) +
        sum(ip.Start_Cost[u] * cap.IP_CAP[u] * pstart[k, u] for k in 1:nK, u in pUC) +
        sum(inputs.ip_nse.NSE_Cost[s] * (pnse[k, s, p] + pnse_heat[k, s, p]) for k in 1:nK, s in inputs.IP_S, p in parks))
    @expression(m, tariff_cost, sum(D.tariff * pimport[k, p] for k in 1:nK, p in parks))

    # --- grid
    gG = block.grid ? [x for x in inputs.G if cap.CAP[x] > 0 && (!(x in inputs.STOR) || cap.E_CAP[x] > 0)] : Int[]
    gUC, gED, gST = intersect(gG, inputs.UC), intersect(gG, inputs.ED), intersect(gG, inputs.STOR)
    gL, gZ = block.grid ? inputs.L : Int[], block.grid ? inputs.Z : Int[]
    @variable(m, gen[1:nK, gG] >= 0)
    @variable(m, 0 <= flow[k in 1:nK, l in gL] <= cap.T_CAP[l])
    @variable(m, 0 <= nse[k in 1:nK, s in inputs.S, z in gZ] <= inputs.nse.NSE_Max[s] * inputs.demand[rows[k], z])
    commit, start, shut = _add_unit_commitment!(m, nK, gUC, gen, g, cap.CAP, h0, wrap,
        (load = R.gen, commit = R.commit, start = R.start, shut = R.shut), strict_down)
    _add_economic!(m, nK, gED, gen, g, cap.CAP, view(inputs.variability, rows, :), h0, wrap, R.gen)
    charge, soc = _add_storage!(m, nK, gST, gen, g, cap.CAP, cap.E_CAP, h0, wrap, R.soc, no_dump)
    for z in gZ
        here(U) = [u for u in U if isequal(g.Zone[u], z)]
        gz, sz, pz = here(gG), here(gST), intersect(D.zone_parks[z], parks)
        dir = [(l, inputs.lines[l, Symbol("z$(z)")]) for l in gL]
        filter!(x -> x[2] != 0, dir)
        for k in 1:nK
            @constraint(m, sum(gen[k, u] for u in gz; init = AffExpr(0.0)) + sum(nse[k, s, z] for s in inputs.S) -
                sum(charge[k, u] for u in sz; init = AffExpr(0.0)) - sum(a * flow[k, l] for (l, a) in dir; init = AffExpr(0.0)) -
                sum(pimport[k, p] for p in pz; init = AffExpr(0.0)) == inputs.demand[rows[k], z])
        end
    end
    @expression(m, grid_op_cost,
        sum(g.Var_Cost[u] * gen[k, u] for k in 1:nK, u in gG) +
        sum(g.Start_Cost[u] * cap.CAP[u] * start[k, u] for k in 1:nK, u in gUC))
    @expression(m, grid_nse_cost, sum(inputs.nse.NSE_Cost[s] * nse[k, s, z] for k in 1:nK, s in inputs.S, z in gZ))

    # --- objective. Imports are priced at the tariff only when the grid that
    # serves them is not in the model (or in v1); see optimizer.jl.
    D.relax_uc && relax_integrality(m)
    where_ = "$(isempty(parks) ? "grid" : "park(s) $(join(parks, ", "))")$(block.grid && !isempty(parks) ? " and grid" : ""), hours $(h0)-$(h0 + nK - 1)"
    function run!()
        optimize!(m)
        has_values(m) || error("dispatch: no solution for $(where_) (status $(termination_status(m)))")
        return solve_time(m), (try relative_gap(m) catch; NaN end), termination_status(m) == MOI.OPTIMAL
    end
    if D.gridaccess && block.grid && !isempty(parks)
        # S3b: parks choose imports on the tariff, then the grid serves that schedule at least cost
        @objective(m, Min, park_cost + tariff_cost + 1e-3 * grid_op_cost + grid_nse_cost)
        t1, _, ok1 = run!()
        sched = max.(0.0, value.(pimport))
        for k in 1:nK, p in parks
            fix(pimport[k, p], sched[k, p]; force = true)
        end
        @objective(m, Min, park_cost + grid_op_cost + grid_nse_cost)
        t2, gap, ok2 = run!()
        t, ok = t1 + t2, ok1 && ok2
    else
        priced = D.Grid && (!block.grid || inputs.opts["import_price_in_objective"])
        @objective(m, Min, park_cost + grid_op_cost + grid_nse_cost + (priced ? tariff_cost : AffExpr(0.0)))
        t, gap, ok = run!()
    end

    val(x, U) = [value(x[k, u]) for k in 1:nK, u in U]
    pj = [pos[p] for p in parks]
    zsum(f) = [sum(f(s) * value(nse[k, s, z]) for s in inputs.S) for k in 1:nK, z in gZ]
    psum(x, f) = [sum(f(s) * value(x[k, s, p]) for s in inputs.IP_S) for k in 1:nK, p in parks]
    price(s) = inputs.nse.NSE_Cost[s]; pprice(s) = inputs.ip_nse.NSE_Cost[s]
    # field => (columns, values); binaries are rounded, the rest trimmed to 1e-5
    sol = Dict{Symbol,Tuple{Vector{Int},Matrix{Float64}}}(
        :gen => (gG, val(gen, gG)), :commit => (gUC, val(commit, gUC)), :start => (gUC, val(start, gUC)), :shut => (gUC, val(shut, gUC)),
        :charge => (gST, val(charge, gST)), :soc => (gST, val(soc, gST)), :flow => (gL, val(flow, gL)),
        :nse => (gZ, zsum(s -> 1.0)), :nse_cost => (gZ, zsum(price)),
        :ip_gen => (pG, val(pgen, pG)), :ip_heat => (pUC, val(pheat, pUC)), :ip_load => (pUC, val(pload, pUC)),
        :ip_commit => (pUC, val(pcommit, pUC)), :ip_start => (pUC, val(pstart, pUC)), :ip_shut => (pUC, val(pshut, pUC)),
        :ip_charge => (pST, val(pcharge, pST)), :ip_soc => (pST, val(psoc, pST)), :ip_import => (pj, val(pimport, parks)),
        :ip_nse => (pj, psum(pnse, s -> 1.0)), :ip_nse_heat => (pj, psum(pnse_heat, s -> 1.0)),
        :ip_nse_cost => (pj, psum(pnse, pprice) .+ psum(pnse_heat, pprice)))
    for (f, (_, v)) in sol
        whole = !D.relax_uc && f in (:commit, :start, :shut, :ip_commit, :ip_start, :ip_shut)
        v .= max.(0.0, whole ? round.(v) : round.(v; digits = 5))
    end
    return (sol = sol, objective = objective_value(m), solve_time_s = t, gap = gap, optimal = ok)
end

# --- the year --------------------------------------------------------------

"Blocks that can be solved separately: parks with a grid connection go with the grid, every other park is on its own."
function _dispatch_blocks(D, scope)
    alone(p) = !D.Grid || scope == "captive" || (D.cap.IP_CONN !== nothing && D.cap.IP_CONN[p] <= 0)
    blocks = Any[(parks = [p], grid = false) for p in D.inputs.IP if alone(p)]
    scope == "system" && push!(blocks, (parks = [p for p in D.inputs.IP if !alone(p)], grid = true))
    return blocks
end

# Everything a window's solution depends on. The year repeats a few weeks, so
# once a block settles into a steady pattern the same problem recurs and its
# solution is reused.
function _window_key(D, block, h0, rows)
    i, R = D.inputs, D.R
    v = Float64[length(rows)]
    j = [k for (k, p) in enumerate(i.IP) if p in block.parks]
    pg = [x for x in i.IP_G if D.cap.IP_CAP[x] > 0 && !ismissing(i.ip_generators.Industrial_Park[x]) && i.ip_generators.Industrial_Park[x] in block.parks]
    add(x) = append!(v, vec(Float64.(x)))
    isempty(j) || (add(Matrix(i.ip_demand[rows, j])); add(Matrix(i.ip_demandheat[rows, j])))
    pe = intersect(pg, i.IP_ED)
    isempty(pe) || add(Matrix(i.ip_variability[rows, pe]))
    gg = block.grid ? [x for x in i.G if D.cap.CAP[x] > 0] : Int[]
    if block.grid
        add(Matrix(i.demand[rows, :])); add(Matrix(i.variability[rows, gg]))
    end
    if h0 > 1
        lag(tab, U) = isempty(U) ? 0 : ceil(Int, maximum(max(tab.Up_Time[u], tab.Down_Time[u]) for u in U))
        for (tab, U, names) in ((i.ip_generators, pg, (:ip_gen, :ip_load, :ip_commit, :ip_soc)), (i.generators, gg, (:gen, :commit, :soc)))
            for n in names
                add(R[n][h0-1, U])
            end
            back = max(1, h0 - lag(tab, U)):(h0 - 1)
            for n in (tab === i.generators ? (:start, :shut) : (:ip_start, :ip_shut))
                add(R[n][back, U])
            end
            push!(v, length(back))
        end
    else
        push!(v, -1.0)
    end
    return v
end

"""
    dispatch_year(inputs, cap; ...)

Operate the capacities `cap` (see `read_capacities`) over the hours in `rows`.
Returns hourly arrays and solve statistics.
"""
function dispatch_year(inputs, cap, rows::AbstractVector{<:Integer};
                       Grid::Bool, Captive::Bool, NoCoal::Bool, ImportPrice::Real, gridaccess::Bool = false,
                       scope::AbstractString = "auto", window_h::Integer = 24, lookahead_h::Integer = 24,
                       wrap::Bool = false, solver::AbstractString = "highs", mipgap::Real = 0.01,
                       time_limit::Real = 3 * 24 * 60 * 60, relax_uc::Bool = false, log::Bool = true)
    H = length(rows)
    wrap && window_h < H && error("wrap = true needs the whole horizon in one window")
    scope == "auto" && (scope = Grid || isempty(inputs.IP) ? "system" : "captive")
    tariff = something(inputs.opts["tariff_usd_per_mwh"], ImportPrice)
    ipz = inputs.ip_generators
    zone_parks = Dict(z => inputs.opts["park_zone_map"] ? [p for p in inputs.IP if inputs.ip_zone[p] == z] :
                           Int[p for p in intersect(ipz[isequal.(ipz.Zone, z), :R_ID], inputs.IP)] for z in inputs.Z)
    D = (inputs = inputs, cap = cap, R = _result_arrays(inputs, H), Grid = Grid, Captive = Captive, NoCoal = NoCoal,
         tariff = Float64(tariff), gridaccess = gridaccess, relax_uc = relax_uc, zone_parks = zone_parks)
    blocks = _dispatch_blocks(D, scope)
    isempty(blocks) && error("dispatch: nothing to dispatch (no industrial parks in these inputs; use dispatch_scope \"system\")")
    m = make_solver(solver; mipgap = mipgap, time_limit = time_limit, silent = true)
    solves, reused, nopt, tsol, maxgap = 0, 0, 0, 0.0, 0.0
    for (b, block) in enumerate(blocks)
        t0 = time()
        memo = Dict{Vector{Float64},Any}()
        for h0 in 1:window_h:H
            keep = h0:min(h0 + window_h - 1, H)
            seen = h0:min(last(keep) + lookahead_h, H)
            key = _window_key(D, block, h0, rows[seen])
            w = get(memo, key, nothing)
            if w === nothing
                empty!(m)
                w = solve_window!(m, D, block, h0, rows[seen], wrap)
                memo[key] = w
                solves += 1; tsol += w.solve_time_s
                isfinite(w.gap) && (maxgap = max(maxgap, w.gap))
                w.optimal || (nopt += 1)
            else
                reused += 1
            end
            for (f, (cols, v)) in w.sol
                D.R[f][keep, cols] .= v[1:length(keep), :]
            end
        end
        log && println("  block $(b)/$(length(blocks)): $(isempty(block.parks) ? "" : "park(s) $(join(block.parks, ", ")) ")",
                       block.grid ? "grid " : "", "done in $(round(time() - t0; digits = 1)) s")
        log && flush(stdout)
    end
    nopt > 0 && @warn "dispatch: $(nopt) window(s) stopped at time_limit before reaching the MIP gap; their best solution is used"
    return (R = D.R, scope = scope, blocks = blocks, tariff = Float64(tariff), solves = solves, reused = reused, not_optimal = nopt,
            solve_time_s = tsol, max_gap = maxgap, solver_name = solver_name(m),
            solver_version = (try string(MOI.get(backend(m), MOI.SolverVersion())) catch; "unknown" end))
end

# --- totals and result files -----------------------------------------------

function dispatch_totals(inputs, cap, run)
    R, ip, g = run.R, inputs.ip_generators, inputs.generators
    s(a, u) = sum(view(a, :, u); init = 0.0)
    tot(f, U) = sum((f(u) for u in U); init = 0.0)
    coal = [u for u in inputs.IP_UC if coalesce(ip.technology[u], "") == "coal_captive"]
    grid = run.scope == "system"
    ip_start_co2(u) = start_co2(inputs.opts, ip.CO2_Per_Start[u], cap.IP_CAP[u])
    grid_start_co2(u) = start_co2(inputs.opts, g.CO2_Per_Start[u], cap.CAP[u])
    co2_ip   = tot(u -> ip.CO2_Rate[u] * s(R.ip_gen, u) + ip.CO2_Rate_Heat[u] * s(R.ip_heat, u) + ip_start_co2(u) * s(R.ip_start, u), inputs.IP_UC)
    co2_grid = tot(u -> g.CO2_Rate[u] * s(R.gen, u), inputs.G) + tot(u -> grid_start_co2(u) * s(R.start, u), inputs.UC)
    var_ip   = tot(u -> ip.Var_Cost[u] * s(R.ip_gen, u), vcat(inputs.IP_UC, inputs.IP_ED)) + tot(u -> ip.Var_Cost_Heat[u] * s(R.ip_heat, u), inputs.IP_UC)
    start_ip = tot(u -> ip.Start_Cost[u] * cap.IP_CAP[u] * s(R.ip_start, u), inputs.IP_UC)
    var_grid   = tot(u -> g.Var_Cost[u] * s(R.gen, u), inputs.G)
    start_grid = tot(u -> g.Start_Cost[u] * cap.CAP[u] * s(R.start, u), inputs.UC)
    return (coal = coal, grid = grid,
            coal_el_gwh = tot(u -> s(R.ip_gen, u), coal) / 1e3, coal_heat_gwh = tot(u -> s(R.ip_heat, u), coal) / 1e3,
            other_el_gwh = tot(u -> s(R.ip_gen, u), inputs.IP_ED) / 1e3,
            import_gwh = sum(R.ip_import; init = 0.0) / 1e3,
            ip_nse_gwh = sum(R.ip_nse; init = 0.0) / 1e3, ip_nse_heat_gwh = sum(R.ip_nse_heat; init = 0.0) / 1e3,
            grid_nse_gwh = sum(R.nse; init = 0.0) / 1e3,
            co2_ip = co2_ip, co2_grid = co2_grid, var_ip = var_ip, start_ip = start_ip, var_grid = var_grid, start_grid = start_grid,
            nse_cost_ip = sum(R.ip_nse_cost; init = 0.0), nse_cost_grid = sum(R.nse_cost; init = 0.0),
            tariff_payments = run.tariff * sum(R.ip_import; init = 0.0))
end

function write_dispatch_results(dir, source_dir, inputs, cap, cal, run)
    mkpath(dir)
    R, ip, g, T = run.R, inputs.ip_generators, inputs.generators, dispatch_totals(inputs, cap, run)
    H = length(cal.row)
    hour = collect(1:H)
    r3(x) = round.(x; digits = 3)
    out(f, df) = CSV.write(joinpath(dir, f), df)

    # which representative week each week of the year copies
    firsts = [findfirst(==(s), cal.slot) for s in 1:maximum(cal.slot)]
    out("dispatch_calendar.csv", DataFrame(Week = 1:length(firsts), First_Hour = firsts,
        Hours = [count(==(s), cal.slot) for s in 1:length(firsts)], Representative_Week = cal.period[firsts]))

    # captive coal: hourly by unit, then annual by unit
    kept = [u for u in T.coal if cap.IP_CAP[u] > 0]
    out("captive_coal_hourly.csv", isempty(kept) ? DataFrame(Hour = Int[], Industrial_Park = Int[], ID = Int[]) :
        vcat([DataFrame(Hour = hour, Week = cal.slot, Representative_Week = cal.period,
            Industrial_Park = ip.Industrial_Park[u], ID = u, Resource = ip.Resource[u], Capacity_MW = r3(cap.IP_CAP[u]),
            Electricity_MW = r3(R.ip_gen[:, u]), Heat_MWth = r3(R.ip_heat[:, u]),
            Load_MW = r3(R.ip_load[:, u]),                 # electricity + heat in capacity terms; what the unit's limits apply to
            Online = r3(R.ip_commit[:, u]), Start = r3(R.ip_start[:, u]), Shut = r3(R.ip_shut[:, u])) for u in kept]...))
    unit = DataFrame(Industrial_Park = Int[], ID = Int[], Resource = String[], Capacity_MW = Float64[], Electricity_GWh = Float64[],
        Heat_GWh = Float64[], Electric_Capacity_Factor = Float64[], Load_Factor = Float64[], Hours_Online = Float64[],
        Load_When_Online = Union{Missing,Float64}[], Hours_At_Minimum = Int[], Starts = Float64[], CO2_t = Float64[],
        Fuel_MMBtu = Float64[], Variable_Cost_MUSD = Float64[], Start_Cost_MUSD = Float64[])
    for u in kept
        el, ht, ld, on, st = (sum(R[f][:, u]) for f in (:ip_gen, :ip_heat, :ip_load, :ip_commit, :ip_start))
        c = cap.IP_CAP[u]; pmin = ip.Min_Power_MW[u] * c
        push!(unit, (ip.Industrial_Park[u], u, String(ip.Resource[u]), c, el / 1e3, ht / 1e3, el / (c * H), ld / (c * H), on,
            on > 0 ? ld / (c * on) : missing, count(h -> R.ip_commit[h, u] > 0.5 && R.ip_load[h, u] <= pmin + 1e-2, 1:H), st,
            ip.CO2_Rate[u] * el + ip.CO2_Rate_Heat[u] * ht + start_co2(inputs.opts, ip.CO2_Per_Start[u], c) * st,
            ip.Heat_Rate_MMBTU_per_MWh[u] * el + ip.Heat_Rate_Heat[u] * ht,          # excludes start-up fuel
            (ip.Var_Cost[u] * el + ip.Var_Cost_Heat[u] * ht) / 1e6, ip.Start_Cost[u] * c * st / 1e6))
    end
    out("captive_coal_annual.csv", unit)

    # parks: hourly balance
    if !isempty(inputs.IP)
        col(a, U) = isempty(U) ? zeros(H) : vec(sum(a[:, U]; dims = 2))
        out("park_dispatch_hourly.csv", vcat([begin
            mine(U) = [u for u in U if isequal(ip.Industrial_Park[u], p)]
            tech(t) = [u for u in mine(inputs.IP_ED) if coalesce(ip.technology[u], "") == t]
            others = setdiff(mine(inputs.IP_ED), tech("solar"), tech("wind"), tech("geothermal"))
            DataFrame(Hour = hour, Week = cal.slot, Representative_Week = cal.period, Industrial_Park = p,
                Electricity_Demand_MW = r3(Float64.(inputs.ip_demand[cal.row, j])), Heat_Demand_MWth = r3(Float64.(inputs.ip_demandheat[cal.row, j])),
                Coal_Electricity_MW = r3(col(R.ip_gen, mine(inputs.IP_UC))), Coal_Heat_MWth = r3(col(R.ip_heat, mine(inputs.IP_UC))),
                Solar_MW = r3(col(R.ip_gen, tech("solar"))), Wind_MW = r3(col(R.ip_gen, tech("wind"))),
                Geothermal_MW = r3(col(R.ip_gen, tech("geothermal"))), Other_MW = r3(col(R.ip_gen, others)),
                Battery_Discharge_MW = r3(col(R.ip_gen, mine(inputs.IP_STOR))), Battery_Charge_MW = r3(col(R.ip_charge, mine(inputs.IP_STOR))),
                Battery_SOC_MWh = r3(col(R.ip_soc, mine(inputs.IP_STOR))), Grid_Import_MW = r3(R.ip_import[:, j]),
                Unserved_Electricity_MW = r3(R.ip_nse[:, j]), Unserved_Heat_MWth = r3(R.ip_nse_heat[:, j]))
        end for (j, p) in enumerate(inputs.IP)]...))
    end

    # grid: hourly generation by zone and technology
    if T.grid
        rows = DataFrame[]
        for z in inputs.Z
            here = [u for u in inputs.G if isequal(g.Zone[u], z)]
            base = DataFrame(Hour = hour, Week = cal.slot, Representative_Week = cal.period, Zone = z,
                Demand_MW = r3(Float64.(inputs.demand[cal.row, z])),
                Park_Imports_MW = r3(vec(sum(R.ip_import[:, [j for (j, p) in enumerate(inputs.IP) if get(inputs.ip_zone, p, 0) == z]]; dims = 2))),
                Storage_Charge_MW = r3(vec(sum(R.charge[:, here]; dims = 2))), Unserved_MW = r3(R.nse[:, z]))
            for t in sort(unique(String.(coalesce.(g.technology[inputs.G], "other"))))
                base[!, "$(isempty(t) ? "other" : t)_MW"] = r3(vec(sum(R.gen[:, [u for u in here if coalesce(g.technology[u], "other") == t]]; dims = 2)))
            end
            push!(rows, base)
        end
        out("grid_dispatch_hourly.csv", vcat(rows...))
        out("grid_generator_annual.csv", DataFrame(ID = inputs.G, Resource = g.Resource[inputs.G], Zone = g.Zone[inputs.G],
            technology = g.technology[inputs.G], Capacity_MW = [cap.CAP[u] for u in inputs.G],
            Annual_GWh = [sum(R.gen[:, u]) / 1e3 for u in inputs.G], Hours_Online = [sum(R.commit[:, u]) for u in inputs.G],
            Starts = [sum(R.start[:, u]) for u in inputs.G]))
    end

    # annual totals next to the source run's own (8 weighted weeks)
    src(f) = isfile(joinpath(source_dir, f)) ? DataFrame(CSV.File(joinpath(source_dir, f))) : DataFrame()
    cost, co2, ipr, iph, imp = src.(("cost_results.csv", "clean_energy_results.csv", "ip_generator_results.csv", "ip_heat_generator_results.csv", "ip_import_results.csv"))
    one(d, c) = c in names(d) && nrow(d) > 0 ? Float64(d[1, c]) : missing
    techsum(d, c, f) = c in names(d) ? sum(Float64[x for (x, t) in zip(d[!, c], d.technology) if f(coalesce(t, ""))]; init = 0.0) : missing
    iscoal(t) = t == "coal_captive"
    summary = DataFrame(Metric = String[], Unit = String[], Dispatch_8760h = Float64[], Expansion_Run = Union{Missing,Float64}[])
    add(m, u, a, b) = push!(summary, (m, u, a, b))
    add("Captive coal capacity", "MW", sum((cap.IP_CAP[u] for u in T.coal); init = 0.0), techsum(ipr, "Total_MW", iscoal))
    add("Captive coal electricity", "GWh/yr", T.coal_el_gwh, techsum(ipr, "Annual_Electricity_GWh", iscoal))
    add("Captive coal heat", "GWh-th/yr", T.coal_heat_gwh, techsum(iph, "Annual_GWh", iscoal))
    add("Captive renewable electricity", "GWh/yr", T.other_el_gwh, techsum(ipr, "Annual_Electricity_GWh", t -> t in ("solar", "wind", "geothermal")))
    add("Park imports from the grid", "GWh/yr", T.import_gwh, "Annual_Import_MWh" in names(imp) ? sum(imp.Annual_Import_MWh; init = 0.0) / 1e3 : missing)
    add("Captive coal starts", "unit starts/yr", sum((sum(R.ip_start[:, u]) for u in T.coal); init = 0.0), missing)
    add("Unserved park electricity", "GWh/yr", T.ip_nse_gwh, missing)
    add("Unserved park heat", "GWh-th/yr", T.ip_nse_heat_gwh, missing)
    add("CO2, industrial parks", "tCO2/yr", T.co2_ip, one(co2, "CO2_Emissions_IP"))
    add("Variable cost, industrial parks", "MUSD/yr", T.var_ip / 1e6, one(cost, "Variable_Costs_IP"))
    add("Start-up cost, industrial parks", "MUSD/yr", T.start_ip / 1e6, one(cost, "StartCostsIP"))
    add("Unserved-energy cost, industrial parks", "MUSD/yr", T.nse_cost_ip / 1e6, one(cost, "IPNSECosts") + one(cost, "IPNSEHeatCosts"))
    add("Tariff payments by parks (a transfer)", "MUSD/yr", T.tariff_payments / 1e6, one(cost, "Grid_Import_Costs"))
    if T.grid
        add("CO2, grid", "tCO2/yr", T.co2_grid, one(co2, "CO2_Emissions_Grid"))
        re = sum(Float64(g.RE[u]) * sum(R.gen[:, u]) for u in inputs.G) / sum(Float64(inputs.demand[r, z]) for r in cal.row, z in inputs.Z)
        add("Grid renewable share", "fraction", re, one(co2, "Grid_REShare"))
        add("Unserved grid electricity", "GWh/yr", T.grid_nse_gwh, missing)
        add("Variable cost, grid", "MUSD/yr", T.var_grid / 1e6, one(cost, "Variable_Costs_Grid"))
        add("Start-up cost, grid", "MUSD/yr", T.start_grid / 1e6, one(cost, "StartCostsGrid"))
        add("Unserved-energy cost, grid", "MUSD/yr", T.nse_cost_grid / 1e6, one(cost, "NSE_Costs"))
    end
    out("dispatch_summary.csv", summary)
    return summary, T
end

"Load the source run's capacities, dispatch the year and write the results. Called by run_model.jl."
function run_dispatch(input_path, source_dir, results_dir; opts, dopts, flags, clean_flags, solver, mipgap, time_limit, relax_uc,
                      CO2_limit, RE_limit, CO235reduction, BAUCO2emissions)
    inputs = input_data(input_path; opts = opts)
    cap = read_capacities(source_dir, inputs)
    d = DataFrame(CSV.File(joinpath(input_path, "demand.csv")))
    sw = "corresponding_week" in names(d) ? collect(skipmissing(d.corresponding_week)) : nothing
    sw !== nothing && length(sw) != length(inputs.W) && (sw = nothing)
    cal = year_calendar(inputs.W, inputs.hours_per_period; order = dopts["dispatch_year"], source_week = sw)
    run = dispatch_year(inputs, cap, cal.row; Grid = flags.Grid, Captive = flags.Captive, NoCoal = flags.NoCoal,
        ImportPrice = flags.ImportPrice, gridaccess = flags.GridAccess, scope = dopts["dispatch_scope"],
        window_h = Int(dopts["dispatch_window_h"]), lookahead_h = Int(dopts["dispatch_lookahead_h"]),
        solver = solver, mipgap = mipgap, relax_uc = relax_uc,
        time_limit = min(time_limit, Float64(dopts["dispatch_window_time_limit"])))
    summary, T = write_dispatch_results(results_dir, source_dir, inputs, cap, cal, run)

    # annual limits of the source run, checked rather than imposed
    breach(name, got, limit, ok) = ok || @warn "dispatch: $(name) is $(round(got; sigdigits = 5)) against a limit of $(round(limit; sigdigits = 5)). Annual limits are not imposed in dispatch mode"
    CO235reduction && breach("industrial-park CO2 (t)", T.co2_ip, 0.65 * BAUCO2emissions, T.co2_ip <= 0.65 * BAUCO2emissions)
    if T.grid
        clean_flags.CO2_constraint && breach("grid CO2 (t)", T.co2_grid, CO2_limit, T.co2_grid <= CO2_limit)
        re = summary.Dispatch_8760h[findfirst(==("Grid renewable share"), summary.Metric)]
        clean_flags.RE_constraint && breach("the grid renewable share", re, RE_limit, re >= RE_limit)
    end
    operating = T.var_ip + T.start_ip + T.nse_cost_ip + T.var_grid + T.start_grid + T.nse_cost_grid
    return (inputs = inputs, cost = operating, solver_name = run.solver_name, solver_version = run.solver_version,
            termination_status = run.not_optimal == 0 ? "OPTIMAL" : "TIME_LIMIT", relative_gap = run.max_gap,
            solve_time_s = run.solve_time_s, summary = summary,
            dispatch = Dict("scope" => run.scope, "blocks" => length(run.blocks), "windows_solved" => run.solves,
                            "windows_reused" => run.reused, "options" => dopts, "hours" => length(cal.row)))
end
