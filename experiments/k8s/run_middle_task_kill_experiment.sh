#!/usr/bin/env bash
# Run a full-profile middle-task SIGKILL experiment and extract the selected
# E2E chain in the ±15 second window around the kill.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NAMESPACE=rtacc
BENCHMARK=""
MODE=""
RUNS=1
DURATION=35
READY_WAIT=15
WINDOW_SECONDS=15
OUTPUT_DIR=""
TASK_IMAGE=""
LOGGER_IMAGE=""
TASK_IMAGE_OVERRIDDEN=false
LOGGER_IMAGE_OVERRIDDEN=false

usage() {
    cat <<'EOF'
Usage:
  run_middle_task_kill_experiment.sh --benchmark BENCHMARK --mode MODE [options]

Required:
  --benchmark rtss2021|waters2019|autonomous-robot
  --mode vanilla|zero-phase|optimal|all

Options:
  --runs N              Number of runs (default: 1)
  --duration SECONDS    Logger collection per run (default: 35)
  --ready-wait SECONDS  Wait after all Deployments are Available (default: 15)
  --output-dir DIR      Metadata/normalized-output directory
  --task-image IMAGE    Override the task image passed to the K8s runner
  --logger-image IMAGE  Override the logger image passed to the K8s runner
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --benchmark) BENCHMARK=$2; shift 2 ;;
        --mode) MODE=$2; shift 2 ;;
        --runs) RUNS=$2; shift 2 ;;
        --duration) DURATION=$2; shift 2 ;;
        --ready-wait) READY_WAIT=$2; shift 2 ;;
        --output-dir) OUTPUT_DIR=$2; shift 2 ;;
        --task-image) TASK_IMAGE=$2; TASK_IMAGE_OVERRIDDEN=true; shift 2 ;;
        --logger-image) LOGGER_IMAGE=$2; LOGGER_IMAGE_OVERRIDDEN=true; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

case "$BENCHMARK" in
    rtss2021)
        TARGET_DEPLOYMENT=planning
        TARGET_CONTAINER=planning
        EXACT_COMMAND='/app/main /app/config/benchmarks/rtss2021/tasks/planning.yaml'
        DEPLOYMENTS=(logger 2d-perception 3d-perception perception-fusion tracking prediction planning control localization)
        SELECTED_CHAIN=1
        ;;
    waters2019)
        TARGET_DEPLOYMENT=planner
        TARGET_CONTAINER=planner
        EXACT_COMMAND='/app/main /app/config/benchmarks/waters2019/tasks/planner.yaml'
        DEPLOYMENTS=(logger detection sfm lane lidar-grabber canbus-polling localization ekf planner dasm)
        SELECTED_CHAIN=3
        ;;
    autonomous-robot)
        TARGET_DEPLOYMENT=path-planning
        TARGET_CONTAINER=path-planning
        EXACT_COMMAND='/app/main /app/config/benchmarks/autonomous-robot/tasks/path-planning.yaml'
        DEPLOYMENTS=(logger depth-estimation slam tsp path-planning mpc)
        SELECTED_CHAIN=2
        ;;
    *) echo "invalid --benchmark: $BENCHMARK" >&2; usage >&2; exit 2 ;;
esac

case "$MODE" in
    vanilla) MODE_ARGS=(--mode vanilla) ;;
    zero-phase) MODE_ARGS=(--mode zero-phase --hook-mode ld-preload) ;;
    optimal) MODE_ARGS=(--mode phase --hook-mode ld-preload --phase-preset optimal) ;;
    all) MODE_ARGS=() ;;
    *) echo "invalid --mode: $MODE" >&2; usage >&2; exit 2 ;;
esac

for value in "$RUNS" "$DURATION" "$READY_WAIT"; do
    if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
        echo "runs, duration, and ready-wait must be positive integers" >&2
        exit 2
    fi
done
if (( DURATION < READY_WAIT + WINDOW_SECONDS + 1 )); then
    echo "duration must be at least ready-wait + ${WINDOW_SECONDS} + 1 seconds" >&2
    exit 2
fi

# Run the three comparison frameworks sequentially and combine their normalized
# E2E time series. Each child run owns its ConfigMap backup/restore lifecycle.
if [[ "$MODE" == all ]]; then
    if [[ -z "$OUTPUT_DIR" ]]; then
        timestamp=$(date +%Y%m%d_%H%M%S)
        OUTPUT_DIR="$ROOT/experiments/middle_task_kill_${timestamp}_${BENCHMARK}_all"
    else
        OUTPUT_DIR=$(realpath -m "$OUTPUT_DIR")
    fi
    mkdir -p "$OUTPUT_DIR"

    combined="$OUTPUT_DIR/e2e_timeseries_kill_pm15s.csv"
    first_mode=true
    for comparison_mode in vanilla zero-phase optimal; do
        child_args=(
            --benchmark "$BENCHMARK" --mode "$comparison_mode" --runs "$RUNS"
            --duration "$DURATION" --ready-wait "$READY_WAIT"
            --output-dir "$OUTPUT_DIR/$comparison_mode"
        )
        [[ "$TASK_IMAGE_OVERRIDDEN" == true ]] && child_args+=(--task-image "$TASK_IMAGE")
        [[ "$LOGGER_IMAGE_OVERRIDDEN" == true ]] && child_args+=(--logger-image "$LOGGER_IMAGE")

        "$0" "${child_args[@]}"
        child_csv="$OUTPUT_DIR/$comparison_mode/e2e_timeseries_kill_pm15s.csv"
        if [[ "$first_mode" == true ]]; then
            cp "$child_csv" "$combined"
            first_mode=false
        else
            tail -n +2 "$child_csv" >> "$combined"
        fi
    done

    cat > "$OUTPUT_DIR/experiment.env" <<EOF
benchmark=$BENCHMARK
mode=all
modes=vanilla,zero-phase,optimal
runs_per_mode=$RUNS
duration_seconds=$DURATION
ready_wait_seconds=$READY_WAIT
selected_chain=$SELECTED_CHAIN
task_image=ghcr.io/snu-rtos/rtacc:$(git -C "$ROOT" rev-parse --short HEAD)
logger_image=ghcr.io/snu-rtos/rtacc:logger-$(git -C "$ROOT" rev-parse --short HEAD)
nri_image=ghcr.io/snu-rtos/rtacc:nri-$(git -C "$ROOT" rev-parse --short HEAD)
phase_daemon_image=ghcr.io/snu-rtos/rtacc:phase-daemon-$(git -C "$ROOT" rev-parse --short HEAD)
EOF

    echo
    echo "All-framework middle-task kill experiment complete"
    echo "  results:         $OUTPUT_DIR"
    echo "  E2E time series: $combined"
    exit 0
fi

CURRENT_HASH=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)
CURRENT_TASK_IMAGE="ghcr.io/snu-rtos/rtacc:${CURRENT_HASH}"
CURRENT_LOGGER_IMAGE="ghcr.io/snu-rtos/rtacc:logger-${CURRENT_HASH}"
CURRENT_NRI_IMAGE="ghcr.io/snu-rtos/rtacc:nri-${CURRENT_HASH}"
CURRENT_PHASE_DAEMON_IMAGE="ghcr.io/snu-rtos/rtacc:phase-daemon-${CURRENT_HASH}"

image_present() {
    local image=$1
    local containerd_images=""
    if (( EUID == 0 )); then
        containerd_images=$(k3s ctr images list -q 2>/dev/null || true)
    else
        containerd_images=$(sudo k3s ctr images list -q 2>/dev/null || true)
    fi
    if grep -Fx "$image" <<< "$containerd_images" >/dev/null; then
        return 0
    fi

    # Node status exposes the images known to the kubelet and remains usable
    # when direct access to the K3s containerd socket is restricted.
    kubectl get nodes -o jsonpath='{range .items[*].status.images[*].names[*]}{.}{"\n"}{end}' \
        2>/dev/null | grep -Fx "$image" >/dev/null
}

if [[ "$TASK_IMAGE_OVERRIDDEN" == false ]]; then
    TASK_IMAGE=$CURRENT_TASK_IMAGE
fi
if [[ "$LOGGER_IMAGE_OVERRIDDEN" == false ]]; then
    LOGGER_IMAGE=$CURRENT_LOGGER_IMAGE
fi

if ! image_present "$TASK_IMAGE" || ! image_present "$LOGGER_IMAGE" || \
   ! image_present "$CURRENT_NRI_IMAGE" || ! image_present "$CURRENT_PHASE_DAEMON_IMAGE"; then
    echo "required refactored image set is not present in K3s containerd:" >&2
    echo "  task:   $TASK_IMAGE" >&2
    echo "  logger: $LOGGER_IMAGE" >&2
    echo "  NRI:    $CURRENT_NRI_IMAGE" >&2
    echo "  daemon: $CURRENT_PHASE_DAEMON_IMAGE" >&2
    echo "Run ./experiments/k8s/prepare_refactored_images.sh first." >&2
    exit 1
fi

if [[ -z "$OUTPUT_DIR" ]]; then
    timestamp=$(date +%Y%m%d_%H%M%S)
    OUTPUT_DIR="$ROOT/experiments/middle_task_kill_${timestamp}_${BENCHMARK}_${MODE}"
else
    OUTPUT_DIR=$(realpath -m "$OUTPUT_DIR")
fi
mkdir -p "$OUTPUT_DIR"

EVENTS_CSV="$OUTPUT_DIR/fault_events.csv"
RUNNER_LOG="$OUTPUT_DIR/runner.log"
INJECTOR_LOG="$OUTPUT_DIR/injector.log"
CLEANUP_LOG="$OUTPUT_DIR/cleanup.log"
RESTORE_PHASE_FILE="$OUTPUT_DIR/task-phases.before.yaml"
PHASE_EXISTED=false
injector_pid=""

printf '%s\n' 'benchmark,mode,run,pod,pod_uid,ready_monotonic_us,kill_monotonic_us,kill_utc,restart_before,restart_after,restart_observed_monotonic_us,recovered_ready_monotonic_us' > "$EVENTS_CSV"

kubectl get nodes >/dev/null
if kubectl get configmap task-phases -n "$NAMESPACE" >/dev/null 2>&1; then
    kubectl get configmap task-phases -n "$NAMESPACE" -o yaml | \
        sed -e '/^  creationTimestamp:/d' \
            -e '/^  resourceVersion:/d' \
            -e '/^  uid:/d' > "$RESTORE_PHASE_FILE"
    PHASE_EXISTED=true
fi

restore_phase_config() {
    local rc=$?
    trap - EXIT
    if [[ -n "$injector_pid" ]] && kill -0 "$injector_pid" 2>/dev/null; then
        kill "$injector_pid" 2>/dev/null || true
        wait "$injector_pid" 2>/dev/null || true
    fi
    if kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
        kubectl delete deployment -n "$NAMESPACE" "${DEPLOYMENTS[@]}" \
            --ignore-not-found=true --wait=true > "$CLEANUP_LOG" 2>&1 || \
            echo "warning: failed to remove one or more experiment Deployments" >&2
    fi
    if [[ "$PHASE_EXISTED" == true ]]; then
        if kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
            kubectl apply -f "$RESTORE_PHASE_FILE" >/dev/null || \
                echo "warning: failed to restore the original task-phases ConfigMap" >&2
        fi
    elif kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
        kubectl delete configmap task-phases -n "$NAMESPACE" --ignore-not-found >/dev/null || true
    fi
    exit "$rc"
}
trap restore_phase_config EXIT

initial_uid=$(kubectl get pod -n "$NAMESPACE" -l "app=$TARGET_DEPLOYMENT" \
    -o jsonpath='{.items[0].metadata.uid}' 2>/dev/null || true)

inject_faults() {
    local previous_uid=$initial_uid
    local run pod uid restart ready current_uid pids
    local ready_us kill_us kill_utc restart_after restart_seen_us recovered_us

    for run in $(seq 1 "$RUNS"); do
        pod=""
        uid=""
        for _ in $(seq 1 3000); do
            local all_present=true
            local deployment
            for deployment in "${DEPLOYMENTS[@]}"; do
                if ! kubectl get deployment "$deployment" -n "$NAMESPACE" >/dev/null 2>&1; then
                    all_present=false
                    break
                fi
            done
            if [[ "$all_present" == true ]]; then
                pod=$(kubectl get pod -n "$NAMESPACE" -l "app=$TARGET_DEPLOYMENT" \
                    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
                if [[ -n "$pod" ]]; then
                    uid=$(kubectl get pod "$pod" -n "$NAMESPACE" \
                        -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
                    restart=$(kubectl get pod "$pod" -n "$NAMESPACE" \
                        -o jsonpath="{.status.containerStatuses[?(@.name=='$TARGET_CONTAINER')].restartCount}" 2>/dev/null || true)
                    ready=$(kubectl get pod "$pod" -n "$NAMESPACE" \
                        -o jsonpath="{.status.containerStatuses[?(@.name=='$TARGET_CONTAINER')].ready}" 2>/dev/null || true)
                    if [[ -n "$uid" && "$uid" != "$previous_uid" && "$restart" == 0 && "$ready" == true ]]; then
                        break
                    fi
                fi
            fi
            sleep 0.2
        done
        if [[ -z "$uid" || "$uid" == "$previous_uid" ]]; then
            echo "run=$run: timed out waiting for a new target Pod" >&2
            return 1
        fi

        for deployment in "${DEPLOYMENTS[@]}"; do
            kubectl rollout status "deployment/$deployment" -n "$NAMESPACE" --timeout=180s >/dev/null
        done

        ready_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
        echo "run=$run pod=$pod uid=$uid Available; waiting ${READY_WAIT}s"
        sleep "$READY_WAIT"

        current_uid=$(kubectl get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.metadata.uid}')
        restart=$(kubectl get pod "$pod" -n "$NAMESPACE" \
            -o jsonpath="{.status.containerStatuses[?(@.name=='$TARGET_CONTAINER')].restartCount}")
        if [[ "$current_uid" != "$uid" || "$restart" != 0 ]]; then
            echo "run=$run: target changed or restarted before the planned kill" >&2
            return 1
        fi

        pids=$(kubectl exec -n "$NAMESPACE" "$pod" -c "$TARGET_CONTAINER" -- \
            pgrep -f "^${EXACT_COMMAND}$")
        if [[ $(wc -w <<< "$pids") -ne 1 ]]; then
            echo "run=$run: expected exactly one task PID, got: $pids" >&2
            return 1
        fi

        kill_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
        kill_utc=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)
        kubectl exec -n "$NAMESPACE" "$pod" -c "$TARGET_CONTAINER" -- \
            kill -KILL "$pids" >/dev/null 2>&1 || true

        restart_after=0
        restart_seen_us=$kill_us
        for _ in $(seq 1 300); do
            restart_after=$(kubectl get pod "$pod" -n "$NAMESPACE" \
                -o jsonpath="{.status.containerStatuses[?(@.name=='$TARGET_CONTAINER')].restartCount}" 2>/dev/null || true)
            if [[ "$restart_after" =~ ^[0-9]+$ ]] && (( restart_after > 0 )); then
                restart_seen_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
                break
            fi
            sleep 0.1
        done
        if [[ "$restart_after" != 1 ]]; then
            echo "run=$run: expected restartCount=1, got $restart_after" >&2
            return 1
        fi

        kubectl wait --for=condition=Ready "pod/$pod" -n "$NAMESPACE" --timeout=60s >/dev/null
        current_uid=$(kubectl get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.metadata.uid}')
        if [[ "$current_uid" != "$uid" ]]; then
            echo "run=$run: Pod UID changed during recovery" >&2
            return 1
        fi
        recovered_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)

        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$BENCHMARK" "$MODE" "$run" "$pod" "$uid" "$ready_us" "$kill_us" \
            "$kill_utc" 0 "$restart_after" "$restart_seen_us" "$recovered_us" \
            >> "$EVENTS_CSV"
        echo "run=$run killed_pid=$pids restartCount=0->1 same_pod_uid=true"
        previous_uid=$uid
    done
}

inject_faults > "$INJECTOR_LOG" 2>&1 &
injector_pid=$!

runner_args=(
    --scenario 1 --nums "$RUNS" --duration "$DURATION" --arch aadp
    --benchmark "$BENCHMARK" --profile full --scheduler fifo
    --task-image "$TASK_IMAGE" --logger-image "$LOGGER_IMAGE"
    "${MODE_ARGS[@]}"
)

set +e
NRI_IMAGE="$CURRENT_NRI_IMAGE" PHASE_DAEMON_IMAGE="$CURRENT_PHASE_DAEMON_IMAGE" \
"$ROOT/experiments/k8s/run_k8s_experiments.sh" "${runner_args[@]}" \
    > >(tee "$RUNNER_LOG") 2>&1
runner_rc=$?
set -e

event_count=$(($(wc -l < "$EVENTS_CSV") - 1))
if (( event_count != RUNS )); then
    kill "$injector_pid" 2>/dev/null || true
    wait "$injector_pid" 2>/dev/null || true
    echo "expected $RUNS fault events before runner completion, got $event_count" >&2
    exit 1
fi
wait "$injector_pid"

result_dir=$(sed -n 's/^\[INFO\] Results directory: //p' "$RUNNER_LOG" | tail -1)
if [[ ! -d "$result_dir" ]]; then
    echo "could not resolve raw result directory from $RUNNER_LOG" >&2
    exit 1
fi

if [[ "$MODE" != vanilla ]]; then
    phase_source="$ROOT/benchmark/config/benchmarks/$BENCHMARK/phases/$MODE.yaml"
    phase_capture="$result_dir/scenario1_run_1/task-phases.yaml"
    expected_phase_data=$(sed -nE \
        's/^[[:space:]]*([a-zA-Z0-9-]+\.(phase|period)):[[:space:]]*"?(-?[0-9]+)"?.*/\1=\3/p' \
        "$phase_source" | sort)
    captured_phase_data=$(sed -nE \
        's/^[[:space:]]*([a-zA-Z0-9-]+\.(phase|period)):[[:space:]]*"?(-?[0-9]+)"?.*/\1=\3/p' \
        "$phase_capture" | sort)
    if [[ -z "$expected_phase_data" || "$captured_phase_data" != "$expected_phase_data" ]]; then
        echo "captured task-phases ConfigMap does not match $phase_source" >&2
        diff -u <(printf '%s\n' "$expected_phase_data") \
            <(printf '%s\n' "$captured_phase_data") >&2 || true
        exit 1
    fi
fi

for run in $(seq 1 "$RUNS"); do
    verification="$result_dir/scenario1_run_${run}/verification.txt"
    pod_images="$result_dir/scenario1_run_${run}/pod_images.txt"
    if [[ ! -s "$verification" ]]; then
        echo "missing verification file: $verification" >&2
        exit 1
    fi
    unexpected=$(grep '^FAIL:' "$verification" | grep -v "deployment/$TARGET_DEPLOYMENT restartCount=1" || true)
    if [[ -n "$unexpected" ]]; then
        echo "unexpected verifier failure in run $run:" >&2
        echo "$unexpected" >&2
        exit 1
    fi
    expected_run_images=("$TASK_IMAGE" "$LOGGER_IMAGE" "$CURRENT_NRI_IMAGE")
    [[ "$MODE" != vanilla ]] && expected_run_images+=("$CURRENT_PHASE_DAEMON_IMAGE")
    for expected_image in "${expected_run_images[@]}"; do
        if ! grep -F "=$expected_image" "$pod_images" >/dev/null 2>&1; then
            echo "run=$run did not capture expected image: $expected_image" >&2
            exit 1
        fi
    done
done

python3 "$ROOT/experiments/k8s/extract_middle_task_kill.py" \
    --events "$EVENTS_CSV" --result-dir "$result_dir" \
    --benchmark "$BENCHMARK" --mode "$MODE" --runs "$RUNS" \
    --chain "$SELECTED_CHAIN" --window-seconds "$WINDOW_SECONDS" \
    --output "$OUTPUT_DIR/e2e_timeseries_kill_pm15s.csv"

cat > "$OUTPUT_DIR/experiment.env" <<EOF
benchmark=$BENCHMARK
mode=$MODE
runs=$RUNS
duration_seconds=$DURATION
ready_wait_seconds=$READY_WAIT
killed_deployment=$TARGET_DEPLOYMENT
selected_chain=$SELECTED_CHAIN
task_image=$TASK_IMAGE
logger_image=$LOGGER_IMAGE
nri_image=$CURRENT_NRI_IMAGE
phase_daemon_image=$CURRENT_PHASE_DAEMON_IMAGE
raw_result_dir=$result_dir
runner_exit_code=$runner_rc
EOF

echo
echo "Middle-task kill experiment complete"
echo "  metadata/results: $OUTPUT_DIR"
echo "  raw K8s results:  $result_dir"
echo "  E2E time series:  $OUTPUT_DIR/e2e_timeseries_kill_pm15s.csv"
