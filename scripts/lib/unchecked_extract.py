#!/usr/bin/env python3
"""Enumerate every `unchecked { ... }` block in the main contract set, with a stable key.

An unchecked subtraction whose bound assumption is wrong is the canonical critical. The bounds
live in comments and in reviewers' heads; this extractor re-derives, from source, every
unchecked block in every deployed contract source, tagged with its enclosing
function and the block's first statement, so check-unchecked.sh can diff the live set against a
manifest that records the invariant keeping each block in range — and fail when a block is added,
moved or rewritten without that record.

Output: one record per block, TSV:
    <relpath>\t<function>\t<ordinal>\t<head>\t<lineno>
where ordinal is the block's 1-based position within its function and head is the block's first
non-empty statement (whitespace-collapsed, comments stripped, at most 90 chars).

Scope: SCOPE_FILES (env, comma-separated) or every .sol file under CONTRACTS_DIR except
interfaces/, test/ and mocks/. Comments and strings are masked before matching.
"""
import os
from pathlib import Path
import re
import sys

CONTRACTS_DIR = os.environ.get("CONTRACTS_DIR", "contracts")
# Every deployed contract source is in scope (all of contracts/ except interfaces/ and the test-only
# helpers in test/ and mocks/), so no unchecked block escapes the census.
DEFAULT_SCOPE = sorted(
    p.relative_to(CONTRACTS_DIR).as_posix()
    for p in Path(CONTRACTS_DIR).rglob("*.sol")
    if p.relative_to(CONTRACTS_DIR).parts[0] not in ("interfaces", "test", "mocks")
)

SCOPE = [s.strip() for s in os.environ.get("SCOPE_FILES", "").split(",") if s.strip()] or DEFAULT_SCOPE

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from external_call_extract import strip_comments_and_strings  # noqa: E402

FN_RE = re.compile(r"\b(?:function\s+([A-Za-z_][A-Za-z0-9_]*)|(constructor)|(receive)\s*\(|(fallback)\s*\(|modifier\s+([A-Za-z_]\w*))")
UNCHECKED_RE = re.compile(r"\bunchecked\s*\{")


def enclosing(masked, pos):
    """Name of the function whose body contains offset `pos` (brace-depth scan)."""
    depth = 0
    pending = None
    stack = []
    sigs = [(m.start(), m.group(1) or m.group(2) or m.group(3) or m.group(4) or m.group(5)) for m in FN_RE.finditer(masked)]
    si = 0
    for i, ch in enumerate(masked):
        while si < len(sigs) and sigs[si][0] <= i:
            pending = sigs[si][1]
            si += 1
        if i == pos:
            for d, n in reversed(stack):
                if n:
                    return n
            return ""
        if ch == "{":
            depth += 1
            stack.append((depth, pending))
            pending = None
        elif ch == "}":
            if stack and stack[-1][0] == depth:
                stack.pop()
            depth -= 1
        elif ch == ";":
            pending = None
    return ""


def block_body(masked, open_pos):
    depth = 0
    for j in range(open_pos, len(masked)):
        if masked[j] == "{":
            depth += 1
        elif masked[j] == "}":
            depth -= 1
            if depth == 0:
                return masked[open_pos + 1 : j]
    return masked[open_pos + 1 :]


def main():
    rows = []
    for rel in SCOPE:
        path = os.path.join(CONTRACTS_DIR, rel)
        if not os.path.exists(path):
            sys.stderr.write(f"WARN: missing {rel}\n")
            continue
        raw = open(path, encoding="utf-8").read()
        masked = strip_comments_and_strings(raw)
        per_fn = {}
        for m in UNCHECKED_RE.finditer(masked):
            open_pos = m.end() - 1
            fn = enclosing(masked, open_pos)
            per_fn[fn] = per_fn.get(fn, 0) + 1
            body = block_body(masked, open_pos)
            head = re.sub(r"\s+", " ", body.strip().split(";")[0]).strip()[:90]
            ln = masked.count("\n", 0, m.start()) + 1
            rows.append((rel, fn, per_fn[fn], head, ln))
    rows.sort(key=lambda r: (r[0], r[4]))
    for r in rows:
        print("\t".join(str(x) for x in r))


if __name__ == "__main__":
    main()
