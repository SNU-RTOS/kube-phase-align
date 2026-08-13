#!/bin/bash
#
# Select the cgroup-v1 setup for the requested scheduler.
#
# FIFO needs the shared unlimited RT cgroup workaround used by the existing
# system. DEADLINE must not use that workaround: sched_rt_runtime_us also backs
# SCHED_DEADLINE admission control, so setting it to -1 would remove the
# reservation guarantee.

set -euo pipefail

HOST_CPU_CGROUP="${RTACC_HOST_CPU_CGROUP:-/host-cgroup}"
HOST_KERNEL_SYS="${RTACC_HOST_KERNEL_SYS:-/host-proc-sys-kernel}"
HOST_CPUSET="${RTACC_HOST_CPUSET:-/host-cpuset}"
RT_UNLIMITED="-1"
RT_CGROUP_NAME="${RTACC_RT_CGROUP_NAME:-rtacc-tasks}"
SCHEDULER_TYPE="${SCHED_TYPE:-fifo}"

if [ "$#" -ne 1 ]; then
    echo "usage: $0 /app/config/benchmarks/<benchmark-id>/tasks/<task>.yaml" >&2
    exit 64
fi

# The phase hook is injected into the container environment.  Keep it for the
# final task process, but do not preload it into helper programs used below.
phase_preload="${LD_PRELOAD:-}"
unset LD_PRELOAD

fail() {
    echo "[rt-entrypoint] ERROR: $*" >&2
    exit 1
}

[ -r "$HOST_KERNEL_SYS/sched_rt_runtime_us" ] ||
    fail "host sched_rt_runtime_us is not readable"

if [ "$SCHEDULER_TYPE" = "deadline" ]; then
    [ "${RTACC_ENABLE_EXPERIMENTAL_DEADLINE:-0}" = "1" ] ||
        fail "Deadline prototype is disabled; see docs/benchmark/SCHED_DEADLINE_KO.md"
    global_runtime="$(cat "$HOST_KERNEL_SYS/sched_rt_runtime_us")"
    global_period="$(cat "$HOST_KERNEL_SYS/sched_rt_period_us")"
    [ "$global_runtime" != "-1" ] ||
        fail "SCHED_DEADLINE admission control is disabled (sched_rt_runtime_us=-1)"
    [ "$global_runtime" -gt 0 ] 2>/dev/null ||
        fail "invalid sched_rt_runtime_us=$global_runtime"

    echo "[rt-entrypoint] deadline mode: preserving global admission control ($global_runtime/$global_period us)"
    echo "[rt-entrypoint] deadline mode: skipping cgroup-v1 cpu.rt_runtime_us workaround"

    core="${RTACC_DEADLINE_CORE:-${CORE_ID:-}}"
    case "$core" in
        [1-9]) ;;
        *) fail "RTACC_DEADLINE_CORE must be a single reserved CPU in 1-9 (got ${core:-unset})" ;;
    esac
    task_cpuset="$HOST_CPUSET/rtacc-deadline/cpu$core"
    [ -d "$task_cpuset" ] || fail "Deadline cpuset is not prepared: $task_cpuset"
    [ -w "$task_cpuset/tasks" ] || fail "Deadline cpuset tasks file is not writable: $task_cpuset/tasks"
    printf '%s\n' "$$" > "$task_cpuset/tasks" || fail "cannot move PID $$ to $task_cpuset"
    grep -qx "$$" "$task_cpuset/tasks" || fail "PID $$ did not enter $task_cpuset"
    [ "$(cat "$task_cpuset/cpuset.cpus")" = "$core" ] ||
        fail "Deadline cpuset CPU does not match requested core $core"
    [ "$(cat "$task_cpuset/cpuset.cpu_exclusive")" = "1" ] ||
        fail "Deadline cpuset is not exclusive"
    echo "[rt-entrypoint] entered exclusive Deadline cpuset: /rtacc-deadline/cpu$core"

    if [ -n "$phase_preload" ]; then
        export LD_PRELOAD="$phase_preload"
    fi
    exec /app/main "$1"
fi

[ "$SCHEDULER_TYPE" = "fifo" ] ||
    fail "unsupported SCHED_TYPE=$SCHEDULER_TYPE (expected fifo or deadline)"

[ -w "$HOST_KERNEL_SYS/sched_rt_runtime_us" ] ||
    fail "host sched_rt_runtime_us is not writable for FIFO setup"
[ -d "$HOST_CPU_CGROUP" ] ||
    fail "host cpu cgroup is not mounted at $HOST_CPU_CGROUP"

# Disable the kernel-wide RT throttle first. This also makes it legal to grant
# unlimited runtime to every ancestor and the container cgroup.
printf '%s\n' "$RT_UNLIMITED" > "$HOST_KERNEL_SYS/sched_rt_runtime_us"

# Sibling Kubernetes Pod cgroups cannot each reserve the parent's full RT
# budget. Put only benchmark processes in one shared host cpu cgroup instead.
# The cpuset controller is mounted separately, so NRI CPU placement remains
# intact while the cpu controller no longer imposes per-Pod RT runtime=0.
rt_parent="$HOST_CPU_CGROUP/kubepods.slice/kubepods-besteffort.slice"
[ -d "$rt_parent" ] || fail "K3s best-effort cpu cgroup not found: $rt_parent"

for directory in \
    "$HOST_CPU_CGROUP" \
    "$HOST_CPU_CGROUP/kubepods.slice" \
    "$rt_parent"; do
    printf '%s\n' "$RT_UNLIMITED" > "$directory/cpu.rt_runtime_us" ||
        fail "cannot configure $directory/cpu.rt_runtime_us"
done

rt_cgroup="$rt_parent/$RT_CGROUP_NAME"
mkdir -p "$rt_cgroup"
printf '%s\n' "$RT_UNLIMITED" > "$rt_cgroup/cpu.rt_runtime_us" ||
    fail "cannot configure $rt_cgroup/cpu.rt_runtime_us"
printf '%s\n' "$$" > "$rt_cgroup/cgroup.procs" ||
    fail "cannot move PID $$ into $rt_cgroup"

grep -qx "$$" "$rt_cgroup/cgroup.procs" ||
    fail "PID $$ did not enter $rt_cgroup"
actual_runtime="$(cat "$rt_cgroup/cpu.rt_runtime_us")"
[ "$actual_runtime" = "$RT_UNLIMITED" ] ||
    fail "RT runtime verification failed: expected -1, got $actual_runtime"

echo "[rt-entrypoint] shared cpu cgroup ready: /$RT_CGROUP_NAME (runtime=$actual_runtime)"

if [ -n "$phase_preload" ]; then
    export LD_PRELOAD="$phase_preload"
fi

exec /app/main "$1"
