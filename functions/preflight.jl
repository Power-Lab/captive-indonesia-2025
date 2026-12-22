# preflight.jl
#
# Command-line parsing, config validation and the scenario-flag mapping for
# run_model.jl. Everything here runs before the (slow) model build so that a
# bad path, a missing input file or an unusable solver fails fast.

const REQUIRED_CONFIG_KEYS = (
    "island", "year", "scenario", "clean",
    "CO235reduction", "BAUCO2emissions", "CO2_limit",
)

const USAGE = """
Usage:
  julia --project=. run_model.jl [--config <config.json>] [--solver highs|gurobi] [--preflight-only]
  julia --project=. run_model.jl <config.json>
  julia --project=. run_model.jl --dispatch-from results/<run> [--config <overrides.json>]

With no --config the driver reads ./config.json (the job-folder convention used
by generate_jobs.py and generate_jobs_local.py). Results are written to
results/<scenario>_<island>_<year>_<clean>[__<run_tag>]/ under the repository root.

--dispatch-from runs no investment: it takes the capacities and the config of a
finished run and dispatches them over 8760 hours (functions/dispatch.jl). Results
are written to results/<run>__dispatch/. Keys in --config override the source run's.
"""

function parse_cli_args(args::Vector{String})
    config_path = nothing
    dispatch_from = nothing
    solver = nothing
    preflight_only = false
    i = 1
    while i <= length(args)
        a = args[i]
        if a == "--config"
            i += 1
            i <= length(args) || error("Missing value after --config\n" * USAGE)
            config_path = args[i]
        elseif a == "--dispatch-from"
            i += 1
            i <= length(args) || error("Missing value after --dispatch-from\n" * USAGE)
            dispatch_from = abspath(args[i])
        elseif a == "--solver"
            i += 1
            i <= length(args) || error("Missing value after --solver\n" * USAGE)
            solver = args[i]
        elseif a == "--preflight-only"
            preflight_only = true
        elseif a in ("-h", "--help")
            println(USAGE)
            exit(0)
        elseif startswith(a, "--")
            error("Unknown argument: $(a)\n" * USAGE)
        else
            config_path = a
        end
        i += 1
    end
    # with --dispatch-from the config is optional: the source run's own is used
    config_path === nothing && dispatch_from === nothing && (config_path = "config.json")
    return (config_path = config_path === nothing ? nothing : abspath(config_path), solver = solver,
            preflight_only = preflight_only, dispatch_from = dispatch_from)
end

# Read a config. For a dispatch run (--dispatch-from, or a "dispatch_from" key,
# relative to the repository root) it is the source run's config from its
# run_info.json with the keys of config_path, if any, on top.
function load_config(config_path::Union{Nothing,AbstractString}, repo_root::AbstractString = pwd();
                     dispatch_from::Union{Nothing,AbstractString} = nothing)
    config_path === nothing || isfile(config_path) || error("Config file not found: $(config_path)\n" * USAGE)
    cfg = config_path === nothing ? Dict{String,Any}() : Dict{String,Any}(JSON.parsefile(config_path))
    source = dispatch_from !== nothing ? dispatch_from :
             haskey(cfg, "dispatch_from") ? normpath(joinpath(repo_root, String(cfg["dispatch_from"]))) : nothing
    if source !== nothing
        isdir(source) || error("dispatch_from: results folder not found: $(source)")
        info_path = joinpath(source, "run_info.json")
        info = isfile(info_path) ? JSON.parsefile(info_path) : Dict{String,Any}()
        haskey(info, "dispatch") && error("dispatch_from: $(source) is itself a dispatch run; give the capacity-expansion run")
        get(info, "termination_status", "") == "FAILED" && error("dispatch_from: the run in $(source) failed; it has no capacities")
        base = Dict{String,Any}(get(info, "config", Dict{String,Any}()))
        for k in ("island", "year")
            haskey(base, k) && haskey(cfg, k) && string(base[k]) != string(cfg[k]) &&
                error("dispatch_from: $(source) is for $(k) $(base[k]), the config says $(cfg[k])")
        end
        cfg = merge(base, cfg)
        cfg["dispatch_from"] = startswith(source, repo_root) ? relpath(source, repo_root) : source
    end
    missing_keys = [k for k in REQUIRED_CONFIG_KEYS if !haskey(cfg, k)]
    isempty(missing_keys) ||
        error("Config file $(config_path) is missing required keys: $(join(missing_keys, ", "))")
    return cfg
end

# Scenario name -> model switches. This is the single definition used by every
# run; the names are the ones accepted in the scenario YAML files.
# Paper labels: base = S1, grid = S2, captive = S3, gridcaptive = S4,
# gridaccess = S3b (parks buy from PLN at the tariff; planning stays separate).
function scenario_settings(scenario::AbstractString)
    if scenario == "base"
        return (Grid = false, Captive = false, ImportPrice = 59.0,        NoCoal = false, GridAccess = false)
    elseif scenario == "gridcaptive"
        return (Grid = true,  Captive = true,  ImportPrice = 59.0,        NoCoal = false, GridAccess = false)
    elseif scenario == "grid"
        return (Grid = true,  Captive = false, ImportPrice = 59.0,        NoCoal = false, GridAccess = false)
    elseif scenario == "captive"
        return (Grid = false, Captive = true,  ImportPrice = 59.0,        NoCoal = false, GridAccess = false)
    elseif scenario == "gridaccess"
        return (Grid = true,  Captive = true,  ImportPrice = 59.0,        NoCoal = false, GridAccess = true)
    elseif scenario == "highimportprice"
        return (Grid = true,  Captive = true,  ImportPrice = 59.0 * 1.21, NoCoal = false, GridAccess = false)
    elseif scenario == "nocoal"
        return (Grid = true,  Captive = false, ImportPrice = 59.0,        NoCoal = true,  GridAccess = false)
    end
    error("Unknown scenario: $(scenario). Valid values: base, grid, captive, gridcaptive, gridaccess, highimportprice, nocoal")
end

function clean_settings(clean::AbstractString)
    if clean == "reference"
        return (CO2_constraint = false, RE_constraint = false)
    elseif clean == "clean"
        return (CO2_constraint = true, RE_constraint = true)
    elseif clean == "refloor"
        # grid renewables floor (RE_limit) without the grid CO2 cap: grid trajectories
        # 0.34 (JETP Joint Statement, 2022) and 0.44 (CIPP, 2023)
        return (CO2_constraint = false, RE_constraint = true)
    end
    error("Unknown clean flag: $(clean). Valid values: reference, clean, refloor")
end

const CORE_INPUT_FILES = ("generators.csv", "demand.csv", "generators_variability.csv", "fuels_data.csv")
const IP_INPUT_FILES   = ("ip_generators.csv", "ip_demand.csv", "ip_demandheat.csv", "ip_generators_variability.csv")

function validate_input_files(inputs_path::AbstractString, flags)
    isdir(inputs_path) || error("Input data directory not found: $(inputs_path)")
    missing_files = [f for f in CORE_INPUT_FILES if !isfile(joinpath(inputs_path, f))]
    isempty(missing_files) ||
        error("Missing required input files in $(inputs_path): $(join(missing_files, ", "))")
    if flags.Captive
        missing_ip = [f for f in IP_INPUT_FILES if !isfile(joinpath(inputs_path, f))]
        isempty(missing_ip) ||
            @warn "Scenario enables captive generation but $(inputs_path) has no $(join(missing_ip, ", ")); the industrial-park layer will be empty."
    end
    if flags.Grid && !isfile(joinpath(inputs_path, "network.csv"))
        @info "No network.csv in $(inputs_path); the grid is treated as a single zone with no transmission lines."
    end
    return nothing
end

# Cheap sanity checks on the input tables that have bitten before. Warnings only:
# the model still runs, but the reviewer sees the problem before reading results.
const FOSSIL_FUELS = ("coal", "gas", "diesel", "coal_captive")

function validate_input_data(inputs_path::AbstractString)
    gens = CSV.read(joinpath(inputs_path, "generators.csv"), DataFrame)
    if "RE" in names(gens) && "Fuel" in names(gens)
        bad = gens[(coalesce.(gens.RE, 0) .== 1) .& in.(lowercase.(string.(gens.Fuel)), Ref(FOSSIL_FUELS)), :]
        nrow(bad) > 0 && @warn "generators.csv: $(nrow(bad)) fossil-fuelled generator(s) flagged RE = 1 (R_ID $(join(first(bad.R_ID, 8), ", "))$(nrow(bad) > 8 ? ", ..." : "")); they would count towards the renewable share"
    end
    zones = sort(unique(collect(skipmissing(gens.Zone))))
    demand_cols = filter(c -> startswith(c, "demand_z"), names(CSV.read(joinpath(inputs_path, "demand.csv"), DataFrame; limit = 1)))
    length(demand_cols) == length(zones) ||
        @warn "demand.csv has $(length(demand_cols)) demand_z columns but generators.csv defines $(length(zones)) zone(s) $(zones); only demand_z<zone> columns are used, check that the file belongs to this island"
    return nothing
end

function run_preflight(config_path::Union{Nothing,AbstractString}, repo_root::AbstractString; solver::AbstractString,
                       dispatch_from::Union{Nothing,AbstractString} = nothing)
    cfg = load_config(config_path, repo_root; dispatch_from = dispatch_from)
    flags = scenario_settings(String(cfg["scenario"]))
    clean_flags = clean_settings(String(cfg["clean"]))
    # inputs_dir (relative to the repository root) replaces data_indonesia/<year>/<island>
    inputs_path = haskey(cfg, "inputs_dir") ? normpath(joinpath(repo_root, String(cfg["inputs_dir"]))) :
                  joinpath(repo_root, "data_indonesia", String(cfg["year"]), String(cfg["island"]))
    run_tag = strip(String(get(cfg, "run_tag", "")))
    job_name = "$(cfg["scenario"])_$(cfg["island"])_$(cfg["year"])_$(cfg["clean"])" *
               (isempty(run_tag) ? "" : "__$(run_tag)") *
               (haskey(cfg, "dispatch_from") ? "__dispatch" : "")
    results_dir = joinpath(repo_root, "results", job_name)

    validate_solver(solver)
    validate_input_files(inputs_path, flags)
    validate_input_data(inputs_path)

    return (cfg = cfg, flags = flags, clean_flags = clean_flags,
            inputs_path = inputs_path, results_dir = results_dir,
            job_name = job_name, solver = solver)
end
