# ConfigMap 기반 동적 rephasing 구현 계획

## 1. 목적

실행 중인 FIFO task가 `task-phases` ConfigMap의 유효한 phase 변경을 감지하고,
다음 absolute `clock_nanosleep()` 경계에서 새 phase grid로 비동기 전환되게 한다.

목표는 다음과 같다.

- workload와 task YAML은 수정하지 않는다.
- task의 기존 periodic loop와 period는 유지한다.
- ConfigMap을 매 주기 읽거나 UDS를 매 주기 호출하지 않는다.
- 설정이 바뀌지 않은 정상 경로에는 shared-memory atomic load 한 번만 추가한다.
- ConfigMap이 바뀐 경우에만 task/thread별 UDS 질의 한 번으로 새 T0를 받는다.
- 모든 task가 동시에 전환될 필요는 없다. 각 task는 자신의 다음 release에서 가능한
  한 빨리 새 phase를 적용한다.
- `effective_at`은 사용하지 않는다.
- 역사적 실험 결과와 로그는 변경하지 않는다.

## 2. 현재 구현에서 확인된 사실

### 2.1 Phase Daemon에 DAG는 필요하지 않다

활성 Phase Daemon은 다음 두 값만 task 이름으로 조회한다.

```text
phases[task_name]  -> phase in microseconds
periods[task_name] -> period in milliseconds
```

Daemon은 DAG, predecessor, WCET, chain 정보를 사용하지 않는다. DAG는 비활성
Kubebuilder controller가 phase를 계산하는 입력일 수 있지만, 계산이 끝난 phase와
period를 서비스하는 Daemon의 runtime 책임에는 포함되지 않는다.

### 2.2 FIFOScheduler의 정체

`FIFOScheduler`와 `waitNextCycle()`은 Linux API가 아니라 이 저장소의 C++ runtime
추상화 및 구현이다.

```text
TaskRunner
  -> IScheduler::waitNextCycle()       # RTACC가 정의한 C++ interface
     -> FIFOScheduler::waitNextCycle() # RTACC 구현
        -> clock_nanosleep()           # Linux/POSIX API
        -> sched_setscheduler()        # Linux API, SCHED_FIFO 선택
```

RTACC `FIFOScheduler`는 `B + nP` 형태의 절대 release target을 계산한다. Linux는
`clock_nanosleep()` timer 만료와 `SCHED_FIFO` dispatch를 수행한다. Hook은 RTACC가
계산한 absolute target을 가로채 새 phase grid로 release-shift한다. Hook이나 Linux가
task의 periodic loop를 새로 만드는 것은 아니다.

### 2.3 현재 ConfigMap Watch의 의미

Kubernetes Watch event는 ConfigMap 내부 key 단위가 아니라 Kubernetes 객체 단위다.

| 작업 | `task-phases`에 대한 event |
|---|---|
| ConfigMap 객체 최초 생성 | `ADDED` |
| 기존 ConfigMap `.data`에 새 task key 추가 | `MODIFIED` |
| 기존 phase/period 값 수정 | `MODIFIED` |
| metadata만 수정 | `MODIFIED`가 올 수 있음 |
| ConfigMap 객체 삭제 | `DELETED` |
| 삭제 후 같은 이름으로 재생성 | `ADDED` |

따라서 새로운 task의 `<task>.phase`, `<task>.period`를 기존 ConfigMap에 추가하는
경우에는 `MODIFIED`가 전달된다. `ADDED` 처리가 필요한 주된 이유는 다음 두
failure mode다.

1. Daemon이 ConfigMap보다 먼저 시작하면 최초 `Get()`은 NotFound가 된다. 이후
   ConfigMap 생성은 `ADDED`지만 현재 switch가 이를 무시하므로 cache가 비어 있는
   상태가 계속된다.
2. ConfigMap을 delete/recreate 방식으로 교체하면 `DELETED`에서 cache가 지워지고,
   재생성의 `ADDED`를 무시하므로 다음 `MODIFIED` 또는 Daemon 재시작 전까지
   복구되지 않는다.

단순 보강은 `case watch.Added, watch.Modified:`로 묶는 작은 변경이다. 그러나
production 수준에서는 Watch 단절, 오래된 resourceVersion의 `410 Gone`, 최초
Get/List와 Watch 연결 사이의 event gap도 함께 처리해야 한다. `client-go`의
ListWatch/Reflector 또는 informer를 사용해 current state 동기화와 watch 재연결을
맡기는 편이 안전하다.

참고:

- Kubernetes API concepts, efficient detection of changes:
  <https://kubernetes.io/docs/reference/using-api/api-concepts/#efficient-detection-of-changes>
- ConfigMap watch API:
  <https://kubernetes.io/docs/reference/kubernetes-api/core/config-map-v1/>

## 3. 목표 architecture

```text
kubectl apply / API update
        |
        v
Kubernetes API server
        | object-level Watch event
        v
Phase Daemon
  1. 전체 ConfigMap parse
  2. phase/period pair 및 범위 검증
  3. last-known-good cache 원자적 교체
  4. semantic content가 달라졌을 때 generation publish
        |
        | atomic store
        v
/dev/shm/rtacc/phase-control.v1
  magic | ABI version | size | generation
        |
        | absolute sleep마다 atomic load
        v
libphase_hook.so
  generation 동일 -> 기존 release_shift로 즉시 진행
  generation 변경 -> UDS로 새 T0 1회 질의
        |
        v
/dev/shm/rtacc/phase-daemon.sock
        |
        v
Phase Daemon cache -> task별 T0 + served_generation 응답
```

## 4. shared control ABI

### 4.1 파일과 mount

파일은 다음 경로를 사용한다.

```text
/dev/shm/rtacc/phase-control.v1
```

현재 Phase Daemon과 모든 RTACC task가 이미 `/dev/shm/rtacc`를 공유하므로 새
Kubernetes Volume/PVC/VolumeMount는 필요하지 않다. NRI가 주입하는 hook library
mount와는 별개다.

Daemon은 파일을 read/write로 생성하고 task hook은 read-only로 mmap한다.

### 4.2 V1 layout

초기 ABI는 고정 크기 16-byte header로 제한한다.

```c
struct phase_control_v1 {
    uint32_t magic;              // fixed RTACC control magic
    uint16_t abi_version;        // 1
    uint16_t struct_size;        // 16
    _Atomic uint32_t generation; // only dynamic shared field
    uint32_t reserved;           // must be zero
};
```

- `generation`만 동적 제어 상태다.
- `magic`, `abi_version`, `struct_size`는 잘못된 파일이나 ABI mismatch를 거부하기
  위한 정적 안전장치다.
- V1에는 `effective_at`, task별 phase, period, content hash를 넣지 않는다.
- V1에는 명시적 on/off flag를 넣지 않는다. ConfigMap 삭제 시 last-known-good를
  유지하고, 향후 disable이 필요하면 UDS status를 별도 정의한다.
- 32-bit generation은 equality 비교만 하며 wrap을 허용한다. 40억 회 이상의 설정
  publish가 없는 실험 환경에서는 충분하다.

### 4.3 lifecycle과 memory ordering

- Daemon만 generation writer가 된다.
- 파일을 매 갱신마다 truncate/unlink하지 않는다. 같은 mmap 객체를 유지한다.
- Daemon 재시작 시 기존 유효 header를 열고 generation을 이어서 증가시킨다.
- 새 cache가 완전히 교체된 뒤 generation을 atomic store한다.
- Go writer는 `sync/atomic`, C reader는 C11 acquire atomic load를 사용한다.
- Daemon이 cache load에 실패하면 generation을 올리지 않는다.
- 동일한 semantic phase/period가 다시 apply되면 generation을 올리지 않는다.
- ConfigMap metadata/resourceVersion만 바뀐 경우도 generation을 올리지 않는다.
- Daemon rolling update 중 중복 writer를 막기 위해 control file advisory lock을
  사용한다.

`/dev/shm`은 tmpfs이므로 `msync()` 지속성은 필요하지 않다. node reboot 시 task와
Daemon이 함께 재시작된다는 현재 배포 전제를 유지한다.

## 5. Daemon 변경 계획

### 5.1 ConfigMap parsing과 cache publish 분리

현재 `loadConfigMap()`이 lock을 잡은 상태에서 기존 map을 지우며 값을 파싱한다.
다음 단계로 분리한다.

1. API에서 ConfigMap 획득
2. 임시 `map[string]TaskTiming`에 전체 parse
3. 모든 task에 phase/period pair가 존재하는지 검증
4. `period > 0` 검증
5. `0 <= phase_us < period_us` 검증
6. semantic content hash 또는 구조 비교
7. write lock 아래에서 last-known-good cache 한 번에 swap
8. lock 해제 후 generation publish

부분적으로 잘못된 ConfigMap은 일부 task만 반영하지 않고 전체 update를 거부한다.
이전 cache와 generation을 유지한다.

### 5.2 Watch 보강

1차 필수 수정:

```go
case watch.Added, watch.Modified:
    reloadAndPublish(...)
```

최종 구현에서는 직접 만든 무한 Watch loop 대신 `client-go` informer 또는
ListWatch/Reflector를 사용한다.

- 최초 current state sync
- `ADDED`, `MODIFIED`, `DELETED` 처리
- resourceVersion 연속성
- watch channel 종료 후 자동 재연결
- `410 Gone` 발생 시 fresh List/Get 후 복구
- context 취소 시 즉시 종료

`DELETED`에서는 실행 중 task를 갑자기 unphase하지 않는다. cache와 generation은
last-known-good로 유지하고 경고/metric을 남긴다. 같은 이름의 ConfigMap이 다시
`ADDED`되면 검증 후 새 cache를 publish한다.

### 5.3 T0 계산

새 phase를 가능한 빨리 적용하되 과거 T0를 반환하지 않도록 한다.

```text
deadline = now + rephase_guard
T0 = min(kP + phase) satisfying T0 >= deadline
```

`rephase_guard`는 모든 task가 공유하는 전환 시각이 아니라 UDS 왕복 중 T0가
과거가 되는 것을 막는 작은 로컬 안전 여유다. 기본값은 임의로 확정하지 않고
target board의 UDS round-trip 측정 후 정한다.

Daemon은 phase를 임의로 modulo normalize하지 않는다. 잘못된 입력을 숨기지 않도록
`0 <= phase < period`가 아니면 ConfigMap update 전체를 거부한다.

### 5.4 UDS response에 generation 결합

Hook이 받은 T0가 어느 cache generation으로 계산됐는지 알아야 한다. 현재 32-byte
response의 `reserved uint32`를 `generation uint32`로 정의하면 크기를 늘리지 않고
전달할 수 있다.

Daemon은 cache read lock 아래에서 phase, period, current generation을 함께 snapshot
하고 그 generation을 response에 넣는다. Hook은 shared page를 다시 읽은 값이 아니라
응답의 `served_generation`을 `applied_generation`으로 저장한다. 이렇게 해야 UDS
질의와 다음 ConfigMap update가 겹쳐도 새 generation을 잘못 적용 완료로 표시하지
않는다.

## 6. Hook library 변경 계획

### 6.1 process-wide control mapping

`pthread_once` 초기화에서 다음을 수행한다.

1. real `clock_nanosleep()` symbol 획득
2. `phase-control.v1` read-only open
3. header read-only `mmap(MAP_SHARED)`
4. magic/version/size 검증
5. mapping 실패 시 기존 one-shot 방식으로 fail-open

fd는 mmap 성공 후 닫을 수 있다. mapping은 process lifetime 동안 유지한다.

### 6.2 thread-local release state

```c
static __thread bool has_alignment;
static __thread uint32_t applied_generation;
static __thread int64_t release_shift_ns;
```

`release_shift_ns`는 generation으로 대체할 수 없다. generation은 새 설정이 있다는
notification이고, release shift는 매 original target을 현재 phase grid로 옮기는
실제 변환값이다.

### 6.3 absolute sleep state machine

모든 `CLOCK_MONOTONIC | TIMER_ABSTIME` 호출에서 다음 순서를 사용한다.

```text
observed = atomic_load_acquire(shared generation)

if !has_alignment or observed != applied_generation:
    query daemon once
    if valid future T0 received:
        new_shift = T0 - original_request
        sleep directly until T0
        release_shift = new_shift
        applied_generation = response.served_generation
        has_alignment = true
        return
    else:
        preserve old state
        if has_alignment:
            sleep until original_request + old release_shift
        else:
            sleep until original_request
        retry naturally at next absolute release
        return

sleep until original_request + release_shift
```

현재 library는 최초 UDS 질의 전에 `phase_aligned=true`를 설정하므로 질의가 실패하면
그 thread가 영구적으로 재시도하지 않는다. 동적 구현에서는 성공 후에만
`applied_generation`과 alignment state를 commit한다.

### 6.4 RT path에서 금지할 동작

- 매 주기 파일 open/stat/read
- 매 주기 UDS connect
- ConfigMap 또는 Kubernetes API 접근
- malloc/free
- mutex contention
- 동적 변경 실패 시 100 ms sleep retry
- debug가 꺼진 상태에서 per-cycle logging

현재 UDS client의 3회/100 ms retry는 초기 bring-up에는 사용할 수 있지만 동적
rephase 경로에는 적합하지 않다. 동적 질의는 한 번만 시도하고 실패하면 기존 grid로
release한 뒤 다음 주기에 재시도한다.

## 7. 구현 순서와 변경 파일

### 단계 A — 동작 계약과 test fixture

- control ABI header와 Go mirror 정의
- generation publish/apply 규칙 정의
- ConfigMap delete, invalid update, UDS failure 정책 고정
- absolute sleep probe 작성

예상 파일:

- `phase-system/hooks/phase_control.h` 신규
- `phase-system/pkg/control/control.go` 신규
- `phase-system/pkg/control/control_test.go` 신규
- `phase-system/hooks/test_dynamic_rephase.c` 신규

완료 조건: C/Go layout size, field position, magic/version이 test에서 일치한다.

### 단계 B — Daemon cache/Watch 안정화

- parser를 `main.go`에서 test 가능한 package로 분리
- phase/period pair와 phase 범위 검증
- last-known-good atomic cache swap
- `ADDED` 처리
- informer/ListWatch 기반 watch 재연결
- semantic content가 변할 때만 publish하도록 비교

예상 파일:

- `phase-system/cmd/daemon/main.go`
- `phase-system/pkg/configcache/` 신규
- Daemon/cache unit tests

완료 조건: create, modify, delete/recreate, watch reconnect, invalid update test가 모두
통과하고 event 누락으로 빈 cache에 고착되지 않는다.

### 단계 C — mmap control publisher

- Daemon 시작 시 `phase-control.v1` open/create/mmap
- file permission과 single-writer lock 설정
- 초기 ConfigMap cache load 성공 후 generation publish
- 유효한 semantic 변경 후에만 atomic increment
- 재시작 시 기존 generation 유지

예상 파일:

- `phase-system/pkg/control/control.go`
- `phase-system/cmd/daemon/main.go`
- `phase-system/deployment/docker/Dockerfile.daemon`은 새 package 포함 여부 확인

완료 조건: Daemon 재시작과 동일 ConfigMap 재apply가 false rephase를 만들지 않는다.

### 단계 D — UDS protocol generation 전달

- Go/C response의 `reserved`를 `generation`으로 변경
- Daemon이 phase/period/generation을 같은 cache snapshot에서 읽음
- C client가 `served_generation` 반환
- response size와 byte order static/unit test 추가

예상 파일:

- `phase-system/pkg/protocol/types.go`
- `phase-system/hooks/phase_daemon_client.h`
- `phase-system/hooks/phase_daemon_client.c`
- `phase-system/cmd/daemon/main.go`

완료 조건: C client와 Go Daemon이 동일한 32-byte protocol을 해석한다.

### 단계 E — Hook state machine

- process-wide read-only mmap
- per-thread `applied_generation`
- generation 변경 시에만 UDS query
- 성공 후에만 새 shift/state commit
- 실패 시 old grid 유지 및 다음 release 재시도
- T0가 응답 시점에 이미 과거면 update를 적용하지 않음
- relative sleep과 다른 clock에는 기존 pass-through 유지

예상 파일:

- `phase-system/hooks/libphase_hook.c`
- `phase-system/hooks/phase_control.h`
- `phase-system/hooks/Makefile`
- `phase-system/deployment/docker/Dockerfile.nri`

완료 조건: unchanged generation 경로에는 atomic load 외에 추가 syscall이 없고,
generation 변경 후 첫 absolute release만 UDS를 호출한다.

### 단계 F — deployment와 운영 관측

- 기존 `/dev/shm/rtacc` mount 재사용 확인 test
- Daemon log에 old/new generation과 변경 task 목록 기록
- Hook debug log에 observed/applied/served generation 기록
- 실험 결과에 적용된 ConfigMap과 rephase event log 수집
- verifier에 dynamic rephase 검증 mode 추가

예상 파일:

- `deployment/k8s/09-phase-daemon-daemonset.yaml`은 mount 변경 없이 permission만 검토
- `experiments/k8s/verify_k8s_run.sh`
- 별도 dynamic rephase integration script
- `README.md`, `phase-system/README.md`

완료 조건: ConfigMap patch 시 pod restart 없이 각 task의 rephase가 확인된다.

## 8. Test 계획

### 8.1 Unit tests

- ConfigMap `ADDED`가 최초 cache를 생성
- `.data`에 task를 추가한 `MODIFIED`가 전체 cache를 갱신
- phase만 변경, period만 변경, task 삭제 처리
- 누락된 phase/period pair 거부
- 음수 phase, `phase >= period`, zero period 거부
- metadata-only update에서 generation 불변
- invalid update에서 last-known-good와 generation 유지
- ConfigMap delete/recreate에서 cache 복구
- watch channel 종료 및 `410 Gone` 후 resync
- control file 신규 생성/재open/Daemon 재시작
- generation wrap equality 동작
- UDS response generation encoding 호환
- hook 최초 정렬, 재정렬, 실패 후 재시도, old-grid fallback

### 8.2 Integration tests

1. zero-phase로 task 실행
2. pod restart 없이 `task-phases`를 optimal로 patch
3. Daemon generation이 정확히 한 번 증가하는지 확인
4. 각 task가 다음 absolute release에서 한 번만 UDS query하는지 확인
5. 이후 UDS query가 다시 0회인지 확인
6. release phase가 새 값으로 이동하고 period가 유지되는지 확인
7. optimal에서 zero-phase로 역방향 전환
8. invalid ConfigMap apply 후 기존 grid 유지
9. Daemon restart 후 실행 중 task가 새 generation을 인지
10. ConfigMap delete/recreate 후 last-known-good 유지 및 새 설정 적용

짧은 period와 긴 period task를 함께 사용해 비동기 전환을 확인한다. task 간 동일한
전환 release는 요구하지 않는다.

### 8.3 Overhead 측정

측정 전에는 "overhead가 없다"고 단정하지 않는다. 다음을 기존 정적 hook과 비교한다.

- unchanged-generation hook 경로의 cycle cost
- release jitter p50/p95/p99/max
- ConfigMap update에서 첫 rephased release까지 latency
- generation 변경 한 번당 UDS request 수
- missed/past T0 및 back-to-back activation 수
- CPU 사용률과 context switch 수

수용 기준:

- 안정 상태 UDS request: 초기 정렬 이후 0
- ConfigMap semantic update당 task/thread별 성공 UDS request: 원칙적으로 1
- period 유지: 새 grid에서도 연속 target 차이가 P
- invalid update: release grid 변화 없음
- hook/Daemon failure: task crash 없음, 기존 grid 유지
- 안정 상태 추가 작업: atomic generation load 한 번, 추가 syscall 없음

## 9. Build 및 검증 순서

```bash
make -C phase-system/hooks clean all

docker build -t rtacc-nri-validation:local \
  -f phase-system/deployment/docker/Dockerfile.nri phase-system

docker build -t rtacc-phase-daemon-validation:local \
  -f phase-system/deployment/docker/Dockerfile.daemon phase-system

docker build -t rtacc-validation:local \
  -f deployment/docker/Dockerfile .
```

추가 검증:

- Go unit/race test
- C hook unit/probe test
- shell syntax와 `git diff --check`
- 모든 benchmark manifest server-side dry-run
- live test 전 기존 `task-phases` backup
- live test 후 기존 ConfigMap 복원
- task restart count, NRI injection, Daemon request, FIFO policy/cpuset/cgroup 검증

## 10. 배포 순서와 rollback

ConfigMap과 task Deployment는 서로 다른 Kubernetes 객체이므로 하나의 API transaction으로
원자 배포되지 않는다. 운영상 안전한 순서는 다음과 같다.

1. 현재 `task-phases` backup
2. 새 Daemon image 배포 및 control file 생성 확인
3. 새 NRI image 배포 및 준비 확인
4. task pod를 순차 재생성해 새 `libphase_hook.so` 주입
5. 초기 generation과 정적 phase 정렬 확인
6. ConfigMap을 in-place patch/apply해 동적 rephase 검증

새 task를 추가할 때는 `<task>.phase`와 `<task>.period`를 한 ConfigMap update에 먼저
넣고 task Deployment를 생성한다. 반대 순서도 hook retry로 회복 가능해야 하지만,
정상 운영 절차는 설정 선행이다.

Rollback은 ConfigMap을 삭제하지 않고 이전 valid Data를 in-place apply한다. 새
generation으로 각 task가 이전 phase grid에 다시 비동기 정렬된다. binary rollback이
필요하면 task를 재생성해야 한다. 이미 실행 중인 process의 LD_PRELOAD library는 NRI
DaemonSet image만 되돌려도 교체되지 않는다.

## 11. 권장 구현 단위

리뷰와 문제 격리를 위해 다음 순서의 독립 변경으로 나눈다.

1. Watch `ADDED`/resync와 cache validation
2. control mmap ABI 및 Daemon publisher
3. UDS served generation
4. hook generation state machine
5. integration verifier와 overhead 측정
6. canonical 문서 갱신

이 순서는 먼저 ConfigMap 관측의 신뢰성을 확보한 후 RT release path를 변경하므로,
각 단계에서 기존 one-shot phasing 동작을 별도로 검증할 수 있다.
