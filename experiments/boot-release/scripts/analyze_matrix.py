#!/usr/bin/env python3
"""Generate deterministic descriptive statistics for the experiment matrix."""

from __future__ import annotations

import csv
import json
import math
from pathlib import Path
import random
import statistics
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
MATRIX = ROOT / "results" / "matrix"
EXPERIMENTS = (
    "k3s-runtime-clean-restart-warm",
    "live-deploy-warm",
    "live-deploy-cold",
)
METRICS = (
    "k3s_to_first_release_ns",
    "k3s_to_active_ns",
    "k3s_to_api_ready_observed_ns",
    "k3s_to_node_ready_observed_ns",
    "k3s_to_container_created_ns",
    "submit_to_first_release_ns",
    "submit_call_ns",
    "container_created_to_started_ns",
    "container_started_to_launcher_ns",
    "launcher_to_cgroup_ready_ns",
    "cgroup_to_affinity_ready_ns",
    "affinity_to_pre_exec_ns",
    "pre_exec_to_main_ns",
    "main_to_memory_ready_ns",
    "memory_to_fifo_ready_ns",
    "fifo_ready_to_first_release_ns",
    "second_lateness_ns",
    "registry_response_bytes",
)


def percentile(values: list[int], probability: float) -> float:
    ordered = sorted(values)
    if len(ordered) == 1:
        return float(ordered[0])
    position = probability * (len(ordered) - 1)
    low = math.floor(position)
    high = math.ceil(position)
    if low == high:
        return float(ordered[low])
    fraction = position - low
    return ordered[low] * (1 - fraction) + ordered[high] * fraction


def describe(values: list[int]) -> dict[str, float | int]:
    mean = statistics.mean(values)
    stdev = statistics.stdev(values) if len(values) > 1 else 0.0
    return {
        "n": len(values),
        "min": min(values),
        "p25": percentile(values, 0.25),
        "median": statistics.median(values),
        "p75": percentile(values, 0.75),
        "p95": percentile(values, 0.95),
        "max": max(values),
        "mean": mean,
        "sample_stdev": stdev,
        "cv_percent": 100 * stdev / mean if mean else 0.0,
    }


def bootstrap_difference(
    left: list[int], right: list[int], *, statistic: str, samples: int = 10000
) -> dict[str, float | int]:
    rng = random.Random(20260730)
    function = statistics.mean if statistic == "mean" else statistics.median
    observed = function(right) - function(left)
    differences: list[float] = []
    for _ in range(samples):
        left_sample = [rng.choice(left) for _ in left]
        right_sample = [rng.choice(right) for _ in right]
        differences.append(function(right_sample) - function(left_sample))
    differences.sort()
    return {
        "direction": "cold_minus_warm",
        "observed_ns": observed,
        "bootstrap_samples": samples,
        "ci95_low_ns": percentile(differences, 0.025),
        "ci95_high_ns": percentile(differences, 0.975),
        "seed": 20260730,
    }


def cliffs_delta(left: list[int], right: list[int]) -> float:
    greater = 0
    less = 0
    for right_value in right:
        for left_value in left:
            if right_value > left_value:
                greater += 1
            elif right_value < left_value:
                less += 1
    return (greater - less) / (len(left) * len(right))


def main() -> int:
    summary: dict[str, Any] = {
        "units": "nanoseconds unless field name says otherwise",
        "experiments": {},
        "comparisons": {},
    }
    valid_rows: dict[str, list[dict[str, str]]] = {}
    for experiment in EXPERIMENTS:
        path = MATRIX / experiment / "metrics.csv"
        rows = list(csv.DictReader(path.open(encoding="utf-8"))) if path.exists() else []
        valid = [row for row in rows if row.get("valid") == "1"]
        invalid = [row for row in rows if row.get("valid") != "1"]
        valid_rows[experiment] = valid
        invalid_reasons: dict[str, int] = {}
        for row in invalid:
            reason = row.get("invalid_reason") or "unspecified"
            invalid_reasons[reason] = invalid_reasons.get(reason, 0) + 1
        metrics: dict[str, Any] = {}
        for metric in METRICS:
            values = [
                int(row[metric])
                for row in valid
                if row.get(metric) not in ("", None)
            ]
            if values:
                metrics[metric] = describe(values)
        summary["experiments"][experiment] = {
            "rows": len(rows),
            "valid_rows": len(valid),
            "invalid_rows": len(invalid),
            "invalid_reasons": invalid_reasons,
            "metrics": metrics,
        }

    warm = [
        int(row["submit_to_first_release_ns"])
        for row in valid_rows["live-deploy-warm"]
    ]
    cold = [
        int(row["submit_to_first_release_ns"])
        for row in valid_rows["live-deploy-cold"]
    ]
    if warm and cold:
        summary["comparisons"]["cold_vs_warm_submit_to_first_release"] = {
            "mean_difference": bootstrap_difference(
                warm, cold, statistic="mean"
            ),
            "median_difference": bootstrap_difference(
                warm, cold, statistic="median"
            ),
            "cliffs_delta_cold_greater": cliffs_delta(warm, cold),
            "warning": (
                "Descriptive single-board comparison; groups were sequential, "
                "not randomized or paired."
            ),
        }

    destination = MATRIX / "summary.json"
    temporary = destination.with_suffix(".json.tmp")
    temporary.write_text(
        json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    temporary.replace(destination)
    print(destination)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
