# 시행착오 기록 — Rocky Linux 10 포팅과 Longhorn·Kyverno (P1~P12)

맥 Vagrant·Ubuntu 판을 Hetzner PVE(pve-hz) 의 Rocky 10 VM 9대로 옮기면서 걸린 것. 각 항목은 "증상 → 어디까지 좁혔나 → 원인 → 조치" 순서다. 한 번에 안 되고 플레이북을 8번 돌렸다.

## P1. `helm repo add` 가 rc=2, stderr 비어 있음
- 좁히기: 같은 명령을 `ssh registry sudo helm` 으로 치니 `command not found`. `sudo env | grep PATH` → `/sbin:/bin:/usr/sbin:/usr/bin`.
- 원인: Rocky 의 sudo `secure_path` 에 `/usr/local/bin` 이 없다. helm/hubble/etcdctl 이 거기 있다. Ubuntu 는 포함돼 있어 티가 안 났다.
- 조치: `cluster.yml` 모든 플레이에 `environment.PATH` 로 `/usr/local/bin` 을 앞에 넣음. (site.yml 도 같은 처리가 필요하다)

## P2. rpm 수집 컨테이너가 0.2초 만에 rc=2, 출력 없음
- 좁히기: `podman run … bash -x /fetch-rpms.sh` 로 돌리니 `ls -1 '/out/*.rpm' | wc -l` 직후 종료.
- 원인: `set -euo pipefail` 아래서 아직 rpm 이 없을 때 `ls` 가 실패 → 파이프라인 실패 → errexit. 첫 실행에서만 나는 버그.
- 조치: `find /out -name '*.rpm' | wc -l` (빈 결과도 성공).

## P3. 폐쇄망 전환 직후 노드 5대가 UNREACHABLE: "Timeout (12s) waiting for privilege escalation prompt"
- 좁히기: SSH 는 됐다(세션 유지). 멈춘 건 sudo. 같은 플레이에서 cp1·cp3·w2 는 통과 → 간헐적.
- 원인(추정): 기본 라우트를 지운 직후 sudo 가 호스트 이름을 DNS(1.1.1.1)로 풀려다 타임아웃. cloud-init 은 /etc/hosts 에 자기 이름을 안 넣는다. 다시 확인했을 때는 0.009초라 전환 순간의 일시 지연으로 본다.
- 조치: airgap_client 맨 앞에 자기 이름을 /etc/hosts 에 넣는 태스크, ansible.cfg `timeout = 60`.

## P4. `modprobe br_netfilter` — Module not found
- 좁히기: `rpm -qa kernel*` 에 `kernel-modules-core` 만 있고 `kernel-modules` 가 없다. `modules.builtin` 에도 없다. `/lib/modules/<ver>/kernel/net/bridge/` 에 bridge.ko 만.
- 원인: Rocky 10 GenericCloud 이미지는 `kernel-modules` 패키지를 안 싣는다. br_netfilter 가 거기 들어 있다.
- 판단: Cilium(kube-proxy 대체, eBPF)은 브리지 netfilter 를 쓰지 않고, kubeadm 도 1.30 부터 bridge-nf-call-iptables 검사를 뺐다. "있으면 로드, 없으면 건너뜀" 으로.
- 덤으로 본 것: cloud-init 이 첫 부팅 때 패키지를 전부 올려 커널이 두 개(211 → 264) 깔렸다. 재부팅한 노드만 새 커널로 돈다. Longhorn V2 모듈(vfio_pci 등)을 넣을 때 전 노드 커널을 맞추는 재부팅이 필요할 수 있다.

## P5. `kubeadm init` 이 wait-control-plane 에서 timeout, kubelet 로그: `pause:3.10.2 not found`
- 좁히기: `kubeadm config images list` → `pause:3.10.1`. `kubeadm-flags.env` 도 3.10.1. 그런데 containerd `config.toml` 의 `sandbox = 'registry.k8s.io/pause:3.10.2'`.
- 원인: containerd 2.x 는 kubelet 의 `--pod-infra-container-image` 를 무시하고 자기 설정의 sandbox 이미지를 쓴다. containerd.io 2.4 기본값(3.10.2)이 kubeadm 1.34 반입 목록(3.10.1)과 다르다. 폐쇄망이라 3.10.2 를 못 받아 **모든 파드 샌드박스가 안 생긴다**. Ubuntu 의 containerd 2.2 는 기본값이 3.10.1 이라 안 걸렸다.
- 조치: common 역할에서 `sandbox = pause_image` 로 교체. 반쯤 된 cp1 은 `kubeadm reset -f` + pki/manifests/etcd 삭제 후 재실행.
- 교훈: 폐쇄망에서는 "kubeadm 이 쓰는 이미지" 와 "런타임이 쓰는 이미지" 가 다를 수 있다. 둘 다 반입 목록과 대조한다.

## P6. Cilium 파드 ImagePullBackOff: `quay.io/cilium/cilium@sha256:ae9e… not found`
- 좁히기: 미러에 `cilium/cilium:v1.20.1` 태그는 있다. `skopeo inspect --raw | sha256sum` 이 차트가 요구하는 다이제스트와 다르다.
- 원인: Cilium 차트는 이미지를 **매니페스트 리스트의 다이제스트**로 고정한다. 미러를 `--override-arch=amd64` 로 복사하면 단일 아키텍처 매니페스트만 올라가 다이제스트가 바뀐다. Ubuntu 판의 `mirror_all_architectures: true` 가 바로 이 때문이었는데, 용량 아끼려고 false 로 바꿨다가 걸렸다.
- 조치: `skopeo copy --all` 로 Cilium 이미지 6개 재복사(다이제스트 일치 확인), `mirror_all_architectures: true` 복원 + 주석.
- 주의: 미러 스크립트는 태그가 있으면 건너뛴다. 복사 방식을 바꿨을 때는 해당 태그를 지우거나 직접 다시 복사해야 한다.

## 결과 (8번째 실행)
- 노드 8대 Ready(cp1~3, w1~5), etcd 3멤버, kube-vip VIP 10.20.10.100 → cp1 보유, Cilium `status OK`, CoreDNS 2개.
- 폐쇄망 확인: 모든 k8s 노드에서 `curl https://registry.k8s.io` 실패(정상), 미러(10.20.10.10) 와 관리망 경로만 열림.

## P7. Longhorn helm 설치가 15분 timeout — longhorn-manager 1/2, Longhorn Node CR 없음
- 좁히기: manager 로그 `10.96.0.1:443 i/o timeout`, kubelet 이벤트 `Readiness probe failed … :9502`. 노드 호스트에서 API 서버는 됨. Cilium `service list` 에 10.96.0.1 백엔드 3개 정상. → 경로가 아니라 **정책**. Hubble: `10.248.3.90 (world) <> longhorn-manager:9502 policy-verdict:none INGRESS DENIED / Policy denied DROPPED`.
- 원인: `kubectl get netpol -n longhorn-system` 에 Longhorn 이 만든 NetworkPolicy 7개. 차트 values 는 `networkPolicies.enabled: false` 인데 템플릿 조건은 **`restrictInternalTraffic`**(기본 true) 이라 enabled 와 무관하게 내부 정책이 렌더링된다. 이 정책은 k3s/rke 의 라벨·호스트 경로를 전제로 해서, Cilium 에서는 kubelet 프로브(cilium_host 에서 옴 = world)와 pod→API 가 막힌다.
- 조치: values 에 `networkPolicies.enabled: false`, `restrictInternalTraffic: false`. 실패한 릴리스는 `helm uninstall --no-hooks` 뒤 재설치.
- 덤: `kubectl run busybox` 가 timeout 난 건 네트워크가 아니라 busybox 가 미러에 없어서(`mirror_demo_images: false`). 폐쇄망에서 "파드가 안 뜬다" 는 먼저 이미지부터.

## P8. NetworkPolicy 를 없앴는데도 pod → 10.96.0.1:443 i/o timeout (워커 파드 → 다른 노드 API 서버)
- 좁히기: 호스트 → API 는 됨. `cilium service list` 백엔드 정상. `cilium-health status` 8/8. Hubble: 파드의 SYN 은 `to-stack FORWARDED` 인데 응답이 없음. 파드에서 cp1·cp2 로 **직접** 쳐도 timeout → 서비스 변환 문제가 아니라 **파드 소스 IP 로 나간 패킷이 안 돌아온다**.
- 결정적 단서: cilium-agent 로그 `iptables rules full reconciliation failed … cannot install tunnel rules`. 호스트에서 `modinfo xt_MASQUERADE xt_conntrack xt_comment xt_mark` 전부 없음. `iptables -t nat -S CILIUM_POST_nat` 체인 없음.
- 원인: Rocky 10 GenericCloud 는 `kernel-modules-core` 만 싣고, iptables 확장 모듈(`xt_*` 325개)은 **`kernel-modules-extra`** 에 있다 (`dnf repoquery --whatprovides '*/xt_MASQUERADE.ko*'`). RHEL 10 이 iptables 를 비권장으로 내리면서 옮겼다. Cilium 은 `Masquerading: IPTables` 모드라 이 모듈 없이는 파드 → 클러스터 밖(노드 IP 포함) SNAT 를 못 한다. 파드 IP 그대로 나간 SYN 은 상대 노드의 rp_filter/역경로에서 버려진다.
  - 같은 뿌리: 베스천 Tailscale 의 `iptables MARK … missing kernel module?` 경고 (P0 에서 "나중에" 로 미뤄 둔 것).
  - Ubuntu 클라우드 이미지는 `linux-modules` 에 xt_* 가 다 있어 티가 안 난다. **RHEL 10 계열로 Cilium/kube-proxy 를 올릴 때 kernel-modules-extra 는 필수.**
- 조치: `kernel-modules-extra` 를 airgap_packages(common) 에 추가, 전 노드 설치. 새 커널(264)로 도는 w1~w3 은 설치 직후 Cilium 이 10초 안에 규칙을 넣고 pod → 10.96.0.1 이 200 으로 돌아옴. 옛 커널(211)로 도는 cp1~3·w4·w5 는 모듈이 264 용이라 **재부팅이 필요** (reboot-nodes.yml, CP 는 한 대씩).
- 교훈: "cilium-health 8/8" 은 노드·헬스 엔드포인트 사이 통신만 본다. 파드 → 노드 IP(마스커레이드 경로)는 따로 확인해야 한다.

## P9. Longhorn IM 128Mi 시험
- 결과·근거·권장은 LONGHORN-IM-128MI.md. 요지: 128Mi 는 longhorn-manager 코드 상수(request). data-engine-number-of-cpu-cores≠0 이면 limit 128Mi 까지. 파드 수정은 재생성 때 사라짐.
- 덤: kubelet static CPU manager 로 바꾸면 systemReserved 만큼 allocatable 이 줄어 guaranteed-instance-manager-cpu 5% 가 200m → 175m 로 바뀐다(4 → 3.5 CPU 기준).

## P10. vCPU 를 늘려 VM 을 켰더니 노드가 NotReady, allocatable 은 옛 값
- 좁히기: `journalctl -u kubelet` → `Failed to start ContainerManager: start cpu manager error: current set of available CPUs "0-7" doesn't match with CPUs in state "0-3"`.
- 원인: kubelet `cpuManagerPolicy: static` 은 `/var/lib/kubelet/cpu_manager_state` 에 CPU 집합을 기록하고, 다음 기동 때 토폴로지가 다르면 **기동을 거부**한다. VM 의 vCPU 수를 바꾸면 반드시 난다.
- 조치: 상태 파일 삭제 후 kubelet 재시작 (`rm /var/lib/kubelet/cpu_manager_state && systemctl restart kubelet`). static 노드의 vCPU 변경 절차에 이 한 줄을 넣는다.
- 덤: PVE `shutdown` 90초 timeout 은 Longhorn V2 노드에 짧다(kubelet·IM 종료가 길다). 작업은 실패로 보고되지만 VM 은 결국 꺼진다. `timeout` 을 300 으로 두거나 drain 을 먼저 한다.

## P11. Kyverno 1.20 에 ClusterPolicy 를 올렸는데 아무 파드도 안 바뀐다
- 좁히기: 정책은 만들어지고 admission-controller 로그에 `Warning: kyverno.io/v1 ClusterPolicy is deprecated` 만 30초마다 찍힘. 파드 annotation 에 kyverno 흔적 없음.
- 원인: 차트 values `upgrade.acknowledgeLegacyPoliciesNotEnforced` 주석 — **1.20 부터 구형 kyverno.io/v1 정책(ClusterPolicy·Policy·CleanupPolicy…)은 API 만 남고 실행되지 않는다.** 설치 때 구형 정책이 이미 있으면 설치 자체를 막는다(render-time lookup + `legacyPolicyCheck` 훅 잡).
- 조치: `policies.kyverno.io/v1 MutatingPolicy`(CEL, ApplyConfiguration) 로 작성. `patchStrategicMerge` 는 대응물이 없어 CEL `Object{}` 로 바꾼다. 규격은 차트 안 CRD + 공식 문서 대조 (LONGHORN-IM-128MI.md Kyverno 절).
- 덤: MutatingPolicy status 에는 `Ready` 조건이 없다. `status.conditionStatus.ready` 또는 `WebhookConfigured` 조건을 본다 (`status.ready` 는 없다).

## P12. registry-mirrors.yml — `object of type 'dict' has no attribute 'eth0'`
- 좁히기: 같은 태스크가 common 역할 안에서는 되는데 새 플레이북에서만 실패. 차이는 `gather_facts: false`.
- 원인: `registry_host` → `registry_ip` → `net_prefix` 가 `ansible_facts`(eth0) 를 쓴다. facts 없이 템플릿이 풀리다 dict 에서 eth0 을 찾는다.
- 조치: 플레이북에 `gather_facts: true`. common 의 변수를 쓰는 부분 플레이북은 항상 facts 를 모은다.

## P13. 워커를 초기화했는데 재부팅 뒤 `nvme_tcp`·`iscsi_tcp` 모듈이 다시 올라온다
- 좁히기: `/etc/modules-load.d/longhorn*.conf` 삭제, iscsi·nvme-cli 패키지 삭제까지 했는데 `lsmod` 에 남음. `modules-load.d`·`modprobe.d` 전체를 grep 해도 두 모듈을 가리키는 설정이 없음.
- 결정적 단서: `journalctl -b` 에서 모듈이 올라온 줄의 호스트 이름이 `localhost` — 호스트 이름이 정해지기 전(initramfs 단계)이다. initramfs 생성 시각(12-04 16:24:37)이 iscsi rpm 설치(16:23:10) 직후.
- 원인: `kernel-modules` 설치가 initramfs 를 다시 만들었고, 그때 iscsi·nvme-cli 가 있어서 dracut 의 `iscsi`·`nvmf` 모듈이 들어갔다 (`lsinitrd -m` 으로 확인). 이 모듈이 부팅 때마다 드라이버를 올린다.
- 조치: 패키지 삭제 뒤 `dracut -f --regenerate-all`. `scripts/node-decommission.sh` 의 `LEVEL=os` 에 넣음. 절차는 notes/NODE-DECOMMISSION.md.

## P14. Longhorn 노드에 eviction 을 걸었는데 복제본이 안 움직인다 (볼륨은 healthy)
- 좁히기: 복제본의 `spec.evictionRequested` 는 true 로 바뀌었는데 2분간 새 복제본이 안 생김. 이벤트는 `EvictionUserRequested` 뿐.
- 결정적 단서: 볼륨 조건 `Scheduled=False, ReplicaSchedulingFailure: precheck new replica failed: disks are unavailable`.
- 원인: 워커 3대에 복제본 3벌, `replica-soft-anti-affinity=false`. 한 대를 빼면 새 복제본을 둘 노드가 없다.
- 조치: 볼륨 `numberOfReplicas` 를 2 로 낮추니 16초 안에 그 노드의 복제본이 지워짐. 노드를 빼기 전에 "남는 노드 수 ≥ 복제본 수" 를 먼저 본다.

## P16. 초기화한 워커를 다시 조인하니 `Destination directory /etc/kubernetes does not exist`
- 좁히기: 12-07 의 초기화(`LEVEL=os`)는 같은 플레이북으로 문제없이 붙었다. 이번에 달라진 것은 패키지를 남겼다는 점 하나.
- 결정적 단서: `rpm -qf /etc/kubernetes /var/lib/kubelet` 이 둘 다 kubelet 패키지를 가리킨다. 패키지를 지웠다가 다시 깔 때는 rpm 이 디렉터리를 만들어 주지만, 남긴 채 디렉터리만 지우면 만들어 줄 것이 없다.
- 조치: `scripts/node-reset.sh` 가 두 디렉터리를 지운 뒤 빈 디렉터리(`/etc/kubernetes/manifests` 포함)를 다시 만든다. 확인 스크립트도 "없음" 이 아니라 "비어 있음" 을 본다.

## P17. 복제본을 옮기지 않고 뗀 노드를 다시 붙였더니 Longhorn 디스크가 error, 볼륨은 degraded 에서 안 움직인다
- 증상: 노드 Ready, IM 파드 Running 인데 디스크 조건이 `NoDiskInfo: disk is not in ready state, current state: error` 로 10분 넘게 유지. 볼륨 하나는 `attaching/unknown`.
- 좁히기: `nodes.longhorn.io` 의 AGE 가 7일 — 노드를 지웠는데 Longhorn 노드 객체는 옛것 그대로다. `status.diskStatus` 의 `diskUUID` 가 지우기 전 값이고, 디스크는 0 으로 덮어 그 UUID 의 lvstore 가 없다.
- 12-07 과의 차이: 그때는 eviction 으로 복제본을 0 으로 만들고 `allowScheduling: false` 인 채 뗐고, 노드 객체가 15초 안에 저절로 지워졌다. 이번에는 복제본 3개가 남아 있어 지워지지 않았다.
- 조치: 그 노드의 복제본 객체 삭제 → 디스크 항목을 스케줄 끄고 spec 에서 제거 → 다시 추가. 다시 추가는 `spec and status of disks on node w3 are being syncing` 로 27초간 거부되다 받아들여졌고 새 UUID 로 준비됐다.
- 남은 문제: 복제본 하나가 `deletionTimestamp` 가 찍힌 채 남아 `cannot find disk name for replica` 를 30초마다 반복. `spec.diskID` 가 옛 UUID 인데 그 디스크 항목을 이미 지웠기 때문이다. finalizer 를 떼어 내자 103초 뒤 healthy.
- 순서를 바꾸면 안 생긴다: 노드를 지운 직후(디스크 항목을 건드리기 전)에 복제본 객체를 지운 w2 에서는 멈춘 복제본이 없었다.

## P18. `kubectl -n longhorn delete nodes.longhorn.io w2` 가 거부된다
- 메시지 1: `could not delete node w2 with node ready condition is False, reason is KubernetesNodeGone, node schedulable true, and 1 replica, 0 engine running on it` → 복제본 객체가 남아 있다.
- 메시지 2: 복제본을 다 지운 뒤에도 `... node schedulable true, and 0 replica, 0 engine running on it` 로 120초 동안 거부. 메시지에서 남은 조건은 `schedulable true` 뿐.
- 조치: `allowScheduling: false` 로 patch. 3초 뒤 다시 지우려 하니 이미 NotFound — Longhorn 이 스스로 지웠다. 절차는 NODE-RESET-TWO-WAYS.md.
