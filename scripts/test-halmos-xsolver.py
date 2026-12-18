#!/usr/bin/env python3
"""Self-test for scripts/halmos-xsolver.sh, the solver wrapper behind the repo's Halmos checks.

Runs the wrapper with the real solvers on the committed queries in test/solver-queries and checks the right
answer, including one query yices answers unsat although it is satisfiable and one it answers sat although it is
unsatisfiable. Then checks the agreement, tie-break, logging, model-filter and missing-solver rules with scripted
stand-in solvers. Needs bitwuzla and cvc5 in Halmos's cache (scripts/install-halmos-solvers.py) and z3 on PATH.
A missing solver is a failure, not a skip.
"""
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "scripts/halmos-xsolver.sh"
QUERIES = ROOT / "test/solver-queries"
TIMEOUT = 600


def run(query, env=None, log=None):
    environ = dict(os.environ)
    environ.update(env or {})
    if log is not None:
        environ["XSOLVER_LOG"] = str(log)
    return subprocess.run([str(WRAPPER), str(query)], env=environ, capture_output=True, text=True, timeout=TIMEOUT)


def solver_output(query, solver, *flags):
    command = [solver, *flags, str(query)]
    return subprocess.run(command, capture_output=True, text=True, timeout=TIMEOUT).stdout.split("\n", 1)[0]


class RealSolvers(unittest.TestCase):
    def check(self, name, expected):
        with tempfile.TemporaryDirectory() as tmp:
            result = run(QUERIES / f"{name}.smt2", log=Path(tmp) / "disagreements.log")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines()[:1], [expected], result.stderr)
            self.assertEqual(list(Path(tmp).iterdir()), [], "the three solvers disagree on a pinned query")

    def test_satisfiable_query_where_yices_says_unsat(self):
        self.check("false-unsat", "sat")

    def test_unsatisfiable_query_where_yices_says_sat(self):
        self.check("false-sat", "unsat")

    def test_plain_sat(self):
        self.check("sat", "sat")

    def test_plain_unsat(self):
        self.check("unsat", "unsat")

    def test_yices_is_wrong_on_both_queries(self):
        yices = os.environ.get("XSOLVER_YICES") or shutil.which("yices-smt2")
        if not yices:
            self.skipTest("yices-smt2 not installed; its disagreement was recorded when the queries were added")
        self.assertEqual(solver_output(QUERIES / "false-unsat.smt2", yices), "unsat")
        self.assertEqual(solver_output(QUERIES / "false-sat.smt2", yices), "sat")


class Config(unittest.TestCase):
    def test_halmos_toml_selects_the_wrapper_relative_to_the_repository_root(self):
        config = tomllib.loads((ROOT / "halmos.toml").read_text())
        self.assertEqual(config, {"global": {"solver-command": "scripts/halmos-xsolver.sh"}})
        self.assertTrue(os.access(ROOT / config["global"]["solver-command"], os.X_OK))


class Policy(unittest.TestCase):
    """Scripted solvers: each prints a fixed reply and records that it ran."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.query = self.dir / "q.smt2"
        self.query.write_text("(set-logic QF_BV)\n(check-sat)\n")
        self.log = self.dir / "logs" / "disagreements.log"
        self.addCleanup(self.tmp.cleanup)

    def fake(self, name, reply, rc=0):
        path = self.dir / name
        path.write_text(f"#!/bin/sh\ntouch '{self.dir}/ran-{name}'\ncat <<'EOF'\n{reply}\nEOF\nexit {rc}\n")
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        return str(path)

    def wrap(self, bitwuzla, z3, cvc5):
        env = {"XSOLVER_BITWUZLA": self.fake("bitwuzla", bitwuzla), "XSOLVER_Z3": self.fake("z3", z3),
               "XSOLVER_CVC5": self.fake("cvc5", cvc5), "TMPDIR": self.tmp.name}
        result = run(self.query, env, self.log)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.splitlines()

    def ran(self, name):
        return (self.dir / f"ran-{name}").exists()

    def test_agreement_is_final_and_cvc5_is_not_consulted(self):
        self.assertEqual(self.wrap("unsat", "unsat", "sat"), ["unsat"])
        self.assertFalse(self.ran("cvc5"))
        self.assertFalse(self.log.exists())

    def test_disagreement_is_settled_by_cvc5_agreeing_with_one(self):
        self.assertEqual(self.wrap("sat", "unsat", "unsat"), ["unsat"])
        self.assertEqual(self.wrap("sat", "unsat", "sat"), ["sat"])

    def test_disagreement_is_logged_with_the_query_kept(self):
        self.wrap("sat", "unsat", "unsat")
        line = self.log.read_text()
        self.assertIn("bitwuzla=sat(rc=0) z3=unsat(rc=0) cvc5=unsat(rc=0)", line)
        kept = list(self.log.parent.glob("disagreements-q-*.smt2"))
        self.assertEqual(len(kept), 1)
        self.assertEqual(kept[0].read_text(), self.query.read_text())

    def test_no_two_solvers_agree_gives_unknown(self):
        self.assertEqual(self.wrap("sat", "unsat", "unknown"), ["unknown"])
        self.assertEqual(self.wrap("unknown", "unknown", "sat"), ["unknown"])
        self.assertEqual(self.wrap("unknown", "unknown", "unknown"), ["unknown"])

    def test_an_undecided_solver_needs_cvc5_to_agree_with_the_other(self):
        self.assertEqual(self.wrap("unknown", "unsat", "unsat"), ["unsat"])
        self.assertEqual(self.wrap("unknown", "unsat", "sat"), ["unknown"])

    def test_a_crashed_solver_cannot_decide_alone(self):
        env = {"XSOLVER_BITWUZLA": self.fake("bitwuzla", "", rc=1), "XSOLVER_Z3": self.fake("z3", "sat"),
               "XSOLVER_CVC5": self.fake("cvc5", "unsat"), "TMPDIR": self.tmp.name}
        result = run(self.query, env, self.log)
        self.assertEqual(result.stdout.splitlines(), ["unknown"])
        self.assertIn("bitwuzla=(rc=1)", self.log.read_text())

    def test_model_keeps_halmos_symbols_and_marks_the_abstraction(self):
        model = "sat\n(\n  (define-fun p_x_uint256_00 () (_ BitVec 256) #x01)\n" \
                "  (define-fun f_evm_bvmul_256 ((x (_ BitVec 256))) (_ BitVec 256) #x00)\n" \
                "  (define-fun other () Bool true)\n)"
        out = self.wrap(model, "sat", "sat")
        self.assertEqual(out[0], "sat")
        self.assertIn("  (define-fun p_x_uint256_00 () (_ BitVec 256) #x01)", out)
        self.assertEqual(sum("f_evm_" in line for line in out), 1)
        self.assertFalse(any("other" in line for line in out))

    def test_a_missing_solver_fails_loudly_without_an_answer(self):
        for variable in ("XSOLVER_BITWUZLA", "XSOLVER_CVC5", "XSOLVER_Z3"):
            env = {"XSOLVER_BITWUZLA": self.fake("bitwuzla", "sat"), "XSOLVER_Z3": self.fake("z3", "sat"),
                   "XSOLVER_CVC5": self.fake("cvc5", "sat"), variable: str(self.dir / "absent")}
            result = run(self.query, env, self.log)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stdout, "")
            self.assertIn("not found", result.stderr)

    def test_a_missing_query_fails_loudly(self):
        env = {"XSOLVER_BITWUZLA": self.fake("bitwuzla", "sat"), "XSOLVER_Z3": self.fake("z3", "sat"),
               "XSOLVER_CVC5": self.fake("cvc5", "sat")}
        result = run(self.dir / "absent.smt2", env, self.log)
        self.assertEqual((result.returncode, result.stdout), (2, ""))


if __name__ == "__main__":
    unittest.main()
