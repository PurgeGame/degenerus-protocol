#!/usr/bin/env python3
"""Install the solvers scripts/halmos-xsolver.sh needs into Halmos's solver cache (~/.halmos/solvers).

bitwuzla and cvc5 come from Halmos's own pinned, checksum-verified downloads. Yices 2.8.0 is fetched from the
official release, pinned to a sha256 below, and extracted to <cache>/yices-2.8.0/bin/yices-smt2; it must answer
the 64-bit regression query below correctly (the PyPI yices-solver wheels, 2.6.4 and 2.6.5, do not and are never
used). A solver that is already cached is kept. A download needs HALMOS_ALLOW_DOWNLOAD=1. Any failure exits
non-zero. z3 (the z3-solver wheel that halmos depends on) is not a default voter and is only reported.
"""
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

from halmos.solvers import (SOLVER_CACHE_DIR, SOLVERS, DownloadInfo, binary_path_in_cache, download,
                            extract_file, install_solver, verify_checksum)

YICES = DownloadInfo(
    base_url="https://github.com/SRI-CSL/yices2/releases/download/yices-2.8.0",
    filename="yices-2.8.0-x86_64-pc-linux-gnu-static-gmp.tar.gz",
    checksum="sha256:10bf60dd8f96ac357aa168049697bed526a9bf5904906a8d79087ae150a4b2ef",
    binary_name_in_archive="yices-2.8.0/bin/yices-smt2",
)
YICES_PATH = SOLVER_CACHE_DIR / "yices-2.8.0" / "bin" / "yices-smt2"
# Satisfiable (x = 0 works); the yices 2.6.x PyPI builds answer unsat (yices2 issues 656 and 760).
REGRESSION = ("(set-logic QF_BV)(declare-fun x () (_ BitVec 256))\n"
              "(assert (= ((_ extract 63 3) (bvadd (_ bv1 64) ((_ extract 63 0) x))) (_ bv0 61)))(check-sat)\n")


def yices_passes_regression(path):
    with tempfile.NamedTemporaryFile("w", suffix=".smt2") as query:
        query.write(REGRESSION)
        query.flush()
        run = subprocess.run([str(path), query.name], capture_output=True, text=True, timeout=60)
    return run.stdout.split("\n", 1)[0] == "sat"


def install_yices():
    if not (os.environ.get("HALMOS_ALLOW_DOWNLOAD", "").lower() in ("1", "true")):
        raise RuntimeError("downloading yices 2.8.0 needs HALMOS_ALLOW_DOWNLOAD=1")
    if (os.uname().sysname, os.uname().machine) != ("Linux", "x86_64"):
        raise RuntimeError("only the Linux x86_64 yices 2.8.0 release is pinned; set XSOLVER_YICES elsewhere")
    with tempfile.TemporaryDirectory() as tmp:
        archive = download(YICES, Path(tmp), timeout_seconds=120)
        verify_checksum(archive, YICES.checksum)
        content = extract_file(archive, YICES.binary_name_in_archive)
    if not content:
        raise RuntimeError("yices-smt2 missing from the release archive")
    YICES_PATH.parent.mkdir(parents=True, exist_ok=True)
    YICES_PATH.write_bytes(content)
    YICES_PATH.chmod(YICES_PATH.stat().st_mode | stat.S_IXUSR)
    return YICES_PATH


def main():
    status = 0
    for name in ("bitwuzla", "cvc5"):
        solver = SOLVERS[name]
        path = binary_path_in_cache(solver)
        if path.exists() and os.access(path, os.X_OK):
            print(f"{solver.name}: cached at {path}")
            continue
        try:
            print(f"{solver.name}: installed at {install_solver(solver)}")
        except Exception as error:
            print(f"{solver.name}: install failed: {error}", file=sys.stderr)
            status = 1
    try:
        if not (YICES_PATH.exists() and os.access(YICES_PATH, os.X_OK)):
            install_yices()
            print(f"yices 2.8.0: installed at {YICES_PATH}")
        else:
            print(f"yices 2.8.0: cached at {YICES_PATH}")
        if not yices_passes_regression(YICES_PATH):
            print(f"yices 2.8.0: {YICES_PATH} fails the 64-bit regression query", file=sys.stderr)
            status = 1
    except Exception as error:
        print(f"yices 2.8.0: install failed: {error}", file=sys.stderr)
        status = 1
    print(f"z3 (optional voter): {shutil.which('z3') or 'not on PATH'}")
    return status


if __name__ == "__main__":
    sys.exit(main())
