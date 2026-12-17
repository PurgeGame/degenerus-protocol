#!/usr/bin/env python3
"""Sound per-entry storage write sets (and read sets) of the deployed protocol, both profiles.

  python3 scripts/rng-writeset.py build [--out DIR] [--facts FACTS.json]
      compile each profile's AST and layouts (no code generation), analyse every external entry of
      every deployed contract, write DIR/writeset-<profile>.json.gz, DIR/writes.tsv.gz,
      DIR/writers.tsv and DIR/profile-diff.tsv (default DIR: docs/audit/writeset)
  python3 scripts/rng-writeset.py writers KEY [--profile P] [--dir DIR]
      which entries can write a key family: KEY is CONTAINER.var or CONTAINER.var[].field (a
      prefix of the labels); TOP writers of the container are listed with it
  python3 scripts/rng-writeset.py diff-facts FACTS.json [--dir DIR]
      both directions against rng_flow's writer facts (inputs[*].all), by entry and variable
  python3 scripts/rng-writeset.py misses [--dir DIR]
      the 38 items found missing from rng_flow's writer facts, against the read sets
  python3 scripts/rng-writeset.py --self-test
      the soundness self-tests (compile small fixtures with the pinned solc)

Method, soundness argument and limits: docs/audit/WRITESET.md.
"""

from __future__ import annotations

import argparse
import collections
import gzip
import hashlib
import json
import os
import re
import sys
import threading
from pathlib import Path

# Set iteration order reaches the read-side fixpoint (site counts in the read sets); a fixed hash seed
# makes every output of a build reproducible byte for byte.
if os.environ.get("PYTHONHASHSEED") != "0":
    os.environ["PYTHONHASHSEED"] = "0"
    os.execv(sys.executable, [sys.executable, *sys.argv])

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "lib"))

import writeset as ws          # noqa: E402
import writeset_build as wb    # noqa: E402

PROFILES = ("eip170", "glamsterdam")
DEFAULT_DIR = ROOT / "docs" / "audit" / "writeset"
# scratch trees and compiler output of a build (the committed state, switched per profile); override
# with RNG_WRITESET_WORK. The self-tests compile into temporary directories and do not use it.
WORK = Path(os.environ.get("RNG_WRITESET_WORK") or Path.home() / ".cache" / "rng-writeset")
FORMAT = "rng-writeset/1"
SITE_CAP = 8


def tool_digest():
    h = hashlib.sha256()
    for p in ("scripts/rng-writeset.py", "scripts/lib/writeset.py", "scripts/lib/writeset_layout.py",
              "scripts/lib/writeset_build.py"):
        h.update((ROOT / p).read_bytes())
    return h.hexdigest()


def root_of(label: str) -> str:
    """The declared variable a label belongs to (a namespace member for ns(...) labels)."""
    m = re.match(r"(ns\(\w+\)\.\w+)", label)
    if m:
        return m.group(1)
    return re.split(r"[\[.~]", label)[0]


def run_big(fn, *a):
    """Run fn on a thread with a large stack (the analysis recurses through deep call chains)."""
    box = {}

    def target():
        try:
            box["r"] = fn(*a)
        except BaseException as e:  # re-raised on the caller's thread
            box["e"] = e
    threading.stack_size(1 << 29)
    t = threading.Thread(target=target)
    t.start()
    t.join()
    if "e" in box:
        raise box["e"]
    return box["r"]


def classes_from_facts(path):
    if not path:
        return {}
    d = json.loads(Path(path).read_text())
    return {e["entry"]: e["class"] for e in d.get("entries", [])}


FACT_ALIAS = {"DGVE": "VAULT.ethShare", "DGVF": "VAULT.flipShare",
              "DEGENERUSVAULTSHARE_INSTANCES": "VAULT.*Share"}


def class_of(classes, name):
    """The caller class rng_flow gave an entry (its names DGVE/DGVF for the Vault's shares)."""
    if name in classes:
        return classes[name]
    for fk, mk in (("DGVE", "VAULT.ethShare"), ("DGVF", "VAULT.flipShare")):
        if name.startswith(mk + "."):
            return classes.get(fk + name[len(mk):], "unclassified")
    return "unclassified"


def fact_entry(name):
    c, rest = name.split(".", 1)
    return FACT_ALIAS.get(c, c) + "." + rest


def analyse(profile, root, classes, log=print):
    b = wb.build(root, profile, WORK)
    prog = ws.Program(b["output"], Path(b["tree"]), b["deployments"]["deployments"])
    an, res, rows = ws.analyze_profile(prog)
    out = ws.resolve_rows(prog, res, rows)
    entries = {}
    for name, r in sorted(out.items()):
        def pack(d):
            o = collections.defaultdict(dict)
            for (c, lb, how), sites in d.items():
                cur = o[c].get(lb)
                hows = set(cur[0].split("+")) if cur else set()
                ss = set(cur[2]) if cur else set()
                hows.add(how)
                ss |= set(sites)
                o[c][lb] = ["+".join(sorted(hows)), len(ss), sorted(ss)[:SITE_CAP]]
            return {c: dict(sorted(v.items())) for c, v in sorted(o.items())}
        entries[name] = {
            "instance": r["instance"], "contract": r["contract"], "selector": r["selector"],
            "mutability": r["mutability"], "class": class_of(classes, name),
            "site": r["site"], "contexts": r["contexts"],
            "writes": pack(r["writes"]), "reads": pack(r["reads"]),
            "top_writes": sorted([c, why, sorted(ss)[:SITE_CAP]] for (c, why), ss in r["top"].items()),
            "top_reads": sorted([c, why, sorted(ss)[:SITE_CAP]] for (c, why), ss in r["top_reads"].items()),
            "outside": sorted(list(x) for x in r["outside"]),
            "transient": sorted(list(x[1:]) for x in r["notes"] if x[0] == "TRANSIENT"),
            # protocol frames the entry can enter: [caller container, callee instance,
            # contract.function, call kind, static, call site]
            "frames": sorted([list(f[:4]) + [bool(f[4]), f[5]] for f in r["frames"]]),
        }
    wsites = {s_ for e in entries.values() for labels in e["writes"].values() for v in labels.values() for s_ in v[2]}
    writers = collections.defaultdict(lambda: collections.defaultdict(list))
    top_writers = collections.defaultdict(list)
    for name, e in entries.items():
        for c, labels in e["writes"].items():
            for lb in labels:
                writers[f"{c}.{root_of(lb)}"][lb].append(name)
        for c, why, _ in e["top_writes"]:
            if name not in top_writers[c]:
                top_writers[c].append(name)
    return {
        "format": FORMAT, "profile": profile, "rev": b["rev"], "source_digest": b["digest"],
        "tool_digest": tool_digest(), "solc": wb.SOLC_VERSION,
        "instances": {k: {"contract": prog.nodes[i.cid]["name"], "aliases": i.aliases}
                      for k, i in sorted(prog.insts.items())},
        "contexts": len(an.memo),
        "entries": entries,
        "writers": {k: {lb: sorted(v) for lb, v in sorted(d.items())} for k, d in sorted(writers.items())},
        "top_writers": {k: sorted(v) for k, v in sorted(top_writers.items())},
        "write_site_text": {s_: prog.snips.get(s_, "") for s_ in sorted(wsites)},
    }


def load(d: Path, profile):
    p = d / f"writeset-{profile}.json.gz"
    return json.loads(gzip.decompress(p.read_bytes()))


def cmd_build(args):
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    classes = classes_from_facts(args.facts)
    src_digest = wb.source_digest(ROOT)         # fails before the long analysis if the manifest is stale
    tables = {}
    for p in PROFILES:
        t = run_big(analyse, p, ROOT, classes)
        tables[p] = t
        (out / f"writeset-{p}.json.gz").write_bytes(gzip.compress(json.dumps(t, sort_keys=True).encode(), 9, mtime=0))
        nw = sum(len(v) for e in t["entries"].values() for v in e["writes"].values())
        ntop = sum(1 for e in t["entries"].values() if e["top_writes"])
        print(f"{p}: {len(t['entries'])} entries, {nw} (entry, location) writes, {ntop} entries with TOP "
              f"writes, {t['contexts']} contexts")
    import io
    with io.StringIO() as fh:
        fh.write("profile\tentry\tclass\tmutability\tcontainer\troot\tlabel\thow\tsites\tfirst_sites\n")
        for p, t in tables.items():
            for name, e in sorted(t["entries"].items()):
                for c, labels in e["writes"].items():
                    for lb, (how, n, ss) in labels.items():
                        fh.write(f"{p}\t{name}\t{e['class']}\t{e['mutability']}\t{c}\t{root_of(lb)}\t{lb}\t{how}\t{n}\t"
                                 f"{';'.join(ss[:3])}\n")
                for c, why, ss in e["top_writes"]:
                    fh.write(f"{p}\t{name}\t{e['class']}\t{e['mutability']}\t{c}\t*TOP*\t*TOP*\t{why}\t{len(ss)}\t"
                             f"{';'.join(ss[:3])}\n")
        (out / "writes.tsv.gz").write_bytes(gzip.compress(fh.getvalue().encode(), 9, mtime=0))
    with (out / "writers.tsv").open("w") as fh:
        fh.write("profile\tcontainer\troot\tlabel\tn_entries\tentries\n")
        for p, t in tables.items():
            for key, labels in t["writers"].items():
                c, r = key.split(".", 1)
                for lb, es in labels.items():
                    fh.write(f"{p}\t{c}\t{r}\t{lb}\t{len(es)}\t{' '.join(es)}\n")
            for c, es in t["top_writers"].items():
                fh.write(f"{p}\t{c}\t*TOP*\t*TOP*\t{len(es)}\t{' '.join(es)}\n")
    diff = profile_diff(tables["eip170"], tables["glamsterdam"])
    with (out / "profile-diff.tsv").open("w") as fh:
        fh.write("entry\tkind\tonly_in\tcontainer\tlabel\n")
        for row in diff:
            fh.write("\t".join(row) + "\n")
    print(f"profile differences: {len(diff)} rows over {len({r[0] for r in diff})} entries")
    (out / wb.SOURCE_DIGEST_FILE).write_text(src_digest)
    return 0


MODULE_SELF = "MODULE_SELF"


def logical(container, label):
    """A location named by its logical owner, comparable across profiles: glamsterdam folds QUESTS
    and AFFILIATE into COINFLIP's address (their namespaced fields keep the namespace's owner),
    and a module's own storage (written only when someone calls a module directly, never read by
    the protocol) is one bucket."""
    m = re.match(r"ns\((\w+)\)", label)
    if m:
        owner = {"DegenerusQuestsStorage": "QUESTS", "DegenerusAffiliateStorage": "AFFILIATE"}.get(m.group(1), container)
        return owner, label
    if container.endswith("_MODULE") or container == "CRAPS_ENGINE":
        return MODULE_SELF, label
    return container, label


def match_entries(a, b):
    """{entry of a: entry of b} for the same function (selector) of the same logical contract
    (one of the instance's alias keys)."""
    idx = {}
    for name, e in b["entries"].items():
        for al in b["instances"][e["instance"]]["aliases"]:
            idx[(al, e["selector"])] = name
    out = {name: name for name in a["entries"] if name in b["entries"]}
    taken = set(out.values())
    for name, e in sorted(a["entries"].items()):
        if name in out:
            continue
        for al in a["instances"][e["instance"]]["aliases"]:
            cand = idx.get((al, e["selector"]))
            if cand is not None and cand not in taken:
                out[name] = cand
                taken.add(cand)
                break
    return out


def locs(e):
    out = set()
    for c, labels in e["writes"].items():
        for lb in labels:
            out.add(("W",) + logical(c, lb))
    for c, why, _ in e["top_writes"]:
        out.add(("TOP", logical(c, "")[0], why))
    return out


def profile_diff(a, b):
    """Rows (entry, kind, only_in, container, label) for every write or TOP one profile has and the
    other lacks; entries matched by logical contract and selector."""
    m = match_entries(a, b)
    rows = []
    for name in sorted(a["entries"]):
        if name not in m:
            rows.append((name, "entry", "eip170", "", ""))
            continue
        la, lb_ = locs(a["entries"][name]), locs(b["entries"][m[name]])
        label = name if m[name] == name else f"{name} = {m[name]}"
        for loc in sorted(la - lb_):
            rows.append((label, loc[0], "eip170", loc[1], loc[2]))
        for loc in sorted(lb_ - la):
            rows.append((label, loc[0], "glamsterdam", loc[1], loc[2]))
    rev = set(m.values())
    for name in sorted(b["entries"]):
        if name not in rev:
            rows.append((name, "entry", "glamsterdam", "", ""))
    return rows


def cmd_writers(args):
    d = Path(args.dir)
    for p in ([args.profile] if args.profile else PROFILES):
        t = load(d, p)
        key = args.key
        c = key.split(".", 1)[0]
        hits = collections.defaultdict(set)
        for k, labels in t["writers"].items():
            for lb, es in labels.items():
                full = f"{k.split('.', 1)[0]}.{lb}"
                if full == key or full.startswith(key + ".") or full.startswith(key + "[") or full.startswith(key + "~"):
                    for e in es:
                        hits[e].add(lb)
        tops = t["top_writers"].get(c, [])
        print(f"== {p}: {len(hits)} entries write {key}; {len(tops)} entries have TOP writes on {c}")
        for e in sorted(hits):
            print(f"  {e}\t{t['entries'][e]['class']}\t{','.join(sorted(hits[e]))}")
        for e in tops:
            print(f"  {e}\t{t['entries'][e]['class']}\t*TOP*")
    return 0


def cmd_dyn(args):
    """Dynamic containment over Foundry -vvvvv JSON logs (see writeset_dyn)."""
    import importlib.util
    import writeset_dyn as wd
    spec = importlib.util.spec_from_file_location("witness", ROOT / "scripts" / "run-rng-witness-tests.py")
    wit = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(wit)
    tree = Path(args.tree).resolve()
    addresses = wit.address_map(tree)
    table = load(Path(args.dir), "eip170")
    b = wb.build(ROOT, "eip170", WORK)
    prog = ws.Program(b["output"], Path(b["tree"]), b["deployments"]["deployments"])

    def prep():
        an, res, rows = ws.analyze_profile(prog)        # registers the namespaces in the layouts
        ws.resolve_rows(prog, res, rows)
        return {k: prog.layouts[i.cid] for k, i in prog.insts.items()}
    layouts = run_big(prep)
    logs = sorted(p for d in args.logs for p in Path(d).rglob("*.log"))
    print(f"{len(logs)} log files")
    # the protocol's runtime code at each address, from the tree's Foundry artifacts: a test that
    # etches other bytes there runs its own code until it etches these back
    import hashlib
    expected = {}
    for key, inst in table["instances"].items():
        a = addresses.get(key) or addresses.get({"VAULT.ethShare": "DGVE", "VAULT.flipShare": "DGVF"}.get(key, ""))
        name = inst["contract"]
        hits = list((tree / "forge-out").glob(f"*/{name}.json"))
        for h in hits:
            try:
                db = json.loads(h.read_text())["deployedBytecode"]
                code = db["object"]
            except (KeyError, ValueError):
                continue
            code = code[2:] if code.startswith("0x") else code
            ranges = [(int(r["start"]), int(r["length"])) for refs in (db.get("immutableReferences") or {}).values()
                      for r in refs]
            if a and code:
                expected.setdefault(a.lower(), []).append((wd.masked_sha(bytes.fromhex(code), ranges), ranges))
        for al in inst["aliases"]:
            if al in addresses and a and addresses[al].lower() != a.lower():
                expected.setdefault(addresses[al].lower(), []).extend(expected.get(a.lower(), []))
    out = wd.check(logs, table, prog.types, layouts, addresses, wit.reduced_lines,
                   expected=expected if args.code_identity else None)
    text = json.dumps(out, indent=1, sort_keys=True)
    if args.out:
        Path(args.out).write_text(text + "\n")
    print(json.dumps({"tests": out["tests"], "stats": out["stats"], "entries_observed": out["entries_observed"],
                      "violations": len(out["violations"])}, indent=1))
    for k, v in sorted(out["violations"].items()):
        print("VIOLATION", k, v[:2])
    return 1 if out["violations"] else 0


def why_chains(prog, an, res, entry_key, container, label, limit=1):
    """Call chains (function by function, frame by frame) from an entry's context to a context
    that writes `label` (or a label under it) in `container`: breadth first, shortest first."""
    import collections as _c
    par = {entry_key: None}
    q = _c.deque([entry_key])
    hits = []
    while q and len(hits) < limit:
        k = q.popleft()
        sm = an.memo.get(k)
        if sm is None:
            continue
        for e in sm.effects:
            if e[0] == "W" and e[3] == container:
                labs = res.resolve(e[1], e[2], e[3], e[4])
                def hit(l):
                    for x in (l, re.sub(r"^ns\(\w+\)\.", "", l)):
                        if x == label or x.startswith((label + ".", label + "[", label + "~")):
                            return True
                    return False
                if not isinstance(labs, str) and any(hit(l) for l in labs):
                    hits.append((k, e[5]))
                    break
        for c in sorted(sm.callees, key=str):
            if c not in par:
                par[c] = k
                q.append(c)
    out = []
    for k, site in hits:
        chain = []
        while k is not None:
            fn = prog.nodes[k[0]]
            chain.append(f"{prog.nodes[k[1]]['name']}.{fn.get('name') or fn.get('kind')}@{k[2]}")
            k = par[k]
        out.append(list(reversed(chain)) + [f"write {container}.{label} at {site}"])
    return out


def cmd_why(args):
    """The call chain by which an entry writes a location (for writes the facts miss)."""
    def go():
        b = wb.build(ROOT, args.profile, WORK)
        prog = ws.Program(b["output"], Path(b["tree"]), b["deployments"]["deployments"])
        an, res, rows = ws.analyze_profile(prog)
        keys = {}
        for k in an.entry_keys:
            inst = prog.insts[k[2]]
            fn = prog.nodes[k[0]]
            keys[ws.entry_name(k[2], fn)] = k
        out = []
        for spec in args.pairs:
            entry, loc = spec.rsplit("=", 1)
            c, label = loc.split(".", 1)
            if entry not in keys:
                out.append({"entry": entry, "location": loc, "chains": [], "error": "no such entry"})
                continue
            out.append({"entry": entry, "location": loc, "chains": why_chains(prog, an, res, keys[entry], c, label)})
        return out
    out = run_big(go)
    if args.out:
        Path(args.out).write_text(json.dumps(out, indent=1) + "\n")
    for r in out:
        print(f"{r['entry']} writes {r['location']}:")
        for ch in r["chains"]:
            print("   " + " -> ".join(ch))
        if not r["chains"]:
            print("   (no chain found)" + (f" {r.get('error')}" if r.get("error") else ""))
    return 0


def cmd_closure(args):
    """The transitive closure of a function's outgoing protocol calls: every frame it can enter
    (instance, function, kind, site), and every location it can write; with --callers-of, the
    calls made from that function's own container into other instances, each with its own closure
    and whether it can enter a state-changing function of a given instance (a callback)."""
    def go():
        b = wb.build(ROOT, args.profile, WORK)
        prog = ws.Program(b["output"], Path(b["tree"]), b["deployments"]["deployments"])
        an, res, rows = ws.analyze_profile(prog)
        contract, fname = args.function.split(".", 1)
        # only contexts some entry reaches (a summary built while a caller's fixpoint was still
        # moving may be unreachable in the final call graph)
        live = set()
        for k0 in an.entry_keys:
            live |= an.closure(k0)[1]
        roots = [k for k in live if prog.nodes[k[0]].get("name") == fname and
                 (prog.nodes[prog.contract_of(k[0])]["name"] == contract or prog.nodes[k[1]]["name"] == contract)]
        if not roots:
            raise SystemExit(f"no analysed context of {args.function}")

        def closure_of(keys):
            eff, seen = set(), set()
            for k in keys:
                e_, s_ = an.closure(k)
                eff |= e_
                seen |= s_
            return eff, seen

        def summarize(eff):
            frames = sorted({(e[1], e[2], e[3], e[4], e[5], e[6]) for e in eff if e[0] == "FRAME"})
            writes = collections.defaultdict(set)
            tops = set()
            for e in eff:
                if e[0] == "W":
                    lab = res.resolve(e[1], e[2], e[3], e[4])
                    if isinstance(lab, str):
                        tops.add((e[3], lab))
                    else:
                        writes[e[3]] |= set(lab)
                elif e[0] == "TOP":
                    tops.add((e[1], e[2]))
            return frames, writes, tops

        eff, seen = closure_of(roots)
        frames, writes, tops = summarize(eff)
        out = {"function": args.function, "profile": args.profile, "contexts": len(roots),
               "frames": [list(f) for f in frames],
               "writes": {c: sorted(v) for c, v in sorted(writes.items())}, "top_writes": sorted(map(list, tops))}
        if args.callers_of:
            # direct calls the function's own container makes into the named instances
            own = {k[2] for k in roots}
            direct = [e for e in eff if e[0] == "FRAME" and e[1] in own and e[2] in args.callers_of.split(",")]
            calls = []
            for e in sorted(direct, key=lambda x: (x[2], x[3], x[6])):
                sub_eff, _ = closure_of([e[7]])
                sf, sw, st = summarize(sub_eff)
                back = [list(f) for f in sf if f[1] in own and not f[4]]
                calls.append({"call": [e[2], e[3], e[4], e[6]], "reaches_frames": len(sf),
                              "state_changing_callbacks_into_" + "/".join(sorted(own)): back,
                              "writes_in_" + "/".join(sorted(own)): sorted(x for c in own for x in sw.get(c, ())),
                              "top": sorted(map(list, st))})
            out["calls_into"] = calls
        return out
    out = run_big(go)
    text = json.dumps(out, indent=1)
    if args.out:
        Path(args.out).write_text(text + "\n")
    print(text if len(text) < 20000 else text[:20000] + "\n... (truncated; see --out)")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--self-test", action="store_true")
    sub = ap.add_subparsers(dest="cmd")
    b = sub.add_parser("build")
    b.add_argument("--out", default=str(DEFAULT_DIR))
    b.add_argument("--facts", help="rng_flow facts JSON: entry classes (PLAYER, ROLE:..., CONTRACT)")
    w = sub.add_parser("writers")
    w.add_argument("key")
    w.add_argument("--profile", choices=PROFILES)
    w.add_argument("--dir", default=str(DEFAULT_DIR))
    df = sub.add_parser("diff-facts")
    df.add_argument("facts")
    df.add_argument("--dir", default=str(DEFAULT_DIR))
    df.add_argument("--out")
    m = sub.add_parser("misses")
    m.add_argument("--dir", default=str(DEFAULT_DIR))
    m.add_argument("--out")
    dm = sub.add_parser("domains", help="writers of a freeze-domain table's keys other than the crank")
    dm.add_argument("domains")
    dm.add_argument("--key-class", default="crank-only")
    dm.add_argument("--dir", default=str(DEFAULT_DIR))
    dm.add_argument("--out")
    wy = sub.add_parser("why", help="call chain by which an entry writes a location")
    wy.add_argument("pairs", nargs="+", help="ENTRY=CONTAINER.label, e.g. 'CRAPS.closeBattle(uint64)=GAME.dailyComplete'")
    wy.add_argument("--profile", choices=PROFILES, default="eip170")
    wy.add_argument("--out")
    cl = sub.add_parser("closure", help="outgoing protocol-call closure of a function")
    cl.add_argument("function", help="Contract.function, e.g. sDGNRS.runRedemptionWork")
    cl.add_argument("--profile", choices=PROFILES, default="eip170")
    cl.add_argument("--callers-of", help="comma-separated instances: report each direct call into them")
    cl.add_argument("--out")
    dy = sub.add_parser("dyn")
    dy.add_argument("logs", nargs="+", help="directories of forge --json -vvvvv logs")
    dy.add_argument("--tree", required=True, help="the tree the tests ran in (its Foundry address pins)")
    dy.add_argument("--dir", default=str(DEFAULT_DIR))
    dy.add_argument("--out")
    dy.add_argument("--code-identity", action="store_true",
                    help="count a protocol address as protocol code only while its runtime equals the artifact's "
                         "(immutables masked); default: every vm.etch target is the test's code for that test")
    args = ap.parse_args(argv)
    if args.cmd == "dyn":
        return cmd_dyn(args)
    if args.self_test:
        import writeset_selftest
        return writeset_selftest.main()
    if args.cmd == "build":
        return cmd_build(args)
    if args.cmd == "writers":
        return cmd_writers(args)
    if args.cmd == "diff-facts":
        import writeset_validate
        return writeset_validate.diff_facts(args)
    if args.cmd == "why":
        return cmd_why(args)
    if args.cmd == "closure":
        return cmd_closure(args)
    if args.cmd == "domains":
        import writeset_validate
        return writeset_validate.domains(args)
    if args.cmd == "misses":
        import writeset_validate
        return writeset_validate.misses(args)
    ap.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
