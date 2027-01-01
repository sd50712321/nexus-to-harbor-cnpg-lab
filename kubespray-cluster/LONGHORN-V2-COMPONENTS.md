# Longhorn V2 구성요소 가이드

2026-12-14

## 한눈에 보기

Longhorn은 Kubernetes 연동(CSI), 컨트롤 플레인, 데이터 플레인의 3층 구조이며, V2 데이터 엔진을 켜도 달라지는 것은 데이터 플레인의 instance-manager 내부뿐입니다. 이 문서는 설치 직후 `longhorn-system` 네임스페이스에 뜨는 파드 9종이 각각 무슨 일을 하고 안에서 무엇이 일어나는지 설명합니다. 줄임말은 맨 끝의 용어 사전에 모았습니다.

요청은 위에서 아래로만 흐릅니다. 사이드카가 Kubernetes 오브젝트의 변화를 CSI 호출로 바꾸고, csi-plugin이 그것을 manager API 호출로 바꾸고, manager가 instance-manager에 실제 프로세스 기동을 지시합니다.

### 전체 구성도 (Mermaid)

구성요소 사이의 호출 관계를 한 장에 모은 그림입니다. 레플리카 2개, 노드 2대인 V2 볼륨을 예로 들었습니다.

```mermaid
flowchart TB
  user["사용자 / 워크로드<br/>PVC, 파드"]

  subgraph K8S["Kubernetes"]
    api["kube-apiserver<br/>PVC · PV · VolumeAttachment · VolumeSnapshot"]
    kubelet["kubelet<br/>각 노드"]
  end

  subgraph CSI["Kubernetes 연동 - CSI"]
    prov["csi-provisioner<br/>CreateVolume"]
    att["csi-attacher<br/>ControllerPublishVolume"]
    res["csi-resizer<br/>ControllerExpandVolume"]
    snap["csi-snapshotter<br/>CreateSnapshot"]
    plugin["longhorn-csi-plugin<br/>DaemonSet · CSI gRPC 서버 · 포맷 · 마운트"]
  end

  subgraph CP["컨트롤 플레인"]
    ui["longhorn-ui<br/>nginx · /v1 프록시"]
    mgr["longhorn-manager<br/>DaemonSet · 컨트롤러 · REST API 9500 · 웹훅"]
    dep["longhorn-driver-deployer<br/>CSI 구성요소 배포"]
    crd[("Longhorn CR<br/>Volume · Engine · Replica · Node")]
  end

  subgraph NA["노드 A - 데이터 플레인"]
    dev["/dev/longhorn/볼륨명<br/>호스트 블록 디바이스 · nvme-tcp"]
    subgraph IMA["instance-manager V2 - spdk_tgt"]
      fe["프론트엔드<br/>NVMe-oF 타깃"]
      eng["엔진<br/>RAID1 bdev"]
      r1["레플리카 1<br/>lvol"]
      ls1["lvstore + 디스크 bdev"]
    end
    ei["engine-image<br/>DaemonSet · V1 엔진 바이너리 복사"]
    d1[("NVMe 디스크")]
  end

  subgraph NB["노드 B - 데이터 플레인"]
    subgraph IMB["instance-manager V2 - spdk_tgt"]
      r2["레플리카 2<br/>lvol"]
      ls2["lvstore + 디스크 bdev"]
    end
    d2[("NVMe 디스크")]
  end

  user --> api
  api -->|watch| prov
  api -->|watch| att
  api -->|watch| res
  api -->|watch| snap
  prov -->|CSI 호출| plugin
  att -->|CSI 호출| plugin
  res -->|CSI 호출| plugin
  snap -->|CSI 호출| plugin
  kubelet -->|"NodeStage · NodePublish"| plugin
  plugin -->|manager API| mgr
  ui -->|"/v1"| mgr
  dep -.->|배포| plugin
  mgr <-->|"watch · 상태 갱신"| crd
  mgr -->|"gRPC 기동 지시"| eng
  mgr -->|"gRPC 기동 지시"| r2
  plugin -->|"포맷 · 마운트"| dev
  dev -->|"NVMe/TCP"| fe
  fe --> eng
  eng -->|로컬| r1
  eng -->|"NVMe/TCP"| r2
  r1 --> ls1
  ls1 --> d1
  r2 --> ls2
  ls2 --> d2
```

실선은 호출 방향, 점선은 배포 관계입니다. engine-image는 V1 엔진 바이너리만 제공하므로 V2 I/O 경로에는 선이 없습니다.

## 기동 순서

longhorn-manager가 가장 먼저 뜨고, 나머지 파드는 manager가 직접 만들거나 manager의 API가 준비되기를 기다렸다가 뜹니다.

1. **longhorn-manager** (DaemonSet)가 모든 노드에 1개씩 뜹니다. CRD를 등록하고 컨트롤러와 API 서버(9500 포트)를 시작합니다.
2. manager가 노드마다 **engine-image** DaemonSet과 **instance-manager** 파드를 만듭니다. V2 데이터 엔진을 켜 두었다면 V2용 instance-manager가 따로 뜹니다.
3. **longhorn-driver-deployer** (Deployment)가 manager API가 응답할 때까지 기다린 뒤, **longhorn-csi-plugin** DaemonSet과 사이드카 4종(**csi-attacher, csi-provisioner, csi-resizer, csi-snapshotter**) Deployment를 배포합니다.
4. **longhorn-ui** (Deployment)는 다른 파드와 무관하게 뜹니다.

정상 기동 후 `kubectl -n longhorn-system get pods`를 보면 사이드카는 종류별로 3개씩, manager·csi-plugin·engine-image·instance-manager는 노드 수만큼 보입니다.

## 컨트롤 플레인

컨트롤 플레인은 "무엇을 어디에 둘지"를 결정만 하고, 실제 데이터 I/O에는 끼지 않습니다. 그래서 manager가 잠깐 죽어도 이미 붙어 있는 볼륨의 읽기·쓰기는 계속됩니다.

### longhorn-manager

노드당 1개씩 뜨는 Longhorn의 두뇌입니다.

- **컨트롤러 묶음**: Volume, Engine, Replica, Node, InstanceManager, EngineImage 같은 CR을 watch하면서 spec(원하는 상태)과 status(실제 상태)의 차이를 메웁니다.[^1]
- **볼륨 생성 시**: Volume CR 하나에 대해 Engine CR 1개와 Replica CR N개를 만듭니다. 디스크 여유 공간, 노드·존 anti-affinity를 보고 레플리카를 놓을 노드와 디스크를 고릅니다.
- **프로세스 기동 지시**: 직접 I/O 프로세스를 띄우지 않고, 해당 노드의 instance-manager에 gRPC로 "이 엔진/레플리카를 띄워라"고 요청합니다.[^2]
- **API 서버**: 9500 포트의 REST API를 제공합니다. UI와 CSI 플러그인이 모두 이 API를 호출합니다.
- **웹훅**: CR이 생성·수정될 때 값을 검증하고 기본값을 채우는 admission 웹훅, CRD 버전 간 변환을 하는 conversion 웹훅이 들어 있습니다.
- **디스크 모니터링**: 자기 노드의 디스크 상태와 용량을 주기적으로 확인해 Node CR에 기록합니다. 스케줄링 판단의 근거가 됩니다.
- **자가 치유**: 레플리카가 죽으면 Volume을 Degraded로 표시하고, 새 레플리카를 만들어 리빌드를 시작합니다.

### longhorn-ui

웹 관리 화면입니다. nginx가 정적 웹 페이지를 내려주고, 브라우저의 `/v1` API 요청을 manager(longhorn-backend 서비스)로 프록시합니다. 자체 로직이나 저장 상태가 없어서, 죽어도 스토리지 동작에는 영향이 없습니다.

## 데이터 플레인

실제 읽기·쓰기가 지나가는 층이며, V1과 V2의 차이는 전부 여기에 있습니다. V2 데이터 엔진은 Longhorn v1.12.0에서 정식 출시(GA)되었습니다([Longhorn 1.13 Important Notes](https://longhorn.io/docs/1.13.0/important-notes/)).

### instance-manager

노드마다, 데이터 엔진 종류별로 1개씩 뜨는 파드입니다. V1에서는 볼륨마다 engine·replica 프로세스를 따로 띄우는 프로세스 관리자이고, V2에서는 파드 안의 `spdk_tgt` 프로세스 하나가 그 노드의 모든 볼륨 I/O를 처리합니다.[^3]

V2 instance-manager 안에서는 아래 순서로 계층이 쌓입니다.

1. **디스크 등록**: 노드의 블록 디스크를 SPDK bdev로 잡습니다.[^4] NVMe 디스크는 NVMe bdev 드라이버로, 그 외 디스크는 AIO bdev 드라이버로 붙습니다. AIO 드라이버는 unmap(trim)을 지원하지 않습니다([SUSE Virtualization 문서](https://documentation.suse.com/cloudnative/virtualization/latest/en/storage/longhorn-v2-data-engine.html)).
2. **lvstore 생성**: 디스크 bdev 위에 논리 볼륨 풀(lvstore)을 만듭니다.[^5]
3. **레플리카 = lvol**: lvstore에서 잘라낸 논리 볼륨(lvol) 하나가 레플리카 하나입니다. 스냅샷은 lvol 스냅샷 체인으로 쌓입니다.
4. **엔진 = RAID1 bdev**: 볼륨이 attach된 노드의 엔진이 각 노드의 레플리카 lvol을 NVMe-oF로 끌어와 RAID1으로 묶습니다.[^6] 쓰기 1건은 모든 레플리카에 기록된 뒤에 완료 응답이 나갑니다(동기 복제).
5. **프론트엔드**: RAID1 bdev를 다시 NVMe-oF 타깃으로 내보내고, 호스트 커널의 `nvme-tcp` 모듈이 접속해 블록 디바이스를 만듭니다. 이것이 `/dev/longhorn/<볼륨명>`으로 노출됩니다.

파드가 쓴 데이터는 호스트의 블록 디바이스를 거쳐 노드 A의 spdk_tgt로 들어가고, RAID1 bdev가 로컬 lvol과 노드 B의 lvol에 동시에 기록합니다. 노드 B가 죽으면 RAID1이 남은 레플리카만으로 계속 동작하고, manager가 다른 노드에 새 레플리카를 만들어 리빌드합니다.

자원 측면에서 알아둘 점은 세 가지입니다.

- **Hugepage**: V2를 쓰는 노드마다 2MiB hugepage 1024개(2GiB)가 필요합니다.[^7]
- **CPU**: `spdk_tgt`는 폴링 방식이라 전용 코어를 100% 점유합니다. 유휴 상태에서도 CPU 사용률이 높게 보이는 것이 정상입니다([V2 Quick Start](https://documentation.suse.com/cloudnative/storage/1.9/en/longhorn-system/v2-data-engine/quick-start-guide.html)).
- **인터럽트 모드**: v1.13.0의 인터럽트 모드는 I/O 완료를 폴링하지 않고 커널이 깨워주는 방식이라, 유휴 instance-manager의 CPU 사용량이 매우 낮습니다.

### engine-image

`engine-image-ei-xxxx` 이름으로 노드마다 뜨는 DaemonSet입니다. V1 엔진 바이너리를 호스트의 `/var/lib/longhorn/engine-binaries/`에 복사해 두고, V1 instance-manager가 그 바이너리를 실행합니다.

엔진 버전을 instance-manager 파드와 분리해 둔 덕분에, V1은 볼륨을 붙인 채로 엔진만 교체하는 라이브 업그레이드가 됩니다. V2는 SPDK가 instance-manager 이미지 안에 들어 있어 데이터 경로에 engine-image를 쓰지 않지만, V1용으로 항상 배포됩니다.

## Kubernetes 연동 (CSI)

Kubernetes는 Longhorn을 직접 알지 못하고, CSI라는 표준 인터페이스로만 대화합니다.[^8] 실제 드라이버는 longhorn-csi-plugin 하나이고, 사이드카 4종은 Kubernetes 오브젝트의 변화를 CSI 호출로 바꿔주는 번역기입니다.

### longhorn-csi-plugin

노드마다 뜨는 DaemonSet이며 컨테이너가 3개입니다.

- **node-driver-registrar**: kubelet에 "이 노드에 driver.longhorn.io 드라이버가 있고 소켓은 여기"라고 등록합니다.
- **longhorn-csi-plugin**: CSI gRPC 서버입니다. 컨트롤러 계열 호출(CreateVolume, ControllerPublishVolume 등)은 manager API 호출로 번역합니다. 노드 계열 호출은 직접 수행합니다. NodeStageVolume에서 블록 디바이스를 포맷하고 노드의 글로벌 경로에 마운트하며, NodePublishVolume에서 그 경로를 파드 디렉터리로 bind mount합니다.[^9]
- **livenessprobe**: CSI 소켓이 응답하는지 헬스체크합니다.

### 사이드카 4종

Kubernetes 커뮤니티가 제공하는 범용 컨테이너라 Longhorn 전용 로직이 없습니다. 각각 3 replica Deployment로 뜨고, 리더 선출로 1개만 실제로 일합니다.[^10]

| 파드 | 감시하는 오브젝트 | 호출하는 CSI 함수 | Longhorn에서 일어나는 일 |
| --- | --- | --- | --- |
| csi-provisioner | PVC | CreateVolume, DeleteVolume | Volume CR을 만들고, PV를 만들어 PVC에 바인딩 |
| csi-attacher | VolumeAttachment | ControllerPublishVolume, ControllerUnpublishVolume | 파드가 뜰 노드에서 엔진을 기동하고 블록 디바이스 생성 |
| csi-resizer | PVC의 용량 변경 | ControllerExpandVolume | 볼륨 크기를 늘리고, 이후 노드에서 파일시스템 확장 |
| csi-snapshotter | VolumeSnapshot | CreateSnapshot, DeleteSnapshot | Longhorn 스냅샷 또는 백업 생성 |

## 파드가 볼륨을 쓰기까지

PVC를 만든 순간부터 컨테이너가 시작될 때까지 일곱 단계를 거치며, 단계마다 일하는 구성요소가 바뀝니다.

1. **사용자**: PVC를 만듭니다.
2. **csi-provisioner**: PVC를 감지해 CreateVolume을 호출합니다. longhorn-csi-plugin이 manager API를 불러 Volume CR이 생기고, PV가 만들어져 PVC와 바인딩됩니다.
3. **kube-scheduler**: 파드를 노드에 배치합니다. Kubernetes가 그 노드와 볼륨을 잇는 VolumeAttachment 오브젝트를 만듭니다.
4. **csi-attacher**: VolumeAttachment를 감지해 ControllerPublishVolume을 호출합니다.
5. **longhorn-manager → instance-manager**: manager가 각 노드의 instance-manager에 레플리카와 엔진 기동을 지시합니다. 파드가 뜰 노드에 `/dev/longhorn/<볼륨명>` 블록 디바이스가 생깁니다.
6. **kubelet → longhorn-csi-plugin**: NodeStageVolume으로 디바이스를 포맷하고 글로벌 경로에 마운트한 뒤, NodePublishVolume으로 파드 디렉터리에 bind mount합니다.
7. **kubelet**: 컨테이너를 시작합니다. 컨테이너는 볼륨을 평범한 디렉터리로 봅니다.

파드가 `ContainerCreating`에서 멈춰 있으면 이 순서대로 추적하면 됩니다. PVC가 Pending이면 2단계, `kubectl get volumeattachment`에 attached가 false면 4~5단계, 마운트 오류 이벤트가 보이면 6단계 문제입니다.

## 블록 디바이스란

블록 디바이스는 데이터를 고정 크기 블록(보통 512B 또는 4KiB) 단위로, 번호를 지정해 읽고 쓰는 저장 장치입니다. "3번 블록을 읽어라", "100번 블록에 이걸 써라"처럼 아무 위치나 바로 접근할 수 있습니다. HDD, SSD, NVMe가 모두 여기에 속하고, 리눅스에서는 `/dev/sda`, `/dev/nvme0n1` 같은 파일로 보입니다.

블록 디바이스 자체는 파일이나 디렉터리를 모릅니다. 번호가 붙은 칸들의 나열일 뿐이라서, 파일로 쓰려면 두 단계가 더 필요합니다.

| 계층 | 하는 일 | 예 |
| --- | --- | --- |
| 블록 디바이스 | 칸 번호로 읽고 쓰는 원시 저장 공간 | `/dev/longhorn/<볼륨명>` |
| 파일시스템 | 어떤 파일이 몇 번 블록에 있는지 장부를 만들어 파일 구조를 입힘 | ext4, xfs |
| 마운트 | 파일시스템을 디렉터리 경로에 연결 | 파드의 `/data` |

Longhorn이 하는 일은 가상 블록 디바이스를 만들어 주는 것입니다. 실제 데이터는 여러 노드의 레플리카에 흩어져 있지만 호스트에서는 디스크 한 개로 보입니다. longhorn-csi-plugin이 이것을 포맷하고 마운트해서 넘겨주므로, 파드는 평범한 디렉터리로 사용합니다.

반대 개념은 캐릭터 디바이스입니다. 키보드나 터미널처럼 데이터를 순서대로 흘려보내기만 하고 특정 위치로 건너뛸 수 없는 장치입니다.

## 용어·줄임말 사전

### Kubernetes

| 용어 | 풀이 | 뜻 |
| --- | --- | --- |
| K8s | Kubernetes | K와 s 사이 글자가 8개라 붙은 표기 |
| CRD | Custom Resource Definition | 사용자 정의 리소스의 타입(스키마) 정의. 클래스에 해당 |
| CR | Custom Resource | CRD로 정의한 타입의 실제 오브젝트 한 건. 인스턴스에 해당. Volume CR 1개 = Longhorn 볼륨 1개 |
| spec / status | specification / status | 원하는 상태 / 현재 상태. 컨트롤러가 이 둘의 차이를 메움 |
| PV | PersistentVolume | 클러스터에 실제로 존재하는 스토리지 한 덩어리를 나타내는 오브젝트 |
| PVC | PersistentVolumeClaim | 파드가 내는 스토리지 요청서. PV와 1:1로 바인딩 |
| DaemonSet | (줄임말 아님) | 모든 노드에 파드를 1개씩 띄우는 워크로드 |
| Deployment | (줄임말 아님) | 지정한 개수만큼 파드를 유지하는 워크로드 |
| Lease | (줄임말 아님) | 리더 선출에 쓰는 잠금용 오브젝트 |
| API | Application Programming Interface | 프로그램끼리 호출하는 규격 |
| REST | Representational State Transfer | HTTP의 GET, POST 등으로 리소스를 다루는 API 스타일 |

### CSI와 통신

| 용어 | 풀이 | 뜻 |
| --- | --- | --- |
| CSI | Container Storage Interface | Kubernetes와 스토리지 사이의 표준 gRPC 인터페이스 |
| 사이드카 | sidecar | 주 컨테이너 옆에서 보조 역할을 하는 컨테이너. 여기서는 CSI 번역기 4종 |
| RPC | Remote Procedure Call | 다른 프로세스의 함수를 원격으로 호출하는 방식 |
| gRPC | gRPC Remote Procedure Calls | 구글이 만든 RPC 프레임워크. HTTP/2 + Protobuf |
| JSON-RPC | JSON Remote Procedure Call | JSON 메시지로 주고받는 RPC. spdk_tgt 제어에 사용 |
| UI | User Interface | 웹 관리 화면 |

### 스토리지와 SPDK

| 용어 | 풀이 | 뜻 |
| --- | --- | --- |
| SPDK | Storage Performance Development Kit | 유저 공간에서 스토리지 I/O를 처리하는 툴킷 |
| spdk_tgt | SPDK target | SPDK를 데몬으로 띄운 프로세스. V2의 I/O 처리 본체 |
| bdev | block device | SPDK의 블록 디바이스 추상화 |
| lvstore | logical volume store | bdev 위에 만드는 논리 볼륨 풀 |
| lvol | logical volume | lvstore에서 잘라낸 논리 볼륨. V2 레플리카의 실체 |
| LVM | Logical Volume Manager | 리눅스의 논리 볼륨 관리자. lvstore/lvol의 비유 대상 |
| NVMe | Non-Volatile Memory Express | SSD용 고속 프로토콜. PCIe 직결, 다중 큐 병렬 처리 |
| NVMe-oF | NVMe over Fabrics | NVMe 명령을 네트워크로 전달하는 규격 |
| nvme-tcp | NVMe over TCP | NVMe-oF를 TCP로 실어 나르는 리눅스 커널 모듈 |
| iSCSI | Internet Small Computer Systems Interface | SCSI 명령을 TCP/IP로 전달하는 프로토콜. V1 엔진이 사용 |
| AIO | Asynchronous I/O | 리눅스 커널의 비동기 I/O. NVMe가 아닌 디스크를 SPDK가 쓸 때 사용 |
| RAID1 | Redundant Array of Independent Disks, 레벨 1 | 같은 데이터를 여러 디스크에 똑같이 쓰는 미러링 |
| I/O | Input / Output | 읽기와 쓰기 |
| DMA | Direct Memory Access | 장치가 CPU를 거치지 않고 메모리에 직접 읽고 쓰는 방식 |
| CoW | copy-on-write | 스냅샷 시점에 복사하지 않고, 이후 변경된 블록만 따로 기록 |
| trim / unmap | (줄임말 아님) | 안 쓰는 블록을 디스크에 알려 공간을 회수하게 하는 명령 |
| 씬 프로비저닝 | thin provisioning | 선언한 크기가 아니라 실제로 쓴 만큼만 공간을 할당 |

### Longhorn

| 용어 | 풀이 | 뜻 |
| --- | --- | --- |
| V1 / V2 | Data Engine version 1 / 2 | 데이터 엔진 세대. V1은 iSCSI 기반, V2는 SPDK 기반 |
| 엔진 | engine | 볼륨의 컨트롤러. 쓰기를 모든 레플리카에 복제하고 읽기를 분배 |
| 레플리카 | replica | 볼륨 데이터의 복제본 1벌. 노드의 디스크에 저장 |
| 프론트엔드 | frontend | 엔진을 호스트의 블록 디바이스로 노출하는 방식 |
| ei | engine image | `engine-image-ei-xxxx` 파드 이름의 ei |
| GA | General Availability | 정식 출시. 프로덕션 사용 가능 단계 |
| Degraded | (줄임말 아님) | 레플리카 일부가 죽었지만 볼륨은 동작하는 상태 |

### 단위와 기타

| 용어 | 풀이 | 뜻 |
| --- | --- | --- |
| KiB / MiB / GiB | kibi / mebi / gibibyte | 1024 단위의 바이트. 2MiB × 1024 = 2GiB |
| CPU | Central Processing Unit | 프로세서 |
| nginx | (줄임말 아님) | "엔진엑스". 웹서버 겸 리버스 프록시 |

## 출처

구성요소 내부 동작 설명은 Longhorn의 일반적인 아키텍처 기준이며, 아래 항목은 문서로 확인한 내용입니다.

- [Longhorn 1.13 Important Notes](https://longhorn.io/docs/1.13.0/important-notes/): V2 GA 시점(v1.12.0), 인터럽트 모드
- [Longhorn V2 Data Engine Quick Start](https://documentation.suse.com/cloudnative/storage/1.9/en/longhorn-system/v2-data-engine/quick-start-guide.html): spdk_tgt의 CPU 점유, hugepage 설정
- [SUSE Virtualization: Longhorn V2 Data Engine](https://documentation.suse.com/cloudnative/virtualization/latest/en/storage/longhorn-v2-data-engine.html): 노드별 필요 자원, AIO bdev의 unmap 미지원

[^1]: 이 반복 동작을 reconcile(조정) 루프라고 합니다. 컨트롤러는 CR 변경 이벤트를 받으면 현재 상태를 조회하고, spec과 다르면 필요한 조치를 한 뒤 status를 갱신합니다. 실패하면 일정 간격으로 재시도하므로, 일시적인 오류는 스스로 복구됩니다.

[^2]: gRPC는 HTTP/2 위에서 Protobuf로 직렬화한 메시지를 주고받는 원격 함수 호출 방식입니다. 함수 시그니처를 .proto 파일로 정의해 두고, 호출하는 쪽은 로컬 함수처럼 부르면 네트워크 너머의 프로세스에서 실행됩니다.

[^3]: SPDK(Storage Performance Development Kit)는 커널을 거치지 않고 유저 공간에서 스토리지 I/O를 처리하는 툴킷입니다. 일반 경로는 시스템콜 → 커널 블록 계층 → 드라이버 → 인터럽트를 거치는데, SPDK는 유저 공간 드라이버가 장치를 직접 폴링해서 시스템콜, 인터럽트, 컨텍스트 스위칭 비용을 없앱니다. spdk_tgt는 SPDK를 데몬으로 띄운 것으로 JSON-RPC로 제어합니다.

[^4]: bdev(block device)는 SPDK의 블록 디바이스 추상화 계층입니다. NVMe, AIO, lvol, RAID가 모두 같은 bdev 인터페이스를 구현하므로, 블록처럼 위아래로 쌓아 올릴 수 있습니다.

[^5]: lvstore/lvol은 SPDK판 LVM입니다. lvol은 씬 프로비저닝되어 실제로 쓴 만큼만 공간을 차지합니다. 스냅샷은 copy-on-write로 동작해서, 스냅샷 시점에는 복사하지 않고 이후 변경된 블록만 새로 기록합니다.

[^6]: NVMe-oF(NVMe over Fabrics)는 NVMe 명령을 네트워크로 실어 원격 디스크를 로컬 NVMe처럼 쓰는 규격입니다. Longhorn V2는 TCP 전송(NVMe/TCP)을 쓰며, V1의 iSCSI 자리를 대체합니다.

[^7]: Hugepage는 기본 4KiB 대신 2MiB 단위로 잡는 메모리 페이지입니다. 스왑되지 않고 물리 주소가 고정되므로, SPDK가 장치와 직접 주고받는 DMA 버퍼로 사용합니다.

[^8]: CSI(Container Storage Interface)는 gRPC 서비스 3종으로 구성됩니다. Identity(드라이버 정보), Controller(볼륨 생성·삭제·attach, 클러스터 어디서든 실행 가능), Node(포맷·마운트, 반드시 해당 노드에서 실행)입니다.

[^9]: bind mount는 이미 마운트된 디렉터리를 다른 경로에도 그대로 보이게 하는 마운트입니다. 포맷과 실제 마운트는 노드당 한 번(Stage)만 하고, 그 볼륨을 쓰는 파드마다 bind mount(Publish)만 추가하는 2단계 구조입니다.

[^10]: 리더 선출은 Kubernetes의 Lease 오브젝트를 먼저 잡은 레플리카만 일하는 방식입니다. 리더는 주기적으로 Lease를 갱신하고, 갱신이 끊기면 대기 중이던 레플리카가 Lease를 가져가 이어받습니다.
