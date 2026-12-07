#!/usr/bin/env bash
# Jenkins 2.544(JDK17) → 2.580.3(JDK21) 업그레이드 리허설. podman, helm, python3(pyyaml), curl 필요.
# README 의 3·4절에서 친 명령을 순서대로 모았다.
set -euo pipefail
OLD=docker.io/jenkins/jenkins:2.544-jdk17
NEW=docker.io/jenkins/jenkins:2.580.3-lts-jdk21
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d); PORT=18080; VOL=jkhome; NAME=jk
PW=$(openssl rand -hex 8)          # 시험용 관리자 비밀번호. 파일로 남기지 않는다.
URL=http://localhost:$PORT

wait_up() { for _ in $(seq 1 60); do podman logs --since "${1:-10m}" $NAME 2>&1 | grep -q -E "fully up and running|Failed to initialize Jenkins" && return; sleep 5; done; }
groovy()  { CR=$(curl -s -c "$W/cj" -u admin:"$PW" $URL/crumbIssuer/api/json | python3 -c "import json,sys;d=json.load(sys.stdin);print(d['crumbRequestField']+':'+d['crumb'])")
            curl -s -b "$W/cj" -u admin:"$PW" -H "$CR" --data-urlencode "script=$1" $URL/scriptText; }
run()     { podman rm -f $NAME >/dev/null 2>&1 || true
            podman run -d --name $NAME -p $PORT:8080 -v $VOL:/var/jenkins_home:z \
              -e CASC_JENKINS_CONFIG=/var/jenkins_home/casc_configs -e JAVA_OPTS=-Djenkins.install.runSetupWizard=false "$1" >/dev/null; wait_up; }
REPORT='import jenkins.security.UpdateSiteWarningsMonitor as M
def j=jenkins.model.Jenkins.instance; def m=j.getExtensionList(M)[0]; def pm=j.pluginManager
println "코어 " + jenkins.model.Jenkins.VERSION + ", 플러그인 " + pm.plugins.size() + ", 활성 " + pm.plugins.count{it.isActive()} + ", 실패 " + pm.failedPlugins.collect{it.name}
println "보안 경고: " + m.getActivePluginWarningsByPlugin().collect{ p, w -> p.shortName + ":" + p.version }
println "업데이트 있음: " + pm.plugins.count{ it.hasUpdate() }'
report()  { groovy 'jenkins.model.Jenkins.instance.updateCenter.updateAllSites()' >/dev/null; sleep 5; groovy "$REPORT"; }

# 1. 차트 5.4.2 의 기본 JCasC 를 뽑는다. crumbIssuer 절은 2.544 에서 이미 기동을 막으므로 뺀다.
curl -sSL -o "$W/chart.tgz" https://github.com/jenkinsci/helm-charts/releases/download/jenkins-5.4.2/jenkins-5.4.2.tgz
helm template jenkins "$W/chart.tgz" --set controller.image.tag=jdk17 > "$W/old.yaml"
python3 - "$W" "$PW" <<'EOF'
import sys, yaml
w, pw = sys.argv[1], sys.argv[2]
for d in yaml.safe_load_all(open(f'{w}/old.yaml')):
    if d and d['kind'] == 'ConfigMap' and 'jcasc-default-config.yaml' in d.get('data', {}):
        s = d['data']['jcasc-default-config.yaml']
        s = s.replace('${chart-admin-username}', 'admin').replace('${chart-admin-password}', pw)
        a, b = s.index('  crumbIssuer:'), s.index('security:')
        open(f'{w}/casc.yaml', 'w').write(s[:a] + s[b:])
EOF

# 2. 기존 상태: 2.544 + 플러그인
podman volume create $VOL >/dev/null
podman run --rm -u 0 -v $VOL:/var/jenkins_home:z -v "$W":/w:ro -v "$HERE":/h:ro $OLD bash -c '
  mkdir -p /var/jenkins_home/plugins /var/jenkins_home/casc_configs && cp /w/casc.yaml /var/jenkins_home/casc_configs/
  jenkins-plugin-cli --war /usr/share/jenkins/jenkins.war --plugin-file /h/plugins.txt --latest true -d /var/jenkins_home/plugins 2>&1 | grep -E "SECURITY|Done"
  chown -R 1000:1000 /var/jenkins_home'
run $OLD;  echo "== 2.544";                          report

# 3. 계획대로: 이미지만 바꾼다
run $NEW;  echo "== 2.580.3, 플러그인 그대로";         report

# 4. 차트의 플러그인 복사를 흉내 낸다. $1=keep 이면 덮어쓰지 않고, overwrite 면 지우고 복사한다.
plugins() { podman stop $NAME >/dev/null
  podman run --rm -u 0 -v $VOL:/var/jenkins_home:z -v "$HERE":/h:ro $NEW bash -c "
    jenkins-plugin-cli --war /usr/share/jenkins/jenkins.war --plugin-file /h/plugins.txt --latest true >/dev/null 2>&1
    [ $1 = overwrite ] && rm -rf /var/jenkins_home/plugins/*
    yes n | cp -i /usr/share/jenkins/ref/plugins/* /var/jenkins_home/plugins/ 2>/dev/null; chown -R 1000:1000 /var/jenkins_home/plugins"
  podman start $NAME >/dev/null; sleep 10; wait_up 15s; }
plugins keep;      echo "== overwritePlugins=false";  report
plugins overwrite; echo "== overwritePlugins=true";   report

echo "정리: podman rm -f $NAME && podman volume rm $VOL"
