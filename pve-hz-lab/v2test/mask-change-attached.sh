#!/bin/bash
# 볼륨이 붙은 채로 data-engine-cpu-mask 를 바꾸면 어떻게 되는지 본다. 맥에서 실행.  사용: mask-change-attached.sh <새 마스크> [관찰 횟수]
cd "$(dirname "$0")"; NEW=$1; N=${2:-6}
k(){ ssh -o BatchMode=yes 10.20.10.11 "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=15s $*"; }
snap(){ echo "--- $(date -u +%T) $1"; echo "  설정: $(k -n longhorn get settings.longhorn.io data-engine-cpu-mask -o "jsonpath='{.value} applied={.status.applied}'")"
 k -n longhorn get pods -l longhorn.io/component=instance-manager --no-headers -o "custom-columns='N:.spec.nodeName,S:.status.phase,START:.status.startTime,RS:.status.containerStatuses[0].restartCount'" | sed 's/^/  im /'
 k -n longhorn get volumes.longhorn.io --no-headers | awk '{print "  vol",$3,$4,$7}'
 for n in 14 15 16; do ssh -o BatchMode=yes 10.20.10.$n 'echo "  $(hostname) reactors(cpu name): $(ps -eLo psr,comm | grep reactor_ | tr -s " " | paste -sd, -)"'; done
 echo "  pgbench: $(k -n v2test logs deploy/pgbench --tail=1)"; }
snap "변경 전"
echo "##### $(date -u +%T) 마스크 -> $NEW"
k -n longhorn patch settings.longhorn.io data-engine-cpu-mask --type merge -p "'{\"value\":\"{\\\"v2\\\":\\\"$NEW\\\"}\"}'" 2>&1
for i in $(seq 1 $N); do sleep 25; snap "+$((i*25))s"; done
echo "##### longhorn-manager 로그"
k -n longhorn logs -l app=longhorn-manager --since=5m --tail=500 --prefix 2>/dev/null | grep -i -E "cpu-mask|cpu mask|data-engine-cpu|still attached|not applied|applied" | tail -15
