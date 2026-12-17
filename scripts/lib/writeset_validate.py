"""Validations of the write-set table against the 38 items found missing from rng_flow's writer
facts (docs/audit/writeset/known-misses.tsv) and against those facts (scripts/rng-writeset.py
misses / diff-facts)."""

from __future__ import annotations

import collections
import csv
import gzip
import json
import re
from pathlib import Path

CONTAINERS = ("GAME", "COINFLIP", "JACKPOTS", "CRAPS", "SDGNRS", "QUESTS", "AFFILIATE", "WWXRP", "ADMIN")
SHORT = {"Storage": "DegenerusGameStorage.sol", "JackpotModule": "DegenerusGameJackpotModule.sol",
         "AdvanceModule": "DegenerusGameAdvanceModule.sol", "GameOverModule": "DegenerusGameGameOverModule.sol"}


def load(d: Path, profile):
    return json.loads(gzip.decompress((d / f"writeset-{profile}.json.gz").read_bytes()))


def cited_sites(text):
    """[(file suffix, lo, hi)] from a free-text read site ("X.sol:12-14, :20; Storage:5")."""
    out = []
    cur = None
    for m in re.finditer(r"([\w/]+(?:\.sol)?)?:(\d+)(?:-(\d+))?", text):
        f = m.group(1)
        if f:
            f = f.split("/")[-1]
            f = SHORT.get(f, f)
            if not f.endswith(".sol"):
                f += ".sol"
            cur = f
        if cur is None:
            continue
        lo = int(m.group(2))
        hi = int(m.group(3) or lo)
        out.append((cur, lo, hi))
    return out


def variables(text):
    """[(container, root variable)] named in a frozen-variable cell."""
    out = []
    for m in re.finditer(r"\b(" + "|".join(CONTAINERS) + r")\.(\w+)", text):
        out.append((m.group(1), m.group(2)))
    return out


def root_of(label):
    m = re.match(r"(ns\(\w+\)\.\w+)", label)
    if m:
        return m.group(1)
    return re.split(r"[\[.~]", label)[0]


def misses(args):
    d = Path(args.dir)
    t = load(d, "eip170")
    reads = collections.defaultdict(lambda: collections.defaultdict(set))   # (c, root) -> site -> entries
    for name, e in t["entries"].items():
        for c, labels in e["reads"].items():
            for lb, (how, n, sites) in labels.items():
                for s in sites:
                    reads[(c, root_of(lb))][s].add(name)
        for c, labels in e["writes"].items():
            for lb, (how, n, sites) in labels.items():
                for s in sites:
                    reads[(c, root_of(lb)) + ("W",)][s].add(name)
    rows = list(csv.DictReader((d / "known-misses.tsv").open(), delimiter="\t"))
    out = []
    tally = collections.Counter()
    for r in rows:
        vs = variables(r["frozen_variable"])
        sites = cited_sites(r["read_site"])
        if not vs:
            verdict, detail = "N/A", "not a storage variable (calldata, constant, amount, pure function, hash)"
        else:
            per = []
            for c, v in vs:
                got = reads.get((c, v), {})
                at = sorted(s for s in got for (f, lo, hi) in sites
                            if s.split(":")[0].endswith(f) and lo - 3 <= int(s.split(":")[1]) <= hi + 3)
                if at:
                    per.append(("SITE", f"{c}.{v} read at {at[0]} ({len(got)} read sites, "
                                        f"{len(set().union(*got.values()))} entries)"))
                elif got:
                    per.append(("FOUND", f"{c}.{v} read ({len(got)} sites, none at the cited lines; e.g. "
                                         f"{sorted(got)[0]})"))
                else:
                    per.append(("MISSING", f"{c}.{v} in no read set"))
            kinds = {k for k, _ in per}
            verdict = "MISSING" if "MISSING" in kinds else ("SITE" if kinds == {"SITE"} else "FOUND")
            detail = "; ".join(x for _, x in per)
        tally[verdict] += 1
        out.append((r["n"], r["draw"], r["frozen_variable"], verdict, detail))
    lines = ["n\tdraw\tfrozen_variable\tverdict\tdetail"] + ["\t".join(x) for x in out]
    if args.out:
        Path(args.out).write_text("\n".join(lines) + "\n")
    print("\n".join(lines))
    print(dict(tally))
    return 1 if tally["MISSING"] else 0


FACT_ALIAS = {"DGVE": "VAULT.ethShare", "DGVF": "VAULT.flipShare"}


def diff_facts(args):
    """Both directions, per (entry, variable), over the facts' input variables (the variables the
    gate's decisions read; the facts list writers only for those)."""
    d = Path(args.dir)
    t = load(d, "eip170")
    f = json.loads(Path(args.facts).read_text())

    def fent(e):
        c, rest = e.split(".", 1)
        return FACT_ALIAS.get(c, c) + "." + rest

    def fvar(v):
        c, rest = v.split(".", 1)
        rest = re.sub(r"^\w+_STORAGE_ROOT\.", "", rest)
        if c == "DEGENERUSVAULTSHARE_INSTANCES":
            return [("VAULT.ethShare", rest), ("VAULT.flipShare", rest)]
        c = FACT_ALIAS.get(c, c)
        return [(c, rest)]

    def mroot(c, label):
        m = re.match(r"ns\(\w+\)\.(\w+)", label)
        return (c, m.group(1)) if m else (c, root_of(label))

    mine = collections.defaultdict(dict)        # entry -> (c, root) -> (how, first site)
    for name, e in t["entries"].items():
        for c, labels in e["writes"].items():
            for lb, (how, n, sites) in labels.items():
                k = mroot(c, lb)
                prev = mine[name].get(k)
                mine[name][k] = (how if prev is None else "+".join(sorted(set(prev[0].split("+")) | set(how.split("+")))),
                                 (prev[1] if prev else None) or (sites[0] if sites else ""))
    inputs = {}
    for v, dd in f["inputs"].items():
        if "." not in v or v.startswith(("ANY.", "CALLDATA", "CONST", "IMMUTABLE")) or "#" in v:
            continue
        for cv in fvar(v):
            inputs[cv] = sorted({fent(e) for e in dd.get("all", []) if not e.startswith("ANY.")})
    rows = []
    agree = 0
    entries = set(t["entries"])
    for (c, v), ents in sorted(inputs.items()):
        fset = {e for e in ents if e in entries}
        for e in sorted(set(ents) - entries):
            rows.append(("facts-entry-not-in-table", e, f"{c}.{v}", ""))
        mset = {name for name in entries if (c, v) in mine[name]}
        agree += len(fset & mset)
        for e in sorted(fset - mset):
            rows.append(("facts-only", e, f"{c}.{v}", ""))
        for e in sorted(mset - fset):
            how, site = mine[e][(c, v)]
            rows.append(("table-only", e, f"{c}.{v}", f"{how} {site}"))
    lines = ["direction\tentry\tvariable\thow_site"] + ["\t".join(r) for r in rows]
    if args.out:
        Path(args.out).write_text("\n".join(lines) + "\n")
    cnt = collections.Counter(r[0] for r in rows)
    print(f"agreeing (entry, variable) pairs: {agree}; " + ", ".join(f"{k}: {v}" for k, v in sorted(cnt.items())))
    return 0


CRANKS = ("GAME.mineRun(uint32)", "SDGNRS.gameAdvance(uint32)")
FORWARDERS = ("VAULT.playerAction(address,bytes,uint256)", "OWNER_GOVERNANCE.directAction(bytes,address[])",
              "OWNER_GOVERNANCE.execute(uint256,bytes)")


def domains(args):
    """For each variable a freeze-domain table marks crank-only: the entries other than the crank
    (and the forwarders, which reach it) that can write it, by profile, with access kind and sites."""
    d = Path(args.dir)
    rows = list(csv.DictReader(open(args.domains), delimiter="\t"))
    out = ["profile\tvariable\tdomain\tkey_class\tentry\tclass\thow\tlabels\tsites"]
    summary = collections.Counter()
    for prof in ("eip170", "glamsterdam"):
        t = load(d, prof)
        idx = collections.defaultdict(lambda: collections.defaultdict(list))
        for name, e in t["entries"].items():
            for c, labels in e["writes"].items():
                for lb, (how, n, sites) in labels.items():
                    idx[(c, root_of(lb).split(").")[-1])][name].append((lb, how, sites))
        tops = t["top_writers"]
        seen = set()
        for r in rows:
            if args.key_class and r["key_class"] != args.key_class:
                continue
            for c, v in variables(r["variable"]):
                c2 = {"QUESTS": "COINFLIP", "AFFILIATE": "COINFLIP"}.get(c, c) if prof == "glamsterdam" else c
                if (prof, c, v, r["domain"]) in seen:
                    continue
                seen.add((prof, c, v, r["domain"]))
                ws = idx.get((c2, v), {})
                other = {e: x for e, x in ws.items() if e not in CRANKS and e not in FORWARDERS
                         and not t["entries"][e]["instance"].endswith("_MODULE")
                         and t["entries"][e]["instance"] != "CRAPS_ENGINE"}
                for e in tops.get(c2, []):
                    other.setdefault(e, [("*TOP*", "top", [])])
                summary[(prof, "variables")] += 1
                summary[(prof, "no-other-writer" if not other else "other-writers")] += 1
                for e, xs in sorted(other.items()):
                    hows = "+".join(sorted({h for _, h, _ in xs}))
                    labels = ",".join(sorted({lb for lb, _, _ in xs}))
                    sites = ";".join(sorted({s for _, _, ss in xs for s in ss})[:4])
                    out.append(f"{prof}\t{c}.{v}\t{r['domain']}\t{r['key_class']}\t{e}\t{t['entries'][e]['class']}\t"
                               f"{hows}\t{labels}\t{sites}")
    if args.out:
        Path(args.out).write_text("\n".join(out) + "\n")
    print("\n".join(out[:1] + out[1:]))
    print(dict(summary))
    return 0
