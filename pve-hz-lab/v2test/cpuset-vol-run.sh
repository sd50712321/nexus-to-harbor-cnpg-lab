#!/bin/bash
# 볼륨·부하가 있는 상태에서 마스크 코어 충돌을 일으킨다 (w1, 프라이머리 노드). 맥에서 실행.
cd "$(dirname "$0")"; L=results/cpuset-vol-test.log
k(){ ssh -o BatchMode=yes 10.20.10.11 "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=15s $*"; }
mark(){ echo "##### $(date -u +%T) $*" | tee -a $L; }
stat(){ echo "  $(date -u +%T) im_w1=$(k -n longhorn get instancemanagers.longhorn.io -o jsonpath="'{range .items[?(@.spec.nodeID==\"w1\")]}{.status.currentState}{end}'") vols=[$(k -n longhorn get volumes.longhorn.io --no-headers | awk '{printf "%s/%s ",$3,$4}')] pg=[$(k -n v2test get cluster pg-prod --no-headers | awk '{print $3"/"$4, $NF}')] pods=[$(k -n v2test get pods --no-headers | awk '{printf "%s:%s:%s ",$1,$2,$3}')]" >> $L; }
watch(){ end=$(( $(date +%s) + $1 )); while [ $(date +%s) -lt $end ]; do stat; sleep 15; done; }
until [ "$(k -n v2test logs deploy/pgbench --tail=200 2>/dev/null | grep -c progress)" -ge 9 ]; do sleep 10; done
mark "T0 기준 구간 끝 (pgbench progress 9줄 이상)"; stat
mark "T1 taker(cpu 6) 를 w1 에 띄움"
sed 's/cpu: "4"/cpu: "6"/g' cpuset-taker.yaml | k apply -f - >> $L 2>&1; k wait --for=condition=Ready pod/cpu-taker --timeout=90s >> $L 2>&1
./cpuset-snap.sh "T1 직후" 10.20.10.14 >> $L 2>&1; watch 120
mark "T2 w1 IM 파드 삭제 (taker 있는 채로)"
k -n longhorn delete pod -l longhorn.io/component=instance-manager --field-selector spec.nodeName=w1 --wait=false >> $L 2>&1; watch 240
mark "T3 taker 삭제"
k delete pod cpu-taker --wait=true >> $L 2>&1
end=$(( $(date +%s) + 900 )); while [ $(date +%s) -lt $end ]; do stat; [ "$(k -n longhorn get volumes.longhorn.io --no-headers | awk '$3=="attached"&&$4=="healthy"' | wc -l | tr -d ' ')" = 3 ] && [ "$(k -n v2test get cluster pg-prod -o jsonpath='{.status.readyInstances}')" = 3 ] && break; sleep 15; done
mark "T4 회복 판정 (볼륨 3개 healthy, 인스턴스 3개 ready) 또는 15분 경과"; stat
./cpuset-snap.sh "T4" 10.20.10.14 >> $L 2>&1
mark "pgbench 로그"; k -n v2test logs deploy/pgbench --tail=2000 >> $L 2>&1
for n in 14 15 16; do mark "dmwatch 10.20.10.$n"; ssh 10.20.10.$n 'sudo cat /var/log/dmwatch-test.log; echo "hung_task: $(sudo dmesg | grep -c "blocked for more than")"' >> $L 2>&1; done
mark "끝"
