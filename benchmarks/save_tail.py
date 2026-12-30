"""Where the time of a desktop save goes, request by request, on the unmodified image.

QEMU stamps every event with the host clock. For each save the script splits the time
from the F2 key to the last GPU flush of "SAVED" into:

- read, write, flush: from QEMU looking at the queue to QEMU completing the request;
- irq: from that completion to the guest acknowledging its interrupt;
- guest: the rest, up to the last completion: the guest works and QEMU wakes up to look at
  the queue. QEMU has no trace point for the doorbell itself, so these two stay together;
- paint: from the guest noticing the last completion to the last GPU flush.

`runqueue` is how long QEMU's threads, added up, were ready while the host ran something
else. It overlaps the others: it is evidence about them, not one more part.

Conditions change one thing each: `memory` keeps the image in tmpfs, where the host's
fsync has nothing to wait for; `load` runs two busy processes per host CPU; `slow` limits
the disk to 100 requests per second."""
import argparse
import collections
import json
import os
from pathlib import Path
import platform
import select
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tests"))
from desktop_smoke import key
from make_fat16 import make, read_files, saved_note
from nanobench import distribution
from persistent_smoke import command

NOTES = {"short": b"LISTA DE LA COMPRA\nPAN", "full": b"".join(b"LINE %03d\n" % i for i in range(445))[:3999]}
FLUSHES = 2  # per save: before and after publishing. Reads and writes depend on where the note lands
CONDITIONS = ("normal", "memory", "load", "slow")
PARTS = ("read", "write", "flush", "irq", "guest", "paint")
IOPS = 100
TRACES = ("input_event_key_qcode", "virtio_mmio_write_offset", "virtio_queue_notify", "virtio_blk_handle_read",
          "virtio_blk_handle_write", "virtio_blk_req_complete", "virtio_gpu_cmd_res_flush")
ACKNOWLEDGE = "0x64"  # InterruptACK


def event(line):
    """'pid@seconds:name details' -> (seconds, name, details)."""
    stamp, text = line.split("@", 1)[1].split(":", 1)
    name, _, details = text.partition(" ")
    return float(stamp), name, details.split()


def kinds(events):
    """Completed requests. QEMU has no trace point for the start of a FLUSH: it is the rest."""
    out, kind = [], "flush"
    for _, name, _ in events:
        if name in ("virtio_blk_handle_read", "virtio_blk_handle_write"):
            kind = name.rsplit("_", 1)[1]
        elif name == "virtio_blk_req_complete":
            out.append(kind)
            kind = "flush"
    return out


def split(events):
    """One save, from its key to the last GPU flush. Times in ms."""
    start = next(t for t, name, _ in events if name == "input_event_key_qcode")
    parts = dict.fromkeys(PARTS, 0.0)
    order = iter(kinds(events))
    requests = []
    free, waiting = start, False  # QEMU owns nothing since `free`; `waiting` for the guest to notice
    notices = []  # (time, device): the keyboard and the GPU notify too
    sector = last_flush = None
    for t, name, d in events:
        if name == "virtio_mmio_write_offset" and waiting and d[2] == ACKNOWLEDGE:
            parts["irq"] += t - free
            free, waiting = t, False
        elif name == "virtio_queue_notify":
            notices.append((t, d[1]))
        elif name in ("virtio_blk_handle_read", "virtio_blk_handle_write"):
            sector = int(d[d.index("sector")+1])
        elif name == "virtio_blk_req_complete":
            if d[-1] != "0":
                raise ValueError("request failed")
            kind = next(order)
            notified = next((n for n, device in notices if device == d[1] and n >= free), None)
            if waiting or notified is None:
                raise ValueError("request without its notification")
            parts["guest"] += notified - free
            parts[kind] += t - notified
            requests.append(dict(kind=kind, sector=sector, since_ms=(notified-free)*1e3, device_ms=(t-notified)*1e3))
            free, waiting, sector = t, True, None
        elif name == "virtio_gpu_cmd_res_flush":
            last_flush = t
    if kinds(events).count("flush") != FLUSHES or last_flush is None or last_flush < free:
        raise ValueError(f"incomplete save: {kinds(events)}")
    parts["paint"] = last_flush - free
    total = last_flush - start
    if abs(sum(parts.values()) - total) > 1e-6:
        raise ValueError("the parts do not add up")
    return dict(total_ms=total*1e3, parts={k: v*1e3 for k, v in parts.items()}, requests=requests)


class Desktop:
    def __init__(self, kernel, work, note, iops):
        self.image = work/"disk.img"
        make(self.image)
        self.image.write_bytes(saved_note(self.image.read_bytes(), note))
        path = work/"trace"
        path.touch()
        args = command(kernel, 32, self.image, qmp=work/"qmp", iops=iops, log=False)
        args += ["-S", "-msg", "timestamp=on", "-D", str(path)] + [a for t in TRACES for a in ("-trace", t)]
        self.process = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.trace, self.rest = path.open(), ""
        self.socket = socket.socket(socket.AF_UNIX)
        for _ in range(500):
            try:
                self.socket.connect(str(work/"qmp"))
                break
            except OSError:
                if self.process.poll() is not None:
                    raise RuntimeError(self.process.stderr.read().decode())
                time.sleep(.01)
        self.file = self.socket.makefile("rwb")
        self.file.readline()
        self.qmp("qmp_capabilities")
        self.qmp("cont")

    def qmp(self, name, **arguments):
        self.file.write(json.dumps(dict(execute=name, arguments=arguments)).encode()+b"\n")
        self.file.flush()
        while True:
            reply = json.loads(self.file.readline())
            if "error" in reply:
                raise RuntimeError(reply["error"])
            if "return" in reply:
                return reply["return"]

    def events(self):
        self.rest += self.trace.read()
        *whole, self.rest = self.rest.split("\n")
        return [event(line) for line in whole if "@" in line]

    def until(self, done, quiet, timeout=20):
        """Events until `done(events)` holds and the GPU has been silent for `quiet` seconds."""
        seen, last, begin = [], time.monotonic(), time.monotonic()
        while True:
            new, now = self.events(), time.monotonic()
            if new:
                seen += new
                last = now
            if now-last > quiet and done(seen):
                return seen
            if now-begin > timeout:
                raise RuntimeError(f"no answer: {seen[-5:]}")
            time.sleep(.002)

    def waited(self):
        """Nanoseconds each QEMU thread has spent ready but not running."""
        out = {}
        for task in Path(f"/proc/{self.process.pid}/task").iterdir():
            try:
                out[task.name] = int((task/"schedstat").read_text().split()[1])
            except (FileNotFoundError, ProcessLookupError):
                pass  # a worker of QEMU's pool that has just ended
        return out

    def press(self, name, done, quiet):
        self.qmp("input-send-event", events=key(name, True))
        self.qmp("input-send-event", events=key(name, False))
        return self.until(done, quiet)

    def stop(self):
        self.process.kill()
        self.process.wait()
        self.process.stderr.close()
        self.trace.close()
        self.file.close()
        self.socket.close()


def drawn(events):
    return any(name == "virtio_gpu_cmd_res_flush" for _, name, _ in events)


def saves(kernel, note, condition, count, directory):
    quiet = .1 if condition == "load" else .03
    with tempfile.TemporaryDirectory(prefix="nano-save-", dir=directory) as tmp:
        vm = Desktop(kernel, Path(tmp), NOTES[note], IOPS if condition == "slow" else 0)
        try:
            vm.until(drawn, .3)
            rows = []
            for i in range(count):
                # Alternate typing and deleting: the note never changes size class.
                vm.press("backspace" if i % 2 else "x", drawn, quiet)
                before = vm.waited()
                def finished(events):
                    done = [t for t, name, _ in events if name == "virtio_blk_req_complete"]
                    return kinds(events).count("flush") >= FLUSHES and any(t > done[-1] for t, name, _ in events if name == "virtio_gpu_cmd_res_flush")
                row = split(vm.press("f2", finished, quiet))
                row["runqueue_ms"] = sum(t-before.get(task, 0) for task, t in vm.waited().items())/1e6
                rows.append(row)
            wanted = NOTES[note]+(b"X" if count % 2 else b"")
            if wanted != read_files(vm.image.read_bytes())["NOTE    TXT"]:
                raise ValueError("the last save is not on the disk")
            return rows
        finally:
            vm.stop()


def summary(rows):
    out = dict(total=distribution([r["total_ms"] for r in rows]), runqueue=distribution([r["runqueue_ms"] for r in rows]))
    for part in PARTS:
        out[part] = distribution([r["parts"][part] for r in rows])
    slow = sorted(rows, key=lambda r: -r["total_ms"])[:max(1, len(rows)//20)]
    base = {k: out[k]["median"] for k in PARTS}
    excess = {k: sum(r["parts"][k]-base[k] for r in slow)/len(slow) for k in PARTS}
    for d in out.values():
        del d["samples"]
    operations = collections.Counter("+".join(str(sum(q["kind"] == k for q in r["requests"])) for k in ("read", "write", "flush")) for r in rows)
    # What the slowest 5% spend beyond the median of each part.
    return dict(n=len(rows), operations=dict(operations), **out, slowest_5pct_excess_ms=excess)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--kernel", required=True, type=Path)
    p.add_argument("--output", required=True, type=Path)
    p.add_argument("--conditions", nargs="+", choices=CONDITIONS, default=CONDITIONS)
    p.add_argument("--notes", nargs="+", choices=NOTES, default=list(NOTES))
    p.add_argument("--rounds", type=int, default=4)
    p.add_argument("--saves", type=int, default=50, help="saves per machine")
    a = p.parse_args()
    cells = {(c, n): [] for c in a.conditions for n in a.notes}
    for i in range(a.rounds):
        for condition, note in list(cells)[::-1 if i % 2 else 1]:
            burners = []
            try:
                if condition == "load":
                    burners = [subprocess.Popen([sys.executable, "-c", "while True: pass"]) for _ in range(2*os.cpu_count())]
                rows = saves(a.kernel, note, condition, a.saves, "/dev/shm" if condition == "memory" else None)
            finally:
                for b in burners:
                    b.kill()
                    b.wait()
            cells[condition, note] += [dict(round=i, **r) for r in rows]
    host = dict(machine=platform.machine(), cpus=os.cpu_count(),
                qemu=subprocess.check_output(["qemu-system-aarch64", "--version"], text=True).splitlines()[0])
    report = dict(schema=1, workload="desktop-save-r1", host=host, rounds=a.rounds, saves=a.saves, iops_slow=IOPS,
                  summary={f"{c}/{n}": summary(rows) for (c, n), rows in cells.items()},
                  raw={f"{c}/{n}": rows for (c, n), rows in cells.items()},
                  limitations="QEMU TCG, host clock, traces enabled; no sample dropped. Host file system, not a real disk.")
    a.output.write_text(json.dumps(report, allow_nan=False)+"\n")
    print("| condition/note | n | p50 | P95 | P99 | max | "+" | ".join(PARTS)+" | runqueue p50/max | operations |")
    print("|---|"+"---:|"*(7+len(PARTS)))
    for name, s in report["summary"].items():
        t = s["total"]
        print(f"| {name} | {s['n']} | {t['median']:.2f} | {t['p95']:.2f} | {t['p99']:.2f} | {t['max']:.2f} | "
              + " | ".join(f"{s[k]['median']:.2f} ({s['slowest_5pct_excess_ms'][k]:+.2f})" for k in PARTS)
              + f" | {s['runqueue']['median']:.2f}/{s['runqueue']['max']:.2f} | {s['operations']}")


if __name__ == "__main__":
    main()
