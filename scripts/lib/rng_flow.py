#!/usr/bin/env python3
"""Whole-source randomness-flow analysis over SlithIR.

The analysis answers, for the deployed EIP-170 profile, which program points a VRF word (or a
value derived from it) selects with, which values feed those selections, which externally
callable entries can write them, and under which guard facts each selection and each write runs.
It widens every flow it cannot follow precisely and reports every raw storage access, transient
slot or call target it cannot resolve as UNRESOLVED instead of dropping it.

Stages (see docs/TESTING.md, "Randomness completeness gates"):

1. entries: every externally callable state-changing function of every deployed contract (and of
   the contracts a deployed constructor creates into an immutable), with the caller class derived
   from the sender checks that dominate its effects;
2. sources: the coordinator callback's word parameter, found from the callback's coordinator check,
   plus every other entropy-like value (block fields, gasleft, msg.sender/tx.origin in a hash);
3. taint: three levels (word, stored selection, quantity), each crossing storage; parameter taint
   with per-position return summaries; cross-contract and delegate binding; inline assembly with
   slot resolution, transient slots and memory shared with Solidity objects; implicit flow through
   control dependence, including the storage a callee writes under a word branch and a stored value
   chosen by the conditions the definitions of the locals it passes run under (`x = c ? 1 : 2;
   S = x;`: those conditions enter S as control edges; an amount's do not). Values that cross
   a call boundary other than by a plain return: a tuple written whole (abi.decode) reaches each
   element read from it; an assembly `return` in a helper (or a helper's helper) is the frame's
   result at every call that runs it; what a callee leaves in a memory array or struct argument
   is a per-parameter out summary bound at each call site; raw calldata reads (calldataload,
   calldatacopy, msg.data's length or slices) see the frame's whole calldata, a player entry's
   being the input `CALLDATA:<entry>##raw`. Whether a call reverts: every value its callee closure
   reads (dispatch helpers resolved per calling site), with the gas left and outside state; a
   `try` is a branch on that outcome whose clauses depend on it (and, when a clause returns,
   breaks, continues or always reverts, so does everything the statement after the `try` reaches;
   a modifier that can exit without running `_` is an error), and the success flag of a
   low-level or assembly call and a `send` result carry it. Where every failure arm first calls
   MineFlipGas.rethrowGasFailure on the revert data (out-of-gas and the work-bound refusals are
   re-raised), the outcome carries only the callee's explicit revert summary instead: the
   conditions of requires and aborting branches, the operands of operations that panic, outside
   calls, the checked outcomes of its own low-level calls, through its callees. Top-level
   `swallow_sites` lists every call whose failure the caller can survive:
   {"<file>:<line>:<function>:<text>": {"gas_reraise": "full" | "refusal-only" | "none",
   "summary": "explicit" | "coarse", "admitted_budget": "unknown"}}. `swallow_arm` classifies each
   site's failure arm: "break-only" when every arm (the catch clauses, or the arm `if (!ok)` takes)
   writes no storage, emits nothing, makes no outside or effectful call, ends every path that does
   not revert in a loop break, the flag reaches nothing but the failure branch, and the values the
   arm sets reach no effect but the miner's bounty (each listed in `effects` as
   `bounty:<file>:<line>`: by data only its amount argument, and no word data the arm brings reaches
   its arguments); else "unknown" with the reasons in `why`. Such a
   failure only moves where the miner's chunk ends or reverts the whole transaction;
4. decisions: branches, indexes, raw slots, call targets, outside-call arguments and stores that a
   tainted value reaches, and untainted branches that control a word-derived definition, store,
   return or call; each with its windows (the guard facts on every path to it) and its identity
   inputs (the leaves of its backward slice: storage with the buffer side of each read, block and
   caller values, gas, and the calldata of player entries). A word branch that decides whether a
   higher-level step runs takes that step's level. Per decision the facts also carry:
   - `controls`: the decisions this branch, control or require decision decides (positions in
     the facts' `decisions` list; see `_controls`): the decisions in its control-dependent region
     (nested branches, the whole call closure of every call there, a `try`'s callee closure; nodes
     that can only end in a revert excluded), every decision a value it decides reaches (results
     of an arm, ternaries, loop-carried values, returns to the callers, memory arguments; calls
     and returns matched, storage ends the walk), and, for an abort guard inside a frame that
     reverts alone (a `try` callee, a low-level callee whose failure does not revert the
     caller), everything that frame does. `controls_writes`: the storage written in all of that,
     plus `OUTSIDE:<file>:<line>:<text>` for each outside call or ETH transfer. Both "unknown" when
     a closure makes an internal function-pointer call, and for a control decision that decides
     nothing; [] for other kinds;
   - `key_inputs`/`key_mixed` (store, index, slot) and `value_inputs`/`value_mixed` (store): the
     identity inputs of the key and of the stored value, and the inputs a data edge mixes into word
     data on that side; "unknown" for a store whose key and value cannot be told apart (an
     assembly store at a computed slot, a whole struct). A write through a storage pointer counts
     the pointer (the key it was taken at) as key;
   - `chunk_break_inputs`: the identity inputs that reach the decision only through the chunk
     conditions (the failure branch and the branches inside the arm of every break-only swallow
     site of GameMiner._mineFlip, the dispatch loop's branches and the gas meter's admission
     checks whose arms `chunk_stop_arms` shows stop-only, less any condition another site
     shares) as conditions, or through a memory-argument edge that only merges other callers'
     arguments (a callee that never writes the argument, or whose writes the site's out summary
     carries; the gas meter handed to every helper is the main one), and where an equality test on a constant-return selector
     (`action == MinerAction.X`, every return of the callee an enum constant) takes only the
     guards of X's return sites: the
     inputs of a second slice over the graph with the control edges out of those conditions cut
     (a value defined, or a call made, under one; their data uses stay) are subtracted. An input
     with any path that avoids those edges stays out; a decision on a chunk condition itself
     reaches all its inputs through it;
   - `amount_sink` (store): true when every write is an accumulation, or a product or quotient of
     live amounts, whose other leaves are only the destination's old value, into an integer, and
     every value on the amounts' data slice is an integer not named as an id, key, index, owner,
     flag, slot or cursor (the key of a mapping read is not part of the value read); false when
     not, and for a counter or cursor (every change adds a constant: `++pos` and stores of it);
     "unknown" when a type is not known, the slice is too large, the roles are unknown, a
     condition chose the value (a definition on its way, or an added operand, runs under a branch
     or loop condition), or a word or stored-selection decision reads the stored variable (other
     than an accumulation into it).
     `amount_arg` (outside-call-arg): the same test on every word-carrying argument;
   - `window_requests`: the request functions (keys of `requests`) whose word the decision may
     consume or under whose window it may run. Every request's word is stored in the one slot
     rngWordCurrent, so which request a word answered is state: every request is listed;
   - `outcome_dependent` (store): {position of a branch, control or require decision whose
     `controls` lists the store: true}. Every such decision either decides whether the store runs
     or reaches the stored value, key or a condition over it; false is never claimed;
   - `operands_cmp`: for a branch, control or require decision whose condition is one comparison
     (through `!`, copies and single definitions; at every site the same operator), {"op",
     "negated", "left", "right"}; for a conjunction or disjunction the two operands are the sides
     (op "&&" / "||"), and any other condition is a truth test of one value (op "truth", the value
     on the left, a constant on the right); per side "const", "inputs" (the side's identity inputs),
     "mixed" (inputs a data edge brings into word-derived data on that side), "level" (its taint
     level), "word_data" (word data reaches it through data edges) and "word_free" (no word
     reaches it at all: its level is null; only this one says word-free); "unknown" for a `try`,
     a condition Slither split, or sites with different operators.
   Top level, `chunk_stop_arms`: {site: {"kind": "admission" | "dispatch-break", "arm":
   "stop-only" | "unknown", "writes", "why"}} for every branch on MineFlipGas.canRun (the arm
   taken on refusal) and every branch of the miner's dispatch loop with an arm that ends in a
   break: stop-only when the arm does not rejoin the other branch (or rejoins only where nothing
   but the function's return runs: no write, event, loop or effectful call; `rejoins_at_return`),
   emits nothing, makes no outside or effectful call except an accumulator flush (`flushes`: a
   call passing only a local whose every definition is a constant or adds a non-constant amount
   to itself, made with it again outside the arm at normal completion), and writes only storage
   the function reads back (the cursor or progress word the next call resumes from). `meter_sinks`: {"decisions": positions, "storage": names},
   where a gas meter value (MineFlipGas.Meter values, their fields, what callees leave in them,
   values computed in MineFlipGas) reaches through data alone (data edges and data-only callee
   summaries), stopping at chunk conditions; the
   gate refuses a gas or crank-calldata row as chunk timing on any decision listed there.
   `chunk_heads`: {value: class} for the values that carry where a chunk stopped: in a loop (each
   inner loop on its own) a chunk condition can leave, a variable the loop carries (a local, or a
   field of a memory struct or array, a callee's write into it included) whose start is per-call
   (a literal, a zero declaration, a parameter, a call result) carries the stop in the loop and
   after it; one whose start loads a resume slot (storage, a getter of it, a storage-pointer
   field, a struct parameter field the caller fills so, or a position the caller hands in and
   writes back from the return) that the loop writes back (at every exit, or in step with each
   definition) carries it only after the loop (inside, it is the global position), and its start
   (where the previous call stopped) carries it in what reads it before the loop (`<value>@start`;
   not a packed word a position is decoded from, whose position covers it); a callee that carries
   the stop into a memory argument field carries it into the caller's later reads of that field;
   a memory argument no callee writes comes back unchanged. `chunk_head_workers`: {value: the miner's dispatch targets whose closure holds its
   function}, where the gate looks for a resumption. Per decision, `chunk_local_reach` lists the carrying values
   that reach it through data or the conditions it is defined under (the identity graph without
   the cut edges into chunk conditions; not through storage or another chunk condition; chunk
   conditions and the meter library are not counted), `chunk_stop_workers` the miner's dispatch
   targets holding a chunk condition whose cut heads its slice reaches (`*` for the miner's own),
   through the gas meter and the selector guards but not through storage or another cut edge
   (both walks match calls and returns: a callee hands a value back through a memory argument
   or, for the stop sets, its return only to the call that entered it; a worker's stop stays in
   that worker's call and leaves it only through the result the miner reads, never through the
   miner's own gas meter: a later pass's admission is that pass's chunk condition),
   `chunk_run_workers` the dispatch
   targets whose closure runs it (`*` when the miner's own frame runs it: every crank call).
   `write_leaves`: {writer: {input: {"key": leaves, "value": leaves, "control": leaves}
   or "unknown"}}, the leaves of the key and value slices of every write of the input in the
   writer's call closure, and of the conditions deciding whether such a write happens (see
   _write_leaves), named like decision inputs (calldata only the writer's own: the write runs in
   its transaction). For the crank, msg.sender is its caller only where it is read in the crank's
   own call frame; the selection's caller (the mid-day credit guard) is followed per use, and the
   writes only the RequestMidday dispatch targets reach are listed apart in `midday_writes`
   and those of the miner's bounty credit (its callee's closure, bound with the caller's wallet
   ID) in `bounty_writes` (same shape; a callee shared with other crank paths stays in
   write_leaves without the bounty's arguments). An abort in a frame that reverts alone decides
   only that frame's writes; the inputs of an abort that reverts the whole crank call are listed
   as "abort" (not "control") for every crank write. In the miner's loop a condition that only
   decides whether a later pass runs in this call (through the loop's back edge: each pass
   reselects its action from state, so the work moves to the next call) or that reaches a node
   only past a chunk condition's stop is chunk timing (_miner_core_ctrl), and which worker a pass
   dispatches is decided by the selector's guards of the actions that encode it (the miner's
   if-chain over the action is implied by the action); those guards only admit the action
   (whether, and before which other action, it runs in this call) and are listed apart as
   "admission" when the action commutes with every other selectable action (Bernstein over the
   dispatch targets' write and read sets; the conflicting pairs are `selection_conflicts`),
   otherwise they stay control. `action_phase`: {miner action: phases} from the path conditions
   of the selector's return sites (TERMINAL, IN_WINDOW: while a word is pending or unconsumed,
   PRE_REQUEST: complete with no request, AT_REQUEST: the request actions' own dispatches);
   `var_writer_phases`: {crank-written variable: phases of its writers}; `in_window_guard_leaves`:
   {leaf the selector reads on an IN_WINDOW return path: a player entry other than the crank
   writes it}; per decision
   `action_phases`: the phases of the passes whose call graph reaches it. `gas_routes`: {"<view>:<crank entry>":
   {variable: route kinds}} for every crank write whose control, key or value lists the gas left
   or the gas multiplier: "meter" (a MineFlipGas sizing result: a child budget, the gas available),
   "bounded:<route>" (a bounded or low-level call's success or result, by route; "bounded:reraise"
   for a pass-through; "deferral:<route>"; "chunk" for the miner's dispatch; "bounty" for the
   miner's unpaid attempt gas), "midday" (the selection's
   midday eligibility read), "subwork" (no marker: a callee result that carries where it
   stopped), "none" (no route found);
5. writers: per input, the entries that can write it, with the guard facts common to every write,
   the writes reachable without the crank, and the buffer side of every write;
6. requests: every function that reaches the coordinator request, with the seals that dominate it
   and the guard facts at it.

Guard facts come from a three-valued evaluation of each condition under one assumption about a
latch (the daily lock, the game-over latch, the request-session and completion bits), with view
helpers inlined: a branch region excludes every assumption under which its condition takes the
other branch. The read-consumer stage is recognised from `_rngConsumerStage` comparisons.

Precision limits (each widens the result):

- locals are flow-insensitive per function; memory structs are field-sensitive only for fields
  written in the same function;
- callee parameter taint is the union over call sites; return values use per-position summaries;
  a backward slice through a parameter reaches every caller's argument;
- storage is variable-level except for the buffer side of reads; a raw slot access covers every
  variable in its slot (from the layout goldens); instances of one contract share a domain;
- a call whose target is not a fixed protocol address binds to the deployed contracts of its
  declared type, else to every deployed function with the same selector and to outside state;
- forwarded calldata reaches only the callee with the entry's own selector; a dispatch helper
  (target and payload passed in) keeps each calling site's own targets.

One comparison is not a decision: a value computed from recorded words, a seed or a hash alone
(64 or more bits after shifts and masks) compared with 0, 1 or 2 only tests that a word exists
(a conjunction or disjunction only when every operand is such a test).

Slither splits a condition or a `try` call that holds a ternary into IF / EXPRESSION / ENDIF; the
ENDIF then branches. Such a split condition is one branch on the condition each arm computes, and a
split `try` keeps its clauses depending on one outcome for every copy of the call.

Tripwires (errors or unresolved, which fail the gates): a tuple element read with no producer; a
`try` without an outside call; a CATCH node under anything but a TRY or a split `try`; any other
node with two or more sons that is not an IF, a loop condition, a TRY or a split condition; an
externally callable function with a declared result that no return, no assignment of the named
result and no assembly `return` supplies while it makes calls.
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


FACTS_VERSION = 3


def sum_or(ms):
    out = 0
    for m in ms:
        out |= m
    return out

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
                                        Unary, Length)
from slither.slithir.variables import (Constant, ReferenceVariable, TemporaryVariable,  # noqa: E402
                                       TupleVariable)

ENTROPY_SV = {"block.prevrandao", "block.difficulty", "block.timestamp", "block.number",
              "block.coinbase", "block.basefee", "block.blobbasefee", "tx.gasprice"}
SENDER_SV = {"msg.sender", "tx.origin"}
HASH_FUNCS = ("keccak256(", "sha256(", "ripemd160(")
REQUIRE_FUNCS = ("require(", "assert(")
YUL_CALLS = {"call", "delegatecall", "staticcall", "callcode"}


class _Bits:
    """A 256-bit value of which some bits are known: `mask` marks them, `val` holds their values."""

    __slots__ = ("mask", "val")
    ALL = (1 << 256) - 1

    def __init__(self, mask, val):
        self.mask = mask & _Bits.ALL
        self.val = val & self.mask

    @staticmethod
    def of(x):
        if isinstance(x, bool):
            return _Bits(_Bits.ALL, int(x))
        if isinstance(x, int):
            return _Bits(_Bits.ALL, x)
        if isinstance(x, _Bits):
            return x
        return _Bits(0, 0)

    def norm(self):
        return self.val if self.mask == _Bits.ALL else (None if self.mask == 0 else self)

    @staticmethod
    def binop(name, a, b):
        A, B = _Bits.of(a), _Bits.of(b)
        ALL = _Bits.ALL
        if name in ("EQUAL", "NOT_EQUAL"):
            if a is None or b is None:
                if (a is None and A.mask == 0) or (b is None and B.mask == 0):
                    return None
            if isinstance(a, bool) or isinstance(b, bool):
                if isinstance(a, bool) and isinstance(b, bool):
                    return (a == b) if name == "EQUAL" else (a != b)
                return None
            known = A.mask & B.mask
            if (A.val ^ B.val) & known:
                eq = False
            elif A.mask == ALL and B.mask == ALL:
                eq = True
            else:
                return None
            return eq if name == "EQUAL" else not eq
        if name in ("LESS", "GREATER", "LESS_EQUAL", "GREATER_EQUAL"):
            if A.mask != ALL or B.mask != ALL or isinstance(a, bool) or isinstance(b, bool):
                return None
            x, y = A.val, B.val
            return {"LESS": x < y, "GREATER": x > y, "LESS_EQUAL": x <= y, "GREATER_EQUAL": x >= y}[name]
        if isinstance(a, bool) or isinstance(b, bool):
            return None
        if name == "AND":
            r = _Bits((A.mask & B.mask) | (A.mask & ~A.val) | (B.mask & ~B.val), A.val & B.val)
        elif name == "OR":
            r = _Bits((A.mask & B.mask) | (A.mask & A.val) | (B.mask & B.val), A.val | B.val)
        elif name == "CARET":
            r = _Bits(A.mask & B.mask, A.val ^ B.val)
        elif name in ("LEFT_SHIFT", "RIGHT_SHIFT"):
            if B.mask != ALL or B.val > 256:
                return None
            s = B.val
            if name == "LEFT_SHIFT":
                r = _Bits((A.mask << s) | ((1 << s) - 1), A.val << s)
            else:
                r = _Bits((A.mask >> s) | (ALL ^ (ALL >> s)), A.val >> s)
        elif name in ("ADDITION", "SUBTRACTION", "MULTIPLICATION", "DIVISION", "MODULO"):
            if A.mask != ALL or B.mask != ALL:
                return None
            x, y = A.val, B.val
            if name in ("DIVISION", "MODULO") and y == 0:
                return None
            r = _Bits(ALL, {"ADDITION": x + y, "SUBTRACTION": x - y, "MULTIPLICATION": x * y,
                            "DIVISION": x // y if y else 0, "MODULO": x % y if y else 0}[name])
        else:
            return None
        return r.norm()

    @staticmethod
    def cast(t, x):
        if x is None:
            return None
        m = re.fullmatch(r"uint(\d*)", t) or re.fullmatch(r"bytes(\d+)", t)
        if t == "bool":
            if isinstance(x, bool):
                return x
            X = _Bits.of(x)
            return None if X.mask != _Bits.ALL else bool(X.val)
        if m:
            w = int(m[1] or 256) * (8 if t.startswith("bytes") else 1)
            if isinstance(x, bool):
                return None
            X = _Bits.of(x)
            if t.startswith("bytes"):
                return X.norm() if w == 256 else None
            low = (1 << w) - 1
            return _Bits(X.mask | (_Bits.ALL ^ low), X.val & low).norm()
        return x if t.startswith("uint") else None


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


_NODE_TEXT = {}   # id(node) -> text for synthetic branch nodes (a condition Slither split at a ternary)


class Site:
    """A program point: function key, source line, short expression text."""

    __slots__ = ("fkey", "file", "line", "text", "decl")

    def __init__(self, fi, node):
        sm = node.source_mapping
        self.fkey = fi.key
        self.file = rel(sm.filename.absolute)
        self.line = sm.lines[0] if sm.lines else 0
        text = " ".join(str(_NODE_TEXT.get(id(node)) or node.expression or node.type).split())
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
        self.sdeps = defaultdict(set)  # summary-only edges (callee writes into field-bound arguments)
        self.outparams = []            # memory reference parameters a callee can write through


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
        self.data_var = None
        self.ext_label = None
        self.asmret = None        # synthetic result of a call to a helper that returns in assembly
        self.outs = []            # (param index, value id): what the callee leaves in a memory argument
        self.ok_vid = None        # outcome of a `try` call, or an assembly call's success flag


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
        self.slice_ctrl = os.environ.get("RNG_SLICE_CTRL", "returns")
        self.enc_ops = {}                  # (fid, id(op)) -> abi.encode* operation
        self.param_binds = defaultdict(set)  # (fid, param index) -> [(caller FInfo, IR variable)]
        self._evdefs_memo = {}
        self._evret_memo = {}
        self._evloc_memo = {}
        self._ev_budget = 0
        self._gfacts_memo = {}
        self._bfacts_memo = {}
        self._mgr_memo = {}
        self._uses_memo = {}
        self._chain_memo = {}
        self._wk_memo = {}
        self._anc_memo = {}
        self._closure_memo = {}
        self._src_vids = set()
        self.data_tainted = set()
        self._data_reach = None
        self._callop_memo = {}
        self._fwd_slice = None
        self._reach_memo_data = {}
        self.bwd_data = {}
        self._field_index = None
        self._sv_types = None
        self._callers = None
        self._ffw = None
        self._reach_memo_key = {}
        self.bwd_key = {}
        self._nfacts_memo = {}
        self.noreturn = set()
        self.asm_return_fids = set()
        self.RevDeps = {}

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
        # Contracts a deployed constructor creates (`x = new C(...)` into an immutable) are
        # deployed instances too: key `<creator>.<variable>`. Instances of one contract share a
        # storage domain (their writes are merged, a widening).
        self.instance_of = {}          # (creator key, immutable name) -> instance key
        self.domain_contract = {}
        for key, c in list(self.key2c.items()):
            for f in c.functions:
                if not f.is_constructor:
                    continue
                made = {}
                for n in f.nodes:
                    for op in n.irs:
                        if isinstance(op, NewContract):
                            syms = [str(a.value) for a in op.arguments if isinstance(a, Constant)
                                    and re.fullmatch(r"[A-Z][A-Z0-9]{1,7}", str(a.value))]
                            made[getattr(op.lvalue, "name", None)] = (op.contract_created, syms)
                        elif isinstance(op, (Assignment, TypeConversion)) and isinstance(op.lvalue, StateVariable):
                            src = op.rvalue if isinstance(op, Assignment) else op.variable
                            cc, syms = made.get(getattr(src, "name", None), (None, []))
                            if cc is not None and op.lvalue.is_immutable:
                                # named by its token symbol when the constructor passes one
                                ik = syms[0] if len(syms) == 1 and syms[0] not in self.key2c else f"{key}.{op.lvalue.name}"
                                self.key2c[ik] = cc
                                self.instance_of[(key, op.lvalue.name)] = ik
                                dom = cc.name.upper() + "_INSTANCES"
                                self.domain_contract[dom] = cc
                                self.c2key.setdefault(cc.name, dom)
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
        if isinstance(var, StateVariable) and var.is_immutable and var.contract is not None:
            ck = self.c2key.get(var.contract.name)
            ik = self.instance_of.get((ck, var.name))
            if ik is not None:
                return ik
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
        self._asm_returns()
        self._out_params()

    def _asm_returns(self):
        """An assembly `return` ends the whole call frame: the data it returns is the frame's
        return value, also when an internal helper (or a helper of a helper) executes it. A call
        to such a helper gets a synthetic result (`#asmret<idx>`) that flows into the caller's
        return; a call with results passes them on too."""
        flag = {fi.fid for fi in self.flist if fi.yul_return}
        changed = True
        while changed:
            changed = False
            for fi in self.flist:
                if fi.fid in flag:
                    continue
                if any(g.fid in flag for cs in fi.calls if cs.kind in ("internal", "library")
                       for g in cs.static_callees):
                    flag.add(fi.fid)
                    changed = True
        self.asm_return_fids = flag
        for fi in self.flist:
            for cs in fi.calls:
                if cs.kind not in ("internal", "library") or not any(g.fid in flag for g in cs.static_callees):
                    continue
                if not cs.lvals:
                    t = self.vid(("T", fi.fid, f"#asmret{cs.idx}", 0))
                    cs.lvals = [t]
                    cs.asmret = t
                fi.deps[self.ret_vid(fi)] |= set(cs.lvals)

    def _out_params(self):
        """A memory array or struct passed to an internal call is passed by reference: what the
        callee writes into it is the caller's after the call. Each such argument gets a synthetic
        value per call site (`#out<idx>.<i>`) bound to the callee's per-parameter out summary
        (keyed `(fid, ("out", i))` beside the return positions). A parameter bound field by field
        in the slice (_field_params) gets the edge in the summaries and the forward graph only."""
        for fi in self.flist:
            fi.outparams = [i for i, p_ in enumerate(fi.f.parameters)
                            if getattr(p_, "location", None) == "memory" and self._is_ref_type(getattr(p_, "type", None))]
        ffw = self._field_forwarding()
        for fi in self.flist:
            for cs in fi.calls:
                if cs.kind not in ("internal", "library"):
                    continue
                args = list(getattr(cs.op, "arguments", None) or [])
                for g in cs.static_callees:
                    for i in g.outparams:
                        if i >= len(args):
                            continue
                        a_ = args[i]
                        if isinstance(a_, ReferenceVariable):
                            a_, _fld = self._ref_root(fi, a_)
                        if not isinstance(a_, LocalVariable) or getattr(a_, "location", None) != "memory":
                            continue
                        x = self.val(fi, a_)
                        if x is None:
                            continue
                        o = self.vid(("T", fi.fid, f"#out{cs.idx}.{i}", 0))
                        if (i, o) not in cs.outs:
                            cs.outs.append((i, o))
                        (fi.sdeps if (g.fid, i) in ffw else fi.deps)[x].add(o)

    # -- IR walk ------------------------------------------------------------------------------
    def svid(self, domain, var):
        return self.vid(("S", domain, var.name))

    def sender_vid(self, fi):
        """msg.sender as read in fi: one leaf per function (named SV:msg.sender everywhere), so a
        crank's write facts can tell its own caller from the protocol contract that calls a
        function in another frame (_frame_fids)."""
        return self.vid(("SV", "msg.sender", fi.fid))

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
            if v.name == "msg.sender":
                return self.sender_vid(fi)
            if v.name == "msg.value":
                # the frame's value: summaries carry it like a leaf; the global graph binds it to
                # the caller's call value (_value_edges)
                return self.vid(("VAL", fi.fid))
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
        fi.tuple_reads = []               # (tuple name, position) read by Unpack or a returned tuple
        fi.yul_return = False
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
        # A Solidity memory object named in assembly shares the function's memory cell: what
        # assembly stores reaches the object's Solidity reads, and its Solidity contents reach
        # assembly loads.
        mem = self.vid(("L", fi.fid, "#mem"))
        declared = {id(v) for v in list(f.variables) + list(f.parameters) + list(f.returns)}
        for n in fi.yul_nodes:
            for op in n.irs:
                for r in list(getattr(op, "read", []) or []):
                    if isinstance(r, LocalVariable) and id(r) in declared and getattr(r, "location", None) == "memory":
                        x = self.val(fi, r)
                        if x is not None:
                            fi.deps[x].add(mem)
                            fi.deps[mem].add(x)
        # Positions returned by assembly `return` are unknown: every position takes them.
        for i in range(self.nret(fi)):
            fi.deps[self.ret_vid(fi, i)].add(self.ret_vid(fi))
        # A tuple element no call produces (abi.decode into a tuple writes the tuple as a whole)
        # takes the whole tuple; an element with no producer at all is an error.
        produced = {t for cs in fi.calls for t in cs.lvals}
        for name, i in fi.tuple_reads:
            t = self.vid(("T", fi.fid, name, i))
            if t in produced:
                continue
            whole = self.V.get(("L", fi.fid, name))
            if whole is not None and fi.defs.get(name):
                fi.deps[t].add(whole)
            else:
                self.errors.append(f"{fi.decl}: tuple element {name}[{i}] read with no producer")
        # `try`: a branch on whether its outside call succeeded (filled from the callee's revert
        # summary later; its arguments, target and the gas it gets are known now)
        for n in fi.nodes:
            if n.type != NodeType.TRY:
                continue
            cands = [cs for cs in fi.calls if cs.node is n and cs.kind in ("high", "low", "new")]
            if not cands:
                self.errors.append(f"{fi.decl}: try at line {Site(fi, n).line} without an outside call")
                continue
            cs = cands[-1]
            cs.ok_vid = self.vid(("L", fi.fid, f"#try{cs.idx}"))
            fi.deps[cs.ok_vid] |= {x for a in cs.args for x in a} | cs.target_vids | {self.vid(("SV", "gasleft"))}
            fi.conds.append((n, cs.ok_vid, cs.op, "try"))
        self._split_shapes(fi)
        self._field_split(fi)

    def _split_shapes(self, fi):
        """Slither rewrites a ternary inside a condition or a `try` call as IF / EXPRESSION /
        EXPRESSION / ENDIF and moves the branch to the ENDIF (which carries no condition) or, for a
        `try`, deletes the TRY node and hangs the CATCH clauses off the ENDIF. Both become one
        branch again: a split condition is a branch (kind "split") on a value taking the condition
        each arm computed; a split `try` (kind "try") anchors its clauses at those ENDIFs with one
        outcome for every copy of the call. Any other node with two or more sons, and a CATCH
        whose father is neither a TRY nor such an anchor, is an error."""
        fi.split_anchor = {}          # cond node -> ENDIF anchors whose sons branch on it
        catches = [n for n in fi.nodes if n.type == NodeType.CATCH
                   and not any(f.type == NodeType.TRY for f in n.fathers)]
        try_anchors = {f for c in catches for f in c.fathers}
        for a in try_anchors:
            if a.type != NodeType.ENDIF:
                self.errors.append(f"{fi.decl}: CATCH at line {Site(fi, a).line} under a {a.type} node")
        if try_anchors:
            lines = {Site(fi, a).line for a in try_anchors}
            cands = [cs for cs in fi.calls if cs.kind in ("high", "low", "new") and Site(fi, cs.node).line in lines]
            if not cands:
                self.errors.append(f"{fi.decl}: try at line {sorted(lines)} without an outside call")
            else:
                ok = self.vid(("L", fi.fid, f"#try{cands[0].idx}"))
                for cs in cands:
                    cs.ok_vid = ok
                    fi.deps[ok] |= {x for a in cs.args for x in a} | cs.target_vids
                fi.deps[ok].add(self.vid(("SV", "gasleft")))
                cnode = cands[0].node
                fi.split_anchor[cnode] = set(try_anchors)
                fi.conds.append((cnode, ok, cands[0].op, "try"))
        for n in fi.nodes:
            if len(n.sons) < 2 or n.type in (NodeType.IF, NodeType.IFLOOP, NodeType.TRY) or n in try_anchors:
                continue
            copies = list(n.fathers)
            vals = set()
            for c in copies:
                lasts = [o for o in c.irs if getattr(o, "lvalue", None) is not None]
                x = self.val(fi, lasts[-1].lvalue) if lasts else None
                if x is not None:
                    vals.add(x)
            if n.type != NodeType.ENDIF or not vals or len(vals) != len(copies):
                self.errors.append(f"{fi.decl}: node {n.type} at line {Site(fi, n).line} branches without a condition")
                continue
            v = self.vid(("L", fi.fid, f"#split{n.node_id}"))
            fi.deps[v] |= vals
            first = min(copies, key=lambda c: c.node_id)
            _NODE_TEXT[id(n)] = str(first.expression)
            fi.conds.append((n, v, None, "split"))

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

    def _rawcd(self, fi):
        """The call frame's raw calldata (bytes a read can reach beyond the declared parameters)."""
        return self.vid(("L", fi.fid, "#rawcd"))

    @staticmethod
    def _reads_msgdata(op):
        return any(isinstance(r, SolidityVariable) and r.name == "msg.data" for r in (getattr(op, "read", None) or []))

    def _op(self, fi, node, op):
        lv = getattr(op, "lvalue", None)
        if lv is not None and getattr(lv, "name", None):
            fi.defs[lv.name].append(op)
        if lv is not None and self._reads_msgdata(op) and not isinstance(
                op, (InternalCall, LibraryCall, HighLevelCall, LowLevelCall, InternalDynamicCall)):
            # a read of msg.data itself (its length, a slice, a decode) sees the raw calldata
            x = self.val(fi, lv)
            if x is not None:
                fi.deps[x].add(self._rawcd(fi))
        if isinstance(op, Condition):
            fi.conds.append((node, self.val(fi, op.value), op, "branch"))
            return
        if isinstance(op, Return):
            fi.returns_ops.append(op)
            vals = list(op.values)
            if len(vals) == 1 and isinstance(vals[0], TupleVariable) and self.nret(fi) > 1:
                for i in range(self.nret(fi)):
                    fi.deps[self.ret_vid(fi, i)].add(self.vid(("T", fi.fid, vals[0].name, i)))
                    fi.tuple_reads.append((vals[0].name, i))
                return
            for i, v in enumerate(vals):
                x = self.val(fi, v)
                if x is not None:
                    fi.deps[self.ret_vid(fi, i)].add(x)
            return
        if isinstance(op, Unpack):
            elem = self.vid(("T", fi.fid, op.tuple.name, op.index))
            fi.tuple_reads.append((op.tuple.name, op.index))
            if isinstance(op.lvalue, (ReferenceVariable, StateVariable)):
                # a tuple position stored through a reference: a storage write or a memory field
                self._assign(fi, node, op, op.lvalue, {elem})
                return
            x = self.val(fi, op.lvalue)
            if x is not None:
                fi.deps[x].add(elem)
            return
        if isinstance(op, Length):
            # `arr.length` reads the array; its reference is not a write
            x = self.val(fi, op.lvalue)
            a = self.val(fi, op.value)
            if x is not None and a is not None:
                fi.deps[x].add(a)
            return
        if isinstance(op, (InternalCall, LibraryCall, HighLevelCall, LowLevelCall, InternalDynamicCall,
                           Send, Transfer, NewContract)):
            self._call(fi, node, op)
            return
        if isinstance(op, SolidityCall):
            self._solcall(fi, node, op)
            if isinstance(lv, ReferenceVariable):
                x = self.val(fi, lv)
                self._assign(fi, node, op, lv, {x} - {None})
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
        for a, s_ in zip(args, cs.args):
            if isinstance(a, SolidityVariable) and a.name == "msg.data":
                s_.add(self._rawcd(fi))      # the whole calldata passed on, beyond the parameters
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
        if base in ("tload", "tstore"):
            fi.slot_ops.append((base, op, node))
            return
        if base in ("mstore", "mstore8"):
            fi.deps[mem] |= srcs
            fi.mem.append(args[1] if len(args) > 1 else None)
            return
        if base in ("mload", "keccak256") and node in fi.yul_nodes:
            if lvx is not None:
                fi.deps[lvx] |= srcs | {mem}
            return
        if base in ("calldataload", "calldatasize"):
            if lvx is not None:
                fi.deps[lvx] |= srcs | {self.vid(("L", fi.fid, "#calldata")), self._rawcd(fi)}
            return
        if base == "calldatacopy":
            fi.deps[mem] |= srcs | {self.vid(("L", fi.fid, "#calldata")), self._rawcd(fi)}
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
            fi.yul_return = True
            return
        if base in YUL_CALLS and node in fi.yul_nodes:
            cs = CallSite(fi, node, op, "yul-" + base)
            cs.idx = len(fi.calls)
            tgt = av[1] if len(av) > 1 else None
            if tgt is not None:
                cs.target_vids.add(tgt)
            if base in ("call", "callcode") and len(av) > 2 and av[2] is not None:
                cs.value_vid.add(av[2])     # the value sent: the callee frame's msg.value
            cs.args = [{mem}]
            out = self.vid(("T", fi.fid, f"#yulret{cs.idx}", 0))
            cs.lvals = [out]
            # The callee's return data is written to memory and to the return-data buffer;
            # the success flag depends on the call too.
            fi.deps[mem].add(out)
            fi.deps[self.vid(("L", fi.fid, "#retdata"))].add(out)
            if lvx is not None:
                # the result is the success flag: the callee's revert summary joins it (later)
                cs.ok_vid = self.vid(("T", fi.fid, f"#yulok{cs.idx}", 0))
                fi.deps[cs.ok_vid].add(out)
                fi.deps[lvx].add(cs.ok_vid)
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
            sv = self.sender_vid(fi) if k == "msg.sender" else self.vid(("SV", k))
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
            # Unknown destination: the deployed instances of the receiver's declared contract
            # type (or of contracts inheriting it); else every deployed function with this
            # selector together with outside code holding that selector.
            typed = self._typed_targets(op.destination, sel)
            cands = typed if typed else self.sel_index.get(sel, [])
            if cands:
                targets.extend(cands)
                cs.unresolved = ("destination bound by declared type " if typed else
                                 "destination widened to every deployed ") + sig
                if not typed:
                    cs.external = True
            else:
                cs.external = True
        for k, t in targets:
            self._bind_target(cs, k, t, list(op.arguments), delegate=False)

    def _typed_targets(self, dest, sel):
        """[(key, function)] of deployed contracts whose type is (or inherits) the declared contract
        type of a call's receiver, for selector sel; [] when the type names no deployed contract."""
        t = getattr(dest, "type", None)
        c = getattr(t, "type", None)
        if not isinstance(c, Contract):
            return []
        out = []
        for key, dc in self.key2c.items():
            if self.domain_of(dc) in ("GAME", "CRAPS") and key not in ("GAME", "CRAPS"):
                continue          # modules run only through delegatecall
            if dc is c or c in dc.inheritance:
                hit = self.key_sel.get((key, sel))
                if hit is not None:
                    out.append((key, hit))
        return out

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

    def joint(self, fi, vars_, depth=0, only_site=None, chain=()):
        """Resolve several values of one function together, per calling context, so a target and
        a payload passed through the same helper stay paired. Returns [[atoms per value]]. With
        `chain`, the calling site at each further level is fixed too (_ctx_chains)."""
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
            for combo in self.joint(cs.fi, subs, depth + 1, chain[0] if chain else None, chain[1:]):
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
        cs.data_var = data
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
            # empty calldata into a protocol contract runs its `receive` (else its fallback):
            # that frame's writes are in the caller's closure, its msg.value is the value sent
            for k in keys:
                if k.startswith("CA:"):
                    continue
                kk = self._self_key(fi) if k == "SELF" else k
                c_ = self.key2c.get(kk)
                if c_ is None:
                    continue
                rf = [f for f in c_.functions if f.is_receive] or [f for f in c_.functions if f.is_fallback]
                if rf:
                    self._bind_target(cs, kk, rf[0], [], delegate)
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
                    allowed = self._guard_selectors(fi, cs.node, cs.data_var)
                    for t in self._entry_points(self.key2c[kk]):
                        if allowed is not None and self.selector(t.solidity_signature) not in allowed:
                            continue
                        self._bind_target(cs, kk, t, [], delegate)
                    cs.unresolved = "payload widened to every entry of " + kk + (
                        "" if allowed is None else " the selector guard admits")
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

    def _all_abort(self, start):
        """Every path from start reverts."""
        seen, stack = set(), [start]
        while stack:
            n = stack.pop()
            if n in seen:
                continue
            seen.add(n)
            if len(seen) > 30:
                return False
            if self._aborts(n):
                continue
            if n.type == NodeType.RETURN or not n.sons:
                return False
            stack.extend(n.sons)
        return True

    def _guard_selectors(self, fi, node, data):
        """Selectors a forwarded payload can carry at `node`: a dominating branch whose one side
        reverts unless `bytes4(data)` equals one of some constants admits only those constants.
        None when no such branch exists."""
        name = getattr(data, "name", None)
        if name is None:
            return None
        allowed = None
        for (g, v, op, kind) in fi.conds:
            if kind != "branch" or g.type != NodeType.IF or g not in node.dominators:
                continue
            t, f = self._if_sons(g)
            for exit_son, exit_when in ((t, True), (f, False)):
                if exit_son is None or not self._all_abort(exit_son):
                    continue
                consts = set()
                if self._eval_sel(fi, op.value, name, None, consts, 0) is not exit_when:
                    continue
                ok = {c for c in consts if self._eval_sel(fi, op.value, name, c, set(), 0) is not exit_when}
                allowed = ok if allowed is None else allowed & ok
        return allowed

    def _eval_sel(self, fi, v, name, sel, consts, depth):
        """Three-valued value of condition v when bytes4(<name>) is `sel` (None: a selector equal
        to none of the constants compared); `consts` collects the constants compared with it."""
        if depth > 20:
            return None
        if isinstance(v, Constant):
            c = self.const_value(v)
            return c if isinstance(c, bool) else None
        ds = fi.defs.get(getattr(v, "name", None), [])
        if len(ds) != 1:
            return None
        d = ds[0]
        if isinstance(d, Assignment):
            return self._eval_sel(fi, d.rvalue, name, sel, consts, depth + 1)
        if isinstance(d, Unary) and str(d.type).endswith("BANG"):
            x = self._eval_sel(fi, d.rvalue, name, sel, consts, depth + 1)
            return None if x is None else not x
        if not isinstance(d, Binary):
            return None
        if d.type in (BinaryType.ANDAND, BinaryType.OROR):
            a = self._eval_sel(fi, d.variable_left, name, sel, consts, depth + 1)
            b = self._eval_sel(fi, d.variable_right, name, sel, consts, depth + 1)
            if d.type == BinaryType.ANDAND:
                return False if (a is False or b is False) else (True if (a and b) else None)
            return True if (a is True or b is True) else (False if (a is False and b is False) else None)
        if d.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL):
            for x, y in ((d.variable_left, d.variable_right), (d.variable_right, d.variable_left)):
                if not self._is_sel_of(fi, x, name):
                    continue
                lits = [a[1] for a in self.resolve(fi, y) if a[0] == "lit"]
                if len(lits) != 1 or not isinstance(lits[0], int):
                    return None
                c = lits[0] >> 224 if lits[0] >= 1 << 32 else lits[0]
                consts.add(c)
                eq = sel == c
                return eq if d.type == BinaryType.EQUAL else not eq
        return None

    def _is_sel_of(self, fi, x, name):
        ds = fi.defs.get(getattr(x, "name", None), [])
        return len(ds) == 1 and isinstance(ds[0], TypeConversion) and str(ds[0].type) == "bytes4" \
            and getattr(ds[0].variable, "name", None) == name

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
        c = self.key2c.get(domain) or self.domain_contract.get(domain)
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

    def _transient_vars(self, fi, slot):
        """Transient storage: one variable per constant slot (`#transient:<slot>`)."""
        vars_, bad = set(), []
        for ctx in self.joint(fi, [slot]):
            for a in ctx[0]:
                if a[0] == "lit":
                    for d in self._domains_of(fi):
                        vars_.add(self.vid(("S", d, f"#transient:{a[1]:#x}")))
                elif a[0] == "unk" and str(a[1]).startswith("const:"):
                    for d in self._domains_of(fi):
                        vars_.add(self.vid(("S", d, f"#transient:{a[1][6:]}")))
                else:
                    bad.append(str(a))
        if not vars_:
            bad.append("no constant transient slot")
        return vars_, ("transient slot " + "; ".join(sorted(set(bad))) if bad else None)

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
                if kind in ("tload", "tstore"):
                    vars_, prob = self._transient_vars(fi, slot)
                    kind = "sload" if kind == "tload" else "sstore"
                else:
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
                # the pointer itself (the key it was taken at) chooses the element written
                pk = {self.val(fi, origin)} - {None}
                fi.writes.append(("raw", vars_, srcs, set(keys) | pk, node, op, origin))
        seen, uniq = set(), []
        for u in self.unresolved:
            k = (u[0], u[1]["file"], u[1]["line"], u[1]["text"], u[2])
            if k not in seen:
                seen.add(k)
                uniq.append(u)
        self.unresolved = uniq

    # -- control dependence -------------------------------------------------------------------
    def _aborts(self, node, calls=False):
        """The node reverts: a throw or a revert; with `calls`, also a call to an internal helper
        that never returns (every path of it reverts)."""
        if node.type == NodeType.THROW:
            return True
        for op in node.irs:
            if isinstance(op, SolidityCall) and op.function.name.startswith("revert"):
                return True
            if calls and isinstance(op, (InternalCall, LibraryCall)) and isinstance(op.function, Function):
                g = self.finfo.get(id(op.function))
                if g is not None and g.fid in self.noreturn:
                    return True
        return False

    def _noreturn(self):
        """Functions with no path that returns to the caller: every path from the entry meets a
        revert (directly or in such a helper) before an exit. An assembly `return` ends the frame
        normally and is not one."""
        self.noreturn = set()
        changed = True
        while changed:
            changed = False
            for fi in self.flist:
                start = fi.f.entry_point
                if fi.fid in self.noreturn or fi.fid in self.asm_return_fids or start is None:
                    continue
                seen, stack, exits = set(), [start], False
                while stack and not exits:
                    n = stack.pop()
                    if n in seen:
                        continue
                    seen.add(n)
                    if self._aborts(n, True):
                        continue
                    if not n.sons:
                        exits = True
                    stack.extend(n.sons)
                if not exits:
                    self.noreturn.add(fi.fid)
                    changed = True

    def _control_dependence(self, fi):
        """node -> set(condition nodes). Post-dominance over paths that can complete; a branch
        that only aborts (a revert, or a call to a helper that always reverts) discards every
        effect, so it does not make the continuation dependent. A `try` is a branch on its call's
        outcome: the nodes of each clause depend on it."""
        nodes = fi.nodes
        fi.cond_of = {}
        if not nodes:
            fi.ctrl = {}
            return
        exits = [n for n in nodes if not n.sons and not self._aborts(n, True)]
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
        split = {n for (n, v, op, k) in fi.conds if k == "split"}
        for a in live:
            if a.type not in (NodeType.IF, NodeType.IFLOOP) and a not in split:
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
        # A `try`: each clause (a CATCH son, the success clause first) runs on one outcome of the
        # call. Slither leaves the clause bodies as dead ends and links the next statement to the
        # TRY node itself; the nodes only a clause reaches depend on the TRY.
        tries = [(a, [a]) for a in nodes if a.type == NodeType.TRY]
        tries += [(cn, sorted(anch, key=lambda x: x.node_id)) for cn, anch in getattr(fi, "split_anchor", {}).items()]
        for a, anchors in tries:
            sons = [s for an in anchors for s in an.sons]
            reach = {}
            for s in sons:
                seen, stack = set(), [s]
                while stack:
                    n = stack.pop()
                    if n in seen or n is a or n in anchors:
                        continue
                    seen.add(n)
                    stack.extend(n.sons)
                reach[s] = seen
            for s in sons:
                if s.type != NodeType.CATCH:
                    continue
                own = set(reach[s])
                for o in sons:
                    if o is not s:
                        own -= reach[o]
                for n in own:
                    ctrl[n].add(a)
            # A clause that does not fall through to the statement after the `try` (it returns,
            # breaks, continues, or always reverts) leaves that continuation running only on the
            # other outcomes: every node the continuation reaches depends on the TRY too.
            if any(self._clause_exits_early(reach[s]) for s in sons if s.type == NodeType.CATCH):
                seen, stack = set(), [s for s in sons if s.type != NodeType.CATCH]
                while stack:
                    n = stack.pop()
                    if n in seen or n is a or n in anchors:
                        continue
                    seen.add(n)
                    stack.extend(n.sons)
                for n in seen:
                    ctrl[n].add(a)
        fi.ctrl = ctrl
        cond_of = {}
        for (node, v, op, kind) in fi.conds:
            if kind in ("branch", "try", "split") and v is not None:
                cond_of.setdefault(node, set()).add(v)
        fi.cond_of = cond_of

    def _clause_exits_early(self, region):
        """A `try` clause (its nodes) that does not fall through: it returns, breaks or continues
        on some path, or every path through it reverts."""
        if not region:
            return False
        if any(n.type in (NodeType.RETURN, NodeType.BREAK, NodeType.CONTINUE) for n in region):
            return True
        ends = [n for n in region if not n.sons or self._aborts(n, True)]
        return bool(ends) and all(self._aborts(n, True) for n in ends)

    def _modifier_tripwire(self):
        """A modifier whose `_` an early return can skip makes the function body depend on the
        modifier's conditions, which the per-function control dependence does not see: an error
        (fails the gates) for any modifier with a path from its entry to an exit that does not run
        `_`, other than a revert."""
        seen = set()
        for fi in self.flist:
            c = fi.f.contract
            for m in getattr(fi.f, "modifiers", None) or []:
                if id(m) in seen or getattr(m, "entry_point", None) is None:
                    continue
                seen.add(id(m))
                stack, visited = [m.entry_point], set()
                while stack:
                    n = stack.pop()
                    if n in visited or n.type == NodeType.PLACEHOLDER or self._aborts(n, True):
                        continue
                    visited.add(n)
                    if not n.sons or n.type == NodeType.RETURN:
                        self.errors.append(f"modifier {c.name}.{m.name} can exit without running its body")
                        break
                    stack.extend(n.sons)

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
                if isinstance(op, Return) or (isinstance(op, SolidityCall) and node in fi.yul_nodes
                                              and op.function.name.split("(")[0] == "return"):
                    fi.cdeps[self.ret_vid(fi)] |= cv
            for cs in fi.calls:
                if cs.node is node:
                    if cs.asmret is not None:
                        fi.cdeps[cs.asmret] |= cv
                    for _i, o in cs.outs:
                        fi.cdeps[o] |= cv      # what the callee leaves in a memory argument
            for w in fi.writes:
                if w[4] is node and w[0] in ("var", "raw"):
                    for s in self._winfo[id(w)]["targets"]:
                        fi.cdeps[s] |= cv
        # a memory struct field or array element written under a branch (`if (c) r.k = 1;`):
        # the field (the array, for an element) takes the branch's conditions; the key-selection
        # graph follows them where a read may not have passed the write (_multi_def)
        fi.fcdeps = defaultdict(set)
        for name, lst in fi.elemdefs.items():
            for field, wop in lst:
                cv = self._ctrl_vids(fi, getattr(wop, "node", None)) if getattr(wop, "node", None) is not None else set()
                if not cv:
                    continue
                tgt = self.V.get(("L", fi.fid, f"{name}.{field}")) if field else self.V.get(("L", fi.fid, name))
                if tgt is not None:
                    fi.fcdeps[tgt] |= cv
        # a stored value chosen by conditions through the locals it passes (`x = c ? 1 : 2;
        # S = x;`, `if (c) x = a; else x = b; S = x;`): the write's own node may run under none of
        # them, so the conditions of those definitions enter the variable as control edges
        for w in fi.writes:
            if w[0] not in ("var", "raw"):
                continue
            info = self._winfo[id(w)]
            cv = set()
            for dn in info.get("def_nodes", ()):
                cv |= self._ctrl_vids(fi, dn)
            if cv:
                for s in info["targets"]:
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
                for i, o in cs.outs:
                    lval_site.setdefault(o, []).append((cs, ("out", i)))
        self._lval_site = lval_site
        changed = True
        rounds = 0
        while changed and rounds < 60:
            changed = False
            rounds += 1
            for fi in self.flist:
                pidx = {v: i for i, v in enumerate(self._param_vids(fi))}
                for pos in list(range(self.nret(fi))) + [("out", i) for i in fi.outparams]:
                    if isinstance(pos, tuple):
                        pn = fi.f.parameters[pos[1]].name or f"#p{pos[1]}"
                        starts = {self.vid(("L", fi.fid, pn))}
                        pall = self.V.get(("L", fi.fid, pn + "#all"))
                        if pall is not None:
                            starts.add(pall)
                    else:
                        starts = {self.ret_vid(fi, pos)}
                    seen = set(starts)
                    stack = list(starts)
                    P, D = set(), set()
                    while stack:
                        x = stack.pop()
                        if x in pidx:
                            P.add(pidx[x])
                        k = self.Vk[x]
                        if k[0] in ("S", "SV", "RS", "VAL"):
                            D.add(x)
                            continue
                        nxt = set(fi.deps.get(x, ())) | fi.sdeps.get(x, set())
                        if self.mode["local_ctrl"] is True:
                            nxt |= fi.cdeps.get(x, set())
                        elif self.mode["local_ctrl"] == "untainted" and not self.tainted.get(x):
                            nxt |= fi.cdeps.get(x, set())
                        elif self.mode["local_ctrl"] == "slice":
                            nxt |= self._slice_conds(fi, x, lval_site)
                        elif self.mode["local_ctrl"] == "keysel" and self._multi_def(fi, x):
                            nxt |= fi.cdeps.get(x, set())
                        for cs, cpos in lval_site.get(x, ()):
                            nxt |= self._site_srcs(cs, cpos, D)
                        for y in nxt:
                            if y not in seen:
                                seen.add(y)
                                stack.append(y)
                    key = (fi.fid, pos)
                    if isinstance(pos, tuple):
                        P.discard(pos[1])       # the caller's own object: it already holds that
                    if P - self.P_ret[key] or D - self.RetDeps[key]:
                        self.P_ret[key] |= P
                        self.RetDeps[key] |= D
                        changed = True

    def _site_srcs(self, cs, pos, D):
        """Local values that result position `pos` of a call depends on (per callee summaries);
        callee storage and outside dependencies are added to D."""
        out = set()
        if isinstance(pos, tuple):
            # what the callee leaves in a memory argument (internal and library calls)
            for gi in cs.callees:
                key = (gi.fid, pos)
                D |= self._subst_reads(self.RetDeps.get(key, set()), cs, gi)
                for i in self.P_ret.get(key, ()):
                    if i < len(cs.args):
                        out |= cs.args[i]
            out.discard(None)
            return out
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
                            out |= self._bound_srcs(inner, gi, i, cs)
        for gi in cs.callees:
            # A low-level result is raw return data: every position of the callee.
            positions = range(self.nret(gi)) if low or len(cs.lvals) == 1 and self.nret(gi) > 1 else [pos]
            for p in positions:
                key = (gi.fid, p)
                D |= self._subst_reads(self.RetDeps.get(key, set()), cs, gi)
                for i in self.P_ret.get(key, ()):
                    if not low and i < len(cs.args):
                        out |= cs.args[i]
                    elif i < len(gi.params):
                        out |= self._bound_srcs(cs, gi, i)
        for sv in cs.getters:
            D.add(sv)
        out.discard(None)
        return out

    def _bound_srcs(self, cs, gi, i, outer=None):
        """Values of the calling function bound to parameter i of gi at a low-level or dispatch
        site cs (`outer`: the site calling the dispatch helper): the encoded argument or forwarded
        parameter when that encoding is in the calling function, else the whole payload; the
        callee's parameter id stays for the global graph."""
        site = outer or cs
        fi = site.fi
        out = set()
        for (g, j, efi, var) in cs.xbindings:
            if g is gi and j == i and efi is fi:
                x = self.val(fi, var)
                if x is not None:
                    out.add(fi.whole.get(x, x))
        for (g, j, var) in cs.bindings:
            if g is gi and j == i and var is not None and cs.fi is fi:
                x = self.val(fi, var)
                if x is not None:
                    out.add(fi.whole.get(x, x))
        if not out:
            for a in site.args:
                out |= a
        out.add(self._param_vids(gi)[i])
        return out

    def _revert_summaries(self):
        """Whether a call reverts: RevDeps[f] is every storage, read node, block and outside value
        that f or a callee reads (checked arithmetic, bounds, guards and outside calls can revert
        on any of them). The outcome of a `try`, the success flag of a low-level or assembly call
        and the result of a `send` take the callees' summaries, their arguments and target, the gas
        left and, for an outside callee, outside state."""
        local = {}
        for fi in self.flist:
            D = set()
            for dst, srcs in fi.deps.items():
                if self.Vk[dst][0] == "RS":
                    continue        # a read node's own base variable
                # a storage write's operands too (`total += x` can overflow)
                D |= {x for x in srcs if x is not None and x != dst and self.Vk[x][0] in ("S", "SV", "RS", "VAL")}
            for (node, v, op, kind) in fi.conds:
                if v is not None and self.Vk[v][0] in ("S", "SV", "RS", "VAL"):
                    D.add(v)
            for cs in fi.calls:
                D |= set(cs.getters)
                # storage and block values passed straight into a call, the value sent and the gas
                for a in cs.args:
                    D |= {x for x in a if x is not None and self.Vk[x][0] in ("S", "SV", "RS", "VAL")}
                D |= {x for x in cs.value_vid | cs.target_vids if self.Vk[x][0] in ("S", "SV", "RS", "VAL")}
                if cs.value_vid or getattr(cs.op, "call_gas", None) is not None:
                    D.add(self.vid(("SV", "gasleft")))
                if cs.external or (not cs.callees and not cs.getters and cs.kind not in ("internal", "library")):
                    D.add(self.vid(("S", "EXT", getattr(cs, "ext_label", None) or cs.kind)))
            local[fi.fid] = D
        # callees first (strongly connected components of the call graph); a callee's read nodes
        # keep their symbolic sides inside the summary and are resolved at the outcome's own site.
        # A context-dependent call's targets count at the site that fixes them (_succ_rev)
        succ = self._succ_rev()
        rev = {}
        for comp in self._sccs(succ):
            D = set()
            for fid in comp:
                D |= local[fid]
            for fid in comp:
                for g in succ[fid]:
                    if g not in comp:
                        D |= rev[g]
            for fid in comp:
                rev[fid] = D
        self.RevDeps = rev
        explicit = self._explicit_summaries(succ)
        self.swallow = {}
        self._swallow_arms = defaultdict(list)
        gas = self.vid(("SV", "gasleft"))
        chains = self._ctx_chains()
        for fi in self.flist:
            for cs in fi.calls:
                if cs.ok_vid is not None:
                    tgt = cs.ok_vid
                elif cs.kind in ("low", "send") or cs.kind.startswith("yul-"):
                    if not cs.lvals:
                        continue
                    tgt = cs.lvals[0]
                else:
                    continue
                info = self._swallow_kind(fi, cs, tgt)
                exact = info is not None and info["summary"] == "explicit"
                D = {x for a in cs.args for x in a} | set(cs.target_vids)
                if not exact:
                    D.add(gas)
                ctx = chains.get(id(cs)) if cs.ctx_dep else None
                if ctx:
                    # per call context: each context's targets' summaries enter at the results of
                    # the site that fixes them; the helper's shared flag keeps only its own when
                    # every function on the way only hands the outcome back (pure), else it also
                    # takes the union of every context's targets
                    if not all(p_ for (_s, _t, p_, _c) in ctx):
                        for g in cs.callees:
                            D |= self._subst_reads((explicit if exact else rev)[g.fid], cs, g)
                    for (site, tg, _p, _c) in ctx:
                        Dc = set()
                        for gfid in tg:
                            g = self.flist[gfid]
                            Dc |= self._subst_reads((explicit if exact else rev)[gfid], cs, g)
                        Dc.discard(None)
                        if Dc:
                            leaves = {self._tracked_leaf(x) for x in Dc}
                            for lv in list(site.lvals) + ([site.ok_vid] if site.ok_vid is not None else []):
                                site.fi.deps[lv] |= leaves
                else:
                    for g in cs.callees:
                        D |= self._subst_reads((explicit if exact else rev)[g.fid], cs, g)
                D |= set(cs.getters)
                if cs.external or not cs.callees or cs.kind == "send":
                    D.add(self.vid(("S", "EXT", getattr(cs, "ext_label", None) or cs.kind)))
                D.discard(None)
                fi.deps[tgt] |= {self._tracked_leaf(x) for x in D}

    def _tracked_leaf(self, x):
        """A plain storage leaf of a double-buffered variable becomes a read node of unknown side
        (a summary does not keep the side its reads used)."""
        if self.Vk[x][0] == "S" and x in getattr(self, "side_tracked", ()):
            rs = self.vid(("RS", x, ("?",)))
            self.rs_base[rs] = x
            return rs
        return x

    PANIC_OPS = (BinaryType.ADDITION, BinaryType.SUBTRACTION, BinaryType.MULTIPLICATION, BinaryType.POWER,
                 BinaryType.DIVISION, BinaryType.MODULO, BinaryType.LEFT_SHIFT)

    def _explicit_summaries(self, succ):
        """Per function, the leaves an explicit revert (not out-of-gas) can depend on: the
        conditions of requires, asserts and aborting branches, the operands of operations that
        panic (checked arithmetic, division and modulo, array indexes, decoding), outside calls
        (their arguments, target and outside state), the outcomes the function checks of its own
        low-level calls (with their full revert summaries), and the explicit summaries of its
        callees. Values are followed through the function's data, conditions and callee returns."""
        local = {}
        for fi in self.flist:
            roots = set()
            for (node, v, op, kind) in fi.conds:
                if v is None:
                    continue
                if kind != "require" and all(self._gas_refusal_arm(sn) for sn in node.sons
                                             if self._aborts(sn, True) or self._branch_aborts(sn)):
                    # every aborting arm raises one of the gas refusals rethrowGasFailure re-raises
                    # (InsufficientExecutionGas, WorkGasBound, EmptyRevert): not an explicit revert
                    # a "full" catch can swallow
                    if any(self._aborts(sn, True) or self._branch_aborts(sn) for sn in node.sons):
                        continue
                if kind == "require" or any(self._aborts(sn, True) or self._branch_aborts(sn) for sn in node.sons):
                    roots.add(v)
            for n in fi.nodes:
                checked = getattr(getattr(n, "scope", None), "is_checked", True)
                for op in n.irs:
                    if isinstance(op, Binary) and op.type in self.PANIC_OPS:
                        if checked or op.type in (BinaryType.DIVISION, BinaryType.MODULO):
                            roots |= {self.val(fi, op.variable_left), self.val(fi, op.variable_right)}
                    elif isinstance(op, Index) and type(getattr(op.variable_left, "type", None)).__name__ == "ArrayType":
                        roots |= {self.val(fi, op.variable_left), self.val(fi, op.variable_right)}
                    elif isinstance(op, (TypeConversion, Unary)) or (isinstance(op, SolidityCall) and
                                                                      op.function.name.startswith(("abi.decode", "assert"))):
                        roots |= {self.val(fi, r) for r in (getattr(op, "read", None) or [])}
            D = set()
            for cs in fi.calls:
                if self._is_outside(cs) or cs.external:
                    roots |= {x for a in cs.args for x in a} | cs.target_vids | cs.value_vid
                    D.add(self.vid(("S", "EXT", getattr(cs, "ext_label", None) or cs.kind)))
            roots.discard(None)
            seen, stack = set(roots), list(roots)
            while stack:
                x = stack.pop()
                if self.Vk[x][0] in ("S", "SV", "RS", "VAL"):
                    D.add(x)
                    continue
                nxt = set(fi.deps.get(x, ())) | fi.cdeps.get(x, set())
                for cs, cpos in self._lval_site.get(x, ()):
                    nxt |= self._site_srcs(cs, cpos, D)
                for y in nxt:
                    if y is not None and y not in seen:
                        seen.add(y)
                        stack.append(y)
            local[fi.fid] = {d for d in D if d is not None}
        ex = {}
        for comp in self._sccs(succ):
            D = set()
            for f in comp:
                D |= local[f]
                for g in succ[f]:
                    if g not in comp:
                        D |= ex[g]
            for f in comp:
                ex[f] = D
        self.ExplicitDeps = ex
        return ex

    RETHROW = {"rethrowGasFailure": "full", "rethrowGasRefusal": "refusal-only"}
    GAS_REFUSALS = ("InsufficientExecutionGas", "WorkGasBound", "EmptyRevert")

    GAS_REFUSAL_REVERTS = frozenset("revert " + e + "()" for e in GAS_REFUSALS)

    def _gas_refusal_arm(self, n):
        """Every path of the arm starting at n reverts with a gas refusal (`revert
        InsufficientExecutionGas()`, `WorkGasBound()`, `EmptyRevert()`, matched by exact signature:
        what MineFlipGas.rethrowGasFailure re-raises by selector) before any other effect, and
        nothing on the way can raise anything else (no call, require/assert, other revert, assembly,
        panic-capable arithmetic, index or enum conversion); a loop or a path that falls through
        fails."""
        memo = {}

        def node_ok(y):
            if y.type == NodeType.ASSEMBLY or getattr(y, "inline_asm", None):
                return None
            hit = False
            for op in y.irs:
                if isinstance(op, SolidityCall):
                    nm = op.function.name
                    if nm in self.GAS_REFUSAL_REVERTS:
                        hit = True
                        break
                    if nm != "gasleft()":
                        return None
                elif isinstance(op, Binary):
                    if op.type in self.PANIC_OPS:
                        return None
                elif isinstance(op, TypeConversion):
                    if type(op.type).__name__ == "UserDefinedType":
                        return None
                elif isinstance(op, (Condition, Unary, Assignment)):
                    continue
                else:
                    return None
            return hit

        def ok(y, onpath):
            if y is None or y in onpath:
                return False
            if y in memo:
                return memo[y]
            r = node_ok(y)
            if r is None:
                res = False
            elif r:
                res = True
            elif not y.sons:
                res = False
            else:
                res = all(ok(z, onpath | {y}) for z in y.sons)
            memo[y] = res
            return res
        return ok(n, frozenset())

    def _swallow_kind(self, fi, cs, flag):
        """How a call whose failure the caller can survive treats a gas failure. "full": every
        failure arm first calls MineFlipGas.rethrowGasFailure on the revert data (empty data, an
        out-of-gas, and the work-bound refusals are re-raised; what is swallowed is an explicit
        revert). "refusal-only": rethrowGasRefusal (empty data is swallowed). "none": anything else.
        Only "full" takes the explicit summary; the admission of a whole budget is not proven
        ("unknown"). None for a call whose failure always reverts the caller."""
        try_arms = None
        if cs.kind in ("high", "low", "new") and cs.ok_vid is not None and cs.ok_vid == flag:
            anchors = getattr(fi, "split_anchor", {}).get(cs.node) or [cs.node]
            catches = [sn for a in anchors for sn in a.sons if sn.type == NodeType.CATCH]
            try_arms = catches[1:] if len(catches) > 1 else []     # the first clause is the success one
        elif self._rethrows(fi, flag):
            return None
        data = {x for x in cs.lvals[1:]} if try_arms is None else None
        arms = []
        branch = []          # per arm, the branch nodes whose failure outcome enters it
        if try_arms is not None:
            arms = [a.sons[0] if a.sons else a for a in try_arms]
            branch = [list(anchors)] * len(arms)
        else:
            # the arm an `if (!ok)` / `if (ok)` takes on failure (the flag or its negation, directly)
            for (node, v, op, kind) in fi.conds:
                if kind != "branch" or node.type != NodeType.IF or not isinstance(op, Condition):
                    continue
                t, f_ = self._if_sons(node)
                cv = op.value
                defs = fi.defs.get(getattr(cv, "name", None), [])
                def is_flag(x):
                    # the flag itself or a plain copy of it (`(bool ok, ) = ...` unpacks it; one
                    # local can take the flags of sibling calls, `if (e) (ok, r) = a.call(); else
                    # (ok, r) = a.delegatecall();`)
                    return x is not None and (x == flag or (flag in fi.deps.get(x, ()) and
                                                            fi.deps[x] <= self._success_flags(fi)))
                if is_flag(self.val(fi, cv)):
                    arms.append(f_)
                    branch.append([node])
                elif len(defs) == 1 and isinstance(defs[0], Unary) and str(defs[0].type).endswith("BANG") \
                        and is_flag(self.val(fi, defs[0].rvalue)):
                    arms.append(t)
                    branch.append([node])
                elif v is not None and flag in self._local_closure(fi, {v}, 200):
                    arms.append(None)            # a condition mixing the flag: not recognised
                    branch.append([node])
        kinds = set()
        for a in arms:
            k = "none"
            for op in (a.irs if a is not None else []):
                if isinstance(op, (InternalCall, LibraryCall)) and isinstance(op.function, Function) \
                        and op.function.name in self.RETHROW:
                    arg = self.val(fi, op.arguments[0]) if op.arguments else None
                    if data is None or (arg is not None and self._local_closure(fi, {arg}, 50) & data):
                        k = self.RETHROW[op.function.name]
            kinds.add(k)
        g = kinds.pop() if len(kinds) == 1 else "none"
        site = Site(fi, cs.node)
        info = {"gas_reraise": g, "summary": "explicit" if g == "full" else "coarse", "admitted_budget": "unknown"}
        key = f"{site.file}:{site.line}:{site.decl}:{site.text[:80]}"
        self.swallow[key] = info
        self._swallow_arms[key].append((fi, cs, list(zip(arms, branch))))
        return info

    # -- swallow arms and chunk conditions ------------------------------------------------------
    # The miner's post-loop bounty: the only sinks a local the failure arm sets may reach, each
    # with the positions of its bounty-amount arguments (the arm's values may reach no other
    # argument by data; whether the bounty is paid at all is the bounty too)
    BOUNTY_SINKS = {"creditFlip_g317": (1,), "MinerBounty": (2,), "MinerWork": (2, 3)}
    EFFECT_SOLCALLS = ("log0", "log1", "log2", "log3", "log4", "selfdestruct", "suicide")

    def _node_effects(self, fi, n):
        """Effects a node has of its own: a storage write, an event, a log or selfdestruct, a
        function-pointer call."""
        out = []
        if any(w[4] is n for w in fi.writes):
            out.append("write")
        for op in n.irs:
            if isinstance(op, EventCall):
                out.append(f"event:{op.name}")
            elif isinstance(op, SolidityCall) and op.function.name.split("(")[0] in self.EFFECT_SOLCALLS:
                out.append("log")
            elif isinstance(op, InternalDynamicCall):
                out.append("pointer-call")
        return out

    def _closure_effects(self, fid):
        """Effects anywhere in a function's call closure: storage writes, events, logs, pointer
        calls, and any call other than an internal or library call."""
        memo = self.__dict__.setdefault("_cleff_memo", {})
        if fid in memo:
            return memo[fid]
        out, seen, stack = set(), set(), [fid]
        while stack:
            g = stack.pop()
            if g in seen:
                continue
            seen.add(g)
            gi = self.flist[g]
            if self.Wna.get(g) or gi.writes:
                out.add("write")
            for n in gi.nodes:
                out |= {e for e in self._node_effects(gi, n) if e != "write"}
            for cs in gi.calls:
                if cs.kind not in ("internal", "library") or self._is_outside(cs):
                    out.add(f"call:{cs.kind}")
                stack.extend(h.fid for h in cs.callees)
        memo[fid] = out
        return out

    def _arm_region(self, fi, start):
        """(nodes, problems) of a failure arm: what runs from its first node until a loop break,
        stopping at aborting nodes. A loop inside the arm, a `continue`, a path back to the loop
        head or out of the function is a problem."""
        region, why, stack = set(), [], [start]
        while stack:
            n = stack.pop()
            if n in region or self._aborts(n, True):
                continue
            region.add(n)
            if n.type in (NodeType.BREAK, NodeType.ENDLOOP):
                continue
            if n.type in (NodeType.STARTLOOP, NodeType.IFLOOP, NodeType.CONTINUE):
                why.append(f"reaches {n.type.name} at line {Site(fi, n).line}")
                continue
            if not n.sons:
                why.append(f"a path leaves the function at line {Site(fi, n).line}")
                continue
            if len(region) > 400:
                why.append("arm region too large")
                break
            stack.extend(n.sons)
        return region, why

    def _success_flags(self, fi):
        """The success flags of fi's calls (a `try` outcome, a low-level, assembly or send result)."""
        out = set()
        for c in fi.calls:
            if c.ok_vid is not None:
                out.add(c.ok_vid)
            elif (c.kind in ("low", "send") or c.kind.startswith("yul-")) and c.lvals:
                out.add(c.lvals[0])
        return out

    def _flag_users_ok(self, fi, flag, conds):
        """The success flag reaches nothing but the arm's branch conditions (through plain copies,
        or merges of sibling calls' flags). The call's whole result tuple and the return-data
        buffer carry its data and keep their edges."""
        rev = defaultdict(set)
        for dst, srcs in fi.deps.items():
            for x in srcs:
                rev[x].add(dst)
        flags = self._success_flags(fi)
        k = self.Vk[flag]
        carriers = {self.V.get(("L", fi.fid, "#retdata"))}
        if k[0] == "T":
            carriers.add(self.V.get(("L", fi.fid, k[2])))
        seen, stack = {flag}, [flag]
        while stack:
            x = stack.pop()
            for y in rev.get(x, ()):
                if y in conds or y in seen or y in carriers:
                    continue
                if self.Vk[y][0] == "L" and fi.deps.get(y, set()) <= flags | seen:
                    seen.add(y)
                    stack.append(y)
                    continue
                return False
        return True

    MEM_WRITES = ("mstore", "mstore8", "calldatacopy", "codecopy", "returndatacopy", "extcodecopy", "mcopy",
                  "datacopy", "call", "callcode", "staticcall", "delegatecall")
    # the argument a memory-writing opcode writes at (a call's output pointer)
    MEM_DEST_ARG = {"extcodecopy": 1, "call": 5, "callcode": 5, "staticcall": 4, "delegatecall": 4}

    @staticmethod
    def _low_const(v):
        """A constant memory address below 0x80 (the scratch words, the free-memory pointer, the
        zero slot): never an allocated object's memory."""
        try:
            return int(str(v.value), 0) < 0x80
        except (TypeError, ValueError):
            return False

    def _param_written(self, g, i, depth=0, seen=None):
        """Function g (or a callee it passes the parameter to) can write into its memory parameter
        i: a store through a reference rooted at it, a reassignment, or any assembly memory write."""
        seen = set() if seen is None else seen
        if (g.fid, i) in seen:
            return False
        seen.add((g.fid, i))
        if depth > 12 or i >= len(g.f.parameters):
            return True
        if depth == 0:
            # a write through a local alias (`x = p; x.f = ..`), a field passed to a writer, or a
            # copy of the reference elsewhere (unknown): _param_field_writes sees these
            pfw = self._param_field_writes(g, i)
            if pfw is None or pfw:
                return True
        p = g.f.parameters[i]
        for n in g.nodes:
            for op in n.irs:
                if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in self.MEM_WRITES:
                    return True
                lv = getattr(op, "lvalue", None)
                if lv is p:
                    return True
                if isinstance(lv, ReferenceVariable) and not isinstance(op, (Index, Member, Length)):
                    root, _f = self._ref_root(g, lv)
                    if root is p:
                        return True
                if isinstance(op, (InternalCall, LibraryCall)):
                    for j, a in enumerate(op.arguments or []):
                        if a is p:
                            h = self.finfo.get(id(op.function))
                            if h is None or self._param_written(h, j, depth + 1, seen):
                                return True
            if n.type == NodeType.ASSEMBLY and any(w in str(getattr(n, "inline_asm", "") or "") for w in self.MEM_WRITES):
                return True             # the block's source, in case its IR is not lowered
        for cs in g.calls:
            if cs.kind not in ("internal", "library") and any(a is p for a in (getattr(cs.op, "arguments", None) or [])):
                return True
        return False

    def _written_outs(self, c):
        return {o for i_, o in c.outs if any(self._param_written(g, i_) for g in c.callees) or not c.callees}

    def _arm_sinks(self, fi, region):
        """[(effect, node)] reached by the values the arm defines (data and control within the
        function, through effect-free internal calls): storage writes, events, calls with an effect,
        returned values."""
        seeds = set()
        for n in region:
            for op in n.irs:
                lv = getattr(op, "lvalue", None)
                x = self.val(fi, lv) if lv is not None else None
                if x is not None:
                    seeds.add(x)
        for c in fi.calls:
            if c.node in region:
                seeds |= set(c.lvals) | self._written_outs(c)
        seeds.discard(None)
        # what a call that never returns leaves in a memory argument is never seen, and a callee
        # that cannot write the argument leaves the caller's value as it was
        dead = set()
        for c in fi.calls:
            if c.outs:
                keep = set() if self._aborts(c.node, True) else self._written_outs(c)
                dead |= {o for _i, o in c.outs if o not in keep}
        free = {}

        def effect_free(c):
            if id(c) not in free:
                free[id(c)] = (c.kind in ("internal", "library") and not self._is_outside(c) and bool(c.callees)
                               and not any(self._closure_effects(g.fid) for g in c.callees))
            return free[id(c)]

        def closure(starts, maps):
            rev = defaultdict(set)
            for M in maps:
                for dst, srcs in M.items():
                    if dst in dead:
                        continue
                    for x in srcs:
                        rev[x].add(dst)
            reached = set()
            pending = list(starts)
            while True:
                while pending:
                    x = pending.pop()
                    if x in reached:
                        continue
                    reached.add(x)
                    if self.Vk[x][0] in ("S", "RS"):
                        continue            # a storage target: its write is a sink below
                    pending.extend(y for y in rev.get(x, ()) if y not in reached)
                grew = False
                for c in fi.calls:
                    if c.node in region or not effect_free(c):
                        continue
                    ins = {y for a in c.args for y in a} | set(c.target_vids) | set(c.value_vid)
                    if ins & reached:
                        outs = (set(c.lvals) | self._written_outs(c)) - {None} - reached
                        if outs:
                            pending.extend(outs)
                            grew = True
                if not grew:
                    break
            return reached

        def controlled(reached):
            return {n for n in fi.nodes if n not in region
                    and any(fi.cond_of.get(c, set()) & reached for c in fi.ctrl.get(n, ()))}
        reached = closure(seeds, (fi.deps, fi.cdeps))
        ctl_nodes = controlled(reached)
        # for the bounty sinks: the arm's values by data alone (an argument they reach other than
        # the bounty amount is not bounty-only), and word data the arm brings (none may reach a
        # bounty sink's arguments; the arm's tests of the worker's revert data only choose where
        # the chunk ends, which the bounty measures by design)
        data_reached = closure(seeds, (fi.deps,))
        wseeds = {x for x in seeds if x in getattr(self, "data_tainted", ())}
        wreached = closure(wseeds, (fi.deps,)) if wseeds else set()

        def bounty_problem(name, n, args, op=None):
            amount = self.BOUNTY_SINKS.get(name)
            if amount is None or fi.decl.split("(")[0] != "GameMiner._mineFlip":
                return None
            if any(set(a) & wreached for a in args):
                return f"word data from the arm reaches the bounty sink {name}"
            bad = [i for i, a in enumerate(args) if i not in amount and set(a) & data_reached]
            if bad:
                return f"arm value reaches argument {bad[0]} of {name}, which is not the bounty amount"
            if op is not None and not isinstance(op, EventCall) and not self._bounty_call_ok(fi, op):
                # a call: on the Coinflip contract, and paying the caller (whatever branch the
                # arm's values decide, the payee is the caller or a constant)
                return f"{name} is not the Coinflip credit of the caller (payee or receiver)"
            return None
        self._bounty_why = {}
        sinks = []
        for w in fi.writes:
            if w[4] in region:
                continue
            tg = self._winfo.get(id(w), {}).get("targets", set()) if w[0] in ("var", "raw") else set()
            ops_ = {x for x in set(w[2]) | set(w[3]) if x is not None}
            if ops_ & reached or tg & reached or w[4] in ctl_nodes:
                sinks.append(("write", w[4]))
        for n in fi.nodes:
            if n in region:
                continue
            for op in n.irs:
                if isinstance(op, EventCall):
                    args = {self.val(fi, a) for a in op.arguments} - {None}
                    if args & reached or n in ctl_nodes:
                        sinks.append((f"event:{op.name}", n))
                        why_ = bounty_problem(op.name, n, [{self.val(fi, a)} - {None} for a in op.arguments])
                        if why_:
                            self._bounty_why[(f"event:{op.name}", n)] = why_
                elif isinstance(op, SolidityCall) and op.function.name.split("(")[0] in self.EFFECT_SOLCALLS \
                        and n in ctl_nodes:
                    sinks.append(("log", n))
                elif isinstance(op, InternalDynamicCall) and n in ctl_nodes:
                    sinks.append(("pointer-call", n))
        for c in fi.calls:
            if c.node in region or effect_free(c):
                continue
            ins = {y for a in c.args for y in a} | set(c.target_vids) | set(c.value_vid)
            if ins & reached or c.node in ctl_nodes:
                fn = getattr(getattr(c.op, "function", None), "name", None) or c.kind
                sinks.append((f"call:{fn}", c.node))
                why_ = bounty_problem(fn, c.node, list(c.args) + [set(c.target_vids) | set(c.value_vid)], c.op)
                if why_:
                    self._bounty_why[(f"call:{fn}", c.node)] = why_
        rets = {self.ret_vid(fi)} | {self.ret_vid(fi, i) for i in range(len(fi.f.returns))}
        if rets & reached:
            sinks.append(("return", None))
        return sinks

    def _swallow_arm_facts(self):
        """{swallow site: {"arm": "break-only" | "unknown", "effects", "why"}}, and the chunk
        conditions (self._chunk_C): the failure branch and every branch inside the arm of each
        break-only site of GameMiner._mineFlip (the sites the gate checks), minus any condition
        another site shares. Break-only: every failure
        arm (the catch clauses, or the arm `if (!ok)` / `if (ok)` takes on failure) runs no write,
        event, log, outside or effectful call, ends every path that does not revert in a loop
        break, the success flag reaches nothing but the failure branch, and the values the arm
        defines reach no effect except the miner's bounty (its credit and the MinerBounty and
        MinerWork events), listed as `bounty:<file>:<line>`."""
        out, chunk, other = {}, set(), set()
        for key, lst in sorted(self._swallow_arms.items()):
            why, effects, conds = [], set(), set()
            for fi, cs, pairs in lst:
                if not pairs:
                    why.append("no failure arm recognised")
                bconds = set()
                for arm, branch in pairs:
                    for b in branch:
                        bconds |= fi.cond_of.get(b, set())
                conds |= bconds
                flag = cs.ok_vid if cs.ok_vid is not None else (cs.lvals[0] if cs.lvals else None)
                if flag is None or not self._flag_users_ok(fi, flag, bconds):
                    why.append("the success flag reaches more than the failure branch")
                for arm, branch in pairs:
                    if arm is None:
                        why.append("a condition mixes the flag with other values")
                        continue
                    region, w_ = self._arm_region(fi, arm)
                    why += w_
                    if not any(n.type in (NodeType.BREAK, NodeType.ENDLOOP) for n in region):
                        why.append("no loop break in the arm")
                    for n in region:
                        conds |= fi.cond_of.get(n, set())
                        why += [f"{e} at line {Site(fi, n).line}" for e in self._node_effects(fi, n)]
                    for c in fi.calls:
                        if c.node not in region:
                            continue
                        if c.kind not in ("internal", "library") or self._is_outside(c) or not c.callees:
                            why.append(f"call:{c.kind} at line {Site(fi, c.node).line}")
                            continue
                        for g in c.callees:
                            eff = self._closure_effects(g.fid)
                            if eff:
                                why.append(f"{g.f.name} has {','.join(sorted(eff))}")
                    for eff, n in self._arm_sinks(fi, region):
                        name = eff.split(":", 1)[1] if ":" in eff else None
                        bw = self._bounty_why.get((eff, n))
                        if bw:
                            why.append(bw + (f" at line {Site(fi, n).line}" if n is not None else ""))
                        elif n is not None and fi.decl.split("(")[0] == "GameMiner._mineFlip" \
                                and name in self.BOUNTY_SINKS and self._bounty_sink_declared(fi, eff, n):
                            st = Site(fi, n)
                            effects.add(f"bounty:{st.file}:{st.line}")
                        else:
                            why.append(f"arm value reaches {eff}" + (f" at line {Site(fi, n).line}" if n is not None else ""))
            arm_ = "unknown" if why else "break-only"
            out[key] = {"arm": arm_, "effects": sorted(effects) if arm_ == "break-only" else [],
                        "why": sorted(set(why))[:20], "conditions": len(conds)}
            # chunk conditions come only from the miner's dispatch (the sites the gate checks);
            # a break-only site elsewhere keeps its conditions, and shares none it could cut
            miner = all(fi_.decl.split("(")[0] == "GameMiner._mineFlip" for fi_, _c, _p in lst)
            (chunk if arm_ == "break-only" and miner else other).update(conds)
        self._stop_arms = self._chunk_stop_arms()
        self._chunk_C = (chunk | self._stop_conds) - other
        self._chunk_reach = None
        # only the control edges out of a chunk condition are cut; its data uses stay
        self._chunk_cut = {(x, c) for (x, c) in getattr(self, "_chunk_ctl_pairs", set()) if c in self._chunk_C}
        # and the chunk slice drops the memory-argument edges that only merge other callers'
        # arguments (a callee that never writes the argument, or whose writes the site's out summary
        # carries): the gas meter passed to every helper is the main one
        self._chunk_cut |= getattr(self, "_spurious_back", set())
        # and the miner's control edges that only decide whether a later pass runs in this call or
        # stop a pass at a chunk condition's break (_miner_core_ctrl)
        self._chunk_cut |= self._miner_boundary_pairs()
        # and a call result's dependence on what reaches it inside the callee only through the
        # callee's chunk conditions (where it stops: _chunk_summary_pairs)
        self._chunk_cut |= self._chunk_summary_pairs()
        # an equality test on a constant-return selector's result takes only the guards of that
        # constant's return sites (_selector_edges): the other values' guards are cut
        self._chunk_extra = {}
        for (t, a), guards in self._selector_edges().items():
            self._chunk_cut.add((t, a))
            self._chunk_extra.setdefault(t, set()).update(guards)
        self._rc_memo = {}
        self._reach_memo_nc = {}
        return out

    def _reaches_chunk(self, start):
        """A chunk condition is backward-reachable from start in the identity graph."""
        memo, C, bwd = self._rc_memo, self._chunk_C, self.bwd
        if start in memo:
            return memo[start]

        def succ(x):
            return iter(()) if (x in C or self._is_leaf(x)) else iter(bwd.get(x, ()))
        index, low, onstack, st = {start: 0}, {start: 0}, {start}, [start]
        counter = 1
        acc = {start: start in C}
        work = [(start, succ(start))]
        while work:
            v, it = work[-1]
            advanced = False
            for w in it:
                if w in memo:
                    acc[v] = acc[v] or memo[w]
                    continue
                if w not in index:
                    index[w] = low[w] = counter
                    counter += 1
                    st.append(w)
                    onstack.add(w)
                    acc[w] = w in C
                    work.append((w, succ(w)))
                    advanced = True
                    break
                if w in onstack:
                    low[v] = min(low[v], index[w])
            if advanced:
                continue
            work.pop()
            if work:
                u = work[-1][0]
                low[u] = min(low[u], low[v])
            if low[v] == index[v]:
                comp, b = [], False
                while True:
                    w = st.pop()
                    onstack.discard(w)
                    comp.append(w)
                    b = b or acc[w]
                    if w == v:
                        break
                for w in comp:
                    memo[w] = b
            if work and v in memo:
                u = work[-1][0]
                acc[u] = acc[u] or memo[v]
        return memo[start]

    def _admission_conds(self):
        """{(fid, condition value id)}: the gas meter's admission checks, a branch on the result of
        MineFlipGas.canRun (or its negation). Failing one stops the worker's chunk where it stands
        (the miner's determinism witness covers that the stop point never changes a result)."""
        if getattr(self, "_adm_memo", None) is not None:
            return self._adm_memo
        out = set()
        for fi in self.flist:
            res = set()
            for cs in fi.calls:
                fn = getattr(getattr(cs.op, "function", None), "name", None)
                if fn == "canRun" and any(g.decl.startswith("MineFlipGas.") for g in cs.callees) and cs.lvals:
                    res |= {x for x in cs.lvals if x is not None}
            if not res:
                continue
            for vs in fi.cond_of.values():
                for v in vs:
                    k = self.Vk[v]
                    if v in res:
                        out.add((fi.fid, v))
                        continue
                    defs = fi.defs.get(k[2], []) if k[0] == "L" else []
                    if len(defs) == 1 and isinstance(defs[0], Unary) and self.val(fi, defs[0].rvalue) in res:
                        out.add((fi.fid, v))
                        continue
                    # a combined test `more && canRun(..)` (true: go on) or `done || !canRun(..)`
                    # (true: stop): its refusal arm is taken when the meter refuses or the work
                    # test ends the loop; it is an admission check when that arm is stop-only
                    if self._admission_polarity(fi, v, res) is not None:
                        out.add((fi.fid, v))
        self._adm_memo = out
        return out

    def _admission_results(self, fi):
        """The values of fi that are a MineFlipGas.canRun result."""
        res = set()
        for cs in fi.calls:
            fn = getattr(getattr(cs.op, "function", None), "name", None)
            if fn == "canRun" and any(g.decl.startswith("MineFlipGas.") for g in cs.callees) and cs.lvals:
                res |= {x for x in cs.lvals if x is not None}
        return res

    def _admission_polarity(self, fi, v, res, depth=0):
        """+1 when v is true exactly where a meter admission (a canRun result in `res`) admits,
        conjoined with other tests (`a && canRun(..)`: true means go on); -1 when v is true where
        it refuses, disjoined with other tests (`a || !canRun(..)`: true means stop); else None."""
        if depth > 6 or v is None:
            return None
        if v in res:
            return 1
        k = self.Vk[v]
        defs = fi.defs.get(k[2], []) if k[0] == "L" else []
        if len(defs) != 1:
            return None
        d = defs[0]
        if isinstance(d, Unary) and str(d.type).endswith("BANG"):
            p_ = self._admission_polarity(fi, self.val(fi, d.rvalue), res, depth + 1)
            return None if p_ is None else -p_
        if isinstance(d, Assignment) and not isinstance(d.rvalue, Constant):
            return self._admission_polarity(fi, self.val(fi, d.rvalue), res, depth + 1)
        if isinstance(d, Binary) and d.type in (BinaryType.ANDAND, BinaryType.OROR):
            ps = [self._admission_polarity(fi, self.val(fi, x), res, depth + 1)
                  for x in (d.variable_left, d.variable_right) if not isinstance(x, Constant)]
            want = 1 if d.type == BinaryType.ANDAND else -1
            if want in ps and all(p_ in (None, want) for p_ in ps):
                return want
        return None

    def _stop_region(self, fi, start):
        """(nodes, problems) of a chunk-stop arm: what runs from its first node until a loop break
        or a return (stopping at aborting nodes). A path back to the loop head or a `continue` is
        a problem."""
        region, why, stack = set(), [], [start]
        while stack:
            n = stack.pop()
            if n is None or n in region or self._aborts(n, True):
                continue
            region.add(n)
            if n.type in (NodeType.BREAK, NodeType.ENDLOOP, NodeType.RETURN) or not n.sons:
                continue
            if n.type in (NodeType.STARTLOOP, NodeType.IFLOOP, NodeType.CONTINUE):
                why.append(f"reaches {n.type.name} at line {Site(fi, n).line}")
                continue
            if len(region) > 400:
                why.append("arm region too large")
                break
            stack.extend(n.sons)
        return region, why

    def _progress_local(self, fi, name, svs):
        """name is a local the loop advances (a definition in a loop) whose start (a definition
        outside loops) loads one of the state variables svs (directly or through a getter)."""
        if not name or name.startswith(("TMP_", "REF_", "TUPLE_")) or name in fi.params:
            return False
        cyc = self._cycle_nodes(fi)
        ds = fi.defs.get(name, [])
        if not any(getattr(d, "node", None) in cyc for d in ds):
            return False
        for d in ds:
            if getattr(d, "node", None) in cyc:
                continue
            sl, _w = self._def_slots(fi, d, self.Wclos.get(fi.fid, set()), 0, frozenset())
            if sl and any((x[0] == "S" and x[1] in svs) or (x[0] == "G" and set(x[1]) & svs) for x in sl):
                return True
        return False

    def _stage_constant_ok(self, fi, node, k, svs):
        """The constant k written at node is the stage the code is in: node lies on the true arm
        of a test `L == k` (and is dominated by it) for a local L whose start loads one of svs."""
        for c in fi.nodes:
            if c.type != NodeType.IF:
                continue
            cop = next((op for op in c.irs if isinstance(op, Condition)), None)
            bop = next((op for op in c.irs if isinstance(op, Binary) and cop is not None and op.lvalue is cop.value
                        and op.type == BinaryType.EQUAL), None)
            if bop is None:
                continue
            for a_, b_ in ((bop.variable_left, bop.variable_right), (bop.variable_right, bop.variable_left)):
                if not (isinstance(b_, Constant) and str(b_.value) == str(k)):
                    continue
                ln = getattr(a_, "name", None)
                if not ln or ln.startswith(("TMP_", "REF_")):
                    continue
                starts = [d for d in fi.defs.get(ln, []) if getattr(d, "node", None) not in self._cycle_nodes(fi)
                          and not (isinstance(d, Assignment) and isinstance(d.rvalue, Constant))]
                if not any((lambda sl: sl and any((x[0] == "S" and x[1] in svs) or (x[0] == "G" and set(x[1]) & svs)
                                                  for x in sl))(self._def_slots(fi, d, self.Wclos.get(fi.fid, set()), 0,
                                                                                frozenset())[0]) for d in starts):
                    continue
                st_ = getattr(c, "son_true", None)
                if st_ is None:
                    continue
                # node is dominated by the true arm (every path from the entry to node passes st_)
                # and no path from the test to node defines L again (`stage = 2` after the test)
                if self._dominated_by(fi, node, st_, c) and not self._redefined_between(fi, ln, st_, node):
                    return True
        return False

    def _redefined_between(self, fi, name, start, node):
        """Some path from start to node (not through node) defines the local."""
        dn = {getattr(d, "node", None) for d in fi.defs.get(name, [])}
        seen, st = set(), [start]
        while st:
            y = st.pop()
            if y in seen or y is node:
                continue
            seen.add(y)
            if y in dn and self._reaches(y, node):
                return True
            st.extend(y.sons)
        return False

    def _reaches(self, a, b):
        seen, st = set(), list(a.sons)
        while st:
            y = st.pop()
            if y is b:
                return True
            if y in seen:
                continue
            seen.add(y)
            st.extend(y.sons)
        return False

    def _dominated_by(self, fi, node, arm, ifnode):
        """Every path from the function's entry to node passes arm (taken from ifnode)."""
        entry = fi.f.entry_point
        if entry is None:
            return False
        seen, st = set(), [entry]
        while st:
            y = st.pop()
            if y in seen or y is arm:
                continue
            if y is node:
                return False
            seen.add(y)
            st.extend(y.sons)
        return True

    def _stop_write_problem(self, fi, node, w):
        """None when the stop arm's own write w (at node) stores the position back: the value of
        a local the loop advances from that slot (through casts at the node), or the stage
        constant the code is in; else why."""
        info = self._winfo.get(id(w)) or {}
        svs = {x if self.Vk[x][0] == "S" else self.Vk[x][1] for x in info.get("targets", set())
               if self.Vk[x][0] in ("S", "RS")}
        op = w[5] if len(w) > 5 else None
        if op is None or not svs:
            return f"a write the arm makes is not a resume store (line {Site(fi, node).line})"
        rv = getattr(op, "rvalue", None)
        if isinstance(rv, Constant):
            if self._stage_constant_ok(fi, node, rv.value, svs):
                return None
            return f"the arm writes the constant {rv.value} to {sorted(self.var_name(x) for x in svs)[:2]} (line {Site(fi, node).line})"
        srcs = self._node_sources(fi, node, op)
        if srcs and all(self._progress_local(fi, n_, svs) for n_, _v in srcs):
            return None
        return f"the arm writes {sorted(self.var_name(x) for x in svs)[:2]} from a value that is not its position (line {Site(fi, node).line})"

    def _node_sources(self, fi, node, op):
        """[(name, variable)]: the named variables (not temporaries) op's value comes from through
        the operations at node (casts, arithmetic)."""
        defs = {}
        for o in node.irs:
            lv = getattr(o, "lvalue", None)
            if lv is not None and getattr(lv, "name", "").startswith(("TMP_", "REF_")):
                defs[lv.name] = o
        out, st, seen = [], list(getattr(op, "read", None) or []), set()
        if isinstance(op, Assignment):
            st = [op.rvalue]
        elif not isinstance(op, TypeConversion) and not self._packs(op):
            # arithmetic (`x = pos - 1`, `x += y`): not a copy of a position
            return [("#arith", None)]
        while st:
            v = st.pop()
            nm = getattr(v, "name", None)
            if isinstance(v, Constant) or nm is None or nm in seen:
                continue
            seen.add(nm)
            if nm in defs:
                d_ = defs[nm]
                if not isinstance(d_, (Assignment, TypeConversion)) and not self._packs(d_):
                    out.append(("#arith", None))
                    continue
                st.extend(getattr(d_, "read", None) or [])
                continue
            out.append((nm, v))
        return out

    def _stop_setter_problem(self, fi, c, g):
        """None when the call c in a stop arm is to a setter (g has no effect but its writes)
        whose every argument is a position local of the slots it writes or the stage constant the
        code is in; else why."""
        svs = set(self._var_writes(g.fid))
        if not svs or (self._closure_effects(g.fid) - {"write"}):
            return f"{g.f.name} in a stop arm does more than store a position"
        pmap = self._setter_param_slots(g)
        if pmap is None:
            return f"{g.f.name} in a stop arm stores values that are not copies of its parameters"
        args = list(getattr(c.op, "arguments", None) or [])
        for j, a_ in enumerate(args):
            dest = pmap.get(j)
            if not dest:
                continue                    # a key or unused parameter: it stores nothing
            if isinstance(a_, Constant):
                if not self._stage_constant_ok(fi, c.node, a_.value, dest):
                    return f"{g.f.name} in a stop arm stores the constant {a_.value} (line {Site(fi, c.node).line})"
                continue
            nm = getattr(a_, "name", None)
            src = [(nm, a_)]
            if nm and nm.startswith(("TMP_", "REF_")):
                src = self._node_sources(fi, c.node, next((o for o in c.node.irs if getattr(o, "lvalue", None) is a_), c.op))
            # the argument is the position of exactly the slot this parameter is stored to
            if src and all(self._progress_local(fi, n_, dest) for n_, _v in src):
                continue
            return f"{g.f.name} in a stop arm stores a value that is not that slot's position (line {Site(fi, c.node).line})"
        return None

    def _min_bound_cap(self, fi, b):
        """{X} when the loop bound b is the smaller of a chunk and X: `b = X - c > K ? c + K : X`
        (both of its definitions, on the two arms of that test), so a position reaching X ran
        to the loop's natural end; else empty."""
        ds = fi.defs.get(b, []) if b else []
        if len(ds) != 2 or not all(isinstance(d, Assignment) for d in ds):
            return set()
        nodes = [getattr(d, "node", None) for d in ds]
        for c in fi.nodes:
            if c.type != NodeType.IF or getattr(c, "son_true", None) is None:
                continue
            cop = next((o for o in c.irs if isinstance(o, Condition)), None)
            gt = next((o for o in c.irs if cop is not None and isinstance(o, Binary) and o.lvalue is cop.value), None)
            if gt is None or gt.type != BinaryType.GREATER:
                continue
            sub = next((o for o in c.irs if isinstance(o, Binary) and o.lvalue is gt.variable_left
                        and o.type == BinaryType.SUBTRACTION), None)
            if sub is None:
                continue
            X, base_ = getattr(sub.variable_left, "name", None), getattr(sub.variable_right, "name", None)
            K = gt.variable_right
            arm_t = [d for d, m in zip(ds, nodes) if m is not None and self._dominated_by(fi, m, c.son_true, c)]
            arm_f = [d for d, m in zip(ds, nodes) if m is not None and self._dominated_by(fi, m, c.son_false, c)]
            if len(arm_t) != 1 or len(arm_f) != 1 or getattr(arm_f[0].rvalue, "name", None) != X:
                continue
            tn = arm_t[0].node
            add = next((o for o in tn.irs if isinstance(o, Binary) and o.lvalue is arm_t[0].rvalue
                        and o.type == BinaryType.ADDITION), None)
            if add is None:
                continue
            ops_ = {getattr(add.variable_left, "name", None), getattr(add.variable_right, "name", None)}
            kname = getattr(K, "name", None) if not isinstance(K, Constant) else str(K.value)
            kops = {getattr(v, "name", None) if not isinstance(v, Constant) else str(v.value)
                    for v in (add.variable_left, add.variable_right)}
            if base_ in ops_ and kname in kops and X:
                return {X}
        return set()

    def _setter_param_slots(self, g):
        """{parameter index: state variables it is stored to} when every write of g (with its
        callees) stores a copy (or cast) of one of its parameters; None otherwise (a value
        computed, or read back from storage: `_bump() { cursor = cursor + 1; }`)."""
        out = defaultdict(set)
        names = list(g.params)
        for n in g.nodes:
            for w in g.writes:
                if w[4] is not n:
                    continue
                info = self._winfo.get(id(w)) or {}
                tg = {x if self.Vk[x][0] == "S" else self.Vk[x][1] for x in info.get("targets", set())
                      if self.Vk[x][0] in ("S", "RS")}
                src = self._node_sources(g, n, w[5])
                if not src or any(nm_ not in names for nm_, _v in src):
                    return None
                for nm_, _v in src:
                    out[names.index(nm_)] |= tg
        for cs in g.calls:
            if cs.kind in ("internal", "library") and any(self._var_writes(h.fid) for h in cs.callees):
                return None                 # a write through a further callee: not a plain setter
        return dict(out)

    def _flush_problem(self, c):
        """None when a flush call's callees only add amounts to storage: no event, log, outside or
        pointer call, and every write an accumulation into a variable that chooses no key."""
        for g in c.callees:
            eff = self._closure_effects(g.fid) - {"write"}
            if eff:
                return f"the flush {g.f.name} has {','.join(sorted(eff))}"
            seen, st = set(), [g.fid]
            while st:
                h = st.pop()
                if h in seen:
                    continue
                seen.add(h)
                hi = self.flist[h]
                for w in hi.writes:
                    info = self._winfo.get(id(w))
                    if info is None or w[0] != "var" or not info.get("amount_top") or info.get("counter") \
                            or info["targets"] & self._key_vars():
                        return f"the flush {g.f.name} writes more than an added amount (line {Site(hi, w[4]).line})"
                for cs in hi.calls:
                    st.extend(x.fid for x in cs.callees)
        return None

    def _join_is_return(self, fi, joined):
        """The nodes where a refusal arm rejoins the admitted path only lead to the function's
        return: no loop, break or continue, no storage write, event, log or effectful call."""
        for n in joined:
            if n.type in (NodeType.BREAK, NodeType.ENDLOOP, NodeType.STARTLOOP, NodeType.IFLOOP, NodeType.CONTINUE):
                return False
            if self._node_effects(fi, n):
                return False
        for c in fi.calls:
            if c.node in joined and (c.kind not in ("internal", "library") or self._is_outside(c) or not c.callees
                                     or any(self._closure_effects(g.fid) for g in c.callees)):
                return False
        return True

    def _flush_of(self, fi, c, region):
        """"flush:<callee>" when call c in a stop arm passes only an accumulator: a local whose
        every definition is a constant or adds a non-constant amount to itself (`acc += x`; a
        counter or cursor that adds constants is not one), and the function makes the same call
        with it outside the arm (the flush at normal completion), so the total it hands over is
        the same at any stop; else None."""
        args = [a_ for a_ in (getattr(c.op, "arguments", None) or []) if not isinstance(a_, Constant)]
        if len(args) != 1 or len(c.callees) != 1 or not getattr(args[0], "name", None):
            return None
        acc = args[0]
        defs = fi.defs.get(acc.name, [])
        grows = False
        for d in defs:
            if isinstance(d, Assignment) and isinstance(d.rvalue, Constant):
                continue
            if isinstance(d, Binary) and d.type == BinaryType.ADDITION and \
                    any(getattr(x, "name", None) == acc.name for x in (d.variable_left, d.variable_right)):
                other = d.variable_right if getattr(d.variable_left, "name", None) == acc.name else d.variable_left
                if not isinstance(other, Constant):
                    grows = True
                continue
            return None
        if not grows:
            return None
        g = c.callees[0]
        for c2 in fi.calls:
            if c2 is c or c2.node in region or [h.fid for h in c2.callees] != [g.fid]:
                continue
            a2 = [a_ for a_ in (getattr(c2.op, "arguments", None) or []) if not isinstance(a_, Constant)]
            if len(a2) == 1 and getattr(a2[0], "name", None) == acc.name:
                return f"flush:{g.f.name}"
        return None

    def _chunk_stop_arms(self):
        """{site: {"kind", "arm", "writes", "why"}} for the meter's admission checks (a branch on
        MineFlipGas.canRun, the arm taken when it refuses) and the branches of the miner's dispatch
        loop (GameMiner._mineFlip) with an arm that ends in a break. "stop-only": the arm emits
        nothing, makes no outside or effectful call (internal callees may only write), and every
        store it makes is a position written back: the value of a local the loop advances whose
        start loads that slot (through casts), or the stage constant the code is in (a test
        `L == K` on a local started from that slot dominates it), directly or through a setter (a
        callee with no other effect) whose arguments are such values; a flush hands over an
        accumulated amount to a callee that only adds amounts. Else "unknown" with the reasons.
        The condition values of stop-only arms (self._stop_conds) only decide where a chunk
        stops."""
        out, conds = {}, set()
        adm = self._admission_conds()
        items = []
        for fid, v in sorted(adm):
            fi = self.flist[fid]
            for node, cv in fi.cond_of.items():
                if v not in cv or node.type not in (NodeType.IF, NodeType.IFLOOP):
                    continue
                t, f_ = self._if_sons(node)
                k = self.Vk[v]
                defs = fi.defs.get(k[2], []) if k[0] == "L" else []
                negated = len(defs) == 1 and isinstance(defs[0], Unary)
                pol = self._admission_polarity(fi, v, self._admission_results(fi))
                if pol is not None:
                    negated = pol < 0
                items.append(("admission", fi, node, v, t if negated else f_))
        for fi in self.flist:
            if fi.decl.split("(")[0] != "GameMiner._mineFlip":
                continue
            for node, cv in fi.cond_of.items():
                if node.type != NodeType.IF:
                    continue
                t, f_ = self._if_sons(node)
                for arm, other in ((t, f_), (f_, t)):
                    if arm is None:
                        continue
                    region, w_ = self._stop_region(fi, arm)
                    if not w_ and any(n.type == NodeType.BREAK for n in region) and \
                            all(n.type != NodeType.RETURN for n in region) and \
                            not region & self._stop_region(fi, other)[0]:
                        for v in cv:
                            items.append(("dispatch-break", fi, node, v, arm))
        for kind, fi, node, v, arm in items:
            st = Site(fi, node)
            key = f"{st.file}:{st.line}:{st.decl}:{st.text[:80]}"
            region, why = self._stop_region(fi, arm)
            t_, f2_ = self._if_sons(node)
            other = f2_ if arm is t_ else t_
            joined = set()
            if arm is None:
                why.append("no arm on refusal")
            elif other is not None and region & self._stop_region(fi, other)[0]:
                joined = region & self._stop_region(fi, other)[0]
                if not self._join_is_return(fi, joined):
                    why.append("the refusal arm rejoins the admitted path (it does not stop the chunk)")
            region = region - joined
            flushes = set()
            writes = set()
            for w in fi.writes:
                if w[4] in region:
                    info = self._winfo.get(id(w))
                    if info is None:
                        why.append(f"an unresolved write at line {Site(fi, w[4]).line}")
                        continue
                    writes |= info["targets"]
                    # every write is the position written back: a resume slot's progress value
                    # (a local the loop advances, started from that slot), or the stage the code
                    # is in (`stage == K` holds where K is written)
                    bad = self._stop_write_problem(fi, w[4], w)
                    if bad:
                        why.append(bad)
            for n in region:
                why += [f"{e} at line {Site(fi, n).line}" for e in self._node_effects(fi, n) if e != "write"]
            for c in fi.calls:
                if c.node not in region:
                    continue
                if c.kind not in ("internal", "library") or self._is_outside(c) or not c.callees:
                    why.append(f"call:{c.kind} at line {Site(fi, c.node).line}")
                    continue
                fl = self._flush_of(fi, c, region)
                if fl:
                    # a flush hands the accumulated amount over; what the callee does with it is
                    # checked like any callee: its effects and writes stay, and it may only add
                    # amounts (no event, outside call, key or counter write)
                    bad = self._flush_problem(c)
                    if bad:
                        why.append(bad)
                    else:
                        flushes.add(fl)
                    continue
                for g in c.callees:
                    eff = self._closure_effects(g.fid) - {"write"}
                    if eff:
                        why.append(f"{g.f.name} has {','.join(sorted(eff))}")
                    wr = self.Wna.get(g.fid, set())
                    writes |= wr
                    if wr:
                        bad = self._stop_setter_problem(fi, c, g)
                        if bad:
                            why.append(bad)
            arm_ = "unknown" if why else "stop-only"
            prev = out.get(key)
            if prev is not None and prev["arm"] == "unknown":
                arm_ = "unknown"
            out[key] = {"kind": kind, "arm": arm_, "writes": sorted({self.var_name(x) for x in writes}),
                        "flushes": sorted(flushes), "rejoins_at_return": bool(joined) and arm_ == "stop-only",
                        "why": sorted(set(why) | set(prev["why"] if prev else []))[:12]}
            if arm_ == "stop-only":
                conds.add(v)
        # a condition value shared with an arm that is not stop-only stays a condition
        bad = set()
        for kind, fi, node, v, arm in items:
            st = Site(fi, node)
            if out[f"{st.file}:{st.line}:{st.decl}:{st.text[:80]}"]["arm"] != "stop-only":
                bad.add(v)
        self._stop_conds = conds - bad
        return out

    METER_TYPE = "MineFlipGas.Meter"

    def _meter_vids(self):
        """Value ids of the gas meter: locals, parameters and results of type MineFlipGas.Meter,
        their fields, what a callee leaves in a meter argument, and the values computed inside
        the MineFlipGas library."""
        if getattr(self, "_meter_memo", None) is not None:
            return self._meter_memo
        out = set()
        mlib = {fi.fid for fi in self.flist if fi.decl.startswith("MineFlipGas.")}
        for fi in self.flist:
            names = set()
            for v in list(getattr(fi.f, "variables", []) or []) + list(fi.f.parameters) + list(fi.f.returns):
                if self.METER_TYPE in str(getattr(v, "type", "")):
                    names.add(v.name)
            for n in fi.nodes:
                for op in n.irs:
                    lv = getattr(op, "lvalue", None)
                    if lv is not None and self.METER_TYPE in str(getattr(lv, "type", "")):
                        names.add(lv.name)
            for nm in names:
                for suf in ("", "#all", ".floor", ".multiplierBps", ".mustProgress", ".bounded"):
                    x = self.V.get(("L", fi.fid, (nm or "") + suf))
                    if x is not None:
                        out.add(x)
            for cs in fi.calls:
                for i, o in cs.outs:
                    if any(i < len(g.f.parameters) and self.METER_TYPE in str(g.f.parameters[i].type) for g in cs.callees):
                        out.add(o)
        out |= {x for x, k in enumerate(self.Vk) if len(k) > 1 and isinstance(k[1], int) and k[1] in mlib}
        self._meter_memo = out
        return out

    def _chunk_summary_pairs(self):
        """Edges (call result, source) the chunk slices cut: the call summaries (_summaries) taken
        again with the control edges out of the chunk conditions dropped inside every callee; a
        source the full summary gives a result (an argument, a storage or block value) and the
        chunk summary does not reaches it only through where the callee stops (the gas meter
        passed to a worker's helper decides how far it gets, not what it computes)."""
        C = getattr(self, "_chunk_C", set())
        if not C:
            return set()
        P2, R2 = defaultdict(set), defaultdict(set)
        lval_site = self._lval_site
        saved = (self.P_ret, self.RetDeps)

        def site_srcs2(cs, pos, D):
            self.P_ret, self.RetDeps = P2, R2
            try:
                return self._site_srcs(cs, pos, D)
            finally:
                self.P_ret, self.RetDeps = saved
        changed, rounds = True, 0
        while changed and rounds < 60:
            changed = False
            rounds += 1
            for fi in self.flist:
                pidx = {v: i for i, v in enumerate(self._param_vids(fi))}
                for pos in list(range(self.nret(fi))) + [("out", i) for i in fi.outparams]:
                    if isinstance(pos, tuple):
                        pn = fi.f.parameters[pos[1]].name or f"#p{pos[1]}"
                        starts = {self.vid(("L", fi.fid, pn))}
                        pall = self.V.get(("L", fi.fid, pn + "#all"))
                        if pall is not None:
                            starts.add(pall)
                    else:
                        starts = {self.ret_vid(fi, pos)}
                    seen, stack, P, D = set(starts), list(starts), set(), set()
                    while stack:
                        x = stack.pop()
                        if x in pidx:
                            P.add(pidx[x])
                        if self.Vk[x][0] in ("S", "SV", "RS", "VAL"):
                            D.add(x)
                            continue
                        nxt = set(fi.deps.get(x, ())) | fi.sdeps.get(x, set()) | (fi.cdeps.get(x, set()) - C)
                        for cs, cpos in lval_site.get(x, ()):
                            nxt |= site_srcs2(cs, cpos, D)
                        for y in nxt:
                            if y not in seen:
                                seen.add(y)
                                stack.append(y)
                    key = (fi.fid, pos)
                    if isinstance(pos, tuple):
                        P.discard(pos[1])
                    if P - P2[key] or D - R2[key]:
                        P2[key] |= P
                        R2[key] |= D
                        changed = True
        self._chunk_summ = (P2, R2)
        pairs = set()
        for fi in self.flist:
            for cs in fi.calls:
                for pos, lv in list(enumerate(cs.lvals)) + [(("out", i), o) for i, o in cs.outs]:
                    if lv is None:
                        continue
                    D1, D2 = set(), set()
                    full = self._site_srcs(cs, pos, D1) | D1
                    cut = site_srcs2(cs, pos, D2) | D2
                    pairs |= {(lv, y) for y in full - cut if y is not None}
        return pairs

    def _miner_core_ctrl(self):
        """{node: condition nodes} for GameMiner._mineFlip on its graph with the loop's back edges
        removed (a pass ends at the latch) and the break arm of every chunk condition removed (the
        condition always lets the pass go on): the conditions that decide what runs in a pass.
        A dependence on the full graph that is not here only decides whether a later pass runs in
        this call (the back edge: every pass reselects from state, so the work moves to the next
        call) or reaches its node only past a chunk condition's stop (a chunk boundary). None
        without the miner."""
        C = getattr(self, "_chunk_C", set())
        memo = getattr(self, "_mcore_memo", None)
        if memo is not None and memo[0] == (id(C), len(C)):
            return memo[1]
        self._mcore_memo = ((id(C), len(C)), None)
        M = next((fi for fi in self.flist if fi.decl.split("(")[0] == "GameMiner._mineFlip"), None)
        if M is None or not M.nodes:
            return None
        loops = [h for h in M.nodes if h.type == NodeType.IFLOOP]
        body = {}
        for h in loops:
            b_, st_ = set(), list(h.sons)
            while st_:
                y = st_.pop()
                if y in b_ or y is h:
                    continue
                b_.add(y)
                st_.extend(y.sons)
            body[h] = {y for y in b_ if self._reaches(y, h)}
        back = {(x, h) for h in loops for x in h.fathers if x in body[h]}
        in_loop = set().union(*body.values()) if body else set()

        def leaves_pass(s_, h):
            """every path from s_ leaves the loop of h (a break, a return, an abort) before the latch"""
            seen, st_ = set(), [s_]
            while st_:
                y = st_.pop()
                if y in seen:
                    continue
                seen.add(y)
                if y is h or (y, h) in back:
                    return False
                if y not in body[h]:
                    continue
                st_.extend(y.sons)
            return True
        drop = set(back)
        for a in M.nodes:
            if a.type != NodeType.IF or not (M.cond_of.get(a, set()) & C):
                continue
            h = next((h for h in loops if a in body[h]), None)
            if h is None or len(a.sons) != 2:
                continue
            stop = [s_ for s_ in a.sons if leaves_pass(s_, h)]
            if len(stop) == 1:
                drop.add((a, stop[0]))
        sons = {n: [y for y in n.sons if (n, y) not in drop] for n in M.nodes}
        exits = [n for n in M.nodes if not sons[n] and not self._aborts(n, True)]
        live, stack = set(), list(exits)
        fathers = defaultdict(list)
        for n in M.nodes:
            for y in sons[n]:
                fathers[y].append(n)
        while stack:
            n = stack.pop()
            if n in live:
                continue
            live.add(n)
            stack.extend(fathers[n])
        EXIT = object()
        pdom = {n: set(live) | {EXIT} for n in live}
        order = [n for n in M.nodes if n in live]
        changed = True
        while changed:
            changed = False
            for n in reversed(order):
                succ = [y for y in sons[n] if y in live]
                new = (set.intersection(*(pdom[y] for y in succ)) | {n}) if succ else {n, EXIT}
                if new != pdom[n]:
                    pdom[n] = new
                    changed = True
        ipdom = {}
        for n in live:
            cands = [c for c in pdom[n] if c is not n and c is not EXIT]
            ipdom[n] = max(cands, key=lambda c: len(pdom[c])) if cands else None
        ctrl = defaultdict(set)
        split = {n for (n, v, op, k) in M.conds if k == "split"}
        for a in live:
            if a.type not in (NodeType.IF, NodeType.IFLOOP) and a not in split:
                continue
            for b in sons[a]:
                if b not in live or b in pdom[a]:
                    continue
                stop_, cur, guard = ipdom.get(a), b, 0
                while cur is not None and cur is not stop_ and guard < 10000:
                    ctrl[cur].add(a)
                    cur = ipdom.get(cur)
                    guard += 1
        # a node no pass reaches on the reduced graph (only past a stop) keeps no core condition
        self._mcore_memo = ((id(C), len(C)), (M, ctrl, in_loop))
        return self._mcore_memo[1]

    def _miner_action_conds(self):
        """(condition ids of the miner that are a function of the pass's selected action, S): a
        test of the selected action against an enum member (through copies, `!`, `&&`, `||`), and
        a flag every definition of which assigns a constant under such conditions only
        (`basicResult`, `externalWorker`): given the actions possible at a node (S, the selection's
        forward narrowing) they decide nothing the selector's guards of those actions do not.
        None without the selection facts."""
        memo = getattr(self, "_mac_memo", "unset")
        if memo != "unset":
            return memo
        self._mac_memo = None
        sel = self._midday_selection()
        if sel is None:
            return None
        M, S, tracked = sel["miner"], sel["S"], set(sel["tracked"])
        det = set(tracked)
        loopc = {v for n_, vs in M.cond_of.items() if n_.type == NodeType.IFLOOP for v in vs}
        enum_k = lambda v: self._enum_const(M, v) is not None
        changed = True
        while changed:
            changed = False
            for name, ds in M.defs.items():
                if name in det or not ds:
                    continue
                ok = True
                for d in ds:
                    if isinstance(d, Binary) and d.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL):
                        a_, b_ = d.variable_left, d.variable_right
                        ok = (getattr(a_, "name", None) in det and (enum_k(b_) or getattr(b_, "name", None) in det)) or \
                             (getattr(b_, "name", None) in det and enum_k(a_))
                    elif isinstance(d, Binary) and d.type in (BinaryType.ANDAND, BinaryType.OROR):
                        ok = all(getattr(x, "name", None) in det for x in (d.variable_left, d.variable_right))
                    elif isinstance(d, Unary) and str(d.type).endswith("BANG"):
                        ok = getattr(d.rvalue, "name", None) in det
                    elif isinstance(d, Assignment):
                        rv = d.rvalue
                        if isinstance(rv, Constant):
                            # a constant flag: decided only by action-determined conditions
                            # (its in-pass conditions: the loop's own test decides only whether a
                            # pass runs, the chunk stops nothing about the value)
                            n_ = getattr(d, "node", None)
                            cv, _bv, u = self._ctrl_cond_vids_core(M, n_) if n_ is not None else (set(), set(), True)
                            cv = set(cv) - loopc
                            ok = not u and all(self.Vk[c][0] in ("L", "T") and self.Vk[c][2] in det for c in cv)
                        else:
                            ok = getattr(rv, "name", None) in det
                    else:
                        ok = False
                    if not ok:
                        break
                if ok:
                    det.add(name)
                    changed = True
        vids = set()
        for n_, vs in M.cond_of.items():
            for v in vs:
                if self.Vk[v][0] in ("L", "T") and self.Vk[v][2] in det:
                    vids.add(v)
        self._mac_memo = (vids, S, set(sel["cur"]))
        return self._mac_memo

    PHASE_REQUEST_ACTIONS = ("RequestDaily", "RequestMidday")

    ALL_PHASES = ("IN_WINDOW", "PRE_REQUEST", "TERMINAL")

    def _action_phases(self):
        """({action: phases}, {return node: phase}, selector fi) for the miner's selector, derived from
        the path conditions of its return sites (walking its graph from the entry): a return under
        `gameOver` or the liveness test is TERMINAL (the liveness Wait, which can run while a word
        is pending, is IN_WINDOW), under the loan-seizure test or a true request-active test or the
        incomplete-word arm of `_rngComplete()` is IN_WINDOW, and past the complete-word arm is
        PRE_REQUEST. The request actions' own dispatches seal the request: AT_REQUEST for their
        writes (their selection is PRE_REQUEST). None without the selection facts."""
        memo = getattr(self, "_aphase_memo", "unset")
        if memo != "unset":
            return memo
        self._aphase_memo = None
        sel = self._midday_selection()
        if sel is None:
            return None
        g = self.flist[sel["selector"]]
        tag_calls = {"_rngComplete": "complete", "_rngRequestActive": "active", "_livenessTriggered": "liveness",
                     "_loansDuePending": "loans"}

        def tags(n):
            out = set()
            for op in n.irs:
                if isinstance(op, (InternalCall, LibraryCall)) and getattr(op.function, "name", None) in tag_calls:
                    out.add(tag_calls[op.function.name])
                for r in (getattr(op, "read", None) or []):
                    if isinstance(r, StateVariable) and r.name == "gameOver":
                        out.add("gameover")
            return out

        def negated_complete(n):
            cop = next((o for o in n.irs if isinstance(o, Condition)), None)
            v = getattr(cop, "value", None) if cop is not None else None
            ds = g.defs.get(getattr(v, "name", None), []) if v is not None else []
            return len(ds) == 1 and isinstance(ds[0], Unary)

        def implied(v, truth, depth):
            """{(predicate tag, value)} that `v == truth` proves."""
            if v is None or depth > 8:
                return set()
            if isinstance(v, StateVariable):
                return {("gameover", truth)} if v.name == "gameOver" else set()
            ds = g.defs.get(getattr(v, "name", None), [])
            if len(ds) != 1:
                return set()
            d = ds[0]
            if isinstance(d, (InternalCall, LibraryCall)):
                t_ = tag_calls.get(getattr(d.function, "name", None))
                return {(t_, truth)} if t_ else set()
            if isinstance(d, Unary) and str(d.type).endswith("BANG"):
                return implied(d.rvalue, not truth, depth + 1)
            if isinstance(d, Binary):
                if d.type == BinaryType.ANDAND and truth:
                    return implied(d.variable_left, True, depth + 1) | implied(d.variable_right, True, depth + 1)
                if d.type == BinaryType.OROR and not truth:
                    return implied(d.variable_left, False, depth + 1) | implied(d.variable_right, False, depth + 1)
            if isinstance(d, Assignment):
                return implied(d.rvalue, truth, depth + 1)
            return set()

        def arm_label(lits):
            # every proven predicate must point to the same phase; predicates that disagree (an
            # impossible arm, or a meaning not modelled) leave the arm unlabelled: every phase
            labs = set()
            for tg_, val in lits:
                if tg_ == "gameover" and val:
                    labs.add("TERMINAL")
                elif tg_ == "liveness" and val:
                    labs.add("LIVENESS")
                elif (tg_ in ("loans", "active") and val) or (tg_ == "complete" and not val):
                    labs.add("IN_WINDOW")
                elif tg_ == "complete" and val:
                    labs.add("PRE_REQUEST")
            return next(iter(labs)) if len(labs) == 1 else None

        def ret_label(n):
            for op in n.irs:
                if isinstance(op, Return):
                    vals = list(op.values)
                    if len(vals) == 1 and getattr(vals[0], "name", None):
                        ds = g.defs.get(vals[0].name, [])
                        if len(ds) == 1 and isinstance(ds[0], Member):
                            return str(ds[0].variable_right)
            return None
        node_phase = {}
        seen = set()
        stack = [(g.f.entry_point, None)] if g.f.entry_point is not None else []
        while stack:
            n, lab = stack.pop()
            if n is None or (n, lab) in seen:
                continue
            seen.add((n, lab))
            a = ret_label(n)
            if a is not None:
                ph = lab
                if lab == "LIVENESS":
                    ph = "IN_WINDOW" if a == "Wait" else "TERMINAL"
                # a return before any phase test can be taken in every phase
                for ph_ in ((ph,) if ph else self.ALL_PHASES):
                    node_phase.setdefault(n, set()).add((a, ph_))
            if n.type == NodeType.IF and len(n.sons) == 2:
                t, f_ = self._if_sons(n)
                tg = tags(n)
                lt, lf = lab, lab
                if lab is None and tg:
                    # each arm is labelled only by the predicate values its condition proves there
                    # (through `!`, `&&` on the true arm, `||` on the false arm); any other shape
                    # leaves the arm unlabelled, which is every phase
                    cop = next((o for o in n.irs if isinstance(o, Condition)), None)
                    cv_ = getattr(cop, "value", None) if cop is not None else None
                    lt = arm_label(implied(cv_, True, 0))
                    lf = arm_label(implied(cv_, False, 0))
                stack += [(t, lt), (f_, lf)]
            else:
                stack += [(y, lab) for y in n.sons]
        phases = defaultdict(set)
        for n, pairs in node_phase.items():
            for a, ph in pairs:
                phases[a].add(ph)
        out = {a: sorted(v) for a, v in sorted(phases.items())}
        self._aphase_memo = (out, {n: sorted({ph for _a, ph in v}) for n, v in node_phase.items()}, g)
        return self._aphase_memo

    def _phase_facts(self, D, decisions, input_writers, outside=()):
        """(action_phase, var_writer_phases, in-window guard leaves {leaf: player-writable}, per
        decision index the phases of the actions whose call graph reaches it). A write's phase is
        its action's (AT_REQUEST for the request actions' dispatches; the miner's own writes take
        the actions the selection may hold at the write: _midday_selection's S)."""
        ap = self._action_phases()
        sel = self._midday_selection()
        if ap is None or sel is None:
            return None
        aph, node_phase, g = ap
        M, S, cur = sel["miner"], sel["S"], set(sel["cur"])

        def wphase(a):
            a = str(a).split(".")[-1]
            return {"AT_REQUEST"} if a in self.PHASE_REQUEST_ACTIONS else set(aph.get(a, self.ALL_PHASES))
        vph = defaultdict(set)
        fph = defaultdict(set)              # function -> phases of the passes that run it
        direct = {}
        for fi in self.flist:
            d_ = set()
            for w in fi.writes:
                info = self._winfo.get(id(w))
                if info:
                    d_ |= {self.var_name(t_) for t_ in info["targets"]}
            direct[fi.fid] = d_
        for (csid, t), acts in sel["acts_of"].items():
            if not acts:
                continue
            ph = set().union(*(wphase(a) for a in acts))
            # (the target's call closure with call contexts respected, as the chunk facts' worker
            # closures: a call bound by selector reaches only its own context's targets)
            for x in self._ctx_closure(t):
                fph[x] |= ph
                for v in direct.get(x, ()):
                    vph[v] |= ph
        allph = set().union(*(set(v) for v in aph.values())) | {"AT_REQUEST"}
        for n in M.nodes:
            acts = set().union(*(set(S.get(n, {}).get(v, ())) for v in cur)) if S.get(n) else set()
            ph = set().union(*(wphase(a) for a in acts)) if acts else set(allph)
            for w in M.writes:
                if w[4] is n:
                    info = self._winfo.get(id(w))
                    for t_ in (info or {}).get("targets", ()):
                        vph[self.var_name(t_)] |= ph
            for cs in M.calls:
                # (internal calls, and the miner's own outside calls such as the bounty credit;
                # the worker dispatch is taken per target above)
                if cs.node is n and (cs.kind in ("internal", "library", "high")):
                    for c_ in cs.callees:
                        for x in self._ctx_closure(c_.fid):
                            fph[x] |= ph
                            for v in direct.get(x, ()):
                                vph[v] |= ph
        fph[M.fid] |= allph
        # the in-window guard leaves: what the selector reads on its IN_WINDOW return paths
        guards = set()
        for n, phs in node_phase.items():
            if "IN_WINDOW" in phs:
                cv, _u = self._ctrl_cond_vids(g, n)
                for v in cv:
                    guards |= set(self._decode(self._slice_bits(v)))
        gl = {}
        for v in guards:
            k = self.Vk[v]
            if k[0] in ("S", "RS"):
                nm = self.var_name(v if k[0] == "S" else k[1])
                gl[nm] = bool(set(input_writers.get(nm, {}).get("player", ())) - set(self.CRANK_ENTRIES))
        # a decision a non-crank entry's transaction can run (any time, any phase) is not confined
        # to the crank's passes: PLAYER (a player entry) or ROLE (a role-gated entry)
        oph = defaultdict(set)
        for efi, label in outside:
            for x in self.entry_closure(efi):
                oph[x].add(label)
        dph = {}
        for i, d in enumerate(D):
            ph = set()
            for fid in d["fids"]:
                ph |= fph.get(fid, set()) | oph.get(fid, set())
            dph[i] = sorted(ph)
        return aph, {v: sorted(p_) for v, p_ in sorted(vph.items())}, dict(sorted(gl.items())), dph

    def _selector_guards(self, gfid):
        """{enum member name: condition ids deciding a return of it (None: one has no condition
        value)} for a selector function (every return an enum constant), else None."""
        memo = self.__dict__.setdefault("_selg_memo", {})
        if gfid in memo:
            return memo[gfid]
        fi = self.flist[gfid]
        rets = {}
        for op in fi.returns_ops:
            vals = list(op.values)
            lab = None
            if len(vals) == 1 and getattr(vals[0], "name", None):
                ds = fi.defs.get(vals[0].name, [])
                if len(ds) == 1 and isinstance(ds[0], Member) and type(ds[0].variable_left).__name__ == "EnumContract":
                    lab = str(ds[0].variable_right)
            if lab is None:
                memo[gfid] = None
                return None
            rets.setdefault(lab, []).append(op.node)
        out = {}
        for lab, nodes in rets.items():
            gs, unk = set(), False
            for n in nodes:
                cv, u = self._ctrl_cond_vids(fi, n)
                gs |= cv
                unk = unk or u
            out[lab] = None if unk else gs
        memo[gfid] = out or None
        return memo[gfid]

    def _ctrl_cond_vids_core(self, g, node):
        """(core condition ids, boundary-only condition ids, unknown) for node of g: as
        _ctrl_cond_vids, split for the miner (_miner_core_ctrl) into the conditions that decide
        what a pass runs and those that only decide whether it runs in this call; every other
        function has no boundary-only conditions."""
        cv, u = self._ctrl_cond_vids(g, node)
        mc = self._miner_core_ctrl()
        if mc is None or g is not mc[0]:
            return cv, set(), u
        M, ctrl, _in = mc
        core, seen, stack = set(), set(), [node]
        while stack:
            n = stack.pop()
            for c in ctrl.get(n, ()):
                if c in seen:
                    continue
                seen.add(c)
                core |= g.cond_of.get(c) or {v for (n_, v, _op, k_) in g.conds
                                             if n_ is c and v is not None and k_ in ("branch", "try", "split")}
                stack.append(c)
        core &= set(cv)
        return core, set(cv) - core, u

    def _selection_commuting(self):
        """The selectable actions that commute with every other one (Bernstein: neither writes what
        the other reads or writes, over the closures of the dispatch targets that run them), and the
        conflicting pairs with the variables in conflict (self._selection_conflicts). None without
        the selection facts."""
        memo = getattr(self, "_selcomm_memo", "unset")
        if memo != "unset":
            return memo
        self._selcomm_memo = None
        sel = self._midday_selection()
        if sel is None:
            return None
        R = {fi.fid: set() for fi in self.flist}
        for fi in self.flist:
            for dst, srcs in fi.deps.items():
                R[fi.fid] |= {x for x in srcs if x is not None and self.Vk[x][0] in ("S", "RS")}
            R[fi.fid] |= {v for (_n, v, _op, _k) in fi.conds if v is not None and self.Vk[v][0] in ("S", "RS")}
            for cs in fi.calls:
                R[fi.fid] |= set(cs.getters)
        changed = True
        while changed:
            changed = False
            for fi in self.flist:
                n0 = len(R[fi.fid])
                for cs in fi.calls:
                    for g in cs.callees:
                        R[fi.fid] |= R[g.fid]
                if len(R[fi.fid]) != n0:
                    changed = True
        tgts = defaultdict(set)
        for (_c, t), a in sel["acts_of"].items():
            for k in (a or ()):
                tgts[str(k).split(".")[-1]].add(t)
        W = {a: set().union(*(self.Wna.get(t, set()) for t in ts)) for a, ts in tgts.items()}
        Rd = {a: set().union(*(R.get(t, set()) for t in ts)) for a, ts in tgts.items()}
        acts = sorted(tgts)
        conflicts, bad = {}, set()
        for i, a in enumerate(acts):
            for b in acts[i + 1:]:
                c = (W[a] & (W[b] | Rd[b])) | (W[b] & Rd[a])
                if c:
                    conflicts[f"{a}|{b}"] = sorted({self.var_name(x) if self.Vk[x][0] == "S" else str(self.Vk[x][:2])
                                                    for x in c})
                    bad |= {a, b}
        self._selection_conflicts = conflicts
        self._selcomm_memo = set(acts) - bad
        return self._selcomm_memo

    def _miner_site_conds(self, cs, targets, cv, bv, sel, node=None, split=False):
        """(conditions, boundary-only conditions) deciding a miner call site (or, with `node`, a
        miner write): which worker a pass runs is the action the selection returned, so the
        miner's own tests of that action (_miner_action_conds) are replaced by the selector's
        guards of the actions possible there: for a dispatch, the actions that encode the
        target's selector (acts_of); elsewhere the actions the forward narrowing leaves at the
        node. An unknown action set keeps the conditions as they are."""
        mac = self._miner_action_conds()
        ms_ = self._midday_selection()
        sg = (self._selector_guards(ms_["selector"]) if ms_ else None) or {}
        if mac is None or not sg:
            return (cv, bv, set()) if split else (cv, bv)
        det, S, cur = mac
        acts = set()
        if node is None and cs.kind not in ("internal", "library"):
            for t in targets:
                a_ = sel["acts_of"].get((id(cs), t))
                if not a_:
                    return (cv, bv, set()) if split else (cv, bv)
                acts |= set(a_)
        else:
            n_ = node if node is not None else cs.node
            st = S.get(n_)
            if st is None:
                return (cv, bv, set()) if split else (cv, bv)
            for v in cur:
                acts |= set(st.get(v, ()))
        gs_ = [sg.get(str(k).split(".")[-1]) for k in acts]
        if not acts or any(g_ is None for g_ in gs_):
            return (cv, bv, set()) if split else (cv, bv)
        add_ = set().union(*gs_)
        if not split:
            return (set(cv) - det) | add_, set(bv) - det
        # the selector's guards only decide whether (and before which other action) this action
        # runs in this call; that is admission, not control of what it writes, only when the
        # action commutes with every other selectable action (_selection_commuting)
        comm = self._selection_commuting()
        if comm is not None and all(str(k).split(".")[-1] in comm for k in acts):
            return set(cv) - det, set(bv) - det, add_
        return (set(cv) - det) | add_, set(bv) - det, set()

    def _miner_boundary_pairs(self):
        """Control edges (value, condition) of the miner that only decide whether a pass runs in
        this call (_miner_core_ctrl): cut in the crank's chunk slices like a chunk condition's."""
        mc = self._miner_core_ctrl()
        if mc is None:
            return set()
        M, ctrl, _in = mc
        direct = lambda n, c_: {v for c in c_.get(n, ()) for v in M.cond_of.get(c, set())}
        keep, every = defaultdict(set), defaultdict(set)
        for n in M.nodes:
            full, core = direct(n, M.ctrl), direct(n, ctrl)
            xs = []
            for op in n.irs:
                lv = getattr(op, "lvalue", None)
                x = self.val(M, lv) if lv is not None else None
                if x is not None:
                    xs.append(x)
            for cs in M.calls:
                if cs.node is n:
                    xs += [o for _i, o in cs.outs] + ([cs.asmret] if cs.asmret is not None else [])
            for x in xs:
                every[x] |= full
                keep[x] |= core
        return {(x, c) for x, cs_ in every.items() for c in cs_ - keep[x]}

    def _ctx_graph(self):
        """(function of each value, parameter flags, callers per function, return edges): the
        call structure the context-matched walks (_ctx_walker) read. Return edges run from a
        callee's return position to the result it gives its caller (the identity graph has only
        the callee's summary there)."""
        memo = getattr(self, "_ctxg_memo", None)
        if memo is not None and memo[0] == len(self.Vk):
            return memo[1]
        N = len(self.Vk)
        fidof, isparam = [None] * N, [False] * N
        for v, k in enumerate(self.Vk):
            if k[0] in ("L", "T", "R"):
                fidof[v] = k[1]
            if k[0] == "L":
                isparam[v] = str(k[2]).split(".")[0].split("#")[0] in self.flist[k[1]].params
        callers, retf = defaultdict(set), defaultdict(set)
        for fi in self.flist:
            for cs in fi.calls:
                gs = list(cs.callees)
                for inner in self.helper_sites.get(id(cs), ()):
                    gs += list(self.ctx_callees.get((id(inner), id(cs)), ()))
                for g in gs:
                    callers[g.fid].add(fi.fid)
                low = cs.kind not in ("internal", "library", "high")
                for g in cs.callees:
                    n_ = self.nret(g)
                    for pos, lv in enumerate(cs.lvals):
                        if lv is None:
                            continue
                        ps = range(n_) if (low or (len(cs.lvals) == 1 and n_ > 1)) else ([pos] if pos < n_ else [])
                        for p_ in list(ps) + ["all"]:
                            rv = self.V.get(("R", g.fid, p_))
                            if rv is not None:
                                retf[rv].add(lv)
        out = (fidof, isparam, callers, retf)
        self._ctxg_memo = (N, out)
        return out

    def _ctx_walker(self, cut, rets, bad, noexp, extra=None):
        """A forward walk over the identity graph (less the `cut` edges, never into a value `bad`
        holds, not on from a value `noexp` holds) that matches calls and returns: an edge into a
        callee's parameter is a call, an edge out of a callee's parameter (a memory argument's
        round trip, _spurious_back included) or, with `rets`, from its return position to the
        caller's result is a return. Entering a callee, the walk takes the callee's same-level
        summary (what it reaches inside, and the values its returns reach) and goes on only at the
        returns into the calling function; a walk that starts inside a function returns to any
        caller. Returns walk(starts, inside=None, exits=(), barrier=()) -> the values reached;
        starts are (value, function of the condition it is defined under or None): a callee
        parameter bound under the caller's condition is the call from that caller. With
        `inside` (a function test), the walk stays in the functions it admits and leaves them only
        into a function in `exits` (the miner a worker returns to), after which it is unrestricted but never enters a
        value in `barrier`."""
        fidof, isparam, callers, retf = self._ctx_graph()
        spall = getattr(self, "_spurious_back", set())
        fwd = defaultdict(set)
        for dst, srcs in self.bwd.items():
            for y in srcs:
                fwd[y].add(dst)
        for t_, gs_ in (extra or {}).items():
            for g2 in gs_:
                fwd[g2].add(t_)

        def kind(y, z):
            fy, fz = fidof[y], fidof[z]
            if (z, y) in spall:
                return "ret"
            if fy is None or fz is None:
                return "plain"
            if fy == fz:
                return "intra"
            if isparam[z] and not isparam[y]:
                return "call"
            if isparam[y] and not isparam[z]:
                return "ret"
            a, b = fz in callers.get(fy, ()), fy in callers.get(fz, ())
            if a and not b:
                return "ret"
            if b and not a:
                return "call"
            return "plain"

        def succs(y):
            for z in fwd.get(y, ()):
                if (z, y) in cut or bad(z):
                    continue
                yield z, kind(y, z)
            if rets:
                for z in retf.get(y, ()):
                    if not bad(z):
                        yield z, "ret"
        SUM = {}

        def summary(e):
            """(return targets, values reached, escapes) of the callee entered at e."""
            r = SUM.get(e)
            if r == "busy":
                return None                 # recursion: the caller walks it unmatched
            if r is not None:
                return r
            SUM[e] = "busy"
            g = fidof[e]
            seen, st, ex, vis, esc = {e}, [e], set(), set(), set()
            while st:
                y = st.pop()
                vis.add(y)
                if noexp(y):
                    continue
                for z, k in succs(y):
                    if k == "intra":
                        if z not in seen:
                            seen.add(z)
                            st.append(z)
                    elif k == "call":
                        s_ = summary(z)
                        if s_ is None:
                            esc.add(z)
                            continue
                        vis |= s_[1]
                        esc |= s_[2]
                        for w in s_[0]:
                            if fidof[w] == g and w not in seen:
                                seen.add(w)
                                st.append(w)
                    elif k == "ret":
                        ex.add(z)
                    else:
                        esc.add(z)
            r = (frozenset(ex), frozenset(vis), frozenset(esc))
            SUM[e] = r
            return r

        def walk(starts, inside=None, exits=(), barrier=()):
            r0 = inside is not None
            vis, seen, st = set(), set(), []

            def push(z, rin):
                if (z, rin) not in seen:
                    seen.add((z, rin))
                    st.append((z, rin))
            for h, f_ in starts:
                if f_ is not None and fidof[h] is not None and fidof[h] != f_:
                    s_ = summary(h)
                    if s_ is not None:
                        vis |= s_[1]
                        for w in s_[0]:
                            if fidof[w] == f_:
                                push(w, r0)
                        for w in s_[2]:
                            push(w, r0)
                        continue
                push(h, r0)
            while st:
                y, rin = st.pop()
                vis.add(y)
                if noexp(y):
                    continue
                for z, k in succs(y):
                    if r0 and z in barrier:
                        continue
                    if k == "call":
                        s_ = summary(z)
                        if s_ is None:
                            push(z, rin)
                            continue
                        vis |= s_[1]
                        for w in s_[0]:
                            if fidof[w] == fidof[y]:
                                push(w, rin)
                        for w in s_[2]:
                            push(w, rin)
                        continue
                    fz = fidof[z]
                    if rin and fz is not None and not inside(fz):
                        if fz in exits:
                            push(z, False)
                        continue
                    push(z, rin)
            return vis
        return walk

    def _chunk_local_facts(self, D):
        """{"heads": {label: "chunk-local" | "resume-anchored"}, "reach": {D index: chunk-local labels},
        "stops": {D index: worker selectors}, "runs": {D index: worker selectors}}.
        A cut head (a value defined under a chunk condition's control) is resume-anchored when every
        root its data comes from inside its function (through locals) is a storage slot the worker
        that runs it writes (the cursor it resumes from); otherwise chunk-local (a literal start, a
        fresh counter or accumulator, a parameter or a call result). `reach`: the word and
        stored-selection decisions a chunk-local head reaches through data alone (not through
        storage or another chunk condition), other than chunk conditions themselves, the meter
        library and amount sinks: there the stop point itself reaches a selection. `stops`: the
        worker entries (selectors of the miner's dispatch targets) holding a chunk condition the
        decision's slice crosses (`*` for one of the miner's own); `runs`: the worker entries whose
        call closure runs the decision's function."""
        C = self._chunk_C
        heads = defaultdict(set)
        for (x, c) in self._chunk_cut:
            if c in C:
                heads[c].add(x)
        allh = set().union(*heads.values()) if heads else set()
        # worker entries: the callees of the miner's swallow sites
        workers = {}
        for key, lst in self._swallow_arms.items():
            for fi_, cs, _p in lst:
                if fi_.decl.split("(")[0] != "GameMiner._mineFlip":
                    continue
                gs = list(cs.callees)
                for inner in self.helper_sites.get(id(cs), ()):
                    gs += list(self.ctx_callees.get((id(inner), id(cs)), ()))
                for g in gs:
                    sel = getattr(g.f, "solidity_signature", None)
                    if sel:
                        workers[g.fid] = f"{self.selector(sel):08x}"
        in_worker = defaultdict(set)
        wwrites = {}
        for r, sel in workers.items():
            # with call contexts respected, as entry_closure: calldata a router forwards reaches
            # only the module function of the router's own selector
            seen = self._ctx_closure(r)
            for x in seen:
                in_worker[x].add(sel)
            wwrites[sel] = set()
            for x in seen:
                wwrites[sel] |= self.Wna.get(x, set())
        miner = {fi.fid for fi in self.flist if fi.decl.split("(")[0] == "GameMiner._mineFlip"}
        # stop-carrying values: the stop point moves by data only through a merge a chunk
        # condition's outcome tells apart (_stop_carrying)
        seeds, direct, cls, homes = self._stop_carrying(D, C, wwrites, in_worker)
        # reach: the identity graph (data and the conditions a value is defined under) without the
        # cut edges into chunk conditions, as the chunk slice reads it: a stop-carrying value that
        # decides a branch reaches what the branch decides (`bonus = processed == 0 ? 1 : 0`)
        opd = defaultdict(set)
        for i, d in enumerate(D):
            for x in d["operands"]:
                opd[x].add(i)
        mlib = {fi.fid for fi in self.flist if fi.decl.startswith(("MineFlipGas.", "BoundedCall."))}

        def counts(i):
            d = D[i]
            return d["level"] in ("W", "S") and not (set(d["operands"]) & C) \
                and not any(fid in mlib for (fid, _n) in d["sites"])
        # a memory argument no callee writes comes back unchanged: its out value adds nothing
        dead_outs = set()
        for fi in self.flist:
            for cs in fi.calls:
                for (i, o) in cs.outs:
                    if cs.static_callees and all(self._param_field_writes(g, i) == {} for g in cs.static_callees):
                        dead_outs.add(o)
        # a branch that only chooses between a stored and a fresh evaluation of one function over
        # the same state (_same_selection) decides nothing by its outcome: what it assigns does
        # not carry its condition
        neutral = set()
        for fid_ in miner:
            fi_ = self.flist[fid_]
            for n_ in fi_.nodes:
                if n_.type != NodeType.IF:
                    continue
                cop = next((op for op in n_.irs if isinstance(op, Condition)), None)
                bop = next((op for op in n_.irs if isinstance(op, Binary) and cop is not None
                            and op.lvalue is cop.value), None)
                ctr = next((getattr(r, "name", None) for r in (bop.read if bop is not None else [])
                            if not isinstance(r, Constant)), None)
                if ctr and self._same_selection(fi_, n_, ctr)[0]:
                    neutral |= fi_.cond_of.get(n_, set())
        reach = defaultdict(set)
        for i, labs_ in direct.items():
            if counts(i):
                reach[i] |= labs_
        # (context-matched: a memory argument's round trip returns only to the call that passed it,
        # or to any caller when the walk started inside the callee; _ctx_walker)
        rwalk = self._ctx_walker(cut=self._chunk_cut - getattr(self, "_spurious_back", set()), rets=False,
                                 bad=lambda z: z in C or self.Vk[z][0] in ("S", "RS") or z in dead_outs,
                                 noexp=lambda y: y in neutral)
        for x, lab_ in seeds.items():
            for y in rwalk([(x, None)]):
                for i in opd.get(y, ()):
                    if counts(i):
                        reach[i].add(lab_)
        lab = {}
        # crossing: which workers' chunk conditions a decision's slice crosses (identity graph)
        cond_fid = {}
        for fi in self.flist:
            for vs in fi.cond_of.values():
                for v in vs:
                    if v in C:
                        cond_fid[v] = fi.fid
        groups = defaultdict(set)
        for c, hs in heads.items():
            f_ = cond_fid.get(c)
            labs_ = {"*"} if f_ is None or f_ in miner else (in_worker.get(f_) or {"*"})
            for g_ in labs_:
                groups[g_] |= {(h, f_) for h in hs}
        # a decision's stop set: the groups whose cut heads its own cut slice reaches: what the
        # slice crosses, the gas meter and the selector guards (_chunk_extra) included, but not
        # through another cut edge or storage (another call's state). Over-listing is safe, under-
        # listing is not. The walk is context-matched (_ctx_walker): a value leaves a callee through
        # a memory argument or its return only to the call that entered it (to any caller when the
        # head is in the callee), so one caller's stop does not pass to another caller's argument
        # through a shared helper. A worker's group stays in that worker's call (the functions its
        # dispatch target's closure holds) and leaves it only through the result it hands the miner;
        # there it does not pass the miner's gas meter: what a worker's progress changes in a later
        # pass through the meter is that pass's own admission (its chunk conditions) and the
        # meter's sinks (`meter_sinks`), not a crossing of this worker's chunk condition.
        swalk = self._ctx_walker(cut=self._chunk_cut - getattr(self, "_spurious_back", set()), rets=True,
                                 bad=lambda z: self.Vk[z][0] in ("S", "RS"), noexp=self._is_leaf,
                                 extra=getattr(self, "_chunk_extra", {}))
        mfid = next(iter(miner)) if miner else None
        mvars = {v for v, k in enumerate(self.Vk) if k[0] in ("L", "T") and k[1] == mfid
                 and (str(k[2]).startswith("meter") or str(k[2]).startswith("#out"))}
        stops = defaultdict(set)
        for g_, hs in groups.items():
            if g_ == "*":
                vis = swalk(list(hs))
            else:
                vis = swalk(list(hs), inside=lambda f, g_=g_: g_ in in_worker.get(f, ()), exits=miner, barrier=mvars)
            for y in vis:
                for i in opd.get(y, ()):
                    stops[i].add(g_)
        runs = defaultdict(set)
        for i, d in enumerate(D):
            for fid in d["fids"]:
                runs[i] |= in_worker.get(fid, set())
                if fid in miner:
                    runs[i].add("*")            # the miner's own frame: every crank call runs it
        roles = self._miner_head_roles(D, reach, homes, miner)
        # the worker entries whose call closure holds each head's function: where a stop leaves it
        # and a later call must resume it (the gate's resumption evidence)
        hw = {lab_: sorted(in_worker.get(fid, set())) for lab_, fid in homes.items()}
        return {"heads": dict(sorted(cls.items())), "reach": reach, "stops": stops, "runs": runs, "head_workers": hw,
                "miner_roles": roles}

    def _miner_head_roles(self, D, reach, homes, miner):
        """{D index: {label: role}} for the values the miner itself carries across its dispatch
        (no worker resumes them), per decision they reach:
        - "bounty": every effect the value reaches in the miner, by data or through the branches
          it decides (through effect-free internal calls), is the miner's bounty (its credit and
          the MinerBounty and MinerWork events), and by data only their amount arguments: the
          check swallow_arm makes of a failure arm's values (_arm_sinks);
        - "loop-bound": the decision is the head test of the miner's loop, comparing the value (a
          counter: declared without a value, only incremented) with a constant;
        - "stop-control": the decision is a miner branch whose arms (to their join) write nothing,
          emit nothing and call only the meter library or view functions; they end in a break, a
          return or a revert, or set locals read only by chunk conditions; or a ternary choosing
          between a stored and a fresh evaluation of one function over the same arguments and
          state (_same_selection);
        - "other": anything else (it may choose what the work does)."""
        C = self._chunk_C
        mfid = next(iter(miner), None) if miner else None
        if mfid is None:
            return {}
        fi = self.flist[mfid]
        mlib = {g.fid for g in self.flist if g.decl.startswith(("MineFlipGas.", "BoundedCall."))}
        prefix = fi.decl.split("(")[0] + ":"
        out = defaultdict(dict)
        for i, labs in reach.items():
            for lab in labs:
                if not lab.startswith(prefix) or homes.get(lab) not in miner:
                    continue
                name = lab[len(prefix):]
                out[i][lab] = self._miner_role(fi, D[i], name, mlib, C)
        return out

    def _miner_role(self, fi, d, name, mlib, C):
        defs = fi.defs.get(name, [])
        decl = next((n for n in fi.nodes if getattr(getattr(n, "variable_declaration", None), "name", None) == name), None)
        real = [x for x in defs if not (getattr(x, "node", None) is decl and isinstance(x, Assignment)
                                        and isinstance(x.rvalue, Constant))]
        if real:
            # every effect the value reaches in the miner (by data or by the branches it decides)
            # is the miner's bounty, and by data only its amount (the swallow arms' own check)
            saved = getattr(self, "_bounty_why", {})
            sinks = self._arm_sinks(fi, {getattr(x, "node", None) for x in real} - {None})
            bw, self._bounty_why = self._bounty_why, saved
            if sinks and all(e.split(":", 1)[-1] in self.BOUNTY_SINKS and (e, n) not in bw for e, n in sinks):
                return "bounty"
        sites = [n for (fid, n) in d["sites"] if fid == fi.fid]
        if not sites or d["kind"] != "branch":
            return "other"
        x = self.V.get(("L", fi.fid, name))
        for n in sites:
            if n.type == NodeType.IFLOOP:
                # a counter: declared without a value (or zero), only incremented
                if all(isinstance(z, Binary) and z.type == BinaryType.ADDITION and any(
                        getattr(r, "name", None) == name for r in z.read) and any(
                        isinstance(r, Constant) for r in z.read) for z in real):
                    ops = [op for op in n.irs if isinstance(op, Binary)]
                    if ops and all({getattr(r, "name", None) for r in op.read if not isinstance(r, Constant)}
                                   <= {name} for op in ops):
                        continue
                return "other"
            if n.type != NodeType.IF or len(n.sons) != 2:
                return "other"
            if self._same_selection(fi, n, name)[0]:
                continue                # it chooses between two evaluations over the same state
            for arm in n.sons:
                if not self._control_arm(fi, n, arm, mlib, C):
                    return "other"
        return "stop-control" if all(n.type == NodeType.IF for n in sites) else "loop-bound"

    def _same_selection(self, fi, ifnode, counter=None):
        """(True, f) when the branch is a ternary `c ? x : f(args)` (either way round) whose x is the
        result of an earlier call of the same internal function f with the same arguments, and the
        branch can only take x while nothing changed since that call:
        - the arguments are the same values: constants, msg.sender, or locals no path from the
          earlier call to the branch defines; a memory argument nothing on those paths writes into
          (itself or through a callee it is passed to);
        - every path from the earlier call to the branch (not passing the branch) writes no storage,
          stores nothing transient, emits nothing and makes no outside call that is not view;
        - the branch takes x only on its first evaluation: it lies in no loop, or c is `k == 0`
          (`k != 0` taking f) for a counter k of its loop (declared without a value, only
          incremented by a constant);
        - f (with its callees) reads the gas only through the meter libraries (MineFlipGas,
          BoundedCall's meter-bounded calls), on its arguments.
        Then c chooses between two evaluations of f over the same state: what the fresh one adds
        is what f reads from the gas through the meter. Else (False, why)."""
        st_, sf_ = getattr(ifnode, "son_true", None), getattr(ifnode, "son_false", None)
        if st_ is None or sf_ is None:
            return False, "not a two-armed branch"
        sons = [st_, sf_]                   # true arm first
        # the condition itself must be the comparison (not a part of `a == 0 || b`)
        cop = next((op for op in ifnode.irs if isinstance(op, Condition)), None)
        cond = next((op for op in ifnode.irs if isinstance(op, Binary) and cop is not None
                     and op.lvalue is cop.value and op.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL)), None)

        def arm_value(arm):
            """(target name, ('x', name) | ('f', call op)) of an arm that only assigns one local."""
            ops = [op for op in arm.irs if not isinstance(op, (Member, TypeConversion))]
            if len(ops) == 1 and isinstance(ops[0], Assignment) and not isinstance(ops[0].rvalue, Constant):
                return ops[0].lvalue.name, ("x", ops[0].rvalue)
            if len(ops) == 2 and isinstance(ops[0], InternalCall) and isinstance(ops[1], Assignment) \
                    and ops[1].rvalue is ops[0].lvalue:
                return ops[1].lvalue.name, ("f", ops[0])
            return None, None
        a0, a1 = [arm_value(a_) for a_ in sons]
        if a0[0] is None or a1[0] is None or a0[0] != a1[0]:
            return False, "the arms do not each assign one value to the same local"
        if {a0[1][0], a1[1][0]} != {"x", "f"}:
            return False, "not one stored value against one fresh call"
        xi = 0 if a0[1][0] == "x" else 1
        xv, fop = (a0, a1)[xi][1][1], (a0, a1)[1 - xi][1][1]
        g = self.finfo.get(id(fop.function))
        # the earlier call: x's only definition, a call of the same function
        xname = getattr(xv, "name", None)
        xd = fi.defs.get(xname, []) if xname else []
        early = None
        if len(xd) == 1 and isinstance(xd[0], Assignment):
            t = getattr(xd[0].rvalue, "name", None)
            td = fi.defs.get(t, []) if t else []
            if len(td) == 1 and isinstance(td[0], InternalCall):
                early = td[0]
        elif len(xd) == 1 and isinstance(xd[0], InternalCall):
            early = xd[0]
        if early is None or g is None or self.finfo.get(id(early.function)) is not g:
            return False, "x is not the result of an earlier call of the same function"
        ea, fa = list(early.arguments or []), list(fop.arguments or [])
        if len(ea) != len(fa):
            return False, "the calls take different arguments"
        enode = early.node
        # the paths from the earlier call to the branch, not passing the branch
        fwd, st = set(), list(enode.sons)
        while st:
            y = st.pop()
            if y in fwd or y is ifnode:
                continue
            fwd.add(y)
            st.extend(y.sons)
        back, st = set(), list(ifnode.fathers)
        while st:
            y = st.pop()
            if y in back or y is ifnode:
                continue
            back.add(y)
            st.extend(y.fathers)
        path = fwd & back                   # on some way from the earlier call to the branch
        for a_, b_ in zip(ea, fa):
            if isinstance(a_, Constant) and isinstance(b_, Constant):
                if a_.value != b_.value:
                    return False, "different constant arguments"
                continue
            if a_ is not b_ and getattr(a_, "name", None) != getattr(b_, "name", None):
                return False, "different argument values"
            if isinstance(a_, SolidityVariable):
                if a_.name not in ("msg.sender",):
                    return False, f"argument {a_.name} may differ"
                continue
            nm = getattr(a_, "name", None)
            if nm is None or isinstance(a_, StateVariable):
                return False, "an argument that is not a local"
            if any(getattr(dd, "node", None) in path for dd in fi.defs.get(nm, [])):
                return False, f"{nm} is redefined between the calls"
            if self._is_mem_ref(a_):
                for y in path:
                    for op in y.irs:
                        lv = getattr(op, "lvalue", None)
                        if isinstance(lv, ReferenceVariable) and not isinstance(op, (Member, Index, Length)) \
                                and self._ref_root(fi, lv)[0] is a_:
                            return False, f"{nm} is written between the calls"
                        if isinstance(op, (InternalCall, LibraryCall)):
                            h = self.finfo.get(id(op.function))
                            for j, b2 in enumerate(op.arguments or []):
                                root = self._ref_root(fi, b2)[0] if isinstance(b2, ReferenceVariable) else b2
                                if root is a_ and (h is None or self._param_written(h, j)):
                                    return False, f"{nm} is written between the calls (by {op.function.name})"
                        if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in self.MEM_WRITES:
                            return False, f"a memory write between the calls"
        # nothing on the way changes state
        why = self._path_effects(fi, path)
        if why:
            return False, why
        # taken only on the first evaluation
        if self._cycle_nodes(fi) & {ifnode}:
            ok = False
            if cond is not None and counter is not None:
                vs = [getattr(r, "name", None) for r in cond.read if not isinstance(r, Constant)]
                ks = [r for r in cond.read if isinstance(r, Constant)]
                decl = next((n for n in fi.nodes if getattr(getattr(n, "variable_declaration", None), "name", None)
                             == counter), None)
                cdefs = fi.defs.get(counter, [])
                # every definition but a zero declaration is `k = k + constant` in the loop: no
                # reset to a constant, no other value
                inc_nodes = set()
                inc = bool(cdefs)
                for z in cdefs:
                    zn = getattr(z, "node", None)
                    if zn is decl and isinstance(z, Assignment) and isinstance(z.rvalue, Constant) \
                            and str(z.rvalue.value) == "0" and zn not in self._cycle_nodes(fi):
                        continue
                    if isinstance(z, Binary) and z.type == BinaryType.ADDITION and \
                            any(getattr(r, "name", None) == counter for r in z.read) and \
                            any(isinstance(r, Constant) and str(r.value) != "0" for r in z.read):
                        inc_nodes.add(zn)
                        continue
                    inc = False
                # and the increment runs on every way from the branch back to the loop's head
                loop = next((M for M in self._loop_nest(fi) if ifnode in M), None)
                if inc and inc_nodes and loop is not None:
                    heads = {n for n in loop if any(p not in loop for p in n.fathers)}
                    reach, st = set(), list(ifnode.sons)
                    while st:
                        y = st.pop()
                        if y in reach or y in inc_nodes or y not in loop:
                            continue
                        if y in heads:
                            inc = False
                            break
                        reach.add(y)
                        st.extend(y.sons)
                else:
                    inc = False
                if vs == [counter] and ks and str(ks[0].value) == "0" and inc:
                    x_arm = sons[xi]
                    ok = (cond.type == BinaryType.EQUAL) == (x_arm is st_)
            if not ok:
                return False, "the branch can take the stored value after the loop has run"
        # f reads the gas only through the meter library
        if self._reads_gas_outside_meter(g.fid, set()):
            return False, f"{g.f.name} reads the gas other than through the meter"
        return True, g.f.name

    def _path_effects(self, fi, path):
        """Why the nodes change state: a storage write, a transient store, an event or log, or an
        outside call that is not view (their own or a callee's); None when they do not."""
        for y in path:
            if any(w[4] is y for w in fi.writes):
                return f"a storage write at line {Site(fi, y).line}"
            if y.type == NodeType.ASSEMBLY and any(k in str(getattr(y, "inline_asm", "") or "")
                                                     for k in ("sstore", "tstore", "log", "call(")):
                return f"assembly state access at line {Site(fi, y).line}"
            for op in y.irs:
                if isinstance(op, (EventCall,)):
                    return f"an event at line {Site(fi, y).line}"
                if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in ("tstore", "sstore") + self.EFFECT_SOLCALLS:
                    return f"{op.function.name} at line {Site(fi, y).line}"
                if isinstance(op, HighLevelCall) and not (getattr(op.function, "view", False) or getattr(op.function, "pure", False)):
                    return f"an outside call at line {Site(fi, y).line}"
                if isinstance(op, LowLevelCall) and op.function_name != "staticcall":
                    return f"a low-level call at line {Site(fi, y).line}"
                if isinstance(op, (InternalCall, LibraryCall)):
                    h = self.finfo.get(id(op.function))
                    if h is None or self._closure_changes_state(h.fid, set()):
                        return f"{op.function.name} changes state (line {Site(fi, y).line})"
        return None

    def _closure_changes_state(self, fid, seen):
        if fid in seen:
            return False
        seen.add(fid)
        g = self.flist[fid]
        if g.writes or self.Wna.get(fid):
            return True
        why = self._path_effects_own(g)
        if why:
            return True
        for cs in g.calls:
            if cs.kind in ("internal", "library"):
                if any(self._closure_changes_state(h.fid, seen) for h in cs.callees):
                    return True
        return False

    def _path_effects_own(self, g):
        for y in g.nodes:
            if y.type == NodeType.ASSEMBLY and any(k in str(getattr(y, "inline_asm", "") or "")
                                                     for k in ("sstore", "tstore", "log", "call(")):
                return True
            for op in y.irs:
                if isinstance(op, EventCall):
                    return True
                if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in ("tstore", "sstore") + self.EFFECT_SOLCALLS:
                    return True
                if isinstance(op, HighLevelCall) and not (getattr(op.function, "view", False) or getattr(op.function, "pure", False)):
                    return True
                if isinstance(op, LowLevelCall) and op.function_name != "staticcall":
                    return True
                if isinstance(op, InternalDynamicCall):
                    return True
        return False

    def _reads_gas_outside_meter(self, fid, seen):
        """fid (with its internal callees) reads gasleft() other than in the meter libraries
        (MineFlipGas, and BoundedCall's meter-bounded calls, which read the gas the meter admits)."""
        if fid in seen:
            return False
        seen.add(fid)
        g = self.flist[fid]
        if g.decl.startswith(("MineFlipGas.", "BoundedCall.")):
            return False
        for y in g.nodes:
            for op in y.irs:
                if isinstance(op, SolidityCall) and op.function.name.startswith("gasleft"):
                    return True
            if y.type == NodeType.ASSEMBLY and "gas()" in str(getattr(y, "inline_asm", "") or ""):
                return True
        for cs in g.calls:
            if cs.kind in ("internal", "library"):
                if any(self._reads_gas_outside_meter(h.fid, seen) for h in cs.callees):
                    return True
        return False

    def _control_arm(self, fi, ifnode, arm, mlib, C, depth=0):
        """The arm of ifnode (to the join of both arms) writes nothing, emits nothing, calls only the
        meter library or view functions, and defines only locals every use of which is a chunk
        condition operand or another such local."""
        other = [s_ for s_ in ifnode.sons if s_ is not arm][0]
        # (neither walk passes the branch itself: a loop's back edge would bring one arm into the
        # other's reach)
        reach_other, st = set(), [other]
        while st:
            x = st.pop()
            if x not in reach_other and x is not ifnode:
                reach_other.add(x)
                st.extend(x.sons)
        region, st = set(), [arm]
        while st:
            x = st.pop()
            if x in region or x in reach_other or x is ifnode:
                continue                # the join and what follows it belong to both arms
            region.add(x)
            if x.type in (NodeType.BREAK, NodeType.CONTINUE, NodeType.RETURN, NodeType.THROW):
                continue
            st.extend(x.sons)
        for x in region:
            # the miner's bounty (its credit and events) is the one effect an arm may have
            if [e for e in self._node_effects(fi, x) if e.split(":", 1)[-1] not in self.BOUNTY_SINKS]:
                return False
            for op in x.irs:
                if isinstance(op, (InternalCall, LibraryCall)):
                    g = self.finfo.get(id(op.function))
                    if g is None or not (g.fid in mlib or getattr(g.f, "view", False) or getattr(g.f, "pure", False)):
                        return False
                    # a view function may still write into a memory argument (only the meter
                    # library may write the meter)
                    if g.fid not in mlib and any(self._is_mem_ref(a_) or isinstance(a_, ReferenceVariable)
                                                 and self._is_ref_type(getattr(a_, "type", None))
                                                 for j, a_ in enumerate(op.arguments or [])
                                                 if self._param_written(g, j)):
                        return False
                elif isinstance(op, HighLevelCall):
                    f_ = getattr(op, "function", None)
                    if not (getattr(f_, "view", False) or getattr(f_, "pure", False)
                            or self._bounty_call_ok(fi, op)):
                        return False
                elif isinstance(op, (LowLevelCall, InternalDynamicCall)):
                    return False
                elif isinstance(op, EventCall) and op.name not in self.BOUNTY_SINKS:
                    return False
                lv = getattr(op, "lvalue", None)
                if lv is None or isinstance(op, (InternalCall, LibraryCall, HighLevelCall, Member, Index, Length)):
                    continue                # a call checked above, or a reference read (`Lib.CONST`)
                nm = getattr(lv, "name", None)
                if isinstance(lv, (StateVariable, ReferenceVariable)) or not nm:
                    return False
                if nm.startswith("TUPLE_"):
                    continue
                # a temporary too: a ternary's arms set the value its join assigns
                if not self._chunk_only_local(fi, nm, C, set(), depth + 1):
                    return False
        return True

    def _bounty_sink_declared(self, fi, eff, n):
        """The bounty effect at node n is the miner's own: an event declared by the miner's contract
        (or one it inherits) with that name, or the Coinflip credit call (_bounty_call_ok)."""
        kind, _sep, name = eff.partition(":")
        for op in n.irs:
            if kind == "event" and isinstance(op, EventCall) and op.name == name:
                decls = [e for e in getattr(fi.f.contract, "events", []) if e.name == name]
                return bool(decls) and all(getattr(getattr(e, "contract", None), "name", "") in
                                           {c.name for c in [fi.f.contract] + list(fi.f.contract.inheritance)}
                                           for e in decls)
            if kind == "call" and isinstance(op, HighLevelCall) and getattr(op.function, "name", None) == name:
                return self._bounty_call_ok(fi, op)
        return False

    def _bounty_call_ok(self, fi, op):
        """op is the miner's credit (a BOUNTY_SINKS call on the Coinflip contract) whose arguments
        other than the amount come only from the caller (msg.sender, its wallet id, constants)."""
        f_ = getattr(op, "function", None)
        name = getattr(f_, "name", None)
        amount = self.BOUNTY_SINKS.get(name)
        if amount is None or fi.decl.split("(")[0] != "GameMiner._mineFlip":
            return False
        contract = getattr(getattr(f_, "contract", None), "name", "") or ""
        if "coinflip" not in contract.lower():
            return False
        return all(self._caller_only(fi, a_, set()) for j, a_ in enumerate(op.arguments or []) if j not in amount)

    def _caller_only(self, fi, v, seen, depth=0):
        """v comes only from the caller: msg.sender, constants, and locals every definition of
        which is built from such values (through casts and view lookups keyed by them, for
        example `_walletIdOf(msg.sender)`), whichever definition a branch picks."""
        if isinstance(v, Constant):
            return True
        if isinstance(v, SolidityVariable):
            return v.name == "msg.sender"
        if isinstance(v, StateVariable):
            return bool(v.is_constant or v.is_immutable)
        name = getattr(v, "name", None)
        if not name or name in fi.params or depth > 8:
            return False
        if name in seen:
            return True
        seen = seen | {name}
        ds = fi.defs.get(name, [])
        if not ds:
            return False
        for d in ds:
            if isinstance(d, (Assignment, TypeConversion)):
                src = d.rvalue if isinstance(d, Assignment) else d.variable
                if not self._caller_only(fi, src, seen, depth + 1):
                    return False
            elif isinstance(d, InternalCall):
                g = self.finfo.get(id(d.function))
                if g is None or not (getattr(g.f, "view", False) or getattr(g.f, "pure", False)):
                    return False
                if not all(self._caller_only(fi, a_, seen, depth + 1) for a_ in (d.arguments or [])):
                    return False
            else:
                return False
        return True

    def _chunk_only_local(self, fi, name, C, seen, depth=0):
        """Every use of the local is a chunk condition operand, a meter-library call whose result
        is one, the condition of a branch whose arms are control arms (_control_arm), or defines
        another such local."""
        if name in seen:
            return True
        if depth > 6:
            return False                # too deep to follow: not shown chunk-only
        seen = seen | {name}
        mlib = {g.fid for g in self.flist if g.decl.startswith(("MineFlipGas.", "BoundedCall."))}
        for n in fi.nodes:
            for op in n.irs:
                if not any(getattr(r, "name", None) == name for r in (getattr(op, "read", None) or [])):
                    continue
                lv = getattr(op, "lvalue", None)
                y = self.val(fi, lv) if lv is not None else None
                if y is not None and y in C:
                    continue
                if isinstance(op, Condition):
                    if n.type == NodeType.IF and len(n.sons) == 2 and \
                            all(self._control_arm(fi, n, a_, mlib, C, depth + 1) for a_ in n.sons):
                        continue
                    return False
                if isinstance(op, HighLevelCall) and (getattr(op.function, "view", False) or getattr(op.function, "pure", False)):
                    # a view call on it (`IsDGNRS(x).state()`): what the call returns must be control too
                    tup = getattr(lv, "name", None)
                    outs = [getattr(u.lvalue, "name", None) for m in fi.nodes for u in m.irs
                            if isinstance(u, Unpack) and u.tuple is lv] if tup and tup.startswith("TUPLE_") else [tup]
                    if all(o is None or self._chunk_only_local(fi, o, C, seen, depth + 1) for o in outs):
                        continue
                    return False
                if isinstance(op, (LibraryCall, InternalCall, HighLevelCall, LowLevelCall, InternalDynamicCall,
                                   SolidityCall, Return)):
                    # a call takes it (an outside or effectful one, a dispatch target or calldata):
                    # only a meter-library call whose result is a chunk condition is control
                    g = self.finfo.get(id(getattr(op, "function", None))) if isinstance(op, (LibraryCall, InternalCall)) else None
                    if g is not None and g.decl.startswith("MineFlipGas.") and y is not None and self._feeds_chunk(fi, y, C):
                        continue
                    return False
                nm = getattr(lv, "name", None)
                if nm and not isinstance(lv, (StateVariable, ReferenceVariable)) and \
                        self._chunk_only_local(fi, nm, C, seen, depth + 1):
                    continue
                return False
        return True

    def _feeds_chunk(self, fi, y, C):
        """y is a chunk condition or is negated into one at its own node."""
        if y in C:
            return True
        for n in fi.nodes:
            for op in n.irs:
                if isinstance(op, Unary) and any(self.val(fi, r) == y for r in op.read):
                    z = self.val(fi, op.lvalue)
                    if z in C:
                        return True
        return False

    def _loops(self, fi):
        """The loops of fi: strongly connected components of its CFG with a cycle."""
        index, low, onstack, st, out = {}, {}, set(), [], []
        counter = [0]
        for root in fi.nodes:
            if root in index:
                continue
            work = [(root, iter(root.sons))]
            index[root] = low[root] = counter[0]
            counter[0] += 1
            st.append(root)
            onstack.add(root)
            while work:
                v, it = work[-1]
                adv = False
                for w in it:
                    if w not in index:
                        index[w] = low[w] = counter[0]
                        counter[0] += 1
                        st.append(w)
                        onstack.add(w)
                        work.append((w, iter(w.sons)))
                        adv = True
                        break
                    if w in onstack:
                        low[v] = min(low[v], index[w])
                if adv:
                    continue
                work.pop()
                if work:
                    low[work[-1][0]] = min(low[work[-1][0]], low[v])
                if low[v] == index[v]:
                    comp = []
                    while True:
                        w = st.pop()
                        onstack.discard(w)
                        comp.append(w)
                        if w is v:
                            break
                    if len(comp) > 1 or v in v.sons:
                        out.append(set(comp))
        return out

    def _storage_rooted(self, fi, var, ws, seen=frozenset()):
        """The value of var derives only from storage slots in ws (the worker's own writes: its
        resume slots), constants and locals that do (through every definition)."""
        if isinstance(var, Constant):
            return True
        x = self.val(fi, var)
        if x is None:
            return True
        k = self.Vk[x]
        if k[0] in ("S", "RS"):
            return (x if k[0] == "S" else k[1]) in ws
        name = getattr(var, "name", None)
        if k[0] != "L" or name is None or name in seen or name in fi.params:
            return False
        # the local's value where it is read on entry to a loop: its definitions outside every loop
        cyc = self._cycle_nodes(fi)
        defs = [d for d in fi.defs.get(name, []) if getattr(d, "node", None) not in cyc]
        if not defs:
            return False
        for d in defs:
            if isinstance(d, (InternalCall, LibraryCall, HighLevelCall, LowLevelCall, InternalDynamicCall)):
                return False
            reads = list(getattr(d, "read", None) or [])
            if not reads and not isinstance(d, Assignment):
                return False
            for r in reads:
                if isinstance(r, ReferenceVariable):
                    rr = self.val(fi, r)
                    if rr is not None and self.Vk[rr][0] in ("S", "RS"):
                        if (rr if self.Vk[rr][0] == "S" else self.Vk[rr][1]) not in ws:
                            return False
                        continue
                if not self._storage_rooted(fi, r, ws, seen | {name}):
                    return False
        return True

    def _stop_carrying(self, D, C, wwrites, in_worker):
        """(seeds {value id: label}, direct {D index: labels}, classes {label: class}, homes {label:
        fid}): the values that carry where the chunk stopped. Each loop (inner loops on their own)
        that a chunk condition can leave: a variable it carries (a local, or a field of a memory
        struct or array, a callee's write into it included) whose start (its definitions before
        the loop) is per-call (a literal, a zero declaration, a parameter, a call result) carries
        the stop in the loop and after it (it counts this call's iterations); whose start is a
        load of a resume slot (storage, a getter of it, a storage-pointer field, or a struct
        parameter field every caller fills so) that the loop writes back carries it only after the
        loop (in the loop it is the global position, the same in any chunking). Written back: at
        every exit, on every path to the end, a store of that slot whose value comes from the
        variable (or a copy of it), or a test that skips the store only when the value is unchanged;
        or in step: each in-loop definition paired with a store of the slot that it post-dominates
        and that dominates it within the iteration (or the reverse). Otherwise the start is
        per-call. An anchored start is itself where the previous call stopped: what reads it before
        the loop carries that stop (`@start`), other than another anchored start decoded from it
        (`cursor = uint32(active >> s)`) and the packed word it is decoded from. A callee that
        carries the stop into a memory argument (its own carried parameter field) passes it to the
        caller's reads after the call (fixpoint). Values computed fresh from storage, parameters,
        getters, the word or constants carry nothing."""
        seeds, direct, cls, homes = {}, defaultdict(set), {}, {}
        cond_nodes = defaultdict(set)
        for fi in self.flist:
            for node, vs in fi.cond_of.items():
                if vs & C:
                    cond_nodes[fi.fid].add(node)
        site_dec = defaultdict(set)
        for i, d in enumerate(D):
            for (fid, node) in d["sites"]:
                site_dec[(fid, id(node))].add(i)
        meter_t = "MineFlipGas.Meter"
        carried_params = defaultdict(set)       # fid -> parameter indices whose fields carry the stop

        pending, anch = [], {}
        starts_ = []                # (fid, node, value, label): reads of a resume start before its loop
        anchored_entry = defaultdict(set)   # fid -> the start definitions' nodes of anchored candidates
        containers = defaultdict(set)       # fid -> packed words an anchored position is decoded from

        def defer_start(fi, L, entry, cand, lab, slots):
            """The start is where the previous call stopped: its reads before the loop (and other
            reads of the resume slot there) carry that stop."""
            label = f"{fi.decl.split('(')[0]}:{lab}@start"
            anchored_entry[fi.fid] |= {n for (n, _d) in entry if n is not None}
            if slots and entry and entry[0][1] is not None:
                containers[fi.fid] |= self._start_sources(fi, entry, slots)
            for n in self._before(fi, L, entry, with_entry=True):
                ys = self._slot_load_uses(fi, n, slots, skip=[d for (_n, d) in entry])
                if not any(n is m for (m, _d) in entry):
                    ys += self._cand_uses(fi, n, cand)
                for y in ys:
                    starts_.append((fi.fid, n, y, label, cand))

        def mark(fi, label, klass, where, cand):
            k_ = (fi.fid, cand)
            anch[k_] = "per-call" if anch.get(k_) == "per-call" or not klass.startswith("resume") else "resume"
            label = f"{fi.decl.split('(')[0]}:{label}"
            cls[label] = klass
            homes[label] = fi.fid
            for n in where:
                for y in self._cand_uses(fi, n, cand):
                    seeds.setdefault(y, label)
                for i in site_dec.get((fi.fid, id(n)), ()):
                    if set(self._cand_vids(fi, n, cand)) & set(D[i]["operands"]):
                        direct[i].add(label)

        # the exits a gas check decides: any meter admission or chunk condition, whether or not
        # its arm counts as stop-only (an arm that writes something else is still a stop)
        gas_vids = set(C) | {v for _f, v in self._admission_conds()}
        gas_nodes = defaultdict(set)
        for fi_ in self.flist:
            for node_, vs_ in fi_.cond_of.items():
                if vs_ & gas_vids:
                    gas_nodes[fi_.fid].add(node_)
        for fid, cnodes in cond_nodes.items():
            fi = self.flist[fid]
            ws = set().union(*(wwrites.get(sel, set()) for sel in in_worker.get(fid, ()))) if in_worker.get(fid) \
                else self.Wclos.get(fid, set())
            mf = self._mem_fields(fi)
            for L in self._loop_nest(fi):
                if not (cnodes & L):
                    continue
                after, stack = set(), [s_ for n in L for s_ in n.sons if s_ not in L]
                while stack:
                    n = stack.pop()
                    if n in after or n in L:
                        continue
                    after.add(n)
                    stack.extend(n.sons)
                # carried: defined in the loop, or on an exit path a chunk condition decides (a
                # stage set on the stop arm merges at the loop exit)
                # (an enclosing loop's body is that loop's own: not an exit arm of this one)
                encl = set().union(*(M for M in self._loop_nest(fi) if L < M)) if len(self._loop_nest(fi)) > 1 else set()
                own = cnodes & L            # this loop's own chunk conditions
                exit_arm = {n for n in after - encl if any(c in own for c in fi.ctrl.get(n, ()))}
                cands = []
                for name in sorted({name for name, ds in fi.defs.items() for d in ds
                                    if getattr(d, "node", None) in (L | exit_arm)
                                    and self.V.get(("L", fi.fid, name)) is not None
                                    and not name.startswith(("TMP_", "REF_", "TUPLE_"))}):
                    cands.append(("L", name))
                for (root, f), info in sorted(mf.items(), key=lambda t: (t[0][0], str(t[0][1]))):
                    if info["type"] == meter_t or info["ftype"] == meter_t:
                        continue                # the gas meter: chunk conditions read it
                    if any(d[0] in (L | exit_arm) for d in info["defs"]):
                        cands.append(("F", root, f))
                for cand in cands:
                    defs = self._cand_defs(fi, cand)
                    in_l = [d for d in defs if d[0] in L]
                    # the start: definitions outside the loop that reach its entry (for an inner
                    # loop, the enclosing body before it too; not the code after the loop)
                    entry = [d for d in defs if d[0] not in L and self._reaches_loop(d[0], L,
                                                                                  self._kill_nodes(fi, cand, d))]
                    # a literal set in the enclosing body (`i = 0` for the next quadrant) resets the
                    # position at a boundary every chunking reaches: not a start, when another one is
                    core = [d for d in entry if d[0] not in encl or not (isinstance(d[1], Assignment)
                                                                          and isinstance(d[1].rvalue, Constant))]
                    if core:
                        entry = core
                    decl = self._cand_decl(fi, cand)
                    if not entry and decl is not None and decl in L:
                        continue            # declared in the loop: fresh in each iteration, not carried
                    lab = cand[1] if cand[0] == "L" else f"{cand[1]}.{cand[2] or '[]'}"
                    if not in_l:
                        mark(fi, lab, "per-call (carries the stop): set only on an exit arm", L | after, cand)
                        continue
                    ex_l, ex_after = self._exposed(fi, L, after, cand)
                    pspec = self._param_spec(fi, cand) if not entry else None
                    if len(entry) == 1 and isinstance(entry[0][1], Assignment) and \
                            getattr(entry[0][1].rvalue, "name", None) in fi.params:
                        pspec = ("p", fi.params.index(entry[0][1].rvalue.name))   # a copy of a parameter
                    if pspec is not None and pspec[0] == "f":
                        # a struct parameter field every caller fills from a stored position
                        slots, why = self._cand_start(fi, cand, entry, decl, ws)
                        if slots is not None:
                            ok, why = self._write_back(fi, L, after, cand, slots, entry, cnodes=gas_nodes[fid])
                            if ok:
                                mark(fi, lab, "resume-anchored (carries the stop after the loop): " + why,
                                     ex_after, cand)
                                defer_start(fi, L, entry, cand, lab, slots)
                                continue
                    if pspec is not None:
                        # a position the caller hands in: anchored when every exit hands it back
                        # and every caller writes back what it gets (resolved below)
                        k, why = self._write_back(fi, L, after, cand, set(), [], cnodes=gas_nodes[fid],
                                                  ret=True)
                        if k is not None:
                            pending.append((fi, lab, cand, pspec, k, ex_l, ex_after, L))
                            continue
                        mark(fi, lab, "per-call (carries the stop): a parameter start; " + why, ex_l | ex_after, cand)
                        continue
                    slots, why = self._cand_start(fi, cand, entry, decl, ws)
                    if slots is not None:
                        ok, why = self._write_back(fi, L, after, cand, slots, entry, cnodes=gas_nodes[fid])
                        if ok:
                            mark(fi, lab, "resume-anchored (carries the stop after the loop): " + why, ex_after, cand)
                            defer_start(fi, L, entry, cand, lab, slots)
                            continue
                    mark(fi, lab, "per-call (carries the stop): " + why, ex_l | ex_after, cand)
                # a carried field of a memory parameter (either class: after the loop it holds the
                # stop point) carries the stop out to the caller
                for cand in cands:
                    if cand[0] == "F":
                        j = next((k for k, p_ in enumerate(fi.f.parameters) if p_.name == cand[1]), None)
                        if j is not None and fi.decl.split("(")[0] + ":" + f"{cand[1]}.{cand[2] or '[]'}" in cls:
                            carried_params[fid].add((j, cand[2]))
        # positions handed in and back: every caller passes its own anchored position (or a stored
        # one it writes back from the result, or forwards its own parameter and returns the result)
        for (fi, lab, cand, pspec, k, ex_l, ex_after, L_) in pending:
            ok, why = self._ret_chain(fi, pspec, k, anch, 0)
            if ok:
                mark(fi, lab, "resume-anchored (carries the stop after the loop): handed back to the caller", ex_after, cand)
                if fi.f.entry_point is not None:
                    defer_start(fi, L_, [(fi.f.entry_point, None)], cand, lab, set())
            else:
                mark(fi, lab, "per-call (carries the stop): a parameter start; " + why, ex_l | ex_after, cand)
            if cand[0] == "F" and pspec[0] == "f":
                carried_params[fi.fid].add((pspec[1], cand[2]))
        # the starts' reads, except into another anchored candidate's own start (`cursor =
        # uint32(active >> s)`: its in-loop values step through the global positions)
        for (fid, n, y, label, cand) in starts_:
            if n in anchored_entry.get(fid, ()):
                continue
            if cand[0] == "L" and cand[1] in containers.get(fid, ()):
                continue                # a packed word: its position's own start reads cover it
            seeds.setdefault(y, label)
            cls.setdefault(label, "start (where the previous call stopped): read before the loop")
            homes.setdefault(label, fid)
        # callee outs: a callee carrying the stop into a memory argument passes it to the caller's
        # reads after the call; a caller passing its own parameter carries it on (fixpoint)
        changed = True
        while changed:
            changed = False
            for fi in self.flist:
                for cs in fi.calls:
                    if cs.kind not in ("internal", "library"):
                        continue
                    args = list(getattr(cs.op, "arguments", None) or [])
                    for g in cs.static_callees:
                        for (i, gf) in list(carried_params.get(g.fid, ())):
                            if i >= len(args):
                                continue
                            a_ = args[i]
                            root, f = self._ref_root(fi, a_) if isinstance(a_, ReferenceVariable) else (a_, gf)
                            if not self._mem_root(root) or str(getattr(root, "type", "")) == meter_t:
                                continue
                            j = next((k for k, p_ in enumerate(fi.f.parameters) if p_ is root), None)
                            if j is not None and (j, f) not in carried_params[fi.fid]:
                                carried_params[fi.fid].add((j, f))
                                changed = True
        for fi in self.flist:
            for cs in fi.calls:
                if cs.kind not in ("internal", "library"):
                    continue
                args = list(getattr(cs.op, "arguments", None) or [])
                for g in cs.static_callees:
                    for (i, gf) in sorted(carried_params.get(g.fid, ()), key=lambda t: (t[0], str(t[1]))):
                        if i >= len(args):
                            continue
                        a_ = args[i]
                        root, f = self._ref_root(fi, a_) if isinstance(a_, ReferenceVariable) else (a_, gf)
                        if not self._mem_root(root) or str(getattr(root, "type", "")) == meter_t:
                            continue
                        later, stack = set(), list(cs.node.sons)
                        while stack:
                            n = stack.pop()
                            if n in later:
                                continue
                            later.add(n)
                            stack.extend(n.sons)
                        mark(fi, f"#out{cs.idx}.{i}" + (f".{f}" if f not in (None, "*") else ""),
                             "callee out: the callee carries the stop into its memory argument",
                             later, ("F", root.name, f if f is not None else None))
        return seeds, direct, cls, homes

    def _mem_root(self, v):
        return isinstance(v, LocalVariable) and self._is_mem_ref(v)

    def _mem_fields(self, fi):
        """{(root, field): {"defs": [(node, op)], "reads": [(node, reference)], "type"}} for the memory
        struct and array roots of fi (a memory local or parameter), by the field nearest the root;
        field None: an array element; "*": the root as a whole (reassigned, allocated, or written
        by a callee it is passed to whole). A callee that writes into an argument (`_fill(s.f)`,
        `_fill(s)`) defines that field (or the whole root) at the call."""
        memo = self.__dict__.setdefault("_memf_memo", {})
        if fi.fid in memo:
            return memo[fi.fid]
        out = {}

        def ent(root, f):
            e = out.get((root.name, f))
            if e is None:
                e = out[(root.name, f)] = {"defs": [], "reads": [], "type": str(getattr(root, "type", "")),
                                           "ftype": ""}
            return e
        for n in fi.nodes:
            for op in n.irs:
                lv = getattr(op, "lvalue", None)
                if isinstance(op, (Member, Index)):
                    root, f = self._ref_root(fi, lv)
                    if self._mem_root(root):
                        e = ent(root, f)
                        e["reads"].append((n, lv))
                        if isinstance(op, Member) and op.variable_left is root:
                            e["ftype"] = str(getattr(lv, "type", ""))
                    continue
                if isinstance(op, Length) or isinstance(op, (InternalCall, LibraryCall, HighLevelCall,
                                                             LowLevelCall, InternalDynamicCall)) and lv is None:
                    continue
                if isinstance(lv, ReferenceVariable):
                    root, f = self._ref_root(fi, lv)
                    if self._mem_root(root):
                        ent(root, f)["defs"].append((n, op))
                elif self._mem_root(lv):
                    ent(lv, "*")["defs"].append((n, op))
        for cs in fi.calls:
            if cs.kind not in ("internal", "library"):
                continue
            args = list(getattr(cs.op, "arguments", None) or [])
            for i, a_ in enumerate(args):
                fws = [self._param_field_writes(g, i) for g in cs.static_callees
                       if i < len(g.f.parameters) and self._is_mem_ref(g.f.parameters[i])]
                if not fws or all(fw == {} for fw in fws):
                    continue                # no callee writes through it
                if isinstance(a_, ReferenceVariable):
                    root, f = self._ref_root(fi, a_)
                    if not self._mem_root(root):
                        continue
                    # scratch: each callee overwrites what it writes before reading it, and the
                    # caller reads the field only to pass it to such a callee
                    if all(fw is not None and all(fw.values()) for fw in fws) and \
                            self._only_passed(fi, root.name, f, {g.fid for g in cs.static_callees}):
                        continue
                    ent(root, f)["defs"].append((cs.node, cs.op))
                elif self._mem_root(a_):
                    fields = set()
                    for fw in fws:
                        fields |= {"*"} if fw is None else set(fw)
                    for f in sorted(fields, key=str):
                        ent(a_, f)["defs"].append((cs.node, cs.op))
        memo[fi.fid] = out
        return out

    def _param_field_writes(self, g, i, depth=0, seen=None):
        """{field: written before any read} for what g (and the callees it passes the parameter
        to) writes through its memory parameter i (field None: an array element), or None when
        unknown (a reassignment, a memory write in assembly other than the free-memory pointer)."""
        memo = self.__dict__.setdefault("_pfw_memo", {})
        if depth == 0 and (g.fid, i) in memo:
            return memo[(g.fid, i)]
        if depth == 0:
            memo[(g.fid, i)] = None         # in progress (a recursive call through it: unknown)
        seen = set() if seen is None else seen
        if (g.fid, i) in seen:
            return {}
        seen.add((g.fid, i))
        if depth > 8 or i >= len(g.f.parameters):
            return None
        p = g.f.parameters[i]
        out = self._pfw_scan(g, p, depth, seen)
        if depth == 0:
            memo[(g.fid, i)] = out
        return out

    def _mem_dest_from(self, g, a0, p):
        """A memory write's destination may point into p's memory: following how the pointer is
        defined inside g (copies, casts, pointer arithmetic), it reaches p, or a definition that
        could hand back any pointer (a call result, a parameter, a load). A constant address (the
        scratch words, the free-memory pointer) or a fresh allocation is not p's."""
        root = getattr(p, "name", None)
        seen, st = set(), [a0]
        while st:
            v = st.pop()
            if v is None:
                return True
            if isinstance(v, Constant):
                if self._low_const(v):
                    continue
                return True             # an allocated address: may be p's
            name = getattr(v, "name", None)
            if v is p or (name is not None and name == root):
                return True
            if name in seen:
                continue
            seen.add(name)
            ds = g.defs.get(name, []) if name else []
            if not ds:
                return True             # a parameter, a state or return variable: unknown
            for d in ds:
                if type(d).__name__.startswith("New"):
                    continue                # a fresh allocation (new bytes, arrays, structs)
                if isinstance(d, Assignment):
                    st.append(d.rvalue)
                elif isinstance(d, TypeConversion):
                    st.append(d.variable)
                elif isinstance(d, Binary):
                    st.extend([d.variable_left, d.variable_right])
                else:
                    return True
        return False

    def _pfw_scan(self, g, p, depth, seen):
        out, wnodes = {}, defaultdict(set)
        for n in g.nodes:
            # (assembly without per-op IR is unknown; with it, each memory write is judged by
            # where it writes: _mem_dest_from)
            if n.type == NodeType.ASSEMBLY and not g.yul_nodes and any(
                    w in str(getattr(n, "inline_asm", "") or "") for w in self.MEM_WRITES):
                return None
            for op in n.irs:
                if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in self.MEM_WRITES:
                    args_ = list(op.arguments or [])
                    i_ = self.MEM_DEST_ARG.get(op.function.name.split("(")[0], 0)
                    a0 = args_[i_] if i_ < len(args_) else None
                    if not (isinstance(a0, Constant) and self._low_const(a0)) and self._mem_dest_from(g, a0, p):
                        return None
                lv = getattr(op, "lvalue", None)
                if lv is p:
                    return None
                # the reference copied elsewhere (`c.acc = acc`, a struct or array literal, a
                # return): writes through the copy are unknown here
                if any(r is p for r in (getattr(op, "read", None) or [])) and not isinstance(
                        op, (Member, Index, Length, InternalCall, LibraryCall, HighLevelCall, LowLevelCall,
                             EventCall, SolidityCall, Binary, Condition, TypeConversion)):
                    return None
                if isinstance(op, (Member, Index)):
                    root, _f = self._ref_root(g, lv)
                    if root is p and self._is_ref_type(getattr(lv, "type", None)) and self._ref_copied(g, lv):
                        return None     # a reference field of p copied elsewhere
                if isinstance(lv, ReferenceVariable) and not isinstance(op, (Index, Member, Length)):
                    root, f = self._ref_root(g, lv)
                    if root is p:
                        wnodes[f].add(n)
                if isinstance(op, (InternalCall, LibraryCall)):
                    h = self.finfo.get(id(op.function))
                    for j, a_ in enumerate(op.arguments or []):
                        if a_ is p:
                            sub = self._param_field_writes(h, j, depth + 1, seen) if h is not None else None
                            if sub is None:
                                return None
                            for f in sub:
                                out[f] = False
                        elif isinstance(a_, ReferenceVariable) and self._is_ref_type(getattr(a_, "type", None)):
                            root, f = self._ref_root(g, a_)
                            if root is p and (h is None or self._param_written(h, j)):
                                out[f] = False
        for f, ns in wnodes.items():
            if f not in out:
                out[f] = self._write_first(g, p, f, ns)
        return out

    def _ref_copied(self, g, ref):
        """A reference value is copied (assigned, put in a literal or returned) rather than only read
        through or passed to a call."""
        for n in g.nodes:
            for op in n.irs:
                if any(r is ref for r in (getattr(op, "read", None) or [])) and isinstance(
                        op, (Assignment, NewStructure, InitArray, Return)):
                    return True
        return False

    def _write_first(self, g, p, f, wnodes):
        """Every path from g's entry to a read of p.f (or of p whole) passes a write of p.f first."""
        reads = set()
        for n in g.nodes:
            for op in n.irs:
                if isinstance(op, (Member, Index)):
                    root, ff = self._ref_root(g, op.lvalue)
                    if root is p and ff == f and n not in wnodes:
                        reads.add(n)
                elif any(r is p for r in (getattr(op, "read", None) or [])) and not isinstance(op, (Member, Index)):
                    reads.add(n)
        seen, stack = set(), [g.f.entry_point] if g.f.entry_point is not None else []
        while stack:
            x = stack.pop()
            if x in seen:
                continue
            seen.add(x)
            if x in reads:
                return False
            if x in wnodes:
                continue
            stack.extend(x.sons)
        return True

    def _only_passed(self, fi, root, f, callees):
        """Every read of root.f in fi is an argument to one of the callees."""
        names = {r.name for (_n, r) in self._mem_fields_reads(fi).get((root, f), [])}
        for n in fi.nodes:
            for op in n.irs:
                if isinstance(op, (Member, Index)):
                    continue
                rd = [r for r in (getattr(op, "read", None) or []) if getattr(r, "name", None) in names]
                if not rd:
                    continue
                if isinstance(op, (InternalCall, LibraryCall)) and self.finfo.get(id(op.function)) is not None \
                        and self.finfo[id(op.function)].fid in callees:
                    continue
                return False
        return True

    def _mem_fields_reads(self, fi):
        out = defaultdict(list)
        for n in fi.nodes:
            for op in n.irs:
                if isinstance(op, (Member, Index)):
                    root, f = self._ref_root(fi, op.lvalue)
                    if self._mem_root(root):
                        out[(root.name, f)].append((n, op.lvalue))
        return out

    def _loop_nest(self, fi):
        """Every loop of fi, inner loops on their own: each strongly connected component of the CFG
        with a cycle, then those of the component without its entry nodes (recursively)."""
        memo = self.__dict__.setdefault("_nest_memo", {})
        if fi.fid in memo:
            return memo[fi.fid]
        out = []

        def sccs(nodes):
            index, low, onstack, st, res, counter = {}, {}, set(), [], [], [0]
            for root in sorted(nodes, key=lambda n: n.node_id):
                if root in index:
                    continue
                work = [(root, iter([s for s in root.sons if s in nodes]))]
                index[root] = low[root] = counter[0]
                counter[0] += 1
                st.append(root)
                onstack.add(root)
                while work:
                    v, it = work[-1]
                    adv = False
                    for w in it:
                        if w not in index:
                            index[w] = low[w] = counter[0]
                            counter[0] += 1
                            st.append(w)
                            onstack.add(w)
                            work.append((w, iter([s for s in w.sons if s in nodes])))
                            adv = True
                            break
                        if w in onstack:
                            low[v] = min(low[v], index[w])
                    if adv:
                        continue
                    work.pop()
                    if work:
                        low[work[-1][0]] = min(low[work[-1][0]], low[v])
                    if low[v] == index[v]:
                        comp = []
                        while True:
                            w = st.pop()
                            onstack.discard(w)
                            comp.append(w)
                            if w is v:
                                break
                        if len(comp) > 1 or v in v.sons:
                            res.append(set(comp))
            return res

        def rec(nodes, depth):
            for comp in sccs(nodes):
                out.append(comp)
                heads = {n for n in comp if any(p not in comp for p in n.fathers)} or \
                    {min(comp, key=lambda n: n.node_id)}
                if depth < 8:
                    rec(comp - heads, depth + 1)
        rec(set(fi.nodes), 0)
        memo[fi.fid] = out
        return out

    def _exposed(self, fi, L, after, cand):
        """(loop nodes, later nodes) where a read of the candidate can see a value an earlier
        iteration (or the start) left: reached from the loop's head, or from its exits, without
        passing a definition that overwrites it (a callee's write into a field does not)."""
        kill = set()
        names = self._cand_names(fi, cand)
        for (n, d) in self._cand_defs(fi, cand):
            # an overwrite that does not read the old value (`x = x + 1` keeps carrying it)
            if {getattr(r, "name", None) for r in (getattr(d, "read", None) or [])} & names:
                continue
            if cand[0] == "L" or not isinstance(d, (InternalCall, LibraryCall)) and cand[2] != "*":
                kill.add(n)
        heads = {n for n in L if any(p not in L for p in n.fathers)}

        def walk(starts, inside):
            seen, stack = set(), list(starts)
            while stack:
                x = stack.pop()
                if x in seen or (x in L) != inside:
                    continue
                seen.add(x)
                if x in kill:
                    continue
                stack.extend(y for y in x.sons if not (inside and y in heads))
            return seen
        ex_l = walk(heads, True)
        # the back edge: a value set late in one iteration reaches the next one's head
        ex_after = walk([m for m in after if any(p in L for p in m.fathers)], False)
        return ex_l, ex_after

    def _reaches_loop(self, n, L, kill=frozenset()):
        """Some path from node n enters the loop L without passing a node in `kill` (a later
        definition that overwrites the value)."""
        if n is None:
            return False
        seen, stack = set(), list(n.sons)
        while stack:
            x = stack.pop()
            if x in L:
                return True
            if x in seen or x in kill:
                continue
            seen.add(x)
            stack.extend(x.sons)
        return False

    def _kill_nodes(self, fi, cand, d):
        """Nodes (other than d's) holding a definition that overwrites the candidate whole: an
        assignment to the local or the field, not a callee's write into it."""
        out = set()
        for (n, op) in self._cand_defs(fi, cand):
            if n is None or n is d[0] or op is d[1]:
                continue
            if isinstance(op, (InternalCall, LibraryCall, HighLevelCall, LowLevelCall, InternalDynamicCall)):
                continue
            if cand[0] == "F" and cand[2] == "*":
                continue
            out.add(n)
        return out

    def _before(self, fi, L, entry, with_entry=False):
        """The nodes between the candidate's start definitions and the loop (where the start, the
        previous call's stop point, is read as such)."""
        out, stack = set(), [s_ for (n, _d) in entry if n is not None for s_ in n.sons]
        if with_entry:
            stack += [n for (n, _d) in entry if n is not None]
        while stack:
            x = stack.pop()
            if x in out or x in L:
                continue
            out.add(x)
            stack.extend(x.sons)
        # nodes after the loop are its exits' business
        aft, st2 = set(), [s_ for n in L for s_ in n.sons if s_ not in L]
        while st2:
            x = st2.pop()
            if x in aft or x in L:
                continue
            aft.add(x)
            st2.extend(x.sons)
        return out - aft

    def _slot_load_uses(self, fi, n, slots, skip=()):
        """Where the operations at node n that read one of the slots put the value (a field write:
        that field's later reads), other than the candidate's own start definitions (`skip`)."""
        out = []
        for op in n.irs:
            lv = getattr(op, "lvalue", None)
            if lv is None or isinstance(op, (Member, Index)) or any(op is d for d in skip):
                continue
            if not any(self._is_slot_load(fi, n, r, slots) for r in (getattr(op, "read", None) or [])
                       if isinstance(r, (StateVariable, ReferenceVariable))):
                continue
            if isinstance(lv, ReferenceVariable):
                root, f = self._ref_root(fi, lv)
                if self._mem_root(root):
                    later, stack = set(), list(n.sons)
                    while stack:
                        m = stack.pop()
                        if m not in later:
                            later.add(m)
                            stack.extend(m.sons)
                    out += [y for (m, r) in self._mem_fields(fi).get((root.name, f), {}).get("reads", [])
                            if m in later for y in [self.val(fi, r)] if y is not None]
                    continue
            y = self.val(fi, lv)
            if y is not None:
                out.append(y)
        return out

    def _cand_defs(self, fi, cand):
        """[(node, op)] defining a carried candidate: a local's definitions, or a field's (with the
        root's whole definitions)."""
        if cand[0] == "L":
            return [(getattr(d, "node", None), d) for d in fi.defs.get(cand[1], [])]
        mf = self._mem_fields(fi)
        root, f = cand[1], cand[2]
        if f == "*":
            return [d for (r, _f), e in mf.items() if r == root for d in e["defs"]]
        return list(mf.get((root, f), {}).get("defs", [])) + list(mf.get((root, "*"), {}).get("defs", []))

    def _cand_decl(self, fi, cand):
        name = cand[1]
        return next((n for n in fi.nodes if getattr(getattr(n, "variable_declaration", None), "name", None) == name), None)

    def _cand_refs(self, fi, n, cand):
        """The references of a field candidate read at node n."""
        mf = self._mem_fields(fi)
        root, f = cand[1], cand[2]
        return [r for (rt, ff), e in mf.items() if rt == root and (f == "*" or ff == f or ff == "*")
                for (m, r) in e["reads"] if m is n]

    def _cand_vids(self, fi, n, cand):
        if cand[0] == "L":
            x = self.V.get(("L", fi.fid, cand[1]))
            return [x] if x is not None else []
        return [x for x in (self.val(fi, r) for r in self._cand_refs(fi, n, cand)) if x is not None]

    def _cand_uses(self, fi, n, cand):
        """The values a read of the candidate at node n flows into first: an operation's result (a
        field write: that field's later reads), an internal callee's parameter, or the reference
        itself for an outside call."""
        out = []
        if cand[0] == "L":
            names = {cand[1]}
            x = self.V.get(("L", fi.fid, cand[1]))
        else:
            names = {r.name for r in self._cand_refs(fi, n, cand)}
            x = None
        if not names:
            return out
        for op in n.irs:
            if isinstance(op, (Member, Index)) and cand[0] == "F":
                continue
            rd = [r for r in (getattr(op, "read", None) or []) if getattr(r, "name", None) in names]
            if not rd:
                continue
            if isinstance(op, (InternalCall, LibraryCall)):
                args = list(op.arguments or [])
                g = self.finfo.get(id(op.function))
                for j, a_ in enumerate(args):
                    if getattr(a_, "name", None) in names and g is not None and j < len(g.params):
                        out.append(self._param_vids(g)[j])
            elif isinstance(op, (HighLevelCall, LowLevelCall, InternalDynamicCall)):
                out += [y for y in (self.val(fi, r) for r in rd) if y is not None]
            lv = getattr(op, "lvalue", None)
            if lv is None:
                continue
            if isinstance(lv, ReferenceVariable):
                root, f = self._ref_root(fi, lv)
                if self._mem_root(root):
                    # a field write: that field's reads after it
                    e = self._mem_fields(fi).get((root.name, f), {})
                    later, stack = set(), list(n.sons)
                    while stack:
                        m = stack.pop()
                        if m in later:
                            continue
                        later.add(m)
                        stack.extend(m.sons)
                    out += [y for (m, r) in e.get("reads", []) if m in later
                            for y in [self.val(fi, r)] if y is not None]
                    continue
            y = self.val(fi, lv)
            if y is not None and y != x:
                out.append(y)
        return out

    def _getter_state(self, g, depth=0):
        """The storage a getter's return reads (state variables), when every return value of g comes
        only from storage, its parameters and constants (through locals); else None."""
        memo = self.__dict__.setdefault("_getter_memo", {})
        if g.fid in memo:
            return memo[g.fid]
        memo[g.fid] = None
        if not g.returns_ops or depth > 4:
            return None
        sv, ok = set(), True
        seen = set()

        def walk(v):
            nonlocal ok
            if not ok or isinstance(v, Constant) or v is None:
                return
            if isinstance(v, StateVariable):
                if not (v.is_constant or v.is_immutable):
                    sv.add(self.svid(g.domain, v))
                return
            if isinstance(v, ReferenceVariable):
                root, _f = self._ref_root(g, v)
                if isinstance(root, StateVariable):
                    sv.add(self.svid(g.domain, root))
                    return
            name = getattr(v, "name", None)
            if name is None or isinstance(v, SolidityVariable):
                ok = False
                return
            if name in g.params:
                return
            if name in seen:
                return
            seen.add(name)
            ds = g.defs.get(name, [])
            if not ds:
                ok = False
                return
            for d in ds:
                if isinstance(d, (InternalCall, LibraryCall)):
                    h = self.finfo.get(id(d.function))
                    st = self._getter_state(h, depth + 1) if h is not None else None
                    if st is None:
                        ok = False
                        return
                    sv.update(st)
                    for r in d.arguments or []:
                        walk(r)
                    continue
                if isinstance(d, (HighLevelCall, LowLevelCall, InternalDynamicCall)):
                    ok = False
                    return
                for r in getattr(d, "read", None) or []:
                    walk(r)
        for op in g.returns_ops:
            for v in op.values:
                walk(v)
        res = sv if ok and sv else None
        memo[g.fid] = res
        return res

    def _argsig(self, fi, args, depth=0):
        """A call's arguments as comparable keys: constants by value, locals and parameters by name,
        a field of a memory struct parameter by the one caller's local it is filled from."""
        out = []
        for a_ in args:
            if isinstance(a_, Constant):
                out.append(("c", str(a_.value)))
            elif isinstance(a_, StateVariable) and (a_.is_constant or a_.is_immutable):
                out.append(("c", a_.name))
            elif isinstance(a_, ReferenceVariable):
                root, f = self._ref_root(fi, a_)
                j = next((k for k, p_ in enumerate(fi.f.parameters) if p_ is root), None)
                sig = ("?",)
                if j is not None and depth < 2:
                    sites = [cs for cs in self._callers_of().get(fi.fid, []) if cs.kind in ("internal", "library")]
                    if len(sites) == 1:
                        cs = sites[0]
                        ca = list(getattr(cs.op, "arguments", None) or [])
                        if j < len(ca) and isinstance(ca[j], LocalVariable):
                            ds = [d for (_n, d) in self._mem_fields(cs.fi).get((ca[j].name, f), {}).get("defs", [])]
                            if len(ds) == 1 and isinstance(ds[0], Assignment):
                                sig = self._argsig(cs.fi, [ds[0].rvalue], depth + 1)[0]
                out.append(sig)
            elif isinstance(a_, LocalVariable) and not a_.name.startswith(("TMP_", "REF_")):
                out.append(("v", a_.name))
            elif isinstance(a_, TemporaryVariable) and len(fi.defs.get(a_.name, [])) == 1 \
                    and isinstance(fi.defs[a_.name][0], TypeConversion):
                out.append(self._argsig(fi, [fi.defs[a_.name][0].variable], depth)[0])
            else:
                out.append(("?",))
        return tuple(out)

    def _cand_start(self, fi, cand, entry, decl, ws):
        """(resume slots, why): the storage slots a candidate's start loads, or None (per-call)."""
        if not entry:
            if cand[0] == "F":
                j = next((k for k, p_ in enumerate(fi.f.parameters) if p_.name == cand[1]), None)
                if j is not None:
                    return self._param_field_start(fi, j, cand[2], ws)
            return None, "a zero start (declared without a value)"
        slots = set()
        for (n, d) in entry:
            s, why = self._def_slots(fi, d, ws, 0, frozenset())
            if s is None:
                return None, why
            slots |= s
        if not slots:
            return None, "a start loading no storage"
        return slots, "start loads " + ",".join(sorted(str(s[0]) for s in slots))

    def _param_field_start(self, fi, j, f, ws):
        sites = [cs for cs in self._callers_of().get(fi.fid, []) if cs.kind in ("internal", "library")]
        if len(sites) != 1 or f in (None, "*"):
            return None, "a struct parameter field with no single caller"
        cs = sites[0]
        ca = list(getattr(cs.op, "arguments", None) or [])
        if j >= len(ca) or not isinstance(ca[j], LocalVariable):
            return None, "a struct parameter the caller does not pass as a local"
        ds = [d for d in self._mem_fields(cs.fi).get((ca[j].name, f), {}).get("defs", [])]
        if not ds:
            return None, "a struct parameter field the caller leaves zero"
        slots = set()
        for (_n, d) in ds:
            s, why = self._def_slots(cs.fi, d, ws, 0, frozenset())
            if s is None:
                return None, "caller " + why
            slots |= s
        return slots, "caller fills it from " + ",".join(sorted(str(s[0]) for s in slots))

    def _def_slots(self, fi, d, ws, depth, seen):
        """(slots, why) for one definition: the resume slots its value loads, None when per-call."""
        if depth > 8:
            return None, "a start too deep to follow"
        if isinstance(d, (InternalCall, LibraryCall)):
            g = self.finfo.get(id(d.function))
            st = self._getter_state(g) if g is not None else None
            if st is None:
                return None, "a call result start"
            if not (st & ws):
                return None, "a getter of storage the worker does not write"
            return {("G", frozenset(st), self._argsig(fi, list(d.arguments or [])))}, ""
        if isinstance(d, (HighLevelCall, LowLevelCall, InternalDynamicCall)):
            return None, "an outside call result start"
        if isinstance(d, Assignment) and isinstance(d.rvalue, Constant):
            return None, "a literal start"
        reads = list(getattr(d, "read", None) or [])
        if not reads:
            return None, "a start with no value"
        slots = set()
        for r in reads:
            if isinstance(r, Constant):
                continue
            if isinstance(r, StateVariable):
                if r.is_constant or r.is_immutable:
                    continue
                x = self.svid(fi.domain, r)
                if x not in ws:
                    return None, f"a load of {r.name}, which the worker does not write"
                slots.add(("S", x))
                continue
            if isinstance(r, ReferenceVariable):
                root, f = self._ref_root(fi, r)
                if isinstance(root, StateVariable):
                    x = self.svid(fi.domain, root)
                    if x not in ws:
                        return None, f"a load of {root.name}, which the worker does not write"
                    slots.add(("S", x))
                    continue
                if isinstance(root, LocalVariable) and getattr(root, "location", None) == "storage":
                    slots.add(("P", root.name, f))
                    continue
                if self._mem_root(root):
                    ds = [x for x in self._mem_fields(fi).get((root.name, f), {}).get("defs", [])
                          if x[0] not in self._cycle_nodes(fi)]
                    if not ds:
                        j = next((k for k, p_ in enumerate(fi.f.parameters) if p_ is root), None)
                        if j is None:
                            return None, "a zero memory field start"
                        s, why = self._param_field_start(fi, j, f, ws)
                        if s is None:
                            return None, why
                        slots |= s
                        continue
                    for (_n, dd) in ds:
                        s, why = self._def_slots(fi, dd, ws, depth + 1, seen)
                        if s is None:
                            return None, why
                        slots |= s
                    continue
                rr = self.val(fi, r)
                if rr is not None and self.Vk[rr][0] in ("S", "RS"):
                    b = rr if self.Vk[rr][0] == "S" else self.Vk[rr][1]
                    if b not in ws:
                        return None, "a load of storage the worker does not write"
                    slots.add(("S", b))
                    continue
                return None, "a reference start that is not storage"
            if isinstance(r, SolidityVariable):
                return None, f"a start from {r.name}"
            name = getattr(r, "name", None)
            if name is None or name in fi.params:
                return None, "a parameter start"
            if name in seen:
                continue
            cyc = self._cycle_nodes(fi)
            # a temporary has one definition, next to its use; a local's start is its definitions
            # outside loops
            ds = fi.defs.get(name, []) if name.startswith("TMP_") else \
                [x for x in fi.defs.get(name, []) if getattr(x, "node", None) not in cyc]
            if not ds:
                return None, f"a start from {name}, set only in a loop"
            for dd in ds:
                s, why = self._def_slots(fi, dd, ws, depth + 1, seen | {name})
                if s is None:
                    return None, why
                slots |= s
        return slots, ""

    def _derived(self, fi, n, base_names, copies_only=False):
        """Names at node n whose value comes from base_names (through the node's operations; with
        `copies_only`, through copies and casts only, not arithmetic)."""
        got = set(base_names)
        for op in n.irs:
            if copies_only and not (isinstance(op, (Assignment, TypeConversion, Member, Index)) or self._packs(op)):
                continue
            rd = {getattr(r, "name", None) for r in (getattr(op, "read", None) or [])}
            lv = getattr(op, "lvalue", None)
            if lv is not None and rd & got:
                got.add(lv.name)
        return got

    @staticmethod
    def _packs(op):
        """A packing step that keeps a value whole in its field (`round | pos << 24`): an OR or a
        left shift; an offset (`pos - 1`) or any other arithmetic is a new value."""
        return isinstance(op, Binary) and op.type in (BinaryType.OR, BinaryType.LEFT_SHIFT)

    def _ptr_targets(self, fi, name, depth=0):
        """State variables a storage-pointer local or parameter of fi points to: its definitions
        (a state variable or a reference into one), or, for a parameter, what every internal
        caller passes; None when unknown."""
        if depth > 4:
            return None
        var = next((v for v in list(fi.f.parameters) + list(getattr(fi.f, "local_variables", []) or [])
                    if v.name == name), None)
        if var is None or getattr(var, "location", None) != "storage":
            return None
        out = set()
        if name in fi.params:
            j = fi.params.index(name)
            sites = self._callers_of().get(fi.fid, [])
            if not sites:
                return None
            for cs in sites:
                args = list(getattr(cs.op, "arguments", None) or [])
                if j >= len(args):
                    return None
                t = self._ref_state(cs.fi, args[j], depth)
                if t is None:
                    return None
                out |= t
            return out
        for d in fi.defs.get(name, []):
            if not isinstance(d, Assignment):
                return None
            t = self._ref_state(fi, d.rvalue, depth)
            if t is None:
                return None
            out |= t
        return out or None

    def _ref_state(self, fi, v, depth):
        if isinstance(v, StateVariable):
            return {self.svid(fi.domain, v)}
        if isinstance(v, ReferenceVariable):
            root, _f = self._ref_root(fi, v)
            if isinstance(root, StateVariable):
                return {self.svid(fi.domain, root)}
            v = root
        if isinstance(v, LocalVariable) and getattr(v, "location", None) == "storage":
            return self._ptr_targets(fi, v.name, depth + 1)
        return None

    def _alias_store(self, fi, op, slots, svs):
        """op writes, through a storage pointer, a state variable among svs (a resume slot reached
        by another name)."""
        lv = getattr(op, "lvalue", None)
        if not isinstance(lv, ReferenceVariable) or isinstance(op, (Member, Index, Length)):
            return False
        root, f = self._ref_root(fi, lv)
        if not (isinstance(root, LocalVariable) and getattr(root, "location", None) == "storage"):
            return False
        tg = self._ptr_targets(fi, root.name)
        if tg is None:
            return True                     # a pointer to unknown storage may be the slot
        for s_ in slots:
            if s_[0] == "P":
                if f == s_[2] and (root.name == s_[1] or tg & (self._ptr_targets(fi, s_[1]) or set())):
                    return True
            elif tg & svs:
                return True
        return False

    def _stores_slot(self, fi, n, op, slot):
        """op at node n stores the slot."""
        lv = getattr(op, "lvalue", None)
        kind = slot[0]
        if kind == "S" or kind == "G":
            svs = {slot[1]} if kind == "S" else set(slot[1])
            if isinstance(op, (InternalCall, LibraryCall)):
                g = self.finfo.get(id(op.function))
                # the setter's named storage writes (an assembly store, transient or raw, names no
                # variable: it is not taken as writing the slot back)
                if g is None or not (self._var_writes(g.fid) & svs):
                    return False
                if kind == "G":
                    sig = list(self._argsig(fi, list(op.arguments or [])))
                    for a_ in slot[2]:
                        if a_ == ("?",) or a_ not in sig:
                            return False
                        sig.remove(a_)
                return True
            if isinstance(lv, StateVariable):
                return self.svid(fi.domain, lv) in svs and kind == "S"
            if isinstance(lv, ReferenceVariable) and not isinstance(op, (Member, Index, Length)):
                root, _f = self._ref_root(fi, lv)
                return isinstance(root, StateVariable) and self.svid(fi.domain, root) in svs and kind == "S"
            return False
        if kind == "P":
            if isinstance(lv, ReferenceVariable) and not isinstance(op, (Member, Index, Length)):
                root, f = self._ref_root(fi, lv)
                return getattr(root, "name", None) == slot[1] and f == slot[2]
        return False

    def _var_writes(self, fid):
        """State variables fid (with its internal callees) writes by name."""
        memo = self.__dict__.setdefault("_varw_memo", {})
        if fid in memo:
            return memo[fid]
        memo[fid] = set()
        fi = self.flist[fid]
        out = {self.svid(fi.domain, w[1]) for w in fi.writes if w[0] == "var" and fi.domain is not None}
        for cs in fi.calls:
            if cs.kind in ("internal", "library"):
                for g in cs.callees:
                    out |= self._var_writes(g.fid)
        memo[fid] = out
        return out

    def _write_back(self, fi, L, after, cand, slots, entry, cnodes=frozenset(), starts=None, ret=False):
        """(verified, why) that the loop writes the candidate's resume slots back (see
        _stop_carrying); with `ret`, (return position or None, why): every exit returns it.
        - At every exit, every path to the end stores the slot from the candidate (or a copy of
          it), or passes a test that skips the store only when the value is unchanged; or the loop
          stores it in step with each definition.
        - No store of the slot on those paths or in the loop takes another value (a rewind to the
          start, a constant): a direct store, a store through a storage-pointer alias, or a call
          of a setter (a function that only writes the slot), whose arguments must come from the
          candidate. A callee that does more than write the slot is never a write-back; it may
          store the slot only where a test shows the position reached the loop's bound. The
          candidate counts through copies, casts and packing only: an offset (`pos - 1`) or a
          copy taken before the position advances in the pass is another value (an in-loop store
          of `pos + K` that the pass's `pos += K` follows is the step it takes).
        - Only an exit no chunk condition decides (it is not on a condition's leaving arm) may
          store or return a value that does not change in the loop (a jump: the same in any
          chunking). `starts`: check the paths from these nodes instead of the loop's exits (a
          caller writing back what a callee returned); there no jump is accepted."""
        names = self._cand_names(fi, cand)
        mirrors, zero_mirrors = self._mirrors(fi, L, cand, names) if L else (set(), set())
        # a mirror copied before the position advances in the iteration lags it by a step: storing
        # it stores an earlier position, so it does not count
        if L:
            heads_ = {n for n in L if any(p not in L for p in n.fathers)}
            cdefs_ = [d[0] for d in self._cand_defs(fi, cand) if d[0] in L]
            def _lags(m):
                """m is copied before the position advances in the pass (a definition of the
                candidate in the body follows it), so at an exit it holds an earlier position.
                The loop's own increment (`++n` back to the head) after the copy is no lag: the
                copy is the position the pass processed."""
                mds = [d[0] for d in (self._cand_defs(fi, ("F",) + tuple(m.split(".", 1))) if "." in m else
                                      [(getattr(x, "node", None), x) for x in fi.defs.get(m, [])]) if d[0] in L]
                latch = {cd for cd in cdefs_ if any(y in heads_ for y in cd.sons)}
                body = [cd for cd in cdefs_ if cd not in latch]
                return any(not any(self._dominates_in(L, heads_, cd, md) and cd is not md for cd in body)
                           for md in mds) if body else False
            lag = {m for m in mirrors if _lags(m)}
            mirrors, zero_mirrors = mirrors - lag, zero_mirrors - lag
        # the locals the start was decoded from (`cursor = uint32(active >> s)`, `active` loaded
        # from the slot) count only when the loop advances them too (a parallel counter): storing
        # one the loop never changes stores the start again
        par = self._start_sources(fi, entry, slots) if entry else set()
        par = {p_ for p_ in par if any(getattr(d, "node", None) in L for d in fi.defs.get(p_, []))}
        base = names | mirrors | par
        copies = self._start_copies(fi, L, entry, cand) if entry else set()

        def der_at(n):
            # through copies and casts only: `cursor = pos - 1` is not the position
            return self._derived(fi, n, base | self._node_ref_names(fi, n, cand=cand, mir=mirrors), copies_only=True)

        svs_ = set()
        for s_ in slots:
            if s_[0] == "S":
                svs_.add(s_[1])
            elif s_[0] == "G":
                svs_ |= set(s_[1])
            elif s_[0] == "P":
                svs_ |= self._ptr_targets(fi, s_[1]) or set()

        def slot_stores(n):
            """[(op, derived, invariant)] for the operations at n that store one of the slots:
            directly, through a storage-pointer alias of it, or through a callee (a setter's
            arguments must come from the candidate; a callee that does more than write the slot
            is never a write-back)."""
            der = der_at(n)
            out = []
            for op in n.irs:
                hit = any(self._stores_slot(fi, n, op, s_) for s_ in slots) or self._alias_store(fi, op, slots, svs_)
                if not hit and isinstance(op, (InternalCall, LibraryCall)):
                    # (a setter of another field of a packed word stores another slot)
                    g = self.finfo.get(id(op.function))
                    hit = g is not None and bool(self._var_writes(g.fid) & svs_) and not self._setter_shaped(g, slots)
                if not hit:
                    continue
                if isinstance(op, (InternalCall, LibraryCall)):
                    g = self.finfo.get(id(op.function))
                    if g is None or not self._setter_shaped(g, slots):
                        # a callee that also does other work: never a write-back; it may only
                        # reset the slot to a constant once the loop ran to its end (a completion
                        # test on the position dominates the call)
                        out.append((op, completed(n), False))
                        continue
                    vals = [a_ for a_ in (op.arguments or []) if not isinstance(a_, Constant)]
                    is_der = bool({getattr(r, "name", None) for r in vals} & der)
                    inv = all(self._invariant(fi, n, a_, L) for a_ in (op.arguments or []))
                else:
                    vals = list(getattr(op, "read", None) or [])
                    is_der = bool({getattr(r, "name", None) for r in vals} & der) or step_ahead(n, op)
                    inv = isinstance(op, Assignment) and self._invariant(fi, n, op.rvalue, L)
                out.append((op, is_der, inv))
            return out

        def step_ahead(n, op):
            """An in-loop store of `pos + K` that the pass's own `pos += K` follows in every pass
            (`cursor = cur + 1; ..; ++cur;`): the position the step reaches, stored in step."""
            if not L or n not in L or not isinstance(op, Assignment):
                return False
            v, seen = op.rvalue, 0
            while seen < 4:
                d = next((o for o in n.irs if getattr(o, "lvalue", None) is v), None)
                if isinstance(d, TypeConversion):
                    v, seen = d.variable, seen + 1
                    continue
                break
            if not (isinstance(d, Binary) and d.type == BinaryType.ADDITION):
                return False
            pair = [(x, y) for x, y in ((d.variable_left, d.variable_right), (d.variable_right, d.variable_left))
                    if getattr(x, "name", None) in names and isinstance(y, Constant)]
            if not pair:
                return False
            k = str(pair[0][1].value)
            heads_s = {m for m in L if any(p_ not in L for p_ in m.fathers)}
            for dn_, dop in [(getattr(x, "node", None), x) for x in (fi.defs.get(next(iter(names)), []) if len(names) == 1 else [])]:
                if dn_ in L and isinstance(dop, Binary) and dop.type == BinaryType.ADDITION and any(
                        isinstance(y, Constant) and str(y.value) == k for y in (dop.variable_left, dop.variable_right)) and \
                        self._dominates_in(L, heads_s, n, dn_) and self._postdom_in(L, heads_s, n, dn_):
                    return True
            return False

        def opname(v):
            """A field read through its reference is named `root.field`."""
            if isinstance(v, ReferenceVariable):
                root, f = self._ref_root(fi, v)
                if root is not None and f is not None:
                    return f"{root.name}.{f}"
            return getattr(v, "name", None)
        bound_ = set()
        for n_ in (L or ()):
            if n_.type == NodeType.IFLOOP:
                for op_ in n_.irs:
                    if isinstance(op_, Binary):
                        bound_ |= {opname(r) for r in (op_.variable_left, op_.variable_right)}
        bound_ -= names | {None}
        for b_ in list(bound_):
            cap_ = self._min_bound_cap(fi, b_)
            if cap_:
                bound_ = (bound_ - {b_}) | cap_      # the cap is where the call stops, X the end
        # a per-call cap computed from where the call started (`end = start + K`) is a chunk
        # boundary, not the loop's natural end
        startish_ = set(names | copies)
        # (transitively: `base = start + 1; end = base + 3` before the loop)
        grew_ = True
        while grew_:
            grew_ = False
            for nm_, ds_ in fi.defs.items():
                if nm_ in startish_ or not ds_:
                    continue
                dns_ = [getattr(d_, "node", None) for d_ in ds_]
                if any(dn_ is None or dn_ in (L or ()) for dn_ in dns_):
                    continue
                if any(nm_ in self._derived(fi, dn_, startish_) for dn_ in set(dns_)):
                    startish_.add(nm_)
                    grew_ = True
        bound_ -= startish_ - (names | copies)
        # locals decoded from the candidate before the loop and advanced by it (`cursor =
        # uint32(active >> s)`): a test of one is a test of the candidate's progress
        co_ = set()
        for nm_, ds_ in fi.defs.items():
            if nm_.startswith(("TMP_", "REF_", "TUPLE_")) or nm_ in names or not L:
                continue
            outs_ = [d for d in ds_ if getattr(d, "node", None) not in L]
            if outs_ and any(getattr(d, "node", None) in L for d in ds_) and all(
                    names & self._derived(fi, d.node, names) and getattr(d.lvalue, "name", None) in
                    self._derived(fi, d.node, names) for d in outs_ if getattr(d, "node", None) is not None):
                co_.add(nm_)

        def completed(n):
            """n runs only when the position reached the loop's bound: under the true arm of
            `pos == bound` (or `>=`), directly or through a bool or field set from it (the one
            definition that reaches the test)."""
            if not bound_:
                return False
            for c in fi.nodes:
                if c.type != NodeType.IF or getattr(c, "son_true", None) is None:
                    continue
                if not self._dominated_by(fi, n, c.son_true, c):
                    continue
                cop = next((o for o in c.irs if isinstance(o, Condition)), None)
                if cop is None:
                    continue
                v, dn = cop.value, c
                ds = None
                if isinstance(v, ReferenceVariable):
                    root, f = self._ref_root(fi, v)
                    ds = self._mem_fields(fi).get((root.name, f), {}).get("defs", []) if self._mem_root(root) else []
                elif getattr(v, "name", None) and not v.name.startswith("TMP_"):
                    ds = [(getattr(d, "node", None), d) for d in fi.defs.get(v.name, [])]
                if ds is not None:
                    ds = [(m, d) for (m, d) in ds if m is not None and (m is c or self._reaches(m, c))]
                    if len(ds) != 1 or not isinstance(ds[0][1], Assignment):
                        continue
                    dn, v = ds[0][0], ds[0][1].rvalue
                bop = next((o for o in dn.irs if isinstance(o, Binary) and o.lvalue is v), None)
                if bop is None or bop.type not in (BinaryType.EQUAL, BinaryType.GREATER_EQUAL, BinaryType.LESS_EQUAL):
                    continue
                der = der_at(dn) | names | mirrors | co_
                l_, r_ = opname(bop.variable_left), opname(bop.variable_right)
                ln_, rn_ = getattr(bop.variable_left, "name", None), getattr(bop.variable_right, "name", None)
                if bop.type == BinaryType.LESS_EQUAL:
                    l_, r_, ln_, rn_ = r_, l_, rn_, ln_
                if bop.type == BinaryType.EQUAL and l_ in bound_ and (r_ in der or rn_ in der):
                    return True
                if (l_ in der or ln_ in der) and r_ in bound_:
                    return True
            return False

        def store_node(n, lenient):
            ss = slot_stores(n)
            return bool(ss) and all(d or (lenient and inv) for (_o, d, inv) in ss)

        def bad_store(n, lenient):
            return any(not d and not (lenient and inv) for (_o, d, inv) in slot_stores(n))

        def unchanged_test(n):
            """n's condition is true exactly when the value changed: the condition itself is
            `value != slot` (or `==`, the store on the false arm), or a bool set once from one."""
            cop = next((op for op in n.irs if isinstance(op, Condition)), None)
            if cop is None:
                return None
            v = cop.value
            op = next((o for o in n.irs if isinstance(o, Binary) and o.lvalue is v), None)
            if op is not None and op.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL):
                der = der_at(n)
                for a_, b_ in ((op.variable_left, op.variable_right), (op.variable_right, op.variable_left)):
                    an, bn = getattr(a_, "name", None), getattr(b_, "name", None)
                    if an not in der:
                        continue
                    if self._is_slot_load(fi, n, b_, slots) or bn in copies:
                        return op.type
                    if isinstance(b_, Constant) and str(b_.value) == "0" and an in zero_mirrors | {
                            r.name for m in zero_mirrors for r in self._node_ref_named(fi, n, m)}:
                        return op.type
                return None
            rr = None
            if isinstance(v, ReferenceVariable):
                root, f = self._ref_root(fi, v)
                if self._mem_root(root):
                    ds = self._mem_fields(fi).get((root.name, f), {}).get("defs", [])
                    rr = [d for (_m, d) in ds]
            elif getattr(v, "name", None) and not v.name.startswith("TMP_"):
                rr = fi.defs.get(v.name, [])
            if rr and len(rr) == 1 and isinstance(rr[0], Assignment):
                # `progressed = pos != startPos` then `if (progressed)`
                dn = getattr(rr[0], "node", None)
                src = rr[0].rvalue
                bop = next((o for o in (dn.irs if dn is not None else []) if isinstance(o, Binary) and o.lvalue is src), None)
                if bop is not None and bop.type == BinaryType.NOT_EQUAL:
                    der = der_at(dn)
                    for a_, b_ in ((bop.variable_left, bop.variable_right), (bop.variable_right, bop.variable_left)):
                        if getattr(a_, "name", None) in der and (self._is_slot_load(fi, dn, b_, slots)
                                                                 or getattr(b_, "name", None) in copies):
                            return BinaryType.NOT_EQUAL
            return None

        leaving = self._leaving_nodes(fi, L, cnodes) if L else set()
        exits = starts if starts is not None else [m for m in after if any(p in L for p in m.fathers)]
        # a jump is accepted only at an exit no chunk condition's leaving arm holds
        lenient_of = {m: starts is None and m not in leaving for m in exits}
        # first: no store of the slot after any exit takes another value
        for m in exits:
            seen, stack = set(), [m]
            while stack:
                x = stack.pop()
                if x in seen or x in L:
                    continue
                seen.add(x)
                if bad_store(x, lenient_of[m]):
                    return (None if ret else False), f"a store of the resume slot from another value (line {Site(fi, x).line})"
                stack.extend(x.sons)
        # then: every path from every exit to the end stores it (or returns it)
        ok_exit, why, ks = True, "", None
        for m in exits:
            lenient = lenient_of[m]
            seen, stack = set(), [(m, False)]
            while stack and ok_exit:
                x, stored = stack.pop()
                if (x, stored) in seen or x in L or self._aborts(x, True):
                    continue                # (a reverting path writes nothing and needs nothing)
                seen.add((x, stored))
                if ret:
                    rop = next((op for op in x.irs if isinstance(op, Return)), None)
                    if rop is not None:
                        der = der_at(x)
                        vals = list(rop.values)
                        got = {k for k, v_ in enumerate(vals) if getattr(v_, "name", None) in der
                               or lenient and self._invariant(fi, x, v_, L)}
                        if len(vals) == 1 and isinstance(rop.values[0], TupleVariable):
                            got = set(range(len(fi.f.returns))) if rop.values[0].name in der else set()
                        ks = got if ks is None else ks & got
                        if not ks:
                            ok_exit, why = False, f"an exit returns no position (line {Site(fi, m).line})"
                        continue
                elif not stored and store_node(x, lenient):
                    stored = True
                t = unchanged_test(x) if x.type == NodeType.IF and not ret and not stored else None
                st_, sf_ = getattr(x, "son_true", None), getattr(x, "son_false", None)
                if t is not None and st_ is not None and sf_ is not None:
                    changed, same = (st_, sf_) if t == BinaryType.NOT_EQUAL else (sf_, st_)
                    stack.append((changed, False))
                    stack.append((same, True))      # the unchanged arm needs no store
                    continue
                if not x.sons or x.type == NodeType.RETURN:
                    if not stored and not ret:
                        ok_exit, why = False, f"no write-back on an exit path (line {Site(fi, m).line})"
                        break
                    if ret:
                        ok_exit, why = False, f"an exit path ends without returning (line {Site(fi, m).line})"
                        break
                    continue
                stack.extend((y, stored) for y in x.sons)
            if not ok_exit:
                break
        if ret:
            return (min(ks) if ok_exit and ks else None), why
        # no store of the slot inside the loop takes another value
        if L and any(bad_store(n, False) for n in L):
            return False, "a store of the resume slot from another value in the loop"
        if ok_exit:
            return True, "written back at every exit"
        if starts is not None or not L:
            return False, why
        # or in step with each in-loop definition
        heads = {n for n in L if any(p not in L for p in n.fathers)}
        dnodes = {d[0] for d in self._cand_defs(fi, cand) if d[0] in L}
        snodes = [n for n in L if store_node(n, False)]
        for dn in dnodes:
            # a store paired with the definition: just before it or just after it in every iteration
            if not any(self._dominates_in(L, heads, s_, dn) and self._postdom_in(L, heads, s_, dn)
                       or self._dominates_in(L, heads, dn, s_) and self._postdom_in(L, heads, dn, s_) for s_ in snodes):
                return False, why + "; not stored in step"
        return True, "stored in step with each step"

    def _leaving_nodes(self, fi, L, cnodes):
        """Nodes on a leaving arm of one of L's chunk conditions: reachable from an arm of the
        condition (not passing it) from which the loop's head cannot be reached again, so taking
        that arm ends the iteration and the loop (a stop)."""
        memo = self.__dict__.setdefault("_leave_memo", {})
        key = (fi.fid, frozenset(L), frozenset(cnodes))
        if key in memo:
            return memo[key]
        heads = {n for n in L if any(p not in L for p in n.fathers)}
        out = set()
        for c in cnodes:
            if c not in L:
                continue
            for arm in c.sons:
                reach, st = set(), [arm]
                while st:
                    y = st.pop()
                    if y in reach or y is c:
                        continue
                    reach.add(y)
                    st.extend(y.sons)
                if not (reach & heads):
                    out |= reach
        memo[key] = out
        return out

    def _setter_shaped(self, g, slots):
        """g (with its callees) only writes storage among the slots' variables: no event, log,
        outside call or other write (a helper that stores the position, not a function that also
        does other work)."""
        svs = set()
        for s_ in slots:
            if s_[0] == "S":
                svs.add(s_[1])
            elif s_[0] == "G":
                svs |= set(s_[1])
        if not svs:
            return False
        eff = self._closure_effects(g.fid) - {"write"}
        if eff:
            return False
        return self._var_writes(g.fid) <= svs and not (self.Wna.get(g.fid, set()) - svs - set(
            x for x in self.Wna.get(g.fid, set()) if self.Vk[x][0] == "RS" and self.Vk[x][1] in svs))

    def _param_spec(self, fi, cand):
        """("p", index) for a parameter, ("f", index, field) for a field of a memory struct
        parameter, else None."""
        if cand[0] == "L":
            return ("p", fi.params.index(cand[1])) if cand[1] in fi.params else None
        j = next((k for k, p_ in enumerate(fi.f.parameters) if p_.name == cand[1]), None)
        if j is None or cand[2] in (None, "*"):
            return None
        return ("f", j, cand[2])

    def _strip(self, fi, v, depth=0):
        """v without type conversions (a temporary converting one value)."""
        name = getattr(v, "name", None)
        if depth < 4 and name and name.startswith("TMP_"):
            ds = fi.defs.get(name, [])
            if len(ds) == 1 and isinstance(ds[0], TypeConversion):
                return self._strip(fi, ds[0].variable, depth + 1)
        return v

    def _ret_chain(self, g, pspec, k, anch, depth):
        """(ok, why): every internal caller of g passes, for the parameter (field) pspec, a position
        it writes back from g's return position k: its own anchored candidate it assigns the result
        to, a stored value it writes back from the result, or its own parameter it forwards (and
        returns the result: the same check one caller up)."""
        sites = [cs for cs in self._callers_of().get(g.fid, []) if cs.kind in ("internal", "library")]
        if not sites or depth > 4:
            return False, "no internal caller hands the position in"
        if len(sites) != len(self._callers_of().get(g.fid, [])):
            return False, "a caller outside the contract hands the position in"
        for cs in sites:
            cfi = cs.fi
            args = list(getattr(cs.op, "arguments", None) or [])
            j = pspec[1]
            if j >= len(args):
                return False, "a call without the argument"
            a_ = args[j]
            if pspec[0] == "f":
                if not self._mem_root(a_):
                    return False, "a caller passes no local struct"
                mf = self._mem_fields(cfi)
                whole = []
                for (wn, wd) in mf.get((a_.name, "*"), {}).get("defs", []):
                    if isinstance(wd, Assignment) and getattr(wd.rvalue, "name", "").startswith("TMP_"):
                        tds = cfi.defs.get(wd.rvalue.name, [])
                        if len(tds) == 1 and isinstance(tds[0], NewStructure):
                            wd = tds[0]
                    whole.append((wn, wd))
                ds = [x for x in list(mf.get((a_.name, pspec[2]), {}).get("defs", [])) + whole
                      if x[1] is not cs.op]          # not the callee's own write-back at this call
                if len(ds) != 1:
                    return False, "a caller fills the field more than once"
                d = ds[0][1]
                if isinstance(d, Assignment):
                    a_ = d.rvalue
                elif isinstance(d, NewStructure):
                    st = getattr(getattr(d.lvalue, "type", None), "type", None)
                    elems = [e.name for e in getattr(st, "elems_ordered", [])]
                    if pspec[2] not in elems or elems.index(pspec[2]) >= len(d.arguments):
                        return False, "a struct built without the field"
                    a_ = d.arguments[elems.index(pspec[2])]
                else:
                    return False, "a caller fills the field from a call"
            a_ = self._strip(cfi, a_)
            # where the caller puts return position k
            lv = getattr(cs.op, "lvalue", None)
            outv, fwd = None, None
            for n in [cs.node]:
                for op in n.irs:
                    if isinstance(op, Unpack) and lv is not None and op.tuple is lv and op.index == k:
                        outv = op.lvalue
                    elif isinstance(op, Assignment) and lv is not None and op.rvalue is lv and k == 0:
                        outv = op.lvalue
                    elif isinstance(op, Return) and lv is not None and any(v_ is lv for v_ in op.values):
                        fwd = k if len(op.values) == 1 else next(i for i, v_ in enumerate(op.values) if v_ is lv)
            if outv is not None:
                outv = self._strip(cfi, outv)
            if fwd is not None and getattr(a_, "name", None) in cfi.params:
                ok, why = self._ret_chain(cfi, ("p", cfi.params.index(a_.name)), fwd, anch, depth + 1)
                if not ok:
                    return False, why
                continue
            if outv is None:
                return False, f"a caller drops the returned position (line {Site(cfi, cs.node).line})"

            def cand_of(v):
                if isinstance(v, ReferenceVariable):
                    root, f = self._ref_root(cfi, v)
                    return ("F", root.name, f) if self._mem_root(root) else None
                nm = getattr(v, "name", None)
                return ("L", nm) if nm and not nm.startswith(("TMP_", "REF_", "TUPLE_")) else None
            ca, co = cand_of(a_), cand_of(outv)
            if ca is not None and ca == co and anch.get((cfi.fid, ca)) == "resume":
                continue
            # a stored position the caller writes back from the result
            s_ = None
            nm_ = getattr(a_, "name", None)
            if nm_ and not nm_.startswith(("TMP_", "REF_", "TUPLE_")) and nm_ not in cfi.params:
                ds_ = cfi.defs.get(nm_, [])
                if len(ds_) == 1 and isinstance(ds_[0], Assignment):
                    a_ = ds_[0].rvalue          # a local copy of the stored position
            if isinstance(a_, ReferenceVariable):
                root, f = self._ref_root(cfi, a_)
                if self._mem_root(root):
                    # a field copied once from a stored position (`c.idx = ticketCursor`) before
                    # the call
                    later, st_ = set(), list(cs.node.sons)
                    while st_:
                        x_ = st_.pop()
                        if x_ not in later:
                            later.add(x_)
                            st_.extend(x_.sons)
                    fds = [d for (n_, d) in self._mem_fields(cfi).get((root.name, f), {}).get("defs", [])
                           if n_ not in later or n_ is cs.node]
                    fds = [d for d in fds if d is not cs.op and not (isinstance(d, Unpack) and d.tuple is lv)
                           and not (isinstance(d, Assignment) and getattr(d.rvalue, "name", None)
                                    in {getattr(u.lvalue, "name", None) for u in cs.node.irs if isinstance(u, Unpack)})]
                    if len(fds) == 1 and isinstance(fds[0], Assignment):
                        a_ = fds[0].rvalue
            if isinstance(a_, StateVariable):
                s_ = ("S", self.svid(cfi.domain, a_))
            elif isinstance(a_, ReferenceVariable):
                root, f = self._ref_root(cfi, a_)
                if isinstance(root, StateVariable):
                    s_ = ("S", self.svid(cfi.domain, root))
                elif isinstance(root, LocalVariable) and getattr(root, "location", None) == "storage":
                    s_ = ("P", root.name, f)
            if s_ is not None and co is not None:
                ok, why = self._write_back(cfi, set(), set(), co, {s_}, [], starts=list(cs.node.sons))
                if ok:
                    continue
            return False, f"a caller hands in a position it does not write back (line {Site(cfi, cs.node).line})"
        return True, ""

    def _invariant(self, fi, n, v, L, depth=0):
        """v (read at node n) does not change in the loop L: a constant, a parameter, storage, a
        field or local the loop never defines (through temporaries)."""
        if v is None or isinstance(v, Constant) or isinstance(v, StateVariable):
            return True
        if isinstance(v, SolidityVariable):
            return False
        if isinstance(v, ReferenceVariable):
            root, f = self._ref_root(fi, v)
            if isinstance(root, StateVariable) or (isinstance(root, LocalVariable)
                                                   and getattr(root, "location", None) == "storage"):
                return True
            if self._mem_root(root):
                return not any(d[0] in L for d in self._cand_defs(fi, ("F", root.name, f)))
            return False
        name = getattr(v, "name", None)
        if not name:
            return False
        if name.startswith("TMP_") and depth < 6:
            ds = fi.defs.get(name, [])
            return len(ds) == 1 and not isinstance(ds[0], (InternalCall, LibraryCall, HighLevelCall, LowLevelCall,
                                                          InternalDynamicCall)) \
                and all(self._invariant(fi, n, r, L, depth + 1) for r in (getattr(ds[0], "read", None) or []))
        return not any(getattr(d, "node", None) in L for d in fi.defs.get(name, []))

    def _start_sources(self, fi, entry, slots):
        """Named locals the start definitions read (through temporaries) whose own definitions
        outside loops load only the slots."""
        out, seen = set(), set()
        stack = [r for (_n, d) in entry for r in (getattr(d, "read", None) or [])]
        cyc = self._cycle_nodes(fi)
        while stack:
            r = stack.pop()
            name = getattr(r, "name", None)
            if not name or name in seen or isinstance(r, (Constant, StateVariable, ReferenceVariable)):
                continue
            seen.add(name)
            ds = [x for x in fi.defs.get(name, []) if getattr(x, "node", None) not in cyc]
            if name.startswith("TMP_"):
                for x in ds:
                    stack.extend(getattr(x, "read", None) or [])
                continue
            if name in fi.params or not ds:
                continue
            ok = True
            for x in ds:
                s_, _w = self._def_slots(fi, x, set().union(*(set(s2[1]) if s2[0] == "G" else {s2[1]}
                                                              for s2 in slots if s2[0] in ("S", "G"))), 0, frozenset())
                if not s_ or not (s_ <= slots):
                    ok = False
            if ok:
                out.add(name)
        return out

    def _dominates_in(self, L, heads, s, d):
        """s lies on every path from the loop's head to d inside the iteration."""
        if s is d:
            return True
        seen, stack = set(), [h for h in heads if h is not s]
        while stack:
            x = stack.pop()
            if x in seen or x is s or x not in L:
                continue
            if x is d:
                return False
            seen.add(x)
            stack.extend(y for y in x.sons if y not in heads)
        return True

    def _postdom_in(self, L, heads, s, d):
        """Every path from s reaches d before leaving the loop or returning to its head."""
        if s is d:
            return True
        seen, stack = set(), list(s.sons)
        while stack:
            x = stack.pop()
            if x is d or x in seen:
                continue
            if x not in L or x in heads:
                return False
            seen.add(x)
            stack.extend(x.sons)
        return True

    def _cand_names(self, fi, cand):
        if cand[0] == "L":
            return {cand[1]}
        return {r.name for n in fi.nodes for r in self._cand_refs(fi, n, cand)}

    def _node_ref_names(self, fi, n, cand=None, mir=()):
        out = set()
        if cand is not None and cand[0] == "F":
            out |= {r.name for r in self._cand_refs(fi, n, cand)}
        for m in mir:
            out |= {r.name for r in self._node_ref_named(fi, n, m)}
        return out

    def _node_ref_named(self, fi, n, m):
        """References read at node n of the field named `root.field` (a mirror)."""
        if "." not in m:
            return []
        root, f = m.split(".", 1)
        return [r for (mm, r) in self._mem_fields(fi).get((root, f), {}).get("reads", []) if mm is n]

    def _mirrors(self, fi, L, cand, names):
        """(copies, zero-started copies): locals or fields whose every definition in the loop copies
        the candidate (`done = n`), named `x` or `root.field`; a zero-started one (no definition
        outside the loop, declared or passed without a value) whose loop definition dominates every
        in-loop definition of the candidate."""
        heads = {n for n in L if any(p not in L for p in n.fathers)}
        cdefs = {d[0] for d in self._cand_defs(fi, cand) if d[0] in L}
        out, zero = set(), set()
        cands = [(nm, [(getattr(d, "node", None), d) for d in ds]) for nm, ds in fi.defs.items()
                 if not nm.startswith(("TMP_", "REF_", "TUPLE_"))]
        cands += [(f"{r}.{f}", e["defs"]) for (r, f), e in self._mem_fields(fi).items() if f not in (None, "*")]
        for nm, ds in cands:
            ins = [(n, d) for (n, d) in ds if n in L]
            if not ins or nm in names:
                continue
            if not all(isinstance(d, Assignment) and getattr(d.rvalue, "name", None) in
                       (names | self._node_ref_names(fi, n, cand=cand)) for (n, d) in ins):
                continue
            out.add(nm)
            outside = [x for x in ds if x[0] not in L]
            if not outside and all(any(self._dominates_in(L, heads, n, c) for (n, _d) in ins) for c in cdefs):
                if "." in nm:
                    root = nm.split(".", 1)[0]
                    j = next((k for k, p_ in enumerate(fi.f.parameters) if p_.name == root), None)
                    if j is not None:
                        s, _w = self._param_field_start(fi, j, nm.split(".", 1)[1], set())
                        if s is not None or _w != "a struct parameter field the caller leaves zero":
                            continue
                zero.add(nm)
        return out, zero

    def _start_copies(self, fi, L, entry, cand):
        """Locals or fields copied from the candidate's start outside the loop (`startPos = pos`)."""
        names = self._cand_names(fi, cand)
        out = set()
        for nm, ds in list(fi.defs.items()) + [(f"{r}.{f}", [d for (_n, d) in e["defs"]])
                                               for (r, f), e in self._mem_fields(fi).items() if f not in (None, "*")]:
            if nm.startswith(("TMP_", "REF_", "TUPLE_")) or not ds:
                continue
            if all(isinstance(d, Assignment) and getattr(d, "node", None) not in L
                   and getattr(d.rvalue, "name", None) in (names | {r.name for r in
                       self._cand_refs(fi, getattr(d, "node", None), cand)} if cand[0] == "F" else names)
                   for d in ds):
                out.add(nm)
                if "." in nm:
                    out |= {r.name for n in fi.nodes for r in self._node_ref_named(fi, n, nm)}
        return out

    def _is_slot_load(self, fi, n, v, slots):
        """v (read at node n) is a load of one of the slots."""
        if isinstance(v, StateVariable):
            return ("S", self.svid(fi.domain, v)) in slots
        if isinstance(v, ReferenceVariable):
            root, f = self._ref_root(fi, v)
            if isinstance(root, StateVariable):
                return ("S", self.svid(fi.domain, root)) in slots
            if isinstance(root, LocalVariable) and getattr(root, "location", None) == "storage":
                return ("P", root.name, f) in slots
        name = getattr(v, "name", None)
        if name and not name.startswith(("TMP_", "REF_", "TUPLE_")) and name not in fi.params:
            # a local copy of the slot made once (`uint256 i = cursor;`)
            ds = fi.defs.get(name, [])
            if len(ds) == 1 and isinstance(ds[0], Assignment):
                return self._is_slot_load(fi, n, ds[0].rvalue, slots)
        if name and name.startswith("TMP_"):
            ds = fi.defs.get(name, [])
            if len(ds) == 1:
                d = ds[0]
                if isinstance(d, (InternalCall, LibraryCall)):
                    s, _w = self._def_slots(fi, d, set().union(*(set(s_[1]) if s_[0] == "G" else {s_[1]}
                                                                  for s_ in slots if s_[0] in ("S", "G"))), 0, frozenset())
                    return bool(s) and bool(s & slots)
                if isinstance(d, TypeConversion):
                    return self._is_slot_load(fi, n, d.variable, slots)
        return False

    def _cycle_nodes(self, fi):
        """The nodes of fi that lie on a CFG cycle (inside a loop)."""
        memo = self.__dict__.setdefault("_cyc_memo", {})
        if fi.fid in memo:
            return memo[fi.fid]
        out = set()
        for n in fi.nodes:
            seen, stack = set(), list(n.sons)
            while stack:
                m = stack.pop()
                if m is n:
                    out.add(n)
                    break
                if m in seen:
                    continue
                seen.add(m)
                stack.extend(m.sons)
        memo[fi.fid] = out
        return out

    def _is_call_result(self, y):
        memo = getattr(self, "_callres_memo", None)
        if memo is None:
            memo = self._callres_memo = {x for fi in self.flist for cs in fi.calls
                                         for x in list(cs.lvals) + [cs.ok_vid, cs.asmret] if x is not None}
        return y in memo

    def _outside_lvals_all(self):
        memo = getattr(self, "_outside_lvals", None)
        if memo is None:
            memo = self._outside_lvals = {x for fi in self.flist for cs in fi.calls
                                          if cs.external or self._is_outside(cs) for x in cs.lvals if x is not None}
        return memo

    def _meter_sinks(self, D):
        """Positions in D of the decisions a meter value reaches through data alone (the data
        graph: no condition edges, callee summaries of data only), stopping at the chunk
        conditions and skipping the chunk slice's cut edges (an equality test on a selector takes
        its constant's guards instead); and the storage it reaches."""
        rev = defaultdict(set)
        for dst, srcs in self.bwd_data.items():
            for x in srcs:
                rev[x].add(dst)
        for t, gs in getattr(self, "_chunk_extra", {}).items():
            for g_ in gs:
                rev[g_].add(t)
        C = self._chunk_C
        cut = self._chunk_cut
        M = self._meter_vids()
        seen, stack = set(M), list(M)
        while stack:
            x = stack.pop()
            for y in rev.get(x, ()):
                if y in seen or (y, x) in cut:
                    continue
                seen.add(y)
                if y in C:
                    continue
                stack.append(y)
        reached = seen - M
        decs = {i for i, d in enumerate(D) if any(x in reached for x in d["operands"])}
        store = sorted({self.var_name(x) for x in reached if self.Vk[x][0] == "S"})
        return decs, store

    def _selector_edges(self):
        """{(comparison value, compared variable): guard condition ids} for `x == K` / `x != K`
        where every definition of x is the result of a call to a selector (an internal function
        whose every return returns an enum constant) and K is one of its constants: the
        comparison depends only on whether a return of K is reached, so on the conditions that
        decide those return sites (control dependence, transitively). None when a deciding branch
        has no condition value."""
        out = {}
        sel = {}
        for fi in self.flist:
            rets, ok = {}, bool(fi.returns_ops)
            for op in fi.returns_ops:
                vals = list(op.values)
                lab = None
                if len(vals) == 1 and getattr(vals[0], "name", None):
                    ds = fi.defs.get(vals[0].name, [])
                    if len(ds) == 1 and isinstance(ds[0], Member) and \
                            type(ds[0].variable_left).__name__ == "EnumContract":
                        lab = str(ds[0].variable_right)
                if lab is None:
                    ok = False
                    break
                rets.setdefault(lab, []).append(op.node)
            if ok and rets:
                guards = {}
                for lab, nodes in rets.items():
                    gs, unk = set(), False
                    for n in nodes:
                        cv, u = self._ctrl_cond_vids(fi, n)
                        gs |= cv
                        unk = unk or u
                    guards[lab] = None if unk else gs
                sel[fi.fid] = guards
        if not sel:
            return out
        for fi in self.flist:
            lv_callee = {}
            for cs in fi.calls:
                if cs.kind in ("internal", "library") and cs.callees and len(cs.lvals) == 1 and \
                        all(g.fid in sel for g in cs.callees):
                    lv_callee[cs.lvals[0]] = [g.fid for g in cs.callees]
            if not lv_callee:
                continue
            for n in fi.nodes:
                for op in n.irs:
                    if not (isinstance(op, Binary) and op.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL)):
                        continue
                    for var, kon in ((op.variable_left, op.variable_right), (op.variable_right, op.variable_left)):
                        kd = fi.defs.get(getattr(kon, "name", None), [])
                        if len(kd) != 1 or not isinstance(kd[0], Member) or \
                                type(kd[0].variable_left).__name__ != "EnumContract":
                            continue
                        lab = str(kd[0].variable_right)
                        x = self.val(fi, var)
                        if x is None:
                            continue
                        # the compared value: the call result itself, or a local every definition
                        # of which copies a selector call's result
                        # the compared value: a selector call's result, or a local every
                        # definition of which copies such a value (through other such locals; a
                        # ternary `c ? first : _sel(..)` is two copies under c): the conditions the
                        # copies run under join the guards
                        res = self._selector_sources(fi, var, lv_callee, set())
                        if res is None:
                            continue
                        callees, conds_ = res
                        gs = set(conds_)
                        for gfid in callees:
                            gd = sel[gfid].get(lab, set())
                            if gd is None:
                                gs = None
                                break
                            gs |= gd
                        t = self.val(fi, op.lvalue)
                        if gs is None or t is None or not callees:
                            continue
                        out[(t, x)] = gs
        return out

    def _selector_sources(self, fi, var, lv_callee, seen):
        """(selector callee fids, condition ids the copies run under) when every definition of
        var copies a selector call's result (directly or through such locals); else None."""
        x = self.val(fi, var)
        if x is None:
            return None
        if x in lv_callee:
            return list(lv_callee[x]), set()
        name = getattr(var, "name", None)
        if name is None or name in seen or isinstance(var, StateVariable) or name in fi.params:
            return None
        ds = fi.defs.get(name, [])
        if not ds or not all(isinstance(d, Assignment) for d in ds):
            return None
        callees, conds = [], set()
        for d in ds:
            r = self._selector_sources(fi, d.rvalue, lv_callee, seen | {name})
            if r is None:
                return None
            callees += r[0]
            conds |= r[1]
            conds |= self._ctrl_vids(fi, d.node)
        return callees, conds

    def _slice_bits_cut(self, start, conds, cut, memo, rmemo, reach=None, extra=None):
        """Leaves backward-reachable from start with the edges in `cut` (control edges into the
        conditions `conds`, and the chunk slice's other cut edges) removed and the `extra` edges
        added; a start in `conds` reaches nothing. `reach`: the values a cut edge leads to."""
        if start in conds:
            return 0
        reach = conds if reach is None else reach
        extra = extra or {}
        if not reach or not self._reaches_set(start, reach, rmemo):
            return self._slice_bits(start)
        if start in memo:
            return memo[start]
        bwd = self.bwd

        def succ(x):
            return iter(()) if self._is_leaf(x) else iter([w for w in bwd.get(x, ()) if (x, w) not in cut]
                                                          + list(extra.get(x, ())))
        index, low, onstack, st = {start: 0}, {start: 0}, {start}, [start]
        counter = 1
        acc = {start: 0}
        work = [(start, succ(start))]
        while work:
            v, it = work[-1]
            advanced = False
            for w in it:
                if w in memo:
                    acc[v] |= memo[w]
                    continue
                if w not in index and (self._is_leaf(w) or not self._reaches_set(w, reach, rmemo)):
                    acc[v] |= self._slice_bits(w)
                    continue
                if w not in index:
                    index[w] = low[w] = counter
                    counter += 1
                    st.append(w)
                    onstack.add(w)
                    acc[w] = 0
                    work.append((w, succ(w)))
                    advanced = True
                    break
                if w in onstack:
                    low[v] = min(low[v], index[w])
            if advanced:
                continue
            work.pop()
            if work:
                u = work[-1][0]
                low[u] = min(low[u], low[v])
            if low[v] == index[v]:
                comp, bits = [], 0
                while True:
                    w = st.pop()
                    onstack.discard(w)
                    comp.append(w)
                    bits |= acc[w]
                    if w == v:
                        break
                for w in comp:
                    memo[w] = bits
            if work and v in memo:
                u = work[-1][0]
                acc[u] |= memo[v]
        return memo[start]

    def _reaches_set(self, start, C, memo):
        """A member of C is backward-reachable from start in the identity graph (memoised per C)."""
        saved = (self._rc_memo, self._chunk_C)
        self._rc_memo, self._chunk_C = memo, C
        try:
            return self._reaches_chunk(start)
        finally:
            self._rc_memo, self._chunk_C = saved

    def _slice_bits_nc(self, start):
        """Leaves backward-reachable from start in the identity graph with the control edges out
        of every chunk condition cut (a chunk condition's data uses stay; bits aligned with
        _slice_bits)."""
        C = self._chunk_C
        if start in C:
            return 0                  # the decision is a chunk condition itself
        R = getattr(self, "_chunk_reach", None)
        if R is None:
            R = self._chunk_reach = set(C) | {w for (_x, w) in self._chunk_cut}
            self._chunk_rmemo = {}
        if not R or not self._reaches_set(start, R, self._chunk_rmemo):
            return self._slice_bits(start)
        memo = self._reach_memo_nc
        if start in memo:
            return memo[start]
        bwd = self.bwd
        cut = self._chunk_cut
        extra = getattr(self, "_chunk_extra", {})

        def succ(x):
            return iter(()) if self._is_leaf(x) else iter([w for w in bwd.get(x, ()) if (x, w) not in cut]
                                                          + list(extra.get(x, ())))
        index, low, onstack, st = {start: 0}, {start: 0}, {start}, [start]
        counter = 1
        acc = {start: 0}
        work = [(start, succ(start))]
        while work:
            v, it = work[-1]
            advanced = False
            for w in it:
                if w in memo:
                    acc[v] |= memo[w]
                    continue
                if w not in index and not self._reaches_set(w, R, self._chunk_rmemo):
                    acc[v] |= self._slice_bits(w)
                    continue
                if w not in index:
                    index[w] = low[w] = counter
                    counter += 1
                    st.append(w)
                    onstack.add(w)
                    acc[w] = 0
                    work.append((w, succ(w)))
                    advanced = True
                    break
                if w in onstack:
                    low[v] = min(low[v], index[w])
            if advanced:
                continue
            work.pop()
            if work:
                u = work[-1][0]
                low[u] = min(low[u], low[v])
            if low[v] == index[v]:
                comp, bits = [], 0
                while True:
                    w = st.pop()
                    onstack.discard(w)
                    comp.append(w)
                    bits |= acc[w]
                    if w == v:
                        break
                for w in comp:
                    memo[w] = bits
            if work and v in memo:
                u = work[-1][0]
                acc[u] |= memo[v]
        return memo[start]

    # -- amounts ----------------------------------------------------------------------------------
    NUM_TYPE = re.compile(r"^u?int\d*$")
    ID_NAME = re.compile(r"((^|_)(id|ids|key|keys|idx|index|owner|flag|flags|slot|cursor|addr)"
                         r"|(Id|Ids|ID|Key|Keys|Idx|Index|Owner|Flag|Flags|Slot|Cursor|Addr))(?=$|_|[A-Z0-9])")

    def _type_class(self, t, depth=0):
        """"num" for an integer (or an array of them), "bad" for an address, bool, bytes, string,
        enum, contract or function type, else "unk"."""
        if t is None or depth > 6:
            return "unk"
        tn = type(t).__name__
        if tn == "ElementaryType":
            return "num" if self.NUM_TYPE.match(str(t)) else "bad"
        if tn == "ArrayType":
            return self._type_class(getattr(t, "type", None), depth + 1)
        if tn == "MappingType":
            return self._type_class(getattr(t, "type_to", None), depth + 1)
        if tn == "UserDefinedType":
            inner = type(getattr(t, "type", None)).__name__
            if inner.startswith("Enum") or inner.startswith("Contract"):
                return "bad"
            return "unk"
        if tn.startswith("TypeAlias"):
            return self._type_class(getattr(t, "underlying_type", None), depth + 1)
        if tn == "FunctionType":
            return "bad"
        return "unk"

    def _vclass(self, x):
        """Type class of a value id; an id, key, index, owner, flag, slot or cursor by name is "bad"."""
        m = getattr(self, "_vclass_memo", None)
        if m is None:
            m = self._vclass_memo = {}
            lm = defaultdict(set)
            for fi in self.flist:
                for n in fi.nodes:
                    for op in n.irs:
                        vs = list(getattr(op, "read", None) or [])
                        lv = getattr(op, "lvalue", None)
                        if lv is not None:
                            vs.append(lv)
                        for v in vs:
                            if isinstance(v, (StateVariable, Constant)) or getattr(v, "type", None) is None:
                                continue
                            y = self.V.get(("L", fi.fid, getattr(v, "name", None) or ""))
                            if y is not None:
                                lm[y].add(self._type_class(v.type))
                for i, p in enumerate(fi.f.parameters):
                    y = self.V.get(("L", fi.fid, p.name or f"#p{i}"))
                    if y is not None:
                        lm[y].add(self._type_class(p.type))
                rts = [self._type_class(r.type) for r in fi.f.returns]
                for i, c in enumerate(rts):
                    y = self.V.get(("R", fi.fid, i))
                    if y is not None:
                        lm[y].add(c)
                y = self.V.get(("R", fi.fid, "all"))
                if y is not None:
                    lm[y] |= set(rts) or {"unk"}
            self._vclass_l = lm
            sv = defaultdict(set)
            for c in self.sl.contracts:
                for v in c.state_variables:
                    sv[v.name].add(self._type_class(v.type))
            self._vclass_s = sv
            cd = defaultdict(set)
            for key, fi, c in self.entry_list:
                for i, p in enumerate(fi.f.parameters):
                    cd[(f"{key}.{fi.f.full_name}", fi.params[i] if i < len(fi.params) else p.name)].add(self._type_class(p.type))
            self._vclass_cd = cd
        if x in m:
            return m[x]
        k = self.Vk[x]
        name = None
        if k[0] in ("L", "T"):
            cs_ = self._vclass_l.get(x, set())
            name = k[2] if len(k) > 2 and isinstance(k[2], str) else None
        elif k[0] in ("S", "RS"):
            s_ = self.Vk[x if k[0] == "S" else k[1]]
            cs_ = set() if s_[1] == "EXT" else self._vclass_s.get(s_[2], set())
            name = s_[2]
        elif k[0] == "SV":
            cs_ = {"bad"} if k[1] in ("msg.sender", "tx.origin", "block.coinbase", "msg.sig", "msg.data",
                                       "blockhash", "blobhash") else {"num"}
        elif k[0] == "CD":
            cs_ = self._vclass_cd.get((k[1], k[2]), set())
            name = k[2]
        elif k[0] == "VAL":
            cs_ = {"num"}                   # a frame's msg.value, like SV:msg.value
        elif k[0] == "R":
            cs_ = self._vclass_l.get(x, set())
        else:
            cs_ = set()
        if "bad" in cs_ or (name and self.ID_NAME.search(name.split(".")[-1].lstrip("#_"))):
            r = "bad"
        elif cs_ == {"num"}:
            r = "num"
        else:
            r = "unk"
        m[x] = r
        return r

    def _key_vars(self):
        """Storage whose value reaches a mapping or array key, a raw slot or a call target in the
        same function: a key, index or address, not an amount."""
        kv = getattr(self, "_key_vars_memo", None)
        if kv is None:
            kv = set()
            for fi in self.flist:
                starts = {self.val(fi, op.variable_right) for (_n, op) in getattr(fi, "index_ops", ())}
                for kind, op, node in getattr(fi, "slot_ops", ()):
                    starts.add(self.val(fi, op.arguments[0]))
                for cs in fi.calls:
                    starts |= set(cs.target_vids)
                starts.discard(None)
                if not starts:
                    continue
                for y in self._local_closure(fi, starts, 4000):
                    k = self.Vk[y]
                    if k[0] == "S":
                        kv.add(y)
                    elif k[0] == "RS":
                        kv.add(k[1])
            self._key_vars_memo = kv
        return kv

    def _amount_value(self, starts, budget=20000):
        """True when every value on the data slice of starts (data edges; the key of a mapping or
        array read is not part of the value read) is an integer that is not named as an id, key,
        index, owner, flag, slot or cursor and is not storage used as a key, raw slot or call
        target; False when one is an address, bool, bytes, string, enum, contract, such a name or
        such storage; "unknown" otherwise, at an outside call's result, or past the budget."""
        skip = getattr(self, "_index_key_edges", None)
        if skip is None:
            skip = self._index_key_edges = defaultdict(set)
            for fi in self.flist:
                for (node, op) in getattr(fi, "index_ops", ()):
                    r, kx = self.val(fi, op.lvalue), self.val(fi, op.variable_right)
                    if r is not None and kx is not None:
                        skip[r].add(kx)
        ext = getattr(self, "_outside_lvals", None)
        if ext is None:
            ext = self._outside_lvals = {x for fi in self.flist for cs in fi.calls
                                         if cs.external or self._is_outside(cs) for x in cs.lvals if x is not None}
        bwd = self.bwd_data
        seen, stack = set(), [x for x in starts if x is not None]
        unknown = False
        while stack:
            x = stack.pop()
            if x in seen:
                continue
            seen.add(x)
            if len(seen) > budget:
                return "unknown"
            c = self._vclass(x)
            k = self.Vk[x]
            if c == "bad" or (k[0] in ("S", "RS") and (x if k[0] == "S" else k[1]) in self._key_vars()):
                return False
            if c == "unk":
                unknown = True
            if x in ext:
                unknown = True          # an outside call's result: its arguments select, its body is unseen
                continue
            if self._is_leaf(x):
                continue
            sk = skip.get(x, ())
            stack.extend(y for y in bwd.get(x, ()) if y not in seen and y not in sk)
        return "unknown" if unknown else True

    def _amount_sink(self, d):
        """True when every write of a store decision is an accumulation or a product or quotient of
        live amounts whose other leaves are only the destination's old value, into an integer, with
        an amount-only value slice; False when one is not; "unknown" when that cannot be told."""
        if d.get("role_unknown"):
            return "unknown"
        res = True
        for fi, w in d.get("wlist", ()):
            info = self._winfo.get(id(w))
            if info is None or w[0] != "var":
                return "unknown"
            if not info["amount_top"] or info["targets"] & self._key_vars() or info.get("counter"):
                return False          # a counter or cursor (`++pos`, stores of it) is no amount
            lv = getattr(w[5], "lvalue", None)
            if self._type_class(getattr(lv, "type", None)) != "num":
                return False
            # a value a condition chose (a definition on its way runs under a branch or a loop
            # condition, or an added operand is defined under one) is an outcome, not a size
            if any(self._ctrl_vids(fi, n) for n in info.get("def_nodes", frozenset()) | info.get("amount_def_nodes", frozenset())) \
                    or any(fi.cdeps.get(x) for x in info["amounts"]):
                res = "unknown"
            r = self._amount_value(info["amounts"])
            if r is False:
                return False
            if r == "unknown":
                res = "unknown"
        return res if d.get("wlist") else "unknown"

    def _amount_arg(self, d):
        """For an outside-call argument decision: True when every word-carrying argument is an
        amount (see _amount_value), False when one is not, else "unknown"."""
        T = self.tainted
        res = True
        xs = [x for x in d["operands"] if T.get(x)]
        if not xs:
            return "unknown"
        for x in xs:
            r = self._amount_value([x])
            if r is False:
                return False
            if r == "unknown":
                res = "unknown"
        return res

    def _succ_ctx(self):
        """{fid: callee fids} with dispatch helpers resolved per calling site: a helper's own
        context-dependent call adds nothing to the helper; each site calling the helper adds the
        targets that site passes."""
        succ = {}
        for fi in self.flist:
            out = set()
            for cs in fi.calls:
                if not cs.ctx_dep:
                    out |= {g.fid for g in cs.callees}
                for inner in self.helper_sites.get(id(cs), ()):
                    out |= {g.fid for g in self.ctx_callees.get((id(inner), id(cs)), ())}
            succ[fi.fid] = out
        return succ

    def _low_dest_data(self, cs):
        """(destination, payload) IR values of a low-level or assembly call (as _resolve_low reads
        them), and whether it is a delegatecall."""
        op = cs.op
        if cs.kind.startswith("yul-"):
            fname = cs.kind[4:]
            args = list(op.arguments)
            if len(args) < 4:
                return None, None, False
            return args[1], (args[3] if fname in ("call", "callcode") else args[2]), fname == "delegatecall"
        data = op.arguments[0] if op.arguments else None
        if isinstance(data, Constant) and str(data.value) in ("", "0x"):
            data = Constant("0")
        return op.destination, data, op.function_name == "delegatecall"

    def _fwd_chains(self, fi, vars_, depth):
        """Calling-site chains (innermost first) out of fi along which vars_ stay parameters of a
        non-entry function: [()] when fi itself fixes them."""
        syms = [self.sym(fi, v) if v is not None else frozenset() for v in vars_]
        refs = [self._param_refs(sy) for sy in syms]
        sites = self.int_sites.get(fi.fid, [])
        if not any(refs) or not sites or depth > 6 or fi.f.visibility in ("external", "public"):
            return [()]
        out = []
        for cs in sites:
            argv = list(cs.op.arguments)
            subs = []
            for rf in refs:
                rf = [r for r in rf if r[0] < len(argv)]
                subs.append(argv[rf[0][0]] if rf else None)
            for ch in self._fwd_chains(cs.fi, subs, depth + 1):
                out.append((cs,) + ch)
        return out

    def _dry_targets(self, inner, rows):
        """The callees one context's resolved rows give a context-dependent call, without binding
        anything (a scratch copy of the site and of the shared tables)."""
        import copy as _copy
        p_ = _copy.copy(inner)
        p_.callees, p_.bindings, p_.xbindings, p_.getters, p_.msgdata_sig = [], [], [], [], {}
        saved = (self.param_binds, self.callers, self.errors, self.unresolved, self.notes)
        self.param_binds, self.callers = defaultdict(set), defaultdict(list)
        self.errors, self.unresolved, self.notes = [], [], []
        try:
            _d, _p, delegate = self._low_dest_data(inner)
            for dest_atoms, data_atoms in rows:
                self._low_ctx_row(p_, inner.fi, dest_atoms, data_atoms, delegate)
        finally:
            self.param_binds, self.callers, self.errors, self.unresolved, self.notes = saved
        return p_.callees

    def _forwards_only(self, g, starts, own):
        """What a call returns at `starts` in g reaches no storage write, abort condition or other
        call of g, and decides no call of g: g only hands it back (or drops it). An abort that
        re-raises the call's failure on every failing path (_rethrows on the flag, starts[0]) hands
        the outcome back too. `own`: the calls producing starts."""
        if g.writes:
            return False
        users, stack = set(starts), list(starts)
        rev = defaultdict(set)
        for dst, srcs in g.deps.items():
            for x in srcs:
                rev[x].add(dst)
        # a parameter passed by reference (memory struct, array, bytes): a value stored into it
        # reaches the caller, not handed back by return
        refp = {p.name for p in g.f.parameters if self._is_ref_type(getattr(p, "type", None))}
        root_of = lambda nm: re.split(r"[.\[]", str(nm), 1)[0]
        while stack:
            x = stack.pop()
            k_ = self.Vk[x]
            if x not in starts and len(k_) > 2 and isinstance(k_[2], str) and k_[2].startswith("#"):
                continue                # the memory / return-data catch-all: not followed back out
            for y in rev.get(x, ()):
                if y not in users:
                    if self.Vk[y][0] not in ("L", "T", "R"):
                        return False
                    if self.Vk[y][0] == "L" and len(self.Vk[y]) > 2 and root_of(self.Vk[y][2]) in refp:
                        return False
                    if self.Vk[y][0] == "L" and len(self.Vk[y]) > 2 and self.Vk[y][2] == "#mem":
                        return False    # stored to memory (an assembly store): may reach the caller
                    users.add(y)
                    stack.append(y)
        if users & self._abort_cond_vids(g) and not (starts and self._rethrows(g, starts[0])):
            return False                # (a re-raise of the call's failure hands the outcome back)
        cnodes = {n for (n, v, _op, _k) in g.conds if v in users}
        for cs in g.calls:
            if any(cs is o for o in own):
                continue
            if users & ({x for a in cs.args for x in a} | set(cs.value_vid) | set(cs.target_vids)):
                return False
            seen, st_ = set(), [cs.node]
            while st_:
                n = st_.pop()
                for c in g.ctrl.get(n, ()):
                    if c in cnodes:
                        return False
                    if c not in seen:
                        seen.add(c)
                        st_.append(c)
        return True

    def _ctx_chains(self):
        """Revert-summary contexts of the dispatch helpers' context-dependent calls:
        {id(inner): [(outer site, target fids, pure, chain of sites innermost first)]}. A helper site whose function passes its
        own parameters on as the target or payload (a wrapper like BoundedCall.callRemaining)
        is followed out to the sites calling it, so each context is the outermost site that fixes
        the target and payload, resolved with the site fixed at every level. `pure`: every
        function on the way only hands the call's outcome back (_forwards_only), so the
        context's revert summary can enter at the outer site's results instead of the helper's
        shared flag. A chain whose targets are not a subset of the union stays the union."""
        memo = getattr(self, "_ctx_chain_memo", None)
        if memo is not None:
            return memo
        memo = {}
        inv = defaultdict(list)
        for fi in self.flist:
            for hs in fi.calls:
                for inner in self.helper_sites.get(id(hs), ()):
                    inv[id(inner)].append((inner, hs))
        for key, pairs in inv.items():
            inner = pairs[0][0]
            H0 = inner.fi
            dest, data, _dl = self._low_dest_data(inner)
            flag = inner.ok_vid if inner.ok_vid is not None else (inner.lvals[0] if inner.lvals else None)
            pure0 = flag is not None and self._forwards_only(H0, [flag] + list(inner.lvals), [inner])
            out = []
            for _i, hs in pairs:
                union = list(self.ctx_callees.get((id(inner), id(hs)), ()))
                syms = [self.sym(H0, v) if v is not None else frozenset() for v in (dest, data)]
                refs = [self._param_refs(sy) for sy in syms]
                argv = list(hs.op.arguments)
                subs = []
                for rf in refs:
                    rf = [r for r in rf if r[0] < len(argv)]
                    subs.append(argv[rf[0][0]] if rf else None)
                chains = self._fwd_chains(hs.fi, subs, 1)
                if chains == [()] or len(chains) > 400:
                    out.append((hs, frozenset(g.fid for g in union), pure0, (hs,)))
                    continue
                ufids = {g.fid for g in union}
                for ch in chains:
                    full = (hs,) + ch
                    try:
                        rows = self.joint(H0, [dest, data], 0, hs, ch)
                        tg = {g.fid for g in self._dry_targets(inner, rows)}
                    except Exception:
                        tg = None
                    if tg is None or not tg <= ufids:
                        tg = ufids
                    pure = pure0 and all(self._forwards_only(s_.fi, list(s_.lvals) + (
                        [s_.ok_vid] if s_.ok_vid is not None else []), [s_]) for s_ in full[:-1])
                    out.append((full[-1], frozenset(tg), pure, full))
            memo[key] = out
        self._ctx_chain_memo = memo
        return memo

    def _succ_rev(self):
        """_succ_ctx for the revert summaries: a context-dependent call's targets are added to the
        function of each outermost context site (_ctx_chains), not to a wrapper that only passes
        its parameters on (its union of every context's targets is no context's)."""
        chains = self._ctx_chains()
        succ = {}
        for fi in self.flist:
            out = set()
            for cs in fi.calls:
                if not cs.ctx_dep:
                    out |= {g.fid for g in cs.callees}
            succ[fi.fid] = out
        for key, lst in chains.items():
            for (site, tg, _pure, _ch) in lst:
                succ[site.fi.fid] |= set(tg)
        return succ

    @staticmethod
    def _sccs(succ):
        """Strongly connected components of a graph {node: successors}, successors first."""
        index, low, onstack, st, out, counter = {}, {}, set(), [], [], [0]
        for root in succ:
            if root in index:
                continue
            work = [(root, iter(succ.get(root, ())))]
            index[root] = low[root] = counter[0]
            counter[0] += 1
            st.append(root)
            onstack.add(root)
            while work:
                v, it = work[-1]
                advanced = False
                for w in it:
                    if w not in index:
                        index[w] = low[w] = counter[0]
                        counter[0] += 1
                        st.append(w)
                        onstack.add(w)
                        work.append((w, iter(succ.get(w, ()))))
                        advanced = True
                        break
                    if w in onstack:
                        low[v] = min(low[v], index[w])
                if advanced:
                    continue
                work.pop()
                if work:
                    u = work[-1][0]
                    low[u] = min(low[u], low[v])
                if low[v] == index[v]:
                    comp = set()
                    while True:
                        w = st.pop()
                        onstack.discard(w)
                        comp.add(w)
                        if w == v:
                            break
                    out.append(comp)
        return out

    def _subst_reads(self, ds, cs, gi):
        """Read nodes of callee gi with symbolic side labels, resolved for call site cs."""
        if not getattr(self, "rs_base", None):
            return ds
        out = set()
        for d in ds:
            k = self.Vk[d]
            if k[0] != "RS":
                out.add(d)
                continue
            side_sym = any(not l.startswith("rm:") and (self._sym(l) or (0, "", -1, 0))[2] == gi.fid
                           for l in k[2])
            rm_sym = any(l.startswith("rm:") and f"P{gi.fid}." in l for l in k[2])
            if not side_sym and not rm_sym:
                out.add(d)
                continue
            args = self._call_args(cs, gi)

            def lf(kind, fid, i):
                if fid != gi.fid:
                    return None
                if i not in args:
                    return {"?"}
                cfi, var = args[i]
                return self._labels_of(cfi, var, kind == "p")
            labs = set()
            for l in k[2]:
                if l.startswith("rm:"):
                    labs.add(self._subst_chain(l, gi.fid, args))
                elif side_sym:
                    labs |= self._replace_sym(l, lf)
                else:
                    labs.add(l)
            rs = self.vid(("RS", k[1], tuple(sorted(labs))))
            self.rs_base[rs] = k[1]
            out.add(rs)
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
                if info is not None:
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
            items = list(fi.deps.items()) + list(fi.sdeps.items())
            if self.mode["local_ctrl"]:
                items += list(fi.cdeps.items())
            for dst, srcs in items:
                for s in srcs:
                    if s is not None and s != dst:
                        fwd[s].add(dst)
            for cs in fi.calls:
                for pos, lv in list(enumerate(cs.lvals)) + [(("out", i), o) for i, o in cs.outs]:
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
                                pall = self.V.get(("L", gi.fid, (p_.name or f"#p{i}") + "#all"))
                                if pall is not None:
                                    fwd[pall].add(a)    # also the fields it writes one by one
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
                        for sv in self.Wclos.get(gi.fid, ()):
                            for c in cv:
                                fwd[c].add(sv)
        for rs, V in getattr(self, "rs_base", {}).items():
            fwd[V].add(rs)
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
                    if lx == "W":
                        ly = "W" if entropy_vars is None or y in entropy_vars else "S"
                    else:
                        ly = lx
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
                t, f = self._if_sons(n)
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

    def _stage(self, label):
        if os.environ.get("RNG_FLOW_TIMING"):
            print(f"[rng_flow] {label} {time.time() - self._t0:.1f}s", file=sys.__stderr__, flush=True)

    def analyze(self):
        t0 = time.time()
        self._t0 = t0
        self.build()
        self._stage("build")
        self._write_edges()
        self._noreturn()
        self._modifier_tripwire()
        for fi in self.flist:
            self._control_dependence(fi)
            self._add_ctrl_edges(fi)
        self._write_closure()
        self._summaries()
        self._graph()
        self.entry_list = self.entries()
        self.source_list = self.sources(self.entry_list)
        self._stage("entries")
        self._side_nodes()
        self._revert_summaries()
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
        # values the word reaches through data alone (no condition edges): the slice takes every
        # condition of a value outside this set
        saved_mode = dict(self.mode)
        self.mode.update(local_ctrl=False, ctx_ctrl=False)
        self._summaries()
        self._graph()
        self.data_tainted = set(self.taint_from(self._seeds, cut=self.cut, entropy_vars=self.entropy_vars))
        self.mode.update(saved_mode)
        self._summaries()
        self._graph()
        self.tainted = self.taint_from(self._seeds, cut=self.cut, entropy_vars=self.entropy_vars)
        self._return_tripwire()
        self._stage("taint")
        saved = (self.P_ret, self.RetDeps)
        self._slice_graph()
        self.P_ret, self.RetDeps = saved
        self._stage("slices")
        self.timing = time.time() - t0
        return self

    def _return_tripwire(self):
        """An externally callable function with a declared result that no return statement, no
        assignment of the named result and no assembly `return` (its own or a helper's) supplies,
        while it makes calls: its result comes from somewhere the analysis does not see."""
        for fi in self.flist:
            f = fi.f
            if fi.fid not in self.reach or f.visibility not in ("external", "public") or not f.returns:
                continue
            if fi.fid in self.asm_return_fids or not fi.calls or isinstance(f, Modifier):
                continue
            assigned = {r.name for r in f.returns if r.name and (fi.defs.get(r.name) or fi.elemdefs.get(r.name))}
            unset = {r.name for r in f.returns if r.name} - assigned
            written = set()
            for op in fi.returns_ops:
                vals = list(op.values)
                if len(vals) == 1 and isinstance(vals[0], TupleVariable) and len(f.returns) > 1:
                    written |= set(range(len(f.returns)))
                    continue
                for i, v in enumerate(vals):
                    # Slither returns the named results at the end: one never assigned is no value
                    if not (isinstance(v, LocalVariable) and v.name in unset):
                        written.add(i)
            for i, r in enumerate(f.returns):
                if r.name in assigned:
                    written.add(i)
            missing = [i for i in range(len(f.returns)) if i not in written]
            if missing and f.entry_point is not None:
                self.unresolved.append(("return", Site(fi, f.entry_point).as_dict(),
                                        f"declared result position(s) {missing} supplied by nothing the analysis sees"))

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
                    if self.Vk[y][0] in ("L", "RS"):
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
                # the definitions of the locals the stored value passes through: the conditions
                # they run under chose the value (`x = c ? 1 : 2; S = x;`); pass-through ones enter
                # the variable as control edges (_add_ctrl_edges), amount ones only mark the value
                self._defs_pass, self._defs_amount = set(), set()
                for v in tops:
                    l2, a2, acc2 = self._descend(fi, v, targets, op, 0, set())
                    leaves |= l2
                    amounts |= a2
                    accum = accum or acc2
                if isinstance(op, Binary) and op.type in (BinaryType.ADDITION, BinaryType.SUBTRACTION):
                    accum = True
                info = {"targets": targets, "leaves": leaves, "amounts": amounts,
                        "accum": accum, "amount_top": (accum or amounts) and not leaves - self._old_reads(fi, targets, leaves),
                        "def_nodes": frozenset(self._defs_pass), "amount_def_nodes": frozenset(self._defs_amount),
                        "counter": self._counter_only(fi, tops, targets)}
                self._winfo[id(w)] = info
                for sv in targets:
                    fi.deps[sv] |= leaves | set(keys) | amounts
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
            dn = getattr(d, "node", None)
            if dn is not None:
                (self._defs_amount if (a2 or c2) else self._defs_pass).add(dn)
            L |= l2
            A |= a2
            acc = acc or c2
        return L, A, acc

    def _counter_only(self, fi, tops, targets):
        """The stored value is a counter or cursor: every definition on its way that changes it
        adds or subtracts a constant (`++pos`, `pos += 1`), the others copy the destination's old
        value or a constant. Not an amount."""
        seen, stack, steps = set(), list(tops), 0
        while stack:
            v = stack.pop()
            if isinstance(v, Constant):
                continue
            if isinstance(v, Binary):
                ops_ = [v]
            else:
                name = getattr(v, "name", None)
                x = self.val(fi, v)
                if x is None:
                    continue
                if x in targets:
                    continue
                if self.Vk[x][0] != "L" or isinstance(v, StateVariable):
                    return False
                if (fi.fid, name) in seen:
                    continue
                seen.add((fi.fid, name))
                ops_ = fi.defs.get(name, [])
                if not ops_:
                    return False
            for d in ops_:
                if isinstance(d, Assignment):
                    stack.append(d.rvalue)
                elif isinstance(d, TypeConversion):
                    stack.append(d.variable)
                elif isinstance(d, Binary) and d.type in (BinaryType.ADDITION, BinaryType.SUBTRACTION):
                    if isinstance(d.variable_right, Constant):
                        steps += 1
                        stack.append(d.variable_left)
                    elif isinstance(d.variable_left, Constant) and d.type == BinaryType.ADDITION:
                        steps += 1
                        stack.append(d.variable_right)
                    else:
                        return False
                else:
                    r = getattr(d, "rvalue", None)
                    xr = self.val(fi, r) if r is not None else None
                    if xr is None or xr not in targets:
                        return False
        return steps > 0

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
        """Program points where a tainted value branches, indexes or keys, picks a target, is
        stored, or addresses raw storage; and branches without a word in their condition that
        decide whether a word-derived step happens."""
        T = self.tainted
        R = {"W": 3, "S": 2, "Q": 1}
        out = {}

        def add(fi, node, kind, operands, extra="", level=None):
            if level is None:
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
                                "operands": set(), "fids": set(), "sites": set(), "keyops": set(),
                                "containers": set(), "condops": set(), "valops": set(), "role_unknown": False}
            elif R[level] > R[d["level"]]:
                d["level"] = level
            d["operands"] |= {x for x in operands if x is not None}
            d["fids"].add(fi.fid)
            d["sites"].add((fi.fid, node))
            return d

        def lvl(xs):
            ls = [T.get(x) for x in xs if x is not None and T.get(x)]
            return None if not ls else ("W" if "W" in ls else "S" if "S" in ls else "Q")

        # a call is a word-derived step when its callee (or a callee of it) defines, stores,
        # indexes, targets or branches on a tainted value: a branch deciding whether it runs
        # decides whether that step happens
        callee_lvl = {}
        own = {}
        for fi in self.flist:
            xs = [dst for dst in fi.deps if self.Vk[dst][0] != "S"]
            xs += [v for (_n, v, _o, _k) in fi.conds]
            for w in fi.writes:
                if w[0] in ("var", "raw"):
                    xs += list(w[2]) + list(w[3])
            for cs in fi.calls:
                xs += [y for a in cs.args for y in a] + list(cs.lvals) + list(cs.target_vids)
            own[fi.fid] = lvl(xs)
        succ = self._succ_ctx()
        for comp in self._sccs(succ):
            ls = [own[f] for f in comp if own[f]] + [callee_lvl[g] for f in comp for g in succ[f]
                                                     if g not in comp and callee_lvl.get(g)]
            best = None if not ls else ("W" if "W" in ls else "S" if "S" in ls else "Q")
            for f in comp:
                callee_lvl[f] = best
        self.callee_level = callee_lvl

        for fi in self.flist:
            if fi.fid not in self.reach:
                continue
            for (node, v, op, k) in fi.conds:
                if (fi.fid, id(node)) in self.presence:
                    continue
                d_ = add(fi, node, "branch" if k in ("branch", "try", "split") else "require", [v])
                if d_ is not None:
                    d_["condops"].add((fi.fid, op, k))
            raw_by_op = defaultdict(set)
            for sv, n_, op_ in fi.raw_reads:
                raw_by_op[id(op_)].add(sv)
            for (node, op) in fi.index_ops:
                key = self.val(fi, op.variable_right)
                base = self.val(fi, op.variable_left)
                if key is not None and T.get(key):
                    add(fi, node, "index", [key, base] + ([base] if base else []))
                    site = Site(fi, node)
                    dd = out[(site.decl, site.file, site.line, "index", site.text)]
                    dd["keyops"].add(key)
                    b = op.variable_left
                    if isinstance(b, StateVariable) and not (b.is_constant or b.is_immutable) and fi.domain:
                        dd["containers"].add(self.svid(fi.domain, b))
                    dd["containers"] |= raw_by_op.get(id(op), set())
            for cs in fi.calls:
                if cs.target_vids and any(T.get(x) for x in cs.target_vids):
                    add(fi, cs.node, "target", list(cs.target_vids))
                    site = Site(fi, cs.node)
                    out[(site.decl, site.file, site.line, "target", site.text)]["keyops"] |= set(cs.target_vids)
                if cs.external and not cs.callees:
                    args = [x for a in cs.args for x in a]
                    if any(T.get(x) for x in args):
                        add(fi, cs.node, "outside-call-arg", args)
            # raw storage addressed by a word-derived slot: an index in assembly
            for kind, op, node in fi.slot_ops:
                sv = self.val(fi, op.arguments[0])
                if sv is not None and T.get(sv):
                    add(fi, node, "slot", [sv])
                    site = Site(fi, node)
                    out[(site.decl, site.file, site.line, "slot", site.text)]["keyops"].add(sv)
            # a stored word-derived value or a store at a word-derived key: the value's slice is
            # what the stored selection was made from
            for w in fi.writes:
                if w[0] not in ("var", "raw"):
                    continue
                ops_ = {x for x in set(w[2]) | set(w[3]) if x is not None}
                if any(T.get(x) for x in ops_):
                    add(fi, w[4], "store", sorted(ops_))
                    site = Site(fi, w[4])
                    dd = out[(site.decl, site.file, site.line, "store", site.text)]
                    dd["keyops"] |= {x for x in w[3] if x is not None}
                    dd.setdefault("wlist", []).append((fi, w))
                    roles = self._write_roles(w)
                    if roles is None:
                        dd["role_unknown"] = True
                    else:
                        dd["valops"] |= roles[1]
                    dd["containers"] |= set(self._winfo[id(w)]["targets"]) if id(w) in self._winfo else set()
            # branches without a word that control a word-derived definition, store, return or call
            hot, abort_hot = {}, {}
            for node in fi.nodes:
                xs = []
                for op in node.irs:
                    lv_ = getattr(op, "lvalue", None)
                    x = self.val(fi, lv_) if lv_ is not None else None
                    if x is not None:
                        xs.append(x)
                    if isinstance(op, Return):
                        xs += [self.val(fi, r) for r in op.values]
                cl = []
                for cs in fi.calls:
                    if cs.node is node:
                        xs += [y for a in cs.args for y in a] + list(cs.lvals)
                        cl += [callee_lvl.get(g.fid) for g in cs.callees if callee_lvl.get(g.fid)]
                for w in fi.writes:
                    if w[4] is node and w[0] in ("var", "raw"):
                        xs += list(w[2]) + list(w[3])
                l_ = lvl(xs)
                if cl:
                    ls_ = cl + ([l_] if l_ else [])
                    l_ = "W" if "W" in ls_ else "S" if "S" in ls_ else "Q"
                if l_:
                    # a reverting step has no effect a word-free branch could decide; a word branch
                    # in front of it keeps that step's level (its revert data leaves the frame)
                    (abort_hot if self._aborts(node, True) else hot)[node] = l_
            conds = {}
            condop = {}
            for (node, v, op, k) in fi.conds:
                if k in ("branch", "try", "split") and v is not None and (fi.fid, id(node)) not in self.presence:
                    conds[node] = v
                    condop[node] = (fi.fid, op, k)
            ctl = {}
            for node, l_ in hot.items():
                for c in fi.ctrl.get(node, ()):
                    v = conds.get(c)
                    if v is None:
                        continue
                    if c not in ctl or R[l_] > R[ctl[c]]:
                        ctl[c] = l_
            # a branch that decides whether another decision's branch runs decides that step too
            changed = True
            while changed:
                changed = False
                for node in list(conds):
                    l_ = ctl.get(node) or T.get(conds[node])
                    if not l_:
                        continue
                    for c in fi.ctrl.get(node, ()):
                        if c in conds and (c not in ctl or R[l_] > R[ctl[c]]):
                            ctl[c] = l_
                            changed = True
            for node, l_ in abort_hot.items():
                for c in fi.ctrl.get(node, ()):
                    v = conds.get(c)
                    if v is not None and T.get(v) and R[l_] > R[ctl.get(c, T[v])]:
                        ctl[c] = l_
            for c, l_ in ctl.items():
                v = conds[c]
                if not T.get(v):
                    add(fi, c, "control", [v], level=l_)["condops"].add(condop[c])
                elif R[l_] > R[T[v]]:
                    # a word branch decides whether a higher-level step runs: its level is that step's
                    add(fi, c, "branch", [v], level=l_)
        self.decision_list = list(out.values())
        return self.decision_list

    @staticmethod
    def _write_roles(w, leaves=False):
        """(key value ids, stored value ids) of a write, or None when they cannot be told apart for
        a stored-value fact: an assembly store at a computed slot, or a whole struct written at
        once. With `leaves` (the crank's write leaves), those two are split too: the slot's
        sources (an index key, an assembly store's slot expression) are key leaves and every
        stored value (each field of the struct) a value leaf."""
        op = w[5]
        if not leaves:
            if w[0] == "raw" and len(w) == 6 and {x for x in w[3] if x is not None}:
                return None
            t = getattr(getattr(op, "lvalue", None), "type", None)
            if type(getattr(t, "type", None)).__name__.startswith("Structure"):
                return None
        return {x for x in w[3] if x is not None}, {x for x in w[2] if x is not None}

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

    def _side_nodes(self):
        """Reads of double-buffered variables go through a read node that names the side of the
        key the read used: ("RS", variable, labels)."""
        self._player_fids = {fi.fid for k, fi, c in self.entry_list if c == "PLAYER"}
        self.rs_base = {}
        self._side_fixpoint()
        tracked = set()
        for fi in self.flist:
            if fi.fid not in self.reach or fi.domain is None:
                continue
            for node, op in fi.index_ops:
                b = op.variable_left
                if isinstance(b, StateVariable) and not (b.is_constant or b.is_immutable):
                    labs = self.expand_labels(self._labels_of(fi, op.variable_right, False))
                    if any(l.lstrip("~") in self.SIDE_HELPERS or re.match(r"~?bit\d+:", l) for l in labs):
                        tracked.add(self.svid(fi.domain, b))
        self.side_tracked = tracked
        for fi in self.flist:
            defop = {}
            for node, op in fi.index_ops + fi.member_ops:
                x = self.val(fi, op.lvalue)
                if x is not None:
                    defop[x] = op
            for sv, node, op in fi.raw_reads:
                lv = getattr(op, "lvalue", None)
                x = self.val(fi, lv) if lv is not None else None
                if x is not None:
                    defop[x] = op
            for x, srcs in list(fi.deps.items()):
                if self.Vk[x][0] in ("S", "RS"):
                    continue
                hit = {y for y in srcs if self.Vk[y][0] == "S" and not self.Vk[y][2].startswith("#")}
                if not hit:
                    continue
                op = defop.get(x)
                for V in hit:
                    labs = set()
                    if V in tracked:
                        labs |= set(self.read_labels(fi, None, op)) if op is not None else {"whole"}
                    labs |= {"rm:" + c for c in self._read_chains_at(fi, x, op, V)}
                    rs = self.vid(("RS", V, tuple(sorted(labs))))
                    self.rs_base[rs] = V
                    fi.deps[rs].add(V)
                    srcs.discard(V)
                    srcs.add(rs)

    # -- bit fields --------------------------------------------------------------------------------
    # A read's mask chain records the field operations its value goes through before it is used
    # any other way (`shr=<n>`, `shl=<n>`, `and=<n>`, `cast=<bits>`; `len` for an array length;
    # an operand that is a parameter is `P<fid>.<i>` until a call site supplies a constant). Its
    # mask is the set of the variable's bits that can reach that use. A write is classified as an
    # append (length increment, or the element at the old length), a write-once on a lane (after an
    # exit unless that lane of the same element is zero), or the bits it may change (a three-valued
    # bit domain: known 0, known 1, the old bit kept); anything else is unknown.
    ALLB = (1 << 256) - 1
    LENB = 1 << 256

    def _uses(self, fi):
        memo = self._uses_memo.get(fi.fid)
        if memo is None:
            memo = defaultdict(list)
            for n in fi.nodes:
                for op in n.irs:
                    for r in getattr(op, "read", []) or []:
                        x = self.val(fi, r)
                        if x is not None:
                            memo[x].append((op, r))
            self._uses_memo[fi.fid] = memo
        return memo

    def _enc_operand(self, fi, v):
        if isinstance(v, Constant) or (isinstance(v, StateVariable) and v.is_constant):
            c = self.const_value(v)
            return None if c is None else f"{c:x}"
        name = getattr(v, "name", None)
        if name in fi.params and not fi.defs.get(name):
            return f"P{fi.fid}.{fi.params.index(name)}"
        return None

    def _transform(self, fi, op, operand):
        """(kind, encoded operand) when op applies a field operation to operand, ('copy', '') for a
        plain copy, else None (the value is used some other way)."""
        if isinstance(op, Assignment) and op.rvalue is operand:
            return ("copy", "")
        if isinstance(op, TypeConversion) and op.variable is operand:
            t = str(op.type)
            m = re.fullmatch(r"uint(\d*)", t)
            if m:
                return ("cast", f"{int(m[1] or 256):x}")
            return None
        if isinstance(op, Binary):
            l, r = op.variable_left, op.variable_right
            if op.type in (BinaryType.RIGHT_SHIFT, BinaryType.LEFT_SHIFT) and l is operand and r is not operand:
                e = self._enc_operand(fi, r)
                return None if e is None else ("shr" if op.type == BinaryType.RIGHT_SHIFT else "shl", e)
            if op.type == BinaryType.AND and (l is operand) != (r is operand):
                e = self._enc_operand(fi, r if l is operand else l)
                return None if e is None else ("and", e)
        return None

    def _read_chain(self, fi, x, depth=0, seen=frozenset()):
        """Suffix chains from value x to each use that is not a field operation. Past the depth
        limit or around a cycle the chain ends (every bit of x counts as delivered)."""
        key = (fi.fid, x)
        if key in self._chain_memo:
            return self._chain_memo[key]
        if depth > 10 or x in seen:
            return {()}
        uses = self._uses(fi).get(x, [])
        if not uses:
            return {(("and", "0"),)}
        out = set()
        for op, operand in uses:
            cont = self._chain_continuations(fi, op, operand)
            if cont is not None:
                for cfi, y in cont:
                    sub = self._read_chain(cfi, y, depth + 1, seen | {x})
                    if cfi is not fi and isinstance(op, (InternalCall, LibraryCall)):
                        # the callee's parameters in its transforms are this call's arguments
                        args = list(op.arguments)

                        def enc(e, gid=cfi.fid):
                            m = re.fullmatch(rf"P{gid}\.(\d+)", e)
                            if not m:
                                return e
                            j = int(m[1])
                            got = self._enc_operand(fi, args[j]) if j < len(args) else None
                            return got if got is not None else "?"
                        sub = {tuple(c if c == "?" else (c[0], enc(c[1])) for c in ch) for ch in sub}
                    out |= sub
                out = self._collapse_chains(out)
                continue
            t = self._transform(fi, op, operand)
            lv = getattr(op, "lvalue", None)
            if t is None or lv is None or isinstance(lv, (ReferenceVariable, StateVariable)):
                out.add(())
                continue
            y = self.val(fi, lv)
            if y is None:
                out.add(())
                continue
            for c in self._read_chain(fi, y, depth + 1, seen | {x}):
                out.add(c if t[0] == "copy" else (t,) + c)
            out = self._collapse_chains(out)
        if depth == 0:
            self._chain_memo[key] = out
        return out

    def _collapse_chains(self, chains, cap=40):
        """Past `cap` chains, the chains free of parameters merge into one mask (the bits any of
        them delivers); still past it, the chains end here (every bit counts as delivered)."""
        if len(chains) <= cap:
            return chains
        fixed, rest = [], set()
        for ch in chains:
            label = ",".join("?" if e == "?" else f"{e[0]}={e[1]}" for e in ch)
            m = self.chain_mask(label)
            if m is None:
                rest.add(ch)
            else:
                fixed.append(m)
        out = set(rest)
        if fixed:
            u = 0
            for m in fixed:
                u |= m
            out.add((("and", f"{u:x}"),))
        return out if len(out) <= cap else {()}

    def _chain_continuations(self, fi, op, operand):
        """Where a value continues when op returns it to internal callers or passes it to an
        internal callee: [(function, value id)]; None when op is neither, or a continuation is
        unknown (the chain then ends at op)."""
        if isinstance(op, Return):
            # a value returned to an outside caller reaches no decision of the analysed code; it
            # continues at every analysed call site of the function (internal and cross-contract)
            vals = list(op.values)
            pos = [i for i, v in enumerate(vals) if v is operand]
            sites = self._callers_of().get(fi.fid, [])
            if not pos or len(sites) > 200:
                return None
            if not sites:
                return [] if fi.f.visibility in ("external", "public") else None
            out = []
            for cs in sites:
                for i in pos:
                    if i < len(cs.lvals):
                        y = cs.lvals[i]
                        if y is None or y == -1:
                            return None
                        out.append((cs.fi, y))
            return out
        if isinstance(op, (InternalCall, LibraryCall)):
            args = list(op.arguments)
            pos = [i for i, a in enumerate(args) if a is operand]
            cs = self._call_of_op(fi, op)
            if not pos or cs is None or not cs.callees:
                return None
            out = []
            for gi in cs.callees:
                gi = gi[0] if isinstance(gi, tuple) else gi
                for i in pos:
                    if i >= len(gi.params):
                        return None
                    out.append((gi, self._param_vids(gi)[i]))
            return out
        return None

    def _callers_of(self):
        """fid -> call sites (any kind) that bind it as a callee."""
        if self._callers is None:
            self._callers = defaultdict(list)
            for fi in self.flist:
                for cs in fi.calls:
                    for g in cs.callees:
                        g = g[0] if isinstance(g, tuple) else g
                        self._callers[g.fid].append(cs)
        return self._callers

    def _call_of_op(self, fi, op):
        m = self._callop_memo.get(fi.fid)
        if m is None:
            m = {id(cs.op): cs for cs in fi.calls}
            self._callop_memo[fi.fid] = m
        return m.get(id(op))

    def _read_chains_at(self, fi, x, op, V):
        """Mask chains of the read of V that defines x. A length read is `len@<reading function>`;
        a raw read of a variable's own (unhashed) slot may read an array's length too."""
        lenc = f"len@{fi.decl}"
        if isinstance(op, Length) or any(isinstance(d, Length) for d in fi.defs.get(self.Vk[x][2] if self.Vk[x][0] == "L" else "", [])):
            return {lenc}
        if isinstance(op, SolidityCall) and op.function.name.startswith("sload") and self._raw_base_slot(fi, op):
            if self._is_dyn_array(V):
                return {lenc}          # a dynamic array's own slot holds its length
            return {lenc} | {",".join("?" if e == "?" else f"{e[0]}={e[1]}" for e in c)
                             for c in self._read_chain(fi, x)}
        prefix = ()
        if op is None:
            # V read directly as an operand of the op that defines x
            dops = fi.defs.get(self.Vk[x][2], []) if self.Vk[x][0] == "L" else []
            if len(dops) != 1:
                return {""}
            d = dops[0]
            if isinstance(d, Length):
                return {lenc}
            operand = next((r for r in getattr(d, "read", []) or [] if isinstance(r, StateVariable)
                            and self.val(fi, r) == V), None)
            t = self._transform(fi, d, operand) if operand is not None else None
            if t is None:
                return {""}
            prefix = () if t[0] == "copy" else (t,)
        out = set()
        for c in self._read_chain(fi, x):
            ch = prefix + c
            out.add(",".join("?" if e == "?" else f"{e[0]}={e[1]}" for e in ch))
        return out

    def _is_dyn_array(self, V):
        if self._sv_types is None:
            self._sv_types = {}
            for c in self.sl.contracts:
                for v in c.state_variables:
                    self._sv_types.setdefault(v.name, set()).add(str(v.type))
        ts = self._sv_types.get(self.Vk[V][2], set())
        return bool(ts) and all(t.endswith("[]") for t in ts)

    def _subst_chain(self, label, fid, args):
        """A mask chain with the parameters of callee fid replaced by the call's arguments."""
        def one(m):
            i = int(m[1])
            if i not in args:
                return "=?"
            cfi, var = args[i]
            e = self._enc_operand(cfi, var)
            return "=" + (e if e is not None else "?")
        return re.sub(rf"=P{fid}\.(\d+)", one, label)

    @classmethod
    def chain_mask(cls, label):
        """Mask of the variable's bits a `rm:` chain can deliver to its use; None when unknown."""
        ch = label[3:] if label.startswith("rm:") else label
        if ch == "len" or ch.startswith("len@"):
            return cls.LENB
        if "?" in ch or "P" in ch:
            return None
        o, L = 0, cls.ALLB
        for part in [p for p in ch.split(",") if p]:
            k, e = part.split("=")
            v = int(e, 16)
            if k == "shr":
                if v > 256:
                    return 0
                o += v
                L >>= v
            elif k == "shl":
                o -= v
                L = (L << v) & cls.ALLB
            elif k == "and":
                L &= v
            elif k == "cast":
                L &= (1 << v) - 1
        return ((L << o) if o >= 0 else (L >> -o)) & cls.ALLB

    def _bv(self, fi, v, is_old, depth=0, seen=frozenset()):
        """(known 0, known 1, old bit kept) of a stored value."""
        A = self.ALLB
        U = (0, 0, 0)
        if v is None or depth > 25:
            return U
        if isinstance(v, Constant) or (isinstance(v, StateVariable) and v.is_constant):
            c = self.const_value(v)
            if c is None:
                return U
            if isinstance(c, bool):
                c = int(c)
            c &= A
            return (A & ~c, c, 0)
        if is_old(v):
            return (0, 0, A)
        name = getattr(v, "name", None)
        if not name or (fi.fid, name) in seen:
            return U
        defs = fi.defs.get(name, [])
        if not defs and name in fi.params and fi.f.visibility in ("internal", "private"):
            sites = self.int_sites.get(fi.fid, [])
            if not sites or len(sites) > 40:
                return U
            i = fi.params.index(name)
            res = None
            never = lambda z: False
            for cs in sites:
                args = cs.op.arguments if hasattr(cs.op, "arguments") else []
                if i >= len(args):
                    return U
                r = self._bv(cs.fi, args[i], never, depth + 1, seen | {(fi.fid, name)})
                res = r if res is None else (res[0] & r[0], res[1] & r[1], 0)
            return (res[0], res[1], 0) if res else U
        if not defs:
            return U
        seen = seen | {(fi.fid, name)}
        res = None
        for d in defs:
            r = self._bv_op(fi, d, is_old, depth + 1, seen)
            res = r if res is None else (res[0] & r[0], res[1] & r[1], res[2] & r[2])
        return res or U

    def _bv_op(self, fi, d, is_old, depth, seen):
        A = self.ALLB
        U = (0, 0, 0)
        B = lambda z: self._bv(fi, z, is_old, depth, seen)
        if isinstance(d, (Index, Member, SolidityCall)) and is_old(d):
            return (0, 0, A)
        if isinstance(d, Assignment):
            return B(d.rvalue)
        if isinstance(d, TypeConversion):
            a = B(d.variable)
            m = re.fullmatch(r"uint(\d*)", str(d.type))
            if not m:
                return a if str(d.type) == "bytes32" else U
            n = int(m[1] or 256)
            low = (1 << n) - 1
            return (a[0] | (A ^ low), a[1] & low, a[2] & low)
        if isinstance(d, Unary) and str(d.type).endswith("TILD"):
            a = B(d.rvalue)
            return (a[1], a[0], 0)
        if isinstance(d, Binary):
            a, b = B(d.variable_left), B(d.variable_right)
            t = d.type
            if (a[0] | a[1]) == A and (b[0] | b[1]) == A:
                x, y = a[1], b[1]
                ops = {BinaryType.ADDITION: lambda: x + y, BinaryType.SUBTRACTION: lambda: x - y,
                       BinaryType.MULTIPLICATION: lambda: x * y, BinaryType.LEFT_SHIFT: lambda: x << y if y < 512 else 0,
                       BinaryType.RIGHT_SHIFT: lambda: x >> y, BinaryType.AND: lambda: x & y,
                       BinaryType.OR: lambda: x | y, BinaryType.CARET: lambda: x ^ y}
                if t in ops:
                    c = ops[t]() & A
                    return (A & ~c, c, 0)
            if t == BinaryType.AND:
                return (a[0] | b[0], a[1] & b[1], (a[2] & b[1]) | (b[2] & a[1]) | (a[2] & b[2]))
            if t == BinaryType.OR:
                return (a[0] & b[0], a[1] | b[1], (a[2] & b[0]) | (b[2] & a[0]) | (a[2] & b[2]))
            if t == BinaryType.CARET:
                return ((a[0] & b[0]) | (a[1] & b[1]), (a[0] & b[1]) | (a[1] & b[0]), (a[2] & b[0]) | (b[2] & a[0]))
            if t in (BinaryType.LEFT_SHIFT, BinaryType.RIGHT_SHIFT):
                if b[0] | b[1] != A:
                    return U
                sft = b[1]
                if sft > 256:
                    return (A, 0, 0)
                if t == BinaryType.LEFT_SHIFT:
                    return (((a[0] << sft) | ((1 << sft) - 1)) & A, (a[1] << sft) & A, a[2] if sft == 0 else 0)
                return ((a[0] >> sft) | (A ^ (A >> sft)), a[1] >> sft, a[2] if sft == 0 else 0)
            if t in (BinaryType.ADDITION, BinaryType.SUBTRACTION):
                # adding a value whose low bits are zero leaves the other operand's low bits
                for x, y in ((a, b), (b, a)) if t == BinaryType.ADDITION else ((a, b),):
                    z = y[0]
                    p_ = 0
                    while p_ < 256 and (z >> p_) & 1:
                        p_ += 1
                    low = (1 << p_) - 1
                    if p_:
                        return (x[0] & low, x[1] & low, x[2] & low)
                return U
            return U
        return U

    def _ref_path(self, fi, ref):
        """Access path of a storage reference: [(base, key or field name)], base a state variable."""
        out, cur, seen = [], ref, set()
        while isinstance(cur, ReferenceVariable) and cur.name not in seen:
            seen.add(cur.name)
            base, k = fi.refinfo.get(cur.name, (cur.points_to, None))
            fld = fi.fieldinfo.get(cur.name)
            out.append(fld if fld else ("k:" + str(getattr(k, "name", k))))
            cur = base
        if isinstance(cur, StateVariable):
            return (cur.name, tuple(reversed(out)))
        return None

    def write_kind(self, fi, w):
        """('append', None) | ('once', lane) | ('mask', bits) | None for one storage write."""
        key = id(w)
        if key in self._wk_memo:
            return self._wk_memo[key]
        res = self._write_kind(fi, w)
        self._wk_memo[key] = res
        return res

    def _write_kind(self, fi, w):
        op = w[5]
        lv = getattr(op, "lvalue", None)
        # an array push: the length incremented by one, then the element at the old length
        if isinstance(lv, ReferenceVariable):
            ldef = [d for d in fi.defs.get(lv.name, []) if isinstance(d, Length)]
            if ldef:
                arr = ldef[0].value
                rv = op.rvalue if isinstance(op, Assignment) else None
                ok = False
                for d in fi.defs.get(getattr(rv, "name", None), []):
                    if isinstance(d, Binary) and d.type == BinaryType.ADDITION:
                        c = [x for x in (d.variable_left, d.variable_right) if isinstance(x, Constant)]
                        if c and self.const_value(c[0]) == 1:
                            ok = True
                return ("append", None) if ok else None
            base, k = fi.refinfo.get(lv.name, (None, None))
            if isinstance(base, StateVariable) and k is not None:
                idx = next((d for d in fi.defs.get(lv.name, []) if isinstance(d, Index)), None)
                if self._is_old_length(fi, k, base, idx):
                    return ("append", None)
        path = self._ref_path(fi, lv) if isinstance(lv, ReferenceVariable) else None
        if isinstance(lv, ReferenceVariable) and path is not None:
            lane = self._once_lane(fi, w[4], path)
            if lane:
                return ("once", lane)
        if isinstance(op, Delete):
            return ("mask", self.ALLB | self.LENB)
        if isinstance(lv, StateVariable) and not re.fullmatch(r"(u?int\d*|bool|address|bytes\d+)", str(lv.type)):
            return ("mask", self.ALLB | self.LENB)
        is_old = self._old_pred(fi, w, path)
        if is_old is None:
            return None
        roots = self._value_roots(op)
        if len(roots) != 1:
            return None
        raw = isinstance(op, SolidityCall)
        k0, k1, keep = (self._bv_op(fi, roots[0], is_old, 0, frozenset()) if isinstance(roots[0], Binary)
                        else self._bv(fi, roots[0], is_old))
        # a raw slot at a variable's own slot (not one derived by hashing it) may hold an array's
        # length
        return ("mask", (self.ALLB & ~keep) | (self.LENB if raw and self._raw_base_slot(fi, op) else 0))

    def _raw_base_slot(self, fi, op):
        for ctx in self.joint(fi, [op.arguments[0]]):
            for a in ctx[0]:
                if a[0] != "derived" and a[0] not in ("off", "val"):
                    return True
        return False

    def _is_old_length(self, fi, k, arr, at_op=None):
        name = getattr(k, "name", None)
        for _ in range(6):
            d = self._reaching_def(fi, name, at_op.node, at_op) if at_op is not None else None
            if d is None:
                ds = fi.defs.get(name, [])
                if len(ds) != 1:
                    return False
                d = ds[0]
            at_op = d
            if isinstance(d, Length):
                return getattr(d.value, "name", None) == arr.name
            if isinstance(d, (Assignment, TypeConversion)):
                name = getattr(d.rvalue if isinstance(d, Assignment) else d.variable, "name", None)
                continue
            return False
        return False

    def _old_pred(self, fi, w, path):
        op = w[5]
        lv = getattr(op, "lvalue", None)
        if isinstance(lv, StateVariable):
            return lambda v: isinstance(v, StateVariable) and v is lv
        if path is not None:
            same = [w2 for w2 in fi.writes if isinstance(getattr(w2[5], "lvalue", None), ReferenceVariable)
                    and self._ref_path(fi, w2[5].lvalue) == path]
            if len({id(w2[5]) for w2 in same}) > 1:
                return None

            def old(v, path=path):
                if isinstance(v, (Index, Member)):
                    v = v.lvalue
                return isinstance(v, ReferenceVariable) and self._ref_path(fi, v) == path
            return old
        if isinstance(op, SolidityCall) and op.function.name.startswith("sstore"):
            slot = op.arguments[0]

            def old(v, slot=slot):
                ds = [v] if isinstance(v, SolidityCall) else fi.defs.get(getattr(v, "name", None), [])
                return any(isinstance(d, SolidityCall) and d.function.name.startswith("sload")
                           and getattr(d.arguments[0], "name", 1) == getattr(slot, "name", 2) for d in ds)
            return old
        return None

    def _once_lane(self, fi, node, path):
        """Lane of the written element an exit requires to be zero before the write, or 0."""
        lanes = 0
        for (g, v, op, kind) in fi.conds:
            if kind != "branch" or g.type != NodeType.IF:
                continue
            t, f = self._if_sons(g)
            for exit_son, cont_son, exit_when in ((t, f, True), (f, t, False)):
                if exit_son is None or cont_son is None or not self._exits_unwritten(fi, exit_son):
                    continue
                if cont_son not in node.dominators:
                    continue
                cond = op.value
                d = self._reaching_def(fi, getattr(cond, "name", None), g)
                if not isinstance(d, Binary) or d.type not in (BinaryType.NOT_EQUAL, BinaryType.EQUAL):
                    continue
                if (d.type == BinaryType.NOT_EQUAL) != exit_when:
                    continue
                for x, z in ((d.variable_left, d.variable_right), (d.variable_right, d.variable_left)):
                    if isinstance(z, Constant) and self.const_value(z) == 0:
                        m = self._lane_of(fi, x, path, 0, d.node)
                        if m:
                            lanes |= m
        return lanes

    def _ancestors(self, node):
        memo = self._anc_memo.get(node)
        if memo is None:
            memo, stack = set(), list(node.fathers)
            while stack:
                n = stack.pop()
                if n not in memo:
                    memo.add(n)
                    stack.extend(n.fathers)
            self._anc_memo[node] = memo
        return memo

    def _reaching_def(self, fi, name, at, before=None):
        """The one definition of local `name` that can reach node `at` (before op `before` when
        it is in that node), or None."""
        anc = self._ancestors(at)
        order = {id(o): i for i, o in enumerate(at.irs)}
        lim = order.get(id(before), len(at.irs)) if before is not None else len(at.irs)
        ds = [d for d in fi.defs.get(name, []) if getattr(d, "node", None) in anc
              or (getattr(d, "node", None) is at and order.get(id(d), lim) < lim)]
        if len(ds) != 1 or (getattr(ds[0], "node", None) in anc and at in self._ancestors(at)):
            return None
        return ds[0]

    def _exits_unwritten(self, fi, start):
        """Every path from start reverts or returns without a storage write or a call."""
        wnodes = {w[4] for w in fi.writes}
        seen, stack = set(), [start]
        while stack:
            n = stack.pop()
            if n in seen:
                continue
            seen.add(n)
            if len(seen) > 60 or n in wnodes:
                return False
            if self._aborts(n):
                continue
            for op in n.irs:
                if isinstance(op, (InternalCall, HighLevelCall, LowLevelCall, LibraryCall, Send, Transfer,
                                   InternalDynamicCall)):
                    return False
            if n.type == NodeType.RETURN:
                continue
            if not n.sons:
                return False
            stack.extend(n.sons)
        return True

    def _lane_of(self, fi, x, path, depth=0, at=None):
        """Mask of the element bits x reads when x derives by field operations from a read of the
        element at `path`."""
        name = getattr(x, "name", None)
        if depth > 8 or not name:
            return 0
        d = self._reaching_def(fi, name, at)
        if d is None:
            return 0
        at = d.node
        if isinstance(d, Index) and self._ref_path(fi, d.lvalue) == path:
            return self.ALLB
        if isinstance(d, Assignment):
            return self._lane_of(fi, d.rvalue, path, depth + 1, at)
        if isinstance(d, TypeConversion):
            m = re.fullmatch(r"uint(\d*)", str(d.type))
            inner = self._lane_of(fi, d.variable, path, depth + 1, at)
            return inner & ((1 << int(m[1] or 256)) - 1) if m and inner else 0
        if isinstance(d, Binary) and d.type == BinaryType.AND:
            for a, c in ((d.variable_left, d.variable_right), (d.variable_right, d.variable_left)):
                if isinstance(c, Constant):
                    return self._lane_of(fi, a, path, depth + 1, at) & (self.const_value(c) or 0)
        if isinstance(d, Binary) and d.type == BinaryType.RIGHT_SHIFT and isinstance(d.variable_right, Constant):
            # x >> s is zero exactly when the bits of x from s up are zero
            sft = self.const_value(d.variable_right) or 0
            return self._lane_of(fi, d.variable_left, path, depth + 1, at) & ~((1 << sft) - 1)
        return 0

    def _fields_of(self, fid, prefix):
        """Field value names `<param>.<field>` a function holds for a memory parameter."""
        idx = self._field_index
        if idx is None:
            idx = defaultdict(list)
            for key in self.V:
                if key[0] == "L" and "." in str(key[2]) and not str(key[2]).endswith("#all"):
                    idx[key[1]].append(key[2])
            self._field_index = idx
        return [k for k in idx.get(fid, ()) if k.startswith(prefix)]

    def _slice_conds(self, fi, x, lval_site):
        """Conditions a slice follows from value x: all of them when x carries no word or carries
        it only through conditions (a branch-chosen constant); otherwise the conditions that
        carry no word (a word-carrying condition is a decision of its own)."""
        cd_ = fi.cdeps.get(x, set())
        if not cd_:
            return cd_
        T = self.tainted
        if not T.get(x) or x not in self.data_tainted or (self._data_reach is not None and x not in self._data_reach):
            return cd_
        return {c for c in cd_ if not T.get(c)}

    def _slice_graph(self):
        """Backward edges for identity slices: every data edge of the forward graph (locals,
        memory, storage reads, call arguments and opaque bindings, callee returns through data
        summaries), and for a value that carries no word the conditions it is defined under.
        Storage, read nodes, block and caller values and the parameters of player entries are
        the leaves."""
        self._src_vids = {s_["vid"] for s_ in self.source_list}
        self._data_reach = None
        saved = dict(self.mode)
        # the key-selection graph: data edges, plus the conditions of a value with two or more
        # definitions (they choose between key expressions); a guard on whether an access runs
        # is not key selection
        self.mode["local_ctrl"] = "keysel"
        self._summaries()
        self.bwd_key = self._build_bwd(key=True)
        # the data graph: data edges only (no condition), for the word-mixing mark
        self.mode["local_ctrl"] = False
        self._summaries()
        self.bwd_data = self._build_bwd(key="data")
        # values the word reaches through field-sensitive data edges (from a seed or a word-tainted
        # storage read): a value tainted only through a whole-struct merge carries the word only
        # through conditions, so its slice takes every condition
        seeds = set(self._seeds) | {x for x in self.data_tainted if self.Vk[x][0] in ("S", "RS")}
        rev = defaultdict(list)
        for dst, srcs in self.bwd_data.items():
            for x in srcs:
                rev[x].append(dst)
        reach, stack = set(seeds), list(seeds)
        while stack:
            x = stack.pop()
            for y in rev.get(x, ()):
                if y not in reach:
                    reach.add(y)
                    stack.append(y)
        self._data_reach = reach
        self.mode["local_ctrl"] = True if self.slice_ctrl in ("all", "returns") else "slice"
        self._summaries()
        self.mode.update(saved)
        self.bwd = self._build_bwd(key=False)
        self._leafbits = {}
        self._leaf_of = []
        self._reach_memo = {}
        self._reach_memo_key = {}
        self._reach_memo_data = {}

    def _multi_def(self, fi, x):
        """A value with two or more definitions (or a function with two or more returns), or a
        local some use of which can see no definition (declared without a value, then set under a
        condition, or `++n` on one: the implicit zero is a definition too, which a branch picks)."""
        k = self.Vk[x]
        if k[1] != fi.fid:
            return False
        if k[0] == "R":
            return len(fi.returns_ops) > 1
        if k[0] != "L":
            return False
        name = k[2]
        n = len(fi.defs.get(name, []))
        if n > 1 or (n == 1 and self._uncovered_use(fi, name)):
            return True
        # a field or element of a memory struct or array (`Ctx memory c; if (flag) c.k = 1;
        # arr[c.k]`): written under a condition, read where the write may not have run
        if name.startswith("REF_"):
            var = next((getattr(op, "lvalue", None) for op in fi.defs.get(name, [])
                        if not isinstance(op, (Member, Index, Length))), None)
            if var is not None:
                root, f = self._ref_root(fi, var)
                if self._mem_root(root):
                    return self._uncovered_field_use(fi, root, f)
            return False
        if "." in name and not name.startswith(("TMP_", "TUPLE_")) and not name.endswith(("#all", "#start")):
            rn, f = name.split(".", 1)
            root = next((v for v in list(fi.f.parameters) + list(getattr(fi.f, "local_variables", []) or [])
                         if v.name == rn), None)
            if root is not None and self._mem_root(root):
                return self._uncovered_field_use(fi, root, f)
        return False

    def _uncovered_field_use(self, fi, root, f):
        """A read of root.f (f None: any element) is reachable from the entry without a write of it
        or of the root as a whole on the way. A memory parameter's fields come from the caller; an
        array element is never covered (another element's write covers nothing)."""
        if root.name in fi.params:
            return False
        if f is None:
            return True
        memo = self.__dict__.setdefault("_uncovf_memo", {})
        key = (fi.fid, root.name, f)
        if key in memo:
            return memo[key]
        mf = self._mem_fields(fi)
        refs = {r.name for (_n, r) in mf.get((root.name, f), {}).get("reads", [])}
        defs = {id(op) for (_n, op) in mf.get((root.name, f), {}).get("defs", [])} | \
            {id(op) for (_n, op) in mf.get((root.name, "*"), {}).get("defs", [])}
        res = False
        entry = fi.f.entry_point
        seen, st = set(), [entry] if entry is not None else []
        while st and not res:
            y = st.pop()
            if y in seen:
                continue
            seen.add(y)
            stop = False
            for op in y.irs:
                # (the Member or Index that names the field is no use of it)
                naming = isinstance(op, (Member, Index)) and getattr(getattr(op, "lvalue", None), "name", None) in refs
                if id(op) in defs and not isinstance(op, (Member, Index)):
                    if any(getattr(r, "name", None) in refs for r in (getattr(op, "read", None) or [])):
                        res = True          # `c.k = c.k + 1` reads before it writes
                    stop = True
                    break
                if not naming and any(getattr(r, "name", None) in refs for r in (getattr(op, "read", None) or [])):
                    res = True
                    break
            if res or stop:
                continue
            st.extend(y.sons)
        memo[key] = res
        return res

    def _uncovered_use(self, fi, name):
        """Some use of the named local is reachable from the function's entry without passing a
        definition of it (a use and a definition in one operation, `n = n + 1`, counts: the use
        reads the value before)."""
        if not name or name.startswith(("TMP_", "REF_", "TUPLE_")) or name in fi.params:
            return False
        memo = self.__dict__.setdefault("_uncov_memo", {})
        key = (fi.fid, name)
        if key in memo:
            return memo[key]
        defnodes = {getattr(d, "node", None) for d in fi.defs.get(name, [])}
        res = False
        entry = fi.f.entry_point
        seen, st = set(), [entry] if entry is not None else []
        while st and not res:
            y = st.pop()
            if y in seen:
                continue
            seen.add(y)
            for op in y.irs:
                if any(getattr(r, "name", None) == name for r in (getattr(op, "read", None) or [])):
                    res = True              # read before any definition on this path
                    break
                if getattr(getattr(op, "lvalue", None), "name", None) == name:
                    break                   # defined here: later reads see it
            if res or y in defnodes:
                continue
            st.extend(y.sons)
        memo[key] = res
        return res

    def _build_bwd(self, key):
        """Backward slice edges; `key` builds the key-selection graph."""
        T = self.tainted
        bwd = defaultdict(set)
        # the miner's dispatch conditions (candidates for chunk conditions): which identity edges
        # into them are control edges only (a value defined, or a call made, under the condition)
        # and which are data uses, so a chunk condition is cut as control and kept as data
        miner = {fi.fid for fi in self.flist if fi.decl.split("(")[0] == "GameMiner._mineFlip"} if not key else set()
        K = {v for fid in miner for vs in self.flist[fid].cond_of.values() for v in vs}
        if not key:
            adm = self._admission_conds()
            miner |= {fid for fid, _v in adm}
            K |= {v for _fid, v in adm}
        ctl_pairs, dat_pairs, spurious = set(), set(), set()
        for fi in self.flist:
            mf = fi.fid in miner
            for dst, srcs in fi.deps.items():
                for x in srcs:
                    if x is not None and x != dst:
                        bwd[dst].add(x)
                        if mf and x in K:
                            dat_pairs.add((dst, x))
            if key is True:
                for x, cs_ in getattr(fi, "fcdeps", {}).items():
                    nm_ = self.Vk[x][2]
                    # a field: where a read may not have passed the write; an array: always (a
                    # write of one element covers no other)
                    if self._multi_def(fi, x) if "." in nm_ else nm_ not in fi.params:
                        bwd[x] |= cs_
            for x, cs_ in fi.cdeps.items():
                if key == "data":
                    continue
                if key:
                    if self._multi_def(fi, x):
                        bwd[x] |= cs_
                    continue
                add_ = cs_ if self.slice_ctrl == "all" else self._slice_conds(fi, x, self._lval_site)
                bwd[x] |= add_
                if mf:
                    ctl_pairs |= {(x, c) for c in add_ & K}
            for cs in fi.calls:
                for pos, lv in list(enumerate(cs.lvals)) + [(("out", i), o) for i, o in cs.outs]:
                    D = set()
                    srcs = self._site_srcs(cs, pos, D)
                    bwd[lv] |= {y for y in srcs | D if y is not None}
                    if mf:
                        dat_pairs |= {(lv, y) for y in (srcs | D) & K}
                cv = self._ctrl_vids(fi, cs.node) if self.slice_ctrl != "untainted" and not key else set()
                for (gi, i, var) in cs.bindings:
                    pv = self._param_vids(gi)[i]
                    if cv and T.get(pv):
                        # a parameter that carries the word only through the conditions its call
                        # runs under takes those conditions into the slice
                        add_ = cv if pv not in self.data_tainted else {c for c in cv if not T.get(c)}
                        bwd[pv] |= add_
                        if mf:
                            ctl_pairs |= {(pv, c) for c in add_ & K}
                    if var is None:
                        for a in cs.args:
                            bwd[pv] |= a
                            if mf:
                                dat_pairs |= {(pv, y) for y in set(a) & K}
                        continue
                    x = self.val(cs.fi, var)
                    if x is None:
                        continue
                    bwd[pv].add(cs.fi.whole.get(x, x))
                    if mf and cs.fi.whole.get(x, x) in K:
                        dat_pairs.add((pv, cs.fi.whole.get(x, x)))
                    if cs.kind in ("internal", "library"):
                        p_ = gi.f.parameters[i]
                        if getattr(p_, "location", None) == "memory" and not str(p_.type).startswith(
                                ("uint", "int", "bool", "address", "bytes32")):
                            field_only = (gi.fid, i) in self._field_forwarding()
                            pall = self.V.get(("L", gi.fid, p_.name + "#all"))
                            if field_only:
                                pass                    # fields are bound one by one (_field_params)
                            else:
                                bwd[x].add(pv)
                                pfw_ = self._param_field_writes(gi, i)
                                if not key and (pfw_ == {} or any(j == i for j, _o in cs.outs)):
                                    # the callee never writes the argument, or its writes come back
                                    # through this site's out summary (also when they are not known
                                    # field by field: the summary follows the callee's memory): the
                                    # edge only merges every other caller's argument into this one
                                    spurious.add((x, pv))
                                # a field the callee writes through the reference is the caller's field
                                if pall is not None:
                                    bwd[pv].add(pall)
                            cname = getattr(var, "name", None)
                            if cname:
                                pre = p_.name + "."
                                for fname_ in self._fields_of(gi.fid, pre):
                                    cfv = self.V.get(("L", cs.fi.fid, cname + "." + fname_[len(pre):]))
                                    if cfv is not None:
                                        bwd[cfv].add(self.V[("L", gi.fid, fname_)])
                for (gi, i, efi, var) in cs.xbindings:
                    x = self.val(efi, var)
                    if x is not None:
                        bwd[self._param_vids(gi)[i]].add(efi.whole.get(x, x))
                        if mf and efi.whole.get(x, x) in K:
                            dat_pairs.add((self._param_vids(gi)[i], efi.whole.get(x, x)))
        if not key:
            # control-only edges into the miner's conditions and the meter admission checks (raw
            # calldata, memory aliases and struct fields add data edges only between frames,
            # buffers and references, never into a condition value)
            self._chunk_ctl_pairs = ctl_pairs - dat_pairs
            self._spurious_back = spurious
        names = {fi.fid: f"{k}.{fi.f.full_name}" for k, fi, c in self.entry_list if c == "PLAYER"}
        for fid, ename in names.items():
            fi = self.flist[fid]
            for i, pv in enumerate(self._param_vids(fi)):
                bwd[pv].add(self.vid(("CD", ename, fi.params[i])))
        self._rawcd_edges(bwd, names)
        self._value_edges(bwd)
        self._alias_edges(bwd)
        self._field_params(bwd)
        return bwd

    def _value_edges(self, bwd):
        """msg.value per call frame: an internal, library or delegatecall callee's is its caller's;
        an outside or low-level callee's is the value the call sends (none: zero); an entry's own
        is the leaf SV:msg.value of that entry (one per entry function)."""
        entries = {fi.fid for _k, fi, _c in self.entry_list}
        callers = defaultdict(list)
        for f_, lst in self._callers_of().items():
            callers[f_] += [(cs, cs) for cs in lst]
        for fi in self.flist:
            for cs in fi.calls:
                for inner in self.helper_sites.get(id(cs), ()):
                    for g in self.ctx_callees.get((id(inner), id(cs)), ()):
                        # a dispatch helper's call: the frame calling the helper is the caller
                        callers[g.fid].append((inner, cs))
        # (a worklist: a caller frame's value first created here is bound too)
        todo_, done_ = [k for k in list(self.V) if k[0] == "VAL"], set()
        while todo_:
            k = todo_.pop()
            if k in done_:
                continue
            done_.add(k)
            fid = k[1]
            v = self.V[k]
            # every frame also keeps the value of any transaction (the whole-program leaf the
            # decisions read, where a module entered through forwarded calldata has no resolved
            # caller); only the crank's write facts drop it for the frame-bound values
            bwd[v].add(self.vid(("SV", "msg.value")))
            if fid in entries:
                bwd[v].add(self.vid(("SV", "msg.value", fid)))
            for cs, outer in callers.get(fid, ()):
                if cs.kind in ("internal", "library", "yul-delegatecall") or (
                        cs.kind == "low" and str(getattr(cs.op, "function_name", "")) == "delegatecall"):
                    bwd[v].add(self.vid(("VAL", outer.fi.fid)))
                    todo_.append(("VAL", outer.fi.fid))
                else:
                    bwd[v] |= {x for x in cs.value_vid if x is not None}

    def _rawcd_edges(self, bwd, player_entries):
        """Raw calldata reads (calldataload, calldatacopy, msg.data's length or a slice of it) see
        the whole calldata of their call frame: an internal callee's frame is its caller's, a
        function reached by an outside, low-level or assembly call sees that call's payload (which
        carries the caller's own raw calldata when it is msg.data or copied from it), and a player
        entry's frame is a leaf `CALLDATA:<entry>##raw`."""
        callers = self._callers_of()
        todo = [k[1] for k in list(self.V) if k[0] == "L" and k[2] == "#rawcd"]
        done = set()
        while todo:
            fid = todo.pop()
            if fid in done:
                continue
            done.add(fid)
            rc = self.vid(("L", fid, "#rawcd"))
            if fid in player_entries:
                bwd[rc].add(self.vid(("CD", player_entries[fid], "#raw")))
            for cs in self.int_sites.get(fid, ()):
                bwd[rc].add(self._rawcd(cs.fi))
                todo.append(cs.fi.fid)
            for cs in callers.get(fid, ()):
                if cs.kind in ("internal", "library"):
                    continue
                for a in cs.args:
                    bwd[rc] |= {x for x in a if x is not None}

    @staticmethod
    def _is_ref_type(t):
        """An array, bytes, string or struct type (copied by reference in memory)."""
        tn = type(t).__name__
        if tn == "ArrayType":
            return True
        if tn == "ElementaryType":
            return str(t) in ("bytes", "string")
        return tn == "UserDefinedType" and type(getattr(t, "type", None)).__name__.startswith("Structure")

    @staticmethod
    def _is_mem_ref(v):
        """A memory variable of a reference type (array, bytes, string, struct)."""
        if getattr(v, "location", None) != "memory":
            return False
        t = getattr(v, "type", None)
        tn = type(t).__name__
        if tn == "ArrayType":
            return True
        if tn == "ElementaryType":
            return str(t) in ("bytes", "string")
        return tn == "UserDefinedType" and type(getattr(t, "type", None)).__name__.startswith("Structure")

    def _ref_root(self, fi, r):
        """(root local, field nearest the root or None) of a reference chain."""
        cur, field, seen = r, None, set()
        while isinstance(cur, ReferenceVariable) and cur.name not in seen:
            seen.add(cur.name)
            base, _key = fi.refinfo.get(cur.name, (cur.points_to, None))
            field = fi.fieldinfo.get(cur.name, field)
            cur = base
        return cur, field

    def _alias_edges(self, bwd):
        """Memory references copied out of a struct field or an array element (`a = s.f`,
        `a = arr[i]`, `a = s`), or passed by reference into a call (`_fill(s.f)`), alias it: the
        field (or the whole local, for an element or a whole copy) takes the copy's value with
        every write made through it, and every read of that field sees it."""
        for fi in self.flist:
            targets = []
            for n in fi.nodes:
                for op in n.irs:
                    srcs = []
                    if isinstance(op, Assignment) and isinstance(op.lvalue, LocalVariable) \
                            and self._is_mem_ref(op.lvalue) and self._is_ref_type(getattr(op.rvalue, "type", None)):
                        srcs.append((op.rvalue, self.val(fi, op.lvalue)))
                    elif isinstance(op, (InternalCall, LibraryCall)):
                        for a_ in op.arguments:
                            if isinstance(a_, ReferenceVariable) and self._is_ref_type(getattr(a_, "type", None)):
                                srcs.append((a_, self.val(fi, a_)))
                    for r, av in srcs:
                        if av is None:
                            continue
                        if isinstance(r, ReferenceVariable):
                            root, field = self._ref_root(fi, r)
                        elif isinstance(r, LocalVariable) and self._is_mem_ref(r):
                            root, field = r, None
                        else:
                            continue
                        if not isinstance(root, LocalVariable) or getattr(root, "location", None) != "memory":
                            continue
                        targets.append((root, field, av))
            if not targets:
                continue
            reads = defaultdict(list)
            for node, op in fi.member_ops:
                b = getattr(op.variable_left, "name", None)
                rv = self.val(fi, op.lvalue)
                if b and rv is not None:
                    reads[(b, str(op.variable_right))].append(rv)
            for root, field, av in targets:
                rx = self.val(fi, root)
                if rx is None:
                    continue
                whole = self.V.get(("L", fi.fid, root.name + "#all"), rx)
                if field:
                    t = self.vid(("L", fi.fid, f"{root.name}.{field}"))
                    bwd[t].add(av)
                    for rv in reads.get((root.name, field), ()):
                        bwd[rv].add(t)
                    bwd[whole].add(t)
                else:
                    bwd[whole].add(av)
                    if whole != rx:
                        bwd[rx].add(av)

    def _field_params(self, bwd):
        """Memory struct parameters handled field by field in the slice. A parameter qualifies when
        every use of it is a member access or a plain argument to an internal or library call
        whose parameter qualifies too, every call of its function is such an internal call with a
        local variable as the argument, and it is never assigned or written whole; then each field
        is its own value:
        - a field read in the callee takes the callee's field, which takes at each call site the
          caller's field, and a field the callee writes flows back to the caller's field;
        - a caller's own struct (not itself a qualifying parameter) adds its start value (every
          definition of the struct as a whole, taken before this binding) to each field; the
          caller's field reads take the start value and their own field; the caller's whole uses
          also take every field a callee writes.
        Any other parameter keeps the whole struct."""
        q = self._field_forwarding()
        # the caller structs that are not qualifying parameters themselves
        own = {}
        for (fid, i), info in q.items():
            for cs, var in info["sites"]:
                cfid = cs.fi.fid
                j = next((k for k, p_ in enumerate(cs.fi.f.parameters) if p_ is var), None)
                if j is not None and (cfid, j) in q:
                    continue
                xv = self.val(cs.fi, var)
                if xv is None:
                    continue
                o = own.setdefault((cfid, var.name), {"fi": cs.fi, "xv": xv, "written": set(), "start": None})
                o["written"] |= {f for f in info["written"]}
        for o in own.values():
            st = self.vid(("L", o["fi"].fid, f"{self.Vk[o['xv']][2]}#start"))
            bwd[st] = set(bwd.get(o["xv"], ())) - {st}
            o["start"] = st
        for (fid, i), info in q.items():
            fi = self.flist[fid]
            pname = fi.f.parameters[i].name
            pv = self._param_vids(fi)[i]
            for f in info["fields"]:
                fv = self.vid(("L", fid, f"{pname}.{f}"))
                for ref in info["reads"].get(f, ()):
                    if pv in bwd.get(ref, ()):
                        bwd[ref].discard(pv)
                    bwd[ref].add(fv)
                for cs, var in info["sites"]:
                    cfid = cs.fi.fid
                    cfv = self.vid(("L", cfid, f"{var.name}.{f}"))
                    bwd[fv].add(cfv)
                    if f in info.get("written", ()):
                        bwd[cfv].add(fv)        # a field the callee writes is the caller's field
                    # (a field it only reads comes back unchanged: the edge would merge every
                    # other caller's field into this one)
                    o = own.get((cfid, var.name))
                    if o is not None:
                        bwd[cfv].add(o["start"])
        for (cfid, name), o in own.items():
            cfi = o["fi"]
            xv, st = o["xv"], o["start"]
            for node, op in cfi.member_ops:
                if getattr(op.variable_left, "name", None) != name:
                    continue
                ref = self.val(cfi, op.lvalue)
                if ref is None:
                    continue
                if xv in bwd.get(ref, ()):
                    bwd[ref].discard(xv)
                    bwd[ref].add(st)
                bwd[ref].add(self.vid(("L", cfid, f"{name}.{op.variable_right}")))
            whole = self.V.get(("L", cfid, name + "#all"), xv)
            for f in o["written"]:
                bwd[whole].add(self.vid(("L", cfid, f"{name}.{f}")))

    def _field_forwarding(self):
        """{(fid, parameter index): {"fields", "reads": {field: [member read value ids]},
        "sites": [(call site, caller variable)]}} for the qualifying struct parameters."""
        if self._ffw is not None:
            return self._ffw
        callers = self._callers_of()
        cand = {}
        for fi in self.flist:
            for i, p_ in enumerate(getattr(fi.f, "parameters", [])):
                t = getattr(p_, "type", None)
                st = getattr(t, "type", None)
                if getattr(p_, "location", None) == "memory" and type(st).__name__.startswith("Structure"):
                    elems = getattr(st, "elems_ordered", None) or list(getattr(st, "elems", {}).values())
                    cand[(fi.fid, i)] = {"var": p_, "fields": [e.name for e in elems], "reads": defaultdict(list),
                                         "fwd": [], "sites": []}
        bad = {}
        # bound some other way: a calldata leaf, an encoded forward, or an unknown argument
        for fi in self.flist:
            for cs in fi.calls:
                for (gi, i, var) in cs.bindings:
                    if var is None:
                        bad.setdefault((gi.fid, i), 'unknown argument')
                for xb in cs.xbindings:
                    bad.setdefault((xb[0].fid, xb[1]), 'encoded forward')
        for (fid, i), info in cand.items():
            fi = self.flist[fid]
            p_ = info["var"]
            sites = callers.get(fid, [])
            if not sites or getattr(fi.f, "visibility", None) not in ("internal", "private") \
                    or any(f is None for f, _w in fi.elemdefs.get(p_.name, [])):
                bad.setdefault((fid, i), "no call site, visible, or whole write")
                continue
            for cs in sites:
                args = list(getattr(cs.op, "arguments", []))
                if cs.kind not in ("internal", "library") or i >= len(args) or not isinstance(args[i], LocalVariable):
                    bad.setdefault((fid, i), f"call site {cs.kind} {type(args[i]).__name__ if i < len(args) else ''}")
                    break
                info["sites"].append((cs, args[i]))
            for n in fi.nodes:
                for op in n.irs:
                    if getattr(op, "lvalue", None) is p_:
                        bad.setdefault((fid, i), f"assigned: {op}")
                    for r in (getattr(op, "read", None) or []):
                        if r is not p_:
                            continue
                        if isinstance(op, Member) and op.variable_left is p_:
                            x = self.val(fi, op.lvalue)
                            if x is not None:
                                info["reads"][str(op.variable_right)].append(x)
                        elif isinstance(op, (InternalCall, LibraryCall)):
                            cs = self._call_of_op(fi, op)
                            ks = [k for k, a_ in enumerate(op.arguments) if a_ is p_]
                            if cs is None or not cs.callees or not ks:
                                bad.setdefault((fid, i), f"unresolved forward: {op}")
                            else:
                                for g in cs.callees:
                                    g = g[0] if isinstance(g, tuple) else g
                                    for k in ks:
                                        info["fwd"].append((g.fid, k))
                        else:
                            bad.setdefault((fid, i), f"use: {type(op).__name__} {op}")
        changed = True
        while changed:
            changed = False
            for key, info in cand.items():
                if key not in bad and any(t not in cand or t in bad for t in info["fwd"]):
                    t = next(t for t in info["fwd"] if t not in cand or t in bad)
                    bad[key] = f"forwards to {self.flist[t[0]].f.canonical_name}#{t[1]}"
                    changed = True
        # fields written by the function or by the qualifying parameters it forwards to
        for (fid, i), info in cand.items():
            info["written"] = {fld for fld, _op in self.flist[fid].elemdefs.get(info["var"].name, []) if fld}
        changed = True
        while changed:
            changed = False
            for key, info in cand.items():
                for t in info["fwd"]:
                    if t in cand and not cand[t]["written"] <= info["written"]:
                        info["written"] |= cand[t]["written"]
                        changed = True
        self._ffw = {k: v for k, v in cand.items() if k not in bad}
        self._ffw_why = bad
        return self._ffw

    def _is_leaf(self, x):
        return self.Vk[x][0] in ("S", "SV", "RS", "CD") or x in self._src_vids

    def _slice_bits(self, start, key=False):
        """Bitset of leaves backward-reachable from value start (SCC-condensed, memoised); with
        `key`, over the key-selection graph; with key="data", over the data graph."""
        memo = self._reach_memo_data if key == "data" else (self._reach_memo_key if key else self._reach_memo)
        if start in memo:
            return memo[start]
        bwd = self.bwd_data if key == "data" else (self.bwd_key if key else self.bwd)
        leafbits, leaf_of = self._leafbits, self._leaf_of

        def lbit(x):
            b = leafbits.get(x)
            if b is None:
                b = leafbits[x] = 1 << len(leaf_of)
                leaf_of.append(x)
            return b

        index, low, onstack, st, counter = {}, {}, set(), [], [0]
        work = [(start, iter(()) if self._is_leaf(start) else iter(bwd.get(start, ())))]
        index[start] = low[start] = 0
        counter[0] = 1
        st.append(start)
        onstack.add(start)
        acc = {start: lbit(start) if self._is_leaf(start) else 0}
        while work:
            v, it = work[-1]
            advanced = False
            for w in it:
                if w in memo:
                    acc[v] |= memo[w]
                    continue
                if w not in index:
                    index[w] = low[w] = counter[0]
                    counter[0] += 1
                    st.append(w)
                    onstack.add(w)
                    acc[w] = lbit(w) if self._is_leaf(w) else 0
                    work.append((w, iter(()) if self._is_leaf(w) else iter(bwd.get(w, ()))))
                    advanced = True
                    break
                if w in onstack:
                    low[v] = min(low[v], index[w])
            if advanced:
                continue
            work.pop()
            if work:
                u = work[-1][0]
                low[u] = min(low[u], low[v])
            if low[v] == index[v]:
                comp, bits = [], 0
                while True:
                    w = st.pop()
                    onstack.discard(w)
                    comp.append(w)
                    bits |= acc[w]
                    if w == v:
                        break
                for w in comp:
                    memo[w] = bits
            if work:
                u = work[-1][0]
                if v in memo:
                    acc[u] |= memo[v]
        return memo[start]

    def _decode(self, bits):
        out = set()
        i = 0
        while bits:
            if bits & 1:
                out.add(self._leaf_of[i])
            bits >>= 1
            i += 1
        return out

    def mixed_inputs(self, d):
        """Leaves mixed into a word-derived value on the decision's data path: walking back from
        the operands over data edges through word or stored-selection values, every leaf that a
        data edge brings into such a value (directly or through values without the word). A
        new mixing of an input the decision already lists (gas or the caller into a draw) changes
        this set."""
        T = self.tainted
        bwd = self.bwd_data
        bits = 0
        # (a frame's msg.value stands for a leaf: its value of the transaction, or what the caller
        # sent; _value_edges)
        own = [x for x in d["operands"] if self._is_leaf(x) or self.Vk[x][0] == "VAL"]
        stack = [x for x in d["operands"] if x not in own]
        seen = set(stack)
        for x in own:
            bits |= self._slice_bits(x, key="data")
        while stack:
            y = stack.pop()
            if T.get(y) not in ("W", "S"):
                continue
            for z in bwd.get(y, ()):
                if self._is_leaf(z) or T.get(z) not in ("W", "S"):
                    bits |= self._slice_bits(z, key="data")
                elif z not in seen:
                    seen.add(z)
                    stack.append(z)
        return self._decode(bits)

    def data_inputs(self, d):
        """Leaves in the key-selection graph's slice of all the decision's operands: what reaches
        the decision as data (or by choosing between definitions), not only through a condition
        on whether it runs."""
        bits = 0
        for x in d["operands"]:
            bits |= self._slice_bits(x, key=True)
        return self._decode(bits)

    def key_inputs(self, d):
        """Leaves that choose the decision's selector operand (an index key, a raw slot, a call
        target, a store key): its data slice, and the conditions that pick between two or more
        definitions of a value on the way. A condition that only decides whether the access runs
        (a guard, an early return, a loop bound) does not choose the key; when that "whether"
        decides a protected outcome (paying a selected winner or not) it is a decision with rows of
        its own, which this check does not settle."""
        bits = 0
        for x in d.get("keyops", ()):
            bits |= self._slice_bits(x, key=True)
        return self._decode(bits)

    def identity_inputs(self, d):
        """Leaves (storage, read nodes, block and caller values, player calldata) backward-reachable
        from the decision's operands."""
        bits = 0
        for x in d["operands"]:
            bits |= self._slice_bits(x)
        out = set()
        i = 0
        while bits:
            if bits & 1:
                out.add(self._leaf_of[i])
            bits >>= 1
            i += 1
        return out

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
                return min(B(fi, l, depth, seen), max(0, 256 - int(r.value)))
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
                if kind in ("try", "split"):
                    continue
                cvar = op.value if isinstance(op, Condition) else (op.arguments[0] if op.arguments else None)
                if cvar is None:
                    continue
                if self._is_presence(fi, cvar, small, 0):
                    out.add((fi.fid, id(node)))
        return out

    def _is_presence(self, fi, cvar, small, depth):
        if depth > 6:
            return False
        if self._bits(fi, cvar) >= 64 and self._entropy_only(fi, cvar):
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
                    if cr in small and self._bits(fi, l) >= 64 and self._entropy_only(fi, l):
                        continue
                    if cl in small and self._bits(fi, r) >= 64 and self._entropy_only(fi, r):
                        continue
                    return False
                if d.type in (BinaryType.ANDAND, BinaryType.OROR):
                    # every operand must itself be a presence test
                    for side in (d.variable_left, d.variable_right):
                        if not self._is_presence(fi, side, small, depth + 1):
                            return False
                    continue
            return False
        return bool(fi.defs.get(getattr(cvar, "name", None)))

    def _entropy_only(self, fi, v, depth=0, seen=None):
        """v is computed from recorded words (entropy storage, a seed, a hash) and constants
        only: no other live value enters it."""
        if v is None or isinstance(v, Constant):
            return False
        if isinstance(v, StateVariable):
            x = self.val(fi, v)
            return x is not None and x in (self.entropy_vars or ())
        x = self.val(fi, v)
        if x is None:
            return False
        if x in self._seed_vids:
            return True
        name = getattr(v, "name", None) or self._unnamed(fi, v)
        seen = seen or frozenset()
        if depth > 25 or (fi.fid, name) in seen:
            return False
        seen = seen | {(fi.fid, name)}
        defs = fi.defs.get(name, [])
        if not defs:
            if name not in fi.params:
                return False
            binds = self.param_binds.get((fi.fid, fi.params.index(name)), ())
            if not binds:
                return False
            return all(var is not None and self._entropy_only(cfi, var, depth + 1, seen)
                       for cfi, var in binds if not (var is not None and isinstance(var, Constant)))
        C = lambda z: isinstance(z, Constant) or (isinstance(z, StateVariable) and z.is_constant)
        for d in defs:
            if isinstance(d, Assignment):
                ok = C(d.rvalue) or self._entropy_only(fi, d.rvalue, depth + 1, seen)
            elif isinstance(d, TypeConversion):
                ok = self._entropy_only(fi, d.variable, depth + 1, seen)
            elif isinstance(d, Binary):
                l, r = d.variable_left, d.variable_right
                ok = (C(r) and self._entropy_only(fi, l, depth + 1, seen)) or \
                     (C(l) and self._entropy_only(fi, r, depth + 1, seen))
            elif isinstance(d, (Index, Member)):
                b = d.variable_left
                bx = self.val(fi, b) if isinstance(b, StateVariable) else None
                ok = bx is not None and bx in (self.entropy_vars or ())
            elif isinstance(d, (InternalCall, LibraryCall)) and isinstance(d.function, Function):
                g = self.finfo.get(id(d.function))
                vals = [rv for rop in (g.returns_ops if g else []) for rv in rop.values if not C(rv)]
                ok = bool(vals) and all(self._entropy_only(g, rv, depth + 1, seen) for rv in vals)
            elif isinstance(d, SolidityCall) and d.function.name.startswith(("keccak256", "sha256")):
                ok = True
            else:
                ok = False
            if not ok:
                return False
        return True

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
                        if cb in small and self._bits(fi, a) >= 64 and self._entropy_only(fi, a):
                            x, y = self.val(fi, a), self.val(fi, op.lvalue)
                            if x is not None and y is not None:
                                cut.add((x, y))
        return cut

    # -- guard evaluation ---------------------------------------------------------------------
    # A guard is an `if` with an exiting branch (a revert, or a return with no write or call) or a
    # `require`. Its condition is evaluated three-valued (True, False, None = unknown) under one
    # assumption about a protocol latch (the daily lock, the game-over latch). The guard
    # establishes a fact when the assumption alone forces the exiting branch: "exits whenever
    # the lock is set" gives LOCK_OFF after it, "exits whenever the lock is clear" gives LOCK_ON.
    # View helpers are inlined (feasible paths only), external getters through their resolved
    # callees; packed fields read with Solidity shifts and masks are tracked bit by bit;
    # assembly, storage reads other than the assumed latch, and loops evaluate to unknown, so
    # an unrecognised form never establishes a fact.

    LATCHES = {"LOCK": ("GAME", "rngLockedFlag"), "GO": ("GAME", "gameOver"),
               "SESSION": ("GAME", "rngFlagsAndNudges", 14), "DRAINED": ("GAME", "rngFlagsAndNudges", 8)}

    def _latch_assumptions(self):
        # IDLE: no daily lock and no open request session (only the True case says anything)
        return [(k, v) for k in self.LATCHES for v in (True, False)] + [("IDLE", True)]

    def _ev_lit(self, e):
        from slither.core.expressions import Literal
        v = e.value
        if str(v) in ("true", "false"):
            return str(v) == "true"
        if getattr(e, "subdenomination", None):
            return None
        try:
            return int(str(v).replace("_", ""), 0)
        except (TypeError, ValueError):
            return None

    def _ev_defs(self, f):
        """local name -> [defining expressions] (declarations with an initial value and plain
        assignments); any other update (compound assignment, ++, assembly) makes it None."""
        memo = self._evdefs_memo.get(id(f))
        if memo is not None:
            return memo
        from slither.core.expressions import AssignmentOperation, AssignmentOperationType, Identifier, UnaryOperation
        out = defaultdict(list)
        bad = set()
        for n in f.nodes:
            if n.type == NodeType.VARIABLE and n.variable_declaration is not None:
                v = n.variable_declaration
                if n.expression is not None and isinstance(n.expression, AssignmentOperation):
                    out[v.name].append(n.expression.expression_right)
                elif v.expression is not None:
                    out[v.name].append(v.expression)
                else:
                    out[v.name].append(None)
            if n.type == NodeType.ASSEMBLY:
                bad.add("#asm")
            e = n.expression
            stack = [e] if e is not None else []
            walked = set()
            while stack:
                x = stack.pop()
                if id(x) in walked or len(walked) > 400:
                    continue
                walked.add(id(x))
                if isinstance(x, AssignmentOperation):
                    left = x.expression_left
                    if isinstance(left, Identifier) and isinstance(left.value, LocalVariable) and n.type != NodeType.VARIABLE:
                        if x.type == AssignmentOperationType.ASSIGN:
                            out[left.value.name].append(x.expression_right)
                        else:
                            bad.add(left.value.name)
                    stack.append(x.expression_right)
                elif isinstance(x, UnaryOperation):
                    if isinstance(x.expression, Identifier) and str(x.type) not in ("UnaryOperationType.BANG", "!"):
                        if isinstance(x.expression.value, LocalVariable) and x.type.name not in ("BANG", "TILD", "MINUS_PRE", "PLUS_PRE"):
                            bad.add(x.expression.value.name)
                    stack.append(x.expression)
                else:
                    from slither.core.expressions.expression import Expression as _Ex
                    for attr in ("expression_left", "expression_right", "expression", "called"):
                        y = getattr(x, attr, None)
                        if isinstance(y, _Ex):
                            stack.append(y)
                    for y in getattr(x, "arguments", None) or []:
                        if isinstance(y, _Ex):
                            stack.append(y)
                    for y in getattr(x, "expressions", None) or []:
                        if isinstance(y, _Ex):
                            stack.append(y)
        for b in bad:
            out[b] = None
        self._evdefs_memo[id(f)] = out
        return out

    def _ev_callees(self, fi, node, name):
        """Resolved callees of the call named `name` made at `node` of fi."""
        out = []
        for cs in fi.calls:
            if cs.node is not node:
                continue
            fn = getattr(cs.op, "function", None)
            fname = getattr(fn, "name", None) or str(getattr(cs.op, "function_name", ""))
            if fname == name:
                out.extend(cs.callees)
        return out

    def ev(self, fi, node, e, assume, env=None, depth=0):
        """Value of expression e (in function fi at node) under assumption (latch, value)."""
        from slither.core.expressions import (BinaryOperation, BinaryOperationType, CallExpression,
                                              ConditionalExpression, Identifier, Literal, MemberAccess,
                                              TupleExpression, TypeConversion as TC, UnaryOperation,
                                              ElementaryTypeNameExpression)
        if e is None or depth > 24:
            return None
        self._ev_budget -= 1
        if self._ev_budget < 0:
            return None
        if isinstance(e, Literal):
            return self._ev_lit(e)
        if isinstance(e, TupleExpression):
            xs = [x for x in e.expressions if x is not None]
            return self.ev(fi, node, xs[0], assume, env, depth) if len(xs) == 1 else None
        if isinstance(e, Identifier):
            v = e.value
            if isinstance(v, StateVariable):
                if v.is_constant:
                    return self.const_value(v)
                dom = fi.domain
                if assume[0] == "IDLE" and assume[1] and dom == "GAME":
                    if v.name == "rngLockedFlag":
                        return False
                    if v.name == "rngFlagsAndNudges":
                        return _Bits(1 << 14, 0).norm()
                lat = self.LATCHES.get(assume[0])
                if lat and dom == lat[0] and v.name == lat[1] and assume[1] is not None:
                    if len(lat) == 3:
                        return _Bits(1 << lat[2], (1 << lat[2]) if assume[1] else 0).norm()
                    return bool(assume[1])
                return None
            if isinstance(v, LocalVariable):
                if env is not None and v.name in env:
                    return env[v.name]
                defs = self._ev_defs(fi.f).get(v.name)
                if defs and len(defs) == 1 and defs[0] is not None and "#asm" not in self._ev_defs(fi.f):
                    mk = (fi.fid, v.name, assume)
                    if mk not in self._evloc_memo:
                        self._evloc_memo[mk] = None
                        r = self.ev(fi, node, defs[0], assume, None, depth + 1)
                        if self._ev_budget < 0:
                            del self._evloc_memo[mk]
                            return None
                        self._evloc_memo[mk] = r
                    return self._evloc_memo[mk]
                return None
            return None
        if isinstance(e, UnaryOperation):
            x = self.ev(fi, node, e.expression, assume, env, depth)
            if e.type.name == "BANG":
                return None if x is None else (not x)
            if e.type.name == "TILD" and isinstance(x, int) and not isinstance(x, bool):
                return (~x) & ((1 << 256) - 1)
            return None
        if isinstance(e, ConditionalExpression):
            c = self.ev(fi, node, e.if_expression, assume, env, depth)
            a = self.ev(fi, node, e.then_expression, assume, env, depth)
            b = self.ev(fi, node, e.else_expression, assume, env, depth)
            if c is True:
                return a
            if c is False:
                return b
            return a if a == b else None
        if isinstance(e, BinaryOperation):
            t = e.type
            if t in (BinaryOperationType.ANDAND, BinaryOperationType.OROR):
                a = self.ev(fi, node, e.expression_left, assume, env, depth)
                b = self.ev(fi, node, e.expression_right, assume, env, depth)
                if t == BinaryOperationType.ANDAND:
                    if a is False or b is False:
                        return False
                    return True if (a is True and b is True) else None
                if a is True or b is True:
                    return True
                return False if (a is False and b is False) else None
            a = self.ev(fi, node, e.expression_left, assume, env, depth)
            b = self.ev(fi, node, e.expression_right, assume, env, depth)
            return _Bits.binop(t.name, a, b)
        if isinstance(e, TC):
            x = self.ev(fi, node, e.expression, assume, env, depth)
            return _Bits.cast(str(e.type), x)
        if isinstance(e, MemberAccess):
            inner = e.expression
            if isinstance(inner, CallExpression) and str(inner.called) == "type" and e.member_name in ("max", "min"):
                w = self._width(str(inner.arguments[0])) if inner.arguments else 0
                if w and str(inner.arguments[0]).startswith("uint"):
                    return (1 << w) - 1 if e.member_name == "max" else 0
            return None
        if isinstance(e, CallExpression):
            called = e.called
            if isinstance(called, ElementaryTypeNameExpression):
                x = self.ev(fi, node, e.arguments[0], assume, env, depth) if e.arguments else None
                return _Bits.cast(str(called.type), x)
            args = [self.ev(fi, node, a, assume, env, depth) for a in e.arguments]
            if isinstance(called, Identifier) and isinstance(called.value, Function) \
                    and not isinstance(called.value, SolidityFunction):
                g = called.value
                gi = None
                # the implementation this call site resolved to (the inherited copy in fi's contract)
                for cs in fi.calls:
                    if cs.node is node and cs.kind in ("internal", "library") and cs.static_callees \
                            and cs.static_callees[0].f.name == g.name \
                            and len(cs.static_callees[0].f.parameters) == len(e.arguments):
                        gi = cs.static_callees[0]
                        break
                if gi is None:
                    gi = self.finfo.get(id(g))
                if gi is None:
                    return None
                return self.ev_return(gi, assume, tuple(args), depth + 1)
            if isinstance(called, MemberAccess):
                name = called.member_name
                gis = self._ev_callees(fi, node, name)
                if not gis:
                    # an outside contract's getter of a latch variable reads the latch
                    lat = self.LATCHES.get(assume[0])
                    gets = [x for cs in fi.calls if cs.node is node for x in cs.getters]
                    if lat and len(lat) == 2 and assume[1] is not None and gets and \
                            all(self.Vk[x][1] == lat[0] and self.Vk[x][2] == lat[1] for x in gets):
                        return bool(assume[1])
                    return None
                vals = set()
                for gi in gis:
                    if not (gi.f.view or gi.f.pure):
                        return None
                    r = self.ev_return(gi, assume, tuple(args), depth + 1)
                    if r is None:
                        return None
                    vals.add(r if not isinstance(r, _Bits) else (r.mask, r.val))
                return next(iter(vals)) if len(vals) == 1 and not isinstance(next(iter(vals)), tuple) else None
            return None
        return None

    def ev_return(self, gi, assume, args, depth):
        """Value every feasible normal return of a view or pure function gives under the assumption
        (None when the paths disagree, a loop or assembly is met, or the function writes state)."""
        f = gi.f
        if not (f.view or f.pure) or depth > 24:
            return None
        key = (gi.fid, assume, tuple(a if not isinstance(a, _Bits) else (a.mask, a.val) for a in args))
        if key in self._evret_memo:
            return self._evret_memo[key]
        self._evret_memo[key] = None
        if not hasattr(gi, "defs"):
            self._walk_now(gi)
        if not hasattr(gi, "ctrl"):
            pass
        env0 = {}
        for i, p in enumerate(f.parameters):
            if p.name:
                env0[p.name] = args[i] if i < len(args) else None
        rets = []
        named = [r.name for r in f.returns]
        entry = f.entry_point
        stack = [(entry, dict(env0))] if entry is not None else []
        steps = 0
        unknown = False
        while stack and not unknown:
            n, env = stack.pop()
            steps += 1
            if steps > 600:
                unknown = True
                break
            if n.type in (NodeType.IFLOOP, NodeType.STARTLOOP, NodeType.ASSEMBLY):
                unknown = True
                break
            if n.type == NodeType.THROW or self._aborts(n):
                continue
            if n.type == NodeType.VARIABLE and n.variable_declaration is not None:
                v = n.variable_declaration
                from slither.core.expressions import AssignmentOperation
                rhs = n.expression.expression_right if isinstance(n.expression, AssignmentOperation) else v.expression
                env[v.name] = self.ev(gi, n, rhs, assume, env, depth + 1) if rhs is not None else 0
            elif n.type == NodeType.EXPRESSION and n.expression is not None:
                from slither.core.expressions import AssignmentOperation, AssignmentOperationType, Identifier, CallExpression
                x = n.expression
                if isinstance(x, AssignmentOperation):
                    left = x.expression_left
                    if isinstance(left, Identifier) and isinstance(left.value, LocalVariable):
                        env[left.value.name] = (self.ev(gi, n, x.expression_right, assume, env, depth + 1)
                                                if x.type == AssignmentOperationType.ASSIGN else None)
                elif isinstance(x, CallExpression) and str(x.called).startswith(("require", "assert")):
                    c = self.ev(gi, n, x.arguments[0], assume, env, depth + 1) if x.arguments else None
                    if c is False:
                        continue
            if n.type == NodeType.RETURN:
                from slither.core.expressions import TupleExpression
                x = n.expression
                if isinstance(x, TupleExpression) and len([y for y in x.expressions if y is not None]) != 1:
                    unknown = True
                    break
                rets.append(self.ev(gi, n, x, assume, env, depth + 1) if x is not None else
                            (env.get(named[0]) if len(named) == 1 else None))
                continue
            if n.type == NodeType.IF:
                c = self.ev(gi, n, n.expression, assume, env, depth + 1)
                t, fl = self._if_sons(n)
                if c is not False and t is not None:
                    stack.append((t, dict(env)))
                if c is not True and fl is not None:
                    stack.append((fl, dict(env)))
                continue
            if not n.sons:
                rets.append(env.get(named[0]) if len(named) == 1 else None)
                continue
            for s in n.sons:
                stack.append((s, env if len(n.sons) == 1 else dict(env)))
        res = None
        if not unknown and rets:
            norm = {r if not isinstance(r, _Bits) else (r.mask, r.val) for r in rets}
            if len(norm) == 1 and None not in norm:
                res = rets[0]
        if self._ev_budget < 0:
            del self._evret_memo[key]       # cut short by the budget: not a result
        else:
            self._evret_memo[key] = res
        return res

    def _stage_call(self, fi, node, e, depth=0):
        """True when e is a call returning the read-consumer stage (`_rngConsumerStage`, directly
        or through a getter whose single return is such a call)."""
        from slither.core.expressions import CallExpression, Identifier, MemberAccess, TupleExpression
        if isinstance(e, TupleExpression) and len(e.expressions) == 1:
            e = e.expressions[0]
        if not isinstance(e, CallExpression) or depth > 6:
            return False
        called = e.called
        gis = []
        if isinstance(called, Identifier) and isinstance(called.value, Function):
            if called.value.name == "_rngConsumerStage":
                return True
            gi = self.finfo.get(id(called.value))
            gis = [gi] if gi is not None else []
        elif isinstance(called, MemberAccess):
            gis = self._ev_callees(fi, node, called.member_name)
        if not gis:
            return False
        for gi in gis:
            rets = [n for n in gi.f.nodes if n.type == NodeType.RETURN]
            if gi.f.name == "_rngConsumerStage":
                continue
            if len(rets) != 1 or not self._stage_call(gi, rets[0], rets[0].expression, depth + 1):
                return False
        return True

    def guard_facts(self, fi):
        """[(region son, facts)]: facts that hold at every node the son dominates. An `if`
        gives facts to each branch (an assumption under which the condition takes the other
        branch is excluded there), a `require` to its continuation."""
        memo = self._gfacts_memo.get(fi.fid)
        if memo is not None:
            return memo
        from slither.core.expressions import BinaryOperation, BinaryOperationType, CallExpression
        out = []
        for (node, v, op, kind) in fi.conds:
            if kind in ("try", "split"):
                continue
            if kind == "branch":
                if node.type != NodeType.IF:
                    continue
                cond = node.expression
                # a branch's facts hold in the region its son dominates when the son is entered
                # only from this condition (an aborting branch never rejoins)
                branches = [(son, t) for son, t in zip(self._if_sons(node), (True, False))
                            if son is not None and [f for f in son.fathers if not self._aborts(f)] == [node]]
            else:
                e = node.expression
                if not isinstance(e, CallExpression) or not e.arguments:
                    continue
                cond = e.arguments[0]
                branches = [(None, True)]          # the require's own continuation
            vals = {}
            for lat, val in self._latch_assumptions():
                self._ev_budget = 4000
                c = self.ev(fi, node, cond, (lat, val))
                vals[(lat, val)] = None if self._ev_budget < 0 else c
            stage = None
            if isinstance(cond, BinaryOperation) and cond.type in (BinaryOperationType.EQUAL, BinaryOperationType.NOT_EQUAL):
                for a, b in ((cond.expression_left, cond.expression_right), (cond.expression_right, cond.expression_left)):
                    self._ev_budget = 2000
                    k = self.ev(fi, node, b, ("LOCK", None))
                    if isinstance(k, int) and not isinstance(k, bool) and self._stage_call(fi, node, a):
                        stage = (k, cond.type == BinaryOperationType.EQUAL)
            for son, taken in branches:
                facts = set()
                for (lat, val), c in vals.items():
                    if c is not None and isinstance(c, bool) and c != taken:
                        facts.add(f"{lat}_{'OFF' if val else 'ON'}")
                if stage is not None and stage[1] == taken:
                    facts.add(f"STAGE_{stage[0]}")
                if facts:
                    out.append((son if son is not None else node, son is None, frozenset(facts)))
        self._gfacts_memo[fi.fid] = out
        return out

    def node_facts(self, fi, node):
        k = (fi.fid, id(node))
        memo = self._nfacts_memo.get(k)
        if memo is not None:
            return memo
        acc = set()
        doms = node.dominators
        for son, strict, fs in self.guard_facts(fi):
            if son in doms and not (strict and son is node):
                acc |= fs
        self._nfacts_memo[k] = frozenset(acc)
        return self._nfacts_memo[k]

    def base_facts(self, fi):
        """Facts every node of fi has from the guards of its modifiers."""
        memo = self._bfacts_memo.get(fi.fid)
        if memo is not None:
            return memo
        acc = set()
        for m in getattr(fi.f, "modifiers", []) or []:
            mi = self.fi_of(m, fi.contract)
            if not hasattr(mi, "defs"):
                self._walk_now(mi)
            if not hasattr(mi, "ctrl"):
                self._control_dependence(mi)
            for ph in [n for n in mi.nodes if n.type == NodeType.PLACEHOLDER]:
                acc |= self.node_facts(mi, ph)
        self._bfacts_memo[fi.fid] = frozenset(acc)
        return self._bfacts_memo[fi.fid]

    # -- coordinator requests and seals --------------------------------------------------------
    def request_sites(self):
        """(fi, node) of every coordinator request (a call whose source names the coordinator's
        requestRandomWords)."""
        out = []
        for fi in self.flist:
            if fi.fid not in self.reach:
                continue
            for n in fi.nodes:
                if n.expression is not None and "requestRandomWords" in str(n.expression) \
                        and any(cs.node is n for cs in fi.calls):
                    out.append((fi, n))
        return out

    def _int_closure_names(self, gi, memo):
        if gi.fid in memo:
            return memo[gi.fid]
        memo[gi.fid] = {gi.f.name}
        acc = {gi.f.name}
        for cs in gi.calls:
            if cs.kind in ("internal", "library"):
                for g in cs.static_callees:
                    acc |= self._int_closure_names(g, memo)
        memo[gi.fid] = acc
        return acc

    def requests(self):
        """{request function: {"sealed_by": functions called at nodes that dominate every step
        towards the coordinator request, "facts": guard facts at those steps}} for every externally
        callable function that reaches a coordinator request through internal calls."""
        sites = self.request_sites()
        direct = defaultdict(list)
        for fi, n in sites:
            direct[fi.fid].append(n)
        reach = set(direct)
        changed = True
        while changed:
            changed = False
            for fi in self.flist:
                if fi.fid in reach:
                    continue
                for cs in fi.calls:
                    if cs.kind in ("internal", "library") and any(g.fid in reach for g in cs.static_callees):
                        reach.add(fi.fid)
                        changed = True
                        break
        self.req_reach = reach
        cmemo, smemo = {}, {}

        def dom_calls(fi, n):
            out = set()
            for cs in fi.calls:
                m = cs.node
                if m is not n and m in n.dominators and cs.kind in ("internal", "library"):
                    for g in cs.static_callees:
                        out |= self._int_closure_names(g, cmemo)
            return out

        def after_calls(fi, n):
            out = set()
            for cs in fi.calls:
                m = cs.node
                if m is not n and n in m.dominators and cs.kind in ("internal", "library"):
                    for g in cs.static_callees:
                        out |= self._int_closure_names(g, cmemo)
            return out

        tmemo = {}

        def in_tx(fi):
            """Functions called before or after every step towards the request, in its transaction."""
            if fi.fid in tmemo:
                return tmemo[fi.fid]
            tmemo[fi.fid] = set()
            lead = [(n, None) for n in direct.get(fi.fid, [])]
            for cs in fi.calls:
                if cs.kind in ("internal", "library"):
                    for g in cs.static_callees:
                        if g.fid in reach:
                            lead.append((cs.node, g))
            res = None
            for n, g in lead:
                s_ = dom_calls(fi, n) | after_calls(fi, n) | (in_tx(g) if g is not None else set())
                res = s_ if res is None else res & s_
            tmemo[fi.fid] = res or set()
            return tmemo[fi.fid]

        def sealed(fi):
            if fi.fid in smemo:
                return smemo[fi.fid]
            smemo[fi.fid] = (set(), set())
            lead = [(n, None) for n in direct.get(fi.fid, [])]
            for cs in fi.calls:
                if cs.kind in ("internal", "library"):
                    for g in cs.static_callees:
                        if g.fid in reach:
                            lead.append((cs.node, g))
            res, facts = None, None
            for n, g in lead:
                s = dom_calls(fi, n)
                fx = set(self.node_facts(fi, n))
                if g is not None:
                    s2, f2 = sealed(g)
                    s, fx = s | s2, fx | f2
                res = s if res is None else res & s
                facts = fx if facts is None else facts & fx
            smemo[fi.fid] = (res or set(), facts or set())
            return smemo[fi.fid]

        out = {}
        for fid in sorted(reach):
            fi = self.flist[fid]
            if fi.f.visibility not in ("external", "public") or fid not in self.reach:
                continue
            s, fx = sealed(fi)
            out[fi.decl] = {"sealed_by": sorted(s), "sealed_in_tx": sorted(in_tx(fi) | s),
                            "facts": sorted(fx | self.base_facts(fi))}
        self.req_top = {fid for fid in reach if self.flist[fid].f.visibility in ("external", "public")}
        return out

    # -- windows and writer facts ----------------------------------------------------------------
    CRANK_ENTRIES = ("GAME.mineRun(uint32)", "GAME.minerAction()", "SDGNRS.gameAdvance(uint32)")

    def _crank_fids(self):
        names = {f"{k}.{fi.f.full_name}": fi for k, fi, c in self.entry_list}
        out = {names[n].fid for n in self.CRANK_ENTRIES if n in names}
        # the miner body every crank entry runs
        out |= {fi.fid for fi in self.flist if fi.f.name == "_mineFlip"}
        return out

    def _roots(self):
        """Entries a window starts from: every entry except those only another deployed protocol
        contract may call (those run inside that contract's calls); the coordinator callback
        starts the CALLBACK window."""
        cb = {s["entry"] for s in self.source_list}
        out = []
        for key, fi, cls in self.entry_list:
            name = f"{key}.{fi.f.full_name}"
            terms = cls.split("+") if cls not in ("PLAYER", "NO-EFFECT") else []
            if terms and all(t.startswith("CONTRACT:") and t[9:] in self.key2c for t in terms):
                continue
            out.append((fi, frozenset({"CALLBACK"}) if name in cb else frozenset()))
        return out

    def contexts(self):
        """fid -> set of fact sets (frozensets) under which the function can run."""
        if getattr(self, "_ctx", None) is not None:
            return self._ctx
        ctx = defaultdict(set)
        seen = set()
        stack = []
        for fi, f0 in self._roots():
            st = (fi.fid, fi.f.solidity_signature, None, f0 | self.base_facts(fi))
            if st not in seen:
                seen.add(st)
                stack.append(st)
        while stack:
            fid, sig, hs, facts = stack.pop()
            ctx[fid].add(facts)
            g_fi = self.flist[fid]
            for cs in g_fi.calls:
                here = None
                for g, s2, h2 in self.callees_in_ctx(cs, sig, hs):
                    if here is None:
                        here = facts | self.node_facts(g_fi, cs.node)
                    add = here | self.base_facts(g)
                    if g.fid in self.req_top:
                        add = add | {"REQUEST"}
                    st = (g.fid, s2, h2, frozenset(add))
                    if st not in seen:
                        seen.add(st)
                        stack.append(st)
        self._ctx = ctx
        return ctx

    def windows(self, d):
        """Fact sets under which decision d's program points run."""
        ctx = self.contexts()
        out = set()
        for fid, node in d["sites"]:
            fi = self.flist[fid]
            nf = self.node_facts(fi, node) | self.base_facts(fi)
            cs_ = ctx.get(fid) or {frozenset({"UNROOTED"})}
            for c in cs_:
                out.add(frozenset(c | nf))
        return out

    def _call_args(self, cs, g):
        """{parameter index: (function holding the argument, IR variable)} for callee g at cs."""
        out = {}
        if cs.kind in ("internal", "library"):
            for i, a in enumerate(cs.op.arguments):
                out[i] = (cs.fi, a)
            return out
        for (g2, i, var) in cs.bindings:
            if g2 is g and var is not None:
                out[i] = (cs.fi, var)
        for (g2, i, efi, var) in cs.xbindings:
            if g2 is g:
                out[i] = (efi, var)
        return out

    def _side_params(self):
        """fid -> symbolic labels of its parameters that its buffer writes, or the side parameters
        of its callees, depend on."""
        if getattr(self, "_sp", None) is not None:
            return self._sp
        sp = defaultdict(set)
        for fi in self.flist:
            for w in fi.writes:
                info = self._winfo.get(id(w))
                if info is None or not (info["targets"] & self.side_tracked):
                    continue
                for l in self.write_labels(fi, w):
                    sy = self._sym(l)
                    if sy and sy[1] and sy[2] == fi.fid:
                        sp[fi.fid].add(f"P{sy[1]}:{sy[2]}:{sy[3]}")
        changed = True
        while changed:
            changed = False
            for fi in self.flist:
                for cs in fi.calls:
                    for g in cs.callees:
                        need = sp.get(g.fid)
                        if not need:
                            continue
                        args = self._call_args(cs, g)
                        for l in list(need):
                            i = int(l.split(":")[2])
                            if i not in args:
                                continue
                            cfi, var = args[i]
                            if cfi is not fi:
                                continue
                            for l2 in self._labels_of(cfi, var, l.startswith("Pp:")):
                                sy = self._sym(l2)
                                if sy and sy[1] and sy[2] == fi.fid:
                                    c2 = f"P{sy[1]}:{sy[2]}:{sy[3]}"
                                    if c2 not in sp[fi.fid]:
                                        sp[fi.fid].add(c2)
                                        changed = True
        self._sp = sp
        return sp

    def _env_labels(self, labels, fi, env):
        """Resolve symbolic labels through env {core: labels}, the rest through every caller."""
        out = set()
        for l in labels:
            sy = self._sym(l)
            if not sy or not sy[1]:
                out.add(l)
                continue
            core = f"P{sy[1]}:{sy[2]}:{sy[3]}"
            if env and core in env:
                out |= {(sy[0] + a if sy[0] and a != "?" else a) for a in env[core]}
            else:
                out |= self.expand_labels({l})
        return out

    def writer_facts(self, fi, limit=400000):
        """For entry fi: ({storage value written: facts common to every write of it},
        {storage values written without entering the crank},
        {storage value: side labels of every write}, complete)."""
        crank = self._crank_fids_memo
        sp = self._side_params()
        out, nocrank, labels = {}, set(), defaultdict(set)
        kinds = defaultdict(lambda: {"append": False, "once": 0, "mask": 0, "unknown": False})
        start = (fi.fid, fi.f.solidity_signature, None, frozenset(self.base_facts(fi)), fi.fid in crank, frozenset(),
                 frozenset())
        seen = {start}
        stack = [start]
        complete = True
        while stack:
            fid, sig, hs, facts, via, envf, penvf = stack.pop()
            env = dict(envf)
            penv = dict(penvf)
            g_fi = self.flist[fid]
            for w in g_fi.writes:
                info = self._winfo.get(id(w))
                if info is None:
                    continue
                targets = info["targets"]
                if w[0] == "raw" and len(w) > 6 and getattr(w[6], "name", None) in penv:
                    # a write through a storage pointer parameter goes where this call's argument points
                    targets = (targets & penv[w[6].name]) or targets
                here = facts | self.node_facts(g_fi, w[4])
                tracked = targets & self.side_tracked
                lab = self._env_labels(self.write_labels(g_fi, w), g_fi, env) if tracked else None
                wk = self.write_kind(g_fi, w)
                for t in targets:
                    out[t] = here if t not in out else (out[t] & here)
                    if not via:
                        nocrank.add(t)
                    kd = kinds[t]
                    if wk is None:
                        kd["unknown"] = True
                    elif wk[0] == "append":
                        kd["append"] = True
                    elif wk[0] == "once":
                        kd["once"] |= wk[1]
                    else:
                        kd["mask"] |= wk[1]
                    if lab is not None and t in tracked:
                        labels[t] |= lab
            for cs in g_fi.calls:
                here = None
                for g, s2, h2 in self.callees_in_ctx(cs, sig, hs):
                    if here is None:
                        here = facts | self.node_facts(g_fi, cs.node)
                    genv = frozenset()
                    if sp.get(g.fid):
                        args = self._call_args(cs, g)
                        items = []
                        for l in sorted(sp[g.fid]):
                            i = int(l.split(":")[2])
                            if i in args:
                                cfi, var = args[i]
                                got = self._labels_of(cfi, var, l.startswith("Pp:"))
                                got = self._env_labels(got, cfi, env) if cfi is g_fi else self.expand_labels(got)
                            else:
                                got = {"?"}
                            items.append((l, frozenset(got)))
                        genv = frozenset(items)
                    pg = {}
                    if cs.kind in ("internal", "library"):
                        for i, prm in enumerate(g.f.parameters):
                            if getattr(prm, "location", None) != "storage" or i >= len(cs.op.arguments):
                                continue
                            a = cs.op.arguments[i]
                            if isinstance(a, StateVariable) and not (a.is_constant or a.is_immutable) \
                                    and g_fi.domain is not None:
                                pg[prm.name] = frozenset({self.svid(g_fi.domain, a)})
                            elif getattr(a, "name", None) in penv:
                                pg[prm.name] = penv[a.name]
                    st = (g.fid, s2, h2, frozenset(here | self.base_facts(g)), via or g.fid in crank, genv,
                          frozenset(pg.items()))
                    if st not in seen:
                        if len(seen) >= limit:
                            complete = False
                            continue
                        seen.add(st)
                        stack.append(st)
        self._last_write_kinds = kinds
        return out, nocrank, labels, complete

    # -- buffer sides ----------------------------------------------------------------------------
    # A double-buffered variable is indexed by a key that names its side: the side helpers below,
    # or one bit of a packed storage word (`(packed >> s) & 1`, negated by `^ 1`). Every read and
    # write of such a variable carries the side labels of the key it was reached with; a key of
    # any other provenance is "?".
    SIDE_HELPERS = {"_tqWriteKey", "_tqReadKey", "_tqFarFutureKey", "_foilWriteKey", "_foilReadKey",
                    "_rngWriteBuffer", "_rngReadBuffer", "_writeBuffer", "_readBuffer"}

    def _side_fixpoint(self):
        """Side labels of every local value, as a fixpoint over definitions. A key carries helper
        names, `sv:<variable>` (a plain storage read), `bit<s>:<label>` for `(x >> s) & 1`
        (negated by `^ 1` as `~...`), `lit` or `?`; a storage reference or raw slot carries
        `ptr:<label>` from the key that indexed the state variable (offsets added to a pointer do
        not change its side). A parameter is `P:<fid>:<i>`; a value returned by a callee has the
        callee's parameter labels replaced by the call's argument labels."""
        raw = defaultdict(set)
        edges = defaultdict(list)          # src vid -> [(dst vid, transform)]
        rets = []                          # (dst vid, callee fid, [(ret vid)], [arg vids or None])
        player = self._player_fids

        def C(z):
            return isinstance(z, Constant) or (isinstance(z, StateVariable) and (z.is_constant or z.is_immutable))

        def seed(x, lab):
            if x is not None:
                raw[x].add(lab)

        def vof(fi, src):
            if src is None or C(src) or isinstance(src, StateVariable):
                return None
            return self.val(fi, src)

        def edge(fi, src, x, t="id"):
            if x is None:
                return
            if src is None:
                seed(x, "?")
                return
            if C(src):
                seed(x, "ptr:lit" if t == "toptr" else "lit")
                return
            if isinstance(src, StateVariable):
                seed(x, "ptr:whole" if t == "toptr" else self._tf({"sv:" + src.name}, t).pop())
                return
            y = self.val(fi, src)
            if y is None:
                seed(x, "?")
                return
            edges[y].append((x, t))

        def ret_edge(fi, op, g, x, index=None):
            rvs = []
            for rop in g.returns_ops:
                vals = list(rop.values)
                if index is None:
                    rvs += [self.val(g, rv) if not C(rv) else ("lit",) for rv in vals]
                elif index < len(vals):
                    rv = vals[index]
                    rvs.append(self.val(g, rv) if not C(rv) else ("lit",))
            argv = [vof(fi, a) for a in op.arguments]
            argc = [("lit" if C(a) else ("sv:" + a.name) if isinstance(a, StateVariable) else None)
                    for a in op.arguments]
            rets.append((x, g.fid, rvs, argv, argc))

        for fi in self.flist:
            if fi.fid not in self.reach:
                continue
            val = lambda v: self.val(fi, v)
            for n in fi.nodes:
                for op in n.irs:
                    lv = getattr(op, "lvalue", None)
                    x = val(lv) if lv is not None else None
                    if x is None:
                        continue
                    if isinstance(op, (InternalCall, LibraryCall)) and isinstance(op.function, Function):
                        nm = op.function.name
                        if nm in self.SIDE_HELPERS:
                            seed(x, nm)
                            continue
                        g = self.finfo.get(id(op.function))
                        if g is None or not g.returns_ops:
                            seed(x, "?")
                            continue
                        ret_edge(fi, op, g, x)
                    elif isinstance(op, Unpack):
                        done = False
                        for d in fi.defs.get(getattr(op.tuple, "name", None), []):
                            if isinstance(d, (InternalCall, LibraryCall)) and isinstance(d.function, Function):
                                g = self.finfo.get(id(d.function))
                                if g is not None and g.returns_ops:
                                    ret_edge(fi, d, g, x, op.index)
                                    done = True
                        if not done:
                            seed(x, "?")
                    elif isinstance(op, Assignment):
                        edge(fi, op.rvalue, x)
                        fx = self._mem_field(fi, lv)
                        if fx is not None:
                            edge(fi, op.rvalue, fx)       # a memory struct field written
                    elif isinstance(op, TypeConversion):
                        edge(fi, op.variable, x)
                    elif isinstance(op, Unary):
                        edge(fi, op.rvalue, x)
                    elif isinstance(op, InitArray):
                        for iv in op.init_values:
                            edge(fi, iv, x)
                    elif isinstance(op, Binary):
                        l, r = op.variable_left, op.variable_right
                        bitsrc = self._bit_source(fi, op) if op.type == BinaryType.AND else None
                        if bitsrc is not None:
                            edge(fi, bitsrc[0], x, ("bit", bitsrc[1]))
                        elif op.type == BinaryType.CARET and (C(l) or C(r)) and self.const_value(l if C(l) else r) == 1:
                            edge(fi, r if C(l) else l, x, "neg")
                        elif C(l) and C(r):
                            seed(x, "lit")
                        elif C(l) or C(r):
                            edge(fi, r if C(l) else l, x)
                        else:
                            edge(fi, l, x)
                            edge(fi, r, x)
                    elif isinstance(op, Index):
                        b = op.variable_left
                        if isinstance(b, StateVariable):
                            edge(fi, op.variable_right, x, "toptr")
                        else:
                            edge(fi, b, x)
                    elif isinstance(op, Member):
                        b = op.variable_left
                        if isinstance(b, StateVariable):
                            seed(x, "ptr:whole")
                        elif isinstance(b, Contract) or b is None:
                            seed(x, "?")
                        elif getattr(b, "location", None) == "memory" and getattr(b, "name", None) in fi.elemdefs:
                            edges[self.vid(("L", fi.fid, f"{b.name}.{op.variable_right}"))].append((x, "id"))
                            if any(f is None for f, _ in fi.elemdefs[b.name]):
                                edge(fi, b, x)
                        else:
                            edge(fi, b, x)
                    elif isinstance(op, SolidityCall) and op.function.name.startswith("keccak256") and n in fi.yul_nodes:
                        if len(op.arguments) == 2:
                            # keccak256(key, V.slot) is V[key]; keccak256(p.slot) is p's data area
                            svs = [mv for mv in fi.mem if isinstance(mv, StateVariable) and not mv.is_constant]
                            if svs:
                                keys = [mv for mv in fi.mem if not isinstance(mv, StateVariable) and not C(mv)]
                                for mv in keys:
                                    edge(fi, mv, x, "toptr")
                                if not keys:
                                    seed(x, "ptr:lit" if any(C(mv) for mv in fi.mem) else "ptr:whole")
                            else:
                                for mv in fi.mem:
                                    if not C(mv):
                                        edge(fi, mv, x)
                        else:
                            edge(fi, op.arguments[0], x)
                    else:
                        seed(x, "?")
            for i, pname in enumerate(fi.params):
                # a parameter's side is its caller's argument: symbolic here, substituted at each
                # call site or expanded over every caller
                pv = self.vid(("L", fi.fid, pname))
                seed(pv, f"P:{fi.fid}:{i}")
                if fi.fid in player:
                    seed(pv, "?")
        # return edges: recomputed when the returned value or an argument changes
        deps = defaultdict(list)
        for k, (x, gfid, rvs, argv, argc) in enumerate(rets):
            for y in rvs:
                if isinstance(y, int):
                    deps[y].append(k)
            for y in argv:
                if y is not None:
                    deps[y].append(k)
        norm = self._norm_labels
        pat = re.compile(r"^(.*?)P:(\d+):(\d+)$")

        def eval_ret(k):
            x, gfid, rvs, argv, argc = rets[k]
            out = set()
            for y in rvs:
                ls = {"lit"} if y == ("lit",) else norm(raw.get(y, set())) if y is not None else {"?"}
                for l in ls:
                    m = pat.match(l)
                    if m and int(m[2]) == gfid:
                        i = int(m[3])
                        if i < len(argv) and argv[i] is not None:
                            out |= {m[1] + a for a in norm(raw.get(argv[i], set()))}
                        elif i < len(argc) and argc[i] is not None:
                            out.add(m[1] + argc[i])
                        else:
                            out.add("?")
                    else:
                        out.add(l)
            return out

        work = list(raw) + [y for k in range(len(rets)) for y in ([rets[k][0]])]
        for k in range(len(rets)):
            add = eval_ret(k) - raw[rets[k][0]]
            if add:
                raw[rets[k][0]] |= add
                work.append(rets[k][0])
        while work:
            y = work.pop()
            out = norm(raw[y])
            for x, t in edges.get(y, ()):
                add = self._tf(out, t) - raw[x]
                if add:
                    raw[x] |= add
                    work.append(x)
            for k in deps.get(y, ()):
                x = rets[k][0]
                add = eval_ret(k) - raw[x]
                if add:
                    raw[x] |= add
                    work.append(x)
        self._sides = {k: norm(v) for k, v in raw.items()}
        self._expand_memo = {}

    def _mem_field(self, fi, lv):
        """Value id of `c.f` when lv is a reference to field f of memory struct c."""
        if not isinstance(lv, ReferenceVariable):
            return None
        fld = fi.fieldinfo.get(lv.name)
        base = fi.refinfo.get(lv.name, (None, None))[0]
        if fld and getattr(base, "location", None) == "memory" and getattr(base, "name", None):
            return self.vid(("L", fi.fid, f"{base.name}.{fld}"))
        return None

    @staticmethod
    def _norm_labels(ls):
        ptr = {l for l in ls if l.startswith("ptr:")}
        # beside a pointer label, an unknown label still says the side is not known
        out = (ptr | ({"?"} & set(ls))) if ptr else set(ls)
        return {l if len(l) < 200 else "?" for l in out}

    @staticmethod
    def _tf(ls, t):
        if t == "id":
            return set(ls)
        if t == "neg":
            return {l if l in ("?", "lit") or l.startswith("ptr:") else (l[1:] if l.startswith("~") else "~" + l)
                    for l in ls}
        if t == "toptr":
            return {"ptr:" + l for l in ls if not l.startswith("ptr:")} or {"ptr:?"}
        if isinstance(t, tuple) and t[0] == "bit":
            return {l if l in ("?",) else f"bit{t[1]}:{l}" for l in ls if not l.startswith("ptr:")} or {"?"}
        return set(ls)

    def _bit_source(self, fi, b):
        """(shifted value, shift) when b is `(x >> s) & 1` with a constant s."""
        l, r = b.variable_left, b.variable_right
        for a, c in ((l, r), (r, l)):
            if isinstance(c, Constant) and self.const_value(c) == 1 and not isinstance(a, Constant):
                for d in fi.defs.get(getattr(a, "name", None), []):
                    if isinstance(d, TypeConversion):
                        d = next(iter(fi.defs.get(getattr(d.variable, "name", None), [])), d)
                    if isinstance(d, Binary) and d.type == BinaryType.RIGHT_SHIFT:
                        rv = d.variable_right
                        sft = self.const_value(rv) if isinstance(rv, Constant) or (
                            isinstance(rv, StateVariable) and rv.is_constant) else None
                        if sft is not None:
                            return d.variable_left, sft
        return None

    _SYMRE = re.compile(r"^(.*?)P([kp]?):(\d+):(\d+)$")

    def _sym(self, l):
        """(prefix, kind, fid, index) of a symbolic label, or None."""
        m = self._SYMRE.match(l)
        return (m[1], m[2], int(m[3]), int(m[4])) if m else None

    def _labels_of(self, fi, v, ptr):
        """Side labels of IR value v: key labels, or (ptr=True) the side a reference points into.
        `Pk:<fid>:<i>` / `Pp:<fid>:<i>` (possibly under a `bit`/`~` prefix) stand for the key or
        pointer labels of argument i of function fid."""
        if v is None:
            return {"?"}
        if isinstance(v, Constant) or (isinstance(v, StateVariable) and v.is_constant):
            return {"lit"}
        if isinstance(v, StateVariable):
            return {"whole"} if ptr else {"sv:" + v.name}
        x = self.val(fi, v)
        ls = self._sides.get(x, {"?"}) if x is not None else {"?"}
        out = set()
        for l in ls:
            if ptr:
                if l.startswith("ptr:"):
                    inner = l[4:]
                    sy = self._sym(inner)
                    out.add(f"{sy[0]}Pk:{sy[2]}:{sy[3]}" if sy else inner)
                else:
                    sy = self._sym(l)
                    if sy and not sy[0]:
                        out.add(f"Pp:{sy[2]}:{sy[3]}")
            else:
                if l.startswith("ptr:"):
                    continue
                sy = self._sym(l)
                out.add(f"{sy[0]}Pk:{sy[2]}:{sy[3]}" if sy else l)
        return out or {"?"}

    def _replace_sym(self, l, labels_for):
        """Labels for l with its symbolic core replaced: labels_for(kind, fid, i) -> labels or None
        (None keeps the label)."""
        sy = self._sym(l)
        if not sy or not sy[1]:
            return {l}
        got = labels_for(sy[1], sy[2], sy[3])
        if got is None:
            return {l}
        out = set()
        for a in got:
            if not sy[0]:
                out.add(a)
            elif a in ("?",):
                out.add("?")
            else:
                out.add(sy[0] + a)
        return out

    def expand_labels(self, labels, depth=0, seen=None):
        """Symbolic labels expanded over every caller (the context-free fallback)."""
        seen = seen or frozenset()
        out = set()
        for l in labels:
            sy = self._sym(l)
            if not sy or not sy[1]:
                out.add(l)
                continue
            core = f"P{sy[1]}:{sy[2]}:{sy[3]}"
            m = self._expand_memo.get(core)
            if m is None:
                if core in seen or depth > 20:
                    continue
                fid, i = sy[2], sy[3]
                acc = set()
                binds = self.param_binds.get((fid, i), ())
                if not binds or fid in self._player_fids:
                    acc.add("?")
                for cfi, var in binds:
                    if var is None:
                        acc.add("?")
                    else:
                        acc |= self.expand_labels(self._labels_of(cfi, var, sy[1] == "p"), depth + 1, seen | {core})
                if depth == 0:
                    self._expand_memo[core] = acc
                m = acc
            out |= {(sy[0] + a if sy[0] and a != "?" else a) for a in m}
        return out

    def read_labels(self, fi, x_name, op):
        """Side labels of the read that op performs."""
        if isinstance(op, Index) and isinstance(op.variable_left, StateVariable):
            return self._labels_of(fi, op.variable_right, False)
        if isinstance(op, (Index, Member)):
            if isinstance(op.variable_left, StateVariable):
                return {"whole"}
            return self._labels_of(fi, op.variable_left, True)
        if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in ("sload", "tload"):
            return self._labels_of(fi, op.arguments[0], True)
        return {"whole"}

    def write_labels(self, fi, w):
        op = w[5]
        if w[0] == "var":
            lv = getattr(op, "lvalue", None)
            if isinstance(lv, StateVariable):
                return {"whole"}
            cur, seen = lv, set()
            while isinstance(cur, ReferenceVariable) and cur.name not in seen:
                seen.add(cur.name)
                base, k = fi.refinfo.get(cur.name, (cur.points_to, None))
                if isinstance(base, StateVariable):
                    return self._labels_of(fi, k, False) if k is not None else {"whole"}
                cur = base
            return {"?"}
        origin = w[6] if len(w) > 6 else None
        if origin is not None:
            return self._labels_of(fi, origin, True)
        if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in ("sstore", "tstore"):
            return self._labels_of(fi, op.arguments[0], True)
        return {"?"}

    # -- lock guards --------------------------------------------------------------------------
    _SRC = {}

    def _if_sons(self, node):
        """(true son, false son) of an `if` node. Slither links an empty then-block's condition to
        the else branch first, so its `son_true` is then the else branch: the source after the
        condition decides."""
        sons = list(node.sons)
        t = sons[0] if sons else None
        f = sons[1] if len(sons) > 1 else None
        if f is None:
            return t, f
        sm = node.source_mapping
        path = sm.filename.absolute
        text = self._SRC.get(path)
        if text is None:
            try:
                text = self._SRC[path] = Path(path).read_bytes()     # source offsets are bytes
            except OSError:
                text = self._SRC[path] = b""
        i = sm.start + sm.length
        while i < len(text) and text[i:i + 1] in (b" ", b"\t", b"\r", b"\n", b")"):
            i += 1
        if text[i:i + 1] == b"{":
            j = i + 1
            while j < len(text) and text[j:j + 1] in (b" ", b"\t", b"\r", b"\n"):
                j += 1
            if text[j:j + 1] == b"}":
                return f, t          # empty then-block: the first son is the else branch
        return t, f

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
            if v is None or kind in ("try", "split"):
                continue
            if kind == "branch":
                t, f = self._if_sons(node)
                if not ((t is not None and self._branch_exits(t)) or (f is not None and self._branch_exits(f))):
                    continue
            svs = {y for y in self._local_closure(fi, {v}, 2000) if self.Vk[y][0] == "S"}
            # a condition may read the lock through a call (a view helper)
            for y in self._local_closure(fi, {v}, 2000):
                for cs, pos in self._lval_site.get(y, ()):
                    if cs.fi is fi:
                        D = set()
                        self._site_srcs(cs, pos, D)
                        svs |= {self.rs_base.get(d, d) for d in D if self.Vk[d][0] in ("S", "RS")}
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

    FIXED_SV = {"block.chainid"}
    AMBIENT = {"msg.sender": "ANY.caller", "tx.origin": "ANY.caller", "msg.value": "ANY.caller",
               "msg.sig": "ANY.caller", "gasleft": "ANY.caller-gas", "tx.gasprice": "ANY.caller-gas",
               "block.timestamp": "ANY.block-producer", "block.number": "ANY.block-producer",
               "block.prevrandao": "ANY.block-producer", "block.difficulty": "ANY.block-producer",
               "block.coinbase": "ANY.block-producer", "block.basefee": "ANY.block-producer",
               "block.blobbasefee": "ANY.block-producer", "block.gaslimit": "ANY.block-producer",
               "blockhash": "ANY.block-producer", "blobhash": "ANY.block-producer",
               "block.chainid": "ANY.chain"}

    def _leaf_name(self, v):
        k = self.Vk[v]
        if k[0] == "S":
            return self.var_name(v)
        if k[0] == "RS":
            return self.var_name(k[1])
        if k[0] == "SV":
            return "SV:" + k[1]
        if k[0] == "CD":
            return f"CALLDATA:{k[1]}#{k[2]}"
        return None

    def _latch_set_only(self, domain, name):
        """Every write of the latch stores the constant true."""
        sv = self.vid(("S", domain, name))
        for fi in self.flist:
            for w in fi.writes:
                info = self._winfo.get(id(w))
                if info is None or sv not in info["targets"]:
                    continue
                op = w[5]
                if not (isinstance(op, Assignment) and isinstance(op.rvalue, Constant) and op.rvalue.value is True):
                    return False
        return True

    # -- what a branch controls, and the sides of a comparison -----------------------------------
    def _can_finish(self, fi):
        """Nodes from which a path reaches a normal exit without a revert (or a helper that
        always reverts) on the way: the nodes of an abort arm are not among them."""
        exits = [n for n in fi.nodes if not n.sons and not self._aborts(n, True)]
        seen, stack = set(), list(exits)
        while stack:
            n = stack.pop()
            if n in seen or self._aborts(n, True):
                continue
            seen.add(n)
            stack.extend(n.fathers)
        return seen

    def _outside_site(self, cs):
        site = Site(cs.fi, cs.node)
        return f"OUTSIDE:{site.file}:{site.line}:{site.text[:60]}"

    def _is_outside(self, cs):
        """An outside call or an ETH transfer: a call leaving the protocol, a send or transfer, a
        contract creation, a low-level or assembly call no protocol function receives, or any
        call carrying value."""
        return bool(cs.external or cs.kind in ("send", "new") or cs.value_vid
                    or (cs.kind not in ("internal", "library") and not cs.callees and not cs.getters))

    def _isolated_roots(self):
        """Functions whose frame can revert without reverting the caller: the callee of a `try`,
        and the callee of a low-level or assembly call whose success flag does not lead straight to
        a revert (a `require(ok)`, or an `if` on it with an arm that aborts)."""
        roots = set()
        for fi in self.flist:
            for cs in fi.calls:
                if not cs.callees and not self.helper_sites.get(id(cs)):
                    continue
                if cs.ok_vid is not None and cs.kind not in ("yul-call", "yul-delegatecall", "yul-staticcall", "yul-callcode"):
                    rethrow = False                 # a `try`: the catch clause runs on failure
                elif cs.kind in ("low", "yul-call", "yul-delegatecall", "yul-staticcall", "yul-callcode"):
                    flag = cs.ok_vid if cs.ok_vid is not None else (cs.lvals[0] if cs.lvals else None)
                    rethrow = flag is not None and self._rethrows(fi, flag)
                else:
                    continue
                if not rethrow:
                    roots |= {g.fid for g in cs.callees}
                    for inner in self.helper_sites.get(id(cs), ()):
                        roots |= {g.fid for g in self.ctx_callees.get((id(inner), id(cs)), ())}
        return roots

    def _rethrows(self, fi, flag):
        """Every path from the call that sets the success flag reaches an abort before a normal
        exit when the flag is false: a test of the flag (or of a copy, a negation, a conjunction
        or disjunction its falsity decides, a `require`) follows only the arm the false flag
        takes; any other branch follows both arms. A redefinition of the flag's name on the path
        (a same-named local of another block) ends its tests there."""
        k_ = self.Vk[flag]
        names_ = {k_[2]} if len(k_) > 2 and isinstance(k_[2], str) else set()
        # values that are the flag alone (an assembly `ok := call(..)`, a copy)
        alone, grew = {flag}, True
        while grew:
            grew = False
            for dst, srcs in fi.deps.items():
                if dst not in alone and srcs and set(srcs) - {None} <= alone:
                    alone.add(dst)
                    grew = True
        # (copies only: `!ok` also depends on the flag alone, but is its negation)
        names_ |= {self.Vk[x][2] for x in alone if len(self.Vk[x]) > 2 and isinstance(self.Vk[x][2], str)
                   and all(isinstance(d, (Assignment, Unpack)) for d in fi.defs.get(self.Vk[x][2], []))}
        grew = True
        while grew:
            grew = False
            for n_ in fi.nodes:
                for o in n_.irs:
                    lv_ = getattr(getattr(o, "lvalue", None), "name", None)
                    if lv_ is None or lv_ in names_:
                        continue
                    if isinstance(o, Unpack) and getattr(o.tuple, "name", None) in names_ and o.index == 0 \
                            or isinstance(o, Assignment) and getattr(o.rvalue, "name", None) in names_:
                        names_.add(lv_)
                        grew = True
        starts = [cs.node for cs in fi.calls if cs.ok_vid == flag or flag in cs.lvals]
        if not starts or not names_:
            return False

        def fval(v, depth=0):
            """v's value when the flag is false (None: not decided by it)."""
            nm = getattr(v, "name", None)
            if nm in names_:
                return False
            if depth > 10 or nm is None or isinstance(v, Constant):
                return None
            ds = fi.defs.get(nm, [])
            if len(ds) != 1:
                return None
            d = ds[0]
            if isinstance(d, Assignment):
                return fval(d.rvalue, depth + 1)
            if isinstance(d, Unary) and str(d.type).endswith("BANG"):
                x = fval(d.rvalue, depth + 1)
                return None if x is None else not x
            if isinstance(d, SolidityCall) and d.function.name.split("(")[0] == "iszero" and len(d.arguments) == 1:
                x = fval(d.arguments[0], depth + 1)
                return None if x is None else not x
            if isinstance(d, Binary) and d.type in (BinaryType.ANDAND, BinaryType.OROR):
                l_, r_ = fval(d.variable_left, depth + 1), fval(d.variable_right, depth + 1)
                if d.type == BinaryType.ANDAND:
                    return False if False in (l_, r_) else (True if l_ is True and r_ is True else None)
                return True if True in (l_, r_) else (False if l_ is False and r_ is False else None)
            if isinstance(d, Binary) and d.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL):
                for a_, c_ in ((d.variable_left, d.variable_right), (d.variable_right, d.variable_left)):
                    if isinstance(c_, Constant):
                        x = fval(a_, depth + 1)
                        cv = self.const_value(c_)
                        if x is None or cv not in (0, 1, True, False):
                            return None
                        eq = bool(cv) == x
                        return eq if d.type == BinaryType.EQUAL else not eq
            return None
        base = set(names_)
        seen = set()
        stack = [(n, True, True) for n in starts]
        steps = 0
        while stack:
            n, alive, first = stack.pop()
            if (n, alive, first) in seen:
                continue
            seen.add((n, alive, first))
            steps += 1
            if steps > 20000:
                return False
            if not first and self._aborts(n, True):
                continue
            ends = False
            for op in n.irs:
                if isinstance(op, SolidityCall) and op.function.name.split("(")[0] in ("require", "assert") \
                        and op.arguments and alive and fval(op.arguments[0]) is False:
                    ends = True
                    break
                if isinstance(op, SolidityCall) and op.function.name.split("(")[0] == "return":
                    return False                # an assembly `return` ends the frame normally
            if ends:
                continue
            if alive and not first and any(
                    getattr(getattr(o, "lvalue", None), "name", None) in base
                    and not (isinstance(o, Assignment) and getattr(o.rvalue, "name", None) in names_)
                    for o in n.irs):
                alive = False
            if not n.sons or n.type == NodeType.RETURN:
                return False
            cop = next((o for o in n.irs if isinstance(o, Condition)), None)
            sons = list(n.sons)
            if cop is not None and len(sons) == 2:
                x = fval(cop.value) if alive else None
                t_, f_ = self._if_sons(n)
                if x is True and t_ is not None:
                    sons = [t_]
                elif x is False and f_ is not None:
                    sons = [f_]
            for y in sons:
                if y is not None:
                    stack.append((y, alive, False))
        return True

    def _neg_of(self, fi, v, names):
        """v is `!flag` (or assembly `iszero(flag)`)."""
        ds = fi.defs.get(getattr(v, "name", None), [])
        if len(ds) != 1:
            return False
        d = ds[0]
        if isinstance(d, Unary) and str(d.type).endswith("BANG"):
            return getattr(d.rvalue, "name", None) in names
        if isinstance(d, SolidityCall) and d.function.name.split("(")[0] == "iszero":
            return len(d.arguments) == 1 and getattr(d.arguments[0], "name", None) in names
        return False

    def _conj_has(self, fi, v, name, depth=0):
        if not name or depth > 6:
            return False
        if getattr(v, "name", None) in name:
            return True
        ds = fi.defs.get(getattr(v, "name", None), [])
        return len(ds) == 1 and isinstance(ds[0], Binary) and ds[0].type == BinaryType.ANDAND and (
            self._conj_has(fi, ds[0].variable_left, name, depth + 1) or self._conj_has(fi, ds[0].variable_right, name, depth + 1))

    def _controls(self, D):
        """{index in D: (decision indices, storage written, outside sites, unknown)} for branch,
        control and require decisions:
        - the region: decisions and writes on nodes control-dependent on the branch (transitively
          through nested branches), and the whole call closure of every call on such a node, not
          counting nodes that can only end in a revert; a `try` also controls its callee's
          closure (its effects persist only on success);
        - the values the branch decides: the forward closure of the condition over the value
          graph (data, the conditions values are defined under, call arguments and the callee
          parameters of calls made under it, results returned to every caller, memory arguments a
          callee writes), stopping at storage (listed as written) and listing every decision with
          an operand in it and every outside call or ETH transfer it reaches;
        - an abort guard (a require, or a branch with an arm that aborts) in a frame that can revert
          on its own (_isolated_roots) decides whether that frame's effects persist: everything in
          the closure of every such frame containing it.
        Unknown when any of these closures makes an internal function-pointer call. A control
        decision that controls nothing is unknown too."""
        site_dec, fn_dec, op_dec = defaultdict(set), defaultdict(set), defaultdict(set)
        for i, d in enumerate(D):
            for (fid, node) in d["sites"]:
                site_dec[(fid, id(node))].add(i)
                fn_dec[fid].add(i)
            for x in d["operands"]:
                op_dec[x].add(i)
        succ = self._succ_ctx()
        dyn = {fi.fid: any(cs.kind == "dynamic" for cs in fi.calls) for fi in self.flist}
        outs_fn = {fi.fid: {self._outside_site(cs) for cs in fi.calls if self._is_outside(cs)} for fi in self.flist}
        clos, cunk, cout = {}, {}, {}
        for comp in self._sccs(succ):
            sd, u, so = set(), False, set()
            for f in comp:
                sd |= fn_dec[f]
                u = u or dyn[f]
                so |= outs_fn[f]
            for f in comp:
                for g in succ[f]:
                    if g not in comp:
                        sd |= clos[g]
                        u = u or cunk[g]
                        so |= cout[g]
            sd, so = frozenset(sd), frozenset(so)
            for f in comp:
                clos[f], cunk[f], cout[f] = sd, u, so
        # frames that can revert alone, and the functions inside each
        roots = self._isolated_roots()
        in_frames = defaultdict(set)
        for r in roots:
            seen, stack = {r}, [r]
            while stack:
                x = stack.pop()
                in_frames[x].add(r)
                for g in succ.get(x, ()):
                    if g not in seen:
                        seen.add(g)
                        stack.append(g)
        callers = self._callers_of()
        fwd = self.fwd

        def fid_of(x):
            k = self.Vk[x]
            return k[1] if k[0] in ("L", "T", "R") and isinstance(k[1], int) else None

        def is_param(y):
            k = self.Vk[y]
            return k[0] == "L" and isinstance(k[1], int) and k[2] in self.flist[k[1]].params

        def nexts(x, up):
            """Successors of x with the mode each is reached in. Going down into a callee (an
            argument to its parameter) never comes back up to every caller of that callee: its
            effect on the calling site comes back through the site's summary edges. Only values of
            the function the walk started in, or of a caller it went up to, go up (results to
            every caller, a memory argument's writes to every caller's argument)."""
            k = self.Vk[x]
            fx = fid_of(x)
            res = []
            for y in fwd.get(x, ()):
                fy = fid_of(y)
                if fx is None or fy is None or fy == fx:
                    res.append((y, up))
                elif is_param(y):
                    res.append((y, False))
                elif up:
                    res.append((y, True))
            if not up:
                return res
            out_ = set()
            if k[0] == "R":
                for cs in callers.get(k[1], ()):
                    if k[2] == "all" or cs.kind not in ("internal", "library", "high"):
                        out_ |= set(cs.lvals)
                    elif k[2] < len(cs.lvals):
                        out_.add(cs.lvals[k[2]])
            elif k[0] == "L" and isinstance(k[1], int):
                g = self.flist[k[1]]
                if k[2] in g.params:
                    i = g.params.index(k[2])
                    if i in g.outparams:
                        for cs in callers.get(g.fid, ()):
                            out_ |= {o for j, o in cs.outs if j == i}
            return res + [(y, True) for y in out_]

        outside_vals = defaultdict(set)
        for fi in self.flist:
            for cs in fi.calls:
                if self._is_outside(cs):
                    for x in {y for a in cs.args for y in a} | cs.target_vids | cs.value_vid:
                        outside_vals[x].add(self._outside_site(cs))
        memo = {}

        def forward(start):
            if start in memo:
                return memo[start]
            mode = {start: True}
            stack = [(start, True)]
            decs, writes, outs = set(), set(), set()
            while stack:
                x, up = stack.pop()
                if mode.get(x) is not up:
                    continue                  # since reached going up, which covers this visit
                decs |= op_dec.get(x, set())
                outs |= outside_vals.get(x, set())
                if self.Vk[x][0] in ("S", "RS", "SV", "CD"):
                    if self.Vk[x][0] == "S":
                        writes.add(x)
                    continue
                for y, uy in nexts(x, up):
                    cur = mode.get(y)
                    if cur is None or (uy and cur is False):
                        mode[y] = uy
                        stack.append((y, uy))
            memo[start] = (decs, writes, outs)
            return memo[start]

        out = {}
        per_fn = {}
        for i, d in enumerate(D):
            if d["kind"] not in ("branch", "control", "require"):
                continue
            decs, writes, outs, unk = set(), set(), set(), False
            for (fid, cnode) in d["sites"]:
                fi = self.flist[fid]
                info = per_fn.get(fid)
                if info is None:
                    fin = self._can_finish(fi)
                    dep = defaultdict(set)
                    for n, cs_ in fi.ctrl.items():
                        if n in fin and not self._aborts(n, True):
                            for c in cs_:
                                dep[c].add(n)
                    calls = defaultdict(list)
                    for cs in fi.calls:
                        calls[cs.node].append(cs)
                    wr = defaultdict(set)
                    for w in fi.writes:
                        info_w = self._winfo.get(id(w))
                        if info_w is not None:
                            wr[w[4]] |= info_w["targets"]
                    info = per_fn[fid] = (dep, calls, wr)
                dep, calls, wr = info
                guard = d["kind"] == "require" or (cnode.type == NodeType.IF and any(
                    self._aborts(sn, True) or self._branch_aborts(sn) for sn in cnode.sons))
                region, stack = set(), [cnode]
                while stack:
                    c = stack.pop()
                    for n in dep.get(c, ()):
                        if n not in region:
                            region.add(n)
                            stack.append(n)
                try_calls = [cs for cs in fi.calls if cs.ok_vid is not None and cs.node is cnode
                             and cs.kind in ("high", "low", "new")]
                for n in region:
                    decs |= site_dec.get((fid, id(n)), set())
                    writes |= wr.get(n, set())
                for cs in [c_ for n in region for c_ in calls.get(n, ())] + try_calls:
                    if cs.kind == "dynamic":
                        unk = True
                    if self._is_outside(cs):
                        outs.add(self._outside_site(cs))
                    gs = list(cs.callees)
                    for inner in self.helper_sites.get(id(cs), ()):
                        gs += list(self.ctx_callees.get((id(inner), id(cs)), ()))
                    for g in gs:
                        decs |= clos[g.fid]
                        unk = unk or cunk[g.fid]
                        outs |= cout[g.fid]
                        writes |= self.Wna.get(g.fid, set())
                for v in fi.cond_of.get(cnode, ()) if d["kind"] != "require" else [x for x in d["operands"]]:
                    fd, fw, fo = forward(v)
                    decs |= fd
                    writes |= fw
                    outs |= fo
                if guard:
                    for r in in_frames.get(fid, ()):
                        decs |= clos[r]
                        unk = unk or cunk[r]
                        outs |= cout[r]
                        writes |= self.Wna.get(r, set())
            decs.discard(i)
            if d["kind"] == "control" and not decs and not writes and not outs:
                unk = True
            out[i] = (decs, writes, outs, unk)
        return out

    def _roles(self, d, name_of):
        """Inputs by role: a store's key and stored value, an index or slot decision's key, each
        with the inputs mixed into word data on that side; "unknown" when a store's key and value
        cannot be told apart."""
        def side(ops):
            bits = 0
            for x in ops:
                bits |= self._slice_bits(x)
            return sorted(name_of(self._decode(bits))), sorted(name_of(self.mixed_inputs({"operands": set(ops)})))
        if d["kind"] == "store":
            if d.get("role_unknown"):
                return {"key_inputs": "unknown", "key_mixed": "unknown", "value_inputs": "unknown", "value_mixed": "unknown"}
            ki, km = side(d.get("keyops", ()))
            vi, vm = side(d.get("valops", ()))
            return {"key_inputs": ki, "key_mixed": km, "value_inputs": vi, "value_mixed": vm}
        if d["kind"] in ("index", "slot"):
            ki, km = side(d.get("keyops", ()))
            return {"key_inputs": ki, "key_mixed": km}
        return {}

    def _site_targets(self, cs):
        """Callee fids a call site can run, in any calling context."""
        out = {g.fid for g in cs.callees} | {g.fid for g in cs.static_callees}
        for (inner_id, outer_id), gs in self._ctx_by_inner().get(id(cs), ()):
            out |= {g.fid for g in gs}
        return out

    def _ctx_by_inner(self):
        m = getattr(self, "_ctx_inner_memo", None)
        if m is None:
            m = self._ctx_inner_memo = defaultdict(list)
            for k, gs in self.ctx_callees.items():
                m[k[0]].append((k, gs))
        return m

    def _ctrl_cond_vids(self, g, node):
        """(condition ids deciding whether node runs in g, through nested branches, loops and
        `try` clauses; True when one of them has no condition value)."""
        memo = self.__dict__.setdefault("_ccv_memo", {})
        k = (g.fid, id(node))
        if k in memo:
            return memo[k]
        out, unknown, seen, stack = set(), False, set(), [node]
        while stack:
            n = stack.pop()
            for c in g.ctrl.get(n, ()):
                if c in seen:
                    continue
                seen.add(c)
                # a presence test (a word-exists check) leaves cond_of for the taint graph; it still
                # decides here, through its own condition value
                cv = g.cond_of.get(c) or {v for (n_, v, _op, k_) in g.conds
                                          if n_ is c and v is not None and k_ in ("branch", "try", "split")}
                if cv:
                    out |= cv
                elif not any(isinstance(op, Condition) and isinstance(op.value, Constant) for op in c.irs):
                    unknown = True
                stack.append(c)
        memo[k] = (out, unknown)
        return memo[k]

    def _abort_cond_vids(self, g):
        """Conditions of g's requires and of branches with an arm that aborts."""
        memo = self.__dict__.setdefault("_acv_memo", {})
        if g.fid not in memo:
            out, other = set(), set()
            for (node, v, op, kind) in g.conds:
                if v is None:
                    continue
                if kind == "require" or any(self._aborts(sn, True) or self._branch_aborts(sn) for sn in node.sons):
                    out.add(v)
                else:
                    other.add(v)
            # (a value that also decides a branch with no aborting arm is _mixed_abort_vids: an
            # abort condition that is plain control, never a chunk or whole-call-only condition)
            memo[g.fid] = out
            self.__dict__.setdefault("_mixed_acv", {})[g.fid] = out & other
        return memo[g.fid]

    def _mixed_abort_vids(self, g):
        """Abort conditions of g that also decide a branch with no aborting arm."""
        self._abort_cond_vids(g)
        return self._mixed_acv.get(g.fid, set())

    def _write_controls(self, fi, chunk=None, sel=None):
        """(abort bits, path_bits, closure has a function-pointer call): the bits of the abort
        conditions anywhere in the entry's closure, and fid -> (bits of the conditions deciding
        whether a call path from the entry reaches fid, one of them unknown). With `chunk` (the
        crank: (conditions, cut edges, memo, reach memo)), each bit set is a pair (all leaves,
        leaves with the chunk conditions dropped and the control edges into them cut). With `sel`
        (the crank's selection facts, _crank_selection_view), the selection's caller is followed
        per use and the functions in sel["exclude"] are left out."""
        E = self.entry_closure(fi) - (sel["exclude"] if sel else frozenset())
        rev = defaultdict(set)
        sites = defaultdict(list)
        pointer = False

        def bits_of(vs):
            full = cut = 0
            for v in vs:
                b = self._slice_bits_cut(v, *sel["full"]) if sel else self._slice_bits(v)
                full |= b
                if chunk is not None and v not in chunk[0]:
                    cut |= self._slice_bits_cut(v, *chunk)
            return full, (cut if chunk is not None else full)
        chains_ = self._ctx_chains()
        abort_vs = set()
        frame_aborts = defaultdict(set)         # isolated root -> abort conditions in its frame
        frames = self._abort_frames(E) if chunk is not None else {}
        cover = getattr(self, "_abort_cover", {}) if chunk is not None else {}
        if chunk is not None:
            # this entry's own copy: the abort conditions it adds are its own, and the memos
            # computed under them are too
            chunk = (set(chunk[0]), chunk[1], {}, {}, set(chunk[4]), chunk[5])
        whole_vs = set()                        # aborts that revert the whole crank call
        whole = self._whole_call_fids(fi, E) if chunk is not None else set()
        for h in E:
            gi = self.flist[h]
            if chunk is not None and frames.get(h) != "control":
                # an abort in the crank's own frame reverts its whole transaction (changes
                # nothing: its inputs are listed as "abort"); one in a worker frame the miner's
                # break-only site swallows stops the chunk: neither decides a write. A value
                # that also decides a non-aborting branch stays plain control
                mixed_ = self._mixed_abort_vids(gi)
                for v in self._abort_cond_vids(gi) - mixed_:
                    chunk[0].add(v)
                    chunk[4].add(v)
                if h in whole:
                    whole_vs |= self._abort_cond_vids(gi) - mixed_
                    abort_vs |= mixed_
            if chunk is not None and frames.get(h) == "control":
                # an abort in a frame that reverts alone undoes only that frame's writes
                for r in cover.get(h, ()):
                    frame_aborts[r] |= self._abort_cond_vids(gi)
            elif chunk is not None and h in whole:
                pass
            else:
                abort_vs |= self._abort_cond_vids(gi)
            for n in gi.nodes:
                if any(isinstance(op, InternalDynamicCall) for op in n.irs):
                    pointer = True
            for cs in gi.calls:
                ts = self._site_targets(cs) & E
                ctx_ = chains_.get(id(cs)) if cs.ctx_dep else None
                if ctx_:
                    # per call context: a target is reached from the site that fixes it (under
                    # its own conditions, those of every wrapper site on the way and the helper's
                    # at this call), not from every context's caller through the shared helper
                    for (osite, tg, _p, ch) in ctx_:
                        if osite.fi.fid not in E:
                            continue
                        tg_ = set(tg) & E
                        for t in tg_:
                            rev[t].add(osite.fi.fid)
                        sites[osite.fi.fid].append((osite, tg_, [(s_.fi, s_.node) for s_ in ch[:-1]] + [(gi, cs.node)]))
                    ts = ts - {t for (_o, tg, _p, _c) in ctx_ for t in tg}
                for t in ts:
                    rev[t].add(h)
                sites[h].append((cs, ts))
        abort_bits = bits_of(abort_vs)
        whole_bits = bits_of(whole_vs)[0]
        memo = {}
        fmemo = {}

        rmemo_ = {}
        succ_ = self._succ_ctx() if chunk is not None else {}

        def root_bits(r):
            """The bits of the aborts in isolated frame r, their slices bound only through the
            calls inside r's frame (and r's own callers): an argument another caller passes a
            shared function is not what it holds when r runs it."""
            if r in rmemo_:
                return rmemo_[r]
            vs = frame_aborts.get(r, set())
            full, cutb = bits_of(vs)
            if any(self.Vk[x][0] == "SV" and len(self.Vk[x]) > 2 for x in self._decode(full | cutb)):
                sub, st_ = {r}, [r]
                while st_:
                    x = st_.pop()
                    for y in succ_.get(x, ()):
                        if y in E and y not in sub:
                            sub.add(y)
                            st_.append(y)
                extra_cut = set()
                if r not in self._frame_fids(fi):
                    # r runs in another contract's frame: what its calls carry back of msg.sender
                    # is that contract's caller, never the crank's
                    for h in sub:
                        for cs in self.flist[h].calls:
                            for lv in list(cs.lvals) + ([cs.ok_vid] if cs.ok_vid is not None else []):
                                for y in self.bwd.get(lv, ()):
                                    if self.Vk[y][0] == "SV" and len(self.Vk[y]) > 2 and self.Vk[y][1] == "msg.sender":
                                        extra_cut.add((lv, y))
                for h in sub - {r}:
                    for cs in self._callers_of().get(h, ()):
                        if cs.fi.fid in sub:
                            continue
                        for (gi, i, var) in cs.bindings:
                            if gi.fid != h:
                                continue
                            pv = self._param_vids(gi)[i]
                            if var is None:
                                for a_ in cs.args:
                                    extra_cut |= {(pv, y) for y in a_ if y is not None}
                            else:
                                xv = self.val(cs.fi, var)
                                if xv is not None:
                                    extra_cut.add((pv, cs.fi.whole.get(xv, xv)))
                if extra_cut:
                    reach_ = set(chunk[4]) | {x for (x, _y) in extra_cut}
                    ftup = (set(), (sel["full"][1] if sel else set()) | extra_cut, {}, {},
                            (sel["full"][4] if sel else set()) | reach_, sel["full"][5] if sel else {})
                    ctup = (chunk[0], chunk[1] | extra_cut, {}, {}, reach_, chunk[5])
                    full = cutb = 0
                    for v in vs:
                        full |= self._slice_bits_cut(v, *ftup)
                        if v not in chunk[0]:
                            cutb |= self._slice_bits_cut(v, *ctup)
            rmemo_[r] = (full, cutb)
            return rmemo_[r]

        def abort_of(gfid):
            """The abort bits deciding whether a write in gfid persists: the crank's own aborts
            (chunk conditions) and those of every isolated frame gfid runs in."""
            rs = frozenset(cover.get(gfid, ()))
            if rs not in fmemo:
                f0, f1 = abort_bits
                for r in rs:
                    b0, b1 = root_bits(r)
                    f0, f1 = f0 | b0, f1 | b1
                fmemo[rs] = (f0, f1)
            return fmemo[rs]

        def path_bits(gfid):
            if gfid in memo:
                return memo[gfid]
            anc, stack = set(), [gfid]
            while stack:
                x = stack.pop()
                for y in rev.get(x, ()):
                    if y not in anc:
                        anc.add(y)
                        stack.append(y)
            tgt = anc | {gfid}
            vs, unknown, bvs, avs = set(), False, set(), set()
            for h in anc:
                gi = self.flist[h]
                for cs, ts, *more in sites[h]:
                    if ts & tgt:
                        cv, bv, u = self._ctrl_cond_vids_core(gi, cs.node) if chunk is not None else (
                            *self._ctrl_cond_vids(gi, cs.node)[:1], set(), self._ctrl_cond_vids(gi, cs.node)[1])
                        if sel and h == sel["miner"].fid:
                            cv, bv, av = self._miner_site_conds(cs, ts & tgt, cv, bv, sel, split=True)
                            avs |= set(av)
                        unknown = unknown or u
                        vs |= cv
                        bvs |= bv
                        for (wf, wn) in (more[0] if more else ()):
                            cv2, u2 = self._ctrl_cond_vids(wf, wn)
                            unknown = unknown or u2
                            vs |= cv2
                        if sel and h == sel["miner"].fid:
                            acts = set()
                            for t in ts & tgt:
                                a_ = sel["acts_of"].get((id(cs), t))
                                if a_ is None:
                                    acts = None
                                    break
                                acts |= a_
                            if sel["influenced"](cs.node, acts):
                                vs.add(sel["sender"])
                            vs |= {y for y, a in sel["spec"].items() if sel["influenced"](cs.node, acts, a)}
            # (a condition that only decides whether this pass runs in this call is chunk timing:
            # its leaves enter the full slice only)
            b_ = bits_of(vs)
            if bvs - vs:
                b_ = (b_[0] | bits_of(bvs - vs)[0], b_[1])
            # (the selection's guards of an action that commutes with every other only admit it:
            # "admission", kept apart from control)
            ab_ = bits_of(avs - vs) if avs - vs else (0, 0)
            memo[gfid] = (b_, unknown, ab_)
            return memo[gfid]
        abort_of.whole = whole_bits
        return abort_of, path_bits, pointer, bits_of

    def _whole_call_fids(self, fi, E):
        """Functions of the crank's closure whose abort reverts the whole crank call: reached from
        the entry without entering a frame that reverts alone (a `try` or swallowed low-level
        callee) or a worker frame of the miner's break-only swallow sites."""
        stop = set(self._isolated_roots())
        for key, lst in self._swallow_arms.items():
            for fi_, cs, _p in lst:
                if fi_.decl.split("(")[0] != "GameMiner._mineFlip":
                    continue
                stop |= {g.fid for g in cs.callees}
                for inner in self.helper_sites.get(id(cs), ()):
                    stop |= {g.fid for g in self.ctx_callees.get((id(inner), id(cs)), ())}
        succ = self._succ_ctx()
        seen, st = {fi.fid}, [fi.fid]
        while st:
            x = st.pop()
            for y in succ.get(x, ()):
                if y in E and y not in seen and y not in stop:
                    seen.add(y)
                    st.append(y)
        return seen

    def _abort_frames(self, E):
        """{fid in E: "control" | "chunk"}: "control" when the function runs inside a frame that
        can revert alone (a `try` or low-level callee) other than a worker frame of a break-only
        swallow site of GameMiner._mineFlip; there an abort decides which effects persist."""
        roots = self._isolated_roots() & E
        miner_roots = set()
        for key, lst in self._swallow_arms.items():
            if not all(fi_.decl.split("(")[0] == "GameMiner._mineFlip" for fi_, _c, _p in lst):
                continue
            for fi_, cs, _p in lst:
                miner_roots |= {g.fid for g in cs.callees}
                for inner in self.helper_sites.get(id(cs), ()):
                    miner_roots |= {g.fid for g in self.ctx_callees.get((id(inner), id(cs)), ())}
        succ = self._succ_ctx()
        out = {h: "chunk" for h in E}
        cover = defaultdict(set)                # fid -> the isolated frames it runs in
        for r in roots - miner_roots:
            seen, stack = {r}, [r]
            while stack:
                x = stack.pop()
                out[x] = "control"
                cover[x].add(r)
                for y in succ.get(x, ()):
                    if y in E and y not in seen:
                        seen.add(y)
                        stack.append(y)
        self._abort_cover = cover
        return out

    def _write_leaves(self, input_names, entry_fi):
        """{writer: {variable: {"key": leaves, "value": leaves, "control": leaves[, "chunk": leaves]}
        or "unknown"}}: per entry and per input it writes (for the crank, every variable it writes),
        the leaves of the key slices and of the value slices of every write of that variable in the
        entry's call closure, and of the conditions that decide whether such a write happens: the
        branches, loops and `try` clauses it runs under in its function, those every call on a path
        from the entry to that function runs under, and every require or aborting branch in the
        entry's closure. Reverts from checked arithmetic, out-of-gas and outside calls are not
        conditions here. "control" is "unknown" when the closure makes a function-pointer call or a
        deciding branch has no condition value. For the crank, the chunk conditions (_chunk_C: those
        of the miner's break-only swallow sites and of the stop-only admission checks and dispatch
        breaks) only decide where a chunk stops: they are dropped from the deciding conditions and the control
        edges into them are cut in every slice; the leaves that reach the write only through them
        are listed apart as "chunk"."""
        out = {}
        WC = set(getattr(self, "_chunk_C", set()))     # (an admission arm that is not stop-only is no stop)
        wcut = {(x, c) for (x, c) in getattr(self, "_chunk_ctl_pairs", set()) if c in WC} | getattr(self, "_chunk_cut", set())
        wreach = set(WC) | {w for (_x, w) in wcut}
        chunk = (WC, wcut, {}, {}, wreach, getattr(self, "_chunk_extra", {}))
        self._midday_out, self._bounty_out = {}, {}
        for key, fi, c in self.entry_list:
            name = f"{key}.{fi.f.full_name}"
            crank = name in self.CRANK_ENTRIES
            frame = (self.entry_closure(fi), self._frame_fids(fi) - self._dead_sender_fids(fi)) if crank else None
            views = [("main", None)]
            if crank:
                sv = self._crank_selection_view(fi, chunk, "main")
                if sv is not None:
                    views = [("main", sv), ("midday", self._crank_selection_view(fi, chunk, "midday")),
                             ("bounty", self._crank_selection_view(fi, chunk, "bounty"))]
            for vname, sv in views:
                res = self._write_leaf_view(fi, name, crank, frame, sv, chunk, input_names, entry_fi)
                if not res:
                    continue
                res = {k: (v if v == "unknown" else {p: (x if x == "unknown" else sorted(x)) for p, x in v.items()
                                                     if p not in ("chunk", "abort", "admission") or crank})
                       for k, v in sorted(res.items())}
                if vname == "main":
                    out[name] = res
                elif vname == "midday":
                    self._midday_out[name] = res
                else:
                    self._bounty_out[name] = res
                if crank and sv is not None:
                    self.__dict__.setdefault("_gas_routes_out", {})[f"{vname}:{name}"] = \
                        self._gas_routes(fi, sv, res, entry_fi, name, frame)
        return out

    GAS_ROUTE_SIZING = ("available", "remaining", "forwardable", "child", "scale", "budget", "consumed")
    GAS_ROUTE_BOUNDED = ("callRemaining", "callValueRemaining", "staticcallRemaining", "staticWordRemaining",
                         "stethBalanceOrZero")

    # protocol helpers that wrap one dependency call and hand back its outcome
    GAS_ROUTE_HELPERS = ("_vrfNativeBalance", "_vrfYieldSurplus", "_topUpVrfNative", "_refillVrfNative",
                         "_boundedStethBalance", "_boundedVrfRequest", "_tryFundAfkingSteth", "_stethFundingWord",
                         "_shutdownVrf", "_requestVrfWord", "_terminalDrainBatch")
    BOUNDED_ROUTE_NAMES = {
        ("_distributeYieldSurplus", "_vrfNativeBalance"): "vrf-topup",
        ("_distributeYieldSurplus", "_topUpVrfNative"): "vrf-topup",
        ("_distributeYieldSurplus", "_vrfYieldSurplus"): "yield-steth-read",
        ("_runSubscriberWork", "_tryFundAfkingSteth"): "afking-pull",
        ("_tryFundAfkingSteth", "callRemaining"): "afking-pull",
        ("pullAfkingSteth", "_stethFundingWord"): "afking-pull",
        ("pullAfkingSteth", "staticWordRemaining"): "afking-pull",
        ("pullAfkingSteth", "callRemaining"): "afking-pull",
    }

    DEFERRAL_ROUTES = ("yield-steth-read",)

    def _bounded_route_kind(self, g, cs, callee_names):
        """The route kind of a dependency call's outcome: "chunk" for the miner's worker dispatch (a
        failed pass rolls back and the committed prefix stays; the worker runs first next call),
        "bounded:reraise" for a call whose every failing path re-raises the failure (a pass-through:
        the callee's own routes apply), "deferral:<name>" for a read whose failure only defers the
        work, else "bounded:<route name>"."""
        if g.decl.split("(")[0] == "GameMiner._mineFlip" and cs.kind not in ("internal", "library"):
            return "chunk"
        name = self._bounded_route_name(g, cs, callee_names)
        if name in self.DEFERRAL_ROUTES:
            return "deferral:" + name
        if cs.kind not in ("internal", "library"):
            # the success flag: a low-level call's first value; a high-level call's values are data
            flag = cs.ok_vid
            if flag is None and (cs.kind in ("low", "send") or cs.kind.startswith("yul-")) and cs.lvals:
                flag = cs.lvals[0]
            if flag is not None and self._rethrows(g, flag):
                return "bounded:reraise"
        return "bounded:" + name

    def _bounded_route_name(self, g, cs, callee_names):
        """A stable name for a bounded route: the two named sweeps (vrf-topup, afking-pull), else
        `Contract.function:line` of the call site (with the wrapped helper's name)."""
        gshort = g.decl.split("(")[0].split(".")[-1]
        for c_ in sorted(callee_names):
            n_ = self.BOUNDED_ROUTE_NAMES.get((gshort, c_))
            if n_:
                return n_
        helper = sorted(callee_names & set(self.GAS_ROUTE_HELPERS))
        return f"{g.decl.split('(')[0]}:{Site(g, cs.node).line}" + (f"({helper[0]})" if helper else "")

    def _gas_routes(self, fi, sv, res, entry_fi, name, frame):
        """{written variable: sorted route kinds} for every crank write whose control, key or value
        lists the gas left or the caller's gas multiplier: how the gas reaches it, by the first marker
        on the way back from each condition deciding the write (the path to it, its own conditions,
        the aborts of an isolated frame it runs in) and from its key and stored value:
        - "meter": a MineFlipGas sizing result (a child budget, the gas available, a scaled amount);
        - "bounded:<route>": a bounded or low-level call's success flag or result, or a protocol helper
          wrapping one (vrf-topup, afking-pull, else the call site `Contract.function:line`);
          "bounded:reraise" when every failing path re-raises (a pass-through); "deferral:<route>"
          when a failure only defers the work; "chunk" for the miner's worker dispatch; "bounty"
          for the miner's unpaid attempt gas;
        - "midday": the selection's midday eligibility read (_minerMiddayEligible);
        - "subwork": reached with no marker (a callee's result that carries where it stopped);
        - "none": no route found (the gate keeps such a write refused)."""
        gasl = {v for v, k in enumerate(self.Vk) if (k[0] == "SV" and k[1] == "gasleft")
                or (k[0] == "CD" and "gasMultiplierBps" in str(k[2]))}
        isgas = lambda l: l == "SV:gasleft" or l.endswith("#gasMultiplierBps")
        want = {v for v, e in res.items() if e != "unknown" and any(
            isinstance(e.get(p_), list) and any(isgas(l) for l in e[p_]) for p_ in ("control", "key", "value"))}
        if not want:
            return {}
        ch = sv["chunk"]
        rec, cutt = [], []
        orig = self._slice_bits_cut

        def spy(start, *a, **k):
            if a and len(a[0]) > 0:
                rec.append(start)
                if not cutt:
                    cutt.append(a)
            return orig(start, *a, **k)
        writes = defaultdict(list)
        for fid in sorted(sv["visit"]):
            for w in self.flist[fid].writes:
                info = self._winfo.get(id(w))
                if info:
                    for t in info["targets"]:
                        writes[self.var_name(t)].append((fid, w))
        self._slice_bits_cut = spy
        try:
            abort_of, path_bits, _p, _b = self._write_controls(fi, ch, sv)
            crank_aborts = set(rec)
            per_fid = {}
            for v in want:
                for fid, w in writes.get(v, ()):
                    if fid not in per_fid:
                        rec.clear()
                        path_bits(fid)
                        per_fid[fid] = set(rec)
        finally:
            self._slice_bits_cut = orig
        if not cutt:
            return {v: ["none"] for v in sorted(want)}
        conds, cut, extra = cutt[0][0], cutt[0][1], cutt[0][5] or {}
        cover = getattr(self, "_abort_cover", {})
        frame_conds = defaultdict(set)
        for h, rs in cover.items():
            for r_ in rs:
                frame_conds[r_] |= self._abort_cond_vids(self.flist[h])
        marker = {}
        for g in self.flist:
            gname = g.decl.split("(")[0]
            for cs in g.calls:
                fn = getattr(getattr(cs.op, "function", None), "name", None) or ""
                outs_ = [x for x in list(cs.lvals) + ([cs.ok_vid] if cs.ok_vid is not None else []) if x is not None]
                callee_names = {c_.decl.split("(")[0].split(".")[-1] for c_ in cs.callees}
                if gname.endswith("._nextMinerAction") and "_minerMiddayEligible" in callee_names:
                    kind = "midday"
                elif cs.kind in ("internal", "library") and callee_names & set(self.GAS_ROUTE_HELPERS):
                    # a dependency call wrapped by a protocol helper: named by its route
                    kind = self._bounded_route_kind(g, cs, callee_names)
                elif fn in self.GAS_ROUTE_BOUNDED or cs.ok_vid is not None or cs.external or \
                        cs.kind in ("low", "send") or cs.kind.startswith("yul-"):
                    kind = self._bounded_route_kind(g, cs, callee_names)
                elif fn in self.GAS_ROUTE_SIZING and any(c_.decl.startswith("MineFlipGas.") for c_ in cs.callees):
                    # the miner's unpaid attempt gas sizes only its bounty
                    kind = "bounty" if (gname == "GameMiner._mineFlip" and fn == "consumed") else "meter"
                else:
                    continue
                for x in outs_:
                    marker.setdefault(x, kind)
        memo = {}

        def back(start, stop):
            seen, st, found, ms = {start}, [start], False, set()
            while st:
                y = st.pop()
                if y in gasl:
                    found = True
                    continue
                if stop and y in marker and y != start:
                    ms.add(y)
                    continue
                if self._is_leaf(y):
                    continue
                for w_ in list(self.bwd.get(y, ())) + list(extra.get(y, ())):
                    if (y, w_) in cut or w_ in seen:
                        continue
                    seen.add(w_)
                    st.append(w_)
            return found, ms

        pass_through = lambda k: k == "chunk" or k == "bounded:reraise"

        def behind(v, active):
            # the routes reaching v: the first marker on each way back, and past a pass-through
            # marker (a re-raise, the worker dispatch) the routes of the data it returns as well
            out_ = set()
            direct, ms = back(v, True)
            if direct:
                out_.add("subwork")
            for m in ms:
                if back(m, False)[0]:
                    out_.add(marker[m])
                    if pass_through(marker[m]) and m not in active:
                        out_ |= behind(m, active | {m})
            return out_

        def routes(v):
            if v in memo:
                return memo[v]
            out_ = set()
            if v not in conds:
                if v in gasl:
                    out_.add("subwork")
                else:
                    out_ = behind(v, frozenset({v}))
            memo[v] = out_
            return out_
        result = {}
        for v in sorted(want):
            ks = set()
            for v_ in crank_aborts:
                ks |= routes(v_)
            for fid, w in writes.get(v, ()):
                # the write's key and stored value (a gas amount stored or keyed by)
                roles = self._write_roles(w, leaves=True)
                for ops in (roles or ((), ())):
                    for v_ in ops:
                        ks |= routes(v_)
                for v_ in per_fid.get(fid, ()):
                    ks |= routes(v_)
                cv, bv, _u = self._ctrl_cond_vids_core(self.flist[fid], w[4])
                if fid == sv["miner"].fid:
                    cv, bv = self._miner_site_conds(None, (), cv, bv, sv, node=w[4])
                    # (an admission guard routes gas like control: the walk covers both)
                for v_ in cv:
                    ks |= routes(v_)
                for r_ in cover.get(fid, ()):
                    for v_ in frame_conds[r_]:
                        ks |= routes(v_)
            result[v] = sorted(ks) or ["none"]
        return result

    @staticmethod
    def _enum_const(fi, v):
        """The enum member name a value is (`MinerAction.Idle`, read through its Member reference),
        else None."""
        if isinstance(v, Constant):
            return None
        name = getattr(v, "name", None)
        if not name or not name.startswith("REF_"):
            return None
        for d in fi.defs.get(name, []):
            if isinstance(d, Member) and "Enum" in type(getattr(d.variable_left, "type", None) or d.variable_left).__name__ + \
                    type(d.variable_left).__name__:
                return f"{d.variable_left}.{d.variable_right}"
        return None

    def _const_returns(self, g):
        """{node: enum members a return reachable from node returns} when every return of g
        returns one enum member, else None."""
        rets = {}
        for n in g.nodes:
            for op in n.irs:
                if isinstance(op, Return):
                    vals = list(op.values)
                    k = self._enum_const(g, vals[0]) if len(vals) == 1 else None
                    if k is None:
                        return None
                    rets[n] = k
        if not rets:
            return None
        memo = {}

        def reach(n, stack=()):
            if n in memo:
                return memo[n]
            if n in stack:
                return set()
            out = {rets[n]} if n in rets else set()
            for y in n.sons:
                out |= reach(y, stack + (n,))
            memo[n] = out
            return out
        import sys as _sys
        lim = _sys.getrecursionlimit()
        _sys.setrecursionlimit(max(lim, 20000))
        try:
            return {n: frozenset(reach(n)) for n in g.nodes}
        finally:
            _sys.setrecursionlimit(lim)

    def _midday_selection(self):
        """Path facts of the miner's selection of its next action (GameMiner._mineFlip calls a
        selector whose every return is a MinerAction member), or None when the shape is not met.
        - R: the members still returnable wherever the selector reads the parameter the caller's
          address is passed to (or anything computed from it): the mid-day credit guard decides
          only between RequestMidday and Idle.
        - S: the members the selection can hold at each node of the miner (a forward pass that
          narrows them on each arm of a test of the action; a revert ends a path).
        - `influenced(n, acts)`: the caller can change what runs at node n only if n can run in a
          pass of the loop whose selection may be in R (under `acts`, the actions a call there
          dispatches), or after the loop. A pass outside R never ran the guard, and a pass in R
          ends the loop (`carried` is False when no back edge carries a selection in R and no
          read after the loop takes the selector's memory arguments).
        - `cut`: in the crank's slices the selector's results, its memory arguments and its own
          copy of the caller stop depending on the caller's address (`influenced` adds it).
        - `midday_roots`: the dispatch targets the miner encodes only where the action is
          RequestMidday; `acts_of`: the actions each dispatch target runs under."""
        if hasattr(self, "_midday_memo"):
            return self._midday_memo
        self._midday_memo = None
        M = next((fi for fi in self.flist if fi.decl.split("(")[0] == "GameMiner._mineFlip"), None)
        if M is None:
            return None
        sender = self.sender_vid(M)
        sites, confined = [], {}
        for cs in M.calls:
            if cs.kind != "internal" or len(cs.callees) != 1:
                continue
            g = cs.callees[0]
            cr = self._const_returns(g)
            if cr is None:
                continue
            idx = [i for i, a in enumerate(cs.args) if sender in a]
            if len(idx) != 1:
                return None
            if g.fid not in confined:
                pname = g.params[idx[0]]
                der, rd_nodes = {pname}, set()
                changed = True
                while changed:
                    changed = False
                    for n in g.nodes:
                        for op in n.irs:
                            args = list(getattr(op, "arguments", None) or []) if isinstance(
                                op, (InternalCall, LibraryCall, HighLevelCall)) else []
                            rd = {getattr(r, "name", None) for r in list(getattr(op, "read", None) or []) + args}
                            if not (rd & der):
                                continue
                            rd_nodes.add(n)
                            # what it computes, and a memory argument the callee may write
                            outs_ = [getattr(op, "lvalue", None)] + [x for x in args if getattr(x, "location", None) == "memory"]
                            for x in outs_:
                                nm = getattr(x, "name", None)
                                if nm and nm not in der:
                                    der.add(nm)
                                    changed = True
                if not rd_nodes:
                    continue
                R = frozenset().union(*(cr[n] for n in rd_nodes))
                if any(n.type == NodeType.IFLOOP for n in rd_nodes) or len(R) >= len(frozenset().union(*cr.values())):
                    return None
                confined[g.fid] = (idx[0], R, frozenset().union(*cr.values()))
            sites.append(cs)
        if not sites or len(confined) != 1:
            return None
        gfid, (pidx, R, ALL) = next(iter(confined.items()))
        site_tmp = {cs.lvals[0]: cs for cs in sites if cs.lvals}
        site_names = {getattr(cs.op.lvalue, "name", None) for cs in sites}
        # tracked locals: every definition copies a selector result or another tracked local
        tracked = set()
        changed = True
        while changed:
            changed = False
            for nm, ds in M.defs.items():
                if nm in tracked or nm.startswith(("REF_",)):
                    continue
                if ds and all(isinstance(d, Assignment) and getattr(d.rvalue, "name", None) in (site_names | tracked)
                              or isinstance(d, InternalCall) and d in [c.op for c in sites] for d in ds):
                    tracked.add(nm)
                    changed = True
        tracked |= site_names

        def pred(v, depth=0):
            """{tracked local: (members when v is true, members when v is false)}."""
            name = getattr(v, "name", None)
            if depth > 12 or name is None or isinstance(v, Constant):
                return {}
            ds = M.defs.get(name, [])
            if len(ds) != 1:
                return {}
            d = ds[0]
            if isinstance(d, Binary) and d.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL):
                for a_, b_ in ((d.variable_left, d.variable_right), (d.variable_right, d.variable_left)):
                    k = self._enum_const(M, b_)
                    if getattr(a_, "name", None) in tracked and k is not None:
                        t, f = frozenset({k}) & ALL, ALL - {k}
                        return {a_.name: (t, f) if d.type == BinaryType.EQUAL else (f, t)}
                return {}
            if isinstance(d, Binary) and d.type in (BinaryType.ANDAND, BinaryType.OROR):
                l_, r_ = pred(d.variable_left, depth + 1), pred(d.variable_right, depth + 1)
                out = {}
                for x in set(l_) | set(r_):
                    lt, lf = l_.get(x, (ALL, ALL))
                    rt, rf = r_.get(x, (ALL, ALL))
                    out[x] = (lt & rt, lf | rf) if d.type == BinaryType.ANDAND else (lt | rt, lf & rf)
                return out
            if isinstance(d, Unary) and str(d.type).endswith("BANG"):
                return {x: (f, t) for x, (t, f) in pred(d.rvalue, depth + 1).items()}
            if isinstance(d, Assignment):
                return pred(d.rvalue, depth + 1)
            return {}
        # forward pass over the miner's nodes
        top = {x: ALL for x in tracked}
        IN = {M.f.entry_point: top} if M.f.entry_point is not None else {}
        work = [M.f.entry_point] if M.f.entry_point is not None else []
        OUT_T, OUT_F, OUT = {}, {}, {}

        def join(a, b):
            return {x: a.get(x, frozenset()) | b.get(x, frozenset()) for x in set(a) | set(b)}
        guard = 0
        while work and guard < 200000:
            guard += 1
            n = work.pop()
            st = dict(IN[n])
            for op in n.irs:
                lv = getattr(op, "lvalue", None)
                nm = getattr(lv, "name", None)
                if nm in tracked:
                    if op in [c.op for c in sites]:
                        st[nm] = ALL
                    elif isinstance(op, Assignment) and getattr(op.rvalue, "name", None) in tracked:
                        st[nm] = st.get(op.rvalue.name, ALL)
            outs = []
            if self._aborts(n, True):
                continue                    # a revert ends the path
            cop = next((o for o in n.irs if isinstance(o, Condition)), None)
            if cop is not None and len(n.sons) == 2:
                pr = pred(cop.value)
                stt = {x: (v & pr[x][0] if x in pr else v) for x, v in st.items()}
                stf = {x: (v & pr[x][1] if x in pr else v) for x, v in st.items()}
                outs = [(getattr(n, "son_true", None) or n.sons[0], stt), (getattr(n, "son_false", None) or n.sons[1], stf)]
            else:
                outs = [(y, st) for y in n.sons]
            for y, s_ in outs:
                if y is None:
                    continue
                old = IN.get(y)
                nw = s_ if old is None else join(old, s_)
                if old is None or nw != old:
                    IN[y] = nw
                    work.append(y)
        S = IN
        def deps_tracked(v, depth=0):
            """Tracked locals v's value is computed from (inside the miner's own operations)."""
            name = getattr(v, "name", None)
            if name in tracked:
                return {name}
            if depth > 12 or name is None or isinstance(v, Constant):
                return set()
            out = set()
            for d in M.defs.get(name, []):
                if isinstance(d, (InternalCall, LibraryCall, HighLevelCall, LowLevelCall)):
                    continue
                for r in getattr(d, "read", None) or []:
                    out |= deps_tracked(r, depth + 1)
            return out

        def outcomes(v, st):
            """How many outcomes v can take over the members of R still possible (per st)."""
            dt = deps_tracked(v)
            if not dt:
                return 1
            pr = pred(v)
            res = set()
            for x in dt:
                poss = R & st.get(x, ALL)
                t, f = pr.get(x, (ALL, ALL))
                for k in poss:
                    res |= ({True} if k in t else set()) | ({False} if k in f else set())
                if len(poss) > 1 and any(k in t and k in f for k in poss):
                    res |= {True, False}
            return len(res)

        def st_at(n):
            return S.get(n, top)
        # the operations whose outcome a choice within R can change, where they are computed
        relevant = set()
        for n in M.nodes:
            st = st_at(n)
            for op in n.irs:
                if isinstance(op, Condition):
                    continue
                lv = getattr(op, "lvalue", None)
                if isinstance(op, Assignment) and getattr(lv, "name", None) in tracked:
                    continue
                if isinstance(op, (Binary, Unary)) and getattr(lv, "name", "").startswith("TMP_") and \
                        (isinstance(op, Unary) or op.type in (BinaryType.EQUAL, BinaryType.NOT_EQUAL,
                                                               BinaryType.ANDAND, BinaryType.OROR)):
                    continue                # a part of a test: judged where the test is used
                rd = list(getattr(op, "read", None) or []) + list(getattr(op, "arguments", None) or [])
                if not any(deps_tracked(r) for r in rd):
                    continue
                if isinstance(op, (InternalCall, LibraryCall, HighLevelCall, LowLevelCall)) and \
                        any(outcomes(r, st) > 1 for r in rd):
                    self._midday_memo = None
                    return None             # the selection passed on: not followed here
                if lv is not None and any(outcomes(r, st) > 1 for r in rd):
                    x = self.val(M, lv)
                    if x is not None:
                        relevant.add(x)
        # the loop's back edges and what follows the loop
        loop_nodes = set()
        for h in (n for n in M.nodes if n.type == NodeType.IFLOOP):
            body_, st_ = set(), list(h.sons)
            while st_:
                y = st_.pop()
                if y in body_ or y is h:
                    continue
                body_.add(y)
                st_.extend(y.sons)
            loop_nodes |= {y for y in body_ if self._reaches(y, h)} | {h}
        cur = {nm for nm in tracked if not nm.startswith("TMP_")
               and any(getattr(d, "node", None) in loop_nodes for d in M.defs.get(nm, []))}
        if not loop_nodes or not cur:
            self._midday_memo = None
            return None                     # no dispatch loop carrying the selection: shape not met
        latches = [x for h in M.nodes if h.type == NodeType.IFLOOP for x in h.fathers if x in loop_nodes and x is not h]
        carried = any(R & S.get(x, top).get(v, ALL) for x in latches for v in cur) or not latches or not cur
        out_names = {getattr(cs.op.arguments[i_], "name", None) for cs in sites for i_, _o in cs.outs
                     if i_ < len(cs.op.arguments or [])}
        post, st_ = set(), [y for x in loop_nodes for y in x.sons if y not in loop_nodes]
        while st_:
            y = st_.pop()
            if y in post or y in loop_nodes:
                continue
            post.add(y)
            st_.extend(y.sons)
        for n in post:
            if n not in S:
                continue
            if any(R & S[n].get(v, ALL) for v in cur) and any(
                    getattr(r, "name", None) in out_names for op in n.irs for r in (getattr(op, "read", None) or [])
                    + list(getattr(op, "arguments", None) or [])):
                carried = True              # the selection's memory argument is read after the loop
        cut, extra = set(), defaultdict(set)
        for cs in sites:
            # the selector's own copy of the caller (reached through its parameter, as the chunk
            # facts' selector guard edges do) is the same guard
            cut.add((self._param_vids(self.flist[gfid])[pidx], sender))
            for lv in cs.lvals:
                cut.add((lv, sender))
            for _i, o in cs.outs:
                if not carried:
                    cut.add((o, sender))

        latch_acts = set()
        for x in latches:
            for v in cur:
                latch_acts |= S.get(x, top).get(v, ALL)

        def influenced(n, acts=None, src=None):
            """The selection's caller (or what a pass of the actions `src` brings back) can change
            what runs at node n of the miner: n can run in a pass of the loop whose selection may
            be in R (src; under `acts`, the actions a call there dispatches), in any later pass
            when such a pass can reach the loop's back edge, or after the loop. A pass whose
            selection is outside R never ran the guard, and a pass in R ends the loop (`carried` is
            False), so nothing else sees it."""
            src_ = R if src is None else src
            if n in post:
                return True
            if n not in loop_nodes:
                return False
            if src is not None and src_ & latch_acts:
                return True
            st = S.get(n, top)
            for v in cur:
                poss = src_ & st.get(v, ALL)
                if acts is not None:
                    poss &= acts
                if poss:
                    return True
            return False
        # dispatch targets encoded only where this iteration's action is RequestMidday
        mid = next((k for k in ALL if k.endswith(".RequestMidday")), None)
        enc = defaultdict(list)
        for n in M.nodes:
            for op in n.irs:
                if isinstance(op, Assignment) and isinstance(op.rvalue, Constant) and str(getattr(op.rvalue, "type", "")) == "bytes4":
                    enc[int(op.rvalue.value)].append(any(S.get(n, top).get(v, ALL) <= {mid} for v in cur))
        roots = set()
        if mid is not None:
            for cs in M.calls:
                cands = list(cs.callees)
                for inner in self.helper_sites.get(id(cs), ()):
                    cands += list(self.ctx_callees.get((id(inner), id(cs)), ()))
                for g in cands:
                    sig = getattr(g.f, "solidity_signature", None)
                    flags = enc.get(self.selector(sig)) if sig else None
                    if flags and all(flags):
                        roots.add(g.fid)
        # the actions each dispatch target runs under (the members possible where its selector
        # is encoded)
        acts_of = {}
        encs = defaultdict(set)
        for n in M.nodes:
            for op in n.irs:
                if isinstance(op, Assignment) and isinstance(op.rvalue, Constant) and str(getattr(op.rvalue, "type", "")) == "bytes4":
                    for v in cur:
                        encs[int(op.rvalue.value)] |= set(S.get(n, top).get(v, ALL))
        for cs in M.calls:
            cands = list(cs.callees)
            for inner in self.helper_sites.get(id(cs), ()):
                cands += list(self.ctx_callees.get((id(inner), id(cs)), ()))
            for g in cands:
                sig = getattr(g.f, "solidity_signature", None)
                a_ = encs.get(self.selector(sig)) if sig and cs.kind not in ("internal", "library") else None
                acts_of[(id(cs), g.fid)] = frozenset(a_) if a_ else None
        # the miner's bounty: the Coinflip credit of the caller's wallet ID after the loop
        bsites = [cs for cs in M.calls if cs.kind == "high" and getattr(getattr(cs.op, "function", None), "name", None)
                  in self.BOUNTY_SINKS and self._bounty_call_ok(M, cs.op)]
        self._midday_memo = {"miner": M, "sender": sender, "sites": sites, "R": R, "S": S, "tracked": tracked,
                             "relevant": relevant, "cut": cut, "extra": dict(extra), "carried": carried,
                             "midday_roots": roots, "selector": gfid, "acts_of": acts_of,
                             "bounty_sites": bsites, "bounty_roots": {g.fid for cs in bsites for g in cs.callees},
                             "cur": cur, "influenced": influenced}
        return self._midday_memo

    def _frame_fids(self, fi):
        """The functions of fi's call closure that run in fi's own call frame (internal, library
        and delegatecall edges): there msg.sender is fi's caller. In the rest of the closure it is
        the protocol contract that called into that frame."""
        memo = self.__dict__.setdefault("_frame_memo", {})
        if fi.fid in memo:
            return memo[fi.fid]

        def same_frame(cs):
            if cs.kind in ("internal", "library", "yul-delegatecall"):
                return True
            return cs.kind == "low" and str(getattr(cs.op, "function_name", "")) == "delegatecall"
        seen, stack = {fi.fid}, [fi.fid]
        while stack:
            g = self.flist[stack.pop()]
            for cs in g.calls:
                nxt = set()
                if not cs.ctx_dep and same_frame(cs):
                    nxt |= {h.fid for h in cs.callees}
                for inner in self.helper_sites.get(id(cs), ()):
                    if same_frame(inner) and same_frame(cs):
                        nxt |= {h.fid for h in self.ctx_callees.get((id(inner), id(cs)), ())}
                for y in nxt - seen:
                    seen.add(y)
                    stack.append(y)
        memo[fi.fid] = frozenset(seen)
        return memo[fi.fid]

    def _crank_selection_view(self, fi, chunk, mode):
        """The crank's slices with the selection's caller followed per use (_midday_selection):
        mode "main" leaves out the functions only the RequestMidday dispatch targets reach (with
        the arguments their calls bind and the caller reads their results carry back into the
        miner, which a RequestMidday pass hands only to the loop's exit); mode "midday" covers
        those targets' closure. None when the selection's shape is not met."""
        sel = self._midday_selection()
        if sel is None:
            return None
        E = self.entry_closure(fi)
        M = sel["miner"]
        if M.fid not in E:
            return None
        roots = set(sel["midday_roots"]) & E
        broots = set(sel["bounty_roots"]) & E
        succ = self._succ_ctx()

        def bfs(starts, stop=frozenset()):
            seen, st = set(starts), list(starts)
            while st:
                x = st.pop()
                for y in succ.get(x, ()):
                    if y in E and y not in seen and y not in stop:
                        seen.add(y)
                        st.append(y)
            return seen
        rcl = bfs(roots)
        bcl = bfs(broots)
        X = (rcl | bcl) - bfs([fi.fid], stop=frozenset(roots | broots)) if roots | broots else set()
        cut = set(sel["cut"])
        if mode == "main":
            # the bounty credit's own arguments (the caller's wallet ID, the reward) bind only in
            # the bounty view, also where its callee is shared with other crank paths
            for cs in sel["bounty_sites"]:
                for (gi, i, var) in cs.bindings:
                    pv = self._param_vids(gi)[i]
                    if var is None:
                        for a_ in cs.args:
                            cut |= {(pv, y) for y in a_ if y is not None}
                        continue
                    x = self.val(cs.fi, var)
                    if x is not None:
                        cut.add((pv, cs.fi.whole.get(x, x)))
            Lrm = {self.V[k] for k in (("SV", "msg.sender", f) for f in X) if k in self.V}
            for x in range(len(self.Vk)):
                k = self.Vk[x]
                if len(k) > 1 and k[1] == M.fid:
                    for y in self.bwd.get(x, ()) & Lrm if isinstance(self.bwd.get(x), set) else ():
                        cut.add((x, y))
            for f in X:
                g = self.flist[f]
                for cs in g.calls:
                    for (gi, i, var) in cs.bindings:
                        if gi.fid in X:
                            continue
                        pv = self._param_vids(gi)[i]
                        if var is None:
                            for a_ in cs.args:
                                cut |= {(pv, y) for y in a_ if y is not None}
                            continue
                        x = self.val(cs.fi, var)
                        if x is not None:
                            cut.add((pv, cs.fi.whole.get(x, x)))
            for g in self.flist:
                for cs in g.calls:
                    for (gi, i, efi, var) in cs.xbindings:
                        if efi.fid in X and gi.fid not in X:
                            x = self.val(efi, var)
                            if x is not None:
                                cut.add((self._param_vids(gi)[i], efi.whole.get(x, x)))
        # a call into another frame (not a delegatecall), and any call made outside the crank's
        # own frame, runs with a protocol contract as msg.sender: the callee's reads of it,
        # carried back in the call's result or success flag, are never the crank's caller
        own = self._frame_fids(fi)
        for f in E:
            for cs in self.flist[f].calls:
                if f in own and (cs.kind in ("internal", "library", "yul-delegatecall") or (
                        cs.kind == "low" and str(getattr(cs.op, "function_name", "")) == "delegatecall")):
                    continue
                passed = {x for a in cs.args for x in a}
                for lv in list(cs.lvals) + ([cs.ok_vid] if cs.ok_vid is not None else []):
                    for y in self.bwd.get(lv, ()):
                        k = self.Vk[y]
                        # (a caller the crank's frame passes into the call as an argument stays:
                        # the callee hands it back)
                        if k[0] == "SV" and len(k) > 2 and k[1] == "msg.sender" and not (k[2] in own and y in passed):
                            cut.add((lv, y))
        # per-target dispatch results: a leaf only some dispatch targets' summaries bring back
        # (their reads, revert conditions and results) reaches the miner only through the passes
        # that dispatch them; it is cut from the shared result and success flag and added where
        # such a pass can run (`influenced` with those actions)
        spec = defaultdict(set)
        for cs in M.calls:
            cands = list(cs.callees)
            for inner in self.helper_sites.get(id(cs), ()):
                cands += list(self.ctx_callees.get((id(inner), id(cs)), ()))
            if len(cands) < 2 or not any(sel["acts_of"].get((id(cs), g.fid)) for g in cands):
                continue
            own = {}
            for g in cands:
                c_ = set(self.RevDeps.get(g.fid, set()))
                for pos in range(self.nret(g)):
                    c_ |= self.RetDeps.get((g.fid, pos), set())
                c_ = self._subst_reads(c_, cs, g) if c_ else set()
                own[g.fid] = c_ | {self._tracked_leaf(x) for x in c_}
            common = {x for a in cs.args for x in a} | set(cs.target_vids) | set(cs.value_vid)
            # leaves the call site adds itself (the forwarded gas, outside state, getters)
            common |= {self.vid(("SV", "gasleft"))} | set(cs.getters) | {
                x for x in range(len(self.Vk)) if self.Vk[x][0] == "S" and self.Vk[x][1] == "EXT"}
            for lv in list(cs.lvals) + ([cs.ok_vid] if cs.ok_vid is not None else []):
                for y in self.bwd.get(lv, ()):
                    if not self._is_leaf(y) or y in common:
                        continue
                    yb = getattr(self, "rs_base", {}).get(y, y)
                    owners = [g for g in cands if y in own[g.fid] or yb in own[g.fid]]
                    if not owners or len(owners) == len(cands) or not all(
                            sel["acts_of"].get((id(cs), g.fid)) for g in owners):
                        continue
                    cut.add((lv, y))
                    for g in owners:
                        spec[y] |= set(sel["acts_of"][(id(cs), g.fid)])
        extra = defaultdict(set)
        for k_, v_ in (chunk[5] or {}).items():
            extra[k_] |= set(v_)
        for k_, v_ in sel["extra"].items():
            extra[k_] |= set(v_)
        # (the sources of the cut and added edges: a cut edge's target is a leaf here)
        reach_add = {x for (x, _w) in cut} | set(sel["extra"])
        return {"miner": M, "influenced": sel["influenced"], "acts_of": sel["acts_of"], "sender": sel["sender"],
                "spec": {y: frozenset(a) for y, a in spec.items()},
                "exclude": frozenset(X) if mode == "main" else frozenset(),
                # (the memory-argument round trips that only merge other callers' arguments are no
                # flow in either slice)
                "full": (set(), cut | getattr(self, "_spurious_back", set()), {}, {},
                         reach_add | {x for (x, _w) in getattr(self, "_spurious_back", set())},
                         {k_: set(v_) for k_, v_ in sel["extra"].items()}),
                "chunk": (chunk[0], chunk[1] | cut, {}, {}, set(chunk[4]) | reach_add, dict(extra)),
                "visit": (E - X) if mode == "main" else (rcl if mode == "midday" else bcl)}

    def _write_leaf_view(self, fi, name, crank, frame, sv, chunk, input_names, entry_fi):
        """One entry's write leaves (see _write_leaves) over sv["visit"] (else its closure)."""
        res = {}
        ctl_state = None
        ch = sv["chunk"] if sv else chunk
        visit = sv["visit"] if sv else self.entry_closure(fi)
        for fid in sorted(visit):
            g = self.flist[fid]
            for w in g.writes:
                info = self._winfo.get(id(w))
                if info is None:
                    continue
                tnames = {self.var_name(t) for t in info["targets"]}
                if not crank:
                    tnames &= input_names
                if not tnames:
                    continue
                roles = self._write_roles(w, leaves=True)
                if ctl_state is None:
                    ctl_state = self._write_controls(fi, ch if crank else None, sv)
                abort_of, path_bits, pointer, bits_of = ctl_state
                abort_bits = abort_of(fid)
                pb, pu, pa = path_bits(fid)
                cv, bv, cu = self._ctrl_cond_vids_core(g, w[4]) if crank else (
                    *self._ctrl_cond_vids(g, w[4])[:1], set(), self._ctrl_cond_vids(g, w[4])[1])
                wa = (0, 0)
                if sv and fid == sv["miner"].fid:
                    cv, bv, av = self._miner_site_conds(None, (), cv, bv, sv, node=w[4], split=True)
                    if set(av) - set(cv):
                        wa = bits_of(set(av) - set(cv))
                if sv and fid == sv["miner"].fid:
                    if sv["influenced"](w[4]):
                        cv = set(cv) | {sv["sender"]}
                    cv = set(cv) | {y for y, a in sv["spec"].items() if sv["influenced"](w[4], None, a)}
                wb = bits_of(cv)
                if bv - set(cv):
                    wb = (wb[0] | bits_of(bv - set(cv))[0], wb[1])
                cfull = abort_bits[0] | pb[0] | wb[0] | pa[0] | wa[0]
                ccut = abort_bits[1] | pb[1] | wb[1]
                cnames = "unknown" if (pointer or pu or cu) else self._leaf_names(self._decode(ccut), {fid}, entry_fi, name, frame)
                anames = self._leaf_names(self._decode(pa[1] | wa[1]), {fid}, entry_fi, name, frame) \
                    if (pa[1] | wa[1]) else set()
                allfull, allcut = cfull, ccut | pa[1] | wa[1]
                for tn in tnames:
                    cur = res.setdefault(tn, {"key": set(), "value": set(), "control": set(), "chunk": set()})
                    if cur == "unknown":
                        continue
                    if roles is None:
                        res[tn] = "unknown"
                        continue
                    for part, ops in (("key", roles[0]), ("value", roles[1])):
                        bits = full = 0
                        for x in ops:
                            full |= self._slice_bits_cut(x, *sv["full"]) if sv else self._slice_bits(x)
                            bits |= self._slice_bits_cut(x, *ch) if crank else self._slice_bits(x)
                        allfull |= full
                        allcut |= bits
                        cur[part] |= self._leaf_names(self._decode(bits), {fid}, entry_fi, name, frame)
                    if cnames == "unknown" or cur["control"] == "unknown":
                        cur["control"] = "unknown"
                    else:
                        cur["control"] |= cnames
                    if crank and anames:
                        cur.setdefault("admission", set()).update(anames)
                    if crank:
                        cur["chunk"] |= self._leaf_names(self._decode(allfull & ~allcut), {fid}, entry_fi, name, frame)
                        cur.setdefault("abort", set()).update(
                            self._leaf_names(self._decode(getattr(abort_of, "whole", 0)), {fid}, entry_fi, name, frame))
        for v in res.values():
            if v != "unknown" and "admission" in v and v["control"] != "unknown":
                # a guard leaf that also keys, fills or decides the write is listed there
                v["admission"] -= set(v["key"]) | set(v["value"]) | set(v["control"])
            if v != "unknown" and "abort" in v and v["control"] != "unknown":
                # an input that also keys, fills or decides the write is listed there
                v["abort"] -= set(v["key"]) | set(v["value"]) | set(v["control"]) | set(v.get("admission", ()))
        return res

    def _early_return_param(self, g):
        """(parameter index, nodes run only past the early return) when g starts with
        `if (p != 0) return p;` (an ID given is used as is), else None."""
        e = g.f.entry_point
        n = e
        while n is not None and n.type in (NodeType.ENTRYPOINT,) and len(n.sons) == 1:
            n = n.sons[0]
        if n is None or n.type != NodeType.IF:
            return None
        cop = next((o for o in n.irs if isinstance(o, Condition)), None)
        bop = next((o for o in n.irs if isinstance(o, Binary) and cop is not None and o.lvalue is cop.value), None)
        if bop is None or bop.type not in (BinaryType.NOT_EQUAL, BinaryType.EQUAL):
            return None
        a_, b_ = bop.variable_left, bop.variable_right
        if isinstance(a_, Constant):
            a_, b_ = b_, a_
        if not (isinstance(b_, Constant) and str(b_.value) == "0") or getattr(a_, "name", None) not in g.params:
            return None
        ret_arm = n.son_true if bop.type == BinaryType.NOT_EQUAL else n.son_false
        rest = n.son_false if bop.type == BinaryType.NOT_EQUAL else n.son_true
        rop = next((o for o in (ret_arm.irs if ret_arm is not None else []) if isinstance(o, Return)), None)
        if rop is None or [getattr(v, "name", None) for v in rop.values][:1] != [a_.name]:
            return None
        dead, st = set(), [rest]
        while st:
            y = st.pop()
            if y is None or y in dead or y is ret_arm:
                continue
            dead.add(y)
            st.extend(y.sons)
        return g.params.index(a_.name), dead

    def _nonzero_in(self, fi, var, frame, depth=0):
        """var is never zero where fi runs in the frame: a nonzero constant, a parameter every
        call from the frame passes such a value, a copy of one, or what a function with an early
        return of a nonzero ID (_early_return_param) hands back for one."""
        if depth > 6 or var is None:
            return False
        if isinstance(var, Constant):
            return str(var.value) not in ("0", "False")
        if isinstance(var, StateVariable) and var.is_constant:
            v_ = getattr(var.expression, "value", None)
            return v_ is not None and str(v_) not in ("0",)
        name = getattr(var, "name", None)
        if name in fi.params:
            j = fi.params.index(name)
            sites = [cs for cs in self._callers_of().get(fi.fid, ()) if cs.fi.fid in frame
                     and cs.kind in ("internal", "library")]
            return bool(sites) and all(j < len(cs.op.arguments) and self._nonzero_in(cs.fi, cs.op.arguments[j], frame, depth + 1)
                                       for cs in sites)
        ds = fi.defs.get(name, []) if name else []
        if not ds:
            return False
        for d in ds:
            if isinstance(d, (Assignment, TypeConversion)):
                src = d.rvalue if isinstance(d, Assignment) else d.variable
                if not self._nonzero_in(fi, src, frame, depth + 1):
                    return False
            elif isinstance(d, InternalCall):
                g = self.finfo.get(id(d.function))
                er = self._early_return_param(g) if g is not None else None
                if er is None or not self._nonzero_in(fi, d.arguments[er[0]], frame, depth + 1):
                    return False
            elif isinstance(d, Unpack):
                return False
            else:
                return False
        return True

    def _dead_sender_fids(self, fi):
        """Functions of fi's own frame whose msg.sender reads lie past an early return of a
        nonzero ID that every call from the frame takes (`_registerCallerAccount(GNRUS_WALLET_ID,
        ..)`: the caller is never registered there)."""
        frame = self._frame_fids(fi)
        out = set()
        for f in frame:
            g = self.flist[f]
            er = self._early_return_param(g)
            if er is None:
                continue
            j, dead = er
            reads = {n for n in g.nodes for op in n.irs
                     if any(isinstance(r, SolidityVariable) and r.name == "msg.sender"
                            for r in (getattr(op, "read", None) or []))}
            if not reads or not reads <= dead:
                continue
            sites = [cs for cs in self._callers_of().get(f, ()) if cs.fi.fid in frame]
            if sites and all(cs.kind in ("internal", "library") and j < len(cs.op.arguments)
                             and self._nonzero_in(cs.fi, cs.op.arguments[j], frame) for cs in sites):
                out.add(f)
        return out

    def _leaf_names(self, leaves, fids, entry_fi, only_entry=None, frame=None):
        """Input names of slice leaves; calldata only of entries whose transaction can run fids
        (with `only_entry`, only that entry's: a write runs in its writer's transaction). With
        `frame` ((closure, own-frame fids) of the writer), msg.sender read by a function that runs
        only in another frame of the writer's closure is the protocol contract calling that frame:
        a fixed address, no input; one read by a function outside the closure never runs in the
        writer's transaction (it reaches the slice only through another caller's argument)."""
        out = set()
        for v in leaves:
            k = self.Vk[v]
            if k[0] in ("S", "RS"):
                out.add(self.var_name(v if k[0] == "S" else k[1]))
            elif k[0] == "SV":
                if k[1] == "msg.value" and len(k) == 2 and frame is not None:
                    continue                # the frame-bound value stands for it (_value_edges)
                if k[1] == "msg.value" and len(k) > 2 and frame is not None:
                    efi_ = entry_fi.get(only_entry) if only_entry else None
                    if efi_ is None or k[2] != efi_.fid:
                        continue            # another entry's value: never this transaction's
                    out.add("SV:msg.value")
                    continue
                if frame is not None and len(k) > 2 and k[2] not in frame[1]:
                    # another frame of the closure (a protocol contract's call), or a function
                    # outside the closure (reached only through another caller's argument: it
                    # never runs in this transaction)
                    continue
                out.add("SV:" + k[1])
            elif k[0] == "CD":
                if only_entry is not None and k[1] != only_entry:
                    continue
                efi = entry_fi.get(k[1])
                if efi is None or self.entry_closure(efi) & set(fids):
                    out.add(f"CALLDATA:{k[1]}#{k[2]}")
        return out

    CMP_OPS = {BinaryType.EQUAL: "==", BinaryType.NOT_EQUAL: "!=", BinaryType.LESS: "<",
               BinaryType.GREATER: ">", BinaryType.LESS_EQUAL: "<=", BinaryType.GREATER_EQUAL: ">="}

    def _cmp_of(self, fi, var, depth=0):
        """(operator, left, right, negated) when var is one comparison, through `!` and copies and
        with a single definition at each step; else None."""
        name = getattr(var, "name", None)
        if depth > 8 or name is None or isinstance(var, (Constant, StateVariable)):
            return None
        defs = fi.defs.get(name, [])
        # the one definition must cover every use (`bool c; if (w) c = x > K;` reads the zero too)
        if len(defs) != 1 or name in fi.params or self._uncovered_use(fi, name):
            return None
        d = defs[0]
        if isinstance(d, Binary) and d.type in self.CMP_OPS:
            return (self.CMP_OPS[d.type], d.variable_left, d.variable_right, False)
        if isinstance(d, Assignment):
            return self._cmp_of(fi, d.rvalue, depth + 1)
        if isinstance(d, Unary) and str(d.type).endswith("BANG"):
            r = self._cmp_of(fi, d.rvalue, depth + 1)
            return None if r is None else (r[0], r[1], r[2], not r[3])
        return None

    def _logic_of(self, fi, var):
        """("&&" or "||", left, right, negated) when var is one conjunction or disjunction (through
        `!` and copies with a single definition); its sides are the two operands as wholes."""
        name = getattr(var, "name", None)
        if name is None or isinstance(var, (Constant, StateVariable)) or name in fi.params:
            return None
        defs = fi.defs.get(name, [])
        if len(defs) != 1 or self._uncovered_use(fi, name):
            return None
        d = defs[0]
        if isinstance(d, Binary) and d.type in (BinaryType.ANDAND, BinaryType.OROR):
            return ("&&" if d.type == BinaryType.ANDAND else "||", d.variable_left, d.variable_right, False)
        if isinstance(d, Assignment):
            return self._logic_of(fi, d.rvalue)
        if isinstance(d, Unary) and str(d.type).endswith("BANG"):
            r = self._logic_of(fi, d.rvalue)
            return None if r is None else (r[0], r[1], r[2], not r[3])
        return None

    def _side(self, fi, v, name_of):
        """Facts of one comparison operand: identity inputs, inputs mixed into word data on its
        data path, its taint level and whether word data reaches it through data edges."""
        x = self.val(fi, v) if v is not None else None
        if x is None:
            return {"const": True, "inputs": [], "mixed": [], "level": None, "word_data": False, "word_free": True}
        leaves = self._decode(self._slice_bits(x))
        mixed = self.mixed_inputs({"operands": {x}})
        return {"const": False, "inputs": sorted(name_of(leaves)), "mixed": sorted(name_of(mixed)),
                "level": self.tainted.get(x), "word_data": x in self.data_tainted,
                "word_free": self.tainted.get(x) is None}

    def _operands(self, d, name_of):
        """Comparison sides of a branch, control or require decision, or "unknown" when a site's
        condition is not one comparison (a conjunction, a stored flag, a call result, a `try`)."""
        if d["kind"] not in ("branch", "control", "require") or not d.get("condops"):
            return "unknown"
        merged = None
        R = {None: 0, "Q": 1, "S": 2, "W": 3}
        for (fid, op, k) in d["condops"]:
            fi = self.flist[fid]
            if k in ("try", "split"):
                return "unknown"
            cvar = op.value if isinstance(op, Condition) else (op.arguments[0] if op.arguments else None)
            if cvar is None:
                return "unknown"
            r = self._cmp_of(fi, cvar) or self._logic_of(fi, cvar)
            if r is None:
                # a truth test of one value (a flag, a call's result, a stored bool): the value is
                # the left side, the right a constant
                r = ("truth", cvar, None, False)
            cur = {"op": r[0], "negated": r[3], "left": self._side(fi, r[1], name_of),
                   "right": self._side(fi, r[2], name_of)}
            if merged is None:
                merged = cur
                continue
            if (merged["op"], merged["negated"]) != (cur["op"], cur["negated"]):
                return "unknown"
            for sd in ("left", "right"):
                a, b = merged[sd], cur[sd]
                a["const"] = a["const"] and b["const"]
                a["inputs"] = sorted(set(a["inputs"]) | set(b["inputs"]))
                a["mixed"] = sorted(set(a["mixed"]) | set(b["mixed"]))
                a["level"] = a["level"] if R[a["level"]] >= R[b["level"]] else b["level"]
                a["word_data"] = a["word_data"] or b["word_data"]
                a["word_free"] = a["word_free"] and b["word_free"]
        return merged

    def facts(self):
        D = self.decisions()
        W = self.writers()
        cls = {f"{k}.{fi.f.full_name}": c for k, fi, c in self.entry_list}
        player = {e for e, c in cls.items() if c == "PLAYER"}
        self._stage("decisions")
        self._crank_fids_memo = self._crank_fids()
        reqs = self.requests()
        self._ctx = None
        self.contexts()
        self._stage("contexts")
        decisions = []
        ids = defaultdict(int)
        input_writers = {}
        entry_fi = {f"{k}.{fi.f.full_name}": fi for k, fi, c in self.entry_list}
        # functions some state-changing entry's transaction can run
        stateful = set()
        for k, fi, c in self.entry_list:
            stateful |= self.entry_closure(fi)
        crank_fns = set()
        for k, fi, c in self.entry_list:
            if f"{k}.{fi.f.full_name}" in self.CRANK_ENTRIES:
                crank_fns |= self.entry_closure(fi)
        cd_reach = self._calldata_reach(entry_fi)
        ctl = self._controls(D)
        arms = self._swallow_arm_facts()
        msink_dec, msink_store = self._meter_sinks(D)
        clocal = self._chunk_local_facts(D)
        self._stage("swallow arms")
        req_keys = sorted(reqs)
        index_of = {id(d): i for i, d in enumerate(D)}
        id_of = {}
        written_inputs = set()
        for d in sorted(D, key=lambda d: (d["file"], d["function"], d["line"], d["kind"], d["text"])):
            base = f"{d['file']}::{d['function']}::{d['kind']}::{d['text']}"
            ids[base] += 1
            did = base if ids[base] == 1 else f"{base}#{ids[base]}"
            id_of[index_of[id(d)]] = len(decisions)     # position in the facts' decision list

            def name_of(leaves, d=d):
                out_ = set()
                for v in leaves:
                    k = self.Vk[v]
                    if k[0] in ("S", "RS"):
                        out_.add(self.var_name(v if k[0] == "S" else k[1]))
                    elif k[0] == "SV":
                        out_.add("SV:" + k[1])
                    elif k[0] == "CD":
                        efi = entry_fi.get(k[1])
                        if efi is None or self.entry_closure(efi) & set(d["fids"]):
                            out_.add(f"CALLDATA:{k[1]}#{k[2]}")
                return out_
            names, sides, rmask, lreaders = set(), defaultdict(set), {}, defaultdict(set)
            key_in = {self._leaf_name(v) for v in self.key_inputs(d)} - {None}
            mix_in = {self._leaf_name(v) for v in self.mixed_inputs(d)} - {None}
            data_in = {self._leaf_name(v) for v in self.data_inputs(d)} - {None}
            leaves = self.identity_inputs(d)
            cont = {self.var_name(v) for v in d.get("containers", ())}
            for v in leaves:
                k = self.Vk[v]
                if k[0] in ("S", "RS"):
                    sv = v if k[0] == "S" else k[1]
                    nm = self.var_name(sv)
                    if k[0] == "RS" and sv in self.side_tracked:
                        sides[nm] |= self.expand_labels({l for l in k[2] if not l.startswith("rm:")})
                    # a plain storage leaf (a getter's whole value) delivers every bit
                    ms = [self.chain_mask(l) for l in k[2] if l.startswith("rm:")] if k[0] == "RS" else [self.ALLB]
                    if k[0] == "RS":
                        for l in k[2]:
                            if l.startswith("rm:len@"):
                                lreaders[nm].add(l[len("rm:len@"):])
                    m = None if not ms or None in ms else sum_or(ms)
                    rmask[nm] = None if m is None or rmask.get(nm, 0) is None else rmask.get(nm, 0) | m
                    if nm not in input_writers:
                        ws = sorted(W.get(sv, ()))
                        input_writers[nm] = {"all": ws, "player": [w for w in ws if w in player or w.startswith("ANY.")]}
                elif k[0] == "SV":
                    nm = "SV:" + k[1]
                    amb = self.AMBIENT.get(k[1], "ANY.ambient")
                    # the chain ID is fixed for a deployment: no player sets it
                    input_writers.setdefault(nm, {"all": [amb], "player": [] if k[1] in self.FIXED_SV else [amb]})
                elif k[0] == "CD":
                    # an entry's calldata reaches only decisions in its own transaction's call closure
                    efi = entry_fi.get(k[1])
                    if efi is not None and not (self.entry_closure(efi) & set(d["fids"])):
                        continue
                    nm = f"CALLDATA:{k[1]}#{k[2]}"
                    input_writers.setdefault(nm, {"all": [k[1]], "player": [k[1]]})
                else:
                    continue
                names.add(nm)
                written_inputs |= set(input_writers[nm]["player"])
            wins = sorted({",".join(sorted(w)) for w in self.windows(d)})
            nc_bits = 0
            for x in d["operands"]:
                nc_bits |= self._slice_bits_nc(x)
            chunk_only = names - name_of(self._decode(nc_bits))
            extra = {}
            if d["kind"] == "store":
                extra["amount_sink"] = self._amount_sink(d)
                extra["_cont"] = cont
            elif d["kind"] == "outside-call-arg":
                extra["amount_arg"] = self._amount_arg(d)
            decisions.append({"id": did, "function": d["function"], "file": d["file"], "line": d["line"],
                              "kind": d["kind"], "text": d["text"], "level": d["level"], "inputs": sorted(names),
                              "sides": {k: sorted(v) for k, v in sorted(sides.items())}, "windows": wins,
                              "selector_inputs": sorted(key_in & names),
                              "mixed_inputs": sorted(mix_in & names),
                              "data_inputs": sorted(data_in & names),
                              "reads_word": bool(leaves & self._src_vids),
                              "view_only": not (set(d["fids"]) & stateful),
                              "length_readers": {v: sorted(r) for v, r in sorted(lreaders.items()) if v in names},
                              "crank_reach": bool(set(d["fids"]) & crank_fns),
                              "calldata_reach": sorted(nm for nm in names if nm.startswith("CALLDATA:")
                                                       and any(x in cd_reach.get(nm, ()) for x in d["operands"])),
                              "read_masks": {v: ("?" if m is None else f"{m:x}") for v, m in sorted(rmask.items())},
                              "containers": sorted(cont & names),
                              "operands_cmp": self._operands(d, name_of),
                              **self._roles(d, name_of),
                              "chunk_break_inputs": sorted(chunk_only),
                              # every request's word lands in the one slot rngWordCurrent: which
                              # request a word answered is state, so each may be consumed here
                              "window_requests": list(req_keys),
                              **extra,
                              "_ctl": index_of[id(d)]})
        # a container a word-level decision reads (other than an accumulation into it) is a selector
        # input, not an amount
        conts = {j: e.pop("_cont", set()) for j, e in enumerate(decisions)}
        wread = set()
        for j, e in enumerate(decisions):
            if e["level"] in ("W", "S"):
                wread |= set(e["inputs"]) - conts[j]
        for j, e in enumerate(decisions):
            if e["kind"] == "store" and e.get("amount_sink") is True and conts[j] & wread:
                e["amount_sink"] = "unknown"
        meter_sinks = {"decisions": sorted(id_of[i] for i in msink_dec), "storage": msink_store}
        for i, e in enumerate(D):
            pe = decisions[id_of[i]]
            pe["chunk_local_reach"] = sorted(clocal["reach"].get(i, ()))
            pe["chunk_miner_roles"] = dict(sorted(clocal["miner_roles"].get(i, {}).items()))
            pe["chunk_stop_workers"] = sorted(clocal["stops"].get(i, ()))
            pe["chunk_run_workers"] = sorted(clocal["runs"].get(i, ()))
        for e in decisions:
            i = e.pop("_ctl")
            c = ctl.get(i)
            if c is None:
                e["controls"], e["controls_writes"] = [], []
            elif c[3]:
                e["controls"], e["controls_writes"] = "unknown", "unknown"
            else:
                e["controls"] = sorted(id_of[j] for j in c[0])
                e["controls_writes"] = sorted({self.var_name(v) for v in c[1]} | c[2])
        # a store a branch decides runs on only some of its outcomes or with a value it chooses;
        # proving the value and the run the same on every outcome is not attempted (never false)
        od = defaultdict(dict)
        for i, e in enumerate(decisions):
            if isinstance(e["controls"], list):
                for j in e["controls"]:
                    if decisions[j]["kind"] == "store":
                        od[j][str(i)] = True
        for j, e in enumerate(decisions):
            if e["kind"] == "store":
                e["outcome_dependent"] = {k: od[j][k] for k in sorted(od.get(j, {}), key=int)}
        self._stage("slices and windows")
        input_names = set(input_writers)
        tracked = {self.var_name(x) for x in self.side_tracked}
        wfacts, nocrank, wsides, complete, greads, wkinds = {}, {}, {}, {}, {}, {}
        for key, fi, c in self.entry_list:
            if c != "PLAYER":
                continue
            name = f"{key}.{fi.f.full_name}"
            fx, nc, labs, ok = self.writer_facts(fi)
            wfacts[name] = {self.var_name(v): sorted(f) for v, f in fx.items() if self.var_name(v) in input_names}
            nocrank[name] = sorted(self.var_name(v) for v in nc if self.var_name(v) in input_names)
            wsides[name] = {self.var_name(v): sorted(l) for v, l in labs.items() if self.var_name(v) in input_names}
            wkinds[name] = {}
            for v, kd in self._last_write_kinds.items():
                nm = self.var_name(v)
                if nm in input_names:
                    k2 = wkinds[name].setdefault(nm, {"append": False, "once": 0, "mask": 0, "unknown": False})
                    k2["append"] |= kd["append"]
                    k2["once"] |= kd["once"]
                    k2["mask"] |= kd["mask"]
                    k2["unknown"] |= kd["unknown"]
            for nm, k2 in wkinds[name].items():
                k2["once"] = f"{k2['once']:x}"
                k2["mask"] = f"{k2['mask']:x}"
            complete[name] = ok
            eg = self.entry_guards(fi)
            greads[name] = {self.var_name(v): sorted(self.var_name(x) for x in g) for v, g in eg.items()
                            if self.var_name(v) in input_names and g}
        self._stage("writer facts")
        entries = []
        for key, fi, c in self.entry_list:
            name = f"{key}.{fi.f.full_name}"
            entries.append({"entry": name, "class": c, "signature": fi.f.solidity_signature,
                            "contract": key, "writes_input": name in written_inputs,
                            "payable": bool(fi.f.payable)})
        srcs = [{k: v for k, v in s.items() if k != "vid"} for s in self.source_list]
        # the phase of the rng cycle each miner action runs in (_action_phases), the phases of each
        # crank-written variable's writers, and per decision the phases of the passes reaching it
        outside = [(fi, "PLAYER" if c == "PLAYER" else "ROLE") for k, fi, c in self.entry_list
                   if (c == "PLAYER" or "ROLE:" in str(c)) and f"{k}.{fi.f.full_name}" not in self.CRANK_ENTRIES
                   and not (fi.f.view or fi.f.pure)]
        pf = self._phase_facts(D, decisions, input_writers, outside)
        if pf is not None:
            for i_, ph in pf[3].items():
                if i_ in id_of:
                    decisions[id_of[i_]]["action_phases"] = ph
        return {
            "version": FACTS_VERSION,
            "sources": srcs,
            "other_entropy": self.other_entropy(),
            "entries": entries,
            "decisions": decisions,
            "inputs": {k: {"all": v["all"], "player": v["player"]} for k, v in sorted(input_writers.items())},
            "writer_facts": wfacts,
            "write_leaves": self._write_leaves(input_names, entry_fi),
            "midday_writes": dict(getattr(self, "_midday_out", {})),
            "gas_routes": dict(sorted(getattr(self, "_gas_routes_out", {}).items())),
            "selection_conflicts": dict(sorted(getattr(self, "_selection_conflicts", {}).items())),
            "action_phase": pf[0] if pf else {},
            "var_writer_phases": pf[1] if pf else {},
            "in_window_guard_leaves": pf[2] if pf else {},
            "bounty_writes": dict(getattr(self, "_bounty_out", {})),
            "swallow_sites": dict(sorted(self.swallow.items())),
            "swallow_arm": arms,
            "chunk_stop_arms": self._stop_arms,
            "meter_sinks": meter_sinks,
            "chunk_heads": clocal["heads"],
            "chunk_head_workers": clocal["head_workers"],
            "nocrank_writes": nocrank,
            "write_sides": wsides,
            "write_kinds": wkinds,
            "writer_complete": complete,
            "writer_guard_reads": greads,
            "requests": reqs,
            "side_tracked": sorted(tracked),
            "latches": {"GAME.gameOver": self._latch_set_only("GAME", "gameOver")},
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

    CRANK_ENTRIES = {"GAME.mineRun(uint32)", "GAME.minerAction()", "SDGNRS.gameAdvance(uint32)"}

    def _calldata_reach(self, entry_fi):
        """{CALLDATA input name: values its leaf reaches inside its own entry's call closure}: a
        forward walk over the slice edges that stays in functions of that closure and stops at
        storage, block and caller values."""
        fwd = self._fwd_slice
        if fwd is None:
            fwd = defaultdict(set)
            for dst, srcs in self.bwd.items():
                for x in srcs:
                    fwd[x].add(dst)
            self._fwd_slice = fwd
        out = {}
        for key, cd in list(self.V.items()):
            if key[0] != "CD":
                continue
            efi = entry_fi.get(key[1])
            if efi is None:
                continue
            clos = self.entry_closure(efi)
            seen, stack = {cd}, [cd]
            while stack:
                x = stack.pop()
                for y in fwd.get(x, ()):
                    if y in seen:
                        continue
                    k = self.Vk[y]
                    if k[0] in ("S", "RS", "SV", "CD"):
                        continue
                    if k[0] in ("L", "R", "T") and isinstance(k[1], int) and k[1] not in clos:
                        continue
                    seen.add(y)
                    stack.append(y)
            out[f"CALLDATA:{key[1]}#{key[2]}"] = seen
        return out

    def _ctx_closure(self, fid):
        """Functions reached from fid entered with its own signature, call contexts respected."""
        memo = self.__dict__.setdefault("_ctxc_memo", {})
        if fid in memo:
            return memo[fid]
        start = (fid, self.flist[fid].f.solidity_signature, None)
        seen, stack = {start}, [start]
        while stack:
            f, sig, hs = stack.pop()
            for cs in self.flist[f].calls:
                for g, s2, h2 in self.callees_in_ctx(cs, sig, hs):
                    st = (g.fid, s2, h2)
                    if st not in seen:
                        seen.add(st)
                        stack.append(st)
        memo[fid] = {x[0] for x in seen}
        return memo[fid]

    def entry_closure(self, fi):
        """Functions an entry reaches, with call contexts respected (forwarded calldata reaches
        only the callee of the entry's own selector; a dispatch helper only its site's targets; a
        boolean literal passed to a callee prunes the arm of its `if (p)` that it never takes:
        _const_dead_nodes)."""
        memo = self._closure_memo.get(fi.fid)
        if memo is not None:
            return memo
        start = (fi.fid, fi.f.solidity_signature, None, frozenset())
        seen = {start}
        stack = [start]
        while stack:
            fid, sig, hs, cmap = stack.pop()
            dead = self._const_dead_nodes(fid, cmap) if cmap else frozenset()
            for cs in self.flist[fid].calls:
                if cs.node in dead:
                    continue
                for g, s2, h2 in self.callees_in_ctx(cs, sig, hs):
                    st = (g.fid, s2, h2, self._const_args(cs, g))
                    if st not in seen:
                        seen.add(st)
                        stack.append(st)
        out = {x[0] for x in seen}
        self._closure_memo[fi.fid] = out
        return out

    def _const_args(self, cs, g):
        """{(parameter name, value)} for the boolean literals a call passes its callee."""
        args = list(getattr(cs.op, "arguments", None) or [])
        out = set()
        for i, a in enumerate(args):
            if i < len(g.params) and isinstance(a, Constant) and isinstance(a.value, bool):
                out.add((g.params[i], a.value))
        return frozenset(out)

    def _const_dead_nodes(self, fid, cmap):
        """Nodes of fid that a call binding the boolean parameters in cmap never runs: the region of
        the arm of `if (p)` / `if (!p)` the bound value does not take (control dependent on the test
        and not reachable from the taken arm). A call passing a non-literal keeps both arms."""
        memo = self.__dict__.setdefault("_cdead_memo", {})
        key = (fid, cmap)
        if key in memo:
            return memo[key]
        g = self.flist[fid]
        # a parameter the body reassigns no longer holds the literal
        vals = {k: v for k, v in cmap if not g.defs.get(k)}
        dead = set()
        for n in g.nodes:
            if n.type != NodeType.IF or len(n.sons) != 2:
                continue
            cop = next((o for o in n.irs if isinstance(o, Condition)), None)
            v = getattr(cop, "value", None) if cop is not None else None
            name, neg = getattr(v, "name", None), False
            if name not in vals:
                ds = g.defs.get(name, []) if name else []
                if len(ds) == 1 and isinstance(ds[0], Unary) and str(ds[0].type).endswith("BANG") \
                        and getattr(ds[0].rvalue, "name", None) in vals:
                    name, neg = ds[0].rvalue.name, True
                else:
                    continue
            truth = vals[name] != neg
            t, f_ = self._if_sons(n)
            taken, other = (t, f_) if truth else (f_, t)

            def reach_from(s0):
                r_, st = set(), [s0]
                while st:
                    y = st.pop()
                    if y is None or y in r_ or y is n:
                        continue
                    r_.add(y)
                    st.extend(y.sons)
                return r_
            # what only the arm not taken reaches (its nested branches included)
            dead |= reach_from(other) - reach_from(taken)
        memo[key] = frozenset(dead)
        return memo[key]

    def direct_writes(self, fi):
        out = set()
        for w in fi.writes:
            info = self._winfo.get(id(w))
            if info is not None:
                out |= info["targets"]
        return out


    def _must_guard_reads(self, fi):
        """node -> storage values read by early-exit guards on every path from the entry to it
        (a must-analysis over the CFG: a guard on each branch of an if/else counts)."""
        memo = self._mgr_memo.get(fi.fid)
        if memo is not None:
            return memo
        guards = self._lock_guards(fi)
        gen = {}                                    # (node, son) -> svs passed on that edge
        for (node, v, op, kind) in fi.conds:
            svs = guards.get(node)
            if not svs:
                continue
            if kind == "branch":
                t, f = self._if_sons(node)
                te = t is not None and self._branch_exits(t)
                fe = f is not None and self._branch_exits(f)
                if te and not fe and f is not None:
                    gen[(node, f)] = frozenset(svs)
                elif fe and not te and t is not None:
                    gen[(node, t)] = frozenset(svs)
            else:
                for son in node.sons:
                    gen[(node, son)] = frozenset(svs)
        nodes = [n for n in fi.nodes]
        entry = fi.f.entry_point
        IN = {n: None for n in nodes}
        if entry is None:
            self._mgr_memo[fi.fid] = {}
            return {}
        IN[entry] = frozenset()
        changed = True
        rounds = 0
        while changed and rounds < 200:
            changed = False
            rounds += 1
            for n in nodes:
                if IN.get(n) is None or self._aborts(n):
                    continue
                for s in n.sons:
                    val = IN[n] | gen.get((n, s), frozenset())
                    cur = IN.get(s)
                    new_ = val if cur is None else (cur & val)
                    if new_ != cur:
                        IN[s] = new_
                        changed = True
        out = {n: (v or frozenset()) for n, v in IN.items()}
        # a require guards what follows it in its own node's successors only
        self._mgr_memo[fi.fid] = out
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
            must = self._must_guard_reads(g_fi)

            def dom(n):
                return set(must.get(n, frozenset()))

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

