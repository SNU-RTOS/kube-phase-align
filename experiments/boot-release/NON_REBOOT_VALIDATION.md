# Boot-to-First-Release 비재부팅 검증 결과

검증일: 2026-07-29  
보드: AArch64, 64 CPU, Linux 5.15.23-ampere-lts-standard  
검증 범위: 실제 OS reboot 없이 build, K3s 배포, record, CSV, cleanup 확인

## 결과

최종 판정은 PASS다.

| 항목 | 관측값 |
|---|---:|
| target/observed CPU | 63 / 63 |
| affinity CPU count | 1 |
| scheduler policy | `SCHED_FIFO` (1) |
| scheduler priority | 99 |
| period | 500,000,000 ns |
| first release | 1,852,153,161,034,631 ns |
| second target | 1,852,153,661,034,631 ns |
| second wakeup | 1,852,153,661,049,892 ns |
| second wakeup lateness | 15,261 ns |
| clock resolution | 1 ns |
| release clock pair span | 80 ns |

이 sample은 보드가 이미 약 21일간 실행된 상태에서 Deployment만 새로 생성한
비재부팅 preflight다. 따라서 boot-to-first-release 분포의 표본으로 사용하지 않고
측정 시스템 기능 검증 자료로만 보존한다.

## Clock 호출 비용

200,000회 bracket 측정:

| 통계 | 첫 실행 | 수정 후 재실행 |
|---|---:|---:|
| minimum | 40 ns | 40 ns |
| median | 80 ns | 80 ns |
| p99 | 80 ns | 80 ns |
| maximum | 28,120 ns | 14,720 ns |

각 sample은 `CLOCK_MONOTONIC_RAW → CLOCK_MONOTONIC →
CLOCK_MONOTONIC_RAW` 전체 bracket이므로 단일 주 지표 호출보다 큰 보수적
측정값이다. 드문 maximum outlier를 임의로 빼거나 first-release 값에서 overhead를
차감하지 않는다.

## 발견하고 수정한 사항

처음에는 기존 `rtacc-tasks`와 별도의 unlimited RT sibling cgroup을 만들었으나,
cgroup-v1 RT bandwidth admission rule에 의해 두 번째 sibling에 `-1`을 배정할 수
없었다. 이 첫 record는 `valid=0`으로 올바르게 거부되었다.

최종 구현은 repository의 기존 task 경로와 같은 `rtacc-tasks` CPU cgroup을
재사용한다. 실험 중 다른 benchmark task가 없음을 전제로 하며, 최종 record에서
다음을 확인했다.

- `cgroup_ok=1`
- `/proc/<probe-pid>/cgroup`의 CPU controller 경로가
  `/kubepods.slice/kubepods-besteffort.slice/rtacc-tasks`
- probe가 측정 후 `SCHED_OTHER`로 강등됨
- runtime이 `-1`

## Disk I/O 분리

첫 release 및 두 번째 wakeup까지 고정 크기 RAM 구조체만 갱신했다. raw record의
open/write/fsync/rename은 두 번째 wakeup과 `SCHED_OTHER` 강등 이후 수행되었다.
사후 collector가 CRI metadata를 결합해 단일 CSV를 정상 생성했다.

## Cluster cleanup

검증 전에 cluster state를 snapshot했다. 검증 중 `nri-phase-hook`과
`phase-daemon` DaemonSet을 일시 중지했고, 종료 시 측정 namespace를 삭제한 뒤 두
DaemonSet을 canonical manifest로 다시 생성했다. 최종 상태:

- `nri-phase-hook`: 2/2 Running
- `phase-daemon`: 1/1 Running
- benchmark task Deployment: 없음
- 측정 namespace: 삭제됨
- 자동 reboot systemd unit: 설치/enable하지 않음
- controller: disarmed

후속 5회 파일럿 요청에 따라 record fail-safe timeout은 300초에서 250초로
낮췄다. 이는 매 run의 고정 대기시간이 아니라 record가 생성되지 않을 때의
최대 대기시간이다.
