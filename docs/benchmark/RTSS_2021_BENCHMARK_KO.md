# RTSS 2021 benchmark

## Task chain

```text
Chain 1: 2d-perception -> perception-fusion -> tracking -> prediction -> planning -> control
Chain 2: 3d-perception -> perception-fusion -> tracking -> prediction -> planning -> control
Chain 3: localization -> planning -> control
```

`perception-fusion`은 chain 1과 2를 병합하고, `planning`은 perception 경로와
localization 경로를 병합한다. 각 edge는 공통 TaskRunner의 합성 SHM payload인
256-byte buffer를 사용한다.

## Task set

| Task | Type | Chain ID | Period (ms) | AADP ticks @ 2.2 GHz |
|---|---|---|---:|---:|
| `2d-perception` | SOURCE | 1 | 33 | 1,735,699 |
| `3d-perception` | SOURCE | 2 | 100 | 5,715,931 |
| `perception-fusion` | MIDDLE | 1, 2 | 100 | 28,699,991 |
| `tracking` | MIDDLE | 1, 2 | 100 | 60,733,476 |
| `prediction` | MIDDLE | 1, 2 | 100 | 19,957,484 |
| `planning` | MIDDLE | 1, 2, 3 | 100 | 79,219,155 |
| `control` | SINK | 1, 2, 3 | 10 | 3,338,201 |
| `localization` | SOURCE | 3 | 100 | 7,618,012 |

제공된 ticks는 각 task의 단일 CPU `complete` phase에 그대로 배치했다. 현재
`default` phase preset은 모든 offset이 0이며, 별도 분석으로 얻은 offset은 custom
ConfigMap 또는 `.conf` 파일로 전달할 수 있다.

## 실행

```bash
# Native (AADP)
sudo ./experiments/native/run_all_tasks.sh --benchmark rtss2021 --arch aadp

# 일반 Kubernetes 배포
./deployment/k8s/deploy.sh --benchmark rtss2021

# Kubernetes 반복 실험: full 또는 chain1/chain2/chain3
./experiments/k8s/run_k8s_experiments.sh \
  --scenario 1 --nums 1 --benchmark rtss2021 --profile full --arch aadp
```

Task 설정은 `benchmark/config/benchmarks/rtss2021`, Kubernetes Deployment는
`deployment/k8s/benchmarks/rtss2021`에 있다.
