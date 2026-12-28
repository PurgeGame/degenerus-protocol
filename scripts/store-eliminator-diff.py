#!/usr/bin/env python3
"""Writes the Yul optimizer's UnusedStoreEliminator removes from the deploy set.

Solidity bug SOL-2026-10 (UnusedStoreEliminatorStaleOverlap) lets that optimizer step remove a
needed storage or memory write. No source precondition rules it out, so the step's effect is
read from the compiler's own output: build the production contracts twice with optimized IR,
once with the default Yul step sequence (X, the deployed build) and once with the step removed
(Y), and compare. Every store statement in Y that X lacks was removed by the step.

    forge build contracts --skip test --extra-output irOptimized --out X_OUT --cache-path X_CACHE
    FOUNDRY_PROFILE=no_store_eliminator forge build contracts --skip test \\
        --extra-output irOptimized --out Y_OUT --cache-path Y_CACHE
    python3 scripts/store-eliminator-diff.py X_OUT Y_OUT [--verbose]

For each contract of the deployment profile, for the deployed and the creation code, and for
sstore, tstore and mstore, the ordered store statements of every Yul function are compared. A
removal is marked "superseded" when a store to the same location text sits next to it with only
arithmetic between them, and "read" otherwise. "read" means a person reads the Yul; it is not a
verdict. The report ends with a digest of the removal list, which docs/audit/COMPILER-BUGS.md
pins for the reviewed build.

Exit status: 0 when the comparison ran, 1 when X holds a store sequence Y cannot explain or an
artifact is missing.
"""

import argparse
import collections
import difflib
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OPS = ("sstore", "tstore", "mstore")
# What can observe a store before the one that supersedes it.
READS = {
    "sstore": r"\b(sload|call|callcode|delegatecall|staticcall|create2?|return|stop|selfdestruct)\(|\bleave\b|\b[a-z]+_[A-Za-z0-9_$]+\(",
    "tstore": r"\b(tload|call|callcode|delegatecall|staticcall|create2?|return|stop|selfdestruct)\(|\bleave\b|\b[a-z]+_[A-Za-z0-9_$]+\(",
    "mstore": r"\b(mload|keccak256|call|callcode|delegatecall|staticcall|create2?|return|revert|log[0-4]|mcopy|mstore8)\(|\bleave\b|\b[a-z]+_[A-Za-z0-9_$]+\(|\busr\$[A-Za-z0-9_$]+\(",
}
BUILTINS = {"keccak256", "add", "sub", "mul", "and", "or", "shl", "shr", "mload", "not"}


def strip_comments(ir):
    ir = re.sub(r"/\*.*?\*/", "", ir, flags=re.S)
    return re.sub(r"//[^\n]*", "", ir)


def split_objects(ir):
    """(creation code, deployed code) of an optimized IR object."""
    ir = strip_comments(ir)
    cut = ir.find('_deployed"')
    return (ir, "") if cut < 0 else (ir[:cut], ir[cut:])


def functions(code):
    """Yul function name -> text, plus "<main>" for the code outside every function."""
    out, pos = {}, 0
    for match in re.finditer(r"\bfunction\s+([A-Za-z0-9_$.]+)\s*\(", code):
        if match.start() < pos:
            continue
        depth, end = 0, code.find("{", match.end())
        while end < len(code):
            if code[end] == "{":
                depth += 1
            elif code[end] == "}":
                depth -= 1
                if depth == 0:
                    break
            end += 1
        out[match.group(1)] = code[match.start(): end + 1]
        pos = end + 1
    rest = code
    for text in out.values():
        rest = rest.replace(text, "")
    out["<main>"] = rest
    return out


def is_literal(text):
    return re.fullmatch(r"(0x[0-9a-fA-F]+|\d+)", text) is not None


def stores(text, op):
    """(start, end, location text) of every `op(location, value)` statement."""
    out = []
    for match in re.finditer(r"\b" + op + r"\(", text):
        depth, end, comma = 0, match.end(), None
        while end < len(text):
            char = text[end]
            if char == "(":
                depth += 1
            elif char == ")":
                if depth == 0:
                    break
                depth -= 1
            elif char == "," and depth == 0 and comma is None:
                comma = end
            end += 1
        out.append((match.start(), end + 1, re.sub(r"\s+", "", text[match.end(): comma if comma else end])))
    return out


def kinds(found):
    return [("literal", int(loc, 0)) if is_literal(loc) else ("variable",) for _, _, loc in found]


def same_location(a, b):
    return a == b or (is_literal(a) and is_literal(b) and int(a, 0) == int(b, 0))


def nothing_observes(gap, location, op):
    names = set(re.findall(r"[A-Za-z_$][A-Za-z0-9_$]*", location)) - BUILTINS
    reassigned = any(re.search(r"(?<![A-Za-z0-9_$])" + re.escape(n) + r"\s*(,[^\n:=]*)?:=", gap) for n in names)
    branches = re.search(r"\b(if|switch|for)\b", gap) is not None
    hashed = ("keccak256" in location or "mload" in location) and re.search(r"\bmstore8?\(", gap) is not None
    return not re.search(READS[op], gap) and not reassigned and not branches and not hashed


def compare(name, part, x_code, y_code, rows, problems):
    fx, fy = functions(x_code), functions(y_code)
    for op in OPS:
        for fn in sorted(set(fx) | set(fy)):
            tx, ty = fx.get(fn, ""), fy.get(fn, "")
            sx, sy = stores(tx, op), stores(ty, op)
            kx, ky = kinds(sx), kinds(sy)
            if kx == ky:
                continue
            for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, kx, ky, autojunk=False).get_opcodes():
                if tag == "equal":
                    continue
                if tag == "delete" or (tag == "replace" and (i2 - i1) > (j2 - j1)):
                    problems.append(f"{name} {part} {fn}: {op} sequence of X is not a subsequence of Y")
                    continue
                for j in range(j1 + (i2 - i1 if tag == "replace" else 0), j2):
                    location = sy[j][2]
                    before = next((k for k in range(j - 1, -1, -1) if same_location(sy[k][2], location)), None)
                    after = next((k for k in range(j + 1, len(sy)) if same_location(sy[k][2], location)), None)
                    superseded = (before is not None and nothing_observes(ty[sy[before][1]: sy[j][0]], location, op)) or (
                        after is not None and nothing_observes(ty[sy[j][1]: sy[after][0]], location, op))
                    rows.append((name, part, op, fn, j, location, "superseded" if superseded else "read"))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("x_out", type=Path, help="forge output of the default build, with irOptimized")
    parser.add_argument("y_out", type=Path, help="forge output of the build without the eliminator step")
    parser.add_argument("--profile", type=Path, default=ROOT / "deployments/glamsterdam.json")
    parser.add_argument("--verbose", action="store_true", help="list every removal, not only the ones to read")
    args = parser.parse_args()

    names = sorted({entry["contract"] for entry in json.loads(args.profile.read_text())["deployments"]})
    rows, problems = [], []
    for name in names:
        px = next(iter(sorted(args.x_out.glob(f"*/{name}.json"))), None)
        py = next(iter(sorted(args.y_out.glob(f"*/{name}.json"))), None)
        if px is None or py is None:
            problems.append(f"{name}: artifact missing in {'X' if px is None else 'Y'}")
            continue
        x_ir, y_ir = json.loads(px.read_text()).get("irOptimized"), json.loads(py.read_text()).get("irOptimized")
        if not x_ir or not y_ir:
            problems.append(f"{name}: no irOptimized in the artifact (build with --extra-output irOptimized)")
            continue
        for part, x_code, y_code in zip(("creation", "deployed"), split_objects(x_ir), split_objects(y_ir)):
            compare(name, part, x_code, y_code, rows, problems)

    totals = collections.Counter((part, op, verdict) for _, part, op, _, _, _, verdict in rows)
    print(f"contracts compared: {len(names)}")
    for part in ("deployed", "creation"):
        for op in OPS:
            done, read = totals[(part, op, "superseded")], totals[(part, op, "read")]
            print(f"{part:9s} {op}: {done + read:4d} removed, {done:4d} superseded by an adjacent store, {read:4d} to read")
    for name, part, op, fn, index, location, verdict in rows:
        if args.verbose or verdict == "read":
            print(f"  {verdict:10s} {name} {part} {fn} #{index}: {op}({location[:60]})")
    listing = "\n".join(sorted("|".join(map(str, row)) for row in rows))
    print(f"removal list sha256: {hashlib.sha256(listing.encode()).hexdigest()}")
    for problem in problems:
        print(f"FAIL {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
