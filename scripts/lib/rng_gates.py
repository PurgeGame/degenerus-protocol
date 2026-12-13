"""Shared helpers for the randomness completeness gates (check-rng-entries.py, check-rng-inputs.py).

The facts come from scripts/lib/rng_flow.py (SlithIR analysis of a Foundry build). They are cached
in the build directory by source digest, so both gates share one analysis run.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HANDLERS = ("test/fuzz/handlers/AnyInputHandler.sol", "test/fuzz/handlers/RngTwinHandler.sol")

RED = "\033[0;31m"
GREEN = "\033[0;32m"
NC = "\033[0m"


def load_facts(args) -> dict:
    """Facts from --facts, else computed (and cached) from the build directory."""
    if getattr(args, "facts", None):
        return json.loads(Path(args.facts).read_text())
    if not getattr(args, "out", None):
        sys.exit("give a Foundry build directory (forge build --skip test --build-info) or --facts")
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import rng_flow  # noqa: E402  (imports Slither)

    return rng_flow.compute_facts(Path(args.out).resolve(), ROOT)


def read_tsv(path: Path) -> list[list[str]]:
    rows = []
    for line in path.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        cols = line.split("\t")
        if cols[0] in ("CLASS", "ENTRY"):
            continue
        rows.append(cols)
    return rows


_FILE_FUNCS: dict[str, dict[str, str]] = {}


def file_functions(path: Path) -> dict[str, str]:
    """Functions defined in a Solidity file; a name inside a comment or a string does not count."""
    key = str(path.resolve())
    if key not in _FILE_FUNCS:
        _FILE_FUNCS[key] = solidity_functions(path.read_text()) if path.is_file() else {}
    return _FILE_FUNCS[key]


def strip_comments_strings(text: str) -> str:
    """Comments and the contents of string literals blanked (line breaks kept)."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join(ch if ch == "\n" else " " for ch in text[i:j]))
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            out.append(c + " " * (min(j, n) - i - 1) + (c if j < n else ""))
            i = j + 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def solidity_functions(text: str) -> dict[str, str]:
    """name -> body text for every function in a Solidity source (brace matched). Definitions and
    braces are read with comments and string literals blanked (a name inside either never counts);
    the bodies keep their original text (signature strings in calls stay visible)."""
    out = {}
    raw = text
    text = strip_comments_strings(raw)
    for m in re.finditer(r"\bfunction\s+(\w+)\s*\(", text):
        start = text.find("{", m.end())
        semi = text.find(";", m.end())
        if start < 0 or (0 <= semi < start):
            continue
        depth, i = 0, start
        while i < len(text):
            c = text[i]
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out.setdefault(m[1], raw[m.start():i + 1])
    return out


def handler_targets(text: str) -> dict[str, str]:
    """Handler address names -> deployment keys (`address(game)` and `game` are the Game)."""
    names = {"address(game)": "GAME", "game": "GAME"}
    for m in re.finditer(r"address\s+internal\s+constant\s+(\w+)\s*=\s*ContractAddresses\.(\w+)", text):
        names[m[1]] = m[2]
    return names


def door_calls(root: Path = ROOT) -> dict[tuple[str, str], list[str]]:
    """(deployment key, signature) -> handler doors (`file::function`) whose body sends it."""
    out: dict[tuple[str, str], list[str]] = {}
    targets = {}
    for rel in HANDLERS:
        p = root / rel
        if p.is_file():
            targets.update(handler_targets(p.read_text()))
    for rel in HANDLERS:
        p = root / rel
        if not p.is_file():
            continue
        for name, body in solidity_functions(p.read_text()).items():
            for m in re.finditer(r"_call\(\s*[^,]+,\s*([\w().]+)\s*,[^;]*?encodeWithSignature\(\s*\"([^\"]+)\"",
                                 body, re.S):
                key = targets.get(m[1].strip())
                if key:
                    out.setdefault((key, m[2]), []).append(f"{rel}::{name}")
    return out


def _hints(key: str) -> list[str]:
    parts = [p for p in key.lower().split("_") if p]
    out = {p for p in parts if len(p) >= 4} | {key.lower().replace("_", "")} | {p[:3] for p in parts if len(p) >= 3}
    return sorted(out)


def test_calls(root: Path, ref: str, signature: str, key: str | None = None) -> bool:
    """`path::test` exists and its body calls the entry: the signature string, or
    `<receiver>.<name>(` with a receiver that names the contract (when `key` is given)."""
    if "::" not in ref:
        return False
    rel, fn = ref.split("::", 1)
    body = file_functions(root / rel).get(fn)
    if body is None:
        return False
    if "handlers/" in rel and "_call(" in body:
        # a handler door: the call must go to this entry's contract
        return key is None or any(r == f"{rel}::{fn}" for r in door_calls(root).get((key, signature), []))
    if f'"{signature}"' in body:
        return True
    if signature in ("receive()", "fallback()"):
        for m in re.finditer(r"address\((\w+)\)\.call\{value:[^}]*\}\(\s*\"\"\s*\)", body):
            if key is None or any(h in m[1].lower() for h in _hints(key)):
                return True
        return False
    name = signature.split("(")[0]
    for m in re.finditer(rf"([\w\]\[]+)\)?\s*\.{re.escape(name)}\s*[({{]", body):
        recv = m[1].lower()
        if key is None or any(h in recv for h in _hints(key)):
            return True
    return False


def test_exists(root: Path, ref: str) -> bool:
    if "::" not in ref:
        return False
    rel, fn = ref.split("::", 1)
    return fn in file_functions(root / rel)
