"""The chunk slice of scripts/lib/rng_flow.py on a hand-built graph: an input counts as reaching a
decision only through a chunk condition when no other path reaches it."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/lib"))
import rng_flow  # noqa: E402

DECISION, CONDITION, RESULT, BOTH, ONLY = range(5)


def flow(direct):
    """The decision depends on a chunk condition (a cut control edge) that reads BOTH and ONLY, and
    on a call result whose edge to BOTH is cut too; with `direct`, also on BOTH itself."""
    f = object.__new__(rng_flow.Flow)
    f.Vk = [("L", 0, "decision"), ("L", 0, "condition"), ("L", 0, "result"), ("S", "both"), ("S", "only")]
    f._src_vids = set()
    f.bwd = {DECISION: {CONDITION, RESULT} | ({BOTH} if direct else set()),
             CONDITION: {BOTH, ONLY}, RESULT: {BOTH}}
    f._chunk_C = {CONDITION}
    f._chunk_cut = {(DECISION, CONDITION), (RESULT, BOTH)}
    f._reach_memo, f._reach_memo_nc, f._rc_memo = {}, {}, {}
    f._leafbits, f._leaf_of = {}, []
    return f


def leaves(f, bits):
    return {x for i, x in enumerate(f._leaf_of) if bits >> i & 1}


class ChunkSliceTest(unittest.TestCase):
    def chunk_only(self, f, start=DECISION):
        return leaves(f, f._slice_bits(start)) - leaves(f, f._slice_bits_nc(start))

    def test_input_reached_only_under_the_condition(self):
        self.assertEqual(self.chunk_only(flow(direct=False)), {BOTH, ONLY})

    def test_input_also_reached_directly_is_not_chunk_only(self):
        self.assertEqual(self.chunk_only(flow(direct=True)), {ONLY})

    def test_input_that_is_the_operand_itself_is_not_chunk_only(self):
        self.assertEqual(self.chunk_only(flow(direct=False), start=BOTH), set())


if __name__ == "__main__":
    unittest.main()
