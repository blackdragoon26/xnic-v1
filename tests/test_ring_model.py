import unittest


class Ring:
    """Executable model of the one-reserved-entry XNIC TX invariant (SG + BQL)."""

    def __init__(self, count: int):
        if count < 2 or count & (count - 1):
            raise ValueError("count must be a power of two")
        self.count = count
        self.use = 0
        self.clean = 0
        self.eop = {}
        self.pkt_bytes = {}
        self.bql_inflight = 0

    @property
    def unused(self) -> int:
        return (self.clean - self.use - 1) & (self.count - 1)

    def enqueue(self, frags: int = 1, nbytes: int = 64, fail_at: int = -1) -> list[int]:
        if frags < 1:
            raise ValueError("frags must be >= 1")
        if self.unused < frags:
            raise BufferError("full")
        first = self.use
        slots = []
        cur = first
        for i in range(frags):
            if i == fail_at:
                # Partial DMA mapping failure: producer index remains untouched.
                raise OSError("dma_mapping_error")
            slots.append(cur)
            cur = (cur + 1) & (self.count - 1)
        self.eop[first] = slots[-1]
        self.pkt_bytes[first] = nbytes
        self.use = cur
        self.bql_inflight += nbytes
        return slots

    def complete(self) -> list[int]:
        if self.clean == self.use:
            raise BufferError("empty")
        first = self.clean
        eop = self.eop.pop(first)
        nbytes = self.pkt_bytes.pop(first)
        slots = []
        cur = first
        while True:
            slots.append(cur)
            next_idx = (cur + 1) & (self.count - 1)
            self.clean = next_idx
            if cur == eop:
                break
            cur = next_idx
        self.bql_inflight -= nbytes
        return slots


class RingInvariantTests(unittest.TestCase):
    def test_empty_has_count_minus_one_usable_entries(self):
        self.assertEqual(Ring(32).unused, 31)

    def test_full_and_empty_never_alias(self):
        ring = Ring(32)
        slots = [ring.enqueue()[0] for _ in range(31)]
        self.assertEqual(slots, list(range(31)))
        self.assertEqual(ring.unused, 0)
        self.assertNotEqual(ring.use, ring.clean)
        with self.assertRaises(BufferError):
            ring.enqueue()

    def test_wraparound_preserves_fifo_ownership(self):
        ring = Ring(32)
        for expected in range(10_000):
            slot = ring.enqueue()[0]
            self.assertEqual(slot, expected & 31)
            self.assertEqual(ring.complete(), [slot])
            self.assertEqual(ring.unused, 31)
            self.assertEqual(ring.bql_inflight, 0)

    def test_backpressure_recovers_after_completion(self):
        ring = Ring(32)
        for _ in range(31):
            ring.enqueue()
        with self.assertRaises(BufferError):
            ring.enqueue()
        ring.complete()
        ring.enqueue()
        self.assertEqual(ring.unused, 0)

    def test_scatter_gather_wraparound_and_bql_accounting(self):
        ring = Ring(32)
        for step in range(2_000):
            frags = (step % 5) + 1
            nbytes = 64 + frags * 128
            slots = ring.enqueue(frags=frags, nbytes=nbytes)
            self.assertEqual(len(slots), frags)
            self.assertEqual(ring.bql_inflight, nbytes)
            cleaned = ring.complete()
            self.assertEqual(cleaned, slots)
            self.assertEqual(ring.bql_inflight, 0)
            self.assertEqual(ring.unused, 31)

    def test_scatter_gather_partial_dma_failure_preserves_ring_state(self):
        ring = Ring(32)
        ring.enqueue(frags=3, nbytes=512)
        saved_use = ring.use
        saved_unused = ring.unused
        saved_bql = ring.bql_inflight
        with self.assertRaises(OSError):
            ring.enqueue(frags=4, nbytes=1024, fail_at=2)
        self.assertEqual(ring.use, saved_use)
        self.assertEqual(ring.unused, saved_unused)
        self.assertEqual(ring.bql_inflight, saved_bql)
        ring.complete()
        self.assertEqual(ring.bql_inflight, 0)
        self.assertEqual(ring.unused, 31)


if __name__ == "__main__":
    unittest.main()
