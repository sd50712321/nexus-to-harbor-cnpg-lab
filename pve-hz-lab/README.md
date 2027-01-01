# Rocky Linux 10 랩: Longhorn V2 instance-manager 128Mi 와 굳은 dm 재현 시험

2026-12-04 ~ 12-07 에 한 실험의 정리입니다. [kubespray-cluster](../kubespray-cluster/) 의 Longhorn V2 시험은 맥북 위 Ubuntu 24.04(arm64) VM 에서 했는데, 실서버가 RHEL 계열이라 같은 계열의 x86_64 환경에서 다시 확인하려고 만든 랩입니다.

다룬 질문은 세 가지입니다.

1. Longhorn V2 instance-manager(IM) 파드의 메모리가 왜 자꾸 128Mi 로 돌아오는가, 고정할 방법이 있는가
2. 볼륨의 device-mapper 가 Suspended 로 남고 프로세스가 D 상태로 굳는 문제가 drain 이나 복제본 복구만으로 재현되는가
3. Ubuntu 용으로 만든 폐쇄망 kubeadm 구성을 Rocky Linux 10 으로 옮기면 무엇이 깨지는가

## 랩 구성

| 항목 | 값 |
|---|---|
| 호스트 | Proxmox VE 한 대 (12스레드, 메모리 125G), 다른 사용자와 공유 |
| 노드 | 레지스트리 1 + control plane 3 + 워커 5, 전부 Rocky Linux 10.2 (커널 6.12.0-264, x86_64) |
| Kubernetes | v1.34.11, kubeadm, containerd 2.4, kube-vip, Cilium 1.20.1 (kube-proxy 대체) |
| 폐쇄망 | 노드는 인터넷 경로 없음. 이미지·차트·rpm 은 레지스트리 VM 의 미러에서만 받음 |
| Longhorn | 1.12.1, V2 데이터 엔진만, 워커 3대 (8 vCPU / 8G, hugepage 2GiB, 블록 디스크 20G) |
| 그 밖 | Kyverno 1.20.0 (차트 3.10.0), CloudNativePG 1.30.1, PostgreSQL 16 |

수치는 이 랩 규모의 값입니다. 코드 경로에서 나오는 성질(128Mi 의 출처, QoS 와 CPU 배정의 관계, Kyverno 1.20 의 정책 종류)은 규모와 무관하게 유효하고, 시간과 횟수는 그렇지 않습니다.

## 실험 1: IM 메모리 128Mi

상세는 [LONGHORN-IM-128MI.md](LONGHORN-IM-128MI.md) 에 있습니다.

**결과**

- 128Mi 는 longhorn-manager 소스 코드의 상수입니다 (`controller/instance_manager_controller.go`, v1.12.1 기준 2121·2135 행). 바꾸는 설정이 없고, v1.13.0 과 master 도 같은 코드입니다.
- 기본 모드(`data-engine-number-of-cpu-cores` 0)에서는 request 128Mi 만 있고 limit 은 없습니다. 코어 수를 지정하면 limit 128Mi 까지 들어가고 파드가 Guaranteed 가 됩니다.
- IM 파드는 longhorn-manager 가 직접 만드는 파드라서, 파드에 손으로 넣은 값은 삭제나 drain 뒤 재생성될 때 사라집니다.
- 코어 수를 지정하면 `data-engine-cpu-mask` 는 무시되고 kubelet static CPU manager 가 코어를 고릅니다. 코어 번호 지정과 전용 배정을 함께 하는 설정은 1.12.1 에 없습니다.
- Kyverno 의 mutating 정책으로 생성 시점에 메모리를 덮어쓰면 고정됩니다. 파드 삭제, drain, 설정 변경에 따른 재생성 모두에서 2Gi 로 떴습니다.

**주의할 점**

- 코어 수 지정 모드에서는 memory request 와 limit 을 같은 값으로 넣어야 합니다. 다르면 QoS 가 Burstable 로 내려가 전용 코어 배정이 사라지고, SPDK 리액터가 공유 코어에서 돕니다. Longhorn 은 이것을 경고하지 않습니다.
- 정책을 올린 뒤 이미 떠 있는 IM 은 한 번 재생성해야 값이 바뀝니다.
- `failurePolicy: Ignore` 로 두면 Kyverno 가 내려가 있는 동안 만들어진 IM 은 128Mi 로 뜹니다. `Fail` 로 두면 그동안 IM 이 아예 못 뜹니다.
- 업스트림에서는 longhorn/longhorn #13401 이 이 문제를 다루고 있고 아직 열려 있습니다. 자원 제한 설정(#8332)은 v1.15.0 목표입니다.

정책과 설치 플레이북은 [kyverno/](kyverno/) 에 있습니다. Helm 판은 실측했고, kubectl 판(install.yaml)은 작성만 하고 검증하지 않았습니다.

## 실험 2: 굳은 dm 재현 시도

상세는 [V2-STUCK-DM-REPRO.md](V2-STUCK-DM-REPRO.md), 앞선 Ubuntu 랩 기록은 [V2-SUSPENDED-DM-TESTS.md](../kubespray-cluster/V2-SUSPENDED-DM-TESTS.md) 에 있습니다.

CNPG 3 인스턴스(볼륨 3벌 복제, xfs)에 pgbench 부하를 건 채 V2 노드를 차례로 drain 했습니다. 노드마다 1초 간격으로 Suspended dm 과 D 상태 프로세스를 기록했습니다.

| 조건 | drain 횟수 | 굳은 dm | dm 멈춤 최장 | hung task |
|---|---|---|---|---|
| IM 공유 코어 (cores 0) | 9 | 0 | 1초 | 0 |
| IM 전용 코어 (cores 2, Guaranteed) | 9 | 0 | 2초 | 0 |

**결과**

- 정상적인 drain 과 복제본 재구축만으로는 18번 중 한 번도 굳지 않았습니다. 복제본이 전부 healthy 로 돌아올 때까지 기다린 6번은 회복에 2~3분씩 걸렸습니다.
- IM 이 코어를 전용 배정받았는지는 결과에 차이를 만들지 않았습니다.
- OS 를 Rocky 10 으로 바꿔도 Ubuntu 랩과 결론이 같습니다. 그 랩에서 굳었던 조건은 dm 이 멈춰 있는 동안 spdk_tgt 가 죽거나 볼륨이 노드를 떠나는 경우였습니다.
- 마지막 healthy 복제본이 있는 노드는 Longhorn 의 PDB 가 drain 을 막았습니다 (기본 node-drain-policy).

**시험하지 못한 것**

- V2 노드가 3대뿐이라 drain 된 DB 인스턴스가 다른 노드로 옮겨 가지 않았습니다. 볼륨이 노드를 옮겨 다니는 경로는 보지 못했습니다.
- 스냅샷이나 백업이 재구축과 겹치는 경우, 노드 강제 재부팅, IM 강제 삭제는 넣지 않았습니다.
- Harbor 는 올리지 않고 DB 볼륨 경로만 봤습니다.

시험 스크립트와 원본 로그는 [v2test/](v2test/) 에 있습니다.

## 실험 3: 코어 지정 방식과 cpuset (12-07)

상세는 [LONGHORN-IM-128MI.md](LONGHORN-IM-128MI.md) 의 12-07 절에 있습니다. 볼륨 없이 IM 만 놓고 봤습니다.

| | 코어 수 2 | 코어 수 0 + 마스크 `0x60` |
|---|---|---|
| QoS | Guaranteed | Burstable |
| kubelet 의 기록 | IM 에 전용 코어 1-2 | 없음 |
| 컨테이너 cpuset | 1-2 | 0-7 (공유 풀 전체) |
| 리액터 스레드 | 1, 2 | 5, 6 |

**결과**

- 코어 수를 0 으로 두고 마스크를 쓰면 cpuset 은 공유 풀 전체로 넓어지고, 리액터만 SPDK 가 스스로 마스크 코어에 고정합니다. kubelet 은 마스크를 모릅니다.
- 그래서 다른 Guaranteed 파드가 마스크 코어를 전용으로 받을 수 있습니다. 그 순간 이미 떠 있던 IM 은 재시작이나 경고 없이 리액터가 다른 코어로 밀려났습니다. 그 뒤 재생성된 IM 은 `EAL: Cannot set affinity` 로 SPDK 초기화에 실패했습니다.
- kubelet 의 `reservedSystemCPUs` 에 마스크 코어를 넣으면 막힙니다. 전용 배정에서 그 코어가 빠지고, IM 은 재생성돼도 마스크 코어에서 떴습니다. 대신 노드의 allocatable CPU 가 줄고, Burstable 파드는 여전히 그 코어에 올 수 있습니다.

- 볼륨과 DB 부하가 있는 상태에서도 같았습니다. 리액터가 밀려난 것만으로는 I/O 오류가 없었지만, 그 노드의 IM 이 재생성되자 20초 안에 쓰기가 멈추고 PostgreSQL 이 `fdatasync` I/O 오류로 죽었습니다. 볼륨 하나가 faulted 가 되고 CNPG 가 failover 했습니다. 코어를 돌려주기 전 4분 넘게 IM 은 뜨지 못했고, 돌려준 뒤 볼륨이 전부 healthy 가 되기까지 3분 10초 걸렸습니다.
- `strict-cpu-reservation` 을 켜면 예약 코어가 공유 풀에서도 빠져, 다른 파드 없이도 리액터가 마스크 코어에서 밀려났습니다. 마스크 방식에서는 켜면 안 됩니다.

**시험하지 못한 것**

- 리액터가 밀려났을 때의 처리량 변화 (기준 구간과 나란히 놓을 수 있는 측정이 없음)
- failover 뒤 쓰기가 재개된 시각 (부하 도구가 재접속에서 멈춰 있었음)

## 실험 4: 워커 노드 떼기와 초기화 (12-07)

상세는 [NODE-DECOMMISSION.md](NODE-DECOMMISSION.md) 에 있습니다. DB 부하가 도는 상태에서 워커 두 대를 차례로 떼어 초기화하고 다시 붙였습니다.

순서는 Longhorn 복제본 이전 → drain → `kubectl delete node` → 노드 안 정리 스크립트 → 재부팅 → 확인 스크립트입니다.

**결과**

- `kubeadm reset` 만 하면 확인 항목 32개가 남습니다. 정리 스크립트와 재부팅을 거치면 0 이 됩니다.
- 남는 Longhorn 노드 수가 복제본 수보다 적으면 복제본 이전이 끝나지 않습니다. 볼륨은 healthy 로 보이고 `ReplicaSchedulingFailure` 조건만 찍힙니다.
- `wipefs` 는 SPDK blobstore 가 든 V2 디스크를 지우지 못합니다. `blkdiscard` 나 `dd` 를 씁니다.
- iscsi·nvme-cli 패키지를 지워도 initramfs 를 다시 만들기 전에는 재부팅 때마다 `iscsi_tcp`, `nvme_tcp` 모듈이 올라옵니다.
- 초기화한 노드를 다시 붙이면 Longhorn 이 새 노드로 등록하고 복제본을 정상으로 받습니다.

**시험하지 못한 것**: 쿠버네티스 흔적만 지우는 단계(`LEVEL=k8s`), 디스크를 지우지 않고 다시 붙이는 경우, Kubespray 의 `remove-node.yml`.

## 시행착오

[TROUBLESHOOTING.md](TROUBLESHOOTING.md) 에 증상, 좁힌 과정, 원인, 조치 순서로 12건을 적었습니다. 클러스터가 뜨기까지 플레이북을 8번 돌렸습니다. 다른 곳에서도 그대로 걸릴 만한 것만 추리면 이렇습니다.

| 번호 | 증상 | 원인 |
|---|---|---|
| P1 | `sudo helm` 이 command not found | Rocky 의 sudo `secure_path` 에 `/usr/local/bin` 이 없음 |
| P4 | `modprobe br_netfilter` 실패 | GenericCloud 이미지에 `kernel-modules` 패키지가 없음 |
| P5 | `kubeadm init` timeout, `pause:3.10.2 not found` | containerd 2.x 는 자기 설정의 sandbox 이미지를 쓰고, 그 기본값이 kubeadm 반입 목록과 다름 |
| P6 | Cilium ImagePullBackOff, 다이제스트 not found | 차트가 매니페스트 리스트 다이제스트로 고정하는데 미러에 단일 아키텍처만 복사함 |
| P7 | Longhorn 설치 15분 timeout | 차트의 `restrictInternalTraffic` 기본값이 NetworkPolicy 를 만들고 Cilium 에서 프로브가 막힘 |
| P8 | 파드에서 다른 노드의 API 서버로 timeout | iptables 확장 모듈이 `kernel-modules-extra` 에 있어 Cilium 이 마스커레이드 규칙을 못 넣음 |
| P10 | vCPU 를 늘린 뒤 노드 NotReady | kubelet static CPU manager 가 옛 `cpu_manager_state` 와 달라 기동을 거부함 |
| P11 | Kyverno 정책을 올려도 파드가 안 바뀜 | 1.20 부터 `kyverno.io/v1 ClusterPolicy` 는 실행되지 않음. `policies.kyverno.io/v1 MutatingPolicy` 로 써야 함 |
| P13 | 초기화한 노드에서 재부팅 뒤 `nvme_tcp`·`iscsi_tcp` 가 다시 올라옴 | iscsi·nvme-cli 가 있을 때 만들어진 initramfs 에 dracut 의 `iscsi`·`nvmf` 모듈이 들어 있음 |
| P14 | Longhorn eviction 을 걸어도 복제본이 안 움직임 | 남는 노드 수가 복제본 수보다 적어 새 복제본을 둘 곳이 없음 |

P8 은 RHEL 10 계열에 Cilium 이나 kube-proxy 를 올릴 때 누구나 만나는 문제입니다. `cilium-health` 가 전부 정상으로 나와도 파드에서 노드 IP 로 가는 경로는 따로 확인해야 합니다.

## 파일

| 경로 | 내용 |
|---|---|
| [LONGHORN-IM-128MI.md](LONGHORN-IM-128MI.md) | 128Mi 의 출처, 모드별 실측, Kyverno 실측, 업스트림 이슈, 결론의 근거 수준, cpuset 충돌 시험 |
| [V2-STUCK-DM-REPRO.md](V2-STUCK-DM-REPRO.md) | drain 순환 시험 2회의 구성과 결과 |
| [NODE-DECOMMISSION.md](NODE-DECOMMISSION.md) | 워커 노드를 떼어 내고 초기화하는 절차와 실측 |
| [NODE-RESET-TWO-WAYS.md](NODE-RESET-TWO-WAYS.md) | 데이터를 버리고 떼는 경우의 초기화를 재부팅하는 길과 안 하는 길로 나눠 실측 (12-15) |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | 시행착오 P1~P14 |
| [scripts/](scripts/) | 노드 정리 스크립트(`node-decommission.sh`)와 확인 스크립트(`node-decommission-verify.sh`), 패키지를 남기는 초기화(`node-reset.sh`), BPF 잔여 확인(`bpf-ls.py`) |
| [kyverno/](kyverno/) | Kyverno 설치 플레이북과 IM 메모리 정책 템플릿 (Ansible 역할, 변수는 랩의 group_vars 에 있어 단독으로는 돌지 않음) |
| [v2test/](v2test/) | StorageClass, CNPG Cluster, pgbench, 감시·drain 스크립트, cpuset 측정 스크립트(`cpuset-snap.sh`, `lh-set.sh`, `cpuset-taker.yaml`), 결과 로그 |

문서 안의 `cluster.yml`, `longhorn.yml`, `roles/...` 같은 경로는 랩의 Ansible 트리를 가리키며, 이 저장소에는 올리지 않았습니다.
