#!/usr/bin/env python3
"""Deterministic phase/data-age model for the Autonomous Robot benchmark.

The model intentionally matches the C++ benchmark semantics:
* every task is independently periodic;
* a producer publishes at completion;
* a consumer reads the latest completed double-buffer value at release;
* Path Planning preserves SLAM and TSP source timestamps;
* MPC reports completion minus each preserved source release timestamp.

Times are expressed in milliseconds. The ConfigMap stores phase in
microseconds, so this tool converts it while loading.
"""

from __future__ import annotations

import argparse
import bisect
import re
import statistics
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, Iterable, List, Mapping, Tuple


HYPERPERIOD_MS = 10_000


@dataclass(frozen=True)
class Task:
    period_ms: int
    execution_ms: int


TASKS: Mapping[str, Task] = {
    "depth-estimation": Task(500, 46),
    "slam": Task(1_000, 438),
    "tsp": Task(10_000, 8_758),
    "path-planning": Task(2_000, 123),
    "mpc": Task(40, 32),
}

PRESET_DIR = (
    Path(__file__).resolve().parents[2]
    / "benchmark/config/benchmarks/autonomous-robot/phases"
)


def load_phase_config(path: Path) -> Dict[str, int]:
    text = path.read_text(encoding="utf-8")
    result: Dict[str, int] = {}
    for name, value in re.findall(
        r"^\s*([a-z][a-z-]*)\.phase:\s*[\"']?([0-9]+)[\"']?\s*$",
        text,
        re.MULTILINE,
    ):
        if int(value) % 1_000:
            raise ValueError(f"{path}: {name}.phase={value} us is not whole milliseconds")
        result[name] = int(value) // 1_000

    missing = sorted(set(TASKS) - set(result))
    extra = sorted(set(result) - set(TASKS))
    if missing or extra:
        raise ValueError(f"{path}: missing={missing}, extra={extra}")

    for name, phase_ms in result.items():
        if not 0 <= phase_ms < TASKS[name].period_ms:
            raise ValueError(
                f"{path}: {name} phase {phase_ms} ms is outside "
                f"[0, {TASKS[name].period_ms})"
            )
    return result


def releases(phase_ms: int, period_ms: int, start: int, end: int) -> Iterable[int]:
    first_k = (start - phase_ms) // period_ms
    value = phase_ms + first_k * period_ms
    while value < start:
        value += period_ms
    while value < end:
        yield value
        value += period_ms


def latest_at_compat(events: List[Tuple[int, object]], when: int):
    # Avoid relying on tuple comparison or the Python-version-specific bisect
    # key behavior for the payload object.
    times = [event[0] for event in events]
    index = bisect.bisect_right(times, when)
    return events[index - 1][1] if index else None


def source_events(name: str, phase_ms: int, start: int, end: int):
    task = TASKS[name]
    return [
        (release + task.execution_ms, release)
        for release in releases(phase_ms, task.period_ms, start, end)
    ]


def simulate(phases: Mapping[str, int]) -> Dict[int, List[float]]:
    start = -2 * HYPERPERIOD_MS
    end = 3 * HYPERPERIOD_MS

    depth = source_events("depth-estimation", phases["depth-estimation"], start, end)
    slam = source_events("slam", phases["slam"], start, end)
    tsp = source_events("tsp", phases["tsp"], start, end)

    path_task = TASKS["path-planning"]
    path_outputs: List[Tuple[int, Dict[int, int]]] = []
    for release in releases(phases["path-planning"], path_task.period_ms, start, end):
        slam_source = latest_at_compat(slam, release)
        tsp_source = latest_at_compat(tsp, release)
        metadata: Dict[int, int] = {}
        if slam_source is not None:
            metadata[2] = int(slam_source)
        if tsp_source is not None:
            metadata[3] = int(tsp_source)
        path_outputs.append((release + path_task.execution_ms, metadata))

    mpc_task = TASKS["mpc"]
    result: Dict[int, List[float]] = {1: [], 2: [], 3: []}
    for release in releases(phases["mpc"], mpc_task.period_ms, start, end):
        if not HYPERPERIOD_MS <= release < 2 * HYPERPERIOD_MS:
            continue
        completion = release + mpc_task.execution_ms
        depth_source = latest_at_compat(depth, release)
        if depth_source is not None:
            result[1].append(completion - int(depth_source))

        path_metadata = latest_at_compat(path_outputs, release)
        if path_metadata:
            for chain in (2, 3):
                if chain in path_metadata:
                    result[chain].append(completion - path_metadata[chain])

    return result


def expected_boundary_presets() -> Tuple[Dict[str, int], Dict[str, int]]:
    # MPC phase is the reference. For an optimal boundary, producer completion
    # is congruent with consumer release modulo gcd(periods). The adversarial
    # boundary is 1 ms later, which makes latest-value consumption wait for the
    # next downstream release.
    optimal = {
        "mpc": 0,
        "depth-estimation": 34,
        "path-planning": 37,
        "slam": 599,
        "tsp": 1_279,
    }
    worst = {
        "mpc": 0,
        "depth-estimation": 35,
        "path-planning": 38,
        "slam": 601,
        "tsp": 1_281,
    }
    return optimal, worst


def print_result(label: str, phases: Mapping[str, int]) -> None:
    values = simulate(phases)
    phase_text = ", ".join(f"{name}={phases[name]}" for name in TASKS)
    print(f"[{label}] phases_ms: {phase_text}")
    for chain in (1, 2, 3):
        samples = values[chain]
        print(
            f"  chain={chain} samples={len(samples)} "
            f"min={min(samples):.3f} mean={statistics.fmean(samples):.3f} "
            f"max={max(samples):.3f} mda={max(samples):.3f} ms"
        )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--phase-file",
        type=Path,
        help="evaluate one phase-offset ConfigMap YAML",
    )
    parser.add_argument(
        "--preset",
        choices=("in-phase", "optimal", "worst", "all"),
        default="all",
    )
    args = parser.parse_args()

    expected_optimal, expected_worst = expected_boundary_presets()
    configured_optimal = load_phase_config(PRESET_DIR / "optimal.yaml")
    configured_worst = load_phase_config(PRESET_DIR / "worst.yaml")
    if configured_optimal != expected_optimal:
        raise SystemExit(
            f"optimal.yaml drift: expected={expected_optimal}, actual={configured_optimal}"
        )
    if configured_worst != expected_worst:
        raise SystemExit(
            f"worst.yaml drift: expected={expected_worst}, actual={configured_worst}"
        )

    if args.phase_file:
        print_result(args.phase_file.stem, load_phase_config(args.phase_file))
        return 0

    names = ("in-phase", "optimal", "worst") if args.preset == "all" else (args.preset,)
    for name in names:
        print_result(name, load_phase_config(PRESET_DIR / f"{name}.yaml"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
