# Align a profile table (r_id + one column per resource) to a generator list by
# resource name, in order of occurrence for duplicate names. Returns a DataFrame
# with one column per generator, in generator order, so that `table[t, g]` is
# generator g's profile at hour t.
function align_profiles(raw::DataFrame, resources, ed_ids, filename::AbstractString)
    "r_id" in names(raw) && select!(raw, Not(:r_id))
    nT = nrow(raw)
    # occurrence-aware lookup: the k-th column named X (after CSV.jl's X, X_1, X_2 suffixing)
    occurrence = Dict{String,Int}()
    cols = Vector{AbstractVector}(undef, length(resources))
    missing_ed = String[]
    for (g, r) in enumerate(resources)
        name = strip(String(r))
        k = get(occurrence, name, 0)
        occurrence[name] = k + 1
        col = k == 0 ? name : "$(name)_$(k)"
        if col in names(raw)
            cols[g] = raw[!, col]          # kept as read (a `missing` cell still fails at model build, as before)
        else
            cols[g] = ones(nT)
            g in ed_ids && push!(missing_ed, "$(g):$(name)")
        end
    end
    isempty(missing_ed) ||
        @warn "$(filename): no profile column for ED generator(s) $(join(first(missing_ed, 5), ", "))$(length(missing_ed) > 5 ? ", ..." : "") - a constant availability of 1.0 is assumed for them; check the input data"
    unused = setdiff(names(raw), [k == 1 ? n : "$(n)_$(k-1)" for (n, c) in occurrence for k in 1:c])
    isempty(unused) || @warn "$(filename): $(length(unused)) profile column(s) match no generator and are ignored: $(join(first(unused, 5), ", "))$(length(unused) > 5 ? ", ..." : "")"
    return DataFrame([Symbol("p$(g)") => cols[g] for g in eachindex(resources)])
end

# --- v2.0 helpers ----------------------------------------------------------

# A1: annualize overnight investment costs. Keeps the overnight values in
# Inv_Cost_Overnight_per_MW(h) and records the CRF used per row.
function annualize_costs!(df::DataFrame, opts)
    n = nrow(df)
    n == 0 && return df
    tech = "technology" in names(df) ? String.(coalesce.(df.technology, "")) : fill("", n)
    life = "Lifetime_yr" in names(df) ?
        [ismissing(x) ? Float64(lifetime_for(t)) : Float64(x) for (x, t) in zip(df.Lifetime_yr, tech)] :
        Float64[lifetime_for(t) for t in tech]
    is_re = falses(n)
    "RE" in names(df)   && (is_re .|= coalesce.(df.RE, 0) .== 1)
    "STOR" in names(df) && (is_re .|= coalesce.(df.STOR, 0) .>= 1)
    base = Float64(opts["wacc"]); prem = Float64(opts["re_wacc_premium"])
    r = "WACC" in names(df) ?
        [ismissing(x) ? base + (re ? prem : 0.0) : Float64(x) + (re ? prem : 0.0) for (x, re) in zip(df.WACC, is_re)] :
        [base + (re ? prem : 0.0) for re in is_re]
    f = crf.(r, life)
    df.CRF = f
    df.Lifetime_used_yr = life
    df.WACC_used = r
    # capex sensitivity: by technology name, or "re" (renewables) / "storage"
    is_stor = "STOR" in names(df) ? coalesce.(df.STOR, 0) .>= 1 : falses(n)
    cmult = ones(Float64, n)
    for (k, m) in opts["capex_multiplier"]
        key = lowercase(String(k))
        sel = key == "re" ? (is_re .& .!is_stor) : key == "storage" ? is_stor : lowercase.(tech) .== key
        cmult[sel] .*= Float64(m)
    end
    for (col, keep) in (("Inv_Cost_per_MWyr", "Inv_Cost_Overnight_per_MW"),
                        ("Inv_Cost_per_MWhyr", "Inv_Cost_Overnight_per_MWh"))
        col in names(df) || continue
        overnight = Float64.(coalesce.(df[!, col], 0.0)) .* cmult
        df[!, keep] = overnight
        df[!, col] = opts["annualize_capex"] ? overnight .* f : overnight
    end
    return df
end

# median without the Statistics stdlib (not a project dependency)
function _median(v)
    s = sort(collect(Float64, v)); n = length(s)
    n == 0 && error("median of an empty collection")
    return isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2
end

zone_int(z) = z isa Integer ? Int(z) : parse(Int, strip(String(z)))

# A3: one zone per park. ip_zones.csv (Industrial_Park, Zone) wins; otherwise the
# zone holding most of the park's existing captive capacity (most rows if none).
function park_zones(ip_generators::DataFrame, IP, Z, filepath)
    ip_zone = Dict{Int,Int}()
    multi = Int[]
    if isfile(joinpath(filepath, "ip_zones.csv"))
        t = DataFrame(CSV.File(joinpath(filepath, "ip_zones.csv")))
        for r in eachrow(t)
            ip_zone[Int(r.Industrial_Park)] = zone_int(r.Zone)
        end
    end
    for ip in IP
        rows = findall(x -> !ismissing(x) && x == ip, ip_generators.Industrial_Park)
        zs = [zone_int(z) for z in ip_generators.Zone[rows] if !ismissing(z)]
        length(unique(zs)) > 1 && push!(multi, ip)
        haskey(ip_zone, ip) && continue
        isempty(zs) && error("industrial park $(ip) has no generator with a zone; add it to ip_zones.csv")
        caps = Dict{Int,Float64}()
        for (i, z) in zip(rows, ip_generators.Zone[rows])
            ismissing(z) && continue
            caps[zone_int(z)] = get(caps, zone_int(z), 0.0) + Float64(coalesce(ip_generators.Existing_Cap_MW[i], 0.0))
        end
        best = maximum(values(caps)) > 0 ? argmax(caps) :
               argmax(Dict(z => count(==(z), zs) for z in unique(zs)))
        ip_zone[ip] = best
    end
    bad = [ip for ip in IP if !(ip_zone[ip] in Z)]
    isempty(bad) || error("park(s) $(bad) mapped to a zone with no grid generators: $([ip_zone[i] for i in bad]); grid zones are $(Z)")
    isempty(multi) || @info "$(length(multi)) park(s) have generators in more than one zone; each is mapped to one zone (see ip_zone_map.csv in the results): $(first(multi, 10))$(length(multi) > 10 ? ", ..." : "")"
    return ip_zone, multi
end

# A4: distance from each park to the grid (km) and annualized connection cost (USD/MW-yr).
function connection_costs(ip_generators::DataFrame, IP, lines::DataFrame, opts; filepath = "")
    dist = Dict{Int,Float64}()
    no_conn = Int[]
    # ip_connection.csv (scripts/build_ip_connection.py, from citra-site):
    # straight-line km to the nearest PLN substation of 150 kV and above
    tab = Dict{Int,Tuple{Float64,Bool}}()
    f = joinpath(filepath, "ip_connection.csv")
    if !isempty(filepath) && isfile(f)
        for r in CSV.File(f)
            tab[Int(r.Industrial_Park)] = (Float64(r.distance_km), coalesce(r.sea_crossing, 0) == 1)
        end
    end
    has_hub = "hubdist" in names(ip_generators)
    all_d = has_hub ? Float64[x for x in ip_generators.hubdist if !ismissing(x)] : Float64[]
    fallback_d = isempty(all_d) ? 0.0 : _median(all_d)
    for ip in IP
        rows = findall(x -> !ismissing(x) && x == ip, ip_generators.Industrial_Park)
        d = Float64[]
        if has_hub
            existing = [i for i in rows if coalesce(ip_generators.Existing_Cap_MW[i], 0.0) > 0]
            for i in (isempty(existing) ? rows : existing)
                ismissing(ip_generators.hubdist[i]) || push!(d, Float64(ip_generators.hubdist[i]))
            end
        end
        if haskey(tab, ip)
            km, sea = tab[ip]
            dist[ip] = km + Float64(opts["conn_extra_km"])
            sea_rule = opts["conn_sea_crossing"]
            if sea && sea_rule == "exclude"
                push!(no_conn, ip)
            elseif sea
                dist[ip] *= Float64(sea_rule)          # a cost multiplier for a cable route
            end
        else
            dist[ip] = (isempty(d) ? fallback_d : _median(d)) + Float64(opts["conn_extra_km"])
        end
    end
    per_km = opts["conn_cost_usd_per_mw_km_yr"]
    source = "config"
    if per_km === nothing && opts["conn_cost_usd_per_km"] !== nothing
        # citra-site / RUPTL 2025-2034: about US$0.5 million per km of new line and
        # substations, spread over an assumed line rating, annualized at the WACC
        per_km = Float64(opts["conn_cost_usd_per_km"]) / Float64(opts["conn_line_mw"]) *
                 crf(Float64(opts["wacc"]), Float64(opts["conn_lifetime_yr"]))
        source = "RUPTL 2025-2034 average via citra-site"
    end
    if per_km === nothing
        ok = [(c, k) for (c, k) in zip(lines.Line_Reinforcement_Cost_per_MWyr, lines.distance_km)
              if !ismissing(c) && !ismissing(k) && k > 0]
        if isempty(ok)
            per_km = Float64(opts["conn_cost_fallback_usd_per_mw_km_yr"]); source = "fallback (no network.csv)"
        else
            per_km = _median([c / k for (c, k) in ok]); source = "median of network.csv"
        end
    end
    mult = Float64(opts["conn_cost_multiplier"])
    sub = Float64(opts["conn_substation_usd_per_mw_yr"])
    cost = Dict(ip => mult * (Float64(per_km) * dist[ip] + sub) for ip in IP)
    return dist, cost, (usd_per_mw_km_yr = Float64(per_km), source = source, no_connection = no_conn)
end

# heat-rate overrides for technologies whose table heat rate is 0 or missing
function apply_heat_rate_overrides!(df::DataFrame, overrides)
    (isempty(overrides) || nrow(df) == 0) && return df
    df.Heat_Rate_MMBTU_per_MWh = Float64.(coalesce.(df.Heat_Rate_MMBTU_per_MWh, 0.0))
    tech = lowercase.(String.(coalesce.(df.technology, "")))
    for (t, hr) in overrides
        sel = (tech .== lowercase(String(t))) .& (df.Heat_Rate_MMBTU_per_MWh .<= 0)
        df.Heat_Rate_MMBTU_per_MWh[sel] .= Float64(hr)
    end
    return df
end

function input_data(filepath; opts = resolve_options())

    #GRID
    #Generators
    #reading generator data
    generators = DataFrame(CSV.File(joinpath(filepath, "generators.csv")));
    
    #ID for all generators for easy reference
    G = generators.R_ID;

    #set of zones
    Z = convert(Array{Int64}, unique(collect(skipmissing(generators.Zone))));
    opts["zones_sorted"] && sort!(Z)   # A7: demand columns are indexed by zone number

    #Demand
    #reading reference demand input data
    demand_inputs_ref = DataFrame(CSV.File(joinpath(filepath, "demand.csv")))
    
    #value of losr load (cost of involuntary non-served energy)
    VOLL = demand_inputs_ref.Voll[1]
    
    #set of price responsive demand (non-served energy) segments
    S = convert(Array{Int64}, collect(skipmissing(demand_inputs_ref.Demand_Segment)))
    
    #creating a data frame for nse segments
    nse = DataFrame(Segment = S, 
                    NSE_Cost = VOLL.*collect(skipmissing(demand_inputs_ref.Cost_of_Demand_Curtailment_per_MW)),
                    NSE_Max = collect(skipmissing(demand_inputs_ref.Max_Demand_Curtailment)))
    
    #set of time sample sub-periods
    P = convert(Array{Int64}, 1:demand_inputs_ref.Rep_Periods[1])
    #sub-period cluster weights = number of hours represented by each sample period
    W = convert(Array{Int64}, collect(skipmissing(demand_inputs_ref.Sub_Weights)))
    #set of sequential hours per sub-period
    hours_per_period = convert(Int64, demand_inputs_ref.Timesteps_per_Rep_Period[1])

    #set of all time steps
    T = convert(Array{Int64}, demand_inputs_ref.r_id);
    
    #set of all time steps excluding the last time step
    T_red = T[1:end-1]

    #creating a vector of sample weights
    sample_weight = zeros(Float64, size(T,1))
    t=1
    for p in P
        for h in 1:hours_per_period
            sample_weight[t]=W[p]/hours_per_period
            t += 1
        end
    end
    
    #grid demand
    demand_input = DataFrame(CSV.File(joinpath(filepath, "demand.csv")))
    demand_cols = [Symbol("demand_z$i") for i in Z]
    demand = select(demand_input, demand_cols...);
    

    #Variability
    #read generator capacity factors by hour and align them to the generator list
    #BY NAME. The file has an r_id column followed by one profile column per
    #generator; the model indexes `variability[t, g]` by generator position, so
    #the table is rebuilt with exactly one column per generator in R_ID order.
    #Duplicate resource names are matched in order of occurrence (CSV.jl suffixes
    #repeated headers as name_1, name_2, ...); columns that match no generator are
    #ignored; a generator without a profile gets a constant 1.0 unless it is an
    #ED unit, whose output is capped by the profile, in which case it is an error.
    variability = align_profiles(
        DataFrame(CSV.File(joinpath(filepath, "generators_variability.csv"))),
        generators.Resource, generators.R_ID[generators.Commit .== 0], "generators_variability.csv")

    #Fuel - same data will be used for industrial park generators
    #read fuels data
    fuels = DataFrame(CSV.File(joinpath(filepath, "fuels_data.csv")));
    apply_fuel_overrides!(fuels, opts["fuel_overrides"])
    apply_fuel_multipliers!(fuels, opts["fuel_price_multiplier"], opts["carbon_price_usd_per_t"])
    for m in check_fuels(fuels)
        @warn "fuels_data.csv: $(m)"
    end

    #Lines
    #reading network data
    if isfile(joinpath(filepath, "network.csv"))
        lines = DataFrame(CSV.File(joinpath(filepath, "network.csv")));
        #fixed O&M costs for lines: v1 used the annualized reinforcement (investment) cost,
        #charged on every existing MW; v2 (existing_lines_kept) charges none
        lines.Line_Fixed_Cost_per_MW_yr = opts["existing_lines_kept"] ? zeros(Float64, nrow(lines)) :
            Float64.(lines.Line_Reinforcement_Cost_per_MWyr)
        #set of all lines
        L = convert(Array{Int64}, lines.r_id);
    else
        lines = DataFrame(
            r_id                       = Int[],
            path_name                  = String[],
            substation_path            = String[],
            Line_Reinforcement_Cost_per_MWyr = Float64[],
            Line_Max_Flow_MW           = Float64[],
            B                          = Float64[],
            distance_km                = Float64[],
        )
            L = Int[]  # empty line set
    end

    #calculating the associated variable costs for generators
    generators.Var_Cost = zeros(Float64, size(G,1))
    generators.CO2_Rate = zeros(Float64, size(G,1))
    generators.Start_Cost = zeros(Float64, size(G,1))
    generators.CO2_Per_Start = zeros(Float64, size(G,1))
    
    apply_heat_rate_overrides!(generators, opts["heat_rate_overrides"])
    for g in G
        # Variable cost ($/MWh) = variable O&M ($/MWh) + fuel cost ($/MMBtu) * heat rate (MMBtu/MWh)
        generators.Var_Cost[g] = generators.Var_OM_Cost_per_MWh[g] +
            fuels[fuels.Fuel.==generators.Fuel[g],:Cost_per_MMBtu][1]*generators.Heat_Rate_MMBTU_per_MWh[g]
        # CO2 emissions rate (tCO2/MWh) = fuel CO2 content (tCO2/MMBtu) * heat rate (MMBtu/MWh)
        generators.CO2_Rate[g] = fuels[fuels.Fuel.==generators.Fuel[g],:CO2_content_tons_per_MMBtu][1]*generators.Heat_Rate_MMBTU_per_MWh[g]
        # Start-up cost ($/start/MW) = start up O&M cost ($/start/MW) + fuel cost ($/MMBtu) * start up fuel use (MMBtu/start/MW) 
        generators.Start_Cost[g] = generators.Start_Cost_per_MW[g] +
            fuels[fuels.Fuel.==generators.Fuel[g],:Cost_per_MMBtu][1]*generators.Start_Fuel_MMBTU_per_MW[g]
        # Start-up CO2 emissions (tCO2/start/MW) = fuel CO2 content (tCO2/MMBtu) * start up fuel use (MMBtu/start/MW) 
        generators.CO2_Per_Start[g] = fuels[fuels.Fuel.==generators.Fuel[g],:CO2_content_tons_per_MMBtu][1]*generators.Start_Fuel_MMBTU_per_MW[g]
    end
    annualize_costs!(generators, opts)
    
    #INDUSTRIAL PARKS
    #Industrial Park Generators
    #reading industrial park generator data
    if isfile(joinpath(filepath, "ip_generators.csv"))
        ip_generators = DataFrame(CSV.File(joinpath(filepath, "ip_generators.csv")));

    else
        ip_generators = DataFrame(
            R_ID                        = Int[],
            Resource                    = String[],
            Zone                        = String[],
            Industrial_Park             = Int[],
            technology                  = String[],
            Existing_Cap_MW            = Float64[],
            Max_Cap_MW                  = Float64[],
            commodity                   = String[],
            plant_owner                 = String[],
            owner_parent_company        = String[],
            owner_home_country_flag     = String[],
            Fuel                        = String[],
            Heat_Rate_MMBTU_per_MWh     = Float64[],
            Var_OM_Cost_per_MWh         = Float64[],
            Start_Cost_per_MW           = Float64[],
            Start_Fuel_MMBTU_per_MW     = Float64[],
            Commit                      = Int[],
            New_Build                   = Int[],
            STOR                        = Int[]
        )
    end

    #ID for all industrial parks for easy reference
    IP = convert(Array{Int64}, unique(collect(skipmissing(ip_generators.Industrial_Park))));

    #industrial park generators set
    IP_G = ip_generators.R_ID;

    #Industrial Park Demand
    if isfile(joinpath(filepath, "ip_demand.csv"))
        ip_demand_input = DataFrame(CSV.File(joinpath(filepath, "ip_demand.csv")));
        #generate column symbols based on IP indices
        ip_demand_cols = [Symbol("demand_ip$i") for i in IP]
        ip_demand = select(ip_demand_input, ip_demand_cols...);

        #set of price responsive demand (non-served energy) segments
        IP_S = convert(Array{Int64}, collect(skipmissing(ip_demand_input.Demand_Segment)))

        IP_VOLL = ip_demand_input.Voll[1]
    
        #creating a data frame for nse segments
        nse_ip = DataFrame(Segment = IP_S, 
                    NSE_Cost = IP_VOLL.*collect(skipmissing(ip_demand_input.Cost_of_Demand_Curtailment_per_MW)),
                    NSE_Max = collect(skipmissing(ip_demand_input.Max_Demand_Curtailment)))
    else
        ip_demand = DataFrame(
            r_id = Int[]
        )

        nse_ip = DataFrame(
            Segment = Int[],
            NSE_Cost = Float64[],
            NSE_Max = Float64[]
        )

        IP_S = Int[]
        IP_VOLL = 0.0
    end

    if isfile(joinpath(filepath, "ip_demandheat.csv"))
        ip_heat_demand_input = DataFrame(CSV.File(joinpath(filepath, "ip_demandheat.csv")));
        # Generate column symbols based on IP indices
        ip_heat_demand_cols = [Symbol("demand_ip$i") for i in IP]
        ip_demandheat = select(ip_heat_demand_input, ip_heat_demand_cols...);
    else
        ip_demandheat = DataFrame(
            r_id = Int[]
        )
    end

    #IP Variability
    if isfile(joinpath(filepath, "ip_generators_variability.csv"))
        #read industrial park generator capacity factors by hour (same layout and
        #same positional indexing as generators_variability.csv)
        ip_variability = align_profiles(
            DataFrame(CSV.File(joinpath(filepath, "ip_generators_variability.csv"))),
            ip_generators.Resource, ip_generators.R_ID[ip_generators.Commit .== 0], "ip_generators_variability.csv")
    else
        ip_variability = DataFrame(
            r_id = Int[]
        )
    end

    #calculating the associated variable costs for industrial park generators
    ip_generators.Var_Cost = zeros(Float64, size(IP_G,1))
    ip_generators.CO2_Rate = zeros(Float64, size(IP_G,1))
    ip_generators.Start_Cost = zeros(Float64, size(IP_G,1))
    ip_generators.CO2_Per_Start = zeros(Float64, size(IP_G,1))

    apply_heat_rate_overrides!(ip_generators, opts["heat_rate_overrides"])
    for g in IP_G
        # Variable cost ($/MWh) = variable O&M ($/MWh) + fuel cost ($/MMBtu) * heat rate (MMBtu/MWh)
        ip_generators.Var_Cost[g] = ip_generators.Var_OM_Cost_per_MWh[g] +
            fuels[fuels.Fuel.==ip_generators.Fuel[g],:Cost_per_MMBtu][1]*ip_generators.Heat_Rate_MMBTU_per_MWh[g]
        # CO2 emissions rate (tCO2/MWh) = fuel CO2 content (tCO2/MMBtu) * heat rate (MMBtu/MWh)
        ip_generators.CO2_Rate[g] = fuels[fuels.Fuel.==ip_generators.Fuel[g],:CO2_content_tons_per_MMBtu][1]*ip_generators.Heat_Rate_MMBTU_per_MWh[g]
        # Start-up cost ($/start/MW) = start up O&M cost ($/start/MW) + fuel cost ($/MMBtu) * start up fuel use (MMBtu/start/MW) 
        ip_generators.Start_Cost[g] = ip_generators.Start_Cost_per_MW[g] +
            fuels[fuels.Fuel.==ip_generators.Fuel[g],:Cost_per_MMBtu][1]*ip_generators.Start_Fuel_MMBTU_per_MW[g]
        # Start-up CO2 emissions (tCO2/start/MW) = fuel CO2 content (tCO2/MMBtu) * start up fuel use (MMBtu/start/MW) 
        ip_generators.CO2_Per_Start[g] = fuels[fuels.Fuel.==ip_generators.Fuel[g],:CO2_content_tons_per_MMBtu][1]*ip_generators.Start_Fuel_MMBTU_per_MW[g]
    end
    annualize_costs!(ip_generators, opts)

    # A5: process heat. v1 used the electric heat rate for heat; v2 uses a boiler
    # (3.412 MMBtu/MWh-th / efficiency) unless the table gives
    # Heat_Rate_Heat_MMBTU_per_MWh. ip_heat_factor scales heat in the plant's
    # output limits so that capacity is a fuel-input limit (1.0 in v1).
    eff = Float64(opts["heat_boiler_efficiency"])
    n_ip = length(IP_G)
    ip_generators.Var_Cost_Heat   = zeros(Float64, n_ip)
    ip_generators.CO2_Rate_Heat   = zeros(Float64, n_ip)
    ip_generators.Heat_Rate_Heat  = zeros(Float64, n_ip)
    ip_heat_factor = ones(Float64, n_ip)
    for g in IP_G
        hr_e = Float64(ip_generators.Heat_Rate_MMBTU_per_MWh[g])
        hr_h = if "Heat_Rate_Heat_MMBTU_per_MWh" in names(ip_generators) && !ismissing(ip_generators.Heat_Rate_Heat_MMBTU_per_MWh[g])
            Float64(ip_generators.Heat_Rate_Heat_MMBTU_per_MWh[g])
        elseif eff > 0
            3.412 / eff
        else
            hr_e
        end
        fuel_row = fuels.Fuel .== ip_generators.Fuel[g]
        ip_generators.Heat_Rate_Heat[g] = hr_h
        ip_generators.Var_Cost_Heat[g] = ip_generators.Var_OM_Cost_per_MWh[g] + fuels[fuel_row, :Cost_per_MMBtu][1] * hr_h
        ip_generators.CO2_Rate_Heat[g] = fuels[fuel_row, :CO2_content_tons_per_MMBtu][1] * hr_h
        ip_heat_factor[g] = (eff > 0 && hr_e > 0) ? hr_h / hr_e : 1.0
    end

    # heat demand: per-park heat-to-power ratios (ip_heat_to_power.csv:
    # Industrial_Park, ratio) replace the file's profile; then a global scale
    if nrow(ip_demandheat) > 0 && !isempty(IP)
        for c in names(ip_demandheat)
            ip_demandheat[!, c] = Float64.(ip_demandheat[!, c])
        end
        if isfile(joinpath(filepath, "ip_heat_to_power.csv"))
            hp = DataFrame(CSV.File(joinpath(filepath, "ip_heat_to_power.csv")))
            for r in eachrow(hp)
                col = "demand_ip$(Int(r.Industrial_Park))"
                col in names(ip_demandheat) || continue
                ip_demandheat[!, col] = Float64(r.ratio) .* Float64.(ip_demand[!, col])
            end
        end
        scale = Float64(opts["heat_demand_scale"])
        if scale != 1.0
            for c in names(ip_demandheat)
                ip_demandheat[!, c] .*= scale
            end
        end
    end
    # sensitivity on park electricity demand (R3.3/R3.4: process energy as electricity)
    escale = Float64(opts["ip_electricity_scale"])
    if escale != 1.0 && nrow(ip_demand) > 0
        for c in names(ip_demand)
            ip_demand[!, c] = Float64.(ip_demand[!, c]) .* escale
        end
    end
    
    #SUBSET DEFINITIONS

    #subset of thermal generators that are subject to unit commitment constraints
    UC = intersect(generators.R_ID[generators.Commit.==1], G)
    
    #subset of generators that are not subject to unit commitment constraints
    ED = intersect(generators.R_ID[generators.Commit.==0], G)
    
    #subset of storage resources
    STOR = intersect(generators.R_ID[generators.STOR.>=1], G)
    
    #subset of variable renewable resources
    VRE = intersect(generators.R_ID[generators.VRE.==1], G)
    
    #subset of new build generators
    NEW = intersect(generators.R_ID[generators.New_Build.==1], G)
    
    #subset of existing generators
    OLD = intersect(generators.R_ID[.!(generators.New_Build.==1)], G)
    
    #subset of RPS qualifying resources
    #RPS = intersect(generators.R_ID[generators.RPS.==1], G);

    #subset of time steps that begin a sub period
    START = 1:hours_per_period:maximum(T)

    #subset of time periods that do not begin a sub period
    INTERIOR = setdiff(T, START)
    
    # Subset of all unit commitment generators
    UC_OLD = intersect(UC, OLD)
    
    # Subset of all new unit commitment generators
    UC_NEW = intersect(UC, NEW)
    
    # Subset of all oth2er old generators
    ED_OLD = intersect(ED, OLD)
    
    # Subset of all other new generators
    ED_NEW = intersect(ED, NEW);
    
    # Subset of all unit commitment generators
    UC_OLD = intersect(UC, OLD)
    
    # Subset of all new unit commitment generators
    UC_NEW = intersect(UC, NEW)
    
    # Subset of all other old generators
    ED_OLD = intersect(ED, OLD)
    
    # Subset of all other new generators
    ED_NEW = intersect(ED, NEW);

    # subset of IP generators that are subject to unit commitment constraints
    IP_UC = intersect(ip_generators.R_ID[ip_generators.Commit.==1], IP_G)

    # subset of IP generators that are not subject to unit commitment constraints
    IP_ED = intersect(ip_generators.R_ID[ip_generators.Commit.==0], IP_G)

    # subset of IP generators that are RE + storage
    IP_RE = intersect(ip_generators.R_ID[.!(ip_generators.Commit.==1)], IP_G)

    # subset of new IP generators
    IP_NEW = intersect(ip_generators.R_ID[ip_generators.New_Build.==1], IP_G)

    # subset of existing IP generators
    IP_OLD = intersect(ip_generators.R_ID[.!(ip_generators.New_Build.==1)], IP_G)

    #subset of all old IP UC generators
    IP_UC_OLD = intersect(IP_UC, IP_OLD)

    #subset of all new IP UC generators
    IP_UC_NEW = intersect(IP_UC, IP_NEW)

    #subset of all old IP ED generators
    IP_ED_OLD = intersect(IP_ED, IP_OLD)

    #subset of all new IP ED generators
    IP_ED_NEW = intersect(IP_ED, IP_NEW)

    #subset of all IP storage resources
    IP_STOR = intersect(ip_generators.R_ID[ip_generators.STOR.==1], IP_G)

    # A3 park -> zone; A4 connection distance and cost
    ip_zone, ip_multizone = isempty(IP) ? (Dict{Int,Int}(), Int[]) : park_zones(ip_generators, IP, Z, filepath)
    ip_conn_km, ip_conn_cost, conn_basis = connection_costs(ip_generators, IP, lines, opts; filepath = filepath)
    # inter-zone reinforcement sensitivity, applied after the connection cost basis
    lm = Float64(opts["line_cost_multiplier"])
    if lm != 1.0 && nrow(lines) > 0
        lines.Line_Reinforcement_Cost_per_MWyr = Float64.(lines.Line_Reinforcement_Cost_per_MWyr) .* lm
        lines.Line_Fixed_Cost_per_MW_yr = Float64.(lines.Line_Fixed_Cost_per_MW_yr) .* lm
    end

    # R3.7 captive units not yet built, treated as avoidable when requested
    pipeline_status = lowercase.(String.(opts["pipeline_statuses"]))
    IP_PIPELINE = if opts["pipeline_avoidable"] && "status" in names(ip_generators)
        [g for g in IP_UC_OLD if !ismissing(ip_generators.status[g]) &&
                                 lowercase(strip(String(ip_generators.status[g]))) in pipeline_status]
    else
        Int[]
    end
    # annualized capital of those units, charged on the capacity kept
    ip_pipeline_capex = Dict(g => Float64(ip_generators.Inv_Cost_Overnight_per_MW[g]) * ip_generators.CRF[g]
                             for g in IP_PIPELINE)


    return (
        generators = generators,
        demand = demand,
        variability = variability,
        lines = lines,
        nse = nse,
        hours_per_period = hours_per_period,
        sample_weight = sample_weight,
        ip_generators = ip_generators,
        ip_nse = nse_ip,
        ip_demand = ip_demand,
        ip_demandheat = ip_demandheat,
        ip_variability = ip_variability,
        G = G,
        S = S,
        P = P,
        W = W,
        T = T,
        T_red = T_red,
        Z = Z,
        L = L,
        UC = UC,
        ED = ED,
        STOR = STOR,
        VRE = VRE,
        NEW = NEW,
        OLD = OLD,
        START = START,
        INTERIOR = INTERIOR,
        UC_OLD = UC_OLD,
        UC_NEW = UC_NEW,
        ED_OLD = ED_OLD,
        ED_NEW = ED_NEW,
        IP_UC = IP_UC,
        IP_ED = IP_ED,
        IP_NEW = IP_NEW,
        IP_OLD = IP_OLD,
        IP_RE = IP_RE,
        IP = IP,
        IP_G = IP_G,
        IP_S = IP_S,
        IP_UC_OLD = IP_UC_OLD,
        IP_UC_NEW = IP_UC_NEW,
        IP_ED_OLD = IP_ED_OLD,
        IP_ED_NEW = IP_ED_NEW,
        IP_STOR = IP_STOR,
        ip_heat_factor = ip_heat_factor,
        ip_zone = ip_zone,
        ip_multizone = ip_multizone,
        ip_conn_km = ip_conn_km,
        ip_conn_cost = ip_conn_cost,
        conn_basis = conn_basis,
        IP_PIPELINE = IP_PIPELINE,
        ip_pipeline_capex = ip_pipeline_capex,
        opts = opts
        )
    
end