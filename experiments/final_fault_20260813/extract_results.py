#!/usr/bin/env python3
import csv
from pathlib import Path
from statistics import mean

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(__file__).resolve().parent

RUN_DIRS = {
    ("rtss2021", "vanilla"): "experiment_20260813_141046_rtss2021_vanilla_aadp_full",
    ("waters2019", "vanilla"): "experiment_20260813_142623_waters2019_vanilla_aadp_full",
    ("autonomous-robot", "vanilla"): "experiment_20260813_143256_autonomous-robot_vanilla_aadp_full",
    ("rtss2021", "in-phase"): "experiment_20260813_143905_rtss2021_in-phase_ld-preload_in-phase_aadp_full",
    ("rtss2021", "optimal"): "experiment_20260813_144113_rtss2021_phase_ld-preload_optimal_aadp_full",
    ("waters2019", "in-phase"): "experiment_20260813_150156_waters2019_in-phase_ld-preload_in-phase_aadp_full",
    ("waters2019", "optimal"): "experiment_20260813_150405_waters2019_phase_ld-preload_optimal_aadp_full",
    ("autonomous-robot", "in-phase"): "experiment_20260813_145456_autonomous-robot_in-phase_ld-preload_in-phase_aadp_full",
    ("autonomous-robot", "optimal"): "experiment_20260813_145712_autonomous-robot_phase_ld-preload_optimal_aadp_full",
}

CHAINS = {
    "rtss2021": (1, 2, 3),
    "waters2019": (1, 2, 3, 4, 5),
    "autonomous-robot": (2, 3),
}

SERIES_FIELDS = (
    "benchmark", "mode", "run", "chain_id", "time_from_kill_s",
    "task_name", "chain_type", "chain_start_id", "arrival_time_us",
    "completion_time_us", "e2e_latency_us",
)


def read_events():
    with (OUT / "fault_events.csv").open(newline="") as handle:
        rows = list(csv.DictReader(handle))
    if len(rows) != 21:
        raise RuntimeError(f"expected 21 fault events, found {len(rows)}")
    return rows


def main():
    events = read_events()
    timeseries_dir = OUT / "timeseries"
    timeseries_dir.mkdir(exist_ok=True)
    combined_path = OUT / "e2e_timeseries_kill_pm15s.csv"
    manifest_path = OUT / "experiment_manifest.csv"
    summary_path = OUT / "summary.csv"
    summaries = []
    manifest = []
    expected_series = sum(len(CHAINS[e["benchmark"]]) for e in events)
    produced_series = 0

    with combined_path.open("w", newline="") as combined_handle:
        combined = csv.DictWriter(combined_handle, fieldnames=SERIES_FIELDS)
        combined.writeheader()

        for event in events:
            benchmark = event["benchmark"]
            mode = event["mode"]
            run = int(event["run"])
            kill_us = float(event["kill_monotonic_us"])
            restart_delay_s = (
                float(event["restart_observed_monotonic_us"]) - kill_us
            ) / 1_000_000.0
            experiment_dir = ROOT / "experiments" / RUN_DIRS[(benchmark, mode)]
            run_dir = experiment_dir / f"scenario1_run_{run}"
            manifest.append({
                "benchmark": benchmark,
                "mode": mode,
                "run": run,
                "experiment_dir": str(experiment_dir),
                "run_dir": str(run_dir),
                "pod": event["pod"],
                "kill_monotonic_us": event["kill_monotonic_us"],
                "kill_utc": event["kill_utc"],
                "restart_delay_s": f"{restart_delay_s:.6f}",
            })

            for chain_id in CHAINS[benchmark]:
                source = run_dir / f"e2e_chain_{chain_id}.csv"
                if not source.is_file():
                    raise FileNotFoundError(source)
                with source.open(newline="") as handle:
                    source_rows = list(csv.DictReader(handle))

                window = []
                for row in source_rows:
                    completion_us = float(row["completion_time_us"])
                    relative_s = (completion_us - kill_us) / 1_000_000.0
                    if -15.0 <= relative_s <= 15.0:
                        normalized = {
                            "benchmark": benchmark,
                            "mode": mode,
                            "run": run,
                            "chain_id": chain_id,
                            "time_from_kill_s": f"{relative_s:.6f}",
                            "task_name": row["task_name"],
                            "chain_type": row["chain_type"],
                            "chain_start_id": row["chain_start_id"],
                            "arrival_time_us": row["arrival_time_us"],
                            "completion_time_us": row["completion_time_us"],
                            "e2e_latency_us": row["e2e_latency_us"],
                        }
                        window.append(normalized)

                if not window:
                    raise RuntimeError(f"empty +/-15s window: {source}")

                series_path = timeseries_dir / (
                    f"{benchmark}_{mode}_run{run}_chain{chain_id}.csv"
                )
                with series_path.open("w", newline="") as handle:
                    writer = csv.DictWriter(handle, fieldnames=SERIES_FIELDS)
                    writer.writeheader()
                    writer.writerows(window)
                combined.writerows(window)
                produced_series += 1

                pre = [r for r in window if -5.0 <= float(r["time_from_kill_s"]) < 0.0]
                post = [r for r in window if 0.0 <= float(r["time_from_kill_s"]) <= 15.0]
                if not post:
                    raise RuntimeError(f"missing post-kill samples: {series_path}")
                post_peak = max(post, key=lambda r: float(r["e2e_latency_us"]))
                baseline_arrival = (
                    max(float(r["arrival_time_us"]) for r in pre) if pre else None
                )
                fresh = (
                    next(
                        (r for r in post if float(r["arrival_time_us"]) > baseline_arrival),
                        None,
                    )
                    if baseline_arrival is not None else None
                )
                arrivals = [float(r["arrival_time_us"]) for r in window]
                regressions = sum(b < a for a, b in zip(arrivals, arrivals[1:]))
                summaries.append({
                    "benchmark": benchmark,
                    "mode": mode,
                    "run": run,
                    "chain_id": chain_id,
                    "samples_pm15s": len(window),
                    "pre5_mean_e2e_us": (
                        f"{mean(float(r['e2e_latency_us']) for r in pre):.3f}"
                        if pre else ""
                    ),
                    "post15_peak_e2e_us": post_peak["e2e_latency_us"],
                    "post15_peak_time_s": post_peak["time_from_kill_s"],
                    "first_new_source_after_kill_s": (
                        fresh["time_from_kill_s"] if fresh else ""
                    ),
                    "arrival_timestamp_regressions": regressions,
                    "restart_observed_delay_s": f"{restart_delay_s:.6f}",
                    "series_csv": str(series_path),
                })

    if produced_series != expected_series or produced_series != 70:
        raise RuntimeError(
            f"expected 70 series, produced {produced_series} (computed {expected_series})"
        )

    manifest_fields = tuple(manifest[0])
    with manifest_path.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=manifest_fields)
        writer.writeheader()
        writer.writerows(manifest)

    summary_fields = tuple(summaries[0])
    with summary_path.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=summary_fields)
        writer.writeheader()
        writer.writerows(summaries)

    print(f"events={len(events)} series={produced_series} summaries={len(summaries)}")
    print(combined_path)
    print(summary_path)
    print(manifest_path)


if __name__ == "__main__":
    main()
