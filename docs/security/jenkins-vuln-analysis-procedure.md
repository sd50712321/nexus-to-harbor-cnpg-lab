# Jenkins 취약점 분석 절차

> 이 문서는 내부 LLM이 Jenkins 취약점 분석을 보조할 때 따라야 할 절차를 정의한다.
> 사람이 수집한 입력 자료(0장)를 받아 1~8장 순서대로 판정하고, 9장 형식으로 결과를 낸다.

## 문서 사용 규칙 (LLM용)

- 입력 자료에 없는 사실은 추정하지 말고 `확인 필요`로 표시한다.
- CVE 번호, 수정 버전은 반드시 Jenkins 공식 보안 권고[^advisory] 또는 입력으로 받은 update-center 데이터에 근거해 적는다. 기억에 의존해 버전 숫자를 만들어내지 않는다.
- "버전 업그레이드로 해결되는 항목"과 "업그레이드로 해결되지 않는 항목"을 항상 분리해서 보고한다.
- 판정은 `조치 필요` / `위험 수용 가능` / `오탐` / `확인 필요` 네 가지 중 하나로만 내린다.

## 분석 범위

| 구분 | 대상 | 업그레이드로 해결 |
|---|---|---|
| A | 코어(WAR), 에이전트(remoting), 플러그인, JDK | 예 |
| B | 수정본 없는 플러그인, deprecated 플러그인 | 아니오 (제거/대체) |
| C | 과거 노출 가능성이 있는 시크릿 | 아니오 (교체) |
| D | 컨트롤러 보안 설정 | 아니오 (설정 변경) |
| E | 파이프라인 신뢰 경계 | 아니오 (권한/구조 변경) |
| F | 실행 환경(이미지, OS, 서블릿 컨테이너, 프록시, 도구) | 별도 패치 |
| G | 스캐너 결과의 오탐 분류 | 해당 없음 |
| H | 네트워크 노출면, 감사 로그 | 아니오 |

---

## 0. 입력 자료 수집

아래 스크립트는 Script Console[^scriptconsole](`/manage/script`)에서 실행한다. 클래스/메서드 이름은 Jenkins 버전에 따라 다를 수 있으므로 오류가 나면 해당 항목은 `확인 필요`로 넘긴다.

### 0-1. 코어 버전, JDK

```groovy
println "core=" + Jenkins.VERSION
println "java=" + System.getProperty("java.version")
println "java.vendor=" + System.getProperty("java.vendor")
println "container=" + Jenkins.get().servletContext.serverInfo
```

### 0-2. 플러그인 목록

```groovy
Jenkins.get().pluginManager.plugins.sort { it.shortName }.each {
  println "${it.shortName}\t${it.version}\tactive=${it.isActive()}\tdeprecated=${it.isDeprecated()}\thasUpdate=${it.hasUpdate()}"
}
```

### 0-3. Jenkins가 인지하고 있는 보안 경고

```groovy
import jenkins.security.UpdateSiteWarningsMonitor
def m = ExtensionList.lookupSingleton(UpdateSiteWarningsMonitor)
println "== core =="
m.activeCoreWarnings.each { println "${it.id}\t${it.message}\t${it.url}" }
println "== plugins =="
m.activePluginWarningsByPlugin.each { p, ws ->
  ws.each { println "${p.shortName}\t${p.version}\t${it.id}\t${it.url}" }
}
```

폐쇄망이라 업데이트 센터[^updatecenter] 메타데이터가 오래됐다면 이 결과는 불완전하다. 메타데이터 갱신 일자를 함께 기록한다.

### 0-4. 에이전트

```groovy
Jenkins.get().computers.each { c ->
  def ver = (c instanceof hudson.slaves.SlaveComputer) ? c.slaveVersion : "n/a"
  def java = c.isOnline() ? c.systemProperties["java.version"] : "offline"
  println "${c.name ?: 'built-in'}\tremoting=${ver}\tjava=${java}\tlauncher=${c.node?.launcher?.class?.simpleName}"
}
```

### 0-5. 보안 설정

```groovy
def j = Jenkins.get()
println "builtInExecutors=" + j.numExecutors
println "agentPort=" + j.slaveAgentPort            // -1=비활성, 0=랜덤, 그 외=고정 포트
println "csrf=" + (j.crumbIssuer?.class?.simpleName ?: "DISABLED")
println "markup=" + j.markupFormatter.class.simpleName
println "realm=" + j.securityRealm.class.simpleName
println "signup=" + j.securityRealm.allowsSignup()
println "authz=" + j.authorizationStrategy.class.simpleName
println "anonymousRead=" + j.getACL().hasPermission2(Jenkins.ANONYMOUS2, Jenkins.READ)
```

### 0-6. Script Approval

```groovy
import org.jenkinsci.plugins.scriptsecurity.scripts.ScriptApproval
def sa = ScriptApproval.get()
println "approvedSignatures=" + sa.approvedSignatures.size()
sa.approvedSignatures.each { println it }
println "approvedScriptHashes=" + sa.approvedScriptHashes.size()
```

### 0-7. 그 외 사람이 직접 채울 항목

- 현재 버전으로 올리기 전 운영했던 코어 버전과 기간 (2장 판정에 필수)
- 배포 형태: 컨테이너(이미지 태그, 베이스 이미지) / WAR 단독 / Tomcat 등 외부 서블릿 컨테이너
- 앞단 리버스 프록시 종류와 버전
- Jenkins URL이 도달 가능한 네트워크 범위(인터넷 / 사내 전체 / 특정 대역)
- Global Shared Library[^sharedlib] 저장소 목록과 커밋 권한자 범위
- `init.groovy.d/` 스크립트 존재 여부, JCasC[^jcasc] yaml의 시크릿 주입 방식
- 에이전트에 컨테이너 런타임 소켓(Docker/Podman) 마운트 여부
- 스캐너(Trivy 등) 원본 결과 파일

---

## 1. 버전 기반 취약점 (구분 A, B)

1. 0-1의 코어 버전을 공식 보안 권고[^advisory]와 대조해 미적용 권고를 나열한다.
2. 0-3 결과의 각 플러그인 경고에 대해 수정 버전 존재 여부를 확인한다.
   - 수정 버전 있음 → `조치 필요 (업그레이드)`, 목표 버전 명시
   - 수정 버전 없음 → `조치 필요 (제거 또는 대체)`. 업그레이드로 해결 불가임을 명시
3. 0-2에서 `deprecated=true`인 플러그인은 경고가 없어도 제거 후보로 올린다.
4. `active=false`인 플러그인은 로드되지 않지만 파일이 남아 스캐너에 잡힌다. 삭제 대상으로 분류한다.
5. 플러그인 업그레이드가 요구하는 최소 코어 버전, 코어가 요구하는 최소 JDK 버전을 확인해 업그레이드 순서를 정한다. 일반 순서: JDK → 코어 → 플러그인 → 에이전트.
6. 0-4에서 에이전트 remoting[^remoting] 버전과 에이전트 JDK가 컨트롤러와 호환되는지 확인한다. 컨테이너형 에이전트는 이미지 태그 기준으로 본다.

## 2. 시크릿 노출 이력 (구분 C)

업그레이드는 앞으로의 공격만 막는다. 과거 취약 기간에 이미 유출된 시크릿은 그대로 유효하다.

1. 0-7의 과거 운영 버전이 "인증 없이 또는 낮은 권한으로 컨트롤러 파일을 읽을 수 있는 취약점"의 영향 범위였는지 권고문으로 확인한다. 대표 사례는 CVE-2024-23897[^cve23897].
2. 해당 기간에 Jenkins가 신뢰할 수 없는 네트워크에서 도달 가능했는지 확인한다.
3. 두 조건이 모두 참이면 `조치 필요 (시크릿 교체)`:
   - Credentials에 저장된 모든 자격증명(외부 시스템 쪽에서 재발급)
   - 사용자 API 토큰
   - 에이전트 접속 시크릿
4. 판단 근거가 부족하면 `확인 필요`로 두고 필요한 자료(액세스 로그 보존 기간 등)를 적는다.

배경: `secrets/master.key`[^masterkey]와 `secrets/hudson.util.Secret`, `credentials.xml`이 함께 유출되면 저장된 자격증명 전체를 복호화할 수 있다.

## 3. 컨트롤러 보안 설정 (구분 D)

0-5, 0-6 결과로 판정한다.

| 항목 | 안전 기준 | 위반 시 위험 |
|---|---|---|
| `builtInExecutors` | 0 | 컨트롤러에서 실행된 빌드가 `JENKINS_HOME` 전체(시크릿 포함)를 읽고 쓸 수 있음 |
| `agentPort` | -1, 또는 필요한 경우에만 고정 포트 + 방화벽 제한 | 인바운드 TCP 에이전트 포트가 불필요하게 노출됨. WebSocket[^websocket] 방식으로 대체 가능 |
| `csrf` | DISABLED가 아닐 것 | CSRF[^csrf]로 로그인한 관리자의 브라우저를 통해 임의 요청 실행 |
| `markup` | `RawHtmlMarkupFormatter`(Safe HTML) 또는 `EscapedMarkupFormatter` | 설명란 등에 스크립트 삽입 → 저장형 XSS[^xss] |
| `signup` | false | 누구나 계정 생성 가능 |
| `authz` | `Unsecured`, `FullControlOnceLoggedIn`, `Legacy`가 아닐 것 | 로그인만 하면 전원 관리자 |
| `anonymousRead` | false | 미인증 사용자가 잡/빌드 로그 열람, 다수 취약점의 전제 조건 충족 |
| Script Approval | 승인 시그니처가 최소한일 것 | 아래 참조 |

Script Approval 판정: 승인 목록에 다음 유형이 있으면 `조치 필요`로 올린다. 샌드박스[^sandbox] 탈출과 동등하기 때문이다.

- `java.lang.Runtime`, `java.lang.ProcessBuilder`, `groovy.lang.GroovyShell` 관련
- `staticMethod org.codehaus.groovy.runtime.DefaultGroovyMethods execute ...`
- `java.io.File` 생성자/읽기/쓰기, `java.lang.Class forName`, 리플렉션 계열
- `jenkins.model.Jenkins getInstance` 및 그 하위 메서드

추가 확인: 레거시 API 토큰 사용 여부, 사용하지 않는 계정, 관리자 권한 보유자 수.

## 4. 파이프라인 신뢰 경계 (구분 E)

1. Global Shared Library[^sharedlib]는 샌드박스 없이 컨트롤러 JVM 권한으로 실행된다. 해당 저장소의 커밋 권한자 = 사실상 Jenkins 관리자. 권한자 범위가 관리자 집단보다 넓으면 `조치 필요`.
2. `init.groovy.d/`의 스크립트는 기동 시 관리자 권한으로 실행된다. 파일 변경 권한과 내용의 하드코딩 시크릿을 확인한다.
3. JCasC[^jcasc] yaml에 평문 시크릿이 있으면 `조치 필요`. 환경변수/시크릿 스토어 참조로 바꾼다.
4. 외부 기여자의 PR/MR이 자동 빌드되는 잡이 있으면, 수정된 Jenkinsfile이 신뢰된 것으로 실행되는지 확인한다.
5. 자격증명 스코프: 전역(Global) 스코프 자격증명은 모든 잡이 쓸 수 있다. 폴더 스코프로 좁힐 수 있는지 본다.

## 5. 실행 환경 (구분 F)

1. 컨테이너 배포: 컨트롤러 이미지와 에이전트 이미지를 각각 별도 항목으로 평가한다. 베이스 OS 패키지(git, openssh, curl 등)의 취약점은 Jenkins 업그레이드와 무관하게 이미지 재빌드가 필요하다.
2. 서블릿 컨테이너: 0-1의 `container` 값이 Jetty면 WAR 내장본(Winstone[^winstone])이므로 코어 업그레이드에 포함된다. Tomcat 등 외부 컨테이너면 별도 패치 대상이다.
3. 리버스 프록시(nginx, Apache httpd 등) 버전과 TLS 설정.
4. 에이전트의 컨테이너 런타임 소켓 마운트: 마운트되어 있으면 빌드 잡이 호스트 root와 동등한 권한을 얻는다. `조치 필요` 또는 명시적 위험 수용.
5. Global Tool Configuration의 Maven/Gradle/Node/JDK 자동 설치 버전.
6. `JENKINS_HOME` 파일 권한과 백업본의 보관 위치/접근 권한. 백업에는 시크릿이 그대로 들어 있다.

## 6. 스캐너 결과 분류 (구분 G)

SCA[^sca] 스캐너는 플러그인 `.hpi`/`.jpi` 안에 번들된 라이브러리의 CVE를 그대로 보고한다. 각 항목을 다음 순서로 분류한다.

1. Jenkins 공식 권고에 해당 플러그인/코어 항목으로 등재되어 있는가 → 1장에서 처리, 중복 제거.
2. 등재되지 않은 번들 라이브러리 CVE:
   - 해당 플러그인의 최신 버전에서 라이브러리가 올라갔는가 → `조치 필요 (업그레이드)`
   - 최신 버전에도 그대로인가 → 취약 기능의 도달 가능성을 평가. 판단 불가면 `확인 필요`, 도달 불가 근거가 있으면 `오탐` 또는 `위험 수용 가능`으로 근거와 함께 기록
3. 비활성/미사용 플러그인에서 나온 항목 → 플러그인 삭제로 일괄 해소.
4. OS 패키지 항목 → 5장으로 이관.

근거 없이 `오탐`으로 판정하지 않는다.

## 7. 네트워크 노출면과 감사 (구분 H)

1. 도달 가능 범위별로 다음 엔드포인트의 접근 통제를 확인한다: `/cli`, `/script`, `/manage`, 웹훅 수신 경로, 에이전트 포트.
2. 인터넷에 직접 노출되어 있으면 그 자체를 `조치 필요`로 올리고, 2장 판정의 가중 요인으로 쓴다.
3. 감사 로그: 로그인, 설정 변경, 잡 설정 변경, Script Console 실행 기록이 남는지와 보존 기간.

## 8. 우선순위 기준

| 순위 | 조건 |
|---|---|
| P0 | 미인증 원격 코드 실행/파일 읽기 권고 미적용, 또는 2장에서 시크릿 교체 필요 판정 |
| P1 | 수정본 없는 플러그인 중 사용 중인 것, `authz`/`anonymousRead`/`signup` 위반, 컨트롤러 인터넷 노출 |
| P2 | 인증된 사용자 권한 상승 계열, Script Approval 위험 시그니처, Shared Library 권한 과다, 런타임 소켓 마운트 |
| P3 | 그 외 설정 항목, 번들 라이브러리 CVE 중 도달 가능성 낮은 것, 미사용 플러그인 정리 |

## 9. 출력 형식

항목마다 아래 필드를 채운 표 또는 JSON 배열로 출력한다.

```json
{
  "id": "A-001",
  "category": "A|B|C|D|E|F|G|H",
  "target": "대상 (코어, 플러그인 shortName, 설정 키 등)",
  "current": "현재 상태 또는 버전",
  "finding": "발견 내용",
  "reference": "권고문 ID/URL 또는 입력 자료 내 근거 위치",
  "verdict": "조치 필요|위험 수용 가능|오탐|확인 필요",
  "fixed_by_upgrade": true,
  "action": "구체적 조치",
  "priority": "P0|P1|P2|P3",
  "open_questions": "판정에 부족한 자료"
}
```

마지막에 요약을 붙인다: 구분별 건수, `fixed_by_upgrade=false`인 항목 목록, `확인 필요` 항목과 필요한 추가 자료.

---

## 용어 각주

[^advisory]: **Jenkins 보안 권고(Security Advisory)**: Jenkins 보안팀이 코어와 플러그인 취약점을 묶어 공개하는 공식 문서. `https://www.jenkins.io/security/advisories/`에 날짜별로 게시되며, 각 항목에 `SECURITY-nnnn` ID, CVE 번호, 영향 버전, 수정 버전(또는 "수정 없음")이 적힌다. 같은 데이터가 업데이트 센터 메타데이터의 `warnings` 배열로 배포되어 관리 화면 경고로 나타난다.

[^scriptconsole]: **Script Console**: 컨트롤러 JVM 안에서 임의 Groovy 코드를 실행하는 관리자 기능. 샌드박스가 없어 Jenkins 내부 객체와 호스트 파일시스템에 전부 접근한다. Overall/Administer 권한이 필요하며, 이 권한 보유는 컨트롤러 호스트의 셸 권한과 동등하다.

[^updatecenter]: **업데이트 센터(Update Center)**: 플러그인 목록, 버전, 의존성, 보안 경고, deprecation 정보를 담은 서명된 JSON(`update-center.json`)을 제공하는 저장소. Jenkins가 주기적으로 내려받아 "업데이트 있음"과 보안 경고를 계산한다. 폐쇄망에서는 미러를 쓰는데, 미러가 오래되면 경고도 누락된다.

[^remoting]: **Remoting**: 컨트롤러와 에이전트가 통신하는 라이브러리(`agent.jar`). 양쪽이 채널을 열고 직렬화된 Java 객체와 명령을 주고받아, 컨트롤러가 에이전트에서 코드를 실행시킨다. 채널이 양방향이므로 버전이 낮은 에이전트는 호환성 문제와 함께 에이전트→컨트롤러 방향 공격면이 된다.

[^cve23897]: **CVE-2024-23897**: Jenkins CLI의 인자 파서(args4j)가 `@경로` 형태 인자를 해당 파일의 내용으로 치환하는 기능을 켜 둔 것이 원인인 임의 파일 읽기 취약점. 권한이 없는 공격자도 파일 일부 줄을, Overall/Read 권한이 있으면 파일 전체를 읽을 수 있었다. 읽은 시크릿을 이용해 원격 코드 실행으로 이어질 수 있다. 영향/수정 버전은 권고문에서 확인한다.

[^masterkey]: **master.key**: `JENKINS_HOME/secrets/`에 있는 키 파일. 이 키로 `hudson.util.Secret` 키 파일을 암호화하고, 그 키로 `credentials.xml` 등의 시크릿 값을 AES 암호화한다. 즉 키와 암호문이 같은 디스크에 있으므로, 파일 읽기 취약점 하나로 전체 자격증명이 복호화된다.

[^websocket]: **WebSocket 에이전트 연결**: 인바운드 에이전트가 별도 TCP 포트 대신 Jenkins의 HTTP(S) 포트로 WebSocket 연결을 맺어 remoting 채널을 운반하는 방식. 리버스 프록시와 TLS를 그대로 통과하므로 전용 포트를 열 필요가 없다.

[^csrf]: **CSRF(Cross-Site Request Forgery)**: 공격자의 웹페이지가 피해자 브라우저의 로그인 세션 쿠키를 이용해 피해자 모르게 요청을 보내는 공격. Jenkins는 crumb(세션에 묶인 일회성 토큰)을 요청마다 요구해, 공격자 페이지가 토큰을 알 수 없게 하는 방식으로 막는다.

[^xss]: **저장형 XSS(Stored Cross-Site Scripting)**: 공격자가 입력한 스크립트가 서버에 저장되었다가 다른 사용자의 브라우저에서 실행되는 취약점. Jenkins에서는 잡 설명, 빌드 설명 등이 경로가 된다. Markup Formatter가 허용 태그만 남기거나 전부 이스케이프해서 막는다.

[^sandbox]: **Groovy 샌드박스 / Script Security**: 파이프라인 스크립트의 메서드 호출을 가로채 허용 목록(whitelist)과 대조하는 장치. 목록에 없는 호출은 차단되고 관리자 승인 대기열(Script Approval)에 올라간다. 관리자가 승인한 시그니처는 이후 모든 스크립트에 허용되므로, 위험한 시그니처 하나가 샌드박스 전체를 무력화한다.

[^sharedlib]: **Global Shared Library**: 여러 파이프라인이 공유하는 Groovy 코드를 Git 저장소에서 불러오는 기능. 전역(Global)으로 등록한 라이브러리는 "신뢰됨"으로 취급되어 샌드박스 검사 없이 실행된다. 폴더 단위 라이브러리는 샌드박스 안에서 실행된다.

[^jcasc]: **JCasC(Jenkins Configuration as Code)**: Jenkins 설정을 yaml로 선언하고 기동 시 적용하는 플러그인. 시크릿은 `${ENV_VAR}` 형태로 환경변수, 파일, 외부 시크릿 스토어에서 주입하도록 되어 있으며, yaml에 평문으로 적으면 저장소 열람자 전원에게 노출된다.

[^winstone]: **Winstone**: `jenkins.war`를 `java -jar`로 직접 실행할 때 쓰이는 내장 런처. 내부에 Jetty 서블릿 컨테이너를 포함하므로, 이 방식에서는 Jetty 취약점 패치가 Jenkins 코어 릴리스에 포함되어 온다.

[^sca]: **SCA(Software Composition Analysis)**: 산출물에 포함된 오픈소스 라이브러리의 이름과 버전을 식별해 알려진 CVE 데이터베이스와 대조하는 분석. 라이브러리의 존재만 보고 취약 코드가 실제로 호출되는지는 보지 않으므로, 도달 가능성 평가가 따로 필요하다.
