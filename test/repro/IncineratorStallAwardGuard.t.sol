// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {Vm} from "forge-std/Vm.sol";
import {WwxrpDrawFixture} from "../fuzz/helpers/WwxrpDrawFixture.sol";
import {TicketQueueStorage} from "../fuzz/helpers/TicketQueueStorage.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title IncineratorStallAwardGuard -- the incinerator pays only against a losing armed day.
///
/// @notice The x00 incinerator pays 10% of the FLIP that the armed BAF day's direct depositors
///         burned and lost. A request keeps the day it was first sent for (a retry or a
///         coordinator swap re-sends it without re-stamping), so a stalled request's word
///         resolves the armed day itself: an even word loses that day's flip and skips the BAF
///         together, and the incinerator pays against that losing book. The control drives the
///         same fixture with no stall.
///
/// @dev Driven end to end: force level 98, then run the game across the 99 -> 100 transition
///      with even (losing) VRF words.
contract IncineratorStallAwardGuard is WwxrpDrawFixture {
    address private alice;
    address private bob;
    address private buyer;
    address private depositor;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        alice = makeAddr("incin_alice");
        bob = makeAddr("incin_bob");
        buyer = makeAddr("incin_buyer");
        depositor = makeAddr("incin_depositor");
        vm.deal(buyer, 100_000 ether);
        vm.deal(address(game), 2_000 ether);
    }

    // ==================== Helpers ====================

    function _setLevel(uint24 lvl) internal {
        _writeLevel(lvl);
        // A synthetic jump across 96 levels also jumps the retained inventory epochs.
        // Old bootstrap queues are outside this century fixture, not live L-2 work.
        uint256 s5 = uint256(vm.load(address(game), bytes32(GameSlots.RNG_REQUEST_DAY)));
        uint48 stamps = uint48(uint256(lvl) << ((lvl & 1) * 24)
            | uint256(lvl + 1) << (((lvl + 1) & 1) * 24));
        vm.store(address(game), bytes32(GameSlots.RNG_REQUEST_DAY), bytes32((s5 & ~(uint256(type(uint48).max) << 80)) | (uint256(stamps) << 80)));
        // This teleport skips activation of every earlier bootstrap future cohort,
        // not just the two prepared inventory levels. A fresh 100-level whale pass
        // must be able to reuse those expired roots. Authenticate each logical level
        // before clearing its header: physical root1 may already hold live level101.
        uint24 ff = 1 << 22;
        assertGt(TicketQueueStorage.length(address(game), lvl | ff), 0, "jump skips bootstrap obligations");
        uint256 kept100 = TicketQueueStorage.length(address(game), (lvl + 2) | ff);
        uint256 kept101 = TicketQueueStorage.length(address(game), (lvl + 3) | ff);
        // Retire every skipped level's queues — the two-slot near queues and the owners' pending
        // lanes as well as the far-future roots (queue slots and pending lanes recycle under a
        // level tag): an unretired level-2/3 cohort would refuse level 99's binding with E(),
        // freezing every purchase and keeper call after the jump.
        TicketQueueStorage.retireCompleted(address(game), lvl + 1);
        assertEq(TicketQueueStorage.length(address(game), (lvl + 2) | ff), kept100, "preserve century cohort");
        assertEq(TicketQueueStorage.length(address(game), (lvl + 3) | ff), kept101, "preserve next-century cohort");
    }

    // ==================== The stall ====================

    uint256 private constant STALL_DAYS = 3;

    function _advance() internal returns (bool ok) {
        (ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
    }

    /// @dev Reach a live cadence from deploy, then jump to level 98.
    function _bootstrapToCentury(uint256 simTime) internal returns (uint256) {
        for (uint256 d = 0; d < 100; d++) {
            if (game.currentLvl() >= 2) break;
            simTime += 1 days + 1;
            vm.warp(simTime);
            _raiseNextPool(49.9 ether);
            _raiseFuturePool(100 ether);
            _tryBuyTickets(buyer, 4000, 10 ether);
            for (uint256 j = 0; j < 80; j++) { _fulfillVrf(); if (!_advance()) break; }
        }
        assertGe(game.currentLvl(), 2, "bootstrap reached a live cadence");

        vm.mockCall(ContractAddresses.GNRUS, abi.encodeWithSignature("pickCharity(uint24)"), abi.encode());
        _setLevel(98);
        return simTime;
    }

    /// @dev Drive days until the level passes 100, or until the draw is armed when
    ///      `stopWhenArmed`. Entries are burned at level 99; self-deposits run from there.
    function _driveCentury(uint256 simTime, bool stopWhenArmed)
        internal
        returns (uint24 armedDay, bool entered, uint256)
    {
        uint24 prevArmed;
        (prevArmed, , ) = coinflip.bafDrawInfo();
        for (uint256 d = 0; d < 600 && !(stopWhenArmed && armedDay != 0); d++) {
            uint24 currentLevel = game.currentLvl();
            if (game.gameOver() || currentLevel > 100) break;

            if (currentLevel == 99 && !entered) {
                _enterAs(alice, 100);
                _enterAs(bob, 300);
                entered = true;
            }
            if (currentLevel >= 99) _selfDeposit(depositor, 1_000);

            simTime += 1 days + 1;
            vm.warp(simTime);
            _raiseNextPool(49.9 ether + d * 10 ether);
            _raiseFuturePool(100 ether);
            _tryBuyTickets(buyer, 4000, 10 ether);
            for (uint256 j = 0; j < 80; j++) { _fulfillVrf(); if (!_advance()) break; }

            // The x00 last-purchase seal arms TOMORROW's flip day: take it only on the
            // advance that changes it, with entries made, and only while it is still unresolved.
            // `level` storage sits one below the purchase level, so the x00 seal happens
            // while it reads 99.
            {
                (uint24 nowArmed, , ) = coinflip.bafDrawInfo();
                if (entered && nowArmed != prevArmed) {
                    (uint16 rp, bool w) = coinflip.getCoinflipDayResult(nowArmed);
                    if (rp == 0 && !w) armedDay = nowArmed;
                }
                prevArmed = nowArmed;
            }
        }
        return (armedDay, entered, simTime);
    }

    function testStalledCenturyIncineratorStaysCoupledToTheArmedDay() public {
        uint256 simTime = _bootstrapToCentury(block.timestamp);

        bool entered;
        uint24 armedDay;
        (armedDay, entered, simTime) = _driveCentury(simTime, true);
        assertTrue(entered, "level-99 burns were made");
        assertGt(armedDay, 0, "the x00 last-purchase day armed the draw");

        // Deposits made after the seal, still on the sealed day, stake the armed day.
        _selfDeposit(depositor, 5_000);
        (, uint96 bookTotal, uint32 bookCount) = coinflip.bafDrawInfo();
        assertGt(bookCount, 0, "the armed day's book has entries");
        assertGt(bookTotal, 0, "the armed day's book has weight");

        // The armed day opens and fires its daily request; VRF then stalls.
        simTime += 1 days + 1;
        vm.warp(simTime);
        // Complete the prior delivered read work at this clock before the fresh
        // daily seal; deliberately do not fulfil the new armed-day request.
        for (uint256 i; i < 80 && !game.rngLocked(); ++i) {
            if (!_advance()) break;
        }
        assertTrue(game.rngLocked(), "the armed day's request is outstanding");

        // Wall clock runs past the armed day; the vault owner's 20h transport retry
        // replaces the request ID while keeping the armed day as its logical day.
        uint256 originalReqId = mockVRF.lastRequestId();
        simTime += STALL_DAYS * (1 days + 1);
        vm.warp(simTime);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);

        uint256 word = uint256(keccak256("incin_stall")) & ~uint256(1); // even: a losing word
        uint256 reqId = mockVRF.lastRequestId();
        assertGt(reqId, originalReqId, "the transport retry issued a new request");
        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        assertFalse(fulfilled, "a fresh request is outstanding after the retry");
        mockVRF.fulfillRandomWords(reqId, word);

        emit log_named_uint("level at fulfilment", game.currentLvl());
        vm.recordLogs();
        // Keep the level fed so the transition can complete rather than stalling on a target.
        for (uint256 k = 0; k < 6; k++) {
            _raiseNextPool(400 ether);
            _raiseFuturePool(300 ether);
            for (uint256 j = 0; j < 40; j++) { if (!_advance()) break; }
            if (game.currentLvl() > 100) break;
            simTime += 1 days + 1;
            vm.warp(simTime);
            _tryBuyTickets(buyer, 4000, 10 ether);
            for (uint256 j = 0; j < 40; j++) { _fulfillVrf(); if (!_advance()) break; }
        }
        emit log_named_uint("level after the stall", game.currentLvl());

        (uint16 rewardPercent, bool armedWin) = coinflip.getCoinflipDayResult(armedDay);
        assertTrue(rewardPercent != 0 || armedWin, "the armed day resolved");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("IncineratorResolved(uint24,uint32,uint256,uint256,uint256)");
        uint256 found;
        uint256 flipAward;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(wwxrp) || logs[i].topics[0] != topic) continue;
            assertEq(uint256(logs[i].topics[1]), 100, "bracket 100");
            (flipAward, , ) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            found++;
        }

        emit log_named_uint("armed day", armedDay);
        emit log_named_uint("armed day won (1) or lost (0)", armedWin ? 1 : 0);
        emit log_named_uint("incinerator resolutions", found);
        emit log_named_uint("flip award", flipAward);
        emit log_named_uint("armed book total (whole FLIP)", bookTotal);

        // The award is 10% of what the armed day's direct depositors LOST. The stalled request's
        // own word resolves the armed day and makes the skip decision, so the armed day lost
        // with it. resolveIncinerator's zero-award guard for a winning book is a backstop.
        assertEq(found, 1, "the incinerator resolved");
        assertFalse(armedWin, "the armed day resolves on the stalled word and loses with the transition");
        assertGt(bookTotal, 0, "fixture: the armed book was non-empty");
        assertGt(flipAward, 0, "the award pays against the losing book");
    }

    /// @notice Control: the identical fixture with no stall. The transition word is the one
    ///         that resolves the armed day, so a paying incinerator always follows a LOSS.
    function testControlNoStallPaysOnlyAgainstALosingArmedDay() public {
        uint256 simTime = _bootstrapToCentury(block.timestamp);

        vm.recordLogs();
        (uint24 armedDay, , ) = _driveCentury(simTime, false);
        assertGt(armedDay, 0, "the x00 last-purchase day armed the draw");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("IncineratorResolved(uint24,uint32,uint256,uint256,uint256)");
        uint256 found;
        for (uint256 i2 = 0; i2 < logs.length; i2++) {
            if (logs[i2].emitter == address(wwxrp) && logs[i2].topics[0] == topic) found++;
        }
        (, bool armedWin) = coinflip.getCoinflipDayResult(armedDay);
        emit log_named_uint("control: armed day", armedDay);
        emit log_named_uint("control: armed day won (1) or lost (0)", armedWin ? 1 : 0);
        emit log_named_uint("control: incinerator resolutions", found);
        assertEq(found, 1, "control: the incinerator resolved");
        assertFalse(armedWin, "control: an unstalled payout always follows a losing armed day");
        (, uint96 bookTotal, ) = coinflip.bafDrawInfo();
        assertGt(bookTotal, 0, "control: the losing book was non-empty");
    }

    // ==================== Driven-loop internals ====================

    /// @dev Fulfill any pending VRF request with an even word: it loses the day's coinflip and
    ///      skips its BAF. No reverseFlip nudges run here, so the coin word keeps the parity.
    function _fulfillVrf() internal {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return;

        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return;

        uint256 randomWord = uint256(
            keccak256(abi.encode("incin_word", block.timestamp, game.currentLvl(), reqId))
        );
        randomWord &= ~uint256(1);
        if (randomWord < 2) randomWord = 2;
        try mockVRF.fulfillRandomWords(reqId, randomWord) {} catch {}
    }
}
