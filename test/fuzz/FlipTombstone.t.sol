// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {FLIP} from "../../contracts/FLIP.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title FlipTombstone — gameover FLIP tombstone signals ONLY in uncirculated supply
/// @notice Deterministic scenario tests that drive every property of `FLIP.tombstoneAtGameOver()`
///         (the one-shot 1e18-wei VAULT-allowance flood) plus the downstream DGVF pro-rata FLIP
///         claim (`DegenerusVault.burnCoin`) against a flooded allowance.
///
///         Four properties (mechanic → non-distortion proof):
///         1. NON-CIRCULATING       — the flood does NOT change `totalSupply()` (circulating leg).
///         2. SIGNAL LOCALIZATION   — `vaultMintAllowance()` += EXACTLY 1e18 and
///                                    `supplyIncUncirculated()` += EXACTLY 1e18, while
///                                    `totalSupply()` is unchanged (whole delta in the uncirculated leg).
///         3. ONE-SHOT + GAME-GATE  — a second `tombstoneAtGameOver()` is a no-op (early-return,
///                                    NOT revert, total += 1e18 not 2e18); a non-GAME caller reverts
///                                    `OnlyGame`; the add is exact up to uint128 max and saturates
///                                    past it instead of reverting.
///         4. DGVF CLAIM-SAFE       — the DGVF pro-rata `burnCoin` share math
///                                    (`flipOut = coinBal * amount / supply`) does NOT overflow /
///                                    revert on a 1e18-inflated `coinBal` and returns a correct-magnitude
///                                    payout (the false-confidence guard: a test that only checks
///                                    `totalSupply()` unchanged but never claims against the 1e18
///                                    allowance would miss a downstream overflow).
///
///         False-confidence guard: the one-shot test calls TWICE and
///         asserts +EXACTLY 1e18 (not 2e18) with no revert; the boundary tests drive the existing
///         allowance to the uint128 boundary and prove both the exact-fit case AND saturation
///         past the cap (terminal setup never reverts on the allowance width); the
///         DGVF test drives an ACTUAL `burnCoin` against the flooded reserve and asserts a
///         correct-magnitude non-zero payout.
///
/// @dev Run:
///        forge test --match-path test/fuzz/FlipTombstone.t.sol -vv
contract FlipTombstone is DeployProtocol {
    // =====================================================================
    //                          CONSTANTS
    // =====================================================================

    /// @dev The one-shot flood constant (FLIP.FLIP_TOMBSTONE_AMOUNT = 1e18).
    uint256 internal constant TOMBSTONE_AMOUNT = 1e18;

    /// @dev DGVF / DGVE initial share supply (DegenerusVaultShare.INITIAL_SUPPLY = 1T * 1e18 = 1e30),
    ///      all minted to CREATOR.
    uint256 internal constant DGVB_INITIAL_SUPPLY = 1_000_000_000_000 * 1e18;

    /// @dev uint128 maximum (the allowance width).
    uint256 internal constant U128_MAX = type(uint128).max;

    address internal constant GAME = ContractAddresses.GAME;
    address internal constant VAULT = ContractAddresses.VAULT;
    address internal constant CREATOR = ContractAddresses.CREATOR;

    function setUp() public {
        _deployProtocol();
    }

    // =====================================================================
    //   (a) SIGNAL LOCALIZATION — delta lands ONLY in the uncirculated leg
    // =====================================================================

    /// @notice vaultMintAllowance() and supplyIncUncirculated() each += EXACTLY 1e18 while
    ///         totalSupply() is unchanged (the entire delta is in the uncirculated leg).
    function test_BTOMB03_SignalLandsOnlyInUncirculated() public {
        uint256 allowanceBefore = coin.vaultMintAllowance();
        uint256 uncircBefore = coin.supplyIncUncirculated();
        uint256 tsBefore = coin.totalSupply();

        assertEq(allowanceBefore, 0, "precondition: seeded allowance = 0");
        assertEq(uncircBefore, 0, "precondition: uncirculated = circulating + allowance");

        vm.prank(GAME);
        coin.tombstoneAtGameOver();

        // The signal lands ONLY in the uncirculated leg, by EXACTLY 1e18.
        assertEq(
            coin.vaultMintAllowance(),
            allowanceBefore + TOMBSTONE_AMOUNT,
            "vaultMintAllowance must += EXACTLY 1e18"
        );
        assertEq(
            coin.supplyIncUncirculated(),
            uncircBefore + TOMBSTONE_AMOUNT,
            "supplyIncUncirculated must += EXACTLY 1e18"
        );
        assertEq(
            coin.totalSupply(),
            tsBefore,
            "totalSupply must be unchanged - entire delta is in the uncirculated leg"
        );
    }

    // =====================================================================
    //         (b) ONE-SHOT — a second flood is a no-op (early-return)
    // =====================================================================

    /// @notice A second tombstoneAtGameOver() is a no-op: allowance += EXACTLY 1e18 total (not 2e18)
    ///         and the second call does NOT revert (early-return, not revert, so it cannot brick
    ///         the critical gameover path).
    function test_BTOMB03_OneShot() public {
        uint256 allowanceBefore = coin.vaultMintAllowance();

        vm.prank(GAME);
        coin.tombstoneAtGameOver();
        uint256 allowanceAfterFirst = coin.vaultMintAllowance();
        assertEq(
            allowanceAfterFirst,
            allowanceBefore + TOMBSTONE_AMOUNT,
            "first flood += 1e18"
        );

        // Second call: must NOT revert and must NOT re-flood.
        vm.prank(GAME);
        coin.tombstoneAtGameOver();

        assertEq(
            coin.vaultMintAllowance(),
            allowanceBefore + TOMBSTONE_AMOUNT,
            "second flood is a no-op - total += EXACTLY 1e18, NOT 2e18"
        );
        // totalSupply still untouched across both calls.
        assertEq(coin.totalSupply(), 0, "totalSupply untouched across both calls");
    }

    // =====================================================================
    //              (c) GAME-GATED — non-GAME caller reverts
    // =====================================================================

    /// @notice A non-GAME sender cannot flood — reverts OnlyGame.
    function test_BTOMB03_GameGated() public {
        address attacker = address(0xBAD);
        vm.expectRevert(FLIP.OnlyGame.selector);
        vm.prank(attacker);
        coin.tombstoneAtGameOver();

        // Allowance untouched by the failed attempt.
        assertEq(
            coin.vaultMintAllowance(),
            0,
            "failed non-GAME flood must not change allowance"
        );

        // The CREATOR (a holder, but not GAME) also cannot flood.
        vm.expectRevert(FLIP.OnlyGame.selector);
        vm.prank(CREATOR);
        coin.tombstoneAtGameOver();
    }

    // =====================================================================
    //   (d) FLOOD ADD — exact below the cap, saturating above it
    // =====================================================================

    /// @notice The flood add is exact AT the boundary: drive the existing allowance to
    ///         (uint128 max - 1e18) so existing + 1e18 == uint128 max — the flood still succeeds.
    function test_BTOMB03_FloodExactAtBoundary() public {
        // Target existing = U128_MAX - 1e18 so existing + 1e18 == U128_MAX exactly.
        uint256 target = U128_MAX - TOMBSTONE_AMOUNT;
        vm.prank(GAME);
        coin.mintForGame_g152734(VAULT, target);

        assertEq(coin.vaultMintAllowance(), target, "existing pushed to U128_MAX - 1e18");

        vm.prank(GAME);
        coin.tombstoneAtGameOver();

        assertEq(
            coin.vaultMintAllowance(),
            U128_MAX,
            "flood holds exactly at the uint128 boundary: result == uint128 max"
        );
    }

    /// @notice Past (uint128 max - 1e18) the flood saturates at uint128 max instead of
    ///         reverting, so terminal setup can never be blocked by the allowance width.
    function test_BTOMB03_FloodSaturatesAtCap() public {
        uint256 target = U128_MAX - TOMBSTONE_AMOUNT + 1;
        vm.prank(GAME);
        coin.mintForGame_g152734(VAULT, target);

        assertEq(coin.vaultMintAllowance(), target, "existing pushed 1 past the exact-fit bound");

        vm.expectEmit(true, false, false, true, address(coin));
        emit FLIP.VaultEscrowRecorded(GAME, U128_MAX - target);
        vm.prank(GAME);
        coin.tombstoneAtGameOver();

        assertEq(coin.vaultMintAllowance(), U128_MAX, "flood saturates at uint128 max");

        // The latch is set: a second call is a no-op.
        vm.prank(GAME);
        coin.tombstoneAtGameOver();
        assertEq(coin.vaultMintAllowance(), U128_MAX, "one-shot after saturation");
    }

    // =====================================================================
    //  (e) DGVF claim-safe on a 1e18-inflated allowance share
    // =====================================================================

    /// @notice The DGVF pro-rata FLIP claim (DegenerusVault.burnCoin) does NOT overflow / revert
    ///         when the VAULT allowance it draws against has been flooded by 1e18, and returns a
    ///         correct-magnitude pro-rata payout.
    ///
    ///         burnCoin computes: flipOut = (coinBal * amount) / supplyBefore where coinBal includes
    ///         vaultMintAllowance() (post-flood ≈ 1e18). The intermediate product
    ///         coinBal * amount must not overflow uint256, and the remainder mint via vaultMintTo
    ///         (which casts the share to uint128 and debits the allowance) must not revert.
    function test_BTOMB03_DgvbClaimNoOverflowOn1e18Share() public {
        // Flood the VAULT allowance by 1e18 (gameover tombstone).
        vm.prank(GAME);
        coin.tombstoneAtGameOver();

        uint256 reserve = coin.vaultMintAllowance();
        assertEq(
            reserve,
            TOMBSTONE_AMOUNT,
            "DGVF reserve = seeded allowance + 1e18 flood"
        );

        // CREATOR holds the entire DGVF share supply (DGVB_INITIAL_SUPPLY = 1e30, minted in the
        // DegenerusVaultShare constructor, untouched at fresh deploy). The vault's FLIP balance and
        // coinflip claimable are both 0 here, so coinBal == vaultMintAllowance() ≈ 1e18.
        uint256 dgvbSupply = DGVB_INITIAL_SUPPLY;

        // Burn 1% of the DGVF supply (1e28 shares) — a clean fractional pro-rata claim that does NOT
        // trigger the full-supply REFILL branch, so flipOut is a true pro-rata share of the reserve.
        uint256 burnShares = dgvbSupply / 100; // 1e28
        uint256 expectedCoinOut = (reserve * burnShares) / dgvbSupply; // ≈ reserve / 100 ≈ 1e34

        uint256 vaultAllowanceBefore = coin.vaultMintAllowance();
        uint256 creatorBalBefore = coin.balanceOf(CREATOR);

        vm.prank(CREATOR);
        uint256 flipOut = vault.burnCoin(burnShares);

        // No overflow / no revert reaching here, and the math is correct-magnitude.
        assertEq(flipOut, expectedCoinOut, "DGVF pro-rata flipOut matches reserve * shares / supply");

        // The payout was minted to CREATOR from the flooded allowance (vault balance was 0, so the
        // whole flipOut is drawn via vaultMintTo, which debits the allowance and credits circulating).
        assertEq(
            coin.balanceOf(CREATOR),
            creatorBalBefore + flipOut,
            "CREATOR received the pro-rata FLIP payout"
        );
        assertEq(
            coin.vaultMintAllowance(),
            vaultAllowanceBefore - flipOut,
            "allowance debited by exactly the minted payout"
        );

        // The claim drew the whole payout from the flooded allowance (vault FLIP balance was 0),
        // so circulating totalSupply increased by exactly flipOut (vaultMintTo moves
        // allowance → circulating). supplyIncUncirculated is conserved across the claim.
        assertEq(
            coin.supplyIncUncirculated(),
            reserve,
            "supplyIncUncirculated conserved across the DGVF claim (allowance to circulating)"
        );
    }
}
