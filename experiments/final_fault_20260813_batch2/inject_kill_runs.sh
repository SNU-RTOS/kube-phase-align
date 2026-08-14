#!/usr/bin/env bash
set -euo pipefail

if (( $# != 8 )); then
    echo "usage: $0 BENCHMARK MODE NUM_RUNS DEPLOYMENT CONTAINER EXACT_COMMAND DEPLOYMENTS_CSV EVENTS_CSV" >&2
    exit 2
fi

benchmark=$1
mode=$2
num_runs=$3
deployment=$4
container=$5
exact_command=$6
IFS=',' read -r -a deployments <<< "$7"
events_csv=$8
namespace=rtacc
previous_uid=""

for run in $(seq 1 "$num_runs"); do
    pod=""
    uid=""
    while true; do
        all_present=true
        for item in "${deployments[@]}"; do
            if ! kubectl get -n "$namespace" "deployment/$item" >/dev/null 2>&1; then
                all_present=false
                break
            fi
        done
        if [[ "$all_present" == true ]]; then
            pod=$(kubectl get pod -n "$namespace" -l "app=$deployment" \
                -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
            uid=$(kubectl get pod -n "$namespace" "$pod" \
                -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
            restart=$(kubectl get pod -n "$namespace" "$pod" \
                -o jsonpath="{.status.containerStatuses[?(@.name=='$container')].restartCount}" \
                2>/dev/null || true)
            ready=$(kubectl get pod -n "$namespace" "$pod" \
                -o jsonpath="{.status.containerStatuses[?(@.name=='$container')].ready}" \
                2>/dev/null || true)
            if [[ -n "$uid" && "$uid" != "$previous_uid" && "$restart" == 0 && "$ready" == true ]]; then
                break
            fi
        fi
        sleep 0.2
    done

    for item in "${deployments[@]}"; do
        kubectl rollout status -n "$namespace" "deployment/$item" --timeout=180s >/dev/null
    done

    restart_before=0
    ready_monotonic_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
    sleep 15

    current_uid=$(kubectl get pod -n "$namespace" "$pod" -o jsonpath='{.metadata.uid}')
    if [[ "$current_uid" != "$uid" ]]; then
        echo "target pod changed before kill: $uid -> $current_uid" >&2
        exit 1
    fi
    pids=$(kubectl exec -n "$namespace" "$pod" -c "$container" -- \
        pgrep -f "^${exact_command}$")
    if [[ $(wc -w <<< "$pids") -ne 1 ]]; then
        echo "expected exactly one matching PID, got: $pids" >&2
        exit 1
    fi

    kill_monotonic_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
    kill_utc=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)
    kubectl exec -n "$namespace" "$pod" -c "$container" -- kill -KILL "$pids" || true

    restart_after=0
    restart_observed_monotonic_us=$kill_monotonic_us
    for _ in $(seq 1 300); do
        restart_after=$(kubectl get pod -n "$namespace" "$pod" \
            -o jsonpath="{.status.containerStatuses[?(@.name=='$container')].restartCount}" \
            2>/dev/null || true)
        if [[ "$restart_after" =~ ^[0-9]+$ ]] && (( restart_after > 0 )); then
            restart_observed_monotonic_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
            break
        fi
        sleep 0.1
    done
    if [[ ! "$restart_after" =~ ^[0-9]+$ ]] || (( restart_after != 1 )); then
        echo "expected restartCount=1 for $pod, got: $restart_after" >&2
        exit 1
    fi

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$benchmark" "$mode" "$run" "$pod" "$ready_monotonic_us" "$kill_monotonic_us" \
        "$kill_utc" "$restart_before" "$restart_after" "$restart_observed_monotonic_us" \
        >> "$events_csv"
    echo "run=$run killed $pod pid=$pids; restart 0->1"
    previous_uid=$uid

    if (( run < num_runs )); then
        while kubectl get pod -n "$namespace" "$pod" >/dev/null 2>&1; do
            sleep 0.2
        done
    fi
done
