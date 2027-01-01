#!/bin/bash
# Longhorn v2 설정 변경 뒤 IM 3개가 다시 Running 이 될 때까지 기다린다.  사용: lh-set.sh <설정이름> <v2값> [기대QoS]
ssh 10.20.10.11 bash -s -- "$1" "$2" "${3:-}" <<'R'
K='sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=10s'
$K -n longhorn patch settings.longhorn.io "$1" --type merge -p "{\"value\":\"{\\\"v2\\\":\\\"$2\\\"}\"}"
t0=$(date +%s); sleep 8
while :; do
  o=$($K -n longhorn get pods -l longhorn.io/component=instance-manager --no-headers -o custom-columns=P:.status.phase,Q:.status.qosClass,R:.status.containerStatuses[0].ready 2>/dev/null)
  n=$(echo "$o" | grep -c "Running.*true")
  if [ "$n" = 3 ] && [ "$(echo "$o" | wc -l)" = 3 ] && { [ -z "$3" ] || [ "$(echo "$o" | grep -c "$3")" = 3 ]; }; then break; fi
  [ $(( $(date +%s) - t0 )) -gt 240 ] && { echo "TIMEOUT"; echo "$o"; break; }
  sleep 4
done
echo "settled after $(( $(date +%s) - t0 ))s"
R
