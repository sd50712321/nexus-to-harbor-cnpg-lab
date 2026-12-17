#!/usr/bin/env bash
# registry VM 에서 실행. 층 크기를 알 수 있는 시험 이미지를 만들어 dh(hosted) 에 올린다.
set -eu
R=10.20.10.14:30501; W=/tmp/nxgc-build; rm -rf $W; mkdir -p $W; cd $W
P="sudo podman"
$P login --tls-verify=false -u admin -p $NXPASS $R >/dev/null
mk() {  # mk <repo:tag> <layerMB> [base]
  d=$(mktemp -d -p $W); head -c $(($2*1024*1024)) /dev/urandom > $d/data.bin
  printf 'FROM %s\nCOPY data.bin /data-%s.bin\n' "${3:-docker.io/library/busybox:1.36}" "$RANDOM" > $d/Containerfile
  $P build -q --format docker -t $R/$1 $d >/dev/null; $P push -q --tls-verify=false $R/$1; echo "pushed $1 (${2}MB)"; }
mk app:v1 5; mk app:v2 5; mk app:v3 5
mk app:latest 6; mk app:latest 6; mk app:latest 6       # 같은 태그 덮어쓰기 3번 → 앞의 둘은 태그 없는 매니페스트
mk dig:1 7                                              # 뒤에서 태그만 지운다
mk broken:1 4                                           # 뒤에서 층 하나를 지운다
mk keep:1 3
mk policy:old 8; mk policy:new 8                        # 정리 정책(regex) 대상
# OCI 형식 한 개
d=$(mktemp -d -p $W); head -c 2097152 /dev/urandom > $d/data.bin; printf 'FROM docker.io/library/alpine:3.20\nCOPY data.bin /d.bin\n' > $d/Containerfile
$P build -q --format oci -t $R/oci:1 $d >/dev/null; $P push -q --tls-verify=false $R/oci:1; echo pushed oci:1
# 멀티 아키텍처 인덱스 (amd64 + arm64 버전 alpine)
sudo skopeo copy -q --all --dest-tls-verify=false --dest-creds admin:$NXPASS docker://docker.io/library/alpine:3.21 docker://$R/multi:3.21 && echo pushed multi:3.21 || echo "multi 실패"
# schema1
sudo skopeo copy -q --format v2s1 --dest-tls-verify=false --dest-creds admin:$NXPASS docker://$R/keep:1 docker://$R/legacy:s1 --src-tls-verify=false --src-creds admin:$NXPASS && echo pushed legacy:s1 || echo "schema1 push 실패"
# 끝내지 않은 업로드 2건 (각 3MB)
for i in 1 2; do
  loc=$(curl -s -u admin:$NXPASS -X POST -D - -o /dev/null http://$R/v2/app/blobs/uploads/ | awk 'tolower($1)=="location:"{print $2}' | tr -d '\r')
  case "$loc" in http*) u=$loc;; *) u=http://$R$loc;; esac
  head -c 3145728 /dev/urandom | curl -s -u admin:$NXPASS -X PATCH -H 'Content-Type: application/octet-stream' --data-binary @- -o /dev/null -w "미완료 업로드 $i: %{http_code}\n" "$u"
done
