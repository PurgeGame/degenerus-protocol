// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {PromotionIntervalFixture} from "./helpers/PromotionIntervalFixture.sol";
import {TicketQueueStorage} from "./helpers/TicketQueueStorage.sol";
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @notice The routed ticket level from the request that ends a purchase phase: buys stay on the
///         promoted level until its final jackpot day's request, then move to the next level, and
///         the routed level never steps back. Full protocol from a seeded purchase phase
///         (PromotionIntervalFixture); every request, callback and advance is production code.
contract PromotionIntervalRoutingTest is PromotionIntervalFixture {
    /// @notice From the request that ends a standard level's purchase phase until consolidation,
    ///         buys route to the promoted level.
    function test_IntervalRoutesBuysToThePromotedLevel() public {
        _seedStandard();
        _toInterval();
        assertFalse(game.jackpotPhase(), "non-vacuity: consolidation has not run");
        _checkStage(CLOSING, "interval");
    }

    /// @notice Across purchase phase -> ordinary purchase-day lock -> last purchase day ->
    ///         interval -> consolidation -> jackpot days -> final jackpot request -> phase end ->
    ///         next purchase phase, the routed level is the promoted level until the final
    ///         request, then the next level. It is also sampled after every advance checkpoint
    ///         and request, where mintPrice must be its price and it must never decrease.
    function test_RoutedLevelNeverStepsBackAcrossTheLevel() public {
        _seedStandard();
        sampleRouting = true;
        _checkStage(CLOSING, "purchase phase");
        _requestNextDaily();
        (, bool jackpot, bool lastPurchase, bool locked,) = game.purchaseInfo_g1027();
        assertTrue(locked && !lastPurchase && !jackpot, "non-vacuity: an ordinary purchase-day lock");
        _checkStage(CLOSING, "ordinary purchase-day lock");
        _sealDay(0xDA113);
        _checkStage(CLOSING, "last purchase day");
        _requestNextDaily();
        _assertInterval();
        _checkStage(CLOSING, "interval");
        _consolidate();
        _checkStage(CLOSING, "after consolidation");
        _finishDay();
        _checkStage(CLOSING, "first jackpot day sealed");
        _requestNextDaily();
        assertEq(_phaseDay(), 1);
        _checkStage(CLOSING, "second jackpot day request");
        _sealDay(0x5EC0D);
        assertEq(_phaseDay(), 2, "non-vacuity: the third jackpot day is next");
        _checkStage(CLOSING, "unlocked before the final jackpot request");
        _requestNextDaily();
        _checkStage(NEXT, "final jackpot day request");
        _toNextPurchasePhase();
        _checkStage(NEXT, "next purchase phase");
        assertGt(routingSamples, 20, "non-vacuity: the advance was sampled step by step");
        assertEq(lastSampledRouted, NEXT);
    }

    /// @notice A turbo level's promoting request is also its final jackpot request, so it routes
    ///         buys to the next level.
    function test_TurboPromotingRequestRoutesBuysToTheNextLevel() public {
        // A purchase phase that meets its target the day it opens takes the early turbo.
        _seed(BASE, 0, 51 ether);
        _requestNextDaily();
        (uint24 lvl, bool jackpot, bool lastPurchase, bool locked,) = game.purchaseInfo_g1027();
        assertEq(lvl, CLOSING, "non-vacuity: the turbo request promoted the level");
        assertTrue(locked && lastPurchase && !jackpot, "non-vacuity: before consolidation");
        assertEq(game.jackpotDuration(), 1, "non-vacuity: a turbo level");
        _checkStage(NEXT, "turbo promoting request");
    }

    /// @notice Tickets bought in the interval join the promoted level's committed cohort: they
    ///         are generated as traits at that level before its last draw and none is left
    ///         queued when the level ends.
    function test_IntervalTicketsAreDrawnBeforeTheLastDrawAndNotStranded() public {
        _seedStandard();
        _toInterval();
        address p = _newActor("intervalTickets");
        _buyTickets(p, 2);
        assertEq(game.entriesOwedView(CLOSING, p), 8, "non-vacuity: queued at the promoted level");
        _toSecondJackpotRequest();
        _sealDay(0x5EC0D);
        assertEq(_phaseDay(), 2, "non-vacuity: the level's last draw has not been requested");
        assertEq(game.entriesOwedView(CLOSING, p), 0, "the interval tickets left the queue");
        assertEq(_minted(CLOSING, p), 8, "the interval tickets are traits of the promoted level");
        for (uint256 i; i < cohort.length; ++i) {
            assertEq(_minted(CLOSING, cohort[i]), 8, "non-vacuity: the committed cohort is traits of the level");
        }
        _requestNextDaily();
        _toNextPurchasePhase();
        assertEq(game.entriesOwedView(CLOSING, p), 0, "nothing of the interval buy is queued at the ended level");
        for (uint256 i; i < cohort.length; ++i) {
            assertEq(game.entriesOwedView(CLOSING, cohort[i]), 0, "nothing of the cohort is queued at the ended level");
        }
    }
}

/// @notice FLIP buys only tickets of a level whose prize pool is full: buys routed to the current
///         level (from the request that ends its purchase phase to its final jackpot request)
///         always qualify; buys routed to the next level need the redemption window.
contract PromotionIntervalFlipTest is PromotionIntervalFixture {
    /// @dev Leaves out GNRUS's own FLIP buy at the phase-ending request. It opens the window as soon as
    ///      GNRUS holds FLIP, and the protocol's AFKing seats pay it some without any player.
    function _withoutGnrusBuy() private {
        vm.mockCall(ContractAddresses.GAME_MINT_MODULE, abi.encodeWithSignature("redeemGnrusFlip()"), "");
    }

    /// @notice With the window open, a redemption in the interval queues at the promoted level.
    function test_FlipRedeemInTheIntervalQueuesAtThePromotedLevel() public {
        _seedStandard();
        _toLastPurchaseDay();
        address opener = _newActor("opener");
        _fundFlip(opener);
        _redeemOneTicket(opener);
        assertTrue(_windowOpen(), "non-vacuity: a target-met redemption latched the window");
        _requestNextDaily();
        assertEq(game.currentLvl(), CLOSING);
        assertTrue(_windowOpen(), "non-vacuity: a standard promoting request keeps the window open");

        address buyer = _newActor("intervalFlip");
        _fundFlip(buyer);
        _redeemOneTicket(buyer);
        assertEq(game.entriesOwedView(CLOSING, buyer), 4, "the FLIP tickets queue at the promoted level");
        assertEq(game.entriesOwedView(NEXT, buyer), 0, "not at the level after it");
    }

    /// @notice On a jackpot day, with the window never opened and the next level's target unmet,
    ///         a redemption routed to the current level succeeds, unlocked or under the lock.
    function test_FlipRedeemOnJackpotDaysNeedsNoWindow() public {
        _withoutGnrusBuy();
        _seedStandard();
        _toInterval();
        assertFalse(_windowOpen(), "non-vacuity: nothing opened the window");
        _consolidate();
        _finishDay();
        assertTrue(game.jackpotPhase() && !game.rngLocked(), "non-vacuity: an unlocked jackpot day");
        assertLe(game.nextPrizePoolView(), game.prizePoolTargetView(), "non-vacuity: the next level's target is unmet");

        address buyer = _newActor("jackpotFlip");
        _fundFlip(buyer);
        _redeemOneTicket(buyer);
        assertEq(game.entriesOwedView(CLOSING, buyer), 4, "unlocked jackpot day: queued at the current level");

        _requestNextDaily();
        assertEq(_phaseDay(), 1, "non-vacuity: a non-final jackpot request holds the lock");
        address locked = _newActor("lockedJackpotFlip");
        _fundFlip(locked);
        _redeemOneTicket(locked);
        assertEq(game.entriesOwedView(CLOSING, locked), 4, "locked jackpot day: queued at the current level");
        assertFalse(_windowOpen(), "the window stays closed");
    }

    /// @notice From the final jackpot request, FLIP purchases revert until the next level's
    ///         target is met; then the window opens again.
    function test_FlipRedeemAfterTheFinalJackpotRequestWaitsForTheNextTarget() public {
        _seedStandard();
        _toInterval();
        _toSecondJackpotRequest();
        _toFinalJackpotRequest();
        address buyer = _newActor("lateFlip");
        _fundFlip(buyer);
        assertEq(_routed(), NEXT, "non-vacuity: the final request routes to the next level");
        _assertFlipRefused(buyer);

        _toNextPurchasePhase();
        assertFalse(game.livenessTriggered());
        assertLe(game.nextPrizePoolView(), game.prizePoolTargetView(), "non-vacuity: the next target is unmet");
        _assertFlipRefused(buyer);

        _fillNextPoolPastTarget();
        _redeemOneTicket(buyer);
        assertTrue(_windowOpen(), "the target-met redemption opens the window");
        assertEq(game.entriesOwedView(NEXT, buyer), 4, "queued at the next level");
    }

    /// @notice A century level takes FLIP while it fills and stops at the request that starts its
    ///         jackpots. Whale-pass FLIP is priced at the century ticket until that request and at
    ///         the next level's after it, so FLIP at the lower price never buys the century level.
    ///         ETH still buys it, FLIP buys the next level once that level's target is met, and the
    ///         first jackpot day does not ask for a FLIP ticket.
    function test_CenturyFlipRedeemClosesWhenItsJackpotsBegin() public {
        _toCenturyLastPurchaseDay(OLD_PHASE_DAYS);
        assertEq(game.jackpotDuration(), 3, "non-vacuity: a three-day century level");
        address referrer = _newActor("referrer");
        _giveWalletId(referrer);
        vm.prank(referrer);
        affiliate.createAffiliateCode(bytes32("CENTURY"), 25);
        assertEq(_passKickback("early"), 0.4 ether * 1000 / _price(100), "pass FLIP at the century ticket's price");
        address holder = _newActor("centuryFlip");
        _fundFlip(holder);
        _redeemOneTicket(holder);
        assertEq(game.entriesOwedView(100, holder), 4, "FLIP buys the century level on its last purchase day");

        _requestNextDaily();
        assertEq(game.currentLvl(), 100, "non-vacuity: the request promoted the century level");
        assertEq(_routed(), 100, "non-vacuity: tickets still route to it");
        _assertFlipRefused(holder);
        assertNotEq(uint8(_activeQuests() >> 88), QT_MINT_FLIP, "no FLIP ticket quest without FLIP tickets");
        _sealDay(0xC0450);
        assertTrue(game.jackpotPhase() && _phaseDay() == 1, "non-vacuity: the first jackpot day is over");
        assertEq(_passKickback("late"), 0.4 ether * 1000 / _price(101), "pass FLIP at the next level's price");
        _assertFlipRefused(holder);
        address ethBuyer = _newActor("centuryEth");
        _buyTickets(ethBuyer, 1);
        assertEq(game.entriesOwedView(100, ethBuyer), 4, "ETH still buys the century level");

        _requestNextDaily();
        _assertFlipRefused(holder);
        _sealDay(0x5EC0D);
        assertEq(_routed(), 100, "non-vacuity: the final draw is not requested yet");
        _assertFlipRefused(holder);
        _requestNextDaily();
        _sealDay(0xF1A1);
        assertFalse(game.jackpotPhase(), "non-vacuity: the century's jackpots are over");
        _assertFlipRefused(holder);
        _fillNextPoolPastTarget();
        _redeemOneTicket(holder);
        assertEq(game.entriesOwedView(101, holder), 4, "FLIP buys the next level once its target is met");
    }

    /// @notice A century level that fills in a day has one jackpot day: its request moves tickets to
    ///         the next level, so FLIP stops buying the century level at that same request.
    function test_CenturyTurboFlipRedeemClosesAtTheSameRequest() public {
        _toCenturyLastPurchaseDay(0);
        assertEq(game.jackpotDuration(), 1, "non-vacuity: a turbo century level");
        address holder = _newActor("centuryFlip");
        _fundFlip(holder);
        _redeemOneTicket(holder);
        assertEq(game.entriesOwedView(100, holder), 4, "FLIP buys the century level on its last purchase day");

        _requestNextDaily();
        assertEq(game.currentLvl(), 100, "non-vacuity: the request promoted the century level");
        assertEq(_routed(), 101, "the only jackpot request moves tickets to the next level");
        _assertFlipRefused(holder);
        _sealDay(0xC0450);
        assertFalse(game.jackpotPhase(), "non-vacuity: the century's jackpots are over");
        _assertFlipRefused(holder);
        _fillNextPoolPastTarget();
        _redeemOneTicket(holder);
        assertEq(game.entriesOwedView(101, holder), 4, "FLIP buys the next level once its target is met");
    }

    /// @dev Plays from a seeded level 99 to level 100's last purchase day.
    function _toCenturyLastPurchaseDay(uint24 purchaseAge) private {
        _seed(99, purchaseAge, 51 ether);
        // Level 100's early queue drains two levels before it opens; the jump to 99 skips that.
        TicketQueueStorage.retireCompleted(address(game), 100);
        _buyTickets(_newActor("cohort"), 2);
        _requestNextDaily();
        _sealDay(0xDA113);
        (,, bool lastPurchase,,) = game.purchaseInfo_g1027();
        assertTrue(lastPurchase && _routed() == 100, "non-vacuity: level 100's last purchase day");
    }

    /// @dev The buyer's 25% kickback on two whale passes (8 ETH at the 20% fresh rate).
    function _passKickback(string memory label) private returns (uint256) {
        address buyer = _newActor(label);
        vm.deal(buyer, 8 ether);
        vm.prank(buyer);
        game.purchaseWhalePass{value: 8 ether}(0, 2, bytes32("CENTURY"));
        return coinflip.coinflipAmount(buyer);
    }

    function _assertFlipRefused(address who) private {
        vm.prank(who);
        vm.expectRevert(bytes4(keccak256("E()")));
        game.redeemFlip(0, 400);
    }

    /// @notice In a purchase phase whose target is unmet, a FLIP purchase reverts; the same
    ///         purchase succeeds once real ETH buys meet the target.
    function test_FlipRedeemBeforeThePurchaseTargetReverts() public {
        _seed(BASE, OLD_PHASE_DAYS, 49 ether);
        assertFalse(game.livenessTriggered());
        assertLe(game.nextPrizePoolView(), game.prizePoolTargetView(), "non-vacuity: the target is unmet");
        address buyer = _newActor("earlyFlip");
        _fundFlip(buyer);
        _assertFlipRefused(buyer);
        assertFalse(_windowOpen());

        _fillNextPoolPastTarget();
        _redeemOneTicket(buyer);
        assertTrue(_windowOpen(), "positive control: the same purchase opens the window once the target is met");
        assertEq(game.entriesOwedView(CLOSING, buyer), 4, "queued at the purchase level");
    }

    /// @notice A window opened on the last purchase day stays open through the interval and the
    ///         non-final jackpot days, and the final jackpot request clears it.
    function test_WindowOpenedOnTheLastPurchaseDayClosesAtTheFinalJackpotRequest() public {
        _seedStandard();
        _toLastPurchaseDay();
        address opener = _newActor("opener");
        _fundFlip(opener);
        _redeemOneTicket(opener);
        assertTrue(_windowOpen(), "non-vacuity: the window opened");
        _requestNextDaily();
        assertTrue(_windowOpen(), "open in the interval");
        _toSecondJackpotRequest();
        assertTrue(_windowOpen(), "open at a non-final jackpot request");
        _toFinalJackpotRequest();
        assertFalse(_windowOpen(), "the final jackpot request clears the window");
        address late = _newActor("late");
        _fundFlip(late);
        _assertFlipRefused(late);
    }

    /// @notice An early-turbo promoting request is its final jackpot request: it clears a window
    ///         opened in the purchase phase, and a FLIP purchase routed to the next level reverts.
    function test_EarlyTurboPromotingRequestClosesTheWindow() public {
        _seed(BASE, 0, 51 ether);
        address opener = _newActor("opener");
        _fundFlip(opener);
        _redeemOneTicket(opener);
        assertTrue(_windowOpen(), "non-vacuity: the window opened");
        _requestNextDaily();
        assertEq(game.currentLvl(), CLOSING, "non-vacuity: the turbo request promoted the level");
        assertEq(game.jackpotDuration(), 1, "non-vacuity: a turbo level");
        assertFalse(_windowOpen(), "the turbo promoting request clears the window");
        assertEq(_routed(), NEXT);
        address late = _newActor("late");
        _fundFlip(late);
        _assertFlipRefused(late);
    }

    /// @dev Real ETH ticket buys until the next pool exceeds the target (90% of a buy goes to next).
    function _fillNextPoolPastTarget() private {
        uint256 deficit = game.prizePoolTargetView() - game.nextPrizePoolView();
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        _buyTickets(_newActor("filler"), (deficit * 10 / 9) / price + 2);
        assertGt(game.nextPrizePoolView(), game.prizePoolTargetView(), "non-vacuity: the target is met");
    }

    /// @dev The request that ends a standard purchase phase forces slot 1 = MINT_FLIP for its day.
    function _assertForcedMintFlipDay() private view {
        uint256 w = _activeQuests();
        assertEq(uint24(w >> 64), game.currentDayView_g542950(), "non-vacuity: today's slot 1");
        assertEq(uint8(w >> 88), QT_MINT_FLIP, "non-vacuity: the promoting request forced MINT_FLIP");
    }

    /// @dev Completes today's primary with an ETH ticket, then the MINT_FLIP quest with a FLIP ticket.
    function _completeFlipMintQuest(address who) private {
        uint32 id = _buyTickets(who, 1);
        (bool primary,) = quests.questCompletionToday(id);
        assertTrue(primary, "non-vacuity: the ETH ticket completed the primary");
        _fundFlip(who);
        _redeemOneTicket(who);
        (, bool flipMint) = quests.questCompletionToday(id);
        assertTrue(flipMint, "the FLIP ticket completed the forced MINT_FLIP quest");
    }

    /// @notice With no FLIP redeemed in the purchase phase (window never opened), the forced
    ///         MINT_FLIP quest can be completed with redeemFlip in the interval.
    function test_ForcedFlipMintQuestCompletesInTheInterval() public {
        _withoutGnrusBuy();
        _seedStandard();
        _toInterval();
        assertFalse(_windowOpen(), "non-vacuity: the FLIP purchase window never opened");
        _assertForcedMintFlipDay();
        _completeFlipMintQuest(_newActor("intervalQuest"));
    }

    /// @notice The same quest can be completed with redeemFlip after consolidation that day.
    function test_ForcedFlipMintQuestCompletesAfterConsolidation() public {
        _withoutGnrusBuy();
        _seedStandard();
        _toInterval();
        assertFalse(_windowOpen(), "non-vacuity: the FLIP purchase window never opened");
        uint24 day = game.currentDayView_g542950();
        _consolidate();
        assertEq(game.currentDayView_g542950(), day, "non-vacuity: still the promoting request's day");
        _assertForcedMintFlipDay();
        _completeFlipMintQuest(_newActor("jackpotQuest"));
    }

    /// @notice An x0 level below a century takes FLIP through its jackpots, so its first jackpot day
    ///         asks for a FLIP ticket like any other level's.
    function test_DecadeLevelForcesTheFlipMintQuest() public {
        _seed(109, OLD_PHASE_DAYS, 51 ether);
        _buyTickets(_newActor("cohort"), 2);
        _requestNextDaily();
        _sealDay(0xDA113);
        _requestNextDaily();
        assertEq(game.currentLvl(), 110, "non-vacuity: the request promoted an x0 level");
        assertEq(game.jackpotDuration(), 3, "non-vacuity: a standard three-day level");
        _assertForcedMintFlipDay();
        _completeFlipMintQuest(_newActor("decadeQuest"));
    }

    /// @notice The random slot-1 roll never yields MINT_FLIP; only the forced roll does.
    function test_RandomSlotOneRollNeverYieldsMintFlip() public {
        uint256 seenTypes;
        for (uint24 i; i < 256; ++i) {
            vm.prank(address(game));
            quests.rollDailyQuest(10_000 + i, uint256(keccak256(abi.encode("slot1", i))), false, false, false);
            uint8 t = uint8(_activeQuests() >> 88);
            assertTrue(t != QT_MINT_FLIP, "a random slot-1 roll yielded MINT_FLIP");
            seenTypes |= uint256(1) << t;
        }
        uint256 distinct;
        for (; seenTypes != 0; seenTypes &= seenTypes - 1) ++distinct;
        assertGe(distinct, 4, "non-vacuity: the random roll ranges over several types");
        vm.prank(address(game));
        quests.rollDailyQuest(20_000, 1, true, false, false);
        assertEq(uint8(_activeQuests() >> 88), QT_MINT_FLIP, "non-vacuity: the forced roll yields MINT_FLIP");
    }
}

/// @notice Mint records follow the routed level: the lifetime level count credits each level a
///         ticket routes to once, and a mint streak through the level before the closing level
///         continues from the interval.
contract PromotionIntervalMintRecordTest is PromotionIntervalFixture {
    function _levelCount(address p) private view returns (uint24 count) {
        (, count,) = game.ethMintStats(p);
    }

    /// @notice Whole-ticket buys in the purchase phase, the interval, a jackpot day and after the
    ///         final jackpot request credit two levels (the closing level and the next): the
    ///         count after each buy is 1, 1, 1, 2.
    function test_LevelCountCreditsTwoLevelsAcrossTheClosingLevel() public {
        _seedStandard();
        address p = _newActor("levelCount");
        _buyTickets(p, 1);
        assertEq(_levelCount(p), 1, "purchase phase: the closing level is credited");
        _toLastPurchaseDay();
        _requestNextDaily();
        _assertInterval();
        _buyTickets(p, 1);
        assertEq(_levelCount(p), 1, "interval: the same level, no new credit");
        _consolidate();
        _buyTickets(p, 1);
        assertEq(_levelCount(p), 1, "jackpot day: the same level, no new credit");
        _finishDay();
        _requestNextDaily();
        _toFinalJackpotRequest();
        _buyTickets(p, 1);
        assertEq(_levelCount(p), 2, "final jackpot request: the next level is credited");
    }

    /// @notice An account whose last completed level is the one before the closing level buys in
    ///         the interval and completes the day's primary quest: its streak continues.
    function test_IntervalPrimaryQuestContinuesTheMintStreak() public {
        _seedStandard();
        address p = _newActor("streakQuest");
        uint32 id = _giveWalletId(p);
        _setStreak(id, BASE, 7);
        _toInterval();
        (,, uint24 readerStreak) = game.ethMintStats(p);
        _buyTickets(p, 1);
        (bool primary,) = quests.questCompletionToday(id);
        assertTrue(primary, "non-vacuity: the buy completed the day's primary");
        assertEq(_storedStreak(id), 8, "the streak continues");
        assertEq(_lastCompleted(id), CLOSING, "through the closing level");
        assertEq(readerStreak, 7, "before the buy the readers saw the run alive at the routed level");
    }

    /// @notice A lazy pass bought in the interval front-loads onto the live run.
    function test_IntervalLazyPassContinuesTheMintStreak() public {
        _seedStandard();
        address p = _newActor("streakPass");
        uint32 id = _giveWalletId(p);
        _setStreak(id, BASE, 7);
        // The pass queues levels 130..139; 131..139 are unminted under the interval's lock, where
        // only an existing lane may take entries, so the account already holds one at each.
        for (uint24 lvl = NEXT + 1; lvl <= NEXT + 9; ++lvl) _seedEntries(id, lvl, 4);
        _toInterval();
        uint256 cost;
        for (uint24 lvl = NEXT; lvl < NEXT + 10; ++lvl) cost += _price(lvl);
        vm.deal(p, cost);
        vm.prank(p);
        game.purchaseLazyPass{value: cost}(0, bytes32(0));
        assertEq(_lastCompleted(id), NEXT + 9, "non-vacuity: the pass horizon");
        assertEq(_storedStreak(id), 17, "the live run is extended by the pass span");
    }
}

/// @notice A foil pack follows the routed level: in the interval it joins the promoted level at
///         that level's price, one per level, and its level-quest progress is measured against
///         the level quest in force, which is level + 1's.
contract PromotionIntervalFoilTest is PromotionIntervalFixture {
    function _assertSecondPackRefused(address p) private {
        uint256 quoted = 10 * game.mintPrice();
        vm.deal(p, quoted);
        vm.prank(p);
        vm.expectRevert(bytes4(keccak256("FoilAlreadyBought()")));
        game.purchaseOrderFor{value: quoted}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
    }

    function test_IntervalFoilPackJoinsThePromotedLevelAtItsPrice() public {
        _seedStandard();
        _toInterval();
        (uint24 lvl, uint256 cost) = _buyFoilPack(_newActor("foil"));
        assertEq(lvl, CLOSING, "the pack joins the promoted level");
        assertEq(cost, 10 * _price(CLOSING), "at ten tickets of the promoted level's price");
    }

    /// @notice One pack per level: a second pack in the interval, or after consolidation, is
    ///         refused; from the final jackpot request a pack joins the next level.
    function test_FoilPackIsOnePerLevelAndTheNextLevelOpensAtTheFinalRequest() public {
        _seedStandard();
        _toInterval();
        address p = _newActor("foilTwice");
        (uint24 first,) = _buyFoilPack(p);
        assertEq(first, CLOSING);
        _assertSecondPackRefused(p);
        _consolidate();
        _assertSecondPackRefused(p);
        _finishDay();
        _requestNextDaily();
        _toFinalJackpotRequest();
        (uint24 second, uint256 cost) = _buyFoilPack(p);
        assertEq(second, NEXT, "from the final jackpot request the pack joins the next level");
        assertEq(cost, 10 * _price(NEXT));
    }

    /// @notice An interval pack's spend counts toward the MINT_ETH level quest at level + 1's
    ///         price: ten tickets of the promoted level (the pack) are half its target, and ten
    ///         more complete it.
    function test_IntervalFoilPackLevelQuestPricesAtTheNextLevel() public {
        _seedStandard();
        address p = _newActor("foilQuest");
        uint32 id = _giveWalletId(p);
        _setStreak(id, BASE, 10);
        _toInterval();
        _setLevelQuest(QT_MINT_ETH);
        (, uint256 cost) = _buyFoilPack(p);
        uint256 lq = _levelQuestState(id);
        assertEq(uint128(lq >> 24), cost, "non-vacuity: the pack's spend is the level-quest progress");
        assertEq((lq >> LQ_COMPLETED_BIT) & 1, 0, "the target is ten tickets at level + 1's price");
        _buyTickets(p, 10);
        lq = _levelQuestState(id);
        assertEq(uint128(lq >> 24), 10 * _price(NEXT), "non-vacuity: progress reached ten tickets at level + 1's price");
        assertEq((lq >> LQ_COMPLETED_BIT) & 1, 1, "the level quest completes at that target");
    }
}

/// @notice A loan taken from the request that ends a purchase phase (turbo included) pays no
///         ticket half, as in the jackpot phase; late in a purchase phase, unlocked or under an
///         ordinary daily lock, it pays one. The Lens's previewBorrow quotes what borrow pays.
contract PromotionIntervalLoanTest is PromotionIntervalFixture {
    /// @dev An x5 level is a turbo level whatever the age of its purchase phase, so its
    ///      promoting request can come after the ticket-half threshold.
    uint24 private constant TURBO_BASE = 134;

    /// @notice Standard level, from the request that ends its purchase phase.
    function test_IntervalLoanPaysNoTicketHalf() public {
        _seedStandard();
        (address who, uint32 id) = _borrower();
        _toInterval();
        _assertPastTicketHalfThreshold();
        (uint256 principal, uint256 ticketWei) = _borrowAsQuoted(who, id, NEXT);
        assertEq(ticketWei, 0, "no ticket half from the request that ends the purchase phase");
        assertEq(_fixtureAfking(id), principal, "the whole principal is AFKing credit");
        assertEq(game.entriesOwedView(CLOSING, who), 0, "no tickets at the closing level");
        assertEq(game.entriesOwedView(NEXT, who), 0, "no tickets at the next level");
    }

    /// @notice Turbo level (x5), from its promoting request, which is also its final jackpot
    ///         request: buys route to the next level, and still no ticket half.
    function test_TurboPromotionLoanPaysNoTicketHalf() public {
        _seed(TURBO_BASE, OLD_PHASE_DAYS, 51 ether);
        (address who, uint32 id) = _borrower();
        _requestNextDaily();
        assertEq(game.currentLvl(), TURBO_BASE, "fixture: an ordinary purchase request");
        _sealDay(0xDA113);
        (, bool jackpot, bool lastPurchase, bool locked,) = game.purchaseInfo_g1027();
        assertTrue(lastPurchase && !jackpot && !locked, "fixture: the target-met seal latched the last purchase day");
        _requestNextDaily();
        (uint24 lvl,, bool stillLastPurchase,,) = game.purchaseInfo_g1027();
        assertEq(lvl, TURBO_BASE + 1, "non-vacuity: the request promoted the level");
        assertTrue(stillLastPurchase && !game.jackpotPhase(), "non-vacuity: before consolidation");
        assertEq(game.jackpotDuration(), 1, "non-vacuity: a turbo level");
        assertEq(_routed(), TURBO_BASE + 2, "non-vacuity: the turbo request routes buys to the next level");
        _assertPastTicketHalfThreshold();
        (uint256 principal, uint256 ticketWei) = _borrowAsQuoted(who, id, TURBO_BASE + 2);
        assertEq(ticketWei, 0, "no ticket half from the turbo promoting request");
        assertEq(_fixtureAfking(id), principal, "the whole principal is AFKing credit");
        assertEq(game.entriesOwedView(TURBO_BASE + 2, who), 0, "no tickets at the routed level");
    }

    /// @notice Control: late in a purchase phase, before the request that ends it, the loan
    ///         quotes and pays half its principal in whole tickets at the routed level.
    function test_LatePurchasePhaseLoanPaysTheTicketHalf() public {
        _seedStandard();
        (address who, uint32 id) = _borrower();
        assertEq(_routed(), CLOSING, "non-vacuity: purchase phase");
        assertFalse(game.rngLocked(), "non-vacuity: before any request");
        _assertPastTicketHalfThreshold();
        (uint256 principal, uint256 ticketWei) = _borrowAsQuoted(who, id, CLOSING);
        uint256 price = _price(CLOSING);
        assertEq(ticketWei, principal / 2 / price * price, "half the principal in whole tickets");
        assertGt(game.entriesOwedView(CLOSING, who), 0, "the tickets are queued at the routed level");
    }

    /// @notice Control: the unlocked last purchase day (lastPurchaseDay without the lock) still
    ///         pays the ticket half.
    function test_UnlockedLastPurchaseDayLoanPaysTheTicketHalf() public {
        _seedStandard();
        (address who, uint32 id) = _borrower();
        _toLastPurchaseDay();
        _assertPastTicketHalfThreshold();
        (uint256 principal, uint256 ticketWei) = _borrowAsQuoted(who, id, CLOSING);
        uint256 price = _price(CLOSING);
        assertGt(ticketWei, 0, "the last purchase day is still the purchase phase");
        assertEq(ticketWei, principal / 2 / price * price, "half the principal in whole tickets");
    }

    /// @notice Control: an ordinary purchase-day lock (the lock without lastPurchaseDay, target
    ///         unmet) still pays the ticket half.
    function test_OrdinaryPurchaseDayLockLoanPaysTheTicketHalf() public {
        _seed(BASE, OLD_PHASE_DAYS, 49 ether);
        (address who, uint32 id) = _borrower();
        _requestNextDaily();
        (, bool jackpot, bool lastPurchase, bool locked,) = game.purchaseInfo_g1027();
        assertTrue(locked && !lastPurchase && !jackpot, "non-vacuity: an ordinary purchase-day lock");
        assertLe(game.nextPrizePoolView(), game.prizePoolTargetView(), "non-vacuity: the target is unmet");
        _assertPastTicketHalfThreshold();
        (uint256 principal, uint256 ticketWei) = _borrowAsQuoted(who, id, CLOSING);
        uint256 price = _price(CLOSING);
        assertGt(ticketWei, 0, "an ordinary daily lock is still the purchase phase");
        assertEq(ticketWei, principal / 2 / price * price, "half the principal in whole tickets");
    }

    /// @notice previewBorrow's ticket half equals what borrow pays for every combination of the
    ///         phase flags, and is zero exactly when jackpotPhaseFlag || (lastPurchaseDay &&
    ///         rngLockedFlag). The flags are written directly over a seeded purchase phase past
    ///         the threshold (as AccountLoans' lateBorrowWindow does); each combination runs from
    ///         the same snapshot.
    function test_PreviewBorrowTicketHalfMatchesBorrowAcrossPhaseFlags() public {
        _seedStandard();
        (address who, uint32 id) = _borrower();
        _assertPastTicketHalfThreshold();
        uint256 clean = vm.snapshotState();
        uint256 halves;
        uint256 none;
        for (uint256 combo; combo < 64; ++combo) {
            assertTrue(vm.revertToState(clean));
            clean = vm.snapshotState();
            bool jackpot = combo & 1 != 0;
            bool lastPurchase = combo & 2 != 0;
            bool locked = combo & 4 != 0;
            bool transition = combo & 8 != 0;
            uint8 counter = uint8((combo >> 4) & 1) * 2; // 0 or the final day's counter
            uint8 flags = uint8(combo >> 5); // 0 or turbo
            _setPhaseFlags(jackpot, lastPurchase, locked, transition, counter, flags);
            uint24 routed = _routed();
            (uint256 principal, uint256 ticketWei) = _borrowAsQuoted(who, id, NEXT);
            bool phaseOver = jackpot || (lastPurchase && locked);
            uint256 price = _price(routed);
            assertEq(ticketWei, phaseOver ? 0 : principal / 2 / price * price,
                string.concat("ticket half follows the phase rule, combination ", vm.toString(combo)));
            if (phaseOver) ++none;
            else ++halves;
        }
        assertGt(halves, 0);
        assertGt(none, 0);
    }
}

/// @notice A retried daily request in the interval keeps the interval's rules: buys and FLIP
///         route to the promoted level and a loan pays no ticket half; the retried word then
///         drives consolidation.
contract PromotionIntervalRetryTest is PromotionIntervalFixture {
    function test_RetriedIntervalRequestKeepsTheIntervalRules() public {
        _seedStandard();
        (address borrower, uint32 borrowerId) = _borrower();
        _toInterval();
        uint256 original = requestId;
        vm.warp(vm.getBlockTimestamp() + 20 hours + 1);
        OwnerTargetCall.call(address(admin), abi.encodeCall(admin.retryGameRng, ()), 0);
        uint256 retried = mockVRF.lastRequestId();
        assertGt(retried, original, "non-vacuity: the owner re-sent the daily request");
        _assertInterval();

        _checkStage(CLOSING, "retried interval");
        address flipBuyer = _newActor("retryFlip");
        _fundFlip(flipBuyer);
        _redeemOneTicket(flipBuyer);
        assertEq(game.entriesOwedView(CLOSING, flipBuyer), 4, "FLIP tickets queue at the promoted level");
        (uint256 principal, uint256 ticketWei) = _borrowAsQuoted(borrower, borrowerId, NEXT);
        assertEq(ticketWei, 0, "no ticket half after the retry");
        assertEq(_fixtureAfking(borrowerId), principal);

        requestId = retried;
        _consolidate();
        _checkStage(CLOSING, "after consolidation on the retried word");
    }
}
