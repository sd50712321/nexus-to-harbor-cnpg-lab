#!/usr/bin/env bash
# 파일 blob store 에서 "소프트 삭제" 된 blob 이 차지하는 용량을 잰다 (읽기 전용, Nexus 서버에서 실행).
#   nexus-blobstore-softdeleted.sh /nexus-data/blobs/default
# 삭제 표시는 blob 마다 있는 <id>.properties 의 deleted=true 줄이다. 실제 데이터는 같은 이름의 .bytes.
# compact 태스크가 돌면 이 파일들이 디스크에서 사라진다. 3.82.0 에서 확인.
B="${1:?blob store 경로 (예: /nexus-data/blobs/default)}"
find "$B/content" -name '*.properties' -print0 | xargs -0 awk '
  FNR==1 { if (f) flush_one(); f=FILENAME; del=0; size=0; repo="?" }
  /^deleted=true/ { del=1 }
  /^size=/ { sub(/^size=/,""); size=$0 }
  /^@Bucket.repo-name=/ { sub(/^@Bucket.repo-name=/,""); repo=$0 }
  function flush_one() { tot++; all+=size; if (del) { n[repo]++; s[repo]+=size; dn++; ds+=size } }
  END { if (f) flush_one();
    printf "전체 blob %d개 %.1fMB, 그중 소프트 삭제 %d개 %.1fMB (%.0f%%)\n", tot, all/1048576, dn, ds/1048576, all? ds*100/all : 0
    for (r in n) printf "  %-30s %6d개 %10.1fMB\n", r, n[r], s[r]/1048576 }'
echo "디스크 사용: $(du -sh "$B/content" | cut -f1)"
