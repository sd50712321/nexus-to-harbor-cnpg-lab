#!/usr/bin/env bash
# 클러스터에서 뗀 워커 노드를 "다른 클러스터에 다시 붙일 수 있는 상태" 로 되돌린다.
# 패키지(kubelet, containerd, iscsi, nvme-cli)와 /etc/containerd 는 남긴다. 노드 안에서 root 로 실행한다.
# 절차와 실측은 notes/NODE-RESET-TWO-WAYS.md.
#
# 재부팅하는 길 (권장):
#   node-reset.sh pre                         # reset, 서비스 끄기, 부팅 때 되살아나는 설정 지우기
#   reboot
#   WIPE_DISK=/dev/disk/by-id/... node-reset.sh post   # 파일 삭제, 디스크 지우기
#
# 재부팅하지 않는 길:
#   WIPE_DISK=/dev/disk/by-id/... node-reset.sh live   # 위 둘 + 살아 있는 것을 손으로 끊기
#
# KEEP_V2=1  받는 클러스터도 Longhorn V2 를 쓰면 hugepage·모듈 설정을 남긴다.
# WIPE_DISK  를 주지 않으면 디스크는 건드리지 않는다.
set -u
MODE="${1:-}"; WIPE_DISK="${WIPE_DISK:-}"; KEEP_V2="${KEEP_V2:-0}"
say() { echo "[$(date -u +%T)] $*"; }
[ "$(id -u)" = 0 ] || { echo "root 로 실행"; exit 1; }
case "$MODE" in pre|post|live) ;; *) echo "사용: node-reset.sh pre|post|live"; exit 1;; esac

check_disk() {
  [ -n "$WIPE_DISK" ] || return 0
  real=$(readlink -f "$WIPE_DISK")
  root_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null)
  [ -b "$real" ] || { echo "WIPE_DISK 가 블록 장치가 아니다: $WIPE_DISK"; exit 1; }
  [ "$(lsblk -dno TYPE "$real")" = disk ] || { echo "WIPE_DISK 가 disk 가 아니다 (파티션?). 중단"; exit 1; }
  [ "/dev/$root_disk" != "$real" ] || { echo "WIPE_DISK 가 OS 디스크다. 중단"; exit 1; }
  lsblk -no MOUNTPOINT "$real" | grep -q . && { echo "WIPE_DISK 에 마운트된 것이 있다. 중단"; exit 1; }
  lsblk -no FSTYPE "$real" | grep -q . && { echo "WIPE_DISK 에 파일시스템·LVM 서명이 있다. Longhorn V2 디스크가 아니다. 중단"; exit 1; }
  return 0
}

reset_and_disable() {
  say "kubeadm reset, kubelet·containerd 끄기"
  if command -v kubeadm >/dev/null; then kubeadm reset -f >/dev/null 2>&1 || true; fi
  systemctl disable --now kubelet 2>/dev/null
  if [ "$MODE" = live ] && command -v crictl >/dev/null && systemctl is-active -q containerd; then
    crictl rmp -fa >/dev/null 2>&1 || true
    crictl rm -fa >/dev/null 2>&1 || true
  fi
  systemctl disable --now containerd 2>/dev/null
}

boot_settings() {
  # 재부팅하면 다시 적용되는 설정. 파일만 지우면 되고, 지금 값은 재부팅이 치운다.
  if [ "$KEEP_V2" = 1 ]; then say "KEEP_V2=1: hugepage·모듈 설정은 남긴다"; return; fi
  say "부팅 때 되살아나는 Longhorn 설정 지우기 (hugepage, 모듈, iscsid)"
  rm -f /etc/sysctl.d/90-longhorn-v2-hugepages.conf /etc/modules-load.d/longhorn.conf /etc/modules-load.d/longhorn-v2.conf
  grubby --update-kernel=ALL --remove-args="hugepagesz=2M hugepages=1024"
  systemctl disable --now iscsid.service iscsid.socket 2>/dev/null
}

live_teardown() {
  # 재부팅이 해 주던 일을 손으로 한다. 순서가 중요하다: 프로세스 → 스토리지 → 네트워크 → BPF → 모듈.
  say "live 1. shim 과 파드 프로세스 끊기"
  pkill -9 -f containerd-shim 2>/dev/null
  # shim 이 죽으면 컨테이너 프로세스가 PID 1 에 입양된다. 이름이 아니라 cgroup 으로 찾는다.
  for i in 1 2 3; do
    pids=$(grep -l -E 'kubepods|cri-containerd' /proc/[0-9]*/cgroup 2>/dev/null | cut -d/ -f3)
    [ -z "$pids" ] && break
    kill -9 $pids 2>/dev/null; sleep 2
  done

  say "live 2. NVMe-oF·iSCSI 세션, dm, 마운트"
  for m in $(awk '$2 ~ /^\/var\/lib\/kubelet|^\/var\/lib\/longhorn|^\/run\/containerd|^\/run\/netns\/cni-/ {print $2}' /proc/mounts | sort -r); do umount -l "$m"; done
  for d in $(dmsetup ls 2>/dev/null | awk '$1 ~ /^pvc-/ {print $1}'); do dmsetup remove "$d" || dmsetup remove -f "$d"; done
  command -v nvme >/dev/null && nvme disconnect-all 2>/dev/null
  command -v iscsiadm >/dev/null && { iscsiadm -m node --logoutall=all 2>/dev/null; iscsiadm -m node -o delete 2>/dev/null; }

  say "live 3. Cilium 인터페이스, 라우트, ip rule, iptables"
  for l in $(ip -br link | awk '{print $1}' | sed 's/@.*//' | grep -E '^(lxc|cilium_)'); do ip link delete "$l" 2>/dev/null; done
  ip netns list 2>/dev/null | awk '/^cni-/{print $1}' | xargs -r -n1 ip netns delete
  for fam in -4 -6; do
    ip $fam rule | grep -v -E 'lookup (local|main|default)' | while read -r line; do
      pref=${line%%:*}; ip $fam rule del pref "$pref" 2>/dev/null
    done
    for t in 2004 2005; do ip $fam route flush table $t 2>/dev/null; done
  done
  for cmd in iptables ip6tables; do
    command -v $cmd-save >/dev/null || continue
    $cmd-save | grep -v -E 'CILIUM|KUBE|cilium' | $cmd-restore
  done

  say "live 4. BPF (tc/tcx, cgroup, 핀)"
  umount -l /run/cilium/cgroupv2 2>/dev/null
  for dev in $(ls /sys/class/net); do tc qdisc del dev "$dev" clsact 2>/dev/null; done
  rm -rf /sys/fs/bpf/cilium /sys/fs/bpf/tc /sys/fs/bpf/xdp 2>/dev/null
  if command -v bpftool >/dev/null; then
    # 핀 없이 cgroup 에 직접 붙은 프로그램(소켓 LB)은 핀을 지워도 남는다.
    bpftool -j cgroup tree 2>/dev/null | python3 -c '
import json,sys,subprocess
for cg in json.load(sys.stdin):
    for p in cg.get("programs",[]):
        subprocess.call(["bpftool","cgroup","detach",cg["cgroup"],p["attach_type"],"id",str(p["id"])])
' 2>/dev/null
  fi

  if [ "$KEEP_V2" != 1 ]; then
    say "live 5. hugepage 와 커널 모듈"
    sysctl -q -w vm.nr_hugepages=0
    for m in nvme_tcp nvme_fabrics iscsi_tcp libiscsi_tcp vfio_pci uio_pci_generic uio; do
      modprobe -r "$m" 2>&1 | sed "s/^/   $m: /"
    done
  fi
  systemctl stop kubepods.slice 2>/dev/null
}

delete_files() {
  say "쿠버네티스·CNI·Cilium·Longhorn 파일 삭제"
  rm -rf /var/lib/etcd /etc/sysconfig/kubelet \
         /etc/cni/net.d /var/lib/cni /opt/cni/bin/cilium-cni \
         /var/run/cilium /var/lib/cilium /sys/fs/bpf/cilium /sys/fs/bpf/tc \
         /etc/sysctl.d/99-zzz-override_cilium.conf \
         /var/lib/longhorn /dev/longhorn /run/longhorn \
         /var/log/pods /var/log/containers \
         /root/.kube /home/*/.kube
  # 패키지를 남기므로 kubelet rpm 이 소유한 디렉터리는 지우지 않고 비운다.
  # 통째로 지우면 다음 조인이 "Destination directory /etc/kubernetes does not exist" 로 멈춘다 (실측).
  rm -rf /etc/kubernetes /var/lib/kubelet
  mkdir -p /etc/kubernetes/manifests /var/lib/kubelet
  chmod 755 /etc/kubernetes /etc/kubernetes/manifests; chmod 700 /var/lib/kubelet
  command -v restorecon >/dev/null && restorecon -R /etc/kubernetes /var/lib/kubelet 2>/dev/null
  # containerd root 는 설정에서 읽는다 (설치마다 /data 아래일 수 있다).
  croot=$(awk -F'"' '/^[[:space:]]*root[[:space:]]*=/ {print $2; exit}' /etc/containerd/config.toml 2>/dev/null)
  croot=${croot:-/var/lib/containerd}
  say "containerd 저장소 비우기: $croot"
  [ -d "$croot" ] && [ "$croot" != / ] && rm -rf "${croot:?}"/* /run/containerd/*
}

wipe_disk() {
  [ -n "$WIPE_DISK" ] || { say "WIPE_DISK 없음: 디스크는 건드리지 않는다"; return; }
  # SPDK blobstore 는 wipefs·blkid 가 모른다. blkdiscard 가 되면 전체를, 안 되면 앞뒤 16MiB 를 0 으로 덮는다.
  say "디스크 지우기: $WIPE_DISK -> $real"
  if ! blkdiscard -f "$real" 2>/dev/null; then
    sz=$(blockdev --getsz "$real")
    dd if=/dev/zero of="$real" bs=512 seek=$((sz - 32768)) count=32768 oflag=direct status=none
  fi
  dd if=/dev/zero of="$real" bs=1M count=16 oflag=direct status=none
}

check_disk
case "$MODE" in
  pre)
    reset_and_disable
    boot_settings
    say "끝. 이제 재부팅하고, 올라온 뒤 'node-reset.sh post' 를 돌린다."
    ;;
  post)
    up=$(awk '{print int($1)}' /proc/uptime)
    [ "$up" -lt 1800 ] || { echo "부팅한 지 ${up}초다. 재부팅이 실제로 됐는지 확인 (uptime -s). 중단"; exit 1; }
    if pgrep -f containerd-shim >/dev/null || systemctl is-active -q kubelet; then
      echo "shim 또는 kubelet 이 살아 있다. pre 단계가 빠졌다. 중단"; exit 1; fi
    delete_files
    wipe_disk
    say "끝. node-decommission-verify.sh 로 확인한다."
    ;;
  live)
    reset_and_disable
    boot_settings
    live_teardown
    delete_files
    wipe_disk
    say "끝. node-decommission-verify.sh 로 확인한다."
    ;;
esac
