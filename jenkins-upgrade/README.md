# Jenkins 2.544(JDK 17) → 2.580.3 LTS(JDK 21) 업그레이드 검증

2026-12-07. Helm 차트로 올린 Jenkins 의 values 에서 컨트롤러와 에이전트 이미지 태그만 바꾸는 계획을 검증했다.
이미지 안의 JDK 버전, 보안 공지, 차트 템플릿을 직접 확인하고, 컨테이너로 실제 업그레이드를 해 봤다.

**결론: 고른 이미지는 맞고 그대로 올라간다. 다만 이미지만 바꾸면 플러그인의 보안 수정이 빠진다.**

## 대상

| | 기존 | 변경 |
|---|---|---|
| 컨트롤러 이미지 | `jenkins/jenkins:jdk17` | `jenkins/jenkins:2.580.3-lts-jdk21` |
| Jenkins 코어 | 2.544 | 2.580.3 |
| 에이전트 이미지 | `jenkins/inbound-agent:3256.v88a_f6e922152-1` | `jenkins/inbound-agent:3396.ve02b_5cde31b_2-5-jdk21` |
| Helm 차트 | jenkins 5.4.2 | 그대로 |
| 배포 | values 수정 → Git push → Argo CD sync | 그대로 |

계획은 values 의 `controller.image.tag`, `controller.image.tagLabel`, `agent.image.tag` 만 바꾸는 것이다.

## 1. 이미지가 맞는가

이미지 레이어에서 `/opt/java/openjdk/release` 를 꺼내 JDK 버전을 읽었다 (`skopeo copy` 후 tar 에서 추출).

| 이미지 | Jenkins | JDK | 만든 날 |
|---|---|---|---|
| `jenkins/jenkins:jdk17` | 2.544 | 17 계열 (레이어에서 꺼내 보지는 않음) | 2025-12-30 |
| `jenkins/jenkins:2.580.2-lts-jdk21` | 2.580.2 | 21.0.13 | — |
| `jenkins/jenkins:2.580.3-lts-jdk21` | 2.580.3 | **21.0.13.1** | 2026-11-25 |
| `jenkins/inbound-agent:3396.ve02b_5cde31b_2-5-jdk21` | — | **21.0.13.1** | 2026-11-25 |

- **2.580.3 이어야 한다.** 코어 보안 수정은 2.580.2 에 들어갔고(2026-10-28 공지), 2.580.3 은 JDK 를 21.0.13.1 로 올린 빌드다.
  2.580.2 는 JDK 21.0.13 이라 Java4Shell(CVE-2026-114938) 수정이 없다.
- **`jdk17` 태그는 2.544 에서 멈췄다.** Jenkins 의 Java 지원 정책 표에 Java 17 의 마지막 weekly 가 2.544(2025-12)로 적혀 있다.
  그 뒤로 이 태그는 갱신되지 않으므로, 2026년의 코어 보안 공지 6건(02-18, 03-18, 06-10, 08-05, 09-02, 10-28)이 전부 빠져 있다.
- **`2.580.3-lts-jdk21` 은 버전이 박힌 태그다.** 다음 LTS 가 나와도 따라가지 않는다. 따라가는 태그는 `lts-jdk21` 이다.
- **컨트롤러와 에이전트를 같이 바꿔야 한다.** 2.555.1 부터 에이전트 JVM 도 Java 21 이상이 필수다 (업그레이드 가이드 2.555.1).
- `tagLabel` 은 `tag` 를 직접 주면 쓰이지 않는다. 차트는 `tag` 가 비었을 때만 `<appVersion>-<tagLabel>` 로 조합한다.

## 2. values 두 곳만 바꾸면 무엇이 달라지나

차트 5.4.2 를 기존 값과 새 값으로 각각 `helm template` 해서 비교했다.
달라진 것은 컨트롤러 이미지(StatefulSet 의 init 컨테이너와 본 컨테이너, 테스트 파드)와 JCasC 안의 에이전트 이미지뿐이었다.

## 3. 실제로 올려 보기

맥의 podman 에서 컨테이너로 했다. 쿠버네티스와 에이전트는 포함하지 않았다.

1. `jenkins/jenkins:2.544-jdk17` 로 플러그인 16개를 지정해 설치했다 (의존성 포함 94개, [plugins.txt](plugins.txt)).
2. 차트 5.4.2 가 만드는 기본 JCasC 설정을 넣고 기동했다. 파이프라인 잡을 하나 만들었다.
3. 같은 홈 디렉터리에 이미지만 `2.580.3-lts-jdk21` 로 바꿔 기동했다.

**결과**

| 항목 | 결과 |
|---|---|
| 기동 | 정상. `Upgraded Jenkins from version 2.544 to version 2.580.3`, SEVERE 0건 |
| JVM | `21.0.13.1+2-LTS` |
| 플러그인 | 94개 전부 활성, 적재 실패 0 |
| 기존 파이프라인 잡 | 실행 성공 |
| 플러그인 보안 경고 | **3개 남음** |
| 업데이트가 있는 플러그인 | 18개 |

보안 경고가 남은 플러그인:

| 플러그인 | 2.544 에서 받은 버전 | 수정 버전 |
|---|---|---|
| `workflow-cps` | 4400.v300cf4f6cef5 | 4403.4405.va_b_cdb_b_d0b_89f |
| `pipeline-groovy-lib` | 798.v5cc688825312 | 822.vc95f70dea_db_7 |
| `workflow-multibranch` | 841.vec5b_9e1806ec | 842.v3a_b_59b_57b_e6e |

이 가운데 `workflow-cps` 와 `pipeline-groovy-lib` 는 2.544 에서 플러그인을 설치할 때 이미 취약하다는 경고가 나왔다 (나머지 출력은 잘라 봐서 확인하지 못했다). 수정 버전은 코어를 올린 뒤에야 받을 수 있었다.
곧 **코어를 올리지 않으면 플러그인도 고칠 수 없고, 코어만 올려서는 플러그인이 고쳐지지 않는다.**

## 4. 플러그인을 어떻게 올리나

차트의 초기화 스크립트(`apply_config.sh`)는 시작할 때마다 `jenkins-plugin-cli` 로 플러그인을 받은 뒤 이렇게 복사한다.

```sh
yes n | cp -i /usr/share/jenkins/ref/plugins/* /var/jenkins_plugins/
```

이미 있는 파일은 덮어쓰지 않는다. `controller.overwritePlugins: true` 일 때만 먼저 `plugins/*` 를 지운다.
새 이미지로 두 경우를 그대로 해 봤다.

| | 바뀐 플러그인 | 재기동 뒤 보안 경고 |
|---|---|---|
| 기본값 (`overwritePlugins: false`) | 1개 (새로 생긴 의존성만) | 3개 그대로 |
| `overwritePlugins: true` | 19개 | 0개. 95개 전부 활성 |

**권장 순서**

1. 현재 플러그인 목록과 버전을 뽑아 둔다 (`/pluginManager/api/json?depth=1`).
2. `/var/jenkins_home` 을 백업한다. 코어를 올리면 설정 형식이 바뀌어 되돌리기 어렵다.
3. 1번 목록을 values 의 `installPlugins`, `additionalPlugins` 와 대조한다.
   `overwritePlugins: true` 는 values 에 적힌 것만 다시 받는다. 화면에서 손으로 설치한 플러그인은 사라진다.
4. values 에 이미지 태그 두 곳과 `overwritePlugins: true` 를 같이 넣어 배포한다.
5. 기동 뒤 플러그인 보안 경고가 0 인지, 적재에 실패한 플러그인이 없는지 본다.

플러그인을 `이름:버전` 으로 고정해 뒀다면 그 버전이 새 코어에서 취약하지 않은지 따로 봐야 한다.
차트 5.4.2 의 기본 목록 4개는 2024년 버전으로 고정되어 있다.

## 5. 올리기 전에 확인할 것

- **JCasC 의 `crumbIssuer`**: 차트 5.4.2 의 기본 설정에는 아래 절이 들어간다 (`controller.csrf.defaultCrumbIssuer.enabled: true` 가 기본값).

  ```yaml
  crumbIssuer:
    standard:
      excludeClientIPFromCrumb: true
  ```

  이 속성은 Jenkins 에서 없어졌다 (업그레이드 가이드 2.555.1). 리허설에서는 2.544 에서 이미 이 절 때문에 기동이 실패했다.

  ```
  UnknownAttributesException: standard: Invalid configuration elements for type:
  class hudson.security.csrf.DefaultCrumbIssuer : excludeClientIPFromCrumb.
  ```

  2.544 로 돌고 있는 환경이라면 이미 빠져 있을 것이다. 렌더링된 JCasC ConfigMap 에서 확인한다.
  남아 있다면 `controller.csrf.defaultCrumbIssuer.enabled: false` 로 뺀다.
- **Jenkinsfile 이나 podTemplate 에 직접 적은 jnlp 이미지**: values 의 에이전트 태그와 무관하다.
  JDK 17 이미지가 박혀 있으면 그 잡은 에이전트가 붙지 못한다. 빌드용 컨테이너(maven 등)는 JDK 17 이어도 된다.
- **업데이트 센터에 닿지 않는 환경**: 2.580.1 부터 bouncycastle-api, JAXB, Trilead API 등 9개 플러그인이 war 에서 빠졌다.
  필요한데 받을 수 없으면 직접 넣어야 한다 (업그레이드 가이드 2.580.1).
- **내부 저장소에 새 이미지 두 개가 있는지.**

## 6. 하지 않은 것

- 쿠버네티스 위에서 차트로 배포하고 에이전트 파드가 붙는 것까지 보는 시험
- 실제 운영의 values 와 플러그인 조합 (리허설은 플러그인 16개를 지정한 94개 구성)
- x86-64 에서의 실행 (리허설은 arm64). Java4Shell 은 x86-64 의 AVX-512 VBMI 에서만 문제가 된다

## 근거

- Jenkins LTS 변경 이력: https://www.jenkins.io/changelog-stable/
- 업그레이드 가이드 2.555.x, 2.580.x: https://www.jenkins.io/doc/upgrade-guide/
- Java 지원 정책: https://www.jenkins.io/doc/book/platform-information/support-policy-java/
- 보안 공지 2026-10-28 (코어), 2026-11-25 (플러그인): https://www.jenkins.io/security/advisories/
- 차트 5.4.2 의 `templates/config.yaml`, `templates/_helpers.tpl`, `values.yaml`: https://github.com/jenkinsci/helm-charts/tree/jenkins-5.4.2/charts/jenkins

## 다시 해 보기

[rehearsal.sh](rehearsal.sh) 는 위 3·4절에서 친 명령을 순서대로 모은 것이다. podman 이 필요하다.
스크립트로 묶은 뒤 통으로 다시 돌려 보지는 않았다.
