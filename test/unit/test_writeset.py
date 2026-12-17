"""The write-set tool's soundness self-tests (scripts/lib/writeset_selftest.py) as a unit test.
They compile small fixtures with the pinned solc; skipped when that compiler is not installed."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts" / "lib"))

import writeset_build  # noqa: E402


def _have_solc():
    try:
        writeset_build.solc_binary()
        return True
    except RuntimeError:
        return False


class WriteSetSelfTest(unittest.TestCase):
    @unittest.skipUnless(_have_solc(), "solc 0.8.38 not installed")
    def test_self_tests_pass(self):
        import writeset_selftest
        self.assertEqual(writeset_selftest.main(), 0)


if __name__ == "__main__":
    unittest.main()
