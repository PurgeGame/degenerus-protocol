// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import "forge-std/Test.sol";

/// @title Lootbox split conservation
/// @notice Four-way BPS split with a remainder leg, fuzzed on the EVM.
contract NewPropertiesTest is Test {
    /// @notice Four-way lootbox split with remainder pattern conserves total exactly
    /// @dev Generic BPS remainder model. Exact integer proof (including overflow
    ///      bounds): scripts/check-split-arithmetic.py. Keep real-EVM fuzz coverage.
    function testFuzz_lootbox_four_split(
        uint256 total,
        uint16 futureBps,
        uint16 nextBps,
        uint16 vaultBps
    ) public {
        total = bound(total, 1, 1e30);
        futureBps = uint16(bound(futureBps, 0, 10000));
        nextBps = uint16(bound(nextBps, 0, 10000 - futureBps));
        vaultBps = uint16(bound(vaultBps, 0, 10000 - futureBps - nextBps));

        uint256 futureShare = (total * futureBps) / 10000;
        uint256 nextShare = (total * nextBps) / 10000;
        uint256 vaultShare = (total * vaultBps) / 10000;
        uint256 rewardShare = total - futureShare - nextShare - vaultShare;

        // Conservation: all four shares sum to total exactly
        assert(futureShare + nextShare + vaultShare + rewardShare == total);
        // Each share is bounded
        assert(futureShare <= total);
        assert(nextShare <= total);
        assert(vaultShare <= total);
        assert(rewardShare <= total);
    }
}
