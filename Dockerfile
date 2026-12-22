# Pinned environment and model code; the default command runs the fast test.
#
#   docker build -t captive-indonesia .
#   docker run --rm captive-indonesia
#
# HiGHS needs no licence. For Gurobi, mount a container-capable (WLS) licence:
#   docker run --rm -v /path/gurobi.lic:/opt/gurobi/gurobi.lic:ro captive-indonesia \
#     julia --project=. test_case/run_maluku_test.jl --solver gurobi
FROM julia:1.12.5-bookworm

# Python packages for the batch job generators (requirements.txt)
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-click python3-yaml git \
 && rm -rf /var/lib/apt/lists/*

ENV JULIA_DEPOT_PATH=/opt/julia-depot \
    GRB_LICENSE_FILE=/opt/gurobi/gurobi.lic
WORKDIR /captive-indonesia

# packages first, so that editing the model does not reinstall them
COPY Project.toml Manifest.toml bootstrap.jl ./
COPY functions/solver.jl functions/solver.jl
RUN julia bootstrap.jl

COPY . .
CMD ["julia", "--project=.", "test_case/run_fast_test.jl"]
