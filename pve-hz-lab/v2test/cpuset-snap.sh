#!/bin/bash
# IM(spdk_tgt)의 cpuset 과 스레드별 실제 코어를 기록한다.  사용: cpuset-snap.sh <라벨> [노드IP...]
# 맥에서 실행. 노드에는 읽기 명령만 보낸다.
label=$1; shift; nodes=${@:-10.20.10.14}
K='sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=10s'
echo "##### $label  $(date -u +%FT%TZ)"
ssh 10.20.10.11 "$K -n longhorn get settings.longhorn.io data-engine-number-of-cpu-cores data-engine-cpu-mask -o custom-columns=NAME:.metadata.name,VALUE:.value --no-headers; $K -n longhorn get pods -l longhorn.io/component=instance-manager -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase,QOS:.status.qosClass,REQ:.spec.containers[0].resources.requests,LIM:.spec.containers[0].resources.limits,RESTARTS:.status.containerStatuses[0].restartCount --no-headers"
for n in $nodes; do
ssh $n 'echo "--- $(hostname)"; echo "cpu_manager_state: $(sudo cat /var/lib/kubelet/cpu_manager_state)"
P=$(pgrep -o -x "reactor_[0-9]+"); [ -z "$P" ] && { echo "spdk_tgt 없음"; exit 0; }
echo "spdk_tgt pid=$P  Cpus_allowed_list=$(sudo awk "/Cpus_allowed_list/{print \$2}" /proc/$P/status)"
CG=$(sudo awk -F: "{print \$3}" /proc/$P/cgroup); echo "cgroup cpuset.cpus.effective=$(sudo cat /sys/fs/cgroup$CG/cpuset.cpus.effective)  cpuset.cpus=$(sudo cat /sys/fs/cgroup$CG/cpuset.cpus)"
echo "threads (tid allowed last_cpu comm):"
for t in $(sudo ls /proc/$P/task); do echo "  $t $(sudo awk "/Cpus_allowed_list/{print \$2}" /proc/$P/task/$t/status) $(sudo awk "{print \$39}" /proc/$P/task/$t/stat) $(sudo cat /proc/$P/task/$t/comm)"; done | sort -k4 | uniq -c -f1 | head -40
echo "same-container other processes:"
for p in $(sudo cat /sys/fs/cgroup$CG/cgroup.procs); do [ $p = $P ] || echo "  $p $(sudo awk "/Cpus_allowed_list/{print \$2}" /proc/$p/status) $(sudo cat /proc/$p/comm)"; done'
done
