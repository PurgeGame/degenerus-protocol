#!/usr/bin/env python3
"""Storage layouts of deployed contracts that have no golden layout, by solc itself.

The golden layouts (scripts/layout/golden/) are part of the analysis facts' digest, so a contract the
gate must attribute without changing that digest gets its layout here instead: scripts/layout/extra/
<Contract>.json, solc's storageLayout for the contract (the repo's solc, foundry.toml solc_version) in
golden-row form, pinned by the sha256 of every contracts/ source file solc compiled for it (its import closure).
The gate (rng_gates.extra_layout_rows) uses the rows only while every pinned file is unchanged; any
change fails closed until this script runs again.

  python3 scripts/layout/gen-extra-layouts.py [--root TREE] [--check]
"""
import argparse, hashlib, json, os, re, subprocess, sys
from pathlib import Path

EXTRA = [("AFKING_SUB_TOKEN", "contracts/AFKingSubscriptionToken.sol", "AFKingSubscriptionToken")]


def layout(root: Path, src: str, contract: str):
    ver = re.search(r'solc_version\s*=\s*"([\d.]+)"', (root / "foundry.toml").read_text()).group(1)
    solc = os.environ.get("RNG_SOLC", os.path.expanduser(f"~/.svm/{ver}/solc-{ver}"))
    inp = {"language": "Solidity", "sources": {src: {"urls": [src]}},
           "settings": {"remappings": ["@openzeppelin/=node_modules/@openzeppelin/", "forge-std/=lib/forge-std/src/"],
                        "evmVersion": "osaka", "outputSelection": {src: {contract: ["storageLayout"]}}}}
    allow = ",".join([str(root), str((root / "node_modules").resolve()), str((root / "lib").resolve())])
    r = subprocess.run([solc, "--standard-json", "--base-path", str(root), "--allow-paths", allow],
                       input=json.dumps(inp), capture_output=True, text=True, cwd=root)
    out = json.loads(r.stdout)
    errs = [e for e in out.get("errors", []) if e.get("severity") == "error"]
    if errs:
        raise SystemExit(json.dumps(errs[:3])[:2000])
    lay = out["contracts"][src][contract]["storageLayout"]
    types = lay["types"] or {}
    rows = [{"label": s["label"], "slot": s["slot"], "offset": s["offset"], "bytes": types[s["type"]]["numberOfBytes"],
             "encoding": types[s["type"]]["encoding"], "typeLabel": types[s["type"]]["label"]} for s in lay["storage"]]
    return rows, sorted(out["sources"]), ver


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=str(Path(__file__).resolve().parents[2]))
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    root = Path(a.root).resolve()
    bad = 0
    for key, src, contract in EXTRA:
        rows, files, ver = layout(root, src, contract)
        # the closure's contract sources (node_modules libraries hold no storage and are pinned by
        # package-lock.json)
        pins = {f: hashlib.sha256((root / f).read_bytes()).hexdigest() for f in files if f.startswith("contracts/")}
        doc = {"key": key, "contract": contract, "source": src, "solc": ver, "sources_sha256": pins, "rows": rows}
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
        import rng_gates
        doc["rows_sha256"] = rng_gates.layout_rows_sha(doc["rows"])
        p = root / "scripts/layout/extra" / f"{contract}.json"
        text = json.dumps(doc, indent=1) + "\n"
        if a.check:
            if not p.is_file() or p.read_text() != text:
                print(f"{p} is stale"); bad += 1
        else:
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(text)
            print(f"wrote {p} ({len(rows)} rows, {len(files)} pinned sources)")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
