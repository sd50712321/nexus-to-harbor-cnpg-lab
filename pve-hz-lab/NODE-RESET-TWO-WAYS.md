# Longhorn 이 있던 워커를 떼어 다른 클러스터에 붙이기: 재부팅하는 길과 안 하는 길

2026-12-15, hz-lab 에서 w3 는 재부팅하는 길로, w2 는 재부팅하지 않는 길로 실제로 초기화하고 다시 붙여 보며 적었다.

- 환경: Rocky Linux 10.2, kubeadm 1.34.11, containerd 2.4, Cilium 1.20.1, Longhorn 1.12.1 (V2 데이터 엔진, 블록 디스크)
- 상태: PostgreSQL(CNPG) 3 인스턴스 + pgbench 가 도는 중. 볼륨 3개, 복제본 3벌이 워커 3대에 하나씩
- 전제: **그 노드의 데이터는 버린다.** 복제본을 미리 옮기지 않고 바로 뗀다
- 초기화 수준: 패키지(kubelet, containerd, iscsi, nvme-cli)와 `/etc/containerd` 는 남긴다. 같은 방식으로 설치하는 다른 클러스터에 바로 붙이는 경우다
- 스크립트: `scripts/node-reset.sh`, `scripts/node-decommission-verify.sh`, `scripts/bpf-ls.py`
- 원본 로그: `v2test/results/node-reset-reboot.log`, `v2test/results/node-reset-live.log`

복제본을 먼저 옮기고 떼는 절차, 패키지와 OS 설정까지 되돌리는 절차는 [NODE-DECOMMISSION.md](NODE-DECOMMISSION.md) 에 있다.

## 결론

- **재부팅 없이도 된다.** 두 길 모두 확인 스크립트에서 흔적이 0 또는 1개였고, 다시 붙인 뒤 노드 Ready, Cilium 정상, Longhorn 볼륨 3개 healthy, DB 3/3 까지 갔다.
- **그래도 재부팅하는 길을 권한다.** 재부팅 없이 지우려면 CNI 가 커널에 남긴 것(인터페이스, ip rule, iptables, BPF)을 종류별로 알고 하나씩 지워야 한다. 스크립트의 그 부분은 Cilium 용이고 다른 CNI 면 목록이 달라진다. 재부팅은 38초였고 CNI 가 무엇이든 같은 결과를 낸다.
- **어느 길이든 원래 클러스터의 Longhorn 을 먼저 정리해야 한다.** 복제본을 옮기지 않고 떼면 Longhorn 노드 객체와 그 노드의 복제본 객체가 남는다. 이것이 두 번의 시험에서 유일하게 손이 많이 간 부분이다.

| | 재부팅하는 길 (w3) | 재부팅하지 않는 길 (w2) |
|---|---|---|
| 노드 안 소요 시간 | pre 49초 + 재부팅 38초 + post 12초 | 65초 |
| 그중 `kubeadm reset` | 44초 | 52초 |
| 끝난 뒤 남은 흔적 | 0 | 1 (이미 부팅된 커널의 `/proc/cmdline`) |
| 스크립트가 CNI 종류를 알아야 하나 | 아니다 | 그렇다 (Cilium 용으로 작성) |
| 다시 붙이기 | 성공 (1차는 스크립트 결함으로 실패, 아래) | 성공 |

## 공통: 원래 클러스터 쪽 (복제본을 옮기지 않고 뗄 때)

```bash
kubectl drain <노드> --ignore-daemonsets --delete-emptydir-data --timeout=600s
kubectl delete node <노드>

# 그 노드의 Longhorn 복제본 객체 삭제
for r in $(kubectl -n longhorn get replicas.longhorn.io \
    -o jsonpath='{range .items[?(@.spec.nodeID=="<노드>")]}{.metadata.name}{"\n"}{end}'); do
  kubectl -n longhorn delete replicas.longhorn.io "$r" --wait=false
done

# 스케줄을 끄면 Longhorn 이 노드 객체를 스스로 지운다
kubectl -n longhorn patch nodes.longhorn.io <노드> --type merge -p '{"spec":{"allowScheduling":false}}'
kubectl -n longhorn get nodes.longhorn.io
```

랩 실측:

- drain 은 28초, 38초. instance-manager 가 PDB 에 4~5번 걸린 뒤 빠졌다. 그 노드에 붙어 있던 볼륨의 DB 파드는 다른 노드에 자리가 없어 Pending 이 됐다 (required anti-affinity).
- 노드 삭제 직후 볼륨 2개는 degraded, 그 노드에 붙어 있던 1개는 detached/unknown 이 됐다. 남은 두 노드의 복제본으로 서비스는 계속됐다.
- Longhorn 노드 객체는 저절로 없어지지 않는다. 직접 지우려 하면 두 번 거부된다.
  - `could not delete node w2 ... and 1 replica, 0 engine running on it` → 복제본 객체를 먼저 지운다
  - `could not delete node w2 ... node schedulable true, and 0 replica` → `allowScheduling: false` 로 바꾼다
- `allowScheduling: false` 로 바꾸자 3초 안에 노드 객체가 사라졌다.

**이 정리를 건너뛰면 생기는 일** (w3 에서 건너뛰고 같은 클러스터에 다시 붙여 확인했다):

1. Longhorn 노드 객체에 지운 디스크의 UUID 가 남는다. 다시 붙은 노드의 디스크는 `NoDiskInfo: disk is not in ready state, current state: error` 로 10분 넘게 준비되지 않았다.
2. 옛 복제본 3개가 `stopped` 로 남아 볼륨이 재구축을 시작하지 않았다.
3. 뒤늦게 복제본을 지우자 2개는 지워졌고, 1개는 `cannot find disk name for replica` 를 30초마다 반복하며 삭제 중에 멈췄다. finalizer 를 떼어 내자 103초 뒤 볼륨 3개가 healthy 가 됐다.

다른 클러스터로 보내는 경우에는 1번이 받는 쪽에서 일어나지 않는다 (받는 쪽 Longhorn 은 이 노드를 처음 본다). 대신 원래 클러스터에 죽은 노드와 `stopped` 복제본이 계속 남고, 볼륨은 그 복제본을 유효한 것으로 세어 복제본을 다시 채우지 않는다.

## 재부팅하는 길

```bash
# 노드 안, root
node-reset.sh pre
reboot
# 올라온 뒤. uptime -s 로 실제로 재부팅됐는지 본다
WIPE_DISK=/dev/disk/by-id/<Longhorn 디스크> node-reset.sh post
DISK=/dev/disk/by-id/<Longhorn 디스크> node-decommission-verify.sh
```

| 단계 | 하는 일 | 남은 흔적 |
|---|---|---|
| 시작 전 | | 31 |
| pre | `kubeadm reset`, kubelet·containerd 끄기(disable), hugepage sysctl 파일·커널 인자·`modules-load.d`·iscsid 끄기 | 24 |
| 재부팅 | 프로세스, 마운트, dm, NVMe-oF 세션, 인터페이스, ip rule, iptables, BPF, hugepage, 모듈이 한 번에 사라짐 | 9 (파일 8 + 디스크) |
| post | 파일 삭제, containerd 저장소 비우기, 디스크 머리 지우기 | 0 |

pre 가 하는 일은 두 가지뿐이다. 서비스를 꺼서 부팅 뒤에 되살아나지 않게 하고, 부팅 때 다시 적용되는 설정 파일을 지운다. 살아 있는 것을 끊는 일은 재부팅에 맡기고, 파일과 디스크는 아무것도 잡고 있지 않은 재부팅 뒤에 지운다.

**재부팅하면서 디스크 이름이 바뀌었다.** w3 에서 재부팅 전에는 Longhorn 디스크가 `sda`, OS 디스크가 `sdb` 였고 재부팅 뒤에는 반대가 됐다. `/dev/disk/by-id/...` 로 지정했기 때문에 맞는 디스크가 지워졌다. `/dev/sdX` 로 적어 두었다면 OS 디스크를 가리켰을 것이다 (스크립트는 OS 디스크, 마운트된 디스크, 파일시스템 서명이 있는 디스크면 멈춘다).

## 재부팅하지 않는 길

```bash
WIPE_DISK=/dev/disk/by-id/<Longhorn 디스크> node-reset.sh live
DISK=/dev/disk/by-id/<Longhorn 디스크> node-decommission-verify.sh
```

재부팅이 해 주던 일을 이 순서로 손으로 한다. 앞 단계가 잡고 있는 것을 뒤 단계가 지우기 때문에 순서를 바꾸면 안 된다.

| 순서 | 하는 일 | 명령 |
|---|---|---|
| 1 | shim 과 파드 프로세스 | `pkill -9 -f containerd-shim`, 이어서 cgroup 이 `kubepods` 인 프로세스를 kill |
| 2 | 스토리지 | kubelet·longhorn 마운트 해제, `dmsetup remove`, `nvme disconnect-all`, `iscsiadm --logoutall` |
| 3 | 네트워크 | `ip link delete` (`cilium_*`, `lxc*`), cni netns 삭제, 추가 ip rule 과 테이블 2004·2005, iptables 의 `CILIUM`·`KUBE` 체인 |
| 4 | BPF | `/run/cilium/cgroupv2` 마운트 해제, `tc qdisc del clsact`, `/sys/fs/bpf/cilium`·`tc` 삭제 |
| 5 | hugepage, 모듈 | `sysctl -w vm.nr_hugepages=0`, `modprobe -r nvme_tcp iscsi_tcp vfio_pci uio_pci_generic` |
| 6 | 파일, 디스크 | 재부팅하는 길의 post 와 같음 |

랩 실측 (w2):

- 시작 전 28 항목 → live 뒤 1 항목. 남은 것은 `/proc/cmdline` 의 `hugepagesz=2M hugepages=1024` 다. 이미 부팅된 커널의 기록이라 재부팅 전에는 바뀌지 않는다. 부트로더 설정에서는 지웠고 실제 hugepage 는 0 이라 동작에는 영향이 없다.
- BPF: Cilium 프로그램 89개, 맵 50개, 링크 22개(cgroup 11, tcx 10, xdp 1)가 전부 0 이 됐다. Cilium 1.20 은 프로그램을 링크로 붙이고 그 링크를 `/sys/fs/bpf/cilium` 에 핀으로 두기 때문에, 핀 디렉터리를 지우는 것으로 인터페이스와 cgroup 에서 떨어졌다. `bpftool cgroup detach` 는 필요하지 않았다.
- 모듈: `nvme_tcp`, `nvme_fabrics`, `iscsi_tcp`, `uio_pci_generic`, `vfio_pci` 가 내려갔다.
- 3~5번 단계는 합쳐서 1초가 안 걸렸다.

확인 스크립트가 보지 않지만 재부팅 전까지 남는 것:

| 남는 것 | 영향 |
|---|---|
| `ip rule` 의 `local` 테이블이 0번이 아니라 100번에 있음 (Cilium 이 옮긴 것) | 없음. 재부팅하면 0번으로 돌아오고, Cilium 을 다시 올리면 다시 100번으로 간다 |
| 실행 중인 sysctl (`rp_filter=0` 등 Cilium 이 바꾼 값) | 설정 파일은 지웠으므로 재부팅하면 원래 값. 다른 CNI 를 올릴 때는 그 CNI 가 다시 맞춘다 |
| `vxlan`, `geneve`, `dm_crypt`, `nvme_core`, `vfio` 모듈 | 없음. 쓰는 곳이 없는 채로 올라가 있다 |

**1번 단계는 이번 시험에서 할 일이 없었다.** 두 노드 모두 `kubeadm reset` 이 컨테이너를 전부 내려서 shim 과 고아 프로세스가 0 이었다. 12-07 시험에서는 `kubeadm reset` 이 Longhorn 파드 3개를 남겼다 (`failed to stop running pod ... DeadlineExceeded`). 그 경우에 1번 단계가 제대로 치우는지는 이번에 확인되지 않았다.

## 다시 붙여서 확인

초기화한 노드를 랩의 Ansible 플레이북으로 같은 클러스터에 다시 붙였다 (노드 준비 → `kubeadm join` → Longhorn 노드 준비).

| | w3 (재부팅) | w2 (재부팅 안 함) |
|---|---|---|
| 조인 | 131초 (2차) | 142초 |
| 노드 Ready, Cilium 파드 정상 | 예 | 예 |
| Longhorn 디스크 | 옛 노드 객체 때문에 error. 손으로 정리 후 새 UUID | 새 노드로 등록, 새 UUID, 손댄 것 없음 |
| 볼륨 3개 healthy, DB 3/3 | 정리 후 도달 | 조인 뒤 361초 |

w3 와 w2 의 차이는 초기화 방식이 아니라 원래 클러스터의 Longhorn 을 먼저 정리했는지다. w2 는 위 "공통" 절의 순서대로 했다.

**조인 1차 실패 (스크립트 결함).** w3 의 첫 조인이 `Destination directory /etc/kubernetes does not exist` 로 멈췄다. `/etc/kubernetes` 와 `/var/lib/kubelet` 은 kubelet rpm 이 소유한 디렉터리라, 패키지를 남기는 초기화에서 디렉터리째 지우면 다시 만들어 줄 것이 없다. 스크립트를 "지우고 빈 디렉터리를 다시 만든다" 로 고쳤고, w2 는 고친 스크립트로 한 번에 붙었다.

## 받는 클러스터에 맞춰 바꿀 것

| 상황 | 바꿀 것 |
|---|---|
| 받는 쪽도 Longhorn V2 를 쓴다 | `KEEP_V2=1` 로 hugepage·모듈 설정을 남긴다 (이 옵션은 랩에서 돌려 보지 않았다) |
| containerd 저장소가 기본 경로가 아니다 | 스크립트가 `/etc/containerd/config.toml` 의 `root` 값을 읽는다. 값이 없으면 `/var/lib/containerd` |
| Longhorn 디스크가 여러 개다 | `WIPE_DISK` 는 하나만 받는다. 디스크마다 `post` 를 다시 돌리거나 직접 지운다 |
| `/etc/hosts` 에 옛 클러스터 노드가 적혀 있다 | 스크립트는 건드리지 않는다. 랩의 플레이북은 조인할 때 hosts 를 다시 쓴다 |
| CNI 가 Cilium 이 아니다 | 재부팅하는 길은 그대로 쓸 수 있다. 재부팅하지 않는 길은 3·4번 단계를 그 CNI 에 맞게 고쳐야 한다 |

## 랩에서 하지 않은 것

- **다른 클러스터에 붙이기.** 두 노드 모두 원래 클러스터에 다시 붙였다. 받는 쪽의 인증서, Pod 대역, 레지스트리 주소가 다른 경우는 확인하지 않았다.
- Kubespray 의 `remove-node.yml`, `reset.yml` 과 함께 쓰는 경우
- `kubeadm reset` 이 컨테이너를 남긴 상태에서의 재부팅하지 않는 길
- V1 볼륨(`/var/lib/longhorn/replicas`)이 있는 노드, 디스크가 여러 개인 노드
- 복제본이 한 벌뿐인 볼륨이 있는 상태에서 떼기 (이 절차로 떼면 그 볼륨의 데이터는 없어진다)
- BPF 확인에 `bpftool` 을 쓰지 못했다 (폐쇄망 저장소에 패키지가 없었다). 대신 bpf(2) 로 프로그램·맵·링크를 세는 `bpf-ls.py` 를 썼다. cgroup 에 어떤 프로그램이 붙어 있는지는 직접 보지 못했고, 링크 수가 0 이 된 것으로 판단했다.
