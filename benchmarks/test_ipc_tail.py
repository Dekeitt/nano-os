import tempfile
import unittest
from pathlib import Path

from instrument_kernel import instrument
from ipc_diagnostic import prepare as prepare_ab
from ipc_tail import COUNT, WARMUP, parse, prepare, summarize
from ipc_phase import prepare as prepare_phase
from ipc_irq_fast import FAST, prepare as prepare_fast

ROOT = Path(__file__).resolve().parents[1]

def fixture():
    """Near samples take the IRQ 10 us in, lose 5 us to it and 3 us to late delivery."""
    raw = "NB PHASE FREQ 1000000\n"
    clock = 1000
    for size in (8, 64):
        for i in range(COUNT*2):
            start, near = clock, i % 2
            irq, back, end = (start+10, start+15, start+45) if near else (start-20, start-15, start+40)
            raw += f"NB PHASE RTT {size} {i} {start} {end} {start+7 if near else start+90000} {irq} {back} {end+1}\n"
            clock = end+100
    return (raw+"NB PHASE DONE\n").encode()

class Tail(unittest.TestCase):
    def test_split(self):
        rows = parse(fixture())["rows"]
        self.assertEqual(len(rows), COUNT*4)
        d = summarize([parse(fixture())])["64"]
        self.assertEqual(len(d["all"]["samples"]), 2*(COUNT-WARMUP))
        self.assertEqual([d[k]["median"] for k in ("clean", "interrupted", "late", "preempt", "rest")], [40, 45, 3, 5, 40])
        self.assertEqual((d["above_p95"], d["above_p95_interrupted"]), (COUNT-WARMUP, COUNT-WARMUP))

    def test_rejects_damaged_reports(self):
        good = fixture()
        for raw in (good[:-14], good+good, good.replace(b"RTT 8 1 ", b"RTT 8 2 ", 1), good.replace(b"RTT 8 0 1000 1040", b"RTT 8 0 1000 999", 1)):
            with self.assertRaises(ValueError): parse(raw)

    def test_sizes(self):
        only = fixture().replace(b"RTT 64 ", b"RTT 32 ")
        self.assertEqual(list(summarize([parse(only, (8, 32))])), ["8", "32"])
        with self.assertRaises(ValueError): parse(only)

    def test_every_ping_blocks_after_the_last_sample(self):
        # Without it the peer's exit is measured as part of the last 64 B round trip.
        files = ("build.zig", "apps/ipc/main.zig", "src/arch/aarch64/boot.S", "src/arch/aarch64/vectors.S",
            "src/arch/aarch64/exceptions.zig", "src/ipc/runtime.zig", "src/ipc/mailbox.zig", "src/scheduler/probe.zig")
        for change in (instrument, lambda r: prepare_ab(r, False), lambda r: prepare_phase(r, False), prepare,
                       lambda r: prepare_fast(r, False), lambda r: prepare_fast(r, True)):
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                for name in files:
                    (root/name).parent.mkdir(parents=True, exist_ok=True)
                    (root/name).write_text((ROOT/name).read_text())
                change(root)
                text = (root/"apps/ipc/main.zig").read_text()
                ping = text[text.index("fn nbPing(id: u64) void {"):text.index("export fn _start")]
                self.assertTrue(ping.rstrip().endswith("nbFarewell(id);\n}"))

    def test_irq_ab_follows_production(self):
        self.assertEqual((ROOT/"src/ipc/runtime.zig").read_text().count(FAST), 1)

if __name__ == "__main__": unittest.main()
