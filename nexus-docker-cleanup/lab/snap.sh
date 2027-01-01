#!/usr/bin/env bash
# 맥에서 실행: 지금 상태를 한 줄 요약 + 종류별 자산 수. snap.sh <라벨>
L="${1:-}"; H=10.20.10.10
ssh $H 'X=/tmp/nx.sh; for r in dh dp; do
  c=0; t=""; while :; do j=$($X rest "v1/components?repository=$r${t:+&continuationToken=$t}"); c=$((c+$(echo "$j"|jq ".items|length"))); t=$(echo "$j"|jq -r ".continuationToken//empty"); [ -z "$t" ] && break; done
  : > /tmp/assets-$r.tsv; t=""; while :; do j=$($X rest "v1/assets?repository=$r${t:+&continuationToken=$t}"); echo "$j"|jq -r ".items[]|[.path,.fileSize,.contentType,(.lastDownloaded//\"-\"),.blobCreated]|@tsv" >> /tmp/assets-$r.tsv; t=$(echo "$j"|jq -r ".continuationToken//empty"); [ -z "$t" ] && break; done
  awk -F"\t" -v r=$r -v c=$c "{k=\"기타\"; if(\$1~/\/blobs\//)k=\"층·config\"; else if(\$1~/manifests\/sha256:/)k=\"매니페스트(digest)\"; else if(\$1~/manifests\//)k=\"태그\"; n[k]++; s[k]+=\$2} END{printf \"%s: 컴포넌트 %d | \",r,c; for(k in n) printf \"%s %d개 %.1fMB | \",k,n[k],s[k]/1048576; print \"\"}" /tmp/assets-$r.tsv
done; $X rest v1/blobstores | jq -r ".[]|\"blobstore API: blobCount \(.blobCount), total \(.totalSizeInBytes/1048576|floor)MB\""'
ssh 10.20.10.14 'd=$(sudo sh -c "ls -d /var/lib/kubelet/pods/*/volumes/kubernetes.io~empty-dir/data/blobs/default" | head -1); sudo sh -c "echo 디스크: content \$(du -sm $d/content | cut -f1)MB, bytes파일 \$(find $d/content -name \"*.bytes\" | wc -l)개, deleted=true 표시 \$(grep -l -r --include=*.properties \"^deleted=true\" $d/content 2>/dev/null | wc -l)개, tmp \$(du -sm $d/content/tmp 2>/dev/null | cut -f1)MB"'
