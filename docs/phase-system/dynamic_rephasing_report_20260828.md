# Dynamic Phasing 구현 및 검증 최종 보고서

- 작업일: 2026-08-28
- 설계 기준 시각: 2026-08-28 12:58:07 KST
- 최종 검증 시각: 2026-08-28 13:29 KST
- board: `ava`, Linux arm64, K3s v1.33.6+k3s1
- 대상 경로: FIFO + NRI + LD_PRELOAD + Phase Daemon

## 1. 결론

`task-phases` ConfigMap을 실행 중 수정했을 때 pod 재시작 없이 다음 absolute
`clock_nanosleep()`에서 새 phase로 전환되는 동적 Phasing을 구현하고 라이브
board에서 검증했다.

최종 이미지로 실행한 `lidar-grabber`의 phase를 `0 us -> 2508 us`로 변경했을 때:

- Daemon cache/control generation: `3 -> 4`
- Hook의 TLS release shift: `-1,452,729 ns -> 1,055,271 ns`
- shift 변화량: 정확히 `+2,508,000 ns`
- Daemon T0의 `mod 33,000 us`: `0 -> 2508`
- task pod restart count: `0`

따라서 ConfigMap의 phase 변화량이 기존 application release grid에 정확히 반영됐다.
명시한 충분한-slack 가정에서는 설계대로 안정적인 비동기 동적 Phasing이 가능하다고
평가한다.

## 2. 구현 내용

### 2.1 application SHM과 control plane 분리

SOURCE/MIDDLE/SINK data SHM인 `/dev/shm/rtacc`는 변경하지 않았다. 새 제어 경로는
다음과 같다.

```text
host tmpfs source             /dev/shm/rtacc-phase/
Daemon/task container path    /run/rtacc-phase/
generation mmap               /run/rtacc-phase/control.v1
UDS                           /run/rtacc-phase/phase-daemon.sock
```

NRI가 대상 task 생성 시 library와 control directory를 자동 bind mount한다. task
manifest나 board에 task별 SHM/사전 task 목록을 추가하지 않는다.

### 2.2 global control ABI

16-byte V1 header를 Go writer와 C reader에 동일하게 구현했다.

```text
magic u32 | ABI version u16 | struct size u16 |
generation atomic u32 | reserved u32
```

Daemon은 file을 생성하거나 기존 valid header를 이어서 사용하며 daemon lifetime 동안
advisory writer lock을 유지한다. Hook은 read-only로 한 번 mmap하고 정상 주기마다
generation atomic load만 수행한다. `/run` 경로를 사용하지만 backing source는
`/dev/shm` tmpfs이므로 주기별 disk/path lookup은 없다.

### 2.3 Daemon

- client-go informer로 `ADDED`, `MODIFIED`, `DELETED`와 watch 재연결을 처리
- 전체 ConfigMap을 lock 밖에서 parse/validate
- phase/period pair, positive period, `0 <= phase < period` 검증
- 실행 중 기존 task의 period 변경 거부
- semantic 동일/metadata-only update는 generation 유지
- invalid update와 deletion은 last-known-good cache 유지
- write lock에서 map/cache generation을 교체하고 lock 해제 후 mmap generation publish
- UDS handler는 RLock에서 phase/period/generation만 복사하고 즉시 unlock
- 기존 32-byte response의 reserved 4 bytes를 served generation으로 사용

같은 update에서 Hook이 새 generation을 본 뒤 UDS를 호출할 때 그 update의
`RLock()`이 기다리는 일은 없다. generation이 write lock 해제 뒤에만 publish되기
때문이다. UDS 요청과 정확히 동시에 그 다음 update가 write lock을 잡은 경우에만
그 별도 update를 잠깐 기다릴 수 있다.

### 2.4 corrected T0

`P=period_us`, `φ=phase_us`일 때 현재보다 큰 가장 이른 grid를 선택한다.

```text
now < φ  : T0 = φ
otherwise: T0 = φ + (floor((now - φ) / P) + 1) * P
```

기존 `((now/P)+1)*P+φ`처럼 현재 period의 phase 이전에도 불필요하게 한 period를
더하지 않는다.

### 2.5 Hook sequence

1. real `clock_nanosleep` resolve와 control mmap을 process당 한 번 수행한다.
2. `CLOCK_MONOTONIC + TIMER_ABSTIME`만 대상으로 삼는다.
3. 최초 sleep 또는 global generation mismatch에서만 32-byte task-name UDS 질의한다.
4. Daemon은 32-byte T0/phase/served-generation response를 반환한다.
5. Hook이 `candidate_shift = T0 - original_request`를 계산한다.
6. real T0 sleep 성공 뒤에만 TLS의 shift, applied generation, aligned flag를 commit한다.
7. 정상 주기에는 `original_request + release_shift_ns`와 atomic load만 사용한다.
8. 최초 UDS 실패는 original grid, 동적 UDS 실패는 기존 adjusted grid로 fail-open하며
   generation을 commit하지 않아 다음 주기에 다시 시도한다.

unchanged task도 global generation 변경 시 한 번 질의한다. unchanged 특별 응답,
UDS budget, effective-at과 slack 계산은 넣지 않았다.

## 3. 검증 결과

### 3.1 정적/단위/빌드 검증

| 검증 | 결과 |
|---|---|
| active Go packages 단위 테스트 | PASS |
| earliest-future T0 경계 테스트 | PASS |
| phase/period validation 테스트 | PASS |
| control generation 재-open 보존 테스트 | PASS |
| C Hook `make clean all` | PASS, compiler warning 없음 |
| NRI production image build | PASS, final image ID `69de29785e09` |
| Daemon production image build | PASS, final image ID `0e68bf46cf75` |
| `deployment/k8s/deploy-setup.sh` syntax | PASS |
| `git diff --check` | PASS |
| 모든 benchmark task/phase + Daemon/NRI server dry-run | PASS |

`go test ./...`의 active package는 모두 통과했다. retained inactive Kubebuilder
controller suite만 테스트 이미지에 `/usr/local/kubebuilder/bin/etcd`가 없어
BeforeSuite에서 실패했다. 동적 Phasing 코드 실패가 아니며 이 controller는 현재
배포 경로가 아니다.

### 3.2 라이브 mount/초기 phasing

NRI log에서 다음 injection을 확인했다.

```text
LD_PRELOAD=/opt/nri/hooks/libphase_hook.so
TASK_NAME=lidar-grabber
/dev/shm/rtacc-phase -> /run/rtacc-phase (ro)
```

task container 안에서 `control.v1` 16 bytes와 `phase-daemon.sock`이 같은 directory에
보였다. Daemon은 ConfigMap 최초 생성의 `ADDED`를 처리하고 generation을 publish했다.

### 3.3 최종 이미지 동적 전환

최종 재현 log의 핵심 값은 다음과 같다.

| 항목 | zero-phase | optimal |
|---|---:|---:|
| ConfigMap event | ADDED | MODIFIED |
| generation | 3 | 4 |
| phase | 0 us | 2508 us |
| period | 33 ms | 33 ms |
| T0 | 1232873.136000000 | 1232875.052508000 |
| T0 residue mod 33,000 us | 0 us | 2508 us |
| committed shift | -1,452,729 ns | 1,055,271 ns |

Hook UDS 접속부터 response 수신은 각 log timestamp상 약 0.15 ms였고, 반환된 T0까지
각각 약 23 ms와 29 ms의 slack이 있었다. 이 값은 해당 단일 실행의 관찰값일 뿐
hard real-time bound로 주장하지 않는다.

같은 pod `lidar-grabber-86f685794b-gh6nl`에서 전환됐고 restart count는 0이었다.

### 3.4 보호 동작

첫 검증 run에서 metadata-only update는 다음처럼 처리됐다.

```text
ConfigMap MODIFIED is semantically unchanged; generation remains 2
```

`phase == period == 33000 us`인 invalid update는 다음처럼 거부됐다.

```text
Rejected ConfigMap MODIFIED:
task lidar-grabber phase 33000 us is outside [0,33000)
```

generation은 2로 유지됐고 task는 기존 grid에서 계속 실행됐다.

## 4. 발생 가능한 문제와 한계

1. **충분한 slack 가정**  
   update 직후 UDS와 Hook 처리가 다음 release 전에 끝난다고 가정한다. 부족하면 T0가
   호출 시 과거가 되어 즉시 반환하거나 `kP` 뒤 grid로 이동해 activation을
   건너뛸 수 있다. 본 버전은 UDS budget/slack을 계산하지 않는다.

2. **global fan-out**  
   하나의 semantic update가 모든 task/thread의 다음 sleep에서 UDS 한 번을 만든다.
   chain phase가 함께 바뀌는 현재 사용에는 단순하고 적절하지만 매우 큰 task 수의
   동시 update는 Daemon/UDS burst를 만들 수 있다.

3. **비동기 전환**  
   task들은 각자의 다음 release에서 바뀐다. 모든 task가 같은 wall-clock instant에
   전환되는 barrier/effective-at 보장은 없다.

4. **control mmap 시작 순서**  
   Hook 최초 초기화 때 control file이 없으면 one-shot static mode로 fail-open하고
   process 중 다시 mmap하지 않는다. 정상 배포는 Daemon이 control path를 준비한 뒤
   task를 생성해야 한다.

5. **period 동적 변경 미지원**  
   실행 중 기존 task의 period 변경은 reject한다. application scheduler의 원래
   `B+nP`와 Daemon period가 달라지는 것을 막기 위한 의도적 제한이다.

6. **multi-thread 의미**  
   TLS는 periodic thread별로 안전하지만 한 process의 여러 periodic thread가 같은
   `TASK_NAME`과 서로 다른 period를 쓰는 일반 ABI는 정의하지 않았다.

7. **Daemon deletion/restart**  
   ConfigMap 삭제는 last-known-good를 유지한다. 명시적 dynamic disable semantics는
   아직 없다. Daemon 재시작은 valid control generation을 보존한다.

8. **측정 범위**  
   라이브 실험은 WATERS의 단일 SOURCE task로 protocol, mount, watch, generation,
   T0 residue와 shift 교체를 검증했다. 전체 9-task chain의 update 순간 E2E transient
   분포와 대규모 fan-out latency는 후속 장시간 실험 대상이다.

## 5. 실험 후 상태

- 실험용 `lidar-grabber` Deployment 삭제
- 실험용 `task-phases` ConfigMap 삭제: 실험 전에도 존재하지 않았음
- 임시 `PHASE_HOOK_DEBUG` key 삭제
- deletion의 last-known-good cache도 실험 전처럼 비우기 위해 Phase Daemon pod만
  재생성했으며, 새 Daemon은 ConfigMap 없이 빈 cache로 시작함
- 사용자 역사적 결과/로그와 기존 untracked experiment directory 변경 없음
- 최종 NRI와 Phase Daemon DaemonSet은 새 이미지로 Running, restart count 0
- k3s, node, cgroup, bootloader와 RT runtime은 재시작/변경하지 않음

## 6. 최종 평가

현재 구현은 RTACC FIFO contract, 충분한 slack, 단일 node별 Daemon writer라는
명시적 범위에서 설계와 실제 동작이 일치한다. cache publish ordering, served
generation, 성공 후 TLS commit과 last-known-good 검증으로 설정 race와 잘못된
부분 update를 방지했다. 따라서 현재 연구 framework에서 ConfigMap 기반 동적
Phasing을 사용하기에 충분히 납득 가능하고 안정적인 구현으로 평가한다.

hard real-time update 보장이나 대규모 task 수까지 주장하려면 다음 단계로 full-chain
stress test, update 순간 release-miss telemetry, UDS fan-out 상한 측정이 필요하다.
