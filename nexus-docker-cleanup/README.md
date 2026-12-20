# Nexus 3.82.0 도커 저장소 정리 — 동작 원리, 실측, 절차

2026-12-17, 랩 클러스터에 Nexus 3.82.0 CE(H2, 파일 blob store)를 띄워 태스크를 하나씩 돌리면서 **REST 응답, 디스크의 blob 파일, H2 DB 테이블** 세 군데를 같이 본 기록이다. 공식 문서와 대조했다.

- "실측" 은 이 랩에서 직접 본 것, "문서" 는 Sonatype 문서에만 근거한 것이다.
- 랩은 이미지 십여 개·200MB 규모다. **성질만 확인했고 소요 시간·부하는 재지 않았다.**
- DB 는 운영 중인 파일을 직접 열지 않고, `Admin - Backup H2 Database` 태스크로 뜬 사본을 H2 도구로 읽었다.

목적: ① 안 쓰는 이미지 줄이기 ② CI 로 빌드한 이미지를 Harbor 로 옮긴 뒤 Nexus 에서 지우기 ③ 그 전에 개발자에게 무엇을 옮기고 지울지 묻기.

목차: [1 결론](#1-결론) · [2 저장 구조](#2-저장-구조) · [3 태스크별 동작](#3-태스크별-동작) · [4 Compact 가 하는 일](#4-compact-가-하는-일) · [5 Reconcile 이 하는 일](#5-reconcile-이-하는-일) · [6 실측 기록](#6-실측-기록) · [7 안 쓰는 이미지 고르기](#7-안-쓰는-이미지를-고르는-기준과-함정) · [8 pull 이 안 되는 이미지](#8-어차피-pull-이-안-되는-이미지) · [9 소프트 삭제 용량 재기](#9-소프트-삭제분이-얼마나-차지하는지-재기) · [10 개발자에게 돌릴 목록](#10-개발자에게-돌릴-목록-만들기) · [11 절차](#11-절차) · [12 proxy](#12-proxy-저장소) · [13 확인하지 않은 것](#13-확인하지-않은-것) · [14 출처](#14-출처)

## 1. 결론

1. **"Docker - Delete unused manifests and images" 태스크는 사용 이력을 보지 않는다.** 태그에서 닿지 않는 매니페스트와 층만 지운다. 태그가 붙어 있으면 아무도 안 받아도 남는다. "안 쓰는 이미지" 를 줄이려면 **태그를 먼저 지워야** 한다.
2. 태그를 지워도 디스크는 그대로다. **태그 삭제 → Docker GC → blob 정리(자동, 30분마다) → compact** 네 단계를 다 거쳐야 줄어든다.
3. **소프트 삭제된 blob 은 용량을 그대로 차지한다.** compact 태스크는 기본으로 없어서, 만들지 않았다면 계속 쌓인다. 랩에서는 **push 만 해도** blob store 의 절반이 소프트 삭제분이었다.
4. 기본 설정의 시간 지연이 둘 있다. Docker GC 는 올린 지 24시간 안 된 것을, blob 정리는 만든 지 60분 안 된 blob 을 건드리지 않는다. 지운 당일에 용량이 안 줄어드는 것은 정상이다.
5. "마지막 다운로드 시각" 은 태그 단위로만 볼 수 있고 함정이 둘 있다. HEAD 요청만으로도 갱신되고, digest 로 받으면 태그 쪽은 갱신되지 않는다.
6. CE 에서는 "최근 N개 보관" 정책이 동작하지 않는다. 쓸 수 있는 기준은 나이·마지막 다운로드·정규식이다.
7. **Compact 는 DB 의 `SOFT_DELETED_BLOBS` 목록에 있는 파일만 지운다.** 살아 있는 것은 건드리지 않고, 되돌릴 수 없다.
8. **Reconcile 은 정리 도구가 아니다.** DB 를 과거 백업으로 되돌렸을 때 blob store 와 맞추는 복구 도구다. 없어진 데이터를 살리지 못하고, 깨진 자산의 DB 기록을 지운다. 평소에는 돌리지 않는다.

## 2. 저장 구조

이미지 하나는 세 종류의 자산으로 나뉜다 (실측: REST `/v1/assets`, DB `DOCKER_ASSET.KIND`).

| 종류 | 경로 | DB KIND | 컴포넌트 | 비고 |
|---|---|---|---|---|
| 태그 | `/v2/<이름>/manifests/<태그>` | MANIFEST | 있음 (이름:태그 = 1개) | 매니페스트 본문의 사본. 정리 정책과 CE 컴포넌트 수는 이것만 센다 |
| 매니페스트 | `/v2/<이름>/manifests/sha256:…` | MANIFEST | 없음 | 멀티 아키텍처는 인덱스 1 + 아키텍처별 여러 개 (alpine 하나가 17개) |
| 층·config | `/v2/-/blobs/sha256:…` | BLOB | 없음 | 저장소 안에서 이미지끼리 공유. 용량의 거의 전부 |

- CE 의 컴포넌트 수 = 태그 수 (실측: hosted 태그 9 + proxy 태그 4 = `component_total_count` 13).
- hosted 와 proxy 는 같은 층도 따로 저장한다 (실측).

관련 테이블 (H2, 형식마다 접두사가 붙는다):

| 테이블 | 내용 |
|---|---|
| `DOCKER_COMPONENT` | 태그 1개 = 1행 |
| `DOCKER_ASSET` | 자산 1개 = 1행. `PATH`, `KIND`, `COMPONENT_ID`, `ASSET_BLOB_ID`, `LAST_DOWNLOADED` |
| `DOCKER_ASSET_BLOB` | blob 기록. `BLOB_REF`(`<blob store>@<파일 id>`), `BLOB_SIZE`, `BLOB_CREATED`, `CREATED_BY`, `CREATED_BY_IP` |
| `SOFT_DELETED_BLOBS` | 소프트 삭제된 blob 목록. `BLOB_ID`, `SOURCE_BLOB_STORE_NAME`, `DELETED_DATE` |
| `BLOB_STORE_METRICS` | 화면에 나오는 blob store 의 개수·크기 |

디스크에서는 blob 하나가 `content/vol-NN/chap-NN/<id>.bytes`(데이터)와 `<id>.properties`(저장소 이름, 경로, 크기, `deleted=true` 표시) 두 파일이다.

blob 은 네 상태를 거친다 (전부 DB 와 디스크에서 확인).

| 상태 | DB | 디스크 | 화면 | 다음으로 보내는 것 |
|---|---|---|---|---|
| ① 살아 있음 | `DOCKER_ASSET` 이 `DOCKER_ASSET_BLOB` 을 가리킴 | 파일 있음 | 보임 | 태그 삭제 + Docker GC, 또는 자산 직접 삭제 |
| ② 자산 없는 blob 기록 | `DOCKER_ASSET_BLOB` 행만 남음 | 파일 있음, 표시 없음 | 안 보임 | `Admin - Cleanup unused asset blobs` |
| ③ 소프트 삭제 | `DOCKER_ASSET_BLOB` 행 삭제, `SOFT_DELETED_BLOBS` 에 행 추가 | 파일 있음, `.properties` 에 `deleted=true` | 안 보임 | `Admin - Compact blob store` |
| ④ 삭제됨 | 행 없음 | 파일 없음 | — | — |

`BLOB_STORE_METRICS`(화면의 Total size)는 ②③ 을 포함한다. ③ 이 되어도 숫자가 그대로고 compact 뒤에야 준다 (실측). 저장소 크기(자산 합)와의 차이가 ②+③ 이다.

## 3. 태스크별 동작

화면 위치: 톱니바퀴 → System → Tasks → Create task. 3.82.0 에는 태스크를 만드는 REST API 가 없다(`/v1/tasks` 는 조회·실행·중지만).

| 태스크 (type id) | 입력 칸 (기본값) | 기본 상태 | 하는 일 |
|---|---|---|---|
| Admin - Cleanup repositories using their associated policies (`repository.cleanup`) | 없음 | 자동 생성 "Cleanup service", 매일 01:00 | 저장소에 붙인 정리 정책에 맞는 **태그(컴포넌트)** 를 지운다. 매니페스트·층은 그대로 |
| Docker - Delete unused manifests and images (`repository.docker.gc`) | Repository, Deploy offset in hours (24) | **없음** | 태그에서 닿지 않는 매니페스트·층·config 의 **자산**을 지운다 (① → ②). 저장소마다 하나씩 만든다 |
| Docker - Delete incomplete uploads (`repository.docker.upload-purge`) | Age in hours (24) | **없음** | 끝나지 않은 업로드 조각을 지운다 |
| Admin - Cleanup unused asset blobs (`assetBlob.cleanup`) | 없음 | 자동 생성, 형식별 30분마다 | ② → ③. 만든 지 60분 안 된 blob 은 건너뛴다 (`nexus.assetBlobCleanupTask.blobCreatedDelayMinute`) |
| Admin - Compact blob store (`blobstore.compact`) | Blob store, Blobs Older Than (비움 = 0일) | **없음** | ③ → ④. 4절 |
| Admin - Delete blob store temporary files (`blobstore.delete-temp-files`) | Blob store, Delete Files Older Than X days | **없음** | `content/tmp` 정리. 랩에서는 지울 것이 없었다 |
| Repair - Reconcile component database from blob store (`blobstore.rebuildComponentDB`) | Blob store, Dry Run, Only blobs created since X days ago, Restore blob metadata, Un-delete referenced blobs, Integrity check | **없음** | 복구용. 5절 |
| Repair - Recalculate blob store storage (`blobstore.metrics.reconcile`) | Blob store | **없음** | 디스크의 파일을 다시 세어 `BLOB_STORE_METRICS` 를 고친다. 5절 |
| Repository - Delete unused components (`repository.purge-unused`) | Repository, Last used in days (1) | **없음** | proxy 에서 N일 안 받은 것 삭제. 문서는 정리 정책으로 대체됐다고 한다. 당일 확인 불가 |

Docker GC 실측:
- offset 24(기본): 방금 올린 고아는 하나도 안 지웠다.
- offset 0: 덮어쓴 `latest` 의 이전 매니페스트 2개, 태그를 지운 이미지의 매니페스트 2개, 거기에만 속한 config 4개·층 4개(24MB)를 지웠다.
- 다른 태그가 같이 쓰는 층, 멀티 아키텍처 인덱스의 하위 매니페스트는 남겼다.
- `Deploy offset` 은 push 도중인 이미지를 보호하는 값이다. push 는 층 → 매니페스트 → 태그 순서라 태그가 붙기 전의 층이 고아로 보인다. Sonatype 은 24 를 그대로 두라고 한다(문서).

## 4. Compact 가 하는 일

`Admin - Compact blob store`. 실측에서 본 것 전부다.

**하는 일**

1. 그 blob store 의 `SOFT_DELETED_BLOBS` 행을 읽는다. 태스크 시작 시각 이전에 소프트 삭제된 것이 대상이다 (로그: `Begin deleted blobs processing before <시작 시각>`).
2. 행마다 디스크의 `<id>.bytes` 와 `<id>.properties` 를 지운다.
3. `SOFT_DELETED_BLOBS` 에서 그 행을 지운다.
4. `BLOB_STORE_METRICS` 의 개수·크기를 줄인다. 화면의 Total size 가 이때 준다.
5. `content/directpath` 아래 빈 디렉터리를 지운다 (로그: `Removed N empty directories from …/content/directpath`).

**하지 않는 일**

- 살아 있는 것(①)과 자산 없는 blob 기록(②)은 건드리지 않는다. compact 만으로는 이미지가 하나도 지워지지 않는다. GC 직후 바로 돌리면 방금 고아가 된 층은 그대로다 (60분 지연 때문에 아직 ② 다).
- 스스로 소프트 삭제하지 않는다. 무엇을 지울지는 앞 단계(자산 blob 정리, 미완료 업로드 삭제, push 과정)가 정한다.
- **DB 목록에 없는 파일은 지우지 않는다.** `.properties` 에 `deleted=true` 가 있어도 `SOFT_DELETED_BLOBS` 에 행이 없으면 남긴다 (실측: 그런 파일 14개가 compact 뒤에도 그대로). DB 를 과거 백업으로 되돌리면 이런 파일이 생기고, 3.82.0 에서 이것을 치우는 태스크는 찾지 못했다.
- DB 가 모르는 파일(끝나지 않은 업로드의 조각)도 지우지 않는다. 그것은 upload-purge 가 먼저 소프트 삭제해야 한다.
- `content/tmp` 는 건드리지 않는다 (별도 태스크).
- 다른 blob store 는 건드리지 않는다. blob store 마다 태스크를 하나씩 만든다.

**소프트 삭제 목록에 들어가는 경로** (실측)

| 경로 | 본 것 |
|---|---|
| 자산 blob 정리 태스크 | GC·태그 삭제·자산 삭제로 생긴 ② 를 ③ 으로. 8개 → `SOFT_DELETED_BLOBS` +8 |
| **push 과정 자체** | 이미지 3번 push 에 새 blob 기록 12개, `SOFT_DELETED_BLOBS` +26개. 올린 직후 213MB 중 108MB 가 이것이었다 |
| 미완료 업로드 삭제 태스크 | age 0 으로 돌린 뒤 compact 에서 2건 6MB 회수 |

**옵션 `Blobs Older Than`** (3.80.0+): 소프트 삭제된 지 N일이 지난 것만 지운다. 비우면 0일이다. 실수로 지운 것을 되살릴 시간을 버는 안전판이다(문서, 시험 안 함).

**되돌리기**: compact 전(③)이면 파일이 남아 있어 5절의 방법으로 살릴 수 있다. compact 뒤(④)에는 파일이 없어 백업에서 복원하는 수밖에 없다.

## 5. Reconcile 이 하는 일

3.82.0 에서 이름에 reconcile 이 들어가는 태스크는 셋이다.

| 태스크 | 3.82.0 CE | 용도 |
|---|---|---|
| Repair - Reconcile component database from blob store (`blobstore.rebuildComponentDB`) | 만들 수 있음 | blob store 를 기준으로 DB 를 맞춘다. 아래 |
| Repair - Recalculate blob store storage (`blobstore.metrics.reconcile`) | 만들 수 있음 | 용량 통계만 다시 센다 |
| Verify and Repair Data Consistency (`blobstore.planReconciliation`) | **만들 수 없음** (`This task is not allowed to be created`, REST `/v1/plan` 도 없음) | 3.83.0 부터 위 첫 번째를 대체한다 (문서) |

### Reconcile component database from blob store

Sonatype 문서: 평소 운영 중에는 돌리지 말 것. 백업에서 복원한 뒤 DB 와 blob store 가 어긋났을 때 쓴다.

두 단계로 돈다 (실측, 태스크 로그).

**1단계 — blob 훑기** (`Restore blob metadata`, `Un-delete referenced blobs`)

blob store 의 모든 `.properties` 파일을 읽는다 (`processed: 129`). `Only blobs created since X days ago` 를 주면 그 기간에 만든 것만 본다. blob 마다:

| blob 상태 | 하는 일 | 로그 |
|---|---|---|
| 삭제 표시 없음, DB 에 자산 있음 | 넘어간다 | `Skipping as asset already exists` |
| 삭제 표시 없음, DB 에 자산 없음 | `.properties` 의 저장소 이름·경로·형식·올린 계정으로 **자산과 컴포넌트를 다시 만든다** | `Restored asset` |
| 삭제 표시 있음, DB 의 자산이 가리킴 | **삭제 표시를 푼다** | `Soft-deleted blob still in use, un-deleting blob id …` |
| 삭제 표시 있음, DB 에 참조 없음 | 그대로 둔다 | — |

도커에서는 추가로, 컴포넌트가 없는 digest 매니페스트 자산을 지웠다가 다시 만든다 (`Deleting asset as component is required but is not found` → `Restoring a v2 generated asset/component`). 이미 멀쩡히 있던 30개에도 그렇게 했다.

**2단계 — 무결성 검사** (`Integrity check`)

그 blob store 를 쓰는 저장소마다 모든 자산을 돌며 blob 의 `.properties` 가 있는지, 삭제 표시가 없는지 본다. 실패하면 **그 자산의 DB 행을 지운다** (`Removing asset … from repository …, blob integrity check failed`).

**실측한 세 상황** (DB 를 과거 백업 A 로 되돌린 뒤)

| 상황 | reconcile 전 | reconcile 뒤 |
|---|---|---|
| A 이후에 올린 이미지 (`dbr:1`) — 파일은 있고 DB 에 없음 | `manifest unknown` | 컴포넌트 +1, 자산 +4 복원, pull 성공 |
| A 이후에 지워 소프트 삭제까지 된 이미지 (`keep:1`) — DB 는 가리키는데 파일에 삭제 표시 | `manifest unknown` | 삭제 표시 2개 해제, pull 성공 |
| 살아 있는 층의 파일을 디스크에서 직접 지움 | — | 그 층의 **자산 행이 삭제됨.** 태그·매니페스트는 남아서 "층이 빠진 이미지" 가 된다 |

**하지 않는 일과 부작용**

- 파일을 지우지 않고, 없어진 데이터를 살리지도 못한다. 데이터가 없으면 DB 기록 쪽을 지워서 맞춘다.
- 태그·매니페스트는 지우지 않으므로 층만 사라진 이미지가 남는다. `nexus-docker-audit.py --deep` 의 `BROKEN` 으로 찾는다.
- `SOFT_DELETED_BLOBS` 를 다시 채우지 않는다. 삭제 표시만 남은 파일(위 14개)은 reconcile 뒤에도 남고 compact 도 못 지운다. 무결성 검사 로그의 `Will be removed on next compact` 는 이 경우 사실이 아니었다.
- `BLOB_STORE_METRICS` 를 고치지 않는다 (실측: 디스크 129개인데 통계는 111개 그대로). 그건 Recalculate 태스크의 일이다.
- 다시 만든 자산은 `blobCreated` 가 reconcile 을 돌린 시각이 된다 (실측: digest 매니페스트, 복원된 태그). `lastDownloaded` 와 올린 계정은 유지됐다. 나이 기준 정리 정책과 GC 의 24시간 계산에 영향을 줄 수 있다.
- **Dry Run 은 실제와 다르게 나온다.** 1단계의 변경을 적용하지 않은 채 2단계를 계산해서, 실제로는 삭제 표시를 풀고 살릴 자산을 "지우겠다" 고 보고했다 (dry run: 실패 2 → 실제: 실패 0).

**쓸 일이 있는 경우**

- DB 백업 시점이 blob store 보다 과거일 때: 그 사이에 올린 것을 DB 로 되살린다.
- 실수로 지웠는데 아직 compact 전일 때: **지우기 전의 DB 백업으로 되돌린 뒤** reconcile 을 돌리면 삭제 표시가 풀린다. DB 를 되돌리지 않고 reconcile 만 돌리면 참조가 없어 그대로다.
- 정리(다이어트) 과정에는 쓸 일이 없다.

### Recalculate blob store storage

디스크의 `.properties` 를 다시 세어 `BLOB_STORE_METRICS` 를 덮어쓴다 (로그: `Re-calculating size metrics on blob store 'default', size : 96985649 - blobs count : 129`). 삭제 표시가 있는 파일도 센다. 화면의 용량이 실제와 다를 때만 쓴다. 느린 태스크라 주의해서 쓰라고 한다(문서).

## 6. 실측 기록

### 6.1 REST + 디스크

시험 이미지: 층 크기를 아는 이미지 11개 + OCI 1 + 멀티 아키(alpine 3.21) 1 + schema1 1, 끝내지 않은 업로드 2건.

| 단계 | 태그 | 매니페스트 | 층·config | blob store | 디스크 | 삭제 표시 |
|---|---|---|---|---|---|---|
| 올린 직후 | 12 | 30 | 65개 97.9MB | 330개 210MB | 213MB | 217개 |
| Docker GC (offset 24) | 12 | 30 | 97.9MB | 그대로 | 213MB | 217 |
| 태그 2개 삭제 + 층 1개 직접 삭제 | 10 | 30 | 64개 93.9MB | 그대로 | 213MB | 217 |
| Docker GC (offset 0) | 10 | 26 | 56개 69.9MB | 그대로 | 213MB | 217 |
| compact | 10 | 26 | 69.9MB | 113개 104MB | 105MB | 0 |
| blob 정리(기본 60분 지연) + compact | 10 | 26 | 69.9MB | 그대로 | 105MB | 0 |
| 미완료 업로드 삭제(age 0) + compact | 10 | 26 | 69.9MB | 109개 98MB | 99MB | 0 |
| 정규식 정책 실행 → Docker GC(0) | 9 | 25 | 54개 61.9MB | 그대로 | — | 0 |
| (proxy 로 받기, 미완료 업로드 1건 추가) | | | hosted 61.9 + proxy 10.2MB | 129개 111MB | 113MB | 0 |
| 지연 0분 설정 뒤 blob 정리 | | | | **그대로 111MB** | 113MB | **22개 36MB** |
| compact | | | 72.1MB | 107개 75MB | 76MB | 0 |

### 6.2 DB 를 같이 본 한 바퀴 (`results/db-cycle.log`)

| 단계 | 태그 | 자산 BLOB | 자산 MANIFEST | asset_blob (그중 자산 없는 것) | soft_deleted_blobs | metrics | 디스크 / 삭제 표시 |
|---|---|---|---|---|---|---|---|
| 시작 | 13 | 61개 72.2MB | 43 | 105 (0) | 0 | 107개 75.2MB | 76MB / 0 |
| 이미지 3번 push (하나는 덮어쓰기) | 15 | 67개 87.2MB | 48 | 117 (1) | **26** | 145개 107.5MB | 109MB / 26 |
| 태그 1개 삭제 | 14 | 67 | 47 | 117 (2) | 26 | 그대로 | 109MB / 26 |
| Docker GC (offset 0) | 14 | 63개 77.2MB | 45 | 117 (**8개 10.0MB**) | 26 | 그대로 | 109MB / 26 |
| 자산 blob 정리 (지연 0분) | 14 | 63 | 45 | 109 (0) | **34** | 그대로 | 109MB / 34 |
| compact | 14 | 63 | 45 | 109 (0) | **0** | 111개 80.3MB | 82MB / 0 |

- DB 의 `SOFT_DELETED_BLOBS` 행 수와 디스크의 `deleted=true` 파일 수는 매 단계 같았다.
- GC 는 `DOCKER_ASSET` 행만 지우고 `DOCKER_ASSET_BLOB` 은 남긴다. 그 남은 8행이 ② 다.
- 태그(컴포넌트) 삭제는 태그 자산 1행만 지운다. 매니페스트·층 자산은 GC 가 지운다.

### 6.3 Reconcile (`results/reconcile.log`)

| 단계 | 태그 | asset_blob | soft_deleted_blobs | metrics | 디스크 / 삭제 표시 |
|---|---|---|---|---|---|
| 백업 A | 14 | 109 | 0 | 111개 80.3MB | 82MB, 111개 / 0 |
| A 뒤: `dbr:1` push, `keep:1` 삭제+GC+blob 정리 | 14 | 111 | 16 | 129개 92.5MB | 94MB, 129개 / 16 |
| DB 를 A 로 되돌림 | 14 | 109 | 0 | 111개 80.3MB | 94MB, 129개 / 16 |
| reconcile dry run | 변화 없음 | | | | |
| reconcile 실제 | 15 | 113 | 0 | 111개 80.3MB | 129개 / 14 |
| compact | 15 | 113 | 0 | 그대로 | **129개 / 14 (안 지워짐)** |
| Recalculate | 15 | 113 | 0 | 129개 92.5MB | 129개 / 14 |
| 층 파일 1개 직접 삭제 → reconcile | 15 | 113 (자산 없는 것 1) | 0 | 그대로 | 128개 / 14 |

## 7. "안 쓰는 이미지" 를 고르는 기준과 함정

Nexus 가 아는 사용 흔적은 `DOCKER_ASSET.LAST_DOWNLOADED` 하나다. 컴포넌트 테이블에는 그런 열이 없고, 정리 정책은 컴포넌트에 딸린 자산의 값을 본다. 컴포넌트에 딸린 자산은 **태그 자산 하나뿐**이다 (실측).

| 동작 | 태그의 lastDownloaded | 실측 |
|---|---|---|
| 태그로 pull | 갱신 | ✔ |
| 태그 매니페스트 HEAD 만 (층은 안 받음) | **갱신** | ✔ |
| `skopeo inspect <태그>` | **갱신** | ✔ |
| digest 로 pull (`이름@sha256:…`) | **갱신 안 됨** (digest 매니페스트 자산만 갱신) | ✔ |
| 노드에 이미 이미지가 있어 pull 을 안 함 | 갱신 안 됨 | 추론 |

- **"N일간 안 받음" ≠ "안 씀".** 오래 떠 있는 파드, digest 로 고정한 배포는 받은 기록이 없어도 쓰는 중이다. 클러스터의 실제 참조 목록과 대조한다.
- **"최근에 받음" ≠ "씀".** 취약점 스캐너, 다른 레지스트리의 복제, 태그를 훑는 점검이 전부 "받음" 으로 찍는다. Harbor 로 옮기려고 `skopeo copy` 를 돌리면 전체가 "오늘 받음" 이 된다 → **목록은 이관 전에 뽑는다.**
- 한 번도 안 받은 것은 정책에서 올린 날짜를 기준으로 삼는다(문서).

정리 정책 (3.82.0 CE 실측, `/service/rest/internal/cleanup-policies`. 공개 REST `/v1/cleanup-policies` 는 없다):

| 기준 | 동작 |
|---|---|
| Component Age (올린 지 N일) | 저장됨. 일 단위라 당일 확인 못 함 |
| Component Usage (안 받은 지 N일) | 저장됨. 위와 같음 |
| Asset Name Matcher (정규식) | **동작 확인.** 태그에만 맞는다 (`.*policy.*old.*` → `policy:old`). 층 경로(`.*blobs.*`)에는 아무것도 안 맞는다 |
| 미리보기 | 동작 (`POST internal/cleanup-policies/preview/components`) |
| Retain N (최근 N개 보관) | **동작 안 함.** 저장은 되지만 실행 로그에 `Skipping policy … since exclusion criteria is not currently supported`. 문서상 Pro + PostgreSQL 전용 |

여러 기준은 AND 로 묶인다(문서). 정책은 태그만 지우므로 뒤에 Docker GC 가 따라와야 한다.

## 8. "어차피 pull 이 안 되는 이미지"

| 종류 | 왜 못 받나 | 찾는 법 | 치우는 법 |
|---|---|---|---|
| 층이 빠진 이미지 | 매니페스트는 200 인데 층이 404 (`blob unknown to registry`). 층 자산을 직접 지웠거나, blob 파일 유실 뒤 reconcile 이 자산을 지운 경우 | `nexus-docker-audit.py --deep` 의 `BROKEN` | 태그 삭제 → GC |
| schema1 매니페스트 | containerd 2.x 가 거부 | 자산 contentType `…manifest.v1+prettyjws`, 스크립트의 `SCHEMA1` | 필요하면 OCI 형식으로 다시 올리고 태그 삭제 |
| 태그 없는 매니페스트 | digest 를 아는 사람만 받는다. 태그를 덮어쓸 때마다 생긴다 (`latest` 3번 push → 2개) | 스크립트의 "태그에서 닿지 않는 것" | Docker GC |
| 끝나지 않은 업로드 | 이미지가 아니다 | — | upload-purge |
| 소프트 삭제된 blob | 이미 지운 것. DB 가 가리켜도 `manifest unknown` 이 난다 (실측) | `nexus-blobstore-softdeleted.sh` | compact |

주의: 태그 없는 매니페스트를 **digest 로 고정해 배포하는 곳이 있으면 GC 가 그 이미지를 지운다.** hosted 에서는 되돌릴 수 없다(문서 경고, 실측으로도 덮어쓴 `latest` 의 이전 이미지가 삭제됨).

## 9. 소프트 삭제분이 얼마나 차지하는지 재기

```bash
# Nexus 서버에서, 읽기 전용
./nexus-blobstore-softdeleted.sh /nexus-data/blobs/default
# 전체 blob 129개 111.3MB, 그중 소프트 삭제 22개 36.0MB (32%)
#   dh    21개   36.0MB      ← 저장소별
```

- `.properties` 의 `deleted=true` 를 센다. 랩에서 이 수는 DB 의 `SOFT_DELETED_BLOBS` 행 수와 매번 같았다.
- blob 마다 파일을 읽는다. blob 이 수백만 개거나 NAS 면 오래 걸리고 읽기 부하가 생기니 한가한 시간에 돌린다 (랩에서는 129개로만 확인).
- 이 수치가 compact 한 번으로 돌아올 양이다. ② 상태는 여기에 안 잡힌다.
- 빠른 어림: (blob store Total size) − (저장소 크기 합) ≈ ② + ③.
- DB 를 과거 백업으로 되돌린 적이 있으면, 여기 잡힌 것 중 compact 가 못 지우는 것이 섞여 있을 수 있다 (4절).

## 10. 개발자에게 돌릴 목록 만들기

```bash
NEXUS_URL=http://<nexus>:8081 NEXUS_USER=<계정> NEXUS_PASS=<비밀번호> \
  python3 nexus-docker-audit.py <hosted 저장소 이름> --days 90 --deep --csv images.csv
```

- 태그마다 올린 날·**올린 계정·올린 IP**·마지막 받은 날·크기·표시(`BROKEN`, `SCHEMA1`, `90일 넘게 안 받음`, `한번도 안 받음`)가 나온다. CSV 에는 "처리(이관/삭제/유지)"·"담당자" 빈 칸이 붙는다. 이미지 이름별 요약(태그 수, 합계 크기)도 나온다.
- 올린 계정·IP 로 CI 가 올린 것(Jenkins 계정·에이전트 IP)과 사람이 올린 것을 가른다.
- 기본 모드는 REST 목록만 읽는다. `--deep` 은 매니페스트를 digest 경로로 읽어서 **태그의 마지막 다운로드 시각을 바꾸지 않는다** (실측으로 전후 비교). 대신 매니페스트 1개당 저장소 요청 1건이 CE 일일 요청 수에 더해진다.
- 계정·비밀번호는 환경변수로만 준다.

물어볼 것:
1. 이 이미지는 누구 것이고 지금 배포에 쓰는가. (받은 기록이 없어도 떠 있는 파드가 있을 수 있다)
2. CI 로 빌드하는가, 손으로 올렸는가, 외부에서 반입했는가. → CI 빌드분이 Harbor 이관 대상
3. 태그를 어디까지 남겨야 하는가. (최근 몇 개, 릴리스 태그만, 롤백에 필요한 범위)
4. digest(`@sha256:`)로 고정해 배포하는 곳이 있는가. → 있으면 GC 전에 태그를 붙여야 한다
5. `latest` 처럼 덮어쓰는 태그를 배포에 쓰는가.
6. 이관 뒤 주소를 바꿔야 하는 곳. (배포 매니페스트, Helm values, Jenkinsfile, Dockerfile 의 `FROM`)
7. 삭제 전 유예 기간.

## 11. 절차

### 11.1 태스크 만들기 (한 번)

톱니바퀴 → System → Tasks → Create task.

| 순서 | 유형 | 입력 | 일정 예 |
|---|---|---|---|
| 1 | Admin - Cleanup repositories using their associated policies | 이미 있음 ("Cleanup service") | 매일 01:00 (기본) |
| 2 | Docker - Delete unused manifests and images | Repository = hosted 저장소 (저장소마다 1개), Deploy offset in hours = 24 | 매일 02:00 |
| 3 | Docker - Delete incomplete uploads | Age in hours = 24 | 매일 02:30 |
| 4 | Admin - Cleanup unused asset blobs | 이미 있음 ("Cleanup unused docker blobs from nexus") | 30분마다 (기본) |
| 5 | Admin - Compact blob store | Blob store = 도커 저장소가 쓰는 것 (blob store 마다 1개), Blobs Older Than = 유예할 일수 | 매일 또는 매주 04:00 이후 |

2 와 5 사이는 1시간 30분 이상 띄운다 (60분 지연 + 30분 주기).

### 11.2 줄이는 순서

1. **지금 상태 재기** (이관·스캔보다 먼저)
   - `nexus-blobstore-softdeleted.sh <blob store 경로>`
   - `nexus-docker-audit.py <저장소> --deep --csv images.csv`
   - 화면의 blob store Total size 와 저장소별 크기를 적어 둔다.
2. **DB 백업을 뜬다.** `Admin - Backup H2 Database` 태스크(Location 지정). 5절의 되살리기는 지우기 전 백업이 있어야 가능하다.
3. **compact 만 먼저 한 번.** 아무것도 지우지 않고 이미 쌓인 소프트 삭제분만 돌려받는다.
4. **끝나지 않은 업로드 삭제** → (1시간 30분) → compact.
5. **digest 고정 배포가 없는지 확인한 뒤 Docker GC 실행.** 태그 없는 매니페스트와 고아 층이 나간다. → (1시간 30분) → compact.
6. **개발자 회신 받기** → CI 빌드 이미지를 Harbor 로 이관 → 배포 주소 변경 확인.
7. **Nexus 에서 태그 삭제.** 방법 셋, 모두 3.82.0 에서 동작을 확인했다.

   ```bash
   # (가) REST: 컴포넌트 id 를 찾아 지운다
   curl -u "$U:$P" "$NEXUS/service/rest/v1/search?repository=<저장소>&name=<이름>&version=<태그>" | jq -r '.items[].id'
   curl -u "$U:$P" -X DELETE "$NEXUS/service/rest/v1/components/<id>"          # 204

   # (나) 도커 API: 커넥터 포트로
   curl -u "$U:$P" -X DELETE "http://<nexus>:<커넥터 포트>/v2/<이름>/manifests/<태그>"   # 202

   # (다) 정리 정책: 미리보기로 대상을 확인하고 저장소에 붙인 뒤 "Cleanup service" 실행
   curl -u "$U:$P" -H 'Content-Type: application/json' -X POST "$NEXUS/service/rest/internal/cleanup-policies/preview/components" \
     -d '{"repository":"<저장소>","criteriaAssetRegex":".*<이름 패턴>.*"}'
   ```

   이미지 이름 단위로 많이 지울 때는 (다)가 편하다. 정책을 붙여 둔 채 두면 매일 01:00 에 다시 돌므로, 일회성이면 끝난 뒤 저장소에서 정책을 뗀다.
8. **Docker GC → (1시간 30분) → compact**, 1 을 다시 재서 비교.

지우는 것은 항상 **태그**다. 층·매니페스트 자산을 직접 지우면 그 층을 같이 쓰는 다른 이미지가 전부 8절의 "층이 빠진 이미지" 가 된다 (실측).

### 11.3 실수로 지웠을 때

| 어디까지 갔나 | 되살리는 법 |
|---|---|
| 태그만 지움 (GC 전) | 매니페스트·층은 그대로다. 같은 이미지를 다시 push 하면 층은 재사용된다 |
| GC 까지 (②) 또는 소프트 삭제까지 (③) | 지우기 전 DB 백업으로 되돌리고 `Reconcile component database from blob store` 실행 (5절 실측). 백업 이후의 다른 변경도 reconcile 이 blob 에서 되살리지만, 그 사이에 지운 다른 것도 같이 살아난다 |
| compact 까지 (④) | 파일이 없다. blob store 백업에서 복원 |

## 12. proxy 저장소

- 받은 태그·매니페스트·층이 캐시되고, 태그는 컴포넌트로 세어진다 (실측).
- Docker GC(offset 0)는 **digest 로만 받은 매니페스트를 지웠다** (문서 경고와 일치). 원격에서 다시 받으면 되므로 hosted 와 달리 복구는 된다.
- 그 매니페스트의 층 2개(8MB)는 GC 를 두 번 돌려도 **남았다.** 정리 정책의 정규식은 층에 맞지 않는다. proxy 의 고아 층을 무엇이 치우는지는 확인하지 못했다.

## 13. 확인하지 않은 것

- 날짜 기준 정리 정책(나이, 마지막 다운로드)이 실제로 지우는지. 최소 단위가 1일이다.
- proxy 의 고아 층을 `Repository - Delete unused components` 가 지우는지.
- Docker GC 의 24시간이 정확히 어느 시각 기준인지.
- compact 의 `Blobs Older Than` 동작.
- 삭제 표시만 남고 DB 목록에 없는 파일을 치우는 방법.
- 큰 저장소에서 각 태스크의 소요 시간과 부하, NAS 위 blob store 에서의 compact·reconcile.
- compact 뒤 H2 DB 파일 크기 변화.
- group 저장소를 통한 pull 이 멤버 hosted 의 다운로드 시각을 갱신하는지.
- 화면에서 정리 정책 메뉴가 CE 3.82.0 에 보이는지 (API 로만 확인). 현재 공식 문서의 Cleanup Policies 쪽은 "Pro 이상" 으로 표시돼 있어 버전을 올리면 달라질 수 있다.
- docker·kaniko·buildkit 으로 push 할 때도 소프트 삭제분이 같은 비율로 생기는지 (`podman push` 로만 봤다).
- PostgreSQL 을 쓰는 Nexus 에서의 동작 (H2 로만 봤다).

## 14. 출처

- Tasks: https://help.sonatype.com/en/tasks.html
- Cleanup Policies (Docker Cleanup Strategies 절): https://help.sonatype.com/en/cleanup-policies.html
- Data Repair Tasks (3.83.0+ 의 Verify and Repair): https://help.sonatype.com/en/verify-and-repair-data-consistency-tasks.html
- deploy offset 설명: https://support.sonatype.com/hc/en-us/articles/33991247802387
- 용량 조사: https://support.sonatype.com/hc/en-us/articles/115009519847
- 커뮤니티 "cleanup task": https://community.sonatype.com/t/cleanup-task/15218
- 커뮤니티 "What is folder blob" (태그만 지우고 매니페스트·층은 직접 지우지 말 것): https://community.sonatype.com/t/what-is-folder-blob-in-docker-repository/7598

## 부록. 랩 구성과 파일

- 클러스터 네임스페이스 `nexus-gc`: Nexus 3.82.0 파드 1개(emptyDir), 저장소 `dh`(hosted)·`dp`(proxy → dh). 기본 계정을 그대로 둔 일회용 인스턴스다.
- 날짜 기준 확인용으로 `dh` 에 "안 받은 지 1일" 정책, `dp` 에 `purge-unused`(1일) 태스크를 걸어 두었다.

| 파일 | 용도 |
|---|---|
| `nexus-docker-audit.py` | 저장소 점검·CSV (읽기 전용, 운영에서 쓸 수 있음) |
| `nexus-blobstore-softdeleted.sh` | 소프트 삭제 용량 측정 (읽기 전용, 운영에서 쓸 수 있음) |
| `lab/nexus.yaml` | 시험용 Nexus 배포 |
| `lab/nx.sh`, `lab/task.sh` | REST·화면 API 호출, 태스크 생성·실행 |
| `lab/push-images.sh` | 시험 이미지 만들기 |
| `lab/snap.sh`, `lab/dbq.sh`, `lab/dbstate.sh` | REST·디스크·DB 상태 요약 |
| `lab/dbrestore.sh` | DB 를 과거 백업으로 되돌리기 (5절 상황 재현) |
| `results/db-cycle.log`, `results/reconcile.log` | 6.2, 6.3 의 원본 출력 |

시험 도구(`lab/`)는 기록용이다. 다시 돌릴 때는 시험 인스턴스의 admin 비밀번호를 명령이 실행되는 쪽 셸의 `NXPASS` 환경변수로 준다.
