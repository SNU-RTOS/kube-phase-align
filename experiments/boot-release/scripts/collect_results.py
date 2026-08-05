#!/usr/bin/env python3
"""Capture post-release host metadata and render one authoritative CSV."""

from __future__ import annotations

import argparse
import csv
from datetime import datetime
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import time
from typing import Any


NUMERIC_FIELDS = {
    "schema_version",
    "valid",
    "period_ns",
    "launcher_entry_ns",
    "cgroup_ready_ns",
    "affinity_ready_ns",
    "pre_exec_ns",
    "main_entry_ns",
    "fifo_ready_ns",
    "first_release_ns",
    "realtime_at_release_ns",
    "monotonic_after_realtime_ns",
    "next_target_ns",
    "second_wakeup_ns",
    "second_lateness_ns",
    "clock_resolution_ns",
    "target_cpu",
    "observed_cpu",
    "affinity_cpu_count",
    "scheduler_policy",
    "scheduler_priority",
    "cgroup_ok",
    "launcher_affinity_ok",
    "sleep_result",
}

CSV_FIELDS = [
    "trial",
    "boot_id",
    "valid",
    "invalid_reason",
    "kernel_release",
    "image",
    "image_id",
    "image_cache_state",
    "target_cpu",
    "observed_cpu",
    "affinity_cpu_count",
    "scheduler_policy",
    "scheduler_priority",
    "clock_resolution_ns",
    "period_ns",
    "k3s_start_ns",
    "container_created_ns",
    "container_started_ns",
    "launcher_entry_ns",
    "cgroup_ready_ns",
    "affinity_ready_ns",
    "pre_exec_ns",
    "main_entry_ns",
    "fifo_ready_ns",
    "first_release_ns",
    "next_target_ns",
    "second_wakeup_ns",
    "second_lateness_ns",
    "boot_to_first_release_ns",
    "k3s_to_container_created_ns",
    "container_created_to_started_ns",
    "container_started_to_launcher_ns",
    "launcher_to_pre_exec_ns",
    "pre_exec_to_main_ns",
    "main_to_fifo_ready_ns",
    "fifo_ready_to_first_release_ns",
    "clock_pair_span_ns",
    "metadata_note",
]


def run_json(command: list[str]) -> dict[str, Any] | None:
    try:
        result = subprocess.run(
            command,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        return json.loads(result.stdout)
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError):
        return None


def parse_record(path: Path) -> dict[str, Any]:
    record: dict[str, Any] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if not separator:
            continue
        record[key] = int(value) if key in NUMERIC_FIELDS and value else value
    if record.get("boot_id") != path.stem:
        raise ValueError(f"boot_id mismatch in {path}")
    return record


def k3s_start_ns() -> int | None:
    try:
        result = subprocess.run(
            ["pgrep", "-o", "k3s"],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        pid = int(result.stdout.strip())
        stat = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
        fields_after_comm = stat[stat.rfind(")") + 2 :].split()
        start_ticks = int(fields_after_comm[19])
        return start_ticks * 1_000_000_000 // os.sysconf("SC_CLK_TCK")
    except (OSError, subprocess.CalledProcessError, ValueError, IndexError):
        return None


def timestamp_to_ns(value: Any) -> int | None:
    if isinstance(value, int):
        return value
    if isinstance(value, str) and value:
        try:
            match = re.fullmatch(
                r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})"
                r"(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})",
                value,
            )
            if not match:
                return None
            timezone = "+00:00" if match.group(3) == "Z" else match.group(3)
            seconds = int(
                datetime.fromisoformat(match.group(1) + timezone).timestamp()
            )
            fraction_ns = int((match.group(2) or "").ljust(9, "0"))
            return seconds * 1_000_000_000 + fraction_ns
        except (ValueError, OverflowError):
            return None
    return None


def realtime_to_monotonic(realtime_value: Any, record: dict[str, Any]) -> int | None:
    realtime_ns = timestamp_to_ns(realtime_value)
    if not realtime_ns:
        return None
    before = record.get("first_release_ns")
    after = record.get("monotonic_after_realtime_ns")
    realtime_pair = record.get("realtime_at_release_ns")
    if not all(isinstance(value, int) and value > 0 for value in (before, after, realtime_pair)):
        return None
    midpoint = (before + after) // 2
    return realtime_ns - (realtime_pair - midpoint)


def capture_metadata(results: Path, record: dict[str, Any]) -> dict[str, Any]:
    metadata: dict[str, Any] = {
        "boot_id": record["boot_id"],
        "captured_realtime_ns": time.time_ns(),
        "kernel_release": platform.release(),
        "k3s_start_ns": k3s_start_ns(),
        "image_cache_state": "local-image-policy-never",
        "metadata_note": "",
    }
    pod_list = run_json(
        [
            "kubectl",
            "get",
            "pods",
            "-n",
            "boot-release-metric",
            "-l",
            "app=boot-release-probe",
            "-o",
            "json",
        ]
    )
    if not pod_list or not pod_list.get("items"):
        metadata["metadata_note"] = "pod_metadata_unavailable"
    else:
        pod = pod_list["items"][0]
        statuses = pod.get("status", {}).get("containerStatuses", [])
        if statuses:
            status = statuses[0]
            metadata["image"] = status.get("image", "")
            metadata["image_id"] = status.get("imageID", "")
            container_id = status.get("containerID", "").split("://")[-1]
            inspection = run_json(["crictl", "inspect", "-o", "json", container_id])
            cri_status = (inspection or {}).get("status", {})
            metadata["container_created_realtime_ns"] = cri_status.get("createdAt")
            metadata["container_started_realtime_ns"] = cri_status.get("startedAt")
            metadata["container_created_ns"] = realtime_to_monotonic(
                cri_status.get("createdAt"), record
            )
            metadata["container_started_ns"] = realtime_to_monotonic(
                cri_status.get("startedAt"), record
            )
        else:
            metadata["metadata_note"] = "container_status_unavailable"

    meta_dir = results / "meta"
    meta_dir.mkdir(parents=True, exist_ok=True)
    destination = meta_dir / f"{record['boot_id']}.json"
    temporary = destination.with_suffix(".json.tmp")
    temporary.write_text(
        json.dumps(metadata, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    with temporary.open("rb") as handle:
        os.fsync(handle.fileno())
    temporary.replace(destination)
    return metadata


def difference(row: dict[str, Any], end: str, start: str) -> int | str:
    end_value = row.get(end)
    start_value = row.get(start)
    if isinstance(end_value, int) and isinstance(start_value, int):
        return end_value - start_value
    return ""


def render_csv(results: Path) -> Path:
    records = list((results / "raw").glob("*.record"))
    rows: list[dict[str, Any]] = []
    for record_path in records:
        row = parse_record(record_path)
        meta_path = results / "meta" / f"{row['boot_id']}.json"
        if meta_path.exists():
            row.update(json.loads(meta_path.read_text(encoding="utf-8")))
        row["boot_to_first_release_ns"] = row.get("first_release_ns", "")
        row["k3s_to_container_created_ns"] = difference(
            row, "container_created_ns", "k3s_start_ns"
        )
        row["container_created_to_started_ns"] = difference(
            row, "container_started_ns", "container_created_ns"
        )
        row["container_started_to_launcher_ns"] = difference(
            row, "launcher_entry_ns", "container_started_ns"
        )
        row["launcher_to_pre_exec_ns"] = difference(
            row, "pre_exec_ns", "launcher_entry_ns"
        )
        row["pre_exec_to_main_ns"] = difference(row, "main_entry_ns", "pre_exec_ns")
        row["main_to_fifo_ready_ns"] = difference(
            row, "fifo_ready_ns", "main_entry_ns"
        )
        row["fifo_ready_to_first_release_ns"] = difference(
            row, "first_release_ns", "fifo_ready_ns"
        )
        row["clock_pair_span_ns"] = difference(
            row, "monotonic_after_realtime_ns", "first_release_ns"
        )
        rows.append(row)

    # boot_id has no chronological ordering. Metadata is persisted immediately
    # after each valid boot, so use its capture time for the run sequence.
    rows.sort(
        key=lambda row: (
            row.get("captured_realtime_ns", 2**63 - 1),
            row.get("boot_id", ""),
        )
    )
    for trial, row in enumerate(rows, start=1):
        row["trial"] = trial

    destination = results / "boot_release_metrics.csv"
    temporary = destination.with_suffix(".csv.tmp")
    with temporary.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=CSV_FIELDS, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)
        handle.flush()
        os.fsync(handle.fileno())
    temporary.replace(destination)
    return destination


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--results",
        type=Path,
        default=Path(__file__).resolve().parents[1] / "results",
    )
    parser.add_argument("--capture-current", action="store_true")
    args = parser.parse_args()

    if args.capture_current:
        boot_id = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        record_path = args.results / "raw" / f"{boot_id}.record"
        if not record_path.exists():
            raise SystemExit(f"current boot record is missing: {record_path}")
        capture_metadata(args.results, parse_record(record_path))

    destination = render_csv(args.results)
    print(destination)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
