import unittest
from save_tail import PARTS, event, split, summary

BLK, GPU = "vdev 0x1", "vdev 0x2"

def trace(*rows):
    return [event(f"7@{t/1000:.6f}:{text}") for t, text in rows]

def save(status=0):
    """One read, one write and two FLUSH, with keyboard and GPU traffic in between."""
    return trace(
        (0, "input_event_key_qcode con -1, key qcode f2, down 1"),
        (1, f"virtio_queue_notify {BLK} n 0 vq 0x9"),
        (1, f"virtio_blk_handle_read {BLK} req 0x5 sector 1 nsectors 1"),
        (3, f"virtio_blk_req_complete {BLK} req 0x5 status 0"),
        (4, "virtio_mmio_write_offset virtio_mmio_write offset 0x64 value 0x1"),
        (6, f"virtio_queue_notify {BLK} n 0 vq 0x9"),
        (6, f"virtio_blk_handle_write {BLK} req 0x5 sector 1 nsectors 7"),
        (7, "virtio_queue_notify vdev 0x3 n 0 vq 0x9"),  # the keyboard, not the disk
        (7, "virtio_mmio_write_offset virtio_mmio_write offset 0x64 value 0x1"),
        (9, f"virtio_blk_req_complete {BLK} req 0x5 status {status}"),
        (10, "virtio_mmio_write_offset virtio_mmio_write offset 0x64 value 0x1"),
        (11, f"virtio_queue_notify {BLK} n 0 vq 0x9"),
        (16, f"virtio_blk_req_complete {BLK} req 0x6 status 0"),
        (17, "virtio_mmio_write_offset virtio_mmio_write offset 0x64 value 0x1"),
        (17.1, f"virtio_queue_notify {BLK} n 0 vq 0x9"),
        (17.2, f"virtio_blk_req_complete {BLK} req 0x6 status 0"),
        (17.3, "virtio_mmio_write_offset virtio_mmio_write offset 0x64 value 0x1"),
        (18, f"virtio_queue_notify {GPU} n 0 vq 0x9"),
        (20, "virtio_gpu_cmd_res_flush res 0x1, w 113, h 7, x 16, y 220"))

class SaveTail(unittest.TestCase):
    def test_split(self):
        r = split(save())
        self.assertAlmostEqual(r["total_ms"], 20)
        for part, ms in dict(read=2, write=3, flush=5.1, irq=3.1, guest=4.1, paint=2.7).items():
            self.assertAlmostEqual(r["parts"][part], ms, msg=part)
        self.assertEqual([q["kind"] for q in r["requests"]], ["read", "write", "flush", "flush"])
    def test_refuses(self):
        with self.assertRaises(ValueError): split(save(1))  # the disk reported an error
        with self.assertRaises(ValueError): split(save()[:-5]+save()[-1:])  # a FLUSH is missing
        with self.assertRaises(ValueError): split(save()[:-1])  # never drawn
        with self.assertRaises(ValueError): split([e for e in save() if e[1] != "virtio_queue_notify"])
    def test_excess_blames_the_slow_part(self):
        fast = split(save()) | {"runqueue_ms": 0}
        slow = dict(fast, total_ms=58, parts=dict(fast["parts"], flush=43.1))
        s = summary([fast]*19+[slow])
        self.assertEqual(s["total"]["max"], 58)
        self.assertAlmostEqual(s["slowest_5pct_excess_ms"]["flush"], 38)
        self.assertEqual(sum(abs(s["slowest_5pct_excess_ms"][k]) for k in PARTS if k != "flush"), 0)

if __name__ == "__main__": unittest.main()
