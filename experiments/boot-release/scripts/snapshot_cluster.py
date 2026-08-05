#!/usr/bin/env python3
"""Persist the exact pre-validation cluster state without modifying it."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import subprocess
import time


ROOT = Path(__file__).resolve().parents[1]
DESTINATION = ROOT / "results" / "preflight"


def capture(command: list[str]) -> dict[str, object]:
    result = subprocess.run(
        command,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    return {
        "command": command,
        "returncode": result.returncode,
        "stdout": result.stdout,
        "stderr": result.stderr,
    }


def atomic_json(path: Path, value: object) -> None:
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(
        json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    with temporary.open("rb") as handle:
        os.fsync(handle.fileno())
    temporary.replace(path)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--name", default="cluster-state")
    args = parser.parse_args()
    if not args.name.replace("-", "").replace("_", "").isalnum():
        raise SystemExit("--name must contain only letters, digits, hyphen or underscore")

    DESTINATION.mkdir(parents=True, exist_ok=True)
    snapshot = {
        "captured_realtime_ns": time.time_ns(),
        "boot_id": Path("/proc/sys/kernel/random/boot_id").read_text().strip(),
        "kernel_release": platform.release(),
        "pods_all": capture(["kubectl", "get", "pods", "-A", "-o", "json"]),
        "rtacc_daemonsets": capture(
            ["kubectl", "get", "daemonsets", "-n", "rtacc", "-o", "json"]
        ),
        "rtacc_deployments": capture(
            ["kubectl", "get", "deployments", "-n", "rtacc", "-o", "json"]
        ),
        "rtacc_configmaps": capture(
            ["kubectl", "get", "configmaps", "-n", "rtacc", "-o", "json"]
        ),
        "probe_image": capture(
            ["k3s", "ctr", "images", "list", "name==localhost/boot-release-probe:v1"]
        ),
    }
    path = DESTINATION / f"{args.name}.json"
    atomic_json(path, snapshot)
    print(path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
