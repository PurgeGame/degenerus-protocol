// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RedemptionCloseTools} from "../fuzz/helpers/RedemptionCloseTools.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title V62RedemptionReentrancy -- claimant code gains nothing by re-entering redemption settlement.
///
/// @notice sDGNRS has no reentrancy guard. Two properties keep the reserve identity
///           pendingRedemptionEthValue <= sDGNRS ETH + stETH + the Game redemption reserve,
///         pinned by one test each:
///
///         1. test_V62_03_LiveClaim_RunsNoClaimantCode — live settlement (mineFlip's Redemption
///            stage; a live game has no self-claim) routes BOTH halves to the GAME (direct half =
///            game-claimable credit, lootbox half = lootbox funding) and pushes NOTHING at the
///            claimant, so no claimant-controlled code runs at all.
///
///         2. test_V62_03_GameOverClaim_PayEthCEIHoldsReserveIdentity — after game over the
///            claim pays 100% direct through _payGameOverValue. The reservation is released and
///            the stETH leg sent BEFORE the untrusted ETH .call, so a reentrant deterministic
///            burn() inside the hook reads backing that excludes the stETH already paid and
///            extracts nothing extra.
///
/// @dev TEST-ONLY. No contracts/*.sol are touched.
///      Run: forge test --match-path test/repro/V62RedemptionReentrancy.t.sol -vv
contract V62RedemptionReentrancy is RedemptionCloseTools {
    // =====================================================================
    //                          CONSTANTS / SLOTS
    // =====================================================================

    /// @dev sDGNRS funding for the attacker, drawn from the Reward pool. Sized large so the
    ///      reentrant burns would take a visible share of any free backing.
    uint256 internal constant ATTACKER_FUNDING = 80_000_000_000e12;

    /// @dev First (outer) burn amount.
    uint256 internal constant BURN_AMOUNT = 10_000_000_000e12;

    Attacker internal attacker;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        attacker = new Attacker(address(sdgnrs), address(mockStETH));

        // The lootbox leg (game.resolveRedemptionLootbox) runs the real module.
        _backSdgnrsWithoutFlip();

        // Fund the attacker contract with sDGNRS via the Reward pool (game is the authorized caller).
        vm.startPrank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, address(attacker), ATTACKER_FUNDING);
        vm.stopPrank();
    }

    // =====================================================================
    //                       SEEDING / READER HELPERS
    // =====================================================================

    /// @dev The reserve identity under audit: sDGNRS's ETH + stETH plus the Game redemption
    ///      reserve must cover the reservation tracker.
    function _reserveIdentityHolds() internal view returns (bool) {
        uint256 backing = address(sdgnrs).balance + mockStETH.balanceOf(address(sdgnrs))
            + game.redemptionReserve();
        return backing >= sdgnrs.pendingRedemptionEthValue();
    }

    // =====================================================================
    //                          THE REPRO
    // =====================================================================

    /// @notice Layer 1 — LIVE-GAME settlement runs no claimant-controlled code at all. The
    ///         claimant cannot claim directly (NotGameOver); the keeper drain routes both halves
    ///         of the rolled ETH to the GAME (direct half = game-claimable credit, lootbox half =
    ///         lootbox funding); nothing is pushed at the claimant, so an armed attacker's
    ///         receive() hook never fires and the re-entry surface does not exist.
    function test_V62_03_LiveClaim_RunsNoClaimantCode() public {
        // ---- 1. Outer gambling burn on day D. The burn joins the open batch; the close reserves
        //         the 175% MAX out of sDGNRS's Game claimable into the Game redemption reserve. ----
        uint32 dayD = _openBatch();
        _giveWalletId(address(attacker));
        attacker.outerBurn(BURN_AMOUNT);

        _closeFunded();
        uint256 owedBase = _batchBase(address(attacker), dayD);
        assertGt(uint256(owedBase), 0, "precondition: outer burn must record a positive claim base");
        assertTrue(_reserveIdentityHolds(), "precondition: reserve identity holds right after submit");

        // ---- 2. Advance the wall day and resolve day D at the MAX roll (175%) so the rolled payout
        //         is large. Still !gameOver/!rngLocked/!livenessTriggered (no VRF cycle ran). ----
        vm.warp(block.timestamp + 1 days);
        _resolveTestBatch(dayD, 175);

        uint256 totalRolledEth = (uint256(owedBase) * 175) / 100;
        uint256 ethDirect = totalRolledEth / 2;
        uint256 lootboxEth = totalRolledEth - ethDirect;

        // ---- 3. Backing shaping: the Game's protected redemption reserve (what the close pulled)
        //         is the only backing, with no headroom, and both legs draw from it. ----
        uint256 reserve = sdgnrs.pendingRedemptionEthValue();
        assertEq(game.redemptionReserve(), reserve, "the close funded the whole reserve");
        // Ordinary claimable[SDGNRS] is empty: only the reserve, inside claimablePool, backs the claim.
        vm.deal(address(game), reserve);
        _setGameClaimableSdgnrs(0);
        _setGameClaimablePool(uint128(reserve));
        assertTrue(_reserveIdentityHolds(), "precondition: reserve identity holds right before claim");

        // Arm the attacker's reentrant burns — the hook must never fire.
        attacker.arm(BURN_AMOUNT / 4, 64);

        // ---- 4. Settle the claim. The attacker cannot claim directly in a live game; the keeper
        //         drain (the Redemption-stage worker, called as the Game the way mineFlip
        //         dispatches it) settles it. ----
        uint256 attackerEthBefore = address(attacker).balance;
        uint256 attackerStethBefore = mockStETH.balanceOf(address(attacker));
        uint256 gameValueBefore = address(game).balance + mockStETH.balanceOf(address(game));
        vm.expectRevert(sDGNRS.NotGameOver.selector);
        attacker.claim(dayD);
        vm.prank(address(game));
        assertTrue(sdgnrs.runRedemptionWork(batchWord, 9_000_000).done, "L1: keeper drained the cohort");
        (uint128 owedAfter,) = sdgnrs.pendingRedemptions(game.walletIdOf_g3120(address(attacker)), dayD);
        assertEq(uint256(owedAfter), 0, "L1: the claim settled rather than parking");

        // ---- HEADLINE: no claimant code ran — the re-entry surface is gone by construction. ----
        assertFalse(attacker.reentered(), "L1: claimant hook fired during live settlement");
        assertEq(attacker.reentrantBurnCount(), 0, "L1: reentrant burns landed in the hook");
        assertEq(address(attacker).balance, attackerEthBefore, "L1: live settlement pushed ETH at the claimant");
        assertEq(
            mockStETH.balanceOf(address(attacker)),
            attackerStethBefore,
            "L1: live settlement pushed stETH at the claimant"
        );

        // The direct half landed as a game-claimable credit; the Game reserve funded the whole
        // rolled value and no ETH moved.
        assertEq(
            game.claimableWinningsOf(address(attacker)),
            ethDirect + 1,
            "L1: direct half must credit the claimant's game claimable"
        );
        assertEq(
            address(game).balance + mockStETH.balanceOf(address(game)),
            gameValueBefore,
            "L1: no ETH moves into or out of the game"
        );
        assertEq(game.redemptionReserve(), reserve - (ethDirect + lootboxEth),
            "L1: the reserve funds the whole rolled value");

        // Reservation fully released.
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0, "L1: reservation not fully released");
    }

    /// @notice Layer 2 — the POST-GAMEOVER claim pays through _payGameOverValue (100% direct,
    ///         self-claim, no lootbox leg). Its stETH-before-ETH order (CEI) ships the owed stETH
    ///         BEFORE the untrusted ETH .call, so the attacker's hook re-enters a gameOver
    ///         deterministic burn() against backing that EXCLUDES that stETH and extracts nothing.
    function test_V62_03_GameOverClaim_PayEthCEIHoldsReserveIdentity() public {
        // ---- 1. Outer gambling burn + resolve at the MAX roll, exactly as in Layer 1. ----
        uint32 dayD = _openBatch();
        _giveWalletId(address(attacker));
        attacker.outerBurn(BURN_AMOUNT);

        _closeFunded();
        uint256 owedBase = _batchBase(address(attacker), dayD);
        assertGt(uint256(owedBase), 0, "precondition: outer burn must record a positive claim base");

        vm.warp(block.timestamp + 1 days);
        _resolveTestBatch(dayD, 175);

        // gameOver latches AFTER the resolve: the claim now pays 100% direct.
        vm.mockCall(address(game), abi.encodeWithSelector(game.gameOver.selector), abi.encode(true));
        // gameOver implies livenessTriggered on chain (_unlockRng leaves dailyIdx stale at game
        // over). Mock it to match.
        vm.mockCall(address(game), abi.encodeWithSelector(game.livenessTriggered.selector), abi.encode(true));

        uint256 totalRolledEth = (uint256(owedBase) * 175) / 100;
        uint256 ethDirect = totalRolledEth; // gameOver: no lootbox leg

        // ---- 2. Engineer the MIXED payout: liquid ETH strictly between 0 and ethDirect,
        //         stETH covering the exact remainder (no masking headroom). ----
        uint256 seedEth = ethDirect / 4;
        assertGt(seedEth, 0, "precondition: seedEth must be > 0 so the ETH .call hook fires");
        uint256 pendingNow = sdgnrs.pendingRedemptionEthValue();
        vm.deal(address(sdgnrs), seedEth);
        mockStETH.mint(address(sdgnrs), pendingNow - seedEth);
        assertLt(address(sdgnrs).balance, ethDirect, "precondition: ETH < ethDirect (forces the mixed ETH + stETH payout)");

        // Zero the game-side claimable so the reentrant deterministic burn's backing read has no
        // claimable term — its only possible phantom source is the in-flight stETH itself.
        vm.deal(address(game), 0);
        _setGameClaimableSdgnrs(0);
        _setGameClaimablePool(0);
        // Game over released the reserve into custody: nothing is left to pull from the Game.
        vm.store(address(game), bytes32(GameSlots.REDEMPTION_RESERVE_STORED), bytes32(uint256(1)));

        // Arm the attacker: the hook re-enters burn(), which under gameOver is the DETERMINISTIC
        // path — it would pay out immediately against any backing it can see.
        attacker.arm(BURN_AMOUNT / 4, 64);

        // ---- 3. Fire the self-claim. The mixed payout ships stETH first, then the ETH .call
        //         fires the hook. ----
        uint256 attackerEthBefore = address(attacker).balance;
        uint256 attackerStethBefore = mockStETH.balanceOf(address(attacker));
        attacker.claim(dayD);

        bool reentrantBurnSucceeded = attacker.reentered();
        uint256 reentrantCount = attacker.reentrantBurnCount();
        uint256 inFlightSteth = attacker.inFlightStethAtHook();
        uint256 reentrantStethBacking = attacker.reentrantStethBalanceSeen();
        uint256 pendingAtHook = attacker.pendingSeenAtHook();

        emit log_named_string("reentrant burn succeeded", reentrantBurnSucceeded ? "YES" : "NO");
        emit log_named_uint("reentrant burns landed (count)      ", reentrantCount);
        emit log_named_uint("in-flight stETH owed at hook        ", inFlightSteth);
        emit log_named_uint("stETH balance reentrant burn saw    ", reentrantStethBacking);
        emit log_named_uint("pending at hook (post outer release)", pendingAtHook);

        // ---- HEADLINE: the re-entry is reachable (no guard) but extracts NOTHING — the owed
        //      stETH shipped before the hook, so the deterministic burns see zero backing. ----
        assertTrue(reentrantBurnSucceeded, "L2: reentry is still reachable (no guard)");
        assertGt(reentrantCount, 0, "L2: the reentrant gameOver burns still land in the hook");
        assertEq(pendingAtHook, 0, "L2: outer claim releases the reservation before the hook");
        assertEq(inFlightSteth, 0, "L2: owed stETH already shipped before the ETH hook (stETH-before-ETH CEI)");
        assertEq(reentrantStethBacking, 0, "L2: reentrant burn saw no free stETH backing");

        // The attacker's TOTAL receipts equal exactly the one entitled payout (ethDirect): seedEth
        // arrived as the .call value, the remainder as the pre-hook stETH ship. The reentrant
        // deterministic burns inside the hook burned tokens against zero backing and added nothing.
        assertEq(
            (address(attacker).balance - attackerEthBefore) +
                (mockStETH.balanceOf(address(attacker)) - attackerStethBefore),
            ethDirect,
            "L2: attacker receipts != the single entitled payout (reentry extracted value)"
        );

        assertTrue(_reserveIdentityHolds(), "L2: reserve identity holds after the reentrant claim");
    }
}

/// @notice Attacker contract: holds sDGNRS, drives an outer gambling burn + self-claim, and
///         re-enters burn() inside its receive() hook (fired by the payout's ETH .call).
contract Attacker {
    sDGNRS private immutable sdgnrs;
    IMockStETHReader private immutable steth;

    bool private armed;
    uint256 private reentrantAmount;
    uint256 private maxIterations;

    bool public reentered;
    uint256 public reentrantBurnCount;
    uint256 public reentrantStethBalanceSeen;
    uint256 public inFlightStethAtHook;
    uint256 public pendingSeenAtHook;

    constructor(address _sdgnrs, address _steth) {
        sdgnrs = sDGNRS(payable(_sdgnrs));
        steth = IMockStETHReader(_steth);
    }

    function outerBurn(uint256 amount) external {
        sdgnrs.burn(amount);
    }

    function arm(uint256 amount, uint256 iterations) external {
        armed = true;
        reentrantAmount = amount;
        maxIterations = iterations;
    }

    function claim(uint32 day) external {
        sdgnrs.claimRedemption(0, day);
    }

    /// @dev Fired by the payout's ETH .call, after the outer claim has released its reservation and
    ///      sent its stETH leg. Re-enters burn() repeatedly: under gameOver each burn pays out at
    ///      once against whatever free backing it can read.
    receive() external payable {
        if (!armed) return;
        armed = false; // single-shot (only the OUTER claim's .call re-enters)

        // Observe the state the reentrant backing calc will read.
        inFlightStethAtHook = steth.balanceOf(address(sdgnrs));
        pendingSeenAtHook = sdgnrs.pendingRedemptionEthValue();

        for (uint256 i = 0; i < maxIterations; i++) {
            try sdgnrs.burn(reentrantAmount) {
                reentrantBurnCount++;
                reentered = true;
                reentrantStethBalanceSeen = steth.balanceOf(address(sdgnrs));
            } catch {
                break; // stop on the first revert (cap hit / coverage exhausted)
            }
        }
    }
}

interface IMockStETHReader {
    function balanceOf(address account) external view returns (uint256);
}
