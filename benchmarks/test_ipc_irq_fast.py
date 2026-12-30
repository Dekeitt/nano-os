import re
import unittest
from test_ipc_phase import fixture
from ipc_irq_fast import parse,summarize,check_proof

def raw(candidate):
    def encode(m):
        p=m.group(1).split();p[5]=str(int(p[5])*2+int(candidate and int(p[1])%2==1)).encode()
        return b'NB PHASE RTT '+b' '.join(p)
    data=re.sub(rb'^NB PHASE RTT ((?:\d+ ){6}\d+)(?=\r?$)',encode,fixture(),flags=re.M)
    for mode in (0,1):
        data+=f'NB FAST PATH {mode} {2 if candidate else 0} 3\nIPC: restored=10 switches=6 blocked=1 preemptions={5 if candidate else 3} revoked=1\n'.encode()
    return data

class Routes(unittest.TestCase):
    def test_packed(self):
        for v in (False,True):
            r=parse(raw(v),v);self.assertEqual(r['rows'][1]['irq_route'],'fast' if v else 'yield');self.assertTrue(r['rows'][1]['irq_in_window'])
    def test_peer_states(self):
        line=lambda peer,route:b"NB IRQ PEER "+peer+b" "+route+b"\n"
        fatal=b"FATAL EXCEPTION: ProcessBootStack\nslot=9\n"
        self.assertEqual(check_proof(line(b"blocked",b"fast")+fatal,True),{"blocked/fast":1})
        for bad,corrupt in ((line(b"ready",b"fast"),False),(line(b"blocked",b"yield"),False),(fatal,False),(line(b"blocked",b"fast"),True),
                            (line(b"blocked",b"fast")*2+fatal,True),(fatal,True)):
            with self.assertRaises(ValueError): check_proof(bad,corrupt)
    def test_proof(self):
        with self.assertRaises(ValueError):parse(raw(False),True)
        with self.assertRaises(ValueError):parse(raw(True).replace(b'preemptions=5',b'preemptions=6',1),True)
    def test_pair_summary(self):
        pairs=[dict(order=['control','candidate'] if i%2==0 else ['candidate','control'],reports=dict(control=parse(raw(False),False),candidate=parse(raw(True),True))) for i in range(4)]
        s=summarize(pairs)['64/near']['modes'];self.assertEqual(s['control']['yield_in_window'],40);self.assertEqual(s['candidate']['fast_in_window'],40)
