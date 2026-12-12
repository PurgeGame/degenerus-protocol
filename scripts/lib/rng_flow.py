#!/usr/bin/env python3
"""Whole-source randomness-flow analysis over SlithIR.

The analysis answers, for the deployed EIP-170 profile, which program points a VRF word (or a
value derived from it) selects with, which storage variables feed those selections, and which
externally callable entries can write those variables. It widens every flow it cannot follow precisely, except the
three documented cuts below, and reports every raw storage access or call target it cannot
resolve as UNRESOLVED instead of dropping it.

Stages (see docs/TESTING.md, "Randomness completeness gates"):

1. entries: every externally callable state-changing function of every deployed contract, with
   the caller class derived from the sender checks that dominate its effects;
2. sources: the coordinator callback's word parameter, found from the callback's coordinator check,
   plus every other entropy-like value (block fields, gasleft, msg.sender/tx.origin mixed into a hash);
3. taint: three levels (word, stored selection, quantity), context-insensitive parameter taint with
   per-position return summaries, variable-level storage taint, cross-contract and delegatecall
   binding, inline assembly with slot resolution, implicit flow through control dependence;
4. decisions: branch conditions, index or key operands and recipients that a tainted value reaches,
   with their identity inputs (the storage variables in the backward slice of the decision);
   tainted values that end only in an amount are AMOUNT decisions;
5. writers: per storage variable, the entries that can write it, through internal, delegate and
   cross-contract closure;
6. rows: (decision, identity input variable, writer entry) for player-reachable writers.

Precision limits. Each widens the result except the three marked (*), which are documented
cuts with their reason:

- locals are flow-insensitive per function (all definitions of a name merge); memory structs are
  field-sensitive only for fields written in the same function;
- callee parameter taint is the union over call sites; return values use per-position summaries
  (which parameters and storage reach each returned value);
- storage is variable-level: a write to any key or field marks the whole variable; a raw slot
  access covers every variable in its slot (from the layout goldens); an unresolved raw slot or
  call target is reported and fails the gates;
- memory in inline assembly is one cell per function;
- a call whose target is not a fixed protocol address binds to every deployed function with the
  same selector; a call to a contract outside the protocol returns a value that depends on its
  arguments and on that contract's state, which any account can move;
- forwarded calldata reaches only the callee with the entry's own selector; a dispatch helper
  (target and payload passed in) keeps each calling site's own targets;
- implicit flow: a value defined under a branch on the word depends on it, and a call made under
  such a branch passes word-dependent arguments; the callee's storage writes are not marked by the
  branch alone (*: otherwise the whole crank state is word-tainted and every branch is a decision);
- storage carries word taint only through variables that hold 64 or more bits of a word
  (the recorded words); a stored narrower selection is read back as a selection, one hop, and is
  not propagated further through storage (*: it is a decision input wherever it is read);
- an amount (an accumulation into the same variable, or a product or quotient of two live
  quantities) is recorded as an amount sink where it is stored and does not taint the variable
  (*: the owner rules amounts part of the game); a branch on such a quantity is an AMOUNT decision;
- a comparison of a value carrying 64 or more bits of a word with 0, 1 or 2 is a presence test
  (the outcome depends on the word with probability below 2^-62) and is not a decision.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import sys
import time
from collections import defaultdict, deque
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

try:  # Keccak for storage data areas (keccak256(slot)); pysha3 or pycryptodome.
    import sha3  # type: ignore

    def keccak(data: bytes) -> bytes:
        return sha3.keccak_256(data).digest()
except ImportError:  # pragma: no cover
    try:
        from Crypto.Hash import keccak as _k  # type: ignore

        def keccak(data: bytes) -> bytes:
            h = _k.new(digest_bits=256)
            h.update(data)
            return h.digest()
    except ImportError:
        from eth_hash.auto import keccak as _ek  # type: ignore

        def keccak(data: bytes) -> bytes:
            return _ek(data)


FACTS_VERSION = 1

# ----------------------------------------------------------------------------------------------
# Slither loading
# ----------------------------------------------------------------------------------------------


def load_slither(root: Path, out: Path):
    from slither.slither import Slither

    class _Slither(Slither):
        def _init_parsing_and_analyses(self, skip_analyze):
            # SlithIR and storage layouts are generated; the detectors' dependency closure is not
            # used here.
            self.skip_data_dependency = True
            super()._init_parsing_and_analyses(skip_analyze)

    errors = []

    class _H(logging.Handler):
        def __init__(self):
            super().__init__(logging.ERROR)

        def emit(self, record):
            errors.append(record.getMessage())

    h = _H()
    logging.getLogger().addHandler(h)
    try:
        sl = _Slither(str(root), compile_force_framework="foundry", ignore_compile=True,
                      foundry_out_directory=str(out), disallow_partial=True)
    finally:
        logging.getLogger().removeHandler(h)
    if errors:
        raise RuntimeError("Incomplete Slither analysis:\n" + "\n".join(errors))
    return sl


# ----------------------------------------------------------------------------------------------
# Model
# ----------------------------------------------------------------------------------------------

from slither.core.cfg.node import NodeType  # noqa: E402
from slither.core.declarations import (Contract, Function, Modifier, SolidityFunction,  # noqa: E402
                                       SolidityVariable, SolidityVariableComposed)
from slither.core.declarations.function_contract import FunctionContract  # noqa: E402
from slither.core.variables.local_variable import LocalVariable  # noqa: E402
from slither.core.variables.state_variable import StateVariable  # noqa: E402
from slither.slithir.operations import (Assignment, Binary, BinaryType, Condition, Delete,  # noqa: E402
                                        EventCall, HighLevelCall, Index, InternalCall,
                                        InternalDynamicCall, LibraryCall, LowLevelCall, Member,
                                        NewContract, Return, Send, SolidityCall, Transfer,
                                        TypeConversion, Unpack, InitArray, NewArray, NewStructure,
                                        Unary)
from slither.slithir.variables import (Constant, ReferenceVariable, TemporaryVariable,  # noqa: E402
                                       TupleVariable)

ENTROPY_SV = {"block.prevrandao", "block.difficulty", "block.timestamp", "block.number",
              "block.coinbase", "block.basefee", "block.blobbasefee", "tx.gasprice"}
SENDER_SV = {"msg.sender", "tx.origin"}
HASH_FUNCS = ("keccak256(", "sha256(", "ripemd160(")
REQUIRE_FUNCS = ("require(", "assert(")
YUL_CALLS = {"call", "delegatecall", "staticcall", "callcode"}


def id_key(atom):
    return (atom[1], atom[2])


def rel(path: str) -> str:
    """Path relative to the analysed tree, without following symlinks (a scratch tree links
    lib/ and node_modules/ to the working tree's)."""
    for p in (Path(path), Path(path).resolve()):
        try:
            return str(p.relative_to(ROOT))
        except ValueError:
            continue
    return path


class Site:
    """A program point: function key, source line, short expression text."""

    __slots__ = ("fkey", "file", "line", "text", "decl")

    def __init__(self, fi, node):
        sm = node.source_mapping
        self.fkey = fi.key
        self.file = rel(sm.filename.absolute)
        self.line = sm.lines[0] if sm.lines else 0
        text = " ".join(str(node.expression or node.type).split())
        # Yul switch temporaries carry source offsets; drop them so ids survive unrelated edits.
        self.text = re.sub(r"switch_expr_\d+_\d+_\d+", "switch_expr", text)[:160]
        self.decl = fi.decl

    def as_dict(self):
        return {"function": self.decl, "file": self.file, "line": self.line, "text": self.text}


class FInfo:
    def __init__(self, f, fid, key, contract, domain):
        self.f = f
        self.fid = fid
        self.key = key
        cd = getattr(f, "contract_declarer", None) or f.contract
        self.decl = f"{cd.name}.{f.full_name}"
        self.contract = contract
        self.domain = domain
        self.params = []
        self.nret = 0
        self.deps = defaultdict(set)   # dst value id -> src value ids
        self.calls = []                # CallSite
        self.conds = []                # (node, value id, op)  branch / require conditions
        self.writes = []               # (svid set, value ids, node, key ids, op)
        self.reads = []                # (svid, node, key ids, op)
        self.ctrl = {}                 # node -> set(cond value ids) (filled later)
        self.nodes = []
        self.sources = []              # (kind, value id, node)
        self.slot_ops = []             # (kind 'sload'/'sstore', op, node)
        self.yul_nodes = set()


class CallSite:

    def __init__(self, fi, node, op, kind):
        self.fi = fi
        self.node = node
        self.op = op
        self.kind = kind          # internal | library | high | delegate | lowcall | send | external
        self.callees = []         # list of (FInfo, bind) bind: list of arg value-id sets per param
        self.args = []            # list of value-id sets, positional
        self.lvals = []           # value ids receiving the results (positional; -1 = whole)
        self.target_vids = set()  # value ids of the destination expression
        self.value_vid = set()
        self.recipient = False
        self.unresolved = None
        self.external = False
        self.sig = None
        self.idx = 0
        self.bindings = []        # (callee FInfo, param index, caller IR variable or None)
        self.xbindings = []       # (callee FInfo, param index, FInfo holding the encode, IR variable)
        self.getters = []         # storage value ids read by a public getter call
        self.static_callees = []
        self.msgdata_sig = {}
        self.ctx_dep = False
        self.split_noted = False
        self.ext_label = None


class Flow:
    """The whole-program model and analysis."""

    def __init__(self, sl, root: Path = ROOT, profile: str = "eip170"):
        global ROOT
        ROOT = Path(root).resolve()      # sites are reported relative to the analysed tree
        self.sl = sl
        self.root = root
        self.errors = []
        self.unresolved = []         # raw slot accesses or calls that could not be resolved
        self.V = {}                  # value key tuple -> id
        self.Vk = []                 # id -> key tuple
        self._load_deployments(profile)
        self._load_layouts()
        self.finfo = {}              # function object id -> FInfo
        self.flist = []
        self.callers = defaultdict(list)   # callee fid -> [CallSite]
        self.notes = []
        self._guard_memo = {}
        self.ctx_callees = {}
        self.helper_sites = defaultdict(list)
        self.mode = {"local_ctrl": True, "ctx_ctrl": True}
        self.enc_ops = {}                  # (fid, id(op)) -> abi.encode* operation
        self.param_binds = defaultdict(set)  # (fid, param index) -> [(caller FInfo, IR variable)]

    # -- value ids ----------------------------------------------------------------------------
    def vid(self, key):
        v = self.V.get(key)
        if v is None:
            v = len(self.Vk)
            self.V[key] = v
            self.Vk.append(key)
        return v

    # -- deployments --------------------------------------------------------------------------
    def _load_deployments(self, profile):
        data = json.loads((self.root / "deployments" / f"{profile}.json").read_text())
        byname = defaultdict(list)
        for c in self.sl.contracts:
            path = rel(c.source_mapping.filename.absolute)
            if path.startswith("contracts/") and not path.startswith(("contracts/mocks/", "contracts/test/")):
                byname[c.name].append(c)
        self.cbyname = {n: cs[0] for n, cs in byname.items()}
        self.key2c = {}
        self.alias2key = {}
        for d in data["deployments"]:
            c = self.cbyname.get(d["contract"])
            if c is None:
                self.errors.append(f"deployment {d['key']}: contract {d['contract']} not in the build")
                continue
            self.key2c[d["key"]] = c
            for a in d.get("aliases", [d["key"]]):
                self.alias2key[a] = d["key"]
        self.c2key = {c.name: k for k, c in self.key2c.items()}
        # ContractAddresses constants that are not deployment aliases (CREATOR, OWNER, tokens...)
        ca = self.cbyname.get("ContractAddresses")
        self.ca_names = {v.name for v in ca.state_variables} if ca else set()

    def _load_layouts(self):
        self.layouts = {}
        gdir = self.root / "scripts" / "layout" / "golden"
        for p in gdir.glob("*.json"):
            self.layouts[p.stem] = json.loads(p.read_text())

    # -- constants ----------------------------------------------------------------------------
    def addr_const(self, var):
        """ContractAddresses key named by a constant/immutable address variable, or None."""
        if isinstance(var, StateVariable):
            if var.contract is not None and var.contract.name == "ContractAddresses":
                return self.alias2key.get(var.name, "CA:" + var.name)
            if (var.is_constant or var.is_immutable) and var.expression is not None:
                m = re.findall(r"ContractAddresses\.(\w+)", str(var.expression))
                if len(m) == 1:
                    return self.alias2key.get(m[0], "CA:" + m[0])
                if re.search(r"\baddress\(this\)", str(var.expression)):
                    return "SELF"
        if isinstance(var, SolidityVariable) and var.name == "this":
            return "SELF"
        return None

    def const_value(self, var):
        if isinstance(var, Constant):
            v = var.value
            if isinstance(v, bool):
                return int(v)
            if isinstance(v, int):
                return v
            try:
                return int(str(v), 0)
            except (TypeError, ValueError):
                return None
        if isinstance(var, StateVariable) and var.is_constant and var.expression is not None:
            try:
                return int(str(var.expression).replace("_", ""), 0)
            except ValueError:
                pass
            text = str(var.expression)
            m = re.fullmatch(r'bytes32\("([^"]*)"\)', text)
            if m:
                return int.from_bytes(m[1].encode().ljust(32, b"\0"), "big")
            m = re.fullmatch(r"(?:uint256|bytes32)\(keccak256\(bytes\)\(abi\.encode\(\)?\(?(\w+)\)\)\)", text)
            if m:
                inner = var.contract.get_state_variable_from_name(m[1]) if var.contract else None
                n = self.const_value(inner) if inner is not None else None
                if n is not None:
                    return int.from_bytes(keccak(n.to_bytes(32, "big")), "big")
            try:
                from slither.visitors.expression.constants_folding import ConstantFolding
                r = ConstantFolding(var.expression, var.type).result()
                v = r.value
                if isinstance(v, bool):
                    return int(v)
                return int(v) if isinstance(v, int) else int(str(v), 0)
            except Exception:  # noqa: BLE001  (unfoldable constant)
                return None
        return None

    # -- domains ------------------------------------------------------------------------------
    def domain_of(self, contract):
        """Storage domain: contracts sharing a storage base through delegatecall share a domain."""
        if contract is None:
            return None
        if contract.is_library:
            return None
        names = {c.name for c in contract.inheritance} | {contract.name}
        if "DegenerusGameStorage" in names:
            return "GAME"
        if "CrapsBattleStorage" in names:
            return "CRAPS"
        return self.c2key.get(contract.name, contract.name)

    # -- functions ----------------------------------------------------------------------------
    def fi_of(self, f, contract=None):
        fi = self.finfo.get(id(f))
        if fi is not None:
            return fi
        contract = contract or getattr(f, "contract", None)
        key = f"{contract.name}.{f.full_name}" if contract is not None else f.full_name
        fi = FInfo(f, len(self.flist), key, contract, self.domain_of(contract))
        self.finfo[id(f)] = fi
        self.flist.append(fi)
        self._pending.append(fi)
        return fi

    def build(self):
        self._pending = []
        for key, c in self.key2c.items():
            for f in list(c.functions) + list(c.modifiers):
                self.fi_of(f, c)
        while self._pending:
            self._walk(self._pending.pop())
        self._resolve_calls()

    # -- IR walk ------------------------------------------------------------------------------
    def svid(self, domain, var):
        return self.vid(("S", domain, var.name))

    def val(self, fi, v):
        """Value id for an IR operand, or None for constants and code references."""
        if v is None or isinstance(v, Constant):
            return None
        if isinstance(v, StateVariable):
            if v.is_constant or v.is_immutable:
                return None
            if fi.domain is None:
                return None  # a library has no storage of its own
            return self.svid(fi.domain, v)
        if isinstance(v, SolidityVariable):
            if v.name == "msg.data":
                return self.vid(("L", fi.fid, "#calldata"))
            if v.name in ("this", "now"):
                return None if v.name == "this" else self.vid(("SV", "block.timestamp"))
            return self.vid(("SV", v.name))
        if isinstance(v, (Function, Contract)):
            return None
        name = getattr(v, "name", None)
        if not name:
            name = self._unnamed(fi, v)
            if not name:
                return None
        return self.vid(("L", fi.fid, name))

    @staticmethod
    def _unnamed(fi, v):
        """Stable names for unnamed parameters and returns (`#p0`, `#r1`)."""
        for i, p in enumerate(fi.f.parameters):
            if p is v:
                return f"#p{i}"
        for i, r in enumerate(fi.f.returns):
            if r is v:
                return f"#r{i}"
        return None

    def ret_vid(self, fi, i="all"):
        return self.vid(("R", fi.fid, i))

    def nret(self, fi):
        return max(1, len(fi.f.returns))

    def _asm_ranges(self, f):
        out = []
        for n in f.nodes:
            if n.type == NodeType.ASSEMBLY:
                sm = n.source_mapping
                out.append((sm.start, sm.start + sm.length))
        return out

    def _walk(self, fi):
        f = fi.f
        fi.params = [p.name or f"#p{i}" for i, p in enumerate(f.parameters)]
        fi.nodes = list(f.nodes)
        ranges = self._asm_ranges(f)
        for n in fi.nodes:
            st = n.source_mapping.start
            if n.type not in (NodeType.ASSEMBLY, NodeType.ENDASSEMBLY) and any(a <= st < b for a, b in ranges):
                fi.yul_nodes.add(n)
        fi.defs = defaultdict(list)       # local name -> defining ops
        fi.mem = []                       # values stored to memory in assembly
        fi.index_ops = []
        fi.refinfo = {}
        fi.solcalls = []
        fi.returns_ops = []
        fi.raw_reads = []
        fi.fieldinfo = {}
        fi.elemdefs = defaultdict(list)   # memory local -> [(field, element-write op)]
        fi.whole = {}                     # memory struct value id -> its all-fields value id
        fi.member_ops = []
        cd = self.vid(("L", fi.fid, "#calldata"))
        for p in f.parameters:
            fi.deps[cd].add(self.val(fi, p))
        # return variables named in the signature also flow out
        for i, r in enumerate(f.returns):
            if r.name:
                fi.deps[self.ret_vid(fi, i)].add(self.val(fi, r))
        for n in fi.nodes:
            for op in n.irs:
                self._op(fi, n, op)
        # Positions returned by assembly `return` are unknown: every position takes them.
        for i in range(self.nret(fi)):
            fi.deps[self.ret_vid(fi, i)].add(self.ret_vid(fi))
        self._field_split(fi)

    def _field_split(self, fi):
        """Memory structs written field by field: a field read sees its own field's writes and
        the struct value it started from; any other use sees every field."""
        fields = defaultdict(set)
        for name, lst in fi.elemdefs.items():
            for fld, _ in lst:
                if fld:
                    fields[name].add(fld)
        if not fields:
            return
        member_refs = {}
        for node, op in fi.member_ops:
            base = getattr(op.variable_left, "name", None)
            if base in fields:
                ref = self.val(fi, op.lvalue)
                member_refs[ref] = (base, str(op.variable_right))
        whole = fi.whole
        for name, fl in fields.items():
            vX = self.vid(("L", fi.fid, name))
            vall = self.vid(("L", fi.fid, name + "#all"))
            whole[vX] = vall
            fi.deps[vall] |= {vX} | {self.vid(("L", fi.fid, f"{name}.{f}")) for f in fl}
        for dst, srcs in list(fi.deps.items()):
            if dst in member_refs:
                base, fld = member_refs[dst]
                fv = self.vid(("L", fi.fid, f"{base}.{fld}"))
                if fld in fields[base]:
                    srcs.add(fv)
                continue
            if dst in whole.values():
                continue
            hit = srcs & whole.keys()
            for vX in hit:
                srcs.discard(vX)
                srcs.add(whole[vX])
        for cs in fi.calls:
            for a in cs.args:
                for vX in list(a & whole.keys()):
                    a.discard(vX)
                    a.add(whole[vX])

    def _op(self, fi, node, op):
        lv = getattr(op, "lvalue", None)
        if lv is not None and getattr(lv, "name", None):
            fi.defs[lv.name].append(op)
        if isinstance(op, Condition):
            fi.conds.append((node, self.val(fi, op.value), op, "branch"))
            return
        if isinstance(op, Return):
            fi.returns_ops.append(op)
            vals = list(op.values)
            if len(vals) == 1 and isinstance(vals[0], TupleVariable) and self.nret(fi) > 1:
                for i in range(self.nret(fi)):
                    fi.deps[self.ret_vid(fi, i)].add(self.vid(("T", fi.fid, vals[0].name, i)))
                return
            for i, v in enumerate(vals):
                x = self.val(fi, v)
                if x is not None:
                    fi.deps[self.ret_vid(fi, i)].add(x)
            return
        if isinstance(op, Unpack):
            x = self.val(fi, op.lvalue)
            if x is not None:
                fi.deps[x].add(self.vid(("T", fi.fid, op.tuple.name, op.index)))
            return
        if isinstance(op, (InternalCall, LibraryCall, HighLevelCall, LowLevelCall, InternalDynamicCall,
                           Send, Transfer, NewContract)):
            self._call(fi, node, op)
            return
        if isinstance(op, SolidityCall):
            self._solcall(fi, node, op)
            return
        if isinstance(op, EventCall):
            return
        srcs = {self.val(fi, r) for r in op.read} - {None}
        if isinstance(op, Index):
            fi.refinfo[op.lvalue.name] = (op.variable_left, op.variable_right)
            fi.index_ops.append((node, op))
            fi.deps[self.val(fi, op.lvalue)] |= srcs
            return
        if isinstance(op, Member):
            fi.refinfo[op.lvalue.name] = (op.variable_left, None)
            fi.fieldinfo[op.lvalue.name] = str(op.variable_right)
            fi.member_ops.append((node, op))
            fi.deps[self.val(fi, op.lvalue)] |= srcs
            return
        if isinstance(op, Delete):
            self._assign(fi, node, op, op.lvalue, set())
            return
        if lv is not None:
            self._assign(fi, node, op, lv, srcs)

    def _assign(self, fi, node, op, lv, srcs):
        x = self.val(fi, lv)
        if isinstance(lv, StateVariable):
            if x is not None:
                fi.writes.append(("var", lv, srcs, set(), node, op))
            return
        if x is not None:
            fi.deps[x] |= srcs
        if isinstance(lv, ReferenceVariable):
            origin = lv.points_to_origin
            keys = set()
            cur = lv
            seen = set()
            field = None
            while isinstance(cur, ReferenceVariable) and cur.name not in seen:
                seen.add(cur.name)
                base, key = fi.refinfo.get(cur.name, (cur.points_to, None))
                k = self.val(fi, key)
                if k is not None:
                    keys.add(k)
                field = fi.fieldinfo.get(cur.name, field)
                cur = base
            if origin is None:
                origin = cur
            if isinstance(origin, StateVariable):
                if not (origin.is_constant or origin.is_immutable) and fi.domain is not None:
                    fi.writes.append(("var", origin, srcs, keys, node, op))
            elif origin is not None and getattr(origin, "name", None):
                loc = getattr(origin, "location", None)
                if loc == "storage" or self._is_storage_ref(origin) or self._ptr_temp(fi, origin):
                    fi.writes.append(("ptr", origin, srcs, keys, node, op, field))
                else:
                    tgt = self.vid(("L", fi.fid, f"{origin.name}.{field}")) if field else self.val(fi, origin)
                    fi.deps[tgt] |= srcs | keys
                    fi.elemdefs[origin.name].append((field, op))
        elif isinstance(lv, LocalVariable) and getattr(lv, "location", None) == "storage" and node in fi.yul_nodes:
            # `p.slot := expr` re-points a storage pointer; resolved by slot evaluation
            pass

    @staticmethod
    def _is_storage_ref(v):
        t = getattr(v, "type", None)
        return getattr(v, "location", None) == "storage" or "storage" in str(getattr(v, "_location", ""))

    def _call(self, fi, node, op):
        kind = {InternalCall: "internal", LibraryCall: "library", HighLevelCall: "high",
                LowLevelCall: "low", InternalDynamicCall: "dynamic", Send: "send", Transfer: "send",
                NewContract: "new"}[type(op)]
        cs = CallSite(fi, node, op, kind)
        cs.idx = len(fi.calls)
        args = list(getattr(op, "arguments", None) or [])
        cs.args = [{self.val(fi, a)} - {None} for a in args]
        lv = getattr(op, "lvalue", None)
        if lv is not None:
            x = self.val(fi, lv)
            if x is not None:
                if isinstance(lv, TupleVariable):
                    # one value per returned position; the whole tuple also carries them all
                    n = 8
                    g = getattr(op, "function", None)
                    if isinstance(g, Function):
                        n = max(1, len(g.returns))
                    cs.lvals = [self.vid(("T", fi.fid, lv.name, i)) for i in range(n)]
                    for t in cs.lvals:
                        fi.deps[x].add(t)
                else:
                    cs.lvals = [x]
        dest = getattr(op, "destination", None)
        if dest is not None and kind in ("high", "low", "send"):
            d = self.val(fi, dest)
            if d is not None:
                cs.target_vids.add(d)
        cv = getattr(op, "call_value", None)
        if cv is not None:
            x = self.val(fi, cv)
            if x is not None:
                cs.value_vid.add(x)
        if kind in ("internal", "library"):
            g = op.function
            if isinstance(g, Function):
                gi = self.fi_of(g, g.contract if isinstance(g, FunctionContract) else None)
                cs.static_callees = [gi]
        fi.calls.append(cs)
        # The call's result bytes / tuple also carries the return data of every call in fi.
        for t in cs.lvals:
            fi.deps[self.vid(("L", fi.fid, "#retdata"))].add(t)

    def _solcall(self, fi, node, op):
        name = op.function.name
        args = list(op.arguments)
        av = [self.val(fi, a) for a in args]
        srcs = {a for a in av if a is not None}
        lv = op.lvalue
        lvx = self.val(fi, lv) if lv is not None else None
        fi.solcalls.append((node, op))
        mem = self.vid(("L", fi.fid, "#mem"))
        base = name.split("(")[0]
        if name.startswith(REQUIRE_FUNCS):
            if av and av[0] is not None:
                fi.conds.append((node, av[0], op, "require"))
            return
        if base.startswith("revert"):
            return
        if base == "sload":
            fi.slot_ops.append(("sload", op, node))
            if lvx is not None:
                fi.deps[lvx] |= srcs
            return
        if base == "sstore":
            fi.slot_ops.append(("sstore", op, node))
            return
        if base in ("mstore", "mstore8"):
            fi.deps[mem] |= srcs
            fi.mem.append(args[1] if len(args) > 1 else None)
            return
        if base in ("mload", "keccak256") and node in fi.yul_nodes:
            if lvx is not None:
                fi.deps[lvx] |= srcs | {mem}
            return
        if base == "calldataload":
            if lvx is not None:
                fi.deps[lvx] |= srcs | {self.vid(("L", fi.fid, "#calldata"))}
            return
        if base == "calldatacopy":
            fi.deps[mem] |= srcs | {self.vid(("L", fi.fid, "#calldata"))}
            return
        if base == "returndatacopy":
            fi.deps[mem] |= srcs | {self.vid(("L", fi.fid, "#retdata"))}
            return
        if base in ("returndatasize", "returndataload"):
            if lvx is not None:
                fi.deps[lvx] |= srcs | {self.vid(("L", fi.fid, "#retdata"))}
            return
        if base == "return" and node in fi.yul_nodes:
            fi.deps[self.ret_vid(fi)] |= srcs | {mem}
            return
        if base in YUL_CALLS and node in fi.yul_nodes:
            cs = CallSite(fi, node, op, "yul-" + base)
            cs.idx = len(fi.calls)
            tgt = av[1] if len(av) > 1 else None
            if tgt is not None:
                cs.target_vids.add(tgt)
            cs.args = [{mem}]
            out = self.vid(("T", fi.fid, f"#yulret{cs.idx}", 0))
            cs.lvals = [out]
            # The callee's return data is written to memory and to the return-data buffer;
            # the success flag depends on the call too.
            fi.deps[mem].add(out)
            fi.deps[self.vid(("L", fi.fid, "#retdata"))].add(out)
            if lvx is not None:
                fi.deps[lvx].add(out)
            fi.calls.append(cs)
            return
        if base in ("balance", "selfbalance", "this.balance"):
            if lvx is not None:
                fi.deps[lvx] |= srcs | {self.vid(("S", fi.domain or "EXT", "#balance"))}
            return
        if base in ("gasleft", "blockhash", "blobhash", "gas", "timestamp", "number", "prevrandao",
                    "difficulty", "coinbase", "origin", "caller", "basefee"):
            k = {"gas": "gasleft", "timestamp": "block.timestamp", "number": "block.number",
                 "prevrandao": "block.prevrandao", "difficulty": "block.prevrandao",
                 "coinbase": "block.coinbase", "origin": "tx.origin", "caller": "msg.sender",
                 "basefee": "block.basefee"}.get(base, base)
            sv = self.vid(("SV", k))
            if lvx is not None:
                fi.deps[lvx] |= srcs | {sv}
            return
        if lvx is not None:
            fi.deps[lvx] |= srcs

    # -- symbolic evaluation (addresses, selectors, storage slots) -----------------------------
    def sym(self, fi, v, depth=0, seen=None):
        """Atoms a value may denote, in fi's context: ('var', svid), ('lit', n), ('param', i),
        ('addr', key), ('enc', fid, op), ('msgdata',), ('derived', atom), ('off',), ('val',),
        ('unk', why)."""
        if v is None:
            return frozenset({("unk", "none")})
        if isinstance(v, Constant):
            n = self.const_value(v)
            return frozenset({("lit", n)}) if n is not None else frozenset({("unk", "const")})
        if isinstance(v, StateVariable):
            k = self.addr_const(v)
            if k == "SELF":
                k = self._self_key(fi) or "SELF"
            if k is not None:
                return frozenset({("addr", k)})
            if v.is_constant:
                n = self.const_value(v)
                return frozenset({("lit", n)}) if n is not None else frozenset({("unk", "const:" + v.name)})
            if v.is_immutable:
                return frozenset({("unk", "immutable:" + v.name)})
            if fi.domain is None:
                return frozenset({("unk", "library-state")})
            return frozenset({("var", self.svid(fi.domain, v))})
        if isinstance(v, SolidityVariable):
            if v.name == "msg.data":
                return frozenset({("msgdata", fi.fid)})
            if v.name == "this":
                return frozenset({("addr", self._self_key(fi) or "SELF")})
            return frozenset({("unk", v.name)})
        if isinstance(v, Contract):
            return frozenset({("contract", v.name)})
        if isinstance(v, Function):
            return frozenset({("unk", "function")})
        name = getattr(v, "name", None) or self._unnamed(fi, v)
        if seen is None:
            seen = set()
        key = (fi.fid, name)
        if key in seen or depth > 40:
            return frozenset()
        seen = seen | {key}
        if name in fi.params and not fi.defs.get(name):
            return frozenset({("param", fi.params.index(name))})
        defs = list(fi.defs.get(name, [])) + [w for _, w in fi.elemdefs.get(name, [])]
        if not defs:
            if name in fi.params:
                return frozenset({("param", fi.params.index(name))})
            if isinstance(v, LocalVariable) and v.expression is None:
                return frozenset({("lit", 0)})
            return frozenset({("unk", "nodef:" + str(name))})
        out = set()
        for op in defs:
            out |= self._sym_op(fi, op, v, depth + 1, seen)
        if name in fi.params:
            out.add(("param", fi.params.index(name)))
        return frozenset(out)

    def _sym_op(self, fi, op, v, depth, seen):
        S = self.sym
        if isinstance(op, Assignment):
            return S(fi, op.rvalue, depth, seen)
        if isinstance(op, TypeConversion):
            return S(fi, op.variable, depth, seen)
        if isinstance(op, Member):
            left = op.variable_left
            if isinstance(left, Contract) and left.name == "ContractAddresses":
                nm = str(op.variable_right)
                return frozenset({("addr", self.alias2key.get(nm, "CA:" + nm))})
            lname = getattr(left, "name", None)
            if (not isinstance(left, Contract) and lname in fi.params and not fi.defs.get(lname)
                    and lname not in fi.elemdefs and getattr(left, "location", None) != "storage"):
                return frozenset({("pfield", fi.params.index(lname), str(op.variable_right))})
            if not isinstance(left, Contract) and lname in fi.elemdefs:
                fld = str(op.variable_right)
                out = set()
                for f2, wop in fi.elemdefs[left.name]:
                    if f2 is None or f2 == fld:
                        out |= S(fi, wop.rvalue, depth, seen) if isinstance(wop, Assignment) else {("unk", "elem")}
                for dop in fi.defs.get(left.name, []):
                    out |= self._sym_op(fi, dop, left, depth, seen)
                if lname in fi.params:
                    out.add(("pfield", fi.params.index(lname), fld))
                return frozenset(out)
            if isinstance(left, Contract):
                cv = left.get_state_variable_from_name(str(op.variable_right))
                if cv is not None and cv.is_constant:
                    n = self.const_value(cv)
                    if n is not None:
                        return frozenset({("lit", n)})
                return frozenset({("unk", "member:" + left.name)})
            inner = S(fi, left, depth, seen)
            fld = str(op.variable_right)
            return frozenset(("nsfield", a[1], fld) if a[0] == "lit" and a[1] >= (1 << 64) else a for a in inner)
        if isinstance(op, Index):
            return S(fi, op.variable_left, depth, seen)
        if isinstance(op, Binary):
            a = S(fi, op.variable_left, depth, seen)
            b = S(fi, op.variable_right, depth, seen)
            if op.type in (BinaryType.ADDITION, BinaryType.SUBTRACTION, BinaryType.OR, BinaryType.CARET):
                based = {x for x in a | b if x[0] in ("var", "derived")}
                if op.type == BinaryType.ADDITION:
                    based |= {x for x in a | b if x[0] == "lit" and (1 << 64) <= x[1] < (1 << 256) - (1 << 128)}
                if based:
                    return frozenset(based)   # base slot (or hashed base) plus an offset
                nonlit = {x for x in a | b if x[0] not in ("lit", "off", "val")}
                if nonlit:
                    return frozenset(nonlit)
                la = [x[1] for x in a if x[0] == "lit"]
                lb = [x[1] for x in b if x[0] == "lit"]
                if len(la) == 1 and len(lb) == 1 and op.type == BinaryType.ADDITION:
                    return frozenset({("lit", la[0] + lb[0]), ("lit", la[0]), ("lit", lb[0])})
                return frozenset({x for x in a | b if x[0] == "lit"} or {("off",)})
            return frozenset({("off",)})
        if isinstance(op, Unpack):
            return S(fi, op.tuple, depth, seen)
        if isinstance(op, InitArray):
            out = set()
            for x in op.init_values:
                out |= S(fi, x, depth, seen)
            return frozenset(out)
        if isinstance(op, (InternalCall, LibraryCall)) and isinstance(op.function, Function):
            g = self.fi_of(op.function, op.function.contract if isinstance(op.function, FunctionContract) else None)
            if not hasattr(g, "defs"):
                self._walk_now(g)
            out = set()
            for rop in g.returns_ops:
                for rv in rop.values:
                    for at in S(g, rv, depth, seen):
                        if at[0] == "param":
                            i = at[1]
                            if i < len(op.arguments):
                                out |= S(fi, op.arguments[i], depth, seen)
                        else:
                            out.add(at)
            for r in g.f.returns:
                if r.name:
                    for at in S(g, r, depth, seen):
                        if at[0] == "param" and at[1] < len(op.arguments):
                            out |= S(fi, op.arguments[at[1]], depth, seen)
                        elif at[0] != "param":
                            out.add(at)
            return frozenset(out)
        if isinstance(op, SolidityCall):
            base = op.function.name.split("(")[0]
            if base in ("abi.encodeWithSelector", "abi.encodeCall", "abi.encodeWithSignature",
                        "abi.encodePacked", "abi.encode"):
                self.enc_ops[(fi.fid, id(op))] = op
                return frozenset({("enc", fi.fid, id(op))})
            if base == "keccak256":
                inner = set()
                if len(op.arguments) == 2:
                    for mv in fi.mem:
                        inner |= S(fi, mv, depth, seen)
                else:
                    for at in S(fi, op.arguments[0], depth, seen):
                        if at[0] == "enc":
                            for a in self.enc_ops[id_key(at)].arguments:
                                inner |= S(fi, a, depth, seen)
                slotish = {x for x in inner if x[0] in ("var", "derived")}
                if not slotish:
                    slotish = {x for x in inner if x[0] == "lit"}
                if not slotish:
                    slotish = {x for x in inner if x[0] == "param"}
                if not slotish:
                    return frozenset({("unk", "hash-of-memory")})
                return frozenset({("derived", x) for x in slotish})
            if base == "mload":
                out = set()
                for mv in fi.mem:
                    out |= S(fi, mv, depth, seen)
                return frozenset(out or {("unk", "mload")})
            if base == "sload":
                return frozenset({("val",)})
            if base == "calldataload":
                # A word of the calldata: what the callers passed for the calldata parameters.
                out = {a for a in S(fi, op.arguments[0], depth, seen) if a[0] == "param"}
                return frozenset(out or {("unk", "calldataload")})
            return frozenset({("unk", "solcall:" + base)})
        if isinstance(op, NewArray):
            return frozenset()
        if isinstance(op, NewStructure):
            out = set()
            for x in op.arguments:
                out |= S(fi, x, depth, seen)
            return frozenset(out)
        if isinstance(op, (HighLevelCall, LowLevelCall)):
            return frozenset({("unk", "callret")})
        return frozenset({("unk", type(op).__name__)})

    def sym_field(self, fi, var, fld):
        """Atoms of field `fld` of a memory struct value."""
        name = getattr(var, "name", None)
        if name in fi.elemdefs or (name in fi.params and not fi.defs.get(name)):
            if name in fi.params and name not in fi.elemdefs and not fi.defs.get(name):
                return frozenset({("pfield", fi.params.index(name), fld)})
            out = set()
            for f2, wop in fi.elemdefs.get(name, []):
                if f2 is None or f2 == fld:
                    out |= self.sym(fi, wop.rvalue) if isinstance(wop, Assignment) else {("unk", "elem")}
            for dop in fi.defs.get(name, []):
                out |= self._sym_op(fi, dop, var, 1, set())
            if name in fi.params:
                out.add(("pfield", fi.params.index(name), fld))
            return frozenset(out)
        return self.sym(fi, var)

    def resolve(self, fi, v, depth=0, seen=None):
        """sym() with parameters expanded through every caller."""
        return self.expand(fi, self.sym(fi, v), depth, seen if seen is not None else set())

    def expand(self, fi, atoms, depth, seen):
        out = set()
        for at in atoms:
            if at[0] == "derived" and at[1][0] in ("param", "pfield"):
                for x in self.expand(fi, {at[1]}, depth, seen):
                    out.add(("derived", x))
            elif at[0] == "param":
                out |= self._expand_param(fi, at[1], depth, seen)
            elif at[0] == "pfield":
                key = (fi.fid, at[1], at[2])
                if key in seen or depth > 12:
                    continue
                seen.add(key)
                binds = self.param_binds.get((fi.fid, at[1]), [])
                if not binds:
                    out.add(("unk", f"param {at[1]} of {fi.decl} has no in-protocol caller"))
                for (cfi, var) in binds:
                    if var is None:
                        out.add(("unk", f"param {at[1]} of {fi.decl} bound to opaque data"))
                    else:
                        out |= self.expand(cfi, self.sym_field(cfi, var, at[2]), depth + 1, seen)
            else:
                out.add(at)
        return out

    def _expand_param(self, fi, i, depth, seen):
        out = set()
        key = (fi.fid, i, "d")
        if key in seen or depth > 12:
            return out
        seen.add(key)
        for (cfi, var) in self.param_binds.get((fi.fid, i), []):
            if var is None:
                out.add(("unk", f"param {i} of {fi.decl} bound to opaque data"))
            else:
                out |= self.resolve(cfi, var, depth + 1, seen)
        if not self.param_binds.get((fi.fid, i)):
            out.add(("unk", f"param {i} of {fi.decl} has no in-protocol caller"))
        return out

    def _walk_now(self, g):
        if g in self._pending:
            self._pending.remove(g)
        self._walk(g)

    # -- call resolution ----------------------------------------------------------------------
    @staticmethod
    def selector(sig: str) -> int:
        return int.from_bytes(keccak(sig.encode())[:4], "big")

    def _entry_points(self, c):
        return [f for f in c.functions_entry_points if not f.is_shadowed or f.is_fallback or f.is_receive]

    def _index_selectors(self):
        self.sel_index = defaultdict(list)    # selector -> [(key, Function)]
        self.key_sel = {}                     # (key, selector) -> Function
        for key, c in self.key2c.items():
            for f in self._entry_points(c):
                if f.is_fallback or f.is_receive or f.is_constructor:
                    continue
                for sig in self._sigs(f):
                    s = self.selector(sig)
                    self.sel_index[s].append((key, f))
                    self.key_sel[(key, s)] = f
            for v in c.state_variables:
                if v.visibility == "public":
                    s = self.selector(v.solidity_signature)
                    self.sel_index[s].append((key, v))
                    self.key_sel[(key, s)] = v

    @staticmethod
    def _sigs(f):
        """The ABI signature, plus the form SlithIR uses for `.selector` constants of functions
        with enum or struct parameters (type names instead of ABI types)."""
        out = {f.solidity_signature}
        out.add(f"{f.name}({','.join(str(p.type) for p in f.parameters)})")
        return out

    def _self_key(self, fi):
        if fi.domain in ("GAME", "CRAPS"):
            return fi.domain
        if fi.contract is None:
            return None
        return self.c2key.get(fi.contract.name)

    def _internal_graph(self):
        self.int_callers = defaultdict(set)
        self.int_sites = defaultdict(list)
        for fi in self.flist:
            for cs in fi.calls:
                if cs.kind in ("internal", "library"):
                    for g in cs.static_callees:
                        self.int_callers[g.fid].add(fi.fid)
                        self.int_sites[g.fid].append(cs)

    def entry_ancestors(self, fi):
        """External or public functions that reach fi through internal calls only (msg.data owners)."""
        out, stack, seen = set(), [fi.fid], set()
        while stack:
            x = stack.pop()
            if x in seen:
                continue
            seen.add(x)
            g = self.flist[x]
            if g.f.visibility in ("external", "public") and not isinstance(g.f, Modifier):
                out.add(x)
                continue
            stack.extend(self.int_callers.get(x, ()))
        return out

    def _bind(self, cs, gi, argvars):
        """Record callee gi at call site cs with positional argument IR variables (None = opaque)."""
        cs.callees.append(gi)
        for i in range(len(gi.f.parameters)):
            var = argvars[i] if i < len(argvars) else None
            self.param_binds[(gi.fid, i)].add((cs.fi, var))
            cs.bindings.append((gi, i, var))
        self.callers[gi.fid].append(cs)

    def _target_fn(self, key, sel, cs):
        """Function a selector reaches on a deployed contract: the matching entry, else the
        fallback; None when the call would revert (no such entry, no fallback)."""
        if key == "SELF":
            key = self._self_key(cs.fi)
            if key is None:
                return None
        t = self.key_sel.get((key, sel))
        if t is None:
            c = self.key2c.get(key)
            fb = [f for f in c.functions if f.is_fallback] if c is not None else []
            if fb:
                return fb[0]
            self.notes.append(f"{cs.fi.decl}: selector {sel:#x} absent on {key} (the call reverts there)")
        return t

    def _resolve_calls(self):
        self._index_selectors()
        self._internal_graph()
        # Two rounds: the second resolves targets passed through parameters bound in the first.
        for _round in (1, 2):
            self.callers = defaultdict(list)
            self._resolve_round()
            while self._pending:
                self._walk(self._pending.pop())
            self._internal_graph()
        self._resolve_storage()

    def _resolve_round(self):
        self.ctx_callees = {}
        self.helper_sites = defaultdict(list)
        for fi in list(self.flist):
            for cs in fi.calls:
                cs.callees, cs.bindings, cs.xbindings, cs.getters = [], [], [], []
                cs.recipient, cs.external, cs.unresolved, cs.ctx_dep = False, False, None, False
                cs.msgdata_sig = {}
                op = cs.op
                if cs.kind in ("internal", "library"):
                    for gi in cs.static_callees:
                        self._bind(cs, gi, list(op.arguments))
                elif cs.kind == "high":
                    self._resolve_high(cs)
                elif cs.kind in ("low", "yul-call", "yul-delegatecall", "yul-staticcall", "yul-callcode"):
                    self._resolve_low(cs)
                elif cs.kind == "send":
                    cs.recipient = True
                elif cs.kind == "dynamic":
                    self.unresolved.append(("call", Site(fi, cs.node).as_dict(), "internal function pointer call"))

    def _addr_keys(self, fi, var):
        atoms = self.resolve(fi, var)
        keys = {a[1] for a in atoms if a[0] == "addr"}
        other = {a for a in atoms if a[0] != "addr"}
        return keys, other

    def _resolve_high(self, cs):
        op = cs.op
        fn = op.function
        if isinstance(fn, StateVariable):
            sig = fn.solidity_signature
        elif isinstance(fn, Function):
            sig = fn.solidity_signature
        else:
            sig = str(op.function_name)
        sel = self.selector(sig)
        cs.sig = sig
        keys, other = self._addr_keys(cs.fi, op.destination)
        targets = []
        cs.ext_label = f"{sig}@" + ",".join(sorted(keys | {a[0] if a[0] != 'var' else self.Vk[a[1]][2] for a in other}))
        for k in keys:
            if k.startswith("CA:"):
                cs.external = True        # a fixed address outside the deployed protocol
                continue
            t = self._target_fn(k, sel, cs)
            if t is None:
                continue
            targets.append((k if k != "SELF" else self._self_key(cs.fi), t))
        if other:
            # Unknown destination: every deployed function with this selector, else outside code.
            cands = self.sel_index.get(sel, [])
            if cands:
                targets.extend(cands)
                cs.unresolved = "destination widened to every deployed " + sig
            else:
                cs.external = True
        for k, t in targets:
            self._bind_target(cs, k, t, list(op.arguments), delegate=False)

    def _bind_target(self, cs, key, t, argvars, delegate):
        c = self.key2c[key]
        if isinstance(t, StateVariable):
            # Public getter: the result reads the target's storage variable.
            cs.getters.append(self.svid(self.domain_of(c), t))
            return
        gi = self.fi_of(t, c)
        if delegate:
            if self.domain_of(c) != cs.fi.domain:
                self.errors.append(f"{cs.fi.decl}: delegatecall into {c.name} outside storage domain {cs.fi.domain}")
        elif self.domain_of(c) in ("GAME", "CRAPS") and key not in ("GAME", "CRAPS"):
            self.errors.append(f"{cs.fi.decl}: plain call into module {c.name}")
        self._bind(cs, gi, argvars)

    @staticmethod
    def _param_refs(sy):
        """[(param index, wrapped in 'derived')] named by an atom set."""
        out = []
        for a in sy:
            if a[0] == "param":
                out.append((a[1], False))
            elif a[0] == "derived" and a[1][0] == "param":
                out.append((a[1][1], True))
        return out

    def joint(self, fi, vars_, depth=0, only_site=None):
        """Resolve several values of one function together, per calling context, so a target and
        a payload passed through the same helper stay paired. Returns [[atoms per value]]."""
        syms = [self.sym(fi, v) if v is not None else frozenset() for v in vars_]
        refs = [self._param_refs(sy) for sy in syms]
        if not any(refs):
            return [[set(self.expand(fi, sy, depth, set())) for sy in syms]]
        sites = self.int_sites.get(fi.fid, [])
        if only_site is not None:
            sites = [only_site]
        external = fi.f.visibility in ("external", "public")
        if depth > 10 or not sites or external:
            return [[self.resolve(fi, v) if v is not None else set() for v in vars_]]
        out = []
        for cs in sites:
            argv = list(cs.op.arguments)
            base = [{a for a in sy if a[0] not in ("param", "pfield")
                     and not (a[0] == "derived" and a[1][0] in ("param", "pfield"))} for sy in syms]
            for k, sy in enumerate(syms):
                pf = {a for a in sy if a[0] == "pfield" or (a[0] == "derived" and a[1][0] == "pfield")}
                if pf:
                    base[k] |= self.expand(fi, pf, depth, set())
            subs, wraps = [], []
            for k, rf in enumerate(refs):
                rf = [r for r in rf if r[0] < len(argv)]
                subs.append(argv[rf[0][0]] if rf else None)
                wraps.append(rf[0][1] if rf else False)
                for idx, wrap in rf[1:]:
                    extra = self.resolve(cs.fi, argv[idx])
                    base[k] |= {("derived", x) for x in extra} if wrap else extra
            for combo in self.joint(cs.fi, subs, depth + 1):
                row = []
                for k in range(len(vars_)):
                    got = combo[k] if subs[k] is not None else set()
                    if wraps[k]:
                        got = {("derived", x) for x in got}
                    row.append(base[k] | got)
                out.append(row)
        return out

    def _calldata_targets(self, cs, atoms):
        """[(selector, argvars)] for a low-level payload's atoms."""
        out = []
        for at in atoms:
            if at[0] == "enc":
                eop = self.enc_ops[id_key(at)]
                efi = self.flist[at[1]]
                base = eop.function.name.split("(")[0]
                args = list(eop.arguments)
                if base == "abi.encodeWithSelector":
                    sels = [a[1] for a in self.resolve(efi, args[0]) if a[0] == "lit"]
                    if not sels:
                        out.append(("unk", None))
                    for s in sels:
                        out.append((s, [(efi, a) for a in args[1:]]))
                elif base == "abi.encodeWithSignature":
                    sig = str(args[0].value) if isinstance(args[0], Constant) else None
                    out.append((self.selector(sig), [(efi, a) for a in args[1:]]) if sig else ("unk", None))
                elif base == "abi.encodeCall":
                    out.append(("unk", None))
                else:
                    out.append(("unk", None))
            elif at[0] == "msgdata":
                owner = self.flist[at[1]] if len(at) > 1 else cs.fi
                for e in self.entry_ancestors(owner):
                    ef = self.flist[e]
                    out.append((self.selector(ef.f.solidity_signature), [(ef, p) for p in ef.f.parameters],
                                ef.f.solidity_signature))
            elif at[0] == "yulmem":
                mfi = self.flist[at[1]]
                sels, rest = [], []
                for mv in mfi.mem:
                    lits = [a[1] for a in self.resolve(mfi, mv) if a[0] == "lit"]
                    hit = False
                    for n in lits:
                        for cand in (n, n >> 224):
                            if cand in self.sel_index:
                                sels.append(cand)
                                hit = True
                    if not hit:
                        rest.append((mfi, mv))
                if not sels:
                    out.append(("unk", None))
                for sl_ in sels:
                    out.append((sl_, rest))
            elif at[0] == "lit" and at[1] == 0:
                out.append(("empty", []))
            else:
                out.append(("unk", None))
        return out

    def _yul_forwards_calldata(self, fi):
        return any(op.function.name.startswith("calldatacopy") for _, op in fi.solcalls)

    def _resolve_low(self, cs):
        op = cs.op
        fi = cs.fi
        if cs.kind.startswith("yul-"):
            fname = cs.kind[4:]
            dest = op.arguments[1]
            data = op.arguments[3] if fname in ("call", "callcode") else op.arguments[2]
        else:
            fname = op.function_name
            dest = op.destination
            data = op.arguments[0] if op.arguments else None
            if isinstance(data, Constant) and str(data.value) in ("", "0x"):
                data = Constant("0")
        delegate = fname == "delegatecall"
        syms = [self.sym(fi, v) if v is not None else frozenset() for v in (dest, data)]
        ctx_sites = self.int_sites.get(fi.fid, []) if any(self._param_refs(sy) for sy in syms) \
            and fi.f.visibility not in ("external", "public") else []
        if ctx_sites:
            # A dispatch helper: each calling site keeps its own targets and return data.
            cs.ctx_dep = True
            for hs in ctx_sites:
                before = len(cs.callees)
                for dest_atoms, data_atoms in self.joint(fi, [dest, data], only_site=hs):
                    self._low_ctx_row(cs, fi, dest_atoms, data_atoms, delegate)
                self.ctx_callees[(id(cs), id(hs))] = cs.callees[before:]
                self.helper_sites[id(hs)].append(cs)
            return
        for dest_atoms, data_atoms in self.joint(fi, [dest, data]):
            self._low_ctx_row(cs, fi, dest_atoms, data_atoms, delegate)

    def _low_ctx_row(self, cs, fi, dest_atoms, data_atoms, delegate):
        if cs.kind.startswith("yul-") and not any(a[0] in ("enc", "msgdata") for a in data_atoms):
            if self._yul_forwards_calldata(fi):
                data_atoms = {("msgdata", fi.fid)}
            elif fi.mem:
                data_atoms = {("yulmem", fi.fid)}
            else:
                data_atoms = {("unk", "yul payload")}
        keys = {a[1] for a in dest_atoms if a[0] == "addr"}
        other = {a for a in dest_atoms if a[0] != "addr"}
        self._resolve_low_ctx(cs, fi, keys, other, self._calldata_targets(cs, data_atoms), delegate)

    def _split_kind(self, cs, delegate):
        """A function with both a call and a delegatecall on one target variable splits targets
        by storage domain: modules for the delegatecall, other contracts for the call."""
        dest = cs.op.destination if not cs.kind.startswith("yul-") else None
        if dest is None:
            return False
        other = "call" if delegate else "delegatecall"
        return any(o is not cs and o.kind == "low" and o.op.function_name == other
                   and getattr(o.op.destination, "name", None) == getattr(dest, "name", None)
                   for o in cs.fi.calls)

    def _resolve_low_ctx(self, cs, fi, keys, other, payloads, delegate):
        if self._split_kind(cs, delegate):
            same = {k for k in keys if k in self.key2c and self.domain_of(self.key2c[k]) == fi.domain}
            keys = same if delegate else keys - same
            if not cs.split_noted:
                cs.split_noted = True
                self.notes.append(f"{fi.decl}: call/delegatecall pair on one target split by storage domain")
        if any(p[0] == "empty" for p in payloads):
            cs.recipient = True           # plain value transfer
        if other and not keys:
            if all(p[0] == "empty" for p in payloads):
                return
            if delegate:
                cs.unresolved = "delegatecall destination unresolved"
                self.unresolved.append(("call", Site(fi, cs.node).as_dict(), cs.unresolved))
                return
        for k in keys | ({"*"} if other else set()):
            if k.startswith("CA:"):
                cs.external = True
                continue
            for p in payloads:
                if p[0] == "empty":
                    continue
                if p[0] == "unk":
                    if k == "*":
                        cs.external = True
                        continue
                    # Unknown payload into a protocol contract: every entry of that contract.
                    kk = self._self_key(fi) if k == "SELF" else k
                    if kk not in self.key2c:
                        self.unresolved.append(("call", Site(fi, cs.node).as_dict(),
                                                f"payload and target unresolved ({k})"))
                        continue
                    for t in self._entry_points(self.key2c[kk]):
                        self._bind_target(cs, kk, t, [], delegate)
                    cs.unresolved = "payload widened to every entry of " + kk
                    continue
                sel, argvars = p[0], p[1]
                tag = p[2] if len(p) > 2 else None
                if k == "*":
                    cands = self.sel_index.get(sel, [])
                    if not cands:
                        cs.external = True
                    for kk, t in cands:
                        self._bind_low(cs, kk, t, argvars, delegate, tag)
                    continue
                kk = self._self_key(fi) if k == "SELF" else k
                if kk not in self.key2c:
                    self.unresolved.append(("call", Site(fi, cs.node).as_dict(), f"target unresolved ({k})"))
                    continue
                t = self._target_fn(kk, sel, cs)
                if t is None:
                    continue
                self._bind_low(cs, kk, t, argvars, delegate, tag)

    def _bind_low(self, cs, key, t, argvars, delegate, tag=None):
        c = self.key2c[key]
        if isinstance(t, StateVariable):
            cs.getters.append(self.svid(self.domain_of(c), t))
            return
        gi = self.fi_of(t, c)
        if tag is not None:
            # forwarded calldata: this callee runs only for entries with this signature
            cs.msgdata_sig.setdefault(gi.fid, set()).add(tag)
        if delegate and self.domain_of(c) != cs.fi.domain:
            self.errors.append(f"{cs.fi.decl}: delegatecall into {c.name} outside storage domain {cs.fi.domain}")
        cs.callees.append(gi)
        for i in range(len(t.parameters)):
            src = argvars[i] if i < len(argvars) else None
            if src is None:
                self.param_binds[(gi.fid, i)].add((cs.fi, None))
                cs.bindings.append((gi, i, None))
            else:
                efi, var = src
                self.param_binds[(gi.fid, i)].add((efi, var))
                cs.xbindings.append((gi, i, efi, var))
        self.callers[gi.fid].append(cs)

    # -- raw storage resolution ---------------------------------------------------------------
    def _layout(self, domain):
        """[(slot, span, name)] from the reviewed storage layout goldens (scripts/layout/golden)."""
        lay = self._layouts_cache.get(domain)
        if lay is not None:
            return lay
        c = self.key2c.get(domain)
        lay = []
        if c is not None:
            for base in [c] + list(c.inheritance):
                rows = self.layouts.get(base.name)
                if rows is not None:
                    for r in rows:
                        span = max(1, (int(r["bytes"]) + int(r["offset"]) + 31) // 32)
                        lay.append((int(r["slot"]), span, r["label"]))
                    break
            else:
                self.errors.append(f"no storage layout golden for domain {domain} ({c.name})")
        self._layouts_cache[domain] = lay
        return lay

    def _lit_vars(self, domain, n):
        out = set()
        for slot, span, v in self._layout(domain):
            if slot <= n < slot + span:
                out.add(self.vid(("S", domain, v)))
        if not out:
            for slot, span, v in self._layout(domain):
                base = int.from_bytes(keccak(slot.to_bytes(32, "big")), "big")
                if base <= n < base + (1 << 40):
                    out.add(self.vid(("S", domain, v)))
        return out

    def _domains_of(self, fi, seen=None):
        if fi.domain is not None:
            return {fi.domain}
        seen = seen or set()
        if fi.fid in seen:
            return set()
        seen.add(fi.fid)
        out = set()
        for c in self.int_callers.get(fi.fid, ()):
            out |= self._domains_of(self.flist[c], seen)
        return out

    def atoms_to_vars(self, fi, atoms, field=None):
        """(storage value ids, problem or None) for a slot's atoms. A literal past every layout slot
        is a namespaced root (ERC-7201 style); its fields are separate variables."""
        vars_, bad, lits_unmatched = set(), [], []
        doms = self._domains_of(fi)
        has_base = any(a[0] == "var" or (a[0] == "derived" and a[1][0] in ("var", "derived")) for a in atoms)
        for a in atoms:
            top = a
            if a[0] == "derived":
                a = a[1]
                if a[0] == "derived":
                    a = a[1]
            if a[0] == "var":
                vars_.add(a[1])
            elif a[0] == "nsfield":
                name = self.root_names.get(a[1], f"{a[1]:#x}")
                for d in doms:
                    vars_.add(self.vid(("S", d, f"{name}.{a[2]}")))
            elif a[0] == "lit":
                if has_base and a[1] < (1 << 64):
                    continue                 # an offset beside a base variable
                found = set()
                for d in doms:
                    found |= self._lit_vars(d, a[1])
                if not found and a[1] >= (1 << 64):
                    name = self.root_names.get(a[1], f"{a[1]:#x}")
                    for d in doms:
                        found.add(self.vid(("S", d, f"{name}.{field}" if field else name)))
                if found:
                    vars_ |= found
                else:
                    lits_unmatched.append(f"slot {a[1]:#x} matches no variable")
            elif a[0] in ("off", "val"):
                continue
            else:
                bad.append(str(a[1:]) if len(a) > 1 else a[0])
        if not has_base:
            bad.extend(lits_unmatched)   # beside a base variable a small literal is an offset
        if not vars_:
            bad.append("no storage base")
        return vars_, ("; ".join(sorted(set(bad))) if bad else None)

    def _ctx_vars(self, fi, var, field=None):
        vars_, probs = set(), []
        for ctx in self.joint(fi, [var]):
            v, p = self.atoms_to_vars(fi, ctx[0], field)
            vars_ |= v
            if p:
                probs.append(p)
        return vars_, ("; ".join(sorted(set(probs))) if probs else None)

    def _ptr_temp(self, fi, var):
        """A temporary holding a storage pointer returned by an internal call."""
        if not isinstance(var, (TemporaryVariable, TupleVariable)):
            return False
        for op in fi.defs.get(var.name, []):
            if isinstance(op, (InternalCall, LibraryCall)) and isinstance(op.function, Function):
                if any(getattr(r, "location", None) == "storage" for r in op.function.returns):
                    return True
        return False

    def _is_ptr(self, fi, var):
        if isinstance(var, StateVariable):
            return False
        if isinstance(var, LocalVariable) and getattr(var, "location", None) == "storage":
            return True
        return self._ptr_temp(fi, var)

    def _reachable(self):
        roots = []
        for key, c in self.key2c.items():
            dom = self.domain_of(c)
            if dom in ("GAME", "CRAPS") and key not in ("GAME", "CRAPS"):
                continue  # modules run only through the facade's delegatecalls
            for f in self._entry_points(c):
                roots.append(self.fi_of(f, c).fid)
            for f in c.functions:
                if f.is_constructor:
                    roots.append(self.fi_of(f, c).fid)
        seen = set()
        stack = list(roots)
        while stack:
            x = stack.pop()
            if x in seen:
                continue
            seen.add(x)
            fi = self.flist[x]
            for cs in fi.calls:
                for g in cs.callees:
                    stack.append(g.fid)
            for m in fi.f.modifiers if hasattr(fi.f, "modifiers") else []:
                stack.append(self.fi_of(m, fi.contract).fid)
        self.reach = seen
        return seen

    def _resolve_storage(self):
        self._layouts_cache = {}
        self.root_names = {}
        for c in self.key2c.values():
            for v in list(c.state_variables) + [x for b in c.inheritance for x in b.state_variables_declared]:
                if v.is_constant:
                    n = self.const_value(v)
                    if n is not None and n >= (1 << 64):
                        self.root_names.setdefault(n, v.name)
        reach = self._reachable()
        for fi in self.flist:
            live = fi.fid in reach
            for kind, op, node in fi.slot_ops:
                slot = op.arguments[0]
                vars_, prob = self._ctx_vars(fi, slot)
                if prob and live:
                    self.unresolved.append(("slot", Site(fi, node).as_dict(), f"{kind}: {prob}"))
                av = [self.val(fi, a) for a in op.arguments]
                if kind == "sload":
                    lv = self.val(fi, op.lvalue)
                    if lv is not None:
                        fi.deps[lv] |= vars_
                    for sv in vars_:
                        fi.raw_reads.append((sv, node, op))
                else:
                    srcs = {x for x in av if x is not None}
                    slot_srcs = {self.val(fi, op.arguments[0])} - {None}
                    fi.writes.append(("raw", vars_, srcs - slot_srcs, slot_srcs, node, op))
            # Reads through storage pointers: the element or field reads the pointed variables.
            for node, op in fi.index_ops + fi.member_ops:
                base = op.variable_left
                if not self._is_ptr(fi, base):
                    continue
                field = str(op.variable_right) if isinstance(op, Member) else None
                vars_, prob = self._ctx_vars(fi, base, field)
                if prob and live:
                    self.unresolved.append(("pointer", Site(fi, node).as_dict(), f"read through {base.name}: {prob}"))
                fi.deps[self.val(fi, op.lvalue)] |= vars_
                for sv in vars_:
                    fi.raw_reads.append((sv, node, op))
            for w in list(fi.writes):
                if w[0] != "ptr":
                    continue
                _, origin, srcs, keys, node, op, field = w
                vars_, prob = self._ctx_vars(fi, origin, field)
                if prob and live:
                    self.unresolved.append(("pointer", Site(fi, node).as_dict(), f"write through {origin.name}: {prob}"))
                fi.writes.append(("raw", vars_, srcs, keys, node, op))
        seen, uniq = set(), []
        for u in self.unresolved:
            k = (u[0], u[1]["file"], u[1]["line"], u[1]["text"], u[2])
            if k not in seen:
                seen.add(k)
                uniq.append(u)
        self.unresolved = uniq

    def _memory_origin(self, fi, var):
        return getattr(var, "location", None) in ("memory", "calldata")

    # -- control dependence -------------------------------------------------------------------
    @staticmethod
    def _aborts(node):
        if node.type == NodeType.THROW:
            return True
        for op in node.irs:
            if isinstance(op, SolidityCall) and op.function.name.startswith("revert"):
                return True
        return False

    def _control_dependence(self, fi):
        """node -> set(condition nodes). Post-dominance over paths that can complete; a branch
        that only aborts discards every effect, so it does not make the continuation dependent."""
        nodes = fi.nodes
        fi.cond_of = {}
        if not nodes:
            fi.ctrl = {}
            return
        exits = [n for n in nodes if not n.sons and not self._aborts(n)]
        # nodes that can reach a normal exit
        live = set()
        stack = list(exits)
        while stack:
            n = stack.pop()
            if n in live:
                continue
            live.add(n)
            stack.extend(n.fathers)
        EXIT = object()
        pdom = {n: set(live) | {EXIT} for n in live}
        changed = True
        order = [n for n in nodes if n in live]
        while changed:
            changed = False
            for n in reversed(order):
                succ = [s for s in n.sons if s in live]
                if not succ:
                    new = {n, EXIT}
                else:
                    new = set.intersection(*(pdom[s] for s in succ)) | {n}
                if new != pdom[n]:
                    pdom[n] = new
                    changed = True
        ipdom = {}
        for n in live:
            # Post-dominators form a chain; the immediate one is post-dominated by all the others.
            cands = [c for c in pdom[n] if c is not n and c is not EXIT]
            ipdom[n] = max(cands, key=lambda c: len(pdom[c])) if cands else None
        ctrl = defaultdict(set)
        for a in live:
            if a.type not in (NodeType.IF, NodeType.IFLOOP):
                continue
            for b in a.sons:
                if b not in live or b in pdom[a]:
                    continue
                stop = ipdom.get(a)
                cur = b
                guard = 0
                while cur is not None and cur is not stop and guard < 10000:
                    ctrl[cur].add(a)
                    cur = ipdom.get(cur)
                    guard += 1
        fi.ctrl = ctrl
        cond_of = {}
        for (node, v, op, kind) in fi.conds:
            if kind == "branch" and v is not None:
                cond_of.setdefault(node, set()).add(v)
        fi.cond_of = cond_of

    def _ctrl_vids(self, fi, node):
        out = set()
        for c in fi.ctrl.get(node, ()):
            out |= fi.cond_of.get(c, set())
        return out

    def _add_ctrl_edges(self, fi):
        """Implicit flow: every value defined, stored or returned under a branch depends on the
        branch condition."""
        fi.cdeps = defaultdict(set)
        for node in fi.nodes:
            cv = self._ctrl_vids(fi, node)
            if not cv:
                continue
            for op in node.irs:
                lv = getattr(op, "lvalue", None)
                x = self.val(fi, lv) if lv is not None else None
                if x is not None:
                    fi.cdeps[x] |= cv
                if isinstance(op, Return):
                    fi.cdeps[self.ret_vid(fi)] |= cv
            for w in fi.writes:
                if w[4] is node and w[0] in ("var", "raw") and not self._winfo[id(w)]["amount_top"]:
                    for s in self._winfo[id(w)]["targets"]:
                        fi.cdeps[s] |= cv

    # -- summaries and the global flow graph --------------------------------------------------
    def _param_vids(self, gi):
        return [self.vid(("L", gi.fid, p)) for p in gi.params]

    def _summaries(self):
        """Per returned position: P_ret[(f, i)] parameter indices that reach it; RetDeps[(f, i)]
        storage, block and outside values that reach it."""
        self.P_ret = defaultdict(set)
        self.RetDeps = defaultdict(set)
        lval_site = {}
        for fi in self.flist:
            for cs in fi.calls:
                for pos, lv in enumerate(cs.lvals):
                    lval_site.setdefault(lv, []).append((cs, pos))
        self._lval_site = lval_site
        changed = True
        rounds = 0
        while changed and rounds < 60:
            changed = False
            rounds += 1
            for fi in self.flist:
                pidx = {v: i for i, v in enumerate(self._param_vids(fi))}
                for pos in range(self.nret(fi)):
                    start = self.ret_vid(fi, pos)
                    seen = {start}
                    stack = [start]
                    P, D = set(), set()
                    while stack:
                        x = stack.pop()
                        if x in pidx:
                            P.add(pidx[x])
                        k = self.Vk[x]
                        if k[0] in ("S", "SV"):
                            D.add(x)
                            continue
                        nxt = set(fi.deps.get(x, ()))
                        if self.mode["local_ctrl"]:
                            nxt |= fi.cdeps.get(x, set())
                        for cs, cpos in lval_site.get(x, ()):
                            nxt |= self._site_srcs(cs, cpos, D)
                        for y in nxt:
                            if y not in seen:
                                seen.add(y)
                                stack.append(y)
                    key = (fi.fid, pos)
                    if P - self.P_ret[key] or D - self.RetDeps[key]:
                        self.P_ret[key] |= P
                        self.RetDeps[key] |= D
                        changed = True

    def _site_srcs(self, cs, pos, D):
        """Local values that result position `pos` of a call depends on (per callee summaries);
        callee storage and outside dependencies are added to D."""
        out = set()
        if cs.external or (not cs.callees and not cs.getters):
            for a in cs.args:
                out |= a
            out |= cs.target_vids
            if cs.external:
                # Outside contracts (stETH, the coordinator, LINK) hold state anyone can move.
                D.add(self.vid(("S", "EXT", getattr(cs, "ext_label", None) or cs.kind)))
        low = cs.kind not in ("internal", "library", "high")
        if cs.ctx_dep:
            return out          # results enter at each calling site of the helper (below)
        for inner in self.helper_sites.get(id(cs), ()):
            for gi in self.ctx_callees.get((id(inner), id(cs)), ()):
                for p in range(self.nret(gi)):
                    D |= self.RetDeps.get((gi.fid, p), set())
                    for i in self.P_ret.get((gi.fid, p), ()):
                        if i < len(gi.params):
                            out.add(self._param_vids(gi)[i])
        for gi in cs.callees:
            # A low-level result is raw return data: every position of the callee.
            positions = range(self.nret(gi)) if low or len(cs.lvals) == 1 and self.nret(gi) > 1 else [pos]
            for p in positions:
                key = (gi.fid, p)
                D |= self.RetDeps.get(key, set())
                for i in self.P_ret.get(key, ()):
                    if not low and i < len(cs.args):
                        out |= cs.args[i]
                    elif i < len(gi.params):
                        out.add(self._param_vids(gi)[i])
        for sv in cs.getters:
            D.add(sv)
        out.discard(None)
        return out

    def _write_closure(self):
        """Storage written by each function, through every callee (fixpoint)."""
        W = {fi.fid: set() for fi in self.flist}
        for fi in self.flist:
            for w in fi.writes:
                if w[0] == "var":
                    W[fi.fid].add(self.svid(fi.domain, w[1]))
                elif w[0] == "raw":
                    W[fi.fid] |= set(w[1])
        Wna = {fi.fid: set() for fi in self.flist}
        for fi in self.flist:
            for w in fi.writes:
                info = self._winfo.get(id(w))
                if info is not None and not info["amount_top"]:
                    Wna[fi.fid] |= info["targets"]
        for M in (W, Wna):
            changed = True
            while changed:
                changed = False
                for fi in self.flist:
                    cur = M[fi.fid]
                    n0 = len(cur)
                    for cs in fi.calls:
                        for gi in cs.callees:
                            cur |= M[gi.fid]
                    if len(cur) != n0:
                        changed = True
        self.Wclos = W
        self.Wna = Wna

    def _graph(self):
        """Forward edges of the whole-program value graph."""
        fwd = defaultdict(set)
        for fi in self.flist:
            items = list(fi.deps.items())
            if self.mode["local_ctrl"]:
                items += list(fi.cdeps.items())
            for dst, srcs in items:
                for s in srcs:
                    if s is not None and s != dst:
                        fwd[s].add(dst)
            for cs in fi.calls:
                for pos, lv in enumerate(cs.lvals):
                    D = set()
                    srcs = self._site_srcs(cs, pos, D)
                    for s in srcs | D:
                        fwd[s].add(lv)
                for (gi, i, var) in cs.bindings:
                    pv = self._param_vids(gi)[i]
                    if var is not None and cs.kind in ("internal", "library"):
                        p_ = gi.f.parameters[i]
                        if getattr(p_, "location", None) == "memory" and not str(p_.type).startswith(
                                ("uint", "int", "bool", "address", "bytes32")):
                            a = self.val(cs.fi, var)
                            if a is not None:
                                fwd[pv].add(a)      # a memory reference: the callee's writes return
                    if var is None:
                        for a in cs.args:
                            for s in a:
                                fwd[s].add(pv)
                        continue
                    x = self.val(cs.fi, var)
                    if x is not None:
                        fwd[cs.fi.whole.get(x, x)].add(pv)
                for (gi, i, efi, var) in cs.xbindings:
                    x = self.val(efi, var)
                    if x is not None:
                        fwd[efi.whole.get(x, x)].add(self._param_vids(gi)[i])
                # A call made under a branch passes arguments that depend on it: every parameter of
                # the callee takes the branch condition (the callee's own storage writes do not).
                cv = self._ctrl_vids(fi, cs.node) if self.mode["ctx_ctrl"] else None
                if cv:
                    for gi in cs.callees:
                        for pv in self._param_vids(gi):
                            for c in cv:
                                fwd[c].add(pv)
        self.fwd = fwd
        scale = set()
        for fi in self.flist:
            for n in fi.nodes:
                for op in n.irs:
                    if isinstance(op, Binary) and op.type in (BinaryType.MULTIPLICATION, BinaryType.DIVISION) \
                            and self._nonconst(fi, op.variable_left) and self._nonconst(fi, op.variable_right):
                        lv = self.val(fi, op.lvalue)
                        for side in (op.variable_left, op.variable_right):
                            x = self.val(fi, side)
                            if x is not None and lv is not None:
                                scale.add((x, lv))
        self.scale_edges = scale

    def taint_from(self, seeds, cut=None, entropy_vars=None):
        """Three-level forward closure from seed value ids.

        W (word): the word and values derived from it. S (selection): a value read from a storage
        variable that holds word-derived data narrower than 64 bits (a stored selection such as a
        trait, a winner or a flag). Q (quantity): a value whose word dependence passes through a
        product or quotient of two live quantities.
        Storage: a W value stored into a variable taints it (W when every tainted value stored
        there keeps 64 or more bits of the word, else S). S and Q values do not enter storage;
        their stores are recorded as decisions or amount sinks. `entropy_vars` None treats every
        variable as word-holding (the first pass)."""
        rank = {"W": 3, "S": 2, "Q": 1}
        level = {x: "W" for x in seeds}
        stack = list(seeds)
        fwd, scale, Vk = self.fwd, self.scale_edges, self.Vk
        while stack:
            x = stack.pop()
            lx = level[x]
            for y in fwd.get(x, ()):
                if cut and (x, y) in cut:
                    continue
                if Vk[y][0] == "S":
                    if lx != "W":
                        continue
                    ly = "W" if entropy_vars is None or y in entropy_vars else "S"
                elif Vk[x][0] == "S":
                    ly = lx
                elif (x, y) in scale:
                    ly = "Q"
                else:
                    ly = lx
                cur = level.get(y)
                if cur is not None and rank[cur] >= rank[ly]:
                    continue
                level[y] = ly
                stack.append(y)
        return level

    # -- entries and caller classes -----------------------------------------------------------
    def _effectful(self):
        eff = {}
        for fi in self.flist:
            e = bool([w for w in fi.writes if w[0] in ("var", "raw")])
            for cs in fi.calls:
                fn = getattr(cs.op, "function", None)
                view = isinstance(fn, Function) and (fn.view or fn.pure)
                if cs.kind in ("send", "new") or cs.recipient or (cs.external and not view):
                    e = True
                if cs.kind in ("low", "yul-call", "yul-delegatecall", "yul-callcode") and not cs.callees:
                    e = True
            if fi.f.view or fi.f.pure:
                e = False
            eff[fi.fid] = e
        changed = True
        while changed:
            changed = False
            for fi in self.flist:
                if eff[fi.fid]:
                    continue
                if any(eff.get(g.fid) for cs in fi.calls for g in cs.callees):
                    eff[fi.fid] = True
                    changed = True
        self.eff = eff

    ALL = None  # unrestricted caller set

    def _sender_term(self, fi, e):
        """Name of an address expression compared with msg.sender."""
        t = " ".join(str(e).split())
        m = re.fullmatch(r"ContractAddresses\.(\w+)", t)
        if m:
            return "CONTRACT:" + self.alias2key.get(m[1], m[1])
        if t in ("address(this)",):
            return "CONTRACT:" + (self._self_key(fi) or "SELF")
        name = re.sub(r"^address\((?:uint160\()?(.*?)\)?\)$", r"\1", t)
        c = fi.contract
        sv = None
        for cand in (name, t):
            if c is not None:
                sv = c.get_state_variable_from_name(cand)
                if sv is not None:
                    break
        if sv is not None:
            k = self.addr_const(sv)
            if k and k != "SELF":
                return "CONTRACT:" + k
            if k == "SELF":
                return "CONTRACT:" + (self._self_key(fi) or "SELF")
            if str(sv.type).startswith(("mapping", "address[]")) or "[" in str(sv.type):
                return "VALUE:" + t     # a per-key owner: the caller acts on its own record
            return "STORAGE:" + sv.name
        # A local loaded from storage (the callback loads the coordinator slot in assembly).
        m = re.search(r"\b([A-Za-z_]\w*)\)*$", name)
        if m and m[1] in {getattr(v, "name", None) for v in fi.f.variables}:
            vid0 = self.vid(("L", fi.fid, m[1]))
            seen, stack, svs = {vid0}, [vid0], set()
            while stack:
                x = stack.pop()
                for y in fi.deps.get(x, ()):
                    if y in seen:
                        continue
                    seen.add(y)
                    if self.Vk[y][0] == "S":
                        svs.add(self.Vk[y][2])
                    else:
                        stack.append(y)
            if svs:
                return "STORAGE:" + "|".join(sorted(svs))
        return "VALUE:" + t

    def _implied(self, fi, e, positive=True):
        """Sender set implied when boolean expression e evaluates to `positive`; None = any."""
        from slither.core.expressions import (BinaryOperation, BinaryOperationType, UnaryOperation,
                                              UnaryOperationType, CallExpression)
        if isinstance(e, UnaryOperation) and e.type == UnaryOperationType.BANG:
            return self._implied(fi, e.expression, not positive)
        if isinstance(e, BinaryOperation):
            l, r = e.expression_left, e.expression_right
            if e.type in (BinaryOperationType.ANDAND, BinaryOperationType.OROR):
                a = self._implied(fi, l, positive)
                b = self._implied(fi, r, positive)
                conj = (e.type == BinaryOperationType.ANDAND) == positive
                if conj:
                    if a is None:
                        return b
                    if b is None:
                        return a
                    return a & b
                if a is None or b is None:
                    return None
                return a | b
            if e.type in (BinaryOperationType.EQUAL, BinaryOperationType.NOT_EQUAL):
                ls, rs = str(l).strip(), str(r).strip()
                senders = getattr(self, "_cur_senders", {"msg.sender"})
                other = r if ls in senders else l if rs in senders else None
                if other is None:
                    return None
                eq = (e.type == BinaryOperationType.EQUAL) == positive
                return {self._sender_term(fi, other)} if eq else None
        senders = getattr(self, "_cur_senders", {"msg.sender"})
        if isinstance(e, CallExpression) and positive and senders & {str(a).strip() for a in e.arguments}:
            return {"ROLE:" + " ".join(str(e.called).split())}
        from slither.core.expressions import IndexAccess
        if isinstance(e, IndexAccess) and positive and str(e.expression_right).strip() in senders:
            return {"ROLE:" + " ".join(str(e.expression_left).split())}
        return None

    def _sender_names(self, fi):
        names = {"msg.sender"}
        for n in fi.nodes:
            for op in n.irs:
                if isinstance(op, Assignment) and isinstance(op.rvalue, SolidityVariableComposed) \
                        and op.rvalue.name == "msg.sender" and isinstance(op.lvalue, LocalVariable):
                    names.add(op.lvalue.name)
        return names

    def _guards(self, fi):
        """[(node protected from, sender set)] for every sender check in fi, including checks made
        by an internal callee that returns only to allowed senders."""
        memo = self._guards_memo.get(fi.fid)
        if memo is not None:
            return memo
        self._guards_memo[fi.fid] = []
        out = []
        self._cur_senders = self._sender_names(fi)
        for n in fi.nodes:
            e = n.expression
            if e is None or not any(x in str(e) for x in self._cur_senders):
                continue
            if n.type == NodeType.IF:
                if len(n.sons) != 2:
                    continue
                t, f = n.son_true, n.son_false
                if t is not None and self._branch_aborts(t):
                    s = self._implied(fi, e, False)
                    if s is not None and f is not None:
                        out.append((f, s))
                elif f is not None and self._branch_aborts(f):
                    s = self._implied(fi, e, True)
                    if s is not None and t is not None:
                        out.append((t, s))
                else:
                    for son, pos in ((t, True), (f, False)):
                        if son is not None and len(son.fathers) == 1:
                            s = self._implied(fi, e, pos)
                            if s is not None:
                                out.append((son, s))
            else:
                for op in n.irs:
                    if isinstance(op, SolidityCall) and op.function.name.startswith(REQUIRE_FUNCS):
                        from slither.core.expressions import CallExpression
                        if isinstance(e, CallExpression) and e.arguments:
                            s = self._implied(fi, e.arguments[0], True)
                            if s is not None:
                                out.append((n, s))
        for cs in fi.calls:
            if cs.kind in ("internal", "library"):
                for g in cs.static_callees:
                    es = self._exit_set(g)
                    if es is not None:
                        out.append((cs.node, es))
        self._guards_memo[fi.fid] = out
        return out

    def _exit_set(self, g):
        """Senders that can return normally from g (None = any)."""
        if g.fid in self._exit_memo:
            return self._exit_memo[g.fid]
        self._exit_memo[g.fid] = None
        guards = self._guards(g)
        exits = [n for n in g.nodes if (n.type == NodeType.RETURN or not n.sons) and not self._aborts(n)]
        res = set()
        for x in exits:
            allowed = None
            for (gn, sset) in guards:
                if gn is x or gn in x.dominators:
                    allowed = sset if allowed is None else (allowed & sset)
            if allowed is None:
                res = None
                break
            res |= allowed
        self._exit_memo[g.fid] = res if exits else None
        return self._exit_memo[g.fid]

    def _branch_aborts(self, start):
        """Every path from start ends in a revert before any effect or normal exit."""
        seen, stack = set(), [start]
        while stack:
            n = stack.pop()
            if n in seen:
                continue
            seen.add(n)
            if self._aborts(n):
                continue
            if not n.sons or n.type == NodeType.RETURN:
                return False
            if len(seen) > 50:
                return False
            stack.extend(n.sons)
        return True

    def _allowed(self, fi, stack=(), sig=None, hs=None):
        """Callers that can make fi take an effect (None = any), msg.sender-preserving closure,
        in the calling context (entry signature, dispatch helper site)."""
        sig = sig or fi.f.solidity_signature
        memo = self._allowed_memo
        mkey = (fi.fid, sig, hs)
        if mkey in memo:
            return memo[mkey]
        if mkey in stack:
            return set()   # recursion adds nothing new
        stack = stack + (mkey,)
        guards = self._guards(fi)
        modset = None
        for m in getattr(fi.f, "modifiers", []) or []:
            mi = self.fi_of(m, fi.contract)
            if not hasattr(mi, "defs"):
                self._walk_now(mi)
            ph = [n for n in mi.nodes if n.type == NodeType.PLACEHOLDER]
            for ph_n in ph:
                for (gn, sset) in self._guards(mi):
                    if gn is ph_n or gn in ph_n.dominators:
                        modset = sset if modset is None else (modset & sset)
        result = set()
        unrestricted = False
        effect_nodes = []
        for w in fi.writes:
            if w[0] in ("var", "raw"):
                effect_nodes.append((w[4], None, None, None))
        for cs in fi.calls:
            if cs.kind in ("send", "new") or cs.recipient:
                effect_nodes.append((cs.node, None, None, None))
                continue
            if cs.external and not cs.callees:
                fn = getattr(cs.op, "function", None)
                if not (isinstance(fn, Function) and (fn.view or fn.pure)) and cs.kind != "yul-staticcall":
                    effect_nodes.append((cs.node, None, None, None))
                continue
            for g, s2, h2 in self.callees_in_ctx(cs, sig, hs):
                if not self.eff.get(g.fid):
                    continue
                if cs.kind in ("internal", "library") or self._preserves_sender(cs, g):
                    effect_nodes.append((cs.node, g, s2, h2))
                else:
                    effect_nodes.append((cs.node, None, None, None))
        for (n, g, s2, h2) in effect_nodes:
            allowed = None
            for (gn, sset) in guards:
                if gn is n or gn in n.dominators:
                    allowed = sset if allowed is None else (allowed & sset)
            if g is not None:
                sub = self._allowed(g, stack, s2, h2)
                if sub is not None:
                    allowed = sub if allowed is None else (allowed & sub)
            if allowed is None:
                unrestricted = True
            else:
                result |= allowed
        res = None if unrestricted else result
        if modset is not None:
            res = modset if res is None else (res & modset)
        if res is not None and not effect_nodes and modset is None:
            res = set()
        memo[mkey] = res
        return res

    @staticmethod
    def _preserves_sender(cs, g):
        if cs.kind in ("internal", "library"):
            return True
        name = cs.op.function_name if cs.kind == "low" else cs.kind[4:]
        return name == "delegatecall"

    def entries(self):
        """[(key, FInfo, caller class string)] for every externally callable state-changing
        function of every deployed contract that is not a delegatecall module."""
        self._effectful()
        self._allowed_memo = {}
        self._guards_memo = {}
        self._exit_memo = {}
        out = []
        for key, c in sorted(self.key2c.items()):
            dom = self.domain_of(c)
            if dom in ("GAME", "CRAPS") and key not in ("GAME", "CRAPS"):
                continue
            for f in self._entry_points(c):
                if f.view or f.pure:
                    continue
                if f.is_constructor:
                    continue
                fi = self.fi_of(f, c)
                allowed = self._allowed(fi)
                if allowed is not None and any(a.startswith("VALUE:") for a in allowed):
                    allowed = None      # checked against a per-key record: any player for its own
                if allowed is None:
                    cls = "PLAYER"
                elif not allowed:
                    cls = "NO-EFFECT"
                else:
                    cls = "+".join(sorted(allowed))
                out.append((key, fi, cls))
        return out

    # -- sources ------------------------------------------------------------------------------
    def sources(self, entries):
        """VRF callback parameters: entries whose sender guard names an address held in storage
        that the protocol itself calls as an outside contract (the coordinator it requests from)."""
        ext_dest_vars = set()
        for fi in self.flist:
            for cs in fi.calls:
                if not cs.external:
                    continue
                dest = cs.op.destination if cs.kind in ("high", "low") else (
                    cs.op.arguments[1] if cs.kind.startswith("yul-") else None)
                if dest is None:
                    continue
                for a in self.resolve(fi, dest):
                    if a[0] == "var":
                        ext_dest_vars.add(self.Vk[a[1]][2])
        out = []
        for key, fi, cls in entries:
            if not cls.startswith("STORAGE:"):
                continue
            names = set(cls[len("STORAGE:"):].split("|"))
            if names & ext_dest_vars:
                for i, p in enumerate(fi.f.parameters):
                    out.append({"kind": "vrf-callback", "entry": f"{key}.{fi.f.full_name}",
                                "param": p.name, "index": i, "vid": self.vid(("L", fi.fid, p.name)),
                                "guard": cls})
        return out

    def analyze(self):
        t0 = time.time()
        self.build()
        self._write_edges()
        for fi in self.flist:
            self._control_dependence(fi)
            self._add_ctrl_edges(fi)
        self._write_closure()
        self._summaries()
        self._graph()
        self.entry_list = self.entries()
        self.source_list = self.sources(self.entry_list)
        # A callback parameter is entropy when its value is stored (the request ID is only
        # compared with the stored ID).
        self.mode["local_ctrl"] = False
        self._summaries()
        self._graph()
        for src in self.source_list:
            reach = self.taint_from({src["vid"]})
            src["stored"] = any(self.Vk[x][0] == "S" for x in reach)
        self.mode["local_ctrl"] = True
        self._seeds = {s["vid"] for s in self.source_list if s["stored"]}
        self.presence = set()
        self.entropy_vars = None
        self.cut = set()
        for _ in range(8):
            self._summaries()
            self._graph()
            self.tainted = self.taint_from(self._seeds, cut=self.cut, entropy_vars=self.entropy_vars)
            self._storage_bits()
            ent = {x for x, b in self._sbits.items() if b >= 64}
            pres = self.presence_tests()
            cut = self.presence_compares()
            if pres == self.presence and ent == self.entropy_vars and cut == self.cut:
                break
            self.cut = cut
            self.entropy_vars = ent
            self.presence = pres
            for fi in self.flist:
                for c in [n for n in list(fi.cond_of) if (fi.fid, id(n)) in pres]:
                    del fi.cond_of[c]
                self._add_ctrl_edges(fi)
        self._write_closure()
        self._data_summaries()
        self._graph()
        self.tainted = self.taint_from(self._seeds, cut=self.cut, entropy_vars=self.entropy_vars)
        self.timing = time.time() - t0
        return self

    # -- storage write classification: amounts versus values ----------------------------------
    PASS_OPS = (BinaryType.OR, BinaryType.AND, BinaryType.LEFT_SHIFT, BinaryType.RIGHT_SHIFT,
                BinaryType.CARET)

    def _nonconst(self, fi, v):
        return not isinstance(v, Constant) and not (isinstance(v, StateVariable) and v.is_constant)

    def _local_closure(self, fi, start_vids, limit=4000):
        seen, stack = set(start_vids), list(start_vids)
        while stack and len(seen) < limit:
            x = stack.pop()
            for y in fi.deps.get(x, ()):
                if y not in seen:
                    seen.add(y)
                    if self.Vk[y][0] == "L":
                        stack.append(y)
        return seen

    def _write_edges(self):
        """Edges into storage. A stored value passes its taint to the variable through copies,
        casts and bit packing. An accumulation into the same variable (x += v) or a product or
        quotient of two live quantities is an AMOUNT: its taint is recorded as an amount sink and
        does not enter the variable. A key of an accumulation is a decision, not variable taint."""
        self._winfo = {}
        self.amount_sinks = []
        for fi in self.flist:
            for w in fi.writes:
                if w[0] not in ("var", "raw"):
                    continue
                kind, tgt, srcs, keys, node, op = w[:6]
                targets = {self.svid(fi.domain, tgt)} if kind == "var" else set(tgt)
                tops = self._value_roots(op)
                leaves, amounts, accum = set(), set(), False
                for v in tops:
                    l2, a2, acc2 = self._descend(fi, v, targets, op, 0, set())
                    leaves |= l2
                    amounts |= a2
                    accum = accum or acc2
                if isinstance(op, Binary) and op.type in (BinaryType.ADDITION, BinaryType.SUBTRACTION):
                    accum = True
                info = {"targets": targets, "leaves": leaves, "amounts": amounts,
                        "accum": accum, "amount_top": (accum or amounts) and not leaves - self._old_reads(fi, targets, leaves)}
                self._winfo[id(w)] = info
                key_srcs = set() if accum else set(keys)
                for sv in targets:
                    fi.deps[sv] |= leaves | key_srcs
                if amounts or accum:
                    self.amount_sinks.append((fi, w, amounts | (set(keys) if accum else set())))

    def _old_reads(self, fi, targets, leaves):
        """Leaves that are only the destination's own previous value."""
        out = set()
        for x in leaves:
            if x in targets:
                out.add(x)
                continue
            cl = self._local_closure(fi, {x}, 300)
            if cl & targets and not any(self.Vk[y][0] in ("S", "SV") and y not in targets for y in cl):
                out.add(x)
        return out

    @staticmethod
    def _value_roots(op):
        if isinstance(op, Assignment):
            return [op.rvalue]
        if isinstance(op, Binary):
            return [op]          # the operation itself is the stored expression
        if isinstance(op, SolidityCall):
            return [op.arguments[1]] if len(op.arguments) > 1 else []
        if isinstance(op, (Delete,)):
            return []
        if isinstance(op, TypeConversion):
            return [op.variable]
        return [r for r in op.read]

    def _descend(self, fi, v, targets, wop, depth, seen):
        """(pass-through leaves, amount leaves, accumulation seen) of a stored expression."""
        if isinstance(v, Binary):
            return self._descend_op(fi, v, targets, depth, seen)
        x = self.val(fi, v)
        if x is None:
            return set(), set(), False
        name = getattr(v, "name", None)
        if depth > 30 or (fi.fid, name) in seen or self.Vk[x][0] != "L":
            return {x}, set(), False
        seen = seen | {(fi.fid, name)}
        defs = fi.defs.get(name, [])
        if not defs or isinstance(v, StateVariable):
            return {x}, set(), False
        L, A, acc = set(), set(), False
        for d in defs:
            if isinstance(d, Assignment):
                l2, a2, c2 = self._descend(fi, d.rvalue, targets, wop, depth + 1, seen)
            elif isinstance(d, TypeConversion):
                l2, a2, c2 = self._descend(fi, d.variable, targets, wop, depth + 1, seen)
            elif isinstance(d, Binary):
                l2, a2, c2 = self._descend_op(fi, d, targets, depth + 1, seen)
            else:
                l2, a2, c2 = {x}, set(), False
            L |= l2
            A |= a2
            acc = acc or c2
        return L, A, acc

    def _descend_op(self, fi, b, targets, depth, seen):
        lv = self.val(fi, b.lvalue)
        if b.type in self.PASS_OPS:
            L, A, acc = set(), set(), False
            for side in (b.variable_left, b.variable_right):
                l2, a2, c2 = self._descend(fi, side, targets, b, depth + 1, seen)
                L |= l2
                A |= a2
                acc = acc or c2
            return L, A, acc
        if b.type in (BinaryType.ADDITION, BinaryType.SUBTRACTION):
            sides = [self.val(fi, x) for x in (b.variable_left, b.variable_right)]
            old = any(sv is not None and (sv in targets or self._local_closure(fi, {sv}, 300) & targets)
                      for sv in sides)
            if old:
                return set(), {sv for sv in sides if sv is not None}, True
            return ({lv} if lv is not None else set()), set(), False
        if b.type in (BinaryType.MULTIPLICATION, BinaryType.DIVISION) and \
                self._nonconst(fi, b.variable_left) and self._nonconst(fi, b.variable_right):
            return set(), ({lv} if lv is not None else set()), False
        return ({lv} if lv is not None else set()), set(), False

    # -- decisions ----------------------------------------------------------------------------
    def decisions(self):
        """Program points where a tainted value branches, indexes or keys, or picks a target."""
        T = self.tainted
        out = {}

        def add(fi, node, kind, operands, extra=""):
            lv = [T.get(x) for x in operands if x is not None]
            if not any(lv):
                return
            level = "W" if "W" in lv else "S" if "S" in lv else "Q"
            site = Site(fi, node)
            key = (site.decl, site.file, site.line, kind, site.text + extra)
            d = out.get(key)
            if d is None:
                d = out[key] = {"function": site.decl, "file": site.file, "line": site.line,
                                "kind": kind, "text": site.text + extra, "level": level,
                                "operands": set(), "fids": set()}
            elif {"W": 3, "S": 2, "Q": 1}[level] > {"W": 3, "S": 2, "Q": 1}[d["level"]]:
                d["level"] = level
            d["operands"] |= {x for x in operands if x is not None}
            d["fids"].add(fi.fid)

        for fi in self.flist:
            if fi.fid not in self.reach:
                continue
            for (node, v, op, k) in fi.conds:
                if (fi.fid, id(node)) in self.presence:
                    continue
                add(fi, node, "branch" if k == "branch" else "require", [v])
            for (node, op) in fi.index_ops:
                key = self.val(fi, op.variable_right)
                base = self.val(fi, op.variable_left)
                if key is not None and T.get(key):
                    add(fi, node, "index", [key, base] + ([base] if base else []))
            for cs in fi.calls:
                if cs.target_vids and any(T.get(x) for x in cs.target_vids):
                    add(fi, cs.node, "target", list(cs.target_vids))
                if cs.external and not cs.callees:
                    args = [x for a in cs.args for x in a]
                    if any(T.get(x) for x in args):
                        add(fi, cs.node, "outside-call-arg", args)
        self.decision_list = list(out.values())
        return self.decision_list

    # -- writers ------------------------------------------------------------------------------
    def writers(self):
        """storage value id -> entries (key.signature) that can write it, any caller class."""
        W = defaultdict(set)
        self.entry_writes = {}
        for key, fi, cls in self.entry_list:
            name = f"{key}.{fi.f.full_name}"
            ws = set()
            for fid in self.entry_closure(fi):
                ws |= self.direct_writes(self.flist[fid])
            self.entry_writes[name] = ws
            for sv in ws:
                W[sv].add(name)
            if fi.f.payable or fi.f.is_receive or fi.f.is_fallback:
                W[self.vid(("S", fi.domain or key, "#balance"))].add(name)
        for x, k in enumerate(self.Vk):
            if k[0] == "S" and k[1] == "EXT":
                W[x].add("ANY.outside-contract-state")
            if k[0] == "S" and k[2] == "#balance":
                W[x].add("ANY.forced-eth-transfer")
        self.writer_map = W
        return W

    def _data_summaries(self):
        """Return summaries over data flow only (no branch conditions), for identity slices."""
        saved = dict(self.mode)
        self.mode["local_ctrl"] = False
        self._summaries()
        self.P_data, self.RetDeps_data = self.P_ret, self.RetDeps
        self.mode.update(saved)
        self._summaries()

    def identity_inputs(self, d, limit=200000):
        """Storage (and outside or block) values in the data slice of a decision's operands.
        Parameters expand to the call sites that pass a tainted value for some tainted parameter
        of the slice (other sites do not reach the decision with the word)."""
        T = self.tainted
        out = set()
        seen = set()
        work = []
        for fid in d["fids"]:
            fi = self.flist[fid]
            for x in d["operands"]:
                if self.Vk[x][0] in ("S", "SV"):
                    out.add(x)
                elif self.Vk[x][0] in ("L", "T", "R") and self.Vk[x][1] == fid:
                    work.append((fid, x))
        steps = 0
        while work and steps < limit:
            fid, x = work.pop()
            if (fid, x) in seen:
                continue
            seen.add((fid, x))
            steps += 1
            fi = self.flist[fid]
            k = self.Vk[x]
            if k[0] in ("S", "SV"):
                out.add(x)
                continue
            for y in fi.deps.get(x, ()):
                if y is None:
                    continue
                if self.Vk[y][0] in ("S", "SV"):
                    out.add(y)
                else:
                    work.append((fid, y))
            for cs, pos in self._lval_site.get(x, ()):
                D = set()
                saved = (self.P_ret, self.RetDeps)
                self.P_ret, self.RetDeps = self.P_data, self.RetDeps_data
                srcs = self._site_srcs(cs, pos, D)
                self.P_ret, self.RetDeps = saved
                out |= D
                for y in srcs:
                    if self.Vk[y][0] in ("L", "T", "R") and self.Vk[y][1] != fid:
                        work.append((self.Vk[y][1], y))     # a callee parameter (low-level binding)
                    else:
                        work.append((fid, y))
            pidx = {v: i for i, v in enumerate(self._param_vids(fi))}
            if x in pidx:
                i = pidx[x]
                for cs in self.callers.get(fid, ()):
                    for (gi, j, var) in cs.bindings:
                        if gi.fid == fid and j == i and var is not None:
                            a = self.val(cs.fi, var)
                            a = cs.fi.whole.get(a, a)
                            if a is not None and (T.get(a) or not T.get(x) or self._site_tainted(cs, fid)):
                                work.append((cs.fi.fid, a))
                    for (gi, j, efi, var) in cs.xbindings:
                        if gi.fid == fid and j == i:
                            a = self.val(efi, var)
                            a = efi.whole.get(a, a)
                            if a is not None:
                                work.append((efi.fid, a))
        return out

    def _site_tainted(self, cs, fid):
        T = self.tainted
        for (gi, j, var) in cs.bindings:
            if gi.fid == fid and var is not None:
                a = self.val(cs.fi, var)
                if a is not None and T.get(a):
                    return True
        return False

    # -- presence tests -----------------------------------------------------------------------
    def _bits(self, fi, v, depth=0, seen=None):
        """Lower bound on the bits of word entropy a value carries (0 = unknown or reduced)."""
        T = self.tainted
        if v is None or isinstance(v, Constant):
            return 0
        x = self.val(fi, v)
        if x is None or T.get(x) != "W":
            return 0
        k = self.Vk[x]
        if k[0] == "S":
            return self._sbits.get(x, 0)
        if x in self._seed_vids:
            return 256
        name = getattr(v, "name", None) or self._unnamed(fi, v)
        seen = seen or set()
        if depth > 25 or (fi.fid, name) in seen:
            return 0
        seen = seen | {(fi.fid, name)}
        defs = fi.defs.get(name, [])
        if not defs and name in fi.params:
            # a parameter: the weakest word-carrying argument any caller passes
            i = fi.params.index(name)
            low = None
            for (cfi, var) in self.param_binds.get((fi.fid, i), ()):
                if var is None:
                    continue
                a = self.val(cfi, var)
                if a is None or T.get(a) != "W":
                    continue
                b = self._bits(cfi, var, depth + 1, seen)
                low = b if low is None else min(low, b)
            return low or 0
        if not defs:
            return 0
        best = None
        for d in defs:
            if isinstance(d, Assignment) and isinstance(d.rvalue, Constant):
                continue        # a sentinel (the "no word" value), not a reduced word
            b = self._bits_op(fi, d, depth + 1, seen)
            best = b if best is None else min(best, b)
        return best or 0

    def _width(self, t):
        m = re.fullmatch(r"u?int(\d+)", str(t))
        if m:
            return int(m[1])
        m = re.fullmatch(r"bytes(\d+)", str(t))
        if m:
            return 8 * int(m[1])
        return 256 if str(t) in ("uint", "int") else 0

    def _bits_op(self, fi, d, depth, seen):
        B = self._bits
        if isinstance(d, Assignment):
            return B(fi, d.rvalue, depth, seen)
        if isinstance(d, TypeConversion):
            return min(B(fi, d.variable, depth, seen), self._width(d.type) or 0)
        if isinstance(d, Binary):
            l, r = d.variable_left, d.variable_right
            if d.type == BinaryType.RIGHT_SHIFT and isinstance(r, Constant):
                return max(0, B(fi, l, depth, seen) - int(r.value))
            if d.type == BinaryType.AND:
                for a, b in ((l, r), (r, l)):
                    if isinstance(b, Constant):
                        try:
                            return min(B(fi, a, depth, seen), bin(int(b.value)).count("1"))
                        except (TypeError, ValueError):
                            return 0
                return 0
            if d.type in (BinaryType.CARET, BinaryType.ADDITION, BinaryType.SUBTRACTION):
                return max(B(fi, l, depth, seen), B(fi, r, depth, seen))
            if d.type == BinaryType.LEFT_SHIFT and isinstance(r, Constant):
                return B(fi, l, depth, seen)
            return 0
        if isinstance(d, (Index, Member)):
            lv = self.val(fi, d.lvalue)
            return 0 if lv is None else (256 if self._sbits.get(lv) else 0)
        if isinstance(d, (InternalCall, LibraryCall, HighLevelCall)) and isinstance(d.function, Function):
            name = d.function.name
            if name.startswith("hash") or name in ("keccak256",):
                return 256
            g = d.function
            gi = self.finfo.get(id(g))
            if gi is None or not gi.returns_ops:
                return 0
            vals = [rv for rop in gi.returns_ops for rv in rop.values if not isinstance(rv, Constant)]
            return min((B(gi, rv, depth, seen) for rv in vals), default=0)
        if isinstance(d, SolidityCall) and d.function.name.startswith(("keccak256", "sha256")):
            return 256
        if isinstance(d, SolidityCall) and d.function.name.startswith("calldataload"):
            # A word of a seed parameter's calldata (the callback reads its word this way).
            reads = {self.val(fi, a) for a in d.arguments} | {self.vid(("L", fi.fid, p)) for p in fi.params}
            return 256 if reads & self._seed_vids else 0
        if isinstance(d, Unpack):
            return 0
        return 0

    def _storage_bits(self):
        """Word-holding storage: every tainted value stored carries at least 64 bits of a word."""
        self._seed_vids = set(self._seeds)
        self._sbits = {}
        cand = defaultdict(list)
        for fi in self.flist:
            for w in fi.writes:
                info = self._winfo.get(id(w))
                if info is None:
                    continue
                for sv in info["targets"]:
                    cand[sv].append((fi, w))
        for _ in range(3):
            new = {}
            for sv, ws in cand.items():
                if self.tainted.get(sv) not in ("W", "S"):
                    continue
                low = None
                for fi, w in ws:
                    op = w[5]
                    roots = self._value_roots(op)
                    tainted_roots = [r for r in roots if not isinstance(r, Binary)
                                     and self.tainted.get(self.val(fi, r) or -1) == "W"]
                    if isinstance(op, Binary) or not roots:
                        b = 0 if any(self.tainted.get(x) == "W" for x in w[2]) else None
                    elif not tainted_roots:
                        b = None
                    else:
                        b = min(self._bits(fi, r) for r in tainted_roots)
                    if b is not None:
                        low = b if low is None else min(low, b)
                new[sv] = low if low is not None and low >= 64 else 0
            self._sbits = new

    def presence_tests(self):
        """Branches that compare a value carrying 64 or more bits of a word with 0, 1 or 2 (or test
        it for zero): their outcome tells only whether a word is present."""
        out = set()
        small = {0, 1, 2}
        for fi in self.flist:
            for (node, v, op, kind) in fi.conds:
                cvar = op.value if isinstance(op, Condition) else (op.arguments[0] if op.arguments else None)
                if cvar is None:
                    continue
                if self._is_presence(fi, cvar, small, 0):
                    out.add((fi.fid, id(node)))
        return out

    def _is_presence(self, fi, cvar, small, depth):
        if depth > 6:
            return False
        if self._bits(fi, cvar) >= 64:
            return True              # `if (word)`
        for d in fi.defs.get(getattr(cvar, "name", None), []):
            if isinstance(d, Assignment):
                if not self._is_presence(fi, d.rvalue, small, depth + 1):
                    return False
                continue
            if isinstance(d, Unary) and str(d.type).endswith("BANG"):
                if not self._is_presence(fi, d.rvalue, small, depth + 1):
                    return False
                continue
            if isinstance(d, Binary):
                if d.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL, BinaryType.LESS, BinaryType.GREATER,
                              BinaryType.LESS_EQUAL, BinaryType.GREATER_EQUAL):
                    l, r = d.variable_left, d.variable_right
                    cl = self.const_value(l) if isinstance(l, Constant) else None
                    cr = self.const_value(r) if isinstance(r, Constant) else None
                    if cr in small and self._bits(fi, l) >= 64:
                        continue
                    if cl in small and self._bits(fi, r) >= 64:
                        continue
                    if not self.tainted.get(self.val(fi, l) or -1) and not self.tainted.get(self.val(fi, r) or -1):
                        continue
                    return False
                if d.type in (BinaryType.ANDAND, BinaryType.OROR):
                    for side in (d.variable_left, d.variable_right):
                        sx = self.val(fi, side)
                        if sx is not None and self.tainted.get(sx) and not self._is_presence(fi, side, small, depth + 1):
                            return False
                    continue
            return False
        return bool(fi.defs.get(getattr(cvar, "name", None)))

    def presence_compares(self):
        """Edges (word operand -> comparison result) of comparisons against 0, 1 or 2 where the
        operand carries 64 or more bits of a word: the result tells only whether a word exists."""
        cut = set()
        small = {0, 1, 2}
        for fi in self.flist:
            for n in fi.nodes:
                for op in n.irs:
                    if not isinstance(op, Binary) or op.type not in (
                            BinaryType.EQUAL, BinaryType.NOT_EQUAL, BinaryType.LESS, BinaryType.GREATER,
                            BinaryType.LESS_EQUAL, BinaryType.GREATER_EQUAL):
                        continue
                    l, r = op.variable_left, op.variable_right
                    for a, b in ((l, r), (r, l)):
                        cb = self.const_value(b) if isinstance(b, Constant) or (
                            isinstance(b, StateVariable) and b.is_constant) else None
                        if cb in small and self._bits(fi, a) >= 64:
                            x, y = self.val(fi, a), self.val(fi, op.lvalue)
                            if x is not None and y is not None:
                                cut.add((x, y))
        return cut

    # -- lock guards --------------------------------------------------------------------------
    def _branch_exits(self, start):
        """Every path from start reverts or returns without a write or call (an early exit)."""
        seen, stack = set(), [start]
        while stack:
            n = stack.pop()
            if n in seen:
                continue
            seen.add(n)
            if len(seen) > 60:
                return False
            if self._aborts(n):
                continue
            for op in n.irs:
                if isinstance(op, (InternalCall, HighLevelCall, LowLevelCall, LibraryCall, Send, Transfer)):
                    return False
                if isinstance(op, SolidityCall) and op.function.name.startswith("sstore"):
                    return False
                lv = getattr(op, "lvalue", None)
                if isinstance(lv, StateVariable) or isinstance(lv, ReferenceVariable) and isinstance(
                        lv.points_to_origin, StateVariable):
                    return False
            if n.type == NodeType.RETURN or not n.sons:
                continue
            stack.extend(n.sons)
        return True

    def _lock_guards(self, fi):
        """{guard node: {storage value ids read by its condition}} for exits that skip the rest."""
        memo = self._guard_memo.get(fi.fid)
        if memo is not None:
            return memo
        out = {}
        for (node, v, op, kind) in fi.conds:
            if v is None:
                continue
            if kind == "branch":
                t, f = node.son_true, node.son_false
                if not ((t is not None and self._branch_exits(t)) or (f is not None and self._branch_exits(f))):
                    continue
            svs = {y for y in self._local_closure(fi, {v}, 2000) if self.Vk[y][0] == "S"}
            # a condition may read the lock through a call (a view helper)
            for y in self._local_closure(fi, {v}, 2000):
                for cs, pos in self._lval_site.get(y, ()):
                    if cs.fi is fi:
                        D = set()
                        self._site_srcs(cs, pos, D)
                        svs |= {d for d in D if self.Vk[d][0] == "S"}
            if svs:
                out[node] = svs
        self._guard_memo[fi.fid] = out
        return out

    # -- other entropy-like values ------------------------------------------------------------
    def other_entropy(self):
        """Block fields, gasleft, blockhash, msg.sender and tx.origin that reach a hash or a
        modulo. Reported when they meet a word-derived operand there (mixed into a seed or a
        selection) or, for block entropy (prevrandao, blockhash, gasleft), wherever they reach."""
        sinks = []
        for fi in self.flist:
            if fi.fid not in self.reach:
                continue
            for n in fi.nodes:
                for op in n.irs:
                    is_hash = (isinstance(op, SolidityCall) and op.function.name.startswith(HASH_FUNCS)) or (
                        isinstance(op, LibraryCall) and getattr(op.function, "name", "").startswith("hash")
                        and getattr(op.destination, "name", "") == "EntropyLib")
                    is_mod = isinstance(op, Binary) and op.type == BinaryType.MODULO
                    if not (is_hash or is_mod):
                        continue
                    if isinstance(op, LibraryCall):
                        ops_ = [self.val(fi, a) for a in op.arguments]
                    elif is_mod:
                        ops_ = [self.val(fi, op.variable_left), self.val(fi, op.variable_right)]
                    else:
                        ops_ = [self.val(fi, a) for a in op.arguments]
                        # keccak over abi.encode: the encoded values
                        for a in op.arguments:
                            for d in fi.defs.get(getattr(a, "name", None), []):
                                if isinstance(d, SolidityCall) and d.function.name.startswith("abi.encode"):
                                    ops_ += [self.val(fi, x) for x in d.arguments]
                    ops_ = [x for x in ops_ if x is not None]
                    sinks.append((fi, n, "hash" if is_hash else "modulo", ops_))
        out = []
        kinds = ENTROPY_SV | SENDER_SV | {"gasleft", "blockhash", "blobhash"}
        block_entropy = {"block.prevrandao", "block.difficulty", "blockhash", "gasleft", "blobhash"}
        for fi, n, kind, ops_ in sinks:
            # sources inside the function, or returned by a call it makes (summaries)
            found = defaultdict(set)
            for o in ops_:
                seen = {o}
                stack = [o]
                while stack:
                    x = stack.pop()
                    k = self.Vk[x]
                    if k[0] == "SV" and k[1] in kinds:
                        found[k[1]].add(o)
                        continue
                    if k[0] == "S":
                        continue
                    nxt = set(fi.deps.get(x, ()))
                    for cs, pos in self._lval_site.get(x, ()):
                        D = set()
                        nxt |= self._site_srcs(cs, pos, D)
                        nxt |= {d for d in D if self.Vk[d][0] == "SV"}
                    for y in nxt:
                        if y is not None and y not in seen and (self.Vk[y][0] in ("SV",) or self.Vk[y][1] == fi.fid):
                            seen.add(y)
                            stack.append(y)
            for k, hit in found.items():
                mixed = any(self.tainted.get(o) == "W" for o in ops_)
                if mixed or k in block_entropy:
                    st = Site(fi, n)
                    out.append({"source": k, "sink": kind, "mixed_with_word": bool(mixed), **st.as_dict()})
        seen, uniq = set(), []
        for o in out:
            key = (o["source"], o["file"], o["line"], o["sink"])
            if key not in seen:
                seen.add(key)
                uniq.append(o)
        return uniq

    # -- facts --------------------------------------------------------------------------------
    def var_name(self, x):
        k = self.Vk[x]
        if k[0] == "S":
            return f"{k[1]}.{k[2]}"
        return f"{k[0]}:{k[1]}"

    def facts(self):
        D = self.decisions()
        W = self.writers()
        cls = {f"{k}.{fi.f.full_name}": c for k, fi, c in self.entry_list}
        player = {e for e, c in cls.items() if c == "PLAYER"}
        decisions = []
        ids = defaultdict(int)
        input_writers = {}
        written_inputs = set()
        for d in sorted(D, key=lambda d: (d["file"], d["function"], d["line"], d["kind"], d["text"])):
            base = f"{d['file']}::{d['function']}::{d['kind']}::{d['text']}"
            ids[base] += 1
            did = base if ids[base] == 1 else f"{base}#{ids[base]}"
            ins = sorted(self.identity_inputs(d))
            names = []
            for v in ins:
                nm = self.var_name(v)
                names.append(nm)
                if self.Vk[v][0] == "S" and nm not in input_writers:
                    ws = sorted(W.get(v, ()))
                    input_writers[nm] = {"all": ws, "player": [w for w in ws if w in player or w.startswith("ANY.")],
                                         "vid": v}
                if self.Vk[v][0] == "S":
                    written_inputs |= set(input_writers[nm]["player"])
            decisions.append({"id": did, "function": d["function"], "file": d["file"], "line": d["line"],
                              "kind": d["kind"], "text": d["text"], "level": d["level"], "inputs": names})
        input_vids = {v["vid"] for v in input_writers.values()}
        guards = {}
        for key, fi, c in self.entry_list:
            if c != "PLAYER":
                continue
            name = f"{key}.{fi.f.full_name}"
            eg = self.entry_guards(fi)
            for v in input_vids:
                if v in eg:
                    guards.setdefault(self.var_name(v), {})[name] = sorted(self.var_name(x) for x in eg[v])
        entries = []
        for key, fi, c in self.entry_list:
            name = f"{key}.{fi.f.full_name}"
            entries.append({"entry": name, "class": c, "signature": fi.f.solidity_signature,
                            "contract": key, "writes_input": name in written_inputs,
                            "payable": bool(fi.f.payable)})
        srcs = [{k: v for k, v in s.items() if k != "vid"} for s in self.source_list]
        return {
            "version": FACTS_VERSION,
            "sources": srcs,
            "other_entropy": self.other_entropy(),
            "entries": entries,
            "decisions": decisions,
            "inputs": {k: {"all": v["all"], "player": v["player"], "guards": guards.get(k, {})}
                       for k, v in sorted(input_writers.items())},
            "entropy_storage": sorted(self.var_name(x) for x in (self.entropy_vars or ())),
            "selection_storage": sorted(self.var_name(x) for x, l in self.tainted.items()
                                        if self.Vk[x][0] == "S" and l == "S"),
            "amount_sinks": len(self.amount_sinks),
            "unresolved": [{"kind": u[0], **u[1], "why": u[2]} for u in self.unresolved],
            "errors": sorted(set(self.errors)),
            "notes": sorted(set(self.notes)),
            "functions": len(self.flist),
        }


    # -- context-aware call closure -----------------------------------------------------------
    def callees_in_ctx(self, cs, sig, hs):
        """[(callee, callee's signature context, helper site)] that call site cs reaches when the
        enclosing entry's calldata has signature `sig` and the enclosing function was entered from
        helper call site `hs` (None outside a dispatch helper)."""
        if self.helper_sites.get(id(cs)):
            return [(g, sig, id(cs)) for g in cs.static_callees]
        if cs.ctx_dep and hs is not None:
            cands = list(self.ctx_callees.get((id(cs), hs), ()))
        else:
            cands = list(cs.callees)
        out = []
        for g in cands:
            tags = cs.msgdata_sig.get(g.fid)
            if tags is not None and sig is not None and sig not in tags:
                continue
            keeps = cs.kind in ("internal", "library") or self._preserves_sender(cs, g)
            out.append((g, sig if keeps else g.f.solidity_signature, None))
        return out

    def entry_closure(self, fi):
        """Functions an entry reaches, with call contexts respected (forwarded calldata reaches
        only the callee of the entry's own selector; a dispatch helper only its site's targets)."""
        start = (fi.fid, fi.f.solidity_signature, None)
        seen = {start}
        stack = [start]
        while stack:
            fid, sig, hs = stack.pop()
            for cs in self.flist[fid].calls:
                for g, s2, h2 in self.callees_in_ctx(cs, sig, hs):
                    st = (g.fid, s2, h2)
                    if st not in seen:
                        seen.add(st)
                        stack.append(st)
        return {x[0] for x in seen}

    def direct_writes(self, fi):
        out = set()
        for w in fi.writes:
            info = self._winfo.get(id(w))
            if info is not None:
                out |= info["targets"]
        return out


    def entry_guards(self, fi):
        """{storage value id written: storage values read by early-exit guards that dominate
        every write of it reachable from entry fi (empty set = some write is unguarded)}."""
        out = {}
        start = (fi.fid, fi.f.solidity_signature, None, frozenset())
        seen = {start}
        stack = [start]
        while stack:
            fid, sig, hs, gs = stack.pop()
            g_fi = self.flist[fid]
            guards = self._lock_guards(g_fi)

            def dom(n):
                acc = set()
                for g, svs in guards.items():
                    if g is not n and g in n.dominators:
                        acc |= svs
                return acc

            for w in g_fi.writes:
                info = self._winfo.get(id(w))
                if info is None:
                    continue
                here = gs | dom(w[4])
                for t in info["targets"]:
                    out[t] = here if t not in out else (out[t] & here)
            for cs in g_fi.calls:
                here = None
                for g, s2, h2 in self.callees_in_ctx(cs, sig, hs):
                    if here is None:
                        here = frozenset(gs | dom(cs.node))
                    st = (g.fid, s2, h2, here)
                    if st not in seen and len(seen) < 200000:
                        seen.add(st)
                        stack.append(st)
        return out

def source_digest(root: Path) -> str:
    h = hashlib.sha256()
    inputs = sorted((root / "contracts").rglob("*.sol")) + sorted((root / "scripts/layout/golden").glob("*.json"))
    inputs.append(root / "deployments" / "eip170.json")
    for p in inputs:
        h.update(str(p.relative_to(root)).encode())
        h.update(p.read_bytes())
    h.update(Path(__file__).read_bytes())
    return h.hexdigest()


def compute_facts(out: Path, root: Path = ROOT, cache: Path | None = None):
    """Facts for a build directory, cached by source digest (the analysis takes minutes)."""
    digest = source_digest(root)
    cache = cache or (out / "rng-flow-facts.json")
    if cache.is_file():
        data = json.loads(cache.read_text())
        if data.get("digest") == digest:
            return data
    sys.setrecursionlimit(20000)
    sl = load_slither(root, out)
    flow = Flow(sl, root).analyze()
    data = flow.facts()
    data["digest"] = digest
    cache.write_text(json.dumps(data, indent=1, sort_keys=True))
    return data


def main(argv=None):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("out", type=Path, help="Foundry output built with --build-info")
    ap.add_argument("--root", type=Path, default=ROOT)
    ap.add_argument("--json", type=Path, help="write the facts here")
    args = ap.parse_args(argv)
    data = compute_facts(args.out.resolve(), args.root.resolve(), cache=args.json)
    print(json.dumps({k: (len(v) if isinstance(v, (list, dict)) else v) for k, v in data.items()}, indent=1))
    return 1 if data["errors"] or data["unresolved"] else 0


if __name__ == "__main__":
    sys.exit(main())

