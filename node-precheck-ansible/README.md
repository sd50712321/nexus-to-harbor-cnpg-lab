# 노드 사전 점검 (Ansible)

클러스터를 올리기 전에 노드가 스펙대로 왔는지 읽어서 표로 만든다. 구축 뒤에도 같은 것을 다시 돌려 달라진 곳을 찾는다.

점검은 노드를 바꾸지 않는다. 바꾸는 일은 `remediate.yml` 에만 있다.

> 무엇을 왜 보는지는 [../kubespray-cluster/NODE-PRECHECK.md](../kubespray-cluster/NODE-PRECHECK.md) 에 있다. 이 디렉터리는 그것을 자동으로 읽는 도구다.

## 1. 생각하는 방식

세 가지를 따로 둔다.

| 무엇 | 어디 | 누가 바꾸나 |
|---|---|---|
| 항목 (무엇을 어떻게 읽나) | `roles/precheck_*/vars/main.yml` | 항목을 늘릴 때 |
| 기대값 (얼마여야 하나) | `inventories/<환경>/group_vars/` | 스펙이 바뀔 때 (PR) |
| 실행 (읽고, 판정하고, 쓰기) | `roles/precheck_common`, `roles/precheck_report` | 거의 안 바꾼다 |

항목 하나는 목록의 한 칸이다. task 를 항목마다 새로 쓰지 않는다.

값을 읽는 길은 둘이고, 되도록 첫째를 쓴다.

| 칸에 적는 것 | 값이 오는 곳 | 언제 |
|---|---|---|
| `value` | Ansible 이 이미 읽어 둔 facts (`setup`, `service_facts`, `package_facts`, `getent`) | 빌트인으로 읽을 수 있는 것 전부 |
| `cmd` | 노드에서 돌린 명령의 출력 | 빌트인이 없는 것만 (NVMe SMART, ethtool, LACP, BMC, sysctl 값) |

```yaml
- id: base.kernel       # 결과 표의 열 이름
  name: kernel
  kind: B               # A 기록 / B 설정 대조 / C 상태 측정 / D 노드 밖·노드 간
  value: "{{ ansible_facts.kernel | default('') }}"

- id: os.thp
  name: thp
  kind: B
  cmd: sed 's/.*\[\(.*\)\].*/\1/' /sys/kernel/mm/transparent_hugepage/enabled
```

기대값은 항목 id 로 찾는다.

```yaml
precheck_expect:
  base.kernel: {regex: "^6\\."}
```

기대값이 없는 항목은 판정 없이 기록만 한다.

적용은 빌트인 모듈로만 한다. 점검과 적용은 같은 변수를 읽는다.

| 변수 | 점검 | 적용 role | 모듈 |
|---|---|---|---|
| `node_sysctl` | `os.sysctl.*` | `node_sysctl` | `ansible.posix.sysctl` |
| `node_kernel_modules` | `os.modules_missing`, `os.modules_unavailable` | `node_kernel_modules` | `community.general.modprobe` |
| `node_packages` | `os.pkgs_missing` | `node_packages` | `ansible.builtin.dnf` |

`remediate.yml --check --diff` 를 돌리면 아무것도 바꾸지 않고 기준과 다른 곳이 `changed` 로 나온다.

### 이 도구가 맡는 것과 맡지 않는 것

| 용도 | 맞는 도구 |
|---|---|
| 구축 전 사전 점검 (한 번) | 이 도구 |
| 설정이 기준과 같은가 (주기 점검) | 이 도구 + AWX 스케줄 |
| 무엇이 들어와 있나 (자산 기록) | 이 도구 (facts) |
| 지금 상태가 어떤가 (추이, 알림) | 메트릭 수집기 (node_exporter, Prometheus) |

kind 가 C 인 항목(load, cpu %, 오류 누적, 온도)은 돌린 순간의 값 하나다. 사전 점검 때 "지금 이상이 없는가" 를 보는 용도이고, 운영 중 감시를 대신하지 않는다.

## 2. 구조

```
precheck.yml                 점검 (읽기만)
remediate.yml                적용 (노드를 바꾼다)
filter_plugins/precheck.py   판정, 노드 간 비교, CSV 만들기
inventories/example/         예시 인벤토리와 기대값
roles/
  precheck_common/           공통: 읽기 + 판정
  precheck_base/             노드 기본          (항목 목록만 있다)
  precheck_compute/          CPU, 메모리        (항목 목록만 있다)
  precheck_disk/             디스크             (항목 목록만 있다)
  precheck_os/               OS, 보안, 커널     (항목 목록 + sysctl)
  precheck_network/          네트워크           (항목 목록만 있다)
  precheck_report/           전 노드 결과를 모아 파일로 쓰고 마지막에 한 번 실패 처리
  node_sysctl/               적용: sysctl
  node_kernel_modules/       적용: 커널 모듈
  node_packages/             적용: 패키지
```

영역 role 다섯 개는 항목 목록을 들고 `precheck_common` 을 부르기만 한다. 영역을 하나 더 만들 때는 이 모양을 복사한다.

## 3. 돌리기

```bash
# 전부
ansible-playbook -i inventories/<환경>/hosts.yml precheck.yml

# 영역만
ansible-playbook -i ... precheck.yml --tags os,network

# 항목만 (id 또는 id 의 앞부분)
ansible-playbook -i ... precheck.yml -e '{"precheck_only": ["os.sysctl", "disk.fs"]}'

# 노드만
ansible-playbook -i ... precheck.yml --limit wk1,wk2

# FAIL 이 있어도 실패로 끝내지 않기 (조회만)
ansible-playbook -i ... precheck.yml -e precheck_fail_on_fail=false
```

결과는 `out/` 에 세 개가 생긴다 (`precheck_out_dir` 로 바꾼다).

| 파일 | 모양 | 쓰임 |
|---|---|---|
| `precheck-wide.csv` | 노드 한 대가 한 줄, 항목 하나가 한 열 | 스프레드시트에 붙여 노드끼리 비교 |
| `precheck-long.csv` | 노드와 항목마다 한 줄 (판정, 기대값, 실제값) | FAIL 만 걸러 보기 |
| `precheck.json` | 원본 | 다른 도구에서 읽기 |

판정은 네 가지다.

| 판정 | 뜻 |
|---|---|
| PASS | 기대값과 맞다 |
| FAIL | 기대값과 다르다 |
| INFO | 기대값이 없어 기록만 했다 |
| NA | 값을 못 읽었다 (명령이 없다, 대상 장치가 없다, 시간이 넘었다) |

NA 는 통과가 아니다. 도구가 없어서 NA 인 항목은 도구를 깔고 다시 본다.

## 4. 기대값 적는 법

연산자 하나짜리 사전이다.

| 연산자 | 뜻 | 예 |
|---|---|---|
| `eq`, `ne` | 같다, 다르다 (글자로 비교) | `{eq: 0}` |
| `ge`, `le` | 이상, 이하 (숫자로 비교) | `{ge: 16}` |
| `in` | 목록 중 하나 | `{in: [madvise, never]}` |
| `regex` | 정규식에 걸린다 | `{regex: "^6\\."}` |
| `all_eq`, `all_ge`, `all_le` | `이름=값 이름=값` 꼴에서 값 전부에 적용 | `{all_le: 80}` |

어디에 적느냐에 따라 범위가 달라진다. 같은 id 가 겹치면 아래쪽이 이긴다.

| 변수 | 파일 | 범위 |
|---|---|---|
| `precheck_expect` | `group_vars/all.yml` | 전 노드 |
| `precheck_expect_group` | `group_vars/<그룹>.yml` | 그 그룹 |
| `precheck_expect_host` | `host_vars/<노드>.yml` | 그 노드 |

sysctl 은 따로 적지 않는다. `node_sysctl` 에 적은 값이 곧 기대값이고, 적용 role 도 같은 값을 읽는다.

```yaml
node_sysctl:
  net.ipv4.ip_forward: 1      # 점검: 1 인지 본다 / 적용: 1 로 넣는다
```

## 5. 항목 늘리기 (규약)

항목을 채우는 사람이나 도구는 이 규약만 지키면 된다. 공통 role 과 필터는 건드리지 않는다.

1. 해당 영역의 `roles/precheck_<영역>/vars/main.yml` 에 칸을 하나 더한다.
2. 먼저 facts 에 값이 있는지 본다 (`ansible -m setup <노드>` 로 확인). 있으면 `value` 로 쓴다. 없는 키를 만나도 실패하지 않게 `default('')` 나 `.get()` 을 붙인다. 빈 값이면 NA 가 된다.
3. facts 에 없을 때만 `cmd` 를 쓴다. `cmd` 는 값을 한 줄로 낸다. 값을 못 읽으면 아무것도 내지 않고 0 이 아닌 값으로 끝나게 한다 (그래야 NA 가 된다).
4. 장치가 여럿이면 `이름=값 이름=값` 으로 낸다.
5. 노드끼리 같아야 하는 값이면 `sym: true` 를 붙인다. 같은 그룹 안에서 다르면 FAIL 이 난다.
6. 기대값이 있으면 group_vars 에 id 로 적는다.

명령을 만드는 동안은 항목이 하나씩 보이게 돌리면 편하다.

```bash
ansible-playbook -i ... precheck.yml --limit wk1 -e precheck_batch=false -e '{"precheck_only": ["disk"]}'
```

## 6. 노드가 많을 때

읽는 방식이 둘이다. 결과는 같다.

| `precheck_batch` | 방식 | 접속 횟수 (노드당) |
|---|---|---|
| `true` (기본) | 영역마다 스크립트 하나로 `cmd` 항목을 읽는다 | facts 4번 + 영역 6번 |
| `false` | `cmd` 항목마다 따로 읽는다 | facts 4번 + `cmd` 항목 수 (약 110번) |

노드 수가 많으면 동시에 처리하는 노드 수(`--forks`, AWX 에서는 Job Template 의 Forks)를 올린다. 기본값 5 로는 한 번에 5대씩만 돈다.

접속이 안 된 노드는 보고서에 "결과 없음" 으로 남고 FAIL 로 센다.

## 7. AWX 에 얹기

| AWX | 연결하는 것 |
|---|---|
| Project | 이 저장소 |
| Inventory | Source 를 Project 로 두고 `inventories/<환경>/hosts.yml` |
| Credential | SSH 키. 저장소에는 넣지 않는다 |
| Job Template "사전 점검" | `precheck.yml`. Survey 로 `precheck_only`, `precheck_fail_on_fail` 을 받는다. Job Tags 로 영역을 고른다 |
| Job Template "적용" | `remediate.yml`. 실행 권한을 따로 둔다 |
| Workflow | 점검 → 승인 → 적용 → 점검 |
| Schedule | 점검만 주기로 |

- 플레이북과 `roles/`, `filter_plugins/` 가 같은 디렉터리에 있어야 Ansible 이 찾는다. 그래서 플레이북을 `playbooks/` 아래에 두지 않았다. AWX 에 붙일 때는 이 디렉터리를 저장소의 맨 위로 삼는 편이 간단하다.
- AWX 의 실행 환경은 컨테이너라 `out/` 에 쓴 파일은 job 이 끝나면 사라진다. 그래서 두 가지를 같이 남긴다.
  - `set_stats`: job 결과(Artifacts)에 FAIL 수와 FAIL 목록이 붙는다.
  - `precheck_summary` fact: Job Template 에서 fact 저장을 켜면 호스트 화면에서 노드별 값이 보인다.
- CSV 파일 자체를 보관하려면 `precheck_out_dir` 을 실행 환경에 붙인 볼륨으로 돌리거나, 보고 role 뒤에 올리는 단계를 더한다. 이 부분은 아직 없다.

## 8. 확인한 범위

- 확인한 것은 구조다: 읽기, 판정, 노드 간 비교, 파일 세 개 쓰기, 영역·항목·노드 고르기, 두 가지 읽는 방식.
- Rocky Linux 10.3 가상 머신 한 대를 두 노드인 것처럼 넣어 돌렸다. 노드당 항목 157개 (facts 46, 명령 111. 명령 중 36개는 sysctl 값), 두 노드에 28초가 걸렸다.
- 항목 하나하나의 명령이 실제 장비에서 맞는 값을 내는지는 전부 확인하지 않았다. 항목은 채워 나가는 대상이다.
- 그 VM 에 없는 장치와 도구에 기대는 항목은 값을 보지 못했다. 명령은 문서와 알려진 출력 형식을 보고 썼고 실제 장비에서 고쳐야 할 수 있다.

| 못 본 것 | 이유 |
|---|---|
| `base.ip_mgmt`, `base.psu_redundancy`, `base.sensors_bad`, `base.bmc_fw`, `base.bmc_reach` | BMC 가 없다 (`ipmitool`) |
| `disk.nvme.*` | NVMe 가 없다 |
| `disk.raid_fw`, `disk.hba_model`, `net.nic_model` | RAID 카드가 없다, `lspci` 가 없다 |
| `net.bonds`, `net.*.members`, `net.bond_*`, `net.lacp_*` | bond 가 없다 |
| `net.queues`, `net.ring`, `net.nic_fw` | `ethtool` 이 없다 |
| `net.switch_port` | `lldpd` 가 없다 |
| `net.vlan`, `mem.errors`, `mem.dimm`, `cpu.governor`, `cpu.tuned` | 해당 장치나 도구가 없다 |

- 도구가 없을 때 NA 가 아니라 `eth0=` 처럼 값이 빈 채로 나오는 항목이 있다 (`net.queues`, `net.ring`, `net.nic_fw`). 규약 2번에 맞게 고쳐야 한다.
- 아직 없는 것: BMC 를 노드 밖에서(Redfish) 읽는 role, 하드웨어 RAID 구성(제조사 도구마다 다르다), 스위치 쪽 LACP 상태, 커널 인자나 tuned 같은 나머지 설정의 적용 role.
- AWX 에서는 돌려 보지 않았다. 7절은 설계다.
- `remediate.yml` 은 `--check --diff` 로만 돌렸다. 실제로 값을 넣어 보지는 않았다. check 모드에서 `modprobe` 는 커널에 없는 모듈을 만나면 실패로 끝난다 (없는 것을 알려 주는 것이라 그대로 둔다).
