#!/usr/bin/env python3
"""Compare Autonomous Robot experiment directories without third-party packages.

For every configuration and run, chain_start_id=0 (the immediate, unaligned
source job) is excluded. The script reports both all-sample data-age statistics
and the distribution of per-run maximum data age (MDA).
"""

from __future__ import annotations

import argparse
import csv
import statistics
from pathlib import Path
from typing import Dict, Iterable, List


CHAINS = {
    1: "Depth Estimation -> MPC",
    2: "SLAM -> Path Planning -> MPC",
    3: "TSP -> Path Planning -> MPC",
}


def numeric_samples(path: Path) -> List[float]:
    values: List[float] = []
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            try:
                if int(float(row.get("chain_start_id", "0"))) == 0:
                    continue
                values.append(float(row["e2e_latency_us"]) / 1000.0)
            except (KeyError, TypeError, ValueError):
                continue
    return values


def run_dirs(root: Path) -> Iterable[Path]:
    yield from sorted(
        path
        for path in root.iterdir()
        if path.is_dir() and path.name.startswith(("scenario1_run_", "scenario2_run_"))
    )


def summarize(root: Path) -> Dict[int, Dict[str, object]]:
    result: Dict[int, Dict[str, object]] = {}
    for chain in CHAINS:
        all_values: List[float] = []
        maxima: List[float] = []
        for run in run_dirs(root):
            path = run / f"e2e_chain_{chain}.csv"
            if not path.is_file():
                continue
            values = numeric_samples(path)
            if values:
                all_values.extend(values)
                maxima.append(max(values))
        result[chain] = {"all": all_values, "maxima": maxima}
    return result


def stat(values: List[float], name: str) -> float:
    if not values:
        return float("nan")
    if name == "mean":
        return statistics.fmean(values)
    if name == "sd":
        return statistics.stdev(values) if len(values) > 1 else 0.0
    if name == "min":
        return min(values)
    if name == "max":
        return max(values)
    raise ValueError(name)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "experiments",
        nargs="+",
        metavar="LABEL=DIR",
        help="configuration label and experiment directory",
    )
    args = parser.parse_args()

    configurations = []
    for value in args.experiments:
        if "=" in value:
            label, directory = value.split("=", 1)
        else:
            directory = value
            label = Path(directory).name
        root = Path(directory)
        if not root.is_dir():
            parser.error(f"not an experiment directory: {root}")
        configurations.append((label, root, summarize(root)))

    print(
        "configuration,chain,runs,samples,sample_mean_ms,sample_sd_ms,"
        "run_mda_mean_ms,run_mda_sd_ms,run_mda_min_ms,run_mda_max_ms"
    )
    for label, _root, summary in configurations:
        for chain, chain_name in CHAINS.items():
            all_values = summary[chain]["all"]
            maxima = summary[chain]["maxima"]
            print(
                f"{label},{chain} ({chain_name}),{len(maxima)},{len(all_values)},"
                f"{stat(all_values, 'mean'):.3f},{stat(all_values, 'sd'):.3f},"
                f"{stat(maxima, 'mean'):.3f},{stat(maxima, 'sd'):.3f},"
                f"{stat(maxima, 'min'):.3f},{stat(maxima, 'max'):.3f}"
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
