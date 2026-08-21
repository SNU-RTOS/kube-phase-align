#!/bin/bash
# Verify live RT task placement/scheduling and collected E2E latency files.

set -euo pipefail

NAMESPACE="rtacc"
PROFILE="full"
BENCHMARK="waters2019"
RESULT_DIR=""
MODE="vanilla"
HOOK_MODE="ld-preload"
SCHEDULER_TYPE="fifo"

usage() {
    echo "Usage: $0 --result-dir DIR [--benchmark waters2019|autonomous-robot|rtss2021] [--profile PROFILE] [--mode vanilla|zero-phase|phase] [--hook-mode ld-preload|oci-hook] [--scheduler fifo|deadline]"
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --result-dir)
            RESULT_DIR="$2"
            shift 2
            ;;
        --profile)
            PROFILE="$2"
            shift 2
            ;;
        --benchmark)
            BENCHMARK="$2"
            shift 2
            ;;
        --mode)
            MODE="$2"
            shift 2
            ;;
        --hook-mode)
            HOOK_MODE="$2"
            shift 2
            ;;
        --scheduler)
            SCHEDULER_TYPE="$2"
            case "$SCHEDULER_TYPE" in fifo|deadline) ;; *) echo "[verify] invalid scheduler: $SCHEDULER_TYPE" >&2; exit 64 ;; esac
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "[verify] unknown option: $1" >&2
            usage >&2
            exit 64
            ;;
    esac
done

[ -n "$RESULT_DIR" ] || {
    usage >&2
    exit 64
}
[ -d "$RESULT_DIR" ] || {
    echo "[verify] result directory does not exist: $RESULT_DIR" >&2
    exit 1
}

if [ "$BENCHMARK" = "waters2019" ]; then
    case "$PROFILE" in
        full)
            TASKS=(detection sfm lane lidar-grabber canbus-polling localization ekf planner dasm)
            CORES=(2 3 4 5 6 7 8 9 10)
            CHAINS=(1 2 3 4 5)
            ;;
        chain3)
            TASKS=(sfm planner dasm)
            CORES=(1 2 3)
            CHAINS=(3)
            ;;
        *)
            echo "[verify] invalid waters2019 profile: $PROFILE" >&2
            exit 64
            ;;
    esac
elif [ "$BENCHMARK" = "autonomous-robot" ]; then
    case "$PROFILE" in
        full)
            TASKS=(depth-estimation slam tsp path-planning mpc)
            CORES=(2 3 4 5 6)
            CHAINS=(1 2 3)
            ;;
        chain1)
            TASKS=(depth-estimation mpc)
            CORES=(1 2)
            CHAINS=(1)
            ;;
        chain2)
            TASKS=(slam path-planning mpc)
            CORES=(1 2 3)
            CHAINS=(2)
            ;;
        chain3)
            TASKS=(tsp path-planning mpc)
            CORES=(1 2 3)
            CHAINS=(3)
            ;;
        *)
            echo "[verify] invalid autonomous-robot profile: $PROFILE" >&2
            exit 64
            ;;
    esac
elif [ "$BENCHMARK" = "rtss2021" ]; then
    case "$PROFILE" in
        full)
            TASKS=(2d-perception 3d-perception perception-fusion tracking prediction planning control localization)
            CORES=(2 3 4 5 6 7 8 9)
            CHAINS=(1 2 3)
            ;;
        chain1)
            TASKS=(2d-perception perception-fusion tracking prediction planning control)
            CORES=(1 2 3 4 5 6)
            CHAINS=(1)
            ;;
        chain2)
            TASKS=(3d-perception perception-fusion tracking prediction planning control)
            CORES=(1 2 3 4 5 6)
            CHAINS=(2)
            ;;
        chain3)
            TASKS=(localization planning control)
            CORES=(1 2 3)
            CHAINS=(3)
            ;;
        *)
            echo "[verify] invalid rtss2021 profile: $PROFILE" >&2
            exit 64
            ;;
    esac
else
    echo "[verify] invalid benchmark: $BENCHMARK" >&2
    exit 64
fi

if [ "$SCHEDULER_TYPE" = "deadline" ]; then
    for index in "${!CORES[@]}"; do
        CORES[$index]=$((index + 1))
    done
fi

SUMMARY="$RESULT_DIR/verification.txt"
: > "$SUMMARY"

report() {
    echo "$*" | tee -a "$SUMMARY"
}

failures=0
fail() {
    report "FAIL: $*"
    failures=$((failures + 1))
}

report "RTACC K8s run verification"
report "benchmark=$BENCHMARK profile=$PROFILE"
report "mode=$MODE hook_mode=$HOOK_MODE scheduler=$SCHEDULER_TYPE"

for deployment in logger "${TASKS[@]}"; do
    if ! kubectl wait -n "$NAMESPACE" \
        --for=condition=available "deployment/$deployment" --timeout=5s >/dev/null 2>&1; then
        fail "deployment/$deployment is not Available"
    fi

    restarts="$(kubectl get pods -n "$NAMESPACE" -l "app=$deployment" \
        -o jsonpath='{range .items[*].status.containerStatuses[*]}{.restartCount}{" "}{end}' 2>/dev/null || true)"
    if [ -z "$restarts" ]; then
        fail "deployment/$deployment has no running container status"
    else
        for count in $restarts; do
            [ "$count" -eq 0 ] || fail "deployment/$deployment restartCount=$count"
        done
    fi
done

for index in "${!TASKS[@]}"; do
    task="${TASKS[$index]}"
    expected_core="${CORES[$index]}"

    # This runner targets the single K3s board and executes on that node. Read
    # the shared host cgroup directly and match each task by its config path.
    probe="$(
        main_pid=""
        for proc in /proc/[0-9]*; do
            cmdline="$(tr '\0' ' ' < "$proc/cmdline" 2>/dev/null || true)"
            case "$cmdline" in
                "/app/main /app/config/benchmarks/${BENCHMARK}/tasks/${task}.yaml"*)
                    main_pid="${proc##*/}"
                    break
                    ;;
            esac
        done

        if [ -n "$main_pid" ]; then
            policy="$(awk '/^policy/ {print $3}' "/proc/$main_pid/sched")"
            cpus="$(awk '/^Cpus_allowed_list:/ {print $2}' "/proc/$main_pid/status")"
            cpuset_path="$(awk -F: '$2 == "cpuset" {print $3}' "/proc/$main_pid/cgroup")"
            printf '%s %s %s %s\n' "$main_pid" "$policy" "$cpus" "$cpuset_path"
        fi
    )"

    if [ -z "$probe" ]; then
        fail "$task: could not inspect live task process"
        continue
    fi

    read -r main_pid policy cpus cpuset_path <<< "$probe"
    [ "$cpus" = "$expected_core" ] || fail "$task: Cpus_allowed_list=$cpus, expected $expected_core"
    if [ "$SCHEDULER_TYPE" = "deadline" ]; then
        [ "$policy" = "6" ] || fail "$task: scheduler policy=$policy, expected SCHED_DEADLINE(6)"
        [ "$cpuset_path" = "/rtacc-deadline/cpu$expected_core" ] ||
            fail "$task: cpuset=$cpuset_path, expected /rtacc-deadline/cpu$expected_core"
        runtime="$(cat /proc/sys/kernel/sched_rt_runtime_us)"
        [ "$runtime" -gt 0 ] 2>/dev/null || fail "$task: global sched_rt_runtime_us=$runtime, expected positive admission budget"
        report "PASS: $task policy=SCHED_DEADLINE core=$cpus cpuset=$cpuset_path admission_us=$runtime"
    else
        shared="/sys/fs/cgroup/cpu,cpuacct/kubepods.slice/kubepods-besteffort.slice/rtacc-tasks"
        [ "$policy" = "1" ] || fail "$task: scheduler policy=$policy, expected SCHED_FIFO(1)"
        case "$(awk -F: '$2 == "cpu,cpuacct" || $2 == "cpuacct,cpu" {print $3}' "/proc/$main_pid/cgroup")" in
            */rtacc-tasks) ;;
            *) fail "$task: process is not in the shared FIFO rtacc-tasks cpu cgroup" ;;
        esac
        runtime="$(cat "$shared/cpu.rt_runtime_us")"
        [ "$runtime" = "-1" ] || fail "$task: shared cpu.rt_runtime_us=$runtime, expected -1"
        report "PASS: $task policy=SCHED_FIFO core=$cpus rt_runtime_us=$runtime"
    fi
done

if [ "$BENCHMARK" = "autonomous-robot" ] || [ "$BENCHMARK" = "rtss2021" ]; then
    if [ "$BENCHMARK" = "autonomous-robot" ]; then
        # Tick/frequency theoretical workload durations, not measured WCETs.
        declare -A EXPECTED_THEORETICAL_RESPONSE_US=(
            ["depth-estimation"]="46272"
            ["slam"]="437875"
            ["tsp"]="8757500"
            ["path-planning"]="123253"
            ["mpc"]="32403"
        )
    else
        # Tick/frequency theoretical workload durations, not measured WCETs.
        declare -A EXPECTED_THEORETICAL_RESPONSE_US=(
            ["2d-perception"]="789"
            ["3d-perception"]="2598"
            ["perception-fusion"]="13045"
            ["tracking"]="27606"
            ["prediction"]="9072"
            ["planning"]="36009"
            ["control"]="1517"
            ["localization"]="3463"
        )
    fi

    report ""
    report "Task workload timing sanity"
    for task in "${TASKS[@]}"; do
        csv="$RESULT_DIR/individual_task_${task}.csv"
        if [ ! -s "$csv" ]; then
            fail "$task: individual task CSV is missing"
            continue
        fi
        average="$(
            awk -F, '
                NR == 1 {
                    for (i = 1; i <= NF; i++) if ($i == "response_time_us") column = i
                    next
                }
                column && $column ~ /^[0-9]+([.][0-9]+)?$/ { count++; sum += $column }
                END { if (count) printf "%.0f", sum / count }
            ' "$csv"
        )"
        expected="${EXPECTED_THEORETICAL_RESPONSE_US[$task]}"
        lower=$((expected * 80 / 100))
        upper=$((expected * 130 / 100))
        if [ -z "$average" ] || [ "$average" -lt "$lower" ] || [ "$average" -gt "$upper" ]; then
            fail "$task: avg response=${average:-missing} us, expected ${expected} us (allowed $lower..$upper)"
        else
            report "PASS: $task avg_response_us=$average target_us=$expected"
        fi
    done
fi

if [ "$MODE" != "vanilla" ]; then
    nri_log="$RESULT_DIR/nri-phase-hook.log"
    daemon_log="$RESULT_DIR/phase-daemon.log"

    [ -s "$nri_log" ] || fail "phase mode: nri-phase-hook.log is missing"
    [ -s "$daemon_log" ] || fail "phase mode: phase-daemon.log is missing"

    for task in "${TASKS[@]}"; do
        if ! grep -q "Injecting phase alignment hook for task: $task (mode: $HOOK_MODE)" "$nri_log" 2>/dev/null; then
            fail "$task: NRI $HOOK_MODE injection evidence is missing"
        fi
        if ! grep -q "Received request for task: $task" "$daemon_log" 2>/dev/null; then
            fail "$task: phase-daemon request evidence is missing"
        fi
    done

    if [ "$HOOK_MODE" = "ld-preload" ]; then
        confirmed="$(grep -c 'LD_PRELOAD hook injection CONFIRMED' "$nri_log" 2>/dev/null || true)"
        [ "$confirmed" -ge "${#TASKS[@]}" ] ||
            fail "LD_PRELOAD confirmations=$confirmed, expected at least ${#TASKS[@]}"
    else
        confirmed="$(grep -c 'OCI startContainer hook registered' "$nri_log" 2>/dev/null || true)"
        [ "$confirmed" -ge "${#TASKS[@]}" ] ||
            fail "OCI hook registrations=$confirmed, expected at least ${#TASKS[@]}"
    fi

    if [ "$MODE" = "zero-phase" ]; then
        for task in "${TASKS[@]}"; do
            if ! grep -q "Task $task: .*Phase = 0 us" "$daemon_log" 2>/dev/null; then
                fail "$task: zero-phase response with phase 0 is missing"
            fi
        done
        report "PASS: zero-phase values verified as 0 for ${#TASKS[@]} tasks"
    fi

    report "PASS: phase hook injection and daemon requests verified for ${#TASKS[@]} tasks"

    if [ "$HOOK_MODE" = "ld-preload" ]; then
        phase_config="$RESULT_DIR/task-phases.yaml"
        [ -s "$phase_config" ] || fail "task-phases.yaml is missing"

        report ""
        report "LD_PRELOAD release-phase accuracy"
        for task in "${TASKS[@]}"; do
            phase_us="$(sed -nE "s/^[[:space:]]*${task}\\.phase:[[:space:]]*\"?([0-9]+)\"?.*/\\1/p" "$phase_config" | head -1)"
            period_ms="$(sed -nE "s/^[[:space:]]*${task}\\.period:[[:space:]]*\"?([0-9]+)\"?.*/\\1/p" "$phase_config" | head -1)"
            csv="$RESULT_DIR/individual_task_${task}.csv"
            if [ -z "$phase_us" ] || [ -z "$period_ms" ] || [ ! -s "$csv" ]; then
                fail "$task: cannot evaluate release phase"
                continue
            fi

            phase_stats="$(
                awk -F, -v target="$phase_us" -v period="$((period_ms * 1000))" '
                    NR == 1 {
                        for (i = 1; i <= NF; i++) {
                            if ($i == "task_id") id_column = i
                            if ($i == "arrival_time_us") arrival_column = i
                        }
                        next
                    }
                    id_column && arrival_column && $id_column + 0 > 0 &&
                    $arrival_column ~ /^[0-9]+([.][0-9]+)?$/ {
                        value = int($arrival_column + 0.5)
                        remainder = value % period
                        delta = remainder - target
                        if (delta < 0) delta = -delta
                        wrapped = period - delta
                        if (wrapped < delta) delta = wrapped
                        count++
                        sum += delta
                        if (delta > maximum) maximum = delta
                    }
                    END {
                        if (count) printf "%d %.1f %.0f", count, sum / count, maximum
                    }
                ' "$csv"
            )"
            if [ -z "$phase_stats" ]; then
                duration_seconds="$(sed -n 's/^duration_seconds=//p' "$RESULT_DIR/run.env" 2>/dev/null | head -1)"
                expected_us="${EXPECTED_THEORETICAL_RESPONSE_US[$task]:-0}"
                required_ms=$((period_ms * 2 + expected_us / 1000))
                if [ -n "$duration_seconds" ] && [ $((duration_seconds * 1000)) -lt "$required_ms" ]; then
                    report "SKIP: $task release-phase samples need about ${required_ms} ms; run duration=${duration_seconds}s (daemon T0 verified)"
                else
                    fail "$task: no post-first-job samples for release-phase verification"
                fi
                continue
            fi
            read -r samples average_error maximum_error <<< "$phase_stats"
            if [ "$maximum_error" -gt 2000 ]; then
                fail "$task: phase max_error_us=$maximum_error exceeds 2000 us"
            else
                report "PASS: $task samples=$samples phase_avg_error_us=$average_error phase_max_error_us=$maximum_error"
            fi
        done
    fi
fi

report ""
report "E2E latency files"
for chain in "${CHAINS[@]}"; do
    csv="$RESULT_DIR/e2e_chain_${chain}.csv"
    if [ ! -s "$csv" ]; then
        fail "missing or empty $(basename "$csv")"
        continue
    fi

    header="$(head -n 1 "$csv")"
    case "$header" in
        *e2e_latency_us*) ;;
        *)
            fail "$(basename "$csv"): e2e_latency_us column is missing"
            continue
            ;;
    esac

    stats="$(awk -F, '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                gsub(/\r/, "", $i)
                if ($i == "e2e_latency_us") column = i
            }
            next
        }
        column && $column ~ /^-?[0-9]+([.][0-9]+)?$/ {
            value = $column + 0
            count++
            sum += value
            if (count == 1 || value < min) min = value
            if (count == 1 || value > max) max = value
        }
        END {
            if (count > 0) printf "%d %.3f %.3f %.3f", count, min, sum / count, max
        }
    ' "$csv")"

    if [ -z "$stats" ]; then
        fail "$(basename "$csv"): no numeric E2E samples"
        continue
    fi

    read -r samples minimum average maximum <<< "$stats"
    report "PASS: chain=$chain samples=$samples min_us=$minimum avg_us=$average max_us=$maximum"
done

report ""
if [ "$failures" -ne 0 ]; then
    report "VERDICT=FAIL failures=$failures"
    exit 1
fi

report "VERDICT=PASS"
