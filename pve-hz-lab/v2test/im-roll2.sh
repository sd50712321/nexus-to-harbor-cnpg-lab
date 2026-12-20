#!/bin/bash
# 설정을 바꾼 뒤 노드 하나의 IM 을 새 값으로 다시 띄운다: drain → (IM 이 남아 있으면 삭제) → [kubelet 설정] → uncordon → 회복 대기. 맥에서 실행.
#   사용: im-roll2.sh <노드이름> <노드IP> [reservedSystemCPUs 값]
# drain 이 IM 파드까지 내보내고, cordon 인 동안에는 IM 이 다시 뜨지 않는다 (im-roll.sh 로 실측). 그래서 uncordon 뒤에 확인한다.
cd "$(dirname "$0")"; NODE=$1; IP=$2; RES=${3:-}
k(){ ssh -o BatchMode=yes 10.20.10.11 "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=15s $*"; }
st(){ echo "  $(date -u +%T) im=$(k -n longhorn get instancemanagers.longhorn.io -o "jsonpath='{range .items[?(@.spec.nodeID==\"$NODE\")]}{.status.currentState}{end}'") qos=$(k -n longhorn get pods -l longhorn.io/component=instance-manager --field-selector spec.nodeName=$NODE -o "jsonpath='{.items[*].status.qosClass}'") vols=[$(k -n longhorn get volumes.longhorn.io --no-headers | awk '{printf "%s/%s@%s ",$3,$4,$6}')] pg=$(k -n v2test get cluster pg-prod -o "jsonpath='{.status.readyInstances}/3 primary={.status.currentPrimary}'") reactors=[$(ssh -o BatchMode=yes $IP 'ps -eLo psr,comm | grep reactor_ | tr -s " " | paste -sd, -')] spdk=[$(ssh -o BatchMode=yes $IP 'ps -eo args | grep -m1 "[s]pdk_tgt" | grep -o -- "-m .*"')]"; }
ok(){ [ "$(k -n longhorn get volumes.longhorn.io --no-headers | awk '$3=="attached"&&$4=="healthy"' | wc -l | tr -d ' ')" = 3 ] && [ "$(k -n v2test get cluster pg-prod -o "jsonpath='{.status.readyInstances}'")" = 3 ]; }
echo "##### $(date -u +%T) [$NODE] 설정: $(k -n longhorn get settings.longhorn.io data-engine-number-of-cpu-cores data-engine-cpu-mask -o "jsonpath='{.items[*].value}'")"; st
t0=$(date +%s); k drain $NODE --ignore-daemonsets --delete-emptydir-data --force --timeout=240s 2>&1 | grep -i -E "drained|timed" | tail -2
echo "  $(date -u +%T) drain $(( $(date +%s)-t0 ))s"; sleep 10
left=$(k -n longhorn get pods -l longhorn.io/component=instance-manager --field-selector spec.nodeName=$NODE --no-headers 2>/dev/null | wc -l | tr -d ' ')
echo "  drain 뒤 남은 IM 파드: $left"; [ "$left" != 0 ] && k -n longhorn delete pod -l longhorn.io/component=instance-manager --field-selector spec.nodeName=$NODE --wait=true
if [ -n "$RES" ]; then
  ssh -o BatchMode=yes $IP "sudo bash -c 'sed -i \"/^reservedSystemCPUs:/d\" /var/lib/kubelet/config.yaml; echo \"reservedSystemCPUs: \\\"$RES\\\"\" >> /var/lib/kubelet/config.yaml; rm -f /var/lib/kubelet/cpu_manager_state; systemctl restart kubelet; sleep 10; systemctl is-active kubelet; journalctl -u kubelet --since -20s | grep -o -m1 \"Reserved CPUs not available.*\"'" | sed 's/^/  kubelet: /'
fi
st; k uncordon $NODE >/dev/null; t2=$(date +%s); echo "  $(date -u +%T) uncordon"
until ok && [ $(( $(date +%s)-t2 )) -gt 30 ] || [ $(( $(date +%s)-t2 )) -gt 900 ]; do sleep 15; st; done
echo "  cpu_manager_state: $(ssh -o BatchMode=yes $IP 'sudo cat /var/lib/kubelet/cpu_manager_state')  allocatable cpu: $(k get node $NODE -o "jsonpath='{.status.allocatable.cpu}'")"
echo "##### $(date -u +%T) [$NODE] uncordon 뒤 회복 $(( $(date +%s)-t2 ))s, 전체 $(( $(date +%s)-t0 ))s"
