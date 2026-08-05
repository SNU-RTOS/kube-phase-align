# Kubernetes RT Task의 Boot-to-First-Release 측정 설계

## 1. 목적과 승인 범위

단 하나의 containerized real-time task를 Kubernetes가 재부팅 후 다시 생성하고
실행할 때, kernel monotonic clock 기준 첫 job 실행 시작 시각과 주요 준비 구간을
반복 측정한다.

2026-07-29 사용자가 승인한 1차 범위는 다음과 같다.

- 측정 probe와 자동화 구현
- 실험 설계 보고서 저장
- 빌드, 정적 검사, clock overhead 측정
- 실제 OS 재부팅을 하지 않는 Kubernetes 검증

5회 및 30회 OS 재부팅은 이 범위에 포함되지 않으며 별도 승인을 받아야 한다.

## 2. 주 지표의 정의

`CLOCK_MONOTONIC`은 재부팅 사이에 이어지는 wall-clock 절대시각이 아니다. 매
부팅마다 새 기준을 가지므로 주 지표는 다음과 같다.

```text
boot_to_first_release_ns = first_release_ns
```

여기서 boot origin은 Linux kernel의 monotonic clock origin이다. firmware와
bootloader 구간은 포함하지 않는다. 모든 결과는
`/proc/sys/kernel/random/boot_id`와 결합한다.

초기화, RT cgroup 이동, CPU affinity 검증, `SCHED_FIFO(99)` 적용을 마친 뒤 첫
periodic loop는 다음 순서를 갖는다.

```cpp
while (true) {
    clock_gettime(CLOCK_MONOTONIC, &first_release);
    next_release = first_release + 500ms;
    clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next_release, NULL);
    break;
}
```

loop 진입과 첫 `clock_gettime` 사이에는 다른 연산을 두지 않는다.
`first_release`는 외부 timer가 미리 정한 target이 아니라, 준비를 끝낸 첫 job이
실제로 userspace에서 시작된 시각을 정의한다. 두 번째 wakeup은 500 ms absolute
period 동작 검증용이다.

## 3. 실험 조건

- target: AArch64 AADP board
- Kubernetes: K3s
- container runtime: containerd
- task 수: 측정 RT task 1개
- affinity: CPU 63 하나
- scheduler: `SCHED_FIFO`, priority 99
- period: 500 ms
- image policy: `Never`
- image 상태: 실험 전에 K3s containerd에 import한 local warm image
- reboot 조건: 추후 승인 시 warm OS reboot

현재 kernel command line에는 `isolcpus`가 없다. 따라서 CPU 63은 probe의 유일한
허용 CPU지만 IRQ와 일반 kernel thread로부터 완전히 격리된 전용 core는 아니다.
전용 core 실험은 별도 host configuration을 필요로 한다.

## 4. Warm image cache의 의미

Deployment object와 container image content는 disk에 남는다. 재부팅마다 Pod
sandbox, container metadata, writable snapshot 및 process는 새로 만들어지지만,
local containerd에 image가 남아 있으면 registry에서 layer를 다시 다운로드하지
않는다. 이 실험은 `imagePullPolicy: Never`를 사용하여 network pull이 섞인 run을
허용하지 않는다.

image pull 변동은 별도의 cold-image 실험으로 분리해야 한다. cache 삭제와 registry
접근을 매 run에 섞으면 “이미 배포된 상태의 재부팅”과 다른 조건이 된다.

## 5. NRI를 제외하는 이유

현재 repository의 `nri-phase-hook` DaemonSet에는 두 plugin container가 있다.

- `nri-phase-hook`: phase library와 환경변수 주입
- `nri-core-binding`: `core-id` annotation을 OCI `cpuset.cpus`로 변환

두 plugin은 containerd lifecycle callback에 동기적으로 참여하며 현재 구현은
callback에서 logging도 수행한다. 이번 목적은 phase alignment나 NRI의 지연이
아니라 기본 K8s containerized RT task의 첫 release이므로 NRI는 교란 변수다.

실험 중에는 NRI/phase-daemon 상태를 먼저 snapshot하고 일시 중지한다. CPU pinning은
작은 PID 1 launcher가 `sched_setaffinity()`를 호출한 뒤 probe를 `execve()`하는
방식으로 수행한다. affinity는 exec를 거쳐 상속되므로 probe binary는 첫 instruction
부터 CPU 63만 사용할 수 있다.

현재 Kubelet CPU Manager policy는 `none`이므로 CPU request/limit만으로 explicit
pinning을 대신할 수 없다.

## 6. RT cgroup

현재 project task와 같은 이유로 K3s가 만든 Pod CPU cgroup의 RT runtime은 0일 수
있다. launcher는 기존 project entrypoint와 동일한 shared RT cgroup
`rtacc-tasks`를 사용한다. cgroup-v1 RT bandwidth 규칙상 같은 parent 아래 여러
sibling cgroup에 unlimited runtime을 각각 배정할 수 없으므로 별도 unlimited
cgroup을 만들지 않는다. 실험 중 다른 benchmark task가 없음을 사전에 검증한다.

대상 board의 현재 project 방식과 동일하게 RT runtime throttle을 `-1`로 설정한다.
이는 host 전역 설정이므로 측정 조건 및 부작용으로 명시한다. probe는 busy loop를
수행하지 않고 즉시 absolute sleep에 들어가며, 측정 후 `SCHED_OTHER`로 강등한다.
실험 종료 후 마지막 reboot로 boot 기본 상태를 복원한다.

## 7. Critical path와 기록 방식

첫 release 이전에는 결과 파일을 열거나 쓰지 않는다.

- stdout/stderr logging 없음
- UDP/socket 없음
- CSV 변환 없음
- 결과 disk I/O 없음
- 동적 메모리 할당 없음
- 고정 크기 구조체에 timestamp 저장

첫 release와 두 번째 wakeup을 RAM에 저장한 뒤 `SCHED_OTHER`로 강등한다. 그 후
run별 raw record를 임시 파일에 쓰고 `fsync`, `rename`, directory `fsync` 순으로
완료한다. controller는 완료 record가 없거나 `valid=0`이면 다음 reboot를 수행하지
않는다.

모든 run이 끝난 후 비실시간 Python collector가 단일 CSV를 만든다.

```text
results/boot_release_metrics.csv
```

## 8. Timestamp와 신뢰도

주 지표:

- `first_release_ns`: probe가 직접 읽은 `CLOCK_MONOTONIC`

probe 내부 세부 지표:

- launcher entry
- RT cgroup ready
- affinity ready
- exec 준비 marker
- probe main entry
- FIFO ready
- first release
- next absolute target
- second actual wakeup

`pre_exec_ns`는 launcher가 marker를 읽은 뒤 그 값을 environment에 직렬화하고
`execve()`를 호출하므로 syscall entry 자체의 timestamp는 아니다.
`pre_exec_to_main_ns`에는 이 짧은 직렬화, `execve`, dynamic loader 및 C runtime
startup이 모두 포함된다. 정확한 exec syscall timestamp를 위해 containerd patch나
kernel tracing을 추가하지 않는다.

외부 사후 지표:

- K3s process start monotonic time
- CRI container `createdAt`
- CRI container `startedAt`
- image ID

CRI timestamp가 realtime이면 release 직후 연속 측정한
`MONOTONIC → REALTIME → MONOTONIC` pair로 근사 변환한다. pair span을 CSV에
기록하여 변환 불확실성의 하한을 남긴다. 이 변환값은 보조 분석에만 쓰고 주 지표는
변환하지 않는다.

`clock_gettime`도 observer overhead가 0은 아니다. target에서 호출 비용의
min/median/p99/max를 측정하고 보고한다. 임의로 값을 빼서 보정하지 않는다.

## 9. 유효성 조건

다음 조건을 모두 만족한 run만 유효하다.

- 새로운 `boot_id`
- local image로 실행
- RT cgroup 설정 성공
- affinity mask에 CPU 63 하나만 존재
- 두 번째 wakeup 후 `sched_getcpu() == 63`
- scheduler policy가 `SCHED_FIFO`
- priority가 99
- `next_target_ns - first_release_ns == 500,000,000`
- 두 번째 wakeup이 target보다 이르지 않음
- raw record의 원자적 저장 완료

실패 run을 삭제하거나 성공 run으로 대체하지 않는다. `valid=0`과 이유를 보존하고
자동 reboot를 중단한다.

## 10. CSV

단일 wide-format CSV에는 identity, 검증값, 원시 timestamp, 파생 interval을 함께
둔다. 주요 파생값은 다음과 같다.

- boot to first release
- K3s start to container create
- container create to start
- container start to launcher
- launcher to exec
- exec to main
- main to FIFO ready
- FIFO ready to first release
- second wakeup lateness

## 11. 자동 reboot 안전장치

- repository checkout만으로는 절대 armed 상태가 되지 않음
- 명시적인 `--arm N --i-understand-this-reboots` 필요
- systemd unit 설치와 enable은 별도 승인 단계이며 설치 script 자체도
  `--i-understand-this-enables-a-reboot-service` acknowledgement를 요구함
- 최대 run 수가 state file에 고정됨
- current boot에서 valid record가 없으면 즉시 disarm
- record는 생기는 즉시 처리하며, 실패 시 최대 timeout 250초 후 disarm
- `STOP` file이 있으면 reboot하지 않음
- collector를 CPU 0, nice 19, idle I/O class로 실행
- record와 CSV를 sync한 후에만 다음 reboot

## 12. 실행 단계

1. 코드 빌드 및 compiler/static-analysis 성격의 검사
2. `clock_gettime` overhead 측정
3. local non-RT 기능 검사
4. `scripts/snapshot_cluster.py`로 cluster state snapshot
5. NRI/phase daemon 일시 중지
6. image를 K3s containerd에 import
7. 별도 namespace에 probe 배포
8. non-reboot record/CSV/validation 확인
9. probe 제거 및 기존 infrastructure 복원
10. 결과 보고 및 5회 reboot 승인 요청
11. 승인 후 5회 pilot
12. pilot 검토 및 30회 승인 요청
13. 30회 실행, 분석, cleanup

Controller 설치와 arm은 같은 동작이 아니다. 설치는 service file을 enable할 뿐
즉시 실행하거나 reboot하지 않는다. 별도로 다음 arm 명령이 필요하다.

```bash
sudo ./scripts/install_controller.sh \
  --i-understand-this-enables-a-reboot-service
./scripts/reboot_controller.sh \
  --arm 5 --i-understand-this-reboots
```

실험 종료 후 다음 명령으로 disarm과 unit 제거를 함께 수행한다.

```bash
sudo ./scripts/uninstall_controller.sh
```
