# Captive Indonesia Capacity Expansion Model

[![maluku-test-case](https://github.com/Power-Lab/captive-indonesia-2025/actions/workflows/test-case.yml/badge.svg)](https://github.com/Power-Lab/captive-indonesia-2025/actions/workflows/test-case.yml)
[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.21911294.svg)](https://doi.org/10.5281/zenodo.21911294)

An **open-source capacity expansion and unit-commitment model** for Indonesia's island power systems and their captive (industrial-park) generation. For each island and planning year the model co-optimises **generation and storage investments** with **hourly dispatch** over representative weeks, under policy scenarios that switch grid access for industrial parks, on-site captive generation, coal restrictions, import prices, and CO₂ and renewable-share constraints.

The model is written in **Julia** with [JuMP](https://jump.dev/) and runs end-to-end on the open-source **HiGHS** solver. **Gurobi** is optional; it is the solver the published results were produced with. Two small Python scripts generate batches of runs for a laptop or a SLURM cluster.

---

## Reproducibility package

This section is for reviewers and anyone who wants to check that the code runs and reproduces its reference outputs.

**What can be reproduced where**

| Set | Size | Where it runs | Solver | Status |
|-----|------|---------------|--------|--------|
| Maluku 2030, `base` scenario, `reference` case | 1 job; 214k binaries, 0.8M constraints | a laptop | HiGHS (no licence) or Gurobi | **run it yourself**, see below |
| Full study: 8 islands × 6 scenarios × 2 cases, for 2030 (`scenario_2030_example.yml`) and 2035 (add `"2035"` to its `years`; the 2035 CO₂ limits are already in the file) | 96 jobs per year; the large islands are multi-zone MILPs that take hours to days each | HPC cluster | Gurobi | reproducible from the same inputs and code with `generate_jobs.py`; not practical on a laptop |

All input data for every island and year is in `data_indonesia/`, and the scenario files that define the published run set are in the repository root, so the full study can be regenerated on a cluster with the commands in [Batch runs](#batch-runs). The outputs of those runs are not archived in this repository; only the Maluku reference outputs are.

**Fast test** (HiGHS, no licence, 10 to 20 minutes, two thirds of it for Maluku, measured on 4-core cloud machines)

```bash
julia bootstrap.jl                                 # once
julia --project=. test_case/run_fast_test.jl
```

or, with Docker and nothing else installed:

```bash
docker run --rm $(docker build -q .)
```

The last line is `FAST_TEST_PASSED` or `FAST_TEST_FAILED`, after the time each step took. It runs three steps and compares each with reference outputs made with the same settings:

| Step | What it covers | Size |
|------|----------------|------|
| Captive case (`test_case/captive/`) | Industrial parks: captive coal, process heat, on-site solar and batteries, grid imports over a priced connection | 2030 North Maluku, 2 sampled days; 21k variables |
| Dispatch of the captive case | Dispatch-only mode over 8,760 hours at the capacities just built | 365 linked days |
| Maluku, relaxed | The full-size Maluku case below, without parks | 8 weeks; 320k variables |

Unit commitment is relaxed in all three, so they are linear programs. They check that the code runs and reproduces its numbers. A relaxed cost is a lower bound on the cost of the published model, not a substitute for it. `--case captive` or `--case maluku` runs one part.

**Run the exact Maluku test case** (a few minutes with Gurobi; HiGHS needs no licence but is slow on this case, see below)

1. Install [Julia](https://julialang.org/downloads/) 1.12, ideally through [juliaup](https://github.com/JuliaLang/juliaup) (`juliaup add 1.12`). The package manifest was resolved with 1.12 and CI tests 1.12; other 1.x versions should work after `Pkg.resolve()` (see Troubleshooting). Nothing else is needed.
2. From the repository root, install the pinned packages once:
   ```bash
   julia bootstrap.jl
   ```
3. Solve the test case, print a summary and compare it with the reference outputs:
   ```bash
   julia --project=. test_case/run_maluku_test.jl
   ```
   The last line is `MALUKU_TEST_PASSED` or `MALUKU_TEST_FAILED`. Results are written to `results/base_maluku_2030_reference__test_highs/` (one folder per solver), including the effective `config.json`, `run_info.json` (solver and package versions, git commit, MIP gap, solve time) and `summary_by_technology.csv`.

With a Gurobi licence the same model solves in a few minutes:

```bash
julia --project=. test_case/run_maluku_test.jl --solver gurobi
```

> **The exact reference is out of date.** `test_case/maluku/expected_results/` was produced before v2.0 (it charges overnight capital cost every year, 47.8 million USD of the 88.0). The current code cannot reproduce it with any solver: the same plan costs about 48.5 million USD/yr with v2.0 annualisation. It has to be regenerated with Gurobi (see `test_case/maluku/README.md`), and the table below updated, before this test can pass. The fast test has current references.

**What to expect.** The reference outputs in `test_case/maluku/expected_results/` were produced with Gurobi, the solver used for the article. The model is solved to a 1 % MIP gap, so a different solver (or a different machine) legitimately lands on a different near-optimal plan; the comparison therefore checks headline metrics against tolerances rather than requiring identical CSVs. Observed values on an Apple Silicon laptop:

| Metric | Reference (Gurobi 13.0, exact MILP) | Comparison tolerance |
|--------|------:|------|
| Total system cost (million USD/yr) | 88.01 | 2 % relative |
| CO₂ emissions (tCO₂/yr) | 850,342 | 5 % relative |
| Grid renewable share | 2.6 % | 3 percentage points |
| Non-served energy (share of demand) | 0.34 % | 0.1 percentage points |
| New build (MW) | 50 diesel, 5 solar, 3 battery | information only |
| Achieved MIP gap | 0.82 % | |
| Solver time (Apple Silicon laptop) | 183 s | |

Re-running with the same solver and package versions reproduces the reference numbers exactly (verified for Gurobi on the reference machine).

**HiGHS runtime.** The same MILP is much harder for HiGHS 1.15 than for Gurobi: on the reference laptop a HiGHS run had not finished the root relaxation after 75 minutes, so plan for hours rather than minutes. The relaxed version in the fast test is practical because it selects HiGHS's interior-point method (`"highs_method": "ipm"`). Set `"time_limit"` (seconds) in `test_case/maluku/config.json` to bound the run; on expiry the best incumbent is written together with the achieved gap in `run_info.json`, and the comparison reports whether it is within tolerance.

---

## Repository structure

| Path | Description |
|------|-------------|
| `run_model.jl` | Entry point. Reads a `config.json`, validates it, solves one scenario and writes the result CSVs plus `run_info.json`. |
| `functions/` | Julia model code: `input_data.jl` (CSV inputs to sets and parameters), `solver.jl` (HiGHS/Gurobi selection), `optimizer.jl` (the MILP: `capacity_expansion`), `result_extraction_function.jl` (result CSVs), `preflight.jl` (CLI, config and input checks), `function_compiler.jl` (ties them together), `dispatch.jl` (dispatch-only mode). |
| `data_indonesia/<year>/<island>/` | Inputs for 2030 and 2035 for sumatera, jawa_bali, kalimantan, sulawesi, north_maluku, maluku, papua, nusa_tenggara: `generators.csv`, `demand.csv`, `generators_variability.csv`, `fuels_data.csv`, plus `network.csv`/`zones.csv` for multi-zone islands and `ip_*.csv` for industrial parks. `industrial_park_datasheet_sample.xlsx` documents the industrial-park data collection template. |
| `test_case/captive/` | The small captive test case: inputs, `config.json` and reference outputs. `test_case/run_fast_test.jl` runs it together with the relaxed Maluku case. |
| `Dockerfile` | Container image with the pinned environment; its default command is the fast test. |
| `test_case/maluku/` | The reviewer test case: `config.json`, the reference outputs (`expected_results/`) and `README.md`. `test_case/run_maluku_test.jl` runs it end to end. |
| `scripts/` | `summarize_results.jl` (headline metrics and capacity/generation by technology for any results folder) and `compare_results.jl` (tolerance-based comparison of two results folders). |
| `scenario_*.yml` | Run sets: islands, years, scenarios, clean cases, CO₂ limits and the solver. `scenario_maluku_test.yml` is the single test job; `scenario_2030_example.yml` is the 2030 study set (96 jobs), and adding `"2035"` to its `years` gives the 2035 set. |
| `generate_jobs_local.py`, `generate_jobs.py`, `submit_template.sb` | Batch runners: one `config.json` per island/year/scenario/case, run sequentially on a laptop or submitted to SLURM. |
| `Project.toml`, `Manifest.toml`, `bootstrap.jl` | Pinned Julia environment and its installer. |
| `.github/workflows/test-case.yml` | Continuous integration: installs the environment, runs the preflight and result scripts and exercises the job generators on every push; the full HiGHS solve of the test case can be dispatched manually. |

---

## Installation

**Julia (required).** Julia 1.12 is the tested version (`Manifest.toml` was resolved with 1.12.5 and CI runs 1.12); `Project.toml` allows 1.10 or newer, but on another version run `Pkg.resolve()` first if `bootstrap.jl` reports manifest errors. Then, from the repository root:

```bash
julia bootstrap.jl
```

This activates the project, installs the exact package versions in `Manifest.toml` (JuMP, HiGHS, CSV, DataFrames, JSON and Gurobi.jl, which installs without a licence) and solves a one-variable model with HiGHS to confirm the solver works. Every command below uses `julia --project=.` so that this environment is used; `run_model.jl` also activates it itself, so forgetting the flag is harmless.

**Python (only for the batch generators).** `generate_jobs.py` and `generate_jobs_local.py` need `click` and `pyyaml`:

```bash
pip install -r requirements.txt
```

**Gurobi (optional).** To use Gurobi, install a licence (`GRB_LICENSE_FILE` or the default location) and set `"solver": "gurobi"` in the config, `solver: gurobi` in the scenario YAML, or pass `--solver gurobi`. Gurobi.jl is imported only when a run asks for it, so HiGHS runs never touch it. The published results used Gurobi with a 1 % MIP gap, `Crossover = 0` and a 3-day time limit; these are the settings `functions/solver.jl` applies.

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
julia --project=. run_model.jl        # with no --config: reads ./config.json, the job-folder convention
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

This reads the capacities (generation, storage, lines, park connections) and the config from the results folder, makes no investment, and operates them hour by hour through one year. Keys in `overrides.json` replace those of the source run, for example `{"fuel_price_multiplier": {"coal": 1.3}}`. A config with a `"dispatch_from"` key does the same. Results go to `results/<run>__dispatch/`.

**The year.** The 8 representative weeks are copied to 52 weeks and day 365 repeats the first day of the last week. Demand, heat demand and renewable profiles are all copied together. By default each week is copied as often as its weight in `demand.csv` says (12, 3, 1, 15, 9, 5, 2 and 5 times, which is exactly 52), placed in the order of the calendar weeks they were sampled from, so annual totals are comparable with the source run. `"dispatch_year": "cycle"` repeats weeks 1 to 8 in turn instead. Park electricity and heat demand is identical in all 8 weeks of every input file, so a park supplied only by captive coal repeats the same week all year; differences between weeks come from renewables and grid imports.

**Operation.** The constraints are those of the expansion model. The difference is that the year is chronological: commitment, output, up and down times and storage carry over from day to day and week to week. The year is solved as a rolling horizon, and parks with no grid connection are solved one by one. Annual CO₂ caps and the renewable-share floor cannot be imposed this way; they are checked afterwards and a breach raises a warning. The v2.0 corrections apply here too: a source run made before one of them existed is dispatched with it on, unless `overrides.json` switches it off.

| Key | Default | Meaning |
|-----|---------|---------|
| `dispatch_year` | `"weights"` | `"weights"` or `"cycle"`, see above |
| `dispatch_scope` | `"auto"` | `"captive"`: parks only (imports, if allowed, at the tariff); `"system"`: parks and grid; `"auto"`: `system` if parks may import, else `captive` |
| `dispatch_window_h`, `dispatch_lookahead_h` | 24, 24 | Hours kept from each solve, and further hours it sees. HiGHS needs a few seconds per window for a park of 10 to 14 coal units with exact commitment; longer windows are practical with Gurobi |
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

A scenario YAML lists `islands`, `years`, `scenarios`, `cleans`, per-island baseline emissions (`island_params`) and per-year CO₂ caps (`co2_limits`), plus any of the optional config keys above at the top level (they are copied into every job's config; `solver` is the important one).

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

Each job folder `jobs/<job_name>/` holds its `config.json` and a symlink to the submit script; results land in `results/<job_name>/` as for a single run.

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

The `clean` flag is `reference` (no policy constraints) or `clean` (grid CO₂ emissions capped at `CO2_limit` and grid renewable share at least `RE_limit`). For 2035 `clean` runs the job generators additionally set `CO235reduction`, which caps industrial-park emissions at 65 % of the island's baseline `BAUCO2emissions`.

`gridaccess` solves twice: first each park plans its own supply, buying from PLN at the tariff over its own connection; then the grid is planned to serve those import schedules. Its system cost excludes the tariff, which is a transfer. It always costs at least as much as `gridcaptive`, which plans parks and grid together.

### Model version and corrections (v2.0)

Version 2.0 corrects the v1 formulation used in the first submission (see `CHANGELOG.md`). Every correction has a config switch in `functions/model_options.jl`, so its effect can be measured one at a time. `"model_version": "v1"` in a config switches them all off and reproduces the v1 formulation; any key set next to it overrides that. The main keys:

| Key | Default | What it does |
|-----|---------|--------------|
| `annualize_capex`, `wacc`, `re_wacc_premium` | true, 0.08, 0 | Annualize overnight capital with a capital recovery factor (lifetimes in `model_options.jl`, or a `Lifetime_yr` / `WACC` column) |
| `import_price_in_objective` | false | v1 added the tariff to system cost on top of the grid generation serving imports |
| `park_zone_map` | true | One zone per park (from `ip_zones.csv` if present, else the zone with most of the park's captive capacity) |
| `connection_cost`, `conn_cost_multiplier`, `conn_extra_km`, `conn_substation_usd_per_mw_yr` | true, 1, 0, 0 | Park-to-grid connection capacity, priced by distance to the nearest substation (`hubdist`) at the island's median annualized line cost per MW-km |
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

## Test case: Maluku 2030

Maluku is the smallest system in the dataset: a single zone with no transmission network and no industrial-park files, so the `base`/`reference` job needs only the four core input files and is the quickest job to solve. `test_case/maluku/README.md` documents the reference outputs and how they were produced. To go beyond the test case, add `clean` to `cleans` in `scenario_maluku_test.yml` for a constrained run, or pick a larger island from `scenario_2030_example.yml` (expect much longer solve times).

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

Costs are annualised with the `Inv_Cost_per_MWyr` values in `generators.csv`; hourly quantities are weighted by the representative-week weights so that operating costs and emissions are annual. The solver settings are in `functions/solver.jl`.

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `julia: command not found` | Install Julia (juliaup) and reopen the terminal. |
| Package errors on first run, or a warning that the manifest was resolved for a different Julia version | Run `julia --project=. -e 'using Pkg; Pkg.resolve(); Pkg.instantiate()'`, then `julia bootstrap.jl` again. |
| `Solver "gurobi" could not start a working optimizer session` | No usable Gurobi licence; use the default `highs` or set `GRB_LICENSE_FILE`. |
| `Config file is missing required keys` | Copy `test_case/maluku/config.json` and edit it. |
| `Missing required input files in data_indonesia/...` | The island/year folder needs the four core CSVs; check the spelling of `island` and `year`. |
| `ModuleNotFoundError: click` | `pip install -r requirements.txt` in the Python you actually invoke. |
| A HiGHS run seems stuck at the root node | The exact MILP spends most of its time there; for Maluku the root relaxation alone can take over an hour on HiGHS, larger islands far longer. For a quick check use `test_case/run_fast_test.jl`. Gurobi solves the same model in minutes; `time_limit` bounds a HiGHS run. |

---

## Contributing

Issues and pull requests are welcome. Please open an issue first for substantial changes so they can be discussed against the published model formulation.

## Citation

The repository is archived on Zenodo: [doi:10.5281/zenodo.21911294](https://doi.org/10.5281/zenodo.21911294). Citation metadata is in [`CITATION.cff`](CITATION.cff); the accompanying article will be referenced here once it is published.

## Licence

Released under the **MIT Licence**; see [`LICENSE`](LICENSE).
