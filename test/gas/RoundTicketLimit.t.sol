// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {ShareProbe} from "./BoxTicketShare.t.sol";

/// @title RoundTicketLimit -- how much of one word's card wins can roll tickets.
/// @notice A bet's box rolls tickets for at most three times the ETH its wins took. One word's bets
///         take at most a fifth of the future pool in ETH, so together three fifths roll tickets,
///         however many bets share the winning card.
contract RoundTicketLimit is DeployProtocol {
    uint48 private constant IDX = 1;
    uint8 private constant SYMBOL = 9;
    bytes32 private constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant REST = keccak256("BoxRestRolled(uint32,uint256,uint256,uint8)");
    bytes32 private constant CAPPED = keccak256("PayoutCapped(uint32,uint256,uint256)");
    address private bettor;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        bettor = makeAddr("roundTicketBettor");
        vm.deal(bettor, 1_000_000 ether);
        vm.deal(address(game), 1_000_000 ether);
        RecyclingState.seedWriteBuffer(address(game), IDX);
    }

    function _setFuture(uint256 v) private {
        uint256 p = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32((p & type(uint128).max) | (v << 128)));
    }

    struct Round {
        bytes32 boxes;
        uint256 rolled; // ETH of the boxes that rolled tickets, without what took a second roll
        uint256 inFull; // the same boxes with nothing held back
        uint256 capped;
        uint256 rests;
        uint256 used;
        uint256 runs;
    }

    function _round(uint256 bets, uint256 stake, uint256 pool, uint8 want, uint256 salt, uint256 gasEach)
        private
        returns (Round memory r)
    {
        for (uint256 i; i < bets; ++i) {
            vm.prank(bettor);
            game.betDegenerette{value: stake}(0, 0, uint128(stake), 1, SYMBOL);
        }
        _setFuture(pool);
        uint256 word;
        for (uint256 k = salt;; ++k) {
            word = uint256(keccak256(abi.encodePacked("round_ticket", k)));
            (uint8 s,) = Ref.score(Ref.player(word, SYMBOL, 0), Ref.house(word, 0));
            if (s == want) break;
        }
        RecyclingState.seedWord(address(game), IDX, bytes32(word));
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
        vm.store(address(game), bytes32(0), bytes32(slot0));
        if (gasEach == 0) gasEach = DQ.oneBetAllowance(vm, address(game), address(this));
        uint256 resolved;
        while (resolved < bets && r.runs < 400) {
            vm.recordLogs();
            uint256 before = gasleft();
            game.mineRun{gas: gasEach}(0);
            r.used += before - gasleft();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            uint256 held;
            for (uint256 i; i < logs.length; ++i) {
                bytes32 t = logs[i].topics[0];
                if (t == DQ.RESOLVED_SIG) ++resolved;
                else if (t == CAPPED) ++r.capped;
                else if (t == REST) {
                    (, uint256 rest,) = abi.decode(logs[i].data, (uint256, uint256, uint8));
                    held = rest;
                    ++r.rests;
                } else if (t == OPENED) {
                    (uint256 amount,, uint32 tickets,,) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                    if (tickets != 0 || held != 0) {
                        r.rolled += amount - held;
                        r.inFull += amount;
                    }
                    held = 0;
                    r.boxes = keccak256(abi.encode(r.boxes, logs[i].topics, logs[i].data));
                }
            }
            ++r.runs;
        }
        assertEq(resolved, bets, "every bet resolved");
    }

    /// The attack: many small bets share a six. Every box is far below a tenth of the pool.
    function test_ASharedWinRollsTicketsForThreeFifthsOfThePool() public {
        uint256 pool = 1_000 ether;
        uint256 all;
        uint256 full;
        for (uint256 salt; salt < 6; ++salt) {
            uint256 snap = vm.snapshotState();
            Round memory r = _round(200, 2 ether, pool, 6, salt * 1_000_000, 90_000_000);
            vm.revertToState(snap);
            assertGt(r.capped, 0, "the round hit its ETH cap");
            // 1.45 is the most a box is scaled up by its owner's activity.
            assertLe(r.rolled, (pool * 3 * 145) / 500, "more than three fifths of the pool rolled tickets");
            all += r.rolled;
            full += r.inFull;
        }
        emit log_named_uint("ETH that rolled tickets, six rounds", all / 1 ether);
        emit log_named_uint("without the limit", full / 1 ether);
        assertGt(full, all * 10, "the limit held back most of it");
    }

    /// Where the calls stop changes no box.
    function test_SplitChangesNoBox() public {
        uint256 snap = vm.snapshotState();
        Round memory whole = _round(60, 5 ether, 900 ether, 6, 0, 90_000_000);
        vm.revertToState(snap);
        Round memory split = _round(60, 5 ether, 900 ether, 6, 0, 0);
        assertGt(whole.rests, 0, "the limit applied");
        assertGt(split.runs, whole.runs, "split over more calls");
        assertEq(split.boxes, whole.boxes, "the same boxes");
        assertEq(split.rolled, whole.rolled, "the same tickets");
    }

    /// Wins the pool pays in full keep their whole box, at every score that wins one.
    function test_WinsPaidInFullAreNotLimited() public {
        for (uint8 want = 4; want <= 7; ++want) {
            uint256 snap = vm.snapshotState();
            Round memory r = _round(40, 0.01 ether * uint256(want), 1_000_000 ether, want, 7, 90_000_000);
            vm.revertToState(snap);
            assertEq(r.capped, 0, "no win was capped");
            assertEq(r.rests, 0, "a box paid in full took a second roll");
        }
    }

    /// The held part never rolls tickets, whatever the box size, and never blocks the box.
    function testFuzz_HeldPartNeverRollsTickets(uint256 word, uint256 amount, uint256 noTickets) public {
        vm.etch(address(0xCA9001), address(game).code);
        vm.etch(address(game), address(new ShareProbe()).code);
        ShareProbe probe = ShareProbe(payable(address(game)));
        uint32 id = probe.walletId(makeAddr("heldPart"));
        probe.setFuture(5_000 ether);
        amount = bound(amount, 1, 3_000 ether);
        noTickets = bound(noTickets, 0, amount);
        vm.recordLogs();
        probe.dispatch(address(lootboxModule), abi.encodeWithSelector(
            bytes4(keccak256("resolveLootboxDirect(uint32,uint256,uint256,uint16,uint256)")), id, amount, word, uint16(305), noTickets));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 rest;
        uint256 rolled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == REST) (rolled, rest,) = abi.decode(logs[i].data, (uint256, uint256, uint8));
            if (logs[i].topics[0] == OPENED && noTickets == amount) {
                (,, uint32 tickets,,) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
                assertEq(tickets, 0, "a box with nothing free rolled tickets");
            }
        }
        if (rolled != 0) {
            // The held share of what the box rolls with; the rest rolls tickets up to a tenth of the pool.
            uint256 free = rolled - rolled * noTickets / amount;
            assertEq(rest, rolled - (free < 500 ether ? free : 500 ether), "the second roll takes exactly the held share");
        }
    }
}
