#!/usr/bin/env bash
# 시험용 Nexus 호출 도우미 (registry VM 에서 실행). 비밀번호는 환경변수 NXPASS 로 준다.
: "${NXPASS:?시험 인스턴스의 admin 비밀번호를 NXPASS 로 준다}"
N=${N:-http://10.20.10.14:30081}; A="admin:$NXPASS"
rest() { curl -s -u $A "$N/service/rest/$1" "${@:2}"; }
# ext <action> <method> '<json data array>'
ext() { curl -s -u $A -H 'Content-Type: application/json' -H 'NX-ANTI-CSRF-TOKEN: x' -b 'NX-ANTI-CSRF-TOKEN=x' \
  "$N/service/extdirect" -d "{\"action\":\"$1\",\"method\":\"$2\",\"data\":${3:-null},\"type\":\"rpc\",\"tid\":1}"; }
"$@"
