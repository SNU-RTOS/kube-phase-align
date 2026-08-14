#!/usr/bin/env bash
set -euo pipefail

if (( $# != 2 )); then
    echo "usage: $0 BENCHMARK vanilla|in-phase|optimal" >&2
    exit 2
fi

benchmark=$1
event_mode=$2
root=/home/root/kube-phase-align
out=$root/experiments/final_fault_20260813_batch2
events=$out/fault_events.csv
task_image=localhost/rtacc-final-task:8bc59e1-20260813
logger_image=localhost/rtacc-final-logger:8bc59e1-20260813

case "$benchmark" in
    rtss2021)
        deployment=planning
        container=planning
        exact_command='/app/main /app/config/benchmarks/rtss2021/tasks/planning.yaml'
        deployments='logger,2d-perception,3d-perception,perception-fusion,tracking,prediction,planning,control,localization'
        ;;
    waters2019)
        deployment=planner
        container=planner
        exact_command='/app/main /app/config/benchmarks/waters2019/tasks/planner.yaml'
        deployments='logger,detection,sfm,lane,lidar-grabber,canbus-polling,localization,ekf,planner,dasm'
        ;;
    autonomous-robot)
        deployment=path-planning
        container=path-planning
        exact_command='/app/main /app/config/benchmarks/autonomous-robot/tasks/path-planning.yaml'
        deployments='logger,depth-estimation,slam,tsp,path-planning,mpc'
        ;;
    *) echo "unsupported benchmark: $benchmark" >&2; exit 2 ;;
esac

case "$event_mode" in
    vanilla) mode_args=(--mode vanilla) ;;
    in-phase) mode_args=(--mode in-phase --hook-mode ld-preload) ;;
    optimal) mode_args=(--mode phase --hook-mode ld-preload --phase-preset optimal) ;;
    *) echo "unsupported mode: $event_mode" >&2; exit 2 ;;
esac

before=$(($(wc -l < "$events") - 1))
group_log=$out/${benchmark}_${event_mode}_runner.log
inject_log=$out/${benchmark}_${event_mode}_injector.log

"$out/inject_kill_runs.sh" \
    "$benchmark" "$event_mode" 3 "$deployment" "$container" "$exact_command" \
    "$deployments" "$events" > "$inject_log" 2>&1 &
inject_pid=$!

set +e
"$root/experiments/k8s/run_k8s_experiments.sh" \
    --scenario 1 --nums 3 --arch aadp "${mode_args[@]}" \
    --benchmark "$benchmark" --profile full --duration 35 --scheduler fifo \
    --task-image "$task_image" --logger-image "$logger_image" \
    2>&1 | tee "$group_log"
runner_rc=${PIPESTATUS[0]}
set -e

wait "$inject_pid"
after=$(($(wc -l < "$events") - 1))
if (( after - before != 3 )); then
    echo "expected 3 new fault events, got $((after - before))" >&2
    exit 1
fi

result_dir=$(sed -n 's/^\[INFO\] Results directory: //p' "$group_log" | tail -1)
if [[ ! -d "$result_dir" ]]; then
    echo "could not resolve result directory: $result_dir" >&2
    exit 1
fi

if [[ ! -f "$out/group_manifest.csv" ]]; then
    echo 'benchmark,mode,result_dir,runner_exit_code' > "$out/group_manifest.csv"
fi
printf '%s,%s,%s,%s\n' "$benchmark" "$event_mode" "$result_dir" "$runner_rc" \
    >> "$out/group_manifest.csv"
echo "GROUP_DONE benchmark=$benchmark mode=$event_mode result_dir=$result_dir runner_rc=$runner_rc"
