#!/usr/bin/env bash
# 맥에서 실행. Nexus 의 H2 를 백업 태스크로 떠서(운영 중인 DB 파일은 건드리지 않는다) 사본에 SQL 을 돌린다.
#   dbq.sh "<SQL>"            새 백업을 뜨고 조회
#   NOBACKUP=1 dbq.sh "<SQL>" 직전 백업에 다시 조회
set -eu
R=10.20.10.10; W=10.20.10.14
if [ "${NOBACKUP:-0}" != 1 ]; then
  ssh $R '/tmp/task.sh run h2backup' >/dev/null
  ssh $W 'd=$(sudo sh -c "ls -d /var/lib/kubelet/pods/*/volumes/kubernetes.io~empty-dir/data/h2backup" | head -1); f=$(sudo sh -c "ls -t $d/*.zip" | head -1); sudo cat $f; sudo sh -c "rm -f $d/*.zip"' \
    | ssh $R 'cd /tmp/dbwork && rm -f nexus.mv.db b.zip && cat > b.zip && python3 -I -c "import zipfile; zipfile.ZipFile(\"b.zip\").extractall(\".\")" && chmod 666 nexus.mv.db && chmod 777 .'
fi
printf '%s\n' "$1" | ssh $R 'cat > /tmp/dbwork/q.sql; sudo podman run --rm -v /tmp/dbwork:/w:Z --entrypoint java docker.io/sonatype/nexus3:3.82.0 -Dfile.encoding=UTF-8 -Dstdout.encoding=UTF-8 -Dsun.jnu.encoding=UTF-8 -cp /w/h2.jar org.h2.tools.RunScript -url "jdbc:h2:file:/w/nexus;ACCESS_MODE_DATA=r" -script /w/q.sql -showResults 2>&1' | grep -v -E '^$'
