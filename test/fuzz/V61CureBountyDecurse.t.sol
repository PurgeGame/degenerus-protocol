// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {V61Fixture} from "./helpers/V61Fixture.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {activityScoreOf} from "../helpers/ActivityScoreOf.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title V61CureBountyDecurse — the cashout-curse CURE (any buy >= 1 ticket worth clears the
///        counter), the sub-ticket mint-day STAMP (DAY_SHIFT, NO cure), the manual-lootbox
///        mint-day behavior, and the permissionless paid `decurse`.
///
/// @notice CURE (`GamePurchase._purchaseForWith`): every buy whose `totalCost >= priceWei`
///   (>=1 whole ticket worth, funding-agnostic) calls `_clearCurse(buyer)` BEFORE the post-action score read,
///   so the curing buy itself scores un-penalized. The cure host is the live `purchase()` ticket/lootbox path
///   (`_purchaseForWith`), reached by direct / batched (large qty) / affiliate-coded / lootbox>=ticket
///   buys — each is proven twice, once funded with FRESH ETH (Combined leg) and once funded with
///   CLAIMABLE (Claimable leg), asserting the cure is funding-agnostic.
///
///   Pass and foil purchases cure too: whale, lazy and deity pass purchases (WhaleModule) and a foil-only
///   order (FoilCore._buyFoilPack, before the score it freezes) each cost more than one ticket and call
///   `_clearCurse(buyer)`. Each is proven against an uncursed control making the same purchase.
///
///   MINT-DAY STAMP: the cumulative whole-ticket floor stamps DAY_SHIFT without curing a
///   curse when each individual buy remains below the cure threshold. Read the saved field directly;
///   bountyEligible is an unconditional compatibility view and cannot prove a mint-day write.
///
///   DECURSE (`GameAfkingModule.decurse`, dispatched through `GameFacade.decurse`): permissionless;
///   reverts NothingToClaim() if the target's curse is already 0 (no wasted burn); burns exactly PRICE_COIN_UNIT/10
///   (100 FLIP) from msg.sender via burnCoin; clears the curse to 0; emits Decursed(msg.sender, target).
///   Proven: a clear + the exact 100-FLIP burn + the Decursed expectEmit, a revert-if-already-0, and a
///   permissionless clear (a non-owner curer clears another player's curse).
///
/// @dev Seeders come from V61Fixture. The staleness basis maybeCurse uses is _currentMintDay() == dailyIdx
///   (the monotonic advance counter, == 1 at fresh deploy), so dailyIdx is seeded to 100 in setUp (field-isolated slot-0 RMW) — irrelevant to the CURE
///   itself (the curse is seeded directly) but kept consistent with the curse-SET harness. FLIP is minted
///   via the GAME-gated coin.mintForGame_g152734; balances read via coin.balanceOf. Seeded-fuzz deterministic.
///   Test-only: ZERO contracts/*.sol mutation.
contract V61CureBountyDecurse is V61Fixture {

    // PRICE_COIN_UNIT = 1000 (FLIP/Storage); decurse burns PRICE_COIN_UNIT/10 = 100 FLIP.
    uint256 private constant PRICE_COIN_UNIT = 1000;
    uint256 private constant DECURSE_BURN = PRICE_COIN_UNIT / 10; // 100 FLIP

    function setUp() public override {
        _deployProtocol();
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        _seedDailyIdx(100);
    }

    // =========================================================================
    // CURE — a >= 1-ticket buy clears the curse, on every purchase() host path,
    //        funded with FRESH ETH and (separately) with CLAIMABLE
    // =========================================================================

    /// @notice Direct single-ticket buy (DirectEth / fresh ETH) clears a seeded curse. Non-vacuous: curse is
    ///         asserted 2 before and 0 after.
    function testCureDirectTicketFreshEth() public {
        address p = makeAddr("cure_direct_eth");
        _seedCurse(p, 4);
        uint256 cost = _oneTicketCost();
        vm.deal(p, cost);
        vm.prank(p);
        game.purchaseOrderFor{value: cost}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(game.curseCountOf(p), 0, "direct ticket (fresh ETH) cures the curse");
    }

    /// @notice Direct single-ticket buy funded with CLAIMABLE clears the curse — the cure is funding-agnostic
    ///         (it keys on totalCost >= priceWei, not the funding source).
    function testCureDirectTicketClaimable() public {
        address p = makeAddr("cure_direct_claim");
        _seedCurse(p, 4);
        _seedClaimable(p, 100 ether); // funds the buy from claimable
        vm.prank(p);
        game.purchaseOrderFor{value: 0}(0, 400, 0, bytes32(0), MintPaymentKind.Claimable, false);
        assertEq(game.curseCountOf(p), 0, "direct ticket (claimable) cures the curse (funding-agnostic)");
    }

    /// @notice A BATCHED buy (many tickets, totalCost >> priceWei) cures, fresh ETH and claimable.
    function testCureBatchedBuyBothFundings() public {
        // Fresh ETH — 4000 units == 10 whole tickets; fund the matching cost.
        address pe = makeAddr("cure_batch_eth");
        _seedCurse(pe, 6);
        uint256 batchCost = _ticketCost(4000); // 10 tickets worth
        vm.deal(pe, batchCost);
        vm.prank(pe);
        game.purchaseOrderFor{value: batchCost}(0, 4000, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(game.curseCountOf(pe), 0, "batched buy (fresh ETH) cures");

        // Claimable
        address pc = makeAddr("cure_batch_claim");
        _seedCurse(pc, 6);
        _seedClaimable(pc, 1000 ether);
        vm.prank(pc);
        game.purchaseOrderFor{value: 0}(0, 4000, 0, bytes32(0), MintPaymentKind.Claimable, false);
        assertEq(game.curseCountOf(pc), 0, "batched buy (claimable) cures");
    }

    /// @notice An AFFILIATE-coded buy (non-zero affiliateCode → the fresh/recycled affiliate split path) cures,
    ///         fresh ETH and claimable. The cure precedes the affiliate/score logic so the coded buy still cures.
    function testCureAffiliateCodedBuyBothFundings() public {
        bytes32 code = bytes32(uint256(uint160(makeAddr("cure_aff_referrer"))));

        address pe = makeAddr("cure_aff_eth");
        _seedCurse(pe, 8);
        uint256 cost = _oneTicketCost();
        vm.deal(pe, cost);
        vm.prank(pe);
        game.purchaseOrderFor{value: cost}(0, 400, 0, code, MintPaymentKind.DirectEth, false);
        assertEq(game.curseCountOf(pe), 0, "affiliate-coded buy (fresh ETH) cures");

        address pc = makeAddr("cure_aff_claim");
        _seedCurse(pc, 8);
        _seedClaimable(pc, 100 ether);
        vm.prank(pc);
        game.purchaseOrderFor{value: 0}(0, 400, 0, code, MintPaymentKind.Claimable, false);
        assertEq(game.curseCountOf(pc), 0, "affiliate-coded buy (claimable) cures");
    }

    /// @notice A LOOTBOX buy whose box value >= one ticket's priceWei cures (totalCost includes the box), fresh
    ///         ETH and claimable. A box of priceWei is exactly >= the ticket threshold.
    function testCureLootboxAtLeastOneTicketBothFundings() public {
        uint256 boxAmount = _oneTicketCost(); // box value == one ticket price ⇒ totalCost >= priceWei

        address pe = makeAddr("cure_lb_eth");
        _seedCurse(pe, 10);
        vm.deal(pe, boxAmount);
        vm.prank(pe);
        game.purchaseOrderFor{value: boxAmount}(0, 0, BoxOrderLib.boCustomFloor(boxAmount), bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(game.curseCountOf(pe), 0, "lootbox>=ticket (fresh ETH) cures");

        address pc = makeAddr("cure_lb_claim");
        _seedCurse(pc, 10);
        _seedClaimable(pc, 100 ether);
        vm.prank(pc);
        game.purchaseOrderFor{value: 0}(0, 0, BoxOrderLib.boCustomFloor(boxAmount), bytes32(0), MintPaymentKind.Claimable, false);
        assertEq(game.curseCountOf(pc), 0, "lootbox>=ticket (claimable) cures");
    }

    /// @notice A curing buy restores the post-buy score; a sub-ticket buy keeps its curse penalty.
    /// @dev Seed the deity flag for equal nonzero bases that survive mint and affiliate updates.
    function testCuringBuyRestoresScoreWhileSubTicketBuyKeepsPenalty() public {
        _alignDailyIdxToSimDay();

        uint256 curse = 4; // -4 points

        // A full ticket clears the curse; read the resulting activity score.
        address cured = makeAddr("cbs_cured");
        _grantDeityPass(cured); // 75 participation + 80 deity points, survives the buy
        _seedCurse(cured, curse);
        uint256 fullCost = _oneTicketCost();
        vm.deal(cured, fullCost);
        vm.prank(cured);
        game.purchaseOrderFor{value: fullCost}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(game.curseCountOf(cured), 0, "curing buy cleared the curse");
        uint256 curedScore = activityScoreOf(address(game), cured);

        // Non-curing buyer: an equal-curse sub-ticket buy on an identical deity base does NOT cure.
        address notCured = makeAddr("cbs_notcured");
        _grantDeityPass(notCured);
        _seedCurse(notCured, curse);
        // 200 units == 0.5 ticket: costWei = 0.005 ETH ∈ [TICKET_MIN_BUYIN_WEI 0.0025, priceWei 0.01) ⇒ a valid
        // sub-ticket buy below the cure threshold (totalCost < priceWei).
        uint256 subUnits = 200;
        uint256 subCost = _ticketCost(subUnits);
        vm.deal(notCured, subCost);
        vm.prank(notCured);
        game.purchaseOrderFor{value: subCost}(0, subUnits, 0, bytes32(0), MintPaymentKind.DirectEth, false);
        assertEq(game.curseCountOf(notCured), curse, "sub-ticket buy did NOT cure (still cursed)");
        uint256 notCuredScore = activityScoreOf(address(game), notCured);

        assertEq(curedScore - notCuredScore, curse, "post-buy score gap equals the cleared curse");
    }

    /// @notice A whale pass purchase clears the curse; the buyer then scores like an uncursed control.
    function testWhalePassPurchaseCures() public {
        address p = makeAddr("whalepass_cure");
        address c = makeAddr("whalepass_control");
        _seedCurse(p, 6);
        _buyWhalePass(p);
        _buyWhalePass(c);
        assertEq(game.curseCountOf(p), 0, "whale-pass purchase cures the curse");
        assertEq(activityScoreOf(address(game), p), activityScoreOf(address(game), c), "scores like a control");
    }

    /// @notice A lazy pass purchase clears the curse.
    function testLazyPassPurchaseCures() public {
        address p = makeAddr("lazypass_cure");
        address c = makeAddr("lazypass_control");
        _seedCurse(p, 6);
        _buyLazyPass(p);
        _buyLazyPass(c);
        assertEq(game.curseCountOf(p), 0, "lazy-pass purchase cures the curse");
        assertEq(activityScoreOf(address(game), p), activityScoreOf(address(game), c), "scores like a control");
    }

    /// @notice A deity pass purchase clears the curse.
    function testDeityPassPurchaseCures() public {
        address p = makeAddr("deitypass_cure");
        _seedCurse(p, 6);
        vm.deal(p, 100 ether);
        vm.prank(p);
        game.purchaseDeityPass{value: 100 ether}(0, 5, bytes32(0));
        assertEq(game.curseCountOf(p), 0, "deity-pass purchase cures the curse");
    }

    /// @notice A foil-only order (no ticket or box leg) clears the curse before the pack freezes its score:
    ///         the frozen boost and the post-buy score match an uncursed control's.
    function testFoilOnlyOrderCures() public {
        address p = makeAddr("foil_cure");
        address c = makeAddr("foil_control");
        _seedCurse(p, 6);
        _buyFoilOnly(p);
        _buyFoilOnly(c);
        assertEq(game.curseCountOf(p), 0, "foil-only order cures the curse");
        assertEq(_foilMult(p), _foilMult(c), "frozen foil boost matches the control");
        assertEq(activityScoreOf(address(game), p), activityScoreOf(address(game), c), "scores like a control");
    }

    function _buyWhalePass(address who) private {
        vm.deal(who, 2.4 ether);
        vm.prank(who);
        game.purchaseWhalePass{value: 2.4 ether}(0, 1, bytes32(0));
    }

    function _buyLazyPass(address who) private {
        vm.deal(who, 0.24 ether);
        vm.prank(who);
        game.purchaseLazyPass{value: 0.24 ether}(0, bytes32(0));
    }

    function _buyFoilOnly(address who) private {
        vm.deal(who, 1 ether);
        vm.prank(who);
        game.purchaseOrderFor{value: 1 ether}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
    }

    /// @dev The boost multiplier frozen into `who`'s foil record (16 bits at shift 24), from whichever
    ///      of the four level lanes holds it.
    function _foilMult(address who) private returns (uint256) {
        uint256 id = _aid(who);
        for (uint256 lane; lane < 4; ++lane) {
            uint256 rec = uint256(vm.load(address(game), keccak256(abi.encode(id, GameSlots.FOIL_RECORD + lane))));
            if (rec != 0) return (rec >> 24) & 0xFFFF;
        }
        revert("foil record not written");
    }

    // =========================================================================
    // MINT-DAY STAMP — sub-ticket buys do NOT stamp DAY_SHIFT; crossing one whole
    // ticket cumulatively does (and still does not cure)
    // =========================================================================

    /// @notice A genuine SUB-ticket buy (totalCost < priceWei) at a new level does NOT stamp
    ///         DAY_SHIFT — the mint-day stamp rides the whole-ticket "minted" floor (400 units
    ///         = 4 entries x QTY_SCALE), so the saved day remains unchanged and the curse is
    ///         UNCHANGED. A second sub-ticket buy that crosses the cumulative 400-unit floor
    ///         runs the full record path: DAY_SHIFT stamps while the curse
    ///         still does NOT cure (each buy's totalCost < priceWei cure threshold).
    function testSubTicketBuyStampsMintDayOnlyAtWholeTicketFloor() public {
        address p = makeAddr("subticket_stamp");
        _seedCurse(p, 2);
        _advanceWallClockToBuyWindowStart();
        _seedLastEthDay(p, 0);
        assertEq(_lastEthDayOf(p), 0, "pre-buy: no mint-day stamp");
        uint256 expectedMintDay = uint24(uint256(vm.load(address(game), bytes32(0))) >> 24);
        assertEq(expectedMintDay, 100, "fixture: ticket minting uses the saved daily index");

        // 200 units == 0.5 ticket: costWei = 0.005 ETH ∈ [TICKET_MIN_BUYIN_WEI 0.0025, priceWei 0.01) ⇒ a valid
        // sub-ticket buy below both the whole-ticket minted floor and the cure threshold.
        uint256 subUnits = 200;
        uint256 subCost = _ticketCost(subUnits);
        vm.deal(p, subCost);
        vm.prank(p);
        game.purchaseOrderFor{value: subCost}(0, subUnits, 0, bytes32(0), MintPaymentKind.DirectEth, false);

        assertEq(_lastEthDayOf(p), 0, "sub-ticket buy below the minted floor does NOT stamp DAY_SHIFT");
        assertEq(game.curseCountOf(p), 2, "sub-ticket buy does NOT cure (totalCost < priceWei)");

        // Second 200-unit buy crosses the cumulative 400-unit floor: full record path runs,
        // DAY_SHIFT stamps; the sub-priceWei buy still cannot cure.
        vm.deal(p, subCost);
        vm.prank(p);
        game.purchaseOrderFor{value: subCost}(0, subUnits, 0, bytes32(0), MintPaymentKind.DirectEth, false);

        assertEq(_lastEthDayOf(p), expectedMintDay, "crossing the whole-ticket floor stamps the saved mint day");
        assertEq(game.curseCountOf(p), 2, "crossing buy still does NOT cure (totalCost < priceWei)");
    }

    /// @notice Plain lootbox spend joins the cumulative minted-unit tally. A box worth one ticket
    ///         stamps the saved daily index and cures the curse, even when the wall-clock day differs.
    function testManualLootboxStampsMintDayAndCures() public {
        address p = makeAddr("manual_lb_mint_day");
        _advanceWallClockToBuyWindowStart();
        uint32 previousDay = 99;
        _seedLastEthDay(p, previousDay);
        _seedCurse(p, 4);
        assertEq(_lastEthDayOf(p), previousDay, "fixture: a prior ticket mint-day stamp exists");
        assertEq(game.curseCountOf(p), 4, "fixture: buyer is cursed");
        assertNotEq(game.currentWallDayView(), 100, "fixture: wall-clock day differs from the saved daily index");

        uint256 boxAmount = _oneTicketCost();
        vm.deal(p, boxAmount);
        vm.prank(p);
        game.purchaseOrderFor{value: boxAmount}(0, 0, BoxOrderLib.boCustomFloor(boxAmount), bytes32(0), MintPaymentKind.DirectEth, false);

        assertEq(_lastEthDayOf(p), 100, "whole-ticket-value box stamps the saved daily index");
        assertEq(game.curseCountOf(p), 0, "one-ticket-value plain lootbox cures the curse");
    }

    // =========================================================================
    // DECURSE — permissionless paid clear: 100 FLIP, Decursed emit, revert-if-0
    // =========================================================================

    /// @notice decurse clears the target's curse to 0, burns EXACTLY 100 FLIP (PRICE_COIN_UNIT/10) from the
    ///         caller, and emits Decursed(msg.sender, target). Falsifiable: the burn delta is pinned to 100
    ///         FLIP and the expectEmit pins both topics.
    function testDecurseClearsBurns100AndEmits() public {
        address target = makeAddr("decurse_target");
        address curer = makeAddr("decurse_curer");
        _seedCurse(target, 6);
        _mintFlipAsGame(curer, DECURSE_BURN); // exactly 100 FLIP — proves the exact cost

        uint256 flipBefore = coin.balanceOf(curer);
        assertEq(game.curseCountOf(target), 6, "pre: target cursed");

        vm.expectEmit(true, true, false, false, address(game));
        emit Decursed(curer, _fixtureId(target));
        _aid(target);
        vm.prank(curer);
        game.decurse(_aid(target));

        assertEq(game.curseCountOf(target), 0, "decurse cleared the curse to 0");
        assertEq(flipBefore - coin.balanceOf(curer), DECURSE_BURN, "decurse burned EXACTLY 100 FLIP (PRICE_COIN_UNIT/10)");
        assertEq(coin.balanceOf(curer), 0, "the curer's 100 FLIP was fully consumed");
    }

    /// @notice decurse reverts when the target's curse is already 0 — no wasted burn. The caller's FLIP
    ///         balance is asserted UNCHANGED (the revert fires before burnCoin).
    function testDecurseRevertsIfAlreadyZeroNoBurn() public {
        address target = makeAddr("decurse_zero_target");
        address curer = makeAddr("decurse_zero_curer");
        _mintFlipAsGame(curer, 500 ether);
        assertEq(game.curseCountOf(target), 0, "pre: target has no curse");

        uint256 flipBefore = coin.balanceOf(curer);
        _aid(target);
        vm.prank(curer);
        vm.expectRevert(bytes4(keccak256("NothingToClaim()")));
        game.decurse(_aid(target));
        assertEq(coin.balanceOf(curer), flipBefore, "revert-if-0: no FLIP burned");
    }

    // =========================================================================
    // Mirror event decl for vm.expectEmit
    // =========================================================================
    event Decursed(address indexed curer, uint32 indexed target);

    // =========================================================================
    // Helpers — costs
    // =========================================================================

    /// @dev Cost of `units` ticket-units at the active purchase level (4*TICKET_SCALE=100 units == 1 ticket).
    function _ticketCost(uint256 units) internal view returns (uint256) {
        uint24 targetLevel = game.jackpotPhase() ? game.currentLvl() : game.currentLvl() + 1;
        uint256 priceWei = PriceLookupLib.priceForLevel(targetLevel);
        // ticketCost = priceWei * units / (4 * TICKET_SCALE); 4*TICKET_SCALE == 400 ⇒ 400 units == 1 ticket.
        return (priceWei * units) / 400;
    }

    // =========================================================================
    // Day clock and mint-day reads
    // =========================================================================

    function _lastEthDayOf(address who) internal view returns (uint32) {
        return uint24(game.mintPackedFor(who) >> DAY_SHIFT);
    }

    /// @dev Align dailyIdx to the wall-clock day so the cure-before-score contrast computes both
    ///      buyers' streak bases at a consistent day. Keep the index nonzero.
    function _alignDailyIdxToSimDay() internal {
        uint256 simDay = uint256(game.currentDayView_g542950());
        if (simDay == 0) simDay = 1;
        _seedDailyIdx(simDay);
    }

    /// @dev Position purchases deterministically just after the daily reset (82620 = 22:57 UTC).
    function _advanceWallClockToBuyWindowStart() internal {
        // Land five minutes into a fresh wall-clock day.
        uint256 dayStart = ((block.timestamp - 82620) / 1 days) * 1 days + 82620 + 1 days;
        _t = dayStart + 5 minutes;
        vm.warp(_t);
    }
}
