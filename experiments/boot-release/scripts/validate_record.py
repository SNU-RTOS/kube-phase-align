#!/usr/bin/env python3

from pathlib import Path
import argparse


def read_record(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if separator:
            values[key] = value
    return values


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("record", type=Path)
    args = parser.parse_args()
    record = read_record(args.record)

    required = (
        "boot_id",
        "valid",
        "first_release_ns",
        "next_target_ns",
        "second_wakeup_ns",
        "target_cpu",
        "observed_cpu",
        "scheduler_policy",
        "scheduler_priority",
    )
    missing = [key for key in required if key not in record]
    if missing:
        raise SystemExit(f"missing fields: {','.join(missing)}")
    if record["valid"] != "1":
        raise SystemExit(f"invalid record: {record.get('invalid_reason', '')}")

    first = int(record["first_release_ns"])
    target = int(record["next_target_ns"])
    wakeup = int(record["second_wakeup_ns"])
    period = int(record["period_ns"])
    if target - first != period:
        raise SystemExit("next target is not first_release + period")
    if wakeup < target:
        raise SystemExit("absolute sleep woke before target")
    if record["target_cpu"] != record["observed_cpu"]:
        raise SystemExit("CPU mismatch")
    if record["scheduler_policy"] != "1" or record["scheduler_priority"] != "99":
        raise SystemExit("SCHED_FIFO(99) was not observed")
    print(
        f"PASS boot_id={record['boot_id']} first_release_ns={first} "
        f"second_lateness_ns={wakeup - target}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

