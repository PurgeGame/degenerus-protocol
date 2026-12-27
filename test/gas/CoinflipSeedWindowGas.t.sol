// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenesisDeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title CoinflipSeedWindowGas — cost of the VAULT / sDGNRS seed program
/// @notice Every measured call is the first protocol call of its test, so it starts on a cold
///         EIP-2929 access list with setUp's writes committed. Figures are logged; the ceilings
///         pin the walks reading the seed instead of a lane.
///         The outer self-call keeps the measured protocol call nested under --isolate, so
///         lastCallGas reports execution gas without adding transaction intrinsic gas.
contract CoinflipSeedWindowGas is DegenesisDeployProtocol {
    address internal constant GAME = ContractAddresses.GAME;
    address internal constant VAULT = ContractAddresses.VAULT;

    uint256 internal constant VAULT_WALK_GAS_CEIL = 180_000;
    // Retained tagged pages add a lookup check even when only the virtual seed pays.
    // Day 21 is the final seeded day, which arms sDGNRS's unlimited auto-rebuy: the retained
    // take-profit sentinel (autoRebuyStop = 1) is a one-time zero-to-nonzero write of its second
    // state word. No lane or stake word is cleared.
    uint256 internal constant SEEDED_DAY_RESOLVE_GAS_CEIL = 67_000;

    function setUp() public {
        _deployProtocol();
        // Days 2..21 carry the seed; resolve 2..20 so day 21 is left to measure and the vault's
        // cursor still sits at 0.
        for (uint24 d = 2; d < 21; ++d) {
            _resolve(d, d % 3 != 0);
        }
    }

    function _resolve(uint24 d, bool win) internal {
        _warpPastReset(d, 1);
        uint256 word = uint256(keccak256(abi.encodePacked("seed_window_gas", d)));
        word = win ? word | 1 : word & ~uint256(1);
        vm.prank(GAME);
        coinflip.processCoinflipPayouts(0, word, d);
    }

    function measureSeedCall(address caller, bytes calldata data) external returns (uint256 used) {
        require(msg.sender == address(this));
        vm.prank(caller);
        (bool ok, bytes memory result) = address(coinflip).call(data);
        used = vm.lastCallGas().gasTotalUsed;
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
    }

    /// @dev The vault's first claim: the walk crosses the 19 resolved deploy-window days.
    function test_VaultClaimAcrossSeededWindowCold() public {
        uint256 used = this.measureSeedCall(VAULT,
            abi.encodeCall(coinflip.claimCoinflips, (0, type(uint256).max)));
        emit log_named_uint("vault_claim_19_seeded_days_cold_gas", used);
        assertLt(used, VAULT_WALK_GAS_CEIL, "seeded days add no lane clear to the vault walk");
    }

    /// @dev A seeded day's resolution, which walks sDGNRS across that day.
    function test_SeededDayResolutionCold() public {
        _warpPastReset(21, 1);
        uint256 used = this.measureSeedCall(GAME, abi.encodeCall(coinflip.processCoinflipPayouts,
            (0, uint256(keccak256("seed_window_gas_day21")) | 1, 21)));
        emit log_named_uint("seeded_day_resolution_cold_gas", used);
        assertLt(used, SEEDED_DAY_RESOLVE_GAS_CEIL, "sDGNRS's seeded day costs no lane clear");
    }
}
