# Fault 실험 MRDA outlier와 WCET overrun 분석

## 결론

보존된 데이터만으로는 특정 upstream task에서 WCET overrun이 발생했다고
판정할 수 없다. 오히려 E2E outlier의 직접 원인은 모든 시계열에서 동일하다.
Sink가 정상 주기로 계속 실행되는 동안 `arrival_time_us`가 갱신되지 않아,
`completion_time_us - arrival_time_us`인 MRDA가 선형으로 증가했다.

- 분석 시계열: batch 1의 70개와 batch 2의 27개, 총 97개
- 최대 MRDA가 동일 source timestamp의 반복 구간에 있었던 시계열: 97/97
- sink completion gap이 sink period의 1.5배를 넘은 횟수: 0
- source timestamp 역행: 기존 두 batch 검증에서 0

따라서 관측된 peak를 WCET overrun이라고 부르는 것은 현재 증거와 맞지 않는다.
의도적으로 kill된 `planning`, `planner`, `path-planning`의 publication 중단과
느린 upstream source의 sample-and-hold가 주원인이다.

## Benchmark별 최대 관측치

| Batch | Benchmark | 최대 MRDA | peak timestamp 반복 구간 | 최대 sink completion gap | Sink period |
|---|---|---:|---:|---:|---:|
| batch 1 | RTSS2021 | 1,126.648 ms | 1.020 s | 10.221 ms | 10 ms |
| batch 1 | WATERS2019 | 1,501.522 ms | 1.450 s | 5.204 ms | 5 ms |
| batch 1 | Autonomous Robot | 29,607.695 ms | 19.960 s | 40.740 ms | 40 ms |
| batch 2 | RTSS2021 chain 1 | 1,394.514 ms | 1.090 s | 10.215 ms | 10 ms |
| batch 2 | WATERS2019 chain 3 | 1,129.397 ms | 1.105 s | 5.232 ms | 5 ms |
| batch 2 | Autonomous Robot chain 2 | 3,712.558 ms | 2.520 s | 40.451 ms | 40 ms |

`peak timestamp 반복 구간`은 최대 MRDA sample과 같은 `arrival_time_us`가
연속해서 관측된 시간이다. CSV가 kill 기준 ±15초로 잘려 있으므로 경계에 걸친
구간은 실제보다 짧게 계산될 수 있다.

## 어떤 task가 overrun했는가

### 직접 배제할 수 있는 task

Sink인 다음 task에는 period overrun 형태의 실행 공백이 없다.

- RTSS2021: `control` — 최대 completion 간격 10.221 ms / period 10 ms
- WATERS2019: `dasm` — 최대 completion 간격 5.232 ms / period 5 ms
- Autonomous Robot: `mpc` — 최대 completion 간격 40.740 ms / period 40 ms

이 차이는 각각 period 대비 최대 2.21%, 4.64%, 1.85%이며, 한 job이 다음
period까지 실행을 점유한 형태가 아니다. 특히 outlier 구간에도 sink는 정상
주기로 낡은 데이터를 반복해서 읽었다.

### outlier 경로에 있는 task

- RTSS2021: 의도적으로 kill된 `planning`
- WATERS2019: 의도적으로 kill된 `planner`
- Autonomous Robot: 의도적으로 kill된 `path-planning`

이 task들은 WCET를 초과해 실행된 것이 아니라 프로세스가 사라져 output
publication을 중단했다. Kubernetes restart 관측까지 약 1.36–2.62초가
소요되었고, 재시작 후 첫 유효 publication은 task period와 phase에 따라 더
늦을 수 있다.

Autonomous Robot의 매우 큰 batch-1 값은 특히 `tsp`의 10초 source period와
chain 3의 sample-and-hold가 결합된 결과다. `tsp` 또는 `path-planning`의
10–20초 WCET overrun을 뜻하지 않는다. Batch 2에서 보존한 chain 2도
`slam` 1초, `path-planning` 2초 주기이므로 정상 상태부터 timestamp가 여러
MPC job 동안 반복된다.

## Batch 2 verifier가 제공하는 보조 증거

Batch 2 runner log에 남은 task별 평균 response time은 모두 period보다 작다.
가장 period에 가까운 task도 `tsp` 최대 평균 8.765초/10초(87.65%), `mpc`
32.553ms/40ms(81.38%)였다. `planning`은 36.180ms/100ms,
`path-planning`은 123.586ms/2초였다. 이는 개별 job overrun이 없었다는
증명은 아니지만 지속적인 overload 또는 반복적인 WCET overrun과는 맞지 않는다.

모든 batch-2 verifier의 유일한 `FAIL`도 의도한 killed task의
`restartCount=1`이었다. Anchored run의 hook, Phase Daemon, release-phase
검증은 통과했다.

## 특정 upstream WCET overrun을 확정할 수 없는 이유

실험 당시 logger는 `individual_task_<task>.csv`에 각 job의
`arrival_time_us`, `completion_time_us`, `response_time_us`를 기록했다.
그러나 현재 workspace에는 두 fault 실험의 raw experiment 디렉터리와 해당
individual CSV가 남아 있지 않다. 보존된 E2E CSV에는 original source
timestamp와 sink completion만 있으므로 중간 task별 실행시간을 역산할 수 없다.

또한 이 시스템에는 실행 budget을 강제하는 active Deadline scheduler가 없다.
따라서 “WCET overrun” 판정 기준도 다음 중 무엇인지 명시해야 한다.

1. `response_time_us > period_us`인 deadline/period overrun
2. 개별 job 실행시간이 YAML tick으로 계산된 nominal workload target을 초과

향후 같은 실험에서는 individual CSV를 보존하고 각 task에 대해 위 두 기준의
초과 횟수, 최대값, 초과량을 계산한 뒤, 동일 monotonic 시간대의 E2E peak와
결합해야 task 귀속과 원인 판정이 가능하다.

## 산출물

- `per_series_evidence.csv`: 97개 run/chain별 peak, timestamp 반복 구간,
  sink completion gap, restart 관측 시간
- `group_summary.csv`: batch/benchmark/mode별 집계
