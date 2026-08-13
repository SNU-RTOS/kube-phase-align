#!/bin/sh
# Read-only SCHED_DEADLINE/cpuset preflight. This script never writes cgroups or
# scheduler settings and is safe to run on the live node.

set -eu

pid="${1:-$$}"
cpuset_root="${RTACC_HOST_CPUSET_ROOT:-/sys/fs/cgroup/cpuset}"
errors=0

fail() {
    echo "[deadline-preflight] ERROR: $*" >&2
    errors=$((errors + 1))
}

report_file() {
    file="$1"
    if [ -r "$file" ]; then
        value="$(cat "$file")"
        echo "[deadline-preflight] $file=$value"
    else
        echo "[deadline-preflight] $file=<unavailable>"
    fi
}

[ -r "/proc/$pid/status" ] || {
    echo "usage: $0 [pid]" >&2
    exit 64
}

fs_type="$(stat -fc %T /sys/fs/cgroup)"
[ "$fs_type" = "tmpfs" ] || fail "expected cgroup v1 root (tmpfs), got $fs_type"

runtime="$(cat /proc/sys/kernel/sched_rt_runtime_us)"
period="$(cat /proc/sys/kernel/sched_rt_period_us)"
echo "[deadline-preflight] global admission=$runtime/$period us"
[ "$runtime" != "-1" ] || fail "SCHED_DEADLINE admission control is disabled"

allowed="$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "/proc/$pid/status")"
echo "[deadline-preflight] pid=$pid Cpus_allowed_list=$allowed"
case "$allowed" in
    *','*|*-*) fail "task is not pinned to exactly one CPU" ;;
    '') fail "cannot determine task CPU affinity" ;;
esac

cpuset_path="$(awk -F: '$2 == "cpuset" { print $3 }' "/proc/$pid/cgroup")"
[ -n "$cpuset_path" ] || fail "PID has no cgroup-v1 cpuset membership"

task_cpuset="$cpuset_root$cpuset_path"
echo "[deadline-preflight] cpuset=$task_cpuset"
report_file "$task_cpuset/cpuset.cpus"
report_file "$task_cpuset/cpuset.cpu_exclusive"
report_file "$task_cpuset/cpuset.sched_load_balance"
report_file "$cpuset_root/cpuset.sched_load_balance"

exclusive="$(cat "$task_cpuset/cpuset.cpu_exclusive" 2>/dev/null || true)"
[ "$exclusive" = "1" ] ||
    fail "task cpuset is not exclusive; it is not a verified DL scheduler root-domain"

if [ "$errors" -ne 0 ]; then
    echo "[deadline-preflight] FAILED ($errors problem(s))" >&2
    exit 1
fi

echo "[deadline-preflight] PASS (sched_setattr admission remains the final kernel check)"
