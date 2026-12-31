// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {ShareProbe} from "./BoxTicketShare.t.sol";

/// @title BoxTicketSplit -- a round's win boxes hold the same however many calls pay the round.
/// @notice Whoever pays a round out picks the gas, so where each call stops. The ticket limit of a
///         win box follows the futurepool, which the bet worker holds in memory while it runs.
contract BoxTicketSplit is DeployProtocol {
    uint48 private constant IDX = 1;
    uint8 private constant SYMBOL = 9;
    bytes32 private constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant REST = keccak256("BoxRestRolled(uint32,uint256,uint256,uint8)");
    address private bettor;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        bettor = makeAddr("splitBettor");
        vm.deal(bettor, 1_000_000 ether);
        vm.deal(address(game), 1_000_000 ether);
        RecyclingState.seedWriteBuffer(address(game), IDX);
    }

    function _setFuture(uint256 v) private {
        uint256 p = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32((p & type(uint128).max) | (v << 128)));
    }

    struct Round { bytes32 boxes; uint256 rolledTickets; uint256 rests; uint256 runs; }

    function _pay(uint256 bets, uint256 gasEach) private returns (Round memory r) {
        uint256 resolved;
        while (resolved < bets && r.runs < 300) {
            vm.recordLogs();
            game.mineRun{gas: gasEach}(0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; ++i) {
                bytes32 t = logs[i].topics[0];
                if (t == DQ.RESOLVED_SIG) ++resolved;
                if (t != OPENED && t != REST) continue;
                r.boxes = keccak256(abi.encode(r.boxes, logs[i].topics, logs[i].data));
                if (t == REST) ++r.rests;
                else {
                    (,, uint32 scaled,,) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                    r.rolledTickets += scaled / 100;
                }
            }
            ++r.runs;
        }
        assertEq(resolved, bets, "every bet resolved");
    }

    function test_SplitChangesNoBox() public {
        uint256 bets = 40;
        for (uint256 i; i < bets; ++i) {
            vm.prank(bettor);
            game.betDegenerette{value: 10 ether}(0, 0, 10 ether, 1, SYMBOL);
        }
        _setFuture(800 ether);
        uint256 word;
        for (uint256 k;; ++k) {
            word = uint256(keccak256(abi.encodePacked("round_cap", k)));
            (uint8 s,) = Ref.score(Ref.player(word, SYMBOL, 0), Ref.house(word, 0));
            if (s == 6) break;
        }
        RecyclingState.seedWord(address(game), IDX, bytes32(word));
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
        vm.store(address(game), bytes32(0), bytes32(slot0));

        uint256 snap = vm.snapshotState();
        Round memory whole = _pay(bets, 90_000_000);
        vm.revertToState(snap);
        Round memory split = _pay(bets, DQ.oneBetAllowance(vm, address(game), address(this)));
        emit log_named_uint("one call: runs", whole.runs);
        emit log_named_uint("one call: tickets rolled", whole.rolledTickets);
        emit log_named_uint("one call: second rolls", whole.rests);
        emit log_named_uint("many calls: runs", split.runs);
        emit log_named_uint("many calls: tickets rolled", split.rolledTickets);
        emit log_named_uint("many calls: second rolls", split.rests);
        assertGt(whole.rests, 0, "the limit applied");
        assertGt(split.runs, whole.runs, "split over more calls");
        assertEq(split.rolledTickets, whole.rolledTickets, "the same tickets");
        assertEq(split.boxes, whole.boxes, "the same boxes");
    }
}

/// @title WinBoxPoolWrites -- a bet's win box leaves both prize-pool words alone.
/// @notice The bet worker writes its running futurepool back before the box and keeps using it
///         afterwards, so a pool write inside the box would be lost at the next write-back.
contract WinBoxPoolWrites is DeployProtocol {
    bytes32 private constant REST = keccak256("BoxRestRolled(uint32,uint256,uint256,uint8)");

    function test_WinBoxNeverWritesThePools() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.etch(address(0xCA9001), address(game).code);
        vm.etch(address(game), address(new ShareProbe()).code);
        ShareProbe probe = ShareProbe(payable(address(game)));
        uint32 id = probe.walletId(makeAddr("poolWriteWinner"));
        vm.deal(address(game), 1_000_000 ether);
        probe.setFuture(700 ether);
        uint256[4] memory size = [uint256(0.05 ether), 9 ether, 500 ether, 100_000 ether];
        uint256 first;
        uint256 second;
        for (uint256 w = 1; w <= 1_200; ++w) {
            uint256 word = uint256(keccak256(abi.encode("pool write", w)));
            uint256 snap = vm.snapshotState();
            bytes32 pools = vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED));
            bytes32 pending = vm.load(address(game), bytes32(GameSlots.PRIZE_POOL_PENDING_PACKED));
            vm.recordLogs();
            probe.dispatch(address(lootboxModule), abi.encodeWithSelector(
                bytes4(keccak256("resolveLootboxDirect(uint32,uint256,uint256,uint16,uint256)")), id, size[w & 3], word, uint16(305), uint256(0)));
            assertEq(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)), pools, "live pools");
            assertEq(vm.load(address(game), bytes32(GameSlots.PRIZE_POOL_PENDING_PACKED)), pending, "pending pools");
            // Direct boxes draw their outcome from hash2(BOX_DIRECT, word).
            first |= 1 << (uint16(uint256(EntropyLib.hash2(RngTags.BOX_DIRECT, word)) >> 40) % 20);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].topics.length == 0 || logs[i].topics[0] != REST) continue;
                (,, uint8 roll) = abi.decode(logs[i].data, (uint256, uint256, uint8));
                second |= 1 << roll;
            }
            vm.revertToState(snap);
        }
        assertEq(first, (1 << 20) - 1, "every first outcome");
        assertEq(second, ((1 << 11) - 1) << 8, "every second outcome");
    }
}
