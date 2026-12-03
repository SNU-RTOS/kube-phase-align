# CPKube 페이즈 계산 명세

(정리/갱신: 2026-12-03 20:17:23 KST)

## 1. 결정과 적용 상태

이 명세는 [논문 기여 C2](CONTRIBUTIONS.md)의 계산부다. C1은 여기서 선택한 phase를 외부에서
실제 release에 적용하는 별도 기능이다. 이번 기여 분류로 계산 규칙을 바꾸지 않는다.

Phasing computation은 **control-root BOUND greedy left-extension + step/path
singleton acceleration(SA)**으로 고정한다. 정책 식별자는
`bound-greedy-left-sa-v1`이다. 이 문서가 계산 규칙의 단일 기준이다.
상세한 이론 검토와 알고리즘 변경은 후속 작업으로 둔다.

독립 C++ 계산기와 대조한 Go 계산기를 `phase-system/pkg/phasing`에 구현하고
PhasingReconciler에 연결했다. 새 manager image를 보드에 배포했다.
검증 범위와 운영 상태는 [통합 보고서](CONTROLLER_INTEGRATION.md)를 따른다.
비교용 실험 코드와 raw JSON은 실행 정책이 아니다.

## 2. 입력과 분석 계약

- 단일 node, offline 설계된 partitioned preemptive FP, D=T.
- 하나의 containerized periodic task가 하나의 service·image·독립 배포 단위다.
- 사용자는 task별 RealtimeTask로 image, T/C/D와 phase-independent WCRT 및 data_label.reads/writes를 선언한다.
- Core·priority는 offline 설계에 따라 task 코드에 설정된다. Framework가 이를 계산하지 않는다.
- WCRT는 입력 계약이며 phase만 framework가 도출한다. NodeState/배치 완료 event는 필요 없다.
- Peer 미완성 상태에서도 task 실행은 허용하며, 완성된 성분과 Ready activeContract를 계산 입력으로 선택한다.
- Implicit/latest-value communication이며 READ/WRITE 비용은 WCET에 포함한다.
- 분석 모델의 blocking, release jitter, self-suspension, OS interference,
  별도 system overhead는 0이다.
- 고정 배치·priority·T/C에 유효한 offline phase-independent 상한 R을 입력으로 사용한다.
  Synchronous critical-instant FP RTA는 이를 얻는 한 방법이며 framework의 계산 대상은 아니다.
- 입력 C<=R<=D를 검사한다. 배치·C·간섭 집합 변경 시 사용자가 영향받는 R을 다시 제공한다.
- 모든 timing 연산은 정수 microsecond다. 현재 daemon의 period 입력은 whole-ms다.

모든 task의 READ=release, WRITE=release+R인 추상화의 data-age 상한이 실제
가능한 data age를 과소평가하지 않는다는 명제를 개발 전제로 사용한다. 논문의
수학적 증명과 실제 runtime 검증은 구분한다. 실제 publication을 R까지 지연하는
LET runtime으로 변경하는 것이 아니다.

## 3. Graph와 control

Edge u→v는 producer u의 출력을 consumer v가 읽는 방향이다.
Graph는 하나의 terminal control c로 수렴하는 tree다.

- Control의 successor는 없고 다른 task의 successor는 정확히 하나다.
- Predecessor는 0개 이상이며 여러 개일 수 있다.
- 모든 task가 c에 도달하고 cycle·누락 reference가 없어야 한다.
- 각 node v의 suffix `S_v=(v→...→c)`는 유일하다.

`hat_p=c`, `phi_c=0`으로 고정한다. 각 suffix의 endpoint 수는 `M=H/T_c`다.
Control부터 predecessor 방향으로만 확장한다. 현재 API adapter는 data_label 이름을 정렬하여
결정한 predecessor 순서를 계산기에 전달한다. 계산기는 이 입력 순서를 유지한다.
Shared suffix는 한 번만 결정하고 재사용한다.

## 4. 사전 계산

```text
H[c] = T_c

plan(v):
    all_remaining[v] = true
    for u in predecessors[v]:
        g[u] = gcd(H[v], T_u)
        H[u] = lcm(H[v], T_u)
        singleton[u] = (T_v mod g[u] == 0)
        plan(u)
        all_remaining[v] &= singleton[u] && all_remaining[u]
```

H·g·singleton·all_remaining은 phase 선택 전에 계산한다.
M은 필요할 때 H/T_c로 계산하고 U는 T_v를 참조한다.
LBP용 lower-bound 배열과 incumbent는 사용하지 않는다.
LCM·정수 overflow 및 계산 자원 한도 초과는 실패로 처리하며 성공 결과를 만들지 않는다.

## 5. BOUND endpoint와 목표

```text
READ_i(k)  = phi_i + k*T_i
WRITE_i(k) = phi_i + k*T_i + R_i
```

Steady-state를 위해 음수 job index를 허용한다.
READ는 실제 입력 읽기의 시작, WRITE는 출력 쓰기의 완료를 나타낸다. BOUND에서는 두 경계를 순시 사건으로
모델링하고 동시각 WRITE를 READ보다 먼저 처리한다. 실제 샘플 선택·게시 순서는 달라질 수 있으므로
BOUND 결과의 물리 실행에 대한 age 상한성은 확립되지 않았다.

Suffix H 내에서 control의 READ j*T_c로부터 latest connectable job을 역추적해
suffix 첫 task의 READ s_j를 구한다. 같은 control job의 WRITE는
w_j=j*T_c+R_c다.

```text
Q_v = {(s_j,w_j) | 0<=j<H/T_c}
A_v = max_j(w_j-s_j)
```

Greedy의 목표는 새 task를 추가한 **현재 suffix의 A**를 최소화하는 것이다.
현재 terminal 기준의 partitioned-job-chain 표현은 A+T_c이므로 동일 control에서
상수를 더해도 후보의 argmin은 같다. 실제 관측 최대값과 분석 상한은 구분한다.

초기 논리 상태는 `H=T_c, Q_c={(0,R_c)}, A_c=R_c`다.
SA completion이 가능하면 실제 Q 배열은 만들지 않는다.

## 6. 일반 left extension

새 producer u를 suffix v→...→c 앞에 추가할 때 T=T_u, R=R_u,
g=gcd(H_v,T)로 둔다. Modulo는 음수 입력에도 [0,g) 값을 반환한다.

```text
C_u = unique {(s_j-R) mod g}
delta_j(phi) = (s_j-phi-R) mod g
A_plus(phi) = R + T - g + max_j(w_j-s_j+delta_j(phi))
phi_u = argmin(phi in C_u) (A_plus(phi), phi)
```

모든 후보를 평가하며, 동률이면 가장 작은 정규화 phase를 선택한다.
선택한 후보 하나만 확정하고 이미 확정한 suffix phase는 바꾸지 않는다.
Backtracking이나 여러 후보의 미래 확장 검색은 하지 않는다.

필요한 child 상태만 다음과 같이 생성한다.

```text
H_next = lcm(H_v,T)
delta_q,j(phi_u) = (s_j+q*H_v-phi_u-R) mod T

s'_k = s_j+q*H_v-delta_q,j(phi_u)-R
w'_k = w_j+q*H_v
k = j+q*M_v, 0<=q<H_next/H_v
```

후보 phase만 중복 제거하며 endpoint pair를 임의로 제거하지 않는다.
Child Q의 max(w'-s')는 선택한 A_plus와 일치해야 한다.

## 7. SA와 endpoint 생성 정책

`g | T_v`이면 유일한 후보와 정확한 단계 점수를 직접 계산한다.

```text
phi_u = (phi_v-R_u) mod g
A_u = A_v+R_u+T_u-g
```

- Step SA: 위 식으로 후보 생성·전체 endpoint 점수 스캔을 생략한다.
- Path/tree completion: 잔여 subtree의 모든 확장이 singleton이면 같은 식으로
  모든 남은 phase·A를 계산하고 endpoint를 만들지 않는다.
- Non-singleton 자손이 남으면 해당 단계에 필요한 Q를 보존한다.
- 입력 방향으로 더 붙일 task가 없는 leaf는 phase·A만 반환하고 Q를 만들지 않는다.
- 필요한 상태를 사용 직후 회수하는 별도 메모리 수명 최적화는 현재 구현에 없다.

## 8. 출력과 성질

순수 Go 계산 결과는 control ID, task별 normalized phase·suffix BOUND age와 singleton/exact 단계 수다.
입력 snapshot hash와 정책 식별자 annotation은 controller adapter가 붙인다.
현재 API status/ConfigMap에는 phase를 투영하며 계산된 AgeUs를 별도 필드로 게시하지 않는다.
Task identity는 runtime ID와 일관되게 연결한다. 이는 출력 소유 주체의 설명이며 계산 규칙 변경이 아니다.

이 방식은 heuristic이다. 단계별 최소 선택은 수행하지만 전체 chain/tree의 global
optimality를 주장하지 않는다. 결정 횟수는 task 수에 비례하나 일반 실행시간은
candidate 수 K와 endpoint 수 M에 의존한다. SA 조건을 만족하는 구간에서 해당
비용을 생략한다. 일반 O(n)을 보장하지 않는다.

현 구현의 방어 한도는 성분당1..64 task, 생성 상태당 endpoint≤1,000,000,
누적 생성 endpoint≤2,000,000, 계수한 work≤20,000,000이다. 정수 범위·LCM overflow도 검사한다.
이 한도는 물리 메모리/실행시간의 실측 상한이나 RT completion deadline을 뜻하지 않는다.

## 9. Controller 연결 기준

```text
독립 Task들의 완성 data_label 성분 + Ready activeContract의 period/offline wcrtUs
 → Phasing component가 일관된 spec/active revision snapshot 확인
 → 이 명세의 계산기 실행
 → 입력이 바뀌지 않았는지 재확인
 → task-phases ConfigMap 일괄 게시
 → 기존 Daemon/Hook 적용
```

계산은 Deployment 실행과 독립적인 reconcile로 수행하며 Bind/Bound를 기다리지 않는다.
CRD 생성/삭제/spec generation과 activeContract/ExecutionReady 변경이 trigger다.
Phasing condition만 갱신한 status는 재계산을 유발하지 않는다.
Offline 입력을 인증하지 않으며 유효한 입력의 계산 결과를 ConfigMap에 전체 투영한다.
계산 실패나 입력 미완성을 성공으로 처리하거나 0 phase로 대체하지 않는다.
현재 유효한 값을 유지하더라도 새 revision의 계획이 적용됐다고 표시하지 않는다.

계산 완료·ConfigMap 게시·실제 runtime 적용 완료를 분리한다.
배포 직후 첫 job, 업데이트 중 혼합 revision 및 전환의 안전 보장은 별도 후속 단계다.
현재 runtime은 같은 Task UID의 period 변경을 거부한다. 계산기가 임의 유효 T를 입력받는 것과
배포된 task의 hot period 변경 지원은 구분한다. Runtime 적용 순서는 [전체 구조](ARCHITECTURE.md)를 따른다.
