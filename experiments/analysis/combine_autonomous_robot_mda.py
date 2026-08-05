#!/usr/bin/env python3
"""Combine MDA CSVs in source order and assign contiguous trial numbers."""

from __future__ import annotations

import argparse
import csv
from pathlib import Path


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("inputs", type=Path, nargs="+")
    parser.add_argument("--output", type=Path, required=True)
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    combined: list[dict[str, str]] = []
    next_trial = 1

    for input_path in args.inputs:
        with input_path.open(newline="") as source:
            rows = list(csv.DictReader(source))
        source_trials = sorted({int(row["trial"]) for row in rows})

        for source_trial in source_trials:
            trial_rows = [row for row in rows if int(row["trial"]) == source_trial]
            if sorted(int(row["chain_id"]) for row in trial_rows) != [1, 2, 3]:
                raise ValueError(
                    f"{input_path}: source trial {source_trial} does not have chains 1,2,3"
                )
            for row in trial_rows:
                combined.append(
                    {
                        "trial": str(next_trial),
                        "source_experiment": input_path.parent.name,
                        "source_trial": str(source_trial),
                        **{key: value for key, value in row.items() if key != "trial"},
                    }
                )
            next_trial += 1

    if not combined:
        raise ValueError("no MDA rows found")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("w", newline="") as destination:
        writer = csv.DictWriter(destination, fieldnames=list(combined[0]))
        writer.writeheader()
        writer.writerows(combined)

    print(f"wrote {next_trial - 1} trials and {len(combined)} MDA values to {args.output}")


if __name__ == "__main__":
    main()
