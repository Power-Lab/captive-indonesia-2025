# Smoke-scale runs of the production set and the reviewer sensitivities.
#
#   julia --project=. scripts/smoke_suite.jl <runs.csv> <out.csv> <worker> <n_workers>
#
# runs.csv columns: run_id, group, island, tier_gw, days, scenario, options
#   days     weeks to take one 24-hour day from, e.g. "1" or "1;4;5;8"
#   tier_gw  captive fleet size: park demand and existing captive capacity are
#            scaled by tier_gw / (captive coal in the 2035 inputs); "" = as is
#   options  JSON object of model options (functions/model_options.jl)
# Each worker takes every n-th run and appends one row per run to
# <out>.<worker>.jsonl, skipping run_ids already there, so a stopped run resumes.
# Solved as LPs (unit commitment relaxed) with HiGHS: a check of direction and
# rough size, not results for the paper.
using Pkg
Pkg.activate(get(ENV, "CAPTIVE_TEST_PROJECT", joinpath(@__DIR__, "..")); io = devnull)
using JuMP, HiGHS, CSV, DataFrames, JSON

const ROOT = joinpath(@__DIR__, "..")
include(joinpath(ROOT, "functions", "function_compiler.jl"))

const TIME_FILES = ("demand.csv", "generators_variability.csv", "ip_demand.csv",
                    "ip_demandheat.csv", "ip_generators_variability.csv")
const CASE_DIR = get(ENV, "SMOKE_CASE_DIR", joinpath(tempdir(), "smoke_cases"))

captive_coal_mw(src) = isfile(joinpath(src, "ip_generators.csv")) ?
    sum(Float64(coalesce(r.Existing_Cap_MW, 0.0)) for r in CSV.File(joinpath(src, "ip_generators.csv"))
        if coalesce(r.technology, "") == "coal_captive"; init = 0.0) : 0.0

"Build (once) a case of one day from each listed week, with the fleet scaled to tier_gw."
function build_case(island, weeks::Vector{Int}, tier_gw::Union{Nothing,Float64}; year = "2035")
    src = joinpath(ROOT, "data_indonesia", year, island)
    name = "$(island)_d$(join(weeks, "-"))_t$(tier_gw === nothing ? "asis" : string(tier_gw))"
    dst = joinpath(CASE_DIR, name)
    isfile(joinpath(dst, "ok")) && return dst
    # build in a private folder, then rename, so parallel workers never read a half-built case
    final = dst
    dst = mktempdir(CASE_DIR; prefix = name * "_tmp", cleanup = false)
    ref = DataFrame(CSV.File(joinpath(src, "demand.csv")))
    W = collect(skipmissing(ref.Sub_Weights)); hp = Int(ref.Timesteps_per_Rep_Period[1])
    rows = vcat([((w - 1) * hp + 1):((w - 1) * hp + 24) for w in weeks]...)
    raw = [W[w] for w in weeks]
    wts = round.(Int, raw ./ sum(raw) .* 8760); wts[argmax(wts)] += 8760 - sum(wts)
    # scale factor for the captive fleet: all islands' 2035 captive coal -> tier
    scale = 1.0
    if tier_gw !== nothing
        total = sum(captive_coal_mw(joinpath(ROOT, "data_indonesia", year, i))
                    for i in readdir(joinpath(ROOT, "data_indonesia", year)) if isdir(joinpath(ROOT, "data_indonesia", year, i)))
        scale = tier_gw * 1000 / total
    end
    for f in readdir(src)
        if f in TIME_FILES
            df = DataFrame(CSV.File(joinpath(src, f)))[rows, :]
            "r_id" in names(df) && (df.r_id = collect(1:nrow(df)))   # the model indexes time by r_id
            if f in ("demand.csv", "ip_demand.csv")
                k = length(weeks); n = length(rows)
                df.Rep_Periods = Union{Missing,Int}[i == 1 ? k : missing for i in 1:n]
                df.Timesteps_per_Rep_Period = Union{Missing,Int}[i == 1 ? 24 : missing for i in 1:n]
                df.Sub_Weights = Union{Missing,Int}[i <= k ? wts[i] : missing for i in 1:n]
            end
            if f in ("ip_demand.csv", "ip_demandheat.csv") && scale != 1.0
                for c in names(df)
                    startswith(c, "demand_ip") && (df[!, c] = Float64.(df[!, c]) .* scale)
                end
            end
            CSV.write(joinpath(dst, f), df)
        elseif f == "ip_generators.csv" && scale != 1.0
            df = DataFrame(CSV.File(joinpath(src, f)))
            for c in ("Existing_Cap_MW", "Existing_Cap_MWh")
                c in names(df) && (df[!, c] = Float64.(coalesce.(df[!, c], 0.0)) .* scale)
            end
            CSV.write(joinpath(dst, f), df)
        else
            cp(joinpath(src, f), joinpath(dst, f); force = true)
        end
    end
    touch(joinpath(dst, "ok"))
    try
        mv(dst, final)          # fails if another worker got there first
    catch
        rm(dst; recursive = true, force = true)
    end
    return final
end

const SCEN = Dict(  # Grid, Captive, gridaccess
    "base" => (false, false, false), "grid" => (true, false, false), "captive" => (false, true, false),
    "gridcaptive" => (true, true, false), "gridaccess" => (true, true, true))

function metrics(s)
    inp = s.inputs; w = inp.sample_weight
    wsum(x, i) = sum(w[k] * value(x[t, i]) for (k, t) in enumerate(inp.T); init = 0.0)
    gt = String.(coalesce.(inp.generators.technology, "")); it = String.(coalesce.(inp.ip_generators.technology, ""))
    gcap(tech) = sum((value(s.CAP[g]) for g in inp.G if gt[g] == tech); init = 0.0)
    inew(tech) = sum((value(s.IP_CAP[g]) for g in inp.IP_G if it[g] == tech && coalesce(inp.ip_generators.New_Build[g], 0) == 1); init = 0.0)
    retired = sum((inp.ip_generators.Existing_Cap_MW[g] - value(s.IP_CAP[g]) for g in inp.IP_UC_OLD); init = 0.0)
    imp = s.IP_IMPORT isa AbstractArray ? sum(wsum(s.IP_IMPORT, ip) for ip in inp.IP; init = 0.0) : 0.0
    ipdem = (isempty(inp.IP) || nrow(inp.ip_demand) == 0) ? 0.0 :
        sum(w[k] * inp.ip_demand[k, j] for k in eachindex(inp.T), j in 1:ncol(inp.ip_demand); init = 0.0)
    captive_gen = sum(wsum(s.IP_GEN, g) for g in inp.IP_G; init = 0.0)
    captive_coal = sum(wsum(s.IP_GEN, g) for g in inp.IP_UC; init = 0.0)
    ip_nse = sum(w[k] * value(s.IP_NSE[t, sg, ip]) for (k, t) in enumerate(inp.T), sg in inp.IP_S, ip in inp.IP; init = 0.0)
    co2g = value(s.CO2EmissionsGrid); co2c = value(s.CO2EmissionsIP)
    cp = Float64(inp.opts["carbon_price_usd_per_t"])
    newT = (inp.L isa AbstractVector && !isempty(inp.L)) ? sum(value(s.T_CAP[l]) for l in inp.L) : 0.0
    (system_cost_musd = s.cost / 1e6,
     system_cost_excl_carbon_musd = (s.cost - cp * (co2g + co2c)) / 1e6,
     tariff_payments_musd = value(s.GridImportCosts) / 1e6,
     connection_cost_musd = value(s.IPConnCosts) / 1e6,
     co2_grid_mt = co2g / 1e6, co2_captive_mt = co2c / 1e6, co2_total_mt = (co2g + co2c) / 1e6,
     park_demand_twh = ipdem / 1e6, captive_gen_twh = captive_gen / 1e6, captive_coal_twh = captive_coal / 1e6,
     grid_imports_twh = imp / 1e6, park_nse_twh = ip_nse / 1e6,
     captive_coal_retired_mw = retired,
     captive_solar_new_mw = inew("solar"), captive_wind_new_mw = inew("wind"),
     captive_battery_new_mwh = sum((value(s.IP_E_CAP[g]) for g in inp.IP_STOR); init = 0.0),
     grid_solar_cap_mw = gcap("solar"), grid_wind_cap_mw = gcap("wind"), grid_battery_cap_mw = gcap("battery"),
     grid_coal_cap_mw = gcap("coal"), transmission_cap_mw = newT,
     connection_mw = s.IP_CONN === nothing ? 0.0 : sum(value(s.IP_CONN[ip]) for ip in inp.IP; init = 0.0),
     termination = string(s.termination_status), solve_time_s = s.solve_time_s)
end

runs = DataFrame(CSV.File(ARGS[1]; types = Dict(:days => String, :options => String, :tier_gw => String)))
out = ARGS[2] * "." * ARGS[3] * ".jsonl"; worker = parse(Int, ARGS[3]); nw = parse(Int, ARGS[4])
done = isfile(out) ? Set(String(JSON.parse(l)["run_id"]) for l in eachline(out) if !isempty(strip(l))) : Set{String}()
for (k, r) in enumerate(eachrow(runs))
    (k - 1) % nw == worker - 1 || continue
    String(r.run_id) in done && continue
    weeks = parse.(Int, split(String(r.days), ';'))
    tier = (ismissing(r.tier_gw) || isempty(strip(String(r.tier_gw)))) ? nothing : parse(Float64, String(r.tier_gw))
    path = build_case(String(r.island), weeks, tier)
    opts = resolve_options(ismissing(r.options) || isempty(r.options) ? Dict{String,Any}() : JSON.parse(String(r.options)))
    g, c, ga = SCEN[String(r.scenario)]
    t0 = time()
    row = try
        s = redirect_stdout(devnull) do
            function_compiler(path, mktempdir(), 0.0, false, 0.0, false, 0.0, g, c, 59.0, false, false, 0.0;
                              solver = "highs", relax_uc = true, time_limit = 3600.0, opts = opts, gridaccess = ga)
        end
        merge((run_id = String(r.run_id), group = String(r.group), island = String(r.island),
               tier_gw = tier === nothing ? missing : tier, days = String(r.days), scenario = String(r.scenario),
               options = ismissing(r.options) ? "" : String(r.options), error = ""), metrics(s))
    catch e
        (run_id = String(r.run_id), group = String(r.group), island = String(r.island),
         tier_gw = tier === nothing ? missing : tier, days = String(r.days), scenario = String(r.scenario),
         options = ismissing(r.options) ? "" : String(r.options), error = first(sprint(showerror, e), 300))
    end
    open(out, "a") do io
        JSON.print(io, Dict(String(k) => (v isa AbstractFloat && !isfinite(v) ? nothing : v) for (k, v) in pairs(row)))
        println(io)
    end
    println(r.run_id, "  ", round(time() - t0; digits = 1), " s  ", isempty(row.error) ? "ok" : "ERROR " * row.error)
    flush(stdout)
end
