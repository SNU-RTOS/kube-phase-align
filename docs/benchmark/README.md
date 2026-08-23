# Benchmark 문서

이 디렉터리는 공통 TaskRunner와 phase-alignment system 위에서 실행되는 세
benchmark의 설계와 사용법을 동일한 수준에서 정리한다.

| Benchmark ID | 태스크 수 | Chain 수 | 설정 | 보고서 |
|---|---:|---:|---|---|
| `waters2019` | 9 | 5 (원본 DAG 경로는 8) | `benchmark/config/benchmarks/waters2019` | [WATERS 2019](WATERS_2019_BENCHMARK_REPORT_KO.md) |
| `autonomous-robot` | 5 | 3 | `benchmark/config/benchmarks/autonomous-robot` | [Autonomous Robot](AUTONOMOUS_ROBOT_BENCHMARK_KO.md) |
| `rtss2021` | 8 | 3 | `benchmark/config/benchmarks/rtss2021` | [RTSS 2021](RTSS_2021_BENCHMARK_KO.md) |

세 benchmark는 다음과 같은 공통 디렉터리 규칙을 사용한다.

```text
benchmark/config/benchmarks/<benchmark-id>/
├── tasks/       # 태스크별 period, 통신, CPU/GPU phase 정의
└── phases/      # native(.conf), Kubernetes(.yaml) phase preset

deployment/k8s/benchmarks/<benchmark-id>/
└── *-deployment.yaml
```

공통 하드웨어 모델과 container entrypoint는 각각
`benchmark/config/hardware.yaml`, `benchmark/config/rt-entrypoint.sh`에 있다.
비활성화된 Deadline prototype과 T0 activation 오차는
[SCHED_DEADLINE 검토 기록](SCHED_DEADLINE_KO.md)에 정리되어 있다.

Middle-task self-healing 실험은 다음 두 문서를 사용한다.

- [상세 설명서](MIDDLE_TASK_KILL_EXPERIMENT_KO.md)
- [간단 설명서](MIDDLE_TASK_KILL_EXPERIMENT_QUICK_KO.md)

2026-08-21 확정 optimal preset은 세 benchmark 모두 제공한다. Kubernetes 값은
microsecond 정수, native 값은 millisecond 실수로 같은 phase를 표현한다.

각 보고서의 WCET는 고정된 task tick workload를 반복 측정해 정한 보수적 관측
상한이다. Task YAML의 tick을 hardware frequency로 나눈 이론 실행시간과 WCET를
구분하며, WCET 갱신은 workload tick이나 실제 실행량을 변경하지 않는다.

## 실행 선택

두 실행 경로 모두 `--benchmark` 값으로 동일한 benchmark ID를 받는다.

```bash
# Native
sudo ./experiments/native/run_all_tasks.sh --benchmark waters2019
sudo ./experiments/native/run_all_tasks.sh --benchmark autonomous-robot
sudo ./experiments/native/run_all_tasks.sh --benchmark rtss2021 --arch aadp

# Kubernetes experiment
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 1 --benchmark waters2019
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 1 --benchmark autonomous-robot
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 1 --benchmark rtss2021 --arch aadp

# 최종 optimal phase로 FIFO 실험
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 10 --benchmark waters2019 --arch aadp \
  --mode phase --phase-preset optimal --scheduler fifo
```

현재 검증·운영 scheduler는 FIFO다. Deadline source는 후속 연구를 위해 남아 있지만
기본 비활성이고 논문 실험 경로에 포함하지 않는다.
