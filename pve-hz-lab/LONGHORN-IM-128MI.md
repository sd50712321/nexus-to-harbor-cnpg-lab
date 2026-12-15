# Longhorn V2 instance-manager 의 메모리 128Mi — 어디서 오고, 고칠 수 있는가

시험일 2026-12-05. 랩: pve-hz, Kubernetes v1.34.11(kubeadm, Cilium), Rocky Linux 10, Longhorn **1.12.1** V2 데이터 엔진만, 워커 3대(4 vCPU / 8 GB, hugepage 2 GiB, 블록 디스크 20 G). 볼륨은 만들지 않은 빈 상태에서 instance-manager(IM) 파드만 관찰했다.

## 질문
1. IM 파드마다 메모리 limit 을 손으로 올려 뒀는데, 파드를 지우거나 노드를 드레인하면 왜 128Mi 로 돌아오는가.
2. 그 128Mi 는 누가 넣는가 (LimitRange? Longhorn?).
3. LimitRange 없이 유지할 방법이 있는가.

## 한 줄 답
- **128Mi 는 longhorn-manager 가 소스 코드에 박아 둔 값이다.** 기본 모드에서는 **request** 128Mi 만 있고 limit 은 없다. `data-engine-number-of-cpu-cores` 를 켜면(kubelet static CPU manager 필요) **limit 128Mi 까지 박힌다.**
- IM 파드는 Deployment 가 아니라 longhorn-manager 가 InstanceManager CR 을 보고 직접 만드는 파드라, 파드에 손으로 넣은 값은 재생성 때 전부 버려진다. 버그가 아니라 설계다.
- 기본 모드(limit 없음)에서는 **LimitRange 의 default limit 이 유일한 선언적 방법**이다. cpu-cores 모드(limit 128Mi 명시)에서는 LimitRange 도 못 덮는다 — mutating 정책(Kyverno 등)이나 Longhorn 수정뿐이다.

## 근거 1 — 소스 코드 (longhorn-manager v1.12.1, `controller/instance_manager_controller.go`)
```
2006  spdkCoreNumber, err := imc.ds.GetSettingAsIntByDataEngine(types.SettingNameDataEngineNumberOfCPUCores, …)
2010  dynamicCPUPinningEnabled := spdkCoreNumber != 0
…
2121  podSpec.Spec.Containers[0].Resources.Requests[corev1.ResourceMemory] = resource.MustParse("128Mi")
…
2127  …Limits["hugepages-2Mi"] = <data-engine-memory-size>Mi
2128  if dynamicCPUPinningEnabled {
2131      cpuQty = resource.MustParse(fmt.Sprintf("%d", spdkCoreNumber))   // CPU request = 코어 수
2134      …Limits[corev1.ResourceCPU] = cpuQty                              // CPU limit  = 코어 수
2135      …Limits[corev1.ResourceMemory] = resource.MustParse("128Mi")     // ← 메모리 limit 128Mi
2136  }
```
- 2121 행: V2 IM 은 **항상** 메모리 request 128Mi.
- 2135 행: `data-engine-number-of-cpu-cores` ≠ 0 일 때만 메모리 **limit** 128Mi. CPU request = limit 이 되어 Guaranteed QoS → kubelet static CPU manager 가 코어를 고정한다. 그래서 이 설정은 모든 Longhorn 노드의 CPU manager policy 가 static 일 때만 허용된다 (`datastore/longhorn.go` 750·771 행, `monitor/cpu_policy_check_monitor.go` 가 60초마다 `/var/lib/kubelet/cpu_manager_state` 의 `policyName` 을 읽어 `node.status.cpuPolicy` 에 올린다).
- 메모리 값을 바꾸는 설정은 없다. `kubectl get settings.longhorn.io | grep -i mem` 결과는 `data-engine-memory-size`(hugepage 크기)뿐.

## 근거 2 — 랩 실측

| # | 한 것 | 결과 |
|---|---|---|
| 0 | 설치 직후 IM 파드 | `requests: cpu 200m(=4코어의 5%, guaranteed-instance-manager-cpu=5), hugepages-2Mi 2Gi, memory 128Mi` / `limits: hugepages-2Mi 2Gi` — **메모리 limit 없음, QoS Burstable**. `kubectl get limitrange -A` 없음. `kubernetes.io/limit-ranger` 주석 없음. `--show-managed-fields`: resources 작성자 **longhorn-manager** |
| T1 | 세 IM 파드에 `kubectl patch … --subresource resize` 로 `limits.memory: 4Gi` | 적용됨 (k8s 1.33+ in-place resize). InstanceManager CR spec 에는 resources 항목 자체가 없음 → limit 은 파드에만 존재 |
| T2 | w1 IM 파드 삭제 | 10초 뒤 **같은 이름**으로 재생성. `limits: hugepages 만`, `requests.memory 128Mi` — **4Gi 사라짐** |
| T3 | w2 `kubectl drain` → uncordon | IM 파드 evict 후 재생성. T2 와 동일 — **4Gi 사라짐** |
| T4 | `LimitRange default.memory: 4Gi` 를 longhorn-system 에 만들고 w3 IM 삭제 | 재생성 파드에 `limits.memory: 4Gi` + 주석 `LimitRanger plugin set: memory limit for container instance-manager`. request 는 128Mi 그대로(명시된 값은 LimitRange 가 안 건드림). 다른 노드의 기존 파드는 그대로(새 파드에만 적용) |
| T7 | `data-engine-cpu-mask: {"v2":"0xC0000000"}` (코어 30·31, 노드는 0~3) | IM 이 `error ↔ starting` 반복. spdk_tgt 로그 `EAL: invalid coremask, please check specified cores are part of 0-3` → **없는 코어로는 안 뜬다. 자동 보정 없음** |
| T8 | `data-engine-number-of-cpu-cores: {"v2":"1"}` (kubelet CPU manager = none) | 설정 거부: `cannot be set to 1 when not all nodes have CPU manager policy configured` |
| T9 | w1~w3 kubelet `cpuManagerPolicy: static` + `systemReserved.cpu: 500m` 로 바꾼 뒤 T8 재시도 | 40초 뒤 IM 재생성: **`limits: cpu 1, memory 128Mi, hugepages 2Gi` / `requests` 동일 → QoS Guaranteed.** 작성자 longhorn-manager. spdk_tgt 는 `-m 0x2` 로 기동 — **cpu-mask 설정과 무관하게 Longhorn 이 kubelet 이 고정해 준 코어를 쓴다** |
| T9-a | 그 상태에서 limit 만 4Gi 로 resize | 거부: `Pod QOS Class may not change as a result of resizing` |
| T9-b | request·limit 둘 다 4Gi 로 resize | 통과. 하지만 재생성되면 T2 와 같은 이유로 사라진다 |

## 해석
- **"드레인/삭제 뒤 128 로 돌아온다"** = 정상. IM 파드의 유일한 정본은 longhorn-manager 코드다. 파드 edit, resize 는 그 파드의 수명 동안만 유효하다.
- **운영에서 128Mi 가 Limits 아래 보인다면** `data-engine-number-of-cpu-cores` 가 0 이 아닌 환경이다(kubelet static 이 전제). 확인: `kubectl -n longhorn-system get settings.longhorn.io data-engine-number-of-cpu-cores -o jsonpath='{.value}'`, 노드의 `/var/lib/kubelet/cpu_manager_state`.
  - 이 모드에서는 limit 128Mi 가 **명시**돼 있어 LimitRange(기본값 주입)로는 못 바꾼다. 볼륨이 늘어 instance-manager 메모리가 128Mi 를 넘으면 OOMKill 로 그 노드 볼륨이 한꺼번에 끊긴다.
  - "원래 30·31 코어로 했는데 2·3 으로 바뀌었다" 는 현상도 이 모드와 맞는다: cpu-mask 는 무시되고 kubelet 이 배정한 코어(T9 에서는 `0x2`)를 쓴다. cpu-mask 로 없는 코어를 주면(T7) 아예 안 뜬다.
- **기본 모드(cores=0)** 에서는 limit 이 없으므로 OOMKill 걱정은 없고, 128Mi request 는 스케줄링 예약값일 뿐이다. limit 을 꼭 두려면 LimitRange `default.memory` 가 맞는 도구이고(T4), 네임스페이스의 limit 없는 다른 컨테이너(CSI 등)에도 같이 적용된다는 점만 감안한다.

## 권장
| 상황 | 방법 |
|---|---|
| cores=0, limit 을 두고 싶다 | `LimitRange` (longhorn-system, `type: Container`, `default.memory`) — 재생성되는 파드부터 적용. 또는 limit 을 두지 않는다(업스트림 기본) |
| cores≠0 인데 128Mi limit 이 위험하다 | (a) `data-engine-number-of-cpu-cores` 를 0 으로 돌리고 CPU 는 `guaranteed-instance-manager-cpu` + `data-engine-cpu-mask` 로 관리, (b) Kyverno 같은 mutating 정책으로 생성 시 limit 을 덮어쓴다(QoS 가 바뀌면 CPU 고정이 풀리므로 request 도 같이), (c) 업스트림에 메모리 limit 설정 추가 요청. 어느 쪽이든 **파드 직접 수정은 답이 아니다** |
| request 128Mi 를 바꾸고 싶다 | LimitRange 로는 불가(명시된 값). mutating 정책만. 대개 바꿀 필요 없다 |

## 재현 명령 (랩)
```bash
# 파드 resources / QoS / LimitRange 주석 / 작성자
kubectl -n longhorn-system get pod <IM> -o jsonpath='{.status.qosClass} {.spec.containers[0].resources}{"\n"}{.metadata.annotations.kubernetes\.io/limit-ranger}'
kubectl -n longhorn-system get pod <IM> -o json --show-managed-fields | jq '.metadata.managedFields[] | select(.fieldsV1|tostring|test("resources")) | .manager'
# limit 만 in-place 로 (k8s ≥1.33)
kubectl -n longhorn-system patch pod <IM> --subresource resize --type=strategic -p '{"spec":{"containers":[{"name":"instance-manager","resources":{"limits":{"memory":"4Gi"}}}]}}'
# 설정
kubectl -n longhorn-system get settings.longhorn.io data-engine-number-of-cpu-cores data-engine-cpu-mask guaranteed-instance-manager-cpu -o custom-columns=NAME:.metadata.name,VALUE:.value
```

## 랩 한계
- 볼륨 없는 빈 IM 만 봤다. 볼륨이 붙은 IM 의 드레인은 PDB(Longhorn 이 만듦)에 걸려 순서가 다를 수 있지만, 재생성 스펙이 코드에서 오는 건 같다.
- Longhorn 1.12.1 코드 기준. 다른 버전은 행 번호와 조건이 다를 수 있다 — 같은 파일의 `dynamicCPUPinningEnabled` 를 찾으면 된다.
- 운영 kubelet 의 CPU manager 정책과 `data-engine-number-of-cpu-cores` 값은 직접 확인이 필요하다.

## 추가 — `data-engine-number-of-cpu-cores: 2` (12-05, 재부팅 뒤)
- IM: `cpu 2/2, memory 128Mi/128Mi, hugepages 2Gi`, Guaranteed. spdk_tgt `-m 0x6`. kubelet `cpu_manager_state`: `instance-manager: 1-2`, `defaultCpuSet: 0,3` → **코어는 kubelet static policy 가 고른다.** Longhorn 의 cpu-mask 는 무시.
- longhorn-manager **master / v1.13.0 도 같은 코드**(master 2491·2505 행, 1.13.0 2247·2261 행). IM 메모리 limit 을 정하는 설정은 어느 버전에도 없다(`types/setting.go` 의 InstanceManager/Memory 설정 목록 확인). **업그레이드로는 안 바뀐다.**

### cores≠0 모드에서 limit 을 고정하는 방법 — mutating 정책 (Kyverno 예)
파드가 **만들어질 때** 바꾸므로 드레인·삭제 뒤에도 유지된다. request 와 limit 을 같이 바꿔야 Guaranteed 가 유지되어 CPU 고정이 안 풀린다.
```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: longhorn-im-memory
spec:
  rules:
  - name: raise-instance-manager-memory
    match:
      any:
      - resources:
          kinds: [Pod]
          namespaces: [longhorn-system]
          selector:
            matchLabels:
              longhorn.io/component: instance-manager
    mutate:
      patchStrategicMerge:
        spec:
          containers:
          - (name): instance-manager
            resources:
              requests:
                memory: 4Gi
              limits:
                memory: 4Gi
```
- cpu 는 건드리지 않는다(Longhorn 이 넣은 2/2 유지).
- 노드에 4Gi request 가 더 잡히므로 allocatable 을 확인한다.
- Kyverno 웹훅이 내려가 있을 때 만들어진 파드는 128Mi 로 뜬다(failurePolicy 설정 참고).

### 코어까지 지정하고 싶다면
| 원하는 것 | 모드 | 메모리 limit | 코어 |
|---|---|---|---|
| 코어 번호를 내가 고른다 (예: 30·31) | cores=0 + `data-engine-cpu-mask: 0xC0000000` + `guaranteed-instance-manager-cpu` | 없음 (request 128Mi 만) | 정확히 지정. 단 kubelet 이 전용으로 빼 주지 않아 다른 파드와 공유 가능. `data-engine-cpu-isolation-enabled` 로 IRQ/RPS 만 피한다 |
| 코어를 전용으로 확보한다 | cores=N (kubelet static) | 128Mi 고정 → 위 Kyverno 로 덮음 | kubelet 이 고른다. 번호 지정 불가 |
두 가지를 동시에(번호 지정 + 전용) 하는 설정은 1.12.1 에 없다.

## 업스트림 이슈 조사 (2026-12-05, GitHub longhorn/longhorn)
| 이슈 | 상태 | 내용 |
|---|---|---|
| #13248 | closed, **v1.13.0 (1.12.1 백포트)** | `data-engine-number-of-cpu-cores` 자체의 출처. kubelet static CPU manager 와 함께 쓰라고 만든 기능. 코어는 kubelet 이 고른다 |
| **#13401** | **open, Backlog** | "static + number-of-cpu-cores 면 IM 메모리 limit 이 128 MiB 로 고정된다. 리빌드처럼 128 MiB 넘게 쓰는 작업을 막을 수 있다." 해결책 미정("limit 없이 CPU pinning 하는 방법이 있는지 검토"). 담당 마일스톤 없음 |
| #13202 | closed 2026-10-08 → #8332 로 통합 | `instance-manager-resource-limits` JSON 설정 제안(requests/limits cpu·memory). 구현 안 됨 |
| **#8332** | open, **v1.15.0 (2027-05 예정)** | Longhorn 구성요소 자원 제한 설정. LEP(#14393) 작성 단계. 1.14 에서 설계 확정, 1.15 구현 목표 |
| #13844 | open, v1.14.0 (2027-01) | 노드별 v2 자원 오버라이드(`Node.Spec.dataEngineResources.v2.cpuMask` 등). **cpuMask 는 numberOfCPUCores=0 일 때만** 쓰인다고 명시 — 핀 모드에서 코어 번호 지정은 여기서도 없음 |
| #6351 | open, v1.15.0 | IM 자원 request 전략 |
| #14035 | closed | 기본 cpu-mask 가 CPU 0 을 피하도록 변경 |

릴리스: v1.13.0(2026-09-29), v1.12.2(2026-11-09), v1.13.1 예정(2026-12-09), v1.14.0 예정(2027-01-22), v1.15.0 예정(2027-05-19).

결론: **1.12.2·1.13.x 로 올려도 128Mi limit 과 "코어 번호 지정 불가"는 그대로다.** 메모리 limit 설정은 빨라야 v1.15.0, 핀 모드의 코어 번호 지정은 계획 자체가 없다. 그때까지는 mutating 정책(Kyverno 등)이 유일한 선언적 방법이다.

### 이 결론의 근거 수준 (12-07 추가)

"mutating 정책이 유일하다"는 Longhorn 공식 문서에 나온 말이 아니다. 아래 근거를 놓고 소거해서 내린 결론이다.

| 주장 | 근거 | 수준 |
|---|---|---|
| 128Mi 는 코드 상수다 | longhorn-manager 소스 (근거 1) | 소스에서 직접 확인 |
| 바꾸는 설정이 없다 | 설정 목록에 메모리 관련은 hugepage 크기뿐 | 실측 |
| 업스트림도 문제로 본다 | #13401, #8332 | 이슈 트래커 (공식 문서 아님) |
| cores≠0 에서 LimitRange 로 못 덮는다 | limit 이 명시돼 기본값 주입 대상이 아님 | cores=0 만 실측(T4), cores≠0 은 추론 |
| Kyverno 로 고정된다 | 삭제·drain·설정 변경 뒤 2Gi | 실측 (Helm 판만) |
| mutating 정책이 유일한 선언적 방법이다 | 위 항목의 소거 | 추론 |

### Kubernetes 내장 기능만으로 되는가 (12-07 추가, 미실측)

Kyverno 없이 같은 일을 하는 내장 기능은 `MutatingAdmissionPolicy` 하나다. API 서버 안에서 CEL 로 생성 요청을 고친다. IM 메모리에 적용해 보지는 않았다.

| Kubernetes | feature gate `MutatingAdmissionPolicy` | 쓰려면 |
|---|---|---|
| 1.36 이상 | stable, 기본 켜짐 | 정책만 올린다 |
| 1.34 ~ 1.35 | beta, 기본 꺼짐 | API 서버에 feature gate 와 beta API 를 켜고 재시작 |
| 1.33 이하 | alpha | 운영에 쓰기 어렵다 |

출처: kubernetes/website `content/en/docs/reference/command-line-tools-reference/feature-gates/MutatingAdmissionPolicy.md` (2026-12-07 확인). 이 랩은 1.34.11 이라 API 서버 설정 변경이 필요한 구간이다.

나머지 내장 기능은 해당하지 않는다. LimitRange 는 cores=0 에서 limit 을 넣는 데만 쓰인다(T4). in-place resize 는 그 파드의 수명 동안만 유효하다(T1, T9-b). ResourceQuota 는 값을 바꾸지 않는다.

## 추가 — `cores=0` + 마스크 `0x60`(CPU 5·6) 재부착 시험 (12-05, 워커 8 vCPU)
전제: w1~w3 을 8 vCPU 로 올림(static CPU manager 노드는 vCPU 변경 뒤 `cpu_manager_state` 삭제 필요 — TROUBLESHOOTING P10). 볼륨 없음.

| 단계 | 결과 | 시간 |
|---|---|---|
| T1 `data-engine-cpu-mask: 0x60` 적용 | IM 3개 자동 재시작, `reactor_5@cpu5 reactor_6@cpu6`, Burstable, 메모리 limit 없음 | 48s |
| T2 w1 IM 파드 삭제 | 재생성, 같은 5·6번 | 11s |
| T3 w2 drain → uncordon | drain 32s, uncordon 뒤 IM running, 5·6번 | 15s |
| T4 w3 drain → 재부팅 → uncordon | hugepages 2Gi 유지(grubby+sysctl), IM running, 5·6번 | uncordon 뒤 70s (재부팅 전체 130s) |

결론: 마스크 모드에서는 삭제·드레인·재부팅 어느 경우에도 IM 이 설정한 코어(5·6)로 돌아온다. 설정의 정본이 Longhorn 설정(CR)이라 파드 재생성과 무관하다. 코어 전용 보장만 없다(다른 파드가 5·6 에 올 수 있음 → OS `isolcpus` 로 보완 가능, 미검증).

## 추가 — 모드별 cpuset 실측과 "다른 파드가 마스크 코어를 가져가는" 충돌 시험 (12-07, 워커 8 vCPU, 볼륨 없음)

질문: cores=0 으로 바꾸면 IM 컨테이너의 cpuset 이 넓어지는가, kubelet 은 마스크를 아는가, 모르면 무슨 일이 생기는가.
측정: `v2test/cpuset-snap.sh` (노드에서 읽기만 한다), 원본 로그 `v2test/results/cpuset-test.log`. Kyverno 정책이 켜진 채라 memory 는 2Gi 로 보인다.

### 1. 모드별 cpuset (w1~w3 세 대 모두 같은 값)

| | cores=2 | cores=0 + 마스크 `0x60` |
|---|---|---|
| QoS | Guaranteed (`cpu: 2` request=limit) | Burstable (`cpu: 375m` request 만) |
| `cpu_manager_state` | `entries: {<파드 UID>: {instance-manager: "1-2"}}`, `defaultCpuSet: 0,3-7` | entries 없음, `defaultCpuSet: 0-7` |
| 컨테이너 `cpuset.cpus.effective` | `1-2` | `0-7` |
| 리액터 스레드 | `reactor_1`@1, `reactor_2`@2 | `reactor_5`@5, `reactor_6`@6 |
| `dpdk-intr` 스레드 허용 범위 | `1` | `0-4,7` (cpuset 에서 리액터 코어를 뺀 나머지) |
| 같은 컨테이너의 다른 프로세스 | `1-2` | `0-7` |

- cores≠0 이면 Guaranteed 가 되고 kubelet 이 전용 코어를 `cpu_manager_state` 에 적는다. 그 코어는 공유 풀에서 빠진다.
- cores=0 이면 kubelet 에는 기록이 없다. cpuset 은 공유 풀 전체이고, 리액터만 SPDK 가 스스로 마스크 코어에 고정한다.
- SPDK 주 프로세스의 이름(comm)은 `spdk_tgt` 가 아니라 `reactor_N` 이다. `pgrep -x spdk_tgt` 로는 안 잡힌다(측정 스크립트가 처음에 이것 때문에 두 번 "없음" 을 냈다).

### 2. 충돌: 다른 Guaranteed 파드가 5·6 을 전용으로 가져갈 때 (cores=0 + `0x60`, w1)

`cpu: 6` 을 요청하는 Guaranteed 파드(`v2test/cpuset-taker.yaml`)를 w1 에 띄웠다. kubelet 은 이 파드에 `1-6` 을 줬다.

| 단계 | 결과 |
|---|---|
| 파드가 뜬 직후, IM 은 그대로 | 공유 풀 `0,7`. IM 의 cpuset 이 `0,7` 로 줄었다. `reactor_5` 는 CPU 7, `reactor_6` 은 CPU 0 에서 돈다. **IM 재시작 없음, restartCount 0, 경고 이벤트 없음** |
| 그 상태에서 IM 파드 삭제 → 재생성 | SPDK 가 `-c 0x60` 으로 시작하다 `EAL: Cannot set affinity` → `Failed to initialize DPDK`. InstanceManager CR 이 `starting` ↔ `error` 를 반복한다. 파드는 그동안 `1/1 Running` 으로 보이는 구간이 있다 |
| 코어를 가져간 파드 삭제 | 공유 풀 `0-7` 로 복귀. 다음 재시도에서 IM `running` (106초) |

즉 kubelet 은 마스크를 모르고, 마스크 코어를 다른 파드에게 내줄 수 있다. 이미 떠 있는 IM 은 조용히 다른 코어로 밀려나고(이름은 여전히 `reactor_5`), 그 뒤 재생성되는 IM 은 뜨지 못한다. 볼륨이 붙은 상태는 4절에서 봤다.

### 3. `reservedSystemCPUs` 에 마스크 코어를 넣으면 막히는가 (w1)

w1 의 `/var/lib/kubelet/config.yaml` 에 `reservedSystemCPUs: "0,5-6"` 을 넣고 `cpu_manager_state` 를 지운 뒤 kubelet 을 재시작했다.

- kubelet 로그: `Option --reserved-cpus is specified, it will overwrite the cpu setting in KubeReserved and SystemReserved` (systemReserved cpu 500m → 3), `Reserved CPUs not available for exclusive assignment reserved="0,5-6"`.
- 노드 allocatable CPU 7500m → 5. IM 의 cpu request 도 375m → 250m (allocatable 의 5%).
- `cpu: 4` Guaranteed 파드를 띄우니 `1-4` 를 받았다. 공유 풀 `0,5-7`. IM cpuset `0,5-7`, 리액터는 5·6 유지, `dpdk-intr` 는 `0,7`.
- 그 상태에서 IM 파드 삭제 → 재생성: 71초 뒤 `running`, 리액터 5·6, SPDK 초기화 오류 0줄.

막힌다. 대가는 allocatable CPU 감소이고, Burstable·BestEffort 파드는 여전히 5·6 에 올 수 있다(전용은 아니다). `strict-cpu-reservation` 옵션(1.35 부터 정식)은 예약 코어를 공유 풀에서도 빼므로 이 용도에는 켜면 안 된다(5절에서 실측).

시험 뒤 w1 의 kubelet 설정과 마스크(`0x3`)는 원래대로 되돌렸다.

### 4. 볼륨과 부하가 있는 상태에서 같은 충돌 (12-07, CNPG 3 인스턴스 + pgbench)

구성: cores=0 + 마스크 `0x60`, `pg-prod` 3 인스턴스(볼륨 3개, 3벌 복제, xfs), 프라이머리 pg-prod-1 은 w1. pgbench 는 cp2 에서 `-c 4 -j 2`. 실행 `v2test/cpuset-vol-run.sh`, 원본 로그 `v2test/results/cpuset-vol-test.log`.

| 시각(UTC) | 한 일 | 결과 |
|---|---|---|
| 01:04:39 | w1 에 `cpu: 6` Guaranteed 파드 | w1 IM cpuset `0,7`. `reactor_5` 는 CPU 0, `reactor_6` 은 CPU 7 로 밀려남. IM `running`, 볼륨 3개 `healthy`, pgbench 실패 0건 (2분 16초 관찰) |
| 01:07:06 | 그 상태에서 w1 IM 파드 삭제 | 20초 안에 pgbench 0 tps. 01:08:09 `PANIC: could not fdatasync file ...: Input/output error`. w1 에 붙어 있던 볼륨 `faulted`, 나머지 둘 `degraded`. CNPG 가 pg-prod-1 → pg-prod-2 로 failover |
| 01:07~01:11 | (관찰 4분 26초) | w1 IM 은 계속 `starting`. pg-prod-1 은 CrashLoopBackOff → `Init:0/1`. 인스턴스 2/3 |
| 01:11:32 | 코어를 가져간 파드 삭제 | 01:12:13 w1 IM `running` (41초). 01:14:42 볼륨 3개 `healthy` (3분 10초). 01:16:05 인스턴스 3/3 (4분 33초) |

- 리액터가 밀려난 것만으로는 이 부하에서 I/O 오류가 나지 않았다. 처리량 비교는 하지 못했다(기준 구간과 pgbench 실행 회차가 달라 수치를 나란히 놓을 수 없다).
- IM 이 재생성되는 순간부터가 장애다. 그 노드의 엔진과 복제본이 한꺼번에 사라지고, 코어가 돌아올 때까지 IM 이 뜨지 못한다. 평소의 IM 재시작(수십 초)과 달리 원인을 없애기 전에는 끝나지 않는다.
- 세 노드 모두 `hung_task` 0, Suspended dm 은 재구축 중 1초 표본 1개씩(01:13).
- pgbench 는 failover 뒤 01:08:19 의 재접속에서 출력 없이 멈춰 있었다. 파드를 다시 만들자 바로 돌았다. 그래서 failover 뒤 쓰기가 언제 재개됐는지는 이 로그로 말할 수 없다.

### 5. `strict-cpu-reservation` 을 켜면 (w1, 볼륨 부착 상태)

`reservedSystemCPUs: "0,5-6"` 에 `cpuManagerPolicyOptions: {strict-cpu-reservation: "true"}` 를 더했다.

- `cpu_manager_state` 의 `defaultCpuSet` 이 `1-4,7` 이 됐다. 예약 코어 0·5·6 이 공유 풀에서도 빠진다.
- IM cpuset `1-4,7`. `reactor_5` 는 CPU 1, `reactor_6` 은 CPU 4 로 밀려났다. 다른 파드 없이 kubelet 설정만으로 2절과 같은 상태가 된다.
- 설정을 되돌리고 kubelet 을 재시작하니 cpuset `0-7`, 리액터는 **다시 5·6** 으로 돌아왔다(IM 재시작 없이).

마스크 방식에서는 이 옵션을 켜면 안 된다는 것이 실측으로 확인됐다. IM 재생성까지는 해 보지 않았지만 cpuset 에 5·6 이 없으므로 2절처럼 실패할 조건이다.

시험 뒤 w1 의 kubelet 설정은 원래대로 되돌렸다. 마스크 `0x60`, pg-prod, pgbench 는 그대로 떠 있다.

## 추가 — Kyverno 로 128Mi 를 실제로 고정할 수 있는가 (12-05 실측, 네임스페이스 `longhorn`)
Longhorn 을 `longhorn-system` 에서 지우고 운영과 같은 네임스페이스 **`longhorn`** 으로 재설치(`longhorn_namespace`), Kyverno 1.20.0(차트 3.10.0)을 폐쇄망 미러로 설치(`kyverno.yml`). 정책은 `kyverno/role/templates/longhorn-im-resources.yaml.j2`.

### 먼저 걸린 것 — Kyverno 1.20 은 구형 ClusterPolicy 를 실행하지 않는다
차트 values `upgrade.acknowledgeLegacyPoliciesNotEnforced` 주석: *"As of 1.20, Kyverno no longer executes these legacy policy types (`ClusterPolicy`, `Policy`, …) even though their APIs remain available"*. 앞 절에 적어 둔 `kyverno.io/v1 ClusterPolicy` + `patchStrategicMerge` 예시는 **1.20 에서는 만들어지기만 하고 아무것도 안 한다.** 1.19 이하에서만 유효.
→ `policies.kyverno.io/v1 MutatingPolicy` (CEL, `patchType: ApplyConfiguration`) 로 작성. 규격은 차트 CRD(`kyverno-api/templates/crds/policies.kyverno.io_mutatingpolicies.yaml`)와 공식 문서(kyverno/website `policy-types/mutating-policy.mdx`)를 대조했다. 문서의 `patchStrategicMerge` 는 "not supported; convert to ApplyConfiguration or JSONPatch"(migration-to-cel.md 188행).

```yaml
apiVersion: policies.kyverno.io/v1
kind: MutatingPolicy
metadata: { name: longhorn-instance-manager-memory }
spec:
  failurePolicy: Ignore          # Kyverno 가 죽어도 IM 생성은 막지 않는다 (그때는 128Mi)
  evaluation: { admission: { enabled: true }, mutateExisting: { enabled: false } }
  matchConstraints:
    namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: longhorn } }
    objectSelector:    { matchLabels: { longhorn.io/component: instance-manager } }
    resourceRules: [ { apiGroups: [''], apiVersions: ['v1'], operations: ['CREATE'], resources: ['pods'] } ]
  mutations:
    - patchType: ApplyConfiguration
      applyConfiguration:
        expression: >
          Object{ spec: Object.spec{ containers: object.spec.containers
            .filter(c, c.name == "instance-manager")
            .map(c, Object.spec.containers{ name: c.name,
              resources: Object.spec.containers.resources{
                requests: {"memory": "2Gi"}, limits: {"memory": "2Gi"} } }) } }
```
ApplyConfiguration 은 server-side-apply 병합이라 `containers` 는 name 으로 합쳐지고, `requests/limits` 맵은 memory 만 바뀐다. 실측 결과 블록: `{"limits":{"hugepages-2Mi":"2Gi","memory":"2Gi"},"requests":{"cpu":"375m","hugepages-2Mi":"2Gi","memory":"2Gi"}}` — Longhorn 이 넣은 cpu·hugepages 는 그대로.
정책 status 에는 `Ready` 조건이 없다(`WebhookConfigured`, `RBACPermissionsGranted`, 종합은 `status.conditionStatus.ready`). `kubectl wait --for=condition=Ready` 는 2분 timeout 난다.

### 실측 (w1~w3 8 vCPU, kubelet static, 볼륨 없음)
| 단계 | 결과 | IM running 까지 |
|---|---|---|
| T0 정책 적용 직후 | 이미 떠 있던 IM 3개는 그대로 128Mi (admission 시점에만 바꾸므로 **한 번은 재생성해야** 한다) | — |
| T1 w1 IM 파드 삭제 | 재생성된 파드 `2Gi/2Gi`, cpu 375m·hugepages 유지 | 24s |
| T2 w2·w3 IM 삭제 | 둘 다 `2Gi/2Gi` | 31s / 0s |
| T3 w1 drain → uncordon | `2Gi/2Gi` | 15s |
| T4 danger-zone 설정 변경 (`cpu-mask` 0x3 → 0x60, longhorn-manager 가 IM 재생성) | 3개 모두 `2Gi/2Gi`, reactor cpu5·6 | 9s / 3s / 0s |
| T5 180초 방치 | creationTimestamp 변화 없음, IM `SettingSynced=True`. longhorn-manager 는 파드 spec 차이를 보지 않는다(재생성 루프 없음) | — |
| T6 Kyverno admission-controller 0 개로 → w1 IM 삭제 | `failurePolicy: Ignore` 대로 **생성은 되고 128Mi** 로 뜸. 다시 1 개로 → 삭제 → `2Gi/2Gi` | 81s / 112s |
| T7a `cores=2` (운영 조합) + 정책 2Gi/2Gi | **Guaranteed**, cpu 2/2, `cpu_manager_state` entries `instance-manager: 1-2`, reactor cpu1·2 (kubelet 이 전용 배정) | 95s |
| T7b 정책을 request 1Gi / limit 2Gi 로 | **Burstable** 로 떨어짐 → `cpu_manager_state` entries 비고 defaultCpuSet 0-7 → reactor cpu0·1 (공유 코어). Longhorn 은 경고 없이 running | 56s |

### 결론
1. **Kyverno 로 128Mi 는 고정된다.** 삭제·drain·설정 변경·어느 경로로 재생성돼도 2Gi 로 뜬다. 1.12.1 에서 선언적으로 고치는 유일한 방법이라는 앞 절 결론 그대로.
2. **운영(cores≠0, Guaranteed)에서는 memory request = limit 로 두어야 한다.** 다르면 QoS 가 Burstable 로 내려가 kubelet static 이 코어를 전용 배정하지 않고, SPDK 리액터가 0·1번 같은 공유 코어로 간다. Longhorn 은 이걸 알려 주지 않는다.
3. 정책을 올린 뒤 **IM 을 한 번 재생성**해야 한다(노드별 drain 또는 볼륨 없을 때 파드 삭제). `mutateExisting` 은 resources 에 못 쓴다(파드 resources 는 resize 서브리소스로만 바뀐다).
4. `failurePolicy` 는 **Ignore** 권장. Fail 이면 Kyverno 장애 = IM 못 뜸. Ignore 면 Kyverno 가 내려간 사이 만들어진 IM 만 128Mi (T6). 운영은 admission-controller 복제 3.
5. 2Gi 는 랩 값(8GB 노드, hugepages 2GiB 별도). 운영 값은 `kyverno_im_memory_request/limit`.
6. Kyverno 1.20 반입 목록: ghcr.io/kyverno/{kyverno,kyvernopre,background-controller,cleanup-controller,reports-controller,kyverno-cli,readiness-checker}:v1.20.0 + 차트 + install.yaml. 차트 기본 `reg.kyverno.io` 는 ghcr 캐시라 `global.image.registry: ghcr.io` 로 돌렸다. kubectl 판(install.yaml, `-e kyverno_install_method=kubectl`)은 반입·작성만 했고 **미검증** — 이미지 이름이 reg.kyverno.io 라 `upstream_registries` 에 추가하고 `registry-mirrors.yml` 로 노드에 반영해 두었다.

### 재현 명령
```bash
# 설치 (미러 반입 포함)
ansible-playbook cluster.yml --limit registry && ansible-playbook registry-mirrors.yml && ansible-playbook kyverno.yml
# 확인
kubectl -n longhorn get pods -l longhorn.io/component=instance-manager \
  -o custom-columns=NODE:.spec.nodeName,QOS:.status.qosClass,MEMREQ:.spec.containers[0].resources.requests.memory,MEMLIM:.spec.containers[0].resources.limits.memory
kubectl get mutatingpolicies.policies.kyverno.io -o jsonpath='{.items[*].status.conditionStatus.ready}'
```

## 추가 — 볼륨이 붙은 채로 CPU 설정을 바꾸기 (12-08, CNPG 3 인스턴스 + pgbench, 볼륨 3개 3벌 복제)

질문: 볼륨이 붙어 있을 때 `data-engine-cpu-mask`, `data-engine-number-of-cpu-cores` 를 바꾸면 적용되는가. 운영처럼 cores=2(리액터는 kubelet 이 고른 코어)에서 cores=0 + 마스크로 가려면 무엇을 해야 하는가.
스크립트 `v2test/mask-change-attached.sh`, `mask-im-recreate.sh`, `im-roll.sh`, `im-roll2.sh`. 원본 로그 `v2test/results/mask-change-attached.log`, `cores2-to-0-attached.log`.

### 1. 설정만 바꾸면

| 한 일 | 결과 |
|---|---|
| cores=0 에서 마스크 `0x60` → `0x18` | 거부 없이 받아들여짐, `status.applied: true`. 150초 동안 IM 3개 재시작 없음, `spdk_tgt -m 0x60`, 리액터 5·6 그대로. InstanceManager CR 의 `status.dataEngineStatus.v2.cpuMask` 도 `0x60`. 볼륨 healthy, pgbench 실패 0 |
| cores `0` → `2` (세 노드 kubelet static) | 받아들여짐, `applied: true`. 90초 동안 IM 은 Burstable, 리액터 그대로 |
| cores `2` → `0` | 받아들여짐, `applied: true`. 90초 동안 IM 은 Guaranteed, `-m 0x6`, 리액터 1·2 그대로 |

볼륨이 없을 때는 설정을 바꾸면 longhorn-manager 가 IM 을 바로 다시 만든다(앞 절 T1, 48초). 볼륨이 붙어 있으면 값만 저장되고 IM 은 그대로다. `applied: true` 는 실제 반영 여부를 말해 주지 않는다. 실제 값은 노드의 `spdk_tgt -m` 인자와 `ps -eLo psr,comm | grep reactor_` 로 본다.

### 2. drain 없이 IM 파드만 지우면 (w3, 마스크 `0x18` 대기 중)

| 경과 | 상태 |
|---|---|
| 0s | IM 파드 삭제 |
| 46s | IM `starting`, CR 의 cpuMask `0x18`, `spdk_tgt -m 0x18`, 리액터 3·4. 볼륨 셋 다 degraded(w3 에 붙어 있던 것은 한때 faulted/detaching), 인스턴스 2/3 |
| 88s | IM `running` |
| 171s | 인스턴스 3/3. pg-prod-3 은 파드가 새로 만들어졌다 |
| 255s | 볼륨 3개 healthy |

새 값은 재생성된 IM 에 들어간다. 대신 그 노드에 붙어 있던 볼륨은 엔진이 IM 과 함께 죽어 끊긴다. 재구축은 IM 이 running 이 된 뒤 3분 가까이 degraded 로 보이다가 한 번에 healthy 로 바뀌었다.

### 3. drain → uncordon 으로 돌리기

`kubectl drain --ignore-daemonsets --delete-emptydir-data --force` 는 PDB 재시도 뒤 IM 파드까지 내보낸다. **cordon 인 동안에는 IM 이 다시 뜨지 않는다**(CR 은 `error`). 처음 스크립트(`im-roll.sh`)는 이 상태에서 IM 을 기다리다 노드마다 500초를 그냥 보냈다. uncordon 하면 새 설정으로 뜬다.

| 바퀴 | 노드별 drain | uncordon 뒤 healthy + 3/3 | 뜬 IM |
|---|---|---|---|
| cores 0 → 2 | 60s / 28s / 54s | 217s / 220s / 211s | Guaranteed, cpu 2/2, `-m 0x6`, 리액터 1·2, `cpu_manager_state` 에 `instance-manager: 1-2` |
| cores 2 → 0 + `0x60` + `reservedSystemCPUs: "0,5-6"` | 36s / 44s / 43s | 207s / 207s / 206s | Burstable, `-m 0x60`, 리액터 5·6, `cpu_manager_state` entries 없음, allocatable cpu 5 |

두 번째 바퀴는 drain 구간에 kubelet 설정까지 같이 넣었다(`reservedSystemCPUs` 추가 → `cpu_manager_state` 삭제 → kubelet 재시작). kubelet 로그 `Reserved CPUs not available for exclusive assignment reserved="0,5-6"`. 노드당 전체 303~310초.

- pgbench 의 오류는 프라이머리가 있는 노드를 drain 할 때의 switchover 끊김뿐이다(`terminating connection due to administrator command`, 이어서 `Connection refused` 한 번). `Input/output error` 0건, PostgreSQL PANIC 0건, `hung_task` 0건.
- 2절과의 차이는 순서다. drain 이 파드를 먼저 옮기므로 엔진이 IM 과 같이 죽지 않고, 그 노드에서는 복제본 한 벌만 빠진다.
- 랩에는 IM 메모리를 2Gi 로 맞추는 Kyverno 정책이 켜져 있었다. cores=2 에서는 memory 2Gi/2Gi 로 Guaranteed 였다.

### 하지 않은 것
- 복제본 1벌 볼륨, RWX 볼륨, 재구축 중에 다음 노드로 넘어가는 경우.
- `reservedSystemCPUs` 없이 cores 2 → 0 만 하는 경우의 전용 코어 충돌은 앞의 "충돌 시험" 절에서 따로 봤다.
