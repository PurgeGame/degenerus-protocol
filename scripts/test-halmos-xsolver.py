#!/usr/bin/env python3
"""Self-test for scripts/halmos-xsolver.sh, the voting solver wrapper behind the repo's Halmos checks.

Runs the wrapper with the real solvers on the committed queries in test/solver-queries, including one query the
PyPI yices (2.6.4 and 2.6.5) answers unsat although it is satisfiable and one it answers sat although it is
unsatisfiable; checks that Yices 2.8.0 answers both correctly and that the wrapper refuses a yices that does not.
Then checks the voting, tie-break, cap, logging, model-filter and missing-solver rules with scripted stand-in
solvers. Needs bitwuzla, cvc5 and Yices 2.8.0 in Halmos's cache (scripts/install-halmos-solvers.py); z3, an optional
voter, is tested when it is on PATH. A missing default solver is a failure, not a skip.
"""
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import time
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "scripts/halmos-xsolver.sh"
QUERIES = ROOT / "test/solver-queries"
TIMEOUT = 600
CACHE = Path(os.environ.get("HALMOS_SOLVER_CACHE") or Path.home() / ".halmos/solvers")
YICES_280 = CACHE / "yices-2.8.0/bin/yices-smt2"
REGRESSION = ("(set-logic QF_BV)(declare-fun x () (_ BitVec 256))\n"
              "(assert (= ((_ extract 63 3) (bvadd (_ bv1 64) ((_ extract 63 0) x))) (_ bv0 61)))(check-sat)\n")


def run(query, env=None, log=None):
    environ = dict(os.environ)
    environ.update(env or {})
    if log is not None:
        environ["XSOLVER_LOG"] = str(log)
    return subprocess.run([str(WRAPPER), str(query)], env=environ, capture_output=True, text=True, timeout=TIMEOUT)


def first_line(command):
    return subprocess.run(command, capture_output=True, text=True, timeout=TIMEOUT).stdout.split("\n", 1)[0]


class Real(unittest.TestCase):
    """The real solvers, default voters unless a test says otherwise."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.log = self.dir / "x.log"

    def answer(self, query, env=None):
        result = run(query, env, self.log)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.splitlines()

    def check(self, name, expected):
        self.assertEqual(self.answer(QUERIES / f"{name}.smt2")[:1], [expected])
        self.assertFalse(self.log.exists() and self.log.read_text(), "the voters disagree on a pinned query")

    def test_satisfiable_query_where_pypi_yices_says_unsat(self):
        self.check("false-unsat", "sat")

    def test_unsatisfiable_query_where_pypi_yices_says_sat(self):
        self.check("false-sat", "unsat")

    def test_plain_sat(self):
        self.check("sat", "sat")

    def test_plain_unsat(self):
        self.check("unsat", "unsat")

    def test_pypi_yices_is_wrong_on_both_queries(self):
        yices = os.environ.get("XSOLVER_PYPI_YICES") or shutil.which("yices-smt2")
        if not yices or first_line([yices, str(self.regression())]) == "sat":
            self.skipTest("no affected yices-smt2 (PyPI 2.6.4 or 2.6.5) on PATH")
        self.assertEqual(first_line([yices, str(QUERIES / "false-unsat.smt2")]), "unsat")
        self.assertEqual(first_line([yices, str(QUERIES / "false-sat.smt2")]), "sat")

    def test_yices_2_8_0_is_right_on_both_queries(self):
        self.assertEqual(first_line([str(YICES_280), str(QUERIES / "false-unsat.smt2")]), "sat")
        self.assertEqual(first_line([str(YICES_280), str(QUERIES / "false-sat.smt2")]), "unsat")
        self.assertEqual(first_line([str(YICES_280), str(self.regression())]), "sat")

    def regression(self):
        path = self.dir / "regression.smt2"
        path.write_text(REGRESSION)
        return path

    def test_an_affected_yices_on_path_is_never_used(self):
        bad = self.dir / "bin"
        bad.mkdir()
        (bad / "yices-smt2").write_text("#!/bin/sh\necho unsat\n")
        (bad / "yices-smt2").chmod(0o755)
        env = {"PATH": f"{bad}:{os.environ['PATH']}"}
        self.assertEqual(self.answer(QUERIES / "false-unsat.smt2", env)[:1], ["sat"])

    def test_an_affected_yices_binary_is_refused(self):
        bad = self.dir / "old-yices"
        bad.write_text("#!/bin/sh\necho unsat\n")
        bad.chmod(0o755)
        result = run(QUERIES / "sat.smt2", {"XSOLVER_YICES": str(bad)}, self.log)
        self.assertEqual((result.returncode, result.stdout), (2, ""))
        self.assertIn("regression check", result.stderr)

    def test_model_keeps_the_halmos_variable(self):
        query = self.dir / "satm.smt2"
        query.write_text((QUERIES / "sat.smt2").read_text() + "(get-model)\n")
        for voters in ("bitwuzla,yices,cvc5", "yices,cvc5", "cvc5,yices"):
            out = self.answer(query, {"XSOLVER_SOLVERS": voters})
            self.assertEqual(out[0], "sat")
            self.assertTrue(any("define-fun p_x_uint256_00" in line for line in out), (voters, out))

    def test_abstract_f_evm_query_is_marked_and_exact_mode_decides_it(self):
        query = self.dir / "fevm.smt2"
        query.write_text("""(set-logic QF_AUFBV)
(declare-fun f_evm_bvudiv_256 ((_ BitVec 256) (_ BitVec 256)) (_ BitVec 256))
(declare-fun p_x_uint256_00 () (_ BitVec 256))
(assert (= p_x_uint256_00 (_ bv6 256)))
(assert (not (= (f_evm_bvudiv_256 p_x_uint256_00 (_ bv3 256)) (_ bv2 256))))
(check-sat)
(get-model)
""")
        out = self.answer(query)
        self.assertEqual(out[0], "sat")
        self.assertIn("; f_evm_ abstraction present", out)
        self.assertEqual(self.answer(query, {"XSOLVER_EXACT": "1"}), ["unsat"])

    def test_voter_sets(self):
        cases = [("bitwuzla,cvc5", "false-unsat", "sat"), ("yices,cvc5", "false-unsat", "sat"),
                 ("yices,bitwuzla", "false-sat", "unsat"), ("cvc5,yices", "false-sat", "unsat"),
                 ("yices,cvc5-int", "false-unsat", "sat"), ("cvc5-int,bitwuzla", "false-sat", "unsat")]
        if shutil.which("z3"):
            cases.append(("bitwuzla,z3", "false-sat", "unsat"))
        for voters, query, expected in cases:
            with self.subTest(voters=voters):
                self.assertEqual(self.answer(QUERIES / f"{query}.smt2", {"XSOLVER_SOLVERS": voters})[:1], [expected])
        self.assertEqual(self.answer(QUERIES / "false-sat.smt2", {"XSOLVER_SOLVERS": "bitwuzla,yices",
                                                                  "XSOLVER_PARALLEL": "1"})[:1], ["unsat"])

    def test_memory_cap(self):
        self.assertEqual(self.answer(QUERIES / "unsat.smt2", {"XSOLVER_MEM_MB": "4000"}), ["unsat"])
        self.assertEqual(self.answer(QUERIES / "unsat.smt2", {"XSOLVER_MEM_MB": "8"}), ["unknown"])
        self.assertIn("NO-QUORUM", self.log.read_text())


class Policy(unittest.TestCase):
    """Scripted solvers in the voting order bitwuzla, yices, cvc5. Each answers sat to the yices regression query."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.query = self.dir / "q.smt2"
        self.query.write_text("(set-logic QF_BV)\n(check-sat)\n")
        self.log = self.dir / "x.log"
        self.stubs = {}
        sat_model = ('echo sat; echo "(define-fun p_x_uint256_00 () (_ BitVec 256) #x01)"; '
                     'echo "(define-fun |p_a[0]_uint256_00| () (_ BitVec 256) #x02)"; '
                     'echo "(define-fun other () (_ BitVec 8) #x00)"')
        for name, body in (("sat", sat_model), ("unsat", "echo unsat"), ("unknown", "echo unknown"),
                           ("hang", "sleep 30; echo unsat"), ("crash", "exit 3")):
            path = self.dir / f"say-{name}"
            path.write_text(f'#!/bin/sh\ncase "$*" in *guard.smt2) echo sat; exit 0;; esac\n{body}\n')
            path.chmod(path.stat().st_mode | stat.S_IXUSR)
            self.stubs[name] = str(path)

    def vote(self, first, second, third, extra=None, query=None):
        env = {"XSOLVER_BITWUZLA": self.stubs[first], "XSOLVER_YICES": self.stubs[second],
               "XSOLVER_CVC5": self.stubs[third], "XSOLVER_SOLVERS": "bitwuzla,yices,cvc5"}
        env.update(extra or {})
        result = run(query or self.query, env, self.log)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.splitlines()

    def logged(self):
        return self.log.read_text() if self.log.exists() else ""

    def test_first_two_agree_and_the_third_is_not_run(self):
        out = self.vote("sat", "sat", "crash")
        self.assertEqual(out[0], "sat")
        self.assertTrue(any("p_a[0]" in line for line in out), "a |quoted| model name must be kept")
        self.assertFalse(any("other" in line for line in out), "non-Halmos model entries must be dropped")
        self.assertEqual(self.vote("unsat", "unsat", "crash"), ["unsat"])
        self.assertEqual(self.logged(), "")

    def test_contradiction_gives_unknown_and_keeps_the_query(self):
        self.assertEqual(self.vote("sat", "unsat", "sat"), ["unknown"])
        self.assertIn("CONTRADICTION bitwuzla=sat yices=unsat answer=unknown", self.logged())
        kept = list(self.dir.glob("x-q-*.smt2"))
        self.assertEqual([path.read_text() for path in kept], [self.query.read_text()])

    def test_the_third_voter_settles_an_undecided_second(self):
        self.assertEqual(self.vote("unsat", "unknown", "unsat"), ["unsat"])
        self.assertEqual(self.vote("sat", "crash", "sat")[0], "sat")
        self.assertEqual(self.vote("unknown", "unsat", "unsat"), ["unsat"])
        self.assertIn("UNDECIDED-VOTER", self.logged())

    def test_no_two_agreeing_answers_gives_unknown(self):
        self.assertEqual(self.vote("unsat", "unknown", "sat"), ["unknown"])
        self.assertEqual(self.vote("unsat", "unknown", "unknown"), ["unknown"])
        self.assertEqual(self.vote("unknown", "crash", "unknown"), ["unknown"])
        self.assertIn("NO-QUORUM", self.logged())

    def test_a_voter_is_stopped_at_its_cap(self):
        start = time.time()
        self.assertEqual(self.vote("unsat", "hang", "unsat", {"XSOLVER_CAP": "1"}), ["unsat"])
        self.assertLessEqual(time.time() - start, 10)

    def test_the_budget_is_shared_so_a_slow_correct_second_voter_is_not_cut_short(self):
        slow = self.dir / "say-slow"
        slow.write_text('#!/bin/sh\ncase "$*" in *guard.smt2) echo sat; exit 0;; esac\nsleep 3; echo unsat\n')
        slow.chmod(0o755)
        self.stubs["slow"] = str(slow)
        start = time.time()
        # second voter's cap is 12 * 2/3 = 8 s, so its 3 s answer counts and the (crashing) third voter is not needed
        self.assertEqual(self.vote("unsat", "slow", "crash", {"XSOLVER_BUDGET": "12"}), ["unsat"])
        self.assertGreaterEqual(time.time() - start, 3)
        self.assertEqual(self.logged(), "")

    def test_a_voter_hanging_to_its_budget_share_leaves_the_rest_to_the_others(self):
        start = time.time()
        self.assertEqual(self.vote("hang", "unsat", "unsat", {"XSOLVER_BUDGET": "10"}), ["unsat"])   # first capped at 4 s
        self.assertLessEqual(time.time() - start, 10)
        start = time.time()
        self.assertEqual(self.vote("unsat", "hang", "unsat", {"XSOLVER_BUDGET": "9"}), ["unsat"])   # second capped at 6 s
        self.assertLessEqual(time.time() - start, 9)
        self.assertIn("UNDECIDED-VOTER", self.logged())

    def test_a_two_voter_run_gives_the_second_voter_all_that_is_left(self):
        slow = self.dir / "say-slow"
        slow.write_text('#!/bin/sh\ncase "$*" in *guard.smt2) echo sat; exit 0;; esac\nsleep 5; echo unsat\n')
        slow.chmod(0o755)
        self.stubs["slow"] = str(slow)
        # budget 8: the first voter may use 4 s of it, the second 8 s minus what the first used; its 5 s answer counts
        self.assertEqual(self.vote("unsat", "slow", "crash", {"XSOLVER_BUDGET": "8", "XSOLVER_SOLVERS": "bitwuzla,yices"}),
                         ["unsat"])

    def test_cvc5_and_cvc5_int_are_one_voter_family(self):
        env = {"XSOLVER_CVC5": self.stubs["unsat"], "XSOLVER_YICES": self.stubs["unknown"],
               "XSOLVER_BITWUZLA": self.stubs["unknown"]}
        result = run(self.query, dict(env, XSOLVER_SOLVERS="cvc5,cvc5-int,yices"), self.log)
        self.assertEqual(result.stdout.splitlines(), ["unknown"])     # two cvc5 answers are one vote
        self.assertIn("NO-QUORUM", self.logged())
        env["XSOLVER_YICES"] = self.stubs["unsat"]
        result = run(self.query, dict(env, XSOLVER_SOLVERS="cvc5,cvc5-int,yices"), self.log)
        self.assertEqual(result.stdout.splitlines(), ["unsat"])
        env["XSOLVER_YICES"] = self.stubs["sat"]                      # the family and another solver disagree
        result = run(self.query, dict(env, XSOLVER_SOLVERS="cvc5,cvc5-int,yices"), self.log)
        self.assertEqual(result.stdout.splitlines(), ["unknown"])
        self.assertIn("CONTRADICTION", self.logged())

    def test_default_voter_order_is_yices_bitwuzla_cvc5(self):
        env = {"XSOLVER_BITWUZLA": self.stubs["unsat"], "XSOLVER_YICES": self.stubs["sat"],
               "XSOLVER_CVC5": self.stubs["unsat"]}
        result = run(self.query, env, self.log)
        self.assertEqual(result.stdout.splitlines(), ["unknown"])
        self.assertIn("CONTRADICTION yices=sat bitwuzla=unsat answer=unknown", self.logged())

    def test_zero_budget_means_no_caps(self):
        self.assertEqual(self.vote("unsat", "unsat", "crash", {"XSOLVER_BUDGET": "0"}), ["unsat"])

    def test_parallel_first_two(self):
        self.assertEqual(self.vote("sat", "sat", "crash", {"XSOLVER_PARALLEL": "1"})[0], "sat")
        self.assertEqual(self.vote("unsat", "sat", "sat", {"XSOLVER_PARALLEL": "1"}), ["unknown"])

    def test_a_missing_solver_fails_loudly_without_an_answer(self):
        for variable in ("XSOLVER_BITWUZLA", "XSOLVER_YICES", "XSOLVER_CVC5"):
            env = {"XSOLVER_BITWUZLA": self.stubs["sat"], "XSOLVER_YICES": self.stubs["sat"],
                   "XSOLVER_CVC5": self.stubs["sat"], "XSOLVER_SOLVERS": "bitwuzla,yices,cvc5",
                   variable: str(self.dir / "absent")}
            result = run(self.query, env, self.log)
            self.assertEqual((result.returncode, result.stdout), (2, ""), variable)
            self.assertIn("not found", result.stderr)

    def test_a_missing_query_fails_loudly(self):
        env = {"XSOLVER_BITWUZLA": self.stubs["sat"], "XSOLVER_YICES": self.stubs["sat"],
               "XSOLVER_CVC5": self.stubs["sat"]}
        result = run(self.dir / "absent.smt2", env, self.log)
        self.assertEqual((result.returncode, result.stdout), (2, ""))

    def test_a_single_voter_is_refused(self):
        result = run(self.query, {"XSOLVER_SOLVERS": "bitwuzla", "XSOLVER_BITWUZLA": self.stubs["sat"]}, self.log)
        self.assertEqual((result.returncode, result.stdout), (2, ""))


class Config(unittest.TestCase):
    def test_halmos_toml_selects_the_wrapper_relative_to_the_repository_root(self):
        config = tomllib.loads((ROOT / "halmos.toml").read_text())
        self.assertEqual(config, {"global": {"solver-command": "scripts/halmos-xsolver.sh"}})
        self.assertTrue(os.access(ROOT / config["global"]["solver-command"], os.X_OK))


if __name__ == "__main__":
    unittest.main()
