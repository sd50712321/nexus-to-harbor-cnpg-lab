#!/bin/bash
# 설정을 바꾼 뒤 노드 하나의 IM 을 새 값으로 다시 띄운다: drain → IM 파드 삭제 → 확인 → uncordon → 회복 대기. 맥에서 실행.
#   사용: im-roll.sh <노드이름> <노드IP>
cd "$(dirname "$0")"; NODE=$1; IP=$2
k(){ ssh -o BatchMode=yes 10.20.10.11 "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=15s $*"; }
st(){ echo "  $(date -u +%T) im=$(k -n longhorn get instancemanagers.longhorn.io -o "jsonpath='{range .items[?(@.spec.nodeID==\"$NODE\")]}{.status.currentState}{end}'") qos=$(k -n longhorn get pods -l longhorn.io/component=instance-manager --field-selector spec.nodeName=$NODE -o "jsonpath='{.items[*].status.qosClass}'") vols=[$(k -n longhorn get volumes.longhorn.io --no-headers | awk '{printf "%s/%s@%s ",$3,$4,$6}')] pg=$(k -n v2test get cluster pg-prod -o "jsonpath='{.status.readyInstances}/3 primary={.status.currentPrimary}'") reactors=[$(ssh -o BatchMode=yes $IP 'ps -eLo psr,comm | grep reactor_ | tr -s " " | paste -sd, -')] spdk=[$(ssh -o BatchMode=yes $IP 'ps -eo args | grep -m1 "[s]pdk_tgt" | grep -o -- "-m .*"')] tps=[$(k -n v2test logs deploy/pgbench --tail=1 | cut -c1-60)]"; }
ok(){ [ "$(k -n longhorn get volumes.longhorn.io --no-headers | awk '$3=="attached"&&$4=="healthy"' | wc -l | tr -d ' ')" = 3 ] && [ "$(k -n v2test get cluster pg-prod -o "jsonpath='{.status.readyInstances}'")" = 3 ]; }
echo "##### $(date -u +%T) [$NODE] 설정: $(k -n longhorn get settings.longhorn.io data-engine-number-of-cpu-cores data-engine-cpu-mask -o "jsonpath='{.items[*].value}'")"; st
t0=$(date +%s); k drain $NODE --ignore-daemonsets --delete-emptydir-data --force --timeout=240s 2>&1 | grep -i -E "drained|error|cannot|timed" | tail -3
echo "  $(date -u +%T) drain $(( $(date +%s)-t0 ))s"; sleep 20; st
t1=$(date +%s); k -n longhorn delete pod -l longhorn.io/component=instance-manager --field-selector spec.nodeName=$NODE --wait=false
for i in $(seq 1 40); do sleep 8; [ "$(k -n longhorn get instancemanagers.longhorn.io -o "jsonpath='{range .items[?(@.spec.nodeID==\"$NODE\")]}{.status.currentState}{end}'")" = running ] && [ -n "$(ssh -o BatchMode=yes $IP 'pgrep -x "reactor_[0-9]+"')" ] && [ $i -gt 2 ] && break; done
echo "  $(date -u +%T) IM running 까지 $(( $(date +%s)-t1 ))s"; st
echo "  cpu_manager_state: $(ssh -o BatchMode=yes $IP 'sudo cat /var/lib/kubelet/cpu_manager_state')"
k uncordon $NODE >/dev/null; t2=$(date +%s)
until ok && [ $(( $(date +%s)-t2 )) -gt 30 ] || [ $(( $(date +%s)-t2 )) -gt 900 ]; do sleep 15; st; done
echo "##### $(date -u +%T) [$NODE] uncordon 뒤 회복 $(( $(date +%s)-t2 ))s, 전체 $(( $(date +%s)-t0 ))s"
