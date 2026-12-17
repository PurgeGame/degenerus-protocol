"""The write-set tool's checks as unit tests.

SourceDigest needs no compiler: the committed write-set table is evidence for the contracts whose
hashes docs/audit/source-sha256.txt lists, and fails when they change. WriteSetSelfTest runs the
soundness self-tests (scripts/lib/writeset_selftest.py), which compile small fixtures with the pinned
solc; it is skipped when that compiler is not installed."""

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "lib"))

import writeset_build  # noqa: E402


def _have_solc():
    try:
        writeset_build.solc_binary()
        return True
    except RuntimeError:
        return False


class SourceDigest(unittest.TestCase):
    def test_table_is_for_the_current_contracts(self):
        recorded_file = ROOT / "docs" / "audit" / "writeset" / writeset_build.SOURCE_DIGEST_FILE
        self.assertTrue(recorded_file.is_file(), f"{recorded_file} is missing: regenerate the write-set table "
                        "(python3 scripts/rng-writeset.py build, see docs/audit/WRITESET.md)")
        recorded = writeset_build.parse_source_digest(recorded_file.read_text())
        current, count = writeset_build.contracts_digest((ROOT / writeset_build.MANIFEST).read_text())
        self.assertEqual(
            recorded.get("contracts-sha256"), current,
            f"the contracts listed in {writeset_build.MANIFEST} ({count} files, digest {current}) differ from "
            f"the ones the write-set table was built for ({recorded.get('contract-files')} files, digest "
            f"{recorded.get('contracts-sha256')}): regenerate the write-set table "
            "(python3 scripts/rng-writeset.py build, see docs/audit/WRITESET.md), review its diff, and commit "
            "docs/audit/writeset/")
        self.assertEqual(recorded.get("contract-files"), str(count))

    def test_digest_ignores_other_lines_and_order(self):
        a = "aa  contracts/A.sol\nbb  contracts/B.sol\ncc  test/T.sol\n"
        b = "bb  contracts/B.sol\ndd  docs/x.md\naa  contracts/A.sol\n"
        self.assertEqual(writeset_build.contracts_digest(a), writeset_build.contracts_digest(b))
        c = "aa  contracts/A.sol\nbc  contracts/B.sol\n"
        self.assertNotEqual(writeset_build.contracts_digest(a)[0], writeset_build.contracts_digest(c)[0])


class WriteSetSelfTest(unittest.TestCase):
    @unittest.skipUnless(_have_solc(), "solc 0.8.38 not installed")
    def test_self_tests_pass(self):
        import writeset_selftest
        self.assertEqual(writeset_selftest.main(), 0)


if __name__ == "__main__":
    unittest.main()
