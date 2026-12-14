#!/usr/bin/env bash
# 클러스터에서 뗀 워커 노드를 되돌린다. 노드 안에서 root 로 실행한다.
#
# 전제: 클러스터 쪽 작업(복제본 이전 → drain → kubectl delete node)이 끝났다.
#       절차와 근거는 notes/NODE-DECOMMISSION.md.
#
# 사용:
#   LEVEL=k8s  node-decommission.sh            # 쿠버네티스·CNI·Longhorn 흔적만 (다른 클러스터에 다시 붙일 때)
#   LEVEL=os   node-decommission.sh            # + 패키지·sysctl·모듈·SELinux 까지 (다른 용도로 넘길 때)
#   WIPE_DISK=/dev/disk/by-id/...  을 주면 Longhorn V2 블록 디스크를 지운다. 안 주면 디스크는 건드리지 않는다.
#
# 끝나면 재부팅해야 한다 (hugepage 커널 인자, Cilium 인터페이스·BPF·iptables 는 재부팅으로 사라진다).
set -u
LEVEL="${LEVEL:-k8s}"
WIPE_DISK="${WIPE_DISK:-}"
say() { echo "[$(date -u +%T)] $*"; }

[ "$(id -u)" = 0 ] || { echo "root 로 실행"; exit 1; }
if [ -n "$WIPE_DISK" ]; then
  real=$(readlink -f "$WIPE_DISK")
  root_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null)
  [ -b "$real" ] || { echo "WIPE_DISK 가 블록 장치가 아니다: $WIPE_DISK"; exit 1; }
  [ "/dev/$root_disk" != "$real" ] || { echo "WIPE_DISK 가 OS 디스크다. 중단"; exit 1; }
  lsblk -no MOUNTPOINT "$real" | grep -q . && { echo "WIPE_DISK 에 마운트된 것이 있다. 중단"; exit 1; }
fi

# --- 1. kubeadm reset ------------------------------------------------------
say "1. kubeadm reset"
if command -v kubeadm >/dev/null; then kubeadm reset -f >/dev/null 2>&1 || true; fi
systemctl disable --now kubelet 2>/dev/null

# --- 2. 남은 컨테이너 --------------------------------------------------------
# kubeadm reset 이 "failed to stop running pod ... DeadlineExceeded" 로 일부를 남긴다 (실측).
say "2. 남은 파드 샌드박스·컨테이너 제거"
if command -v crictl >/dev/null && systemctl is-active -q containerd; then
  crictl rmp -fa >/dev/null 2>&1 || true
  crictl rm -fa >/dev/null 2>&1 || true
fi
systemctl disable --now containerd 2>/dev/null
pkill -9 -f containerd-shim 2>/dev/null

# --- 3. 스토리지 연결 끊기 (디렉터리를 지우기 전에) ----------------------------
say "3. NVMe-oF·iSCSI 세션, dm, 마운트 정리"
command -v nvme >/dev/null && nvme disconnect-all 2>/dev/null
command -v iscsiadm >/dev/null && { iscsiadm -m node --logoutall=all 2>/dev/null; iscsiadm -m node -o delete 2>/dev/null; }
for m in $(awk '$2 ~ /^\/var\/lib\/kubelet|^\/var\/lib\/longhorn|^\/run\/cilium|^\/run\/netns\/cni-/ {print $2}' /proc/mounts | sort -r); do umount -l "$m"; done
for d in $(dmsetup ls 2>/dev/null | awk '$1 ~ /^pvc-/ {print $1}'); do dmsetup remove "$d"; done

# --- 4. 파일 ---------------------------------------------------------------
say "4. 쿠버네티스·CNI·Cilium·Longhorn 파일 삭제"
rm -rf /etc/kubernetes /var/lib/kubelet /var/lib/etcd /etc/sysconfig/kubelet \
       /etc/cni/net.d /var/lib/cni /opt/cni/bin/cilium-cni \
       /var/run/cilium /var/lib/cilium /sys/fs/bpf/cilium /sys/fs/bpf/tc \
       /etc/sysctl.d/99-zzz-override_cilium.conf \
       /var/lib/longhorn /dev/longhorn /run/longhorn \
       /var/log/pods /var/log/containers \
       /root/.kube /home/*/.kube
ip netns list 2>/dev/null | awk '/^cni-/{print $1}' | xargs -r -n1 ip netns delete

# 컨테이너 이미지·스냅숏. 다른 클러스터에 붙여도 이미지 저장소가 다르면 쓸모가 없다.
say "   /var/lib/containerd 비우기"
rm -rf /var/lib/containerd/* /run/containerd/*

# --- 5. Longhorn 노드 준비 되돌리기 -----------------------------------------
say "5. hugepage·커널 모듈·iscsid 되돌리기"
rm -f /etc/sysctl.d/90-longhorn-v2-hugepages.conf /etc/modules-load.d/longhorn.conf /etc/modules-load.d/longhorn-v2.conf
sysctl -q -w vm.nr_hugepages=0
grubby --update-kernel=ALL --remove-args="hugepagesz=2M hugepages=1024"
systemctl disable --now iscsid.service iscsid.socket 2>/dev/null

if [ -n "$WIPE_DISK" ]; then
  # SPDK blobstore 는 wipefs 가 모른다 (서명 "SPDKBLOB" 를 인식하지 못함, 실측).
  # blkdiscard 가 되면 전체를, 안 되면 앞뒤 16MiB 를 0 으로 덮는다.
  say "   디스크 지우기: $WIPE_DISK -> $real"
  wipefs -a "$real" >/dev/null 2>&1
  if ! blkdiscard -f "$real" 2>/dev/null; then
    sz=$(blockdev --getsz "$real")
    dd if=/dev/zero of="$real" bs=1M count=16 oflag=direct status=none
    dd if=/dev/zero of="$real" bs=512 seek=$((sz - 32768)) count=32768 oflag=direct status=none
  fi
  dd if=/dev/zero of="$real" bs=1M count=16 oflag=direct status=none
fi

# --- 6. OS 수준 (LEVEL=os) --------------------------------------------------
if [ "$LEVEL" = os ]; then
  say "6. 패키지·sysctl·모듈·SELinux 되돌리기"
  dnf -y -q remove kubelet kubeadm kubectl cri-tools kubernetes-cni containerd.io \
      iscsi-initiator-utils iscsi-initiator-utils-iscsiuio nvme-cli cryptsetup >/dev/null 2>&1
  rm -rf /etc/containerd /etc/crictl.yaml /opt/cni /opt/containerd /etc/iscsi /var/lib/iscsi \
         /etc/sysctl.d/99-kubernetes.conf /etc/modules-load.d/k8s.conf /etc/yum.repos.d/kubernetes.repo /etc/yum.repos.d/docker-ce.repo
  sed -i 's/^SELINUX=permissive$/SELINUX=enforcing/' /etc/selinux/config
  sed -i -E 's/^# (.*\sswap\s.*)$/\1/' /etc/fstab
  systemctl daemon-reload
  # iscsi·nvme-cli 가 깔린 상태에서 만들어진 initramfs 에는 dracut 의 iscsi·nvmf 모듈이 들어 있어
  # 재부팅 때마다 iscsi_tcp·nvme_tcp 를 올린다 (실측). 패키지를 지운 뒤 다시 만든다.
  dracut -f --regenerate-all
fi

say "끝. 재부팅한 뒤 node-decommission-verify.sh 로 확인한다."
