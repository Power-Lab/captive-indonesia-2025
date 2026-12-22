#!/usr/bin/env python3
"""Build the inputs of the captive test case (test_case/captive/inputs).

    python scripts/make_captive_test_case.py [--weeks 1 4] [--out DIR]

Takes the 2030 North Maluku inputs (one grid zone, four industrial parks, 31
captive coal units) and keeps the first day of the chosen representative weeks.
Each day becomes one representative period; the weights are those of the weeks,
rescaled to 8760 h. Everything else is copied unchanged.
"""
import argparse
import csv
import shutil
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "data_indonesia" / "2030" / "north_maluku"
HOURS_PER_WEEK, HOURS_PER_DAY, YEAR = 168, 24, 8760
TIME_FILES = {"demand.csv", "generators_variability.csv", "ip_demand.csv",
              "ip_demandheat.csv", "ip_generators_variability.csv"}
# columns that describe the periods or demand segments, not an hour
HEADER_COLUMNS = {"Voll", "Demand_Segment", "Cost_of_Demand_Curtailment_per_MW", "Max_Demand_Curtailment",
                  "$/MWh", "Rep_Periods", "Timesteps_per_Rep_Period", "Sub_Weights", "corresponding_week"}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--weeks", type=int, nargs="+", default=[1, 4], help="representative weeks (1-8)")
    ap.add_argument("--out", type=Path, default=ROOT / "test_case" / "captive" / "inputs")
    args = ap.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)

    for src in sorted(SOURCE.glob("*.csv")):
        if src.name not in TIME_FILES:
            shutil.copyfile(src, args.out / src.name)
            continue
        with open(src, newline="", encoding="utf-8-sig") as f:
            reader = csv.DictReader(f)
            columns, rows = reader.fieldnames, list(reader)
        picked = [dict(rows[(w - 1) * HOURS_PER_WEEK + h]) for w in args.weeks for h in range(HOURS_PER_DAY)]
        for i, row in enumerate(picked):
            if "r_id" in row:
                row["r_id"] = i + 1
            for c in HEADER_COLUMNS & set(columns):
                row[c] = rows[i][c]
        if "Sub_Weights" in columns:
            raw = [int(rows[w - 1]["Sub_Weights"]) for w in args.weeks]
            weights = [round(x * YEAR / sum(raw)) for x in raw]
            weights[0] += YEAR - sum(weights)
            for i, row in enumerate(picked):
                inside = i < len(args.weeks)
                row["Sub_Weights"] = weights[i] if inside else ""
                row["corresponding_week"] = rows[args.weeks[i] - 1]["corresponding_week"] if inside else ""
            picked[0]["Rep_Periods"], picked[0]["Timesteps_per_Rep_Period"] = len(args.weeks), HOURS_PER_DAY
        with open(args.out / src.name, "w", newline="", encoding="utf-8") as f:
            writer = csv.DictWriter(f, columns, lineterminator="\n")
            writer.writeheader()
            writer.writerows(picked)
    print(f"{args.out}: one day from each of weeks {args.weeks}")


if __name__ == "__main__":
    main()
