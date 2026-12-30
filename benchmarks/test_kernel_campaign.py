import unittest
from kernel_campaign import scheduler_samples, ipc_samples, boot_counts
from instrument_kernel import IPC_REVISION

class KernelCampaignTest(unittest.TestCase):
    def test_scheduler(self):
        data=b"NB SWITCH FREQ 62500000\n"+b"".join(f"NB SWITCH {i} {100+i}\n".encode() for i in range(30))+b"SCHED: switches=30 quanta_a=10 quanta_b=10 count_a=20 count_b=20 restored=120\n"
        self.assertEqual(len(scheduler_samples(data)["ticks"]),30)
        with self.assertRaises(ValueError): scheduler_samples(data.replace(b"NB SWITCH 29",b"NB SWITCH 28"))
    def test_ipc(self):
        data=b"NB IPC FREQ 62500000\n"+b"".join(f"NB IPC {s} {i} 400 4\n".encode() for s in (8,64) for i in range(11))
        self.assertEqual(ipc_samples(data)["ticks"]["64"],[400]*11)
        with self.assertRaises(ValueError): ipc_samples(data.replace(b"400 4",b"400 3"))
        self.assertEqual(ipc_samples(data)["revision"],1)
        line=f"NB IPC REV {IPC_REVISION}\n".encode()
        self.assertEqual(ipc_samples(data+line)["revision"],IPC_REVISION)
        for bad in (line*2,b"NB IPC REV 1\n"):
            with self.assertRaises(ValueError): ipc_samples(data+bad)
    def test_ram_accounting(self):
        data=b"PMM: total=512 reserved=270 free=242 bitmap=128 capacity=4096\nMMU: root=0x4010a000 tables=5 pages=259 blocks=0 scratch=0 free=237\n"
        self.assertEqual(boot_counts(data,2)["free_pages_after_mmu"],237)
        with self.assertRaises(ValueError): boot_counts(data,4)
