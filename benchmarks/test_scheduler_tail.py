import unittest
from scheduler_tail import parse, summarize, PHASES


def transcript():
    lines = ["NB SWITCH FREQ 62500000",
             "SCHED: switches=30 quanta_a=10 quanta_b=10 count_a=20 count_b=20 restored=30"]
    for i in range(30):
        lines += [f"NB SWITCH {i} 60", f"NB PHASE {i} {1000+i*100} {1001+i*100} 10 20 30 40 50"]
    return ("\n".join(lines)+"\n").encode()


class SchedulerTailTests(unittest.TestCase):
    def test_exact_phases_and_early_deadline(self):
        r = parse(transcript())
        self.assertEqual(r["warmup"], 3)
        self.assertEqual(len(r["samples"]), 30)
        self.assertEqual(r["samples"][0]["entry_lateness_ticks"], -1)
        self.assertEqual(r["samples"][0]["phases"], dict.fromkeys(PHASES, 10))
        runs = [dict(report=r, mode=mode, profile="base") for mode in ("wall", "icount")]
        w = summarize(runs, "wall", "base")
        v = summarize(runs, "icount", "base")
        self.assertEqual(w["count"], 27)
        self.assertEqual(w["early_entries"], 27)
        self.assertEqual(w["metrics"]["entry_late"]["max"], 0)
        self.assertAlmostEqual(w["metrics"]["window"]["median"], .96)
        self.assertEqual(v["metrics"]["window"]["median"], 60)

    def test_reject_missing_duplicate_or_reordered_rows(self):
        original = transcript()
        line = b"NB PHASE 0 1000 1001 10 20 30 40 50\n"
        for data in (original.replace(line,b""), original+line,
                     original.replace(line,line.replace(b"PHASE 0",b"PHASE 1"))):
            with self.assertRaises(ValueError):
                parse(data)

    def test_reject_nonmonotonic_and_outside_window(self):
        for marks in (b"10 20 30 25 50", b"10 20 30 40 61"):
            with self.assertRaises(ValueError):
                parse(transcript().replace(b"10 20 30 40 50",marks,1))

    def test_reject_counter_frequency_mismatch(self):
        data = transcript()
        runs = [dict(report=parse(x),mode="wall",profile="base")
                for x in (data, data.replace(b"62500000",b"24000000"))]
        with self.assertRaises(ValueError):
            summarize(runs,"wall","base")


if __name__ == "__main__":
    unittest.main()
