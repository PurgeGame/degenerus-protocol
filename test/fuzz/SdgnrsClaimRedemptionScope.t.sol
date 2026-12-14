// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {MiddaySwapHarness} from "../repro/MiddaySwapJackpotCohort.t.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title SdgnrsClaimRedemptionScope -- the post-game-over redemption claim writes no game state.
/// @notice `sDGNRS.claimRedemption` is refused while the game is live. After game over it pays the
///         claimant ETH or stETH only: an open batch unwinds at the game-over value of its tokens, and
///         a closed batch pays its roll (the ending's flat 100) as a direct push, with no lootbox leg.
///         Both runs below end the game on the real wiring with three accounts holding claims. A twin
///         makes the claims and a control makes none. The claim is read three ways:
///           - each claim leaves every watched word of the Game as it was: the two pool words, the
///             claimants' pending, far-future and EV-cap words, and the ticket queue headers of the
///             live level and the two after it (both parities) and of the first 100 far-future levels;
///           - the ending's logs up to game over equal the control's, amount words aside, and the
///             daily lock at game over is the control's; no mining call succeeds after game over in
///             either run (asserted), so the claims after it are read by the watched words alone;
///           - the watched words at the end equal the control's;
///           - the last claim of each run calls none of the live legs (no lootbox resolution, no
///             direct credit, no FLIP credit).
contract SdgnrsClaimRedemptionScope is MiddaySwapHarness {
    address internal holderA = address(0xC1A1);
    address internal holderB = address(0xC1A2);
    address internal holderC = address(0xC1A3);
    bytes32 private constant MINER_WORK = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant CLAIMED = keccak256("RedemptionClaimed(uint32,uint32,uint16,uint256,uint256,uint256)");
    bytes4 private constant NOT_GAME_OVER = sDGNRS.NotGameOver.selector;
    bytes4 private constant NOT_RESOLVED = sDGNRS.NotResolved.selector;

    bool internal burnInHook;
    uint32 internal batchOpen;
    uint32 internal batchClosed;
    uint32[4] internal ids;
    uint256[4] internal burned;

    bytes32 internal digest;
    uint256 internal logCount;
    uint256 internal claimsMade;
    uint256 internal postGoCranks;
    bool internal lockedAtGameOver;
    uint16[3] internal rollSeen;
    bytes32[] internal endWatched;

    function _beforeLivenessCrossing() internal override {
        if (!burnInHook) return;
        _burnFor(holderA, 0);
        _burnFor(holderB, 1);
        (batchOpen,,,) = sdgnrs.redemptionBatchState();
    }

    function _burnFor(address who, uint256 slot) internal {
        vm.deal(who, 1 ether);
        ids[slot] = _giveWalletId(who);
        uint256 share = sdgnrs.totalSupply() * 15 / 1000;
        vm.prank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, who, share);
        vm.prank(who);
        sdgnrs.burn(share);
        burned[slot] = share;
    }

    // ---------------------------------------------------------------------------------------
    // Watched words
    // ---------------------------------------------------------------------------------------

    function _watched() internal view returns (bytes32[] memory out) {
        out = new bytes32[](2 + 4 * 15 + 6 + 100);
        uint256 n;
        out[n++] = bytes32(uint256(GameSlots.PRIZE_POOLS_PACKED));
        out[n++] = bytes32(uint256(GameSlots.PRIZE_POOL_PENDING_PACKED));
        for (uint256 i; i < 4; ++i) {
            uint256 id = ids[i];
            out[n++] = keccak256(abi.encode(id, GameSlots.TICKET_PENDING));
            out[n++] = keccak256(abi.encode(id, GameSlots.LOOTBOX_EV_CAP_PACKED));
            uint256 far = uint256(keccak256(abi.encode(id, GameSlots.FAR_FUTURE_OWED)));
            for (uint256 k; k < 13; ++k) out[n++] = bytes32(far + k);
        }
        // Both parities of the live level and the two levels after it: the terminal payout queues and
        // every near key the ending can touch.
        uint24 live = _level();
        for (uint24 k; k < 3; ++k) {
            out[n++] = keccak256(abi.encode(uint256(live + k), GameSlots.TICKET_QUEUE));
            out[n++] = keccak256(abi.encode(uint256(live + k | TICKET_SLOT_BIT), GameSlots.TICKET_QUEUE));
        }
        for (uint256 i; i < 100; ++i) {
            out[n++] = keccak256(abi.encode(uint256(0x400001 + i), GameSlots.TICKET_QUEUE));
        }
        require(n == out.length, "watched list size");
    }

    function _read(bytes32[] memory slots) internal view returns (bytes32[] memory vals) {
        vals = new bytes32[](slots.length);
        for (uint256 i; i < slots.length; ++i) vals[i] = vm.load(address(game), slots[i]);
    }

    function _assertSame(bytes32[] memory a, bytes32[] memory b, string memory what) internal pure {
        require(a.length == b.length, what);
        for (uint256 i; i < a.length; ++i) require(a[i] == b[i], what);
    }

    // ---------------------------------------------------------------------------------------
    // Drive
    // ---------------------------------------------------------------------------------------

    function _crank() internal returns (bool ok) {
        vm.recordLogs();
        (ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game)) continue;
            bytes32 head = logs[i].topics.length == 0 ? bytes32(0) : logs[i].topics[0];
            if (head == MINER_WORK) continue;
            digest = keccak256(abi.encode(digest, _identityEntry(head, logs[i].topics, logs[i].data)));
            ++logCount;
        }
    }

    function _refused(address who, uint32 batch, bytes4 want) internal {
        vm.prank(who);
        (bool ok, bytes memory err) = address(sdgnrs).call(abi.encodeCall(sDGNRS.claimRedemption, (0, batch)));
        require(!ok, "a claim before game over was accepted");
        require(bytes4(err) == want, "a claim before game over was refused for another reason");
    }

    /// @dev One claim: the watched words before and after are equal, the claimant is paid, and the
    ///      claim's own event names the path (roll 0: open batch unwound; ending roll: closed batch).
    function _claim(address who, uint32 batch, uint256 slot) internal {
        bytes32[] memory slots = _watched();
        bytes32[] memory before_ = _read(slots);
        uint256 ethBefore = who.balance;
        vm.recordLogs();
        vm.prank(who);
        sdgnrs.claimRedemption(0, batch);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32[] memory after_ = _read(slots);
        _assertSame(before_, after_, "a claim wrote a watched Game word");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(sdgnrs) || logs[i].topics[0] != CLAIMED) continue;
            (uint16 roll, uint256 eth, uint256 lootbox, uint256 flipPaid) =
                abi.decode(logs[i].data, (uint16, uint256, uint256, uint256));
            rollSeen[slot] = roll;
            require(lootbox == 0 && flipPaid == 0, "the post-game-over claim has no lootbox or FLIP leg");
            require(eth > 0 && who.balance > ethBefore, "the claim paid the claimant");
        }
        ++claimsMade;
    }

    /// @dev Crank the ending to game over, probing the refusal before it, claim A at game over and B
    ///      after the drain (and C, the closed batch's holder, in the dead run, between them).
    function _drive(bool claims, bool dead) internal {
        digest = 0;
        logCount = 0;
        claimsMade = 0;
        postGoCranks = 0;
        bytes4 early = dead ? NOT_RESOLVED : NOT_GAME_OVER;
        for (uint256 i; i < 40 && !game.gameOver(); ++i) {
            if (claims) {
                _refused(holderA, batchOpen, NOT_GAME_OVER);
                if (dead) _refused(holderC, batchClosed, early);
            }
            if (dead) {
                simTime += 90 days;
                vm.warp(simTime);
                for (uint256 j; j < 40 && !game.gameOver(); ++j) if (!_crank()) break;
            } else {
                _fulfillPending();
                if (!_crank()) break;
            }
        }
        require(game.gameOver(), "the ending ran to game over");
        lockedAtGameOver = game.rngLocked();
        if (claims) {
            _claim(holderA, batchOpen, 0);
            if (dead) _claim(holderC, batchClosed, 2);
        }
        for (uint256 j; j < 60; ++j) {
            if (!_crank()) break;
            ++postGoCranks;
        }
        if (claims) {
            vm.expectCall(address(game), abi.encodeWithSelector(game.resolveRedemptionLootbox.selector), 0);
            vm.expectCall(address(game), abi.encodeWithSelector(game.creditRedemptionDirect.selector), 0);
            vm.expectCall(address(coinflip), abi.encodeWithSelector(coinflip.creditFlip_g317.selector), 0);
            _claim(holderB, batchOpen, 1);
        }
        delete endWatched;
        bytes32[] memory end_ = _read(_watched());
        for (uint256 i; i < end_.length; ++i) endWatched.push(end_[i]);
    }

    function _compare(bool dead) internal {
        uint256 snap = vm.snapshotState();
        _drive(false, dead);
        bytes32 controlDigest = digest;
        uint256 controlLogs = logCount;
        bytes32[] memory controlEnd = endWatched;
        bool controlLocked = lockedAtGameOver;
        assertGt(controlLogs, 0, "the ending logged its work");
        assertEq(postGoCranks, 0, "no mining call succeeds after game over (control)");
        assertTrue(vm.revertToState(snap));
        _drive(true, dead);
        assertEq(postGoCranks, 0, "no mining call succeeds after game over (claims)");
        assertEq(lockedAtGameOver, controlLocked, "the daily lock at game over is the control's");
        assertEq(claimsMade, dead ? 3 : 2, "every claim was made");
        assertEq(logCount, controlLogs, "the ending logs the same events after the claims");
        assertEq(digest, controlDigest, "the terminal drain and draw equal the no-claim run (amount words excepted)");
        _assertSame(endWatched, controlEnd, "the watched words end where the control's end");
        emit log_named_uint("rngLocked at game over", lockedAtGameOver ? 1 : 0);
        emit log_named_uint("cranks after game over", postGoCranks);
        emit log_named_uint("roll A", rollSeen[0]);
        emit log_named_uint("roll B", rollSeen[1]);
        emit log_named_uint("roll C", rollSeen[2]);
    }

    /// @notice A word arrives: the terminal draw runs and the game ends. The two claims are on the open
    ///         batch, which unwinds at the game-over value of its tokens.
    function testClaimRedemptionTouchesNoTicketPoolOrEvState() public {
        burnInHook = true;
        _toTerminalRequest();
        (uint32 openNow,,,) = sdgnrs.redemptionBatchState();
        assertEq(openNow, batchOpen, "the terminal request closes no batch");
        _compare(false);
        assertEq(rollSeen[0], 0, "claim A unwound the open batch");
        assertEq(rollSeen[1], 0, "claim B unwound the open batch");
    }

    /// @dev Live days to the last purchase day, then a daily request closes C's batch and is never
    ///      answered; A and B burn into the batch that opens behind it.
    function _deadSetup() internal {
        _runJackpotPhase(255, 0, true);
        _buyTickets();
        _settleIdle();
        _burnFor(holderC, 2);
        (batchClosed,,,) = sdgnrs.redemptionBatchState();
        simTime += 1 days + 1;
        vm.warp(simTime);
        uint256 prior = mockVRF.lastRequestId();
        for (uint256 i; i < 300 && mockVRF.lastRequestId() == prior; ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertGt(mockVRF.lastRequestId(), prior, "a daily request is in flight");
        (uint32 open_,,,) = sdgnrs.redemptionBatchState();
        assertGt(open_, batchClosed, "the request closed the holder's batch");
        _burnFor(holderA, 0);
        _burnFor(holderB, 1);
        (batchOpen,,,) = sdgnrs.redemptionBatchState();
    }

    /// @notice No word ever arrives: the dead ending gives the closed batch its flat roll and every
    ///         claim is made after game over. C's claim is the closed batch's terminal push.
    function testClaimRedemptionTerminalPathAfterDeadEnding() public {
        _deadSetup();
        _compare(true);
        assertEq(rollSeen[0], 0, "claim A unwound the open batch");
        assertEq(rollSeen[1], 0, "claim B unwound the open batch");
        assertEq(rollSeen[2], 100, "claim C paid the closed batch at the ending's flat roll");
    }

    /// @notice A closed batch claimed after game over pays a direct push of its pro-rata share and calls
    ///         none of the live legs: no lootbox resolution, no direct credit to the Game, no FLIP credit.
    ///         sDGNRS `claimRedemption` to `_claimRedemptionFor(..., true, 0)` returning before the lootbox leg.
    function test_PostGameOverClaimRedemptionSkipsLiveLegs() public {
        _deadSetup();
        _drive(false, true);
        assertTrue(game.gameOver(), "the game is over");
        (uint80 batchTokens, uint96 ethPayout,,, uint16 rollBefore,) = sdgnrs.redemptionBatches(batchClosed);
        assertEq(rollBefore, 100, "the ending priced the closed batch at its flat roll");
        assertGt(ethPayout, 0, "the closed batch has a payout");
        uint256 expected = (uint256(ethPayout) * burned[2]) / batchTokens;
        assertGt(expected, 0, "the claim's share is positive");

        vm.expectCall(address(game), abi.encodeWithSelector(game.resolveRedemptionLootbox.selector), 0);
        vm.expectCall(address(game), abi.encodeWithSelector(game.creditRedemptionDirect.selector), 0);
        vm.expectCall(address(coinflip), abi.encodeWithSelector(coinflip.creditFlip_g317.selector), 0);
        uint256 ethBefore = holderC.balance;
        uint256 stethBefore = mockStETH.balanceOf(holderC);
        vm.recordLogs();
        vm.prank(holderC);
        sdgnrs.claimRedemption(0, batchClosed);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(sdgnrs) || logs[i].topics[0] != CLAIMED) continue;
            (uint16 roll, uint256 eth, uint256 lootbox, uint256 flipPaid) =
                abi.decode(logs[i].data, (uint16, uint256, uint256, uint256));
            assertEq(roll, 100, "the event carries the stored roll");
            assertEq(eth, expected, "the payout is ethPayout * tokens / batchTokens");
            assertEq(lootbox, 0, "no lootbox share");
            assertEq(flipPaid, 0, "no FLIP");
            ++seen;
        }
        assertEq(seen, 1, "one claim event");
        uint256 received = (holderC.balance - ethBefore) + (mockStETH.balanceOf(holderC) - stethBefore);
        assertApproxEqAbs(received, expected, 2, "the claimant received the share in ETH and stETH");
        (,,,, uint16 rollAfter,) = sdgnrs.redemptionBatches(batchClosed);
        assertEq(rollAfter, rollBefore, "the stored roll is unchanged");
    }
}
