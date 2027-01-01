#!/usr/bin/env bash
# 맥에서 실행. DB(백업 사본)와 디스크를 같은 시점에 한 줄씩 요약한다.  dbstate.sh <라벨>
cd "$(dirname "$0")"
echo "=== $1"
./dbq.sh "
SELECT 'DB 컴포넌트(태그) ' || COUNT(*) FROM DOCKER_COMPONENT;
SELECT 'DB 자산 ' || KIND || ' ' || COUNT(*) || '개 ' || ROUND(SUM(ASSET_BLOB_SIZE)/1048576.0,1) || 'MB' FROM DOCKER_ASSET GROUP BY KIND ORDER BY KIND;
SELECT 'DB asset_blob ' || COUNT(*) || '개 ' || ROUND(SUM(BLOB_SIZE)/1048576.0,1) || 'MB, 그중 자산이 가리키지 않는 것 ' || SUM(CASE WHEN a.ASSET_ID IS NULL THEN 1 ELSE 0 END) || '개 ' || ROUND(SUM(CASE WHEN a.ASSET_ID IS NULL THEN BLOB_SIZE ELSE 0 END)/1048576.0,1) || 'MB' FROM DOCKER_ASSET_BLOB b LEFT JOIN DOCKER_ASSET a ON a.ASSET_BLOB_ID=b.ASSET_BLOB_ID;
SELECT 'DB soft_deleted_blobs ' || COUNT(*) || '개' FROM SOFT_DELETED_BLOBS;
SELECT 'DB blob_store_metrics ' || BLOB_COUNT || '개 ' || ROUND(TOTAL_SIZE/1048576.0,1) || 'MB' FROM BLOB_STORE_METRICS;" | sed -n 's/^--> //p'
ssh 10.20.10.14 'd=$(sudo sh -c "ls -d /var/lib/kubelet/pods/*/volumes/kubernetes.io~empty-dir/data/blobs/default" | head -1); sudo sh -c "echo 디스크 \$(du -sm $d/content | cut -f1)MB, bytes 파일 \$(find $d/content -name \"*.bytes\" | wc -l)개, deleted=true \$(grep -l -r --include=*.properties \"^deleted=true\" $d/content 2>/dev/null | wc -l)개"'
