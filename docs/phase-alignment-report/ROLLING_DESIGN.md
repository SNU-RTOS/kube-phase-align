# Rolling update 검토 — 설계만, 현재 Recreate 유지

(정리/갱신: 2026-11-30 15:37:00 KST)

사용자는 이번 작업에서 Recreate를 유지하고 Rolling은 설계만 남기기로 결정했다.
아래 내용은 미구현이며 current API의 updateStrategy는 Recreate만 허용한다.

## 기본 Rolling만으로 해결되지 않는 이유

RollingUpdate는 새 replica와 기존 replica의 실행이 겹칠 수 있다. 하나의 RT task에 두 version의
job이 동시에 실행되면 offline WCRT의 간섭 집합과 SHM의 single-writer 가정을 바꾼다.
Pod Ready는 Kubernetes Service의 트래픽 전달에 쓰이지만, SHM writer를 자동 선택하지 않는다.
[Deployment](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/#strategy),
[Readiness](https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/)를 따른다.

Data label은 논리 데이터 계약이며 image version마다 이름을 바꿀 필요가 없다.
Metadata label이나 파일/symlink 경로를 바꾸어도 이미 mmap한 consumer가 새 inode로 자동
전환하지 않는다. 기존 mapping이 가리키는 backing object를 고려해야 한다.
[Linux mmap](https://man7.org/linux/man-pages/man2/mmap.2.html)을 참조한다.

## 후속 권고안

1. 새 Pod는 image load·mount·통신 초기화까지만 준비한다. 준비 완료와 RT job 실행권을 분리한다.
2. 구 version이 실행권을 가진 동안 구 timing contract와 출력 publication을 사용한다.
3. 플랫폼이 구 job 종료/실행권 반납을 확인한다. 단순 Pod Ready 하나로 writer 권한을 판단하지 않는다.
4. 새 version이 동일 논리 task의 실행권을 얻고 유효한 새 timing snapshot으로 활성화한다.
5. SHM backing 파일을 유지하면 consumer는 remap 없이 새 writer가 publish한 값을 읽을 수 있다.
6. Phase plan 게시·hook 적용·새 job 활성화의 순서와 ACK/barrier는 별도로 정의·검증한다.

가능한 구현은 task별 실행권 lease와 플랫폼 시작 adapter다. 현재 TaskRunner를 필수 runtime으로
다시 만드는 방향은 피한다. 버전별 SHM을 쓰는 대안은 consumer의 bounded routing/remap까지
필요해 현 ESL 범위를 키우므로 기본안으로 삼지 않는다.

두 Pod가 동시에 존재하되 RT job은 한 version만 실행하는 방식도 짧은 publication 공백까지
없애는 것은 아니다. Consumer가 마지막 sample을 읽으며 계속 실행하는 것과 새 데이터의
무공백 공급·전환 중 E2E age 상한 보장은 별개다. 현재는 어느 것도 Rolling 보장으로 주장하지 않는다.

## 현재 Recreate와의 차이

현재는 구 Pod가 종료된 뒤 새 Pod가 실행된다. 새 task는 Ready 판정 전에도 job/WRITE를 할 수 있고,
새 phase는 Ready contract 선택 후 계산된다. Readiness 기반 publication gate·실행권 lease·
원자적 출력/phase 전환은 구현하지 않았다. 일반 image upgrade의 Recreate 동작과 강제 Pod 삭제에
따른 ReplicaSet replacement의 동작도 구분한다.
