#!/usr/bin/env python3
"""Enumerate every external call site in the advance-chain contract set.

The liveness pillar requires that no transaction the game needs in order to progress can
revert or exceed the per-transaction gas cap. `advanceGame` is that transaction: it
delegatecalls the game's own modules and calls a ring of satellites (Coinflip, the craps
table, quests, sDGNRS, the charity resolver, the VRF coordinator ...). Every one of those
calls is either wrapped in try/catch, or made bare on the argument that the callee cannot
revert. That argument has lived in prose (per-site comments and a hand-kept map). This
extractor is the source-of-truth half of a drift gate: it re-derives, from source, every
external call expression in the crank's file set, tagged with its enclosing function and
its wrapping, so check-advance-calls.sh can diff the live set against the classified
manifest and fail when a new (unclassified) call appears on the crank.

Output: one record per call site, TSV:
    <relpath>\t<function>\t<callee>\t<mode>\t<lineno>\t<code>
where
    callee  is `Iface.fn` for an interface-cast or interface-typed-instance call,
            `delegatecall:Iface.fn` for a selector-bound delegatecall,
            `lowlevel:<kind>` for `.call/.staticcall/.delegatecall` without a selector,
            `yul:<kind>` for a `call/staticcall/delegatecall` opcode inside assembly,
            `new:<Contract>` for a creation.
    mode    is BARE (unwrapped) or TRY (the expression sits directly under `try`).
Deterministic ordering (path, line).

Scope: the files named in SCOPE_FILES (env override, comma-separated, relative to
CONTRACTS_DIR). Default = the game facade and its storage base, every file under modules/,
the craps table and jackpot battle sources, and BoundedCall.

Text-level analysis, not a compiler pass. Comment and string content is masked before
matching so prose mentions never count; brace depth gives the enclosing function; the
`try` detection looks at the statement head. It is deliberately over-inclusive: every
syntactic call is reported and the manifest records the reviewed reachability judgement.
"""

import os
from pathlib import Path
import re
import sys

from rng_window_extract import strip_comments_and_strings

CONTRACTS_DIR = os.environ.get("CONTRACTS_DIR", "contracts")

DEFAULT_SCOPE = [
    "CrapsBattle.sol",
    "JackpotBattle.sol",
    "storage/CrapsBattleStorage.sol",
    "libraries/JackpotBattleFieldLib.sol",
    "DegenerusGame.sol",
    "storage/DegenerusGameStorage.sol",
]

# New consolidated components cannot silently escape the source census.
DEFAULT_SCOPE = sorted(set(DEFAULT_SCOPE) | {"modules/" + p.name for p in Path(CONTRACTS_DIR, "modules").glob("*.sol")}
                       | {"libraries/BoundedCall.sol"})

SCOPE_FILES = DEFAULT_SCOPE
if os.environ.get("SCOPE_FILES"):
    SCOPE_FILES = [s.strip() for s in os.environ["SCOPE_FILES"].split(",") if s.strip()]


FN_RE = re.compile(
    r"\b(function\s+([A-Za-z_][A-Za-z0-9_]*)|constructor|receive|fallback|modifier\s+([A-Za-z_][A-Za-z0-9_]*))\b"
)
IFACE_DECL_RE = re.compile(
    r"\b(I[A-Za-z][A-Za-z0-9_]*)\s+(?:internal|private|public)?\s*(?:constant|immutable)?\s*([a-zA-Z_][A-Za-z0-9_]*)\s*(?:=|;)"
)
CAST_CALL_RE = re.compile(
    r"\b(I[A-Za-z][A-Za-z0-9_]*)\s*\(([^()]*(?:\([^()]*\))?[^()]*)\)\s*\.\s*([a-zA-Z_][A-Za-z0-9_]*)\s*(?:\{[^}]*\}\s*)?\("
)
LOWLEVEL_RE = re.compile(r"\.(call|delegatecall|staticcall)\s*(?:\{[^}]*\}\s*)?\(")
SELECTOR_RE = re.compile(r"\b(I[A-Za-z][A-Za-z0-9_]*)\s*\.\s*([a-zA-Z_][A-Za-z0-9_]*)\s*\.\s*selector\b")
YUL_RE = re.compile(r"\b(call|staticcall|delegatecall)\s*\(")
NEW_RE = re.compile(r"\bnew\s+([A-Z][A-Za-z0-9_]*)\s*(?:\{[^}]*\}\s*)?\(")
BOUNDED_RE = re.compile(r"\bBoundedCall\.(callRemaining|callValueRemaining|staticcallRemaining|staticWordRemaining)\s*\(")


def enclosing_functions(masked: str):
    """Map each line to its enclosing function name via brace-depth tracking."""
    fn_at_line = {}
    depth = 0
    stack = []  # (depth_when_opened, name)
    pending = None
    lines = masked.split("\n")
    for ln, line in enumerate(lines, 1):
        m = FN_RE.search(line)
        if m and depth <= 1 and pending is None:
            name = m.group(2) or m.group(3) or m.group(1)
            pending = name
        current = stack[-1][1] if stack else ""
        fn_at_line[ln] = current if current else (pending or "")
        for ch in line:
            if ch == "{":
                if pending is not None:
                    stack.append((depth, pending))
                    pending = None
                depth += 1
            elif ch == "}":
                depth -= 1
                if stack and stack[-1][0] == depth:
                    stack.pop()
        if pending is not None and ";" in line and "{" not in line:
            pending = None  # abstract declaration without a body
    return fn_at_line


def assembly_lines(masked: str):
    """Set of line numbers inside `assembly { ... }` blocks."""
    inside = set()
    depth = 0
    in_asm = False
    asm_depth = 0
    for ln, line in enumerate(masked.split("\n"), 1):
        i = 0
        while i < len(line):
            if not in_asm and line.startswith("assembly", i) and re.match(r"assembly\b", line[i:]):
                j = line.find("{", i)
                if j != -1:
                    in_asm = True
                    asm_depth = depth
                    depth += 1
                    inside.add(ln)
                    i = j + 1
                    continue
            ch = line[i]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if in_asm and depth == asm_depth:
                    in_asm = False
            i += 1
        if in_asm:
            inside.add(ln)
    return inside


def load(relpath: str):
    path = os.path.join(CONTRACTS_DIR, relpath)
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


def main():
    instances = {}  # name -> Iface
    for rel in SCOPE_FILES:
        p = os.path.join(CONTRACTS_DIR, rel)
        if not os.path.exists(p):
            continue
        masked = strip_comments_and_strings(load(rel))
        for m in IFACE_DECL_RE.finditer(masked):
            instances[m.group(2)] = m.group(1)
    inst_re = None
    if instances:
        names = "|".join(sorted(map(re.escape, instances), key=len, reverse=True))
        inst_re = re.compile(r"(?<![A-Za-z0-9_.])(" + names + r")\s*\.\s*([a-zA-Z_][A-Za-z0-9_]*)\s*(?:\{[^}]*\}\s*)?\(")

    records = []
    for rel in SCOPE_FILES:
        p = os.path.join(CONTRACTS_DIR, rel)
        if not os.path.exists(p):
            sys.stderr.write(f"WARN: scope file missing: {rel}\n")
            continue
        raw = load(rel)
        masked = strip_comments_and_strings(raw)
        fn_at = enclosing_functions(masked)
        asm = assembly_lines(masked)
        lines = masked.split("\n")
        raw_lines = raw.split("\n")
        # Matching runs over whole texts, so a call wrapped across lines is still one match.
        sol = "\n".join("" if ln in asm else line for ln, line in enumerate(lines, 1))
        yul = "\n".join(line if ln in asm else "" for ln, line in enumerate(lines, 1))
        by_line = {}

        def add(text, pos, callee):
            ln = text.count("\n", 0, pos) + 1
            by_line.setdefault(ln, []).append((pos - text.rfind("\n", 0, pos) - 1, callee))

        for m in YUL_RE.finditer(yul):
            add(yul, m.start(), f"yul:{m.group(1)}")
        for m in CAST_CALL_RE.finditer(sol):
            add(sol, m.start(), f"{m.group(1)}.{m.group(3)}")
        if inst_re:
            for m in inst_re.finditer(sol):
                add(sol, m.start(), f"{instances[m.group(1)]}.{m.group(2)}")
        for m in BOUNDED_RE.finditer(sol):
            add(sol, m.start(), "bounded:" + m.group(1))
        for m in LOWLEVEL_RE.finditer(sol):
            kind = m.group(1)
            # Selector-bound delegatecall: look ahead within the statement for I*.fn.selector.
            ln = sol.count("\n", 0, m.start()) + 1
            col = m.start() - sol.rfind("\n", 0, m.start()) - 1
            window = "\n".join(lines[ln - 1 : min(len(lines), ln + 3)])
            sm = SELECTOR_RE.search(window[col:]) if kind == "delegatecall" else None
            add(sol, m.start(), f"delegatecall:{sm.group(1)}.{sm.group(2)}" if sm else f"lowlevel:{kind}")
        for m in NEW_RE.finditer(sol):
            add(sol, m.start(), f"new:{m.group(1)}")

        for ln, found in sorted(by_line.items()):
            fn = fn_at.get(ln, "")
            line = lines[ln - 1]
            # Wrapping: the statement head (previous lines up to ';' or '{' + this line prefix).
            head = ""
            k = ln - 2
            while k >= 0 and not re.search(r"[;{}]\s*$", lines[k]):
                head = lines[k] + "\n" + head
                k -= 1
            for col, callee in sorted(found):
                prefix = head + line[:col]
                mode = "TRY" if re.search(r"\btry\s+[^;{}]*$", prefix) else "BARE"
                code = raw_lines[ln - 1].strip()
                records.append((rel, fn, callee, mode, ln, code))
    records.sort(key=lambda r: (r[0], r[4], r[2]))
    for r in records:
        print("\t".join(str(x) for x in r))


if __name__ == "__main__":
    main()
