"""Sound per-entry storage write sets (and read sets) of the deployed protocol, from solc's AST.

For every externally callable function of every deployed contract of a profile, the analysis walks
the function and everything it can run in the same transaction: internal and library calls
(virtual and `super` calls resolved in the deployed contract's linearization), modifiers,
delegatecalls into the Game and Craps modules, calls into other protocol contracts, and assembly.
Each storage access becomes a location of the container whose storage it touches (see
writeset_layout for the labels); accesses the analysis cannot place become TOP rows naming the
container and the reason, never dropped.

Values are abstracted per function and per calling context (the abstract values of the arguments):

  ('c', n)              a known constant
  ('d', lo, hi)         any other number, with bounds when known (hi None: unbounded)
  ('b', bytes)          a known byte string
  ('s', path, lo, hi)   a storage slot: the slot of `path` plus an offset in [lo, hi]
  ('a', who)            an address: a deployment key, 'THIS', 'SENDER', 'ZERO', ('OUT', name) for a
                        named outside address, ('?', type) for an unknown one
  ('sel', hex)          a 4-byte selector
  ('cd', sel, args)     calldata: selector (hex, 'FRAME' for the frame's own calldata, None unknown)
  ('w', words)          a list of 32-byte words (abi.encode, memory scratch) for keccak
  ('top',)              anything

A path is (root, step, ...): root ('v', astId) for a declared state variable or ('raw', n) for an
absolute slot; steps ('k',) a mapping value or array element, ('f', name, structAstId) a struct
member, ('o', lo, hi) a raw slot offset, ('h',) any slot hashed from the path. keccak over [key,
slot] and over [slot] follow Solidity's mapping and dynamic-array rules; keccak of constants is
computed. Locals are flow-insensitive per function (a fixpoint over every assignment, widened after
a few rounds); memory structs and arrays are one value per variable.

Soundness assumptions (also in docs/audit/WRITESET.md): the compiler's AST and storage layout are
correct; keccak-derived regions do not overlap one another or the static area (Solidity's own
model); calls whose target cannot be resolved bind to every deployed contract that has the selector
(or a fallback) plus the outside world; code outside the protocol is not followed (its re-entry into
a protocol entry is that entry's own row).
"""

from __future__ import annotations

import re
import sys
from collections import defaultdict

from writeset_layout import Layout, Types

import os
DEBUG = bool(os.environ.get("WS_DEBUG"))
U256 = 1 << 256
MASK = U256 - 1
TOP = frozenset({("top",)})
NONE = frozenset()
DATA = frozenset({("d", 0, None)})
WIDEN_AFTER = 3
MAX_ROUNDS = 40
WLO = -(1 << 70)                     # the lower bound of a widened slot offset


def keccak(data: bytes) -> bytes:
    try:
        import sha3
        return sha3.keccak_256(data).digest()
    except ImportError:
        from Crypto.Hash import keccak as _k
        h = _k.new(digest_bits=256)
        h.update(data)
        return h.digest()


def C(n):
    return frozenset({("c", n & MASK)})


def Dv(lo=0, hi=None):
    return frozenset({("d", lo, hi)})


def S(path, lo=0, hi=0):
    return ("s", tuple(path), lo, hi)


# ----------------------------------------------------------------------------------------------
# abstract value helpers
# ----------------------------------------------------------------------------------------------

def norm(v):
    """Merge data atoms, cap constants and slot intervals (keeps values finite)."""
    if not v:
        return NONE
    if ("top",) in v:
        return TOP
    consts = [a for a in v if a[0] == "c"]
    datas = [a for a in v if a[0] == "d"]
    rest = [a for a in v if a[0] not in ("c", "d")]
    if len(consts) > 8:
        lo = min(a[1] for a in consts)
        hi = max(a[1] for a in consts)
        datas.append(("d", lo, hi))
        consts = []
    if datas:
        lo = min(a[1] for a in datas)
        his = [a[2] for a in datas]
        hi = None if any(h is None for h in his) else max(his)
        datas = [("d", lo, hi)]
    slots = defaultdict(list)
    other = []
    for a in rest:
        if a[0] == "s":
            slots[a[1]].append(a)
        else:
            other.append(a)
    sts = [a for a in other if a[0] == "st"]
    if len(sts) > 1:
        other = [a for a in other if a[0] != "st"] + [merge_st(sts)]
    out = consts + datas + other
    for p, xs in slots.items():
        # drop an interval another one of the same path contains
        xs = [x for x in xs if not any(y is not x and y[2] <= x[2] and (y[3] is None or (x[3] is not None and y[3] >= x[3]))
                                       and y != x for y in xs)] or xs
        if len(xs) > 6:
            lo = min(x[2] for x in xs)
            his = [x[3] for x in xs]
            out.append(("s", p, lo, None if any(h is None for h in his) else max(his)))
        else:
            out += xs
    if len(out) > 64:
        return TOP
    return frozenset(out)


def merge_st(sts):
    fields = defaultdict(set)
    for a in sts:
        for f, v in a[1]:
            fields[f] |= v
    return ("st", tuple(sorted((f, norm(frozenset(v))) for f, v in fields.items())))


def field_of(v, name):
    """The value of member `name` of a memory struct value: its own field values, plus every atom
    that is not a struct (a whole copy, data, unknown)."""
    out = set()
    for a in v:
        if a[0] == "st":
            for f, fv in a[1]:
                if f == name:
                    out |= fv
        else:
            out.add(a)
    return norm(frozenset(out))


def join(*vs):
    out = set()
    for v in vs:
        if isinstance(v, tuple):
            for x in v:
                out |= x
        elif v:
            out |= v
    return norm(frozenset(out))


def widen(old, new):
    """Widen intervals that grew between rounds to unbounded."""
    if old == new:
        return new
    out = set()
    for a in new:
        if a[0] == "s" and a not in old:
            out.add(("s", a[1], 0 if a[2] >= 0 else WLO, None))
        elif a[0] == "c" and a not in old:
            out.add(("d", 0, None))
        elif a[0] == "d" and a not in old:
            out.add(("d", 0, None))
        elif a[0] == "st" and a not in old:
            olds = dict(next((b[1] for b in old if b[0] == "st"), ()))
            out.add(("st", tuple((f, widen(olds.get(f, NONE), v)) for f, v in a[1])))
        else:
            out.add(a)
    return norm(frozenset(out))


def bounds(v):
    """(lo, hi) of a value with no slot provenance, or None when it has one (or is unknown)."""
    lo, hi = None, -1
    for a in v:
        if a[0] == "z":
            a = ("c", 0)
        if a[0] == "c":
            lo = a[1] if lo is None else min(lo, a[1])
            hi = a[1] if hi is not None and a[1] > hi else hi
        elif a[0] == "d":
            lo = a[1] if lo is None else min(lo, a[1])
            hi = None if a[2] is None or hi is None else max(hi, a[2])
        elif a[0] in ("b", "sel", "a", "cd", "w"):
            lo = 0 if lo is None else min(lo, 0)
            hi = None
        else:
            return None
    if lo is None:
        return (0, None)
    return (lo, hi)


def has_slot(v):
    return any(a[0] in ("s", "top") for a in v)


def const_of(v):
    if len(v) == 1:
        (a,) = v
        if a[0] == "c":
            return a[1]
    return None


def bound_type(v, tstr):
    """Clamp a value to the range of an unsigned integer type (a narrowing conversion)."""
    m = re.fullmatch(r"uint(\d+)", tstr or "")
    if not m:
        return v
    bits = int(m.group(1))
    if bits == 256:
        return v
    lim = (1 << bits) - 1
    out = set()
    for a in v:
        if a[0] == "c":
            out.add(("c", a[1] & lim))
        elif a[0] == "d":
            hi = lim if a[2] is None else min(a[2], lim)
            out.add(("d", min(a[1], hi), hi))
        else:
            out.add(("d", 0, lim))
    return norm(frozenset(out))


def arith(op, x, y):
    """op over two abstract values (Solidity or Yul operator name). An empty operand (no value
    reaches it yet) counts as any number."""
    x = x or DATA
    y = y or DATA
    cx, cy = const_of(x), const_of(y)
    if cx is not None and cy is not None:
        try:
            r = {"+": cx + cy, "add": cx + cy, "-": cx - cy, "sub": cx - cy, "*": cx * cy, "mul": cx * cy,
                 "/": cx // cy if cy else 0, "div": cx // cy if cy else 0, "%": cx % cy if cy else 0,
                 "mod": cx % cy if cy else 0, "&": cx & cy, "and": cx & cy, "|": cx | cy, "or": cx | cy,
                 "^": cx ^ cy, "xor": cx ^ cy, "<<": cx << cy if cy < 512 else 0,
                 "shl": cy << cx if cx < 512 else 0, ">>": cx >> cy if cy < 512 else 0,
                 "shr": cy >> cx if cx < 512 else 0, "**": pow(cx, cy, U256) if cy < 4096 else 0,
                 "exp": pow(cx, cy, U256) if cy < 4096 else 0}.get(op)
        except Exception:
            r = None
        if r is not None:
            return C(r)
    if op in ("+", "add"):
        out = set()
        for a in x:
            for b in y:
                out.add(_add(a, b))
        return norm(frozenset(out))
    if op in ("-", "sub"):
        out = set()
        for a in x:
            for b in y:
                if a[0] == "s" and b[0] == "c":
                    out.add(("s", a[1], a[2] - b[1], None if a[3] is None else a[3] - b[1]))
                elif a[0] == "s" or b[0] == "s" or a[0] == "top" or b[0] == "top":
                    out.add(("top",))
                else:
                    out.add(("d", 0, None))
        return norm(frozenset(out))
    if has_slot(x) or has_slot(y):
        if op in ("|", "or") and (const_of(y) == 0 or const_of(x) == 0):
            return x if const_of(y) == 0 else y
        return TOP
    bx, by = bounds(x), bounds(y)
    if bx is None or by is None:
        return TOP
    if op in ("*", "mul"):
        if bx[1] is not None and by[1] is not None and bx[1] * by[1] < U256:
            return Dv(0, bx[1] * by[1])
        return DATA
    if op in ("/", "div"):
        return Dv(0, bx[1])
    if op in ("%", "mod"):
        if by[1] is not None and by[1] > 0:
            return Dv(0, by[1] - 1 if bx[1] is None else min(by[1] - 1, bx[1]))
        return Dv(0, bx[1])
    if op in ("&", "and"):
        his = [h for h in (bx[1], by[1]) if h is not None]
        return Dv(0, min(his) if his else None)
    if op in ("|", "or", "^", "xor"):
        if bx[1] is not None and by[1] is not None:
            return Dv(0, (1 << max(bx[1], by[1]).bit_length()) - 1)
        return DATA
    if op == ">>":
        if by[0] is not None and bx[1] is not None:
            return Dv(0, bx[1] >> by[0])
        return Dv(0, bx[1])
    if op == "shr":
        if bx[0] is not None and by[1] is not None:
            return Dv(0, by[1] >> bx[0])
        return Dv(0, by[1])
    if op == "<<":
        if bx[1] is not None and by[1] is not None and by[1] < 256 and (bx[1] << by[1]) < U256:
            return Dv(0, bx[1] << by[1])
        return DATA
    if op == "shl":
        if by[1] is not None and bx[1] is not None and bx[1] < 256 and (by[1] << bx[1]) < U256:
            return Dv(0, by[1] << bx[1])
        return DATA
    if op in ("==", "!=", "<", ">", "<=", ">=", "&&", "||", "eq", "lt", "gt", "slt", "sgt", "iszero"):
        return Dv(0, 1)
    if op == "byte":
        return Dv(0, 255)
    return DATA


def _add(a, b):
    if a[0] == "s" and b[0] == "s":
        return ("top",)
    if b[0] == "s":
        a, b = b, a
    if a[0] == "s":
        if b[0] == "c":
            return ("s", a[1], a[2] + b[1], None if a[3] is None else a[3] + b[1])
        if b[0] == "d":
            return ("s", a[1], a[2] + b[1], None if (a[3] is None or b[2] is None) else a[3] + b[2])
        return ("s", a[1], a[2], None)
    if a[0] == "top" or b[0] == "top":
        return ("top",)
    if a[0] == "c" and b[0] == "c":
        return ("c", (a[1] + b[1]) & MASK)
    ba, bb = bounds(frozenset({a})), bounds(frozenset({b}))
    if ba is None or bb is None or ba[1] is None or bb[1] is None or ba[1] + bb[1] >= U256:
        return ("d", 0, None)
    return ("d", ba[0] + bb[0], ba[1] + bb[1])


def slot_path(a):
    """The path an ('s', ...) atom names, with a raw offset step when its offset is not zero."""
    _, p, lo, hi = a
    if lo == 0 and hi == 0:
        return p
    return p + (("o", lo, hi),)


MAX_PATH = 8


def _deep(p):
    return len(p) > MAX_PATH


def hash_words(words):
    """keccak over a list of word values (None: unknown word). A chain deeper than MAX_PATH steps
    is a hash of hashes (a seed), not a slot: plain data (TOP if ever used as a slot)."""
    if any(w is None for w in words) or not words:
        return DATA
    if all(const_of(w) is not None for w in words) and len(words) != 2:
        return C(int.from_bytes(keccak(b"".join(const_of(w).to_bytes(32, "big") for w in words)), "big"))
    out = set()
    if len(words) == 2:
        for a in words[1]:
            if a[0] == "s" and not _deep(a[1]):
                out.add(S(slot_path(a) + (("k",),)))
            elif a[0] == "c":
                out.add(S((("raw", a[1]), ("k",))))
            elif a[0] == "top":
                out.add(("top",))
            elif a[0] == "s":
                out.add(("d", 0, None))
        if not out:
            if all(const_of(w) is not None for w in words):
                return C(int.from_bytes(keccak(b"".join(const_of(w).to_bytes(32, "big") for w in words)), "big"))
            return DATA
        return frozenset(out)
    if len(words) == 1:
        for a in words[0]:
            if a[0] == "s" and not _deep(a[1]):
                out.add(S(slot_path(a) + (("k",),)))
            elif a[0] == "top":
                out.add(("top",))
        return frozenset(out) if out else DATA
    for w in words:
        for a in w:
            if a[0] == "s" and not _deep(a[1]):
                out.add(S(slot_path(a) + (("h",),)))
            elif a[0] == "top":
                out.add(("top",))
    return frozenset(out) if out else DATA


# ----------------------------------------------------------------------------------------------
# program: AST index, contracts, layouts, deployments
# ----------------------------------------------------------------------------------------------

class Inst:
    def __init__(self, key, cid, aliases):
        self.key, self.cid, self.aliases = key, cid, aliases


class Program:
    def __init__(self, out: dict, tree=None, deployments=None, sources_text=None):
        self.out = out
        self.nodes = {}
        self.parent = {}
        self.file_of = {}
        self.texts = {}
        for path, unit in out["sources"].items():
            self.file_of[unit["id"]] = path
            self._index(unit["ast"], None)
        self.lines = {}
        self.snips = {}
        if sources_text:
            self.texts.update(sources_text)
        self.tree = tree
        self.types = Types()
        self.types.add(out.get("struct_layouts", {}).get("types"))
        self.layouts = {}
        self.contracts_by_name = defaultdict(list)
        for nid, n in self.nodes.items():
            if n.get("nodeType") == "ContractDefinition":
                path = self.file_of.get(int(n["src"].split(":")[2]))
                self.contracts_by_name[n["name"]].append(nid)
                sl = out["contracts"].get(path, {}).get(n["name"], {}).get("storageLayout")
                if sl is not None:
                    self.layouts[nid] = Layout(sl, self.types, n["name"])
        # override closure: function id -> every function id it overrides (transitively)
        self._over = {}
        self.insts = {}
        self.alias = {}
        if deployments:
            for row in deployments:
                cid = self.contract_id(row["contract"])
                inst = Inst(row["key"], cid, row["aliases"])
                self.insts[row["key"]] = inst
                for a in row["aliases"]:
                    self.alias[a] = row["key"]

    def _index(self, n, parent):
        if isinstance(n, dict):
            if "id" in n and "nodeType" in n:
                self.nodes[n["id"]] = n
                if parent is not None:
                    self.parent[n["id"]] = parent
                parent = n["id"]
            for k, v in n.items():
                if k in ("typeDescriptions",):
                    continue
                if isinstance(v, (dict, list)):
                    self._index(v, parent)
        elif isinstance(n, list):
            for v in n:
                self._index(v, parent)

    def contract_id(self, name):
        cands = [c for c in self.contracts_by_name[name]
                 if not self.path_of(c).startswith(("contracts/mocks/", "contracts/test/"))]
        if len(cands) != 1:
            raise RuntimeError(f"contract {name}: {len(cands)} definitions")
        return cands[0]

    def path_of(self, nid):
        return self.file_of.get(int(self.nodes[nid]["src"].split(":")[2]), "?")

    def site(self, n):
        """file:line of a node."""
        if n is None:
            return "?"
        start, _, fidx = (int(x) for x in n["src"].split(":"))
        path = self.file_of.get(fidx, "?")
        if path not in self.lines:
            text = self.texts.get(path)
            if text is None and self.tree is not None:
                try:
                    text = (self.tree / path).read_bytes()
                except OSError:
                    text = b""
            if isinstance(text, str):
                text = text.encode()
            self.texts[path] = text or b""
            offs = [0]
            for i, ch in enumerate(text or b""):
                if ch == 10:
                    offs.append(i + 1)
            self.lines[path] = offs
        import bisect
        ln = bisect.bisect_right(self.lines[path], start)
        site = f"{path}:{ln}"
        if site not in self.snips:
            offs = self.lines[path]
            end = offs[ln] if ln < len(offs) else len(self.texts[path])
            raw = self.texts[path][offs[ln - 1]:end]
            self.snips[site] = " ".join(raw.decode("utf-8", "replace").split())[:200]
        return site

    def contract_of(self, nid):
        """The ContractDefinition enclosing a node (None for file-level)."""
        p = self.parent.get(nid)
        while p is not None:
            if self.nodes[p].get("nodeType") == "ContractDefinition":
                return p
            p = self.parent.get(p)
        return None

    def lin(self, cid):
        return self.nodes[cid].get("linearizedBaseContracts", [cid])

    def overrides(self, fid):
        if fid not in self._over:
            seen = set()
            stack = list(self.nodes[fid].get("baseFunctions", []) or self.nodes[fid].get("baseModifiers", []) or [])
            while stack:
                b = stack.pop()
                if b in seen:
                    continue
                seen.add(b)
                bn = self.nodes.get(b, {})
                stack += bn.get("baseFunctions", []) or bn.get("baseModifiers", []) or []
            self._over[fid] = seen
        return self._over[fid]

    def resolve_virtual(self, decl, cid, after=None):
        """The implementation of function/modifier `decl` that runs in contract cid (after: the
        contract a `super` call is written in)."""
        dn = self.nodes[decl]
        owner = self.contract_of(decl)
        if owner is not None and self.nodes[owner].get("contractKind") == "library":
            return decl
        lin = self.lin(cid)
        start = 0
        if after is not None and after in lin:
            start = lin.index(after) + 1
        for c in lin[start:]:
            for m in self.nodes[c].get("nodes", []):
                if m.get("nodeType") not in ("FunctionDefinition", "ModifierDefinition"):
                    continue
                if m.get("name") != dn.get("name"):
                    continue
                if after is not None:
                    if self._same_sig(m, dn) and (m.get("body") is not None or m.get("nodeType") == "ModifierDefinition"):
                        return m["id"]
                    continue
                if m["id"] == decl or decl in self.overrides(m["id"]):
                    if m.get("body") is not None or m.get("nodeType") == "ModifierDefinition":
                        return m["id"]
        return decl if after is None else None

    def _same_sig(self, a, b):
        pa = [p["typeDescriptions"].get("typeString") for p in a["parameters"]["parameters"]]
        pb = [p["typeDescriptions"].get("typeString") for p in b["parameters"]["parameters"]]
        return pa == pb

    def external_fns(self, cid):
        """{selector: node} of the externally callable functions (and public getters) of cid, plus
        'fallback' / 'receive'."""
        out = {}
        for c in self.lin(cid):
            for m in self.nodes[c].get("nodes", []):
                t = m.get("nodeType")
                if t == "FunctionDefinition":
                    if m.get("kind") in ("fallback", "receive"):
                        if m.get("body") is not None:
                            out.setdefault(m["kind"], m)
                        continue
                    if m.get("kind") != "function" or m.get("visibility") not in ("external", "public"):
                        continue
                    if m.get("body") is None:
                        continue
                    sel = m.get("functionSelector")
                    if sel:
                        out.setdefault(sel, m)
                elif t == "VariableDeclaration" and m.get("visibility") == "public" and m.get("functionSelector"):
                    out.setdefault(m["functionSelector"], m)
        return out


# ----------------------------------------------------------------------------------------------
# effects and their resolution to labelled locations
# ----------------------------------------------------------------------------------------------

class Resolver:
    """Turns ('s', path, lo, hi) atoms into labels of a container's layout."""

    def __init__(self, prog: Program):
        self.p = prog
        self.t = prog.types
        self.memo = {}
        self.namespaces = {}         # (container key) -> {root: (struct type, label)}

    def container_layout(self, key):
        inst = self.p.insts.get(key)
        return self.p.layouts[inst.cid] if inst else None

    def resolve(self, how, atom, container, code_cid):
        """[labels] or a TOP reason string. how: 'sol' (a Solidity access of exactly that object)
        or 'raw' (a 32-byte slot access)."""
        k = (how, atom, container, code_cid)
        if k not in self.memo:
            try:
                self.memo[k] = self._resolve(how, atom, container, code_cid)
            except Exception as e:  # any shape the resolver does not know is TOP, with the reason
                self.memo[k] = f"unresolved ({type(e).__name__}: {e})"
        return self.memo[k]

    def _root(self, root, steps, container, code_cid):
        """(place, remaining steps). place: ('static', slot, type, label) | ('abs', slot) |
        ('ns', root, type, label)."""
        cl = self.container_layout(container)
        if root[0] == "v":
            code = self.p.layouts.get(code_cid)
            row = None
            if cl is not None and root[1] in cl.vars:
                row = cl.vars[root[1]]
            elif code is not None and root[1] in code.vars:
                row = code.vars[root[1]]
                same = [r for r in cl.order if r[0] == row[0] and r[1] == row[1] and r[2] == row[2]] if cl else []
                if same:
                    row = same[0]
                else:
                    # code written for another layout runs on this container's storage: what it
                    # touches is whatever this container keeps at those slots
                    n = self.t.nslots(row[2]) if self.t.enc(row[2]) == "inplace" else 1
                    return ("abs", row[0], row[0] + (n - 1 if not steps else 0)), steps
            if row is None:
                raise KeyError(f"state variable {root[1]} not in the layouts")
            return ("static", row[0], row[2], row[3]), steps
        n = root[1]
        if cl is not None and n < cl.static_end:
            if steps and steps[0][0] in ("k", "f", "h"):
                rows = [r for r in cl.order if r[0] == n and r[1] == 0]
                if len(rows) == 1:
                    return ("static", n, rows[0][2], rows[0][3]), steps
            return ("abs", n, n), steps
        if steps and steps[0][0] == "f":
            sid = steps[0][2]
            tid = self.t.struct_by_ast.get(sid)
            if tid is None:
                raise KeyError(f"struct {sid} has no layout")
            label = f"ns({tid.split('(')[1].split(')')[0]})"
            self.namespaces.setdefault(container, {})[n] = (tid, label)
            if cl is not None:
                cl.namespaces[n] = (tid, label)
            return ("static", n, tid, label), steps
        ns = (cl.namespaces if cl is not None else {})
        for r0, (tid, label) in ns.items():
            if r0 <= n < r0 + self.t.nslots(tid):
                return ("abs", n, n), steps
        return ("abs", n, n), steps

    def _resolve(self, how, atom, container, code_cid):
        if atom[0] != "s":
            return "slot not derived from a state variable or a constant"
        _, path, lo, hi = atom
        cl = self.container_layout(container)
        place, steps = self._root(path[0], path[1:], container, code_cid)
        places = [place]
        for st in steps:
            nxt = []
            for pl in places:
                r = self._step(pl, st, cl)
                if isinstance(r, str):
                    return r
                nxt += r
            places = list(dict.fromkeys(nxt))
        labels = set()
        for pl in places:
            r = self._final(pl, how, lo, hi, cl)
            if isinstance(r, str):
                return r
            labels |= set(r)
        return sorted(labels)

    def _index_into(self, tid, label, slot0=None, slot1=None):
        """Places reached by a key or index step (or a keccak) from an object of type tid."""
        t = self.t
        e = t.enc(tid)
        if e == "mapping":
            v = t[tid]["value"]
            return [("hash", v, label + "[]", 0, v, label + "[]")]
        if e == "dynamic_array":
            b = t[tid]["base"]
            return [("hash", b, label + "[]", None, b, label + "[]")]
        if e == "bytes":
            return [("custom", (label,))]
        if t.is_static_array(tid) and slot0 is not None:
            # slot0..slot1: the base slots of the array object(s); the elements' base slots run
            # from the first array's first element to the last array's last element
            b = t[tid]["base"]
            packed = int(t[b]["numberOfBytes"]) < 32 and t.enc(b) == "inplace" and not t.is_struct(b)
            if packed:
                return [("srange", slot0, slot1 + t.nslots(tid) - 1, b, label + "[]")]
            stride = t.nslots(b) if t.enc(b) == "inplace" else 1
            n = t.nslots(tid) // stride
            return [("srange", slot0, slot1 + (n - 1) * stride, b, label + "[]")]
        # a value-typed slot used as the base of a hashed region of the protocol's own design
        return [("custom", (label + "~h",))]

    def _step(self, pl, st, cl):
        t = self.t
        kind = st[0]
        k = pl[0]
        if k in ("custom", "all"):
            return [pl]
        if k == "static":
            _, slot, tid, label = pl
            if kind == "f":
                m = t.member(tid, st[1])
                return [("static", slot + int(m["slot"]), m["type"], f"{label}.{st[1]}")]
            if kind == "k":
                return self._index_into(tid, label, slot, slot)
            if kind == "o":
                return [("abs", slot + st[1], None if st[2] is None else slot + st[2])]
            if kind == "h":
                return [("all", tid, label), ("custom", (label + "~h",))]
        if k == "srange":
            _, s0, s1, b, label = pl
            if kind == "f":
                m = t.member(b, st[1])
                ms = int(m["slot"])
                return [("srange", s0 + ms, s1 + ms, m["type"], f"{label}.{st[1]}")]
            if kind == "k":
                return self._index_into(b, label, s0, s1)
            if kind == "o":
                return [("abs", s0 + st[1], None if st[2] is None else s1 + st[2])]
            if kind == "h":
                return [("all", b, label), ("custom", (label + "~h",))]
        if k == "hash":
            _, bt, bl, rel, ct, cl_ = pl
            if kind == "f":
                if ct is None:
                    return [("hash", bt, bl, None, None, f"{cl_}.{st[1]}")]
                m = t.member(ct, st[1])
                return [("hash", bt, bl, None if rel is None else rel + int(m["slot"]), m["type"], f"{cl_}.{st[1]}")]
            if kind == "k":
                if ct is None:
                    return [("custom", (bl + "~h",))]
                if t.is_static_array(ct):
                    return [("hash", bt, bl, None, t[ct]["base"], cl_ + "[]")]
                return self._index_into(ct, cl_)
            if kind == "o":
                nrel = None if (rel is None or st[2] is None or st[1] != st[2]) else rel + st[1]
                if rel is not None and st[1] is not None and rel + st[1] < 0:
                    return f"negative offset from the element base of {bl}"
                return [("hash", bt, bl, nrel, None, bl)]
            if kind == "h":
                return [("all", ct or bt, cl_ if ct else bl), ("custom", (bl + "~h",))]
        if k == "abs":
            _, a0, a1 = pl
            if kind == "f":
                return f"member {st[1]} of raw slots {a0}..{a1}"
            if kind == "o":
                return [("abs", a0 + st[1], None if (st[2] is None or a1 is None) else a1 + st[2])]
            if a1 is None or cl is None or a1 - a0 > 4096 or a0 < 0:
                return f"raw slots {a0}..{a1} hashed with no bound"
            objs = cl.objects(a0, a1)
            if objs is None:
                return f"raw slots {a0}..{a1} are not a declared variable or namespace"
            out = []
            for tid, label in objs:
                if kind == "h":
                    out += [("all", tid, label), ("custom", (label + "~h",))]
                else:
                    out += self._index_into(tid, label)
            return out
        return f"step {st} from place {k}"

    def _final(self, pl, how, lo, hi, cl):
        t = self.t
        k = pl[0]
        if k == "custom":
            return list(pl[1])
        if k == "all":
            return t.leaves(pl[1], pl[2])
        if k == "static":
            _, slot, tid, label = pl
            if how == "sol" and lo == 0 and hi == 0:
                return t.leaves(tid, label)
            if hi is None or cl is None:
                return f"unbounded offset from {label}"
            cov = cl.cover_static(slot + lo, slot + hi, keccak)
            return cov if cov is not None else f"slots {slot + lo}..{slot + hi} from {label} leave the static area"
        if k == "srange":
            _, s0, s1, b, label = pl
            if how == "sol" and lo == 0 and hi == 0:
                return t.leaves(b, label)
            if hi is None or cl is None:
                return f"unbounded offset from {label}"
            cov = cl.cover_static(s0 + lo, s1 + hi, keccak)
            return cov if cov is not None else f"slots from {label} leave the static area"
        if k == "abs":
            _, a0, a1 = pl
            if a1 is None or hi is None or cl is None:
                return f"unbounded raw slot from {a0}"
            cov = cl.cover_static(a0 + lo, a1 + hi, keccak)
            return cov if cov is not None else f"raw slots {a0 + lo}..{a1 + hi} are not a declared variable or namespace"
        if k == "hash":
            _, bt, bl, rel, ct, cl_ = pl
            if how == "sol" and lo == 0 and hi == 0 and ct is not None:
                return t.leaves(ct, cl_)
            if rel is not None and lo is not None and rel + lo < 0:
                return f"negative offset from the element base of {bl}"
            if rel is None or hi is None:
                return t.leaves(bt, bl)
            cov = t.cover_rel(bt, bl, rel + lo, rel + hi)
            return cov if cov is not None else t.leaves(bt, bl)
        return f"unknown place {k}"


# ----------------------------------------------------------------------------------------------
# the analysis
# ----------------------------------------------------------------------------------------------

STRUCT_TID = re.compile(r"t_struct\$_\w+?_\$(\d+)")
BUILTIN_DATA = {"gasleft", "blockhash", "blobhash", "addmod", "mulmod", "sha256", "ripemd160"}
YUL_ENV_DATA = {"gas", "callvalue", "calldataload", "calldatasize", "returndatasize", "codesize",
                "extcodesize", "extcodehash", "timestamp", "number", "chainid", "selfbalance", "balance",
                "basefee", "blobbasefee", "blobhash", "prevrandao", "difficulty", "coinbase", "gasprice",
                "msize", "pc", "gaslimit", "blockhash"}
YUL_ARITH = {"add", "sub", "mul", "div", "sdiv", "mod", "smod", "exp", "lt", "gt", "slt", "sgt", "eq",
             "iszero", "and", "or", "xor", "byte", "shl", "shr", "sar", "addmod", "mulmod", "signextend"}


def tstr(n):
    return ((n or {}).get("typeDescriptions") or {}).get("typeString") or ""


def tident(n):
    return ((n or {}).get("typeDescriptions") or {}).get("typeIdentifier") or ""


def is_ref_type(t):
    return (t.startswith("mapping(") or t.startswith("struct ") or "[]" in t or bool(re.search(r"\[\d+\]", t))
            or t.split(" ")[0] in ("bytes", "string"))


def in_storage(t):
    return t.startswith("mapping(") or " storage" in t


def value_of_type(t):
    """A generic value of a declared type (calldata, decoded returns)."""
    t = t or ""
    if t.startswith("address") or t.startswith("contract "):
        return frozenset({("a", ("?", t))})
    if t.startswith("bytes") and t.split(" ")[0] == "bytes":
        return frozenset({("cd", None, None)})
    if t == "bool":
        return Dv(0, 1)
    m = re.fullmatch(r"uint(\d+)", t)
    if m and int(m.group(1)) < 256:
        return Dv(0, (1 << int(m.group(1))) - 1)
    return DATA


def default_value(d):
    """The zero value of a declared local or named return."""
    t = tstr(d)
    if d.get("storageLocation") == "storage":
        return NONE
    if t.startswith("address") or t.startswith("contract "):
        return frozenset({("a", "ZERO")})
    if t.split(" ")[0] in ("bytes", "string"):
        return frozenset({("b", b"")})
    if is_ref_type(t):
        return NONE
    return C(0)


class Summary:
    __slots__ = ("key", "returns", "effects", "callees", "done", "mem_out")

    def __init__(self, key):
        self.key, self.returns, self.effects, self.callees, self.done = key, (), set(), set(), False
        self.mem_out = {}


def akey(v):
    """A calling-context key for an argument value: data loses its bounds (the callee re-derives
    them from the parameter type), constant sets stay when small."""
    if isinstance(v, tuple):
        return tuple(akey(x) for x in v)
    out = set()
    for a in v:
        if a[0] == "d":
            hi = a[2]
            if hi is not None and hi >= 1024:
                hi = None if hi >= (1 << 64) else (1 << hi.bit_length()) - 1
            out.add(("d", 0, hi))
        elif a[0] == "w":
            out.add(("w", tuple(akey(x) for x in a[1])))
        elif a[0] == "cd" and a[2] is not None:
            out.add(("cd", a[1], tuple(akey(x) for x in a[2])))
        elif a[0] == "st":
            out.add(("st", tuple((f, akey(x)) for f, x in a[1])))
        else:
            out.add(a)
    cs = [a for a in out if a[0] == "c"]
    if len(cs) > 4:
        out = {a for a in out if a[0] != "c"} | {("d", 0, None)}
    return frozenset(out)


class Analyzer:
    def __init__(self, prog: Program):
        self.p = prog
        self.memo = {}
        self.active = set()
        self.consts = {}
        self.imms = defaultdict(dict)        # code contract id -> {decl id: value}
        self.extra_insts = []
        self.entry_keys = []
        self.depth = 0
        self.max_depth = 0
        self._ctor_scan()

    # -- constants and immutables --------------------------------------------------------------
    def const_value(self, d):
        if d["id"] in self.consts:
            return self.consts[d["id"]]
        self.consts[d["id"]] = DATA
        owner = self.p.contract_of(d["id"])
        if owner is not None and self.p.nodes[owner]["name"] == "ContractAddresses" and tstr(d).startswith("address"):
            key = self.p.alias.get(d["name"])
            v = frozenset({("a", key)}) if key else frozenset({("a", ("OUT", d["name"]))})
        elif d.get("value") is not None:
            ev = FnEval(self, None, None, (owner, None, None, True), ())
            v = ev.rv(d["value"])
            if isinstance(v, tuple):
                v = join(v)
        else:
            v = value_of_type(tstr(d))
        self.consts[d["id"]] = v
        return v

    def _ctor_scan(self):
        """Immutables per code contract, from initializers and constructor assignments; contracts a
        constructor creates into an immutable become instances of their own."""
        for key, inst in list(self.p.insts.items()):
            for c in self.p.lin(inst.cid):
                for m in self.p.nodes[c].get("nodes", []):
                    if m.get("nodeType") == "VariableDeclaration" and m.get("mutability") == "immutable":
                        if m.get("value") is not None:
                            ev = FnEval(self, None, None, (inst.cid, key, None, True), ())
                            self._imm_add(inst.cid, m, ev.rv(m["value"]), key)
                    if m.get("nodeType") == "FunctionDefinition" and m.get("kind") == "constructor" and m.get("body"):
                        self._scan_ctor_body(inst, key, m)

    def _scan_ctor_body(self, inst, key, ctor):
        def walk(n):
            if isinstance(n, dict):
                if n.get("nodeType") == "Assignment":
                    lhs = n["leftHandSide"]
                    d = self.p.nodes.get(lhs.get("referencedDeclaration")) if lhs.get("nodeType") == "Identifier" else None
                    if d is not None and d.get("mutability") == "immutable":
                        rhs = n["rightHandSide"]
                        if rhs.get("nodeType") == "FunctionCall" and rhs["expression"].get("nodeType") == "NewExpression":
                            tn = rhs["expression"]["typeName"]
                            ncid = tn.get("referencedDeclaration") or (tn.get("pathNode") or {}).get("referencedDeclaration")
                            nkey = f"{key}.{d['name']}"
                            if nkey not in self.p.insts:
                                self.p.insts[nkey] = Inst(nkey, ncid, [nkey])
                                self.extra_insts.append(nkey)
                            self._imm_add(inst.cid, d, frozenset({("a", nkey)}), key)
                        else:
                            ev = FnEval(self, None, ctor, (inst.cid, key, None, True), None)
                            v = ev.rv(rhs)
                            self._imm_add(inst.cid, d, v if not isinstance(v, tuple) else join(v), key)
                for v in n.values():
                    walk(v)
            elif isinstance(n, list):
                for v in n:
                    walk(v)
        walk(ctor["body"])

    def _imm_add(self, cid, d, v, key):
        cur = self.imms[cid].get(d["id"], NONE)
        self.imms[cid][d["id"]] = norm(cur | v)

    def imm_value(self, d, cid):
        v = self.imms.get(cid, {}).get(d["id"])
        if v is None:
            return value_of_type(tstr(d))
        return v

    # -- summaries -----------------------------------------------------------------------------
    def summary(self, fid, cid, container, fsel, static, args):
        key = (fid, cid, container, fsel, static, tuple(akey(a) for a in args))
        s = self.memo.get(key)
        if s is not None:
            return s
        if key in self.active:
            s = Summary(key)
            s.returns = None            # recursion: callers take TOP
            return s
        self.active.add(key)
        self.depth += 1
        self.max_depth = max(self.max_depth, self.depth)
        try:
            fn = self.p.nodes[fid]
            ev = FnEval(self, key, fn, (cid, container, fsel, static), args)
            s = ev.run()
        finally:
            self.depth -= 1
            self.active.discard(key)
        self.memo[key] = s
        return s

    def closure(self, key):
        """Effects of a context and everything it calls."""
        seen = {key}
        stack = [key]
        eff = set()
        while stack:
            k = stack.pop()
            s = self.memo.get(k)
            if s is None:
                continue
            eff |= s.effects
            for c in s.callees:
                if c not in seen:
                    seen.add(c)
                    stack.append(c)
        return eff, seen


class FnEval:
    """One function (or modifier) body in one calling context."""

    def __init__(self, an: Analyzer, key, fn, ctx, args):
        self.an, self.p, self.key, self.fn = an, an.p, key, fn
        self.cid, self.container, self.fsel, self.static = ctx
        self.args = args
        self.env = {}
        self.final = True if key is None else False
        self.effects = set()
        self.callees = set()
        self.rets = []
        self._yq = False

    # -- driver -------------------------------------------------------------------------------
    def run(self):
        fn = self.fn
        s = Summary(self.key)
        params = fn["parameters"]["parameters"]
        self.memparams = {prm["id"]: i for i, prm in enumerate(params)
                          if prm.get("storageLocation") == "memory" and is_ref_type(tstr(prm))}
        self.mem_out = defaultdict(set)
        for i, prm in enumerate(params):
            v = self.args[i] if i < len(self.args) else value_of_type(tstr(prm))
            if isinstance(v, tuple):
                v = join(v)
            self.bind_local(prm["id"], self.coerce(v, prm), record=False)
        rparams = fn.get("returnParameters", {}).get("parameters", []) if fn.get("returnParameters") else []
        self.maydef = DefAssign(self.p, fn).run() if fn.get("nodeType") == "FunctionDefinition" else None
        self.rhs = {}
        self.pairs = {}
        self.lowsites = lowcall_sites(fn)
        self.counters = loop_counters(fn)
        for r in rparams:
            if self.maydef is None or r["id"] in self.maydef:
                self.env.setdefault(r["id"], default_value(r))
        prev = None
        for rnd in range(MAX_ROUNDS):
            self.rets = [NONE] * len(rparams)
            snap = dict(self.env)
            self._walk_all()
            if self.env == snap:
                break
            if rnd >= WIDEN_AFTER:
                for k, v in list(self.env.items()):
                    self.env[k] = widen(snap.get(k, NONE), v)
                    if k in self.counters:
                        self.env[k] = self.clamp_counter(k, self.env[k])
                if self.env == snap:
                    break
        else:
            diff = [k for k in self.env if self.env[k] != snap.get(k)]
            if DEBUG:
                for k in diff[:5]:
                    print("NOFIX", fn.get("name"), k, sorted(map(str, snap.get(k, NONE)))[:6], "->",
                          sorted(map(str, self.env[k]))[:6], file=sys.stderr)
            self.effects.add(("TOP", self.container, f"no fixpoint in {fn.get('name')}", self.p.site(fn)))
        self.pairs = Paths(self).run(fn) if self.lowsites else {}
        self.pairs.update(Guards(self).run(fn))
        self.final = True
        self.rets = [NONE] * len(rparams)
        self._walk_all()
        rets = []
        for i, r in enumerate(rparams):
            rets.append(join(self.rets[i], self.env.get(r["id"], NONE)))
        s.returns = tuple(rets)
        s.mem_out = {i: norm(frozenset(v)) for i, v in self.mem_out.items()}
        s.effects = self.effects
        s.callees = self.callees
        s.done = True
        return s

    def _walk_all(self):
        fn = self.fn
        for mi in fn.get("modifiers", []) or []:
            md = self.p.nodes.get(mi["modifierName"].get("referencedDeclaration"))
            if md is None or md.get("nodeType") != "ModifierDefinition":
                for a in mi.get("arguments") or []:
                    self.rv(a)
                continue
            impl = self.p.resolve_virtual(md["id"], self.cid) if self.cid else md["id"]
            vals = tuple(self.rv(a) for a in (mi.get("arguments") or []))
            self.invoke(impl, vals, self.cid, self.container, self.fsel, self.static)
        if fn.get("body"):
            self.stmt(fn["body"])

    def invoke(self, fid, vals, cid, container, fsel, static, arg_nodes=None):
        s = self.an.summary(fid, cid, container, fsel, static, vals)
        if self.final:
            self.callees.add(s.key)
        if arg_nodes is not None:
            # memory arguments come back with what the callee wrote into them
            for i, a in enumerate(arg_nodes):
                mo = s.mem_out.get(i) if s.mem_out else None
                if mo is None and s.returns is None:
                    mo = TOP
                if mo and a is not None and a.get("nodeType") == "Identifier":
                    d = self.decl(a)
                    if d is not None and not d.get("stateVariable") and d.get("nodeType") == "VariableDeclaration":
                        self.bind_local(d["id"], mo)
        return s.returns

    def coerce(self, v, decl):
        t = tstr(decl)
        if decl.get("storageLocation") == "storage":
            return norm(frozenset(self.to_slots(v, "storage pointer")))
        if re.fullmatch(r"uint(\d+)", t):
            return bound_type(v, t)
        return v

    def setv(self, did, v, record=True):
        if isinstance(v, tuple):
            v = join(v)
        lc = getattr(self, "counters", None)
        if lc and did in lc:
            v = self.clamp_counter(did, v)
        cur = self.env.get(did, NONE)
        new = norm(cur | v)
        if new != cur:
            self.env[did] = new
        if record and self.final is not None:
            mp = getattr(self, "memparams", None)
            if mp:
                if did in mp:
                    self.mem_out[mp[did]] |= v
                elif isinstance(did, tuple) and len(did) == 3 and did[1] == "f" and did[0] in mp:
                    self.mem_out[mp[did[0]]].add(("st", ((did[2], v),)))

    def clamp_counter(self, did, v, tight=False):
        """A for-loop counter that only steps by one under `i < bound` stays within the bound (and
        below it inside the body, before the step)."""
        init, op, rhs, _ = self.counters[did]
        b = bounds(self._flat(self.rv(rhs)) if not self._yq else DATA) if rhs is not None else None
        if b is None or b[1] is None:
            return v
        hi = b[1] + (1 if op == "<=" else 0) - (1 if tight else 0)
        hi = max(hi, init)
        out = set()
        for a in v:
            if a[0] == "c":
                out.add(a if a[1] <= hi else ("d", 0, hi))
            elif a[0] == "d":
                out.add(("d", min(a[1], hi), hi if a[2] is None else min(a[2], hi)))
            else:
                out.add(a)
        return norm(frozenset(out))

    def bind_local(self, did, v, record=True):
        """Assign a value to a local: struct atoms go to the per-field slots."""
        if isinstance(v, tuple):
            v = join(v)
        rest = set()
        for a in v:
            if a[0] == "st":
                for f, fv in a[1]:
                    self.setv((did, "f", f), fv, record)
            else:
                rest.add(a)
        if rest or not v:
            self.setv(did, frozenset(rest), record)

    def struct_value(self, did):
        """A memory struct local's value: its whole-value atoms plus one struct atom of its fields."""
        base = self.env.get(did, NONE)
        fields = tuple(sorted((k[2], v) for k, v in self.env.items()
                              if isinstance(k, tuple) and len(k) == 3 and k[0] == did and k[1] == "f"))
        if not fields:
            return base
        return norm(base | {("st", fields)})

    # -- effects --------------------------------------------------------------------------------
    def to_slots(self, v, why):
        if not v:
            return {("top", f"{why} (no value reaches it)")}
        out = set()
        for a in v:
            if a[0] == "s":
                out.add(a)
            elif a[0] in ("c", "z"):
                out.add(S((("raw", a[1] if a[0] == "c" else 0),)))
            elif a[0] == "d" and a[2] is not None:
                out.add(S((("raw", a[1]),), 0, a[2] - a[1]))
            else:
                out.add(("top", why))
        return out

    def access(self, kind, how, v, site, note=None):
        """Record a read (R) or write (W) of every slot value in v."""
        if not self.final or self._yq:
            return
        if kind == "W" and self.static:
            return                       # a static frame cannot write (the EVM refuses the SSTORE)
        for a in self.to_slots(v, note or "slot value not derived from storage"):
            if a[0] == "top":
                self.effects.add(("TOP" if kind == "W" else "TOPR", self.container,
                                  f"{note or 'unresolved slot'}: {a[1] if len(a) > 1 else ''}".strip(), site))
            else:
                self.effects.add((kind, how, a, self.container, self.cid, site))

    def note(self, kind, *rest):
        if self.final and not self._yq:
            self.effects.add((kind,) + rest)

    # -- statements -----------------------------------------------------------------------------
    def stmt(self, n):
        if n is None:
            return
        t = n["nodeType"]
        if t in ("Block", "UncheckedBlock"):
            for s in n["statements"]:
                self.stmt(s)
        elif t == "VariableDeclarationStatement":
            decls = n["declarations"]
            init = n.get("initialValue")
            if init is None:
                md = getattr(self, "maydef", None)
                for d in decls:
                    if d is not None and (md is None or d["id"] in md or is_ref_type(tstr(d))):
                        self.setv(d["id"], default_value(d))
                return
            if len(decls) == 1:
                d = decls[0]
                if d.get("storageLocation") == "storage":
                    v = self.ev(init)
                else:
                    v = self.rv(init)
                self.rhs[n["id"]] = v
                self.bind_local(d["id"], self.coerce(v if not isinstance(v, tuple) else join(v), d))
            else:
                v = self.rv(init)
                vs = v if isinstance(v, tuple) else tuple([v] * len(decls))
                for i, d in enumerate(decls):
                    if d is not None:
                        self.bind_local(d["id"], self.coerce(vs[i] if i < len(vs) else DATA, d))
        elif t == "ExpressionStatement":
            self.ev(n["expression"])
        elif t == "IfStatement":
            self.rv(n["condition"])
            self.stmt(n["trueBody"])
            self.stmt(n.get("falseBody"))
        elif t == "ForStatement":
            self.stmt(n.get("initializationExpression"))
            if n.get("condition"):
                self.rv(n["condition"])
            self.stmt(n.get("loopExpression"))
            self.stmt(n["body"])
        elif t in ("WhileStatement", "DoWhileStatement"):
            self.rv(n["condition"])
            self.stmt(n["body"])
        elif t == "Return":
            if n.get("expression") is not None:
                rp = self.fn.get("returnParameters", {}).get("parameters", []) if self.fn else []
                storage_ret = rp and all(r.get("storageLocation") == "storage" for r in rp)
                v = self.ev(n["expression"]) if storage_ret else self.rv(n["expression"])
                vs = v if isinstance(v, tuple) else (v,)
                for i in range(min(len(vs), len(self.rets))):
                    self.rets[i] = join(self.rets[i], vs[i])
        elif t == "EmitStatement":
            self.ev(n["eventCall"])
        elif t == "RevertStatement":
            self.ev(n["errorCall"])
        elif t == "InlineAssembly":
            self.yul(n)
        elif t == "TryStatement":
            v = self.ev(n["externalCall"])
            vs = v if isinstance(v, tuple) else (v,)
            for cl in n["clauses"]:
                ps = (cl.get("parameters") or {}).get("parameters", [])
                for i, prm in enumerate(ps):
                    self.setv(prm["id"], vs[i] if cl.get("errorName") == "" and i < len(vs) else value_of_type(tstr(prm)))
                self.stmt(cl["block"])
        elif t in ("Break", "Continue", "PlaceholderStatement"):
            pass
        elif t == "ExpressionStatement":
            self.ev(n["expression"])
        else:
            self.note("TOP", self.container, f"statement {t} not modelled", self.p.site(n))

    # -- expressions ----------------------------------------------------------------------------
    def rv(self, n):
        """The value of an expression copied out of storage (a whole-object read when it is a
        storage reference)."""
        v = self.ev(n)
        if n is not None and not isinstance(v, tuple) and in_storage(tstr(n)) and is_ref_type(tstr(n)):
            self.access("R", "sol", v, self.p.site(n))
        return v

    def decl(self, n):
        rd = n.get("referencedDeclaration")
        return self.p.nodes.get(rd) if rd is not None and rd >= 0 else None

    def ev(self, n):
        if n is None:
            return NONE
        t = n["nodeType"]
        ts = tstr(n)
        if ts.startswith("int_const ") and "..." not in ts and t != "FunctionCall":
            try:
                return C(int(ts.split(" ", 1)[1]))
            except ValueError:
                pass
        if t == "Literal":
            return self.literal(n)
        if t == "Identifier":
            return self.ident(n)
        if t == "MemberAccess":
            return self.member(n)
        if t == "IndexAccess":
            return self.index(n)
        if t == "IndexRangeAccess":
            self.rv(n.get("startExpression"))
            self.rv(n.get("endExpression"))
            v = self.ev(n["baseExpression"])
            return frozenset({("cd", None, None)}) if any(a[0] == "cd" for a in v) else DATA
        if t == "FunctionCall":
            return self.call(n)
        if t == "BinaryOperation":
            x = self.rv(n["leftExpression"])
            y = self.rv(n["rightExpression"])
            r = arith(n["operator"], x if not isinstance(x, tuple) else join(x), y if not isinstance(y, tuple) else join(y))
            return bound_type(r, ts) if re.fullmatch(r"uint\d+", ts) else r
        if t == "UnaryOperation":
            return self.unary(n)
        if t == "Assignment":
            return self.assignment(n)
        if t == "Conditional":
            self.rv(n["condition"])
            a, b = self.ev(n["trueExpression"]), self.ev(n["falseExpression"])
            if isinstance(a, tuple) and isinstance(b, tuple) and len(a) == len(b):
                return tuple(join(x, y) for x, y in zip(a, b))
            return join(a, b)
        if t == "TupleExpression":
            comps = n.get("components") or []
            if n.get("isInlineArray"):
                return join(*[self.rv(c) for c in comps if c is not None])
            vals = tuple(self.ev(c) if c is not None else NONE for c in comps)
            return vals[0] if len(vals) == 1 else vals
        if t == "ElementaryTypeNameExpression":
            return DATA
        if t == "NewExpression":
            return DATA
        if t == "FunctionCallOptions":
            return self.ev(n["expression"])
        self.note("TOP", self.container, f"expression {t} not modelled", self.p.site(n))
        return TOP

    def literal(self, n):
        k = n.get("kind")
        if k == "bool":
            return C(1 if n.get("value") == "true" else 0)
        if k in ("string", "hexString", "unicodeString"):
            hv = n.get("hexValue") or ""
            return frozenset({("b", bytes.fromhex(hv))})
        v = (n.get("value") or "0").replace("_", "")
        try:
            x = int(v, 0) if v.lower().startswith("0x") else int(float(v)) if ("e" in v.lower() or "." in v) else int(v)
        except ValueError:
            return DATA
        mult = {"wei": 1, "gwei": 10 ** 9, "ether": 10 ** 18, "seconds": 1, "minutes": 60, "hours": 3600,
                "days": 86400, "weeks": 604800}.get(n.get("subdenomination") or "wei", 1)
        return C(x * mult)

    def ident(self, n):
        name = n.get("name")
        d = self.decl(n)
        if d is None:
            if name == "this":
                return frozenset({("a", "THIS")})
            return DATA
        nt = d.get("nodeType")
        if nt != "VariableDeclaration":
            return NONE
        if d.get("constant"):
            return self.an.const_value(d)
        if d.get("mutability") == "immutable":
            return self.an.imm_value(d, self.cid)
        if d.get("stateVariable") and d.get("storageLocation") == "transient":
            self.note("TRANSIENT", self.container, f"read {d['name']}", self.p.site(n))
            return value_of_type(tstr(n))
        if d.get("stateVariable"):
            v = frozenset({S((("v", d["id"]),))})
            t = tstr(n)
            if is_ref_type(t):
                return v
            self.access("R", "sol", v, self.p.site(n))
            return value_of_type(t)
        lc = getattr(self, "counters", None)
        if lc and d["id"] in lc and n["id"] in lc[d["id"]][3]:
            return self.clamp_counter(d["id"], self.env.get(d["id"], NONE), tight=True)
        return self.struct_value(d["id"])

    def ref(self, n):
        """Slot values of an expression that denotes storage, else None."""
        t = n["nodeType"]
        if t == "Identifier":
            d = self.decl(n)
            if d is None or d.get("nodeType") != "VariableDeclaration":
                return None
            if d.get("stateVariable") and d.get("storageLocation") == "transient":
                return frozenset({("transient", d["name"])})
            if d.get("stateVariable") and not d.get("constant") and d.get("mutability") != "immutable":
                return frozenset({S((("v", d["id"]),))})
            if not d.get("stateVariable") and d.get("storageLocation") == "storage":
                return self.env.get(d["id"], NONE)
            return None
        if t == "MemberAccess":
            base = n["expression"]
            if not in_storage(tstr(base)) or not tstr(base).startswith("struct "):
                return None
            b = self.ref(base)
            if b is None:
                return None
            m = STRUCT_TID.search(tident(base))
            sid = int(m.group(1)) if m else None
            out = set()
            for a in b:
                if a[0] == "s":
                    out.add(S(slot_path(a) + (("f", n["memberName"], sid),)))
                else:
                    out.add(("top",))
            return frozenset(out)
        if t == "IndexAccess":
            base = n["baseExpression"]
            if not in_storage(tstr(base)):
                return None
            b = self.ref(base)
            if b is None:
                return None
            self.rv(n.get("indexExpression"))
            out = set()
            for a in b:
                out.add(S(slot_path(a) + (("k",),)) if a[0] == "s" else ("top",))
            return frozenset(out)
        if t == "FunctionCall" and in_storage(tstr(n)):
            v = self.call(n)
            return v if not isinstance(v, tuple) else join(v)
        if t == "Conditional" and in_storage(tstr(n)):
            self.rv(n["condition"])
            a, b = self.ref(n["trueExpression"]), self.ref(n["falseExpression"])
            return join(a or NONE, b or NONE)
        if t == "TupleExpression" and len(n.get("components") or []) == 1 and n["components"][0] is not None:
            return self.ref(n["components"][0])
        return None

    def member(self, n):
        base = n["expression"]
        m = n["memberName"]
        bt = tstr(base)
        if base.get("nodeType") == "Identifier" and base.get("name") in ("msg", "tx", "block") and self.decl(base) is None:
            nm = base["name"]
            if nm == "msg" and m == "sender":
                return frozenset({("a", "SENDER")})
            if nm == "msg" and m == "data":
                return frozenset({("cd", "FRAME", None)})
            if nm == "tx" and m == "origin":
                return frozenset({("a", "ORIGIN")})
            if nm == "msg" and m == "sig":
                return frozenset({("sel", self.fsel)}) if self.fsel and self.fsel not in ("receive", "fallback") else DATA
            return DATA
        if m == "selector":
            rd = base.get("referencedDeclaration")
            dn = self.p.nodes.get(rd) if rd is not None else None
            if dn is not None:
                sel = dn.get("functionSelector") or dn.get("errorSelector")
                if sel:
                    return frozenset({("sel", sel)})
            return DATA
        if in_storage(bt) and bt.startswith("struct "):
            r = self.ref(n)
            if r is None:
                return DATA
            if is_ref_type(tstr(n)):
                return r
            self.access("R", "sol", r, self.p.site(n))
            return value_of_type(tstr(n))
        if m == "length":
            if in_storage(bt):
                r = self.ref(base)
                if r is not None:
                    self.access("R", "sol", frozenset(a for a in r if a[0] == "s") or TOP, self.p.site(n), "length")
                return DATA
            self.ev(base)
            return DATA
        rd = n.get("referencedDeclaration")
        dn = self.p.nodes.get(rd) if rd is not None else None
        if dn is not None and dn.get("nodeType") == "VariableDeclaration":
            if dn.get("constant"):
                return self.an.const_value(dn)
            if dn.get("stateVariable") and dn.get("mutability") == "immutable":
                return self.an.imm_value(dn, self.cid)
        if base.get("nodeType") == "FunctionCall" and (base["expression"].get("name") == "type"):
            ts = tstr(n)
            if ts.startswith("int_const ") and "..." not in ts:
                return C(int(ts.split(" ", 1)[1]))
            mm = re.search(r"type\((u?int)(\d*)\)", bt)
            if mm and m in ("max", "min"):
                bits = int(mm.group(2) or 256)
                if mm.group(1) == "uint":
                    return C((1 << bits) - 1 if m == "max" else 0)
            return DATA
        if bt.startswith("type(") or bt.startswith("enum ") or bt.startswith("contract ") or bt.startswith("address"):
            if not bt.startswith("type("):
                self.ev(base)
            return value_of_type(tstr(n)) if not bt.startswith("type(enum") else DATA
        v = self.ev(base)
        v = v if not isinstance(v, tuple) else join(v)
        if tstr(base).startswith("struct ") and not in_storage(tstr(base)):
            return field_of(v, m)
        return v

    def index(self, n):
        base = n["baseExpression"]
        bt = tstr(base)
        if in_storage(bt):
            r = self.ref(n)
            if r is None:
                self.rv(n.get("indexExpression"))
                return DATA
            if is_ref_type(tstr(n)):
                return r
            self.access("R", "sol", r, self.p.site(n))
            return value_of_type(tstr(n))
        self.rv(n.get("indexExpression"))
        v = self.ev(base)
        if isinstance(v, tuple):
            v = join(v)
        if bt.split(" ")[0] in ("bytes", "string") or re.fullmatch(r"bytes\d+", bt):
            return Dv(0, 255)
        return v if v else DATA

    def unary(self, n):
        op = n["operator"]
        sub = n["subExpression"]
        if op in ("++", "--"):
            cur = self.ev(sub)
            self.assign(sub, arith("+", cur, C(1)) if op == "++" else DATA, compound=True)
            return cur
        if op == "delete":
            self.assign(sub, C(0), compound=False, whole=True)
            return NONE
        self.rv(sub)
        if op == "!":
            return Dv(0, 1)
        return DATA

    def assignment(self, n):
        op = n["operator"]
        rhs_node = n["rightHandSide"]
        lhs = n["leftHandSide"]
        lhs_storage_ptr = False
        if lhs.get("nodeType") == "Identifier":
            d = self.decl(lhs)
            lhs_storage_ptr = d is not None and not d.get("stateVariable") and d.get("storageLocation") == "storage"
        rhs = self.ev(rhs_node) if lhs_storage_ptr else self.rv(rhs_node)
        self.rhs[n["id"]] = rhs
        if op != "=":
            cur = self.ev(lhs)
            rhs = arith(op[:-1], cur if not isinstance(cur, tuple) else join(cur), rhs if not isinstance(rhs, tuple) else join(rhs))
        self.assign(lhs, rhs, compound=(op != "="))
        return rhs

    def assign(self, lhs, val, compound=False, whole=False):
        t = lhs["nodeType"]
        site = self.p.site(lhs)
        if t == "TupleExpression":
            comps = lhs.get("components") or []
            vs = val if isinstance(val, tuple) else tuple([val] * len(comps))
            for i, c in enumerate(comps):
                if c is not None:
                    self.assign(c, vs[i] if i < len(vs) else DATA, compound, whole)
            return
        if t == "Identifier":
            d = self.decl(lhs)
            if d is not None and d.get("nodeType") == "VariableDeclaration" and not d.get("stateVariable"):
                self.bind_local(d["id"], self.coerce(val if not isinstance(val, tuple) else join(val), d))
                return
        r = self.ref(lhs)
        if r is not None and any(a[0] == "transient" for a in r):
            self.note("TRANSIENT", self.container, f"write {next(a[1] for a in r if a[0] == 'transient')}", site)
            return
        if r is not None:
            if compound:
                self.access("R", "sol", r, site)
            self.access("W", "sol", r, site)
            return
        # memory or calldata object: struct members by name, array elements as one value
        root = lhs
        val = val if not isinstance(val, tuple) else join(val)
        while root.get("nodeType") in ("IndexAccess", "MemberAccess"):
            if root["nodeType"] == "IndexAccess":
                self.rv(root.get("indexExpression"))
                root = root["baseExpression"]
            else:
                if tstr(root["expression"]).startswith("struct "):
                    val = frozenset({("st", ((root["memberName"], val),))})
                root = root["expression"]
        if root.get("nodeType") == "Identifier":
            d = self.decl(root)
            if d is not None and not d.get("stateVariable"):
                self.bind_local(d["id"], val)
                return
        if root.get("nodeType") == "FunctionCall":
            self.ev(root)
            return
        self.note("TOP", self.container, f"assignment target {t} not modelled", site)

    # -- calls ----------------------------------------------------------------------------------
    def call(self, n):
        kind = n.get("kind")
        callee = n["expression"]
        args = n.get("arguments") or []
        site = self.p.site(n)
        if kind == "typeConversion":
            v = self.rv(args[0]) if args else DATA
            if isinstance(v, tuple):
                v = join(v)
            target = tstr(n)
            if re.fullmatch(r"uint\d+", target):
                return bound_type(v, target)
            if target.startswith("address") or target.startswith("contract "):
                out = set()
                for a in v:
                    if a[0] == "a":
                        out.add(a)
                    elif a[0] == "c" and a[1] == 0:
                        out.add(("a", "ZERO"))
                    else:
                        out.add(("a", ("?", target)))
                return frozenset(out) or frozenset({("a", ("?", target))})
            return v
        if kind == "structConstructorCall":
            names = n.get("names") or []
            if not names:
                sd = self.p.nodes.get(callee.get("referencedDeclaration")) or {}
                if sd.get("nodeType") != "StructDefinition":
                    pn = callee.get("pathNode") or {}
                    sd = self.p.nodes.get(pn.get("referencedDeclaration")) or {}
                names = [m["name"] for m in sd.get("members", [])]
            vals = [self._flat(self.rv(a)) for a in args]
            if names and len(names) == len(vals):
                return frozenset({("st", tuple(sorted(zip(names, vals))))})
            return join(*vals) if vals else NONE
        opts = {}
        if callee.get("nodeType") == "FunctionCallOptions":
            for nm, ov in zip(callee.get("names", []), callee.get("options", [])):
                opts[nm] = self.rv(ov)
            callee = callee["expression"]
        ct = callee.get("nodeType")
        if ct == "NewExpression":
            for a in args:
                self.rv(a)
            tn = callee.get("typeName") or {}
            if tn.get("nodeType") == "ArrayTypeName" or tstr(n).endswith("memory"):
                # a fresh memory array: its elements are zero (('z',): the number 0, never a
                # memory offset of the scratch model)
                return frozenset({("z",)})
            self.note("TOP", self.container, "contract creation at run time", site)
            return frozenset({("a", ("?", tstr(n)))})
        if ct == "Identifier":
            name = callee.get("name")
            d = self.decl(callee)
            if d is None:
                return self.builtin(name, args, n)
            nt = d.get("nodeType")
            if nt == "FunctionDefinition":
                impl = self.p.resolve_virtual(d["id"], self.cid) if self.cid else d["id"]
                return self.internal(impl, args, site)
            if nt in ("EventDefinition", "ErrorDefinition"):
                for a in args:
                    self.rv(a)
                return NONE
            if nt == "VariableDeclaration":
                for a in args:
                    self.rv(a)
                self.note("TOP", self.container, "call through a function-typed variable", site)
                return TOP
            for a in args:
                self.rv(a)
            return DATA
        if ct == "MemberAccess":
            return self.member_call(n, callee, args, opts, site)
        for a in args:
            self.rv(a)
        self.note("TOP", self.container, f"call shape {ct} not modelled", site)
        return TOP

    def builtin(self, name, args, n):
        if name == "keccak256":
            v = self.rv(args[0])
            return self.hash_value(v)
        if name in ("require", "assert", "revert"):
            for a in args:
                self.rv(a)
            return NONE
        if name == "ecrecover":
            for a in args:
                self.rv(a)
            return frozenset({("a", ("?", "address"))})
        if name == "type":
            return DATA
        if name == "selfdestruct":
            for a in args:
                self.rv(a)
            self.note("TOP", self.container, "selfdestruct", self.p.site(n))
            return NONE
        for a in args:
            self.rv(a)
        return DATA

    def hash_value(self, v):
        if isinstance(v, tuple):
            v = join(v)
        out = set()
        for a in v:
            if a[0] == "w":
                out |= hash_words(list(a[1]))
            elif a[0] == "b":
                out.add(("c", int.from_bytes(keccak(a[1]), "big")))
            else:
                out |= DATA
        return norm(frozenset(out)) if out else DATA

    def internal(self, impl, arg_nodes, site, first=None):
        fn = self.p.nodes[impl]
        params = fn["parameters"]["parameters"]
        vals = []
        nodes = list(arg_nodes)
        if first is not None:
            vals.append(first)
        for i, a in enumerate(nodes):
            prm = params[len(vals)] if len(vals) < len(params) else None
            if prm is not None and prm.get("storageLocation") == "storage":
                v = self.ev(a)
            else:
                v = self.rv(a)
            vals.append(v if not isinstance(v, tuple) else join(v))
        nodes_all = ([None] if first is not None else []) + nodes
        rets = self.invoke(impl, tuple(vals), self.cid, self.container, self.fsel, self.static, nodes_all)
        return self._rets(rets, fn)

    def _rets(self, rets, fn):
        rp = (fn.get("returnParameters") or {}).get("parameters", [])
        if rets is None:
            rets = tuple(TOP for _ in rp)
        if len(rets) == 0:
            return NONE
        if len(rets) == 1:
            return rets[0]
        return tuple(rets)

    def member_call(self, n, callee, args, opts, site):
        base = callee["expression"]
        m = callee["memberName"]
        bt = tstr(base)
        rd = callee.get("referencedDeclaration")
        dn = self.p.nodes.get(rd) if rd is not None and rd >= 0 else None
        if base.get("nodeType") == "Identifier" and base.get("name") == "abi" and self.decl(base) is None:
            return self.abi(m, args, n)
        if base.get("nodeType") == "Identifier" and base.get("name") == "super":
            owner = self.p.contract_of(self.fn["id"]) if self.fn else None
            impl = self.p.resolve_virtual(rd, self.cid, after=owner)
            if impl is None:
                for a in args:
                    self.rv(a)
                self.note("TOP", self.container, "unresolved super call", site)
                return TOP
            return self.internal(impl, args, site)
        if dn is not None and dn.get("nodeType") in ("EventDefinition", "ErrorDefinition"):
            for a in args:
                self.rv(a)
            return NONE
        if dn is not None and dn.get("nodeType") == "FunctionDefinition":
            owner = self.p.contract_of(rd)
            okind = self.p.nodes[owner].get("contractKind") if owner is not None else None
            if bt.startswith("type(library ") or (okind == "library" and bt.startswith("type(")):
                return self.internal(rd, args, site)
            if okind == "library" and not bt.startswith("type("):
                first = self.ev(base) if in_storage(bt) else self.rv(base)
                return self.internal(rd, args, site, first=first if not isinstance(first, tuple) else join(first))
            if bt.startswith("type(contract ") or bt.startswith("type(super"):
                # Base.f(...): an internal call to that exact implementation
                return self.internal(rd, args, site)
            if bt.startswith("contract "):
                tgt = self.rv(base)
                vals = tuple(self._flat(self.rv(a)) for a in args)
                return self.external(dn, tgt, vals, site, bt, opts)
        if dn is not None and dn.get("nodeType") == "VariableDeclaration" and bt.startswith("contract "):
            tgt = self.rv(base)
            vals = tuple(self._flat(self.rv(a)) for a in args)
            return self.external(dn, tgt, vals, site, bt, opts)
        if m in ("call", "delegatecall", "staticcall") and bt.startswith("address"):
            tgt = self.rv(base)
            payload = self.rv(args[0]) if args else frozenset({("b", b"")})
            pairs = self.pairs.get(n["id"]) if self.final else None
            if pairs is not None and not pairs:
                return (Dv(0, 1), DATA)      # no path reaches the call with an allowed payload
            if pairs is not None:
                # correlated (target, payload) values per path of this function (Paths)
                for t_, p_ in pairs:
                    self.lowcall(m, t_ if t_ is not None else self._flat(tgt),
                                 p_ if p_ is not None else self._flat(payload), site, bt)
            else:
                self.lowcall(m, self._flat(tgt), self._flat(payload), site, bt)
            return (Dv(0, 1), DATA)
        if m in ("transfer", "send") and bt.startswith("address"):
            tgt = self.rv(base)
            for a in args:
                self.rv(a)
            self.eth_stipend(self._flat(tgt), site)
            return Dv(0, 1) if m == "send" else NONE
        if m in ("push", "pop") and in_storage(bt):
            r = self.ref(base)
            vals = [self.rv(a) for a in args]
            if r is None:
                self.note("TOP", self.container, f"{m} on an unresolved array", site)
                return TOP
            self.access("R", "sol", r, site, "array length")
            self.access("W", "sol", r, site, "array length")
            elem = frozenset(S(slot_path(a) + (("k",),)) if a[0] == "s" else ("top",) for a in r)
            self.access("W", "sol", elem, site)
            return elem if (m == "push" and not args) else NONE
        if m == "concat":
            for a in args:
                self.rv(a)
            return DATA
        if m in ("encode", "encodePacked", "decode") and base.get("nodeType") == "Identifier":
            return self.abi(m, args, n)
        for a in args:
            self.rv(a)
        self.ev(base)
        self.note("TOP", self.container, f"member call .{m} on {bt} not modelled", site)
        return TOP

    @staticmethod
    def _flat(v):
        return v if not isinstance(v, tuple) else join(v)

    def abi(self, m, args, n):
        if m == "decode":
            self.rv(args[0])
            ts = tstr(n)
            if ts.startswith("tuple(") and ts.endswith(")"):
                parts = [x.strip() for x in ts[6:-1].split(",")] if ts[6:-1] else []
                vals = tuple(value_of_type(p) for p in parts)
                return vals[0] if len(vals) == 1 else vals
            return value_of_type(ts)
        vals = [self._flat(self.rv(a)) for a in args]
        types = [tstr(a) for a in args]
        word = lambda t: bool(re.fullmatch(r"u?int\d*|bytes\d+|address( payable)?|bool|contract \w+|enum [\w.]+", t))
        if m == "encode":
            if all(word(t) for t in types):
                return frozenset({("w", tuple(vals))})
            return DATA
        if m == "encodePacked":
            if all(re.fullmatch(r"uint256|bytes32|int256", t) for t in types):
                return frozenset({("w", tuple(vals))})
            if len(vals) == 1 and all(a[0] == "b" for a in vals[0]):
                return vals[0]
            return DATA
        if m == "encodeWithSelector":
            out = set()
            for a in vals[0] if vals else ():
                out.add(("cd", a[1] if a[0] == "sel" else None, tuple(vals[1:])))
            return frozenset(out) or frozenset({("cd", None, None)})
        if m == "encodeCall":
            f = args[0]
            rd = f.get("referencedDeclaration")
            dn = self.p.nodes.get(rd) if rd is not None else None
            sel = dn.get("functionSelector") if dn else None
            rest = vals[1:]
            tup = args[1] if len(args) > 1 else None
            if tup is not None and tup.get("nodeType") == "TupleExpression":
                rest = [self._flat(self.ev(c)) for c in tup["components"]]
            return frozenset({("cd", sel, tuple(rest))})
        if m == "encodeWithSignature":
            sig = vals[0] if vals else NONE
            out = set()
            for a in sig:
                if a[0] == "b":
                    out.add(("cd", keccak(a[1])[:4].hex(), tuple(vals[1:])))
            return frozenset(out) or frozenset({("cd", None, None)})
        return DATA

    # -- calls to other frames ------------------------------------------------------------------
    def bind(self, tgt, sel, base_type=""):
        """Instances (keys) and outside targets ('OUT', name) an address value can name."""
        out = set()
        unknown = not tgt
        for a in tgt:
            if a[0] != "a":
                unknown = True
                continue
            w = a[1]
            if isinstance(w, str):
                if w == "THIS":
                    out.add(self.container)
                elif w == "ZERO":
                    continue
                elif w in self.p.insts:
                    out.add(w)
                else:
                    unknown = True
            elif w[0] == "OUT":
                out.add(("OUT", w[1]))
            else:
                unknown = True
        if unknown:
            # an address the analysis cannot pin down may hold any deployed contract, whatever
            # type the source gives it: every instance that would accept the call, and outside
            for k, inst in self.p.insts.items():
                fns = self.p.external_fns(inst.cid)
                if sel is None or sel in fns or "fallback" in fns:
                    out.add(k)
            out.add(("OUT", "unknown address"))
        return out

    def external(self, fdecl, tgt, vals, site, base_type, opts):
        sel = fdecl.get("functionSelector")
        static = fdecl.get("stateMutability") in ("view", "pure") or fdecl.get("nodeType") == "VariableDeclaration"
        rets = None
        for t in sorted(self.bind(tgt, sel, base_type), key=str):
            if isinstance(t, tuple):
                self.note("OUT", t[1], sel, site, "static" if static else "call")
                continue
            r = self.enter(t, sel, vals, static, site, "call")
            if r is not None:
                rets = r if rets is None else tuple(join(x, y) for x, y in zip(rets, r)) if len(r) == len(rets) else rets
        rp = (fdecl.get("returnParameters") or {}).get("parameters", []) if fdecl.get("nodeType") == "FunctionDefinition" else []
        gen = tuple(value_of_type(tstr(p)) for p in rp) if rp else ((value_of_type(tstr(fdecl)),) if fdecl.get("nodeType") == "VariableDeclaration" else ())
        if rets is None or len(rets) != len(gen):
            rets = gen
        else:
            rets = tuple(join(x, y) for x, y in zip(rets, gen)) if any(not x for x in rets) else rets
        if not rets:
            return NONE
        return rets[0] if len(rets) == 1 else tuple(rets)

    def enter(self, key, sel, vals, static, site, kind):
        """Run selector sel of instance key (kind 'call' / 'staticcall': in its own storage;
        'delegatecall': in this frame's storage). Returns the callee's returns, or None."""
        inst = self.p.insts[key]
        fns = self.p.external_fns(inst.cid)
        fn = fns.get(sel) if sel else (fns.get("receive") or fns.get("fallback"))
        if fn is None and sel:
            fn = fns.get("fallback")
        if fn is None:
            return None                      # no such function: the call reverts
        container = self.container if kind == "delegatecall" else key
        st = self.static or static or kind == "staticcall"
        if fn.get("nodeType") == "VariableDeclaration":
            if self.final and not self._yq:
                self.effects.add(("FRAME", self.container, key, f"{self.p.nodes[inst.cid]['name']}.{fn['name']}",
                                  kind, True, site, None))
            if fn.get("constant"):
                return (self.an.const_value(fn),)
            if fn.get("mutability") == "immutable":
                return (self.an.imm_value(fn, inst.cid),)
            if self.final and not self._yq:
                self.effects.add(("R", "sol", S((("v", fn["id"]),)), container, inst.cid, site))
            return (value_of_type(tstr(fn)),)
        params = fn["parameters"]["parameters"]
        args = []
        for i, prm in enumerate(params):
            v = vals[i] if vals is not None and i < len(vals) else value_of_type(tstr(prm))
            args.append(v if v else value_of_type(tstr(prm)))
        fsel = sel if sel else fn.get("kind")
        st2 = st or fn.get("stateMutability") in ("view", "pure")
        s = self.an.summary(fn["id"], inst.cid, container, fsel, st2, tuple(args))
        if self.final and not self._yq:
            self.callees.add(s.key)
            # a frame this call enters: (caller container, callee instance, function, call kind,
            # static, call site, callee context) -- for closure queries (H-callee)
            self.effects.add(("FRAME", self.container, key, f"{self.p.nodes[inst.cid]['name']}.{fn.get('name') or fn.get('kind')}",
                              kind, bool(st2), site, s.key))
        rets = s.returns
        return rets if rets is not None else tuple(TOP for _ in (fn.get("returnParameters") or {}).get("parameters", []))

    def lowcall(self, kind, tgt, payload, site, base_type=""):
        sels, unknown = set(), not payload
        args_by_sel = defaultdict(list)
        for a in payload:
            if a[0] == "cd":
                if a[1] == "FRAME":
                    if self.fsel in (None, "receive", "fallback"):
                        unknown = True
                    else:
                        sels.add(self.fsel)
                elif a[1] is None:
                    unknown = True
                else:
                    sels.add(a[1])
                    if a[2] is not None:
                        args_by_sel[a[1]].append(a[2])
            elif a[0] == "b" and a[1] == b"":
                sels.add(None)
            else:
                unknown = True
        for t in sorted(self.bind(tgt, None, base_type), key=str):
            if isinstance(t, tuple):
                if kind == "delegatecall":
                    self.note("TOP", self.container, f"delegatecall to {t[1]}", site)
                else:
                    self.note("OUT", t[1], None if unknown or len(sels) != 1 else next(iter(sels)), site, kind)
                continue
            fns = self.p.external_fns(self.p.insts[t].cid)
            cand = set(sels)
            if unknown:
                cand |= {s for s in fns if s not in ("receive", "fallback")} | {None}
            for s in sorted(cand, key=lambda x: x or ""):
                al = args_by_sel.get(s) or [None]
                for av in al:
                    vals = None
                    if av is not None:
                        vals = tuple(self._flat(x) for x in av)
                    self.enter(t, s, vals, kind == "staticcall", site, kind)

    def eth_stipend(self, tgt, site):
        """transfer/send: 2300 gas, so a protocol receiver cannot write storage (an SSTORE needs
        more than the stipend, EIP-2200); outside receivers are listed."""
        for t in self.bind(tgt, None):
            if isinstance(t, tuple):
                self.note("OUT", t[1], None, site, "eth-stipend")

    # -- inline assembly ------------------------------------------------------------------------
    def yul(self, asm):
        self._yrefs = {r["src"]: r for r in asm.get("externalReferences", [])}
        self._yid = asm["id"]
        for p_ in (0, 1):
            self._ymem = defaultdict(frozenset)
            self._yclob = False
            self._yq = p_ == 0
            if p_ == 1:
                self._ymem = self._ymem0
                self._yclob = self._yclob0
            self.ystmts(asm["AST"]["statements"])
            if p_ == 0:
                self._ymem0, self._yclob0 = self._ymem, self._yclob
        self._yq = False

    def ystmts(self, ss):
        for s in ss:
            self.ystmt(s)

    def ystmt(self, s):
        t = s["nodeType"]
        if t == "YulBlock":
            self.ystmts(s["statements"])
        elif t == "YulVariableDeclaration":
            v = self.yev(s["value"]) if s.get("value") else C(0)
            for var in s["variables"]:
                self.setv(("y", self._yid, var["name"]), v if len(s["variables"]) == 1 else DATA)
        elif t == "YulAssignment":
            v = self.yev(s["value"])
            for var in s["variableNames"]:
                self.yassign(var, v if len(s["variableNames"]) == 1 else DATA)
        elif t == "YulExpressionStatement":
            self.yev(s["expression"])
        elif t == "YulIf":
            self.yev(s["condition"])
            self.ystmt(s["body"])
        elif t == "YulSwitch":
            self.yev(s["expression"])
            for c in s["cases"]:
                self.ystmt(c["body"])
        elif t == "YulForLoop":
            self.ystmt(s["pre"])
            self.yev(s["condition"])
            self.ystmt(s["post"])
            self.ystmt(s["body"])
        elif t in ("YulBreak", "YulContinue", "YulLeave"):
            pass
        else:
            self.note("TOP", self.container, f"assembly statement {t} not modelled", self.p.site(s))

    def yref(self, ident):
        return self._yrefs.get(ident["src"])

    def yassign(self, ident, v):
        r = self.yref(ident)
        if r is None:
            self.setv(("y", self._yid, ident["name"]), v)
            return
        d = self.p.nodes[r["declaration"]]
        if r.get("suffix") == "slot":
            self.setv(d["id"], frozenset(self.to_slots(v, "storage pointer slot")))
        elif r.get("suffix") == "offset":
            pass
        else:
            self.setv(d["id"], self.coerce(v, d))

    def yident(self, ident):
        r = self.yref(ident)
        if r is None:
            return self.env.get(("y", self._yid, ident["name"]), NONE)
        d = self.p.nodes[r["declaration"]]
        sfx = r.get("suffix")
        if sfx == "slot":
            if d.get("stateVariable"):
                return frozenset({S((("v", d["id"]),))})
            return self.env.get(d["id"], NONE)
        if sfx == "offset":
            return Dv(0, 31)
        if sfx:
            return DATA
        if d.get("constant"):
            return self.an.const_value(d)
        lc = getattr(self, "counters", None)
        if lc and d["id"] in lc and self._yid in lc[d["id"]][3]:
            return self.clamp_counter(d["id"], self.env.get(d["id"], NONE), tight=True)
        return self.env.get(d["id"], NONE)

    def ycalldata_decl(self, e):
        """The calldata array parameter X when e is X.offset plus anything."""
        if e["nodeType"] == "YulIdentifier":
            r = self.yref(e)
            if r is not None and r.get("suffix") == "offset":
                d = self.p.nodes[r["declaration"]]
                if d.get("storageLocation") == "calldata":
                    return d["id"]
            return None
        if e["nodeType"] == "YulFunctionCall" and e["functionName"]["name"] == "add" and len(e["arguments"]) == 2:
            for x in e["arguments"]:
                d = self.ycalldata_decl(x)
                if d is not None:
                    for y in e["arguments"]:
                        if y is not x:
                            self.yev(y)
                    return d
        return None

    def yptr(self, e):
        """('const', p) for a constant memory offset, ('obj', value) for add(X, 32) / X of a
        Solidity memory object or a Yul pointer to copied calldata, else None."""
        if e["nodeType"] == "YulLiteral":
            v = self.yev(e)
            c = const_of(v)
            return ("const", c) if c is not None else None
        if e["nodeType"] == "YulIdentifier":
            if self.yref(e) is None:
                p = self.env.get(("yp", self._yid, e["name"]))
                if p:
                    return ("obj", p)
            v = self.yev(e)
            c = const_of(v)
            if c is not None:
                return ("const", c)
            if any(a[0] in ("w", "cd", "b") for a in v):
                return ("obj", v)
            return None
        if e["nodeType"] == "YulFunctionCall" and e["functionName"]["name"] == "add" and len(e["arguments"]) == 2:
            a, b = e["arguments"]
            for x, y in ((a, b), (b, a)):
                if y["nodeType"] == "YulLiteral" and const_of(self.yev(y)) == 32 and x["nodeType"] == "YulIdentifier":
                    v = self.yev(x)
                    if any(q[0] in ("w", "cd", "b") for q in v):
                        return ("obj", v)
            v = self.yev(e)
            c = const_of(v)
            if c is not None:
                return ("const", c)
        return None

    def yev(self, e):
        t = e["nodeType"]
        if t == "YulLiteral":
            k = e.get("kind")
            if k == "bool":
                return C(1 if e.get("value") == "true" else 0)
            if k == "string":
                return frozenset({("b", (e.get("value") or "").encode())})
            v = e.get("value", "0")
            return C(int(v, 0) if str(v).lower().startswith("0x") else int(v))
        if t == "YulIdentifier":
            return self.yident(e)
        if t != "YulFunctionCall":
            self.note("TOP", self.container, f"assembly expression {t}", self.p.site(e))
            return TOP
        f = e["functionName"]["name"]
        A = e["arguments"]
        site = self.p.site(e)
        if f == "calldataload":
            d = self.ycalldata_decl(A[0])
            if d is not None:
                return self.env.get(d, NONE) or DATA      # an element of a calldata array parameter
            self.yev(A[0])
            return DATA
        if f == "sstore":
            slot = self.yev(A[0])
            self.yev(A[1])
            self.access("W", "raw", slot, site, "sstore slot")
            return NONE
        if f == "sload":
            slot = self.yev(A[0])
            self.access("R", "raw", slot, site, "sload slot")
            return DATA
        if f in ("tstore", "tload"):
            for a in A:
                self.yev(a)
            self.note("TRANSIENT", self.container, f, site)
            return DATA
        if f == "mstore":
            p = self.yptr(A[0])
            v = self.yev(A[1])
            if p is not None and p[0] == "const":
                self._ymem[p[1]] = norm(self._ymem[p[1]] | v)
            elif p is None:
                self._yclob = True
            return NONE
        if f == "mstore8":
            self.yev(A[0])
            self.yev(A[1])
            self._yclob = True
            return NONE
        if f == "mload":
            p = self.yptr(A[0])
            if p is not None and p[0] == "const":
                if self._yclob or p[1] not in self._ymem:
                    return DATA
                return self._ymem[p[1]]
            if p is not None and p[0] == "obj":
                return p[1]
            return DATA
        if f == "keccak256":
            p = self.yptr(A[0])
            ln = const_of(self.yev(A[1]))
            if p is not None and p[0] == "const" and ln is not None and ln % 32 == 0 and not self._yclob:
                words = [self._ymem.get(p[1] + 32 * i) for i in range(ln // 32)]
                return hash_words(words)
            if p is not None and p[0] == "obj":
                return self.hash_value(p[1])
            return DATA
        if f == "calldatacopy":
            src = const_of(self.yev(A[1]))
            ln = A[2]
            full = src == 0 and ln["nodeType"] == "YulFunctionCall" and ln["functionName"]["name"] == "calldatasize"
            dst = A[0]
            if full and dst["nodeType"] == "YulIdentifier" and self.yref(dst) is None:
                self.setv(("yp", self._yid, dst["name"]), frozenset({("cd", "FRAME", None)}))
            elif full:
                p = self.yptr(dst)
                if p is not None and p[0] == "const":
                    self._ymem[p[1]] = frozenset({("cd", "FRAME", None)})
            else:
                self._yclob = True
            return NONE
        if f in ("returndatacopy", "codecopy", "extcodecopy", "mcopy"):
            for a in A:
                self.yev(a)
            p = self.yptr(A[0])
            if p is None or p[0] != "obj":
                self._yclob = True if p is None else self._yclob
                if p is not None and p[0] == "const":
                    self._ymem[p[1]] = norm(self._ymem[p[1]] | DATA)
            return NONE
        if f in ("call", "delegatecall", "staticcall", "callcode"):
            tgt = self.yev(A[1])
            vals = [self.yev(a) for a in A]
            inn = A[3] if f in ("call", "callcode") else A[2]
            insz = const_of(vals[4] if f in ("call", "callcode") else vals[3])
            p = self.yptr(inn)
            payload = frozenset({("cd", None, None)})
            if insz == 0:
                payload = frozenset({("b", b"")})
            elif p is not None and p[0] == "obj":
                payload = frozenset(a for a in p[1] if a[0] in ("cd", "b")) or payload
            elif p is not None and p[0] == "const" and not self._yclob:
                w0 = self._ymem.get(p[1], NONE)
                if any(a[0] == "cd" for a in w0):
                    payload = frozenset(a for a in w0 if a[0] == "cd")
                else:
                    sels = [a[1] for a in w0 if a[0] == "sel"]
                    if sels and len(sels) == len(w0):
                        nargs = ((insz or 4) - 4) // 32
                        argv = tuple(self._ymem.get(p[1] + 4 + 32 * i, DATA) for i in range(nargs))
                        payload = frozenset(("cd", s_, argv) for s_ in sels)
            if not self._yq:
                kind = {"callcode": "delegatecall"}.get(f, f)
                self.lowcall(kind, tgt, payload, site)
            return Dv(0, 1)
        if f in ("create", "create2"):
            for a in A:
                self.yev(a)
            self.note("TOP", self.container, "contract creation in assembly", site)
            return frozenset({("a", ("?", "created"))})
        if f == "selfdestruct":
            self.yev(A[0])
            self.note("TOP", self.container, "selfdestruct", site)
            return NONE
        if f == "address":
            return frozenset({("a", "THIS")})
        if f == "caller":
            return frozenset({("a", "SENDER")})
        if f == "origin":
            return frozenset({("a", "ORIGIN")})
        if f == "not":
            v = self.yev(A[0])
            c = const_of(v)
            return C(~c & MASK) if c is not None else DATA
        if f in YUL_ARITH:
            vals = [self.yev(a) for a in A]
            if f == "iszero":
                return Dv(0, 1)
            if len(vals) == 2:
                return arith(f, vals[0], vals[1])
            return DATA
        for a in A:
            self.yev(a)
        if f in YUL_ENV_DATA or f.startswith("log") or f in ("return", "revert", "stop", "invalid", "pop",
                                                             "datasize", "dataoffset", "datacopy",
                                                             "memoryguard", "verbatim"):
            return DATA
        self.note("TOP", self.container, f"assembly builtin {f} not modelled", site)
        return TOP


# ----------------------------------------------------------------------------------------------
# entries and the table
# ----------------------------------------------------------------------------------------------

def entry_args(fn):
    if fn.get("nodeType") == "VariableDeclaration":
        return ()
    return tuple(value_of_type(tstr(p)) for p in fn["parameters"]["parameters"])


def entry_name(key, fn):
    if fn.get("nodeType") == "FunctionDefinition" and fn.get("kind") in ("receive", "fallback"):
        return f"{key}.{fn['kind']}()"
    if fn.get("nodeType") == "VariableDeclaration":
        return f"{key}.{fn['name']}()"
    ps = ",".join(_abi_type(p) for p in fn["parameters"]["parameters"])
    return f"{key}.{fn['name']}({ps})"


def _abi_type(p):
    """Parameter type as rng_flow (Slither) prints it: struct and enum names kept, contracts as
    address."""
    t = tstr(p)
    t = re.sub(r" (storage|memory|calldata)( ref| pointer)?", "", t)
    t = re.sub(r"^contract \w+", "address", t)
    t = re.sub(r"^enum ([\w.]+)", r"\1", t)
    t = t.replace("address payable", "address")
    t = re.sub(r"^struct ([\w.]+)", r"\1", t)
    return t


def analyze_profile(prog: Program, log=None):
    """{entry name: row} for every external function of every deployed instance."""
    sys.setrecursionlimit(1 << 20)
    an = Analyzer(prog)
    res = Resolver(prog)
    rows = {}
    for key in sorted(prog.insts):
        inst = prog.insts[key]
        for sel, fn in sorted(prog.external_fns(inst.cid).items()):
            name = entry_name(key, fn)
            view = fn.get("stateMutability") in ("view", "pure") or fn.get("nodeType") == "VariableDeclaration"
            if fn.get("nodeType") == "VariableDeclaration":
                const = fn.get("constant") or fn.get("mutability") == "immutable"
                eff = set() if const else {("R", "sol", S((("v", fn["id"]),)), key, inst.cid, prog.site(fn))}
                seen = set()
            else:
                s = an.summary(fn["id"], inst.cid, key, sel if sel not in ("receive", "fallback") else sel, view,
                               entry_args(fn))
                an.entry_keys.append(s.key)
                eff, seen = an.closure(s.key)
            rows[name] = {"entry": name, "instance": key, "contract": prog.nodes[inst.cid]["name"],
                          "selector": sel, "mutability": fn.get("stateMutability") or "view",
                          "site": prog.site(fn), "effects": eff, "contexts": len(seen)}
            if log:
                log(f"{name}: {len(eff)} effects, {len(seen)} contexts")
    return an, res, rows


def resolve_rows(prog, res, rows):
    """Turn each row's effects into {writes, reads, top, top_reads, outside, notes}."""
    out = {}
    for name, r in rows.items():
        w, rd = defaultdict(set), defaultdict(set)
        top, topr, outside, notes = defaultdict(set), defaultdict(set), set(), set()
        frames = set()
        for e in r["effects"]:
            k = e[0]
            if k in ("W", "R"):
                _, how, atom, container, code_cid, site = e
                labels = res.resolve(how, atom, container, code_cid)
                if isinstance(labels, str):
                    (top if k == "W" else topr)[(container, labels)].add(site)
                else:
                    for lb in labels:
                        (w if k == "W" else rd)[(container, lb, how)].add(site)
            elif k == "TOP":
                top[(e[1], e[2])].add(e[3])
            elif k == "TOPR":
                topr[(e[1], e[2])].add(e[3])
            elif k == "OUT":
                outside.add((str(e[1]), e[2] or "", e[4], e[3]))
            elif k == "FRAME":
                frames.add(e[1:7])
            else:
                notes.add(tuple(str(x) for x in e))
        out[name] = {k: v for k, v in r.items() if k != "effects"}
        out[name].update({"writes": w, "reads": rd, "top": top, "top_reads": topr, "outside": outside,
                          "notes": notes, "frames": frames})
    return out


# ----------------------------------------------------------------------------------------------
# definite assignment: which uninitialised locals and named returns may be read at their zero value
# ----------------------------------------------------------------------------------------------

class DefAssign:
    """Java-style definite assignment over the structured AST (Solidity and inline assembly). A
    local declared without an initialiser, or a named return, whose every read (an exit for a named
    return) follows an assignment on every path, never shows its zero default; the evaluator then
    leaves the default out of its value. Anything this pass does not understand keeps the default."""

    def __init__(self, prog, fn):
        self.p = prog
        self.fn = fn
        self.tracked = set()
        self.maydef = set()
        rps = (fn.get("returnParameters") or {}).get("parameters", []) if fn.get("returnParameters") else []
        self.rets = [r["id"] for r in rps]
        self.tracked |= set(self.rets)
        self.refs = {}

    def run(self):
        """Two passes: the first finds, for each bool local, what is definitely assigned wherever it
        may become true (flag_da); the second also counts those as assigned inside `if (flag)`."""
        body = self.fn.get("body")
        if body is None:
            return set(self.tracked)
        self.flag_da = {}
        self.flag_bad = set()
        self.false_locals = set()      # bool locals that start false (no initialiser, or `false`)
        self.guards = {}
        out = self.stmt(body, frozenset())
        # an implied variable must be declared in a block enclosing the flag's declaration, so it
        # cannot be declared afresh (unassigned) while the flag keeps its value
        self.guards = {f: frozenset(x for x in v if self.encloses(x, f))
                       for f, v in self.flag_da.items() if f not in self.flag_bad and f in self.false_locals}
        self.maydef = set()
        self.tracked = set(self.rets)
        out = self.stmt(body, frozenset())
        if out is not None:
            self.read_rets(out)
        return self.maydef

    def encloses(self, var, flag):
        par = self.p.parent

        def block_of(d):
            x = par.get(d)
            while x is not None and self.p.nodes[x].get("nodeType") not in ("Block", "UncheckedBlock",
                                                                             "FunctionDefinition"):
                x = par.get(x)
            return x
        bv = block_of(var)
        x = flag
        while x is not None:
            if x == bv:
                return True
            x = par.get(x)
        return False

    def flag_set(self, did, rhs, da):
        """A bool local assigned a value that may be true: remember what is assigned there."""
        if rhs is not None and rhs.get("nodeType") == "Literal" and rhs.get("value") == "false":
            return
        cur = self.flag_da.get(did)
        self.flag_da[did] = frozenset(da) if cur is None else (cur & da)

    def guarded(self, cond, da):
        """DA on the true branch of cond: a guard flag adds what its true assignments imply."""
        c = cond
        parts = [c]
        if c.get("nodeType") == "BinaryOperation" and c.get("operator") == "&&":
            parts = [c["leftExpression"], c["rightExpression"]]
        for x in parts:
            if x.get("nodeType") == "Identifier" and x.get("referencedDeclaration") in self.guards:
                da = da | self.guards[x["referencedDeclaration"]]
        return da

    def read_rets(self, da):
        for r in self.rets:
            if r not in da:
                self.maydef.add(r)

    def read(self, did, da):
        if did in self.tracked and did not in da:
            self.maydef.add(did)

    def stmt(self, n, da):
        if n is None or da is None:
            return da
        t = n["nodeType"]
        if t in ("Block", "UncheckedBlock"):
            for s in n["statements"]:
                da = self.stmt(s, da)
                if da is None:
                    return None
            return da
        if t == "VariableDeclarationStatement":
            if n.get("initialValue") is not None:
                da = self.expr(n["initialValue"], da)
                for d in n["declarations"]:
                    if d is not None and tstr(d) == "bool":
                        iv = n["initialValue"] if len(n["declarations"]) == 1 else None
                        if iv is not None and iv.get("nodeType") == "Literal" and iv.get("value") == "false":
                            self.false_locals.add(d["id"])
                        self.flag_set(d["id"], iv, da)
                return da | {d["id"] for d in n["declarations"] if d is not None}
            for d in n["declarations"]:
                if d is not None and not is_ref_type(tstr(d)):
                    self.tracked.add(d["id"])
                if d is not None and tstr(d) == "bool":
                    self.false_locals.add(d["id"])
            return da - {d["id"] for d in n["declarations"] if d is not None}
        if t == "ExpressionStatement":
            return self.expr(n["expression"], da)
        if t == "IfStatement":
            da = self.expr(n["condition"], da)
            a = self.stmt(n["trueBody"], self.guarded(n["condition"], da))
            b = self.stmt(n.get("falseBody"), da) if n.get("falseBody") else da
            return self.meet(a, b)
        if t == "ForStatement":
            da = self.stmt(n.get("initializationExpression"), da)
            if n.get("condition"):
                da = self.expr(n["condition"], da)
            after_body = self.stmt(n["body"], da)
            if after_body is not None:
                self.stmt(n.get("loopExpression"), after_body)
            return da
        if t == "WhileStatement":
            da = self.expr(n["condition"], da)
            self.stmt(n["body"], da)
            return da
        if t == "DoWhileStatement":
            a = self.stmt(n["body"], da)
            if a is None:
                return da
            return self.expr(n["condition"], a)
        if t == "Return":
            if n.get("expression") is not None:
                self.expr(n["expression"], da)
            else:
                self.read_rets(da)
            return None
        if t in ("RevertStatement",):
            self.expr(n["errorCall"], da)
            return None
        if t == "EmitStatement":
            return self.expr(n["eventCall"], da)
        if t in ("Break", "Continue"):
            return None
        if t == "PlaceholderStatement":
            return da
        if t == "InlineAssembly":
            self.refs = {r["src"]: r for r in n.get("externalReferences", [])}
            return self.ystmts(n["AST"]["statements"], da)
        if t == "TryStatement":
            da = self.expr(n["externalCall"], da)
            outs = []
            for cl in n["clauses"]:
                ps = {p["id"] for p in (cl.get("parameters") or {}).get("parameters", [])}
                outs.append(self.stmt(cl["block"], da | ps))
            res = None
            first = True
            for o in outs:
                res = o if first else self.meet(res, o)
                first = False
            return res
        return da

    @staticmethod
    def meet(a, b):
        if a is None:
            return b
        if b is None:
            return a
        return a & b

    def expr(self, n, da):
        """Reads in evaluation order; returns the assignments definitely made."""
        if n is None:
            return da
        t = n.get("nodeType")
        if t == "Identifier":
            rd = n.get("referencedDeclaration")
            if rd is not None:
                self.read(rd, da)
            return da
        if t == "Assignment":
            lhs = n["leftHandSide"]
            if n["operator"] != "=":
                da = self.expr(lhs, da)
            da = self.expr(n["rightHandSide"], da)
            return self.assign_target(lhs, da, n["rightHandSide"] if lhs.get("nodeType") == "Identifier" else None)
        if t == "UnaryOperation":
            return self.expr(n["subExpression"], da)
        if t in ("Conditional",):
            da = self.expr(n["condition"], da)
            a = self.expr(n["trueExpression"], da)
            b = self.expr(n["falseExpression"], da)
            return a & b
        if t == "BinaryOperation" and n.get("operator") in ("&&", "||"):
            da = self.expr(n["leftExpression"], da)
            left = n["leftExpression"]
            if n["operator"] == "&&":
                self.expr(n["rightExpression"], self.guarded(left, da))
            elif left.get("nodeType") == "UnaryOperation" and left.get("operator") == "!":
                # `!flag || x`: x runs only when flag is true
                self.expr(n["rightExpression"], self.guarded(left["subExpression"], da))
            else:
                self.expr(n["rightExpression"], da)
            return da
        for k in ("expression", "leftExpression", "rightExpression", "baseExpression", "indexExpression",
                  "startExpression", "endExpression", "subExpression"):
            if isinstance(n.get(k), dict):
                da = self.expr(n[k], da)
        for k in ("arguments", "components", "options"):
            for c in n.get(k) or []:
                if isinstance(c, dict):
                    da = self.expr(c, da)
        return da

    def assign_target(self, lhs, da, rhs=None):
        t = lhs.get("nodeType")
        if t == "Identifier":
            if tstr(lhs) == "bool":
                self.flag_set(lhs.get("referencedDeclaration"), rhs, da)
            return da | {lhs.get("referencedDeclaration")}
        if t == "TupleExpression":
            for c in lhs.get("components") or []:
                if c is not None:
                    da = self.assign_target(c, da)
            return da
        # an indexed or member target reads its base
        return self.expr(lhs, da)

    def ystmts(self, ss, da):
        for s in ss:
            da = self.ystmt(s, da)
            if da is None:
                return None
        return da

    def ystmt(self, s, da):
        t = s["nodeType"]
        if t == "YulBlock":
            return self.ystmts(s["statements"], da)
        if t == "YulVariableDeclaration":
            return self.yexpr(s.get("value"), da) if s.get("value") else da
        if t == "YulAssignment":
            da = self.yexpr(s["value"], da)
            for v in s["variableNames"]:
                r = self.refs.get(v["src"])
                if r is not None and not r.get("suffix"):
                    da = da | {r["declaration"]}
                    self.flag_bad.add(r["declaration"])
            return da
        if t == "YulExpressionStatement":
            e = s["expression"]
            da = self.yexpr(e, da)
            if e.get("nodeType") == "YulFunctionCall" and e["functionName"]["name"] in ("return", "revert", "stop", "invalid"):
                return None
            return da
        if t == "YulIf":
            da = self.yexpr(s["condition"], da)
            self.ystmt(s["body"], da)
            return da
        if t == "YulSwitch":
            da = self.yexpr(s["expression"], da)
            outs = [self.ystmt(c["body"], da) for c in s["cases"]]
            if not any(c.get("value") == "default" for c in s["cases"]):
                outs.append(da)
            res = outs[0]
            for o in outs[1:]:
                res = self.meet(res, o)
            return res
        if t == "YulForLoop":
            da = self.ystmt(s["pre"], da)
            da = self.yexpr(s["condition"], da)
            b = self.ystmt(s["body"], da)
            if b is not None:
                self.ystmt(s["post"], b)
            return da
        return da

    def yexpr(self, e, da):
        if e is None:
            return da
        t = e.get("nodeType")
        if t == "YulIdentifier":
            r = self.refs.get(e["src"])
            if r is not None and not r.get("suffix"):
                self.read(r["declaration"], da)
            return da
        if t == "YulFunctionCall":
            for a in e["arguments"]:
                da = self.yexpr(a, da)
        return da


def loop_counters(fn):
    """{decl id: (init, op, bound node)} for `for (uint i = c; i < bound; ...)` loops whose counter
    is declared in the loop header and is only ever changed by ++/-- free +1 steps."""
    out = {}
    changes = defaultdict(list)

    def walk(n, inloop=None):
        if isinstance(n, dict):
            t = n.get("nodeType")
            if t == "ForStatement":
                ini = n.get("initializationExpression") or {}
                cond = n.get("condition") or {}
                if (ini.get("nodeType") == "VariableDeclarationStatement" and len(ini.get("declarations") or []) == 1
                        and ini["declarations"][0] is not None and cond.get("nodeType") == "BinaryOperation"
                        and cond.get("operator") in ("<", "<=")
                        and cond["leftExpression"].get("nodeType") == "Identifier"
                        and cond["leftExpression"].get("referencedDeclaration") == ini["declarations"][0]["id"]):
                    iv = ini.get("initialValue")
                    c0 = 0
                    ts = tstr(iv) if iv else ""
                    if iv is None or ts.startswith("int_const "):
                        try:
                            c0 = int(ts.split(" ", 1)[1]) if iv is not None else 0
                        except ValueError:
                            c0 = None
                    else:
                        c0 = None
                    if c0 is not None:
                        did = ini["declarations"][0]["id"]
                        out[did] = (c0, cond["operator"], cond["rightExpression"], _tight_body(n, did))
            if t == "Assignment" and n["leftHandSide"].get("nodeType") == "Identifier":
                rhs = n["rightHandSide"]
                step = n["operator"] == "+=" and tstr(rhs) == "int_const 1"
                changes[n["leftHandSide"].get("referencedDeclaration")].append(step)
            if t == "UnaryOperation" and n.get("operator") in ("++", "--", "delete") and \
                    n["subExpression"].get("nodeType") == "Identifier":
                changes[n["subExpression"].get("referencedDeclaration")].append(n["operator"] == "++")
            if t == "InlineAssembly":
                refs = {r["src"]: r["declaration"] for r in n.get("externalReferences", [])}

                def yw(y):
                    if isinstance(y, dict):
                        if y.get("nodeType") == "YulAssignment":
                            for v in y["variableNames"]:
                                if v["src"] in refs:
                                    changes[refs[v["src"]]].append(False)
                        for x in y.values():
                            yw(x)
                    elif isinstance(y, list):
                        for x in y:
                            yw(x)
                yw(n.get("AST"))
            for v in n.values():
                walk(v)
        elif isinstance(n, list):
            for v in n:
                walk(v)
    walk(fn.get("body"))
    return {d: v for d, v in out.items() if all(changes.get(d, [True]))}


# ----------------------------------------------------------------------------------------------
# correlated targets and payloads of low-level calls
# ----------------------------------------------------------------------------------------------

def lowcall_sites(fn):
    """Low-level calls of fn whose target and payload are plain locals: {call node id: (target
    decl, payload decl)}."""
    out = {}

    def walk(n):
        if isinstance(n, dict):
            if n.get("nodeType") == "FunctionCall":
                cal = n["expression"]
                if cal.get("nodeType") == "FunctionCallOptions":
                    cal = cal["expression"]
                if cal.get("nodeType") == "MemberAccess" and cal.get("memberName") in ("call", "delegatecall", "staticcall"):
                    b = cal["expression"]
                    a = (n.get("arguments") or [None])[0]
                    if b.get("nodeType") == "Identifier" and a is not None and a.get("nodeType") == "Identifier":
                        out[n["id"]] = (b.get("referencedDeclaration"), a.get("referencedDeclaration"))
            for v in n.values():
                walk(v)
        elif isinstance(n, list):
            for v in n:
                walk(v)
    walk(fn.get("body"))
    return out


class Paths:
    """Path-sensitive values of the locals that feed low-level calls (address, bytes and bool
    locals), so a dispatcher that sets a target, a payload and a call/delegatecall flag together
    in one branch is analysed with those values together instead of their cross product.

    State: a list of environments {decl: value or None}, None meaning "not followed here" (the
    call then takes the flow-insensitive value). Assignments take the value the main analysis
    computed for that right-hand side (its own fixpoint, so every path's value is included); a
    branch on a tracked bool splits the environments by its constant value; a loop's tracked
    variables declared outside it are not followed; break, continue, return and revert end a
    path. More than MAX environments collapse to one with every variable unfollowed, which is the
    flow-insensitive result."""

    MAX = 256

    def __init__(self, ev):
        self.ev = ev
        self.p = ev.p
        self.out = {}

    def tracked(self, d):
        if d is None or d.get("nodeType") != "VariableDeclaration" or d.get("stateVariable"):
            return False
        t = tstr(d)
        return t.startswith("address") or t.startswith("contract ") or t == "bool" or t.split(" ")[0] == "bytes"

    def run(self, fn):
        self.declared = set()
        self.walk(fn.get("body"), [dict()])
        return {k: sorted(v, key=str) for k, v in self.out.items()}

    def cap(self, envs):
        if len(envs) > self.MAX:
            keys = set().union(*[set(e) for e in envs])
            return [{k: None for k in keys}]
        return envs

    def walk(self, n, envs):
        if n is None or not envs:
            return envs
        t = n["nodeType"]
        if t in ("Block", "UncheckedBlock"):
            for st in n["statements"]:
                envs = self.walk(st, envs)
                if not envs:
                    break
            return envs
        if t == "VariableDeclarationStatement":
            self.scan(n.get("initialValue"), envs)
            decls = n["declarations"]
            if len(decls) == 1 and decls[0] is not None and self.tracked(decls[0]):
                d = decls[0]
                v = self.ev.rhs.get(n["id"]) if n.get("initialValue") is not None else default_value(d)
                for e in envs:
                    e[d["id"]] = self.ev._flat(v) if v is not None else None
            else:
                for d in decls:
                    if d is not None and self.tracked(d):
                        for e in envs:
                            e[d["id"]] = None
            return envs
        if t == "ExpressionStatement":
            return self.expr_stmt(n["expression"], envs)
        if t == "IfStatement":
            self.scan(n["condition"], envs)
            yes, no = self.split(n["condition"], envs)
            a = self.walk(n["trueBody"], [dict(e) for e in yes])
            b = self.walk(n.get("falseBody"), [dict(e) for e in no]) if n.get("falseBody") else no
            return self.cap(a + b)
        if t in ("ForStatement", "WhileStatement", "DoWhileStatement"):
            assigned = self.assigned_in(n)
            if t == "ForStatement":
                envs = self.walk(n.get("initializationExpression"), envs) if n.get("initializationExpression") else envs
            for e in envs:
                for d in assigned:
                    if d in e:
                        e[d] = None
            body = self.walk(n["body"], [dict(e) for e in envs])
            return self.cap(envs + body)
        if t in ("Return", "RevertStatement", "Break", "Continue"):
            if t == "Return":
                self.scan(n.get("expression"), envs)
            return []
        if t == "InlineAssembly":
            for r in n.get("externalReferences", []):
                for e in envs:
                    if r["declaration"] in e:
                        e[r["declaration"]] = None
            return envs
        if t == "TryStatement":
            self.scan(n["externalCall"], envs)
            outs = []
            for cl in n["clauses"]:
                outs += self.walk(cl["block"], [dict(e) for e in envs])
            return self.cap(outs)
        if t == "EmitStatement":
            self.scan(n["eventCall"], envs)
            return envs
        return envs

    def assigned_in(self, n):
        out = set()

        def w(x):
            if isinstance(x, dict):
                if x.get("nodeType") == "Assignment":
                    lhs = x["leftHandSide"]
                    for idn in ([lhs] if lhs.get("nodeType") == "Identifier" else lhs.get("components") or []):
                        if idn is not None and idn.get("nodeType") == "Identifier":
                            out.add(idn.get("referencedDeclaration"))
                if x.get("nodeType") == "InlineAssembly":
                    for r in x.get("externalReferences", []):
                        out.add(r["declaration"])
                for v in x.values():
                    w(v)
            elif isinstance(x, list):
                for v in x:
                    w(v)
        w(n)
        return out

    def split(self, cond, envs):
        neg = False
        c = cond
        while c.get("nodeType") == "UnaryOperation" and c.get("operator") == "!":
            neg = not neg
            c = c["subExpression"]
        if c.get("nodeType") == "TupleExpression" and len(c.get("components") or []) == 1:
            return self.split(c["components"][0], envs) if not neg else tuple(reversed(self.split(c["components"][0], envs)))
        if c.get("nodeType") != "Identifier":
            return envs, envs
        d = c.get("referencedDeclaration")
        yes, no = [], []
        for e in envs:
            v = e.get(d)
            cv = const_of(v) if v else None
            if v is None or cv is None:
                yes.append(e)
                no.append(e)
            elif cv != 0:
                yes.append(e)
            else:
                no.append(e)
        return (no, yes) if neg else (yes, no)

    def expr_stmt(self, x, envs):
        if x.get("nodeType") == "Assignment":
            self.scan(x["rightHandSide"], envs)
            lhs = x["leftHandSide"]
            if lhs.get("nodeType") == "Identifier":
                d = self.p.nodes.get(lhs.get("referencedDeclaration"))
                if self.tracked(d):
                    v = self.ev.rhs.get(x["id"]) if x["operator"] == "=" else None
                    for e in envs:
                        e[d["id"]] = self.ev._flat(v) if v is not None else None
                return envs
            for comp in lhs.get("components") or []:
                if comp is not None and comp.get("nodeType") == "Identifier":
                    for e in envs:
                        if comp.get("referencedDeclaration") in e:
                            e[comp["referencedDeclaration"]] = None
            return envs
        self.scan(x, envs)
        return envs

    def scan(self, x, envs):
        """Record the low-level calls inside an expression; any tracked local assigned inside a
        nested expression is no longer followed."""
        if x is None:
            return

        def w(y):
            if isinstance(y, dict):
                if y.get("nodeType") == "FunctionCall" and y["id"] in self.ev.lowsites:
                    td, pd = self.ev.lowsites[y["id"]]
                    rec = self.out.setdefault(y["id"], set())
                    for e in envs:
                        rec.add((e.get(td), e.get(pd)))
                if y.get("nodeType") == "Assignment":
                    lhs = y["leftHandSide"]
                    if lhs.get("nodeType") == "Identifier":
                        for e in envs:
                            if lhs.get("referencedDeclaration") in e:
                                e[lhs["referencedDeclaration"]] = None
                for v in y.values():
                    w(v)
            elif isinstance(y, list):
                for v in y:
                    w(v)
        w(x)


def _ids(n, acc):
    if isinstance(n, dict):
        if "id" in n:
            acc.add(n["id"])
        for v in n.values():
            _ids(v, acc)
    elif isinstance(n, list):
        for v in n:
            _ids(v, acc)
    return acc


def _is_inc(st, did):
    """`++i;` / `i++;` / `i += 1;` as a statement, or an unchecked block holding only that."""
    if st.get("nodeType") == "UncheckedBlock" and len(st.get("statements") or []) == 1:
        st = st["statements"][0]
    if st.get("nodeType") != "ExpressionStatement":
        return False
    e = st["expression"]
    if e.get("nodeType") == "UnaryOperation" and e.get("operator") == "++":
        return e["subExpression"].get("referencedDeclaration") == did
    if e.get("nodeType") == "Assignment" and e.get("operator") == "+=" and tstr(e["rightHandSide"]) == "int_const 1":
        return e["leftHandSide"].get("referencedDeclaration") == did
    return False


def _tight_body(loop, did):
    """Node ids inside the loop body where the counter is still below the bound: the whole body
    when the only step is the loop expression, else everything before a final `++i` statement
    of the body (no other step); empty otherwise."""
    body = loop.get("body") or {}
    le = loop.get("loopExpression")
    stmts = body.get("statements") if body.get("nodeType") in ("Block", "UncheckedBlock") else None
    steps_in_body = []

    def count(n):
        if isinstance(n, dict):
            if (n.get("nodeType") == "UnaryOperation" and n.get("operator") in ("++", "--")
                    and n["subExpression"].get("referencedDeclaration") == did) or \
               (n.get("nodeType") == "Assignment" and n["leftHandSide"].get("referencedDeclaration") == did):
                steps_in_body.append(n)
            for v in n.values():
                count(v)
        elif isinstance(n, list):
            for v in n:
                count(v)
    count(body)
    if le is not None and not steps_in_body:
        return frozenset(_ids(body, set()))
    if le is None and stmts and len(steps_in_body) == 1 and _is_inc(stmts[-1], did):
        acc = set()
        for st in stmts[:-1]:
            _ids(st, acc)
        return frozenset(acc)
    return frozenset()


# ----------------------------------------------------------------------------------------------
# allowlist guards in front of forwarded calls
# ----------------------------------------------------------------------------------------------

class Guards:
    """A forwarder that checks its (target, calldata) before calling: a top-level
    `if (<failure>) revert ...;` of the function, ahead of the call, with failure disjuncts of the
    shapes

      bytes4(data) != S1 && bytes4(data) != S2 ...        -> the selector is one of S1, S2, ...
      !F(target, bytes4(data[:4]))                       -> (target, selector) is a pair F accepts

    where target and data are parameters the function never reassigns and F is a pure function of
    the form `if (target == K) { return sel == A || sel == B ...; }` (or `if (...) return true;`)
    ... `return false;`. The call then runs only with those (target, selector) pairs. Any other
    shape constrains nothing."""

    def __init__(self, ev):
        self.ev = ev
        self.p = ev.p

    def run(self, fn):
        body = fn.get("body") or {}
        stmts = body.get("statements") or []
        params = {p["id"] for p in fn["parameters"]["parameters"]}
        assigned = Paths(self.ev).assigned_in(body)
        if params & assigned:
            params -= assigned
        cons_sel, cons_pair = {}, {}
        out = {}
        for i, st in enumerate(stmts):
            if st.get("nodeType") == "IfStatement" and self._reverts(st["trueBody"]) and not st.get("falseBody"):
                for term in self._ors(st["condition"]):
                    self._learn(term, params, cons_sel, cons_pair)
                continue
            for call in self._lowcalls(st):
                cal = call["expression"]
                if cal.get("nodeType") == "FunctionCallOptions":
                    cal = cal["expression"]
                a = (call.get("arguments") or [None])[0]
                if a is None or a.get("nodeType") != "Identifier":
                    continue
                d = a.get("referencedDeclaration")
                b = cal["expression"]
                t = b.get("referencedDeclaration") if b.get("nodeType") == "Identifier" else None
                if (t, d) in cons_pair:
                    out[call["id"]] = [(frozenset({("a", k)}), frozenset({("cd", sel, None)}))
                                       for k, sel in sorted(cons_pair[(t, d)])]
                elif d in cons_sel:
                    out[call["id"]] = [(None, frozenset({("cd", sel, None)})) for sel in sorted(cons_sel[d])]
        return out

    def _reverts(self, b):
        if b is None:
            return False
        if b.get("nodeType") == "RevertStatement":
            return True
        if b.get("nodeType") == "Block" and len(b.get("statements") or []) == 1:
            return self._reverts(b["statements"][0])
        if b.get("nodeType") == "ExpressionStatement":
            e = b["expression"]
            return e.get("nodeType") == "FunctionCall" and e["expression"].get("name") == "revert"
        return False

    def _ors(self, c):
        if c.get("nodeType") == "BinaryOperation" and c.get("operator") == "||":
            return self._ors(c["leftExpression"]) + self._ors(c["rightExpression"])
        if c.get("nodeType") == "TupleExpression" and len(c.get("components") or []) == 1:
            return self._ors(c["components"][0])
        return [c]

    def _ands(self, c):
        if c.get("nodeType") == "BinaryOperation" and c.get("operator") == "&&":
            return self._ands(c["leftExpression"]) + self._ands(c["rightExpression"])
        if c.get("nodeType") == "TupleExpression" and len(c.get("components") or []) == 1:
            return self._ands(c["components"][0])
        return [c]

    def _sel_of_data(self, e, params):
        """The bytes param whose first four bytes e is: bytes4(D) or bytes4(D[:4])."""
        if e.get("nodeType") != "FunctionCall" or e.get("kind") != "typeConversion" or tstr(e) != "bytes4":
            return None
        a = (e.get("arguments") or [None])[0]
        if a is None:
            return None
        if a.get("nodeType") == "IndexRangeAccess" and a.get("startExpression") is None \
                and tstr(a.get("endExpression")) == "int_const 4":
            a = a["baseExpression"]
        if a.get("nodeType") == "Identifier" and a.get("referencedDeclaration") in params:
            return a["referencedDeclaration"]
        return None

    def _selector(self, e):
        if e.get("nodeType") == "MemberAccess" and e.get("memberName") == "selector":
            v = self.ev.member(e)
            if len(v) == 1:
                (a,) = v
                if a[0] == "sel":
                    return a[1]
        return None

    def _learn(self, term, params, cons_sel, cons_pair):
        ands = self._ands(term)
        sels, data = set(), None
        ok = True
        for x in ands:
            if x.get("nodeType") == "BinaryOperation" and x.get("operator") == "!=":
                d = self._sel_of_data(x["leftExpression"], params)
                s_ = self._selector(x["rightExpression"])
                if d is None:
                    d = self._sel_of_data(x["rightExpression"], params)
                    s_ = self._selector(x["leftExpression"])
                if d is not None and s_ is not None and (data is None or data == d):
                    data = d
                    sels.add(s_)
                    continue
            ok = False
        if ok and data is not None:
            cons_sel[data] = cons_sel[data] & sels if data in cons_sel else sels
            return
        if term.get("nodeType") == "UnaryOperation" and term.get("operator") == "!":
            c = term["subExpression"]
            if c.get("nodeType") == "FunctionCall" and c.get("kind") == "functionCall" and len(c.get("arguments") or []) == 2:
                fd = self.p.nodes.get(c["expression"].get("referencedDeclaration"))
                t_, s_ = c["arguments"]
                d = self._sel_of_data(s_, params)
                if fd is not None and fd.get("nodeType") == "FunctionDefinition" and d is not None \
                        and t_.get("nodeType") == "Identifier" and t_.get("referencedDeclaration") in params:
                    pairs = self.predicate_pairs(fd)
                    if pairs is not None:
                        cons_pair[(t_["referencedDeclaration"], d)] = pairs

    def predicate_pairs(self, fd):
        """{(deployment key, selector)} for which pure predicate fd(target, selector) can be true,
        or None when fd is not of the recognised shape."""
        ps = fd["parameters"]["parameters"]
        if len(ps) != 2 or fd.get("stateMutability") != "pure":
            return None
        tid, sid = ps[0]["id"], ps[1]["id"]
        pairs = set()

        def sels_of(expr):
            out = set()
            for t in self._ors(expr):
                if t.get("nodeType") != "BinaryOperation" or t.get("operator") != "==":
                    return None
                l, r = t["leftExpression"], t["rightExpression"]
                if l.get("referencedDeclaration") == sid:
                    s_ = self._selector(r)
                elif r.get("referencedDeclaration") == sid:
                    s_ = self._selector(l)
                else:
                    return None
                if s_ is None:
                    return None
                out.add(s_)
            return out

        def key_of(cond):
            if cond.get("nodeType") != "BinaryOperation" or cond.get("operator") != "==":
                return None
            l, r = cond["leftExpression"], cond["rightExpression"]
            other = r if l.get("referencedDeclaration") == tid else l if r.get("referencedDeclaration") == tid else None
            if other is None:
                return None
            v = self.ev._flat(self.ev.rv(other))
            ks = [a[1] for a in v if a[0] == "a" and isinstance(a[1], str)]
            return ks[0] if len(ks) == 1 and len(v) == 1 else None

        for st in (fd.get("body") or {}).get("statements") or []:
            if st.get("nodeType") == "Return":
                e = st.get("expression")
                if e is not None and e.get("nodeType") == "Literal" and e.get("value") == "false":
                    break
                return None
            if st.get("nodeType") != "IfStatement" or st.get("falseBody"):
                return None
            k = key_of(st["condition"])
            if k is None:
                return None
            tb = st["trueBody"]
            inner = tb.get("statements") if tb.get("nodeType") == "Block" else [tb]
            for x in inner:
                if x.get("nodeType") == "Return":
                    ss = sels_of(x["expression"])
                elif x.get("nodeType") == "IfStatement" and not x.get("falseBody") and x["trueBody"] and (
                        (x["trueBody"].get("nodeType") == "Return" and tstr(x["trueBody"].get("expression")) == "bool"
                         and (x["trueBody"].get("expression") or {}).get("value") == "true")
                        or (x["trueBody"].get("nodeType") == "Block" and len(x["trueBody"]["statements"]) == 1
                            and x["trueBody"]["statements"][0].get("nodeType") == "Return"
                            and (x["trueBody"]["statements"][0].get("expression") or {}).get("value") == "true")):
                    ss = sels_of(x["condition"])
                else:
                    return None
                if ss is None:
                    return None
                pairs |= {(k, s_) for s_ in ss}
        else:
            return None
        return pairs

    def _lowcalls(self, st):
        out = []

        def w(n):
            if isinstance(n, dict):
                if n.get("nodeType") == "FunctionCall":
                    cal = n["expression"]
                    if cal.get("nodeType") == "FunctionCallOptions":
                        cal = cal["expression"]
                    if cal.get("nodeType") == "MemberAccess" and cal.get("memberName") in ("call", "delegatecall", "staticcall"):
                        out.append(n)
                for v in n.values():
                    w(v)
            elif isinstance(n, list):
                for v in n:
                    w(v)
        w(st)
        return out
