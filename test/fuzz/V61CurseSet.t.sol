// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {V61Fixture} from "./helpers/V61Fixture.sol";
import {AfkingDayFixture, StageDayFixture} from "./helpers/CompleteDayFixtures.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {activityScoreOf} from "../helpers/ActivityScoreOf.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";

/// @title V61CurseSet — the cashout-curse SET (+2 on a stale ghost-cashout), every exemption
///        (by contrast), the one-point-per-curse activity-score penalty (floored 0, across consumers + the public
///        view + a frozen snapshot), the min(2N, cap) stacking with cap saturation (no uint8 wrap), and the
///        same-day-second-claim sentinel revert.
///
/// @notice The SET lives in GameAfkingClaims `_maybeCurse` (reached from the Game's public
///   claimWinnings): after a successful claim it adds a saturating +2 stack UNLESS a
///   cheapest-first bail fires — infra (VAULT/SDGNRS/GNRUS), gameOver, a non-stale claim (lastEthDay + 5 >
///   _currentMintDay()), a deity-pass holder, a whale/lazy-pass holder (frozenUntilLevel >= level &&
///   passType ∈ {1,3}), a live AFKing member (`_isLiveMember`), or an already-capped counter
///   (CURSE_COUNT_CAP = 20).
///
///   Every exemption is proven BY CONTRAST: the exempt actor's curseCountOf stays 0 while an otherwise-
///   identical NON-exempt actor's curseCountOf becomes 2 — so a removed bail would flip the contrast and fail
///   the test (not a bare absolute-zero check that a no-op would also pass).
///
///   The penalty (MintStreakUtils._playerActivityScore subtracts one score point per curse point, floored 0)
///   is proven against the public playerActivityScore view AND a
///   frozen snapshot (the afking lootbox sub's lane score code, frozen at delivery and
///   read from the Sub slot). To exercise the APPLY independently of the SET, the curse counter is seeded
///   directly via vm.store — the active-afker exemption blocks the SET, never the APPLY.
///
/// @dev The funded-sub + new-day STAGE harness comes from V61Fixture and AfkingDayFixture. Staleness is controlled by
///   warping the day clock (lastEthDay stays 0 for a vm.store-seeded claimant ⇒ stale once _currentMintDay()
///   >= 5). Seeded-fuzz deterministic (foundry seed 0xdeadbeef). Test-only: ZERO contracts/*.sol mutation.
contract V61CurseSet is V61Fixture, AfkingDayFixture {

    // -------------------------------------------------------------------------
    // mintPacked_ pass field shifts and the curse cap
    // -------------------------------------------------------------------------

    uint256 private constant FROZEN_UNTIL_LEVEL_SHIFT = BitPackingLib.FROZEN_UNTIL_LEVEL_SHIFT; // (24 bits)
    uint256 private constant WHALE_PASS_TYPE_SHIFT = BitPackingLib.WHALE_PASS_TYPE_SHIFT; // (2 bits)

    uint256 private constant CURSE_COUNT_CAP = 20;

    // =========================================================================
    // SET: +2 on a stale ghost-cashout via the public claimWinnings
    // =========================================================================

    /// @notice A stale (>=5d inactive) claimant who cashes out via the PUBLIC claimWinnings gets curseCountOf
    ///         == 2. Non-vacuous: curseCountOf is asserted 0 BEFORE the claim and exactly 2 after.
    function testStaleCashoutSetsCursePlusTwo() public {
        address p = makeAddr("set_stale");
        _seedClaimable(p, 10 ether); // claimable to cash out; lastEthDay stays 0 ⇒ stale at day ~30
        assertEq(game.curseCountOf(p), 0, "pre: no curse");

        vm.prank(p);
        game.claimClaimable(0);

        assertEq(game.curseCountOf(p), 2, "stale cashout SET: curse += 2");
    }

    // =========================================================================
    // Exemptions — each proven BY CONTRAST (exempt == 0 vs non-exempt == 2)
    // =========================================================================

    /// @notice Infra (VAULT/SDGNRS/GNRUS) is never cursed (the redemption-snapshot-integrity skip), while an
    ///         equivalent ordinary stale claimant IS cursed. The contrast proves the infra bail.
    function testInfraExemptByContrast() public {
        address[3] memory infra = [ContractAddresses.VAULT, ContractAddresses.SDGNRS, ContractAddresses.GNRUS];
        for (uint256 i; i < 3; i++) {
            _seedClaimable(infra[i], 10 ether);
            vm.prank(infra[i]);
            game.claimClaimable(0);
            assertEq(game.curseCountOf(infra[i]), 0, "infra exempt: curse stays 0");
        }
        // Contrast: an ordinary stale claimant in the same conditions IS cursed.
        assertEq(_cashoutCurseOf(makeAddr("infra_contrast")), 2, "contrast: ordinary stale claimant cursed +2");
    }

    /// @notice A non-stale claimant (lastEthDay close to the current day) is NOT cursed, while a stale one is.
    function testNonStaleExemptByContrast() public {
        address fresh = makeAddr("nonstale");
        _seedClaimable(fresh, 10 ether);
        _seedLastEthDay(fresh, _currentDay()); // claimed/minted "today" ⇒ lastEthDay + 5 > currentDay ⇒ exempt
        vm.prank(fresh);
        game.claimClaimable(0);
        assertEq(game.curseCountOf(fresh), 0, "non-stale exempt: curse stays 0");

        assertEq(_cashoutCurseOf(makeAddr("stale_contrast")), 2, "contrast: stale claimant cursed +2");
    }

    /// @notice A deity-pass holder is exempt, while a pass-less equivalent stale claimant is cursed.
    function testDeityPassExemptByContrast() public {
        address deity = makeAddr("deity_exempt");
        _seedClaimable(deity, 10 ether);
        _grantDeityPass(deity);
        vm.prank(deity);
        game.claimClaimable(0);
        assertEq(game.curseCountOf(deity), 0, "deity-pass exempt: curse stays 0");

        assertEq(_cashoutCurseOf(makeAddr("deity_contrast")), 2, "contrast: pass-less stale claimant cursed +2");
    }

    /// @notice A whale/lazy-pass holder (frozenUntilLevel >= level && passType ∈ {1,3}) is exempt, while an
    ///         equivalent pass-less stale claimant is cursed.
    function testWhalePassExemptByContrast() public {
        address whale = makeAddr("whale_exempt");
        _seedClaimable(whale, 10 ether);
        _grantWhalePass(whale, 1); // passType 1 (10-level), frozenUntilLevel high
        vm.prank(whale);
        game.claimClaimable(0);
        assertEq(game.curseCountOf(whale), 0, "whale-pass exempt: curse stays 0");

        assertEq(_cashoutCurseOf(makeAddr("whale_contrast")), 2, "contrast: pass-less stale claimant cursed +2");
    }

    /// @notice A live AFKing member (`_isLiveMember`) is exempt, while a non-subscribed equivalent
    ///         stale claimant is cursed. The active afker is set up with a real funded subscription.
    function testActiveAfkerExemptByContrast() public {
        address afk = makeAddr("afker_exempt");
        _fundAfkingFor(afk, 50 ether);
        _subscribeLootbox(afk, 1); // dailyQuantity != 0 now (the AFKing Subscription Token is the subscribe credential)
        // Seed claimable AFTER subscribing so the claim has something to cash out (subscribe doesn't credit
        // claimable).
        _seedClaimable(afk, 10 ether);
        assertTrue(_dailyQtyOf(afk) != 0, "setup: active afker (dailyQuantity != 0)");

        vm.prank(afk);
        game.claimClaimable(0);
        assertEq(game.curseCountOf(afk), 0, "active-afker exempt: curse stays 0");

        assertEq(_cashoutCurseOf(makeAddr("afker_contrast")), 2, "contrast: non-subscribed stale claimant cursed +2");
    }

    /// @notice gameOver suppresses the SET: post-gameOver a stale cashout does NOT curse (proven by driving
    ///         the game to its terminal state), while a pre-gameOver equivalent stale claimant IS cursed.
    function testGameOverExemptByContrast() public {
        // Contrast first (pre-gameOver), since the gameOver path is terminal for the fixture.
        assertEq(_cashoutCurseOf(makeAddr("go_contrast")), 2, "contrast: pre-gameOver stale claimant cursed +2");

        address p = makeAddr("go_exempt");
        _seedClaimable(p, 10 ether);
        _forceGameOver();
        assertTrue(game.gameOver(), "setup: gameOver active");

        // Post-gameOver the claim pays out (claimable + afking merge) but maybeCurse bails on the gameOver
        // guard — curseCountOf stays 0.
        vm.prank(p);
        game.claimClaimable(0);
        assertEq(game.curseCountOf(p), 0, "gameOver exempt: curse stays 0");
    }

    // =========================================================================
    // Penalty: curse points, floored 0, across the public view + a frozen snapshot
    // =========================================================================

    /// @notice The public playerActivityScore view drops by EXACTLY curse points vs an un-cursed twin with an
    ///         identical positive base score. Falsifiable: the delta is pinned to curse (not "<= base").
    function testPenaltyOnPublicViewExactPoints() public {
        address cursed = makeAddr("pen_cursed");
        address twin = makeAddr("pen_twin");
        _seedAffiliateBase(cursed, 6); // +6 points base (6 affiliate points at the current level)
        _seedAffiliateBase(twin, 6);
        _seedCurse(cursed, 4); // 4 points ⇒ -4 points

        uint256 base = activityScoreOf(address(game), twin);
        uint256 penalized = activityScoreOf(address(game), cursed);
        assertEq(base, 6, "twin base score == 6 points (6 affiliate points)");
        assertEq(penalized, base - 4, "cursed score == base - curse (4 points)");
    }

    /// @notice The penalty floors at 0: a curse whose penalty exceeds the base score zeroes the score (never
    ///         underflows). curse=20 ⇒ -20 points applied to a 6-point base ⇒ 0.
    function testPenaltyFlooredAtZero() public {
        address p = makeAddr("pen_floor");
        _seedAffiliateBase(p, 6); // +6 points
        _seedCurse(p, 20); // -20 points > base
        assertEq(activityScoreOf(address(game), p), 0, "penalty floors the score at 0 (no underflow)");
    }

    /// @notice The penalty is visible in a FROZEN SNAPSHOT consumer: a funded lootbox sub's frozen score code
    ///         (frozen at delivery) is lower for a cursed sub than an un-cursed twin
    ///         by exactly the curse-point penalty. Both subs share an identical positive base (affiliate
    ///         cache). The curse is seeded directly (the APPLY is independent of the active-afker SET bail).
    function testPenaltyOnFrozenAfkingSnapshot() public {
        address cursed = _setupFundedSub("snap_cursed");
        address twin = _setupFundedSub("snap_twin");
        _seedAffiliateBase(cursed, 6);
        _seedAffiliateBase(twin, 6);
        _seedCurse(cursed, 2); // -2 points

        // setUp seeds dailyIdx = 100, ahead of the wall clock; the engine stamps a daily box only
        // once the wall day passes dailyIdx (a new day is due), so bring the wall clock to day 100.
        _t += (100 - uint256(game.currentDayView_g542950())) * 1 days;
        vm.warp(_t);
        _deliverDay(0x5C0E); // freezes the score for both subs at this delivery

        uint256 snapCursed = _frozenScoreOf(cursed);
        uint256 snapTwin = _frozenScoreOf(twin);
        assertGt(snapTwin, 0, "non-vacuity: the twin froze a positive score");
        // The cursed snapshot is exactly 2 points lower.
        assertEq(snapTwin - snapCursed, 2, "frozen snapshot: cursed frozen score lower by curse (2 points)");
    }

    // =========================================================================
    // Stacking → min(2N, cap); saturates at the cap, never wraps the uint8
    // =========================================================================

    /// @notice N stale cashouts across N distinct days stack to min(2N, CURSE_COUNT_CAP). Pushing past the cap
    ///         leaves the counter at EXACTLY 20 (never wraps to a small uint8 value). Seeded fuzz over N.
    function testFuzzStackingSaturatesAtCapNoWrap(uint8 nSeed) public {
        address p = makeAddr("stack");
        uint256 n = bound(uint256(nSeed), 1, 15); // up to 30 raw points ⇒ exercises the 20-cap saturation
        _seedClaimable(p, 1000 ether);

        for (uint256 i; i < n; i++) {
            // Advance the day so each cashout is a fresh stale event (lastEthDay stays 0 the whole time, and
            // the claim leaves a sentinel so re-seeding is not needed — top up to keep claimable > 1).
            _t += 1 days;
            vm.warp(_t);
            _topUpClaimable(p, 5 ether);
            vm.prank(p);
            game.claimClaimable(0);

            uint256 expected = (2 * (i + 1)) > CURSE_COUNT_CAP ? CURSE_COUNT_CAP : 2 * (i + 1);
            assertEq(game.curseCountOf(p), expected, "stacking: curseCountOf == min(2N, cap)");
        }
    }

    // =========================================================================
    // Same-day second claim reverts (sentinel) → no in-day stacking
    // =========================================================================

    /// @notice A same-day SECOND claim reverts (the 1-wei sentinel means the second claim has nothing to
    ///         cash out ⇒ claimWinnings reverts NothingToClaim()), so the curse cannot stack twice within one day.
    function testSameDaySecondClaimRevertsNoInDayStack() public {
        address p = makeAddr("sameday");
        _seedClaimable(p, 10 ether);

        vm.prank(p);
        game.claimClaimable(0); // first claim: drains to the sentinel, sets curse to 2
        assertEq(game.curseCountOf(p), 2, "first claim cursed +2");

        // Second claim same day: claimable is at the 1-wei sentinel ⇒ nothing to claim ⇒ revert.
        vm.prank(p);
        vm.expectRevert(bytes4(keccak256("NothingToClaim()")));
        game.claimClaimable(0);

        assertEq(game.curseCountOf(p), 2, "no in-day stacking: curse unchanged after the reverted second claim");
    }

    // =========================================================================
    // Helpers — curse SET driver + contrast
    // =========================================================================

    /// @dev Drive a clean ordinary stale cashout for a FRESH address and return the resulting curse count.
    function _cashoutCurseOf(address p) internal returns (uint8) {
        _seedClaimable(p, 10 ether);
        vm.prank(p);
        game.claimClaimable(0);
        return game.curseCountOf(p);
    }

    function _setupFundedSub(string memory name) internal returns (address a) {
        a = makeAddr(name);
        _fundAfkingFor(a, 100 ether);
        _subscribeLootbox(a, 1); // the AFKing Subscription Token is the subscribe credential; no deity score bonus, so the
        // affiliate base is the sole positive score
    }

    // =========================================================================
    // Seeders (vm.store on the canonical layout)
    // =========================================================================

    function _topUpClaimable(address who, uint256 delta) internal {
        bytes32 slot = keccak256(abi.encode(uint256(_giveWalletId(who)), uint256(BALANCES_PACKED_SLOT)));
        uint256 packed = uint256(vm.load(address(game), slot));
        uint256 low = uint128(packed);
        uint256 high = packed >> 128;
        vm.store(address(game), slot, bytes32((high << 128) | uint128(low + delta)));
        _bumpClaimablePool(int256(delta));
    }

    /// @dev Grant a whale/lazy pass: passType (1 or 3) + frozenUntilLevel high enough to cover the level.
    function _grantWhalePass(address who, uint256 passType) internal {
        _seedField(who, FROZEN_UNTIL_LEVEL_SHIFT, 0xFFFFFF, uint256(game.currentLvl()) + 100);
        _seedField(who, WHALE_PASS_TYPE_SHIFT, 0x3, passType);
    }

    // =========================================================================
    // Reads
    // =========================================================================

    /// @dev The staleness basis maybeCurse uses: _currentMintDay() == dailyIdx (slot 0, byte 3, uint24) when
    ///      non-zero. Read it directly so the non-stale contrast seeds lastEthDay to the live mint day.
    function _currentDay() internal view returns (uint256) {
        uint256 slot0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        return (slot0 >> 24) & 0xFFFFFF;
    }

    /// @dev The activity-score code frozen into the lane (exact below 500).
    function _frozenScoreOf(address who) internal view returns (uint256) {
        (uint256 lane,) = GameSlotKeys.subLane(address(game), game.walletIdOf_g3120(who));
        return (lane >> 36) & 0x3ff;
    }

    // =========================================================================
    // gameOver trigger
    // =========================================================================

    /// @dev Force the terminal gameOver state by setting the liveness/timeout reachable path: warp past the
    ///      level-0 deploy-idle timeout and advance until gameOver latches.
    function _forceGameOver() internal {
        // Level 0 deploy-idle timeout fires liveness; advancing then drains to terminal gameOver.
        _t += 400 days;
        vm.warp(_t);
        for (uint256 d; d < 240 && !game.gameOver(); d++) {
            _fulfillPending(uint256(keccak256(abi.encode("go", d))) | 1);
            if (game.advanceDue() || game.rngLocked()) {
                try game.mineRun(0) {} catch {}
            }
            _fulfillPending(uint256(keccak256(abi.encode("go2", d))) | 1);
            if (!game.advanceDue() && !game.rngLocked() && !game.gameOver()) {
                // nudge the clock so the timeout path keeps progressing
                _t += 1 days;
                vm.warp(_t);
            }
        }
    }

    // =========================================================================
    // STAGE / sub harness
    // =========================================================================

    function _settleGame(uint256 vrfWord) internal override(StageDayFixture, AfkingDayFixture) {
        for (uint256 d; d < DRAIN_MAX_ITERATIONS; d++) {
            // Answer first: a completed cohort can leave a trailing mid-day request (a shut craps
            // window rides it) that holds the engine in Wait, where advanceDue reads false.
            _fulfillPending(vrfWord);
            if (!game.advanceDue() && !game.rngLocked()) break;
            _fulfillPending(vrfWord);
            if (!game.advanceDue() && !game.rngLocked()) break;
            game.mineRun(0);
            _fulfillPending(vrfWord);
        }
    }

    function _settleClean(uint256 vrfWord) internal override {
        for (uint256 d; d < 240; d++) {
            _fulfillPending(vrfWord); // see _settleGame: a trailing request must not stall the drain
            if (!game.advanceDue() && !game.rngLocked()) return;
            _fulfillPending(vrfWord);
            if (!game.advanceDue() && !game.rngLocked()) return;
            game.mineRun(0);
            _fulfillPending(vrfWord);
        }
    }

    function _fulfillPending(uint256 vrfWord) internal {
        OpenVrfRequest.answer(mockVRF, vrfWord);
    }
}
