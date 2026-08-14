# Final middle-task fault experiment (2026-08-13)

## Valid experiment matrix

All runs use the full benchmark profile, `aadp`, and `SCHED_FIFO`. The selected
middle task is sent `SIGKILL` after all benchmark deployments are Available and
an additional 15-second steady-state wait. Kubernetes restarts the task in the
same pod (`restartCount: 0 -> 1`).

| Benchmark | Killed task | Requested chains | Vanilla | In-phase | Optimal |
|---|---|---:|---:|---:|---:|
| RTSS2021 | planning | 1, 2, 3 | 5 | 1 | 1 |
| WATERS2019 | planner | 1, 2, 3, 4, 5 | 5 | 1 | 1 |
| Autonomous robot | path-planning | 2, 3 | 5 | 1 | 1 |

Vanilla and RTSS2021 anchored raw runs use a 35-second duration. WATERS2019 and
Autonomous robot anchored raw runs use 50 seconds to avoid orchestration/cleanup
races. Every published time series is trimmed to the identical interval from
15 seconds before through 15 seconds after the recorded kill time.

## Result files

- `e2e_timeseries_kill_pm15s.csv`: all 70 requested run/chain time series.
- `timeseries/*.csv`: one CSV per benchmark, mode, run, and requested chain.
- `summary.csv`: sample count, pre-kill mean, post-kill peak, first later source
  timestamp, timestamp-regression count, and restart-observation delay.
- `experiment_manifest.csv`: maps each of the 21 valid fault events to its raw
  experiment directory.
- `fault_events.csv`: monotonic/UTC kill and restart observations for valid runs.
- `fault_events_attempts_before_waters_rerun.csv`: audit snapshot containing two
  discarded WATERS2019 attempts whose kill occurred after logger collection.

`time_from_kill_s` is computed from the sink completion timestamp; zero is the
host monotonic timestamp immediately before `SIGKILL` was sent.

## Validation notes

- 21 valid fault events, 70 requested chain series, and 70 summaries exist.
- Every valid event records exactly one restart of the selected task.
- No requested series contains a decreasing source `arrival_time_us` value.
- All 21 verifier outputs have no unexpected failure. Their only possible
  `FAIL` is the deliberately induced `restartCount=1` condition.
- All six anchored runs record two Phase Daemon requests for the killed task:
  initial start and self-healed restart.
- Autonomous robot chain 3 is sourced by the slow TSP path. Its pre-kill data
  coverage is shorter than 15 seconds in all runs; Vanilla run 3 has no chain-3
  sink sample before the kill. The CSV preserves the samples that actually
  existed and does not synthesize missing observations.
