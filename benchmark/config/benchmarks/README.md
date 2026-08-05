# Benchmark configuration layout

각 benchmark는 공통 TaskRunner가 읽는 동일한 구조를 사용한다.

```text
<benchmark-id>/
├── tasks/
│   └── <task-name>.yaml
└── phases/
    ├── default.conf
    ├── default.yaml
    └── <optional-preset>.{conf,yaml}
```

- `tasks/*.yaml`: task 이름, 역할, 주기, 통신 edge, CPU/GPU execution phase
- `phases/*.conf`: native launcher가 읽는 millisecond offset
- `phases/*.yaml`: Kubernetes Phase Daemon용 ConfigMap이며 offset 단위는 microsecond
- `default.*`: 별도 preset을 지정하지 않았을 때 사용하는 기준 설정

| Benchmark ID | Tasks | Phase presets |
|---|---:|---|
| `waters2019` | 9 | `default` |
| `autonomous-robot` | 5 | `default`, `in-phase`, `optimal`, `worst` |
| `rtss2021` | 8 | `default` |

공통 하드웨어 주파수와 loop calibration은 상위 `hardware.yaml`, container 실행
준비는 상위 `rt-entrypoint.sh`가 담당한다.
