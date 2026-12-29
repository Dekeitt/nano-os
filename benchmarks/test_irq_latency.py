import unittest
from irq_latency import parse, summarize, PHASES


def transcript():
    lines=["NB SWITCH FREQ 62500000","NB IRQ WAIT wfi",
           "SCHED: switches=30 quanta_a=10 quanta_b=10 count_a=20 count_b=20 restored=30"]
    for i in range(30):
        deadline=100_000+i*6_250_000
        offset=62_500 if i == 0 else (-1 if i==3 else 4)
        start=deadline+offset
        marks=[start+10*n for n in range(1,8)]
        lines.append(f"NB SWITCH {i} 80")
        lines.append("NB IRQ "+" ".join(map(str,[i,start,deadline,deadline+6_250_000,30,*marks])))
    return ("\n".join(lines)+"\n").encode()


class IrqTests(unittest.TestCase):
    def test_control_and_phase_partition(self):
        r=parse(transcript())
        self.assertEqual(r["samples"][0]["entry_lateness_ticks"],62500)
        self.assertEqual(r["samples"][3]["entry_lateness_ticks"],-1)
        self.assertEqual(r["samples"][0]["phases"],dict.fromkeys(PHASES,10))
        v=summarize([dict(mode="icount",profile="base",report=r)],"icount","base")
        self.assertEqual(v["count"],27)
        self.assertEqual(v["boot_count"],9)
        self.assertEqual(v["busy_count"],18)
        self.assertEqual(v["early_entries"],1)
        self.assertEqual(v["metrics"]["entry_late"]["max"],4)
        self.assertEqual(v["metrics"]["window"]["median"],80)
        self.assertEqual(v["masked_control_ticks"],[62500])
        w=summarize([dict(mode="wall",profile="base",report=r)],"wall","base")
        self.assertAlmostEqual(w["metrics"]["window"]["median"],1.28)

    def test_reject_bad_control_and_token(self):
        data=transcript()
        self.assertRaises(ValueError,parse,data.replace(b" 162500 100000 ",b" 162499 100000 ",1))
        self.assertRaises(ValueError,parse,data.replace(b" 6350000 30 ",b" 6350000 1023 ",1))

    def test_reject_chain_break(self):
        data=transcript()
        self.assertRaises(ValueError,parse,data.replace(b" 6350000 30 ",b" 6350001 30 ",1))

    def test_reject_missing_duplicate_or_bad_clock(self):
        data=transcript()
        row=next(l for l in data.splitlines(keepends=True) if l.startswith(b"NB IRQ 0 "))
        for bad in (data.replace(row,b""),data+row,
                    data.replace(b" 162510 162520 ",b" 162530 162520 ",1),
                    data.replace(b" 162570\n",b" 162581\n",1)):
            with self.assertRaises(ValueError):
                parse(bad)

    def test_wait_profiles(self):
        a=parse(transcript())
        b=parse(transcript().replace(b"WAIT wfi",b"WAIT spin"))
        self.assertEqual(b["samples"][3]["source"],"spin")
        with self.assertRaises(ValueError):
            summarize([dict(mode="wall",profile="base",report=r) for r in (a,b)],"wall","base")
        with self.assertRaises(ValueError): parse(transcript().replace(b"NB IRQ WAIT wfi\n",b""))

    def test_reject_inconsistent_frequency(self):
        a=parse(transcript())
        b=dict(a,frequency=24000000)
        with self.assertRaises(ValueError):
            summarize([dict(mode="wall",profile="base",report=r) for r in (a,b)],"wall","base")


if __name__=="__main__":
    unittest.main()
