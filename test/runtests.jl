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
    function_compiler(path, out, 0.0, false, 0.0, false, 0.0, g, c, 59.0, nc, false, 0.0;
                      solver = "highs", relax_uc = true, time_limit = 1800.0,
                      opts = resolve_options(cfg), gridaccess = ga)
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

println("connection basis: ", res["gridcaptive"].inputs.conn_basis)
for (k, s) in sort(collect(res); by = first)
    println(rpad(k, 12), " cost = ", round(s.cost / 1e6; digits = 2), " MUSD/yr, tariff payments = ",
            round(value(s.GridImportCosts) / 1e6; digits = 2), ", connection = ", round(value(s.IPConnCosts) / 1e6; digits = 2))
end
