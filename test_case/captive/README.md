# Captive test case

A small case that runs the industrial-park code, which the Maluku case does not
(Maluku has no parks in the inputs). HiGHS solves it in under a minute.

- **Inputs** (`inputs/`): 2030 North Maluku (one grid zone, four parks, 31 captive
  coal units), cut to the first day of representative weeks 1 and 4 by
  `scripts/make_captive_test_case.py`. Generators, costs and fuels are unchanged.
- **Scenario**: `gridcaptive`, so parks meet electricity and process-heat demand
  from captive coal, on-site solar, geothermal, wind and batteries, and grid
  imports over a priced connection.
- **Unit commitment is relaxed** (`relax_uc`): this is a linear program.
- **Dispatch**: the capacities it builds are then operated for 8,760 hours
  (dispatch-only mode, see the main README).

```bash
julia --project=. test_case/run_fast_test.jl --case captive
```

`expected_results/` and `expected_dispatch/` hold the reference outputs. The last
one includes annual files only; the hourly files are written to `results/`.

Two sampled days and relaxed commitment make this a software check. Its
capacities, costs and emissions are not results for North Maluku.

To regenerate the references after a deliberate change to the model or inputs:

```bash
julia --project=. test_case/run_fast_test.jl --case captive --write-reference
```
