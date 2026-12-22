#!/usr/bin/env julia
#
# Fast, licence-free check: solves small or relaxed cases with HiGHS and compares
# them with reference outputs produced by the same settings.
#
#   julia --project=. test_case/run_fast_test.jl                 # all three steps
#   julia --project=. test_case/run_fast_test.jl --case captive  # captive case and its dispatch only
#   julia --project=. test_case/run_fast_test.jl --case maluku   # relaxed Maluku only
#
# captive  North Maluku, two representative days, scenario gridcaptive: parks,
#          process heat, on-site solar and batteries, grid imports. Then an
#          8760-hour dispatch of the capacities it built.
# maluku   the full-size Maluku 2030 test case.
#
# Unit commitment is relaxed (relax_uc), so these are linear programs: they check
# that the code runs and reproduces its numbers, and are not the published MILP.
# The exact Maluku test is test_case/run_maluku_test.jl.
# --write-reference replaces the reference outputs with those of this run.
using Pkg
const REPO_ROOT = normpath(joinpath(@__DIR__, ".."))
Pkg.activate(REPO_ROOT; io = devnull)
using JSON, CSV, DataFrames, Printf

const USAGE = "usage: julia --project=. test_case/run_fast_test.jl [--case all|captive|maluku] [--write-reference]"
which_case, write_reference = let c = "all", w = false, i = 1
    while i <= length(ARGS)
        if ARGS[i] == "--case" && i < length(ARGS)
            c = ARGS[i += 1]
        elseif ARGS[i] == "--write-reference"
            w = true
        else
            println(USAGE); exit(ARGS[i] in ("-h", "--help") ? 0 : 1)
        end
        i += 1
    end
    c, w
end
which_case in ("all", "captive", "maluku") || (println(USAGE); exit(1))

julia(script, args...) = run(ignorestatus(`$(Base.julia_cmd()) --project=$(REPO_ROOT) $(joinpath(REPO_ROOT, script)) $(args)`)).exitcode == 0
banner(s) = (println("\n", "#"^78, "\n# ", s, "\n", "#"^78); flush(stdout))
const CASES = joinpath(REPO_ROOT, "test_case")
const TIMES = Tuple{String,Float64,Bool}[]

"Run one step, record its time and result."
function step(f, name)
    banner(name)
    t = time()
    ok = f()
    push!(TIMES, (name, time() - t, ok))
    flush(stdout)
    return ok
end

function keep_reference(results, reference)
    mkpath(reference)
    for f in readdir(results)
        (endswith(f, ".csv") && !endswith(f, "_hourly.csv")) || f == "run_info.json" || continue
        cp(joinpath(results, f), joinpath(reference, f); force = true)
    end
    println("reference written to $(relpath(reference, REPO_ROOT))")
    return true
end

expansion(config, results, reference) =
    julia("run_model.jl", "--config", config) &&
    (write_reference ? keep_reference(results, reference) : julia("scripts/compare_results.jl", results, reference))

# Annual totals of the dispatch against the reference: 2 % relative, or 1 unit for
# values near zero (3 percentage points for shares).
function compare_dispatch(results, reference)
    a = CSV.read(joinpath(results, "dispatch_summary.csv"), DataFrame)
    b = CSV.read(joinpath(reference, "dispatch_summary.csv"), DataFrame)
    all_ok = a.Metric == b.Metric
    all_ok || println("  FAIL the metrics differ from the reference file")
    for (m, unit, x, y) in zip(b.Metric, b.Unit, a.Dispatch_8760h, b.Dispatch_8760h)
        # the number of starts is not unique at equal cost, so it is shown only
        info = m == "Captive coal starts"
        ok = info || abs(x - y) <= (unit == "fraction" ? 0.03 : max(0.02 * abs(y), 1.0))
        all_ok &= ok
        @printf("  %-4s %-42s run %16.3f   ref %16.3f\n", info ? "info" : ok ? "ok" : "FAIL", m, x, y)
    end
    return all_ok
end

if which_case in ("all", "captive")
    results = joinpath(REPO_ROOT, "results", "gridcaptive_north_maluku_2030_reference__captive_test")
    ok = step("Captive case: capacity expansion with industrial parks (relaxed unit commitment, HiGHS)") do
        expansion(joinpath(CASES, "captive", "config.json"), results, joinpath(CASES, "captive", "expected_results"))
    end
    ok && step("Captive case: 8760-hour dispatch at the capacities just built") do
        ref = joinpath(CASES, "captive", "expected_dispatch")
        julia("run_model.jl", "--dispatch-from", results) &&
            (write_reference ? keep_reference(results * "__dispatch", ref) : compare_dispatch(results * "__dispatch", ref))
    end
end
if which_case in ("all", "maluku")
    step("Maluku 2030, full size (relaxed unit commitment, HiGHS interior point)") do
        expansion(joinpath(CASES, "maluku", "config_relaxed.json"),
                  joinpath(REPO_ROOT, "results", "base_maluku_2030_reference__test_relaxed"),
                  joinpath(CASES, "maluku", "expected_results_relaxed"))
    end
end

banner("Summary")
for (name, t, ok) in TIMES
    @printf("  %-6s %6.1f min  %s\n", ok ? "passed" : "FAILED", t / 60, name)
end
passed = all(last, TIMES)
println(passed ? "\nFAST_TEST_PASSED" : "\nFAST_TEST_FAILED - see the output above")
exit(passed ? 0 : 1)
