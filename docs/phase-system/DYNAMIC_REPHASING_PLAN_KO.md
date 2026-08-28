# ConfigMap 기반 동적 Phasing 최종 설계 및 작업 계획

- 설계 확정 시각: 2026-08-28 12:58:07 KST
- 대상: 활성 FIFO/LD_PRELOAD/NRI/Phase Daemon 경로
- 제외: 비활성 controller/CRD, 역사적 Deadline prototype, 과거 실험 결과와 로그

## 1. 목적과 설계 철학

실행 중 `task-phases` ConfigMap의 유효한 phase가 바뀌면 각 task가 다음 absolute
`clock_nanosleep()`에서 가능한 한 빨리 새 phase grid로 전환되게 한다.

1. board는 task 목록을 사전 등록하지 않는다. Kubernetes의 `app` label과
   `<task>.phase`, `<task>.period` 명세만으로 동작한다.
2. workload, task YAML과 RTACC periodic loop는 바꾸지 않는다. NRI는 공통 hook,
   task identity와 제어 경로만 주입한다.
3. application data SHM과 phase control 경로를 분리한다.
4. 정상 주기에는 이미 mmap한 32-bit generation의 atomic load 한 번만 추가한다.
5. global generation이 바뀐 경우에만 UDS를 한 번 질의한다. task별 SHM은 없다.
6. barrier나 `effective_at` 없이 task별 다음 release에서 비동기로 전환한다.
7. unchanged 전용 응답, UDS budget/slack 계산과 deadline guard는 두지 않는다.
   Daemon은 성공 질의마다 항상 T0를 반환한다.

이는 임의의 외부 periodic binary를 투명하게 정렬한다는 뜻이 아니다. 대상은
`TaskRunner -> IScheduler::waitNextCycle()` 계약을 따르는 RTACC task다.

## 2. 명시적 운용 가정

동적 변경 시 해당 task의 다음 원래 absolute sleep target까지 **UDS 왕복, Daemon
처리, hook 연산을 마칠 충분한 slack이 있다**고 가정한다. 본 버전은 slack을
측정하거나 보장하지 않는다.

slack이 부족해 반환된 T0가 실제 sleep 호출 시 이미 과거이면 absolute sleep은 즉시
반환한다. phase congruence는 유지되지만 활성화 한 번을 건너뛰거나 지연될 수 있고
release shift가 `k * period`만큼 커질 수 있다. 이는 알려진 제한이다.

## 3. 주기 동작과 Hook의 역할

```text
TaskRunner
  -> RTACC FIFOScheduler::waitNextCycle()
     -> B + nP인 절대 target 계산
     -> Linux clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, target)
        -> LD_PRELOAD hook이 target을 변환
```

`FIFOScheduler`와 `waitNextCycle()`은 Linux module/API가 아니라 이 저장소의 C++
구현이다. Linux는 timer 만료와 SCHED_FIFO dispatch를 담당한다. Hook은 periodic
control flow를 만들지 않고 기존 절대 release grid를 평행 이동한다.

## 4. 제어 경로와 mmap ABI

```text
host source:        /dev/shm/rtacc-phase/
container mount:    /run/rtacc-phase/
control mmap:       /run/rtacc-phase/control.v1
UDS:                /run/rtacc-phase/phase-daemon.sock
```

host source는 tmpfs다. container에서 `/run`을 사용해도 disk 접근이 아니며 Hook은
시작 시 `open()+mmap()`을 한 번만 수행하고 이후 매 sleep마다 매핑된 메모리를
읽는다. DaemonSet은 source를 read/write mount하고 NRI는 대상 LD_PRELOAD task
container에 같은 directory를 read-only bind mount한다. 개별 task manifest나 task
사전 목록은 필요 없다. application `/dev/shm/rtacc`와도 독립적이다.

```c
struct phase_control_v1 {
    uint32_t magic;
    uint16_t abi_version;        // 1
    uint16_t struct_size;        // 16
    _Atomic uint32_t generation;
    uint32_t reserved;           // 0
};
```

- Daemon만 writer이고 Hook은 read-only mmap/acquire load를 사용한다.
- valid header는 truncate/unlink하지 않는다.
- Daemon 재시작 후 초기 cache load가 성공하면 generation을 증가시켜 running hook이
  새 cache를 다시 질의하게 한다.
- generation은 equality token이므로 uint32 wrap을 허용한다.
- mmap 실패 시 hook은 fail-open one-shot mode로 동작한다. 정상 배포에서는
  Daemon/control directory를 task보다 먼저 준비한다.

## 5. ConfigMap 처리와 cache

Watch event는 key 단위가 아니라 ConfigMap 객체 단위다.

| 변경 | event |
|---|---|
| 객체 최초 생성 | `ADDED` |
| 기존 객체에 task key 추가/값 변경 | `MODIFIED` |
| metadata-only apply | `MODIFIED`일 수 있음 |
| 객체 삭제/재생성 | `DELETED` 후 `ADDED` |

`ADDED`를 처리하지 않으면 최초 Get이 NotFound였거나 delete/recreate된 뒤 cache가
회복되지 않는다. reload는 다음 순서를 지킨다.

1. API에서 전체 ConfigMap을 Get한다.
2. lock 밖 임시 map에 모든 phase/period를 parse한다.
3. pair, `period > 0`, `0 <= phase_us < period_us`를 검증한다.
4. 기존 task의 runtime period 변경은 거부한다.
5. semantic content가 같으면 publish하지 않는다.
6. write lock에서 map과 cache generation을 함께 교체한다.
7. write lock을 해제한다.
8. mmap generation을 release store한다.

잘못된 update와 `DELETED`는 last-known-good cache/generation을 유지한다.

### Lock 질문의 정확한 답

같은 update에서 Hook이 새 mmap generation을 보고 UDS를 호출했을 때 `RLock()`은
그 update의 write lock을 기다리지 않는다. mmap generation은 cache write lock을
해제한 **뒤에만** publish되기 때문이다.

UDS handler는 `RLock()`에서 phase, period, served generation을 지역 변수로 복사한
뒤 즉시 해제한다. T0 계산과 socket write는 lock 밖이다. 다만 그 순간 **다음**
ConfigMap update가 이미 write lock을 잡았다면 그 별도 update가 끝날 때까지 잠깐
기다릴 수 있다.

## 6. UDS protocol

기존 크기를 유지한다.

```text
request  32 bytes: task_name[32]
response 32 bytes: tv_sec(8), tv_nsec(8), status(4), generation(4), phase_ns(8)
```

기존 reserved 4 bytes를 `served_generation`으로 쓴다. request에 applied generation은
넣지 않는다. unchanged 특별 처리가 없으므로 항상 T0를 반환한다. `phase_ns`는
legacy OCI 비교 경로 호환을 위해 유지한다.

## 7. T0 계산식

`P=period_us`, `φ=phase_us`, `now=CLOCK_MONOTONIC us`일 때 `T0 > now`인
가장 이른 global phase grid를 반환한다.

```text
if now < φ:
    T0 = φ
else:
    T0 = φ + (floor((now - φ) / P) + 1) * P
```

기존 `((now/P)+1)*P+φ`는 현재 period의 phase 이전이어도 다음 period로 한 번 더
밀 수 있으므로 교체한다.

## 8. 논리 sequence

### Daemon 시작

1. control file을 열거나 초기화한다.
2. ConfigMap을 전체 검증해 cache에 넣는다.
3. lock 밖에서 mmap generation을 publish한다.
4. Watch와 UDS server를 시작한다.

### Hook 최초 phasing

1. real sleep을 resolve하고 control file을 read-only mmap한다.
2. 첫 `CLOCK_MONOTONIC|TIMER_ABSTIME` 호출에서 UDS 질의한다.
3. Daemon은 phase/period/generation을 짧은 RLock에서 복사한다.
4. Daemon은 가장 이른 미래 T0와 served generation을 반환한다.
5. Hook은 `candidate_shift = T0 - original_request`를 계산한다.
6. real `clock_nanosleep(T0)` 성공 뒤에만 shift, generation, aligned를 commit한다.
7. 실패하면 원래 target으로 fail-open하고 다음 absolute sleep에서 재시도한다.

### 정상 주기

Hook은 mmap generation을 atomic load한다. applied generation과 같으면
`original_request + release_shift_ns`로 sleep하며 UDS를 사용하지 않는다.

### ConfigMap 동적 변경

1. Daemon이 `ADDED`/`MODIFIED`를 받고 전체 설정을 검증한다.
2. semantic 변경이면 cache 교체 뒤 global generation을 publish한다.
3. 각 Hook은 다음 absolute sleep에서 불일치를 발견해 UDS로 T0를 받는다.
4. unchanged task도 예외 없이 질의하고 `T0-original_request`를 다시 계산한다.
5. T0 sleep 성공 후 TLS를 commit하며 이후 새 shift를 원래 `B+nP`에 더한다.

### 실패 처리

- 최초 UDS 실패: 원래 target, aligned=false, 다음 주기 재시도.
- 동적 UDS 실패: 기존 shift/generation을 유지하고 기존 grid로 sleep한 뒤 재시도.
- T0 sleep 실패: candidate 상태를 commit하지 않고 오류를 호출자에게 반환한다.
- malformed update/period 변경: 전체 거부, 이전 cache 유지.
- metadata-only/동일 값 apply: generation 유지.

## 9. 안정성 재평가

이 설계는 충분한-slack 조건과 단일 활성 Daemon writer 전제에서 안정적인 동적
phasing을 제공한다.

- cache 완성 전에 generation이 보이지 않는다.
- 응답 직후 또 update되면 다음 sleep에서 새 mismatch가 검출된다.
- shift는 thread-local이고 성공 sleep 뒤에만 상태를 commit한다.
- global generation은 task discovery와 mount lifecycle을 단순화하며 chain의 여러
  phase가 함께 바뀌는 update에 적합하다.
- unchanged task도 질의하지만 corrected earliest-future T0와 충분한 slack 아래서는
  기존 next grid와 같아 shift가 불필요하게 `+P`되지 않는다.

다만 hard real-time 전환 보장은 아니다. UDS fan-out, scheduler interference, 매우
빠른 연속 update, mmap 준비 전 task 시작, 한 process의 여러 periodic thread가 같은
`TASK_NAME`을 공유하는 경우는 제한이다. Daemon은 DAG가 필요 없고 task별
phase/period cache만 사용한다.

## 10. 구현 및 검증 계획

1. Go/C control ABI와 mmap lifecycle 구현
2. Daemon parse/validate/semantic compare/Added+Modified/last-known-good 구현
3. corrected T0 helper와 protocol generation 구현
4. Hook TLS generation state, retry/commit과 dynamic rephasing 구현
5. NRI automatic control mount와 DaemonSet 경로 분리
6. unit test, C/Go build, manifest dry-run, `git diff --check`
7. live ConfigMap 백업 후 zero-phase에서 optimal로 변경하여 generation, UDS와
   release telemetry 검증
8. 원래 ConfigMap 복구 및 dated 최종 보고서 작성
