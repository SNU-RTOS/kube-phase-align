# SCHED_DEADLINE 실행 경로

**검토 및 비활성화 결정일: 2026-08-13 (Asia/Seoul)**

## 현재 결론과 상태

이 문서에서 `DL`은 **SCHED_DEADLINE 또는 Deadline scheduling**의 약칭이다.
dynamic linking, download 등의 뜻이 아니다.

2026-08-13 검토 결과, 아래 prototype은 엄밀한 phase alignment를 주장하기에
적합하지 않다고 판단해 기본 비활성화했다. 두 번째 release의 T0에서 깨어난 뒤
`sched_setattr()`을 실행하므로 실제 DL 활성화와 job 시작이 T0보다 수십~수백 µs
늦기 때문이다. 이는 단순 측정 noise가 아니라 현재 control flow에 내재한 순서다.

현재 운영 상태는 다음과 같다.

- `SCHED_TYPE=fifo`만 기본·검증 경로다.
- DL 전용 CPU 1–9 cpuset partition은 live board에서 제거했다.
- Kubernetes/Docker cpuset은 전체 CPU 0–63으로 복구했다.
- 전역 및 FIFO RT cgroup runtime은 기존 값 `-1`로 복구했다.
- 일반 task manifest에서 DL 전용 host-cpuset mount와 annotation env를 제거했다.
- prototype source와 setup script는 연구 기록 및 후속 설계 참고용으로 보존한다.
- 실수로 `--scheduler deadline`을 지정해도 실행되지 않는다. 코드·entrypoint·배포
  runner 모두 `RTACC_ENABLE_EXPERIMENTAL_DEADLINE=1`이 없는 DL 요청을 거부한다.

이 환경변수는 현재 DL 사용을 권장한다는 뜻이 아니라 첫 번째 보호 장치다. 일반
manifest에서 DL mount/env도 제거했으므로 gate 하나만 켜서는 prototype이 배포되지
않는다. 재현하려면 이 문서의 과거 cpuset·admission 전제를 검토하고 DL 전용 manifest를
명시적으로 복원해야 한다. 논문 본 실험에는 사용하지 않는다.

## 향후 권장 task/deployment 시나리오

후속 DL 설계에서는 기존 prototype처럼 T0 이후 정책을 활성화하지 않는다. 일반적이고
납득 가능한 target은 다음과 같다.

1. SDK/template로 periodic task를 빌드하며, 초기화와 helper thread 생성은
   `SCHED_OTHER` 상태에서 끝낸다.
2. 공통 runtime API가 CRD 또는 task spec의 `runtime`, `relative deadline`, `period`,
   `phase`를 검증한다.
3. 첫 measured release보다 충분히 전에 single-CPU placement와 DL admission을 끝내고
   `sched_setattr(SCHED_DEADLINE)`도 완료한다.
4. task의 표준 job loop는 첫 measured job을 포함해 absolute
   `clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME)`으로 release를 기다린다.
   SCHED_DEADLINE은 CPU budget/deadline enforcement를, absolute sleep은 application
   release phase를 담당하도록 두 역할을 분리한다.
5. NRI가 기존처럼 hook과 task identity를 주입하고 Phase Daemon/향후 CRD controller가
   첫 absolute release를 T0로 바꾼다. workload 본문은 phase 값을 직접 알지 않는다.
6. `sched_yield()`는 조기 job 완료 시 남은 CBS budget 반환 용도로만 취급하고,
   periodic release의 유일한 source로 사용하지 않는다.

이 구조라면 T0 이전에 DL 활성화 overhead가 끝나므로 현재의
`T0 -> sched_setattr -> job` 오차를 제거할 수 있다. 다만 DL reservation 기준과
application release grid의 상호작용, overrun, replenishment, wake-up latency는 trace로
검증해야 한다. 이를 검증하기 전에는 “배포만으로 임의 DL binary를 엄밀하게 정렬한다”는
주장을 하지 않는다.

아래 내용은 2026-08-12까지 구현·실측한 **비활성 prototype 기록**이다.

## 안전 원칙

기본 `SCHED_TYPE`은 계속 `fifo`이며 기존 FIFO 실행 경로와 phase hook 동작은
변경하지 않는다. 과거 prototype은 `SCHED_TYPE=deadline`, 명시적 experimental
gate, 제거된 DL 전용 manifest 구성을 모두 복원해야 재현할 수 있다. 해당 과거
경로에서만 전용 cpuset을 적용했다. 실험 runner가
새로 만든 partition은 task 삭제 후 원복하고, 실행 전에 이미 있던 partition은
운영자 소유 구성으로 보고 유지한다.

## Release 순서

Deadline 경로는 기존 논문의 "두 번째 job부터 phase 정렬" 의미를 유지한다.

이 absolute sleep의 호출자는 workload의 첫 job 코드나 NRI plugin이 아니라
`TaskRunner`가 선택한 `DeadlineScheduler::waitNextCycle()`이다. workload는 매 job
앞에서 공통 scheduler interface만 호출하며 FIFO/DL primitive를 직접 알지 못한다.

1. 첫 job은 `SCHED_OTHER` warm-up으로 즉시 실행한다.
2. 두 번째 release의 `clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME)`을
   `libphase_hook.so`가 가로채 phase daemon의 T0까지 기다린다.
3. T0에서 깨어난 task thread가 `sched_setattr(SCHED_DEADLINE)`을 호출한다.
4. 두 번째 job부터 DL reservation 안에서 실행한다.
5. 각 job 종료 후 `sched_yield()`로 남은 CBS runtime을 반납하고 다음
   replenishment까지 기다린다.

`sched_yield()`는 의도적으로 hook하지 않는다. DL task의 `sched_yield()`는 일반
yield가 아니라 남은 runtime을 포기하고 다음 replenishment까지 task를 throttle하는
커널 ABI다. 이를 interpose하여 별도 sleep을 넣으면 daemon T0와 CBS replenishment
기준이 달라질 수 있다.

## 비침투성의 정확한 범위

- 유지되는 것: SOURCE/MIDDLE/SINK workload 구현, task YAML, task image 구성.
- 요구되는 것: RTACC의 `TaskRunner → IScheduler::waitNextCycle()` periodic loop.
- NRI가 하는 것: library mount, `LD_PRELOAD`, `TASK_NAME` 주입. NRI가 scheduler
  release primitive나 task control flow를 생성하지는 않는다.
- 지원하지 않는 것: 임의의 외부 SCHED_DEADLINE binary에 library만 주입하여 phase를
  자동 변환하는 범용 방식.

따라서 "application modification 없이"는 RTACC runtime 위에서 scheduler만 교체할
수 있다는 뜻이다. 임의 task까지 포함하는 더 강한 투명성을 주장하면 안 된다.

## Runtime 설정

환경 변수:

- `SCHED_TYPE=deadline`: DeadlineScheduler 선택
- `SCHED_RUNTIME_RATIO`: `runtime / period`, 기본값 `0.8`
- `RTACC_DEADLINE_ALLOW_UNPINNED=1`: 진단용으로만 single-CPU 검사 해제

Deadline mode는 `kernel.sched_rt_runtime_us=-1`을 허용하지 않는다. FIFO용
`cpu.rt_runtime_us=-1` shared-cgroup workaround도 실행하지 않는다.

실험 runtime은 최종적으로 측정 WCET와 margin을 사용해 task별로 정해야 한다.
기본 0.8은 기능 검증용 초기값이며 논문의 schedulability 근거로 사용하면 안 된다.

## cpuset 요구사항

현재 NRI core-binding은 `cpuset.cpus`만 설정하므로 일반 affinity는 제한하지만
DL scheduler root-domain을 보장하지 않는다. DeadlineScheduler는 기본적으로
single-CPU affinity를 요구하고, 실제 root-domain이 없으면 커널의
`sched_setattr()` 실패를 그대로 보고하고 종료한다. FIFO로 자동 fallback하지 않는다.

노드의 cpuset 상태는 다음 read-only 검사로 확인한다.

```bash
scripts/setup/check_deadline_environment.sh <task-pid>
```

전용 partition은 다음처럼 명시적으로 관리할 수 있다.

```bash
scripts/setup/rtacc-deadline-cpuset.sh status
sudo scripts/setup/rtacc-deadline-cpuset.sh admission
sudo scripts/setup/rtacc-deadline-cpuset.sh apply
sudo scripts/setup/rtacc-deadline-cpuset.sh rollback
```

기본 배치는 CPU 1–9가 RTACC task, CPU 0과 10–63이 Kubernetes/Docker/system
영역이다. `rtacc-deadline/cpu1` … `cpu9` 각각이 한 CPU짜리 exclusive scheduler
root-domain이 된다. 적용 전 기존 task pin이 발견되면 스크립트는 중단한다.

여기서 exclusive는 cpuset sibling 및 DL admission용 scheduler domain의 의미다.
루트 cpuset에 남는 per-CPU kernel thread, IRQ, host daemon까지 CPU 1–9에서 완전히
제거하는 boot isolation은 아니다. 논문에서 interference-free core라고 주장하려면
별도로 `isolcpus`, `nohz_full`, `rcu_nocbs`, IRQ affinity/housekeeping 설정과 trace
검증이 필요하다. 현재 스크립트는 정상 동작 중인 host 서비스를 강제로 이동하지
않는다.

Pod는 `scheduling.rtacc.io/deadline-core` annotation으로 CPU를 전달받는다. 이 키는
NRI core-binding 대상이 아니므로 Pod가 일반 Kubernetes CPU 영역에서 시작하고,
`rt-entrypoint.sh`가 task process를 해당 전용 cpuset으로 옮긴 뒤 `/app/main`을
exec한다. 기존 FIFO의 `core-id`/NRI 경로는 그대로다.

FIFO 실행이 전역 RT throttle을 `-1`로 바꾼 뒤에도 Deadline 배포 경로의
`admission` 단계가 FIFO 전용 cgroup을 leaf-to-root 순서로 runtime 0으로 정상화한
뒤 기본 `950000/1000000 us`로 복구한다. 이미 양수인 사용자 설정은 덮어쓰지 않는다.
반대로 FIFO는 기존 core-id가 CPU2–10을 사용하므로 DL partition을 원복해야 했다.
현재 runner는 stale DL partition을 발견하면 제거하며 정상 FIFO 실험 종료 뒤 이를
다시 적용하지 않는다.

2026-08-12 실측용 hook/`DeadlineScheduler` 조합은 T0와 실제 wake-up,
`sched_setattr()` 전후를 읽어 다음 값을 로그로 남겼다. 현재 live FIFO hook에서는
이 DL 전용 telemetry symbol을 제거했다.

- `wake_lateness_ns`: T0부터 sleep 반환까지
- `sched_setattr_ns`: 정책 활성화 syscall 자체 시간
- `t0_to_deadline_active_ns`: T0부터 DL 정책 활성화 완료까지

따라서 현재 설계에서 두 번째 job의 시작은 T0보다 마지막 값만큼 늦다. 커널 DL
ABI에는 별도 phase 파라미터가 없으므로 이 간격을 0으로 만들 수는 없다. 측정값이
실험 허용 오차보다 크면, 관측 분포에 기반한 사전 wake-up 보상이나 DL 활성화 시점을
T0 이전으로 옮기는 별도 실험 설계가 필요하다.

AADP 실측에서는 단일 SFM 반복 6회의 T0→DL 활성 완료가 54.2–144.8 µs였고,
waters2019 9-task 동시 실행에서는 87.2–141.3 µs였다. 이 값은 현재 보드의 관측값이지
일반적인 상한이나 WCET가 아니다.

## 검증 항목

각 task에 대해 최소한 다음을 기록한다.

```bash
grep -E 'Cpus_allowed_list|Mems_allowed_list' /proc/<pid>/status
cat /proc/<pid>/cgroup
chrt -p <pid>
grep -E 'policy|dl.runtime|dl.deadline' /proc/<pid>/sched
cat /proc/sys/kernel/sched_rt_runtime_us
```

추가로 `sched_switch`, `sched_wakeup`, `sched_migrate_task` trace와 각 release의
target/actual wakeup 차이를 수집해 migration, CBS throttle, phase miss를 구분한다.
