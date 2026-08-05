#!/usr/bin/env python3
"""Extract per-trial first releases and signed offsets from MPC."""

from __future__ import annotations

import argparse
import csv
import re
from decimal import Decimal
from pathlib import Path


TASKS = ("depth-estimation", "slam", "tsp", "path-planning", "mpc")
RUN_DIRECTORY = re.compile(r"scenario1_run_(\d+)$")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("experiment_dir", type=Path)
    parser.add_argument(
        "--output",
        type=Path,
        help="Output CSV (default: <experiment_dir>/first_release_times_and_mpc_offsets.csv)",
    )
    return parser.parse_args()


def first_release(csv_path: Path) -> int:
    with csv_path.open(newline="") as source:
        reader = csv.DictReader(source)
        row = next(reader, None)

    if row is None:
        raise ValueError(f"no release samples in {csv_path}")
    if row.get("task_id") != "0":
        raise ValueError(f"first sample is not task_id=0 in {csv_path}")

    return int(Decimal(row["arrival_time_us"]))


def main() -> None:
    args = parse_args()
    experiment_dir = args.experiment_dir.resolve()
    output = args.output or experiment_dir / "first_release_times_and_mpc_offsets.csv"

    runs: list[tuple[int, Path]] = []
    for candidate in experiment_dir.iterdir():
        match = RUN_DIRECTORY.fullmatch(candidate.name)
        if candidate.is_dir() and match:
            runs.append((int(match.group(1)), candidate))
    runs.sort()

    if not runs:
        raise ValueError(f"no scenario1_run_* directories in {experiment_dir}")

    task_columns = [task.replace("-", "_") + "_first_release_us" for task in TASKS]
    offset_columns = [task.replace("-", "_") + "_minus_mpc_us" for task in TASKS]

    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w", newline="") as destination:
        writer = csv.DictWriter(
            destination,
            fieldnames=["trial", *task_columns, *offset_columns],
        )
        writer.writeheader()

        for trial, run_dir in runs:
            releases = {
                task: first_release(run_dir / f"individual_task_{task}.csv")
                for task in TASKS
            }
            mpc_release = releases["mpc"]
            row: dict[str, int] = {"trial": trial}
            row.update(
                {
                    task.replace("-", "_") + "_first_release_us": releases[task]
                    for task in TASKS
                }
            )
            row.update(
                {
                    task.replace("-", "_") + "_minus_mpc_us": releases[task]
                    - mpc_release
                    for task in TASKS
                }
            )
            writer.writerow(row)

    print(f"wrote {len(runs)} trials to {output}")


if __name__ == "__main__":
    main()
