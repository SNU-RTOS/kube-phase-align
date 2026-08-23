# Middle-task kill 실험 간단 설명서

## 실행 위치

VS Code Remote-SSH 또는 SSH로 Neoverse N1 보드에 접속한다.

```bash
ssh root@147.46.76.218 -p 51227
cd /home/root/kube-phase-align
```

실험은 `/home/root/kube-phase-align`에서 실행되고 결과도 이 경로 아래의
`experiments/`에 저장된다.

## 실험 실행

현재 refactoring image를 처음 준비하거나 source가 변경된 경우 먼저 한 번 실행한다.

```bash
./experiments/k8s/prepare_refactored_images.sh
```

다음 중 필요한 명령 하나를 실행한다. `--mode all`은 Vanilla, Zero-phase,
Optimal을 차례대로 실행하고 하나의 비교 CSV로 합친다.

```bash
# RTSS 2021: planning kill, chain 1 추출
./experiments/k8s/run_middle_task_kill_experiment.sh \
  --benchmark rtss2021 --mode all --runs 1

# WATERS 2019: planner kill, chain 3 추출
./experiments/k8s/run_middle_task_kill_experiment.sh \
  --benchmark waters2019 --mode all --runs 1

# Autonomous Robot: path-planning kill, chain 2 추출
./experiments/k8s/run_middle_task_kill_experiment.sh \
  --benchmark autonomous-robot --mode all --runs 1
```

한 framework만 실행하려면 `--mode`를 `vanilla`, `zero-phase`, `optimal` 중 하나로
바꾼다. `--runs 3`으로 바꾸면 각 framework를 3회 실행한다.

## 결과 확인

명령이 끝나면 화면에 `E2E time series:` 경로가 출력된다. 가장 최근 결과는 다음과
같이 확인한다.

```bash
kill_result_dir=$(find experiments -maxdepth 1 -type d \
  -name 'middle_task_kill_*' -printf '%T@ %p\n' | sort -nr | head -1 | cut -d' ' -f2-)
echo "$kill_result_dir"
head "$kill_result_dir/e2e_timeseries_kill_pm15s.csv"
```

분석할 파일은 다음 파일이다.

```text
<kill_result_dir>/e2e_timeseries_kill_pm15s.csv
```

이 CSV에는 kill 시각을 0초로 한 `-15초 ~ +15초` E2E data age가 저장된다.

## 결과 CSV를 로컬 PC로 복사

다음 명령은 보드가 아니라 원격접속 중인 로컬 PC의 터미널에서 실행한다.
`RESULT_DIRECTORY`는 실험 종료 화면에 출력된 실제 디렉터리 이름으로 바꾼다.

```bash
scp -P 51227 root@147.46.76.218:/home/root/kube-phase-align/experiments/RESULT_DIRECTORY/e2e_timeseries_kill_pm15s.csv .
```

예를 들어 RTSS 2021 결과 경로가
`middle_task_kill_20260823_155152_rtss2021_all`이면 다음과 같다.

```bash
scp -P 51227 root@147.46.76.218:/home/root/kube-phase-align/experiments/middle_task_kill_20260823_155152_rtss2021_all/e2e_timeseries_kill_pm15s.csv .
```
