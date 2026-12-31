// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {CrapsPriceLib} from "../../contracts/libraries/CrapsPriceLib.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";

contract ShareProbe is DegenerusGameStorage, WalletSeed {
    address private constant ORIGINAL = address(0xCA9001);
    function walletId(address who) external returns (uint32) { return _seedWallet(who); }
    function setLevel(uint24 l) external { level = l; }
    function setFuture(uint256 f) external { (uint128 n,) = _getPrizePools(); _setPrizePools(n, uint128(f)); }
    function future() external view returns (uint256) { return _getFuturePrizePool(); }
    function halfPasses(uint32 id) external view returns (uint256) { return _halfPassCount(id); }
    function dispatch(address module, bytes calldata payload) external payable returns (uint256 used) {
        uint256 a = gasleft();
        (bool ok, bytes memory data) = module.delegatecall(payload);
        used = a - gasleft();
        if (!ok) assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
    }
    fallback() external payable {
        address original = ORIGINAL;
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), original, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }
}

contract BoxTicketShare is DeployProtocol {
    bytes4 private constant DIRECT = bytes4(keccak256("resolveLootboxDirect(uint32,uint256,uint256,uint16,uint256)"));
    bytes32 private constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant QUEUED = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 private constant PASSES = keccak256("JackpotWhalePassWin(uint32,uint256,uint8)");
    bytes32 private constant RESOLVED = keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
    bytes32 private constant CAPPED = keccak256("PayoutCapped(uint32,uint256,uint256)");
    uint48 private constant IDX = 1;
    uint8 private constant SYMBOL = 9;
    address private bettor;
    uint32 private id;
    ShareProbe private probe;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.etch(address(0xCA9001), address(game).code);
        vm.etch(address(game), address(new ShareProbe()).code);
        probe = ShareProbe(payable(address(game)));
        bettor = makeAddr("shareBettor");
        id = probe.walletId(bettor);
        vm.deal(bettor, 1_000_000 ether);
        vm.deal(address(game), 1_000_000 ether);
        RecyclingState.seedWriteBuffer(address(game), IDX);
        probe.setFuture(1_000_000 ether);
    }

    struct Seen { uint256 scaled; uint256 most; uint256 total; uint256 halves; uint8 source; bool opened; uint24 lvl; }

    function _seen(Vm.Log[] memory logs) private view returns (Seen memory s) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game)) continue;
            bytes32 t = logs[i].topics[0];
            if (t == OPENED) {
                (, s.lvl, s.scaled,,) = abi.decode(logs[i].data, (uint256, uint24, uint256, uint256, bool));
                s.opened = true;
            } else if (t == QUEUED && uint32(uint256(logs[i].topics[1])) == id) {
                (, uint32 e) = abi.decode(logs[i].data, (uint24, uint32));
                s.total += e;
                if (e > s.most) s.most = e;
            } else if (t == PASSES && uint32(uint256(logs[i].topics[1])) == id) {
                (uint256 h, uint8 src) = abi.decode(logs[i].data, (uint256, uint8));
                s.halves += h;
                s.source = src;
            }
        }
    }

    /// Gas of ordinary boxes, the same 600 random numbers in both builds.
    function test_GasOrdinaryBoxes() public {
        uint256[3] memory size = [uint256(0.05 ether), 1 ether, 40 ether];
        for (uint256 k; k < 3; ++k) {
            uint256 tickets; uint256 tn; uint256 rest; uint256 rn;
            for (uint256 w = 1; w <= 200; ++w) {
                uint256 snap = vm.snapshotState();
                uint256 seed = uint256(keccak256(abi.encode(uint256(16), w)));
                uint256 g = probe.dispatch(address(lootboxModule), abi.encodeWithSelector(DIRECT, id, size[k], w, uint16(100), uint256(0)));
                uint256 roll = uint16(seed >> 40) % 20;
                if (roll < 8 || roll == 19) { tickets += g; ++tn; } else { rest += g; ++rn; }
                vm.revertToState(snap);
            }
            emit log_named_uint("box size, milliether", size[k] / 1e15);
            emit log_named_uint("  GAS ticket boxes, total", tickets);
            emit log_named_uint("  boxes", tn);
            emit log_named_uint("  GAS other boxes, total", rest);
            emit log_named_uint("  boxes", rn);
        }
    }

    function _word(uint8 lo, uint8 hi) private pure returns (uint256 word) {
        for (uint256 k;; ++k) {
            word = uint256(keccak256(abi.encodePacked("round_cap", k)));
            (uint8 s,) = Ref.score(Ref.player(word, SYMBOL, 0), Ref.house(word, 0));
            if (s >= lo && s <= hi) return word;
        }
    }

    function _round(uint256 bets, uint256 stake, uint256 pool, uint8 lo, uint8 hi)
        private returns (uint256 used, Seen memory s, uint256 capped, uint256 resolved)
    {
        for (uint256 i; i < bets; ++i) {
            vm.prank(bettor);
            game.betDegenerette{value: stake}(0, 0, uint128(stake), 1, SYMBOL);
        }
        probe.setFuture(pool);
        RecyclingState.seedWord(address(game), IDX, bytes32(_word(lo, hi)));
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
        vm.store(address(game), bytes32(0), bytes32(slot0));
        vm.recordLogs();
        uint256 a = gasleft();
        game.mineRun{gas: 90_000_000}(0);
        used = a - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        s = _seen(logs);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == CAPPED) ++capped;
            if (logs[i].topics[0] == RESOLVED) ++resolved;
        }
    }

    function test_GasOrdinaryBets() public {
        (uint256 used,, uint256 capped, uint256 n) = _round(30, 0.05 ether, 10_000 ether, 4, 4);
        assertEq(capped, 0);
        emit log_named_uint("GAS 30 ordinary winning bets, score 4", used);
        emit log_named_uint("  resolved", n);
    }

    function test_GasOrdinaryBetsScore6() public {
        (uint256 used,, uint256 capped, uint256 n) = _round(10, 0.05 ether, 10_000 ether, 6, 6);
        assertEq(capped, 0);
        emit log_named_uint("GAS 10 ordinary winning bets, score 6", used);
        emit log_named_uint("  resolved", n);
    }

    function test_CrowdRound() public {
        (uint256 used, Seen memory s, uint256 capped, uint256 n) = _round(40, 10 ether, 800 ether, 6, 6);
        emit log_named_uint("GAS crowd round", used);
        emit log_named_uint("  resolved", n);
        emit log_named_uint("  capped", capped);
        emit log_named_uint("  tickets from its boxes", s.total / 4);
        emit log_named_uint("  most on one level at once", s.most / 4);
        emit log_named_uint("  half passes", s.halves);
        assertEq(probe.halfPasses(id), s.halves, "every half pass announced is held");
    }

    bytes32 private constant REST = keccak256("BoxRestRolled(uint32,uint256,uint256,uint8)");

    /// Ticket rolls of small to huge boxes against small and big futurepools: at most a tenth of the
    /// pool (or 10 ETH) rolls tickets, the rest is exactly what is left and takes one other outcome.
    function test_TicketShare() public {
        uint256[6] memory size = [uint256(1 ether), 10 ether, 100 ether, 2_000 ether, 50_000 ether, 5_000_000 ether];
        uint256[4] memory pools = [uint256(20 ether), 700 ether, 20_000 ether, 1_000_000 ether];
        for (uint256 f; f < 4; ++f) for (uint256 k; k < 6; ++k) {
            probe.setFuture(pools[f]);
            uint256[5] memory c; // ticket rolls, second rolls, worst gas, most tickets in thousandths of the limit, outcomes seen
            for (uint256 w = 1; w <= 90; ++w) {
                uint256 roll = uint16(uint256(keccak256(abi.encode(uint256(16), w))) >> 40) % 20;
                if (roll >= 8 && roll != 19) continue;
                uint256 snap = vm.snapshotState();
                vm.recordLogs();
                uint256 g = probe.dispatch(address(lootboxModule), abi.encodeWithSelector(DIRECT, id, size[k], w, uint16(100), uint256(0)));
                _checkShare(vm.getRecordedLogs(), pools[f], g, c);
                vm.revertToState(snap);
            }
            emit log_named_string("pool / box, ETH", string.concat(vm.toString(pools[f] / 1 ether), " / ", vm.toString(size[k] / 1 ether)));
            emit log_named_uint("  ticket boxes", c[0]);
            emit log_named_uint("  second rolls", c[1]);
            emit log_named_uint("  most tickets, thousandths of the limit", c[3]);
            emit log_named_bytes32("  second outcomes seen, bits 8..18", bytes32(c[4]));
            emit log_named_uint("  WORST GAS", c[2]);
        }
    }

    function _checkShare(Vm.Log[] memory logs, uint256 pool, uint256 g, uint256[5] memory c) private pure {
        uint256 limit = pool / 10 < 10 ether ? 10 ether : pool / 10;
        uint256 rests;
        uint256 main;
        uint256 rolled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == OPENED) {
                (uint256 full,,,,) = abi.decode(logs[i].data, (uint256, uint24, uint256, uint256, bool));
                main = full - (full / 10 < 0.315 ether ? full / 10 : 0.315 ether); // less the boon budget
            }
            if (logs[i].topics[0] == REST) {
                (uint256 amount, uint256 rest, uint8 roll) = abi.decode(logs[i].data, (uint256, uint256, uint8));
                ++rests;
                rolled = amount;
                assertGt(amount, limit, "only boxes above the limit");
                assertEq(rest, amount - limit, "all of the rest rolls again");
                assertTrue(roll >= 8 && roll <= 18, "never tickets, never the ETH spin");
                c[4] |= uint256(1) << roll;
            }
            if (logs[i].topics[0] == QUEUED) {
                (uint24 lvl, uint32 e) = abi.decode(logs[i].data, (uint24, uint32));
                uint256 v = uint256(e / 4) * PriceLookupLib.priceForLevel(lvl);
                assertLe(v, limit * 176 / 10 + 1 ether, "at most 17.6 times the limit");
                if (v * 1000 / limit > c[3]) c[3] = v * 1000 / limit;
            }
        }
        assertEq(rests, main > limit ? 1 : 0, "one second roll exactly when the box is over its limit");
        if (rests != 0) assertEq(rolled, main, "the second roll reports the box's main amount");
        ++c[0]; c[1] += rests;
        if (g > c[2]) c[2] = g;
    }

    bytes32 private constant SPIN = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
    bytes32 private constant BOX_PASSES = keccak256("LootBoxCrapsPasses(uint32,uint32,uint32,uint24)");
    bytes32 private constant DGNRS_BATCH = keccak256("LootBoxDgnrsBatch(uint32,uint256,uint256)");

    struct Second {
        uint256 opened; uint256 flip; uint256 rest; uint256 roll;
        uint256 flipSpins; uint256 wwxrpSpins; uint256 normal; uint256 high; uint256 dgnrs;
    }

    function _second(Vm.Log[] memory logs) private pure returns (Second memory s) {
        for (uint256 i; i < logs.length; ++i) {
            bytes32 t = logs[i].topics[0];
            if (t == OPENED) {
                ++s.opened;
                (,,, s.flip,) = abi.decode(logs[i].data, (uint256, uint24, uint256, uint256, bool));
            } else if (t == REST) {
                (, s.rest, s.roll) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            } else if (t == SPIN) {
                (uint256 betId,,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
                if ((betId >> 60) & 7 == 1) ++s.flipSpins;
                else if ((betId >> 60) & 7 == 0) ++s.wwxrpSpins;
                else revert("a second roll never spins for ETH");
            } else if (t == BOX_PASSES) {
                (s.normal, s.high,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            } else if (t == DGNRS_BATCH) {
                (s.dgnrs,) = abi.decode(logs[i].data, (uint256, uint256));
            }
        }
    }

    /// The second roll follows its own seed and pays the held part only: the amounts below are worked
    /// out here from the rest, never from the whole box.
    function test_SecondRollPaysTheHeldPart() public {
        uint256[3] memory size = [uint256(13 ether), 130 ether, 900 ether];
        uint256[3] memory pool = [uint256(20 ether), 700 ether, 700 ether];
        for (uint256 k; k < 3; ++k) {
            probe.setFuture(pool[k]);
            uint256 lootboxPool = sdgnrs.poolBalance(sDGNRS.Pool.Lootbox);
            uint256 seen;
            uint256 n;
            for (uint256 w = 1; n < 150; ++w) {
                uint256 seed = EntropyLib.hash2(16, w);
                uint256 first = uint16(seed >> 40) % 20;
                if (first >= 8 && first != 19) continue;
                ++n;
                uint256 snap = vm.snapshotState();
                vm.recordLogs();
                probe.dispatch(address(lootboxModule),
                    abi.encodeWithSelector(DIRECT, id, size[k], w, uint16(100), uint256(0)));
                Second memory s = _second(vm.getRecordedLogs());
                vm.revertToState(snap);
                uint256 rest = EntropyLib.hash2(117, seed);
                assertEq(s.opened, 1, "one settlement event");
                assertGt(s.rest, 0, "over the limit");
                assertEq(s.roll, 8 + uint16(rest >> 40) % 11, "the second roll follows its own seed");
                _checkSecond(s, rest, lootboxPool);
                seen |= uint256(1) << (s.roll - 8);
            }
            assertEq(seen, 0x7FF, "all eleven outcomes");
        }
    }

    function _checkSecond(Second memory s, uint256 seed, uint256 lootboxPool) private pure {
        uint256 v = uint16(seed >> 80) % 20;
        uint256 bps = v < 16 ? 4_388 + 360 * v : 23_199 + 7_125 * (v - 16);
        uint256 worth = ((s.rest * bps) / 10_000) * 1_000 ether / PriceLookupLib.priceForLevel(1);
        if (s.roll == 14) assertApproxEqAbs(s.flip, worth / 1 ether, 100, "flat FLIP on the held part");
        else assertEq(s.flip, 0, "only a flat FLIP roll shows FLIP in the box's own event");
        assertEq(s.flipSpins, s.roll >= 17 ? 1 : 0, "FLIP spins");
        if (s.roll < 11) {
            uint256 tier = uint24(seed >> 56) % 1_000;
            uint256 ppm = tier < 497 ? 10 : tier < 864 ? 390 : tier < 995 ? 800 : 8_000;
            uint256 counted = s.rest > 200 ether ? 200 ether : s.rest;
            assertApproxEqRel(s.dgnrs, lootboxPool * ppm * counted / (1_000_000 * 1 ether), 0.01 ether,
                "sDGNRS on at most 200 ETH of the held part");
        } else {
            assertEq(s.dgnrs, 0, "no sDGNRS");
        }
        if (s.roll == 15 || s.roll == 16) {
            bool high = worth > CrapsPriceLib.HIGH_SWITCH * 1 ether;
            uint256 whole = worth / ((high ? CrapsPriceLib.HIGH_VALUE : CrapsPriceLib.NORMAL_VALUE) * 1 ether);
            uint256 paid = high ? s.high : s.normal;
            assertEq(high ? s.normal : s.high, 0, "one denomination");
            assertTrue(paid == whole || paid == whole + 1, "whole passes for the held part");
            assertEq(s.wwxrpSpins, paid == 0 ? 1 : 0, "a pass roll that rounds to none spins instead");
        } else {
            assertEq(s.wwxrpSpins, s.roll >= 11 && s.roll < 14 ? 1 : 0, "WWXRP spin");
            assertEq(s.normal, 0, "no normal passes");
            if (s.roll != 14 && s.roll < 17) assertEq(s.high, 0, "no high passes");
        }
    }
}
