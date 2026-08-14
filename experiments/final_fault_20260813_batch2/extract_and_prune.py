#!/usr/bin/env python3
import csv
from pathlib import Path
from statistics import mean

OUT = Path(__file__).resolve().parent
TARGET_CHAIN = {"rtss2021": 1, "waters2019": 3, "autonomous-robot": 2}
FIELDS = (
    "benchmark", "mode", "run", "chain_id", "time_from_kill_s",
    "task_name", "chain_type", "chain_start_id", "arrival_time_us",
    "completion_time_us", "e2e_latency_us",
)


def read_csv(path):
    with path.open(newline="") as handle:
        return list(csv.DictReader(handle))


def main():
    events = read_csv(OUT / "fault_events.csv")
    groups = read_csv(OUT / "group_manifest.csv")
    if len(events) != 27 or len(groups) != 9:
        raise RuntimeError(f"expected 27 events and 9 groups, got {len(events)} and {len(groups)}")

    event_map = {(r["benchmark"], r["mode"], int(r["run"])): r for r in events}
    if len(event_map) != 27:
        raise RuntimeError("duplicate benchmark/mode/run fault event")

    series_dir = OUT / "timeseries"
    series_dir.mkdir(exist_ok=True)
    combined_path = OUT / "selected_e2e_timeseries_kill_pm15s.csv"
    summary_path = OUT / "summary.csv"
    summaries = []
    prune = []
    verification_errors = []

    with combined_path.open("w", newline="") as combined_handle:
        combined = csv.DictWriter(combined_handle, fieldnames=FIELDS)
        combined.writeheader()

        for group in groups:
            benchmark = group["benchmark"]
            mode = group["mode"]
            result_dir = Path(group["result_dir"])
            selected = TARGET_CHAIN[benchmark]
            for run in range(1, 4):
                event = event_map[(benchmark, mode, run)]
                if event["restart_before"] != "0" or event["restart_after"] != "1":
                    raise RuntimeError(f"invalid restart event: {event}")
                run_dir = result_dir / f"scenario1_run_{run}"
                verification = (run_dir / "verification.txt").read_text().splitlines()
                unexpected = [
                    line for line in verification
                    if line.startswith("FAIL:") and "restartCount=1" not in line
                ]
                if unexpected:
                    verification_errors.append((str(run_dir), unexpected))

                source = run_dir / f"e2e_chain_{selected}.csv"
                rows = read_csv(source)
                kill_us = float(event["kill_monotonic_us"])
                window = []
                for row in rows:
                    relative = (float(row["completion_time_us"]) - kill_us) / 1_000_000.0
                    if -15.0 <= relative <= 15.0:
                        item = {
                            "benchmark": benchmark,
                            "mode": mode,
                            "run": run,
                            "chain_id": selected,
                            "time_from_kill_s": f"{relative:.6f}",
                            "task_name": row["task_name"],
                            "chain_type": row["chain_type"],
                            "chain_start_id": row["chain_start_id"],
                            "arrival_time_us": row["arrival_time_us"],
                            "completion_time_us": row["completion_time_us"],
                            "e2e_latency_us": row["e2e_latency_us"],
                        }
                        window.append(item)
                pre = [x for x in window if float(x["time_from_kill_s"]) < 0.0]
                post = [x for x in window if float(x["time_from_kill_s"]) >= 0.0]
                if not pre or not post:
                    raise RuntimeError(f"missing pre/post kill samples: {source}")

                arrivals = [float(x["arrival_time_us"]) for x in window]
                regressions = sum(b < a for a, b in zip(arrivals, arrivals[1:]))
                peak = max(post, key=lambda x: float(x["e2e_latency_us"]))
                restart_delay = (
                    float(event["restart_observed_monotonic_us"]) - kill_us
                ) / 1_000_000.0
                summaries.append({
                    "benchmark": benchmark,
                    "mode": mode,
                    "run": run,
                    "chain_id": selected,
                    "samples_pm15s": len(window),
                    "pre_mean_e2e_us": f"{mean(float(x['e2e_latency_us']) for x in pre):.3f}",
                    "post_peak_e2e_us": peak["e2e_latency_us"],
                    "post_peak_time_s": peak["time_from_kill_s"],
                    "arrival_timestamp_regressions": regressions,
                    "restart_observed_delay_s": f"{restart_delay:.6f}",
                    "raw_selected_csv": str(source),
                })

                output = series_dir / f"{benchmark}_{mode}_run{run}_chain{selected}.csv"
                with output.open("w", newline="") as handle:
                    writer = csv.DictWriter(handle, fieldnames=FIELDS)
                    writer.writeheader()
                    writer.writerows(window)
                combined.writerows(window)

                for path in run_dir.glob("e2e_chain_*.csv"):
                    if path != source:
                        prune.append(path)

    if verification_errors:
        raise RuntimeError(f"unexpected verifier failures: {verification_errors}")
    if len(summaries) != 27:
        raise RuntimeError(f"expected 27 selected series, got {len(summaries)}")

    with summary_path.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=tuple(summaries[0]))
        writer.writeheader()
        writer.writerows(summaries)

    # Destructive step is deliberately last, after every selected series and
    # verifier has been validated and normalized outputs have been written.
    for path in prune:
        path.unlink()

    with (OUT / "deleted_nonselected_chain_csvs.txt").open("w") as handle:
        for path in prune:
            handle.write(f"{path}\n")

    print(f"events={len(events)} groups={len(groups)} selected_series={len(summaries)}")
    print(f"deleted_nonselected_chain_csvs={len(prune)}")
    print(combined_path)
    print(summary_path)


if __name__ == "__main__":
    main()
