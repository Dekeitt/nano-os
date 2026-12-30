import unittest
from ipc_phase import PING,SIZES,parse,summarize,COUNT

def fixture(elapsed=100):
    raw="NB PHASE FREQ 1000000\n"
    for group,size in enumerate(SIZES):
        for i in range(COUNT):
            start=(1+group*COUNT+i)*100000
            deadline=start+(20 if i%2 else 50000)
            irq=start+30 if i%2 else start-5
            raw+=f"NB PHASE RTT {size} {i} {start} {start+elapsed} {deadline} {irq} {start+elapsed+10}\n"
    return (raw+"NB PHASE DONE\n").encode()

class Phase(unittest.TestCase):
    def test_guest_matches_parser(self):
        self.assertIn("[_]usize{%s}"%",".join(map(str,SIZES)),PING)
        # Una vuelta de cierre sin medir: el cierre del otro proceso queda fuera.
        self.assertIn(f"samples: [{COUNT}]Reading",PING)
        self.assertIn(f"for (0..{COUNT+1}) |index|",PING)
    def test_exact_timestamp(self):
        p=parse(fixture());self.assertEqual(len(p['rows']),96)
        self.assertEqual(p['rows'][0]['actual'],'far');self.assertFalse(p['rows'][0]['irq_in_window'])
        self.assertEqual(p['rows'][1]['actual'],'near');self.assertTrue(p['rows'][1]['irq_in_window'])
        self.assertTrue(p['rows'][1]['deadline_crossed'])
    def test_reject_partial_or_invalid(self):
        for raw in (fixture()[:-14],fixture().replace(b'100000 100100',b'100000 99999',1),fixture()+fixture()):
            with self.assertRaises(ValueError): parse(raw)
    def test_pairs(self):
        pairs=[dict(order=['control','candidate'] if i%2==0 else ['candidate','control'],reports=dict(control=parse(fixture()),candidate=parse(fixture(80)))) for i in range(4)]
        r=summarize(pairs);self.assertEqual(r['64/near']['median_ratio'],.8);self.assertEqual(r['64/near']['modes']['control']['irq_in_window'],40)
        pairs[1]['order']=['control','candidate']
        with self.assertRaises(ValueError): summarize(pairs)
