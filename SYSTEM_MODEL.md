# System Model — 독립 Task 선언과 offline RT 설계 위의 자동 phasing

(정리/갱신: 2026-11-30 17:11:48 KST)

## 1. 설계 단계와 현재 범위

논문의 C1 동적 적용 메커니즘과 C2 heuristic phasing 자동화는 [두 기여 기준](docs/phase-alignment-report/CONTRIBUTIONS.md)을 따른다.
이는 기능/평가 경계이며 아래 timing model을 바꾸지 않는다. Phase-independent WCRT를 쓴다고
phase가 원래 timing constraint가 아니거나 일반적인 “남은 자유도”라고 결론 내리지 않는다.

CEC 설계 단계는 기능 연결·E2E 요구와 task timing을 정한다. Scheduling 설계 단계는 전체
간섭 관계를 알고 offline core·FP priority와 phase-independent WCRT를 확보한다. Service 구현·
배포 단계는 자기 task의 logic·입출력·전달받은 실행 계약으로 독립 image와 RealtimeTask를 만든다.
이 단계들은 같은 사람의 서로 다른 작업 단계일 수 있다. Service 배포 단계에 전체 CEC 목록이나
위치를 다시 요구하지 않는다. Framework는 CPU 배치·priority 선정·admission·RTA를 수행하지 않는다.

| 항목 | 전제 |
|---|---|
| 플랫폼 | 단일 Linux/K3s node·공통 CLOCK_MONOTONIC. 각 Task runtime.nodeName은 offline 대상 node |
| 실행 | Task당 하나의 분석 대상 RT thread. Image 코드가 고정 CPU affinity·SCHED_FIFO priority를 적용·검증 |
| Scheduler | Offline 설계된 partitioned preemptive FP. RM/Worst-Fit은 framework 정책이 아님 |
| Timing | 정수 µs, 0<C<=R<=D=T. 현재 daemon ABI상 whole-ms T. 통신 비용은 C에 포함 |
| R | Image/config·mapping·priority·간섭 집합에 유효한 phase-independent offline 상한. Framework는 입력 범위만 검사 |
| 점진 배포 | Offline 분석은 나중에 합류할 task까지 포함하는 허용 task set의 동시 실행을 포괄해야 함. 임의 추가 task의 admission 보장은 없음 |
| 이상화 | Blocking·release jitter·self-suspension·OS interference·별도 overhead를 0으로 분석. 실제 Linux가 자동 충족한다는 주장은 아님 |
| 통신 | Implicit/latest-value. Data label당 producer 하나·consumer 하나. 같은 이름은 같은 데이터 계약·sample 크기 |
| Label 범위 | 본 실험 namespace rtacc 안의 단일 label 공간. 별도 system ID/CEC ID로 분리하지 않음. Cross-namespace 통신은 대상 밖 |
| CEC | 완성된 연결 성분은 하나의 terminal control로 수렴하는 tree. Non-control은 successor 하나, 여러 predecessor 가능 |
| BOUND | READ=release, WRITE=release+R로 계산한 age가 실제 가능한 age를 과소평가하지 않는다는 개발 전제. 논문 증명 별도 |
| Phasing | Control-root BOUND greedy left-extension+SA. [단일 명세](docs/phase-alignment-report/PHASING_COMPUTATION.md) 유지 |
| 업데이트 | 고정 T에서 image/WCRT 변경의 Recreate가 현재 자동 갱신 범위. 동일 Task UID의 period 변경은 Daemon이 거부. Rolling은 [설계](docs/phase-alignment-report/ROLLING_DESIGN.md)만 보존 |
| 보장 구간 | Graph와 유효한 새 contract가 갖춰진 정상상태. Peer 부재·startup·mixed revision·업데이트 전환의 E2E/timing 보장 제외 |

## 2. 독립 선언과 실행

공개 API는 RealtimeTask이며 metadata.name이 task 이름이다. 각 service는 image, T/C/D/WCRT,
data_label.reads/writes, offline 대상 node와 필요시 일반 readiness probe를 제공한다.
전체 CEC·다른 task 이름·predecessors·core/priority 필드·phase·수동 role/chainId를 선언하지 않는다.
입출력 선언의 의미와 완전성은 올바르다고 가정하며 누락 입력의 자동 추론은 고려하지 않는다.

RTTC Controller는 task별 Deployment와 SHM init을 즉시 구성한다. Producer/consumer가 없다는
이유로 task 실행을 막지 않는다. 아직 기록되지 않은 sample은 invalid이고, 이미 기록된 sample은
latest value로 남는다. Task는 peer 상태를 API로 조회하거나 도착을 기다리지 않는다.
중복 writer/reader나 크기 충돌은 누락 peer와 다르며 단일 endpoint 계약 위반으로 새 배포를 거부한다.

Phasing component는 같은 namespace의 label을 매칭하여 graph를 도출한다. 빠진 endpoint가
있는 성분은 PendingPeers, 완성됐지만 원하는 실행 revision이 아직 Ready가 아니면 PendingActiveContract다.
완성된 별도 성분은 독립적으로 계산할 수 있다. 미완성 성분의 task들은 계속 실행하고, 새 phase가
없으면 자체 periodic grid를 사용하며 기존 유효한 phase가 있으면 유지한다.

## 3. 업데이트 snapshot과 수명

Task status.activeContract는 Ready Pod로 선택된 마지막 timing·I/O·실행 revision이다.
Image 변경을 제출해도 새 Pod가 Ready가 되기 전에는 이전 contract와 phase를 유지한다.
새 contract가 준비되면 성분 전체 입력 hash를 재확인하고 ConfigMap에 새 phase를 게시한다.
R만 바꾸면 동일 실행 revision의 Ready Pod에 새 contract를 연결하여 Pod를 재생성하지 않는다.

Readiness는 phase 입력 선택에 쓰이며 job 실행이나 SHM publication의 barrier가 아니다.
현재 Recreate에서는 구 Pod 종료 후 새 Pod가 실행·출력하며, 새 sample은 실제 WRITE부터 보인다.
새 image가 초기화 중에 old sample만 보이도록 Ready로 publication을 gate하는 기능은 없다.
PhasePublished는 ConfigMap 게시이며 kernel 실행/모든 hook 적용 ACK가 아니다.
독립 Task 여러 개를 차례로 수정할 때 현재 Ready 조합과 아직 제출되지 않은 미래 변경은 구분한다.
다중 Task update의 원자적 commit은 없으며 중간 조합에 대한 offline 유효성은 별도 입력 계약이다.

SHM 파일은 task UID 대신 namespace/label 수명을 갖는다. 개별 Task 삭제 시 지우지 않아 살아 있는
peer의 mmap과 latest sample을 유지한다. 모든 task/Pod가 종료된 정지 상태에서 플랫폼 관리 도구로
정리한다. 실행 중 자동 schema/size 변경은 지원하지 않는다.

## 4. Node와 application 계약

현재 node ava는 CPUManager none, 기본 Pod/container cgroup, 전역 RT period/runtime=1000000/-1µs다.
Task는 budget을 변경하거나 공유 RT cgroup으로 이동하지 않는다. 고정 affinity는 CPU 독점/IRQ 격리가 아니다.
NRI는 core·priority를 주입하지 않고 phase library·control directory·runtime identity만 주입한다.

Task는 periodic READ/execute/WRITE와 absolute CLOCK_MONOTONIC clock_nanosleep 계약을 따른다.
Hook은 지원되는 동적 연결 대기 호출을 가로채며 임의 binary를 periodic task로 변환하지 않는다.
8개 평가 C main은 helper 소스를 각 binary에 컴파일한다. TaskRunner·합성 CPU work·256B wire·
source provenance·UDP logger·평가용 ready marker는 contribution이나 필수 service runtime이 아니다.
다른 서비스는 자신의 readiness probe를 사용할 수 있다. WCET/WCRT의 실제 유효성은 offline 입력 주체 책임이다.
SHM을 쓰는 task는 container 내부 경로·관리 header 계약과 호환되어야 한다. Data label만으로 임의의
기존 통신 binary를 변환하는 범용 adapter는 아니다. Ready는 RT 초기화/WRITE/phase ACK 인증이 아니다.
현재 지원·검증 namespace는 단일 node의 rtacc다. 임의 namespace에 task만 제출하는 다중 환경 자동 준비는 범위 밖이다.

세 시스템의 순서·기본 기능/자체 구현·node/mount·장애 경계는 [전체 구조](docs/phase-alignment-report/ARCHITECTURE.md)를 따른다.
