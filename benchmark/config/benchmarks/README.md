# Benchmark configuration layout

각 benchmark는 공통 TaskRunner가 읽는 동일한 구조를 사용한다.

```text
<benchmark-id>/
├── tasks/
│   └── <task-name>.yaml
└── phases/
    ├── in-phase.conf / in-phase.yaml
    └── optimal.conf / optimal.yaml
```

- `tasks/*.yaml`: task 이름, 역할, 주기, 통신 edge, CPU/GPU execution phase
- `phases/*.conf`: native launcher가 읽는 millisecond offset
- `phases/*.yaml`: Kubernetes Phase Daemon용 ConfigMap이며 offset 단위는 microsecond
- `in-phase.*`: 모든 task phase가 0인 비교 설정
- `optimal.*`: 2026-08-13 확정된 benchmark별 최종 optimal phase

| Benchmark ID | Tasks | Phase presets |
|---|---:|---|
| `waters2019` | 9 | `in-phase`, `optimal` |
| `autonomous-robot` | 5 | `in-phase`, `optimal` |
| `rtss2021` | 8 | `in-phase`, `optimal` |

공통 하드웨어 주파수와 loop calibration은 상위 `hardware.yaml`, container 실행
준비는 상위 `rt-entrypoint.sh`가 담당한다.
