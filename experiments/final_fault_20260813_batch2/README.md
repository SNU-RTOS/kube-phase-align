# Middle-task fault experiment, batch 2 (2026-08-13)

## Matrix and retained chains

All experiments use the full profile, `aadp`, `SCHED_FIFO`, and the current
commit images tagged `8bc59e1-20260813`. Each condition has three runs. The
selected middle task is sent `SIGKILL` 15 seconds after all deployments become
Available; collection continues for 15 seconds or more after the kill.

| Benchmark | Killed task | Retained E2E chain | Vanilla | In-phase | Optimal |
|---|---|---:|---:|---:|---:|
| RTSS2021 | planning | 1 | 3 | 3 | 3 |
| WATERS2019 | planner | 3 | 3 | 3 | 3 |
| Autonomous Robot | path-planning | 2 | 3 | 3 | 3 |

## Outputs

- `selected_e2e_timeseries_kill_pm15s.csv`: all 27 retained chain time series,
  normalized to the sink completion time relative to the kill (`-15s..+15s`).
- `timeseries/*.csv`: one normalized CSV per benchmark/mode/run.
- `summary.csv`: per-run sample count, pre-kill mean, post-kill peak, source
  timestamp regression count, and observed restart delay.
- `fault_events.csv`: monotonic and UTC kill/restart observations.
- `group_manifest.csv`: raw experiment directory mapping.
- `deleted_nonselected_chain_csvs.txt`: audit list of deleted raw E2E files.

## Validation and pruning

- 27 fault events and 27 selected chain series were validated.
- Every selected task has `restartCount: 0 -> 1`.
- Every verifier's only failure is the deliberately induced restart count.
- All anchored runs pass hook, Phase Daemon, and release-phase checks.
- No retained series has a decreasing source `arrival_time_us` value.
- After validation and normalized output generation, 72 non-selected raw
  `e2e_chain_*.csv` files from this batch were deleted. Each raw run directory
  now retains exactly one requested E2E chain CSV.
- The pre-experiment `autonomous-robot / optimal` Phase ConfigMap was restored.

Earlier experiment directories and their CSV files were not modified.
