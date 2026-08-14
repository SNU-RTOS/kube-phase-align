#!/usr/bin/env python3
import csv
from pathlib import Path

ROOT = Path(__file__).resolve().parent
BATCH1 = ROOT / "final_fault_20260813"
BATCH2 = ROOT / "final_fault_20260813_batch2"


def load(path):
    with path.open(newline="") as handle:
        return list(csv.DictReader(handle))


def key(row):
    return (
        row["benchmark"], row["mode"], row["run"], row["pod"],
        row["kill_monotonic_us"], row["restart_observed_monotonic_us"],
    )


def normalized(row, batch, included, note):
    kill_us = int(row["kill_monotonic_us"])
    observed_us = int(row["restart_observed_monotonic_us"])
    return {
        "batch": batch,
        "included_in_final_results": "true" if included else "false",
        "exclusion_note": note,
        "benchmark": row["benchmark"],
        "mode": row["mode"],
        "run": row["run"],
        "pod": row["pod"],
        "kill_utc": row["kill_utc"],
        "ready_monotonic_us": row["ready_monotonic_us"],
        "kill_monotonic_us": row["kill_monotonic_us"],
        "restart_observed_monotonic_us": row["restart_observed_monotonic_us"],
        "restart_observed_delay_us": observed_us - kill_us,
        "restart_observed_delay_ms": f"{(observed_us - kill_us) / 1000:.3f}",
        "restart_observed_delay_s": f"{(observed_us - kill_us) / 1_000_000:.6f}",
        "restart_before": row["restart_before"],
        "restart_after": row["restart_after"],
    }


def main():
    valid1 = load(BATCH1 / "fault_events.csv")
    attempts1 = load(BATCH1 / "fault_events_attempts_before_waters_rerun.csv")
    valid2 = load(BATCH2 / "fault_events.csv")
    valid1_keys = {key(row) for row in valid1}

    rows = [normalized(row, "batch1", True, "") for row in valid1]
    rows.extend(normalized(row, "batch2", True, "") for row in valid2)
    for row in attempts1:
        if key(row) not in valid1_keys:
            rows.append(normalized(
                row,
                "batch1-discarded-attempt",
                False,
                "restart observed, but kill occurred after logger E2E collection",
            ))

    rows.sort(key=lambda row: int(row["kill_monotonic_us"]))
    if len(rows) != 50:
        raise RuntimeError(f"expected 50 unique observations, got {len(rows)}")
    output = ROOT / "all_restart_observations_20260813.csv"
    with output.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=tuple(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    print(output)
    print(f"observations={len(rows)} included={sum(r['included_in_final_results'] == 'true' for r in rows)}")


if __name__ == "__main__":
    main()
