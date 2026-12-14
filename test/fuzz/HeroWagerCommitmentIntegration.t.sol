// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {RedemptionFixture} from "./helpers/RedemptionFixture.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @dev Full deployment, real wagers, mineFlip requests, Admin retry and VRF
///      callbacks. No hero storage or request metadata is injected by this test.
contract HeroWagerCommitmentIntegrationTest is RedemptionFixture {
    uint256 private constant HERO_MASK = ((uint256(1) << 30) - 1) | (uint256(1) << 38);

    function _bet(uint8 symbol, uint128 amount) private {
        vm.deal(alice, 100 ether);
        vm.prank(alice);
        game.betDegenerette{value: amount}(0, 0, amount, 1, symbol);
    }
    function _metadata() private view returns (uint256) {
        return uint256(game.extsload_g2807007(bytes32(GameSlots.LOOTBOX_RNG_PACKED))) & HERO_MASK;
    }
    function _retry() private {
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        admin.retryGameRng();
    }

    function test_LateWagersAcrossSeveralDaysAllEnterNextCommitment() public {
        _bet(13, 0.01 ether);
        uint24 originalDay = game.currentDayView_g542950();
        assertEq(game.getDailyHeroWager(originalDay, 1, 5), 100);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertTrue(_runUntilNewRequestOrIdle(), "fresh daily request");
        assertTrue(game.rngLocked());
        uint256 originalRequest = mockVRF.lastRequestId();
        uint256 committed = _metadata();
        assertEq(uint24(committed), originalDay + 1);
        assertEq(game.getDailyHeroWager(originalDay, 1, 5), 100);

        _bet(15, 0.02 ether);
        vm.warp(vm.getBlockTimestamp() + 20 hours);
        uint256 beforeRetry = _metadata();
        _retry();
        assertGt(mockVRF.lastRequestId(), originalRequest);
        assertEq(_metadata(), beforeRetry, "daily retry cannot rotate or clear either pool");
        for (uint256 i; i < 3; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            _bet(15, 0.02 ether);
            assertEq(game.getDailyHeroWager(originalDay, 1, 5), 100, "frozen pool survives stalled days");
            assertEq(game.getDailyHeroWager(game.currentDayView_g542950(), 1, 7), (i + 2) * 200);
        }
        uint24 nextDay = game.currentDayView_g542950() + 1;
        uint256 delayed = mockVRF.lastRequestId();
        assertTrue(_fulfillPending(0xBEEF));
        assertEq(_metadata(), beforeRetry, "callback does not rotate hero buffers");
        assertTrue(_runUntilNewRequestOrIdle(), "settle delayed session and commit accumulated wagers");
        assertGt(mockVRF.lastRequestId(), delayed);
        assertTrue(game.rngLocked(), "next commitment is daily");
        assertEq(uint24(_metadata()), nextDay);
        assertEq(game.getDailyHeroWager(nextDay - 1, 1, 7), 800, "all four late bets enter next frozen draw");
        assertEq(game.getDailyHeroWager(nextDay, 1, 7), 0, "new accumulator is logically empty");
        assertEq(game.getDailyHeroWager(originalDay, 1, 5), 0, "retired commitment is inaccessible");
    }

    function test_MiddayRequestRetryAndCallbackDoNotRotateHeroPools() public {
        _bet(13, 0.01 ether);
        uint256 beforeRequest = _metadata();
        _sendMiddayRequest();
        assertEq(_metadata(), beforeRequest, "midday request leaves hero pools intact");
        uint256 request = mockVRF.lastRequestId();
        vm.warp(vm.getBlockTimestamp() + 20 hours);
        _retry();
        assertGt(mockVRF.lastRequestId(), request);
        assertFalse(game.rngLocked(), "retry retains midday kind");
        assertEq(_metadata(), beforeRequest, "midday retry leaves hero pools intact");
        assertTrue(_fulfillPending(0xCAFE));
        assertEq(_metadata(), beforeRequest, "midday callback leaves hero pools intact");
        assertEq(game.getDailyHeroWager(game.currentDayView_g542950(), 1, 5), 100);
    }
    /// @dev Make the purchase timeout decide: the last completed day is 30 days past the level's
    ///      start with the target unmet, and the wall day has moved on.
    function _ageIntoTimeout() private {
        bytes32 poolSlot = bytes32(GameSlots.PRIZE_POOLS_PACKED);
        uint256 pools = uint256(vm.load(address(game), poolSlot));
        vm.store(address(game), poolSlot, bytes32(pools & ~((uint256(1) << 128) - 1)));
        uint256 header = uint256(vm.load(address(game), bytes32(0)));
        vm.store(address(game), bytes32(0), bytes32(header & ~(uint256(0xff) << 136)));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setRequestedFixtureDay(game.currentDayView_g542950() + 31);
    }

    uint256 private refusals;

    /// @dev A far larger wager on a third symbol, refused with `GameOver` and booking nothing.
    function _wagerRefused() private {
        vm.deal(alice, 1_000 ether);
        vm.prank(alice);
        (bool ok, bytes memory err) = address(game).call{value: 500 ether}(
            abi.encodeCall(game.betDegenerette, (0, 0, uint128(500 ether), 1, 20))
        );
        assertFalse(ok, "the wager is refused");
        assertEq(bytes4(err), bytes4(keccak256("GameOver()")), "refused with GameOver");
        assertEq(game.getDailyHeroWager(game.currentDayView_g542950(), 2, 4), 0, "no wager was booked");
        ++refusals;
    }

    /// @dev Send the terminal request, deliver `word` and crank to game over. With `attempt`, the
    ///      wager is attempted after the request, before the word, and after every mining call.
    ///      Returns a digest of every log the Game emitted from the delivery on, and their count.
    function _terminalDrawDigest(uint256 word, bool attempt) private returns (bytes32 digest, uint256 count) {
        assertTrue(_runUntilNewRequestOrIdle(), "the terminal request is sent");
        if (attempt) _wagerRefused();
        vm.recordLogs();
        for (uint256 i; i < 300 && !game.gameOver(); ++i) {
            _fulfillPending(word);
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
            if (attempt) _wagerRefused();
        }
        assertTrue(game.gameOver(), "the ending ran to game over");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game)) continue;
            digest = keccak256(abi.encode(digest, logs[i].topics, logs[i].data));
            ++count;
        }
    }

    /// Once the ending has latched, a wager is refused (before the terminal request, after it and
    /// between the ending's mining calls), so the live hero pool the terminal draw reads is the one
    /// the latch found.
    function test_TerminalHeroPoolClosedAfterLiveness() public {
        _bet(13, 0.01 ether);
        _bet(15, 0.02 ether);
        _ageIntoTimeout();
        assertTrue(game.livenessTriggered(), "the purchase timeout has decided");
        assertFalse(game.rngLocked(), "no daily request is out yet");
        uint256 snap = vm.snapshotState();

        // Twin A: the ending runs with the two wagers.
        (bytes32 baseline, uint256 baseCount) = _terminalDrawDigest(0xFEED, false);
        assertGt(baseCount, 0, "the terminal draw logged its work");

        // Twin B: a far larger wager on a third symbol is attempted before the request, after it,
        // and after every mining call of the ending, and is refused each time.
        assertTrue(vm.revertToState(snap));
        refusals = 0;
        _wagerRefused();
        (bytes32 attempted, uint256 attemptCount) = _terminalDrawDigest(0xFEED, true);
        emit log_named_uint("refused wager attempts", refusals);
        assertGe(refusals, 3, "refused before the request, after it and between mining calls");
        assertEq(attemptCount, baseCount, "the terminal draw logs the same number of events");
        assertEq(attempted, baseline, "the terminal draw is the same as without the attempt");
    }
}
