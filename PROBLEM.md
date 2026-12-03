# Problem — 독립 RT service의 배포를 CEC phasing에 연결

(정리/갱신: 2026-11-30 17:11:48 KST)

CEC 설계 단계는 기능 연결과 E2E 목표·task timing을 정하고, scheduling 단계는 HW와 전체
간섭 관계에 대해 core·priority·유효한 WCRT를 확보한다. Service 구현·배포 단계는 이 계약과
자기 logic·입출력만으로 image를 만든다. 전체 CEC를 알아야 독립 task를 제출할 수 있는 구조는 지양한다.

K3s의 배포·초기화 경로는 시간적으로 비결정적이며, 동시 배포 요청도 task별 같은 release 시각을
보장하지 않는다. Image 준비·runtime·task 초기화의 지연 차이가 상대 phase를 바꾸어 CEC의
READ/WRITE 관계와 E2E latency를 달라지게 할 수 있다. 단순 container 시작 gate 정렬은 그 뒤의
task 초기화 지연을 제거하지 못한다. [과거 source·실측 근거](docs/phase-alignment-report/CONTRIBUTIONS.md#5-과거-startcontainer-방식과-실제-기록)를 따른다.

Zero phase에서만 E2E가 성립한 설계를 모든 phase에서도
개별 deadline만으로 보장된다고 해석하지 않는다. 반대로 모든 phase에서 요구를 만족하는
설계라면 phasing의 효과는 age 개선·여유 확보로 평가한다.

정적 phase를 task 코드에 고정한 경우 image/WCRT 변경에 따라 관련 phase를 다시 계산·반영해야
한다. 외부 설정을 쓰는 기존 방법도 있으므로 모든 대안이 반드시 재배포를 요구한다고 주장하지 않는다.
문제는 외부 phase 설정을 실제 release에 적용하는 것과, 독립 service 선언에서 CEC를 도출해
적절한 phase를 계산·갱신하는 것이다. 논문은 [두 contribution의 확정 기준](docs/phase-alignment-report/CONTRIBUTIONS.md)에 따라
C1 동적 phase 적용 메커니즘과 C2 BOUND 기반 heuristic phasing 자동화로 구분한다.

Phase는 CEC 설계에서 이미 정한 timing constraint일 수도 있다. Phase를 보편적으로 미정인
“남은 자유도”로 설명하지 않는다. 그 설계상 지위에 관한 일반 논의는 추후 원고 검토로 보류한다.

현재 제안은 **task별 RealtimeTask 선언 → label graph 도출 → Ready offline 계약의 BOUND
phasing 계산 → ConfigMap/Daemon/Hook 동적 반영**이다. Peer가 없으면 실행은 계속하고
phasing은 graph가 갖춰질 때까지 대기한다. 전체 CEC manifest나 수동 predecessor를 요구하지 않는다.

Core mapping·priority 선정·admission/RTA·runtime WCET 인증·CBS/Deadline은 해결 대상 밖이다.
Offline 분석은 나중에 합류할 task까지 포괄해야 한다. Framework는 입력되지 않은 간섭을 자동 보완하지 않는다.
RTTC/init/SHM·C workload·계측 자체는 prototype 기반이며 새 scheduling 이론으로 주장하지 않는다.
BOUND의 증명·related work·정량적 비교가 필요하고 greedy global optimality는 주장하지 않는다.

현재 자동 업데이트는 고정 period에서 image/WCRT가 바뀌는 Recreate다. 동적 period 변경은 지원하지 않는다.
Rolling 무중단·원자적 phase/출력 전환·전환 중 hard RT/age 상한은
후속 문제이며 [설계](docs/phase-alignment-report/ROLLING_DESIGN.md)와 구현 완료를 구분한다.
