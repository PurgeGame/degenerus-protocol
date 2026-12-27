// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {StageDayFixture} from "./helpers/CompleteDayFixtures.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";

/// @notice A foil pack binds to the next frozen generation cohort, never to
///         a purchase day or an already requested/public word.
contract FoilGenerationFreshRequest is StageDayFixture {
    uint256 private constant WORD_NORMAL = 0xA11CE;
    uint256 private constant WORD_LATE = 0xBEEF_0001;
    uint256 private constant WORD_FRESH = 0xC0FFEE_0002;

    DegenerusGameLens private lens;

    function setUp() public {
        _deployProtocol();
        lens = new DegenerusGameLens();
        mockVRF.fundSubscription(1, 100e18);
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
    }

    /// @dev Multi-day VRF stall: the fulfil crank records every gap day's word and the wall
    ///      day's and skips the gap. A buy before or after the wall day seals resolves
    ///      against a day whose word is still unset.
    function test_BuyDuringRewalkResolvesAgainstUnsetWord() public {
        _runStageNewDay(WORD_NORMAL);
        _runStageNewDay(WORD_NORMAL ^ 1);

        _t += 1 days;
        vm.warp(_t);
        game.mineRun(0);
        uint24 R = game.currentDayView_g542950();
        uint256 reqR = mockVRF.lastRequestId();
        assertTrue(game.rngLocked(), "R requested on its own day");

        _t += 3 days;
        vm.warp(_t);
        assertEq(game.currentDayView_g542950(), R, "calendar stall preserves the outstanding logical day");
        uint24 W = R + 1;
        mockVRF.fulfillRandomWords(reqR, WORD_LATE);
        // R seals on its late word. Once R's read cohort drains, the same crank chain issues
        // W's fresh daily request under the lock (a fresh normal request waits only for the
        // read consumers, so there is no unlocked window between the two).
        uint256 fresh = _crankUntilFreshRequest(reqR);
        assertEq(_fixtureGameDay(), W, "fresh request commits the next logical day");
        assertTrue(game.rngLocked(), "W's fresh request holds the lock");

        mockVRF.fulfillRandomWords(fresh, WORD_FRESH);
        // A full-gas call can publish and finish W in one transaction; small calls stop at the
        // first checkpoint after W's word is recorded, while its jackpot is still owed.
        _crankSmallUntilWordRecorded(W);
        assertTrue(game.rngWordForDay(W) != 0, "W's word recorded by the fulfil crank");
        assertEq(_fixtureGameDay(), W, "publication preserves the requested day");
        assertTrue(game.rngLocked(), "W's jackpot still owed under the lock");

        // Every word through W is public and the lock is up: a buy resolves against W+1.
        address early = makeAddr("foil_early");
        _buy(early);
        _assertQueuedForFreshRng(early);

        // W seals; caught up and unlocked, a buy still resolves against W+1.
        _mineUntilLockReleased();
        assertEq(_fixtureGameDay(), W, "sealed W");
        address late = makeAddr("foil_late");
        _buy(late);
        _assertQueuedForFreshRng(late);
        // Deliver and drain whatever W's own session still owes (its read cohort and any
        // mid-day request the crank issued for it) before the calendar moves.
        _settleGame(WORD_NORMAL);
        assertEq(_fixtureGameDay(), W, "W stays the sealed day until W+1");
        _assertQueuedForFreshRng(late);
        _t += 1 days;
        vm.warp(_t);
        assertEq(game.rngWordForDay(W + 1), 0, "W+1 unrequested before its own day");
        game.mineRun(0);
        assertTrue(game.rngLocked(), "W+1 requested on its own day");
        _settleGame(WORD_NORMAL);
        _assertResolvedOn(early, W + 1);
        _assertResolvedOn(late, W + 1);
    }

    /// @dev The pre-request slice on a normal day (wall day rolled, request not yet fired)
    ///      also resolves against tomorrow, not today.
    function test_PreRequestSliceResolvesAgainstTomorrow() public {
        _runStageNewDay(WORD_NORMAL);
        _runStageNewDay(WORD_NORMAL ^ 1);
        _t += 1 days;
        vm.warp(_t);
        uint24 today = game.currentDayView_g542950();
        assertEq(_fixtureGameDay(), today, "calendar reset leaves the requested day unchanged");
        assertFalse(game.rngLocked(), "no request yet");
        address buyer = makeAddr("foil_slice");
        _buy(buyer);
        _assertQueuedForFreshRng(buyer);
        game.mineRun(0);
        assertTrue(game.rngLocked(), "tomorrow requested");
        _settleGame(WORD_NORMAL);
        _assertResolvedOn(buyer, today + 1);
    }

    function _buy(address buyer) private {
        vm.deal(buyer, 100 ether);
        vm.prank(buyer);
        game.purchaseOrderFor{value: 50 ether}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
    }

    function _foilRecord(address buyer) private view returns (DegenerusGameLens.FoilRecordEntry memory f) {
        uint24 lvl = game.currentLvl();
        f = lens.foilRecordOf(address(game), lvl, buyer);
        if (!f.present) f = lens.foilRecordOf(address(game), lvl + 1, buyer);
    }

    function _assertResolvedOn(address buyer, uint24 day) private view {
        DegenerusGameLens.FoilRecordEntry memory f = _foilRecord(buyer);
        assertTrue(f.resolved, "the next requested word resolves the pack");
        assertEq(f.generatedDay, day, "generated under that request's day");
    }

    function _assertQueuedForFreshRng(address buyer) private view {
        DegenerusGameLens.FoilRecordEntry memory f = _foilRecord(buyer);
        assertTrue(f.present, "foil record written");
        assertEq(f.resolveDay, 0, "purchase records no day");
        assertFalse(f.resolved, "new purchase waits for its own cohort request");
    }

    /// @dev Settle the current day: deliver every outstanding request (the daily one and any
    ///      mid-day request the crank issues for pending value or a shut Craps window), drain its
    ///      read consumers, and return once today is sealed, unlocked and idle.
    function _settleGame(uint256 vrfWord) internal override {
        for (uint256 d; d < 240; d++) {
            _fulfillPending(vrfWord);
            if (!game.rngLocked()) _finishReadConsumers();
            if (_settled()) return;
            if (game.advanceDue()) game.mineRun(0);
        }
        revert("harness: day never settled");
    }

    function _settled() internal view returns (bool) {
        return _fixtureGameDay() == game.currentDayView_g542950() && !game.rngLocked() && !game.advanceDue()
            && !_vrfRequestOpen();
    }

    /// @dev Crank until the engine issues a request after `previous`; returns its id.
    function _crankUntilFreshRequest(uint256 previous) internal returns (uint256 id) {
        for (uint256 i; i < 64; ++i) {
            game.mineRun(0);
            id = mockVRF.lastRequestId();
            if (id != previous) return id;
        }
        revert("harness: no fresh request");
    }

    function _fulfillPending(uint256 vrfWord) internal {
        OpenVrfRequest.answer(mockVRF, vrfWord);
    }

    /// @dev Small-gas mining calls: each runs its mandatory unit and stops where the next
    ///      estimate does not fit. A call too small for its mandatory unit reverts whole, so the
    ///      allowance steps up until one lands.
    function _crankSmallUntilWordRecorded(uint24 day) internal {
        uint256 gasCap = 500_000;
        for (uint256 i; i < 64 && game.rngWordForDay(day) == 0; ++i) {
            (bool ok,) = address(game).call{gas: gasCap}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) gasCap += 250_000;
        }
    }
}
