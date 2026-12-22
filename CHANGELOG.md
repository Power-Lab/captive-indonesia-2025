# Changelog

## v2.0 (round-1 revision, Nature Energy)

Corrections to the v1 formulation used in the first submission. Each has a config
switch (`functions/model_options.jl`), so its effect can be reported one at a time;
`"model_version": "v1"` switches them all off. Reviewer comment numbers in brackets.

### Corrected

- **Investment costs annualized** (not raised by reviewers). Input tables store
  overnight capital cost (e.g. solar 560,000 USD/MW) in `Inv_Cost_per_MWyr`, which
  v1 used as an annual cost. v2 multiplies by a capital recovery factor (default
  WACC 8%, technology lifetimes in `model_options.jl`; `Lifetime_yr` and `WACC`
  columns override). Overnight values are kept in `Inv_Cost_Overnight_per_MW(h)`.
  Transmission reinforcement costs (`Line_Reinforcement_Cost_per_MWyr`) are treated
  as already annual and are unchanged. Switch: `annualize_capex`.
- **Tariff kept out of system cost** [R3.12]. In coupled runs the grid generation
  serving park imports is already costed; v1 also added `ImportPrice × imports`.
  The tariff is now reported as a transfer (`Grid_Import_Costs`). Switch:
  `import_price_in_objective`.
- **Park imports drawn from the park's own zone** [R3.13]. v1 matched generator
  `R_ID`s against park IDs in the zonal balance, so parks drew from the wrong zone
  in every multi-zone island. Each park now has one zone (`ip_zones.csv`, else the
  zone with most of its existing captive capacity); `ip_zone_map.csv` lists them.
  Also fixed in the `Zone` column of `ip_import_results.csv`. Switch: `park_zone_map`.
- **Park-to-grid connection priced** [R3.8, R3.6]. Imports are bounded by a
  connection capacity per park, costed by distance to the nearest substation
  (`hubdist`) at the island's median annualized line cost per MW-km from
  `network.csv` (fallback 150 USD/MW-km-yr where there is none). Switches:
  `connection_cost`, `conn_cost_multiplier`, `conn_extra_km`,
  `conn_substation_usd_per_mw_yr` (default 0: **set a sourced value**).
- **Captive heat at a boiler heat rate** [R3.3]. v1 costed heat and its emissions
  at the electric heat rate (8.97 MMBtu/MWh). v2 uses 3.412 / efficiency (default
  85%, about 4.0 MMBtu/MWh-th), and limits plant output by fuel input, so a MWh of
  heat uses less capacity than a MWh of electricity. Heat demand can be set per
  park (`ip_heat_to_power.csv`) or scaled (`heat_demand_scale`). Switch:
  `heat_boiler_efficiency` (0 = v1).

- **Minimum down time enforced** (not raised by reviewers). `cDownTime` and
  `cIPDownTime` lacked the commitment term, so they limited how often a unit stops
  but let it restart in the next hour. Switch:
  `enforce_min_down_time`.
- **Start-up CO2 scaled by unit size** (not raised by reviewers). `CO2_Per_Start` is
  tCO2 per MW started, but was counted once per start whatever the unit size, which
  understated start-up emissions. Affects the CO2 totals and the CO2 caps, not fuel
  cost. Switch: `start_co2_per_mw`.

- **Storage could dump energy** (not raised by reviewers). Battery power capacity
  costs nothing in the inputs (`Inv_Cost_per_MWyr` = 0, fixed O&M per MW = 0) and
  had no link to energy capacity, so a battery with 0 MWh could charge and
  discharge in the same hour (at 0.92 × 0.92) and waste surplus coal output that
  ramp limits would otherwise prevent. In a one-day Sulawesi check of v1, S3 used
  this to retire 5.7 GW of captive coal (S1: 0.5 GW) with no renewables built.
  v2 limits power to energy / `storage_min_duration_h` (default 1 h) and keeps
  charge + discharge within power capacity, for grid and park storage. Switch:
  `storage_min_duration_h` (0 = v1).

### Added

- Scenario `gridaccess` (S3b) [R2.6]: parks plan against the tariff, then the grid
  is planned to serve their import schedules.
- `pipeline_avoidable` [R3.7]: pre-permit, announced and planning captive coal
  carries its annualized capital, so leaving it unbuilt saves that cost.
- `fuel_overrides` and plausibility warnings for fuel prices and emission factors.
  The 2035 inputs trigger warnings for diesel (0.5659 USD/MMBtu, 0.0337
  tCO2/MMBtu). Grid coal (1.423 USD/MMBtu) is within the plausible range but
  differs from the SI table (2.6922). Data files are not changed here: confirm the
  right values, then fix the files or use `fuel_overrides`.
- `ip_battery_max_mwh` exposes the 208 MWh cap on new park batteries that v1
  hard-coded.
- Outputs: annual (weighted) generation and import columns, `ip_zone_map.csv`,
  `ip_validation.csv` (captive electricity, heat and CO2 by park) [R3.4],
  connection and pipeline cost components, model options in `run_info.json`.
- `ip_storage_results.csv` was written empty in v1 (a broadcasting error caught
  by a try/catch); fixed.
- Sensitivity options: `carbon_price_usd_per_t`, `fuel_price_multiplier`,
  `capex_multiplier`, `line_cost_multiplier`, `ip_electricity_scale`.
- `reserve_margin` (with `capacity_credit`, `storage_credit_hours`): grid-side
  planning reserve margin; grid firm capacity covers (1 + margin) x (grid load +
  park imports) every hour. Parks carry no margin and cannot export.
- `heat_rate_overrides`: the inputs give grid biomass and biogas a heat rate of 0
  (free fuel), which made them the cheapest firm supply once capital was
  annualized. Smoke tests use 12.6 MMBtu/MWh (placeholder; source it).
- S3b (`gridaccess`) now keeps planning fragmented: the grid plans without
  captive load (step 0), parks buy at the tariff only what that fixed grid can
  spare after its own load and reserve margin (step 1), and system cost is taken
  with grid capacity still frozen (step 2). Before, step 2 let the grid replan
  for the parks' imports.
- Park connection cost from citra-site: straight-line km to the nearest PLN
  substation of 150 kV and above (`ip_connection.csv`, built by
  `scripts/build_ip_connection.py`) at the RUPTL 2025-2034 average of about
  US$0.5 m per km of line and substations, over an assumed 200 MW line rating,
  annualized (about 210 USD/MW-km-yr at 8%, 40 years). No cap on connection
  capacity. Parks whose only route is a sea crossing (Obi Island in North
  Maluku; one Sumatera park) cannot connect (`conn_sea_crossing`).
- `scripts/smoke_suite.jl`: smoke-scale production and sensitivity runs (one or
  a few sampled days, LP).
- `test/runtests.jl`: one-day Sulawesi LP checks of the corrections and scenario
  ordering.

- Dispatch-only mode (`run_model.jl --dispatch-from results/<run>`,
  `functions/dispatch.jl`): operates the capacities of a finished run over 8,760
  chronological hours built from the 8 representative weeks.
- `test_case/run_fast_test.jl`: HiGHS test with unit commitment relaxed (full-size
  Maluku, and a small North Maluku case with industrial parks followed by its
  8,760-hour dispatch). `Dockerfile` with the pinned environment.
- `highs_method` and `inputs_dir` config keys.

### Removed

- The experimental Benders decomposition (`functions/benders_decomposition.jl`).
  No run used it, and it lacked several v2.0 corrections.

### Known limitations (not changed)

- `test_case/maluku/expected_results/` predates v2.0 and must be regenerated with
  Gurobi; the exact Maluku test cannot pass until then.
- Minimum up and down times span one hour more than the input value (25 h for 24),
  because the sums in the constraints include both ends.

- No operating-reserve constraint [R2.5]; text should not claim shared reserves.
- `mipgap` default stays 1%; report the achieved gap of every run.
- Heat can still be supplied only by captive coal units.
