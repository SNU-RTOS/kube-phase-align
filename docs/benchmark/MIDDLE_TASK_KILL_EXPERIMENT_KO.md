# Middle-task SIGKILL 실험 상세 설명서

이 문서는 Neoverse N1 보드에서 세 benchmark의 middle task를 의도적으로
`SIGKILL`하고, K3s의 container self-healing 전후 E2E data age를 수집하는 절차를
설명한다. 가장 짧은 실행 방법만 필요하면
[간단 설명서](MIDDLE_TASK_KILL_EXPERIMENT_QUICK_KO.md)를 사용한다.

## 1. 실험의 목적과 조건

실험의 시간축은 다음과 같다.

```text
모든 Deployment Available
        │
        ├── 15초: 정상 상태의 E2E baseline 수집
        │
        ├── middle task process에 SIGKILL
        │
        ├── 동일 Pod 안에서 K3s가 container 재시작
        │
        └── 최소 15초: 장애 및 회복 이후 E2E 수집
```

공통 조건은 `aadp`, full profile, `SCHED_FIFO`, run당 35초 수집이다. Wrapper는
하나의 run에서 정확히 한 번만 kill하고 `restartCount: 0 -> 1`과 동일 Pod UID를
확인한다.

| Benchmark | Kill 대상 | 영향받는 chain | 기본 추출 chain |
|---|---|---|---:|
| RTSS 2021 | `planning` | 1, 2, 3 | 1 |
| WATERS 2019 | `planner` | 1, 2, 3, 4, 5 | 3 |
| Autonomous Robot | `path-planning` | 2, 3 | 2 |

실행 mode는 다음 네 가지다.

| 입력 mode | 실제 runner 설정 | 의미 |
|---|---|---|
| `vanilla` | `--mode vanilla` | phase injection 없음 |
| `zero-phase` | `--mode zero-phase --hook-mode ld-preload` | 모든 phase가 0인 anchored 비교군 |
| `optimal` | `--mode phase --hook-mode ld-preload --phase-preset optimal` | benchmark별 optimal phase |
| `all` | 위 세 mode를 순차 실행 | 세 framework의 비교 CSV 생성 |

## 2. VS Code로 보드에 접속

로컬 PC의 VS Code에서 **Remote - SSH** 확장을 설치한다. 로컬 PC의 SSH config에
다음을 추가하면 접속 대상을 반복 입력하지 않아도 된다.

```sshconfig
Host neoverse-n1-rtacc
    HostName 147.46.76.218
    User root
    Port 51227
```

VS Code에서 `F1` 또는 Command Palette를 열고 다음 순서로 접속한다.

1. `Remote-SSH: Connect to Host...` 선택
2. `neoverse-n1-rtacc` 선택
3. 처음 접속하는 경우 host key를 확인
4. `File > Open Folder...`에서 `/home/root/kube-phase-align` 선택
5. `Terminal > New Terminal`로 보드 터미널 열기

SSH config를 사용하지 않으면 VS Code Remote-SSH에 다음 접속 명령을 직접 지정할
수 있다. 일반 터미널 접속에도 같은 명령을 사용한다.

```bash
ssh root@147.46.76.218 -p 51227
```

비밀번호나 개인키 내용은 repository 문서에 기록하지 않는다.

## 3. 실험 전 확인

모든 명령은 보드의 다음 경로에서 실행한다.

```bash
cd /home/root/kube-phase-align
pwd
git status --short
kubectl get nodes -o wide
kubectl get pods -n rtacc -o wide 2>/dev/null || true
df -h /home/root/kube-phase-align
```

다음을 확인한다.

- 현재 node가 `Ready`다.
- 다른 사용자가 `rtacc` namespace에서 실험하고 있지 않다.
- 현재 commit의 task/logger/NRI/Phase Daemon image set이 K3s containerd에 존재한다.
- 보존해야 할 미수집 logger 파일이 없다.

기본 runner는 실험 시작 시 프로젝트 소유 `rtacc` namespace와 PV를 reset한다. 보드
재부팅, K3s 재시작, cgroup 변경, Deadline partition 적용은 이 실험에 포함되지
않는다. Wrapper는 기존 `task-phases` ConfigMap을 저장했다가 종료 시 복원한다.

Refactoring된 환경에서는 구형 fault image로 fallback하지 않는다. 최초 한 번 또는
C++/logger/hook/daemon source가 변경될 때 다음 준비 script를 실행한다. 이 script는
current commit의 task와 logger, 현재 NRI hook과 Phase Daemon을 native ARM64 image로
build하고 K3s containerd에 import한다. 네 image의 import가 모두 확인된 뒤에만
정확히 지정된 구형 `8bc59e1-20260813` fault image tag 두 개를 제거한다.

```bash
cd /home/root/kube-phase-align
./experiments/k8s/prepare_refactored_images.sh
```

Task YAML, `rt-entrypoint.sh`, hardware 설정은 image에 bake하지 않고 현재 host tree의
`benchmark/config`를 `/app/config`에 read-only mount한다. Phase preset도 host의
`phases/zero-phase.yaml` 또는 `phases/optimal.yaml`을 ConfigMap으로 직접 적용한다.
반면 `/app/main`, logger, `libphase_hook.so`, NRI plugin, Phase Daemon은 image에
포함되므로 관련 source 변경 뒤에는 위 준비 script를 다시 실행해야 한다.

Import 여부는 다음 명령으로 확인한다.

```bash
current_hash=$(git rev-parse --short HEAD)
k3s ctr images list -q | grep -E \
  "ghcr.io/snu-rtos/rtacc:(${current_hash}|logger-${current_hash}|nri-${current_hash}|phase-daemon-${current_hash})$"
```

## 4. 실험 mechanism과 변경하지 않는 경계

Wrapper가 고정하는 것은 benchmark별 장애 주입 대상, 관측 chain, kill 전 대기 시간과
수집 구간뿐이다. Phase 값이나 E2E 결과는 script에 hard-code하지 않는다.

- Vanilla는 phase injection namespace를 비활성화하지만 NRI core binding과 동일한
  `SCHED_FIFO` 배치를 유지한다.
- Zero-phase와 Optimal은 동일한 `TaskRunner -> IScheduler::waitNextCycle() -> execute()`
  경로와 동일 task YAML/ticks를 사용한다.
- NRI는 `LD_PRELOAD`, hook library와 `TASK_NAME`만 주입한다. Workload loop, SHM
  publication, logger 또는 계산량을 실험 중 수정하지 않는다.
- Phase Daemon은 선택한 ConfigMap의 `.phase`와 `.period`로 T0를 반환한다. Wrapper는
  raw 결과에 저장된 ConfigMap 전 항목이 선택 preset과 동일한지 비교한다.
- Kill은 Pod 삭제나 manifest 수정이 아니라 target `/app/main` 한 process에 대한
  `SIGKILL`이다. K3s의 기본 container restart가 self-healing을 수행한다.
- Zero-phase의 결정성 및 Optimal의 더 작은 MRDA는 실험 가설이다. Wrapper가 결과를
  그렇게 만들거나 판정하지 않고, 실제 timestamp와 E2E sample을 그대로 저장한다.

## 5. 권장 실행 방법

다음 wrapper가 배포, kill, self-healing 확인, 결과 수집과 ±15초 E2E 추출을
연결한다.

```text
experiments/k8s/run_middle_task_kill_experiment.sh
```

### 단일 run

RTSS 2021의 `planning`을 optimal mode에서 한 번 kill하려면 다음을 실행한다.

```bash
cd /home/root/kube-phase-align
./experiments/k8s/run_middle_task_kill_experiment.sh \
  --benchmark rtss2021 --mode optimal --runs 1
```

다른 benchmark 예시는 다음과 같다.

```bash
./experiments/k8s/run_middle_task_kill_experiment.sh \
  --benchmark waters2019 --mode zero-phase --runs 1

./experiments/k8s/run_middle_task_kill_experiment.sh \
  --benchmark autonomous-robot --mode vanilla --runs 1
```

### 세 framework를 자동 비교

다음 한 명령은 Vanilla, Zero-phase, Optimal을 각각 한 번 실행하고 세 시계열을
최상위 `e2e_timeseries_kill_pm15s.csv`로 합친다.

```bash
./experiments/k8s/run_middle_task_kill_experiment.sh \
  --benchmark rtss2021 --mode all --runs 1
```

`--runs 3`이면 mode별 3회, 총 9회의 kill run을 수행한다.

### 앞선 최종 조건처럼 각 mode를 3회 실행

`--mode all`을 사용하지 않고 mode별 결과 디렉터리를 직접 나누려면 다음처럼
실행할 수도 있다.

```bash
for experiment_mode in vanilla zero-phase optimal; do
  ./experiments/k8s/run_middle_task_kill_experiment.sh \
    --benchmark rtss2021 --mode "$experiment_mode" --runs 3
done
```

세 benchmark 전체를 실행하려면 바깥쪽 benchmark loop를 추가한다.

```bash
for benchmark_name in rtss2021 waters2019 autonomous-robot; do
  for experiment_mode in vanilla zero-phase optimal; do
    ./experiments/k8s/run_middle_task_kill_experiment.sh \
      --benchmark "$benchmark_name" --mode "$experiment_mode" --runs 3
  done
done
```

실험은 순차 실행한다. 같은 `rtacc` namespace에서 여러 wrapper를 동시에 실행하지
않는다.

## 6. Wrapper가 수행하는 kill 절차

Wrapper는 benchmark에 맞는 모든 Deployment와 새 target Pod를 기다린다. 모든
Deployment가 Available이면 15초를 추가로 기다린 다음 application command line과
정확히 일치하는 PID를 찾는다.

```text
RTSS 2021:
/app/main /app/config/benchmarks/rtss2021/tasks/planning.yaml

WATERS 2019:
/app/main /app/config/benchmarks/waters2019/tasks/planner.yaml

Autonomous Robot:
/app/main /app/config/benchmarks/autonomous-robot/tasks/path-planning.yaml
```

PID가 정확히 하나일 때만 container 안에서 `kill -KILL`을 보낸다. `kubectl delete
pod`는 사용하지 않는다. Pod 삭제는 동일 Pod의 container restart가 아니라 새 Pod
교체를 측정하기 때문이다.

Kill 직전 host `/proc/uptime`에서 monotonic timestamp를 기록한다. 이후 최대 30초
동안 `restartCount`를 polling하여 `0 -> 1`을 확인하고, container Ready 복귀와 Pod
UID 불변을 확인한다.

`restart_observed_monotonic_us - kill_monotonic_us`는 kill부터 container start까지의
정확한 시간이 아니다. Kubernetes 상태 polling에서 `restartCount` 증가를 처음 본
시점까지의 관측 지연이다.

## 7. 종료 및 환경 정리

각 run의 logger 수집과 raw 결과 복사가 끝나면 task와 logger Deployment를 제거한다.
Wrapper의 EXIT cleanup도 동일한 이름의 Deployment를 다시 제거하므로 중간 오류가
발생해도 workload가 남지 않는다. 기존 `task-phases` ConfigMap은 실험 전 내용을
복원한다. 결과 CSV와 수집된 log는 분석을 위해 보존하며 다음 run 시작 시 SHM data는
runner가 비운다. 보드 재부팅, K3s restart, cgroup mode 변경은 cleanup에 포함하지
않는다.

## 8. 결과 디렉터리

실험이 끝나면 wrapper가 두 경로를 출력한다.

```text
metadata/results: experiments/middle_task_kill_<timestamp>_<benchmark>_<mode>
raw K8s results:  experiments/experiment_<timestamp>_<benchmark>_...
```

Wrapper 결과 디렉터리의 핵심 파일은 다음과 같다.

| 파일 | 내용 |
|---|---|
| `e2e_timeseries_kill_pm15s.csv` | 기본 chain의 kill 전후 ±15초 E2E 시계열 |
| `fault_events.csv` | kill, restart 관측, Ready 복귀 timestamp와 Pod UID |
| `experiment.env` | benchmark, mode, 네 current image, raw 결과 경로 |
| `runner.log` | Kubernetes experiment runner 전체 출력 |
| `injector.log` | target 탐색, kill, self-healing 확인 출력 |
| `cleanup.log` | 종료 시 experiment Deployment 제거 결과 |
| `task-phases.before.yaml` | 실험 전 ConfigMap이 존재한 경우의 복원본 |

Raw run 디렉터리에는 다음 파일이 남는다.

- `e2e_chain_<id>.csv`
- `individual_task_<task>.csv`
- `middle_task_<task>.csv`
- `verification.txt`
- `run.env`, `pod_status.txt`, `pod_images.txt`, `k8s_events.txt`
- anchored mode의 `task-phases.yaml`, `phase-daemon.log`, `nri-phase-hook.log`

Wrapper는 다른 chain CSV를 삭제하지 않는다.

`--mode all` 결과는 다음처럼 세 mode의 하위 디렉터리와 통합 CSV를 가진다.

```text
middle_task_kill_<timestamp>_<benchmark>_all/
├── experiment.env
├── e2e_timeseries_kill_pm15s.csv
├── vanilla/
├── zero-phase/
└── optimal/
```

최상위 CSV는 세 하위 CSV를 합친 파일이며 `mode` column으로 framework를 구분한다.

## 9. 결과 확인

가장 최근 wrapper 결과를 찾는다.

```bash
cd /home/root/kube-phase-align
kill_result_dir=$(find experiments -maxdepth 1 -type d \
  -name 'middle_task_kill_*' -printf '%T@ %p\n' | sort -nr | head -1 | cut -d' ' -f2-)
echo "$kill_result_dir"
cat "$kill_result_dir/experiment.env"
```

단일 mode 결과의 kill 및 self-healing 기록을 확인한다.

```bash
column -s, -t < "$kill_result_dir/fault_events.csv"
cat "$kill_result_dir/injector.log"
```

`--mode all` 결과에서는 각 mode 하위의 기록을 확인한다.

```bash
for experiment_mode in vanilla zero-phase optimal; do
  echo "[$experiment_mode]"
  column -s, -t < "$kill_result_dir/$experiment_mode/fault_events.csv"
  cat "$kill_result_dir/$experiment_mode/injector.log"
done
```

정상 run은 다음 조건을 만족한다.

- `restart_before=0`, `restart_after=1`
- kill 전후 `pod_uid`가 동일
- injector log에 `restartCount=0->1 same_pod_uid=true`
- `verification.txt`의 유일한 실패가 의도된 target `restartCount=1`
- 그 외 deployment, scheduler, core/cgroup, CSV 검증 실패가 없음
- anchored mode의 저장 ConfigMap 전 항목이 선택 preset과 동일
- `pod_images.txt`에 current task/logger/NRI와 anchored mode의 daemon image가 기록됨
- E2E sample이 kill 전후 각각 관측 window의 80% 이상을 덮음

최종 E2E 시계열을 확인한다.

```bash
wc -l "$kill_result_dir/e2e_timeseries_kill_pm15s.csv"
head -n 10 "$kill_result_dir/e2e_timeseries_kill_pm15s.csv"
```

### 결과를 원격접속 중인 로컬 PC로 복사

`scp`는 보드의 VS Code terminal이 아니라 접속을 시작한 로컬 PC의 terminal,
PowerShell 또는 명령 프롬프트에서 실행한다. SSH port가 `51227`이므로 소문자 `-p`가
아닌 대문자 `-P 51227`을 사용한다.

최종 통합 CSV 한 개만 현재 로컬 디렉터리로 복사하려면 다음처럼 실행한다.

```bash
scp -P 51227 root@147.46.76.218:/home/root/kube-phase-align/experiments/RESULT_DIRECTORY/e2e_timeseries_kill_pm15s.csv .
```

`RESULT_DIRECTORY`는 실험 종료 시 출력된 실제 디렉터리 이름으로 바꾼다. 예를 들어
RTSS 2021 결과가 `middle_task_kill_20260823_155152_rtss2021_all`이면 다음과 같다.

```bash
scp -P 51227 root@147.46.76.218:/home/root/kube-phase-align/experiments/middle_task_kill_20260823_155152_rtss2021_all/e2e_timeseries_kill_pm15s.csv .
```

Fault event, injector log와 mode별 CSV를 포함한 wrapper 결과 디렉터리 전체가 필요하면
`-r`을 추가한다.

```bash
scp -P 51227 -r root@147.46.76.218:/home/root/kube-phase-align/experiments/RESULT_DIRECTORY .
```

복사가 끝나면 로컬 PC에서 다음처럼 확인한다.

```bash
dir e2e_timeseries_kill_pm15s.csv
```

CSV의 시간축은 다음 식으로 만든다.

```text
time_from_kill_s =
    (sink completion_time_us - kill_monotonic_us) / 1,000,000
```

주요 column은 다음과 같다.

| Column | 의미 |
|---|---|
| `time_from_kill_s` | kill 직전을 음수, kill 이후를 0 이상으로 표현 |
| `e2e_latency_us` | sink가 측정한 E2E data age/MRDA sample |
| `arrival_time_us` | 보존된 원본 source release timestamp |
| `chain_start_id` | 어떤 source instance가 반복 소비되었는지 확인하는 ID |
| `completion_time_us` | sink completion의 host monotonic timestamp |

## 10. 시간축 해석

정상 상태에서는 주기적인 범위의 data age가 관측된다. Middle task가 죽으면 새
publication이 중단되고 sink는 마지막으로 publish된 source metadata를 반복해서
읽을 수 있다. 이 구간에서 `e2e_latency_us`가 증가한다.

Container가 재시작되어도 즉시 회복됐다고 단정하지 않는다. 재시작된 middle task가
새 input을 읽고 새 output을 publish한 뒤, sink가 그 output을 소비해야 E2E 시계열에
회복이 나타난다. 따라서 다음 시각은 서로 다를 수 있다.

1. `SIGKILL` 시각
2. `restartCount` 증가를 관측한 시각
3. container Ready 복귀 시각
4. 첫 새 middle output publication 시각
5. sink E2E data age 회복 시각

Vanilla에서는 재시작 시점에 따른 release phase가 비결정적이다. Zero-phase와
Optimal mode에서는 첫 job은 즉시 실행되고, 그 다음 absolute sleep부터 각각의
phase grid로 정렬된다.

## 11. 실험 무효 또는 점검이 필요한 경우

다음 중 하나라도 발생하면 해당 run을 정상 표본으로 사용하지 않는다.

- 계획된 kill 전에 target의 `restartCount`가 이미 1 이상
- target PID가 없거나 둘 이상 발견됨
- kill 전에 Pod UID가 변경됨
- kill 이후 `restartCount`가 정확히 1이 아님
- 동일 Pod가 아니라 새 Pod로 교체됨
- `e2e_timeseries_kill_pm15s.csv`의 kill 전후 coverage가 각각 12초 미만
- target restart 외의 verifier 실패가 존재함
- anchored run의 저장된 `task-phases.yaml`이 선택한 preset과 다름
- logger 수집이 끝난 뒤 kill이 수행됨

오류가 발생하면 `runner.log`, `injector.log`, raw run의 `verification.txt`,
`k8s_events.txt` 순서로 확인한다.
