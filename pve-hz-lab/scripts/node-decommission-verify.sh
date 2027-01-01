#!/usr/bin/env bash
# 초기화 뒤 흔적이 남았는지 확인한다 (읽기 전용). 노드 안에서 root 로 실행.
#   LEVEL=k8s|os   DISK=/dev/disk/by-id/...(선택)
LEVEL="${LEVEL:-k8s}"; DISK="${DISK:-}"; bad=0
ok()  { echo "  OK    $*"; }
ng()  { echo "  남음  $*"; bad=$((bad+1)); }
chk() { # chk "설명" "명령" → 출력이 비어야 통과
  out=$(bash -c "$2" 2>/dev/null); [ -z "$out" ] && ok "$1" || ng "$1 : $(echo "$out" | head -3 | paste -sd' ')"; }

echo "[hugepage]"
chk "HugePages_Total = 0"        "awk '/HugePages_Total/ && \$2!=0 {print \$2}' /proc/meminfo"
chk "커널 인자에 hugepages 없음"   "grep -o 'hugepages[^ ]*' /proc/cmdline"
chk "sysctl.d 에 nr_hugepages 없음" "grep -rl nr_hugepages /etc/sysctl.d /etc/sysctl.conf"
echo "[커널 모듈]"
chk "SPDK·NVMe-TCP·iSCSI 모듈 미적재" "lsmod | awk '\$1 ~ /^(vfio_pci|uio_pci_generic|nvme_tcp|iscsi_tcp)\$/ {print \$1}'"
chk "modules-load.d 에 longhorn 없음" "ls /etc/modules-load.d | grep -i longhorn"
echo "[스토리지]"
chk "SPDK NVMe 장치 없음"         "lsblk -dno NAME,MODEL | grep -i spdk"
chk "pvc dm 장치 없음"            "ls /dev/mapper | grep '^pvc-'"
chk "iSCSI 세션 없음"             "command -v iscsiadm >/dev/null && iscsiadm -m session 2>/dev/null"
chk "iscsid 꺼짐"                 "systemctl is-enabled iscsid 2>/dev/null | grep -x enabled"
if [ -n "$DISK" ]; then
  chk "디스크 머리 16MiB 가 0"     "cmp -n 16777216 $(readlink -f "$DISK") /dev/zero 2>&1"
fi
echo "[파일]"
# kubelet rpm 이 소유한 두 디렉터리는 비어 있으면 통과 (빈 manifests 디렉터리는 허용)
chk "/etc/kubernetes 비어 있음"   "find /etc/kubernetes -mindepth 1 ! -path /etc/kubernetes/manifests 2>/dev/null | head -3"
chk "/var/lib/kubelet 비어 있음"  "find /var/lib/kubelet -mindepth 1 2>/dev/null | head -3"
for d in /var/lib/etcd /etc/cni/net.d /var/lib/cni /var/lib/longhorn /dev/longhorn \
         /run/longhorn /var/run/cilium /var/lib/cilium /sys/fs/bpf/cilium /var/log/pods /var/log/containers /root/.kube; do
  chk "$d 없음" "[ -e $d ] && find $d | head -3"
done
chk "/var/lib/containerd 비어 있음" "find /var/lib/containerd -mindepth 1 2>/dev/null | head -3"
echo "[네트워크]"
chk "cilium·lxc 인터페이스 없음"   "ip -br link | awk '\$1 ~ /^(cilium|lxc)/ {print \$1}'"
chk "Pod 대역 라우트 없음"         "ip route | grep -E 'cilium|10\\.248\\.'"
chk "추가 ip rule 없음"           "ip rule | grep -v -E 'lookup (local|main|default)'"
chk "CILIUM·KUBE iptables 없음"   "iptables-save 2>/dev/null | grep -E -m3 'CILIUM|KUBE'"
chk "cni netns 없음"              "ip netns list | grep '^cni-'"
echo "[프로세스·서비스]"
chk "관련 프로세스 없음"           "pgrep -l -x 'kubelet|containerd|cilium-agent|longhorn-manager|iscsid|reactor_[0-9]+'"
chk "kubelet 꺼짐"                "systemctl is-enabled kubelet 2>/dev/null | grep -x enabled"
chk "containerd 꺼짐"             "systemctl is-enabled containerd 2>/dev/null | grep -x enabled"
chk "파드 cgroup 에 남은 프로세스 없음" "grep -l -E 'kubepods|cri-containerd' /proc/[0-9]*/cgroup | head -3"
chk "containerd-shim 없음"        "pgrep -l containerd-shim"
echo "[BPF]"
chk "/sys/fs/bpf 에 핀 없음"       "find /sys/fs/bpf -mindepth 1 -maxdepth 2 | head -3"
chk "tc clsact qdisc 없음"        "tc qdisc show | grep clsact"
if command -v bpftool >/dev/null; then
  chk "인터페이스에 붙은 BPF 없음"  "bpftool net show | grep -E 'id [0-9]+'"
  chk "cgroup 에 붙은 cilium BPF 없음" "bpftool cgroup tree | grep -i -E 'cil_|sock4|sock6'"
  chk "cilium BPF 프로그램 없음"    "bpftool prog show | grep -E 'name (cil_|tail_|handle_)' | head -3"
  chk "cilium BPF 맵 없음"          "bpftool map show | grep -E 'name cilium_' | head -3"
elif [ -f "$(dirname "$0")/bpf-ls.py" ]; then
  chk "cilium BPF 프로그램·맵 없음" "python3 $(dirname "$0")/bpf-ls.py cilium"
  echo "  참고  $(python3 "$(dirname "$0")/bpf-ls.py" | head -2 | paste -sd' ')"
else
  echo "  --    bpftool, bpf-ls.py 없음: 커널에 남은 BPF 는 확인하지 못함"
fi
if [ "$LEVEL" = os ]; then
  echo "[OS 수준]"
  chk "관련 rpm 없음"             "rpm -qa | grep -E '^(kubelet|kubeadm|kubectl|cri-tools|kubernetes-cni|containerd.io|iscsi-initiator-utils|nvme-cli)-'"
  chk "containerd·crictl 설정 없음" "ls -d /etc/containerd /etc/crictl.yaml /opt/cni 2>/dev/null"
  chk "k8s sysctl·모듈 설정 없음"   "ls /etc/sysctl.d/99-kubernetes.conf /etc/modules-load.d/k8s.conf 2>/dev/null"
  chk "ip_forward = 0"            "sysctl -n net.ipv4.ip_forward | grep -x 1"
  chk "SELinux enforcing"         "getenforce | grep -v -x Enforcing"
fi
echo; [ $bad = 0 ] && echo "결과: 흔적 없음" || echo "결과: $bad 항목 남음"
