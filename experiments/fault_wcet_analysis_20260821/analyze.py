#!/usr/bin/env python3
import csv
from collections import defaultdict
from pathlib import Path
from statistics import mean

ROOT = Path(__file__).resolve().parents[2]
OUT = Path(__file__).resolve().parent
DATASETS = (
    ("final_fault_20260813", ROOT / "experiments/final_fault_20260813/e2e_timeseries_kill_pm15s.csv",
     ROOT / "experiments/final_fault_20260813/fault_events.csv"),
    ("final_fault_20260813_batch2", ROOT / "experiments/final_fault_20260813_batch2/selected_e2e_timeseries_kill_pm15s.csv",
     ROOT / "experiments/final_fault_20260813_batch2/fault_events.csv"),
)
SINK_PERIOD_US = {"rtss2021": 10_000, "waters2019": 5_000, "autonomous-robot": 40_000}
KILLED_TASK = {"rtss2021": "planning", "waters2019": "planner", "autonomous-robot": "path-planning"}
SINK_TASK = {"rtss2021": "control", "waters2019": "dasm", "autonomous-robot": "mpc"}


def rows(path):
    with path.open(newline="") as handle:
        return list(csv.DictReader(handle))


def main():
    details = []
    groups = defaultdict(list)
    for batch, data_path, event_path in DATASETS:
        events = {
            (x["benchmark"], x["mode"], x["run"]): x
            for x in rows(event_path)
        }
        series = defaultdict(list)
        for x in rows(data_path):
            key = (x["benchmark"], x["mode"], x["run"], x["chain_id"])
            series[key].append({
                "relative_s": float(x["time_from_kill_s"]),
                "arrival_us": float(x["arrival_time_us"]),
                "completion_us": float(x["completion_time_us"]),
                "e2e_us": float(x["e2e_latency_us"]),
            })

        for key, values in series.items():
            benchmark, mode, run, chain = key
            values.sort(key=lambda x: x["completion_us"])
            period = SINK_PERIOD_US[benchmark]
            gaps = [
                b["completion_us"] - a["completion_us"]
                for a, b in zip(values, values[1:])
            ]
            peak_index = max(range(len(values)), key=lambda i: values[i]["e2e_us"])
            peak = values[peak_index]
            left = peak_index
            right = peak_index
            while left > 0 and values[left - 1]["arrival_us"] == peak["arrival_us"]:
                left -= 1
            while right + 1 < len(values) and values[right + 1]["arrival_us"] == peak["arrival_us"]:
                right += 1
            stale_span_us = values[right]["completion_us"] - values[left]["completion_us"]
            event = events[(benchmark, mode, run)]
            restart_delay_us = (
                float(event["restart_observed_monotonic_us"]) - float(event["kill_monotonic_us"])
            )
            item = {
                "batch": batch,
                "benchmark": benchmark,
                "mode": mode,
                "run": run,
                "chain_id": chain,
                "killed_task": KILLED_TASK[benchmark],
                "sink_task": SINK_TASK[benchmark],
                "sink_period_us": period,
                "samples": len(values),
                "max_e2e_us": f"{peak['e2e_us']:.3f}",
                "max_e2e_time_from_kill_s": f"{peak['relative_s']:.6f}",
                "peak_after_kill": str(peak["relative_s"] >= 0).lower(),
                "peak_same_arrival_sample_count": right - left + 1,
                "peak_same_arrival_span_s": f"{stale_span_us / 1_000_000:.6f}",
                "peak_caused_by_repeated_arrival": str(right > left).lower(),
                "max_sink_completion_gap_us": f"{max(gaps):.3f}",
                "max_sink_gap_over_period": f"{max(gaps) / period:.6f}",
                "sink_gap_over_1_5_period_count": sum(g > 1.5 * period for g in gaps),
                "restart_observed_delay_s": f"{restart_delay_us / 1_000_000:.6f}",
            }
            details.append(item)
            groups[(batch, benchmark, mode)].append(item)

    detail_path = OUT / "per_series_evidence.csv"
    with detail_path.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=tuple(details[0]))
        writer.writeheader()
        writer.writerows(details)

    summary = []
    for (batch, benchmark, mode), items in sorted(groups.items()):
        summary.append({
            "batch": batch,
            "benchmark": benchmark,
            "mode": mode,
            "series_count": len(items),
            "max_mrda_ms": f"{max(float(x['max_e2e_us']) for x in items) / 1000:.3f}",
            "max_peak_stale_span_s": f"{max(float(x['peak_same_arrival_span_s']) for x in items):.6f}",
            "peaks_with_repeated_arrival": sum(x["peak_caused_by_repeated_arrival"] == "true" for x in items),
            "peaks_after_kill": sum(x["peak_after_kill"] == "true" for x in items),
            "max_sink_completion_gap_us": f"{max(float(x['max_sink_completion_gap_us']) for x in items):.3f}",
            "max_sink_gap_over_period": f"{max(float(x['max_sink_gap_over_period']) for x in items):.6f}",
            "sink_gap_over_1_5_period_count": sum(int(x["sink_gap_over_1_5_period_count"]) for x in items),
            "mean_restart_observed_delay_s": f"{mean(float(x['restart_observed_delay_s']) for x in items):.6f}",
        })
    summary_path = OUT / "group_summary.csv"
    with summary_path.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=tuple(summary[0]))
        writer.writeheader()
        writer.writerows(summary)

    print(f"series={len(details)} groups={len(summary)}")
    print(detail_path)
    print(summary_path)


if __name__ == "__main__":
    main()
