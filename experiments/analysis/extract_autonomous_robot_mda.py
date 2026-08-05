#!/usr/bin/env python3
"""Extract one maximum data age per trial and chain from E2E CSV files."""

from __future__ import annotations

import argparse
import csv
import re
from decimal import Decimal
from pathlib import Path


CHAINS = (1, 2, 3)
RUN_DIRECTORY = re.compile(r"scenario1_run_(\d+)$")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("experiment_dir", type=Path)
    parser.add_argument(
        "--output",
        type=Path,
        help="Output CSV (default: <experiment_dir>/mda_per_trial_chain.csv)",
    )
    parser.add_argument(
        "--only-passing",
        action="store_true",
        help="Skip trials whose verification.txt does not end in VERDICT=PASS",
    )
    return parser.parse_args()


def first_mpc_release(run_dir: Path) -> int:
    with (run_dir / "individual_task_mpc.csv").open(newline="") as source:
        row = next(csv.DictReader(source), None)
    if row is None:
        raise ValueError(f"no MPC samples in {run_dir}")
    return int(Decimal(row["arrival_time_us"]))


def configured_duration_us(run_dir: Path) -> int:
    values = {}
    for line in (run_dir / "run.env").read_text().splitlines():
        key, separator, value = line.partition("=")
        if separator:
            values[key] = value
    return int(values["duration_seconds"]) * 1_000_000


def maximum_data_age(
    csv_path: Path, window_start_us: int, window_end_us: int
) -> tuple[int, int, dict[str, str]]:
    with csv_path.open(newline="") as source:
        all_rows = list(csv.DictReader(source))

    rows = [
        row
        for row in all_rows
        if window_start_us
        <= int(Decimal(row["completion_time_us"]))
        < window_end_us
    ]

    if not rows:
        raise ValueError(f"no E2E samples in fixed measurement window for {csv_path}")

    row = max(rows, key=lambda item: Decimal(item["e2e_latency_us"]))
    return len(rows), len(all_rows), row


def main() -> None:
    args = parse_args()
    experiment_dir = args.experiment_dir.resolve()
    output = args.output or experiment_dir / "mda_per_trial_chain.csv"

    runs: list[tuple[int, Path]] = []
    for candidate in experiment_dir.iterdir():
        match = RUN_DIRECTORY.fullmatch(candidate.name)
        if candidate.is_dir() and match:
            if args.only_passing:
                verification = candidate / "verification.txt"
                if not verification.is_file() or "VERDICT=PASS" not in verification.read_text():
                    continue
            runs.append((int(match.group(1)), candidate))
    runs.sort()

    if not runs:
        raise ValueError(f"no scenario1_run_* directories in {experiment_dir}")

    fieldnames = [
        "trial",
        "chain_id",
        "sample_count",
        "full_log_sample_count",
        "mda_us",
        "mda_ms",
        "window_start_us",
        "window_end_us",
        "chain_start_id",
        "arrival_time_us",
        "completion_time_us",
    ]
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w", newline="") as destination:
        writer = csv.DictWriter(destination, fieldnames=fieldnames)
        writer.writeheader()

        for trial, run_dir in runs:
            window_start_us = first_mpc_release(run_dir)
            window_end_us = window_start_us + configured_duration_us(run_dir)
            for chain_id in CHAINS:
                sample_count, full_log_sample_count, source_row = maximum_data_age(
                    run_dir / f"e2e_chain_{chain_id}.csv",
                    window_start_us,
                    window_end_us,
                )
                observed_chain_id = int(source_row["chain_id"])
                if observed_chain_id != chain_id:
                    raise ValueError(
                        f"chain ID mismatch in trial {trial}: "
                        f"expected {chain_id}, got {observed_chain_id}"
                    )

                mda_us = int(Decimal(source_row["e2e_latency_us"]))
                writer.writerow(
                    {
                        "trial": trial,
                        "chain_id": chain_id,
                        "sample_count": sample_count,
                        "full_log_sample_count": full_log_sample_count,
                        "mda_us": mda_us,
                        "mda_ms": f"{Decimal(mda_us) / 1000:.3f}",
                        "window_start_us": window_start_us,
                        "window_end_us": window_end_us,
                        "chain_start_id": source_row["chain_start_id"],
                        "arrival_time_us": source_row["arrival_time_us"],
                        "completion_time_us": source_row["completion_time_us"],
                    }
                )

    print(f"wrote {len(runs) * len(CHAINS)} MDA values to {output}")


if __name__ == "__main__":
    main()
