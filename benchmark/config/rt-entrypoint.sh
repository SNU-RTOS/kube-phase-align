#!/bin/bash
#
# Configure the cgroup-v1 RT bandwidth of this container before starting a
# benchmark task.  K3s creates every pod/container cpu cgroup with
# cpu.rt_runtime_us=0 on the target board, so CAP_SYS_NICE alone is not enough
# for sched_setscheduler(SCHED_FIFO).

set -euo pipefail

HOST_CPU_CGROUP="${RTACC_HOST_CPU_CGROUP:-/host-cgroup}"
HOST_KERNEL_SYS="${RTACC_HOST_KERNEL_SYS:-/host-proc-sys-kernel}"
RT_UNLIMITED="-1"
RT_CGROUP_NAME="${RTACC_RT_CGROUP_NAME:-rtacc-tasks}"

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

[ -d "$HOST_CPU_CGROUP" ] ||
    fail "host cpu cgroup is not mounted at $HOST_CPU_CGROUP"
[ -w "$HOST_KERNEL_SYS/sched_rt_runtime_us" ] ||
    fail "host sched_rt_runtime_us is not writable"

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
