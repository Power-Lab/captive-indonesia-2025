#!/usr/bin/env julia
#
# Entry point: solve one scenario described by a config.json and write the
# result CSVs.
#
#   julia --project=. run_model.jl --config test_case/maluku/config.json
#   julia --project=. run_model.jl                 # reads ./config.json (job folders)
#   julia --project=. run_model.jl --config cfg.json --solver gurobi
#   julia --project=. run_model.jl --config cfg.json --preflight-only
#   julia --project=. run_model.jl --dispatch-from results/<run>   # 8760 h dispatch of that run's capacities
#
# Required config keys: island, year, scenario, clean, CO235reduction,
# BAUCO2emissions, CO2_limit. Optional keys (defaults in brackets):
#   solver      "highs" | "gurobi"          ["highs"]  open-source HiGHS needs no licence
#   mipgap      relative MIP gap            [0.01]
#   relax_uc    LP-relax unit commitment    [false]    lower-bound approximation, not the published model
#   time_limit  solver limit in seconds     [259200]   3 days; on expiry the incumbent is written
#   RE_limit    minimum RE share, clean runs [0.34]
#   run_tag     suffix for the results folder [""]
using Pkg

const REPO_ROOT = @__DIR__
Pkg.activate(REPO_ROOT; io = devnull)   # use the pinned Project.toml/Manifest.toml

using JSON
using JuMP
using DataFrames, CSV
using HiGHS
using Base.Filesystem: mkpath

include(joinpath(REPO_ROOT, "functions", "preflight.jl"))
include(joinpath(REPO_ROOT, "functions", "function_compiler.jl"))

# 1) Command line and solver choice. Gurobi is imported only when requested so
#    that an open-source set-up never needs it.
cli    = parse_cli_args(ARGS)
cfg0   = load_config(cli.config_path, REPO_ROOT; dispatch_from = cli.dispatch_from)   # friendly errors for a missing file or missing keys
solver = lowercase(strip(String(something(cli.solver, get(cfg0, "solver", nothing), "highs"))))
solver == "gurobi" && @eval using Gurobi

# 2) Validate the config, the input folder and the solver before building anything
pre = run_preflight(cli.config_path, REPO_ROOT; solver = solver, dispatch_from = cli.dispatch_from)
cfg = pre.cfg

island          = String(cfg["island"])
year            = String(cfg["year"])
scenario        = String(cfg["scenario"])
clean           = String(cfg["clean"])
CO235reduction  = Bool(cfg["CO235reduction"])
BAUCO2emissions = Float64(cfg["BAUCO2emissions"])
CO2_limit       = Float64(cfg["CO2_limit"])

# 3) Model settings (published set-up unless overridden in the config).
#    v2.0 corrections and their switches: functions/model_options.jl
opts       = resolve_options(cfg)
mipgap     = Float64(get(cfg, "mipgap", 0.01))
dispatch   = haskey(cfg, "dispatch_from")          # dispatch-only mode (functions/dispatch.jl)
dopts      = resolve_dispatch_options(cfg)
relax_uc   = Bool(get(cfg, "relax_uc", false))
time_limit = Float64(get(cfg, "time_limit", 3 * 24 * 60 * 60))
RE_limit   = Float64(get(cfg, "RE_limit", 0.34))
time_limit > 0 || error("config key time_limit must be > 0 seconds, got $(time_limit)")
0 <= RE_limit <= 1 || error("config key RE_limit must be a share in [0, 1], got $(RE_limit)")

# 4) Scenario and clean-case switches
Grid           = pre.flags.Grid
Captive        = pre.flags.Captive
ImportPrice    = pre.flags.ImportPrice
NoCoal         = pre.flags.NoCoal
CO2_constraint = pre.clean_flags.CO2_constraint
RE_constraint  = pre.clean_flags.RE_constraint

println("Job $(pre.job_name): solver=$(solver), mipgap=$(mipgap), relax_uc=$(relax_uc), " *
        "Grid=$(Grid), Captive=$(Captive), NoCoal=$(NoCoal), CO2_constraint=$(CO2_constraint), RE_constraint=$(RE_constraint), " *
        "model_version=$(opts["model_version"]), gridaccess=$(pre.flags.GridAccess)")
dispatch && println("Dispatch only: capacities from $(cfg["dispatch_from"])")
println("Inputs:  $(pre.inputs_path)")
println("Results: $(pre.results_dir)")

if cli.preflight_only
    println("Preflight checks passed.")
    exit(0)
end

mkpath(pre.results_dir)

function git_commit(root)
    try
        strip(read(pipeline(`git -C $(root) rev-parse --short HEAD`; stderr = devnull), String))
    catch
        nothing
    end
end
function git_dirty(root)
    try
        !isempty(strip(read(pipeline(`git -C $(root) status --porcelain --untracked-files=no`; stderr = devnull), String)))
    catch
        nothing
    end
end
# record the config location relative to the repository (basename if outside it) so
# that run_info.json never contains machine-specific absolute paths
config_label(::Nothing, root) = nothing
config_label(path, root) = startswith(path, root) ? relpath(path, root) : basename(path)

# 5) Solve and write results. If the solve fails (infeasible, no incumbent within
#    the time limit, solver error) a run_info.json with the error is still written
#    so batch runs keep a record of what happened.
wall_t0 = time()
function write_failure_record(err)
    open(joinpath(pre.results_dir, "run_info.json"), "w") do io
        JSON.print(io, Dict(
            "job_name" => pre.job_name, "config_file" => config_label(cli.config_path, REPO_ROOT),
            "solver_requested" => solver, "julia_version" => string(VERSION),
            "git_commit" => git_commit(REPO_ROOT), "git_uncommitted_changes" => git_dirty(REPO_ROOT),
            "termination_status" => "FAILED", "error" => sprint(showerror, err),
            "wall_time_s" => round(time() - wall_t0; digits = 1),
            "finished_at" => string(Libc.strftime("%Y-%m-%dT%H:%M:%S", time()))), 2)
    end
end
solution = try
    dispatch ? run_dispatch(pre.inputs_path, normpath(joinpath(REPO_ROOT, cfg["dispatch_from"])), pre.results_dir;
        opts = opts, dopts = dopts, flags = pre.flags, clean_flags = pre.clean_flags, solver = solver, mipgap = mipgap,
        time_limit = time_limit, relax_uc = relax_uc, CO2_limit = CO2_limit, RE_limit = RE_limit,
        CO235reduction = CO235reduction, BAUCO2emissions = BAUCO2emissions) :
    function_compiler(
    pre.inputs_path,
    pre.results_dir,
    mipgap,
    CO2_constraint,
    CO2_limit,
    RE_constraint,
    RE_limit,
    Grid,
    Captive,
    ImportPrice,
    NoCoal,
    CO235reduction,
    BAUCO2emissions;
    solver = solver,
    relax_uc = relax_uc,
    time_limit = time_limit,
    opts = opts,
    gridaccess = pre.flags.GridAccess
    )
catch err
    write_failure_record(err)
    println("Run failed: $(sprint(showerror, err))")
    println("A run_info.json describing the failure was written to $(pre.results_dir)")
    exit(1)
end
wall_s = time() - wall_t0

# 6) Record how this run was produced next to its results
jsonnum(x) = (x isa AbstractFloat && !isfinite(x)) ? nothing : x
solver_pkg = solver == "gurobi" ? Gurobi : HiGHS
cfg_effective = copy(cfg)
cfg_effective["solver"] = solver            # the solver actually used (--solver overrides the file)
run_info = Dict(
    "job_name"             => pre.job_name,
    "config_file"          => config_label(cli.config_path, REPO_ROOT),
    "config"               => cfg_effective,
    "solver"               => solution.solver_name,
    "solver_version"       => solution.solver_version,                 # solver library
    "solver_package_version" => string(pkgversion(solver_pkg)),        # Julia wrapper (HiGHS.jl / Gurobi.jl)
    "jump_version"         => string(pkgversion(JuMP)),
    "julia_version"        => string(VERSION),
    "platform"             => "$(Sys.KERNEL) $(Sys.ARCH), $(Sys.CPU_THREADS) threads",
    "git_commit"           => git_commit(REPO_ROOT),
    "git_uncommitted_changes" => git_dirty(REPO_ROOT),
    "mipgap"               => mipgap,
    "model_version"        => opts["model_version"],
    "model_options"        => opts,
    "connection_cost_basis" => Dict("usd_per_mw_km_yr" => solution.inputs.conn_basis.usd_per_mw_km_yr,
                                    "source" => solution.inputs.conn_basis.source),
    "relax_uc"             => relax_uc,
    "time_limit_s"         => time_limit,
    "termination_status"   => solution.termination_status,
    "objective_usd_per_yr" => jsonnum(solution.cost),
    "relative_gap"         => jsonnum(solution.relative_gap),
    "solve_time_s"         => jsonnum(solution.solve_time_s),
    "wall_time_s"          => round(wall_s; digits = 1),
    "finished_at"          => string(Libc.strftime("%Y-%m-%dT%H:%M:%S", time())),
)
# objective_usd_per_yr is the annual operating cost in a dispatch run
dispatch && (run_info["dispatch"] = solution.dispatch)
open(joinpath(pre.results_dir, "run_info.json"), "w") do io
    JSON.print(io, run_info, 2)
end

println()
println("Run complete: $(pre.job_name)")
println("  status          $(solution.termination_status)")
println("  objective       $(round(solution.cost / 1e6; digits = 3)) million USD/yr")
isfinite(solution.relative_gap) && println("  MIP gap         $(round(100 * solution.relative_gap; digits = 3)) %")
println("  solver time     $(round(solution.solve_time_s; digits = 1)) s  (wall $(round(wall_s; digits = 1)) s incl. build and I/O)")
println("  results         $(pre.results_dir)")
if dispatch
    println()
    show(stdout, transform(solution.summary, [:Dispatch_8760h, :Expansion_Run] .=> ByRow(x -> ismissing(x) ? x : round(x; digits = 3)); renamecols = false);
         allrows = true, allcols = true, summary = false, eltypes = false, truncate = 0)
    println()
    exit(0)
end
println("Summarise with:   julia --project=. scripts/summarize_results.jl $(relpath(pre.results_dir, pwd()))")
