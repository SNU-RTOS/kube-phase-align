#!/usr/bin/env python3
"""Extract one affected E2E chain in the ±15 s window around SIGKILL."""

from __future__ import annotations

import argparse
import csv
from pathlib import Path


OUTPUT_FIELDS = (
    "benchmark",
    "mode",
    "run",
    "chain_id",
    "time_from_kill_s",
    "task_name",
    "chain_type",
    "chain_start_id",
    "arrival_time_us",
    "completion_time_us",
    "e2e_latency_us",
)


def read_csv(path: Path) -> list[dict[str, str]]:
    with path.open(newline="", encoding="utf-8") as handle:
        return list(csv.DictReader(handle))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--events", type=Path, required=True)
    parser.add_argument("--result-dir", type=Path, required=True)
    parser.add_argument("--benchmark", required=True)
    parser.add_argument("--mode", required=True)
    parser.add_argument("--runs", type=int, required=True)
    parser.add_argument("--chain", type=int, required=True)
    parser.add_argument("--window-seconds", type=float, default=15.0)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    events = read_csv(args.events)
    event_by_run = {int(row["run"]): row for row in events}
    if len(events) != args.runs or len(event_by_run) != args.runs:
        raise RuntimeError(
            f"expected {args.runs} unique fault events, got {len(events)}"
        )

    args.output.parent.mkdir(parents=True, exist_ok=True)
    total = 0
    with args.output.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=OUTPUT_FIELDS)
        writer.writeheader()

        for run in range(1, args.runs + 1):
            event = event_by_run[run]
            if event["restart_before"] != "0" or event["restart_after"] != "1":
                raise RuntimeError(f"run {run}: expected restartCount 0 -> 1")

            source = (
                args.result_dir
                / f"scenario1_run_{run}"
                / f"e2e_chain_{args.chain}.csv"
            )
            rows = read_csv(source)
            kill_us = float(event["kill_monotonic_us"])
            selected = []
            for row in rows:
                relative_s = (float(row["completion_time_us"]) - kill_us) / 1e6
                if -args.window_seconds <= relative_s <= args.window_seconds:
                    selected.append(
                        {
                            "benchmark": args.benchmark,
                            "mode": args.mode,
                            "run": run,
                            "chain_id": args.chain,
                            "time_from_kill_s": f"{relative_s:.6f}",
                            "task_name": row["task_name"],
                            "chain_type": row["chain_type"],
                            "chain_start_id": row["chain_start_id"],
                            "arrival_time_us": row["arrival_time_us"],
                            "completion_time_us": row["completion_time_us"],
                            "e2e_latency_us": row["e2e_latency_us"],
                        }
                    )

            if not any(float(row["time_from_kill_s"]) < 0 for row in selected):
                raise RuntimeError(f"run {run}: no pre-kill samples in {source}")
            if not any(float(row["time_from_kill_s"]) >= 0 for row in selected):
                raise RuntimeError(f"run {run}: no post-kill samples in {source}")

            relative_times = [float(row["time_from_kill_s"]) for row in selected]
            coverage_limit = args.window_seconds * 0.8
            if min(relative_times) > -coverage_limit:
                raise RuntimeError(
                    f"run {run}: pre-kill coverage is shorter than "
                    f"{coverage_limit:.1f}s in {source}"
                )
            if max(relative_times) < coverage_limit:
                raise RuntimeError(
                    f"run {run}: post-kill coverage is shorter than "
                    f"{coverage_limit:.1f}s in {source}"
                )

            writer.writerows(selected)
            total += len(selected)

    print(f"runs={args.runs} chain={args.chain} samples={total}")
    print(args.output.resolve())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
