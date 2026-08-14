#!/usr/bin/env bash
set -euo pipefail

if (( $# != 7 )); then
    echo "usage: $0 BENCHMARK MODE RUN DEPLOYMENT CONTAINER EXACT_COMMAND DEPLOYMENTS_CSV" >&2
    exit 2
fi

benchmark=$1
mode=$2
run=$3
deployment=$4
container=$5
exact_command=$6
IFS=',' read -r -a deployments <<< "$7"

namespace=rtacc
events_csv=/home/root/kube-phase-align/experiments/final_fault_20260813/fault_events.csv

for item in "${deployments[@]}"; do
    until kubectl get -n "$namespace" "deployment/$item" >/dev/null 2>&1; do
        sleep 0.2
    done
    kubectl rollout status -n "$namespace" "deployment/$item" --timeout=180s >/dev/null
done

pod=$(kubectl get pod -n "$namespace" -l "app=$deployment" -o jsonpath='{.items[0].metadata.name}')
restart_before=$(kubectl get pod -n "$namespace" "$pod" -o jsonpath="{.status.containerStatuses[?(@.name=='$container')].restartCount}")
ready_monotonic_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)

sleep 15

pids=$(kubectl exec -n "$namespace" "$pod" -c "$container" -- \
    pgrep -f "^${exact_command}$")
if [[ $(wc -w <<< "$pids") -ne 1 ]]; then
    echo "expected exactly one matching PID, got: $pids" >&2
    exit 1
fi

kill_monotonic_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
kill_utc=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ)
kubectl exec -n "$namespace" "$pod" -c "$container" -- kill -KILL "$pids" || true

restart_after=$restart_before
restart_observed_monotonic_us=$kill_monotonic_us
for _ in $(seq 1 200); do
    restart_after=$(kubectl get pod -n "$namespace" "$pod" \
        -o jsonpath="{.status.containerStatuses[?(@.name=='$container')].restartCount}" 2>/dev/null || true)
    if [[ "$restart_after" =~ ^[0-9]+$ ]] && (( restart_after > restart_before )); then
        restart_observed_monotonic_us=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime)
        break
    fi
    sleep 0.1
done

if [[ ! "$restart_after" =~ ^[0-9]+$ ]] || (( restart_after <= restart_before )); then
    echo "restart was not observed for $pod" >&2
    exit 1
fi

printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$benchmark" "$mode" "$run" "$pod" "$ready_monotonic_us" "$kill_monotonic_us" \
    "$kill_utc" "$restart_before" "$restart_after" "$restart_observed_monotonic_us" \
    >> "$events_csv"

echo "killed $pod pid=$pids; restart $restart_before->$restart_after"
