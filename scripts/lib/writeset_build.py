"""Compiler front end of the storage write-set tool (scripts/rng-writeset.py).

Produces, for one deployment profile, solc's own AST and storage layouts of the production sources:
a scratch copy of the tree's committed state (git archive) is switched to the profile with the repo's
generator (scripts/select-profile.js, no address pins), then compiled with the pinned solc asking
only for the AST, ABI, method identifiers and storage layouts (no code generation, so no via-IR
cost). A second compile adds one generated contract holding a state variable of every struct type,
so solc also lays out the structs that are only reached through raw slots (the ERC-7201 namespaces).
Nothing here edits the tree itself.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
import io
from pathlib import Path

SOLC_VERSION = "0.8.38"
EVM_VERSION = "osaka"
HELPER = "contracts/__writeset_struct_layouts.sol"
HELPER_CONTRACT = "__WritesetStructLayouts"


def solc_binary() -> str:
    """The pinned compiler (svm's copy, else a `solc` on PATH of the same version)."""
    p = Path.home() / ".svm" / SOLC_VERSION / f"solc-{SOLC_VERSION}"
    if p.is_file():
        return str(p)
    exe = shutil.which("solc")
    if exe:
        v = subprocess.run([exe, "--version"], capture_output=True, text=True).stdout
        if f"Version: {SOLC_VERSION}+" in v:
            return exe
    raise RuntimeError(f"solc {SOLC_VERSION} not found (expected {p})")


MANIFEST = "docs/audit/source-sha256.txt"
SOURCE_DIGEST_FILE = "SOURCE-DIGEST"


def contracts_digest(manifest_text: str) -> tuple[str, int]:
    """(sha256 over the sorted contracts/ lines of the source manifest, number of lines): the pin
    scripts/check-compiler-bugs.py keeps in STORE_ELIMINATOR_REVIEWED, computed the same way."""
    lines = []
    for line in manifest_text.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].lstrip("*").startswith("contracts/"):
            lines.append(line)
    return hashlib.sha256("\n".join(sorted(lines)).encode()).hexdigest(), len(lines)


def source_digest(root: Path, rev: str = "HEAD") -> str:
    """The text of the SOURCE-DIGEST file for `rev`: the contracts digest of the manifest committed
    there, after checking that every contracts/ file committed at `rev` has the hash the manifest
    lists (the table is evidence for exactly those sources)."""
    def show(path):
        return subprocess.run(["git", "-C", str(root), "show", f"{rev}:{path}"], capture_output=True,
                              check=True).stdout
    manifest = show(MANIFEST).decode()
    for line in manifest.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].lstrip("*").startswith("contracts/"):
            if hashlib.sha256(show(parts[1].lstrip("*"))).hexdigest() != parts[0]:
                raise RuntimeError(f"{parts[1]} at {rev} differs from {MANIFEST}: commit the manifest "
                                   "update before building the write-set table")
    digest, n = contracts_digest(manifest)
    return (f"contracts-sha256 {digest}\ncontract-files {n}\nmanifest {MANIFEST}\n")


def parse_source_digest(text: str) -> dict:
    return dict(line.split(None, 1) for line in text.splitlines() if line.strip())


def node_modules_of(root: Path) -> Path:
    """node_modules for the OpenZeppelin imports: the tree's own, else the main checkout's (a git
    worktree shares no untracked files)."""
    for cand in (root / "node_modules",):
        if (cand / "@openzeppelin").is_dir():
            return cand.resolve()
    common = subprocess.run(["git", "-C", str(root), "rev-parse", "--git-common-dir"], capture_output=True,
                            text=True, check=True).stdout.strip()
    main = (root / common).resolve().parent / "node_modules"
    if (main / "@openzeppelin").is_dir():
        return main.resolve()
    raise RuntimeError("no node_modules with @openzeppelin found")


def scratch_tree(root: Path, rev: str, profile: str, work: Path) -> Path:
    """A copy of `rev` switched to `profile` by scripts/select-profile.js (no pins). Cached by rev."""
    sha = subprocess.run(["git", "-C", str(root), "rev-parse", rev], capture_output=True, text=True,
                         check=True).stdout.strip()
    dst = work / f"tree-{sha[:12]}-{profile}"
    stamp = dst / ".writeset-ready"
    if stamp.is_file():
        return dst
    if dst.exists():
        shutil.rmtree(dst)
    dst.mkdir(parents=True)
    blob = subprocess.run(["git", "-C", str(root), "archive", "--format=tar", sha], capture_output=True,
                          check=True).stdout
    with tarfile.open(fileobj=io.BytesIO(blob)) as tf:
        tf.extractall(dst, filter="data")
    nm = node_modules_of(root)
    (dst / "node_modules").symlink_to(nm)
    env = dict(os.environ, PROFILE=profile)
    r = subprocess.run(["node", "scripts/select-profile.js", "--no-pins"], cwd=dst, env=env,
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"select-profile failed for {profile}:\n{r.stdout}\n{r.stderr}")
    stamp.write_text(sha + "\n")
    return dst


def production_sources(tree: Path) -> list[str]:
    out = []
    for p in sorted((tree / "contracts").rglob("*.sol")):
        rel = p.relative_to(tree).as_posix()
        if rel.startswith(("contracts/mocks/", "contracts/test/")) or rel == HELPER:
            continue
        out.append(rel)
    return out


def _run_solc(tree: Path, sources: list[str], extra: dict | None = None) -> dict:
    nm = (tree / "node_modules").resolve()
    std = {
        "language": "Solidity",
        "sources": {s: {"urls": [s]} for s in sources},
        "settings": {
            "remappings": ["@openzeppelin/=node_modules/@openzeppelin/"],
            "evmVersion": EVM_VERSION,
            "optimizer": {"enabled": False},
            "outputSelection": {"*": {"": ["ast"], "*": ["abi", "storageLayout", "evm.methodIdentifiers"]}},
        },
    }
    if extra:
        for k, v in extra.items():
            std["sources"][k] = {"content": v}
    r = subprocess.run([solc_binary(), "--standard-json", "--base-path", str(tree),
                        "--allow-paths", f"{tree},{nm}"], cwd=tree, input=json.dumps(std),
                       capture_output=True, text=True)
    if r.returncode != 0 and not r.stdout:
        raise RuntimeError(f"solc failed: {r.stderr}")
    out = json.loads(r.stdout)
    errs = [e for e in out.get("errors", []) if e.get("severity") == "error"]
    if errs:
        raise RuntimeError("solc errors:\n" + "\n".join(e.get("formattedMessage", e.get("message", "")) for e in errs))
    return out


def struct_helper_source(out: dict) -> str:
    """One contract with a state variable of every struct type declared in the compiled sources."""
    lines = ["// SPDX-License-Identifier: UNLICENSED", f"pragma solidity {SOLC_VERSION};"]
    decls = []
    for i, (path, unit) in enumerate(sorted(out["sources"].items())):
        if not path.startswith("contracts/"):
            continue
        ast = unit["ast"]
        names = []
        for n in ast.get("nodes", []):
            if n.get("nodeType") == "StructDefinition":
                names.append(n["name"])
            elif n.get("nodeType") == "ContractDefinition":
                for m in n.get("nodes", []):
                    if m.get("nodeType") == "StructDefinition":
                        names.append(f"{n['name']}.{m['name']}")
        if names:
            alias = f"F{i}"
            lines.append(f'import * as {alias} from "{path}";')
            for nm in names:
                decls.append(f"    {alias}.{nm} internal s{len(decls)};")
    lines.append(f"contract {HELPER_CONTRACT} {{")
    lines += decls
    lines.append("}")
    return "\n".join(lines) + "\n"


def build(root: Path, profile: str, work: Path, rev: str = "HEAD") -> dict:
    """{"profile", "tree", "rev", "digest", "deployments", "output"}: solc output for the profile's
    production sources plus the struct layouts (cached in work by tree digest)."""
    work.mkdir(parents=True, exist_ok=True)
    tree = scratch_tree(root, rev, profile, work)
    srcs = production_sources(tree)
    h = hashlib.sha256()
    for s in srcs:
        h.update(s.encode())
        h.update((tree / s).read_bytes())
    dep = tree / "deployments" / f"{profile}.json"
    h.update(dep.read_bytes())
    digest = h.hexdigest()
    cache = work / f"build-{profile}-{digest[:16]}.json"
    if cache.is_file():
        return json.loads(cache.read_text())
    # one compile holds everything: AST ids are only consistent within a compile
    first = _run_solc(tree, srcs)
    out = _run_solc(tree, srcs, extra={HELPER: struct_helper_source(first)})
    out["struct_layouts"] = out["contracts"][HELPER][HELPER_CONTRACT]["storageLayout"]
    res = {"profile": profile, "tree": str(tree), "rev": (tree / ".writeset-ready").read_text().strip(),
           "digest": digest, "deployments": json.loads(dep.read_text()), "output": out}
    cache.write_text(json.dumps(res))
    return res


def build_files(tree: Path, files: dict[str, str]) -> dict:
    """Compile a self-test fixture: {path: content} under a temporary tree (no profile, no OZ)."""
    tree.mkdir(parents=True, exist_ok=True)
    nm = tree / "node_modules"
    if not nm.exists():
        (nm / "@openzeppelin").mkdir(parents=True)
    for p, c in files.items():
        f = tree / p
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(c)
    out = _run_solc(tree, sorted(files))
    helper = struct_helper_source(out)
    if "internal s0;" in helper:
        out = _run_solc(tree, sorted(files), extra={HELPER: helper})
        out["struct_layouts"] = out["contracts"][HELPER][HELPER_CONTRACT]["storageLayout"]
    else:
        out["struct_layouts"] = {"storage": [], "types": {}}
    return out
