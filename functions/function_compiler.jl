# function_compiler.jl
#
# Loads the inputs, solves the capacity-expansion model and writes the result
# CSVs. The entry point (run_model.jl) must have imported JuMP, CSV,
# DataFrames and the solver package (HiGHS always; Gurobi when requested)
# before including this file.
include("model_options.jl")
include("input_data.jl")
include("solver.jl")
include("optimizer.jl")
include("result_extraction_function.jl")
include("dispatch.jl")                # dispatch-only mode (8760 h at given capacities)
include("benders_decomposition.jl")   # optional, experimental; not used by default

function function_compiler(
        filepath::AbstractString,
        results_dir::AbstractString,
        mipgap::Float64,
        CO2_constraint::Bool,
        CO2_limit,
        RE_constraint::Bool,
        RE_limit,
        Grid::Bool,
        Captive::Bool,
        ImportPrice,
        NoCoal::Bool,
        CO235reduction::Bool,
        BAUCO2emissions;
        solver::AbstractString = "highs",
        relax_uc::Bool = false,
        time_limit::Real = 3 * 24 * 60 * 60,
        opts = resolve_options(),
        gridaccess::Bool = false
    )
    # 1) Load inputs
    inputs = input_data(filepath; opts = opts)

    run_ce(inp; kw...) = capacity_expansion(
        inp, mipgap, CO2_constraint, CO2_limit, RE_constraint, RE_limit,
        Grid, Captive, ImportPrice, NoCoal, CO235reduction, BAUCO2emissions;
        solver = solver, relax_uc = relax_uc, time_limit = time_limit, kw...)

    # 2) Run the optimization
    step1 = nothing
    if gridaccess
        Grid || error("scenario gridaccess needs Grid = true")
        # S3b step 0: PLN plans the grid without captive load (as in S1 and S3)
        println("gridaccess step 0 of 2: the grid plans without captive load")
        s0 = capacity_expansion(inputs, mipgap, CO2_constraint, CO2_limit, RE_constraint, RE_limit,
            false, Captive, ImportPrice, NoCoal, CO235reduction, BAUCO2emissions;
            solver = solver, relax_uc = relax_uc, time_limit = time_limit)
        grid_plan = (CAP   = Dict(g => value(s0.CAP[g]) for g in inputs.G),
                     E_CAP = Dict(g => value(s0.E_CAP[g]) for g in inputs.STOR),
                     T_CAP = Dict(l => value(s0.T_CAP[l]) for l in inputs.L))
        # S3b step 1: each park plans its own supply, buying at the tariff over
        # its own connection, from whatever the grid's own plan can spare after
        # serving grid load and holding its reserve margin. Grid operating cost
        # is weighted down so the parks decide on the tariff, not PLN's cost.
        println("gridaccess step 1 of 2: parks plan against the tariff and the existing grid")
        s1 = run_ce(inputs; import_mode = :tariff_existing, fixed_grid = grid_plan, grid_cost_weight = 1e-3)
        imports = [value(s1.IP_IMPORT[t, ip]) for t in inputs.T, ip in inputs.IP]
        step1 = (objective = s1.cost,
                 tariff_payments = value(s1.GridImportCosts),
                 annual_import_mwh = sum(inputs.sample_weight[i] * imports[i, j]
                                         for i in eachindex(inputs.T), j in eachindex(inputs.IP); init = 0.0),
                 termination_status = s1.termination_status,
                 relative_gap = s1.relative_gap,
                 solve_time_s = s1.solve_time_s)
        # S3b step 2: system cost of that outcome. Grid capacity stays at its
        # own plan and imports at the parks' schedule; the grid redispatches at
        # its true cost, and the tariff, a transfer, stays out of system cost
        println("gridaccess step 2 of 2: system cost with the grid's own plan and the parks' imports")
        opts2 = copy(inputs.opts); opts2["import_price_in_objective"] = false
        solution = run_ce(merge(inputs, (opts = opts2,)); import_mode = :coupled, fixed_imports = imports, fixed_grid = grid_plan)
    else
        solution = run_ce(inputs)
    end

    # 3) Extract & write results into the folder
    result_extraction(
        solution,
        inputs.demand,
        inputs,
        filepath,
        results_dir
    )

    step1 === nothing || open(joinpath(results_dir, "gridaccess_step1.json"), "w") do io
        JSON.print(io, Dict(String(k) => (v isa AbstractFloat && !isfinite(v) ? nothing : v) for (k, v) in pairs(step1)), 2)
    end

    return merge(solution, (inputs = inputs, gridaccess_step1 = step1))
end
