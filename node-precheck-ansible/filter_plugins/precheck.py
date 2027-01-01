"""사전 점검 결과를 다루는 필터.

precheck_select : 항목 목록에서 precheck_only 로 고른 것만 남긴다.
precheck_script / precheck_parse: 항목 전부를 접속 한 번으로 읽는 스크립트를 만들고, 그 출력을 푼다.
precheck_records: 수집 결과(shell 의 loop 결과)를 판정이 붙은 레코드로 바꾼다.
precheck_cross  : 같은 그룹 노드끼리 값이 같은지 비교한다 (대칭성).
precheck_sysctl_items / precheck_sysctl_expect: sysctl 키 목록과 node_sysctl 을 항목과 기대값으로 바꾼다.
precheck_csv_long / precheck_csv_wide: 보고서용 CSV 문자열을 만든다.

판정 규칙(precheck_expect 의 값)은 연산자 하나짜리 사전이다.
  {eq: "x"} {ne: "x"} {ge: 4} {le: 80} {in: [a, b]} {regex: "^6\\."}
  {all_eq: "x"} {all_ge: 1} {all_le: 80}   # "이름=값 이름=값" 꼴의 값마다 적용
"""
import base64
import csv
import io
import re
import shlex


def _num(v):
    m = re.search(r"-?\d+(\.\d+)?", str(v))
    if not m:
        raise ValueError(v)
    return float(m.group(0))


def _tokens(actual):
    out = []
    for t in str(actual).split():
        out.append(t.split("=", 1)[1] if "=" in t else t)
    return out


def judge(actual, rule):
    op, want = next(iter(rule.items()))
    try:
        if op == "eq":
            return str(actual) == str(want)
        if op == "ne":
            return str(actual) != str(want)
        if op == "ge":
            return _num(actual) >= float(want)
        if op == "le":
            return _num(actual) <= float(want)
        if op == "in":
            return str(actual) in [str(w) for w in want]
        if op == "regex":
            return re.search(str(want), str(actual)) is not None
        if op.startswith("all_"):
            toks = _tokens(actual)
            return bool(toks) and all(judge(t, {op[4:]: want}) for t in toks)
    except ValueError:
        return False
    raise ValueError("모르는 연산자: %s" % op)


def precheck_select(items, only=None):
    if not only:
        return items
    return [i for i in items if any(i["id"] == o or i["id"].startswith(o + ".") for o in only)]


def _text(v):
    if v is None:
        return ""
    if isinstance(v, (list, tuple)):
        return ",".join(str(x) for x in v)
    return " ".join(str(v).split())


def precheck_script(items, timeout=30):
    """cmd 항목 전부를 한 번의 접속으로 읽는 스크립트. 한 줄에 "id<TAB>rc<TAB>base64(출력)"."""
    lines = ["export LC_ALL=C"]
    for i in items:
        if "cmd" not in i:
            continue
        lines.append("o=$(timeout %d bash -c %s 2>/dev/null); r=$?; printf '%%s\\t%%s\\t%%s\\n' %s \"$r\" \"$(printf %%s \"$o\" | base64 -w0)\""
                     % (int(timeout), shlex.quote(i["cmd"]), shlex.quote(i["id"])))
    return "\n".join(lines) + "\n"


def precheck_parse(raw, items):
    """읽은 것을 항목 순서대로 {item, rc, stdout} 로 맞춘다.
    raw: 묶음 방식의 stdout(글자) 이거나 항목별 방식의 loop 결과(목록).
    value 항목은 접속 없이 이미 값이 들어 있다 (facts 에서 왔다). 빈 값이면 NA."""
    got = {}
    if isinstance(raw, str):
        for line in raw.splitlines():
            f = line.split("\t")
            if len(f) == 3:
                got[f[0]] = (int(f[1]), base64.b64decode(f[2]).decode("utf-8", "replace"))
    else:
        for r in raw or []:
            if isinstance(r.get("item"), dict):
                got[r["item"]["id"]] = (r.get("rc", 1), r.get("stdout") or "")
    out = []
    for i in items:
        if "value" in i:
            v = _text(i["value"])
            out.append({"item": i, "rc": 0 if v else 1, "stdout": v})
        else:
            rc, so = got.get(i["id"], (1, ""))
            out.append({"item": i, "rc": rc, "stdout": so})
    return out


def precheck_records(results, expect, category):
    expect = expect or {}
    out = []
    for r in results:
        item = r.get("item", {})
        actual = " ".join((r.get("stdout") or "").split())
        rule = expect.get(item["id"])
        if r.get("rc", 1) != 0 and not actual:
            status = "NA"            # 명령이 없거나 대상이 없어 값을 못 읽음
        elif rule is None:
            status = "INFO"          # 기대값이 없어 기록만
        else:
            status = "PASS" if judge(actual, rule) else "FAIL"
        out.append({
            "id": item["id"], "name": item.get("name", item["id"]), "category": category,
            "kind": item.get("kind", ""), "source": "fact" if "value" in item else "cmd", "actual": actual,
            "expected": "" if rule is None else "%s %s" % next(iter(rule.items())),
            "status": status, "tested": item.get("tested", ""), "sym": bool(item.get("sym")),
        })
    return out


def precheck_cross(all_results, host_group):
    """all_results: {호스트: [레코드]}, host_group: {호스트: 그룹명}. 목록에서 sym: true 인 항목을 비교한다."""
    out = []
    ids = []
    for rs in all_results.values():
        for r in rs:
            if r.get("sym") and r["id"] not in ids:
                ids.append(r["id"])
    for gid in sorted(set(host_group.values())):
        hosts = [h for h in all_results if host_group.get(h) == gid]
        if len(hosts) < 2:
            continue
        for i in ids:
            vals = {}
            for h in hosts:
                for r in all_results[h]:
                    if r["id"] == i and r["status"] != "NA":
                        vals.setdefault(r["actual"], []).append(h)
            if not vals:
                continue
            same = len(vals) == 1
            out.append({
                "id": "sym." + i, "name": "대칭성 " + i, "category": "cross", "kind": "D",
                "actual": "같음" if same else " / ".join("%s: %s" % (v, ",".join(hs)) for v, hs in vals.items()),
                "expected": "그룹 안에서 같음", "status": "PASS" if same else "FAIL", "tested": "",
                "host": "(" + gid + ")",
            })
    return out


COLS = ["host", "category", "id", "name", "kind", "source", "status", "expected", "actual"]


def precheck_csv_long(all_results, cross=None):
    buf = io.StringIO()
    w = csv.writer(buf)
    w.writerow(COLS)
    for h in sorted(all_results):
        for r in all_results[h]:
            w.writerow([h] + [r.get(c, "") for c in COLS[1:]])
    for r in cross or []:
        w.writerow([r.get(c, "") for c in COLS])
    return buf.getvalue()


def precheck_csv_wide(all_results):
    """노드 한 대가 한 줄, 항목 하나가 한 열."""
    ids = []
    for h in sorted(all_results):
        for r in all_results[h]:
            if r["id"] not in ids:
                ids.append(r["id"])
    buf = io.StringIO()
    w = csv.writer(buf)
    w.writerow(["host"] + ids)
    for h in sorted(all_results):
        row = {r["id"]: (r["actual"] if r["status"] != "FAIL" else "FAIL: " + r["actual"]) for r in all_results[h]}
        w.writerow([h] + [row.get(i, "") for i in ids])
    return buf.getvalue()


def precheck_sysctl_items(keys):
    return [{"id": "os.sysctl." + k, "name": k, "kind": "B", "cmd": "sysctl -n " + k} for k in keys]


def precheck_sysctl_expect(node_sysctl):
    return {"os.sysctl." + k: {"eq": " ".join(str(v).split())} for k, v in (node_sysctl or {}).items()}


def precheck_fail_lines(all_results, cross=None):
    out = []
    for h in sorted(all_results):
        if not all_results[h]:
            out.append("%s 결과 없음 (접속 실패이거나 중간에 멈춤)" % h)
        out += ["%s %s 기대[%s] 실제[%s]" % (h, r["id"], r["expected"], r["actual"]) for r in all_results[h] if r["status"] == "FAIL"]
    out += ["%s %s %s" % (r["host"], r["id"], r["actual"]) for r in cross or [] if r["status"] == "FAIL"]
    return out


class FilterModule(object):
    def filters(self):
        return {
            "precheck_select": precheck_select, "precheck_script": precheck_script, "precheck_parse": precheck_parse, "precheck_records": precheck_records,
            "precheck_cross": precheck_cross, "precheck_csv_long": precheck_csv_long,
            "precheck_csv_wide": precheck_csv_wide, "precheck_fail_lines": precheck_fail_lines,
            "precheck_sysctl_items": precheck_sysctl_items, "precheck_sysctl_expect": precheck_sysctl_expect,
        }
