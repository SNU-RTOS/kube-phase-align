# WATERS Industrial Challenge 2019 벤치마크 보고서

## 최종 WCET와 optimal phase (2026-08-21)

| Task | Period (ms) | 보수적 측정 WCET (ms) | Phase (ms) | ConfigMap (µs) |
|---|---:|---:|---:|---:|
| lidar-grabber | 33 | 7.118 | 2.508 | 2,508 |
| canbus-polling | 10 | 0.519 | 2.107 | 2,107 |
| localization | 400 | 14.381 | 2.626 | 2,626 |
| sfm | 33 | 3.981 | 0.255 | 255 |
| lane | 66 | 5.242 | 1.994 | 1,994 |
| detection | 200 | 8.878 | 0.358 | 358 |
| ekf | 15 | 2.229 | 2.007 | 2,007 |
| planner | 15 | 5.764 | 4.236 | 4,236 |
| dasm | 5 | 1.033 | 0.000 | 0 |

WCET는 현재 task YAML의 고정 CPU/GPU tick workload를 반복 실행해 얻은 보수적
관측 상한이다. `ticks / frequency`로 얻는 이론 실행시간과 동일한 값이 아니며,
이번 WCET 갱신으로 tick이나 실제 workload 실행량은 바뀌지 않는다.

실험에서는 `--phase-preset optimal --scheduler fifo`를 사용한다.

## 1. 보고서 범위

이 문서는 WATERS Industrial Challenge 2019에서 제시한 자율주행
ADAS(Advanced Driver-Assistance System) 벤치마크의 태스크 집합, 주기,
데이터 의존 관계(DAG), 그리고 source-to-sink 처리 경로를 정리한다. 또한 원본
Challenge 모델과 이 repository의 `benchmark/config/benchmarks/waters2019/tasks`
구현 사이의 차이를
명시한다.

수치와 원본 구조의 기준 자료는 다음 두 문서이다.

1. A. Hamann et al., [WATERS Industrial Challenge 2019 공식 명세][challenge]


[challenge]: https://www.ecrts.org/forum/download/WATERS_Industrial_Challenge_2019_final.pdf

## 2. 벤치마크 개요

WATERS 2019 벤치마크는 NVIDIA Jetson TX2에서 동작하는 end-to-end 자율주행
응용을 모델링한다. 센서 및 차량 상태를 읽는 태스크에서 시작해 위치 추정, 환경
인식, 경로 계획을 거쳐 최종 차량 제어 명령을 쓰는 DASM 태스크로 끝난다.

모델의 핵심 특성은 다음과 같다.

- 응용 태스크는 총 9개이다.
- 각 태스크는 독립적으로 주기 활성화되는 implicit-deadline periodic task이며
  `deadline = period`이다.
- 태스크 간 의존성은 선행 태스크 완료가 후행 태스크를 직접 깨우는 strict
  precedence가 아니다. 생산자는 완료 시 버퍼에 결과를 기록하고, 독립적으로
  활성화된 소비자는 버퍼의 가장 최근 값을 읽는 **soft data dependency**를
  사용한다.
- SFM, Localization, Lane Detection은 CPU/GPU 구현을 선택할 수 있고,
  Detection은 GPU 구현만 제공된다. 나머지는 CPU 태스크이다.
- 원본 분석 대상은 개별 응답시간뿐 아니라 센서 입력에서 DASM까지의
  end-to-end latency이다.

따라서 아래 그림은 데이터 흐름 관점의 DAG이다. 하나의 주기마다 모든 노드가
동시에 release되는 전통적인 single-rate DAG job으로 해석하면 안 된다.

## 3. 태스크와 주기

| ID | 태스크 | 원본 주기 (ms) | 원본 실행 선택지 | 기능 |
|---:|---|---:|---|---|
| 1 | LIDAR Grabber | 33 | CPU | LiDAR point cloud와 occupancy grid 생성 |
| 2 | DASM | 5 | CPU | 목표 조향·속도를 실제 제어 명령으로 변환하고 CAN에 기록 |
| 3 | CANbus Polling | 10 | CPU | 조향, 휠, 브레이크, 가속 등 차량 상태 수집 |
| 4 | EKF | 15 | CPU | ego vehicle 및 객체 pose 추정 |
| 5 | Planner | **12** | CPU | 입력들을 이용해 목표 조향·속도 계산 |
| 6 | SFM | 33 | CPU 또는 GPU | 연속 영상에서 3차원 구조와 객체 거리 추정 |
| 7 | Localization | 400 | CPU 또는 GPU | particle filter 기반 차량 위치 추정 |
| 8 | Lane Detection | 66 | CPU 또는 GPU | 도로의 차선 경계 검출 |
| 9 | Detection | 200 | GPU | YOLOv2 기반 도로 객체 검출·분류 |

모든 태스크의 상대 deadline은 해당 주기와 같다. 원본 9개 태스크 주기의
최소공배수, 즉 hyperperiod는 **13,200 ms**이다.

## 4. 원본 task graph(DAG)

```mermaid
flowchart LR
    LID["1. LIDAR Grabber<br/>T=33 ms"]
    CAN["3. CANbus Polling<br/>T=10 ms"]
    SFM["6. SFM<br/>T=33 ms"]
    LANE["8. Lane Detection<br/>T=66 ms"]
    DET["9. Detection<br/>T=200 ms"]
    LOC["7. Localization<br/>T=400 ms"]
    EKF["4. EKF<br/>T=15 ms"]
    PLAN["5. Planner<br/>T=12 ms"]
    DASM["2. DASM<br/>T=5 ms"]

    LID -->|point cloud| LOC
    LID -->|occupancy grid| PLAN
    CAN -->|vehicle state| LOC
    CAN -->|vehicle state| EKF
    CAN -->|vehicle state| PLAN
    LOC -->|current pose| EKF
    EKF -->|pose estimation| PLAN
    SFM -->|object distance matrix| PLAN
    LANE -->|lane boundaries| PLAN
    DET -->|detected objects| PLAN
    PLAN -->|target steer and speed| DASM
```

### 4.1 DAG의 노드와 간선 집합

노드 집합은 다음과 같다.

```text
V = {
  LIDAR Grabber, CANbus Polling, SFM, Lane Detection, Detection,
  Localization, EKF, Planner, DASM
}
```

공식 명세의 Figure 6과 태스크별 입출력 설명을 합치면 간선 집합은 다음과 같다.

```text
E = {
  LIDAR Grabber -> Localization,
  LIDAR Grabber -> Planner,
  CANbus Polling -> Localization,
  CANbus Polling -> EKF,
  CANbus Polling -> Planner,
  Localization -> EKF,
  EKF -> Planner,
  SFM -> Planner,
  Lane Detection -> Planner,
  Detection -> Planner,
  Planner -> DASM
}
```

DAG에는 cycle이 없으며, 다섯 개의 source가 Planner 앞에서 합류한다.
Localization과 EKF를 거치는 긴 경로 외에도 LIDAR와 CAN 데이터가 Planner로
직접 들어가는 짧은 경로가 존재한다.

## 5. 전체 source-to-sink 처리 경로

공식 Challenge 모델의 DAG에서 sensor/source 노드부터 DASM까지 도달하는 경로는
총 8개이다. 아래 ID는 Casini et al. 해법 논문의 processing-chain ID를 따른다.

| 원본 Chain ID | 처리 경로 |
|---:|---|
| 0 | `Detection -> Planner -> DASM` |
| 1 | `SFM -> Planner -> DASM` |
| 2 | `Lane Detection -> Planner -> DASM` |
| 3 | `CANbus Polling -> Localization -> EKF -> Planner -> DASM` |
| 4 | `LIDAR Grabber -> Localization -> EKF -> Planner -> DASM` |
| 5 | `LIDAR Grabber -> Planner -> DASM` |
| 6 | `CANbus Polling -> EKF -> Planner -> DASM` |
| 7 | `CANbus Polling -> Planner -> DASM` |

원본 논문은 주기적으로 polling하는 여러 태스크가 연결된 경로의 latency를 다음
형태로 계산한다.

```text
Lx = Σ(Ri + Ti) - Tfirst
```

여기서 `Ri`는 경로에 속한 태스크의 worst-case response time, `Ti`는 주기,
`Tfirst`는 첫 태스크의 주기이다. 각 소비자가 독립적으로 주기 활성화되므로,
이 식에는 중간 단계마다 최신 데이터가 소비될 때까지 기다리는 sampling delay가
반영된다.

## 6. 이 repository의 구현과 원본의 차이

현재 repository의 기본 WATERS workload는
`benchmark/config/benchmarks/waters2019/tasks/*.yaml`에 정의되어 있다. 원본의 9개 태스크 이름과
대부분의 주기는 유지하지만, 실험용 task-chain runtime에 맞춰 graph와 일부
파라미터를 단순화했다.

### 6.1 주기 비교

| 태스크 | WATERS 2019 원본 (ms) | 현재 repository (ms) | 상태 |
|---|---:|---:|---|
| LIDAR Grabber | 33 | 33 | 동일 |
| DASM | 5 | 5 | 동일 |
| CANbus Polling | 10 | 10 | 동일 |
| EKF | 15 | 15 | 동일 |
| Planner | **12** | **15** | 변경 |
| SFM | 33 | 33 | 동일 |
| Localization | 400 | 400 | 동일 |
| Lane Detection | 66 | 66 | 동일 |
| Detection | 200 | 200 | 동일 |

Planner 주기가 15 ms로 변경되어 현재 repository 설정의 hyperperiod는
**6,600 ms**이다. 이 값은 원본 주기를 사용한 13,200 ms와 다르다.

### 6.2 graph 비교

현재 구현이 명시적으로 구성하는 체인은 다음 5개이다.

```mermaid
flowchart LR
    LID["lidar-grabber"] --> LOC["localization"]
    CAN["canbus-polling"] --> LOC
    LOC --> EKF["ekf"]
    EKF --> PLAN["planner"]
    SFM["sfm"] --> PLAN
    LANE["lane"] --> PLAN
    DET["detection"] --> PLAN
    PLAN --> DASM["dasm"]
```

| Repository Chain ID | 구현 경로 | 대응하는 원본 Chain ID |
|---:|---|---:|
| 1 | `lidar-grabber -> localization -> ekf -> planner -> dasm` | 4 |
| 2 | `canbus-polling -> localization -> ekf -> planner -> dasm` | 3 |
| 3 | `sfm -> planner -> dasm` | 1 |
| 4 | `lane -> planner -> dasm` | 2 |
| 5 | `detection -> planner -> dasm` | 0 |

현재 YAML에는 원본의 다음 세 직접 간선이 없다.

- `lidar-grabber -> planner`
- `canbus-polling -> ekf`
- `canbus-polling -> planner`

따라서 원본 Chain ID 5, 6, 7에 해당하는 세 개의 짧은 경로는 현재 repository의
E2E chain으로 측정되지 않는다. 또한 repository Chain ID는 자체적으로 다시
부여한 값이므로 원본 논문의 Chain ID와 숫자가 일치하지 않는다.

### 6.3 실행 모델상의 추가 차이

- 원본은 실제 CPU 연산, GPU kernel, host-to-device/device-to-host copy와 메모리
  간섭을 분석 대상으로 삼는다.
- 현재 repository는 CPU phase를 busy loop로 실행하고, GPU phase는 설정된 GPU
  clock을 기준으로 한 sleep으로 시간을 모델링한다. 실제 CUDA kernel contention이나
  copy-engine contention을 재현하지 않는다.
- repository의 shared-memory message에 source timestamp와 chain metadata를 넣고
  DASM에서 data age를 기록하는 방식은 원본의 soft dependency와 end-to-end
  관측 목적을 실험 가능한 형태로 구현한 것이다.

## 7. 해석 시 주의사항

1. “WATERS 2019 원본 결과”를 재현하려면 Planner 주기를 12 ms로 사용하고,
   누락된 세 직접 간선을 포함한 8개 경로를 다뤄야 한다.
2. 현재 repository의 기본 결과를 설명할 때는 “WATERS 2019 기반의 5-chain
   변형 benchmark”라고 표현하는 것이 정확하다.
3. Mermaid 그림의 화살표는 데이터 의존성을 뜻한다. 후행 태스크가 선행 태스크의
   완료 이벤트에 의해 즉시 활성화된다는 의미가 아니다.
4. 원본 Challenge 명세는 `period = deadline`을 가정한다. repository YAML에는
   deadline 필드가 별도로 없으며 DeadlineScheduler도 `deadline = period`로
   해석한다. 다만 현재 `runtime = SCHED_RUNTIME_RATIO × period`는 기능 검증
   기본값이므로 원본 schedulability 분석과 비교하기 전에 WCET 기반으로 보정해야 한다.

## 8. Repository 근거 파일

- 태스크 YAML: `benchmark/config/benchmarks/waters2019/tasks/`
- 하드웨어별 workload 설정: `benchmark/config/hardware.yaml`
- 기본 graph 설명: `README.md`의 **기본 task graph**
- 주기 실행 및 메시지 처리: `benchmark/src/core/TaskRunner.cpp`
