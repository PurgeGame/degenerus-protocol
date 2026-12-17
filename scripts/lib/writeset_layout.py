"""Storage layouts for the write-set tool: solc's storageLayout output turned into slot coverage.

A location is named by a label: the container's state variable, then `[]` for a mapping value or an
array element and `.field` for a struct member (`playerState[].streak`, `wallets[]`; a dynamic
array's own slot, its length, is the bare name). ERC-7201 namespace roots are labelled
`ns(<Struct>)`. `leaves(type, label)` expands an object to the labels of its value-typed parts:
writing a whole struct writes every member, writing a slot writes every part stored in it.

Coverage rules (the soundness core; each is checked by the self-tests):

- static area: an absolute slot range covers every variable, struct member and array element whose
  slots intersect it (solc's slot/offset/numberOfBytes); a range that leaves the static area, or has
  no upper bound, is TOP;
- hashed area (mapping values, dynamic array data): the region of an element is identified by the
  keccak chain that reaches it, so a raw access at a known relative slot of an element covers the
  members at that relative slot, and an unknown or out-of-element relative slot covers every member
  of the element type (Solidity's own assumption that keccak-derived regions do not overlap).
"""

from __future__ import annotations

import re

STRUCT_RE = re.compile(r"t_struct\((\w+)\)(\d+)_storage")


class Types:
    """Every storage type solc laid out in this compile (type ids embed AST ids, so one table)."""

    def __init__(self):
        self.t = {}
        self.struct_by_ast = {}

    def add(self, types: dict | None):
        for k, v in (types or {}).items():
            self.t.setdefault(k, v)
            m = STRUCT_RE.fullmatch(k)
            if m:
                self.struct_by_ast[int(m.group(2))] = k

    def __getitem__(self, k):
        return self.t[k]

    def nslots(self, tid) -> int:
        return max(1, (int(self.t[tid]["numberOfBytes"]) + 31) // 32)

    def enc(self, tid) -> str:
        return self.t[tid]["encoding"]

    def is_struct(self, tid) -> bool:
        return bool(STRUCT_RE.fullmatch(tid))

    def is_static_array(self, tid) -> bool:
        return tid.startswith("t_array(") and self.t[tid]["encoding"] == "inplace"

    def member(self, tid, name):
        for m in self.t[tid].get("members", []):
            if m["label"] == name:
                return m
        raise KeyError(f"{tid} has no member {name}")

    def leaves(self, tid, label, depth=0):
        """Labels of the value-typed parts of an object of type tid at label."""
        if depth > 12:
            return [label + "..."]
        e = self.enc(tid)
        if e == "mapping":
            return self.leaves(self.t[tid]["value"], label + "[]", depth + 1)
        if e == "dynamic_array":
            return [label] + self.leaves(self.t[tid]["base"], label + "[]", depth + 1)
        if e == "bytes":
            return [label]
        if self.is_struct(tid):
            out = []
            for m in self.t[tid]["members"]:
                out += self.leaves(m["type"], f"{label}.{m['label']}", depth + 1)
            return out
        if self.is_static_array(tid):
            return self.leaves(self.t[tid]["base"], label + "[]", depth + 1)
        return [label]

    def cover_rel(self, tid, label, lo, hi, depth=0):
        """Labels of the parts of an object of type tid (based at relative slot 0) that occupy any
        relative slot in [lo, hi]; None when the range leaves the object."""
        n = self.nslots(tid)
        if lo < 0 or hi >= n:
            return None
        e = self.enc(tid)
        if e == "mapping":
            return [label]                     # its own slot holds nothing; named for completeness
        if e in ("dynamic_array", "bytes"):
            return [label]                     # the length (or short bytes) slot
        if self.is_struct(tid):
            out = []
            for m in self.t[tid]["members"]:
                ms = int(m["slot"])
                mn = self.nslots(m["type"]) if self.enc(m["type"]) == "inplace" else 1
                if ms + mn - 1 < lo or ms > hi:
                    continue
                sub = self.cover_rel(m["type"], f"{label}.{m['label']}", max(lo - ms, 0), min(hi - ms, mn - 1),
                                     depth + 1)
                out += sub if sub is not None else self.leaves(m["type"], f"{label}.{m['label']}")
            return out
        if self.is_static_array(tid):
            base = self.t[tid]["base"]
            bsz = int(self.t[base]["numberOfBytes"])
            if bsz >= 32:
                bn = self.nslots(base)
                if bn == 1 or not self.is_struct(base):
                    return self.leaves(base, label + "[]")
                out = []
                for r in range(lo, hi + 1):
                    sub = self.cover_rel(base, label + "[]", r % bn, r % bn, depth + 1)
                    out += sub or []
                return sorted(set(out))
            return self.leaves(base, label + "[]")
        return [label]


def _objects_rel(types, tid, label, lo, hi, depth=0):
    """[(type, label)] of the innermost objects (value types, mappings, dynamic arrays, bytes) of
    an object of type tid that occupy a relative slot in [lo, hi]."""
    n = types.nslots(tid)
    if lo < 0 or hi >= n or depth > 12:
        return None
    e = types.enc(tid)
    if e in ("mapping", "dynamic_array", "bytes"):
        return [(tid, label)]
    if types.is_struct(tid):
        out = []
        for m in types[tid]["members"]:
            ms = int(m["slot"])
            mn = types.nslots(m["type"]) if types.enc(m["type"]) == "inplace" else 1
            if ms + mn - 1 < lo or ms > hi:
                continue
            out += _objects_rel(types, m["type"], f"{label}.{m['label']}", max(lo - ms, 0), min(hi - ms, mn - 1),
                                depth + 1) or []
        return out
    if types.is_static_array(tid):
        base = types[tid]["base"]
        bn = types.nslots(base) if types.enc(base) == "inplace" else 1
        if int(types[base]["numberOfBytes"]) < 32 and types.enc(base) == "inplace" and not types.is_struct(base):
            return [(base, label + "[]")]
        out = []
        for r in range(lo, hi + 1):
            out += _objects_rel(types, base, label + "[]", r % bn, r % bn, depth + 1) or []
            if r - lo > 4096:
                break
        return list(dict.fromkeys(out))
    return [(tid, label)]


class Layout:
    """One contract's storage: {astId: (slot, offset, type, label)} and the static-area extent."""

    def __init__(self, sl: dict, types: Types, name: str):
        self.name = name
        self.types = types
        types.add(sl.get("types"))
        self.vars = {}
        self.order = []
        end = 0
        for s in sl.get("storage", []):
            row = (int(s["slot"]), int(s["offset"]), s["type"], s["label"])
            self.vars[int(s["astId"])] = row
            self.order.append(row)
            end = max(end, row[0] + (types.nslots(s["type"]) if types.enc(s["type"]) == "inplace" else 1))
        self.static_end = end
        self.namespaces = {}          # root slot -> (struct type id, label)
        self._dyn = None

    def dyn_starts(self, keccak):
        """{keccak(p): (element type, label)} for every dynamic array at a static slot p."""
        if self._dyn is None:
            self._dyn = {}
            for s, off, t, label in self.order:
                if self.types.enc(t) == "dynamic_array":
                    k = int.from_bytes(keccak(s.to_bytes(32, "big")), "big")
                    self._dyn[k] = (self.types[t]["base"], label + "[]")
        return self._dyn

    def var_at(self, slot):
        """Variables whose slots include `slot` (static area)."""
        out = []
        for row in self.order:
            s, _, t, _ = row
            n = self.types.nslots(t) if self.types.enc(t) == "inplace" else 1
            if s <= slot < s + n:
                out.append(row)
        return out

    def objects(self, lo, hi):
        """[(type, label)] of the innermost declared objects at absolute static slots [lo, hi]."""
        out = []
        if 0 <= lo and hi < self.static_end:
            for s, _, t, label in self.order:
                n = self.types.nslots(t) if self.types.enc(t) == "inplace" else 1
                if s + n - 1 < lo or s > hi:
                    continue
                out += _objects_rel(self.types, t, label, max(lo - s, 0), min(hi - s, n - 1)) or []
            return list(dict.fromkeys(out))
        for root, (tid, label) in self.namespaces.items():
            n = self.types.nslots(tid)
            if root <= lo and hi < root + n:
                return _objects_rel(self.types, tid, label, lo - root, hi - root)
        return None

    def cover_static(self, lo, hi, keccak=None):
        """Labels covering absolute static slots [lo, hi]; None when the range is not inside the
        static area, a namespace or a dynamic array's data (elements below 2**64)."""
        if hi is None:
            return None
        if keccak is not None:
            for start, (bt, label) in self.dyn_starts(keccak).items():
                if start <= lo and hi < start + (1 << 64):
                    return sorted(set(self.types.leaves(bt, label)))
        if 0 <= lo and hi < self.static_end:
            out = []
            for s, _, t, label in self.order:
                n = self.types.nslots(t) if self.types.enc(t) == "inplace" else 1
                if s + n - 1 < lo or s > hi:
                    continue
                sub = self.types.cover_rel(t, label, max(lo - s, 0), min(hi - s, n - 1))
                out += sub if sub is not None else self.types.leaves(t, label)
            return sorted(set(out))
        for root, (tid, label) in self.namespaces.items():
            n = self.types.nslots(tid)
            if root <= lo and hi < root + n:
                return sorted(set(self.types.cover_rel(tid, label, lo - root, hi - root) or []))
        return None
