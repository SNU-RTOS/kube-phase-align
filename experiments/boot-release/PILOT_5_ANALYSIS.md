# Warm-cache 5회 재부팅 측정 분석

## 결론

5회 측정은 모두 측정 무결성 조건을 통과했다. 다만 약 136~140초의
`boot -> first release` 중 약 130.2~130.5초는 K3s 실행 시간이 아니다.
K3s가 `network-online.target`을 기다리는 동안
`systemd-networkd-wait-online.service`가 연결되지 않은 NIC를 약 120초
기다린 뒤 실패하기 때문에 K3s 프로세스 시작 자체가 늦어진 것이다.

따라서 이 결과는 **현재 보드 구성 그대로의 warm-image-cache 재부팅
latency**로는 유효하지만, Neoverse 보드 또는 K3s 고유 성능을 나타내는
값으로 해석하면 안 된다.

## 측정 무결성

- 유효 record: 5/5
- target/observed CPU: 모두 CPU 63
- affinity CPU 수: 모두 1
- scheduler: 모두 `SCHED_FIFO`, priority 99
- image: 모두 같은 digest의 로컬 image, `imagePullPolicy: Never`
- clock: `CLOCK_MONOTONIC`, 보고된 resolution 1 ns
- period: 500 ms
- 두 번째 absolute sleep lateness: 12.500~18.798 us
- 측정 중 NRI 경로: 사용하지 않음
- controller: `target_runs=5`, `completed_runs=5`, `armed=0`

`first_release_ns`는 while 문의 첫 문장인 최초
`clock_gettime(CLOCK_MONOTONIC)` 결과이다. 이어서 이 값에 500 ms를 더해
다음 absolute wake-up 목표를 계산했다. 첫 release hot path에서는 출력이나
파일 I/O를 하지 않았고, record 기록은 두 번째 wake-up 뒤 scheduler를
`SCHED_OTHER`로 내린 후 수행했다.

주의할 점은 `CLOCK_MONOTONIC`의 epoch가 부팅마다 새로 시작한다는 것이다.
따라서 여기서 말하는 absolute release는 한 부팅 안에서의 monotonic absolute
timestamp이며, 서로 다른 재부팅 사이의 wall-clock 절대시각이 아니다.
재부팅 간 비교 지표는 사실상 `boot -> first release` latency이다.

## 5회 결과

CSV의 trial은 metadata 수집 realtime 순으로 다시 정렬했다.

| Trial | Boot -> first release (s) | K3s start (s) | K3s -> container created (s) | Second lateness (us) |
|---:|---:|---:|---:|---:|
| 1 | 140.219110 | 130.370 | 9.767791 | 15.446 |
| 2 | 136.258212 | 130.230 | 5.932374 | 12.922 |
| 3 | 136.319661 | 130.410 | 5.845162 | 12.500 |
| 4 | 136.312184 | 130.470 | 5.768683 | 18.365 |
| 5 | 136.209312 | 130.390 | 5.755611 | 18.798 |

### 요약 통계

| 구간 | Min | Median | Mean | Sample SD | Max |
|---|---:|---:|---:|---:|---:|
| Boot -> first release (s) | 136.209 | 136.312 | 137.064 | 1.764 | 140.219 |
| Boot -> K3s process start (s) | 130.230 | 130.390 | 130.374 | 0.089 | 130.470 |
| K3s start -> container created (s) | 5.756 | 5.845 | 6.614 | 1.764 | 9.768 |
| Container created -> started (ms) | 57.441 | 68.762 | 69.513 | 12.883 | 89.888 |
| Container started -> launcher (ms) | 3.274 | 4.333 | 4.611 | 1.722 | 7.542 |
| Launcher -> pre-exec (ms) | 0.973 | 1.130 | 1.175 | 0.213 | 1.464 |
| Pre-exec -> task main (ms) | 0.394 | 0.462 | 0.448 | 0.031 | 0.469 |
| Main -> FIFO ready (us) | 24.320 | 25.640 | 25.648 | 1.101 | 27.079 |

전체 표본 수가 5이므로 평균과 표준편차는 pilot 확인용일 뿐, tail latency나
분포를 추정하기에는 부족하다. 1회차의 추가 약 3.8~4.0초는
`K3s start -> container created` 구간에서 발생했다. 이전 부팅 journal은
보존되지 않아 이 pilot 데이터만으로 그 내부 원인을 더 세분할 수 없다.
나머지 네 번은 해당 구간이 5.756~5.932초로 모여 있다.

## 130초 지연의 원인

마지막 부팅에서 systemd monotonic timestamp를 교차검증한 결과:

- `systemd-networkd-wait-online` 시작: 10.281435 s
- 위 서비스 timeout/종료: 130.389543 s
- 대기 시간: 약 120.108 s, `Result=exit-code`
- `network-online.target` 도달: 130.390417 s
- K3s 프로세스 시작: 130.397073 s
- K3s active 진입: 134.597849 s

journal에도 130.388912초에
`Timeout occurred while waiting for network connectivity`가 기록되어 있다.

실제 사용 중인 `enP5p4s0`은 10 Gbps, `routable/configured` 상태이며 부팅
약 4초에 carrier를 얻고 약 5초에 DHCP 주소를 받는다. 반면 아래 다섯 NIC는
케이블이 없는 `no-carrier/configuring` 상태인데도 모두
`Required For Online: yes`이다.

- `enP2p1s0f0np0`
- `enP2p1s0f1np1`
- `enP2p1s0f2np2`
- `enP2p1s0f3np3`
- `enP4p3s0`

`/lib/systemd/network/80-wired.network`가 모든 Ethernet 장치를 DHCP 대상으로
매칭하며, NetworkManager와 systemd-networkd 및 양쪽 wait-online 서비스가
모두 enabled 상태다. 실제 사용 NIC에는 networkd가 얻은 주소와
NetworkManager 연결의 주소도 함께 보인다. 이 중복 관리와 미사용 NIC의
online 필수 지정은 별도 정리가 필요한 시스템 구성 문제다.

## 해석 및 다음 단계

현재 설정을 그대로 유지할 목적이라면 5회 결과는 올바르며 30회 실험도 같은
120초 timeout을 포함해야 한다. 그러나 목표가 정상적으로 구성된 보드에서
K3s 기반 첫 release latency를 평가하는 것이라면, 현 상태로 30회를 진행하는
것은 120초 고정 구성 오류를 반복 측정하는 셈이다.

권장 순서는 다음과 같다.

1. 어떤 network manager를 authoritative하게 사용할지 확인한다.
2. 미사용 NIC를 `RequiredForOnline=no`로 지정하거나 불필요한 wait-online
   경로를 제거한다.
3. 변경 내용을 별도 실험 조건으로 명시하고 warm-cache 5회 pilot을 다시 한다.
4. pilot 무결성과 지연 구간을 재검증한 뒤 30회를 승인받아 수행한다.

네트워크 설정 변경은 현재 5회 결과의 조건을 바꾸고 원격 접속에도 영향을 줄
수 있으므로, 이 분석에서는 어떤 설정도 변경하지 않았다.
