#!/usr/bin/env python3
"""Compiler known-bug gate.

Solidity publishes the bugs known to affect each release in docs/bugs_by_version.json.
This gate pins the reviewed release and the bugs reviewed for it, and re-checks from
source the precondition of each one that the contracts are stated not to meet.

Fails when:
  - foundry.toml, hardhat.config.js or any contracts/ pragma names another release;
  - a reviewed bug's precondition appears in contracts/ or in the build configuration;
  - the contract sources differ from the build reviewed for a bug that no source precondition
    rules out;
  - with --online, Solidity's published list for the release differs from REVIEWED.
"""

import argparse
import hashlib
import json
import re
import sys
import tomllib
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PUBLISHED = "https://raw.githubusercontent.com/argotorg/solidity/develop/docs/bugs_by_version.json"

# Release -> the published bug names reviewed for it, each with the check that covers it.
REVIEWED = {
    "0.8.38": {
        # SOL-2026-8, fixed in 0.8.39. A storage-to-storage copy whose target contains its
        # source corrupts the source; it needs a struct type that contains a dynamically
        # sized array of its own type, directly or through other structs.
        "OverlappingRecursiveStorageStructCopyCorruption": "recursive_struct_arrays",
        "OverlappingRecursiveStorageStructCopyCorruptionViaIR": "recursive_struct_arrays",
        # SOL-2026-9, fixed in 0.9.0. abi.decode of a static array aliases its input under ABI
        # coder v1 in the legacy pipeline only; via IR compiles with ABI coder v2.
        "ABIDecodeStaticArrayMemoryAliasing": "abi_coder_v2_via_ir",
        # SOL-2026-10, no fixed release. The Yul optimizer's UnusedStoreEliminator can remove a
        # needed storage or memory write whose location depends on a reassigned variable or on
        # one declared inside a loop. The Yul optimizer is on, so no source precondition rules
        # it out: every write the step removes from the deploy set is reviewed against a build
        # without the step (docs/audit/COMPILER-BUGS.md), and that review holds for exactly the
        # contract sources pinned below.
        "UnusedStoreEliminatorStaleOverlap": "store_eliminator_review",
    },
}

# sha256 over the sorted contracts/ lines of docs/audit/source-sha256.txt at the reviewed build.
STORE_ELIMINATOR_REVIEWED = "8867fbe9c6d13acf652f64bb77d46f591349a79d82f785487f8a0aa275d150e1"

COMMENTS = re.compile(r"//[^\n]*|/\*.*?\*/", re.S)
STRUCT = re.compile(r"\bstruct\s+(\w+)\s*\{(.*?)\}", re.S)


def sources():
    return sorted((ROOT / "contracts").rglob("*.sol"))


def pinned_versions():
    found = {}
    toml = (ROOT / "foundry.toml").read_text()
    for value in re.findall(r'^\s*solc_version\s*=\s*"([^"]+)"', toml, re.M):
        found.setdefault(value, []).append("foundry.toml")
    hardhat = (ROOT / "hardhat.config.js").read_text()
    for value in re.findall(r'version:\s*"(\d+\.\d+\.\d+)"', hardhat):
        found.setdefault(value, []).append("hardhat.config.js")
    for path in sources():
        for value in re.findall(r"^pragma solidity\s+([^;]+);", path.read_text(), re.M):
            found.setdefault(value.strip(), []).append(str(path.relative_to(ROOT)))
    return found


def recursive_struct_arrays():
    """Struct types that reach themselves through at least one dynamic array member."""
    members = {}
    where = {}
    for path in sources():
        text = COMMENTS.sub("", path.read_text())
        for name, body in STRUCT.findall(text):
            members.setdefault(name, []).extend(m.strip() for m in body.split(";") if m.strip())
            where.setdefault(name, str(path.relative_to(ROOT)))
    names = set(members)
    edges = {}
    for name, fields in members.items():
        for field in fields:
            declared = field.rsplit(None, 1)[0] if " " in field else field
            for other in names:
                if re.search(r"(?<![\w.])" + re.escape(other) + r"\b", declared):
                    dynamic = bool(re.search(re.escape(other) + r"(\s*\[\d*\])*\s*\[\s*\]", declared))
                    edges.setdefault(name, set()).add((other, dynamic))
    hits = []
    for start in sorted(names):
        stack = [(start, False)]
        seen = set()
        while stack:
            node, through_dynamic = stack.pop()
            for other, dynamic in edges.get(node, ()):
                reached = through_dynamic or dynamic
                if other == start and reached:
                    hits.append(f"{start} ({where[start]})")
                    stack = []
                    break
                if (other, reached) not in seen:
                    seen.add((other, reached))
                    stack.append((other, reached))
    return hits, f"none of {len(names)} struct types"


def abi_coder_v2_via_ir():
    """Both build configurations compile via IR, and no source selects ABI coder v1."""
    hits = []
    default = tomllib.loads((ROOT / "foundry.toml").read_text()).get("profile", {}).get("default", {})
    if default.get("via_ir") is not True:
        hits.append("foundry.toml [profile.default] does not set via_ir = true")
    if not re.search(r"\bviaIR:\s*true\b", (ROOT / "hardhat.config.js").read_text()):
        hits.append("hardhat.config.js does not set viaIR: true")
    files = sources()
    for path in files:
        if re.search(r"^\s*pragma\s+abicoder\s+v1\b", COMMENTS.sub("", path.read_text()), re.M):
            hits.append(f"{path.relative_to(ROOT)} selects abicoder v1")
    return hits, f"via IR in both build configurations, no abicoder v1 pragma in {len(files)} sources"


def contracts_digest():
    lines = []
    for line in (ROOT / "docs/audit/source-sha256.txt").read_text().splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].lstrip("*").startswith("contracts/"):
            lines.append(line)
    return hashlib.sha256("\n".join(sorted(lines)).encode()).hexdigest(), len(lines)


def store_eliminator_review():
    """The contract sources are the ones whose removed writes were reviewed."""
    digest, count = contracts_digest()
    if digest != STORE_ELIMINATOR_REVIEWED:
        return [f"the contracts in docs/audit/source-sha256.txt ({digest}) differ from the reviewed build; "
                "rerun scripts/store-eliminator-diff.py as docs/audit/COMPILER-BUGS.md describes, review "
                "every removed write, then update STORE_ELIMINATOR_REVIEWED"], ""
    return [], f"{count} contract sources equal the build reviewed in docs/audit/COMPILER-BUGS.md"


CHECKS = {
    "recursive_struct_arrays": recursive_struct_arrays,
    "abi_coder_v2_via_ir": abi_coder_v2_via_ir,
    "store_eliminator_review": store_eliminator_review,
}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--online", action="store_true", help="compare REVIEWED with Solidity's published list")
    args = parser.parse_args()
    failures = []

    versions = pinned_versions()
    if len(versions) != 1:
        failures.append("more than one compiler release is named: " + ", ".join(
            f"{v} ({len(files)} files, e.g. {files[0]})" for v, files in sorted(versions.items())))
    version = next(iter(versions)) if versions else ""
    if version not in REVIEWED:
        failures.append(f"release {version or '<none>'} has no reviewed bug list; read {PUBLISHED} and add it to REVIEWED")
    reviewed = REVIEWED.get(version, {})

    for check in sorted(set(reviewed.values())):
        hits, summary = CHECKS[check]()
        bugs = ", ".join(sorted(name for name, c in reviewed.items() if c == check))
        if hits:
            failures.append(f"{check}: {'; '.join(hits)} ({bugs})")
        else:
            print(f"ok   {check}: {summary} ({bugs})")

    if args.online and version:
        with urllib.request.urlopen(PUBLISHED, timeout=30) as response:
            published = set(json.load(response).get(version, {}).get("bugs", []))
        if published != set(reviewed):
            failures.append(f"published bugs for {version} differ from REVIEWED: "
                            f"unreviewed {sorted(published - set(reviewed))}, withdrawn {sorted(set(reviewed) - published)}")
        else:
            print(f"ok   published list for {version} equals the reviewed list ({len(published)} entries)")

    for failure in failures:
        print(f"FAIL {failure}", file=sys.stderr)
    if failures:
        return 1
    print(f"compiler {version}: {len(reviewed)} published bug entries reviewed, none affects the reviewed build")
    return 0


if __name__ == "__main__":
    sys.exit(main())
