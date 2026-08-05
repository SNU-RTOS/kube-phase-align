# Autonomous Robot Phase-Control Benchmark

## 1. 목적과 구현 범위

이 benchmark는 기존 WATERS 2019 runtime과 phase system을 그대로 재사용하면서
자율 로봇의 세 processing chain을 대상으로 다음 가설을 평가한다.

1. LD_PRELOAD 기반 phase alignment가 지정 phase를 실제 periodic release에
   정확하게 반영하는가?
2. 반복 Pod 배포에서 phase alignment가 run별 maximum data age(MDA)의 변동을
   줄이는가?
3. `in-phase`, `optimal`, `worst` phase 설정 사이에 E2E data age 차이가 있는가?

실제 SLAM, TSP, MPC 또는 CUDA kernel을 실행하지 않는다. CPU phase는 고정 assembly
busy loop, GPU phase는 configured GPU clock에 따른 relative sleep으로 timing만
모사한다. 통신, metadata 복사, logger 호출 시간은 task response time에 자연스럽게
포함된다.

## 2. Task graph와 data semantics

```text
Depth Estimation ──────────────────────────────┐
                                               v
SLAM ──┐                                  MPC (SINK)
       ├──> Path Planning (MIDDLE) ────────────^
TSP ───┘
```

| Chain | 경로 |
|---:|---|
| 1 | Depth Estimation → MPC |
| 2 | SLAM → Path Planning → MPC |
| 3 | TSP → Path Planning → MPC |

모든 task는 독립 periodic task다. Consumer는 release 시점에 SHM double buffer에서
가장 최근에 완료된 producer 값을 읽는다. Producer가 느리면 같은 sample을 여러
consumer job이 재사용할 수 있다. Path Planning은 SLAM과 TSP의 source timestamp를
둘 다 보존하고, MPC는 Depth Estimation의 timestamp와 Path Planning이 전달한 두
timestamp를 각각 기록한다.

모든 SHM buffer는 256 byte다. 이 값은 application payload만이 아니라 다음 전체
wire buffer 크기다.

```text
[TaskHeader 36 B][AccumulatedChain 16 B × N][synthetic payload]
```

Source에는 chain record 하나, Path Planning output에는 최대 두 개가 들어가므로
256 byte로 충분하다. Payload 영역은 기존 WATERS runtime처럼 pattern byte로 채운다.
Queue는 없고 새 write가 이전 buffer 값을 덮어쓸 수 있다.

## 3. AADP workload 설정

AADP의 CPU frequency 2.2 GHz와 modeled GPU frequency 1.215 GHz를 사용한다. CPU
busy loop에는 실제 PMU 보정값 `avg_cycles_per_loop=16.000064`가 적용된다.

| Task | Period | Runnable | 장치 | AADP ticks | 이론 시간 |
|---|---:|---|---|---:|---:|
| Depth Estimation | 500 ms | Preprocessing | CPU | 8,021,900 | 3.646 ms |
|  |  | GPU | modeled GPU | 47,478,261 | 39.077 ms |
|  |  | Postprocessing | CPU | 7,807,099 | 3.549 ms |
| SLAM | 1,000 ms | Main | CPU | 963,325,000 | 437.875 ms |
| Task Allocation (`tsp`) | 10,000 ms | Main | CPU | 19,266,500,000 | 8,757.500 ms |
| Path Planning | 2,000 ms | Preprocessing | CPU | 8,021,900 | 3.646 ms |
|  |  | GPU | modeled GPU | 141,010,435 | 116.058 ms |
|  |  | Postprocessing | CPU | 7,807,099 | 3.549 ms |
| Control (`mpc`) | 40 ms | Main | CPU | 71,286,050 | 32.403 ms |

CPU phase는 실제 Neoverse N1에서 busy loop로 실행하지만 GPU phase는 실제 CUDA
kernel이나 RTX A4500 PMU cycle을 소비하지 않고 `ticks / modeled frequency`만큼
sleep한다. 따라서 아래 시간과 측정 WCET는 연구용 timing workload 결과이며 실제
로봇 알고리즘의 certified WCET를 뜻하지 않는다. Kubernetes verifier는 각 task의
이론 합산시간에서 80~130% 범위를 벗어나면 workload 설정 실패로 처리한다.

Container에서는 반드시 다음 환경변수가 필요하다.

```text
HARDWARE_CONFIG_PATH=/app/config/hardware.yaml
```

이 설정이 없으면 기존 runtime의 fallback GPU frequency가 0이어서 GPU phase가
생략된다. 이번 구현에서 Kubernetes ConfigMap과 Docker Compose 환경에 이 경로를
추가하고 runtime이 해당 환경변수를 읽도록 수정했다.

## 4. Phase 정의와 preset

Phase daemon의 단위는 microsecond지만 사용자-facing preset은 millisecond 정수다.
각 값은 task period 미만이어야 하며 release 목표는 다음 congruence다.

```text
release_time_us mod period_us = phase_us
```

LD_PRELOAD mode에서는 첫 job이 즉시 실행된다. 첫 번째
`clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME)`을 daemon이 계산한 T0로 바꾸고,
그 차이를 이후 absolute sleep에 계속 적용한다. 따라서 두 번째 job부터 phase grid에
놓인다. OCI mode는 main process가 시작되기 전에 container start만 T0까지 지연하므로
그 뒤 initialization 시간이 phase error로 남는 legacy 비교군이다.

| Preset | Depth | SLAM | TSP | Path Planning | MPC |
|---|---:|---:|---:|---:|---:|
| in-phase | 0 | 0 | 0 | 0 | 0 |
| optimal | 34 | 599 | 1,279 | 37 | 0 |
| worst | 35 | 601 | 1,281 | 38 | 0 |

`optimal`은 modeled producer completion을 downstream release boundary에 맞춘다.
`worst`는 관련 producer completion이 downstream release보다 약 1 ms 늦어지게 해
최신값 consumer가 다음 release까지 기다리도록 만든 boundary-adversarial preset이다.
이는 제공된 고정 execution model에서의 분석용 preset이며, 임의 workload와 실제
GPU까지 포함한 전역 최적해/최악해를 주장하지 않는다.

`autonomous_robot_phase_analysis.py`가 preset drift를 검사하고 한 hyperperiod의
steady-state latest-value semantics를 모사한다.

```bash
python3 experiments/analysis/autonomous_robot_phase_analysis.py --preset all
```

Model prediction:

| Preset | Chain 1 MDA | Chain 2 MDA | Chain 3 MDA |
|---|---:|---:|---:|
| in-phase | 572 ms | 3,152 ms | 20,152 ms |
| optimal | 558 ms | 2,553 ms | 18,873 ms |
| worst | 577 ms | 3,591 ms | 20,911 ms |

실제 scheduler jitter, startup, copy/logger overhead가 있으므로 측정값은 위 수치와
정확히 같지 않을 수 있다.

## 5. 파일 구조

```text
benchmark/config/benchmarks/autonomous-robot/
├── tasks/
│   ├── depth-estimation.yaml
│   ├── slam.yaml
│   ├── tsp.yaml
│   ├── path-planning.yaml
│   └── mpc.yaml
├── phases/
│   ├── in-phase.yaml / .conf
│   ├── default.yaml / .conf
│   ├── optimal.yaml / .conf
│   └── worst.yaml / .conf

deployment/k8s/benchmarks/autonomous-robot/
├── 30-depth-estimation-deployment.yaml
├── 31-slam-deployment.yaml
├── 32-tsp-deployment.yaml
├── 33-path-planning-deployment.yaml
└── 34-mpc-deployment.yaml
```

`*.yaml` phase 파일은 Kubernetes ConfigMap이고 `*.conf`는 native launcher용
millisecond 설정이다.

## 6. Build와 image import

```bash
cmake -S benchmark -B build -DCMAKE_BUILD_TYPE=Production
cmake --build build -j

./deployment/docker/build-images.sh --arch arm64 --no-push
GIT_HASH="$(git rev-parse --short HEAD)"
docker save -o /tmp/autonomous-robot-images.tar \
  "ghcr.io/snu-rtos/rtacc:${GIT_HASH}" \
  "ghcr.io/snu-rtos/rtacc:logger-${GIT_HASH}"
sudo k3s ctr images import /tmp/autonomous-robot-images.tar
```

Phase daemon/NRI image가 아직 없다면 기존 README의 phase-system image build도
수행한다. Runner는 task/logger image가 K3s containerd에 없으면 시작하지 않는다.
작업 트리가 dirty인 상태에서는 Git hash tag가 기존 image와 같을 수 있으므로
source 변경 뒤에는 반드시 task image를 다시 build/import해야 한다.

## 7. Native smoke test

```bash
sudo ./experiments/native/run_all_tasks.sh \
  --benchmark autonomous-robot \
  --phase-preset optimal \
  --arch aadp \
  --duration 30
```

Native launcher의 phase는 애플리케이션 scheduler가 첫 job부터 직접 적용한다.
Kubernetes LD_PRELOAD 실험의 “첫 job 즉시, 두 번째부터 정렬”과는 검증 목적이
다르다.

## 8. Kubernetes 실행

### Full optimal LD_PRELOAD

```bash
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full \
  --mode phase --hook-mode ld-preload --phase-preset optimal
```

Full core map:

| Process | Core |
|---|---:|
| logger | 0 |
| depth-estimation | 2 |
| slam | 3 |
| tsp | 4 |
| path-planning | 5 |
| mpc | 6 |

Core 1은 full profile에서 비워둔다. Task는 모두 SCHED_FIFO priority 99이고 공용
`rtacc-tasks` cgroup의 `cpu.rt_runtime_us=-1`을 사용한다.

### 비교 matrix

```bash
# Vanilla: phase injection off, core binding on
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full --mode vanilla

# OCI, zero phase
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full \
  --mode in-phase --hook-mode oci-hook

# OCI, optimal phase
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full \
  --mode phase --hook-mode oci-hook --phase-preset optimal

# LD_PRELOAD, zero phase
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full \
  --mode in-phase --hook-mode ld-preload

# LD_PRELOAD, optimal/worst
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full \
  --mode phase --hook-mode ld-preload --phase-preset optimal

./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full \
  --mode phase --hook-mode ld-preload --phase-preset worst
```

기본 실행은 namespace/PV를 이 프로젝트 경로로 재생성한다. 이미 올바른 인프라를
보존하려면 `--reuse-infrastructure`를 사용한다.

### Chain subset

```text
--profile chain1  depth-estimation → mpc
--profile chain2  slam → path-planning → mpc
--profile chain3  tsp → path-planning → mpc
```

Subset에서는 logger=0, task=1부터 연속 core를 사용한다. 빠른 기능 검증에 적합하지만
full MDA 비교에는 `--profile full`을 사용한다.

## 9. Custom phase 조작

기존 preset을 복사해 `.phase` 값만 수정한다. 값은 microsecond 정수이고 반드시
해당 period보다 작아야 한다.

```yaml
data:
  depth-estimation.phase: "3000"
  depth-estimation.period: "500"
```

```bash
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 30 --duration 60 --arch aadp \
  --benchmark autonomous-robot --profile full \
  --mode phase --hook-mode ld-preload \
  --phase-file /absolute/path/to/custom-phase.yaml
```

Runner는 다섯 task의 phase/period 누락, period 불일치, `phase >= period`를 배포 전에
거부한다. `--mode in-phase`는 preset/custom 값보다 우선하며 모든 phase를 0으로
만든다.

## 10. 결과와 분석

각 run에는 다음이 보존된다.

```text
scenario1_run_N/
├── run.env
├── phase-offsets.yaml
├── individual_task_<task>.csv
├── middle_task_path-planning.csv
├── e2e_chain_1.csv
├── e2e_chain_2.csv
├── e2e_chain_3.csv
├── nri-phase-hook.log
├── nri-core-binding.log
├── phase-daemon.log
└── verification.txt
```

`e2e_latency_us`가 data age다. `chain_start_id`는 source sequence이므로 첫
unaligned source job은 `chain_start_id=0`으로 제거할 수 있다. 제공된 비교 도구는
이를 자동 제외하고 all-sample 분포와 run별 MDA 분포를 모두 계산한다.

```bash
python3 experiments/analysis/autonomous_robot_compare_experiments.py \
  vanilla=experiments/<vanilla-dir> \
  oci-optimal=experiments/<oci-dir> \
  ld-in-phase=experiments/<ld-zero-dir> \
  ld-optimal=experiments/<ld-optimal-dir> \
  ld-worst=experiments/<ld-worst-dir>
```

## 11. 자동 검증 조건

`verify_k8s_run.sh`는 다음 조건을 모두 검사한다.

- logger와 선택 task Deployment가 Available
- restart count 0
- task별 SCHED_FIFO
- profile별 지정 CPU core
- 공용 RT cgroup의 `cpu.rt_runtime_us=-1`
- Autonomous Robot 평균 response time이 target의 80~130%
- phase mode에서 task별 NRI injection과 daemon request
- in-phase에서 daemon response phase 0
- LD_PRELOAD에서 첫 job을 제외한 release의 circular phase error 최대 2 ms
- profile에 필요한 모든 E2E chain CSV와 numeric sample

TSP처럼 긴 task는 짧은 smoke run에서 두 번째 aligned job이 완료되지 않을 수 있다.
측정시간이 `2 × period + execution`보다 짧은 경우 actual phase sample 검증은
daemon T0 확인과 함께 `SKIP`된다. 60초 정식 실험에서는 TSP actual release sample도
필수다.

## 12. SCHED_DEADLINE 확장 지점과 제한

현재 실제 구현/검증 scheduler는 SCHED_FIFO뿐이다. `TaskConfig`,
`SchedulingConfig`, `SCHED_TYPE`, deadline runtime ratio 필드는 이미 존재하지만
TaskFactory에 deadline scheduler가 등록되어 있지 않다. 따라서
`SCHED_TYPE=deadline`을 지금 설정하면 초기화가 실패하는 것이 정상이다. 향후에는
`IScheduler` 구현과 `sched_setattr`, runtime/deadline/period validation, verifier
policy 검사를 추가하면 task YAML을 바꾸지 않고 확장할 수 있다.

기타 제한:

- 실제 GPU contention, CUDA stream, H2D/D2H copy는 모델링하지 않는다.
- Static phase preset은 measured execution time이 크게 바뀌면 다시 계산해야 한다.
- 30회 × 60초 결과가 연구 결론을 내기 위한 최소 실험이며, 현재 포함된 smoke
  결과 하나만으로 phase alignment의 통계적 효과를 주장하지 않는다.
- 첫 job은 phase-aligned가 아니므로 최종 분석에서 `chain_start_id=0`을 제외한다.

## 13. 완료 검증 기록

2026-08-03 AADP에서 새 tick 설정으로 full profile, in-phase/LD_PRELOAD, 35초
실행을 수행했다. 첫 job을 제외한 관측 결과는 다음과 같다.

| Task | 표본 | 이론 workload | 평균 | 관측 최대 |
|---|---:|---:|---:|---:|
| Depth Estimation | 75 | 46.272 ms | 46.546 ms | 46.602 ms |
| SLAM | 38 | 437.875 ms | 438.261 ms | 438.359 ms |
| Task Allocation (`tsp`) | 2 | 8,757.500 ms | 8,763.013 ms | 8,763.092 ms |
| Path Planning | 19 | 123.253 ms | 123.482 ms | 123.578 ms |
| Control (`mpc`) | 940 | 32.403 ms | 32.560 ms | 32.705 ms |

이는 한 번의 35초 실험에서 관측한 최대값이며 certified WCET가 아니다. 특히 10초
주기의 Task Allocation은 warm-up 제외 표본이 2개이므로 장시간 반복 측정이 필요하다.

직접 수행한 주요 검증:

- C++ production build 성공
- 모든 task YAML load 및 native 5-task 실행 성공
- 세 E2E chain 생성 성공
- phase preset deterministic model 검사 성공
- Kubernetes manifest client/server dry-run 성공
- Autonomous Robot full, in-phase/LD_PRELOAD, 새 AADP ticks, 35초 실행 PASS
- Chain 1 in-phase/LD_PRELOAD 실행 PASS
- Chain 1 phase/OCI hook 실행 PASS
- Chain 1 vanilla 실행 PASS

Full 35초 검증에서는 task별 response target, core, SCHED_FIFO, RT cgroup,
NRI/daemon, 세 chain E2E가 모두 통과했고 실제 LD_PRELOAD phase 최대 오차는 task별
15~35 µs 범위였다. 실행 전후 boot ID도 동일해 재부팅은 없었다.
