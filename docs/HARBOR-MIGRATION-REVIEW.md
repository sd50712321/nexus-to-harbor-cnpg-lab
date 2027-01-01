# Harbor 이관 리뷰 요약 (30분용)

Nexus 의 사내 빌드 이미지를 Harbor 로 옮긴 작업을 30분 안에 훑기 위한 요약이다. 핵심만 적었고, 근거와 실측은 각 절 끝의 문서에 있다.

각 항목에 출처를 붙였다.

- `[랩]` 랩 클러스터에서 직접 해 본 것. 초 단위 수치는 랩 규모의 값이라 운영에 그대로 옮기지 않는다.
- `[운영]` 운영에서 실제로 한 것으로 전달받은 내용. 이 저장소에 실측 기록은 없다.
- `[확인 필요]` 이 문서를 쓰는 시점에 값이 없는 것. 리뷰 전에 채운다.

## 1. 한눈에

| 주제 | 요지 |
|---|---|
| 쿠버네티스 | 클러스터 설정은 바뀐 것이 없다. 바뀌는 곳은 노드의 containerd 레지스트리 설정과 CI 의 push 주소뿐이다 |
| Longhorn | 문제는 두 가지였다. 재부팅 뒤 디스크가 안 붙는 것(`/dev/sdX` 이름 변경)과 파드가 멈추는 것(굳은 dm) |
| 이관 | Skopeo 로 운영 Nexus → 스탠바이 Nexus → Harbor 순서로 옮겼다. digest 를 보존하므로 이미지 경로와 digest 가 그대로다 |

## 2. 구성 (5분)

바뀌지 않은 것 `[운영]`

- control plane `<마스킹>`대 + 워커 `<마스킹>`대, Kubernetes `<마스킹>` (Kubespray), containerd (데이터 경로는 별도 데이터 디스크)
- Cilium 은 Kubespray 와 따로 설치, nodelocaldns 없음, CoreDNS 는 hostNetwork
- 파드 볼륨은 전부 Longhorn V2 동적 프로비저닝. Harbor 의 DB 는 CloudNativePG, 그 볼륨도 Longhorn

새로 들어간 것

- Harbor chart 1.19.4 (Harbor 2.15.x). 계정은 로컬 계정과 로봇 계정 `[운영]`
- Jenkins 와 Argo CD 는 Keycloak(LDAP) 로그인. Harbor 는 여기에 묶지 않았다 `[운영]`
- Nexus 는 없애지 않는다. 퍼블릭 이미지는 Nexus, 사내 빌드 이미지는 Harbor 로 나눈다

노드에서 바뀌는 것은 containerd 설정 하나다 `[랩]`

- `/etc/containerd/certs.d/<레지스트리 호스트>/hosts.toml` 로 호스트별 목적지를 정한다. 매니페스트를 쓰는 사람은 레지스트리를 구분하지 않아도 된다
- `hosts.toml` 에는 경로를 바꿔 쓰는 기능이 없다. 그래서 이관할 때 이미지 경로를 그대로 유지했다
- 사설 CA 는 노드 OS 신뢰 저장소에 넣는다. `hosts.toml` 의 `ca =` 만으로는 다른 도구가 고쳐 쓸 때 지워질 수 있다

알아 둘 성질 `[랩]`

- Harbor 는 DB 가 없으면 pull 도 401 이다. DB 장애가 곧 레지스트리 장애다
- Harbor 차트의 `maxOpenConns` 기본값(900)은 내장 PG 기준이다. 외부 PG 의 `max_connections` 와 맞추지 않으면 연결이 고갈된다
- Harbor 의 token realm 은 `externalURL` 을 따라간다. 진입점(스킴·호스트·포트)은 하나여야 한다

근거: [NODE-REGISTRY-ROUTING.md](NODE-REGISTRY-ROUTING.md), [README.md](../README.md)

## 3. Longhorn 문제 (10분)

### 3.1 재부팅 뒤 디스크가 안 붙는다

- **증상**: 노드를 재부팅하면 Longhorn 디스크가 연결 실패로 남고 그 노드의 복제본이 올라오지 않는다. 노드 설정을 손으로 고쳐 다시 붙였다 `[운영]`
- **원인**: `/dev/sdX` 는 부팅 때 인식한 순서로 붙는 이름이다. Longhorn 은 등록된 경로를 그대로 다시 열기 때문에 이름이 밀리면 다른 디스크를 연다. PVSCSI 컨트롤러에서 부팅마다 순서가 바뀌는 것을 랩에서 재현했다 `[랩]`
- **조치**: `/dev/disk/by-id/` 경로로 등록한다. 볼륨이 붙은 채로도 바꿀 수 있다 `[랩]`. `/etc/fstab` 도 같은 이유로 `UUID=` 로 적는다
- V2 디스크는 파일시스템이 없어 `by-label`·`by-uuid` 항목이 없다. 라벨로는 해결되지 않는다

### 3.2 파드가 멈추고 노드로 번진다

- **증상**: 파드가 `Init`·`ContainerCreating`·`Terminating` 에서 멈춘다. D 상태 프로세스가 쌓이고 다른 노드로 번진다. 노드 재부팅으로 대응했다 `[운영]`
- **직접 원인**: 재구축 중에 멈춘 dm 장치(`Suspended`)가 풀리지 않고 남는다. Longhorn 화면은 정상으로 보일 수 있다 `[랩]`
- **방아쇠 후보**: 장애 때마다 VM 라이브 마이그레이션이 있었다는 전언이 있다 `[운영]`. 가상화 관리 도구의 이벤트와 노드 로그의 시각 대조는 하지 않았다 `[확인 필요]`
  - 랩에서 VM 을 통째로 멈췄을 때 15초까지는 영향이 없었고 30초부터 복제본이 떨어졌다. 라이브 마이그레이션의 공식 정지 목표는 0.5초라 정지만으로는 설명이 약하다 `[랩]`
  - 더 그럴듯한 그림은 SPDK 리액터가 CPU 0·1 을 100% 쓰는 노드에 라이브 마이그레이션이 겹치는 것이다. 추론이고 확인한 자료는 없다
- **조치**
  - 재부팅 대신 굳은 dm 을 찾아 `dmsetup resume` 한다 `[랩]`
  - 1.12.2 가 재구축 전후에 `spdk_tgt` 가 죽는 버그 여러 건을 고쳤다. V2 는 라이브 업그레이드가 안 되므로 V2 볼륨을 전부 떼는 정지 시간이 필요하다
  - 리액터 코어를 CPU 0 밖으로 옮긴다(`data-engine-cpu-mask`). 인스턴스 매니저가 다시 만들어져야 적용된다
  - Longhorn 노드를 자동 재배치 대상에서 빼거나 호스트에 고정한다 (하이퍼바이저 제조사 권고)

### 3.3 Harbor 와의 관계

Harbor 의 registry 저장소와 DB 가 모두 Longhorn 볼륨 위에 있다. 3.2 가 나면 pull 이 멈춘다. 그래서 이관 전에 이 두 문제의 조치를 먼저 정했다.

- registry 저장소를 RWX(NFS)로 둘지 RWO(Longhorn)로 둘지 `[확인 필요]`

근거: [LONGHORN-V2-DISK.md](../kubespray-cluster/LONGHORN-V2-DISK.md), [V2-PROD-RUNBOOK.md](../kubespray-cluster/V2-PROD-RUNBOOK.md), [V2-ON-VM-KNOWN-ISSUES.md](../kubespray-cluster/V2-ON-VM-KNOWN-ISSUES.md)

## 4. 이관 (12분)

### 4.1 경로

```
운영 Nexus ──(1) Skopeo──▶ 스탠바이 Nexus ──(2) Skopeo──▶ Harbor
```

운영 Nexus 에서 바로 Harbor 로 가지 않고 스탠바이 Nexus 를 거쳤다 `[운영]`.

- 스탠바이를 거친 이유 `[확인 필요]` (운영 Nexus 의 부하, CE 요청 수 한도, 망 경로 중 무엇인지)
- (1) 단계의 방식 `[확인 필요]` (Skopeo 로 복사했는지, blob store 를 통째로 옮겼는지)

### 4.2 Skopeo 사용법 `[랩]`

- 명령은 `skopeo copy --all --preserve-digests`. `--all` 이 멀티 아키텍처 이미지를 통째로 옮기고, `--preserve-digests` 가 digest 를 그대로 둔다
- 경로 규칙: Nexus 이미지 이름의 첫 조각이 Harbor 프로젝트가 된다 (`dlops/app1` → Harbor 프로젝트 `dlops` 의 `app1`)
- 복사 전에 양쪽 매니페스트의 sha256 을 비교해 같으면 건너뛴다. 그래서 여러 번 돌려도 되고, 중간에 끊겨도 이어서 되고, 추가분만 옮기는 델타 동기화가 된다
- 랩 결과: 213 이미지 중 212 가 digest 일치, 1 은 schema1 이라 달랐다

### 4.3 걸린 것 `[랩]`

| 문제 | 원인 | 조치 |
|---|---|---|
| 전부 `trying to reuse blob` 으로 실패 | 로봇 이름의 `$` 가 셸 변수로 풀렸다 | 비밀값을 작은따옴표로 감싼다 |
| 새 프로젝트로 push 실패 | 로봇 계정에 그 프로젝트 권한이 없다 | 시스템 로봇에 전체 프로젝트 권한을 준다 |
| schema1 이미지 | digest 가 복사할 때마다 바뀌고, containerd 2.x 는 pull 을 거부한다 | `--format oci` 로 변환하거나 폐기한다 |
| 층이 빠진 이미지 | Nexus 에 태그만 남고 층이 없다 | 이관 전에 `nexus-docker-audit.py --deep` 로 찾는다 |

운영 이관에서 실제로 걸린 것 `[확인 필요]`

### 4.4 전환 순서

1. Harbor 와 CNPG 를 구축하고 초기 동기화를 한다 (서비스 영향 없음)
2. Nexus 의 대상 저장소를 읽기 전용으로 바꾼다 (`writePolicy: DENY`, push 만 막히고 pull 은 된다 `[랩]`)
3. 델타 동기화를 하고 digest 를 전수 대조한다
4. CI 의 push 주소와 배포 매니페스트의 이미지 호스트를 Harbor 로 바꾼다. 이미지 경로는 유지한다
5. Nexus 의 저장소는 읽기 전용으로 남겨 롤백 경로로 쓰고, 안정된 뒤 정리한다

운영에서 이 순서를 그대로 따랐는지, 전환 시점과 대상 이미지 수·용량·소요 시간 `[확인 필요]`

### 4.5 이관 뒤 Nexus 정리

- 태그를 지워도 디스크는 바로 줄지 않는다. 태그 삭제 → Docker GC → 자산 정리 → compact 를 모두 거쳐야 준다 `[랩]`
- compact 는 blob store 단위이고 스레드 하나로 순서대로 지운다. 속도 제한이 없으므로 NAS 위에서는 한가한 시간에 돌리고 저장소 담당자에게 미리 알린다 `[랩]`

근거: [README.md](../README.md) (이관 스크립트, 컷오버 순서), [NEXUS-HARBOR.md](NEXUS-HARBOR.md)

## 5. 남은 일 (3분)

- 라이브 마이그레이션 시각과 Longhorn 장애 시각의 대조
- Longhorn 1.12.2 업그레이드 일정 (V2 볼륨 전체 정지 필요)
- Longhorn 디스크 등록과 `/etc/fstab` 이 `/dev/sdX` 로 남아 있는 노드 점검
- Harbor HA (core·registry 다중 replica, 공유 저장소)와 CNPG 3 인스턴스 페일오버는 랩 규모에서만 봤다
- Nexus 에 남은 이미지 정리와 compact 일정
