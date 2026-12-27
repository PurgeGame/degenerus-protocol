// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title StaleBufferedDailyWordClamp — a daily VRF word delivered on its request day but left
///        unconsumed across the day boundary resolves ONLY its request day; the following day
///        is settled by a fresh VRF request.
///
/// @notice The daily request records its day (rngRequestDay) and the word is applied to that
///         day, however late. The word is public from its fulfillment tx while flip deposits
///         still target D+1, so applying it to D+1 would resolve those deposits against a known
///         word; D+1 takes its own request instead.
contract StaleBufferedDailyWordClamp is DeployProtocol {
    // Opposite low bits so a word-reuse regression flips day D+1's coinflip outcome.
    uint256 private constant WORD_D = 0xC0FFEE01; // odd  -> win
    uint256 private constant WORD_E = 0xB16B00B0; // even -> loss

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
    }

    /// @dev Complete a full day: mineFlip -> fulfill the pending daily word -> drain until unlocked.
    function _completeDay(uint256 vrfWord) internal {
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(reqId, vrfWord);
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }
    }

    function test_bufferedDailyWord_resolvesRequestDayOnly() public {
        // Anchor the purchase phase with a small ticket buy.
        address buyer = makeAddr("buyer");
        vm.deal(buyer, 100 ether);
        vm.prank(buyer);
        game.purchaseOrderFor{value: 0.05 ether}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);

        // Warp via vm.getBlockTimestamp(): the optimizer treats the TIMESTAMP opcode as
        // invariant within a transaction, so `block.timestamp` expressions are unreliable
        // across vm.warp calls in the same test frame.
        // Seal the first post-deploy day normally.
        _completeDay(0xDEAD0001);
        _finishReadConsumers();
        uint24 idxSealed = _fixtureGameDay();

        // Day D: fire the daily request, then the word arrives the SAME day — but no advance
        // consumes it before the boundary. From the fulfillment tx onward the word is public
        // while playCoinflip is still open (those deposits target day D+1).
        vm.warp(vm.getBlockTimestamp() + 1 days);
        game.mineRun(0);
        assertTrue(game.rngLocked(), "daily VRF request in flight on day D");
        uint24 dayD = game.currentDayView_g542950();
        assertEq(dayD, idxSealed + 1, "day D is the in-progress day");
        uint256 staleReqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(staleReqId, WORD_D);
        assertTrue(game.isRngFulfilled(), "word buffered (public) before the boundary");

        // Day D+1: the buffered word must resolve day D only. The daily index already reads D (it
        // advances at the request), so it cannot be the stop condition. The call that seals D may
        // go straight on to D+1's request, so the drive stops once D is unlocked or that request
        // is out.
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i = 0; i < 20; i++) {
            game.mineRun(0);
            if (!game.rngLocked() || mockVRF.lastRequestId() != staleReqId) break;
        }
        assertTrue(!game.rngLocked() || mockVRF.lastRequestId() != staleReqId, "day D was sealed");
        assertEq(game.rngWordForDay(dayD), WORD_D, "request day resolved with its own raw word");
        assertEq(game.rngWordForDay(dayD + 1), 0, "buffered word NOT reused for day D+1");
        (uint16 rpD, bool winD) = coinflip.getCoinflipDayResult(dayD);
        assertTrue(rpD != 0, "day D coinflip settled");
        assertTrue(winD, "day D win bit matches WORD_D & 1");
        (uint16 rpE, ) = coinflip.getCoinflipDayResult(dayD + 1);
        assertEq(rpE, 0, "day D+1 coinflip untouched by the stale word");

        // Day D+1 gets its OWN request — entropy unknown to any deposit that targeted it.
        if (!game.rngLocked()) {
            _finishReadConsumers();
            game.mineRun(0);
        }
        assertTrue(game.rngLocked(), "fresh daily VRF request in flight for day D+1");
        uint256 freshReqId = mockVRF.lastRequestId();
        assertTrue(freshReqId != staleReqId, "day D+1 word comes from a new request");
        mockVRF.fulfillRandomWords(freshReqId, WORD_E);
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }
        assertEq(_fixtureGameDay(), dayD + 1, "day D+1 sealed");
        assertEq(game.rngWordForDay(dayD + 1), WORD_E, "day D+1 resolved with the fresh word");
        (uint16 rpE2, bool winE) = coinflip.getCoinflipDayResult(dayD + 1);
        assertTrue(rpE2 != 0, "day D+1 coinflip settled");
        assertFalse(winE, "day D+1 win bit matches WORD_E & 1 (a reuse regression flips this)");
    }
}
