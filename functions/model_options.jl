# model_options.jl
#
# Settings introduced in v2.0 (round-1 revision). Every correction can be
# switched off one at a time, so that the effect of each fix on the results can
# be reported (Supplementary "effect of code corrections" table).
#
# A config may set any key below at the top level, e.g.
#   { ..., "wacc": 0.10, "conn_cost_multiplier": 2.0 }
# "model_version": "v1" switches every correction off and reproduces the
# published (v1) formulation; individual keys still override it.

"Capital recovery factor: annual payment per unit of overnight cost."
crf(r::Real, n::Real) = r == 0 ? 1 / n : r * (1 + r)^n / ((1 + r)^n - 1)

const V2_DEFAULTS = Dict{String,Any}(
    # A1  annualize overnight investment costs with a capital recovery factor
    "annualize_capex"            => true,
    "wacc"                       => 0.08,   # common real WACC
    "re_wacc_premium"            => 0.0,    # added to wacc for RE and storage only
    # A2  the grid tariff is a transfer: keep it out of the system cost
    "import_price_in_objective"  => false,
    # A3  map each park to one zone (park-zone table) instead of R_ID matching
    "park_zone_map"              => true,
    # A4  price the park-to-grid connection (capacity variable, cost by distance)
    "connection_cost"            => true,
    # annualized USD per MW per km per year; `nothing` = median of the island's
    # network.csv (Line_Reinforcement_Cost_per_MWyr / distance_km), else the
    # fallback below (median over the 2035 network files: Sulawesi 112,
    # Kalimantan 125, Sumatera 151, Jawa-Bali 203 USD/MW-km-yr)
    "conn_cost_usd_per_mw_km_yr" => nothing,  # set to override everything below
    # default basis: RUPTL 2025-2034 average of about US$0.5 m per km of new line
    # and substations (as used by citra-site), over an assumed 150 kV line rating
    "conn_cost_usd_per_km"       => 500_000.0,
    "conn_line_mw"               => 200.0,    # assumption: MW carried per km-priced line
    "conn_lifetime_yr"           => 40.0,
    "conn_sea_crossing"          => "exclude",  # or a distance multiplier, e.g. 3.0
    "conn_cost_fallback_usd_per_mw_km_yr" => 150.0,
    "conn_substation_usd_per_mw_yr" => 0.0,  # TODO source a substation cost
    "conn_cost_multiplier"       => 1.0,
    "conn_extra_km"              => 0.0,
    # A5  captive process heat at a boiler efficiency (0 = v1: electric heat rate)
    "heat_boiler_efficiency"     => 0.85,
    "heat_demand_scale"          => 1.0,    # sensitivity on heat demand
    # A6  fuel overrides, e.g. {"coal": {"Cost_per_MMBtu": 2.6922}}
    "fuel_overrides"             => Dict{String,Any}(),
    # R3.7 pre-permit / announced / planning captive coal treated as avoidable
    "pipeline_avoidable"         => false,
    "pipeline_statuses"          => ["prepermit", "pre-permit", "announced", "planning"],
    # storage: power capacity limited to energy capacity / minimum duration, and
    # charge + discharge within power capacity. v1 had neither, and battery power
    # capacity costs nothing in the inputs, so a battery with no energy could
    # charge and discharge in the same hour and waste surplus coal output.
    "storage_min_duration_h"     => 1.0,      # 0 = v1
    # cap on new battery energy at each park (MWh); v1 hard-coded 208
    "ip_battery_max_mwh"         => 208.0,
    # S3b (scenario "gridaccess"): tariff parks pay PLN, USD/MWh
    "tariff_usd_per_mwh"         => nothing,  # nothing = the scenario's ImportPrice
    # sensitivities
    "carbon_price_usd_per_t"     => 0.0,      # added to fuel cost by CO2 content; payments are in system cost
    "fuel_price_multiplier"      => Dict{String,Any}(),  # fuel name => multiplier, e.g. {"coal": 1.3}
    "capex_multiplier"           => Dict{String,Any}(),  # technology, "re" or "storage" => multiplier on overnight capex
    "line_cost_multiplier"       => 1.0,      # inter-zone reinforcement cost (not park connections)
    "ip_electricity_scale"       => 1.0,      # multiplies park electricity demand
    # technology => heat rate (MMBtu/MWh) where the input table has 0 or missing,
    # e.g. {"biomass": 12.6}; v1/v2 inputs give biomass and biogas a heat rate of 0
    "heat_rate_overrides"        => Dict{String,Any}(),
    # planning reserve margin on the grid side: grid firm capacity >= (1 + margin)
    # x (grid load + park imports) in every hour; no park-side requirement (0 = off)
    "reserve_margin"             => 0.0,
    "capacity_credit"            => Dict{String,Any}("solar" => 0.0, "wind" => 0.1,
                                        "hydropower" => 0.5, "hydropower_mini" => 0.5),  # others 1.0
    "storage_credit_hours"       => 4.0,      # storage counts min(power, energy / hours)
    # A6  existing inter-zone lines: v1 charged every existing MW the annualized
    # reinforcement cost each year (and new MW twice) while retirement was free, so
    # the model retired 84-98 % of existing inter-zone capacity on Jawa-Bali,
    # Kalimantan, Sulawesi and Sumatera. v2: no annual charge on line capacity
    # (no line O&M rate is documented for these inputs) and existing lines are kept.
    "existing_lines_kept"        => true,
    # A7  sort the zone set: v1 took zones in generators.csv order and then indexed the
    # demand columns (selected in that order) by zone number, which moved demand between
    # zones wherever the file order is not 1..n (Jawa-Bali: 1,2,3,4,6,7,5)
    "zones_sorted"               => true,
    # A8  minimum down time: a unit that stopped must stay off. v1 limited how often a
    # unit stops but let it restart in the next hour (no commitment term)
    "enforce_min_down_time"      => true,
    # A9  start-up CO2 scaled by unit size: CO2_Per_Start is tCO2 per MW started, and
    # v1 counted it once per start whatever the size of the unit
    "start_co2_per_mw"           => true,
    # LP algorithm HiGHS uses in relax_uc runs: "choose" (its default), "simplex", "ipm", "pdlp"
    "highs_method"               => "choose",
)

const V1_OVERRIDES = Dict{String,Any}(
    "annualize_capex"           => false,
    "import_price_in_objective" => true,
    "park_zone_map"             => false,
    "connection_cost"           => false,
    "heat_boiler_efficiency"    => 0.0,
    "storage_min_duration_h"    => 0.0,
    "existing_lines_kept"       => false,
    "zones_sorted"              => false,
    "enforce_min_down_time"     => false,
    "start_co2_per_mw"          => false,
)

function resolve_options(cfg::AbstractDict)
    opts = copy(V2_DEFAULTS)
    version = lowercase(String(get(cfg, "model_version", "v2")))
    version in ("v1", "v2") || error("config key model_version must be \"v1\" or \"v2\", got $(version)")
    version == "v1" && merge!(opts, V1_OVERRIDES)
    for (k, v) in cfg
        haskey(opts, k) ? (opts[k] = v) : nothing
    end
    opts["model_version"] = version
    w = Float64(opts["wacc"]); p = Float64(opts["re_wacc_premium"])
    0 <= w < 1 || error("wacc must be in [0, 1), got $(w)")
    0 <= w + p < 1 || error("wacc + re_wacc_premium must be in [0, 1), got $(w + p)")
    e = Float64(opts["heat_boiler_efficiency"])
    0 <= e <= 1 || error("heat_boiler_efficiency must be in [0, 1] (0 = v1 electric heat rate), got $(e)")
    Float64(opts["conn_cost_multiplier"]) >= 0 || error("conn_cost_multiplier must be >= 0")
    Float64(opts["heat_demand_scale"]) >= 0 || error("heat_demand_scale must be >= 0")
    return opts
end

"tCO2 per start of a unit of `size_mw`, from its per-MW start-up emissions."
start_co2(opts, per_mw, size_mw) = opts["start_co2_per_mw"] ? per_mw * size_mw : per_mw

resolve_options() = resolve_options(Dict{String,Any}())

# Economic lifetimes (years) used to annualize overnight costs when the input
# table has no Lifetime_yr column. Sources to cite in the SI: [TODO].
const DEFAULT_LIFETIME_YR = Dict(
    "solar" => 25, "wind" => 25, "battery" => 15, "geothermal" => 30,
    "coal" => 30, "coal_captive" => 30, "gas" => 30, "ccgt" => 30, "diesel" => 20,
    "hydropower" => 40, "hydropower_mini" => 40, "biomass" => 25, "biogas" => 20,
    "trash" => 25,
)
lifetime_for(tech) = get(DEFAULT_LIFETIME_YR, lowercase(strip(String(tech))), 25)

# Plausible ranges for fuel inputs (USD/MMBtu, tCO2/MMBtu); outside -> warning.
const FUEL_RANGES = Dict(
    "coal"         => ((1.0, 6.0),  (0.085, 0.105)),
    "coal_captive" => ((1.0, 8.0),  (0.085, 0.105)),
    "gas"          => ((2.0, 20.0), (0.050, 0.056)),
    "diesel"       => ((8.0, 40.0), (0.070, 0.078)),
    "biomass"      => ((0.5, 15.0), (0.0, 0.12)),
    "biogas"       => ((0.5, 15.0), (0.0, 0.06)),
)

function check_fuels(fuels::DataFrame)
    msgs = String[]
    for r in eachrow(fuels)
        ismissing(r.Fuel) && continue
        f = lowercase(strip(String(r.Fuel)))
        haskey(FUEL_RANGES, f) || continue
        (clo, chi), (elo, ehi) = FUEL_RANGES[f]
        c = Float64(r.Cost_per_MMBtu); e = Float64(r.CO2_content_tons_per_MMBtu)
        clo <= c <= chi || push!(msgs, "$(f): Cost_per_MMBtu = $(c) outside [$(clo), $(chi)]")
        elo <= e <= ehi || push!(msgs, "$(f): CO2_content_tons_per_MMBtu = $(e) outside [$(elo), $(ehi)]")
    end
    return msgs
end

function apply_fuel_multipliers!(fuels::DataFrame, mult, carbon_price)
    fuels.Cost_per_MMBtu = Float64.(coalesce.(fuels.Cost_per_MMBtu, 0.0))
    for (fuel, m) in mult
        rows = findall(x -> !ismissing(x) && String(x) == String(fuel), fuels.Fuel)
        isempty(rows) && error("fuel_price_multiplier: fuel $(fuel) not in fuels_data.csv")
        fuels.Cost_per_MMBtu[rows] .*= Float64(m)
    end
    cp = Float64(carbon_price)
    cp == 0 || (fuels.Cost_per_MMBtu .+= cp .* Float64.(coalesce.(fuels.CO2_content_tons_per_MMBtu, 0.0)))
    return fuels
end

function apply_fuel_overrides!(fuels::DataFrame, overrides)
    isempty(overrides) && return fuels
    for (fuel, cols) in overrides
        rows = findall(x -> !ismissing(x) && String(x) == String(fuel), fuels.Fuel)
        isempty(rows) && error("fuel_overrides: fuel $(fuel) not in fuels_data.csv")
        for (col, val) in cols
            c = String(col)
            c in names(fuels) || error("fuel_overrides: no column $(c) in fuels_data.csv")
            fuels[!, c] = Float64.(coalesce.(fuels[!, c], 0.0))
            fuels[rows, c] .= Float64(val)
        end
    end
    return fuels
end
