"""Dynamic containment check of the write-set table: every SSTORE Foundry recorded (forge test
--json -vvvvv) must land in the static write set of the entry whose call caused it.

Attribution: a frame runs in the storage of its own account, or of its caller's context for a
DELEGATECALL. The entry of a protocol frame is the nearest enclosing call into a deployed protocol
account made by a non-protocol account (the test, a pranked player, a mock coordinator, an outside
contract re-entering). Constructor frames are deployment, not entries, and are skipped.

Slot decoding uses the container's storage layout: static slots directly; mapping values and array
data by recomputing keccak bases from candidate keys (small integers, ticket-key flag forms, every
address and calldata word in the test's traces), nested twice; keccak(s) of every static slot for
the protocol's own hashed regions. A slot no candidate explains is counted as unresolved, never as
contained. Each decoded SSTORE is checked byte by byte: every field whose bytes changed must be in
the entry's static writes for that container (or the entry has a TOP write there); a store that
changes nothing must hit a slot one of whose fields is in that set.
"""

from __future__ import annotations

import bisect
import collections
import gzip
import json
import re
from pathlib import Path

from writeset import keccak
from writeset_layout import Layout, Types

ARRAY_BOUND = 1 << 32


def k32(*words):
    return int.from_bytes(keccak(b"".join((w % (1 << 256)).to_bytes(32, "big") for w in words)), "big")


class Decoder:
    """Slot -> [(label, byte_lo, byte_hi)] for one container layout."""

    def __init__(self, layout: Layout, types: Types):
        self.L = layout
        self.t = types
        self.elems = {}             # exact element base -> (type, label)
        self.regions = []           # sorted [(start, type or None, label, element slots)]
        self._starts = None
        self.keys_done = set()
        self.nested = []            # (slot, type, label) of mapping / dyn objects to expand

    # -- field parts in one slot of an object ------------------------------------------------
    def parts(self, tid, label, rel, depth=0):
        """Value-typed parts of an object of type tid stored in its relative slot rel."""
        t = self.t
        e = t.enc(tid)
        if e in ("mapping", "dynamic_array", "bytes"):
            return [(label, 0, 31)] if rel == 0 else []
        if t.is_struct(tid):
            out = []
            for m in t[tid]["members"]:
                ms = int(m["slot"])
                mn = t.nslots(m["type"]) if t.enc(m["type"]) == "inplace" else 1
                if ms <= rel < ms + mn:
                    if t.is_struct(m["type"]) or t.is_static_array(m["type"]):
                        out += self.parts(m["type"], f"{label}.{m['label']}", rel - ms, depth + 1)
                    elif t.enc(m["type"]) != "inplace":
                        out.append((f"{label}.{m['label']}", 0, 31))
                    else:
                        off = int(m["offset"])
                        out.append((f"{label}.{m['label']}", off, off + int(t[m["type"]]["numberOfBytes"]) - 1))
            return out
        if t.is_static_array(tid):
            b = t[tid]["base"]
            if t.is_struct(b) or t.is_static_array(b):
                bn = t.nslots(b)
                return self.parts(b, label + "[]", rel % bn, depth + 1)
            if t.enc(b) != "inplace":
                return [(label + "[]", 0, 31)]
            return [(label + "[]", 0, 31)]
        return [(label, 0, int(t[tid]["numberOfBytes"]) - 1)]

    def objects_with_hashes(self):
        """(slot, type, label) of every mapping / dynamic array / bytes object in the static
        area and namespaces (descending into structs and static arrays)."""
        out = []
        t = self.t

        def walk(slot, tid, label, depth=0):
            e = t.enc(tid)
            if e in ("mapping", "dynamic_array", "bytes"):
                out.append((slot, tid, label))
            elif t.is_struct(tid) and depth < 8:
                for m in t[tid]["members"]:
                    walk(slot + int(m["slot"]), m["type"], f"{label}.{m['label']}", depth + 1)
            elif t.is_static_array(tid) and depth < 8:
                b = t[tid]["base"]
                if t.enc(b) != "inplace" or t.is_struct(b) or t.is_static_array(b):
                    bn = t.nslots(b) if t.enc(b) == "inplace" else 1
                    n = t.nslots(tid) // bn
                    for i in range(min(n, 4096)):
                        walk(slot + i * bn, b, label + "[]", depth + 1)
        for s, off, tid, label in self.L.order:
            walk(s, tid, label)
        for root, (tid, label) in self.L.namespaces.items():
            walk(root, tid, label)
        return out

    def build(self, keys1, keys2, keys3, observed):
        """Mapping elements for keys1 at the top level; nested objects inside elements whose key is
        in keys2 (mapping keys keys3 below the top level); dynamic data starts; and keccak(s) of
        every static slot (protocol-defined regions). Only elements and regions that contain an
        observed slot are kept (the rest cannot explain any store)."""
        self.obs = observed
        self.obs_sorted = sorted(observed)
        for slot, tid, label in self.objects_with_hashes():
            self._expand(slot, tid, label, 0, keys1, keys2, keys3)
        dyn_slots = {slot for slot, tid, label in self.objects_with_hashes()
                     if self.t.enc(tid) in ("dynamic_array", "bytes")}
        for s in range(min(self.L.static_end, 8192)):
            if s in dyn_slots:
                continue                      # keccak(s) is that array's own data
            covering = self.L.cover_static(s, s) or []
            for lb in covering[:1]:
                self._region(k32(s), None, lb + "~h", 1)
        self._starts = None

    def _region(self, start, tid, label, bn):
        i = bisect.bisect_left(self.obs_sorted, start)
        if i < len(self.obs_sorted) and self.obs_sorted[i] - start < ARRAY_BOUND:
            self.regions.append((start, tid, label, bn))

    def _expand(self, slot, tid, label, depth, keys1, keys2, keys3):
        t = self.t
        e = t.enc(tid)
        if depth > 2:
            return
        if e == "mapping":
            v = t[tid]["value"]
            nested = self._has_hash(v)
            span = min(self.t.nslots(v), 64) if self.t.enc(v) == "inplace" else 1
            obs = self.obs
            for k in (keys1 if depth == 0 else keys3):
                el = k32(k, slot)
                if any((el + o) in obs for o in range(span)):
                    self.elems[el] = (v, label + "[]")
                if nested and (depth > 0 or k in keys2):
                    for s2, t2, l2 in self._inner(el, v, label + "[]"):
                        self._expand(s2, t2, l2, depth + 1, keys1, keys2, keys3)
        elif e == "dynamic_array":
            b = t[tid]["base"]
            bn = t.nslots(b) if t.enc(b) == "inplace" else 1
            start = k32(slot)
            self._region(start, b, label + "[]", bn)
            # a dynamic array's slots are also the bases of protocol-defined regions
            if self._has_hash(b):
                for i in range(64):
                    for s2, t2, l2 in self._inner(start + i * bn, b, label + "[]"):
                        self._expand(s2, t2, l2, depth + 1, keys1, keys2, keys3)
        elif e == "bytes":
            self._region(k32(slot), None, label, 1)

    def _has_hash(self, tid):
        t = self.t
        e = t.enc(tid)
        if e in ("mapping", "dynamic_array", "bytes"):
            return True
        if t.is_struct(tid):
            return any(self._has_hash(m["type"]) for m in t[tid]["members"])
        if t.is_static_array(tid):
            return self._has_hash(t[tid]["base"])
        return False

    def _inner(self, base, tid, label):
        """(slot, type, label) of the hashed objects inside an object at absolute slot base."""
        t = self.t
        e = t.enc(tid)
        if e in ("mapping", "dynamic_array", "bytes"):
            return [(base, tid, label)]
        out = []
        if t.is_struct(tid):
            for m in t[tid]["members"]:
                out += self._inner(base + int(m["slot"]), m["type"], f"{label}.{m['label']}")
        elif t.is_static_array(tid):
            b = t[tid]["base"]
            if t.enc(b) != "inplace" or t.is_struct(b) or t.is_static_array(b):
                bn = t.nslots(b) if t.enc(b) == "inplace" else 1
                for i in range(min(t.nslots(tid) // bn, 256)):
                    out += self._inner(base + i * bn, b, label + "[]")
        return out

    def decode(self, slot):
        """[(label, byte_lo, byte_hi)] or None when unresolved."""
        L = self.L
        if slot < L.static_end:
            out = []
            for s, off, tid, label in L.order:
                n = self.t.nslots(tid) if self.t.enc(tid) == "inplace" else 1
                if s <= slot < s + n:
                    if self.t.enc(tid) == "inplace" and not self.t.is_struct(tid) and not self.t.is_static_array(tid):
                        out.append((label, off, off + int(self.t[tid]["numberOfBytes"]) - 1))
                    else:
                        out += self.parts(tid, label, slot - s)
            return out
        for root, (tid, label) in L.namespaces.items():
            if root <= slot < root + self.t.nslots(tid):
                return self.parts(tid, label, slot - root)
        for off in range(0, 64):
            hit = self.elems.get(slot - off)
            if hit is not None:
                tid, label = hit
                if off < self.t.nslots(tid) or self.t.enc(tid) != "inplace":
                    if self.t.enc(tid) != "inplace":
                        return [(label, 0, 31)] if off == 0 else None
                    return self.parts(tid, label, off)
        if self._starts is None:
            self.regions.sort(key=lambda r: r[0])
            self._starts = [r[0] for r in self.regions]
        i = bisect.bisect_right(self._starts, slot) - 1
        while i >= 0 and slot - self.regions[i][0] < ARRAY_BOUND:
            start, tid, label, bn = self.regions[i]
            if slot - start < ARRAY_BOUND:
                if tid is None:
                    return [(label, 0, 31)]
                return self.parts(tid, label, (slot - start) % bn)
            i -= 1
        return None


def changed_parts(parts, old, new):
    """The parts whose bytes differ between old and new (all parts when nothing changed)."""
    if old is None or new is None:
        return parts, False
    diff = old ^ new
    if diff == 0:
        return parts, True
    out = []
    for lb, lo, hi in parts:
        mask = ((1 << (8 * (hi - lo + 1))) - 1) << (8 * lo)
        if diff & mask:
            out.append((lb, lo, hi))
    covered = 0
    for lb, lo, hi in parts:
        covered |= ((1 << (8 * (hi - lo + 1))) - 1) << (8 * lo)
    if diff & ~covered:
        out.append(("<bytes outside every declared field>", 0, 31))
    return out, False


# ----------------------------------------------------------------------------------------------
# the trace walk
# ----------------------------------------------------------------------------------------------

FLAGS = (1 << 22, 1 << 23, 3 << 22)


def words_of(hexdata, skip_selector=True):
    h = (hexdata or "0x")[2:]
    if skip_selector:
        h = h[8:]
    out = []
    for i in range(0, len(h) - 63, 64):
        try:
            out.append(int(h[i:i + 64], 16))
        except ValueError:
            pass
    return out


def iter_tests(log_paths, reduced_lines):
    for p in log_paths:
        for line in reduced_lines(p):
            if not line.startswith("{"):
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            for suite, body in obj.items():
                if not isinstance(body, dict) or "test_results" not in body:
                    continue
                for name, res in body["test_results"].items():
                    yield suite, name, res


def harvest(res, protocol):
    """Candidate mapping keys of one test: addresses, call and return words, event topics and data
    words of its frames, and the words its SSTOREs wrote (keys are often stored or emitted)."""
    keys = set()
    for phase, body in res.get("traces") or []:
        for n in (body or {}).get("arena") or []:
            t = n["trace"]
            for a in (t.get("address"), t.get("caller")):
                if a:
                    keys.add(int(a, 16))
            for w in words_of(t.get("data")) + words_of(t.get("output"), False):
                keys.add(w)
            for lg in n.get("logs") or []:
                raw = lg.get("raw_log") or {}
                for tp in raw.get("topics") or []:
                    try:
                        keys.add(int(tp, 16))
                    except ValueError:
                        pass
                keys.update(words_of(raw.get("data"), False))
            for st in t.get("steps") or []:
                sc = st.get("storage_change") if isinstance(st, dict) else None
                if isinstance(sc, dict):
                    for k in ("value", "had_value"):
                        if sc.get(k) is not None:
                            keys.add(int(str(sc[k]), 16))
    return keys


CHEATCODE = "0x7109709ecfa91a80626ff3989d68f67f5b1dd12d"
ETCH = "b4d6c782"                                  # etch(address,bytes)


def masked_sha(code: bytes, ranges):
    import hashlib
    b = bytearray(code)
    for start, length in ranges:
        b[start:start + length] = bytes(min(length, max(0, len(b) - start)))
    return hashlib.sha256(bytes(b)).hexdigest()


def is_protocol_code(cands, code: bytes):
    """cands: [(sha256 of the artifact runtime with immutables zeroed, immutable byte ranges)]."""
    return any(len(code) >= max((s + l for s, l in r), default=0) and masked_sha(code, r) == h for h, r in cands)


def etched(res, protocol):
    """Protocol addresses whose code the test replaced (vm.etch, deployCodeTo): the code there is the
    test's, so those accounts count as outside the protocol for this test."""
    out = set()
    for phase, body in res.get("traces") or []:
        for n in (body or {}).get("arena") or []:
            t = n["trace"]
            if (t.get("address") or "").lower() == CHEATCODE:
                data = (t.get("data") or "0x")[2:]
                if data[:8] == ETCH and len(data) >= 72:
                    a = "0x" + data[8 + 24:8 + 64]
                    if a in protocol:
                        out.add(a)
    return out


def frames(res, protocol, addr2key, expected=None, foreign_log=None):
    """Yield (phase, entry (key, selector) or None, ctx key, sstores, why) per protocol frame with
    SSTORE steps, and (phase, entry, None, (callee key, selector, kind), "frame") per protocol frame
    entered from a protocol frame. With `expected` ({address: set of runtime-code sha256}), a frame
    whose code address holds code the test etched (vm.etch with other bytes, until it etches the
    protocol's code back) is the test's code: it is not a protocol frame, and calls it makes into
    the protocol are entries."""
    import hashlib
    code_state = {}                       # address -> True while it holds foreign code
    for phase, body in res.get("traces") or []:
        arena = (body or {}).get("arena") or []
        ctx, entry, created, prot = {}, {}, {}, {}
        for n in arena:
            i, t, p = n["idx"], n["trace"], n.get("parent")
            kind = t.get("kind", "")
            to = (t.get("address") or "").lower()
            if expected is not None and to == CHEATCODE:
                data = (t.get("data") or "0x")[2:]
                if data[:8] == ETCH and len(data) >= 136:
                    a = "0x" + data[8 + 24:8 + 64]
                    if a in protocol:
                        try:
                            off = int(data[8 + 64:8 + 128], 16) * 2
                            ln = int(data[8 + off:8 + off + 64], 16)
                            code = bytes.fromhex(data[8 + off + 64:8 + off + 64 + 2 * ln])
                            ok = is_protocol_code(expected.get(a, ()), code)
                        except ValueError:
                            ok = False
                        code_state[a] = not ok
                        if foreign_log is not None and not ok:
                            foreign_log.add(a)
            if expected is not None and kind in ("CREATE", "CREATE2") and to in protocol:
                # a test that deploys its own contracts can land one on a predicted protocol
                # address: only the protocol's runtime (immutables masked) counts as protocol code
                out_ = (t.get("output") or "0x")[2:]
                try:
                    ok = is_protocol_code(expected.get(to, ()), bytes.fromhex(out_))
                except ValueError:
                    ok = False
                code_state[to] = not ok
                if foreign_log is not None and not ok:
                    foreign_log.add(to)
            ctx[i] = ctx.get(p, to) if kind in ("DELEGATECALL", "CALLCODE") and p is not None else to
            created[i] = kind in ("CREATE", "CREATE2") or (p is not None and created.get(p, False))
            prot[i] = ctx[i] in protocol and not code_state.get(to, False)
            pprot = prot.get(p, False) if p is not None else False
            if prot[i] and kind in ("CALL", "STATICCALL") and not pprot:
                data = (t.get("data") or "0x")[2:]
                sel = data[:8] if len(data) >= 8 else None
                entry[i] = (addr2key[ctx[i]], sel)
            elif prot[i] and pprot:
                entry[i] = entry.get(p)
            elif prot[i]:
                entry[i] = ("?delegate-from-outside", None)
            else:
                entry[i] = None
            steps = t.get("steps") or []
            sc = [st["storage_change"] for st in steps if isinstance(st, dict)
                  and isinstance(st.get("storage_change"), dict) and st["storage_change"].get("reason") == "SSTORE"]
            if sc and prot[i]:
                yield phase, entry[i], addr2key[ctx[i]], sc, ("constructor" if created[i] else None)
            # a protocol frame entered from inside another protocol frame: (callee key, selector)
            if (p is not None and pprot and prot[i] and to in protocol and kind in ("CALL", "DELEGATECALL", "STATICCALL")
                    and not created[i]):
                data = (t.get("data") or "0x")[2:]
                yield phase, entry[i], None, (addr2key[to], data[:8] if len(data) >= 8 else None, kind), "frame"


def check(log_paths, table, prog_types, layouts, addresses, reduced_lines, log=lambda m: print(m, flush=True),
          expected=None):
    """Containment over every SSTORE in the logs. table: the eip170 write-set table;
    layouts: {container key: Layout}; addresses: {key: address}."""
    addr2key = {}
    for k, a in addresses.items():
        k2 = {"DGVE": "VAULT.ethShare", "DGVF": "VAULT.flipShare"}.get(k, k)
        if k2 in table["instances"] or k2 in layouts:
            addr2key[a.lower()] = k2
    protocol = set(addr2key)
    sel_index = {}
    for name, e in table["entries"].items():
        sel_index[(e["instance"], e["selector"])] = name
    static = collections.defaultdict(lambda: collections.defaultdict(set))
    tops = collections.defaultdict(set)
    static_frames = collections.defaultdict(set)
    for name, e in table["entries"].items():
        for f in e.get("frames", []):
            static_frames[name].add(tuple(f[:4]))
        for c, labels in e["writes"].items():
            static[name][c] |= set(labels)
        for c, why, _ in e["top_writes"]:
            tops[name].add(c)
    # pass 1: keys
    keys = set(range(1 << 13)) | {i | f for i in range(4096) for f in FLAGS}
    keys |= {int(a, 16) for a in addresses.values()}
    observed = collections.defaultdict(set)
    actor_tests = collections.Counter()
    frame_accounts = set()
    ntests = 0
    for suite, name, res in iter_tests(log_paths, reduced_lines):
        ntests += 1
        prot_t = protocol if expected is not None else protocol - etched(res, protocol)
        hk = harvest(res, prot_t)
        keys |= hk
        actor_tests.update(k for k in hk if (1 << 152) <= k < (1 << 160))
        for phase, body in res.get("traces") or []:
            for n in (body or {}).get("arena") or []:
                for a in (n["trace"].get("address"), n["trace"].get("caller")):
                    if a:
                        frame_accounts.add(int(a, 16))
        for phase, ent, c, scs, why in frames(res, prot_t, addr2key, expected):
            if why == "frame":
                continue
            for ch in scs:
                observed[c].add(int(str(ch["key"]), 16))
    # nested mappings are expanded over a product of key sets, so only the accounts that ran a
    # frame and the 1,536 address-shaped words seen in the most tests join the small integers there
    actors = frame_accounts | {k for k, _ in actor_tests.most_common(1536)}
    keys2 = set(range(2048)) | {i | f for i in range(2048) for f in FLAGS} | {int(a, 16) for a in addresses.values()} | actors
    keys3 = set(range(512)) | {int(a, 16) for a in addresses.values()} | actors
    log(f"pass 1: {ntests} test results, {len(keys)} candidate keys")
    decoders = {}

    def dec(c):
        if c not in decoders:
            d = Decoder(layouts[c], prog_types)
            d.build(sorted(keys), keys2, keys3, observed[c])
            decoders[c] = d
            log(f"decoder {c}: {len(d.elems)} elements, {len(d.regions)} regions")
        return decoders[c]
    stats = collections.Counter()
    violations = collections.defaultdict(list)
    unresolved = collections.Counter()
    unresolved_samples = []
    etched_keys = collections.Counter()
    entries_seen = collections.Counter()
    tests_seen = set()
    for suite, tname, res in iter_tests(log_paths, reduced_lines):
        tests_seen.add(f"{suite}::{tname}")
        if expected is None:
            et = etched(res, protocol)
            if et:
                stats["tests_with_etched_protocol_code"] += 1
                etched_keys.update(addr2key[a] for a in et)
            it = frames(res, protocol - et, addr2key)
        else:
            flog = set()
            it = list(frames(res, protocol, addr2key, expected, flog))
            if flog:
                stats["tests_with_foreign_code_etched"] += 1
                etched_keys.update(addr2key[a] for a in flog)
        for phase, ent, c, scs, why in it:
            if why == "frame":
                if ent is None or ent[0] == "?delegate-from-outside":
                    continue
                sel0 = ent[1] if ent[1] else None
                name0 = sel_index.get((ent[0], sel0)) or sel_index.get((ent[0], "receive" if sel0 is None else "fallback"))
                if name0 is None:
                    continue
                key, sel, kind = scs
                callee = sel_index.get((key, sel)) if sel else (sel_index.get((key, "receive")) or sel_index.get((key, "fallback")))
                if callee is None:
                    callee = sel_index.get((key, "fallback"))
                stats["frames"] += 1
                fname = callee[len(key) + 1:].split("(")[0] if callee else None
                got = {(f[1], f[2].split(".", 1)[1]) for f in static_frames[name0]}
                if callee is not None and (key, fname) in got:
                    stats["frames_contained"] += 1
                else:
                    stats["frame_violation"] += 1
                    violations[("FRAME", name0, f"{key}.{sel}:{kind}")].append(f"{suite}::{tname}")
                continue
            if why == "constructor":
                stats["sstore_in_constructor"] += len(scs)
                continue
            if ent is None or ent[0] == "?delegate-from-outside":
                stats["sstore_unattributed"] += len(scs)
                continue
            sel = ent[1] if ent[1] else None
            name = sel_index.get((ent[0], sel)) or sel_index.get((ent[0], "receive" if sel is None else "fallback"))
            if name is None:
                stats["sstore_unknown_entry"] += len(scs)
                violations[("?", ent[0], str(sel))].append(f"{suite}::{tname}")
                continue
            entries_seen[name] += len(scs)
            if c not in layouts:
                stats["sstore_no_layout"] += len(scs)
                continue
            d = dec(c)
            for ch in scs:
                stats["sstore"] += 1
                slot = int(str(ch["key"]), 16)
                old = None if ch.get("had_value") is None else int(str(ch["had_value"]), 16)
                new = None if ch.get("value") is None else int(str(ch["value"]), 16)
                parts = d.decode(slot)
                if parts is None:
                    stats["unresolved"] += 1
                    unresolved[(name, c)] += 1
                    if len(unresolved_samples) < 40:
                        unresolved_samples.append(f"{name} {c} {hex(slot)} {suite}::{tname}")
                    continue
                stats["decoded"] += 1
                if c in tops[name]:
                    stats["contained_by_top"] += 1
                    continue
                allowed = static[name].get(c, set())
                ch_parts, same = changed_parts(parts, old, new)
                labels = {lb for lb, _, _ in ch_parts}
                slot_labels = {lb for lb, _, _ in parts}
                if same:
                    ok = bool(slot_labels & allowed)
                else:
                    pad = "<bytes outside every declared field>" in labels
                    ok = (labels - {"<bytes outside every declared field>"}) <= allowed and \
                         (not pad or bool(slot_labels & allowed))
                if ok:
                    stats["contained"] += 1
                else:
                    stats["violation"] += 1
                    missing = sorted((labels if not same else slot_labels) - allowed)
                    violations[(name, c, ",".join(missing))].append(f"{suite}::{tname} slot {hex(slot)}")
    return {"tests": len(tests_seen), "stats": dict(stats), "entries_observed": len(entries_seen),
            "entries": dict(entries_seen.most_common()),
            "violations": {"|".join(k): v[:5] + ([f"... {len(v)} total"] if len(v) > 5 else []) for k, v in violations.items()},
            "unresolved_by_entry": {f"{k[0]}|{k[1]}": v for k, v in unresolved.most_common()},
            "unresolved_samples": unresolved_samples,
            "etched_accounts": dict(etched_keys)}
