#!/usr/bin/env bash
# registry VM 에서 실행.  task.sh mk <typeId> <이름> '<properties json>'  /  task.sh run <이름>
X=/tmp/nx.sh
case "$1" in
 mk) $X ext coreui_Task create "[{\"typeId\":\"$2\",\"name\":\"$3\",\"enabled\":true,\"schedule\":\"manual\",\"alertEmail\":\"\",\"notificationCondition\":\"FAILURE\",\"properties\":$4}]" | jq -c '{ok:.result.success, id:.result.data.id, msg:(.result.message // .message)}';;
 run) id=$($X rest v1/tasks | jq -r --arg n "$2" '.items[]|select(.name==$n)|.id'); [ -n "$id" ] || { echo "태스크 없음: $2"; exit 1; }
   s=$(date +%s); $X rest v1/tasks/$id/run -X POST -o /dev/null -w "run $2 -> %{http_code}"; sleep 2
   while [ "$($X rest v1/tasks/$id | jq -r .currentState)" = RUNNING ]; do sleep 2; done
   $X rest v1/tasks/$id | jq -r '" | 결과 \(.lastRunResult) (\(.currentState))"' | tr -d '\n'; echo " $(( $(date +%s)-s ))s";;
esac
