#!/usr/bin/env bash
# 맥에서 실행. registry VM 의 /tmp/dbwork/<이름>.mv.db 를 시험 Nexus 의 DB 로 되돌린다 (blob store 는 그대로 둔다).
# "DB 백업 시점이 blob store 보다 과거" 인 복구 상황을 만드는 용도. 시험 인스턴스 전용.
set -eu
ssh 10.20.10.10 "cat /tmp/dbwork/$1.mv.db" | ssh 10.20.10.14 'd=$(sudo sh -c "ls -d /var/lib/kubelet/pods/*/volumes/kubernetes.io~empty-dir/data/db" | head -1); sudo sh -c "cat > $d/restore.tmp; chown 200:200 $d/restore.tmp"'
ssh 10.20.10.11 'P=$(kubectl -n nexus-gc get pod -o name | head -1); kubectl -n nexus-gc exec $P -- sh -c "kill 1"' || true
ssh 10.20.10.14 'd=$(sudo sh -c "ls -d /var/lib/kubelet/pods/*/volumes/kubernetes.io~empty-dir/data/db" | head -1); sleep 1; until ! pgrep -x java >/dev/null; do sleep 0.2; done; sudo sh -c "rm -f $d/nexus.trace.db $d/nexus.lock.db; mv -f $d/restore.tmp $d/nexus.mv.db"; echo "DB 교체함 $(date -u +%T)"'
ssh 10.20.10.10 'until [ "$(curl -s -m 5 -o /dev/null -w %{http_code} -u admin:$NXPASS http://10.20.10.14:30081/service/rest/v1/status/writable)" = 200 ]; do sleep 5; done; echo "Nexus 올라옴 $(date -u +%T)"'
