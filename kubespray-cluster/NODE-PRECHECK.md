# 노드 사전 점검: 받은 스펙대로 나왔는지 노드 안에서 다시 확인하기

클러스터를 설치하기 전에, 받은 노드가 스펙 문서와 같은지 노드 안에서 직접 확인하는 목록이다. 대상은 Kubespray 로 올리는 Kubernetes, 따로 설치하는 Cilium, Longhorn V2 를 쓰는 VM 노드(control plane 3 + worker 5 규모)다.

> **근거 수준.** 2026-12-22 작성.
> - **[문서]** 공식 문서의 요구사항이다. 버전과 출처는 맨 아래 근거에 있다.
> - **[랩]** 이 문서의 명령을 랩 노드(Rocky Linux 10.3, 커널 6.12, KVM 위의 VM, PVSCSI 컨트롤러)에서 돌려 출력이 나오는 것을 확인했다. 랩 수치는 운영 기준이 아니다.
> - **[미실측]** 랩이 VMware 가 아니라서 돌려 보지 못한 명령이다(`vmware-toolbox-cmd`, `disk.EnableUUID`, vmxnet3).
> - **[확인]** 노드 안에서는 알 수 없어 가상화 담당자에게 물어야 하는 것이다.
>
> 설치 전 상태의 노드에서 처음부터 끝까지 돌려 본 것은 아니다. 랩 노드는 이미 클러스터가 올라가 있는 상태였다.

## 0. 보수적으로 본다는 것

1. **스펙 문서의 값을 믿지 않고 노드 안에서 다시 잰다.** 스펙에 "4 vCPU, 2T 디스크" 라고 적혀 있어도 `lscpu`, `lsblk` 로 확인한 값만 적는다.
2. **전 노드에서 같은 명령을 돌려 서로 비교한다.** 한 대만 커널이 다르거나 디스크 순서가 다른 것이 가장 흔한 문제다. 같은 역할의 노드끼리는 출력이 주소와 식별자 말고는 같아야 한다.
3. **읽기만 한다.** 이 문서의 명령은 기본적으로 설정을 바꾸지 않는다. 디스크에 쓰는 명령(6.5)과 패키지가 필요한 명령은 따로 표시했다.
4. **재부팅한 뒤 한 번 더 본다.** 디스크 이름, 마운트, 커널 모듈, hugepage, swap 은 재부팅하면 달라질 수 있다(9절).
5. **결과는 세 가지로 적는다.** 일치, 불일치, 확인 불가. "아마 맞을 것" 은 확인 불가로 적고 담당자에게 넘긴다.

항목마다 어긋났을 때의 무게를 붙였다.

| 표시 | 뜻 |
|---|---|
| **중단** | 고치기 전에는 설치하지 않는다 |
| **조건부** | 설치는 되지만 고치거나, 위험을 알고 받아들인다는 결정을 남긴다 |
| **기록** | 값을 적어 두기만 한다. 나중에 문제를 좁힐 때 기준이 된다 |

## 1. 스펙 대조표

받은 스펙을 왼쪽에, 노드에서 잰 값을 오른쪽에 적는다. 노드마다 한 줄씩 만든다.

| 구분 | 항목 | 받은 스펙 | 잰 값 | 판정 |
|---|---|---|---|---|
| 식별 | 호스트명, 역할 | | | |
| OS | 배포판과 버전 | | | |
| 커널 | `uname -r` | | | |
| 컴퓨팅 | vCPU 수, 소켓 × 코어 | | | |
| 컴퓨팅 | 메모리 | | | |
| 디스크 | OS 디스크 크기 | | | |
| 디스크 | containerd 용 디스크 크기와 마운트 위치 | | | |
| 디스크 | Longhorn 용 디스크 크기와 상태(빈 블록 장치인지) | | | |
| 디스크 | 컨트롤러 종류 | | | |
| 네트워크 | NIC 이름, 드라이버, 속도 | | | |
| 네트워크 | IP/프리픽스, 게이트웨이, MTU | | | |
| 네트워크 | DNS, NTP 서버 | | | |

## 2. 수집 방법

배포 서버(점프 호스트)에서 노드마다 같은 명령을 돌려 파일로 남긴다. 3절부터 7절까지의 명령 블록을 `collect.sh` 하나로 모아 쓴다.

```bash
NODES="m1 m2 m3 wk1 wk2 wk3 wk4 wk5"        # 인벤토리의 노드 이름
mkdir -p precheck/$(date +%F) && cd precheck/$(date +%F)
for n in $NODES; do ssh $n 'sudo bash -s' < ../../collect.sh > $n.txt 2>&1; done

# 같은 역할끼리 비교한다. 주소·식별자 말고 다른 줄이 있으면 그것이 조사 대상이다.
diff m1.txt m2.txt
diff wk1.txt wk2.txt
```

- 결과 파일에는 주소와 호스트명이 들어간다. 사내 저장소에만 둔다.
- 비밀번호를 명령에 적지 않는다. SSH 키와 sudo 권한으로만 한다.

## 3. 식별, OS, 시간

```bash
hostname; hostname -f; getent hosts $(hostname)
grep -E '^(NAME|VERSION)=' /etc/os-release
cat /etc/machine-id; cat /sys/class/dmi/id/product_uuid
cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name; systemd-detect-virt
sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi 2>/dev/null
cat /etc/nvme/hostnqn /etc/nvme/hostid 2>/dev/null
timedatectl show -p Timezone -p NTPSynchronized
chronyc tracking | grep -E 'Reference|System time|Leap'; chronyc sources
getenforce; systemctl is-active firewalld; systemctl is-enabled firewalld
swapon --show; grep swap /etc/fstab
systemctl is-active dnf-automatic.timer unattended-upgrades 2>/dev/null
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| 호스트명 | 노드마다 다르고 스펙의 이름 규칙과 같다. 소문자, 숫자, `-` 만 쓴다 | 중단 | [문서] kubeadm |
| 호스트명이 풀리는 주소 | `getent hosts $(hostname)` 이 무엇을 돌려주는지 적는다. 랩에서는 `::1` 이 나왔다(Kubespray 가 `/etc/hosts` 를 채운 뒤의 값) | 기록 | [랩] |
| OS 버전 | 전 노드가 같다. 스펙과 같다 | 조건부 | |
| machine-id, product_uuid | 노드마다 다르다. 템플릿에서 복제한 VM 은 같을 수 있다 | 중단 | [문서] kubeadm |
| iSCSI initiator 이름 | 파일이 있으면 노드마다 달라야 한다 | 조건부 | [INFRA.md](INFRA.md) 6-1 |
| NVMe hostnqn, hostid | 파일이 있으면 노드마다 달라야 한다. Longhorn V2 는 노드 사이를 NVMe/TCP 로 잇는다. 랩 노드에는 파일이 없었다 | 조건부 | [랩] 파일 없음. 겹쳤을 때의 영향은 확인하지 못했다 |
| 가상화 종류 | 스펙이 말한 플랫폼과 같다 | 기록 | |
| 시간 동기 | `NTPSynchronized=yes`, 전 노드가 같은 사내 NTP 서버를 본다. 노드 사이 시각 차이가 1초 안이다 | 중단 | etcd 와 인증서가 시각에 의존한다 |
| 시간대 | 전 노드가 같다 | 기록 | |
| SELinux, firewalld | 상태를 적는다. firewalld 가 켜져 있으면 7.5 의 포트가 열려 있는지 따로 본다 | 조건부 | [문서] Kubespray 는 방화벽을 관리하지 않는다 |
| swap | 꺼져 있고 `/etc/fstab` 에도 없다 | 조건부 | [문서] kubeadm |
| 자동 업데이트 | 꺼져 있다. 설치 중 패키지 잠금이 겹치고, 커널이 노드마다 달라진다 | 조건부 | `preflight.yml` 이 설치 중에는 끈다 |

노드 사이 시각 차이는 배포 서버에서 한 번에 본다.

```bash
for n in $NODES; do echo "$n $(ssh $n date +%s.%N)"; done
```

## 4. 커널

```bash
uname -r; cat /proc/cmdline; cat /proc/sys/kernel/tainted
rpm -q kernel | tail -3; grubby --default-kernel          # Debian 계열은 dpkg -l 'linux-image*'
for m in overlay br_netfilter vxlan nvme_tcp vfio_pci uio_pci_generic iscsi_tcp dm_crypt nfsv4; do
  printf '%s: ' $m
  if grep -qw "^$m" /proc/modules; then echo loaded
  elif modinfo $m >/dev/null 2>&1; then echo available
  else echo MISSING; fi
done
C=/boot/config-$(uname -r)
for k in BPF BPF_SYSCALL BPF_JIT NET_CLS_BPF NET_CLS_ACT NET_SCH_INGRESS DEBUG_INFO_BTF CGROUP_BPF PERF_EVENTS SCHEDSTATS \
         VXLAN GENEVE FIB_RULES NETFILTER_XT_SET IP_SET NETFILTER_XT_TARGET_TPROXY NETFILTER_XT_MATCH_SOCKET \
         NVME_TCP VFIO_PCI UIO_PCI_GENERIC PSI; do
  printf '%s=%s ' $k "$(sed -n "s/^CONFIG_$k=//p" $C)"
done; echo
ls -l /sys/kernel/btf/vmlinux; stat -fc %T /sys/fs/cgroup; findmnt -no PROPAGATION /
grep -E 'HugePages_Total|HugePages_Free|Hugepagesize' /proc/meminfo
cat /sys/kernel/mm/transparent_hugepage/enabled
sysctl net.ipv4.ip_forward net.ipv4.conf.all.rp_filter fs.inotify.max_user_watches fs.inotify.max_user_instances \
       kernel.pid_max vm.max_map_count net.ipv4.ip_local_port_range net.ipv4.ip_local_reserved_ports
systemctl is-active kdump tuned multipathd; tuned-adm active 2>/dev/null
dmesg -T --level=err,crit,alert,emerg | tail -20
journalctl -k -b --no-pager | grep -c -i -E 'soft lockup|hung_task|blocked for more than|I/O error|task abort|link is down'
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| 커널 버전 | 전 노드가 같다 | 조건부 | |
| 커널 버전 (Cilium) | 5.10 이상. RHEL 8.10 은 4.18 도 된다 | 중단 | [문서] Cilium 1.20.2 |
| 커널 버전 (Longhorn V2) | **6.7 이상.** 문서가 "NVMe/TCP 지원과 안정성" 을 이유로 든다. RHEL 9 계열(5.14)처럼 번호가 낮으면 요구사항에 못 미치는 것으로 적고, 그대로 갈지 결정한다 | 조건부 | [문서] Longhorn 1.12.1 |
| 기본 부팅 커널 | 지금 돌고 있는 커널과 같다. 다르면 재부팅 뒤 커널이 바뀐다 | 조건부 | |
| 커널 인자 | 전 노드가 같다. hugepage 를 부팅 인자로 넣었는지 적는다 | 기록 | |
| tainted | `0`. 0 이 아니면 서드파티 모듈(보안 에이전트 등)이 올라가 있다 | 조건부 | |
| 모듈: `overlay`, `br_netfilter`, `vxlan` | MISSING 이 아니다 | 중단 | containerd, Cilium VXLAN |
| 모듈: `nvme_tcp`, `vfio_pci`, `uio_pci_generic` | MISSING 이 아니다. 최소 설치 OS 는 별도 패키지(예: `kernel-modules-extra`, `linux-modules-extra`)에 들어 있을 수 있다 | 중단 | [문서] Longhorn V2 |
| 모듈: `nfsv4` | RWX 볼륨이나 NFS 백업을 쓰면 필요하다 | 조건부 | [문서] Longhorn |
| 커널 설정 | Cilium 이 요구하는 항목이 `y` 또는 `m` 이다. 빈 값이 있으면 그 기능을 쓰는지 본다 | 중단 | [문서] Cilium 1.20.2 |
| BTF | `/sys/kernel/btf/vmlinux` 가 있다 | 중단 | [문서] `CONFIG_DEBUG_INFO_BTF=y` |
| cgroup | `cgroup2fs` | 조건부 | [문서] Kubernetes 는 cgroup v1 을 유지보수 모드로 뒀다 |
| 마운트 전파 | `shared` | 중단 | [문서] Longhorn |
| hugepage | Longhorn V2 가 도는 노드는 2MiB 페이지 1024개(2GiB). 설치 전이면 0 이어도 되지만, 누가 언제 넣는지 정해 둔다 | 조건부 | [문서] Longhorn V2 |
| sysctl | 값을 적는다. `ip_forward` 는 Kubespray 가 켠다. 사내 보안 기준이 `rp_filter`, `ip_forward` 를 되돌리는 에이전트를 돌리는지 확인한다 | 기록 | [문서] Kubespray |
| multipathd | 꺼져 있다. 켜져 있으면 Longhorn 장치를 잡아 볼륨 부착이 실패할 수 있다 | 조건부 | [문서] Longhorn 환경 점검 |
| tuned 프로파일 | 전 노드가 같다 | 기록 | |
| 커널 오류 로그 | 부팅 이후 `I/O error`, `task abort`, `soft lockup`, `link is down` 이 0 건 | 조건부 | 설치 전부터 있으면 인프라 문제다 |

PSI(`/proc/pressure/cpu`)는 랩에서 `CONFIG_PSI=y` 인데도 파일이 없었다. RHEL 계열은 부팅 인자 `psi=1` 이 있어야 켜진다. 필수는 아니다.

## 5. 컴퓨팅

```bash
lscpu | grep -E '^(Architecture|CPU\(s\)|Model name|Thread|Core|Socket|NUMA node\(s\)|Hypervisor)'
grep -o -w -E 'sse4_2|avx2|aes' /proc/cpuinfo | sort | uniq -c
free -m; grep -E 'MemTotal|MemAvailable' /proc/meminfo
lsmod | grep -i balloon
vmstat 1 10
uptime
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| vCPU 수 | 스펙과 같다. 최소 기준은 control plane 2개 이상 | 중단 | [문서] kubeadm |
| 소켓 × 코어 | 같은 역할의 노드끼리 같다 | 기록 | |
| CPU 모델 | 전 노드의 모델을 적는다. 다르면 물리 호스트 세대가 섞여 있다 | 기록 | |
| `sse4_2` | 있다(x86_64). Longhorn V2 의 SPDK 가 요구한다 | 중단 | [문서] Longhorn V2 |
| NUMA 노드 수 | 적는다. 2 이상이면 가상화 담당자에게 vNUMA 구성을 묻는다 | 기록 | |
| 메모리 | 스펙과 같다. `MemTotal` 은 커널 예약분만큼 스펙보다 조금 작다 | 중단 | [문서] kubeadm 2GB 이상, Kubespray control plane 2GB 이상 |
| 워커의 여유 | Longhorn V2 가 노드마다 **CPU 코어 1개를 100% 로 쓰고 메모리 2GiB 를 hugepage 로 잡는다.** 스펙에서 이만큼을 빼고 남는 것이 실제로 쓸 수 있는 양이다 | 조건부 | [문서] Longhorn 1.12.1 권장 사양 |
| 벌룬 드라이버 | 모듈이 있으면 가상화 담당자에게 메모리 예약 여부를 묻는다 | 조건부 | [확인] |
| steal (`vmstat` 의 `st`) | 한가한 상태에서 0 에 가깝다. 계속 0 이 아니면 물리 호스트의 CPU 를 다른 VM 과 다투고 있다 | 조건부 | etcd 와 SPDK 가 CPU 지연에 민감하다 |
| 부하 | 설치 전인데 load 가 높으면 무엇이 돌고 있는지 본다 | 기록 | |

VMware 라면 게스트에서 예약과 한도를 볼 수 있다. **[미실측]**

```bash
vmware-toolbox-cmd stat cpures; vmware-toolbox-cmd stat cpulimit
vmware-toolbox-cmd stat memres; vmware-toolbox-cmd stat memlimit
vmware-toolbox-cmd stat balloon; vmware-toolbox-cmd stat swap
```

예약이 0 이거나 한도가 걸려 있거나 balloon, swap 이 0 이 아니면 스펙에 적힌 자원이 보장되지 않는 것이다. 가상화 담당자에게 확인한다.

## 6. 디스크

### 6.1 구성이 스펙과 같은가

```bash
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,ROTA,DISC-GRAN,SCHED,MODEL,SERIAL,WWN,HCTL
lsscsi; cat /sys/class/scsi_host/host*/proc_name
ls -l /dev/disk/by-id/ | awk '{print $9,$10,$11}'
grep -v -E '^#|^$' /etc/fstab
df -hT -x tmpfs -x devtmpfs -x overlay; df -i
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| 디스크 개수와 크기 | 스펙과 같다. 크기는 `lsblk` 값으로 적는다(2T 가 2TB 인지 2TiB 인지 포함) | 중단 | |
| 컨트롤러 | 스펙과 같다. PVSCSI 는 `proc_name` 이 `vmw_pvscsi` 로 나온다 | 기록 | [랩] |
| **고정 경로** | 데이터 디스크마다 `/dev/disk/by-id/` 에 링크가 있다. PVSCSI 는 부팅마다 `/dev/sdX` 순서가 바뀔 수 있어, Longhorn 디스크와 fstab 은 고정 경로로 등록해야 한다 | 중단 | [랩] [LONGHORN-V2-DISK.md](LONGHORN-V2-DISK.md) |
| WWN, SERIAL 열 | 비어 있으면 by-id 링크가 안 생긴다. VMware 는 VM 설정 `disk.EnableUUID=TRUE` 가 있어야 게스트에 디스크 식별자가 보인다 | 중단 | [미실측] [확인] |
| fstab | `/dev/sdX` 가 아니라 `UUID=` 또는 by-id 로 적혀 있다 | 중단 | 위와 같은 이유 |
| 디스크 순서 | 전 노드에서 같은 HCTL(예: `0:0:1:0`)이 같은 용도다. 한 대만 다르면 붙인 순서가 다른 것이다 | 조건부 | |

### 6.2 OS 디스크와 containerd 디스크

```bash
findmnt -no SOURCE,FSTYPE,OPTIONS -T /var/lib/kubelet
findmnt -no SOURCE,FSTYPE,OPTIONS -T /var/lib/etcd
findmnt -no SOURCE,FSTYPE,OPTIONS -T /var/log
findmnt -no SOURCE,FSTYPE,OPTIONS -T <containerd 데이터 경로>
xfs_info <containerd 데이터 경로> | grep -o 'ftype=[01]'
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| containerd 데이터 경로 | 스펙이 말한 디스크에 마운트돼 있다. 마운트가 빠져 있으면 이미지가 OS 디스크에 쌓인다 | 중단 | |
| 파일시스템 | xfs 면 `ftype=1`. 0 이면 overlayfs 를 쓸 수 없다 | 중단 | [랩] `ftype=1` |
| `/var/lib/kubelet`, `/var/log` 여유 | 어느 디스크에 있는지와 여유를 적는다. kubelet 은 노드 파일시스템 여유가 기본 10% 아래로 내려가면 파드를 퇴거한다 | 조건부 | |
| inode | `df -i` 사용률을 적는다 | 기록 | |
| 마운트 옵션 | `noexec`, `nosuid` 가 `/var`, `/tmp`, containerd 경로에 걸려 있는지 본다. 보안 기준으로 걸린 경우 컨테이너 실행이 막힌다 | 조건부 | |

### 6.3 Longhorn V2 용 디스크

```bash
D=/dev/disk/by-id/<Longhorn 용 디스크>
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT $D
blkid -p $D; wipefs -n $D            # 둘 다 읽기만 한다. 아무것도 안 나와야 한다
cat /sys/block/$(basename $(readlink -f $D))/queue/{rotational,write_cache,max_sectors_kb,nr_requests}
cat /sys/block/$(basename $(readlink -f $D))/device/{queue_depth,timeout}
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| 상태 | **파일시스템도 파티션도 마운트도 없는 빈 블록 장치다.** V2 는 디스크를 통째로 쓴다. 스펙에 마운트 경로가 적혀 있다면 마운트된 파일시스템인지 빈 디스크인지 먼저 확인한다 | 중단 | [문서] Longhorn V2 "Raw block disks" |
| 크기 | 워커마다 같다. 다르면 복제본 배치가 작은 노드에 맞춰진다 | 조건부 | |
| `DISC-GRAN` | 0 이 아니면 discard 가 된다. 씬 프로비저닝 여부는 가상화 담당자에게 묻는다 | 기록 | [확인] |
| 큐 깊이, 타임아웃 | 전 노드가 같다. 값을 적는다 | 기록 | |

### 6.4 etcd 가 놓일 디스크의 쓰기 지연 (control plane)

etcd 는 쓰기마다 `fdatasync` 를 기다린다. etcd 문서가 권하는 방법대로 fio 로 잰다. `fio` 패키지가 필요하고, 22MB 파일을 만들었다가 지운다.

```bash
mkdir -p /var/tmp/fio-precheck
fio --rw=write --ioengine=sync --fdatasync=1 --directory=/var/tmp/fio-precheck --size=22m --bs=2300 --name=etcd-wal
rm -rf /var/tmp/fio-precheck
```

출력의 `fsync/fdatasync/sync_file_range` 아래 `99.00th` 값을 본다. 단위는 마이크로초다.

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| fdatasync p99 | 10ms(10000 usec) 아래 | 중단 | [문서] etcd `wal_fsync_duration_seconds` p99 < 10ms |
| 반복 | 시간대를 바꿔 3번 이상 잰다. 공유 데이터스토어는 다른 VM 의 부하에 따라 달라진다 | | |
| 위치 | `/var/lib/etcd` 가 놓일 파일시스템에서 잰다 | | |

[랩] control plane 노드에서 p99 가 1467 usec(약 1.5ms), 최대 19.8ms 였다. 랩은 로컬 SSD 위의 VM 이라 운영과 조건이 다르다.

### 6.5 Longhorn 용 디스크의 성능 (선택, 디스크에 쓴다)

**빈 디스크가 확실할 때만 한다.** 쓰기 시험은 디스크 내용을 덮어쓴다. 읽기 시험은 안전하다.

```bash
# 읽기만: 안전하다
fio --name=r --filename=$D --direct=1 --rw=randread --bs=4k --iodepth=32 --ioengine=libaio --runtime=30 --time_based --readonly
# 쓰기: 빈 디스크에서만
fio --name=w --filename=$D --direct=1 --rw=randwrite --bs=4k --iodepth=32 --ioengine=libaio --runtime=30 --time_based
```

워커마다 재서 서로 비교한다. 한 대만 크게 낮으면 그 VM 이 다른 데이터스토어나 다른 정책에 놓인 것이다. 합격선 숫자는 정하지 않았다. Longhorn 문서는 IOPS 보다 지연이 볼륨 안정성에 더 중요하다고 적는다. 이 두 명령은 랩에서 돌려 보지 않았다.

## 7. 네트워크

### 7.1 NIC 와 주소

```bash
ip -br link; ip -br -4 addr; ip route; ip -6 addr
nmcli -t -f DEVICE,TYPE,STATE,CONNECTION dev
I=<클러스터 NIC>
ethtool -i $I | head -3; ethtool $I | grep -E 'Speed|Duplex|Link detected'
ethtool -l $I; ethtool -g $I; ethtool -k $I | grep -E 'segmentation|generic-receive|udp_tnl'
ip -s link show $I
grep -v '^#' /etc/resolv.conf; cat /etc/hosts
env | grep -i proxy; grep -i proxy /etc/environment /etc/dnf/dnf.conf 2>/dev/null
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| NIC 개수와 이름 | 스펙과 같고 전 노드가 같다. 이름이 다르면 인벤토리의 NIC 변수를 노드마다 따로 줘야 한다 | 조건부 | `preflight.yml` 이 NIC 이름과 주소를 검사한다 |
| MAC | 노드마다 다르다 | 중단 | [문서] kubeadm |
| IP, 프리픽스, 게이트웨이 | 스펙과 같다. 고정 주소다(DHCP 로 받은 주소가 아니다). 기본 경로가 하나다 | 중단 | 주소가 바뀌면 etcd 와 인증서가 깨진다 |
| 드라이버, 속도 | 스펙과 같다. VMware 는 `vmxnet3` 가 나와야 한다. `e1000` 이면 바꿔 달라고 한다 | 조건부 | [미실측] |
| MTU | 전 노드가 같다 | 중단 | |
| RX, TX 오류와 drop | 0 이거나 늘지 않는다. 시간을 두고 두 번 본다 | 조건부 | |
| 큐 수 (`ethtool -l`) | 적는다. 1 이면 한 코어가 수신을 다 처리한다 | 기록 | |
| DNS | nameserver 가 3개 이하, 사내 DNS 를 본다. 노드 이름과 레지스트리 이름이 풀린다 | 중단 | resolv.conf 는 3개까지만 쓴다 |
| IPv6 | 켜져 있는지 적는다. 끈 환경이면 설치 설정도 IPv4 전용으로 맞춘다 | 기록 | |
| 프록시 변수 | 있으면 적는다. 노드 간 통신과 내부 레지스트리가 `no_proxy` 에 들어가야 한다 | 조건부 | |
| NetworkManager | 클러스터 NIC 을 관리하는 주체를 적는다. 랩에서 Cilium 이 만든 인터페이스는 `unmanaged` 로 나왔다 | 기록 | [랩] |

### 7.2 주소가 겹치지 않는가

```bash
arping -D -c2 -I $I <자기 IP>; echo "rc=$?"     # rc=0 이면 같은 주소를 쓰는 다른 장비가 없다
ip route get <Pod 대역의 주소 하나>; ip route get <Service 대역의 주소 하나>
```

| 볼 것 | 기준 | 무게 |
|---|---|---|
| 주소 중복 | `arping -D` 가 응답 0 건 | 중단 |
| 대역 겹침 | Pod 대역, Service 대역이 노드 대역, 사내 다른 대역(레지스트리, NTP, DNS, 사용자 망)과 겹치지 않는다. 설치 전에는 `ip route get` 이 기본 경로로 나가야 한다 | 중단 |

[랩] `arping -D` 는 응답 0 건, rc=0 으로 나왔다.

### 7.3 노드 사이 연결 (전 노드 쌍)

```bash
for n in <다른 노드 IP 전부>; do
  ping -c3 -i0.2 -q $n | tail -1
  ping -c1 -W1 -M do -s $((MTU-28)) $n >/dev/null && echo "$n mtu ok" || echo "$n mtu FAIL"
done
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| ping | 전 쌍이 된다. ICMP 는 Cilium 상태 점검에도 쓰인다 | 중단 | [문서] Cilium 방화벽 요구사항 |
| 왕복 지연 | 같은 망이면 1ms 아래가 보통이다. 한 쌍만 크면 그 노드가 다른 호스트나 다른 구간에 있다 | 조건부 | etcd 와 Longhorn 복제가 지연에 묶인다 |
| MTU 통과 | NIC MTU 가 1500 이면 `-s 1472` 가 통과한다. 실패하면 중간 구간의 MTU 가 더 작다 | 중단 | VXLAN 은 50바이트를 더 쓴다 |

[랩] 지연 평균 0.25ms, `-s 1472` 통과, `-s 1473` 은 "Message too long".

대역폭은 `iperf3` 로 잰다(패키지 필요). 방법은 [TEST-CLUSTER-CHECKLIST.md](TEST-CLUSTER-CHECKLIST.md) N1 과 같고, 설치 전에는 노드에서 직접 `iperf3 -s`, `iperf3 -c <IP> -t 30` 으로 돌린다. 스펙의 NIC 속도에 가까운지, 재전송(`Retr`)이 많은지 본다.

### 7.4 이미 쓰고 있는 포트

```bash
ss -lntup | awk 'NR>1{print $1,$5}' | sort -u
```

설치 전인데 아래 포트를 누가 쓰고 있으면 충돌한다.

| 포트 | 쓰는 것 | 근거 |
|---|---|---|
| 6443, 2379-2380, 10250, 10257, 10259 | API 서버, etcd, kubelet, 컨트롤러, 스케줄러 | [문서] Kubernetes 포트 |
| 30000-32767 | NodePort | [문서] Kubernetes 포트 |
| 8472/udp, 4240, 4244 | Cilium VXLAN, 상태 점검, Hubble | [문서] Cilium, [랩] |
| 53, 9153, 8080, 8181 | CoreDNS 를 hostNetwork 로 띄울 때 노드의 포트를 쓴다. `systemd-resolved`, `dnsmasq`, `named` 가 53 을 잡고 있으면 CoreDNS 가 뜨지 못한다 | [랩] |

### 7.5 노드 사이 방화벽

설치 전에는 포트를 듣는 프로세스가 없어서 "열려 있는지" 를 접속만으로는 알 수 없다. 거절과 무응답을 구분해서 본다.

```bash
for p in 6443 2379 2380 10250 4240; do
  timeout 2 bash -c "</dev/tcp/<상대 노드 IP>/$p" 2>/dev/null; echo "$p rc=$?"
done
```

- `rc=0`: 연결됨. 이미 무엇인가 듣고 있다.
- `rc=1`: 거절(RST). 경로는 열려 있고 듣는 프로세스가 없다. 설치 전에는 이것이 정상이다.
- `rc=124`: 2초 동안 무응답. **중간에서 막고 있다.** 방화벽이나 보안 그룹을 확인한다.

UDP 8472 는 이 방법으로 볼 수 없다. 양쪽 노드에서 `nc -u -l 8472` 와 `nc -u <IP> 8472` 로 주고받거나, 보안 담당자에게 규칙을 확인받는다. 열어야 하는 포트 전체는 [INFRA.md](INFRA.md) 4절에 있다.

[랩] 듣는 프로세스가 있는 포트는 rc=0, 없는 포트는 rc=1 로 나왔다. rc=124 는 랩에 막는 장비가 없어 보지 못했다.

### 7.6 노드에서 바깥으로

| 볼 것 | 명령 | 무게 |
|---|---|---|
| 이미지 저장소 | `curl -sS -o /dev/null -w '%{http_code}\n' https://<레지스트리>/v2/` 가 200 또는 401 | 중단 |
| 저장소 인증서 | 위 명령이 인증서 오류 없이 된다. 사내 CA 가 노드에 들어 있다 | 중단 |
| 패키지 저장소 | `dnf repolist` 또는 `apt update` 가 사내 저장소에서 된다 | 중단 |
| NTP 서버 | `chronyc sources` 에 `^*` 가 하나 있다 | 중단 |
| DNS | `getent hosts <레지스트리 이름>` | 중단 |

## 8. 이미 깔려 있는 것과 준비물

```bash
rpm -qa | grep -E -i 'docker|podman|containerd|kube|cri-o|runc' ; ls /etc/kubernetes /var/lib/etcd /etc/cni/net.d 2>/dev/null
ip -br link | grep -E 'cilium|lxc|cni|flannel|docker'; ls /sys/fs/bpf
ps -eo comm | sort | uniq -c | sort -rn | head -30
which python3 curl tar socat conntrack ethtool chronyc dmsetup findmnt blkid lsblk mount.nfs4 nvme
systemctl list-units --type=service --state=running --no-pager
```

| 볼 것 | 기준 | 무게 | 근거 |
|---|---|---|---|
| 이전 설치 흔적 | 쿠버네티스, CNI, 컨테이너 런타임의 파일과 인터페이스가 없다. 다른 클러스터에서 쓰던 노드라면 [NODE-RESET-TWO-WAYS.md](../pve-hz-lab/NODE-RESET-TWO-WAYS.md) 의 절차로 지운 뒤 받는다 | 중단 | |
| 다른 컨테이너 런타임 | docker, podman 이 깔려 있으면 containerd 와 겹치는지 본다 | 조건부 | |
| 필요한 도구 | `python3` 는 Ansible 이, `bash curl findmnt grep awk blkid lsblk` 는 Longhorn 이 요구한다. `dmsetup` 은 V2 볼륨에, NFSv4 클라이언트는 RWX 에 필요하다 | 중단 | [문서] Longhorn 설치 요구사항 |
| 보안 에이전트 | 백신, EDR, 감사 에이전트가 돌고 있으면 이름을 적는다. 커널 모듈을 올리거나 파일 접근을 가로채는 종류는 containerd 와 eBPF 에 영향을 줄 수 있다 | 조건부 | [확인] 보안 담당자 |
| 실행 중인 서비스 | 같은 역할의 노드끼리 목록이 같다 | 기록 | |
| 배포 서버에서의 접근 | 배포 계정으로 전 노드에 SSH 가 되고 비밀번호 없이 sudo 가 된다 | 중단 | [문서] Kubespray |

폐쇄망이면 설치에 쓸 것이 내부 저장소에 다 있는지도 설치 전에 확인한다. Kubernetes 바이너리와 이미지, Cilium, Longhorn, CoreDNS 이미지와 차트, OS 패키지(`fio`, `iperf3`, `nvme-cli` 포함).

## 9. 재부팅 뒤 다시 보기

설치 전에 노드를 한 번 재부팅하고 아래가 그대로인지 본다. 설치 뒤에 처음 재부팅해서 알게 되면 고치기가 훨씬 어렵다.

| 볼 것 | 명령 | 무게 |
|---|---|---|
| 디스크 이름과 용도의 짝 | `lsblk -o NAME,SIZE,MOUNTPOINT,SERIAL,HCTL` 을 재부팅 전과 비교한다. `/dev/sdX` 가 바뀌어도 by-id 와 마운트가 같으면 된다 | 중단 |
| 마운트 | `findmnt` 에 fstab 의 것이 전부 있다 | 중단 |
| 커널 | `uname -r` 이 재부팅 전과 같다 | 조건부 |
| swap | 다시 켜지지 않았다 | 조건부 |
| 주소, 경로, DNS | 그대로다 | 중단 |
| 시간 동기 | 부팅 직후 몇 분 안에 `NTPSynchronized=yes` | 중단 |
| 모듈, hugepage, sysctl | 미리 넣어 둔 것이 있으면 남아 있다 | 조건부 |

[랩] PVSCSI 컨트롤러의 노드에서 재부팅마다 `sdX` 순서가 바뀌는 것을 봤다. by-id 와 UUID 로 등록한 뒤에는 문제가 없었다.

## 10. 노드 안에서는 알 수 없는 것

아래는 가상화 담당자에게 물어서 답을 받아 둔다. 요청문 견본은 [INFRA.md](INFRA.md) 6-11 에 있다.

| 항목 | 왜 필요한가 |
|---|---|
| VM 이 놓인 물리 호스트와 분산 규칙 | control plane 3대가 한 호스트에 있으면 호스트 한 대 고장에 클러스터가 선다 |
| CPU, 메모리 예약과 오버커밋 비율 | 스펙의 숫자가 보장되는지 |
| 디스크가 놓인 데이터스토어, 씬 프로비저닝 여부, 여유 감시 주체 | 데이터스토어가 차면 VM 이 멈춘다 |
| `disk.EnableUUID` 설정 | 6.1 의 고정 경로 |
| 라이브 마이그레이션, 스냅샷, 이미지 백업 정책과 그때 멈추는 시간 | Longhorn V2 와 etcd 가 멈춤에 민감하다. [V2-ON-VM-KNOWN-ISSUES.md](V2-ON-VM-KNOWN-ISSUES.md) |
| 가상 스위치의 MTU, 보안 정책, 같은 서브넷 VM 사이 방화벽 | 7.3, 7.5 |
| 템플릿에서 복제한 뒤 식별자를 다시 만드는지 | 3절 |

## 11. 판정

- **중단** 항목이 하나라도 불일치면 설치하지 않는다. 고친 뒤 그 노드를 처음부터 다시 점검한다.
- **조건부** 항목의 불일치는 고치거나, 누가 언제 어떤 이유로 받아들였는지를 적는다.
- **확인 불가** 는 통과가 아니다. 답을 받을 때까지 미결로 둔다.
- 결과 파일(`precheck/<날짜>/<노드>.txt`)과 1절의 대조표를 남긴다. 설치 뒤에 문제가 생기면 "처음부터 그랬는지" 를 이것으로 가른다.

`preflight.yml` 이 이 목록 중 NIC 이름과 주소, 식별자 중복, 시간 동기, swap 을 설치 직전에 자동으로 본다. 이 문서는 그보다 넓고, 사람이 스펙과 대조하는 용도다.

## 12. 근거

| 내용 | 출처 |
|---|---|
| 메모리 2GB, control plane CPU 2개, 고유한 호스트명·MAC·product_uuid, 포트 | Kubernetes 문서 "Installing kubeadm", "Ports and Protocols" |
| cgroup v2, 커널 요구사항 | Kubernetes 문서 "Linux Kernel Version Requirements" |
| control plane 2GB, worker 1GB, IPv4 forwarding, 방화벽을 관리하지 않음 | Kubespray v2.30.0 `README.md` Requirements |
| 커널 5.10 이상(RHEL 8.10 은 4.18), 커널 설정 목록, UDP 8472, TCP 4240, ICMP | Cilium v1.20.2 `Documentation/operations/system_requirements.rst` |
| SSE4.2, 커널 6.7 이상, 모듈 3종, hugepage 1024 × 2MiB, 빈 블록 디스크, 노드당 CPU 1코어와 메모리 2GiB, 필요한 도구, 마운트 전파, multipathd | Longhorn 1.12.1 문서 "Installation Requirements", "Best Practices" |
| WAL fsync p99 10ms 미만, backend commit p99 25ms 미만, fio 로 확인 | etcd v3.5 문서 "Hardware recommendations", "FAQ" |
| fio 명령(`--fdatasync=1 --size=22m --bs=2300`) | etcd 문서가 가리키는 fio 사용 글의 명령. 랩에서 돌려 출력 형식을 확인했다 |

버전이 다르면 요구사항도 다를 수 있다. 설치할 Kubespray, Cilium, Longhorn 의 버전이 정해지면 그 버전의 문서로 다시 대조한다.
