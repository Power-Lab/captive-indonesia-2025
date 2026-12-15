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
        # S3b step 1: each park plans its own supply, buying from PLN at the
        # tariff over its own connection; the grid does not plan for it
        println("gridaccess step 1 of 2: parks plan against the tariff")
        s1 = run_ce(inputs; import_mode = :tariff_only)
        imports = [value(s1.IP_IMPORT[t, ip]) for t in inputs.T, ip in inputs.IP]
        step1 = (objective = s1.cost,
                 tariff_payments = value(s1.GridImportCosts),
                 annual_import_mwh = sum(inputs.sample_weight[i] * imports[i, j]
                                         for i in eachindex(inputs.T), j in eachindex(inputs.IP); init = 0.0),
                 termination_status = s1.termination_status,
                 relative_gap = s1.relative_gap,
                 solve_time_s = s1.solve_time_s)
        # S3b step 2: PLN then serves those imports, replanning the grid; the
        # tariff is a transfer and stays out of the system cost
        println("gridaccess step 2 of 2: the grid serves the parks' import schedule")
        opts2 = copy(inputs.opts); opts2["import_price_in_objective"] = false
        solution = run_ce(merge(inputs, (opts = opts2,)); import_mode = :coupled, fixed_imports = imports)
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
