// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {TicketQueueStorage} from "./helpers/TicketQueueStorage.sol";

contract TicketQueueTailHost is DegenerusGameStorage {
    function append(uint24 key, uint32 id) external { _tqAppend(key, id); }
    function appendLanes(uint24 key, uint256 lanes, uint256 count) external { _tqAppendLanes(key, lanes, count); }
    function release(uint24 key) external { _releaseTicketQueue(key); }
    function length(uint24 key) external view returns (uint256) { return _ticketQueueLength(key); }
    function all(uint24 key) external view returns (uint32[] memory ids, uint256[] memory words) {
        uint256 n = _ticketQueueLength(key);
        uint256[] storage q = ticketQueue[_ticketQueueStorageKey(key)];
        ids = new uint32[](n);
        words = new uint256[](n);
        for (uint256 i; i < n; ++i) { ids[i] = _tqPositionAt(q, i); words[i] = _tqWordAt(q, i); }
    }
    function root(uint24 key) external view returns (bytes32 slot) {
        uint256[] storage q = ticketQueue[_ticketQueueStorageKey(key)];
        assembly ("memory-safe") { slot := q.slot }
    }
    function extsload_g2807007(bytes32 slot) external view returns (bytes32 value) { assembly { value := sload(slot) } }
}

/// @notice The ticket queue with its unfinished word in the header, against a plain list: every
///         position, the exact storage image, the writes per append, reuse by a later level and the Lens.
contract TicketQueueHeaderTailTest is Test {
    TicketQueueTailHost private host;
    DegenerusGameLens private lens;
    uint32[] private model;
    uint24 private constant FAR = uint24(1) << 22;

    function setUp() public {
        host = new TicketQueueTailHost();
        lens = new DegenerusGameLens();
    }

    function _check(uint24 key) private view {
        (uint32[] memory ids, uint256[] memory words) = host.all(key);
        uint256 n = model.length;
        assertEq(ids.length, n);
        bytes32 root = host.root(key);
        uint256 data = uint256(keccak256(abi.encode(root)));
        uint256 tail;
        for (uint256 i; i < n; ++i) {
            assertEq(ids[i], model[i]);
            assertEq(uint32(words[i] >> (32 * (i % 8))), model[i]);
            if (i / 8 == n / 8 && n % 8 != 7) tail |= uint256(model[i]) << (32 * (i % 8));
            else assertEq(uint32(uint256(vm.load(address(host), bytes32(data + i / 8))) >> (32 * (i % 8))), model[i]);
        }
        // No other bit is set in the header: count, level tag, tail lanes.
        assertEq(uint256(vm.load(address(host), root)), n | (uint256(key & 0x3fffff) << 32) | (tail << 56));
    }

    function _random(uint256 seed, uint256 salt) private pure returns (uint32 id) {
        id = uint32(uint256(keccak256(abi.encode(seed, salt))));
        if (id == 0) id = 1;
        if (salt % 5 == 0) id = type(uint32).max;
    }

    /// @dev One append of `count` IDs through either entry point, with its writes counted.
    function _append(uint24 key, uint256 seed, uint256 count, bool bulk) private {
        uint256 before = model.length;
        uint256 lanes;
        for (uint256 i; i < count; ++i) {
            uint32 id = _random(seed, i);
            lanes |= uint256(id) << (32 * i);
            model.push(id);
        }
        vm.record();
        if (bulk) {
            // Anything past the count must not survive.
            if (count < 8 && seed & 1 != 0) lanes |= uint256(0xdeadbeef) << (32 * count);
            host.appendLanes(key, lanes, count);
        } else {
            for (uint256 i; i < count; ++i) host.append(key, uint32(lanes >> (32 * i)));
        }
        (, bytes32[] memory writes) = vm.accesses(address(host));
        if (bulk) {
            // Data words that gained their seventh lane or more in this call, plus the header.
            uint256 dataWrites = (before + count + 1) / 8 - before / 8;
            assertEq(writes.length, 1 + dataWrites);
            // Never more than the layout without a tail: every touched word and the header.
            assertLe(writes.length, 1 + (before + count + 7) / 8 - before / 8);
        } else if (count == 1) {
            assertEq(writes.length, before % 8 >= 6 ? 2 : 1);
        }
    }

    function testFuzz_MatchesAPlainList(uint256 seed, uint24 lvl, bool far, bool writeSlot) public {
        lvl = uint24(bound(lvl, 1, 0x3ffeff));
        uint24 flags = far ? FAR : writeSlot ? uint24(1) << 23 : 0;
        for (uint256 round; round < 3; ++round) {
            uint24 key = lvl | flags;
            uint256 steps = 1 + uint256(keccak256(abi.encode(seed, round))) % 12;
            for (uint256 s; s < steps; ++s) {
                uint256 r = uint256(keccak256(abi.encode(seed, round, s)));
                bool bulk = r & 2 != 0;
                _append(key, r, 1 + (r >> 8) % 8, bulk);
                _check(key);
            }
            // The Lens finds the first position of every queued ID.
            for (uint256 i; i < model.length; ++i) {
                (bool found, uint32 position,, uint32 total) =
                    lens.findQueueEntry(address(host), key, model[i], 0, 2048);
                assertTrue(found);
                assertEq(total, model.length);
                assertEq(model[position], model[i]);
                assertLe(position, i);
            }
            host.release(key);
            delete model;
            assertEq(host.length(key), 0);
            assertEq(uint256(vm.load(address(host), host.root(key))), uint256(lvl) << 32, "release keeps the tag alone");
            // The next occupant of the physical root: a century later, or the next level of its parity.
            lvl += far ? 100 : 2;
        }
    }

    function test_EveryFillAndCount() public {
        uint24 key = FAR | 7;
        for (uint256 fill; fill < 17; ++fill) {
            for (uint256 count = 1; count <= 8; ++count) {
                for (uint256 i; i < fill; ++i) _append(key, i + 1, 1, false);
                _append(key, 1000 + fill * 8 + count, count, true);
                _check(key);
                _append(key, 77, 1, false);
                _check(key);
                host.release(key);
                delete model;
            }
        }
    }

    /// @dev One level's read buffer, write buffer and far-future queue, appended, read and released in
    ///      any order. A walk opened at an earlier length keeps every position it covers while its own
    ///      queue grows, and no queue sees another's append or release. Levels start around the
    ///      100-level wrap, and a released root goes to its next level.
    function testFuzz_InterleavedQueuesKeepEveryOpenWalk(uint256 seed) public {
        uint24 lvl = uint24(95 + seed % 12);
        uint24[3] memory keys = [lvl, lvl | (uint24(1) << 23), FAR | lvl];
        uint32[][3] memory want;
        for (uint256 step; step < 60; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            uint256 k = r % 3;
            if ((r >> 8) % 12 == 0) {
                host.release(keys[k]);
                keys[k] += k == 2 ? 100 : 2;
                want[k] = new uint32[](0);
            } else {
                uint256 count = 1 + (r >> 16) % 8;
                uint32[] memory next = new uint32[](want[k].length + count);
                for (uint256 i; i < want[k].length; ++i) next[i] = want[k][i];
                uint256 lanes;
                for (uint256 i; i < count; ++i) {
                    uint32 id = _random(r, i);
                    next[want[k].length + i] = id;
                    lanes |= uint256(id) << (32 * i);
                }
                if (r & (1 << 200) != 0) host.appendLanes(keys[k], lanes, count);
                else for (uint256 i; i < count; ++i) host.append(keys[k], next[want[k].length + i]);
                want[k] = next;
            }
            for (uint256 q; q < 3; ++q) {
                (uint32[] memory ids,) = host.all(keys[q]);
                assertEq(keccak256(abi.encode(ids)), keccak256(abi.encode(want[q])), "queue differs from its list");
                // The level that held this root before, and the one after, see an empty queue.
                assertEq(host.length(keys[q] + (q == 2 ? 100 : 2)), 0);
            }
        }
    }

    /// @dev The raw test seeder writes the same image as production.
    function testFuzz_SeederMatchesProduction(uint8 count) public {
        uint24 key = FAR | 9;
        uint256 n = bound(count, 1, 40);
        for (uint256 i; i < n; ++i) {
            TicketQueueStorage.seed(address(host), key, 9, address(uint160(1000 + i)), uint80(4 << 8));
            model.push(uint32(1 + i));
            assertEq(TicketQueueStorage.ownerIdAt(address(host), key, i), 1 + i);
        }
        _check(key);
    }
}
