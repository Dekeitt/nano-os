"""Where the time of a save goes, one sample per save: guest marks for the key,
every disk request (start, IRQ, end) and the repaint, matched with the QEMU trace of
what the host did meanwhile. Disposable source copy and disposable disk images only."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import platform
import re
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from instrument_kernel import patch
from nanobench import distribution

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tests"))
from desktop_smoke import key
from make_fat16 import make, saved_note
from persistent_smoke import command, FULL_NOTE, NEW_NOTE

KEY, START, IRQ, END, SHOWN = range(1, 6)
MARKS = 8192
KINDS = {0: "read", 1: "write", 4: "flush"}
NOTES = {"short": NEW_NOTE, "full": FULL_NOTE[:-1]+b"X"} # after typing the X
CONDITIONS = ("disk", "fresh-image", "tmpfs", "fsync-load", "cpu-load", "both-loads", "iops-100")
EVENTS = ("virtio_blk_handle_read", "virtio_blk_handle_write", "thread_pool_submit", "thread_pool_complete", "virtio_blk_req_complete")
MARK_SOURCE = f'''//! Disposable benchmark marks: no serial output until the desktop has closed.
const cpu = @import("arch/aarch64/cpu.zig");
const uart = @import("drivers/pl011.zig");
var rows: [{MARKS}][3]u64 = undefined;
var count: usize = 0;
pub fn mark(kind: u64, detail: u64) void {{
    const now = cpu.nano_timer_counter();
    if (count < rows.len) rows[count] = .{{ kind, detail, now }};
    count += 1;
}}
pub fn report() void {{
    if (count > rows.len) return uart.write("NB SAVE OVERFLOW\\n");
    for (rows[0..count]) |r| uart.print("NB SAVE % % %\\n", .{{ r[0], r[1], r[2] }});
    uart.print("NB SAVE END %\\n", .{{count}});
}}
'''


def prepare(root):
    """Disposable copy of the persistent desktop, built with the production options."""
    (root/"src/save_marks.zig").write_text(MARK_SOURCE)
    block = "src/drivers/virtio_block.zig"
    patch(root, block, "const uart = @import(\"pl011.zig\");", "const uart = @import(\"pl011.zig\");\nconst marks = @import(\"../save_marks.zig\");")
    anchor = "        if (!options.block_timeout_probe) b.write(0x50, 0);\n"
    patch(root, block, anchor, f"        marks.mark({START}, @as(u64, kind) << 32 | lba);\n"+anchor)
    anchor = "        if (options.block_benchmark) {\n            const elapsed = cpu.nano_timer_counter() -% measured_start;"
    patch(root, block, anchor, f"        marks.mark({END}, sectors);\n"+anchor)
    anchor = "            const status = mmio(route.base,0x60).* & 3;\n            if (status != 0) mmio(route.base,0x64).* = status;\n            const d = stats();"
    patch(root, "src/drivers/virtio_irq.zig", anchor, f'            if (comptime label[0] == \'B\') @import("../save_marks.zig").mark({IRQ}, 0);\n'+anchor)
    apps = "src/graphics/apps_runtime.zig"
    anchor = "            slots[0].frame.gpr[0] = try events.waitEvent(keyboard,mouse,&prefer_mouse);\n"
    patch(root, apps, anchor, anchor+f'            @import("../save_marks.zig").mark({KEY}, slots[0].frame.gpr[0]);\n')
    anchor = "    if (options.input_benchmark) events.presented();\n    frame_num += 1;\n"
    patch(root, apps, anchor, anchor+f'    @import("../save_marks.zig").mark({SHOWN}, frame_num);\n')
    anchor = "    uart.write(if (rejected_mount) \"NANO_PERSIST_REJECT_OK\\n\" else \"NANO_PERSIST_OK\\n\");\n"
    patch(root, "src/graphics/desktop.zig", anchor, '    @import("../save_marks.zig").report();\n'+anchor)


def parse(serial):
    """One dict per save, from the F2 key to the frame that says it is saved."""
    hz = int(re.search(rb"TIMER: frequency=(\d+) Hz", serial)[1])
    rows = [tuple(map(int, m)) for m in re.findall(rb"^NB SAVE (\d+) (\d+) (\d+)\r?$", serial, re.M)]
    end = re.search(rb"^NB SAVE END (\d+)\r?$", serial, re.M)
    if not hz or end is None or int(end[1]) != len(rows) or any(a[2] > b[2] for a, b in zip(rows, rows[1:])):
        raise ValueError("incomplete save marks")
    saves, current, request = [], None, None
    for kind, detail, tick in rows:
        us = tick*1e6/hz
        if kind == KEY:
            # Linux key code 59+n is Fn; bit 0 is "pressed".
            if detail == (1 << 48) | (60 << 32) | 1:
                current = dict(key=us, requests=[])
        elif current is None: continue
        elif kind == START:
            if request: raise ValueError("overlapping requests")
            request = dict(kind=KINDS[detail >> 32], lba=detail & 0xffffffff, start=us, irq=None)
        elif kind == IRQ and request: request["irq"] = us
        elif kind == END:
            request.update(end=us, sectors=detail); current["requests"].append(request); request = None
        elif kind == SHOWN:
            if request: raise ValueError("frame inside a request")
            current["shown"] = us; saves.append(current); current = None
    if not saves or current: raise ValueError("incomplete save")
    for save in saves:
        kinds = [r["kind"] for r in save["requests"]]
        if kinds.count("flush") != 2 or kinds[-1] != "write" or any(r["irq"] is None for r in save["requests"]):
            raise ValueError("not a committed save")
    return saves


def host_requests(trace):
    """Per VirtIO block request: when the host took it, ran it and completed it (us)."""
    line = re.compile(r"^\d+@(\d+)\.(\d+):(\w+) ?(.*)$", re.M)
    out, taken, submit, done = [], None, None, None
    for seconds, micros, event, _ in line.findall(trace):
        now = int(seconds)*1_000_000+int(micros)
        # A flush has no event of its own when taken; a throttled request waits before submit.
        if event.startswith("virtio_blk_handle"): taken = now
        elif event == "thread_pool_submit": submit, done = now, None
        elif event == "thread_pool_complete": done = now
        elif event == "virtio_blk_req_complete":
            if submit is None or done is None: raise ValueError("request without host work")
            out.append(dict(taken=submit if taken is None else taken, submit=submit, done=done, complete=now)); taken = submit = None
    return out


def attach(saves, trace, first):
    """Host requests follow the same order as the guest's; skip those of the mount."""
    host = iter(host_requests(trace)[first:])
    for save in saves:
        for request in save["requests"]:
            h = next(host)
            request.update(host=h["complete"]-h["taken"], worker=h["done"]-h["submit"])


@contextlib.contextmanager
def load(kind, where):
    procs = []
    writer = "import os,sys\nf=os.open(sys.argv[1],os.O_CREAT|os.O_RDWR,0o600)\nwhile True:\n os.pwrite(f,b'x'*4194304,0);os.fsync(f)"
    codes = [writer]*(2*(kind in ("fsync-load", "both-loads")))+["while True: pass"]*(os.cpu_count()*(kind in ("cpu-load", "both-loads")))
    try:
        for i, code in enumerate(codes):
            procs.append(subprocess.Popen([sys.executable, "-c", code, str(Path(where)/f"load{i}")]))
        if codes: time.sleep(.3)
        yield
    finally:
        for p in procs: p.kill(); p.wait()


def session(kernel, note, condition, count, logfile):
    base = "/dev/shm" if condition == "tmpfs" else None
    with tempfile.TemporaryDirectory(prefix="nano-save-", dir=base) as tmp, load(condition, tmp):
        tmp = Path(tmp); image = tmp/"disk.img"; make(image)
        if note == "full": image.write_bytes(saved_note(image.read_bytes(), FULL_NOTE))
        before = image.read_bytes()
        # "fresh-image" leaves the new file dirty: the first FLUSH then writes all of it.
        if condition != "fresh-image":
            with image.open("rb") as f: os.fsync(f.fileno())
            fd = os.open(tmp, os.O_RDONLY); os.fsync(fd); os.close(fd)
        cmd = command(kernel, 32, image, qmp=tmp/"qmp", iops=100 if condition == "iops-100" else 0)
        for event in EVENTS: cmd += ["-trace", event]
        cmd += ["-msg", "timestamp=on", "-D", str(tmp/"trace")]
        serial = bytearray()
        proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0)
        def until(pattern):
            deadline = time.monotonic()+30
            while not re.search(pattern, serial[-400:] if pattern.startswith(b"APPS: frame") else serial):
                if time.monotonic() > deadline: raise RuntimeError(f"timeout: {pattern!r}")
                if select.select([proc.stdout], [], [], .1)[0]:
                    data = os.read(proc.stdout.fileno(), 65536)
                    if not data: raise RuntimeError("QEMU ended")
                    serial.extend(data)
                    if b"BOOT ERROR" in serial or b"FATAL EXCEPTION" in serial: raise RuntimeError("kernel error")
        try:
            until(rb"APPS: frame=1 rect=.*\n")
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(20); sock.connect(str(tmp/"qmp"))
                with sock.makefile("rwb") as stream:
                    def execute(name, args=None):
                        stream.write(json.dumps(dict(execute=name, arguments=args or {})).encode()+b"\n"); stream.flush()
                        while True:
                            reply = json.loads(stream.readline())
                            if "error" in reply: raise RuntimeError(reply)
                            if "return" in reply: return
                    def press(name):
                        for down in (True, False): execute("input-send-event", {"events": key(name, down)})
                    stream.readline(); execute("qmp_capabilities")
                    frame = 1
                    for _ in range(count):
                        for name in ("backspace", "x", "f2"):
                            press(name); frame += 1
                            until(rb"APPS: frame=%d rect=.*\n" % frame)
                    press("esc")
            until(rb"NANO_PERSIST_TIMER_OK")
        finally:
            proc.kill(); proc.wait()
            logfile.write_bytes(bytes(serial))
        trace = (tmp/"trace").read_text()
        logfile.with_suffix(".trace").write_text(trace)
        # Every save moves the note to free clusters: replay them all.
        wanted = before
        for _ in range(count): wanted = saved_note(wanted, NOTES[note])
        if image.read_bytes() != wanted: raise RuntimeError("wrong disk after saving")
        saves = parse(bytes(serial))
        if len(saves) != count: raise ValueError("lost save")
        total = sum(len(s["requests"]) for s in saves)
        attach(saves, trace, len(host_requests(trace))-total)
        return saves


def phases(save):
    r = save["requests"]
    took = lambda kinds: sum(x["end"]-x["start"] for x in r if x["kind"] in kinds)
    disk = took(KINDS.values())
    return dict(total=save["shown"]-save["key"], disk=disk, read=took(("read",)), write=took(("write",)), flush=took(("flush",)),
                host=sum(x["host"] for x in r), delivery=disk-sum(x["host"] for x in r),
                repaint=save["shown"]-r[-1]["end"], other=r[-1]["end"]-save["key"]-disk)


def summarize(saves):
    rows = [phases(s) for s in saves]
    worst = max(range(len(rows)), key=lambda i: rows[i]["total"])
    slow = max(saves[worst]["requests"], key=lambda x: x["end"]-x["start"])
    # Crossing into another FAT sector adds requests: count them, do not hide them.
    work = [len(s["requests"]) for s in saves]
    return dict(requests={str(n): work.count(n) for n in sorted(set(work))}, phases={k: distribution([r[k] for r in rows]) for k in rows[0]},
                worst=dict(save=worst, **rows[worst], slowest=dict(kind=slow["kind"], us=slow["end"]-slow["start"], host=slow["host"])))


def campaign(a):
    a.logs.mkdir(parents=True, exist_ok=True)
    runs = {(n, c): [] for n in a.notes for c in a.conditions}
    for i in range(a.rounds):
        order = list(runs) if i % 2 == 0 else list(runs)[::-1]
        for note, condition in order:
            runs[note, condition] += session(a.kernel, note, condition, a.saves, a.logs/f"{i}-{note}-{condition}.log")
    metrics = {f"{n}/{c}": summarize(s) for (n, c), s in runs.items()}
    a.output.write_text(json.dumps(dict(schema=1, workload="save-tail-v1", rounds=a.rounds, saves=a.saves,
        qemu=subprocess.check_output(["qemu-system-aarch64", "--version"], text=True).splitlines()[0],
        platform=dict(machine=platform.machine(), cpus=os.cpu_count(), disk=shutil.disk_usage(tempfile.gettempdir())._asdict()),
        metrics=metrics, samples={f"{n}/{c}": s for (n, c), s in runs.items()},
        limitations="Instrumented TCG image, not the production ELF. Guest marks are the architected counter; host times come from the QEMU trace, 1 us resolution. No outlier dropped; no physical disk or power-loss claim."),
        allow_nan=False)+"\n")
    for name, m in metrics.items():
        print("NB SAVE", name, f"n={len(m['phases']['total']['samples'])} peticiones={m['requests']}")
        for k, d in m["phases"].items():
            print(f"    {k:<9} p50={d['median']/1e3:.3f} p95={d['p95']/1e3:.3f} p99={d['p99']/1e3:.3f} max={d['max']/1e3:.3f} ms")
        w = m["worst"]; s = w["slowest"]
        print(f"    peor: {w['total']/1e3:.3f} ms, host {w['host']/1e3:.3f}, invitado {(w['other']+w['repaint'])/1e3:.3f}; petición más lenta {s['kind']} {s['us']/1e3:.3f} ms (host {s['host']/1e3:.3f})")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__); sub = p.add_subparsers(dest="action", required=True)
    t = sub.add_parser("prepare"); t.add_argument("archive", type=Path)
    c = sub.add_parser("campaign")
    for name in ("kernel", "logs", "output"): c.add_argument("--"+name, type=Path, required=True)
    c.add_argument("--rounds", type=int, default=2); c.add_argument("--saves", type=int, default=25)
    c.add_argument("--notes", nargs="+", choices=NOTES, default=list(NOTES))
    c.add_argument("--conditions", nargs="+", choices=CONDITIONS, default=CONDITIONS)
    a = p.parse_args()
    if a.action == "prepare": prepare(a.archive)
    elif a.rounds < 1 or not 1 <= a.saves <= 150: p.error("rounds >= 1, 1 <= saves <= 150")
    else: campaign(a)
