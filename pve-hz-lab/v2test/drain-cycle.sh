#!/bin/bash
# cp1 에서 root 로. 부하가 도는 동안 V2 노드를 차례로 drain → 유지 → uncordon.
#   drain-cycle.sh <모드 A|B> <바퀴 수>
#   A: uncordon 뒤 볼륨 전부 healthy + DB 3/3 까지 기다리고 다음 노드
#   B: uncordon 뒤 45초만 기다리고(재구축 중) 다음 노드
export KUBECONFIG=/etc/kubernetes/admin.conf
MODE=$1; ROUNDS=$2; HOLD=60
ts(){ date -u +%T; }
state(){
  echo "  $(ts) vol: $(kubectl -n longhorn get volumes.longhorn.io --no-headers | awk '{print substr($1,5,8)":"$3"/"$4"@"$6}' | tr '\n' ' ')"
  echo "  $(ts) pg: ready=$(kubectl -n v2test get cluster pg-prod -o jsonpath='{.status.readyInstances}') primary=$(kubectl -n v2test get cluster pg-prod -o jsonpath='{.status.currentPrimary}') | $(kubectl -n v2test get pods --no-headers -o wide | awk '{print $1":"$3"@"$7}' | tr '\n' ' ')"
  echo "  $(ts) tps: $(kubectl -n v2test logs deploy/pgbench --tail=1 2>/dev/null | cut -c1-90)"
}
healthy(){ [ "$(kubectl -n longhorn get volumes.longhorn.io --no-headers | grep -c -v 'attached *healthy')" = 0 ] && [ "$(kubectl -n v2test get cluster pg-prod -o jsonpath='{.status.readyInstances}')" = 3 ]; }
for r in $(seq 1 $ROUNDS); do for n in w1 w2 w3; do
  echo "== $(ts) [$MODE r$r] drain $n"; state
  t0=$(date +%s); kubectl drain $n --ignore-daemonsets --delete-emptydir-data --force --timeout=240s >/tmp/drain.out 2>&1; rc=$?
  echo "  $(ts) drain rc=$rc ($(( $(date +%s)-t0 ))s) $(grep -i -E 'error|cannot|timed' /tmp/drain.out | tail -2 | tr '\n' ' ')"
  sleep $HOLD; state
  kubectl uncordon $n >/dev/null; echo "  $(ts) uncordon $n"
  if [ "$MODE" = A ]; then
    t0=$(date +%s); until healthy || [ $(( $(date +%s)-t0 )) -gt 900 ]; do sleep 10; done
    echo "  $(ts) healthy wait $(( $(date +%s)-t0 ))s"; state
  else sleep 45; state; fi
done; done
echo "== $(ts) [$MODE] 끝. 회복 대기"; t0=$(date +%s); until healthy || [ $(( $(date +%s)-t0 )) -gt 900 ]; do sleep 10; done
echo "  $(ts) 최종 healthy 까지 $(( $(date +%s)-t0 ))s"; state
echo "  멈춘 파드: $(kubectl get po -A --no-headers | grep -Ev 'Running|Completed' | awk '{print $1"/"$2":"$4}' | tr '\n' ' ')"
