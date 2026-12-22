# 노드 사전 점검: 받은 스펙대로 나왔는지 노드 안에서 다시 확인하기

클러스터를 설치하기 전에, 받은 노드가 스펙 문서와 같은지 노드 안에서 직접 확인하는 목록이다. 대상은 Kubespray 로 올리는 Kubernetes, 따로 설치하는 Cilium, Longhorn V2 를 쓰는 VM 노드(control plane 3 + worker 5 규모)다.

> **근거 수준.** 2026-12-22 작성.
> - **[문서]** 공식 문서의 요구사항이다. 버전과 출처는 맨 아래 근거에 있다.
> - **[랩]** 이 문서의 명령을 랩 노드(Rocky Linux 10.3, 커널 6.12, KVM 위의 VM, PVSCSI 컨트롤러)에서 돌려 출력이 나오는 것을 확인했다. "출력 예" 는 랩의 것이고 운영 기준이 아니다.
> - **[미실측]** 랩이 VMware 가 아니라서 돌려 보지 못한 명령이다(`vmware-toolbox-cmd`, `disk.EnableUUID`, vmxnet3).
> - **[확인]** 노드 안에서는 알 수 없어 가상화·보안 담당자에게 물어야 하는 것이다.
> - 표시가 없는 "어긋나면" 설명은 일반적으로 알려진 동작을 적은 것이고 이 랩에서 재현한 것은 아니다.
>
> 설치 전 상태의 노드에서 처음부터 끝까지 돌려 본 것은 아니다. 랩 노드는 이미 클러스터가 올라가 있는 상태였다.

## 0. 보수적으로 본다는 것

1. **스펙 문서의 값을 믿지 않고 노드 안에서 다시 잰다.** 스펙에 "4 vCPU, 2T 디스크" 라고 적혀 있어도 `lscpu`, `lsblk` 로 확인한 값만 적는다.
2. **전 노드에서 같은 명령을 돌려 서로 비교한다.** 한 대만 커널이 다르거나 디스크 순서가 다른 것이 가장 흔한 문제다. 같은 역할의 노드끼리는 출력이 주소와 식별자 말고는 같아야 한다.
3. **읽기만 한다.** 이 문서의 명령은 기본적으로 설정을 바꾸지 않는다. 디스크에 쓰는 명령과 패키지가 필요한 명령은 그 자리에 표시했다.
4. **한 번 재지 않는다.** 지연, steal, 디스크 쓰기는 시간대를 바꿔 세 번 이상 잰다. 공유 인프라는 다른 VM 의 부하에 따라 값이 달라진다.
5. **재부팅한 뒤 한 번 더 본다.** 디스크 이름, 마운트, 커널 모듈, hugepage, swap 은 재부팅하면 달라질 수 있다(10절).
6. **결과는 세 가지로 적는다.** 일치, 불일치, 확인 불가. "아마 맞을 것" 은 확인 불가로 적고 담당자에게 넘긴다.

항목마다 어긋났을 때의 무게를 붙였다.

| 표시 | 뜻 |
|---|---|
| **중단** | 고치기 전에는 설치하지 않는다 |
| **조건부** | 설치는 되지만 고치거나, 위험을 알고 받아들인다는 결정을 남긴다 |
| **기록** | 값을 적어 두기만 한다. 나중에 문제를 좁힐 때 기준이 된다 |

### 0.1 먼저 볼 열 가지

시간이 없으면 이것부터 본다. 설치 뒤에 발견하면 고치기가 가장 어려운 것들이다.

| 순서 | 볼 것 | 절 |
|---|---|---|
| 1 | 커널 버전이 전 노드 같고, Longhorn V2 가 요구하는 6.7 이상인가 | 4.1 |
| 2 | Longhorn 용 디스크가 파일시스템 없는 빈 블록 장치인가 | 6.3 |
| 3 | 데이터 디스크에 `/dev/disk/by-id/` 고정 경로가 있는가 | 6.1 |
| 4 | machine-id, product_uuid, MAC 이 노드마다 다른가 | 3.1 |
| 5 | control plane 의 디스크 쓰기 지연(fdatasync p99)이 10ms 아래인가 | 6.4 |
| 6 | 노드 사이에 MTU 크기의 패킷이 통과하고 방화벽이 막지 않는가 | 7.3, 7.5 |
| 7 | Pod, Service 대역이 사내 다른 대역과 겹치지 않는가 | 7.2 |
| 8 | 시간 동기가 되고 전 노드가 같은 NTP 서버를 보는가 | 3.2 |
| 9 | CPU, 메모리가 예약돼 있는가(스펙 숫자가 보장되는가) | 5.3 |
| 10 | 노드에서 내부 이미지 저장소와 패키지 저장소에 닿는가 | 7.6 |

## 1. 스펙 대조표

받은 스펙을 왼쪽에, 노드에서 잰 값을 오른쪽에 적는다. 노드마다 한 줄씩 만든다.

| 구분 | 항목 | 재는 명령 | 받은 스펙 | 잰 값 | 판정 |
|---|---|---|---|---|---|
| 식별 | 호스트명, 역할 | `hostname` | | | |
| OS | 배포판과 버전 | `/etc/os-release` | | | |
| 커널 | 버전 | `uname -r` | | | |
| 컴퓨팅 | vCPU 수, 소켓 × 코어 | `lscpu` | | | |
| 컴퓨팅 | 메모리 | `free -m` | | | |
| 디스크 | OS 디스크 크기 | `lsblk` | | | |
| 디스크 | containerd 용 디스크 크기와 마운트 위치 | `lsblk`, `findmnt` | | | |
| 디스크 | Longhorn 용 디스크 크기와 상태 | `lsblk`, `blkid -p` | | | |
| 디스크 | 컨트롤러 종류 | `/sys/class/scsi_host/*/proc_name` | | | |
| 네트워크 | NIC 이름, 드라이버, 속도 | `ethtool -i`, `ethtool` | | | |
| 네트워크 | IP/프리픽스, 게이트웨이, MTU | `ip -br addr`, `ip route` | | | |
| 네트워크 | DNS, NTP 서버 | `resolv.conf`, `chronyc sources` | | | |

### 1.1 스펙에서 실제로 쓸 수 있는 양 계산

스펙의 숫자가 그대로 워크로드에 돌아가지 않는다. 워커 한 대에서 빠지는 것을 미리 계산해 둔다.

| 빠지는 것 | 양 | 근거 |
|---|---|---|
| Longhorn V2 instance-manager | CPU 코어 1개를 100% 로 쓴다 | [문서] Longhorn 1.12.1 |
| Longhorn V2 hugepage | 메모리 2GiB (2MiB × 1024) | [문서] Longhorn 1.12.1 |
| kubelet, containerd, OS 예약 | 설치 설정의 `kube-reserved`, `system-reserved` 값 | 설치 설정에서 확인 |
| 퇴거 여유 | 메모리 100Mi, 노드 파일시스템 10%, 이미지 파일시스템 15% (kubelet 기본값) | Kubernetes 기본값 |
| DaemonSet | Cilium, CSI, 로그·모니터링 에이전트가 노드마다 하나씩 뜬다 | |

예: 워커가 4 vCPU, 8GiB 라면 Longhorn V2 만으로 1코어와 2GiB 가 빠져 3코어, 6GiB 에서 시작한다. 스펙이 작은 워커일수록 비율이 크다.

Longhorn 디스크의 쓸 수 있는 용량은 대략 "워커 전체의 디스크 합 ÷ 복제 수" 다. 복제 3, 워커 5대, 디스크가 각 X 라면 5X ÷ 3 이고, 노드 한 대가 빠졌을 때 복제본을 다시 만들 자리까지 두려면 그보다 적게 잡는다.

## 2. 수집 방법

배포 서버(점프 호스트)에서 노드마다 같은 명령을 돌려 파일로 남긴다. 3절부터 8절까지의 명령 블록을 `collect.sh` 하나로 모아 쓴다.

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
- 명령마다 앞에 `echo "### 항목이름"` 을 넣어 두면 `diff` 결과에서 어느 항목이 다른지 바로 보인다.
- 도구가 없어 실패한 명령도 결과에 남긴다. "없음" 도 점검 결과다(8.2).

## 3. 식별, OS, 시간

### 3.1 식별자

```bash
hostname; hostname -f; getent hosts $(hostname)
grep -E '^(NAME|VERSION)=' /etc/os-release
cat /etc/machine-id; cat /sys/class/dmi/id/product_uuid
cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name; systemd-detect-virt
sed -n 's/^InitiatorName=//p' /etc/iscsi/initiatorname.iscsi 2>/dev/null
cat /etc/nvme/hostnqn /etc/nvme/hostid 2>/dev/null
cloud-init status 2>/dev/null; systemctl is-enabled cloud-init 2>/dev/null
```

전 노드의 식별자가 겹치는지는 배포 서버에서 한 번에 본다. 출력이 한 줄이라도 나오면 겹친 것이다.

```bash
for n in $NODES; do ssh $n 'cat /etc/machine-id'; done | sort | uniq -d
for n in $NODES; do ssh $n 'sudo cat /sys/class/dmi/id/product_uuid'; done | sort | uniq -d
for n in $NODES; do ssh $n 'cat /sys/class/net/<NIC>/address'; done | sort | uniq -d
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 호스트명 | 노드마다 다르고 스펙의 이름 규칙과 같다. 소문자, 숫자, `-` 만 쓴다 | 중단 | [문서] kubeadm 이 고유한 호스트명을 요구한다. 같은 이름의 노드는 클러스터에서 한 대로 보인다. 설치 뒤에 호스트명을 바꾸면 노드를 다시 등록해야 한다 |
| 호스트명이 풀리는 주소 | `getent hosts $(hostname)` 의 결과를 적는다 | 기록 | [랩] `::1` 이 나왔다(Kubespray 가 `/etc/hosts` 를 채운 뒤의 값) |
| OS 버전 | 전 노드가 같고 스펙과 같다 | 조건부 | 패키지 버전과 커널이 노드마다 달라져 한 대에서만 나는 문제가 생긴다 |
| machine-id, product_uuid | 노드마다 다르다 | 중단 | [문서] kubeadm. 템플릿에서 복제한 VM 은 같을 수 있다. 고치는 방법은 [INFRA.md](INFRA.md) 6-1 |
| iSCSI initiator 이름 | 파일이 있으면 노드마다 달라야 한다 | 조건부 | 사내 iSCSI 스토리지를 같은 노드에 붙이면 스토리지 쪽에서 노드가 구분되지 않는다. [INFRA.md](INFRA.md) 6-1 |
| NVMe hostnqn, hostid | 파일이 있으면 노드마다 달라야 한다 | 조건부 | Longhorn V2 는 노드 사이를 NVMe/TCP 로 잇는다. [랩] 랩 노드에는 파일이 없었고, 겹쳤을 때의 영향은 확인하지 못했다 |
| 가상화 종류 | 스펙이 말한 플랫폼과 같다 | 기록 | VMware 면 `vmware`, KVM 이면 `kvm` 이 나온다 |
| cloud-init | 켜져 있으면 적는다 | 조건부 | 재부팅 때 호스트명, 네트워크 설정, `/etc/hosts` 를 다시 쓸 수 있다. 무엇을 관리하는지 확인한다 |

### 3.2 시간

```bash
timedatectl | grep -E 'Time zone|synchronized|RTC in local'
grep -E '^(server|pool|makestep|rtcsync)' /etc/chrony.conf
chronyc tracking | grep -E 'Reference|System time|Leap'; chronyc -n sources
cat /sys/devices/system/clocksource/clocksource0/current_clocksource
vmware-toolbox-cmd timesync status 2>/dev/null         # VMware. [미실측]
```

출력 예 (랩):

```text
System clock synchronized: yes
          RTC in local TZ: no
pool 2.rocky.pool.ntp.org iburst
makestep 1.0 3
System time     : 0.000063483 seconds fast of NTP time
Leap status     : Normal
kvm-clock
```

읽는 법: `chronyc sources` 에서 맨 앞이 `^*` 인 줄이 지금 따라가는 서버다. 그런 줄이 없으면 동기가 안 된 것이다. `System time` 이 NTP 와의 차이다.

노드 사이 시각 차이는 배포 서버에서 본다.

```bash
for n in $NODES; do echo "$n $(ssh $n date +%s.%N)"; done
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 동기 상태 | `synchronized: yes`, `^*` 서버가 하나 있다 | 중단 | 인증서의 유효 시각 검사가 실패하고 etcd 가 시각 차이를 경고한다. 로그의 시각이 노드마다 어긋나 장애 분석이 안 된다 |
| NTP 서버 | 전 노드가 같은 사내 서버를 본다. 폐쇄망인데 공개 풀(`pool.ntp.org`)이 남아 있으면 동기가 안 된다 | 중단 | |
| 노드 사이 차이 | 1초 안(이 문서가 정한 기준). 정상이면 몇 ms 안이다 | 중단 | |
| 시간대 | 전 노드가 같다 | 기록 | 로그 시각을 맞춰 읽기 위한 것 |
| clocksource | 전 노드가 같다. 값을 적는다 | 기록 | [랩] `kvm-clock` |
| VMware Tools 시간 동기 | 꺼져 있다(chrony 하나만 시각을 맞춘다) | 조건부 | 두 주체가 시각을 맞추면 시각이 튈 수 있다. [미실측] |

### 3.3 보안 설정과 계정

```bash
getenforce; systemctl is-active firewalld; systemctl is-enabled firewalld
cat /proc/sys/crypto/fips_enabled; update-crypto-policies --show 2>/dev/null
cat /sys/kernel/security/lockdown 2>/dev/null; mokutil --sb-state 2>/dev/null
swapon --show; grep swap /etc/fstab
systemctl is-active dnf-automatic.timer unattended-upgrades 2>/dev/null
findmnt -no OPTIONS -T /tmp; findmnt -no OPTIONS -T /var/tmp; findmnt -no OPTIONS -T /home
grep -r requiretty /etc/sudoers /etc/sudoers.d 2>/dev/null
sshd -T 2>/dev/null | grep -i -E '^(maxsessions|maxstartups|allowtcpforwarding|permitrootlogin) '
systemctl show -p DefaultLimitNOFILE -p DefaultTasksMax
python3 --version
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| SELinux | 상태를 적는다. 전 노드가 같다 | 조건부 | `Enforcing` 이면 설치 도구와 Longhorn 이 그 모드에서 되는지 테스트 클러스터에서 먼저 본다 |
| firewalld | 꺼져 있거나, 켜져 있으면 7.5 의 포트가 열려 있다 | 조건부 | [문서] Kubespray 는 방화벽을 관리하지 않는다. 켜진 채 설치하면 노드 간 통신이 막혀 중간에 멈춘다 |
| FIPS, 암호 정책 | 값을 적는다. 전 노드가 같다 | 기록 | FIPS 가 켜져 있으면 쓰는 이미지와 도구가 지원하는지 확인한다 |
| 커널 lockdown | `[none]` | 조건부 | `confidentiality` 면 eBPF 의 일부 기능이 막히는 것으로 알려져 있다. Secure Boot 가 켜진 환경에서 자동으로 걸릴 수 있다. 이 랩에서는 확인하지 못했다 |
| swap | 꺼져 있고 `/etc/fstab` 에도 없다 | 조건부 | [문서] kubeadm. kubelet 은 기본값에서 swap 이 있으면 뜨지 않는다. 지금 꺼져 있어도 fstab 에 남아 있으면 재부팅 때 켜진다 |
| 자동 업데이트 | 꺼져 있다 | 조건부 | 설치 중 패키지 잠금이 겹쳐 멈춘다. 설치 뒤에는 커널이 노드마다 달라진다 |
| `noexec` 마운트 | 배포 계정의 홈, `/tmp`, `/var/tmp`, containerd 경로에 `noexec` 가 없다 | 조건부 | Ansible 이 노드에 올린 모듈을 실행하지 못한다. 보안 기준으로 걸려 있으면 예외를 받는다 |
| sudo | 배포 계정이 비밀번호 없이 sudo 가 된다. `requiretty` 가 없다 | 중단 | [문서] Kubespray 는 권한 상승이 설정돼 있어야 한다 |
| sshd 동시 세션 | `maxsessions`, `maxstartups` 값을 적는다 | 기록 | Ansible 이 노드에 여러 세션을 동시에 연다. 값이 작으면 간헐적으로 연결이 거절된다 |
| 파일 수 한도 | 값을 적는다 | 기록 | [랩] `DefaultLimitNOFILE=524288` |
| python3 | 있다 | 중단 | Ansible 이 노드에서 python 을 쓴다 |

## 4. 커널

### 4.1 버전과 부팅 설정

```bash
uname -r; cat /proc/cmdline; cat /proc/sys/kernel/tainted
rpm -q kernel | tail -3; grubby --default-kernel          # Debian 계열은 dpkg -l 'linux-image*'
[ -d /sys/firmware/efi ] && echo UEFI || echo BIOS
grep . /sys/devices/system/cpu/vulnerabilities/* | sed 's|.*/||'
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 커널 버전 | 전 노드가 같다 | 조건부 | 한 대에서만 나는 문제의 가장 흔한 원인이다 |
| Cilium 요구 | 5.10 이상. RHEL 8.10 은 4.18 도 된다 | 중단 | [문서] Cilium 1.20.2. 에이전트가 뜨지 않는다 |
| Longhorn V2 요구 | **6.7 이상** | 조건부 | [문서] Longhorn 1.12.1 이 "NVMe/TCP 지원과 안정성" 을 이유로 든다. RHEL 9 계열(5.14)처럼 번호가 낮으면 요구사항에 못 미치는 것으로 적고, 그대로 갈지 결정을 남긴다. 배포판이 기능을 백포트했더라도 문서의 요구는 번호 기준이다 |
| 기본 부팅 커널 | 지금 돌고 있는 커널과 같다 | 조건부 | 다르면 재부팅 뒤 커널이 바뀐다. 커널 패키지가 여러 개 깔려 있을 때 생긴다 |
| 커널 인자 | 전 노드가 같다 | 기록 | hugepage(`hugepagesz=2M hugepages=1024`)를 부팅 인자로 넣었는지 같이 적는다 |
| tainted | `0` | 조건부 | 0 이 아니면 서드파티 모듈(보안 에이전트, 가상화 도구)이 올라가 있다. `lsmod` 로 무엇인지 찾는다 |
| 부팅 방식 | 전 노드가 같다 | 기록 | GRUB 설정 파일 위치가 달라진다 |
| CPU 취약점 완화 | 전 노드가 같다 | 기록 | 완화 설정이 다르면 같은 스펙에서도 성능이 다르다 |

### 4.2 모듈

```bash
for m in overlay br_netfilter nf_conntrack vxlan nvme_tcp vfio_pci uio_pci_generic iscsi_tcp dm_crypt nfsv4; do
  printf '%s: ' $m
  if grep -qw "^$m" /proc/modules; then echo loaded
  elif modinfo $m >/dev/null 2>&1; then echo available
  else echo MISSING; fi
done
ls /etc/modprobe.d/ /etc/modules-load.d/
grep -r -h -E '^(blacklist|install .* /bin/(true|false))' /etc/modprobe.d/
```

읽는 법: `loaded` 는 지금 올라가 있다, `available` 은 파일이 있어 올릴 수 있다, `MISSING` 은 이 커널에 모듈 파일이 없다는 뜻이다.

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| `overlay`, `br_netfilter`, `nf_conntrack`, `vxlan` | MISSING 이 아니다 | 중단 | containerd 가 이미지 층을 못 쌓고, Cilium 이 VXLAN 터널을 못 만든다 |
| `nvme_tcp`, `vfio_pci`, `uio_pci_generic` | MISSING 이 아니다 | 중단 | [문서] Longhorn V2. 최소 설치 OS 는 별도 패키지(`kernel-modules-extra`, `linux-modules-extra`)에 들어 있을 수 있다. 폐쇄망이면 그 패키지가 내부 저장소에 있어야 한다 |
| `nfsv4` | RWX 볼륨이나 NFS 백업을 쓰면 필요하다 | 조건부 | [문서] Longhorn |
| `iscsi_tcp`, `dm_crypt` | V1 볼륨이나 볼륨 암호화를 쓰면 필요하다 | 조건부 | [문서] Longhorn |
| **차단 목록** | 위 모듈이 `/etc/modprobe.d/` 에서 막혀 있지 않다 | 중단 | 보안 기준이 모듈을 `blacklist` 하거나 `install ... /bin/true` 로 막는 경우가 있다. 파일이 있어도 올라가지 않는다. [랩] `sctp`, `l2tp`, `tipc` 가 막혀 있었고 필요한 것과는 겹치지 않았다 |

### 4.3 커널 설정 (eBPF, 터널, 스토리지)

```bash
C=/boot/config-$(uname -r)
for k in BPF BPF_SYSCALL BPF_JIT NET_CLS_BPF NET_CLS_ACT NET_SCH_INGRESS DEBUG_INFO_BTF CGROUP_BPF PERF_EVENTS SCHEDSTATS \
         VXLAN GENEVE FIB_RULES NETFILTER_XT_SET IP_SET NETFILTER_XT_TARGET_TPROXY NETFILTER_XT_MATCH_SOCKET \
         NVME_TCP VFIO_PCI UIO_PCI_GENERIC PSI; do
  printf '%s=%s ' $k "$(sed -n "s/^CONFIG_$k=//p" $C)"
done; echo
ls -l /sys/kernel/btf/vmlinux; stat -fc %T /sys/fs/cgroup; findmnt -no PROPAGATION /
```

출력 예 (랩):

```text
BPF=y BPF_SYSCALL=y BPF_JIT=y NET_CLS_BPF=m NET_CLS_ACT=y NET_SCH_INGRESS=m DEBUG_INFO_BTF=y CGROUP_BPF=y
PERF_EVENTS=y SCHEDSTATS=y VXLAN=m GENEVE=m FIB_RULES=y NETFILTER_XT_SET=m IP_SET=m
NETFILTER_XT_TARGET_TPROXY=m NETFILTER_XT_MATCH_SOCKET=m NVME_TCP=m VFIO_PCI=m UIO_PCI_GENERIC=m PSI=y
cgroup2fs
shared
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| Cilium 이 요구하는 설정 | `y` 또는 `m`. 빈 값이 없다 | 중단 | [문서] Cilium 1.20.2. 배포판 기본 커널이면 대개 다 있다. 직접 만든 커널이나 축소 커널에서 빠진다 |
| BTF | `/sys/kernel/btf/vmlinux` 가 있다 | 중단 | [문서] `CONFIG_DEBUG_INFO_BTF=y` |
| cgroup | `cgroup2fs` | 조건부 | [문서] Kubernetes 는 cgroup v1 을 유지보수 모드로 뒀다. `tmpfs` 가 나오면 v1 이다 |
| 마운트 전파 | `shared` | 중단 | [문서] Longhorn. CSI 가 만든 마운트가 파드에 보이지 않는다 |
| PSI | 값을 적는다 | 기록 | [랩] `CONFIG_PSI=y` 인데도 `/proc/pressure/` 가 없었다. RHEL 계열은 부팅 인자 `psi=1` 이 있어야 켜진다. 필수는 아니다 |

### 4.4 hugepage 와 메모리 설정

```bash
grep -E 'HugePages_Total|HugePages_Free|Hugepagesize' /proc/meminfo
cat /sys/kernel/mm/transparent_hugepage/enabled /sys/kernel/mm/transparent_hugepage/defrag
cat /proc/buddyinfo
sysctl vm.swappiness vm.overcommit_memory vm.max_map_count kernel.numa_balancing
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| hugepage | Longhorn V2 가 도는 노드는 2MiB 페이지 1024개. 설치 전이면 0 이어도 된다 | 조건부 | [문서] Longhorn V2. 누가 언제 넣는지 정해 둔다 |
| 넣는 방법 | 부팅 인자로 넣는다 | 조건부 | [문서] `/sys/...` 로 넣은 값은 재부팅하면 사라진다. 오래 켜 둔 노드는 메모리가 조각나 실행 중에는 1024개를 다 못 잡을 수 있다. `buddyinfo` 의 오른쪽 열(큰 덩어리)이 작으면 그런 상태다 |
| 메모리에서 빠지는 양 | hugepage 2GiB 는 `free` 의 사용량으로 잡힌다 | 기록 | 1.1 의 계산에 넣는다 |
| THP, sysctl | 전 노드가 같다. 값을 적는다 | 기록 | |

### 4.5 sysctl, 방화벽 백엔드, 서비스

```bash
sysctl net.ipv4.ip_forward net.ipv4.conf.all.rp_filter net.bridge.bridge-nf-call-iptables \
       fs.inotify.max_user_watches fs.inotify.max_user_instances fs.aio-max-nr fs.nr_open \
       kernel.pid_max net.core.somaxconn net.ipv4.neigh.default.gc_thresh3 \
       net.ipv4.ip_local_port_range net.ipv4.ip_local_reserved_ports user.max_user_namespaces \
       kernel.panic kernel.panic_on_oops kernel.watchdog_thresh
ls /etc/sysctl.d/
iptables --version; nft list ruleset 2>/dev/null | wc -l; iptables -S 2>/dev/null | wc -l
systemctl is-active kdump tuned multipathd; tuned-adm active 2>/dev/null
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| `ip_forward` | Kubespray 가 켠다. 설치 전에는 0 이어도 된다 | 기록 | [문서] Kubespray |
| 되돌리는 주체 | 보안 기준이나 에이전트가 `ip_forward`, `rp_filter` 를 주기적으로 되돌리지 않는다 | 조건부 | 설치는 되고, 나중에 어느 날 파드 통신이 끊긴다. `/etc/sysctl.d/` 의 파일과 구성 관리 도구를 확인한다 |
| inotify, 파일 수 | 값을 적는다 | 기록 | 파드가 많은 노드에서 `too many open files` 가 나면 이 값을 본다 |
| iptables 백엔드 | 전 노드가 같다(`nf_tables` 또는 `legacy`) | 조건부 | 두 백엔드가 섞이면 규칙이 서로 보이지 않는다 |
| 기존 규칙 | 설치 전인데 규칙이 많으면 누가 넣었는지 본다 | 조건부 | [랩] `nft` 0줄, `iptables -S` 23줄(Cilium 이 넣은 것) |
| multipathd | 꺼져 있다 | 조건부 | [문서] Longhorn 환경 점검이 경고한다. Longhorn 이 만든 장치를 multipath 가 잡으면 볼륨 부착이 실패한다. 사내 SAN 때문에 켜야 하면 Longhorn 장치를 제외하는 설정을 넣는다 |
| kdump | 상태를 적는다 | 기록 | 켜져 있으면 메모리 일부가 예약된다(`crashkernel=`) |
| tuned 프로파일 | 전 노드가 같다 | 기록 | |

### 4.6 부팅 이후 커널 로그

```bash
dmesg -T --level=err,crit,alert,emerg | tail -20
journalctl -k -b --no-pager | grep -c -i -E 'soft lockup|hung_task|blocked for more than|I/O error|task abort|link is down|clocksource'
journalctl -b -p err --no-pager | tail -20
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| `I/O error`, `task abort` | 0 건 | 조건부 | 디스크나 컨트롤러 경로에 문제가 있다. 클러스터를 올리기 전부터 있으면 인프라 문제다 |
| `soft lockup`, `blocked for more than` | 0 건 | 조건부 | VM 이 한동안 멈췄다. 물리 호스트의 CPU 경합이나 스냅샷, 라이브 마이그레이션을 의심한다 |
| `link is down` | 0 건 | 조건부 | NIC 이 끊겼다 붙었다 |
| `clocksource` 경고 | 0 건 | 조건부 | 시계 원본이 불안정해 바뀌었다 |

[랩] 오류 수준 로그는 "Unmaintained driver" 경고뿐이었고 위 패턴은 0 건이었다.

## 5. 컴퓨팅

### 5.1 CPU

```bash
lscpu | grep -E '^(Architecture|CPU\(s\)|Model name|Thread|Core|Socket|NUMA node\(s\)|Hypervisor)'
cat /sys/devices/system/cpu/online /sys/devices/system/cpu/possible
grep -o -w -E 'sse4_2|avx2|aes' /proc/cpuinfo | sort | uniq -c
grep -m1 flags /proc/cpuinfo | md5sum; grep -m1 microcode /proc/cpuinfo
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| vCPU 수 | 스펙과 같다. control plane 은 2개 이상 | 중단 | [문서] kubeadm |
| `online` 과 `possible` | 같다 | 기록 | 다르면 CPU 핫애드가 켜져 있다. VMware 에서 핫애드는 vNUMA 를 끄는 것으로 알려져 있다 [확인] |
| 소켓 × 코어 | 같은 역할의 노드끼리 같다 | 기록 | |
| CPU 모델 | 전 노드의 모델을 적는다 | 기록 | 다르면 물리 호스트 세대가 섞여 있다. 같은 스펙이어도 성능이 다르다 |
| 플래그 해시 | 같은 역할의 노드끼리 `md5sum` 이 같다 | 기록 | 다르면 호스트마다 노출하는 CPU 기능이 다르다 |
| `sse4_2` | 있다(x86_64) | 중단 | [문서] Longhorn V2 의 SPDK 가 요구한다. 개수가 vCPU 수와 같아야 한다 |
| NUMA 노드 수 | 적는다 | 기록 | 2 이상이면 vNUMA 구성을 묻는다 |

### 5.2 메모리

```bash
free -m; grep -E 'MemTotal|MemAvailable|CommitLimit|Committed_AS' /proc/meminfo
lsmod | grep -i balloon
ls /sys/devices/system/memory | grep -c memory
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 메모리 | 스펙과 같다 | 중단 | [문서] kubeadm 2GB 이상, Kubespray control plane 2GB 이상. `MemTotal` 은 커널 예약분과 kdump 예약만큼 스펙보다 작게 나온다. [랩] 8GiB VM 에서 7679MB |
| 벌룬 드라이버 | 모듈이 있으면 예약 여부를 묻는다 | 조건부 | 호스트가 메모리를 회수하면 게스트는 메모리가 갑자기 줄어든 것처럼 보이고 OOM 이 난다 [확인] |
| 여유 | 설치 전인데 사용량이 크면 무엇이 쓰는지 본다 | 기록 | |

### 5.3 자원이 보장되는가

```bash
vmstat 1 10
awk '/^cpu /{print "steal_ticks="$9}' /proc/stat
uptime
```

읽는 법: `vmstat` 의 맨 오른쪽 `st` 열이 steal 이다. 이 VM 이 CPU 를 쓰려 했지만 물리 호스트가 다른 VM 에 주느라 기다린 시간의 비율이다. `/proc/stat` 의 값은 부팅 이후 누적이고, 시간을 두고 두 번 읽어 늘어나는 속도를 본다.

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| steal | 한가한 상태에서 0 에 가깝다 | 조건부 | 계속 0 이 아니면 물리 호스트의 CPU 를 다투고 있다. etcd 의 리더 선출이 흔들리고, Longhorn V2 의 SPDK 가 코어를 제때 못 받아 I/O 가 밀린다 |
| 부하 | 설치 전인데 load 가 높으면 무엇이 도는지 본다 | 기록 | |

VMware 라면 게스트에서 예약과 한도를 볼 수 있다. **[미실측]**

```bash
vmware-toolbox-cmd stat cpures; vmware-toolbox-cmd stat cpulimit
vmware-toolbox-cmd stat memres; vmware-toolbox-cmd stat memlimit
vmware-toolbox-cmd stat balloon; vmware-toolbox-cmd stat swap
```

| 볼 것 | 기준 | 무게 |
|---|---|---|
| CPU, 메모리 예약 | 0 이 아니다. 메모리는 전량 예약이 바람직하다 | 조건부 |
| CPU, 메모리 한도 | 걸려 있지 않다 | 조건부 |
| balloon, swap | 0 | 조건부 |

### 5.4 노드끼리 성능이 같은가 (선택)

스펙이 같아도 물리 호스트에 따라 성능이 다를 수 있다. 같은 계산을 전 노드에서 돌려 비교한다. CPU 를 3초씩 쓴다.

```bash
openssl speed -seconds 3 sha256 2>/dev/null | tail -1
```

맨 오른쪽 숫자(16384바이트 블록의 초당 처리량)를 노드끼리 비교한다. 한 대만 크게 낮으면 그 VM 이 다른 세대의 호스트에 있거나 CPU 를 다투고 있다. 절대값에는 의미를 두지 않는다. [랩] 명령이 돌아가는 것만 확인했다.

## 6. 디스크

### 6.1 구성이 스펙과 같은가

```bash
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,ROTA,DISC-GRAN,SCHED,MODEL,SERIAL,WWN,HCTL
lsblk -o NAME,PHY-SEC,LOG-SEC,MIN-IO,OPT-IO,RA,PTTYPE
lsscsi; cat /sys/class/scsi_host/host*/proc_name
ls -l /dev/disk/by-id/ /dev/disk/by-path/ | awk '{print $9,$10,$11}'
udevadm info -q property /dev/<디스크> | grep -E 'ID_SERIAL|ID_WWN|ID_PATH=|DEVLINKS'
grep -v -E '^#|^$' /etc/fstab
pvs; vgs; lvs; dmsetup ls
```

출력 예 (랩 워커):

```text
NAME    SIZE TYPE FSTYPE MOUNTPOINT ROTA DISC-GRAN SCHED       MODEL         SERIAL      WWN HCTL
sda      30G disk                      0        4K mq-deadline QEMU HARDDISK drive-scsi0     0:0:0:0
└─sda4 28.8G part xfs    /             0        4K mq-deadline
sdb      50G disk xfs    /data01       0        4K mq-deadline QEMU HARDDISK drive-scsi1     0:0:1:0
sdc     100G disk                      0        4K mq-deadline QEMU HARDDISK drive-scsi2     0:0:2:0
vmw_pvscsi
scsi-0QEMU_QEMU_HARDDISK_drive-scsi2 -> ../../sdc
pci-0000:00:05.0-scsi-0:0:2:0 -> ../../sdc
```

읽는 법: `HCTL` 은 컨트롤러 안의 자리(호스트:채널:타깃:LUN)다. `sdX` 이름은 부팅마다 바뀔 수 있지만 HCTL 과 SERIAL 은 그대로다. 위 예에서 `sdc` 는 FSTYPE 과 MOUNTPOINT 가 비어 있는 빈 디스크다. WWN 열이 비어 있어도 SERIAL 이 있으면 by-id 링크가 생긴다.

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 디스크 개수와 크기 | 스펙과 같다 | 중단 | 크기는 `lsblk` 값으로 적는다. 스펙의 2T 가 2TB(1.82TiB)인지 2TiB 인지 구분한다. `blockdev --getsize64` 로 바이트 수를 볼 수 있다 |
| 컨트롤러 | 스펙과 같다 | 기록 | [랩] PVSCSI 는 `proc_name` 이 `vmw_pvscsi` 로 나온다 |
| **고정 경로** | 데이터 디스크마다 `/dev/disk/by-id/` 에 링크가 있다 | 중단 | [랩] PVSCSI 는 부팅마다 `/dev/sdX` 순서가 바뀌었다. `/dev/sdX` 로 등록한 Longhorn 디스크는 재부팅 뒤 다른 디스크를 가리킨다. [LONGHORN-V2-DISK.md](LONGHORN-V2-DISK.md) |
| SERIAL, WWN 열 | 둘 중 하나는 값이 있다 | 중단 | 둘 다 비어 있으면 by-id 링크가 안 생긴다. VMware 는 VM 설정 `disk.EnableUUID=TRUE` 가 있어야 게스트에 디스크 식별자가 보이는 것으로 알려져 있다 [미실측] [확인]. 안 되면 by-path 를 쓰되, 디스크를 붙인 자리가 바뀌면 경로도 바뀐다는 것을 적어 둔다 |
| fstab | `/dev/sdX` 가 아니라 `UUID=` 또는 by-id 로 적혀 있다 | 중단 | 재부팅 뒤 다른 디스크가 마운트되거나 부팅이 멈춘다 |
| 디스크 순서 | 전 노드에서 같은 HCTL 이 같은 용도다 | 조건부 | 한 대만 다르면 디스크를 붙인 순서가 다른 것이다. 자동화가 "두 번째 디스크" 를 가정하면 엉뚱한 디스크를 건드린다 |
| 섹터 크기 | 전 노드가 같다(512 또는 4096) | 기록 | [랩] 물리·논리 모두 512 |
| LVM, dm | 스펙에 없는 볼륨 그룹이나 dm 장치가 없다 | 조건부 | 데이터 디스크가 이미 LVM 으로 잡혀 있으면 빈 디스크가 아니다 |
| `ROTA` | 값을 적는다 | 기록 | VM 에서는 실제 매체와 다르게 나올 수 있어 판단 근거로 쓰지 않는다 |

### 6.2 OS 디스크와 containerd 디스크

```bash
df -hT -x tmpfs -x devtmpfs -x overlay; df -i
for p in / /var/lib/kubelet /var/lib/etcd /var/log /var/lib/longhorn <containerd 데이터 경로>; do
  echo "$p -> $(findmnt -no SOURCE,FSTYPE,OPTIONS -T $p)"
done
xfs_info <containerd 데이터 경로> | grep -o 'ftype=[01]'
systemctl is-enabled fstrim.timer
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| containerd 데이터 경로 | 스펙이 말한 디스크에 마운트돼 있다 | 중단 | 마운트가 빠져 있으면 경로는 있지만 OS 디스크의 디렉터리다. 이미지가 OS 디스크에 쌓여 루트가 찬다. `findmnt -T` 의 SOURCE 가 OS 디스크면 마운트가 안 된 것이다 |
| 파일시스템 | xfs 면 `ftype=1` | 중단 | 0 이면 overlayfs 를 쓸 수 없다. 파일시스템을 다시 만들어야 한다. [랩] `ftype=1` |
| `/var/lib/kubelet`, `/var/log` | 어느 디스크에 있는지와 여유를 적는다 | 조건부 | kubelet 은 노드 파일시스템 여유가 기본 10% 아래로 내려가면 파드를 퇴거한다. emptyDir 와 컨테이너 로그가 여기에 쌓인다 |
| `/var/lib/etcd` (control plane) | 어느 디스크에 있는지 적는다 | 조건부 | 6.4 의 쓰기 지연을 이 디스크에서 잰다 |
| `/var/lib/longhorn` | 어느 디스크에 있는지 적는다 | 기록 | V2 볼륨 데이터는 블록 디스크에 가지만 Longhorn 의 작업 파일은 이 경로에 놓인다 |
| inode | `df -i` 사용률을 적는다 | 기록 | 작은 파일이 많은 이미지에서 용량보다 inode 가 먼저 찬다 |
| 마운트 옵션 | containerd 경로와 `/var` 에 `noexec`, `nosuid` 가 없다 | 조건부 | 컨테이너 안의 실행 파일이 실행되지 않는다 |
| LVM 이면 여유 | 볼륨 그룹에 남은 공간을 적는다 | 기록 | 루트가 찼을 때 늘릴 수 있는지 |

### 6.3 Longhorn V2 용 디스크

```bash
D=/dev/disk/by-id/<Longhorn 용 디스크>
lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,PTTYPE $D
blkid -p $D; wipefs -n $D            # 둘 다 읽기만 한다. 아무것도 안 나와야 한다
blockdev --getsize64 $D
S=/sys/block/$(basename $(readlink -f $D))
cat $S/queue/{rotational,write_cache,max_sectors_kb,nr_requests,read_ahead_kb,scheduler}
cat $S/device/{queue_depth,timeout}
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 상태 | **파일시스템도 파티션도 마운트도 없는 빈 블록 장치다** | 중단 | [문서] Longhorn V2 "Raw block disks". V2 는 디스크를 통째로 쓴다. 스펙에 마운트 경로가 적혀 있으면 마운트된 파일시스템인지 빈 디스크인지 먼저 확인하고, 파일시스템이 있으면 누가 지울지 정한다 |
| 이전 데이터 | 다른 클러스터에서 쓰던 디스크가 아니다 | 중단 | SPDK 가 쓴 흔적은 `blkid`, `wipefs` 에 안 보인다. 재사용 디스크면 [NODE-RESET-TWO-WAYS.md](../pve-hz-lab/NODE-RESET-TWO-WAYS.md) 의 방법으로 지웠는지 확인한다 |
| 크기 | 워커마다 같다 | 조건부 | 다르면 작은 노드가 먼저 찬다 |
| `DISC-GRAN` | 값을 적는다 | 기록 | 0 이 아니면 discard 가 된다. 씬 프로비저닝 여부는 가상화 담당자에게 묻는다 [확인] |
| 큐 깊이, 타임아웃, 스케줄러 | 전 노드가 같다 | 기록 | [랩] 큐 깊이 254, 타임아웃 30, `mq-deadline`. VMware Tools 가 타임아웃을 180초로 올리는 것으로 알려져 있다 [미실측] |

### 6.4 etcd 가 놓일 디스크의 쓰기 지연 (control plane)

etcd 는 쓰기마다 `fdatasync` 를 기다린다. etcd 문서가 권하는 방법대로 fio 로 잰다. `fio` 패키지가 필요하고, 22MB 파일을 만들었다가 지운다.

```bash
mkdir -p /var/tmp/fio-precheck
fio --rw=write --ioengine=sync --fdatasync=1 --directory=/var/tmp/fio-precheck --size=22m --bs=2300 --name=etcd-wal
rm -rf /var/tmp/fio-precheck
```

출력 예 (랩 control plane):

```text
  fsync/fdatasync/sync_file_range:
    sync (usec): min=267, max=19791, avg=593.71, stdev=352.51
    sync percentiles (usec):
     | 90.00th=[  791], 95.00th=[  881],
     | 99.00th=[ 1467], 99.50th=[ 1942], 99.90th=[ 3687], 99.95th=[ 4752],
```

읽는 법: `sync percentiles` 의 `99.00th` 가 p99 다. 단위는 마이크로초이고 10000 이 10ms 다. 위 예는 p99 가 약 1.5ms 다. `max` 가 p99 보다 훨씬 크면 가끔 크게 튀는 디스크다.

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| fdatasync p99 | 10ms(10000 usec) 아래 | 중단 | [문서] etcd `wal_fsync_duration_seconds` p99 < 10ms. 넘으면 리더가 heartbeat 를 제때 못 보내 선출이 반복되고 API 서버가 느려진다 |
| 반복 | 시간대를 바꿔 3번 이상 | | 공유 데이터스토어는 다른 VM 의 부하에 따라 달라진다. 백업 시간대에도 한 번 잰다 |
| 위치 | `/var/lib/etcd` 가 놓일 파일시스템 | | `--directory` 를 그 파일시스템 안으로 준다 |
| 세 대 비교 | control plane 3대의 값이 비슷하다 | 조건부 | 한 대만 느리면 그 VM 의 데이터스토어가 다르다 |

fio 가 없을 때의 대안. p99 는 안 나오고 평균만 나온다.

```bash
mkdir -p /var/tmp/pc && dd if=/dev/zero of=/var/tmp/pc/t bs=4k count=1000 oflag=dsync; rm -rf /var/tmp/pc
```

걸린 시간 ÷ 1000 이 쓰기 한 번의 평균 지연이다. [랩] 0.72초, 즉 평균 0.72ms.

### 6.5 Longhorn 용 디스크의 성능 (선택)

읽기 시험은 안전하다. **쓰기 시험은 디스크 내용을 덮어쓰므로 빈 디스크가 확실할 때만 한다.**

```bash
# 읽기만: 안전하다. fio 가 없어도 된다
dd if=$D of=/dev/null bs=1M count=1024 iflag=direct
# 읽기만: fio
fio --name=r --filename=$D --direct=1 --rw=randread --bs=4k --iodepth=32 --ioengine=libaio --runtime=30 --time_based --readonly
# 쓰기: 빈 디스크에서만
fio --name=w --filename=$D --direct=1 --rw=randwrite --bs=4k --iodepth=32 --ioengine=libaio --runtime=30 --time_based
```

| 볼 것 | 기준 | 무게 |
|---|---|---|
| 워커끼리 비교 | 값이 비슷하다. 한 대만 크게 낮으면 그 VM 이 다른 데이터스토어나 다른 정책에 놓인 것이다 | 조건부 |
| 지연 | fio 출력의 `clat percentiles` 에서 p99 를 적는다 | 기록 |

합격선 숫자는 정하지 않았다. Longhorn 문서는 IOPS 보다 지연이 볼륨 안정성에 더 중요하다고 적는다. [랩] `dd` 읽기는 돌렸다. 씬 프로비저닝된 빈 디스크는 읽을 것이 없어 비현실적으로 빠르게 나오므로(랩 2.3GB/s) 읽기 값만으로 판단하지 않는다. fio 두 명령은 돌려 보지 않았다.

## 7. 네트워크

### 7.1 NIC 와 주소

```bash
ip -br link; ip -br -4 addr; ip route; ip rule; ip -6 addr
nmcli -t -f DEVICE,TYPE,STATE,CONNECTION dev
I=<클러스터 NIC>
ethtool -i $I | head -3; ethtool $I | grep -E 'Speed|Duplex|Link detected'
ethtool -l $I; ethtool -g $I
ethtool -k $I | grep -E '^(tcp-segmentation-offload|generic-segmentation-offload|generic-receive-offload|large-receive-offload|tx-udp_tnl-segmentation|rx-udp-gro-forwarding):'
ip -s link show $I; ethtool -S $I | grep -i -E 'drop|err|miss'
cat /proc/net/bonding/* 2>/dev/null
sysctl net.ipv4.conf.$I.rp_filter net.ipv6.conf.all.disable_ipv6 net.ipv4.tcp_mtu_probing
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| NIC 개수와 이름 | 스펙과 같고 전 노드가 같다 | 조건부 | 이름이 다르면 인벤토리의 NIC 변수를 노드마다 따로 줘야 한다. `preflight.yml` 이 NIC 이름과 주소를 검사한다 |
| NIC 이 둘 이상 | 어느 NIC 이 클러스터용인지, 기본 경로가 어느 쪽인지 적는다 | 조건부 | kubelet 과 Cilium 이 다른 NIC 의 주소를 노드 IP 로 잡을 수 있다 |
| MAC | 노드마다 다르다 | 중단 | [문서] kubeadm |
| IP, 프리픽스, 게이트웨이 | 스펙과 같다. 기본 경로가 하나다 | 중단 | |
| 주소 할당 방식 | 고정이다 | 중단 | DHCP 로 받은 주소가 바뀌면 etcd 와 인증서가 깨진다. `nmcli -f ipv4.method con show <연결>` 이 `manual` 인지 본다 |
| `ip rule` | 설치 전에는 기본 세 줄(`local`, `main`, `default`)뿐이다 | 조건부 | 정책 라우팅이 이미 있으면 누가 넣었는지 확인한다 |
| 드라이버 | 스펙과 같다. VMware 는 `vmxnet3` | 조건부 | `e1000` 계열이면 성능이 낮다. 바꿔 달라고 한다 [미실측] |
| 속도 | 스펙과 같다 | 기록 | 가상 NIC 은 `Unknown` 으로 나올 수 있다. 실제 대역폭은 7.4 에서 잰다 |
| MTU | 전 노드가 같다 | 중단 | 7.3 에서 실제로 통과하는지 본다 |
| 오류, drop | 0 이거나 늘지 않는다. 시간을 두고 두 번 본다 | 조건부 | 늘고 있으면 수신 버퍼가 작거나 호스트 쪽에서 버리고 있다 |
| 큐 수 | 적는다 | 기록 | 1 이면 한 코어가 수신을 다 처리한다. [랩] 1 |
| 링 버퍼 | 적는다 | 기록 | vmxnet3 는 기본값이 작아 늘리는 경우가 있다 [미실측] |
| 오프로드 | 전 노드가 같다. TSO, GSO, GRO 가 켜져 있다 | 기록 | [랩] `tx-udp_tnl-segmentation: off [fixed]`. VXLAN 안쪽 패킷의 분할을 NIC 이 못 해 준다는 뜻이다 |
| IPv6 | 켜져 있는지 적는다 | 기록 | 끈 환경이면 설치 설정도 IPv4 전용으로 맞춘다 |

### 7.2 주소가 겹치지 않는가

```bash
arping -D -c2 -I $I <자기 IP>; echo "rc=$?"     # rc=0 이면 같은 주소를 쓰는 다른 장비가 없다
ip route get <Pod 대역의 주소 하나>; ip route get <Service 대역의 주소 하나>
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 주소 중복 | `arping -D` 가 응답 0 건 | 중단 | 같은 IP 를 쓰는 장비가 있으면 통신이 간헐적으로 끊긴다. [랩] 응답 0 건, rc=0 |
| Pod, Service 대역 | 노드 대역, 사내 다른 대역(저장소, NTP, DNS, 사용자 망, 다른 클러스터)과 겹치지 않는다 | 중단 | 겹치는 사내 주소로 가는 통신이 클러스터 안에서 사라진다. 설치 뒤에는 대역을 바꿀 수 없어 다시 설치해야 한다. 설치 전에는 `ip route get` 이 기본 경로로 나가야 한다 |
| 네트워크팀 확인 | 쓸 대역을 네트워크팀이 비워 둔 것인지 확인받는다 | 중단 | 노드에서 보이지 않는 먼 대역과의 겹침은 노드 안에서 알 수 없다 [확인] |

### 7.3 노드 사이 연결 (전 노드 쌍)

```bash
for n in <다른 노드 IP 전부>; do
  ping -c 200 -i 0.01 -q $n | tail -2
  ping -c1 -W1 -M do -s $((MTU-28)) $n >/dev/null && echo "$n mtu ok" || echo "$n mtu FAIL"
  tracepath -n $n | tail -1
  ip neigh show $n
done
```

출력 예 (랩):

```text
200 packets transmitted, 200 received, 0% packet loss, time 2188ms
rtt min/avg/max/mdev = 0.123/0.224/3.026/0.205 ms
     Resume: pmtu 1500 hops 1 back 1
```

읽는 법: `-M do` 는 패킷을 쪼개지 말라는 뜻이고 `-s` 는 ICMP 데이터 크기다. IP 헤더 20 과 ICMP 헤더 8 을 더하면 MTU 가 된다(1500 이면 1472). `hops 1` 이면 같은 L2 구간이다. `ip neigh` 에 상대의 MAC 이 보이면 라우터를 거치지 않는다.

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| ping | 전 쌍이 된다 | 중단 | [문서] Cilium 은 노드 간 ICMP 로 상태를 본다 |
| 손실 | 200개 중 0 | 조건부 | 한두 개라도 빠지면 다시 재서 반복되는지 본다 |
| 왕복 지연 | 같은 망이면 평균 1ms 아래가 보통이다. `max` 와 `mdev` 도 적는다 | 조건부 | etcd 와 Longhorn 복제가 쓰기마다 다른 노드의 응답을 기다린다. 한 쌍만 크면 그 노드가 다른 호스트나 다른 구간에 있다 |
| MTU 통과 | NIC MTU 크기의 패킷이 통과한다 | 중단 | 실패하면 중간 구간의 MTU 가 더 작다. 작은 요청은 되고 큰 전송(이미지 pull, 볼륨 복제)만 멈추는 증상이 된다. VXLAN 은 50바이트를 더 써서 파드 MTU 는 NIC MTU − 50 이 된다 |
| 홉 수 | 전 쌍이 같다 | 기록 | 노드가 여러 서브넷에 걸쳐 있으면 중간 라우터와 방화벽이 변수다 |

[랩] 지연 평균 0.22ms, `-s 1472` 통과, `-s 1473` 은 "Message too long".

### 7.4 대역폭 (선택, 패키지 필요)

`iperf3` 가 필요하다. 한 노드에서 서버를, 다른 노드에서 클라이언트를 돌린다.

```bash
iperf3 -s -1                         # 받는 노드. 한 번 받고 끝난다
iperf3 -c <받는 노드 IP> -t 30        # 보내는 노드. 연결 1개
iperf3 -c <받는 노드 IP> -t 30 -P 4   # 연결 4개
```

마지막 `receiver` 줄의 Gbit/s 가 스펙의 NIC 속도에 가까운지, `Retr`(재전송)이 많은지 본다. 설치 뒤의 파드 경로 측정은 [TEST-CLUSTER-CHECKLIST.md](TEST-CLUSTER-CHECKLIST.md) N1 에 있다. 이 절의 명령은 랩에서 돌려 보지 않았다.

### 7.5 포트: 이미 쓰는 것과 막힌 것

이미 쓰고 있는 포트를 본다.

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

노드 사이 방화벽을 본다. 설치 전에는 포트를 듣는 프로세스가 없어서 접속 성공 여부만으로는 알 수 없다. 거절과 무응답을 구분한다.

```bash
for p in 6443 2379 2380 10250 4240; do
  timeout 2 bash -c "</dev/tcp/<상대 노드 IP>/$p" 2>/dev/null; echo "$p rc=$?"
done
```

| 결과 | 뜻 |
|---|---|
| `rc=0` | 연결됨. 이미 무엇인가 듣고 있다 |
| `rc=1` | 거절(RST). 경로는 열려 있고 듣는 프로세스가 없다. 설치 전에는 이것이 정상이다 |
| `rc=124` | 2초 동안 무응답. **중간에서 막고 있다.** 방화벽이나 보안 그룹을 확인한다 |

[랩] 듣는 프로세스가 있는 포트는 rc=0, 없는 포트는 rc=1 로 나왔다. rc=124 는 랩에 막는 장비가 없어 보지 못했다.

UDP 8472(VXLAN)는 위 방법으로 볼 수 없다. 한쪽에서 받고 다른 쪽에서 보낸다. `python3` 만 있으면 된다. 1400바이트를 보내 큰 UDP 패킷이 통과하는지도 같이 본다.

```bash
# 받는 노드
python3 -c "
import socket
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(('',8472)); s.settimeout(10)
d,a=s.recvfrom(65535); print('받음',len(d),'바이트')"

# 보내는 노드
python3 -c "
import socket
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.sendto(b'x'*1400,('<받는 노드 IP>',8472)); print('보냄')"
```

받는 쪽에 "받음 1400 바이트" 가 나오면 통과한 것이고, 10초 뒤 timeout 오류가 나면 막힌 것이다. [랩] 다른 포트 번호로 돌려 "받음 1400 바이트" 를 확인했다(랩은 Cilium 이 8472 를 이미 쓰고 있었다).

열어야 하는 포트 전체는 [INFRA.md](INFRA.md) 4절에 있다. control plane ↔ worker, worker ↔ worker 방향을 모두 본다.

### 7.6 노드에서 바깥으로

```bash
grep -v '^#' /etc/resolv.conf; cat /etc/hosts
time getent hosts <레지스트리 이름>
curl -sS -o /dev/null -w '%{http_code} %{time_total}\n' https://<레지스트리>/v2/
echo | openssl s_client -connect <레지스트리>:443 -servername <레지스트리> 2>/dev/null | openssl x509 -noout -issuer -enddate
dnf repolist 2>/dev/null || apt-get update --print-uris 2>/dev/null | head -3
env | grep -i proxy; grep -i proxy /etc/environment /etc/dnf/dnf.conf 2>/dev/null
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| DNS 서버 | nameserver 가 3개 이하이고 사내 DNS 다 | 중단 | resolv.conf 는 3개까지만 쓴다 |
| 이름 풀이 | 레지스트리와 노드 이름이 풀린다. 응답 시간을 적는다 | 중단 | 느리면(초 단위) 첫 번째 DNS 서버가 죽어 있을 수 있다 |
| 이미지 저장소 | `curl` 이 200 또는 401 을 돌려준다 | 중단 | 이미지를 못 받아 설치가 멈춘다 |
| 저장소 인증서 | `curl` 이 인증서 오류 없이 된다. 발급자와 만료일을 적는다 | 중단 | 사내 CA 가 노드에 없으면 containerd 가 pull 을 거부한다 |
| 패키지 저장소 | 사내 저장소가 보이고 받을 수 있다 | 중단 | |
| 프록시 변수 | 있으면 적는다 | 조건부 | 노드 대역, Pod 대역, Service 대역, 내부 저장소가 `no_proxy` 에 들어가야 한다. 빠지면 클러스터 내부 통신이 프록시로 나간다 |
| `/etc/hosts` | 손으로 넣은 줄이 있으면 적는다 | 기록 | 전 노드가 같은지 본다 |

## 8. 이미 깔려 있는 것과 준비물

### 8.1 이전 설치의 흔적

```bash
rpm -qa | grep -E -i 'docker|podman|containerd|kube|cri-o|runc'
ls /etc/kubernetes /var/lib/etcd /var/lib/kubelet /etc/cni/net.d /var/lib/longhorn 2>/dev/null
ip -br link | grep -E 'cilium|lxc|cni|flannel|docker|vxlan'; ls /sys/fs/bpf
dmsetup ls; iscsiadm -m session 2>/dev/null; nvme list-subsys 2>/dev/null
systemctl list-units --type=service --state=running --no-pager
ps -eo comm --sort=comm | uniq -c | sort -rn | head -30
```

| 볼 것 | 기준 | 무게 | 어긋나면 |
|---|---|---|---|
| 쿠버네티스, CNI 의 파일과 인터페이스 | 없다 | 중단 | 다른 클러스터에서 쓰던 노드면 옛 인증서와 CNI 설정이 새 설치와 섞인다. [NODE-RESET-TWO-WAYS.md](../pve-hz-lab/NODE-RESET-TWO-WAYS.md) 의 절차로 지운 뒤 받는다 |
| 스토리지 세션 | 스펙에 없는 iSCSI, NVMe 세션과 dm 장치가 없다 | 조건부 | |
| 다른 컨테이너 런타임 | docker, podman 이 있으면 적는다 | 조건부 | containerd 패키지 버전이 겹치거나 소켓이 충돌한다 |
| 실행 중인 서비스 | 같은 역할의 노드끼리 목록이 같다 | 기록 | |
| 보안 에이전트 | 백신, EDR, 감사 에이전트의 이름을 적는다 | 조건부 | 커널 모듈을 올리거나 파일 접근을 가로채는 종류는 containerd 와 eBPF 에 영향을 줄 수 있다. 예외 경로(containerd 데이터, kubelet, Longhorn)를 보안 담당자와 정한다 [확인] |

### 8.2 필요한 도구가 있는가

```bash
for t in python3 curl tar socat conntrack ethtool chronyc dmsetup findmnt blkid lsblk awk grep \
         mount.nfs4 nvme iscsiadm cryptsetup arping tracepath openssl fio iperf3 lsscsi; do
  printf '%s: ' $t; command -v $t || echo 없음
done
```

| 도구 | 누가 요구하는가 | 없으면 |
|---|---|---|
| `python3` | Ansible | 설치 불가 |
| `bash curl findmnt grep awk blkid lsblk` | [문서] Longhorn | Longhorn 설치 요구사항 미달 |
| `dmsetup` | [문서] Longhorn V2 볼륨 | 볼륨을 붙이지 못한다 |
| `mount.nfs4` | [문서] Longhorn RWX, NFS 백업 | 그 기능을 쓸 때만 |
| `nvme` (nvme-cli) | V2 의 문제를 볼 때 쓰는 도구 | 설치는 되지만 장애 때 볼 수단이 없다 |
| `socat conntrack ethtool` | kubeadm 사전 검사가 찾는 도구 | Kubespray 가 설치한다. 폐쇄망이면 내부 저장소에 있어야 한다 |
| `fio iperf3` | 이 문서의 6.4, 6.5, 7.4 | 해당 항목을 "확인 불가" 로 적는다 |

[랩] 워커에 `fio`, `iperf3`, `nvme`, `iscsiadm`, `cryptsetup`, `nc` 가 없었다.

### 8.3 폐쇄망 준비물

설치에 쓸 것이 내부 저장소에 다 있는지 설치 전에 확인한다. 설치 도중에 하나가 빠진 것을 알게 되면 그 자리에서 멈춘다.

| 종류 | 확인할 것 |
|---|---|
| 바이너리 | kubeadm, kubelet, kubectl, etcd, containerd, runc, crictl, CNI 플러그인, helm 을 Kubespray 가 받을 주소 |
| 이미지 | kube-apiserver 등 control plane, pause, CoreDNS, nginx(워커의 API 프록시), Cilium 과 operator, Longhorn 전체, CSI 사이드카 |
| 차트 | Cilium, Longhorn 과 그 위에 올릴 것 |
| OS 패키지 | `kernel-modules-extra`(필요한 경우), `nvme-cli`, `nfs-utils`, `device-mapper`, `fio`, `iperf3` |
| 버전 | 위의 것들이 설치할 버전과 정확히 같은 태그로 있다 |

이미지가 실제로 받아지는지는 노드에서 한 장만 받아 본다(containerd 가 이미 있다면).

## 9. VMware 에서만 보는 것

전부 **[미실측]** 이다. 랩이 KVM 이라 돌려 보지 못했다. 알려진 동작을 적은 것이므로 운영 노드에서 처음 돌릴 때 출력을 확인한다.

```bash
systemctl is-active vmtoolsd; rpm -q open-vm-tools; vmware-toolbox-cmd -v
lsmod | grep -E 'vmxnet3|vmw_pvscsi|vmw_balloon'
vmware-toolbox-cmd timesync status
vmware-toolbox-cmd stat cpures; vmware-toolbox-cmd stat memres; vmware-toolbox-cmd stat balloon
dmidecode -s system-product-name; dmidecode -s bios-version
```

| 볼 것 | 기준 | 무게 |
|---|---|---|
| open-vm-tools | 깔려 있고 돌고 있다. 전 노드가 같은 버전이다 | 조건부 |
| 드라이버 | NIC 은 `vmxnet3`, 디스크 컨트롤러는 `vmw_pvscsi` | 조건부 |
| Tools 시간 동기 | 꺼져 있다 | 조건부 |
| 예약, 벌룬 | 5.3 의 표 | 조건부 |
| 디스크 식별자 | 6.1 의 SERIAL, WWN | 중단 |

## 10. 재부팅 뒤 다시 보기

설치 전에 노드를 한 번 재부팅하고 아래가 그대로인지 본다. 설치 뒤에 처음 재부팅해서 알게 되면 고치기가 훨씬 어렵다. 재부팅 전에 2절의 수집을 한 번 하고, 재부팅 뒤에 한 번 더 해서 `diff` 한다.

```bash
for n in $NODES; do ssh $n 'sudo bash -s' < ../../collect.sh > $n.after.txt 2>&1; diff $n.txt $n.after.txt; done
```

| 볼 것 | 명령 | 무게 | 어긋나면 |
|---|---|---|---|
| 디스크 이름과 용도의 짝 | `lsblk -dno NAME,SIZE,SERIAL,HCTL` | 중단 | `/dev/sdX` 가 바뀌어도 SERIAL, HCTL, by-id, 마운트가 같으면 된다 |
| 마운트 | `findmnt` 에 fstab 의 것이 전부 있다 | 중단 | 빠진 마운트는 빈 디렉터리로 남아 조용히 OS 디스크를 쓴다 |
| 커널 | `uname -r` 이 재부팅 전과 같다 | 조건부 | |
| swap | 다시 켜지지 않았다 | 조건부 | |
| 주소, 경로, DNS | 그대로다 | 중단 | cloud-init 이나 NetworkManager 가 다시 쓴 것이 없는지 |
| 호스트명 | 그대로다 | 중단 | |
| 시간 동기 | 부팅 뒤 몇 분 안에 동기된다 | 중단 | |
| 모듈, hugepage, sysctl | 미리 넣어 둔 것이 남아 있다 | 조건부 | |
| 부팅 시간 | 평소와 비슷하다 | 기록 | 크게 늘었으면 `systemd-analyze blame` 으로 무엇이 기다리는지 본다 |

[랩] PVSCSI 컨트롤러의 노드에서 재부팅마다 `sdX` 순서가 바뀌는 것을 봤다. by-id 와 UUID 로 등록한 뒤에는 문제가 없었다.

## 11. 노드 안에서는 알 수 없는 것

가상화 담당자에게 물어서 답을 받아 둔다. 요청문 견본은 [INFRA.md](INFRA.md) 6-11 에 있다.

| 항목 | 왜 필요한가 |
|---|---|
| VM 이 놓인 물리 호스트와 분산 규칙 | control plane 3대가 한 호스트에 있으면 호스트 한 대 고장에 클러스터가 선다. 워커도 Longhorn 복제본 3벌이 서로 다른 호스트에 놓여야 의미가 있다 |
| CPU, 메모리 예약과 오버커밋 비율 | 스펙의 숫자가 보장되는지 |
| CPU, 메모리 핫애드 설정 | vNUMA 와 관련된다 |
| 디스크가 놓인 데이터스토어와 저장 정책 | 데이터스토어가 이미 이중화돼 있으면 Longhorn 복제와 겹쳐 실제 사본 수가 곱해진다 |
| 씬 프로비저닝 여부, 데이터스토어 여유 감시 주체 | 데이터스토어가 차면 VM 이 멈춘다 |
| `disk.EnableUUID` 설정 | 6.1 의 고정 경로 |
| 라이브 마이그레이션, 스냅샷, 이미지 백업 정책과 그때 멈추는 시간 | Longhorn V2 와 etcd 가 멈춤에 민감하다. [V2-ON-VM-KNOWN-ISSUES.md](V2-ON-VM-KNOWN-ISSUES.md) |
| 자동 재배치(DRS 같은 기능)가 이 VM 들을 옮기는지 | 위와 같다 |
| 가상 스위치의 MTU, 보안 정책, 같은 서브넷 VM 사이 방화벽 | 7.3, 7.5 |
| 템플릿에서 복제한 뒤 식별자를 다시 만드는지 | 3.1 |
| VM 하드웨어 버전, Tools 버전 | 전 노드가 같은지 |

네트워크·보안 담당자에게 묻는 것.

| 항목 | 왜 필요한가 |
|---|---|
| Pod, Service 대역이 사내에서 비어 있는지 | 7.2 |
| 노드 사이, 노드와 저장소·NTP·DNS 사이의 방화벽 규칙 | 7.5, 7.6 |
| 노드에 깔린 보안 에이전트와 예외 경로 | 8.1 |
| sysctl, 모듈을 되돌리는 보안 기준 점검 주기 | 4.2, 4.5 |

## 12. 판정과 보고

- **중단** 항목이 하나라도 불일치면 설치하지 않는다. 고친 뒤 그 노드를 처음부터 다시 점검한다.
- **조건부** 항목의 불일치는 고치거나, 누가 언제 어떤 이유로 받아들였는지를 적는다.
- **확인 불가** 는 통과가 아니다. 답을 받을 때까지 미결로 둔다.
- 결과 파일(`precheck/<날짜>/<노드>.txt`)과 1절의 대조표를 남긴다. 설치 뒤에 문제가 생기면 "처음부터 그랬는지" 를 이것으로 가른다.

보고 양식.

| 노드 | 중단 불일치 | 조건부 불일치 | 확인 불가 | 조치 담당 | 재점검일 |
|---|---|---|---|---|---|
| m1 | | | | | |
| wk1 | | | | | |

불일치 한 건마다 적을 것.

| 항목 | 내용 |
|---|---|
| 노드와 절 번호 | 예: wk3, 6.1 |
| 스펙의 값과 잰 값 | 명령과 출력을 그대로 붙인다 |
| 다른 노드와의 차이 | 이 노드만인지, 전부인지 |
| 영향 | 이 문서의 "어긋나면" |
| 요청할 곳 | 가상화, 네트워크, 보안, OS 담당 |

`preflight.yml` 이 이 목록 중 NIC 이름과 주소, 식별자 중복, 시간 동기, swap 을 설치 직전에 자동으로 본다. 이 문서는 그보다 넓고, 사람이 스펙과 대조하는 용도다.

## 13. 근거

| 내용 | 출처 |
|---|---|
| 메모리 2GB, control plane CPU 2개, 고유한 호스트명·MAC·product_uuid, 포트 | Kubernetes 문서 "Installing kubeadm", "Ports and Protocols" |
| cgroup v2, 커널 요구사항, PSI | Kubernetes 문서 "Linux Kernel Version Requirements" |
| control plane 2GB, worker 1GB, IPv4 forwarding, 방화벽을 관리하지 않음, 권한 상승 | Kubespray v2.30.0 `README.md` Requirements |
| 커널 5.10 이상(RHEL 8.10 은 4.18), 커널 설정 목록, UDP 8472, TCP 4240, ICMP | Cilium v1.20.2 `Documentation/operations/system_requirements.rst` |
| SSE4.2, 커널 6.7 이상, 모듈 3종, hugepage 1024 × 2MiB 와 부팅 인자, 빈 블록 디스크, 노드당 CPU 1코어와 메모리 2GiB, 필요한 도구, 마운트 전파, multipathd, NFSv4 | Longhorn 1.12.1 문서 "Installation Requirements", "Best Practices" |
| WAL fsync p99 10ms 미만, backend commit p99 25ms 미만, fio 로 확인 | etcd v3.5 문서 "Hardware recommendations", "FAQ" |
| fio 명령(`--fdatasync=1 --size=22m --bs=2300`) | etcd 문서가 가리키는 fio 사용 글의 명령. 랩에서 돌려 출력 형식을 확인했다 |

버전이 다르면 요구사항도 다를 수 있다. 설치할 Kubespray, Cilium, Longhorn 의 버전이 정해지면 그 버전의 문서로 다시 대조한다.
