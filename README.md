# Captive Indonesia Capacity Expansion Model

[![maluku-test-case](https://github.com/Power-Lab/captive-indonesia-2025/actions/workflows/test-case.yml/badge.svg)](https://github.com/Power-Lab/captive-indonesia-2025/actions/workflows/test-case.yml)
[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.21911294.svg)](https://doi.org/10.5281/zenodo.21911294)

An **open-source capacity expansion and unit-commitment model** for Indonesia's island power systems and their captive (industrial-park) generation. For each island and planning year the model co-optimises **generation and storage investments** with **hourly dispatch** over representative weeks, under policy scenarios that switch grid access for industrial parks, on-site captive generation, coal restrictions, import prices, and CO₂ and renewable-share constraints.

The model is written in **Julia** with [JuMP](https://jump.dev/) and runs end-to-end on the open-source **HiGHS** solver. **Gurobi** is optional; it is the solver the published results were produced with. Two small Python scripts generate batches of runs for a laptop or a SLURM cluster.

---

## Reproducing the results

| Set | Where it runs | Solver |
|-----|---------------|--------|
| **Fast test**: small captive case, its 8,760-hour dispatch, and Maluku with unit commitment relaxed | laptop, about 11 minutes | HiGHS, no licence |
| **Exact Maluku 2030** (`base`, `reference`): 214k binaries, 0.8M constraints | laptop, minutes with Gurobi, hours with HiGHS | Gurobi or HiGHS |
| **Full study**: 8 islands × 6 scenarios × 2 cases, 96 jobs per year for 2030 and 2035 | HPC cluster, hours to days per large island | Gurobi |

All inputs and the scenario files that define the study are in this repository; see [Batch runs](#batch-runs) for the full study. Its outputs are not archived here.

### Fast test

With [Julia](https://julialang.org/downloads/) 1.12:

```bash
julia bootstrap.jl                                 # once: installs the pinned packages
julia --project=. test_case/run_fast_test.jl
```

or with Docker and nothing else installed:

```bash
docker run --rm $(docker build -q .)
```

The last line is `FAST_TEST_PASSED` or `FAST_TEST_FAILED`. Each step is compared with reference outputs made with the same settings:

| Step | What it covers |
|------|----------------|
| Captive case | Industrial parks in North Maluku, 2 sampled days: captive coal, process heat, on-site solar and batteries, grid imports |
| Dispatch of the captive case | 8,760 consecutive hours at the capacities just built |
| Maluku, relaxed | The full-size Maluku case (8 weeks), without parks |

Unit commitment is relaxed, so these are linear programs that check the code runs and reproduces its numbers. A relaxed cost is a lower bound on the cost of the published model.

### Exact Maluku test

```bash
julia --project=. test_case/run_maluku_test.jl --solver gurobi   # a few minutes, licence needed
julia --project=. test_case/run_maluku_test.jl                   # HiGHS: root relaxation unfinished after 75 minutes
```

| Metric | Reference plan (Gurobi, 1 % MIP gap) | Tolerance |
|--------|------:|------|
| Total system cost (million USD/yr) | 48.5 | 2 % relative |
| CO₂ emissions (tCO₂/yr) | 850,342 | 5 % relative |
| Grid renewable share | 2.6 % | 3 percentage points |
| Non-served energy (share of demand) | 0.34 % | 0.1 percentage points |

The reference plan was solved before v2.0. The cost above is that plan re-costed with v2.0 capital annualisation; the stored file `test_case/maluku/expected_results/cost_results.csv` still has the original 88.01. Until the reference is solved again with v2.0, this test reports a failure on cost, and the v2.0 optimum may differ from the plan above.

---

## Repository structure

| Path | Description |
|------|-------------|
| `run_model.jl` | Entry point. Reads a `config.json`, validates it, solves one scenario and writes the result CSVs plus `run_info.json`. |
| `functions/` | Julia model code: `input_data.jl` (CSV inputs to sets and parameters), `solver.jl` (HiGHS/Gurobi selection), `optimizer.jl` (the MILP: `capacity_expansion`), `result_extraction_function.jl` (result CSVs), `preflight.jl` (CLI, config and input checks), `function_compiler.jl` (ties them together), `dispatch.jl` (dispatch-only mode). |
| `data_indonesia/<year>/<island>/` | Inputs for 2030 and 2035 for sumatera, jawa_bali, kalimantan, sulawesi, north_maluku, maluku, papua, nusa_tenggara: `generators.csv`, `demand.csv`, `generators_variability.csv`, `fuels_data.csv`, plus `network.csv`/`zones.csv` for multi-zone islands and `ip_*.csv` for industrial parks. `industrial_park_datasheet_sample.xlsx` documents the industrial-park data collection template. |
| `Dockerfile` | Container image with the pinned environment; its default command is the fast test. |
| `test_case/` | The captive and Maluku test cases (configs, reference outputs) and the scripts that run them. |
| `scripts/` | `summarize_results.jl` (headline metrics and capacity/generation by technology for any results folder) and `compare_results.jl` (tolerance-based comparison of two results folders). |
| `scenario_*.yml` | Run sets: islands, years, scenarios, clean cases, CO₂ limits and the solver. `scenario_maluku_test.yml` is the single test job; `scenario_2030_example.yml` is the 2030 study set (96 jobs), and adding `"2035"` to its `years` gives the 2035 set. |
| `generate_jobs_local.py`, `generate_jobs.py`, `submit_template.sb` | Batch runners: one `config.json` per island/year/scenario/case, run sequentially on a laptop or submitted to SLURM. |
| `Project.toml`, `Manifest.toml`, `bootstrap.jl` | Pinned Julia environment and its installer. |

---

## Installation

- **Julia 1.12**, then `julia bootstrap.jl` from the repository root. It installs the package versions in `Manifest.toml` and checks HiGHS.
- **Python**, only for the batch generators: `pip install -r requirements.txt`.
- **Gurobi**, optional: install a licence and pass `--solver gurobi`, or set `"solver": "gurobi"` in the config. The published results used Gurobi with a 1 % MIP gap, `Crossover = 0` and a 3-day time limit, which `functions/solver.jl` applies.

---

## Running the model

### One job

A job is described by a `config.json`:

```json
{
  "island": "maluku",
  "year": "2030",
  "scenario": "base",
  "clean": "reference",
  "CO235reduction": false,
  "BAUCO2emissions": 0.0,
  "CO2_limit": 5820000,
  "solver": "highs"
}
```

```bash
julia --project=. run_model.jl --config test_case/maluku/config.json
julia --project=. run_model.jl --config my_job/config.json --solver gurobi
julia --project=. run_model.jl --config my_job/config.json --preflight-only   # validate config, inputs and solver only
```

Required keys: `island`, `year`, `scenario`, `clean`, `CO235reduction`, `BAUCO2emissions`, `CO2_limit`. Optional keys:

| Key | Default | Meaning |
|-----|---------|---------|
| `solver` | `"highs"` | `"highs"` (open source) or `"gurobi"`; `--solver` on the command line overrides it |
| `mipgap` | `0.01` | relative MIP gap |
| `relax_uc` | `false` | LP-relax the unit-commitment binaries. A lower bound on cost, not the published model; with HiGHS set `highs_method` too |
| `highs_method` | `"choose"` | LP algorithm HiGHS uses in `relax_uc` runs: `"choose"`, `"simplex"`, `"ipm"` (much faster on full-size cases) or `"pdlp"` |
| `inputs_dir` | none | input folder relative to the repository root, instead of `data_indonesia/<year>/<island>` |
| `time_limit` | `259200` | solver wall-clock limit in seconds (3 days). On expiry the best incumbent is written and `run_info.json` records the achieved gap |
| `RE_limit` | `0.34` | minimum grid renewable energy share enforced in `clean` runs |
| `run_tag` | `""` | suffix for the results folder, for runs that differ only in config keys |

Results go to `results/<scenario>_<island>_<year>_<clean>[__<run_tag>]/` under the repository root (`results/` is git-ignored). Summarise any results folder with:

```bash
julia --project=. scripts/summarize_results.jl results/base_maluku_2030_reference
```

and compare two folders with:

```bash
julia --project=. scripts/compare_results.jl results/<run> test_case/maluku/expected_results
```

### Dispatch only: 8,760 hours at the capacities of a finished run

```bash
julia --project=. run_model.jl --dispatch-from results/captive_sulawesi_2035_reference
julia --project=. run_model.jl --dispatch-from results/<run> --config overrides.json
```

This reads the capacities (generation, storage, lines, park connections) and the config from the results folder, makes no investment, and operates them hour by hour through one year. Keys in `overrides.json` replace those of the source run, for example `{"fuel_price_multiplier": {"coal": 1.3}}`. Results go to `results/<run>__dispatch/`.

**The year.** The 8 representative weeks are copied to 52 weeks and day 365 repeats the first day of the last week. Demand, heat demand and renewable profiles are all copied together. By default each week is copied as often as its weight in `demand.csv` says (12, 3, 1, 15, 9, 5, 2 and 5 times, which is exactly 52), placed in the order of the calendar weeks they were sampled from, so annual totals are comparable with the source run. `"dispatch_year": "cycle"` repeats weeks 1 to 8 in turn instead. Park electricity and heat demand is identical in all 8 weeks of every input file, so a park supplied only by captive coal repeats the same week all year; differences between weeks come from renewables and grid imports.

**Operation.** The constraints are those of the expansion model. The difference is that the year is chronological: commitment, output, up and down times and storage carry over from day to day and week to week. The year is solved as a rolling horizon, and parks with no grid connection are solved one by one. Annual CO₂ caps and the renewable-share floor cannot be imposed this way; they are checked afterwards and a breach raises a warning.

| Key | Default | Meaning |
|-----|---------|---------|
| `dispatch_year` | `"weights"` | `"weights"` or `"cycle"`, see above |
| `dispatch_scope` | `"auto"` | `"captive"`: parks only (imports, if allowed, at the tariff); `"system"`: parks and grid; `"auto"`: `system` if parks may import, else `captive` |
| `dispatch_window_h`, `dispatch_lookahead_h` | 24, 24 | Hours kept from each solve, and further hours it sees. |
| `dispatch_window_time_limit` | 600 | Seconds per solve. A warning reports windows that stop here |

| Output | Content |
|--------|---------|
| `captive_coal_hourly.csv` | Each captive coal unit and hour: electricity, heat, load, online, start, shut |
| `captive_coal_annual.csv` | Each unit: energy, capacity factor, hours online, hours at minimum load, starts, fuel, CO₂, cost |
| `park_dispatch_hourly.csv` | Each park and hour: demand, supply by source, battery, imports, unserved energy |
| `grid_dispatch_hourly.csv`, `grid_generator_annual.csv` | Grid by zone and technology, and by generator (`system` scope only) |
| `dispatch_summary.csv` | Annual totals next to those of the source run |
| `dispatch_calendar.csv` | Which representative week each week copies |

`relax_uc` is taken from the source run. Capacities from a relaxed run can leave some demand unserved when dispatched with exact commitment (`"relax_uc": false`), because the relaxed run may keep fractions of units that cannot run below their minimum load.

### Batch runs

A scenario YAML lists `islands`, `years`, `scenarios`, `cleans`, per-island baseline emissions (`island_params`) and per-year CO₂ caps (`co2_limits`), plus the optional config keys above.

Locally, in sequence, with the pinned environment:

```bash
python generate_jobs_local.py --scenarios-file scenario_maluku_test.yml
python generate_jobs_local.py --scenarios-file scenario_2030_example.yml --solver gurobi
```

On a SLURM cluster (edit the resource, module and licence lines in `submit_template.sb` first):

```bash
python generate_jobs.py --scenarios-file scenario_2030_example.yml --submit-script submit_template.sb          # prepare jobs/
python generate_jobs.py --scenarios-file scenario_2030_example.yml --submit-script submit_template.sb --submit # and sbatch them
```

---

## Scenarios

The `scenario` name sets four model switches (defined once, in `functions/preflight.jl`):

| Scenario | Industrial parks may import from the grid | On-site captive generation may be built | Import price (USD/MWh) | Coal excluded at industrial parks |
|----------|:---:|:---:|---:|:---:|
| `base` | no | no | 59 | no |
| `grid` | yes | no | 59 | no |
| `captive` | no | yes | 59 | no |
| `gridcaptive` | yes | yes | 59 | no |
| `gridaccess` (S3b) | yes, at the tariff, without joint planning | yes | 59 (paid, not a system cost) | no |
| `highimportprice` | yes | yes | 59 × 1.21 | no |
| `nocoal` | yes | no | 59 | yes |

The `clean` flag is `reference` (no policy constraints), `clean` (grid CO₂ emissions capped at `CO2_limit` and grid renewable share at least `RE_limit`) or `refloor` (the renewable share only). For 2035 `clean` runs the job generators additionally set `CO235reduction`, which caps industrial-park emissions at 65 % of the island's baseline `BAUCO2emissions`.

`gridaccess` solves three times: the grid plans without captive load; each park then plans its own supply, buying from PLN at the tariff what that grid can spare; and the system is costed with the grid's capacity and the parks' imports fixed. Its system cost excludes the tariff, which is a transfer. It always costs at least as much as `gridcaptive`, which plans parks and grid together.

### Model version and corrections (v2.0)

Version 2.0 corrects the v1 formulation used in the first submission (see `CHANGELOG.md`). Every correction has a config switch in `functions/model_options.jl`, so its effect can be measured one at a time. `"model_version": "v1"` in a config switches them all off and reproduces the v1 formulation; any key set next to it overrides that. The main keys:

| Key | Default | What it does |
|-----|---------|--------------|
| `annualize_capex`, `wacc`, `re_wacc_premium` | true, 0.08, 0 | Annualize overnight capital with a capital recovery factor (lifetimes in `model_options.jl`, or a `Lifetime_yr` / `WACC` column) |
| `import_price_in_objective` | false | v1 added the tariff to system cost on top of the grid generation serving imports |
| `park_zone_map` | true | One zone per park (from `ip_zones.csv` if present, else the zone with most of the park's captive capacity) |
| `connection_cost`, `conn_cost_multiplier`, `conn_extra_km`, `conn_substation_usd_per_mw_yr` | true, 1, 0, 0 | Park-to-grid connection capacity, priced by distance to the nearest substation at about US$0.5 million per km (RUPTL 2025-2034 average), over a 200 MW line |
| `heat_boiler_efficiency`, `heat_demand_scale` | 0.85, 1 | Captive heat costed at a boiler heat rate; scales heat demand. `ip_heat_to_power.csv` (`Industrial_Park,ratio`) sets heat demand per park as a multiple of its electricity demand |
| `fuel_overrides` | none | e.g. `{"coal": {"Cost_per_MMBtu": 2.6922}}`; implausible fuel inputs raise a warning |
| `pipeline_avoidable` | false | Pre-permit, announced and planning captive coal is charged its annualized capital, so not building it saves that cost |
| `storage_min_duration_h` | 1 | Storage power capacity at most energy / duration, and charge + discharge within power capacity (v1: neither, which let batteries dump energy) |
| `enforce_min_down_time` | true | A unit that stops stays off for its minimum down time. v1 only limited how often a unit stops, so it could restart in the next hour |
| `start_co2_per_mw` | true | Start-up CO₂ scales with unit size. v1 counted the per-MW value once per start whatever the size |
| `ip_battery_max_mwh` | 208 | Cap on new battery energy per park (hard-coded in v1) |
| `tariff_usd_per_mwh` | scenario's | Tariff parks pay PLN |

Tests: `julia --project=. test/runtests.jl` solves a one-day Sulawesi case as an LP and checks the corrections and the dispatch mode, including that dispatch reproduces the expansion model's operating cost at its capacities.

Scenarios with captive generation need the `ip_*.csv` inputs for the island; `maluku` has none, so its captive scenarios run with an empty industrial-park layer.

---

## Outputs

Every run writes these CSVs to its results folder:

| File | Content |
|------|---------|
| `generator_results.csv` | Per grid generator: capacity before and after optimisation, generation and shares. `Start_MW` is the `Existing_Cap_MW` input: existing capacity for existing units, but for new-build candidates (`New_Build = 1`) only the nominal unit size used in the commitment constraints, not the build limit (`Max_Cap_MW` in `generators.csv`). |
| `storage_results.csv`, `transmission_results.csv` | Grid storage energy capacity (MWh) and transmission capacity (MW), before and after. |
| `nse_results.csv` | Non-served energy by demand segment and zone. |
| `cost_results.csv` | Annual system cost in million USD/yr: total and its fixed, variable, start-up, import and non-served-energy components. |
| `clean_energy_results.csv` | Annual CO₂ emissions (grid, industrial parks, total) and the grid renewable share. |
| `ip_*.csv` | Industrial-park generators, heat, imports, storage and non-served energy (headers only when the island has no industrial-park data). |
| `ip_zone_map.csv` | Zone, connection distance and connection cost of each park. |
| `ip_validation.csv` | Annual captive electricity, heat, CO₂ and grid imports by park, with a total row, for comparison with independent estimates. |
| `gridaccess_step1.json` | `gridaccess` only: the parks' plan against the tariff (objective, tariff payments, imports). |
| `run_info.json` | How the run was produced: model version and options, the effective config, solver library and Julia-package versions, Julia version, git commit and whether the tree had uncommitted changes, termination status, objective, achieved MIP gap, solver and wall time. |
| `summary_by_technology.csv` | Written by `scripts/summarize_results.jl`: capacity and generation aggregated by technology. |

Costs and emissions are annual values (hours are weighted by the representative-period weights in `demand.csv`). The `GWh` columns are sums over the sampled hours (8 representative weeks, 1,344 hours) and are not annualised; the `Percent_GWh` shares are unaffected. The `Annual_*` columns added in v2.0 are annual (weighted) values. In `cost_results.csv`, `Grid_Import_Costs` is what parks pay PLN; `Grid_Import_In_Total` says whether it is part of `Total_Costs` (false in v2.0 except `gridaccess` step 1).

---

## Model overview

`functions/optimizer.jl` builds one mixed-integer linear program per job:

- **Investment decisions**: continuous new-build and retirement capacity for every grid and industrial-park generator, storage energy capacity, and transmission reinforcement (multi-zone islands), bounded by the `Max_Cap_MW` potentials in the inputs.
- **Operation**: hourly dispatch over the representative weeks in `demand.csv`, with zonal power balance, price-responsive non-served energy segments, storage state of charge, transmission flows, and binary unit commitment (commit, start, shut) with minimum up and down times, ramp limits and minimum stable output for thermal units. Inter-temporal constraints wrap within each representative week.
- **Industrial parks**: electricity and heat balances per park, on-site generation and storage, and grid imports at a fixed price when the scenario allows them.
- **Policy**: optional caps on grid CO₂ and industrial-park CO₂, and a minimum renewable share.
- **Objective**: annualised investment and fixed O&M cost plus fuel, variable O&M, start-up, import and non-served-energy costs.

Overnight capital costs in the inputs are annualised with a capital recovery factor; hourly quantities are weighted by the representative-week weights so that operating costs and emissions are annual.

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| Package errors on first run, or a warning that the manifest was resolved for a different Julia version | Run `julia --project=. -e 'using Pkg; Pkg.resolve(); Pkg.instantiate()'`, then `julia bootstrap.jl` again. |
| `Solver "gurobi" could not start a working optimizer session` | No usable Gurobi licence; use the default `highs` or set `GRB_LICENSE_FILE`. |
| A HiGHS run seems stuck at the root node | The exact MILP spends most of its time there; for Maluku the root relaxation alone can take over an hour on HiGHS, larger islands far longer. For a quick check use `test_case/run_fast_test.jl`. Gurobi solves the same model in minutes; `time_limit` bounds a HiGHS run. |

---

## Citation

The repository is archived on Zenodo: [doi:10.5281/zenodo.21911294](https://doi.org/10.5281/zenodo.21911294). Citation metadata is in [`CITATION.cff`](CITATION.cff); the accompanying article will be referenced here once it is published.

## Licence

Released under the **MIT Licence**; see [`LICENSE`](LICENSE).
