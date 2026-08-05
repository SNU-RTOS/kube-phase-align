#!/usr/bin/env python3
"""Fail-closed automation for the three release-variability experiments."""

from __future__ import annotations

import argparse
import csv
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import re
import statistics
import subprocess
import sys
import time
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
MATRIX_ROOT = ROOT / "results" / "matrix"
NAMESPACE = "release-variability"
NODE_NAME = "ava"
IMAGE = "127.0.0.1:5000/boot-release-probe:v2"
REGISTRY_CONTAINER = "boot-release-registry"
TARGET_CPU = 63
PERIOD_MS = 500
POLL_SECONDS = 0.02
TIMEOUT_SECONDS = 90

K3S_RESTART_EXPERIMENT = "k3s-runtime-clean-restart-warm"
LIVE_WARM_EXPERIMENT = "live-deploy-warm"
LIVE_COLD_EXPERIMENT = "live-deploy-cold"

TARGET_DIGESTS_PATH = MATRIX_ROOT / "image_descriptor.json"
K3S_RESTART_DEPLOYMENT = "br-k3s-restart"
K3S_KILLALL = "/usr/local/bin/k3s-killall.sh"

NUMERIC_RECORD_FIELDS = {
    "schema_version",
    "valid",
    "period_ns",
    "launcher_entry_ns",
    "cgroup_ready_ns",
    "affinity_ready_ns",
    "pre_exec_ns",
    "main_entry_ns",
    "memory_ready_ns",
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
    "memory_lock_ok",
    "prefault_bytes",
    "prefault_checksum",
    "sched_set_errno",
    "sched_getscheduler_errno",
    "sched_getparam_errno",
    "sleep_result",
}

CSV_FIELDS = [
    "trial",
    "attempt",
    "experiment_id",
    "run_id",
    "boot_id",
    "valid",
    "invalid_reason",
    "kernel_release",
    "node_name",
    "image",
    "image_id",
    "image_manifest_digest",
    "image_config_digest",
    "image_layer_digest",
    "image_uncompressed_digest",
    "image_size_bytes",
    "image_compressed_bytes",
    "image_cache_condition",
    "image_reference_present_before",
    "manifest_present_before",
    "config_present_before",
    "layer_present_before",
    "snapshot_present_before",
    "registry_transport",
    "registry_response_bytes",
    "target_cpu",
    "observed_cpu",
    "affinity_cpu_count",
    "scheduler_policy",
    "scheduler_priority",
    "clock_resolution_ns",
    "period_ns",
    "prefault_bytes",
    "prefault_checksum",
    "cgroup_ok",
    "launcher_affinity_ok",
    "memory_lock_ok",
    "sched_set_errno",
    "sched_getscheduler_errno",
    "sched_getparam_errno",
    "controller_cpu_list",
    "controller_nice",
    "controller_ioprio",
    "controller_entry_ns",
    "k3s_start_ns",
    "k3s_active_enter_ns",
    "api_ready_observed_ns",
    "api_ready_poll_interval_ns",
    "node_ready_observed_ns",
    "precheck_before_ns",
    "precheck_after_ns",
    "submit_before_ns",
    "submit_after_ns",
    "deployment_created_ns",
    "pod_scheduled_ns",
    "image_pulling_event_ns",
    "image_pulled_event_ns",
    "container_created_ns",
    "container_started_ns",
    "launcher_entry_ns",
    "cgroup_ready_ns",
    "affinity_ready_ns",
    "pre_exec_ns",
    "main_entry_ns",
    "memory_ready_ns",
    "fifo_ready_ns",
    "first_release_ns",
    "realtime_at_release_ns",
    "monotonic_after_realtime_ns",
    "next_target_ns",
    "second_wakeup_ns",
    "second_lateness_ns",
    "clock_pair_span_ns",
    "k3s_to_first_release_ns",
    "k3s_to_active_ns",
    "k3s_to_api_ready_observed_ns",
    "k3s_to_node_ready_observed_ns",
    "k3s_to_container_created_ns",
    "submit_call_ns",
    "submit_to_first_release_ns",
    "submit_to_deployment_created_ns",
    "submit_to_pod_scheduled_ns",
    "pod_scheduled_to_container_created_ns",
    "image_pull_event_duration_ns",
    "container_created_to_started_ns",
    "container_started_to_launcher_ns",
    "launcher_to_cgroup_ready_ns",
    "cgroup_to_affinity_ready_ns",
    "affinity_to_pre_exec_ns",
    "pre_exec_to_main_ns",
    "main_to_memory_ready_ns",
    "memory_to_fifo_ready_ns",
    "fifo_ready_to_first_release_ns",
    "pod_uid",
    "container_id",
    "deployment_uid",
    "metadata_note",
    "captured_realtime_ns",
]


class ExperimentError(RuntimeError):
    pass


def require_controller_isolation() -> dict[str, Any]:
    affinity = sorted(os.sched_getaffinity(0))
    nice_value = os.getpriority(os.PRIO_PROCESS, 0)
    ioprio = run(["ionice", "-p", str(os.getpid())], check=False).stdout.strip()
    if affinity != [0] or nice_value != 19 or "idle" not in ioprio.lower():
        raise ExperimentError(
            "controller isolation precondition failed: "
            f"cpus={affinity},nice={nice_value},ioprio={ioprio!r}; "
            "launch with taskset -c 0 nice -n 19 ionice -c 3"
        )
    return {
        "controller_cpu_list": "0",
        "controller_nice": nice_value,
        "controller_ioprio": ioprio,
    }


def run(
    command: list[str],
    *,
    check: bool = True,
    timeout: float | None = None,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        command,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=timeout,
    )
    if check and result.returncode != 0:
        raise ExperimentError(
            f"command failed ({result.returncode}): {' '.join(command)}\n"
            f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}"
        )
    return result


def run_json(command: list[str], *, check: bool = True) -> dict[str, Any]:
    result = run(command, check=check)
    if not result.stdout.strip():
        return {}
    try:
        value = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise ExperimentError(f"invalid JSON from {' '.join(command)}: {exc}") from exc
    if not isinstance(value, dict):
        raise ExperimentError(f"expected JSON object from {' '.join(command)}")
    return value


def atomic_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + f".tmp.{os.getpid()}")
    temporary.write_text(
        json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    with temporary.open("rb") as handle:
        os.fsync(handle.fileno())
    temporary.replace(path)
    directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)


def monotonic_ns() -> int:
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC)


def clock_pair() -> dict[str, int]:
    before = monotonic_ns()
    realtime = time.time_ns()
    after = monotonic_ns()
    return {
        "monotonic_before_ns": before,
        "realtime_ns": realtime,
        "monotonic_after_ns": after,
        "span_ns": after - before,
    }


def parse_record(path: Path) -> dict[str, Any]:
    record: dict[str, Any] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if not separator:
            continue
        record[key] = int(value) if key in NUMERIC_RECORD_FIELDS and value else value
    if not record:
        raise ExperimentError(f"empty record: {path}")
    return record


def validate_record(
    record: dict[str, Any], experiment_id: str, run_id: str
) -> list[str]:
    reasons: list[str] = []
    expected = {
        "schema_version": 2,
        "valid": 1,
        "target_cpu": TARGET_CPU,
        "observed_cpu": TARGET_CPU,
        "affinity_cpu_count": 1,
        "scheduler_policy": 1,
        "scheduler_priority": 99,
        "cgroup_ok": 1,
        "launcher_affinity_ok": 1,
        "memory_lock_ok": 1,
        "period_ns": PERIOD_MS * 1_000_000,
        "prefault_bytes": 64 * 1024,
    }
    for key, expected_value in expected.items():
        if record.get(key) != expected_value:
            reasons.append(f"{key}={record.get(key)!r},expected={expected_value!r}")
    if record.get("experiment_id") != experiment_id:
        reasons.append("experiment_id_mismatch")
    if record.get("run_id") != run_id:
        reasons.append("run_id_mismatch")
    first = record.get("first_release_ns")
    target = record.get("next_target_ns")
    wake = record.get("second_wakeup_ns")
    if not all(isinstance(value, int) and value > 0 for value in (first, target, wake)):
        reasons.append("timestamp_missing")
    else:
        if target - first != PERIOD_MS * 1_000_000:
            reasons.append("period_arithmetic_invalid")
        if wake < target:
            reasons.append("early_wakeup")
    return reasons


def parse_rfc3339_ns(value: Any) -> int | None:
    if not isinstance(value, str) or not value:
        return None
    match = re.fullmatch(
        r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})"
        r"(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})",
        value,
    )
    if not match:
        return None
    zone = "+00:00" if match.group(3) == "Z" else match.group(3)
    seconds = int(datetime.fromisoformat(match.group(1) + zone).timestamp())
    fraction = int((match.group(2) or "").ljust(9, "0"))
    return seconds * 1_000_000_000 + fraction


def realtime_to_monotonic(realtime_value: Any, record: dict[str, Any]) -> int | None:
    realtime_ns = (
        realtime_value
        if isinstance(realtime_value, int)
        else parse_rfc3339_ns(realtime_value)
    )
    first = record.get("first_release_ns")
    after = record.get("monotonic_after_realtime_ns")
    paired_realtime = record.get("realtime_at_release_ns")
    if not all(
        isinstance(value, int) and value > 0
        for value in (realtime_ns, first, after, paired_realtime)
    ):
        return None
    midpoint = (first + after) // 2
    return realtime_ns - (paired_realtime - midpoint)


def proc_k3s_start_ns() -> int | None:
    result = run(["pgrep", "-o", "k3s"], check=False)
    if result.returncode != 0 or not result.stdout.strip():
        return None
    try:
        pid = int(result.stdout.strip())
        stat = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
        fields = stat[stat.rfind(")") + 2 :].split()
        ticks = int(fields[19])
        return ticks * 1_000_000_000 // os.sysconf("SC_CLK_TCK")
    except (OSError, ValueError, IndexError):
        return None


def systemd_monotonic_property(unit: str, prop: str) -> int | None:
    result = run(
        ["systemctl", "show", unit, f"--property={prop}", "--value"], check=False
    )
    try:
        value_us = int(result.stdout.strip())
    except ValueError:
        return None
    return value_us * 1000 if value_us > 0 else None


def api_ready() -> bool:
    try:
        result = run(["kubectl", "get", "--raw=/readyz"], check=False, timeout=3)
    except subprocess.TimeoutExpired:
        return False
    return result.returncode == 0 and result.stdout.strip() == "ok"


def node_ready() -> bool:
    try:
        result = run(
            [
                "kubectl",
                "get",
                "node",
                NODE_NAME,
                "-o",
                "jsonpath={.status.conditions[?(@.type=='Ready')].status}",
            ],
            check=False,
            timeout=3,
        )
    except subprocess.TimeoutExpired:
        return False
    return result.returncode == 0 and result.stdout.strip() == "True"


def wait_condition(predicate: Any, timeout: float, description: str) -> int:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return monotonic_ns()
        time.sleep(0.1)
    raise ExperimentError(f"timeout waiting for {description}")


def image_descriptor() -> dict[str, Any]:
    if not TARGET_DIGESTS_PATH.exists():
        raise ExperimentError(f"missing image descriptor: {TARGET_DIGESTS_PATH}")
    value = json.loads(TARGET_DIGESTS_PATH.read_text(encoding="utf-8"))
    if not isinstance(value, dict):
        raise ExperimentError("image descriptor is not an object")
    return value


def image_state() -> dict[str, int]:
    descriptor = image_descriptor()
    images = run(["k3s", "ctr", "-n", "k8s.io", "images", "list"], check=True).stdout
    content = run(["k3s", "ctr", "-n", "k8s.io", "content", "ls"], check=True).stdout
    snapshots = run(
        ["k3s", "ctr", "-n", "k8s.io", "snapshots", "ls"], check=True
    ).stdout
    return {
        "image_reference_present_before": int(IMAGE in images),
        "manifest_present_before": int(descriptor["manifest_digest"] in content),
        "config_present_before": int(descriptor["config_digest"] in content),
        "layer_present_before": int(descriptor["layer_digest"] in content),
        "snapshot_present_before": int(
            descriptor["uncompressed_digest"] in snapshots
        ),
    }


def require_image_state(condition: str) -> dict[str, int]:
    state = image_state()
    expected = 1 if condition == "warm" else 0
    failures = [key for key, value in state.items() if value != expected]
    if failures:
        raise ExperimentError(
            f"{condition} image precondition failed: {failures}; state={state}"
        )
    return state


def remove_target_image() -> None:
    run(["crictl", "rmi", IMAGE], check=False)
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        state = image_state()
        if all(value == 0 for value in state.values()):
            return
        time.sleep(0.1)
    raise ExperimentError(f"target image content did not disappear: {image_state()}")


def pull_target_image() -> None:
    run(
        [
            "k3s",
            "ctr",
            "-n",
            "k8s.io",
            "images",
            "pull",
            "--plain-http",
            IMAGE,
        ]
    )
    require_image_state("warm")


def result_dir(experiment_id: str) -> Path:
    path = MATRIX_ROOT / experiment_id
    (path / "raw").mkdir(parents=True, exist_ok=True)
    (path / "meta").mkdir(parents=True, exist_ok=True)
    (path / "events").mkdir(parents=True, exist_ok=True)
    (path / "registry").mkdir(parents=True, exist_ok=True)
    return path


def deployment_manifest(
    experiment_id: str,
    output: Path,
    *,
    run_id: str | None,
    image_pull_policy: str,
    deployment_name: str,
) -> dict[str, Any]:
    labels = {
        "app": "release-variability-probe",
        "experiment-id": experiment_id,
    }
    if run_id is not None:
        labels["run-id"] = run_id
    env = [
        {"name": "BR_EXPERIMENT_ID", "value": experiment_id},
        {"name": "BR_TARGET_CPU", "value": str(TARGET_CPU)},
        {"name": "BR_PERIOD_MS", "value": str(PERIOD_MS)},
        {"name": "BR_OUTPUT_DIR", "value": "/results"},
    ]
    if run_id is not None:
        env.append({"name": "BR_RUN_ID", "value": run_id})
    return {
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": {
            "name": deployment_name,
            "namespace": NAMESPACE,
            "labels": labels,
        },
        "spec": {
            "replicas": 1,
            "strategy": {"type": "Recreate"},
            "selector": {"matchLabels": labels},
            "template": {
                "metadata": {"labels": labels},
                "spec": {
                    "nodeName": NODE_NAME,
                    "hostPID": True,
                    "terminationGracePeriodSeconds": 1,
                    "containers": [
                        {
                            "name": "probe",
                            "image": IMAGE,
                            "imagePullPolicy": image_pull_policy,
                            "env": env,
                            "securityContext": {
                                "privileged": True,
                                "runAsUser": 0,
                                "capabilities": {
                                    "add": [
                                        "IPC_LOCK",
                                        "SYS_ADMIN",
                                        "SYS_NICE",
                                        "SYS_RESOURCE",
                                    ]
                                },
                            },
                            "volumeMounts": [
                                {"name": "results", "mountPath": "/results"},
                                {
                                    "name": "host-cgroup",
                                    "mountPath": "/host-cgroup",
                                },
                                {
                                    "name": "host-kernel-sys",
                                    "mountPath": "/host-proc-sys-kernel",
                                },
                            ],
                        }
                    ],
                    "volumes": [
                        {
                            "name": "results",
                            "hostPath": {
                                "path": str(output),
                                "type": "DirectoryOrCreate",
                            },
                        },
                        {
                            "name": "host-cgroup",
                            "hostPath": {
                                "path": "/sys/fs/cgroup/cpu,cpuacct",
                                "type": "Directory",
                            },
                        },
                        {
                            "name": "host-kernel-sys",
                            "hostPath": {
                                "path": "/proc/sys/kernel",
                                "type": "Directory",
                            },
                        },
                    ],
                },
            },
        },
    }


def kubectl_create(manifest: dict[str, Any]) -> tuple[int, int, dict[str, Any]]:
    before = monotonic_ns()
    result = subprocess.run(
        ["kubectl", "create", "-f", "-", "-o", "json"],
        input=json.dumps(manifest),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    after = monotonic_ns()
    if result.returncode != 0:
        raise ExperimentError(
            f"kubectl create failed: {result.stderr}\n{result.stdout}"
        )
    return before, after, json.loads(result.stdout)


def get_probe_pod(selector: str) -> dict[str, Any]:
    pods = run_json(
        [
            "kubectl",
            "get",
            "pods",
            "-n",
            NAMESPACE,
            "-l",
            selector,
            "-o",
            "json",
        ]
    ).get("items", [])
    if not pods:
        raise ExperimentError(f"probe pod unavailable for selector {selector}")
    pods.sort(key=lambda item: item.get("metadata", {}).get("creationTimestamp", ""))
    return pods[-1]


def event_timestamp(item: dict[str, Any]) -> Any:
    return (
        item.get("eventTime")
        or item.get("lastTimestamp")
        or item.get("firstTimestamp")
        or item.get("metadata", {}).get("creationTimestamp")
    )


def capture_metadata(
    experiment_id: str,
    run_id: str,
    record: dict[str, Any],
    base: dict[str, Any],
    *,
    selector: str,
) -> dict[str, Any]:
    descriptor = image_descriptor()
    deadline = time.monotonic() + 10
    pod: dict[str, Any] = {}
    status: dict[str, Any] = {}
    container_id = ""
    while time.monotonic() < deadline:
        pod = get_probe_pod(selector)
        statuses = pod.get("status", {}).get("containerStatuses", [])
        if statuses:
            status = statuses[0]
            container_id = status.get("containerID", "").split("://")[-1]
            if container_id:
                break
        time.sleep(0.05)
    if not container_id:
        raise ExperimentError("container ID missing after 10-second status retry")
    pod_meta = pod.get("metadata", {})
    pod_status = pod.get("status", {})
    inspection = run_json(["crictl", "inspect", "-o", "json", container_id])
    cri = inspection.get("status", {})

    events = run_json(
        [
            "kubectl",
            "get",
            "events",
            "-n",
            NAMESPACE,
            "--field-selector",
            f"involvedObject.uid={pod_meta.get('uid', '')}",
            "-o",
            "json",
        ]
    )
    event_path = result_dir(experiment_id) / "events" / f"{run_id}.json"
    atomic_json(event_path, events)
    by_reason: dict[str, Any] = {}
    for item in events.get("items", []):
        reason = item.get("reason", "")
        if reason:
            by_reason[reason] = event_timestamp(item)

    scheduled_realtime: Any = None
    for condition in pod_status.get("conditions", []):
        if condition.get("type") == "PodScheduled" and condition.get("status") == "True":
            scheduled_realtime = condition.get("lastTransitionTime")

    metadata: dict[str, Any] = {
        **base,
        "experiment_id": experiment_id,
        "run_id": run_id,
        "boot_id": record.get("boot_id"),
        "kernel_release": platform.release(),
        "node_name": pod.get("spec", {}).get("nodeName", ""),
        "image": status.get("image", ""),
        "image_id": status.get("imageID", ""),
        "image_manifest_digest": descriptor["manifest_digest"],
        "image_config_digest": descriptor["config_digest"],
        "image_layer_digest": descriptor["layer_digest"],
        "image_uncompressed_digest": descriptor["uncompressed_digest"],
        "image_size_bytes": descriptor["image_size_bytes"],
        "image_compressed_bytes": descriptor["image_compressed_bytes"],
        "pod_uid": pod_meta.get("uid", ""),
        "container_id": container_id,
        "deployment_created_realtime": base.get("deployment_created_realtime"),
        "pod_scheduled_realtime": scheduled_realtime,
        "image_pulling_event_realtime": by_reason.get("Pulling"),
        "image_pulled_event_realtime": by_reason.get("Pulled"),
        "container_created_realtime_ns": cri.get("createdAt"),
        "container_started_realtime_ns": cri.get("startedAt"),
        "deployment_created_ns": realtime_to_monotonic(
            base.get("deployment_created_realtime"), record
        ),
        "pod_scheduled_ns": realtime_to_monotonic(scheduled_realtime, record),
        "image_pulling_event_ns": realtime_to_monotonic(
            by_reason.get("Pulling"), record
        ),
        "image_pulled_event_ns": realtime_to_monotonic(
            by_reason.get("Pulled"), record
        ),
        "container_created_ns": realtime_to_monotonic(cri.get("createdAt"), record),
        "container_started_ns": realtime_to_monotonic(cri.get("startedAt"), record),
        "captured_realtime_ns": time.time_ns(),
        "metadata_note": (
            "Kubernetes Event timestamps are auxiliary and may have coarse precision"
        ),
    }
    atomic_json(result_dir(experiment_id) / "meta" / f"{run_id}.json", metadata)
    return metadata


def difference(row: dict[str, Any], end: str, start: str) -> int | str:
    end_value = row.get(end)
    start_value = row.get(start)
    if isinstance(end_value, int) and isinstance(start_value, int):
        return end_value - start_value
    return ""


def render_csv(experiment_id: str) -> Path:
    output = result_dir(experiment_id)
    rows: list[dict[str, Any]] = []
    for record_path in (output / "raw").glob("*.record"):
        record = parse_record(record_path)
        run_id = str(record.get("run_id", record_path.stem))
        row = dict(record)
        meta_path = output / "meta" / f"{run_id}.json"
        if meta_path.exists():
            row.update(json.loads(meta_path.read_text(encoding="utf-8")))
        row["clock_pair_span_ns"] = difference(
            row, "monotonic_after_realtime_ns", "first_release_ns"
        )
        row["k3s_to_first_release_ns"] = difference(
            row, "first_release_ns", "k3s_start_ns"
        )
        row["k3s_to_active_ns"] = difference(
            row, "k3s_active_enter_ns", "k3s_start_ns"
        )
        row["k3s_to_api_ready_observed_ns"] = difference(
            row, "api_ready_observed_ns", "k3s_start_ns"
        )
        row["k3s_to_node_ready_observed_ns"] = difference(
            row, "node_ready_observed_ns", "k3s_start_ns"
        )
        row["k3s_to_container_created_ns"] = difference(
            row, "container_created_ns", "k3s_start_ns"
        )
        row["submit_call_ns"] = difference(row, "submit_after_ns", "submit_before_ns")
        row["submit_to_first_release_ns"] = difference(
            row, "first_release_ns", "submit_before_ns"
        )
        row["submit_to_deployment_created_ns"] = difference(
            row, "deployment_created_ns", "submit_before_ns"
        )
        row["submit_to_pod_scheduled_ns"] = difference(
            row, "pod_scheduled_ns", "submit_before_ns"
        )
        row["pod_scheduled_to_container_created_ns"] = difference(
            row, "container_created_ns", "pod_scheduled_ns"
        )
        row["image_pull_event_duration_ns"] = difference(
            row, "image_pulled_event_ns", "image_pulling_event_ns"
        )
        row["container_created_to_started_ns"] = difference(
            row, "container_started_ns", "container_created_ns"
        )
        row["container_started_to_launcher_ns"] = difference(
            row, "launcher_entry_ns", "container_started_ns"
        )
        row["launcher_to_cgroup_ready_ns"] = difference(
            row, "cgroup_ready_ns", "launcher_entry_ns"
        )
        row["cgroup_to_affinity_ready_ns"] = difference(
            row, "affinity_ready_ns", "cgroup_ready_ns"
        )
        row["affinity_to_pre_exec_ns"] = difference(
            row, "pre_exec_ns", "affinity_ready_ns"
        )
        row["pre_exec_to_main_ns"] = difference(row, "main_entry_ns", "pre_exec_ns")
        row["main_to_memory_ready_ns"] = difference(
            row, "memory_ready_ns", "main_entry_ns"
        )
        row["memory_to_fifo_ready_ns"] = difference(
            row, "fifo_ready_ns", "memory_ready_ns"
        )
        row["fifo_ready_to_first_release_ns"] = difference(
            row, "first_release_ns", "fifo_ready_ns"
        )
        rows.append(row)
    rows.sort(
        key=lambda row: (
            row.get("attempt", 2**31 - 1),
            row.get("captured_realtime_ns", 2**63 - 1),
            row.get("run_id", ""),
        )
    )
    valid_trial = 0
    for row in rows:
        if row.get("valid") == 1 and not row.get("invalid_reason"):
            valid_trial += 1
            row["trial"] = valid_trial
        else:
            row["trial"] = ""
    destination = output / "metrics.csv"
    temporary = destination.with_suffix(".csv.tmp")
    with temporary.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=CSV_FIELDS, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)
        handle.flush()
        os.fsync(handle.fileno())
    temporary.replace(destination)
    return destination


def wait_for_record(path: Path, timeout: float = TIMEOUT_SECONDS) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if path.exists():
            return parse_record(path)
        time.sleep(POLL_SECONDS)
    raise ExperimentError(f"record timeout: {path}")


def delete_deployment(name: str) -> None:
    run(
        [
            "kubectl",
            "delete",
            "deployment",
            name,
            "-n",
            NAMESPACE,
            "--ignore-not-found=true",
            "--wait=true",
            "--timeout=60s",
        ],
        check=False,
    )


def wait_no_probe_pods() -> None:
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        pods = run_json(
            [
                "kubectl",
                "get",
                "pods",
                "-n",
                NAMESPACE,
                "-l",
                "app=release-variability-probe",
                "-o",
                "json",
            ],
            check=False,
        ).get("items", [])
        if not pods:
            return
        time.sleep(0.1)
    raise ExperimentError("probe pods remained after deployment deletion")


def wait_no_k3s_runtime_processes() -> None:
    """Fail unless the K3s server, target probe, and K3s-owned shims are gone."""
    deadline = time.monotonic() + 20
    patterns = (
        r"(^|/)k3s server(?: |$)",
        r"/boot-release-probe(?: |$)",
        r"/var/lib/rancher/k3s/data/.*/containerd-shim-runc-v2",
    )
    while time.monotonic() < deadline:
        process_table = run(["ps", "-eo", "pid=,args="]).stdout
        matches = [
            line.strip()
            for line in process_table.splitlines()
            if any(re.search(pattern, line) for pattern in patterns)
        ]
        if (
            run(["systemctl", "is-active", "k3s"], check=False).stdout.strip()
            == "inactive"
            and not matches
        ):
            return
        time.sleep(0.1)
    raise ExperimentError(
        "K3s runtime-clean precondition failed; residual processes:\n"
        + "\n".join(matches)
    )


def registry_logs_since(realtime_ns: int) -> str:
    since = datetime.fromtimestamp(
        realtime_ns / 1_000_000_000, tz=timezone.utc
    ).isoformat().replace("+00:00", "Z")
    return run(
        ["docker", "logs", "--since", since, REGISTRY_CONTAINER], check=False
    ).stdout + run(
        ["docker", "logs", "--since", since, REGISTRY_CONTAINER], check=False
    ).stderr


def registry_response_bytes(log_text: str) -> int:
    total = 0
    for line in log_text.splitlines():
        for pattern in (
            r"http\.response\.written=(\d+)",
            r'"written":\s*(\d+)',
        ):
            match = re.search(pattern, line)
            if match:
                total += int(match.group(1))
                break
    return total


def ensure_namespace() -> None:
    manifest = {
        "apiVersion": "v1",
        "kind": "Namespace",
        "metadata": {"name": NAMESPACE},
    }
    subprocess.run(
        ["kubectl", "apply", "-f", "-"],
        input=json.dumps(manifest),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
    )


def run_live(experiment_id: str, target_valid: int) -> None:
    if experiment_id not in (LIVE_WARM_EXPERIMENT, LIVE_COLD_EXPERIMENT):
        raise ExperimentError("run-live supports only live warm/cold experiments")
    output = result_dir(experiment_id)
    ensure_namespace()
    wait_condition(api_ready, 30, "K3s API ready")
    wait_condition(node_ready, 30, "node Ready")
    existing_valid = 0
    for path in (output / "raw").glob("*.record"):
        record = parse_record(path)
        run_id = str(record.get("run_id", ""))
        meta_path = output / "meta" / f"{run_id}.json"
        metadata = (
            json.loads(meta_path.read_text(encoding="utf-8"))
            if meta_path.exists()
            else {}
        )
        if (
            record.get("valid") == 1
            and metadata.get("valid", 1) == 1
            and metadata.get("submit_before_ns")
            and metadata.get("container_created_ns")
            and not validate_record(record, experiment_id, run_id)
        ):
            existing_valid += 1
    attempt = len(list((output / "raw").glob("*.record")))

    while existing_valid < target_valid:
        attempt += 1
        run_id = (
            ("warm" if experiment_id == LIVE_WARM_EXPERIMENT else "cold")
            + f"-a{attempt:03d}"
        )
        deployment_name = f"br-{run_id}"
        delete_deployment(deployment_name)
        wait_no_probe_pods()

        if experiment_id == LIVE_WARM_EXPERIMENT:
            pull_target_image()
            cache_state = require_image_state("warm")
            policy = "Never"
            cache_condition = "all-target-content-and-snapshot-present"
        else:
            remove_target_image()
            cache_state = require_image_state("cold")
            policy = "Always"
            cache_condition = "all-target-content-and-snapshot-absent"

        precheck_before = monotonic_ns()
        if not api_ready() or not node_ready():
            raise ExperimentError("K3s or node stopped being Ready")
        precheck_after = monotonic_ns()
        submit_pair = clock_pair()
        base: dict[str, Any] = {
            "attempt": attempt,
            "image_cache_condition": cache_condition,
            **cache_state,
            "registry_transport": (
                "none-imagePullPolicy-Never"
                if experiment_id == LIVE_WARM_EXPERIMENT
                else "same-board-loopback-http-127.0.0.1:5000"
            ),
            "precheck_before_ns": precheck_before,
            "precheck_after_ns": precheck_after,
            "submit_clock_pair": submit_pair,
            "k3s_start_ns": proc_k3s_start_ns(),
            "k3s_active_enter_ns": systemd_monotonic_property(
                "k3s.service", "ActiveEnterTimestampMonotonic"
            ),
        }
        manifest = deployment_manifest(
            experiment_id,
            output,
            run_id=run_id,
            image_pull_policy=policy,
            deployment_name=deployment_name,
        )
        registry_start_ns = time.time_ns()
        submit_before, submit_after, deployment = kubectl_create(manifest)
        base["submit_before_ns"] = submit_before
        base["submit_after_ns"] = submit_after
        base["deployment_uid"] = deployment.get("metadata", {}).get("uid", "")
        base["deployment_created_realtime"] = deployment.get("metadata", {}).get(
            "creationTimestamp"
        )
        atomic_json(output / "meta" / f"{run_id}.json", base)
        record_path = output / "raw" / f"{run_id}.record"
        record = wait_for_record(record_path)
        reasons = validate_record(record, experiment_id, run_id)
        if reasons:
            record["valid"] = 0
            record["invalid_reason"] = ";".join(reasons)
            base["valid"] = 0
            base["invalid_reason"] = ";".join(reasons)
        metadata = capture_metadata(
            experiment_id,
            run_id,
            record,
            base,
            selector=f"run-id={run_id}",
        )
        if experiment_id == LIVE_COLD_EXPERIMENT:
            log_text = registry_logs_since(registry_start_ns)
            (output / "registry" / f"{run_id}.log").write_text(
                log_text, encoding="utf-8"
            )
            metadata["registry_response_bytes"] = registry_response_bytes(log_text)
            atomic_json(output / "meta" / f"{run_id}.json", metadata)

        if not reasons:
            existing_valid += 1
            print(
                f"{experiment_id}: valid {existing_valid}/{target_valid} "
                f"(attempt {attempt}, run_id={run_id})",
                flush=True,
            )
        else:
            print(
                f"{experiment_id}: INVALID attempt {attempt}: {reasons}",
                file=sys.stderr,
                flush=True,
            )
        render_csv(experiment_id)
        delete_deployment(deployment_name)
        wait_no_probe_pods()
        if reasons:
            raise ExperimentError(
                f"fail-closed after invalid attempt {attempt}: {reasons}"
            )
        time.sleep(0.2)


def run_k3s_restart(target_valid: int) -> None:
    """Measure persisted desired-state reconciliation after a clean K3s restart."""
    experiment_id = K3S_RESTART_EXPERIMENT
    controller_isolation = require_controller_isolation()
    output = result_dir(experiment_id)
    ensure_namespace()
    wait_condition(api_ready, 30, "K3s API ready")
    wait_condition(node_ready, 30, "node Ready")
    require_image_state("warm")

    # Remove only experiment probe Deployments, including the mistakenly created
    # physical-reboot Deployment. No project Deployment is selected by this label.
    run(
        [
            "kubectl",
            "delete",
            "deployment",
            "-n",
            NAMESPACE,
            "-l",
            "app=release-variability-probe",
            "--ignore-not-found=true",
            "--wait=true",
            "--timeout=60s",
        ],
        check=False,
    )
    wait_no_probe_pods()
    manifest = deployment_manifest(
        experiment_id,
        output,
        run_id=None,
        image_pull_policy="Never",
        deployment_name=K3S_RESTART_DEPLOYMENT,
    )
    _, _, created = kubectl_create(manifest)
    deployment_uid = created.get("metadata", {}).get("uid", "")

    # The initial reconciliation is setup only and is not a measured restart.
    current_boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    setup_record = output / "raw" / f"{current_boot}.record"
    wait_for_record(setup_record)
    setup_record.unlink()

    existing_valid = 0
    for path in (output / "raw").glob("*.record"):
        record = parse_record(path)
        run_id = str(record.get("run_id", path.stem))
        meta_path = output / "meta" / f"{run_id}.json"
        metadata = (
            json.loads(meta_path.read_text(encoding="utf-8"))
            if meta_path.exists()
            else {}
        )
        if (
            record.get("valid") == 1
            and metadata.get("valid", 1) == 1
            and metadata.get("k3s_start_ns")
            and metadata.get("container_created_ns")
            and not validate_record(record, experiment_id, run_id)
        ):
            existing_valid += 1
    attempt = len(list((output / "raw").glob("*.record")))

    while existing_valid < target_valid:
        attempt += 1
        run_id = f"restart-a{attempt:03d}"
        record_path = output / "raw" / f"{run_id}.record"
        record_path.unlink(missing_ok=True)

        # Persist a unique run ID in the Deployment template before K3s stops.
        # This necessarily creates one setup Pod; its record is deleted before
        # the measured stop and the process is then verified absent.
        run(
            [
                "kubectl",
                "set",
                "env",
                f"deployment/{K3S_RESTART_DEPLOYMENT}",
                "-n",
                NAMESPACE,
                f"BR_RUN_ID={run_id}",
            ]
        )
        run(
            [
                "kubectl",
                "rollout",
                "status",
                f"deployment/{K3S_RESTART_DEPLOYMENT}",
                "-n",
                NAMESPACE,
                "--timeout=60s",
            ]
        )
        setup = wait_for_record(record_path)
        setup_reasons = validate_record(setup, experiment_id, run_id)
        if setup_reasons:
            raise ExperimentError(f"invalid pre-restart setup probe: {setup_reasons}")
        record_path.unlink()
        (output / "meta" / f"{run_id}.json").unlink(missing_ok=True)
        (output / "events" / f"{run_id}.json").unlink(missing_ok=True)

        cache_state = require_image_state("warm")
        desired_before = run_json(
            [
                "kubectl",
                "get",
                "deployment",
                K3S_RESTART_DEPLOYMENT,
                "-n",
                NAMESPACE,
                "-o",
                "json",
            ]
        )
        if desired_before.get("metadata", {}).get("uid") != deployment_uid:
            raise ExperimentError("Deployment UID changed before K3s restart")

        run([K3S_KILLALL], timeout=60)
        wait_no_k3s_runtime_processes()

        controller_entry = monotonic_ns()
        run(["systemctl", "start", "--no-block", "k3s"])
        wait_condition(
            lambda: proc_k3s_start_ns() is not None, 30, "new K3s process"
        )
        k3s_start = systemd_monotonic_property(
            "k3s.service", "ExecMainStartTimestampMonotonic"
        ) or proc_k3s_start_ns()
        if not k3s_start:
            raise ExperimentError("cannot resolve K3s process start timestamp")
        api_ready_observed = wait_condition(api_ready, 60, "K3s API ready")
        node_ready_observed = wait_condition(node_ready, 60, "node Ready")
        record = wait_for_record(record_path, TIMEOUT_SECONDS)
        reasons = validate_record(record, experiment_id, run_id)

        desired_after = run_json(
            [
                "kubectl",
                "get",
                "deployment",
                K3S_RESTART_DEPLOYMENT,
                "-n",
                NAMESPACE,
                "-o",
                "json",
            ]
        )
        if desired_after.get("metadata", {}).get("uid") != deployment_uid:
            reasons.append("persisted_deployment_uid_changed")
        if desired_after.get("spec", {}).get("template", {}).get("spec", {}).get(
            "containers", [{}]
        )[0].get("env", []) == []:
            reasons.append("persisted_deployment_template_missing")

        base: dict[str, Any] = {
            "attempt": attempt,
            **controller_isolation,
            "controller_entry_ns": controller_entry,
            "k3s_start_ns": k3s_start,
            "k3s_active_enter_ns": systemd_monotonic_property(
                "k3s.service", "ActiveEnterTimestampMonotonic"
            ),
            "api_ready_observed_ns": api_ready_observed,
            "api_ready_poll_interval_ns": 100_000_000,
            "node_ready_observed_ns": node_ready_observed,
            "image_cache_condition": "all-target-content-and-snapshot-present",
            **cache_state,
            "registry_transport": "none-imagePullPolicy-Never",
            "deployment_uid": deployment_uid,
            "deployment_created_realtime": desired_after.get("metadata", {}).get(
                "creationTimestamp"
            ),
            "metadata_note": (
                "OS remained running; k3s-killall removed K3s processes, shims, "
                "mounts, CNI state and interfaces while datastore/image content "
                "persisted; desired Deployment UID verified unchanged"
            ),
        }
        metadata = capture_metadata(
            experiment_id,
            run_id,
            record,
            base,
            selector=f"experiment-id={experiment_id}",
        )
        if reasons:
            metadata["valid"] = 0
            metadata["invalid_reason"] = ";".join(reasons)
            atomic_json(output / "meta" / f"{run_id}.json", metadata)
            render_csv(experiment_id)
            raise ExperimentError(
                f"fail-closed after invalid K3s restart {attempt}: {reasons}"
            )

        existing_valid += 1
        atomic_json(output / "meta" / f"{run_id}.json", metadata)
        render_csv(experiment_id)
        print(
            f"{experiment_id}: valid {existing_valid}/{target_valid} "
            f"(attempt {attempt}, run_id={run_id})",
            flush=True,
        )
        time.sleep(0.2)


def status() -> None:
    data: dict[str, Any] = {}
    for experiment in (
        K3S_RESTART_EXPERIMENT,
        LIVE_WARM_EXPERIMENT,
        LIVE_COLD_EXPERIMENT,
    ):
        output = result_dir(experiment)
        raw = list((output / "raw").glob("*.record"))
        valid = 0
        for path in raw:
            record = parse_record(path)
            run_id = str(record.get("run_id", path.stem))
            meta_path = output / "meta" / f"{run_id}.json"
            metadata = (
                json.loads(meta_path.read_text(encoding="utf-8"))
                if meta_path.exists()
                else {}
            )
            if (
                record.get("valid") == 1
                and metadata.get("valid", 1) == 1
                and (
                    experiment == K3S_RESTART_EXPERIMENT
                    or (
                        metadata.get("submit_before_ns")
                        and metadata.get("container_created_ns")
                    )
                )
                and not validate_record(record, experiment, run_id)
            ):
                valid += 1
        data[experiment] = {"raw": len(raw), "valid": valid}
    print(json.dumps(data, indent=2, sort_keys=True))


def main() -> int:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)
    live = subparsers.add_parser("run-live")
    live.add_argument(
        "--experiment",
        required=True,
        choices=[LIVE_WARM_EXPERIMENT, LIVE_COLD_EXPERIMENT],
    )
    live.add_argument("--valid-trials", type=int, default=30)
    restart = subparsers.add_parser("run-k3s-restart")
    restart.add_argument("--valid-trials", type=int, default=30)
    render = subparsers.add_parser("render")
    render.add_argument(
        "--experiment",
        required=True,
        choices=[
            K3S_RESTART_EXPERIMENT,
            LIVE_WARM_EXPERIMENT,
            LIVE_COLD_EXPERIMENT,
        ],
    )
    subparsers.add_parser("status")
    args = parser.parse_args()

    if args.command == "run-live":
        run_live(args.experiment, args.valid_trials)
    elif args.command == "run-k3s-restart":
        run_k3s_restart(args.valid_trials)
    elif args.command == "render":
        print(render_csv(args.experiment))
    elif args.command == "status":
        status()
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ExperimentError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        raise SystemExit(1)
