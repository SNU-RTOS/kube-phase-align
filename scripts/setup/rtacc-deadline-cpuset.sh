#!/bin/sh
# Create/restore cgroup-v1 cpuset scheduler root-domains for RTACC Deadline tasks.
# Default layout reserves CPUs 1-9; Kubernetes/Docker remain on 0,10-63.

set -eu

ACTION="${1:-status}"
CPUSET_ROOT="${RTACC_CPUSET_ROOT:-/sys/fs/cgroup/cpuset}"
DL_NAME="${RTACC_DEADLINE_CPUSET_NAME:-rtacc-deadline}"
DL_CPUS="${RTACC_DEADLINE_CPUS:-1-9}"
SYSTEM_CPUS="${RTACC_SYSTEM_CPUS:-0,10-63}"
STATE_DIR="${RTACC_DEADLINE_STATE_DIR:-/run/rtacc-deadline-cpuset}"
DL_ROOT="$CPUSET_ROOT/$DL_NAME"
RT_RUNTIME_US="${RTACC_DEADLINE_RT_RUNTIME_US:-950000}"
RT_PERIOD_US="${RTACC_DEADLINE_RT_PERIOD_US:-1000000}"

die() {
    echo "[deadline-cpuset] ERROR: $*" >&2
    exit 1
}

require_v1() {
    [ "$(stat -fc %T /sys/fs/cgroup)" = "tmpfs" ] ||
        die "this setup supports the current cgroup-v1 hierarchy only"
    [ -d "$CPUSET_ROOT" ] || die "cpuset controller is not mounted at $CPUSET_ROOT"
}

ensure_admission() {
    require_v1
    [ "$(id -u)" -eq 0 ] || die "admission setup must run as root"
    runtime="$(cat /proc/sys/kernel/sched_rt_runtime_us)"
    period="$(cat /proc/sys/kernel/sched_rt_period_us)"
    if [ "$runtime" = "-1" ]; then
        cpu_root="/sys/fs/cgroup/cpu,cpuacct"
        fifo_group="$cpu_root/kubepods.slice/kubepods-besteffort.slice/rtacc-tasks"
        if [ -r "$fifo_group/tasks" ] && [ -n "$(cat "$fifo_group/tasks")" ]; then
            die "FIFO rtacc-tasks is not empty; stop FIFO task deployments before enabling Deadline admission"
        fi
        # FIFO mode makes the root and RTACC ancestors unlimited. Restore the
        # v1 hierarchy leaf-to-root before re-enabling the global DL bandwidth;
        # otherwise this 5.15 kernel rejects the sysctl write with EINVAL.
        for group in \
            "$fifo_group" \
            "$cpu_root/kubepods.slice/kubepods-besteffort.slice" \
            "$cpu_root/kubepods.slice"; do
            [ -f "$group/cpu.rt_runtime_us" ] || continue
            printf '0\n' > "$group/cpu.rt_runtime_us"
        done
        if [ -f "$cpu_root/cpu.rt_runtime_us" ]; then
            printf '%s\n' "$RT_RUNTIME_US" > "$cpu_root/cpu.rt_runtime_us"
        fi
        printf '%s\n' "$RT_PERIOD_US" > /proc/sys/kernel/sched_rt_period_us
        printf '%s\n' "$RT_RUNTIME_US" > /proc/sys/kernel/sched_rt_runtime_us
        runtime="$RT_RUNTIME_US"
        period="$RT_PERIOD_US"
    fi
    [ "$runtime" -gt 0 ] 2>/dev/null || die "invalid sched_rt_runtime_us=$runtime"
    echo "[deadline-cpuset] Deadline admission active: $runtime/$period us"
}

configured_files() {
    for subtree in kubepods.slice docker; do
        [ -d "$CPUSET_ROOT/$subtree" ] || continue
        find "$CPUSET_ROOT/$subtree" -depth -type f -name cpuset.cpus
    done
}

set_container_masks() {
    target="$1"
    order="$2"
    pass=1
    while [ "$pass" -le 5 ]; do
        failures=0
        list="$(mktemp)"
        if [ "$order" = "depth" ]; then
            configured_files > "$list"
        else
            for subtree in kubepods.slice docker; do
                [ -d "$CPUSET_ROOT/$subtree" ] || continue
                find "$CPUSET_ROOT/$subtree" -type f -name cpuset.cpus
            done > "$list"
        fi
        while IFS= read -r file; do
            [ -e "$file" ] || continue
            [ -n "$(cat "$file" 2>/dev/null || true)" ] || continue
            if ! printf '%s\n' "$target" > "$file" 2>/dev/null; then
                echo "[deadline-cpuset] mask update retry: $file" >&2
                failures=$((failures + 1))
            fi
        done < "$list"
        rm -f "$list"
        [ "$failures" -eq 0 ] && return 0
        pass=$((pass + 1))
    done
    return 1
}

status() {
    require_v1
    echo "[deadline-cpuset] reserved=$DL_CPUS system=$SYSTEM_CPUS"
    for path in "$CPUSET_ROOT" "$CPUSET_ROOT/kubepods.slice" "$CPUSET_ROOT/docker" "$DL_ROOT"; do
        [ -d "$path" ] || continue
        cpus="$(cat "$path/cpuset.cpus")"
        exclusive="$(cat "$path/cpuset.cpu_exclusive")"
        balance="$(cat "$path/cpuset.sched_load_balance")"
        echo "[deadline-cpuset] $path cpus=$cpus exclusive=$exclusive load_balance=$balance"
    done
    if [ -d "$DL_ROOT" ]; then
        for child in "$DL_ROOT"/cpu*; do
            [ -d "$child" ] || continue
            echo "[deadline-cpuset] $child cpus=$(cat "$child/cpuset.cpus") tasks=$(wc -w < "$child/tasks")"
        done
    fi
}

apply_layout() {
    require_v1
    [ "$(id -u)" -eq 0 ] || die "apply must run as root"
    [ ! -e "$STATE_DIR/active" ] || die "layout is already active; use status"
    [ ! -e "$DL_ROOT" ] || die "$DL_ROOT already exists"

    # A pre-existing pin could be silently widened by the partition operation.
    # Refuse it; run this only between benchmark deployments.
    configured_files | while IFS= read -r file; do
        value="$(cat "$file")"
        case "$value" in
            ""|"0-63"|"$SYSTEM_CPUS") ;;
            *) die "pre-existing cpuset pin at $file ($value); remove task workloads first" ;;
        esac
    done

    mkdir -p "$STATE_DIR"
    printf '%s\n' "$(cat "$CPUSET_ROOT/cpuset.sched_load_balance")" > "$STATE_DIR/root-load-balance"
    printf '%s\n' "$(cat "$CPUSET_ROOT/cpuset.cpus")" > "$STATE_DIR/root-cpus"
    : > "$STATE_DIR/active"
    rollback_on_error=1
    trap 'rc=$?; if [ "$rollback_on_error" -eq 1 ] && [ "$rc" -ne 0 ]; then echo "[deadline-cpuset] apply failed; rolling back" >&2; set +e; rollback_layout; fi; exit "$rc"' EXIT

    # Children must be narrowed before their parents. All configured container
    # cgroups currently use the full root mask, verified above.
    set_container_masks "$SYSTEM_CPUS" depth ||
        die "could not move all container cpusets off CPUs $DL_CPUS"

    printf '0\n' > "$CPUSET_ROOT/cpuset.sched_load_balance"
    mkdir "$DL_ROOT"
    printf '%s\n' "$(cat "$CPUSET_ROOT/cpuset.mems")" > "$DL_ROOT/cpuset.mems"
    printf '%s\n' "$DL_CPUS" > "$DL_ROOT/cpuset.cpus"
    printf '1\n' > "$DL_ROOT/cpuset.cpu_exclusive"
    printf '0\n' > "$DL_ROOT/cpuset.sched_load_balance"

    cpu=1
    while [ "$cpu" -le 9 ]; do
        child="$DL_ROOT/cpu$cpu"
        mkdir "$child"
        printf '%s\n' "$(cat "$DL_ROOT/cpuset.mems")" > "$child/cpuset.mems"
        printf '%s\n' "$cpu" > "$child/cpuset.cpus"
        printf '1\n' > "$child/cpuset.cpu_exclusive"
        printf '1\n' > "$child/cpuset.sched_load_balance"
        cpu=$((cpu + 1))
    done

    echo "[deadline-cpuset] active: CPUs $DL_CPUS reserved for RTACC Deadline"
    ensure_admission
    rollback_on_error=0
    trap - EXIT
    status
}

rollback_layout() {
    require_v1
    [ "$(id -u)" -eq 0 ] || die "rollback must run as root"
    [ -e "$STATE_DIR/active" ] || die "no active layout recorded in $STATE_DIR"

    if [ -d "$DL_ROOT" ]; then
        for child in "$DL_ROOT"/cpu*; do
            [ -d "$child" ] || continue
            [ ! -s "$child/tasks" ] || die "$child still contains tasks; stop RTACC deployments first"
        done
        cpu=9
        while [ "$cpu" -ge 1 ]; do
            if [ -d "$DL_ROOT/cpu$cpu" ]; then
                rmdir "$DL_ROOT/cpu$cpu" 2>/dev/null || die "cannot remove $DL_ROOT/cpu$cpu"
            fi
            cpu=$((cpu - 1))
        done
        rmdir "$DL_ROOT" || die "cannot remove $DL_ROOT"
    fi

    root_cpus="$(cat "$STATE_DIR/root-cpus")"
    # Restore parents before children so every descendant mask is valid.
    set_container_masks "$root_cpus" parents ||
        echo "[deadline-cpuset] WARNING: some transient container masks could not be restored" >&2
    cat "$STATE_DIR/root-load-balance" > "$CPUSET_ROOT/cpuset.sched_load_balance"
    rm -f "$STATE_DIR/active" "$STATE_DIR/root-load-balance" "$STATE_DIR/root-cpus"
    rmdir "$STATE_DIR" 2>/dev/null || true
    echo "[deadline-cpuset] rollback complete; container cpusets restored to $root_cpus"
}

case "$ACTION" in
    status) status ;;
    admission) ensure_admission ;;
    apply) apply_layout ;;
    rollback) rollback_layout ;;
    *) echo "usage: $0 {status|admission|apply|rollback}" >&2; exit 64 ;;
esac
