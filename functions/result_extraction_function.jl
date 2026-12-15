# result_extraction_function.jl

using CSV
using DataFrames
import Base.Filesystem: mkpath

function result_extraction(
        solution,
        demand::DataFrame,
        inputs,
        input_path::AbstractString,
        results_dir::AbstractString
    )
    # 0) ensure output folder exists
    mkpath(results_dir)

    # 1) Compute generation totals
    NG = size(inputs.G, 1)
    generation = zeros(NG)
    for i in 1:NG
        generation[i] = sum(value.(solution.GEN)[:, inputs.G[i]].data)
    end

    NIPG = size(inputs.IP_G, 1)
    ip_generation = zeros(NIPG)
    for i in 1:NIPG
        ip_generation[i] = sum(value.(solution.IP_GEN)[:, inputs.IP_G[i]].data)
    end

    NIPUC = size(inputs.IP_UC, 1)
    ip_heat_generation = zeros(NIPUC)
    for i in 1:NIPUC
        ip_heat_generation[i] = sum(value.(solution.IP_GEN_HEAT)[:, inputs.IP_UC[i]].data)
    end

    # annual (sample-weighted) totals; the unweighted sums above cover the
    # representative weeks only
    w = inputs.sample_weight
    wsum(x, idx) = sum(w[i] * value(x[t, idx]) for (i, t) in enumerate(inputs.T); init = 0.0)
    annual_gen    = [wsum(solution.GEN, g) for g in inputs.G]
    ip_annual_gen = [wsum(solution.IP_GEN, g) for g in inputs.IP_G]
    ip_annual_heat = [wsum(solution.IP_GEN_HEAT, g) for g in inputs.IP_UC]

    total_demand = sum(sum.(eachcol(demand)))
    peak_demand  = maximum(sum(eachcol(demand)))
    MWh_share    = generation ./ total_demand .* 100
    cap_share    = value.(solution.CAP).data ./ peak_demand .* 100

    # 2) Build DataFrames…
    generator = DataFrame(
        ID             = inputs.G,
        Resource       = inputs.generators.Resource[inputs.G],
        Zone           = inputs.generators.Zone[inputs.G],
        technology     = inputs.generators.technology[inputs.G],
        owner          = inputs.generators.owner[inputs.G],
        Total_MW       = value.(solution.CAP).data,
        Start_MW       = inputs.generators.Existing_Cap_MW[inputs.G],
        Change_in_MW   = value.(solution.CAP).data .- inputs.generators.Existing_Cap_MW[inputs.G],
        Percent_MW     = cap_share,
        GWh            = generation ./ 1000,
        Annual_GWh     = annual_gen ./ 1000,
        Percent_GWh    = MWh_share,
        STOR           = inputs.generators.STOR[inputs.G],
        VRE            = inputs.generators.VRE[inputs.G],
        THERM          = inputs.generators.THERM[inputs.G],
        New_Build      = inputs.generators.New_Build[inputs.G],
    )

    ip_generators = DataFrame(
        ID                   = inputs.IP_G,
        Resource             = inputs.ip_generators.Resource[inputs.IP_G],
        Zone                 = inputs.ip_generators.Zone[inputs.IP_G],
        Industrial_Park      = inputs.ip_generators.Industrial_Park[inputs.IP_G],
        technology           = inputs.ip_generators.technology[inputs.IP_G],
        Total_MW             = value.(solution.IP_CAP).data,
        Start_MW             = inputs.ip_generators.Existing_Cap_MW[inputs.IP_G],
        Change_in_MW         = value.(solution.IP_CAP).data .- inputs.ip_generators.Existing_Cap_MW[inputs.IP_G],
        Electricity_GWh      = ip_generation ./ 1000,
        Annual_Electricity_GWh = ip_annual_gen ./ 1000,
        status               = ("status" in names(inputs.ip_generators) ? inputs.ip_generators.status[inputs.IP_G] : fill(missing, length(inputs.IP_G))),
        Pipeline_Avoidable   = [g in inputs.IP_PIPELINE for g in inputs.IP_G],
        commodity            = inputs.ip_generators.commodity[inputs.IP_G],
        plant_owner          = inputs.ip_generators.plant_owner[inputs.IP_G],
        owner_parent_company = inputs.ip_generators.owner_parent_company[inputs.IP_G],
        owner_home_country_flag = inputs.ip_generators.owner_home_country_flag[inputs.IP_G],
    )

    ip_heat_generators = DataFrame(
        ID                  = inputs.IP_UC,
        Resource            = inputs.ip_generators.Resource[inputs.IP_UC],
        Zone                = inputs.ip_generators.Zone[inputs.IP_UC],
        Industrial_Park     = inputs.ip_generators.Industrial_Park[inputs.IP_UC],
        technology          = inputs.ip_generators.technology[inputs.IP_UC],
        commodity           = inputs.ip_generators.commodity[inputs.IP_UC],
        GWh                 = ip_heat_generation ./ 1000,
        Annual_GWh          = ip_annual_heat ./ 1000
    )

    # park zone from the park-zone map (v1 printed ip_generators.Zone[park id],
    # i.e. the zone of the generator whose R_ID equals the park id)
    park_zone = [get(inputs.ip_zone, ip, missing) for ip in inputs.IP]
    conn_mw = solution.IP_CONN === nothing ? zeros(length(inputs.IP)) :
              [value(solution.IP_CONN[ip]) for ip in inputs.IP]
    if !(solution.IP_IMPORT isa AbstractArray) || all(value.(solution.IP_IMPORT) .== 0)
        ip_import = DataFrame(
            ID               = inputs.IP,
            Zone             = park_zone,
            Total_Import_MWh = zeros(length(inputs.IP)),
            Annual_Import_MWh = zeros(length(inputs.IP)),
            Peak_Import_MW   = zeros(length(inputs.IP)),
            Connection_MW    = conn_mw,
        )
    else
        ip_import = DataFrame(
            ID               = inputs.IP,
            Zone             = park_zone,
            Total_Import_MWh = vec(sum(value.(solution.IP_IMPORT)[:, inputs.IP].data, dims=1)),
            Annual_Import_MWh = [wsum(solution.IP_IMPORT, ip) for ip in inputs.IP],
            Peak_Import_MW   = vec(maximum(value.(solution.IP_IMPORT)[:, inputs.IP].data, dims=1)),
            Connection_MW    = conn_mw,
        )
    end

    ip_zone_map = DataFrame(
        Industrial_Park           = inputs.IP,
        Zone                      = park_zone,
        Generators_In_Several_Zones = [ip in inputs.ip_multizone for ip in inputs.IP],
        Connection_km             = [get(inputs.ip_conn_km, ip, missing) for ip in inputs.IP],
        Connection_Cost_USD_per_MWyr = [get(inputs.ip_conn_cost, ip, missing) for ip in inputs.IP],
    )

    # R3.4 validation: annual captive electricity, heat and CO2 by park
    ip_g_park = inputs.ip_generators.Industrial_Park
    park_val = DataFrame(Industrial_Park = Any[], Zone = Any[], Captive_Electricity_GWh = Float64[],
                         Captive_Heat_GWh = Float64[], Captive_CO2_t = Float64[], Grid_Import_GWh = Float64[])
    imp = Dict(zip(ip_import.ID, ip_import.Annual_Import_MWh))
    for (k, ip) in enumerate(inputs.IP)
        gs  = [g for g in inputs.IP_G  if !ismissing(ip_g_park[g]) && ip_g_park[g] == ip]
        ucs = [g for g in inputs.IP_UC if !ismissing(ip_g_park[g]) && ip_g_park[g] == ip]
        el = sum((annual_gen_ip for (g, annual_gen_ip) in zip(inputs.IP_G, ip_annual_gen) if g in gs); init = 0.0)
        ht = sum((h for (g, h) in zip(inputs.IP_UC, ip_annual_heat) if g in ucs); init = 0.0)
        co2 = sum(inputs.ip_generators.CO2_Rate[g] * a for (g, a) in zip(inputs.IP_G, ip_annual_gen) if g in ucs; init = 0.0) +
              sum(inputs.ip_generators.CO2_Rate_Heat[g] * h for (g, h) in zip(inputs.IP_UC, ip_annual_heat) if g in ucs; init = 0.0)
        push!(park_val, (ip, park_zone[k], el / 1000, ht / 1000, co2, get(imp, ip, 0.0) / 1000))
    end
    push!(park_val, ("total", missing, sum(park_val.Captive_Electricity_GWh; init = 0.0),
                     sum(park_val.Captive_Heat_GWh; init = 0.0), sum(park_val.Captive_CO2_t; init = 0.0),
                     sum(park_val.Grid_Import_GWh; init = 0.0)))

    storage = DataFrame(
        ID                    = inputs.STOR,
        Zone                  = inputs.generators.Zone[inputs.STOR],
        Resource              = inputs.generators.Resource[inputs.STOR],
        Total_Storage_MWh     = value.(solution.E_CAP).data,
        Start_Storage_MWh     = inputs.generators.Existing_Cap_MWh[inputs.STOR],
        Change_in_Storage_MWh = value.(solution.E_CAP).data .- inputs.generators.Existing_Cap_MWh[inputs.STOR],
    )

    ip_storage = DataFrame()
    try
        if isempty(inputs.IP_STOR)
            # dataset without industrial-park storage: write the header only
            ip_storage = DataFrame(
                ID                    = Int[],
                Zone                  = eltype(inputs.ip_generators.Zone)[],
                Industrial_Park       = Int[],
                Resource              = String[],
                Total_Storage_MWh     = Float64[],
                Start_Storage_MWh     = Float64[],
                Change_in_Storage_MWh = Float64[],
            )
        elseif solution.IP_E_CAP isa AbstractArray
            # one value per storage unit, in IP_STOR order (broadcasting the
            # JuMP container against a Vector failed in v1 and left this file empty)
            total_storage = [value(solution.IP_E_CAP[g]) for g in inputs.IP_STOR]
            start_storage = inputs.ip_generators.Existing_Cap_MWh[inputs.IP_STOR]
            change_storage = total_storage .- start_storage

            ip_storage = DataFrame(
                ID                    = inputs.IP_STOR,
                Zone                  = inputs.ip_generators.Zone[inputs.IP_STOR],
                Industrial_Park       = inputs.ip_generators.Industrial_Park[inputs.IP_STOR],
                Resource              = inputs.ip_generators.Resource[inputs.IP_STOR],
                Total_Storage_MWh     = total_storage,
                Start_Storage_MWh     = start_storage,
                Change_in_Storage_MWh = change_storage,
            )
        else
            @warn "solution.IP_E_CAP is not a JuMP container. Using zero-filled values."
            N = length(inputs.IP_STOR)
            ip_storage = DataFrame(
                ID                    = inputs.IP_STOR,
                Zone                  = inputs.ip_generators.Zone[inputs.IP_STOR],
                Resource              = inputs.ip_generators.Resource[inputs.IP_STOR],
                Total_Storage_MWh     = zeros(N),
                Start_Storage_MWh     = inputs.ip_generators.Existing_Cap_MWh[inputs.IP_STOR],
                Change_in_Storage_MWh = -inputs.ip_generators.Existing_Cap_MWh[inputs.IP_STOR],
            )
        end
    catch e
        @error "Error generating ip_storage DataFrame: $e"
        ip_storage = DataFrame()  # Return an empty DataFrame to fail gracefully
    end


    transmission = DataFrame(
        ID                       = inputs.L,
        Path                     = inputs.lines.path_name[inputs.L],
        Substation_Path          = inputs.lines.substation_path[inputs.L],
        Total_Transfer_Capacity  = value.(solution.T_CAP).data,
        Start_Transfer_Capacity  = inputs.lines.Line_Max_Flow_MW,
        Change_in_Transfer_Capacity = value.(solution.T_CAP).data .- inputs.lines.Line_Max_Flow_MW,
    )

    num_s = maximum(inputs.S)
    num_z = maximum(inputs.Z)
    nse_r = DataFrame(
        Segment               = Int[],
        Zone                  = Int[],
        NSE_Price             = Float64[],
        Max_NSE_MW            = Float64[],
        Total_NSE_MWh         = Float64[],
        NSE_Percent_of_Demand = Float64[]
    )
    for s in inputs.S, z in inputs.Z
        push!(nse_r, (
            s,
            z,
            inputs.nse.NSE_Cost[s],
            maximum(value.(solution.NSE)[:, s, z].data),
            sum(value.(solution.NSE)[:, s, z].data),
            sum(value.(solution.NSE)[:, s, z].data) / total_demand * 100
        ))
    end

    nse_r_ip = DataFrame(
        Segment               = Int[],
        Zone                  = Int[],
        NSE_Price             = Float64[],
        Max_NSE_MW            = Float64[],
        Total_NSE_MWh         = Float64[],
        NSE_Percent_of_Demand = Float64[]
    )
    for s in inputs.S, ip in inputs.IP
        push!(nse_r_ip, (
            s,
            ip,
            inputs.nse.NSE_Cost[s],
            maximum(value.(solution.IP_NSE)[:, s, ip].data),
            sum(value.(solution.IP_NSE)[:, s, ip].data),
            sum(value.(solution.IP_NSE)[:, s, ip].data) / total_demand * 100
        ))
    end

    nse_heat_ip = DataFrame(
        Segment               = Int[],
        Zone                  = Int[],
        NSE_Price             = Float64[],
        Max_NSE_MW            = Float64[],
        Total_NSE_MWh         = Float64[],
        NSE_Percent_of_Demand = Float64[]
    )
    for s in inputs.S, ip in inputs.IP
        push!(nse_heat_ip, (
            s,
            ip,
            inputs.nse.NSE_Cost[s],
            maximum(value.(solution.IP_NSE_HEAT)[:, s, ip].data),
            sum(value.(solution.IP_NSE_HEAT)[:, s, ip].data),
            sum(value.(solution.IP_NSE_HEAT)[:, s, ip].data) / total_demand * 100
        ))
    end

    cost = DataFrame(
        Total_Costs              = solution.cost / 1e6,
        Fixed_Costs_Generation   = value.(solution.FixedCostsGeneration) / 1e6,
        Fixed_Costs_Transmission = value.(solution.FixedCostsTransmission) / 1e6,
        Fixed_Costs_Storage      = value.(solution.FixedCostsStorage) / 1e6,
        Fixed_Costs_IP           = value.(solution.FixedCostsIPGeneration) / 1e6,
        Fixed_Costs_IP_Storage   = value.(solution.FixedCostsIPStorage) / 1e6,
        Variable_Costs_Grid      = value.(solution.VariableCostsGrid) / 1e6,
        Variable_Costs_IP        = value.(solution.VariableCostsIP) / 1e6,
        NSE_Costs                = value.(solution.NSECosts) / 1e6,
        IPNSECosts               = value.(solution.IPNSECosts) / 1e6,
        IPNSEHeatCosts           = value.(solution.IPNSEHeatCosts) / 1e6,
        Grid_Import_Costs        = value.(solution.GridImportCosts) / 1e6,   # tariff payments
        Grid_Import_In_Total     = solution.GridImportInObjective,          # false: a transfer, outside Total_Costs
        Connection_Costs_IP      = value(solution.IPConnCosts) / 1e6,
        Pipeline_Capex_IP        = value(solution.PipelineCapex) / 1e6,
        StartCostsGrid           = value.(solution.StartCostsGrid) / 1e6,
        StartCostsIP             = value.(solution.StartCostsIP) / 1e6

    )

    clean_energy = DataFrame(
        CO2_Emissions      = value.(solution.CO2Emissions),
        CO2_Emissions_Grid = value.(solution.CO2EmissionsGrid),
        CO2_Emissions_IP   = value.(solution.CO2EmissionsIP),
        Grid_REShare       = value.(solution.REShare)
    )

    # 11) Write CSVs into the scenario folder
    CSV.write(joinpath(results_dir, "generator_results.csv"),      generator)
    CSV.write(joinpath(results_dir, "ip_generator_results.csv"),   ip_generators)
    CSV.write(joinpath(results_dir, "ip_heat_generator_results.csv"), ip_heat_generators)
    CSV.write(joinpath(results_dir, "ip_import_results.csv"),      ip_import)
    CSV.write(joinpath(results_dir, "storage_results.csv"),        storage)
    CSV.write(joinpath(results_dir, "ip_storage_results.csv"),     ip_storage)
    CSV.write(joinpath(results_dir, "transmission_results.csv"),   transmission)
    CSV.write(joinpath(results_dir, "nse_results.csv"),            nse_r)
    CSV.write(joinpath(results_dir, "ip_nse_results.csv"),         nse_r_ip)
    CSV.write(joinpath(results_dir, "ip_nse_heat_results.csv"),    nse_heat_ip)
    CSV.write(joinpath(results_dir, "cost_results.csv"),           cost)
    CSV.write(joinpath(results_dir, "clean_energy_results.csv"),   clean_energy)
    CSV.write(joinpath(results_dir, "ip_zone_map.csv"),            ip_zone_map)
    CSV.write(joinpath(results_dir, "ip_validation.csv"),          park_val)

    return (
        generator_results        = generator,
        ip_generator_results     = ip_generators,
        ip_heat_generator_results = ip_heat_generators,
        ip_import_results        = ip_import,
        storage_results          = storage,
        ip_storage_results       = ip_storage,
        transmission_results     = transmission,
        nse_results              = nse_r,
        ip_nse_results           = nse_r_ip,
        ip_nse_heat_results      = nse_heat_ip,
        cost_results             = cost,
        clean_energy             = clean_energy,
        ip_zone_map              = ip_zone_map,
        ip_validation            = park_val
    )
end
