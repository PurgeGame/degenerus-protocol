// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./DeployProtocol.sol";
import {TicketQueueStorage} from "./TicketQueueStorage.sol";
import {WalletSeed} from "../../helpers/WalletSeed.sol";
import {GameSlots, GameSlotKeys} from "../../helpers/GameSlots.sol";
import {QaSlots} from "../../helpers/QaSlots.sol";
import {DegenerusGameStorage} from "../../../contracts/storage/DegenerusGameStorage.sol";
import {DegenerusGameLens} from "../../../contracts/DegenerusGameLens.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {MineFlipGas} from "../../../contracts/libraries/MineFlipGas.sol";
import {PriceLookupLib} from "../../../contracts/libraries/PriceLookupLib.sol";
import {BitPackingLib} from "../../../contracts/libraries/BitPackingLib.sol";

/// @dev Seeds only the starting purchase phase, following PreJackpotMintSeeder
///      (test/repro/PreJackpotNextLevelMint.t.sol); every request, callback, advance, purchase,
///      redemption and loan afterwards runs production code.
contract PromotionIntervalSeeder is WalletSeed {
    /// @param lvl The stored level; the purchase phase fills lvl + 1.
    /// @param purchaseAge Days since the purchase phase started. 0 makes the next request an
    ///        early turbo; a larger age keeps the level standard (three jackpot days).
    /// @param nextPool The next prize pool; the target for lvl + 1 is 50 ETH.
    function seed(uint24 lvl, uint24 purchaseAge, uint128 nextPool) external {
        uint24 day = _wallDay();
        TicketQueueStorage.retireCompleted(address(this), lvl);
        level = lvl;
        purchaseStartDay = day - purchaseAge;
        dailyIdx = day;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp);
        lastDailyRequestWallDay = _wallDay();
        lastVrfProcessedTimestamp = uint48(block.timestamp);
        _recordDailyRng(day, 0xDA11);
        rngWordCurrent = RNG_WORD_WAITING;
        rngRequestTime = 0;
        vrfRequestId = 0;
        rngLockedFlag = false;
        jackpotPhaseFlag = false;
        lastPurchaseDay = false;
        jackpotFlags = 0;
        phaseTransitionActive = false;
        dailyJackpotCoinTicketsPending = false;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        prizePoolFrozen = false;
        ticketWriteSlot = false;
        _afkingResetDay = day;
        _setLevelPrizePool(lvl, 50 ether);
        _setPrizePools(nextPool, 20 ether);
        currentPrizePool = 0;
        rngFlagsAndNudges = (rngFlagsAndNudges & ~(uint16(1) << 12)) | (uint16((42) & 1) << 12);
        _lrWrite(LR_PENDING_ETH_SHIFT, LR_PENDING_ETH_MASK, 0);
        _lrWrite(LR_PENDING_FLIP_SHIFT, LR_PENDING_FLIP_MASK, 0);
        _lrWrite(LR_MID_DAY_SHIFT, LR_MID_DAY_MASK, 0);
        rngFlagsAndNudges = (rngFlagsAndNudges & ~(uint16(1) << 12)) | (uint16((uint48(41) + 1) & 1) << 12);
        rngWordCurrent = 0x01D; _setRngSessionPublished(true); _setRngComplete(true);
        // Synthetic empty prior cohort: delivered word, no boxes/bets/fields.
        humanReadComplete = true;
    }

    /// @dev Production queue sink: `entries` unminted entries for wallet `id` at `lvl`.
    function seedEntries(uint32 id, uint24 lvl, uint32 entries) external {
        _queueEntries(id, lvl, entries, false);
    }

    /// @dev sDGNRS claimable for the loan lender, backed in claimablePool as LoanSeeder does.
    function fundSdgnrsClaimable(uint128 claimable) external {
        uint256 old = balancesPacked[SDGNRS_WALLET_ID];
        uint256 oldBacked = uint128(old) > 1 ? uint128(old) - 1 : 0;
        uint256 newBacked = claimable > 1 ? claimable - 1 : 0;
        claimablePool = uint128(uint256(claimablePool) + newBacked - oldBacked);
        balancesPacked[SDGNRS_WALLET_ID] = uint256(claimable) | ((old >> 128) << 128);
    }

    /// @dev The slot-0 phase flags the routing and loan rules read, written as a set (as
    ///      AccountLoans' LoanSeeder.lateBorrowWindow does) so every combination can be priced.
    function setPhaseFlags(bool jackpot, bool lastPurchase, bool locked, bool transition, uint8 counter, uint8 flags)
        external
    {
        jackpotPhaseFlag = jackpot;
        lastPurchaseDay = lastPurchase;
        rngLockedFlag = locked;
        phaseTransitionActive = transition;
        jackpotCounter = counter;
        jackpotFlags = flags;
    }
}

/// @notice Drives one level from a seeded purchase phase through the request that ends it
///         (the promotion interval), consolidation, its jackpot days, its final jackpot request
///         and the next purchase phase, with the production advance and the mock VRF.
/// @dev The standard level is 129 (price 0.04 ETH); the next level is 130 (price 0.08 ETH), so
///      every price view separates the two routings. Level 129 neither arms a Decimator window
///      nor runs a BAF draw, and 128 is not an x9 level, so the early-turbo test admits it.
abstract contract PromotionIntervalFixture is DeployProtocol {
    uint24 internal constant BASE = 128;
    uint24 internal constant CLOSING = 129;
    uint24 internal constant NEXT = 130;
    /// @dev Older than LOAN_TICKET_AFTER_DAYS (20) and short of the 30-day purchase timeout.
    uint24 internal constant OLD_PHASE_DAYS = 25;
    uint256 internal constant WINDOW_OPEN_SHIFT = 249; // slot 0, rngFlagsAndNudges bit 9
    uint8 internal constant QT_MINT_ETH = 1;
    uint8 internal constant QT_MINT_FLIP = 9;
    uint256 internal constant LQ_COMPLETED_BIT = 152;
    uint24 internal constant COLLATERAL_LEVEL = 140;
    bytes32 internal constant FOIL_PACK_BOUGHT = keccak256("FoilPackBought(uint32,uint24,uint16,uint256)");

    DegenerusGameLens internal lens;
    bytes internal productionCode;
    uint256 internal requestId;
    uint256 private _actorCount;

    /// @dev The purchase-phase buyers whose tickets the standard seed commits at its first request.
    address[2] internal cohort;

    /// @dev When set, every advance step re-reads the routed level (Lens) and mintPrice: the price
    ///      must be the routed level's and the routed level must never decrease.
    bool internal sampleRouting;
    uint24 internal lastSampledRouted;
    uint256 internal routingSamples;

    function setUp() public virtual {
        _deployProtocol();
        vm.warp(block.timestamp + 200 days + 12 hours);
        vm.deal(address(game), 1_000 ether);
        mockVRF.fundSubscription(1, 1000 ether);
        // sDGNRS's once-per-level whale purchase would move the pools this fixture reads.
        _pinSdgnrsWhaleBuyShut();
        productionCode = address(game).code;
        lens = new DegenerusGameLens();
    }

    // ------------------------------------------------------------------ seeding

    function _overlay() internal returns (PromotionIntervalSeeder) {
        vm.etch(address(game), type(PromotionIntervalSeeder).runtimeCode);
        return PromotionIntervalSeeder(payable(address(game)));
    }

    function _restore() internal {
        vm.etch(address(game), productionCode);
    }

    function _seed(uint24 lvl, uint24 purchaseAge, uint128 nextPool) internal {
        _overlay().seed(lvl, purchaseAge, nextPool);
        _restore();
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        // The synthetic 200-day jump leaves expired Craps days for real miner maintenance,
        // which refuses every RNG request until it completes.
        for (uint256 i; i < 512 && crapsBattle.minerMaintenancePending_g11976(); ++i) {
            game.mineRun{gas: 16_777_216}(0);
        }
        assertFalse(crapsBattle.minerMaintenancePending_g11976(), "fixture scheduled maintenance completed");
    }

    /// @dev Level 129's purchase phase, 25 days old, with its 50 ETH target met and a cohort of
    ///      two real ticket buyers, so the level its first request commits is not empty.
    function _seedStandard() internal {
        _seed(BASE, OLD_PHASE_DAYS, 51 ether);
        for (uint256 i; i < cohort.length; ++i) {
            cohort[i] = _newActor("cohort");
            _buyTickets(cohort[i], 2);
        }
    }

    function _seedEntries(uint32 id, uint24 lvl, uint32 entries) internal {
        _overlay().seedEntries(id, lvl, entries);
        _restore();
    }

    function _fundSdgnrsLender(uint128 claimable) internal {
        _overlay().fundSdgnrsClaimable(claimable);
        _restore();
    }

    function _setPhaseFlags(bool jackpot, bool lastPurchase, bool locked, bool transition, uint8 counter, uint8 flags)
        internal
    {
        _overlay().setPhaseFlags(jackpot, lastPurchase, locked, transition, counter, flags);
        _restore();
    }

    /// @dev The mint word's streak pair, set directly (as PassStreakCallSites does).
    function _setStreak(uint32 id, uint24 lastCompleted, uint24 streak) internal {
        bytes32 slot = GameSlotKeys.mintPacked(id);
        uint256 word = uint256(vm.load(address(game), slot));
        word &= ~(BitPackingLib.MASK_24 << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT);
        word &= ~(BitPackingLib.MASK_24 << BitPackingLib.LEVEL_STREAK_SHIFT);
        word |= uint256(lastCompleted) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT;
        word |= uint256(streak) << BitPackingLib.LEVEL_STREAK_SHIFT;
        vm.store(address(game), slot, bytes32(word));
    }

    /// @dev Switch the level quest type and bump its version, as a roll does (set directly,
    ///      as QuestsWalletIds does: the roll's type is drawn from a public word).
    function _setLevelQuest(uint8 qt) internal {
        uint256 w = uint256(vm.load(address(quests), bytes32(QaSlots.ACTIVE)));
        uint256 version = uint24(w >> 136) + 1;
        w = (w & ~(uint256(0xffffffff) << 128)) | (uint256(qt) << 128) | ((version & 0xffffff) << 136);
        vm.store(address(quests), bytes32(QaSlots.ACTIVE), bytes32(w));
    }

    // ------------------------------------------------------------------ advance

    /// @dev Each call gets the smallest rung of a realistic allowance ladder that admits work;
    ///      the tenfold calibration keeps every call to its first checkpoint and prices a new
    ///      mid-day request out (PreJackpotNextLevelMint._finishOrdinaryPurchaseDaily).
    function _mineStep() internal {
        uint256[9] memory ladder = [uint256(1_500_000), 2_000_000, 2_500_000, 3_000_000, 3_500_000, 4_000_000,
            6_000_000, 10_000_000, 16_777_216];
        for (uint256 r; r < ladder.length; ++r) {
            try game.mineRun{gas: ladder[r]}(100_000) {
                _sampleRouting();
                return;
            } catch (bytes memory err) {
                assertEq(bytes4(err), MineFlipGas.InsufficientExecutionGas.selector, "only an allowance refusal retries");
                assertTrue(r + 1 < ladder.length, "a realistic allowance must make progress");
            }
        }
    }

    function _sampleRouting() internal {
        if (!sampleRouting) return;
        uint24 routed = _routed();
        assertEq(game.mintPrice(), _price(routed), "sampled: mintPrice is the routed level's price");
        assertGe(routed, lastSampledRouted, "sampled: the routed level never steps back");
        lastSampledRouted = routed;
        ++routingSamples;
    }

    /// @dev Anything other than idle or the mid-day request is daily work.
    function _dailyWorkPending() internal view returns (bool) {
        uint8 next = game.nextMinerAction();
        return next != uint8(DegenerusGameStorage.MinerAction.Idle)
            && next != uint8(DegenerusGameStorage.MinerAction.RequestMidday);
    }

    /// @dev A new wall day; mineFlip issues the day's fresh daily request.
    function _requestNextDaily() internal returns (uint256 reqId) {
        uint256 oldId = mockVRF.lastRequestId();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 64 && mockVRF.lastRequestId() == oldId; ++i) {
            game.mineRun{gas: 16_777_216}(0);
            _sampleRouting();
        }
        reqId = mockVRF.lastRequestId();
        assertGt(reqId, oldId, "the new day requests a fresh word");
        assertTrue(game.rngLocked(), "the fresh daily request takes the daily lock");
        requestId = reqId;
    }

    /// @dev Deliver the pending word and drive the day to its seal and read consumers,
    ///      stopping before any new request.
    function _sealDay(uint256 word) internal {
        mockVRF.fulfillRandomWords(requestId, word);
        _finishDay();
    }

    function _finishDay() internal {
        uint256 id = mockVRF.lastRequestId();
        for (uint256 i; i < 4000 && (game.rngLocked() || !game.rngComplete() || _dailyWorkPending()); ++i) {
            assertEq(mockVRF.lastRequestId(), id, "no request composes into the daily chain");
            _mineStep();
        }
        assertFalse(game.rngLocked(), "the day reached its seal");
        assertFalse(_dailyWorkPending(), "no daily work remains before the next request");
    }

    /// @dev The ordinary purchase daily: the target-met seal latches the last purchase day.
    function _toLastPurchaseDay() internal {
        _requestNextDaily();
        assertEq(game.currentLvl(), BASE, "fixture: an ordinary purchase request leaves the level");
        _sealDay(0xDA113);
        (, bool jackpot, bool lastPurchase, bool locked,) = game.purchaseInfo_g1027();
        assertTrue(lastPurchase, "fixture: the target-met seal latched the last purchase day");
        assertFalse(jackpot, "fixture: the last purchase day precedes the jackpot phase");
        assertFalse(locked, "fixture: the last purchase day is unlocked");
    }

    /// @dev The request that ends the purchase phase: `level` is promoted, the daily lock is
    ///      held and consolidation has not run.
    function _toInterval() internal {
        _toLastPurchaseDay();
        _requestNextDaily();
        _assertInterval();
    }

    function _assertInterval() internal view {
        (uint24 lvl, bool jackpot, bool lastPurchase, bool locked,) = game.purchaseInfo_g1027();
        assertEq(lvl, CLOSING, "fixture: the request that ends the purchase phase promotes the level");
        assertTrue(locked && lastPurchase && !jackpot, "fixture: the interval before consolidation");
        assertEq(game.jackpotDuration(), 3, "fixture: a standard three-day level");
    }

    /// @dev Deliver the promoting request's word and run checkpoints until consolidation sets
    ///      the jackpot phase.
    function _consolidate() internal {
        mockVRF.fulfillRandomWords(requestId, 0xC0450);
        for (uint256 i; i < 4000 && !game.jackpotPhase(); ++i) _mineStep();
        assertTrue(game.jackpotPhase(), "fixture: consolidation entered the jackpot phase");
        assertEq(game.currentLvl(), CLOSING);
    }

    /// @dev From the interval: consolidation, the first jackpot day sealed, then the second
    ///      jackpot day's request (counter 1, lock held).
    function _toSecondJackpotRequest() internal {
        _consolidate();
        _finishDay();
        _requestNextDaily();
        assertEq(_phaseDay(), 1, "fixture: one jackpot draw completed");
    }

    /// @dev From the second jackpot request: that day sealed, then the final jackpot request.
    function _toFinalJackpotRequest() internal {
        _sealDay(0x5EC0D);
        _requestNextDaily();
        assertTrue(game.jackpotPhase());
        assertEq(_phaseDay(), 2, "fixture: the next request is the final jackpot day's");
    }

    /// @dev From the final jackpot request: the last draw, the phase end and the transition.
    function _toNextPurchasePhase() internal {
        _sealDay(0xF1A1);
        assertFalse(game.jackpotPhase(), "fixture: the transition closed the jackpot phase");
        assertEq(game.currentLvl(), CLOSING, "fixture: the level moves only at the next promoting request");
    }

    // ------------------------------------------------------------------ reads

    function _phaseDay() internal view returns (uint8 d) {
        (,,,,, d) = game.getGrowth(0);
    }

    function _routed() internal view returns (uint24) {
        return lens.activeTicketLevelOf(address(game));
    }

    function _windowOpen() internal view returns (bool) {
        return (uint256(vm.load(address(game), bytes32(0))) >> WINDOW_OPEN_SHIFT) & 1 != 0;
    }

    function _storedStreak(uint32 id) internal view returns (uint256) {
        return (game.mintPackedOfId_g5372(id) >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24;
    }

    function _lastCompleted(uint32 id) internal view returns (uint256) {
        return (game.mintPackedOfId_g5372(id) >> BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT)
            & BitPackingLib.MASK_24;
    }

    function _levelQuestState(uint32 id) internal view returns (uint256) {
        return uint256(vm.load(address(quests), keccak256(abi.encode(uint256(id), QaSlots.LEVEL))));
    }

    function _activeQuests() internal view returns (uint256) {
        return uint256(vm.load(address(quests), bytes32(QaSlots.ACTIVE)));
    }

    /// @dev Entries `player` holds as generated traits at `lvl` (every trait bucket).
    function _minted(uint24 lvl, address player) internal view returns (uint256 total) {
        for (uint16 trait; trait < 256; ++trait) {
            (uint24 count,,) = game.getEntries(uint8(trait), lvl, 0, type(uint32).max, player);
            total += count;
        }
    }

    // ------------------------------------------------------------------ actors

    function _newActor(string memory label) internal returns (address who) {
        who = makeAddr(string.concat(label, vm.toString(++_actorCount)));
    }

    /// @dev Buy `tickets` whole tickets with fresh ETH at the quoted (routed) price.
    function _buyTickets(address who, uint256 tickets) internal returns (uint32 id) {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        uint256 cost = price * tickets;
        vm.deal(who, who.balance + cost);
        vm.prank(who);
        game.purchaseOrderFor{value: cost}(0, 400 * tickets, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        id = game.walletIdOf_g3120(who);
    }

    /// @dev Buy one foil pack alone with fresh ETH at ten times the quoted price; returns the
    ///      level and cost the Game reports for it.
    function _buyFoilPack(address who) internal returns (uint24 lvl, uint256 cost) {
        uint256 quoted = 10 * game.mintPrice();
        vm.deal(who, who.balance + quoted);
        vm.recordLogs();
        vm.prank(who);
        game.purchaseOrderFor{value: quoted}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length != 3 || logs[i].topics[0] != FOIL_PACK_BOUGHT) {
                continue;
            }
            lvl = uint24(uint256(logs[i].topics[2]));
            (, cost) = abi.decode(logs[i].data, (uint16, uint256));
            found = true;
        }
        assertTrue(found, "non-vacuity: the pack was bought");
        assertEq(cost, quoted, "the pack costs what was quoted");
        assertEq(_fixtureAfking(game.walletIdOf_g3120(who)), 0, "no overpay: charge equals quote");
    }

    function _fundFlip(address who) internal {
        vm.prank(address(game));
        coin.mintForGame_g152734(who, 1_000_000 ether);
    }

    /// @dev One whole ticket paid in FLIP; reverts bubble.
    function _redeemOneTicket(address who) internal {
        vm.prank(who);
        game.redeemFlip(0, 400);
    }

    function _price(uint24 lvl) internal pure returns (uint256) {
        return PriceLookupLib.priceForLevel(lvl);
    }

    // ------------------------------------------------------------------ shared checks

    /// @dev Every buy-now view names `expected`, and a fresh account's one-ticket buy queues
    ///      there and nowhere else, charged exactly the quote. Returns the Lens's routed level.
    function _checkStage(uint24 expected, string memory where) internal returns (uint24 routed) {
        routed = _routed();
        assertEq(routed, expected, string.concat(where, ": Lens activeTicketLevelOf"));
        assertEq(game.mintPrice(), _price(expected), string.concat(where, ": mintPrice"));
        (,,,, uint256 quoted) = game.purchaseInfo_g1027();
        assertEq(quoted, _price(expected), string.concat(where, ": purchaseInfo price"));
        address buyer = _newActor("stageBuyer");
        uint32 id = _buyTickets(buyer, 1);
        uint24 other = expected == CLOSING ? NEXT : CLOSING;
        assertEq(game.entriesOwedView(expected, buyer), 4, string.concat(where, ": the buy queues at the routed level"));
        assertEq(game.entriesOwedView(other, buyer), 0, string.concat(where, ": and nowhere else"));
        assertEq(_fixtureAfking(id), 0, string.concat(where, ": charged exactly the quote"));
    }

    /// @dev A borrower with 100 unminted tickets at level 140 and a funded sDGNRS lender.
    function _borrower() internal returns (address who, uint32 id) {
        who = _newActor("borrower");
        id = _giveWalletId(who);
        _seedEntries(id, COLLATERAL_LEVEL, 400);
        _fundSdgnrsLender(100 ether);
    }

    function _assertPastTicketHalfThreshold() internal view {
        uint24 start = uint24(uint256(vm.load(address(game), bytes32(GameSlots.PURCHASE_START_DAY))));
        assertGt(_fixtureGameDay(), start + 20, "non-vacuity: the purchase phase is past the ticket-half threshold");
    }

    /// @dev Quote the full loan with the Lens, borrow it, and check the Game lent the quoted
    ///      principal, credited the quoted AFKing value and queued the quoted tickets.
    function _borrowAsQuoted(address who, uint32 id, uint24 due)
        internal returns (uint256 principal, uint256 ticketWei)
    {
        DegenerusGameLens.LoanQuote memory q = lens.previewBorrow(address(game), id, due, type(uint256).max);
        assertTrue(q.eligible, "non-vacuity: the Lens quotes an eligible loan");
        uint24 routed = _routed();
        uint256 owedBefore = game.entriesOwedView(routed, who);
        vm.prank(who);
        game.borrow(id, due, type(uint256).max, 0);
        principal = lens.loanOf(address(game), id).principal;
        ticketWei = q.ticketWei;
        assertEq(principal, q.principal, "the Game lends the quoted principal");
        assertEq(_fixtureAfking(id), principal - ticketWei, "the Game credits the quoted AFKing value");
        assertEq(game.entriesOwedView(routed, who) - owedBefore, ticketWei / _price(routed) * 4,
            "the Game queues the quoted tickets");
        assertGe(principal / 2, _price(routed), "non-vacuity: a ticket half would buy whole tickets");
    }
}
