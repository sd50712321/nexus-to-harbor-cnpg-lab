#!/bin/bash
# 노드에서 root 로 상시 실행. 1초마다 보고, Suspended 인 Longhorn dm 이나 5초 넘은 D 상태 프로세스가 있을 때만 한 줄.
# 정상 멈춤은 1초 안에 끝나므로 같은 이름이 연속으로 찍히면 길어진 것이다.
while true; do
  t=$(date -u +%T)
  s=$(dmsetup info -c --noheadings -o name,suspended,open 2>/dev/null | grep '^pvc-' | grep Susp | sed 's/^pvc-\(........\)[^:]*/\1/' | tr '\n' ' ')
  d=$(ps -eo stat,etimes,comm --no-headers | awk '$1~/^D/ && $2>5{print $3"("$2"s)"}' | sort | uniq -c | tr -s ' ' | tr '\n' ',')
  [ -n "$s$d" ] && echo "$t S[$s] D[$d]"
  sleep 1
done
