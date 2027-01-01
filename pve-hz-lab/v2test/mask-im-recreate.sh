#!/bin/bash
# 마스크 설정이 바뀐 채로 한 노드의 IM 파드를 지워, 재생성된 IM 이 새 값을 쓰는지와 회복 시간을 본다.  사용: mask-im-recreate.sh <노드이름> <노드IP>
cd "$(dirname "$0")"; NODE=$1; IP=$2
k(){ ssh -o BatchMode=yes 10.20.10.11 "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=15s $*"; }
st(){ echo "  $(date -u +%T) im=$(k -n longhorn get instancemanagers.longhorn.io -o "jsonpath='{range .items[?(@.spec.nodeID==\"$NODE\")]}{.status.currentState}/{.status.dataEngineStatus.v2.cpuMask}{end}'") vols=[$(k -n longhorn get volumes.longhorn.io --no-headers | awk '{printf "%s ",$4}')] pg=$(k -n v2test get cluster pg-prod -o "jsonpath='{.status.readyInstances}'")/3 reactors=[$(ssh -o BatchMode=yes $IP 'ps -eLo psr,comm | grep reactor_ | tr -s " " | paste -sd, -')] spdk=[$(ssh -o BatchMode=yes $IP 'ps -eo args | grep -m1 "[s]pdk_tgt" | grep -o -- "-m .*"')]"; }
echo "##### $(date -u +%T) 설정 $(k -n longhorn get settings.longhorn.io data-engine-cpu-mask -o "jsonpath='{.value}'"), $NODE IM 파드 삭제"; st
k -n longhorn delete pod -l longhorn.io/component=instance-manager --field-selector spec.nodeName=$NODE --wait=false
t0=$(date +%s)
while :; do sleep 15; st; e=$(( $(date +%s) - t0 ))
  [ "$(k -n longhorn get volumes.longhorn.io --no-headers | awk '$3=="attached"&&$4=="healthy"' | wc -l | tr -d ' ')" = 3 ] && [ "$(k -n v2test get cluster pg-prod -o "jsonpath='{.status.readyInstances}'")" = 3 ] && [ $e -gt 40 ] && break
  [ $e -gt 900 ] && { echo "TIMEOUT"; break; }; done
echo "##### $(date -u +%T) 회복까지 $(( $(date +%s) - t0 ))s"
echo "pgbench: $(k -n v2test logs deploy/pgbench --tail=400 | grep -c -E ' [1-9][0-9]* failed|error|FATAL') 줄에 실패·오류"
