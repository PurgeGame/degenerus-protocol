"""Self-tests of the write-set tool: each soundness requirement on a small fixture compiled with the
pinned solc (no protocol sources). Run: python3 scripts/rng-writeset.py --self-test"""

from __future__ import annotations

import sys
import tempfile
import threading
from pathlib import Path

import writeset as ws
import writeset_build as wb

HEAD = "// SPDX-License-Identifier: UNLICENSED\npragma solidity 0.8.38;\n"

ADDR = """
library ContractAddresses {
    address internal constant A = address(0x1000000000000000000000000000000000000001);
    address internal constant B = address(0x1000000000000000000000000000000000000002);
    address internal constant M = address(0x1000000000000000000000000000000000000003);
    address internal constant OUTSIDE_TOKEN = address(0x1000000000000000000000000000000000000004);
}
"""

FIXTURE = HEAD + ADDR + r"""
interface IB {
    function extsload(bytes32 slot) external view returns (bytes32);
    function extsloadMany(bytes32[] calldata slots) external view returns (uint256 v);
    function poke(uint256 k) external;
    function peek(uint256 k) external view returns (uint256);
}
interface IM { function modWrite(uint256 v) external; }
interface IAny { function anything(uint256) external; }

abstract contract Store {
    // slot 0: three packed fields
    uint64 internal x;
    uint64 internal y;
    uint128 internal z;
    // slot 1
    mapping(uint256 => S) internal m;
    struct S { uint128 a; uint128 b; uint256 c; }
    // slot 2
    uint256[] internal arr;
    // slots 3..5
    uint256[3] internal fixedArr;
    // slot 6
    uint256 internal plain;
    // slot 7
    mapping(uint256 => uint256) internal flat;
    struct NS { uint256 f0; mapping(uint256 => uint256) fm; }
    bytes32 internal constant ROOT = 0x6e5f9c4d3a2b1c0d9e8f7a6b5c4d3e2f1a0b9c8d7e6f5a4b3c2d1e0f1a2b3c00;

    function _ns() internal pure returns (NS storage s) {
        bytes32 r = ROOT;
        assembly { s.slot := r }
    }
    function _hook() internal virtual {}
}

contract A is Store {
    // 1. packed slot through x.slot covers x, y, z; a Solidity write covers only x
    function rawPacked(uint256 v) external { assembly { sstore(x.slot, v) } }
    function solPacked() external { x = 1; }
    function rawRead() external view returns (uint256 v) { assembly { v := sload(y.slot) } }
    // 2. literal slot
    function literalSlot() external { assembly { sstore(6, 1) } }
    // 3. storage pointer aliasing, through a parameter
    function ptr(uint256 k) external { S storage p = m[k]; _setB(p); }
    function _setB(S storage p) internal { p.b = 2; }
    // 4. ERC-7201 namespace through a pointer the assembly sets
    function ns(uint256 k) external { NS storage s = _ns(); s.fm[k] = 1; }
    // 5. mapping element by assembly keccak; offset 1 is member c
    function asmMap(uint256 k) external {
        assembly { mstore(0, k) mstore(32, m.slot) sstore(add(keccak256(0, 64), 1), 7) }
    }
    // 6. dynamic array: push, and raw data access
    function pushArr() external { arr.push(3); }
    function rawArr(uint256 i) external {
        assembly { mstore(0, arr.slot) sstore(add(keccak256(0, 32), i), 1) }
    }
    // 7. cross-contract raw read resolves in B's layout (B.flag packed with B.other)
    function ext(uint256 k) external view returns (bytes32) {
        uint256 s;
        assembly { mstore(0, k) mstore(32, 1) s := keccak256(0, 64) }
        IB(ContractAddresses.B).extsload(bytes32(uint256(0)));
        return IB(ContractAddresses.B).extsload(bytes32(s));
    }
    // 7b. a calldata array of slots read in the target
    function extMany(uint256 k) external view returns (uint256) {
        bytes32[] memory slots = new bytes32[](2);
        slots[1] = keccak256(abi.encode(k, uint256(1)));
        return IB(ContractAddresses.B).extsloadMany(slots);
    }
    // 8. delegatecall into a module: writes land in A
    function del(uint256 v) external {
        (bool ok,) = ContractAddresses.M.delegatecall(abi.encodeWithSelector(IM.modWrite.selector, v));
        require(ok);
    }
    // 9. cross-contract call: writes land in B; a view call writes nothing
    function callB(uint256 k) external { IB(ContractAddresses.B).poke(k); IB(ContractAddresses.B).peek(k); }
    // 10. unresolved slot: TOP
    function topSlot() external { assembly { sstore(calldataload(4), 1) } }
    // 11. unknown target: every deployed contract with the selector, plus outside
    function unknownTarget(address t) external { IB(t).poke(1); }
    // 12. virtual dispatch resolves to the deployed contract's override (in AA)
    function hook() external { _hook(); }
    // 13. a zero default that can be read is kept: slot 0 is covered
    function maybeZero(bool c, uint256 k) external {
        uint256 s;
        if (c) { assembly { mstore(0, k) mstore(32, flat.slot) s := keccak256(0, 64) } }
        assembly { sstore(s, 1) }
    }
    // 13b. guarded by a flag set with it: no slot 0
    function guardedZero(uint256 k) external {
        uint256 s;
        bool loaded;
        if (k > 3) { assembly { mstore(0, k) mstore(32, flat.slot) s := keccak256(0, 64) } loaded = true; }
        if (loaded) { assembly { sstore(s, 1) } }
    }
    // 13c. a flag that is a parameter may start true: its default is readable
    function paramFlag(bool loaded, uint256 k) external {
        uint256 s;
        if (k > 3) { assembly { mstore(0, k) mstore(32, flat.slot) s := keccak256(0, 64) } loaded = true; }
        if (loaded) { assembly { sstore(s, 1) } }
    }
    // 14. bounded loop over a fixed array; an unbounded offset is TOP
    function loopFixed() external {
        for (uint256 i; i < 3; ++i) { assembly { sstore(add(fixedArr.slot, i), 0) } }
    }
    function loopUnbounded(uint256 n) external {
        uint256 j = n;
        assembly { sstore(add(fixedArr.slot, j), 0) }
    }
    // 15. dispatcher: the delegate branch only takes the module, the call branch only B
    function dispatch(uint8 action) external {
        address target;
        bytes memory data;
        bool ext_;
        if (action == 1) { target = ContractAddresses.M; data = abi.encodeWithSelector(IM.modWrite.selector, 1); }
        else { target = ContractAddresses.B; data = abi.encodeWithSelector(IB.poke.selector, 1); ext_ = true; }
        bool ok;
        if (ext_) (ok,) = target.call(data);
        else (ok,) = target.delegatecall(data);
    }
    // 16. msg.data forwarding reaches the module function with the same selector
    function modWrite(uint256) external {
        (bool ok,) = ContractAddresses.M.delegatecall(msg.data);
        require(ok);
    }
    // 17. a slot carried in a memory struct field into a helper
    struct Box { uint256 slot; uint256 junk; }
    function memField(uint256 k) external {
        Box memory b;
        b.junk = 5;
        uint256 s;
        assembly { mstore(0, k) mstore(32, flat.slot) s := keccak256(0, 64) }
        b.slot = s;
        _store(b.slot);
    }
    function _store(uint256 s) internal { assembly { sstore(s, 9) } }
    // 20. a raw offset inside an element of a static struct array stays inside the array
    struct P2 { uint256 pa; uint256 pb; }
    P2[2] internal pairs2;
    uint256 internal afterPairs;
    function rawPair(uint256 i) external {
        P2 storage q = pairs2[i & 1];
        assembly { sstore(add(q.slot, 1), 5) }
    }
    // 21. recursion, a storage pointer returned by a function, a foreign-layout delegatecall
    function rec(uint256 n, uint256 k) external { _rec(n, k); }
    function _rec(uint256 n, uint256 k) internal {
        if (n > 0) _rec(n - 1, k);
        assembly { mstore(0, k) mstore(32, flat.slot) sstore(keccak256(0, 64), 1) }
    }
    function _get(uint256 k) internal view returns (S storage) { return m[k]; }
    function retPtr(uint256 k) external { _get(k).a = 1; }
    function foreign(uint256 k) external {
        (bool ok,) = ContractAddresses.OUTSIDE_TOKEN.delegatecall(abi.encodeWithSelector(Other.w.selector, k));
        require(ok);
    }
    // 18. a callee that fills a memory argument
    function memOut(uint256 k) external {
        Box memory b;
        _fill(b, k);
        uint256 s = b.slot;
        assembly { sstore(s, 1) }
    }
    function _fill(Box memory b, uint256 k) internal pure {
        uint256 s;
        assembly { mstore(0, k) mstore(32, 7) s := keccak256(0, 64) }
        b.slot = s;
    }
}

library Allow {
    function isAllowed(address t, bytes4 s) internal pure returns (bool) {
        if (t == ContractAddresses.B) {
            return s == IB.poke.selector;
        }
        return false;
    }
}

contract F {
    // 19. forwarders behind allowlist guards reach only the allowed functions
    function fwd(address t, bytes calldata d) external {
        if (d.length < 4 || !Allow.isAllowed(t, bytes4(d[:4]))) revert();
        (bool ok,) = t.call(d);
        require(ok);
    }
    function fwd2(bytes calldata d) external {
        if (d.length < 4 || (bytes4(d) != IB.poke.selector && bytes4(d) != IB.peek.selector)) revert();
        (bool ok,) = ContractAddresses.B.call(d);
        require(ok);
    }
    function fwdAny(address t, bytes calldata d) external {
        (bool ok,) = t.call(d);
        require(ok);
    }
}

contract AA is A {
    uint256 internal hookCount;
    function _hook() internal override { hookCount = 1; }
}

contract B {
    uint8 internal flag;        // slot 0, packed
    uint64 internal other;      // slot 0
    mapping(uint256 => uint256) internal byKey;   // slot 1
    uint256 internal pokes;     // slot 2
    function extsload(bytes32 slot) external view returns (bytes32 v) { assembly { v := sload(slot) } }
    function extsloadMany(bytes32[] calldata slots) external view returns (uint256 v) {
        assembly { v := sload(calldataload(add(slots.offset, 32))) }
    }
    function poke(uint256 k) external { byKey[k] = 1; pokes += 1; }
    function peek(uint256 k) external view returns (uint256) { return byKey[k]; }
    uint256 internal anyVar;    // slot 3
    function anything(uint256) external { anyVar = 2; }
}

contract Other {
    uint256 internal q;
    mapping(uint256 => uint256) internal mm;
    function w(uint256 k) external { mm[k] = 1; q = 2; }
}

contract Mod is Store {
    function modWrite(uint256 v) external { plain = v; }
}
"""

DEPLOY = [
    {"key": "A", "contract": "AA", "aliases": ["A"]},
    {"key": "B", "contract": "B", "aliases": ["B"]},
    {"key": "M", "contract": "Mod", "aliases": ["M"]},
    {"key": "F", "contract": "F", "aliases": ["F"]},
    {"key": "O", "contract": "Other", "aliases": ["OUTSIDE_TOKEN"]},
]

# entry -> (kind, container, expected labels that must appear, labels that must not appear)
CASES = [
    ("1 raw packed write covers the slot", "A.rawPacked(uint256)", "W", "A", {"x", "y", "z"}, set()),
    ("1 solidity packed write is exact", "A.solPacked()", "W", "A", {"x"}, {"y", "z"}),
    ("1 raw packed read covers the slot", "A.rawRead()", "R", "A", {"x", "y", "z"}, set()),
    ("2 literal slot", "A.literalSlot()", "W", "A", {"plain"}, {"x"}),
    ("3 storage pointer parameter", "A.ptr(uint256)", "W", "A", {"m[].b"}, {"m[].a", "m[].c"}),
    ("4 ERC-7201 namespace pointer", "A.ns(uint256)", "W", "A", {"ns(NS).fm[]"}, set()),
    ("5 assembly mapping element and member offset", "A.asmMap(uint256)", "W", "A", {"m[].c"}, {"m[].a"}),
    ("6 push writes length and element", "A.pushArr()", "W", "A", {"arr", "arr[]"}, set()),
    ("6 raw dynamic array data", "A.rawArr(uint256)", "W", "A", {"arr[]"}, set()),
    ("7 extsload resolves in the target's layout", "A.ext(uint256)", "R", "B", {"flag", "other", "byKey[]"}, set()),
    ("7b calldata slot array read in the target's layout", "A.extMany(uint256)", "R", "B", {"byKey[]"}, {"pokes"}),
    ("8 delegatecall writes the caller", "A.del(uint256)", "W", "A", {"plain"}, set()),
    ("8 delegatecall leaves the module's storage", "A.del(uint256)", "W", "M", set(), {"plain"}),
    ("9 call writes the callee", "A.callB(uint256)", "W", "B", {"byKey[]", "pokes"}, set()),
    ("11 unknown target binds by selector", "A.unknownTarget(address)", "W", "B", {"byKey[]", "pokes"}, set()),
    ("12 virtual dispatch takes the override", "A.hook()", "W", "A", {"hookCount"}, set()),
    ("13 a readable zero default keeps slot 0", "A.maybeZero(bool,uint256)", "W", "A", {"flat[]", "x", "y", "z"}, set()),
    ("13b a flag-guarded default does not", "A.guardedZero(uint256)", "W", "A", {"flat[]"}, {"x", "y", "z"}),
    ("13c a parameter flag guards nothing", "A.paramFlag(bool,uint256)", "W", "A", {"flat[]", "x", "y", "z"}, set()),
    ("14 bounded loop over a fixed array", "A.loopFixed()", "W", "A", {"fixedArr[]"}, {"plain", "x"}),
    ("15 dispatcher: delegate branch takes only the module", "A.dispatch(uint8)", "W", "A", {"plain"}, {"byKey[]", "pokes"}),
    ("15 dispatcher: call branch takes only B", "A.dispatch(uint8)", "W", "B", {"byKey[]", "pokes"}, set()),
    ("15 dispatcher: no module code on B or B code on A", "A.dispatch(uint8)", "W", "M", set(), {"plain"}),
    ("16 msg.data forwarding", "A.modWrite(uint256)", "W", "A", {"plain"}, set()),
    ("17 slot in a memory struct field", "A.memField(uint256)", "W", "A", {"flat[]"}, {"x", "y", "z"}),
    ("18 slot written into a memory argument by the callee", "A.memOut(uint256)", "W", "A", {"flat[]"}, set()),
    ("20 raw offset in a static struct array element", "A.rawPair(uint256)", "W", "A", {"pairs2[].pb"}, {"afterPairs"}),
    ("21 recursion keeps the callee's writes", "A.rec(uint256,uint256)", "W", "A", {"flat[]"}, {"x"}),
    ("21 storage pointer returned by a function", "A.retPtr(uint256)", "W", "A", {"m[].a"}, {"m[].b"}),
    ("21 foreign-layout delegatecall lands by slot", "A.foreign(uint256)", "W", "A", {"x", "y", "z", "m[].a", "m[].b", "m[].c"}, set()),
    ("19 allowlist guard: only the allowed pair", "F.fwd(address,bytes)", "W", "B", {"byKey[]", "pokes"}, {"anyVar"}),
    ("19 selector guard: only the allowed selectors", "F.fwd2(bytes)", "W", "B", {"byKey[]", "pokes"}, {"anyVar"}),
    ("19 unguarded forwarder reaches everything", "F.fwdAny(address,bytes)", "W", "B", {"byKey[]", "pokes", "anyVar"}, set()),
]

TOP_CASES = [
    ("10 an unresolved slot is TOP", "A.topSlot()", "A"),
    ("14 an unbounded offset is TOP", "A.loopUnbounded(uint256)", "A"),
]

OUT_CASES = [("11 an unknown target also reaches outside", "A.unknownTarget(address)")]
NOWRITE = [("9 a view call writes nothing in B", "A.callB(uint256)", "B", {"flag", "other"})]


def analyse_fixture():
    with tempfile.TemporaryDirectory() as td:
        out = wb.build_files(Path(td), {"contracts/Fixture.sol": FIXTURE})
        prog = ws.Program(out, Path(td), DEPLOY)
        an, res, rows = ws.analyze_profile(prog)
        return ws.resolve_rows(prog, res, rows)


def main():
    box = {}

    def go():
        box["r"] = analyse_fixture()
    threading.stack_size(1 << 27)
    t = threading.Thread(target=go)
    t.start()
    t.join()
    rows = box["r"]
    fails = 0

    def labels(entry, kind, container):
        r = rows[entry]
        d = r["writes"] if kind == "W" else r["reads"]
        return {lb for (c, lb, how) in d if c == container}

    for name, entry, kind, cont, must, mustnot in CASES:
        got = labels(entry, kind, cont)
        ok = must <= got and not (mustnot & got)
        if entry in rows and kind == "W" and rows[entry]["top"] and "Any" not in entry:
            ok = False          # (an unguarded forwarder can reach A.topSlot, so it has TOP rows)
        fails += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {sorted(got)}")
    for name, entry, cont in TOP_CASES:
        ok = any(c == cont for (c, why) in rows[entry]["top"])
        fails += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {sorted(rows[entry]['top'])}")
    for name, entry in OUT_CASES:
        ok = any(o[0] == "unknown address" for o in rows[entry]["outside"])
        fails += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}")
    for name, entry, cont, mustnot in NOWRITE:
        got = labels(entry, "W", cont)
        ok = not (mustnot & got)
        fails += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {sorted(got)}")
    print(f"{len(CASES) + len(TOP_CASES) + len(OUT_CASES) + len(NOWRITE) - fails} passed, {fails} failed")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
