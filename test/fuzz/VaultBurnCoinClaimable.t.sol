// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title VaultBurnCoinClaimable — `burnCoin` must survive a vault that holds claimable coinflips
/// @notice Redeems DGVF while the vault holds a non-zero claimable coinflip balance.
///
/// @dev FLIP mints to the VAULT go to its mint allowance, never to `balanceOf[VAULT]`
///      (`FLIP._mint`), so the redemption cannot pay out of a FLIP balance.
///
///      State is seeded with `vm.store` against Coinflip's real layout — no contracts/*.sol
///      behaviour is mocked. `playerState` is mapping slot 2 (declaration order:
///      coinflipStakeRing=0, coinflipDayResultPacked=1, playerState=2) and `claimableStored` is
///      the low 128 bits of the struct's first slot.
contract VaultBurnCoinClaimableTest is DeployProtocol {
    /// @dev Coinflip.playerState mapping base slot.
    uint256 private constant PLAYERSTATE_SLOT = 2;

    /// @dev DGVF initial supply, minted to CREATOR in the DegenerusVaultShare constructor.
    uint256 private constant DGVF_INITIAL_SUPPLY = 1_000_000_000_000 * 1e18;

    /// @dev Claimable coinflip winnings seeded onto the VAULT for the redemption to draw against.
    uint128 private constant SEEDED_CLAIMABLE = 5_000 ether;

    function setUp() public {
        _deployProtocol();
    }

    /// @dev Seed `claimableStored` for `player` without disturbing the packed fields above it.
    function _seedClaimable(address player, uint128 amount) private {
        bytes32 base = keccak256(abi.encode(game.walletIdOf_g3120(player), PLAYERSTATE_SLOT));
        uint256 word = uint256(vm.load(address(coinflip), base));
        // claimableStored occupies bits 0-127; preserve lastClaim / autoRebuyStartDay / enabled above.
        word = (word & ~uint256(type(uint128).max)) | uint256(amount);
        vm.store(address(coinflip), base, bytes32(word));
    }

    /// @notice A redemption succeeds while the vault holds claimable coinflip winnings, the payout
    ///         reaches the caller, and the claimable leg is load-bearing in the valuation.
    function test_BurnCoinSucceedsWhenVaultHoldsClaimableCoinflips() public {
        _seedClaimable(ContractAddresses.VAULT, SEEDED_CLAIMABLE);
        assertEq(
            coinflip.previewClaimCoinflips(ContractAddresses.VAULT),
            SEEDED_CLAIMABLE,
            "seed precondition: the vault previews the seeded claimable balance"
        );

        uint256 allowanceBefore = coin.vaultMintAllowance();
        uint256 reserve = allowanceBefore + SEEDED_CLAIMABLE;

        // Burn 1% of the DGVF supply — a clean pro-rata claim that avoids the full-supply REFILL branch.
        uint256 burnShares = DGVF_INITIAL_SUPPLY / 100;
        uint256 expected = (reserve * burnShares) / DGVF_INITIAL_SUPPLY;
        uint256 allowanceOnly = (allowanceBefore * burnShares) / DGVF_INITIAL_SUPPLY;
        assertGt(expected, 0, "the pro-rata entitlement under test must be nonzero");

        uint256 creatorBefore = coin.balanceOf(ContractAddresses.CREATOR);

        vm.prank(ContractAddresses.CREATOR);
        uint256 flipOut = vault.burnCoin(burnShares);

        assertEq(flipOut, expected, "pro-rata payout values the claimable leg into the reserve");
        assertGt(
            flipOut,
            allowanceOnly,
            "the claimable leg is load-bearing: dropping it from the valuation would pay strictly less"
        );
        assertEq(
            coin.balanceOf(ContractAddresses.CREATOR),
            creatorBefore + flipOut,
            "the whole redemption reaches the caller"
        );
        assertEq(coin.balanceOf(ContractAddresses.VAULT), 0, "the vault holds no circulating FLIP");
    }
}
