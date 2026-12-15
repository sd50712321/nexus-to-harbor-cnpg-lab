#!/usr/bin/env python3
"""커널에 남아 있는 BPF 프로그램·맵·링크를 센다 (읽기 전용, bpftool 이 없는 노드용).

    sudo python3 bpf-ls.py            # 요약
    sudo python3 bpf-ls.py cilium     # cilium 것으로 보이는 이름만 한 줄씩 (없으면 출력 없음)

bpf(2) 의 *_GET_NEXT_ID / *_GET_FD_BY_ID / OBJ_GET_INFO_BY_FD 만 쓴다. x86-64 전용 (syscall 321).
"""
import ctypes, os, struct, sys, collections

libc = ctypes.CDLL(None, use_errno=True)
SYS_BPF = 321
PROG_NEXT, MAP_NEXT, PROG_FD, MAP_FD, INFO, LINK_FD, LINK_NEXT = 11, 12, 13, 14, 15, 30, 31
LINK_TYPES = {1: "raw_tp", 2: "tracing", 3: "cgroup", 4: "iter", 5: "netns", 6: "xdp", 7: "perf_event",
              8: "kprobe_multi", 9: "struct_ops", 10: "netfilter", 11: "tcx", 12: "uprobe_multi", 13: "netkit"}


def bpf(cmd, attr):
    buf = ctypes.create_string_buffer(attr, 128)
    r = libc.syscall(SYS_BPF, cmd, buf, 128)
    return r, buf.raw


def ids(next_cmd):
    cur = 0
    while True:
        r, out = bpf(next_cmd, struct.pack("III", cur, 0, 0))
        if r != 0:
            return
        cur = struct.unpack_from("I", out, 4)[0]
        yield cur


def info(fd_cmd, obj_id, size=256):
    fd, _ = bpf(fd_cmd, struct.pack("III", obj_id, 0, 0))
    if fd < 0:
        return None
    ib = ctypes.create_string_buffer(size)
    r, _ = bpf(INFO, struct.pack("IIQ", fd, size, ctypes.addressof(ib)))
    os.close(fd)
    return ib.raw if r == 0 else None


def cstr(b):
    return b.split(b"\0", 1)[0].decode(errors="replace")


progs = [cstr(i[64:80]) for i in (info(PROG_FD, x) for x in ids(PROG_NEXT)) if i]
maps = [cstr(i[24:40]) for i in (info(MAP_FD, x) for x in ids(MAP_NEXT)) if i]
links = [LINK_TYPES.get(struct.unpack_from("I", i, 0)[0], "?") for i in (info(LINK_FD, x) for x in ids(LINK_NEXT)) if i]

CIL = ("cil_", "tail_", "handle_", "cilium_", "__send_drop")
cil_progs = [p for p in progs if p.startswith(CIL)]
cil_maps = [m for m in maps if m.startswith("cilium_")]

if len(sys.argv) > 1 and sys.argv[1] == "cilium":
    for name, n in collections.Counter(cil_progs).most_common(5):
        print(f"prog {name} x{n}")
    for name, n in collections.Counter(cil_maps).most_common(5):
        print(f"map {name} x{n}")
    sys.exit()

print(f"프로그램 {len(progs)}개 (cilium 이름 {len(cil_progs)}), 맵 {len(maps)}개 (cilium 이름 {len(cil_maps)}), 링크 {len(links)}개")
print("링크 종류:", dict(collections.Counter(links)))
print("cilium 프로그램:", dict(collections.Counter(cil_progs).most_common(12)))
print("그 밖의 프로그램:", dict(collections.Counter(p for p in progs if p not in cil_progs).most_common(12)))
