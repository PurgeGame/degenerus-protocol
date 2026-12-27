// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import "forge-std/Test.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";

/// @title Arithmetic Property Symbolic Tests
/// @notice Halmos bounded model checks for key arithmetic invariants.
/// @dev Run with: halmos --contract ArithmeticSymbolicTest --solver-timeout-assertion 60
contract ArithmeticSymbolicTest is Test {
    // =========================================================================
    // Property 1: PriceLookupLib.priceForLevel is weakly monotonic within cycle
    // =========================================================================

    /// @notice Price is always in valid set [0.01, 0.02, 0.04, 0.08, 0.12, 0.16, 0.24] ETH
    function check_price_in_valid_set(uint24 n) public pure {
        uint256 p = PriceLookupLib.priceForLevel(n);
        assert(
            p == 0.01 ether ||
            p == 0.02 ether ||
            p == 0.04 ether ||
            p == 0.08 ether ||
            p == 0.12 ether ||
            p == 0.16 ether ||
            p == 0.24 ether
        );
    }

    /// @notice For levels >= 100, price repeats every 100 levels
    function check_price_cyclic(uint24 n) public pure {
        if (n < 100 || n > type(uint24).max - 100) return;
        assert(PriceLookupLib.priceForLevel(n) == PriceLookupLib.priceForLevel(n + 100));
    }

    /// @notice Within a non-milestone segment of a cycle, price is weakly monotonic
    /// @dev For offsets 1-99 within any cycle (100+), price(a) <= price(b) when a < b
    function check_price_weakly_monotonic_in_cycle(uint24 cycle, uint24 a, uint24 b) public pure {
        if (cycle < 1 || cycle > 10000) return;
        if (a == 0 || b == 0 || a >= 100 || b >= 100 || a >= b) return;

        uint24 levelA = cycle * 100 + a;
        uint24 levelB = cycle * 100 + b;
        assert(PriceLookupLib.priceForLevel(levelB) >= PriceLookupLib.priceForLevel(levelA));
    }

    // =========================================================================
    // Property 2: Cost calculation conservation
    // =========================================================================

    /// @notice Cost calculation does not overflow for max inputs
    /// @custom:halmos --solver cvc5-int
    function check_cost_no_overflow(uint24 level, uint256 entryQuantityScaled) public pure {
        if (entryQuantityScaled > 40000) return;
        _checkCostForProductionPrice(level, entryQuantityScaled);
    }

    function _checkCostForProductionPrice(uint24 level, uint256 entryQuantityScaled) private pure {
        uint256 priceWei = PriceLookupLib.priceForLevel(level);
        // Exhaust the production lookup's valid prices before the nonlinear division.
        // Every original level/quantity remains covered; an unexpected price fails.
        if (priceWei == 0.01 ether) _assertCostNoOverflow(0.01 ether, entryQuantityScaled);
        else if (priceWei == 0.02 ether) _assertCostNoOverflow(0.02 ether, entryQuantityScaled);
        else if (priceWei == 0.04 ether) _assertCostNoOverflow(0.04 ether, entryQuantityScaled);
        else if (priceWei == 0.08 ether) _assertCostNoOverflow(0.08 ether, entryQuantityScaled);
        else if (priceWei == 0.12 ether) _assertCostNoOverflow(0.12 ether, entryQuantityScaled);
        else if (priceWei == 0.16 ether) _assertCostNoOverflow(0.16 ether, entryQuantityScaled);
        else {
            assert(priceWei == 0.24 ether);
            _assertCostNoOverflow(0.24 ether, entryQuantityScaled);
        }
    }

    function _assertCostNoOverflow(uint256 priceWei, uint256 entryQuantityScaled) private pure {
        // priceWei max = 0.24 ether = 2.4e17
        // entryQuantityScaled max = 40000
        // product max = 2.4e17 * 40000 = 9.6e21, well under uint256 max
        uint256 product = priceWei * entryQuantityScaled;
        // Guard zero before division so the zero-quantity case reaches its assertions.
        assert(entryQuantityScaled == 0 || product / entryQuantityScaled == priceWei);
        uint256 cost = product / 400;
        assert(cost <= product);
        assert(cost <= priceWei * 100);
        if (entryQuantityScaled != 0) assert(cost > 0);
    }
}
