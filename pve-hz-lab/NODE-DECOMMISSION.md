# 워커 노드를 떼어 내고 초기화하기 (Longhorn V2 흔적 포함)

2026-12-07, hz-lab 에서 w3 와 w2 를 실제로 떼어 내고 초기화한 뒤 다시 붙여 보며 적었다.

- 환경: Rocky 10, kubeadm 1.34.11, containerd 2.4.2, Cilium, Longhorn 1.12.1 (V2 데이터 엔진, 블록 디스크)
- 부하: PostgreSQL(CNPG) 3 인스턴스 + pgbench 가 도는 상태에서 진행
- 원본 로그: `v2test/results/node-remove-test.log`
- 스크립트: `scripts/node-decommission.sh`, `scripts/node-decommission-verify.sh`

실서버는 설치 방식(Kubespray 로 추정)과 hugepage 설정 방법이 랩과 다를 수 있다. 다른 부분은 마지막 절에 모았다.

## 어디까지 되돌리나

노드가 어디로 가는지에 따라 세 단계로 나뉜다.

| 단계 | 언제 | 하는 일 |
|---|---|---|
| 1. 쿠버네티스 흔적만 | 같은 구성의 다른 클러스터에 바로 붙일 때 | `kubeadm reset`, CNI·Cilium 파일, Longhorn 디렉터리와 디스크, 컨테이너 이미지 |
| 2. OS 설정까지 | 다른 용도로 넘기거나, 구성이 다른 클러스터에 붙일 때 | 1 + hugepage, 커널 모듈, sysctl, 패키지, SELinux, swap, initramfs |
| 3. OS 재설치 | 다른 팀·다른 보안 영역으로 넘길 때 | 이미지부터 다시. 데이터 디스크는 따로 지운다 |

Longhorn 흔적과 hugepage 까지 없애야 한다면 2단계다. 스크립트의 `LEVEL=os` 가 2단계, `LEVEL=k8s` 가 1단계다.
랩에서 실제로 돌린 것은 `LEVEL=os` 뿐이다.

## 순서 요약

```
[클러스터 쪽]  ① Longhorn 스케줄 끄기 + 복제본 이전 요청
              ② 그 노드의 복제본이 0 이 될 때까지 대기
              ③ cordon + drain
              ④ kubectl delete node
[노드 안]      ⑤ node-decommission.sh  (kubeadm reset 포함)
              ⑥ 재부팅
              ⑦ node-decommission-verify.sh
```

①~④ 순서는 Longhorn 공식 문서의 "Removing a Node" 와 같다
(longhorn.io/docs/1.12.1/maintenance/maintenance: 스케줄 끄기 → 복제본 이전 → 볼륨 분리 → `kubectl delete node`).

두 대를 뗄 때는 **한 대씩** 한다. ②가 끝나 볼륨이 전부 healthy 인 것을 본 뒤 다음 노드로 간다.

## 시작 전에 확인할 것

```bash
# 떼어 낼 노드에 복제본이 몇 개 있고, 옮겨 갈 자리가 있는가
kubectl -n longhorn get replicas.longhorn.io -o custom-columns=NODE:.spec.nodeID --no-headers | sort | uniq -c
kubectl -n longhorn get nodes.longhorn.io
kubectl -n longhorn get volumes.longhorn.io -o custom-columns=N:.metadata.name,R:.status.robustness,NR:.spec.numberOfReplicas

# 그 노드에서만 뜰 수 있는 파드가 있는가 (nodeSelector, required anti-affinity, PDB)
kubectl get pods -A -o wide --field-selector spec.nodeName=<노드>
kubectl get pdb -A
```

**남는 Longhorn 노드 수가 복제본 수보다 적으면 ②가 끝나지 않는다.** 랩에서 워커 3대에 복제본 3벌인 상태로
w3 를 빼려 하니 2분 동안 아무것도 움직이지 않았고, 볼륨에는 이 조건만 찍혔다. 볼륨은 healthy 로 보여서 놓치기 쉽다.

```
type: Scheduled  status: False  reason: ReplicaSchedulingFailure
message: precheck new replica failed: disks are unavailable
```

이때는 복제본 수를 낮추거나 노드를 먼저 늘린다. 랩에서는 볼륨의 `numberOfReplicas` 를 3 → 2 로 낮추자
16초 안에 w3 의 복제본 3개가 지워졌다 (이전 요청이 걸린 복제본이 지워지는 쪽으로 골라졌다).

## 클러스터 쪽 절차

### ① 스케줄 끄기 + 복제본 이전 요청

```bash
kubectl -n longhorn patch nodes.longhorn.io <노드> --type merge \
  -p '{"spec":{"allowScheduling":false,"evictionRequested":true}}'
```

### ② 복제본이 0 이 될 때까지 대기

```bash
watch 'kubectl -n longhorn get replicas.longhorn.io -o custom-columns=NODE:.spec.nodeID,S:.status.currentState --no-headers | sort | uniq -c;
       kubectl -n longhorn get volumes.longhorn.io -o custom-columns=N:.metadata.name,R:.status.robustness --no-headers'
```

랩 실측 (w2, 2Gi 볼륨 2개, 옮겨 갈 노드 w3 가 있는 상태): 52초에 새 복제본이 w3 에 뜨기 시작했고
167초에 w2 의 복제본이 0 이 됐다. 그동안 볼륨은 계속 healthy 였다. 시간은 볼륨 크기와 개수에 비례한다.

### ③ cordon + drain

```bash
kubectl drain <노드> --ignore-daemonsets --delete-emptydir-data --timeout=600s
```

- 처음 몇 번은 instance-manager 가 PDB 에 걸려 재시도한다. 볼륨이 다른 노드로 옮겨 붙으면 풀린다. 랩에서 29초, 40초.
- DB 프라이머리가 이 노드에 있으면 drain 중에 failover 가 일어난다 (CNPG 는 두 번 모두 자동으로 넘겼다).
  쓰기가 잠깐 끊기니 미리 switchover 해 두는 편이 낫다.
- **노드 수가 줄어 갈 곳이 없는 파드는 Pending 으로 남는다.** 랩의 DB 는 required anti-affinity 라 3번째 인스턴스가
  Pending 이 됐다. `instances` 를 2 로 줄이는 것만으로는 Pending 파드가 정리되지 않아서 그 인스턴스의 PVC 와 파드를 직접 지웠다.

### ④ 노드 객체 삭제

```bash
kubectl delete node <노드>
```

랩에서 삭제 뒤 확인한 것:

| 대상 | 결과 |
|---|---|
| Longhorn 노드 CR (`nodes.longhorn.io`) | 15초 안에 자동 삭제 |
| instance-manager CR, 그 노드의 PDB | 자동 삭제 |
| CiliumNode, CSINode, node lease | 자동 삭제 |
| 그 노드의 데몬셋 파드 | 약 1분 안에 삭제 |
| orphan CR, 노드 이름이 든 CSR | 없음 |

클러스터 쪽에 손으로 지울 것은 남지 않았다.

노드 객체를 지운 뒤 초기화 전에 노드를 재부팅하거나 kubelet 을 재시작하면 노드가 다시 등록된다고 알려져 있다
(kubelet 인증서가 노드에 남아 있어서). 이 부분은 랩에서 재현해 보지 않았다. ④ 다음에는 바로 ⑤로 간다.

## 노드 안 절차

### ⑤ 정리 스크립트

```bash
# 2단계 (OS 설정까지) + Longhorn 블록 디스크 지우기
sudo LEVEL=os WIPE_DISK=/dev/disk/by-id/<Longhorn 디스크> bash node-decommission.sh
```

`WIPE_DISK` 를 주지 않으면 디스크는 건드리지 않는다. OS 디스크이거나 마운트된 것이 있으면 스크립트가 멈춘다.

스크립트가 하는 일과, 각 항목이 왜 필요한지 (전부 랩에서 남아 있는 것을 확인한 항목이다):

| # | 하는 일 | `kubeadm reset` 만 했을 때 남아 있던 것 |
|---|---|---|
| 1 | `kubeadm reset -f`, kubelet 끄기 | — |
| 2 | 남은 파드 샌드박스 제거, containerd 끄기 | Longhorn 데몬셋 파드 3개 (`failed to stop running pod ... DeadlineExceeded`) |
| 3 | NVMe-oF·iSCSI 세션 끊기, dm 제거, 마운트 해제 | `/run/cilium/cgroupv2` 마운트, `cni-*` netns |
| 4 | 파일 삭제 | `/etc/kubernetes/kubeadm-join-config.yaml` (**조인 토큰이 들어 있다**), `/etc/cni/net.d/05-cilium.conflist`, `/opt/cni/bin/cilium-cni`, `/var/lib/cni`, `/var/run/cilium` (3338개), `/sys/fs/bpf/cilium`, `/sys/fs/bpf/tc`, `/var/lib/longhorn`, `/run/longhorn`, `/var/log/pods`, `/var/lib/containerd` (6.1G) |
| 5 | hugepage, 모듈 설정, iscsid, 디스크 | 아래 표 |
| 6 | (`LEVEL=os`) 패키지, sysctl, 모듈, SELinux, swap, initramfs | 아래 표 |

Longhorn 이 노드에 남기는 것:

| 항목 | 위치 | 되돌리는 방법 |
|---|---|---|
| hugepage (지금) | `vm.nr_hugepages=1024`, `/etc/sysctl.d/90-longhorn-v2-hugepages.conf` | 파일 삭제 + `sysctl -w vm.nr_hugepages=0` |
| hugepage (부팅) | 커널 인자 `hugepagesz=2M hugepages=1024` | `grubby --update-kernel=ALL --remove-args="hugepagesz=2M hugepages=1024"` + 재부팅 |
| 커널 모듈 | `/etc/modules-load.d/longhorn*.conf` (`vfio_pci`, `uio_pci_generic`, `nvme_tcp`, `iscsi_tcp`, `dm_crypt`) | 파일 삭제 + 재부팅 |
| iSCSI | `iscsid` 서비스·소켓, `/etc/iscsi/initiatorname.iscsi`, `/var/lib/iscsi` | 끄기, 패키지 삭제 |
| 데이터 디스크 | 블록 디스크 맨 앞의 SPDK blobstore (`SPDKBLOB`, `LVOLSTORE`) | `blkdiscard -f` 또는 `dd` |
| 디렉터리 | `/var/lib/longhorn` (엔진 바이너리, 로그), `/dev/longhorn`, `/run/longhorn/*.lock` | 삭제 |
| 패키지 | `iscsi-initiator-utils`, `nvme-cli`, `cryptsetup`, `kernel-modules(-extra)` | `dnf remove` (커널 모듈 패키지는 남겨도 무해) |

- **`wipefs` 는 SPDK 디스크를 지우지 못한다.** `wipefs /dev/sdb` 와 `blkid` 모두 아무것도 찾지 못했다.
  SPDK blobstore 서명을 모르기 때문이다. 스크립트는 `blkdiscard` 를 먼저 쓰고, 안 되면 앞뒤 16MiB 를 0 으로 덮는다.
  이것은 다시 쓸 수 있게 만드는 수준이다. 데이터를 복구할 수 없게 해야 한다면 디스크 전체를 덮어쓴다.
- hugepage 는 `sysctl -w vm.nr_hugepages=0` 으로 바로 0 이 됐다 (SPDK 가 이미 내려가 `HugePages_Free` 가 1024 였다).
  커널 인자는 재부팅해야 빠진다.

### ⑥ 재부팅

재부팅으로만 없어지는 것이 있다. 정리 스크립트 뒤, 재부팅 전에 확인 스크립트를 돌리면 이 항목들이 남는다.

- 커널 인자의 `hugepages=1024`
- 이미 올라간 커널 모듈
- `cilium_host`, `cilium_net`, `cilium_vxlan` 인터페이스, Pod 대역 라우트, `fwmark 0x200` ip rule, iptables 의 `CILIUM_*` 체인
- 실행 중인 sysctl (`ip_forward=1`), SELinux 모드

### ⑦ 확인

```bash
sudo LEVEL=os DISK=/dev/disk/by-id/<Longhorn 디스크> bash node-decommission-verify.sh
```

| 시점 | 남은 항목 |
|---|---|
| `kubeadm reset` 만 한 뒤 | 32 |
| 정리 스크립트 뒤, 재부팅 전 | 7 (전부 재부팅 대상) |
| 재부팅 뒤 (w3, 1회차) | 1 (`nvme_tcp`, `iscsi_tcp` 모듈) |
| initramfs 재생성 + 재부팅 뒤 (w3) | 0 |
| w2: 완성된 스크립트 1회 + 재부팅 | 0 |

재부팅 뒤 w3: `HugePages_Total: 0`, 인터페이스는 `lo eth0` 뿐, 여유 메모리 7.0G (hugepage 2G 가 돌아옴), 디스크 사용 1.5G.

`LEVEL=os` 로 패키지를 지우면 `iptables-nft` 도 의존성으로 같이 빠진다. 그래서 확인 스크립트의 iptables 항목은
명령이 없어서 통과한 것이다. 규칙 자체는 재부팅으로 사라진다.

## 걸렸던 것 — 설정을 지웠는데 모듈이 다시 올라온다

1회차(w3)에서 `/etc/modules-load.d/longhorn*.conf` 를 지우고 패키지까지 뺐는데 재부팅 뒤
`nvme_tcp`, `iscsi_tcp` 가 올라와 있었다.

- `modules-load.d`, `modprobe.d` 를 찾아도 두 모듈을 가리키는 설정이 없었다.
- 부팅 로그를 보니 모듈이 올라온 시각의 호스트 이름이 `localhost` 였다. 호스트 이름이 정해지기 전, 곧 initramfs 단계다.
- initramfs 의 생성 시각은 12-04 16:24:37 이고, iscsi 패키지가 깔린 시각은 16:23:10 이었다.
  `kernel-modules` 설치가 initramfs 를 다시 만들었는데, 그때 iscsi·nvme-cli 가 이미 있어서 dracut 의 `iscsi`, `nvmf` 모듈이 들어갔다.
- `lsinitrd -m` 으로 확인하니 `iscsi`, `nvmf` 가 실제로 들어 있었다.

패키지를 지운 뒤 `dracut -f --regenerate-all` 로 다시 만들자 두 모듈이 빠졌고, 재부팅 뒤 모듈도 올라오지 않았다.
스크립트의 `LEVEL=os` 에 넣었다. `LEVEL=k8s` 는 패키지를 남기므로 이 모듈들이 계속 올라온다.

## 초기화가 제대로 됐는지 — 다시 붙여 보기

초기화한 w3 를 랩의 Ansible 플레이북으로 다시 붙였다 (노드 준비 → `kubeadm join` → Longhorn 노드 준비).

- 노드 Ready, Cilium 파드 정상
- Longhorn 이 w3 를 새 노드로 등록했고, 지운 디스크에 새 lvstore 를 만들었다
- 곧바로 w2 에서 넘어오는 복제본 2개를 받아 재구축했고 볼륨은 healthy 였다
- 이어서 w2 도 같은 방법으로 다시 붙였다. 복제본 3벌, DB 3 인스턴스로 되돌렸다

## 실서버에 옮길 때 다른 부분

랩에서 확인하지 못했고, 실서버에서 먼저 봐야 하는 것들이다.

| 항목 | 랩 | 실서버에서 확인할 것 |
|---|---|---|
| 설치 방식 | kubeadm + Ansible | Kubespray 라면 `remove-node.yml -e node=<노드>` 가 drain·삭제·reset 을 한다. 다만 Longhorn 과 hugepage 는 모른다. ①②를 먼저 하고, 끝난 뒤 이 문서의 5·6번 항목을 따로 한다 (Kubespray 경로는 랩에서 돌려 보지 않았다) |
| hugepage 설정 | `grubby` + `sysctl.d` | `cat /proc/cmdline`, `grep -r huge /etc/sysctl.d /etc/default/grub /etc/tuned` 로 어디에 넣었는지 먼저 찾는다 |
| Longhorn 디스크 | `/dev/sdb` 한 개 | `kubectl -n longhorn get nodes.longhorn.io <노드> -o yaml` 의 `spec.disks` 경로. 여러 개일 수 있다 |
| kubelet CPU 설정 | 기본값으로 되돌려 둔 상태 | `reservedSystemCPUs`, CPU 마스크용 커널 인자(`isolcpus` 등)를 넣었다면 같이 뺀다 |
| V1 데이터 | 없음 | V1 볼륨을 썼다면 `/var/lib/longhorn/replicas` 에 데이터가 있다 (디렉터리 삭제로 같이 지워진다) |
| containerd 미러 설정 | `/etc/containerd/certs.d` | Nexus 주소가 들어 있다. `LEVEL=os` 는 `/etc/containerd` 째로 지운다 |
| 복제본 수와 노드 수 | 3대에 3벌 → 막힘 | 두 대를 뺀 뒤 남는 Longhorn 노드 수 ≥ 복제본 수인지 |

## 랩에서 하지 않은 것

- `LEVEL=k8s` (1단계) 실행
- 디스크를 지우지 않고 다른 클러스터에 붙였을 때 Longhorn 이 어떻게 반응하는지
- 노드 객체 삭제 뒤 kubelet 을 재시작하면 다시 등록되는지
- Kubespray 의 `remove-node.yml`, `reset.yml`
