from pathlib import Path
import shutil
import tempfile
import unittest
from save_tail import END, IRQ, KEY, SHOWN, START, attach, host_requests, parse, phases, prepare, summarize

ROOT = Path(__file__).resolve().parents[1]
F2 = 1 << 48 | 60 << 32 | 1

def serial(kinds=(1, 4, 1, 4, 1), saves=2, irq=True):
    rows, tick = [], 0
    def add(kind, detail):
        nonlocal tick
        tick += 100; rows.append((kind, detail, tick))
    add(START, 5); add(IRQ, 0); add(END, 1) # mount: not a save
    for frame in range(saves):
        add(KEY, F2)
        for k in kinds:
            add(START, k << 32 | 9)
            if irq: add(IRQ, 0)
            add(END, 1)
        add(SHOWN, frame+2)
        add(KEY, F2-1) # key up
    return b"TIMER: frequency=1000000 Hz\n"+b"".join(b"NB SAVE %d %d %d\n" % r for r in rows)+b"NB SAVE END %d\n" % len(rows)

def trace(requests):
    out, now = [], 1_000_000
    for kind in requests:
        for event in (("virtio_blk_handle_write",) if kind == "w" else ())+("thread_pool_submit", "thread_pool_complete", "virtio_blk_req_complete"):
            now += 10; out.append(f"7@{now//1_000_000}.{now%1_000_000:06d}:{event} x")
    return "\n".join(out)+"\n"

class Save(unittest.TestCase):
    def test_phases_add_up(self):
        saves = parse(serial())
        attach(saves, trace("w"+"wfwfw"*2), 1)
        self.assertEqual([len(s["requests"]) for s in saves], [5, 5])
        for save in saves:
            p = phases(save)
            self.assertEqual(p["disk"], 5*200)
            self.assertEqual(p["host"], 3*30+2*20) # a flush is not announced when taken
            self.assertAlmostEqual(p["total"], p["disk"]+p["repaint"]+p["other"])
            self.assertAlmostEqual(p["disk"], p["read"]+p["write"]+p["flush"])
        report = summarize(saves)
        self.assertEqual((report["requests"], len(report["phases"]["total"]["samples"])), ({"5": 2}, 2))
    def test_rejects(self):
        good = serial()
        for bad in (good.replace(b"NB SAVE END", b"NB SAVE FIN"), good.replace(b"END 3", b"END 4"), serial(saves=0),
                    serial(kinds=(1, 4, 1)), serial(kinds=(1, 4, 4)), serial(irq=False)):
            with self.assertRaises(ValueError): parse(bad)
        with self.assertRaises(ValueError): host_requests("7@1.000001:virtio_blk_req_complete x\n")
    def test_anchors_follow_production(self):
        with tempfile.TemporaryDirectory() as tmp:
            shutil.copytree(ROOT/"src", Path(tmp)/"src")
            prepare(Path(tmp))

if __name__ == "__main__": unittest.main()
