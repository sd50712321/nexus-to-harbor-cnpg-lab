#!/usr/bin/env python3
"""Nexus 도커 저장소 점검 (읽기 전용). 지울 후보와 pull 이 안 되는 이미지를 찾는다.

    NEXUS_URL=http://nexus:8081 NEXUS_USER=... NEXUS_PASS=... python3 nexus-docker-audit.py <저장소> [--days 90] [--deep] [--csv 파일]

--csv: 태그별 표를 CSV 로도 쓴다 (개발자에게 돌려 "이관 / 삭제 / 유지" 를 받는 용도).

기본: REST 의 자산 목록만 읽는다 (/service/rest, 저장소 요청 수에 잡히지 않는다).
--deep: 매니페스트 본문을 digest 경로로 읽어 층이 빠진 이미지, 태그별 크기, GC 가 지울 양을 계산한다.
        digest 경로로 읽으므로 태그의 "마지막 다운로드" 시각은 바뀌지 않는다 (3.82.0 실측).
        대신 매니페스트 1개당 저장소 요청 1건이 생긴다 (CE 일일 요청 수에 포함).
Nexus 3.82.0 CE 에서 확인했다. 파이썬 표준 라이브러리만 쓴다.
"""
import base64, csv, datetime, json, os, sys, urllib.parse, urllib.request

URL = os.environ.get("NEXUS_URL", "http://localhost:8081").rstrip("/")
AUTH = base64.b64encode(f"{os.environ.get('NEXUS_USER','')}:{os.environ.get('NEXUS_PASS','')}".encode()).decode()
args = sys.argv[1:]
if not args or args[0].startswith("-"):
    sys.exit(__doc__)
REPO, DEEP = args[0], "--deep" in args
DAYS = int(args[args.index("--days") + 1]) if "--days" in args else 90
CSV = args[args.index("--csv") + 1] if "--csv" in args else None
NOW = datetime.datetime.now(datetime.timezone.utc)
S1 = "application/vnd.docker.distribution.manifest.v1"
INDEX = ("application/vnd.docker.distribution.manifest.list.v2+json", "application/vnd.oci.image.index.v1+json")


def get(path, accept=None):
    req = urllib.request.Request(URL + path, headers={"Authorization": "Basic " + AUTH, **({"Accept": accept} if accept else {})})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


def assets():
    token = None
    while True:
        q = {"repository": REPO, **({"continuationToken": token} if token else {})}
        j = json.loads(get("/service/rest/v1/assets?" + urllib.parse.urlencode(q)))
        yield from j["items"]
        token = j.get("continuationToken")
        if not token:
            return


def days(ts):
    return (NOW - datetime.datetime.fromisoformat(ts)).days if ts else None


def mb(n):
    return f"{n / 1048576:.1f}MB"


tags, manifests, blobs = [], {}, {}          # manifests: (이름, digest) -> 자산, blobs: digest -> 크기
for a in assets():
    p = a["path"]
    if "/blobs/" in p:
        blobs[p.rsplit("/", 1)[1]] = a.get("fileSize") or 0
    elif "/manifests/sha256:" in p:
        name, dg = p[len("/v2/"):].split("/manifests/")
        manifests[(name, dg)] = a
    elif "/manifests/" in p:
        name, tag = p[len("/v2/"):].split("/manifests/")
        tags.append({"name": name, "tag": tag, "type": a.get("contentType", ""), "digest": "sha256:" + (a.get("checksum") or {}).get("sha256", ""),
                     "age": days(a.get("blobCreated")), "idle": days(a.get("lastDownloaded")), "never": not a.get("lastDownloaded"),
                     "pushed": (a.get("blobCreated") or "")[:10], "pulled": (a.get("lastDownloaded") or "")[:10],
                     "by": a.get("uploader") or "", "ip": a.get("uploaderIp") or ""})

used_m, used_b = set(), set()                # 태그에서 닿는 매니페스트와 층
if DEEP:
    def walk(name, dg, t):
        if (name, dg) in used_m:
            return
        if (name, dg) not in manifests:
            t["missing"].append("manifest " + dg[:19]); return
        used_m.add((name, dg))
        ctype = manifests[(name, dg)].get("contentType", "")
        if ctype.startswith(S1):
            return                           # schema1 은 층 구조가 달라 계산하지 않는다
        m = json.loads(get(f"/repository/{REPO}/v2/{name}/manifests/{dg}", accept=ctype))
        for child in m.get("manifests", []):
            walk(name, child["digest"], t)
        for part in [m.get("config")] + m.get("layers", []) if "layers" in m else []:
            if not part or "foreign" in part.get("mediaType", ""):
                continue
            d = part["digest"]
            if d in blobs:
                used_b.add(d); t["blobs"].add(d)
            else:
                t["missing"].append("layer " + d[:19])
    for t in tags:
        t["missing"], t["blobs"] = [], set()
        if not t["type"].startswith(S1):     # schema1 은 태그 체크섬과 digest 가 달라 따라갈 수 없다
            walk(t["name"], t["digest"], t)

print(f"# {REPO}: 태그 {len(tags)}개, digest 매니페스트 {len(manifests)}개, 층·config {len(blobs)}개 {mb(sum(blobs.values()))}")
print("이름\t태그\t올린날\t올린계정\t올린IP\t마지막받은날\t크기\t표시")
rows = []
for t in sorted(tags, key=lambda x: (x["name"], x["tag"])):
    flags = []
    if t["type"].startswith(S1):
        flags.append("SCHEMA1(containerd 2.x 가 거부)")
    if DEEP and t["missing"]:
        flags.append("BROKEN(" + ", ".join(t["missing"][:2]) + ")")
    if t["never"] and (t["age"] or 0) >= DAYS:
        flags.append(f"한번도 안 받음")
    elif not t["never"] and t["idle"] >= DAYS:
        flags.append(f"{DAYS}일 넘게 안 받음")
    if t["type"] in INDEX:
        flags.append("멀티아키")
    size = mb(sum(blobs[d] for d in t["blobs"])) if DEEP and not t["type"].startswith(S1) else "-"
    row = [t["name"], t["tag"], t["pushed"], t["by"], t["ip"], t["pulled"] or "없음", size, " ".join(flags)]
    rows.append(row)
    print("\t".join(row))

print("\n# 이미지 이름별 요약")
print("이름\t태그수\t최근올린날\t최근받은날\t올린계정\t합계크기(겹치는 층은 한 번)")
by_name = {}
for t in tags:
    by_name.setdefault(t["name"], []).append(t)
for name, ts in sorted(by_name.items()):
    u = set().union(*[t.get("blobs", set()) for t in ts])
    print("\t".join([name, str(len(ts)), max(t["pushed"] for t in ts), max(t["pulled"] for t in ts) or "없음",
                     ",".join(sorted({t["by"] for t in ts if t["by"]})), mb(sum(blobs[d] for d in u)) if DEEP else "-"]))
if CSV:
    with open(CSV, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(["이름", "태그", "올린날", "올린계정", "올린IP", "마지막받은날", "크기", "표시", "처리(이관/삭제/유지)", "담당자"])
        w.writerows(r + ["", ""] for r in rows)

if DEEP:
    orphan_m = [k for k in manifests if k not in used_m and not manifests[k].get("contentType", "").startswith(S1)]
    orphan_b = [d for d in blobs if d not in used_b]
    print(f"\n# 태그에서 닿지 않는 것 (Docker GC 태스크가 지울 대상)")
    print(f"매니페스트 {len(orphan_m)}개, 층·config {len(orphan_b)}개 {mb(sum(blobs[d] for d in orphan_b))}")
    print("# schema1 태그의 층은 계산에서 빠져 위 수치에 고아로 섞일 수 있다.")
