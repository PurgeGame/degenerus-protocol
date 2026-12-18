#!/usr/bin/env python3
"""Install the solvers scripts/halmos-xsolver.sh needs into Halmos's own cache (~/.halmos/solvers).

Uses Halmos's pinned, checksum-verified downloads for bitwuzla and cvc5 and skips a solver that is already
cached. Needs HALMOS_ALLOW_DOWNLOAD=1 when a download is required. z3 comes from the z3-solver wheel that
halmos depends on, so it is only checked here.
"""
import os
import shutil
import sys

from halmos.solvers import SOLVERS, binary_path_in_cache, install_solver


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
    z3 = shutil.which("z3")
    if z3:
        print(f"z3: {z3}")
    else:
        print("z3: not on PATH (pip install halmos==0.3.3 provides it)", file=sys.stderr)
        status = 1
    return status


if __name__ == "__main__":
    sys.exit(main())
