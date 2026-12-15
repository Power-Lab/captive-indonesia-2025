# Effect of each v2.0 correction, applied one at a time to the v1 formulation.
#
#   julia --project=. scripts/fix_effects.jl <input folder> <output.csv> [--relax-uc] [--solver gurobi] [--mipgap 0.01]
#
# Runs S1-S4 (base, grid, captive, gridcaptive) for: v1, v1 + each correction
# alone, and v2 (all corrections). Writes one row per run with system cost,
# emissions, captive solar and storage built, and grid imports, for the
# Supplementary "effect of code corrections" table.
using Pkg
Pkg.activate(get(ENV, "CAPTIVE_TEST_PROJECT", joinpath(@__DIR__, "..")); io = devnull)
using JuMP, HiGHS, CSV, DataFrames, JSON

args = copy(ARGS)
length(args) >= 2 || error("usage: fix_effects.jl <input folder> <output.csv> [--relax-uc] [--solver highs|gurobi] [--mipgap x]")
input_path, out_csv = abspath(args[1]), abspath(args[2])
relax  = "--relax-uc" in args
solver = (i = findfirst(==("--solver"), args)) === nothing ? "highs" : args[i + 1]
mipgap = (i = findfirst(==("--mipgap"), args)) === nothing ? 0.01 : parse(Float64, args[i + 1])
solver == "gurobi" && @eval using Gurobi
include(joinpath(@__DIR__, "..", "functions", "function_compiler.jl"))

const CONFIGS = [
    "v1"                       => Dict{String,Any}("model_version" => "v1"),
    "v1 + annualized capex"    => Dict{String,Any}("model_version" => "v1", "annualize_capex" => true),
    "v1 + tariff out of cost"  => Dict{String,Any}("model_version" => "v1", "import_price_in_objective" => false),
    "v1 + park-zone map"       => Dict{String,Any}("model_version" => "v1", "park_zone_map" => true),
    "v1 + connection cost"     => Dict{String,Any}("model_version" => "v1", "connection_cost" => true),
    "v1 + boiler heat rate"    => Dict{String,Any}("model_version" => "v1", "heat_boiler_efficiency" => 0.85),
    "v1 + storage fix"         => Dict{String,Any}("model_version" => "v1", "storage_min_duration_h" => 1.0),
    "v2 (all corrections)"     => Dict{String,Any}("model_version" => "v2"),
]
const SCENARIOS = [  # name, paper label, Grid, Captive
    ("base", "S1", false, false), ("grid", "S2", true, false),
    ("captive", "S3", false, true), ("gridcaptive", "S4", true, true),
]

rows = DataFrame()
for (label, cfg) in CONFIGS, (scen, paper, grid, captive) in SCENARIOS
    out = mktempdir()
    s = function_compiler(input_path, out, mipgap, false, 0.0, false, 0.0, grid, captive, 59.0, false, false, 0.0;
                          solver = solver, relax_uc = relax, opts = resolve_options(cfg))
    inp = s.inputs
    tech = inp.ip_generators.technology
    newcap(t) = sum((value(s.IP_CAP[g]) for g in inp.IP_G if tech[g] == t && inp.ip_generators.New_Build[g] == 1); init = 0.0)
    imports = s.IP_IMPORT isa AbstractArray ?
        sum(inp.sample_weight[i] * value(s.IP_IMPORT[t, ip]) for (i, t) in enumerate(inp.T), ip in inp.IP) : 0.0
    push!(rows, (config = label, scenario = paper, scenario_name = scen,
                 system_cost_musd = s.cost / 1e6,
                 tariff_payments_musd = value(s.GridImportCosts) / 1e6,
                 co2_grid_mt = value(s.CO2EmissionsGrid) / 1e6,
                 co2_captive_mt = value(s.CO2EmissionsIP) / 1e6,
                 captive_solar_new_mw = newcap("solar"),
                 captive_wind_new_mw = newcap("wind"),
                 captive_battery_new_mwh = sum((value(s.IP_E_CAP[g]) for g in inp.IP_STOR); init = 0.0),
                 grid_imports_twh = imports / 1e6,
                 termination = s.termination_status, relative_gap = s.relative_gap,
                 relax_uc = relax))
    println(rpad(label, 26), paper, "  ", round(s.cost / 1e6; digits = 1), " MUSD/yr")
end

# saving of each scenario against S1 within each configuration
transform!(groupby(rows, :config), [:system_cost_musd, :scenario] =>
    ((c, sc) -> 100 .* (c[findfirst(==("S1"), sc)] .- c) ./ c[findfirst(==("S1"), sc)]) => :cost_saving_vs_S1_pct)
CSV.write(out_csv, rows)
println("wrote ", out_csv)
