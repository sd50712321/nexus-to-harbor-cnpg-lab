# 굳은 dm(Suspended + D 상태) 재현 시도 — pve-hz 랩 (2026-12-06)

앞선 기록은 [../kubespray-cluster](../kubespray-cluster/) (Ubuntu 24.04, 커널 6.8, arm64): V2-SUSPENDED-DM-TESTS.md, V2-DETACH-HYPOTHESES.md, V2-STUCK-DM-FIELD-GUIDE.md.
이 문서는 실서버와 같은 계열(Rocky 10, 커널 6.12.0-264, x86_64, Longhorn 1.12.1)에서 "drain·복제본 복구 중에 저절로 굳는가"를 본 기록이다.

## 구성 (v2test/)
- CNPG operator 1.30.1, `pg-prod` 3 인스턴스(required anti-affinity), 볼륨 2Gi × 3, SC `pgtest-v2`(V2, 3벌 복제, xfs, best-effort — 실서버 값)
- 부하: pgbench -c 4 를 w5(V2 아님)에서 상시. Harbor 는 올리지 않았다(DB 볼륨 경로만 본다)
- 감시: w1~w3 에서 `dmwatch.sh` 1초 간격 (Suspended dm, 5초 넘은 D 상태 프로세스)
- Longhorn: cores 0, mask 0x60, node-drain-policy 기본(block-if-contains-last-replica), IM 메모리 2Gi(Kyverno)

## 시험 1 — 손대지 않은 drain 순환 (`drain-cycle.sh`)
| 방식 | 횟수 | 결과 |
|---|---|---|
| A: drain → 60초 → uncordon → 전부 healthy 까지 기다림 | 3 (w1·w2·w3) | 회복 132 / 122 / 153초. 굳은 dm 0 |
| B: uncordon 뒤 45초만 기다리고(재구축 중) 다음 노드 drain | 6 (2바퀴) | 굳은 dm 0. 끝난 뒤 41초에 전부 healthy. 멈춘 파드 0 |

- dm 이 Suspended 로 찍힌 표본은 노드별 4~10개, **전부 1초 표본 하나짜리**(연속 2초 없음). 재구축 때 거는 정상 멈춤이다.
- `hung_task`(blocked for) 0건. D 상태는 부하 중 postgres 의 I/O 대기와 kworker 뿐.
- B 에서 마지막 healthy 복제본이 있는 노드(w3)는 IM PDB 가 drain 을 4분 동안 막았다(timeout). Longhorn 기본 drain 정책이 "재구축 중 연쇄 drain" 을 스스로 막는다.

결론: **정상 경로의 drain·재구축만으로는 9번 중 0번.** kubespray-cluster 결론과 같다 — 굳으려면 "dm 이 멈춰 있는 창"이 길어지거나(느린 저장소·스냅샷 시간 초과), 그 창 안에 spdk_tgt 가 죽거나 볼륨이 떠나야 한다.

## 기록
`v2test/results/drain-AB.log`, `dmwatch-w{1,2,3}.log`

## 시험 2 — IM 이 코어를 전용 배정받은 상태에서 drain (12-06 06:59~07:29 UTC)

시험 1 은 `data-engine-number-of-cpu-cores` 0 (마스크 0x60, IM Burstable) 이었다. 코어 전용 배정 상태가 빠져 있어서 다시 돌렸다.

- 준비: DB hibernate + pgbench 0 → 볼륨 전부 detached → cores `{"v2":"2"}` → IM 재생성.
  IM 3개 모두 Guaranteed, cpu 2/2, memory 2Gi/2Gi(Kyverno), `cpu_manager_state` 에 `instance-manager: 1-2`, 리액터 cpu1·cpu2.
- 같은 `drain-cycle.sh`: A 1바퀴(3번) + B 2바퀴(6번), pgbench 부하 유지.

| 방식 | drain | 결과 |
|---|---|---|
| A (healthy 까지 대기) | 3 | 회복 153/154/153초. 굳은 dm 없음 |
| B (45초 뒤 다음 노드) | 6 | 굳은 dm 없음. 끝난 뒤 112초에 전부 healthy |

- Suspended 표본: w1 7개(최장 연속 2초), w2 6개(1초), w3 5개(1초). 끝난 뒤 Suspended dm 0.
- hung_task 0건. 멈춘 파드 없음. DB 는 매번 3/3 으로 복귀.
- drain 뒤 다시 뜬 IM 의 QoS·코어 배정은 매번 확인하지 않았다(시작 전 상태만 확인).

결론: 코어 전용 배정(cores≠0) 여부는 drain·재구축에서 dm 이 굳는 것과 무관했다. 시험 1 과 같은 결과.
한계는 시험 1 과 같다 (V2 노드 3대라 볼륨이 다른 노드로 옮겨 가지 않음, 스냅샷·강제 종료 없음).
로그: `v2test/results/drain-G-cores2.log`, `v2test/results/dmwatch-G-{14,15,16}.log`.
랩은 cores 2 상태로 두었다.

## 정리 (12-06 12:10 UTC)

시험을 마치고 랩을 줄였다. pg-prod·pgbench·PVC·네임스페이스 v2test 삭제, Longhorn helm uninstall(네임스페이스 longhorn, CRD 포함), CNPG 오퍼레이터 uninstall(CRD 는 차트 정책으로 남음), dmwatch 유닛 해제.
w4·w5 는 drain → `kubectl delete node` → VM 524·525 정지. 다시 올리려면 `longhorn_enabled`/`cnpg_enabled` 를 true 로 하고 `longhorn.yml` 부터.
w1~w3 에는 hugepage 1024개(2G)와 kubelet static CPU 정책이 그대로 남아 있다.
