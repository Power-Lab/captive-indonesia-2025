# Regression tests for the v2.0 corrections (round-1 revision).
#
#   julia --project=. test/runtests.jl
#
# Builds a one-day copy of the 2035 Sulawesi inputs (multi-zone, with a network
# and industrial parks, so every correction is exercised), solves it as an LP
# (unit commitment relaxed) with HiGHS, and checks properties that must hold
# whatever the data: each park draws from exactly one zone, the tariff stays out
# of the system cost, and the scenario costs are ordered as the scenario
# definitions imply. Runs in a few minutes on a laptop.
using Pkg
# CAPTIVE_TEST_PROJECT=<path> runs the tests in another environment (e.g. one
# without Gurobi, whose binaries need a licence server to download)
Pkg.activate(get(ENV, "CAPTIVE_TEST_PROJECT", joinpath(@__DIR__, "..")); io = devnull)
using Test, JuMP, HiGHS, CSV, DataFrames, JSON

const ROOT = joinpath(@__DIR__, "..")
include(joinpath(ROOT, "functions", "function_compiler.jl"))

const HOURS = 24
const TIME_FILES = ("demand.csv", "generators_variability.csv", "ip_demand.csv",
                    "ip_demandheat.csv", "ip_generators_variability.csv")

"Copy an island's inputs, keeping the first `hours` hours as one period weighted to a year."
function small_case(island::AbstractString; hours::Int = HOURS, year = "2035")
    src = joinpath(ROOT, "data_indonesia", year, island)
    dst = mktempdir()
    for f in readdir(src)
        if f in TIME_FILES
            df = DataFrame(CSV.File(joinpath(src, f)))
            df = df[1:hours, :]
            if f in ("demand.csv", "ip_demand.csv")
                df.Rep_Periods = Union{Missing,Int}[i == 1 ? 1 : missing for i in 1:hours]
                df.Timesteps_per_Rep_Period = Union{Missing,Int}[i == 1 ? hours : missing for i in 1:hours]
                df.Sub_Weights = Union{Missing,Int}[i == 1 ? 8760 : missing for i in 1:hours]
            end
            CSV.write(joinpath(dst, f), df)
        else
            cp(joinpath(src, f), joinpath(dst, f))
        end
    end
    return dst
end

const SCEN = Dict(  # (Grid, Captive, NoCoal, gridaccess)
    "base" => (false, false, false, false), "captive" => (false, true, false, false),
    "grid" => (true, false, false, false), "gridcaptive" => (true, true, false, false),
    "gridaccess" => (true, true, false, true))

function run_case(path, scenario; cfg = Dict{String,Any}())
    g, c, nc, ga = SCEN[scenario]
    out = mktempdir()
    s = function_compiler(path, out, 0.0, false, 0.0, false, 0.0, g, c, 59.0, nc, false, 0.0;
                          solver = "highs", relax_uc = true, time_limit = 1800.0,
                          opts = resolve_options(cfg), gridaccess = ga)
    return merge(s, (results_dir = out,))
end

case = small_case("sulawesi")

@testset "inputs" begin
    inp = input_data(case; opts = resolve_options())
    # A1: solar capex annualized at 8% over 25 years
    solar = findfirst(==("solar"), inp.ip_generators.technology)
    @test inp.ip_generators.Inv_Cost_per_MWyr[solar] ≈ 560_000 * crf(0.08, 25)
    @test inp.ip_generators.Inv_Cost_Overnight_per_MW[solar] == 560_000
    inp1 = input_data(case; opts = resolve_options(Dict("model_version" => "v1")))
    @test inp1.ip_generators.Inv_Cost_per_MWyr[solar] == 560_000
    # A3: every park mapped to one grid zone
    @test sort(collect(keys(inp.ip_zone))) == sort(inp.IP)
    @test all(z in inp.Z for z in values(inp.ip_zone))
    # A5: heat cheaper per MWh than electricity at a boiler; identical in v1
    coal = findfirst(==("coal_captive"), inp.ip_generators.technology)
    @test inp.ip_generators.Var_Cost_Heat[coal] < inp.ip_generators.Var_Cost[coal]
    @test inp1.ip_generators.Var_Cost_Heat[coal] ≈ inp1.ip_generators.Var_Cost[coal]
    @test inp.ip_heat_factor[coal] ≈ (3.412 / 0.85) / inp.ip_generators.Heat_Rate_MMBTU_per_MWh[coal]
    # A4: connection cost positive where the park is away from the grid
    @test all(v >= 0 for v in values(inp.ip_conn_cost))
    @test inp.conn_basis.source == "RUPTL 2025-2034 average via citra-site"
end

res = Dict(s => run_case(case, s) for s in ("captive", "gridcaptive", "gridaccess"))

@testset "zone balance (R3.13)" begin
    s = res["gridcaptive"]; m = s.model
    for t in s.inputs.T
        zone_total = sum(value(m[:eZoneImport][t, z]) for z in s.inputs.Z)
        park_total = sum(value(s.IP_IMPORT[t, ip]) for ip in s.inputs.IP)
        @test isapprox(zone_total, park_total; atol = 1e-4, rtol = 1e-7)
    end
end

@testset "tariff outside the system cost (R3.12)" begin
    s = res["gridcaptive"]
    @test s.GridImportInObjective == false
    parts = value(s.model[:eCostObjective])
    @test isapprox(s.cost, parts; rtol = 1e-6)
end

@testset "scenario ordering" begin
    tol = 1e-5
    # S4 can always reproduce S3 (no imports, no connection), so it costs no more
    @test res["gridcaptive"].cost <= res["captive"].cost * (1 + tol)
    # S3b is S4 with the imports fixed to the parks' own schedule
    @test res["gridaccess"].cost >= res["gridcaptive"].cost * (1 - tol)
end

@testset "no energy dumped through storage" begin
    s = res["captive"]; i = s.inputs; m = s.model
    for g in i.IP_STOR
        @test value(s.IP_CAP[g]) <= value(s.IP_E_CAP[g]) + 1e-6
    end
    # park electricity out of storage cannot exceed what went in
    w = i.sample_weight
    dis = sum(w[k] * value(s.IP_GEN[t, g]) for (k, t) in enumerate(i.T), g in i.IP_STOR; init = 0.0)
    chg = sum(w[k] * value(m[:vIP_CHARGE][t, g]) for (k, t) in enumerate(i.T), g in i.IP_STOR; init = 0.0)
    @test dis <= chg + 1e-3
    # captive output no larger than park demand plus storage losses
    gen = sum(w[k] * value(s.IP_GEN[t, g]) for (k, t) in enumerate(i.T), g in i.IP_G)
    dem = sum(w[k] * i.ip_demand[k, j] for k in eachindex(i.T), j in 1:ncol(i.ip_demand))
    @test gen <= dem + chg + 1e-3
    @test chg <= 0.25 * dem
end

@testset "v1 reproduces the published formulation" begin
    s = run_case(case, "gridcaptive"; cfg = Dict{String,Any}("model_version" => "v1"))
    @test s.GridImportInObjective == true
    @test isapprox(s.cost, value(s.model[:eCostObjective]); rtol = 1e-6)
    @test value(s.IPConnCosts) == 0
end

@testset "dispatch year" begin
    W = [2022, 505, 168, 2527, 1516, 842, 337, 843]         # Sub_Weights of every input folder
    cal = year_calendar(W, 168; source_week = [24, 3, 4, 45, 8, 46, 39, 5])
    @test length(cal.row) == 8760
    @test [length(unique(cal.slot[(cal.period .== p) .& (cal.slot .<= 52)])) for p in 1:8] == [12, 3, 1, 15, 9, 5, 2, 5]
    @test all(1 .<= cal.row .<= 1344)
    @test cal.row[1:168] == 169:336                          # starts with the week sampled from week 3
    @test cal.row[8737:8760] == (5 * 168 + 1):(5 * 168 + 24) # day 365
    cyc = year_calendar(W, 168; order = "cycle")
    @test cyc.row[1:1344] == 1:1344 && cyc.row[1345] == 1
    @test cyc.row[8737] == 4 * 168 + 1
end

dispatch_kw(scen) = (g = SCEN[scen]; (Grid = g[1], Captive = g[2], NoCoal = g[3], gridaccess = g[4], ImportPrice = 59.0,
                                      scope = "system", relax_uc = true, mipgap = 0.0, log = false))

@testset "dispatch reproduces the expansion model at its capacities: $(scen)" for scen in ("captive", "gridcaptive")
    # same hours, wrapped as in the expansion model, so the operating cost must be the same
    s = res[scen]; i = s.inputs
    cap = read_capacities(s.results_dir, i)
    r = dispatch_year(i, cap, collect(i.T); dispatch_kw(scen)..., window_h = HOURS, lookahead_h = 0, wrap = true)
    t = dispatch_totals(i, cap, r)
    w = 8760 / HOURS
    operating = value(s.VariableCostsGrid) + value(s.VariableCostsIP) + value(s.StartCostsGrid) + value(s.StartCostsIP) +
                value(s.NSECosts) + value(s.IPNSECosts) + value(s.IPNSEHeatCosts)
    @test isapprox(w * (t.var_ip + t.start_ip + t.nse_cost_ip + t.var_grid + t.start_grid + t.nse_cost_grid), operating; rtol = 1e-4)
    @test isapprox(w * (t.coal_heat_gwh + t.ip_nse_heat_gwh), 8.76 * sum(Matrix(i.ip_demandheat)) / HOURS; rtol = 1e-4)
end

@testset "rolling dispatch, integer commitment" begin
    # ten days in two-day windows, parks only: balances and carry-over between windows
    s = res["captive"]; i = s.inputs; ip = i.ip_generators
    cap = read_capacities(s.results_dir, i)
    rows = repeat(1:HOURS, 10); H = length(rows)
    kw = merge(dispatch_kw("captive"), (scope = "captive", relax_uc = false, mipgap = 0.01))
    R = dispatch_year(i, cap, rows; kw..., window_h = 48, lookahead_h = 24).R
    for (j, p) in enumerate(i.IP)
        here(U) = [u for u in U if ip.Industrial_Park[u] == p]
        el = vec(sum(R.ip_gen[:, here(i.IP_G)]; dims = 2)) .+ R.ip_nse[:, j] .- vec(sum(R.ip_charge[:, here(i.IP_STOR)]; dims = 2))
        ht = vec(sum(R.ip_heat[:, here(i.IP_UC)]; dims = 2)) .+ R.ip_nse_heat[:, j]
        @test isapprox(el, Float64.(i.ip_demand[rows, j]); atol = 1e-2)
        @test isapprox(ht, Float64.(i.ip_demandheat[rows, j]); atol = 1e-2)
    end
    for u in i.IP_UC
        c = cap.IP_CAP[u]; on = R.ip_commit[:, u]; ld = R.ip_load[:, u]
        @test all(x -> x in (0.0, 1.0), on)
        @test all(ld .<= c .* on .+ 1e-2) && all(ld .>= ip.Min_Power_MW[u] * c .* on .- 1e-2)
        # across window edges too: commitment follows starts and stops, ramps hold, minimum up time holds
        @test all(on[h] == on[h-1] + R.ip_start[h, u] - R.ip_shut[h, u] for h in 2:H)
        @test all(abs(ld[h] - ld[h-1]) <= ip.Ramp_Up_Percentage[u] * c + 1e-2 for h in 2:H if on[h] == on[h-1] == 1)
        @test all(all(on[h:min(H, h + ip.Up_Time[u])] .== 1) for h in 1:H if R.ip_start[h, u] == 1)
    end
    for u in i.IP_STOR, h in 2:H
        @test isapprox(R.ip_soc[h, u], R.ip_soc[h-1, u] + ip.Eff_Up[u] * R.ip_charge[h, u] - R.ip_gen[h, u] / ip.Eff_Down[u]; atol = 1e-2)
    end
end

@testset "minimum down time (A8) and start-up CO2 (A9)" begin
    # expansion model: a unit cannot be on within its down time of a stop
    s = res["captive"]; i = s.inputs; m = s.model; ip = i.ip_generators
    for g in i.IP_UC, t in i.T
        stops = sum(value(m[:vIP_SHUT][tt, g]) for tt in intersect(i.T, (t - ip.Down_Time[g]):t))
        @test value(m[:vIP_COMMIT][t, g]) + stops <= value(s.IP_CAP[g]) / ip.Existing_Cap_MW[g] + 1e-5
    end
    g = first(i.IP_UC); t = first(i.T)
    off = Dict{String,Any}("start_co2_per_mw" => false)
    per_mw = i.sample_weight[1] * ip.CO2_Per_Start[g]
    @test per_mw > 0
    @test coefficient(s.CO2EmissionsIP, m[:vIP_START][t, g]) ≈ per_mw * ip.Existing_Cap_MW[g]
    @test start_co2(resolve_options(off), 2.0, 300.0) == 2.0
    v1 = resolve_options(Dict("model_version" => "v1"))
    @test !v1["enforce_min_down_time"] && !v1["start_co2_per_mw"]

    # dispatch: demand of one park vanishes for four hours, so its unit must stop.
    # Without the correction it restarts at once; with it, it stays off, also when
    # the stop and the restart fall in different windows
    c = ip.Existing_Cap_MW[g]; j = findfirst(==(ip.Industrial_Park[g]), i.IP)
    H = 72
    el = DataFrame(zeros(H, length(i.IP)), names(i.ip_demand)); ht = copy(el)
    el[!, j] = [30 < h <= 34 ? 0.0 : 0.3 * c for h in 1:H]
    only_g = (CAP = Dict(x => 0.0 for x in i.G), E_CAP = Dict(x => 0.0 for x in i.STOR), T_CAP = Dict(l => 0.0 for l in i.L),
              IP_CAP = Dict(x => x == g ? c : 0.0 for x in i.IP_G), IP_E_CAP = Dict(x => 0.0 for x in i.IP_STOR), IP_CONN = nothing)
    function hours_off(strict, window)
        o = copy(i.opts); o["enforce_min_down_time"] = strict
        inp = merge(i, (opts = o, ip_demand = el, ip_demandheat = ht, ip_variability = repeat(i.ip_variability, 3),
                         demand = repeat(i.demand, 3), variability = repeat(i.variability, 3)))
        R = dispatch_year(inp, only_g, collect(1:H); dispatch_kw("captive")..., scope = "captive", relax_uc = false,
                          mipgap = 0.001, window_h = window, lookahead_h = window == H ? 0 : 24).R
        stop = findfirst(==(1.0), R.ip_shut[:, g])
        again = findnext(==(1.0), R.ip_start[:, g], stop)
        return again === nothing ? H : again - stop
    end
    @test hours_off(false, H) < ip.Down_Time[g]
    @test hours_off(true, H) >= ip.Down_Time[g]
    @test hours_off(true, 24) >= ip.Down_Time[g]
end

@testset "gridaccess dispatch runs" begin
    s = res["gridaccess"]; i = s.inputs
    cap = read_capacities(s.results_dir, i)
    r = dispatch_year(i, cap, repeat(1:HOURS, 2); dispatch_kw("gridaccess")..., window_h = 24, lookahead_h = 24)
    for (j, p) in enumerate(i.IP)
        @test maximum(r.R.ip_import[:, j]) <= (cap.IP_CONN[p]) + 1e-3
    end
end

println("connection basis: ", res["gridcaptive"].inputs.conn_basis)
for (k, s) in sort(collect(res); by = first)
    println(rpad(k, 12), " cost = ", round(s.cost / 1e6; digits = 2), " MUSD/yr, tariff payments = ",
            round(value(s.GridImportCosts) / 1e6; digits = 2), ", connection = ", round(value(s.IPConnCosts) / 1e6; digits = 2))
end
