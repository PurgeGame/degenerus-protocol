#!/usr/bin/env python3
"""Storage layouts of the ERC-7201 namespaced roots, by solc itself.

For each namespace (NAMESPACES) this compiles a helper contract whose only state variable (slot 0)
is the namespace struct, with the repo's solc (foundry.toml solc_version), asks solc for its
storage layout, and writes scripts/layout/namespaced/<KEY>.json: the root constant read from the
source, the digest of the source's struct definitions (the binding the gate re-checks; any change
there fails closed until this script runs again) and one row per struct member, in golden-layout
form, at slot root + member slot. No packing is computed here: offsets, sizes and types are solc's.

  python3 scripts/layout/gen-namespaced-layouts.py [--root TREE] [--check]
"""
import argparse, json, os, re, subprocess, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import rng_gates

NAMESPACES = [  # deployment key, source, contract, struct, root constant
    ("QUESTS", "contracts/DegenerusQuests.sol", "DegenerusQuests", "DegenerusQuestsStorage", "QUESTS_STORAGE_ROOT"),
    ("AFFILIATE", "contracts/DegenerusAffiliate.sol", "DegenerusAffiliate", "DegenerusAffiliateStorage",
     "AFFILIATE_STORAGE_ROOT"),
]


def binding(root: Path, src: str, const: str):
    """(root constant int or None, sha256 of the source's struct definitions): rng_gates'
    namespace_binding, the same check the gate repeats."""
    return rng_gates.namespace_binding(root, src, const)


def solc_storage_layout(root: Path, unit: str, source: dict, contract: str):
    """One contract's storageLayout from the repo's solc (foundry.toml solc_version), compiling the
    standard-json source entry `source` under the name `unit`: (layout, compiled sources, version).
    gen-extra-layouts.py runs solc through this too."""
    ver = re.search(r'solc_version\s*=\s*"([\d.]+)"', (root / "foundry.toml").read_text()).group(1)
    solc = os.environ.get("RNG_SOLC", os.path.expanduser(f"~/.svm/{ver}/solc-{ver}"))
    inp = {"language": "Solidity", "sources": {unit: source},
           "settings": {"remappings": ["@openzeppelin/=node_modules/@openzeppelin/", "forge-std/=lib/forge-std/src/"],
                        "evmVersion": "osaka", "outputSelection": {unit: {contract: ["storageLayout"]}}}}
    allow = ",".join([str(root), str((root / "node_modules").resolve()), str((root / "lib").resolve())])
    r = subprocess.run([solc, "--standard-json", "--base-path", str(root), "--allow-paths", allow],
                       input=json.dumps(inp), capture_output=True, text=True, cwd=root)
    out = json.loads(r.stdout)
    errs = [e for e in out.get("errors", []) if e.get("severity") == "error"]
    if errs:
        raise SystemExit(json.dumps(errs[:3])[:2000])
    return out["contracts"][unit][contract]["storageLayout"], sorted(out["sources"]), ver


def solc_layout(root: Path, src: str, contract: str, struct: str):
    helper = f'import {{{contract}}} from "{src}";\ncontract __NsLayout {{ {contract}.{struct} s; }}\n'
    lay, _, ver = solc_storage_layout(root, "__ns.sol", {"content": helper}, "__NsLayout")
    (s,) = lay["storage"]
    assert s["slot"] == "0" and s["offset"] == 0, s
    types = lay["types"]
    return [{"member": m["label"], "slot": int(m["slot"]), "offset": m["offset"],
             "bytes": types[m["type"]]["numberOfBytes"], "encoding": types[m["type"]]["encoding"],
             "typeLabel": types[m["type"]]["label"]} for m in types[s["type"]]["members"]], ver


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    ap.add_argument("--check", action="store_true", help="fail when a written file differs from a fresh run")
    a = ap.parse_args()
    root = Path(a.root).resolve()
    bad = 0
    for key, src, contract, struct, const in NAMESPACES:
        base, sha = binding(root, src, const)
        if base is None:
            raise SystemExit(f"{key}: constant {const} not found in {src}")
        members, ver = solc_layout(root, src, contract, struct)
        doc = {"key": key, "source": src, "struct": f"{contract}.{struct}", "constant": const, "root": hex(base),
               "structs_sha256": sha, "solc": ver,
               "rows": [{"label": f"{const}.{m['member']}", "slot": str(base + m["slot"]), "offset": m["offset"],
                         "bytes": m["bytes"], "encoding": m["encoding"], "typeLabel": m["typeLabel"]}
                        for m in members]}
        doc["rows_sha256"] = rng_gates.layout_rows_sha(doc["rows"])
        p = root / "scripts/layout/namespaced" / f"{key}.json"
        text = json.dumps(doc, indent=1) + "\n"
        if a.check:
            if not p.is_file() or p.read_text() != text:
                print(f"{p} is stale"); bad += 1
        else:
            p.write_text(text)
            print(f"wrote {p} ({len(members)} members)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
