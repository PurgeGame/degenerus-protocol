// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ChainCallTally, ChainStallProbe} from "../helpers/ChainCallJudge.sol";
import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {PoolFlowHandler} from "../handlers/PoolFlowHandler.sol";
import {GameSlots} from "../../helpers/GameSlots.sol";
import {RunFloors, RunTally} from "../helpers/RunFloors.sol";

/// @title PoolConservation — conservation invariant over the four prize pools.
///
/// @notice Two properties, driven by PoolFlowHandler over the [invariant] profile (runs=256 depth=128):
///
///         (1) invariant_totalPoolsFullyBacked — the backing bound over the full summed obligation:
///               currentPrizePool + nextPrizePool + futurePrizePool + claimablePool
///                 <= address(game).balance + stETH.
///
///         (2) invariant_noUnbackedCreditMinted — conservation: the summed obligation never exceeds the ETH
///             that entered the contract:
///               sum(4 pools) <= startingBacking + ghost_realInflow
///             where startingBacking is the setUp-time balance+stETH and ghost_realInflow is the cumulative
///             msg.value across successful buys. An internal transfer (future->next->current, the time-based
///             future-take skim, the jackpot settlement that credits claimable) only reshapes the split across
///             the four pools, so it cannot push the sum above that bound. Claim payouts only shrink the
///             obligation, so the bound stays safe without subtracting them.
///
/// @dev All pool movement in the campaign goes through real entrypoints (the handler never vm.stores a pool).
///      Only the falsifiability test seeds a pool, and it restores the slot.
contract PoolConservation is DeployProtocol, RunTally {
    PoolFlowHandler public handler;

    // The setUp-time backing (ETH + stETH) captured before any handler action; the left term of the
    // conservation bound.
    uint256 public startingBacking;

    // Slot 2 holds prizePoolsPacked = [future:128 | next:128] (forge inspect, authoritative).
    // Used ONLY by the focused falsifiability test to inject unbacked credit into futurePrizePool.
    uint256 private constant PRIZE_POOLS_PACKED_SLOT = GameSlots.PRIZE_POOLS_PACKED;

    function setUp() public virtual {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 100e18);

        // Captured before any action, so ghost_realInflow accounts for every wei that enters via a buy.
        startingBacking = address(game).balance + mockStETH.balanceOf(address(game));

        handler = new PoolFlowHandler(game, mockVRF, 5);
        targetContract(address(handler));
    }

    // =========================================================================
    // INVARIANT 1: sum(4 pools) <= ETH + stETH  (the FULL backing bound)
    // =========================================================================

    /// @notice The summed four-pool obligation is always fully backed by the ETH+stETH the contract holds.
    function invariant_totalPoolsFullyBacked() public view {
        handler.judgeCheck("PoolConservation");
        assertLe(
            _sumFourPools(),
            address(game).balance + mockStETH.balanceOf(address(game)),
            "POOL-CONSERVATION: summed pool obligation exceeds ETH+stETH backing (unbacked credit)"
        );
    }

    // =========================================================================
    // INVARIANT 2: sum(4 pools) <= startingBacking + realInflow  (CONSERVATION)
    // =========================================================================

    /// @notice The summed four-pool obligation never exceeds the ETH that entered the contract
    ///         (startingBacking + the cumulative buy msg.value). A transfer that inflated a pool with no
    ///         matching inflow would break this.
    function invariant_noUnbackedCreditMinted() public view {
        assertLe(
            _sumFourPools(),
            startingBacking + handler.ghost_realInflow(),
            "POOL-CONSERVATION: summed pool obligation exceeds startingBacking + real ETH inflow (unbacked credit minted by an internal transfer)"
        );
    }

    // =========================================================================
    // NON-VACUITY: pool-to-pool transfers actually ran during the campaign
    // =========================================================================

    /// @notice The conservation property is only meaningful if mineFlip ran the consolidation/skim/jackpot
    ///         transfer machinery and buys brought value in. Every floor here is judged over the campaign,
    ///         not per run.
    function afterInvariant() public {
        ChainCallTally.tally("PoolConservation", handler);
        ChainStallProbe.check("PoolConservation", address(game), mockVRF);
        RunFloors.check("advances", handler.ghost_advances() >= 4, "NON-VACUITY: mineFlip made (almost) no progress");
        RunFloors.check("buys", handler.success_buy() >= 10, "NON-VACUITY: buys (almost) never succeeded");
        // driveLevelUp makes level transitions (next->current consolidation, level jackpots) part of the
        // campaign; transitions and paying claims are accumulated over the process (unique PC_ prefix).
        uint256 runs = _acc("PC_RUNS", 1);
        uint256 levelUps = _acc("PC_levelUps", handler.ghost_levelUps());
        uint256 claims = _acc("PC_claims", handler.success_claim());
        if (runs < 16) return;
        assertGt(levelUps, 0, "NON-VACUITY: no level transition ever ran");
        if (runs < 48) return;
        assertGt(claims, 0, "NON-VACUITY: no claim ever paid out");
    }

    // =========================================================================
    // NON-VACUITY (focused): driving advance directly runs real pool transfers
    // =========================================================================

    /// @notice Drive the handler's advance action directly (deterministic seeds spanning the actor pool) and
    ///         assert ghost_advances > 0, so the pool transfers run at the fixture level independent of the
    ///         fuzzer's sequencing. Both conservation bounds must hold afterwards.
    function test_poolTransfersExercised_nonVacuous() public {
        // Seed some real inflow first so the pools have value to consolidate, then advance across the actors.
        for (uint256 a; a < handler.actorCount(); a++) {
            handler.buy(a, 1000, 0);
        }
        for (uint256 a; a < handler.actorCount(); a++) {
            handler.advance(a, a + 1);
        }

        assertGt(
            handler.ghost_advances(),
            0,
            "fixture: mineFlip ran > 0 times (real consolidation/skim/jackpot transfers occurred)"
        );

        // Value was reshaped across the four pools, never minted.
        invariant_totalPoolsFullyBacked();
        invariant_noUnbackedCreditMinted();
    }

    // =========================================================================
    // FALSIFIABILITY: a pool inflated with NO inflow breaks both conservation bounds
    // =========================================================================

    /// @notice The bug shape the invariants catch: an internal transfer (consolidation/skim/jackpot) that
    ///         inflates a pool with no matching ETH inflow. An increment is vm.stored into futurePrizePool
    ///         (slot 2 future half, bits 128-255) with no ETH dealt and no inflow recorded; both invariants
    ///         must then fail, and pass again once the slot is restored.
    function test_invariantIsFalsifiable_unbackedCreditMint() public {
        // Both pass before the break, including the handler's judgeCheck, so the reverts below come from
        // the bounds.
        invariant_totalPoolsFullyBacked();
        invariant_noUnbackedCreditMinted();

        // Capture the real prizePoolsPacked slot.
        uint256 before = uint256(vm.load(address(game), bytes32(PRIZE_POOLS_PACKED_SLOT)));
        uint256 nextLow = before & ((uint256(1) << 128) - 1);
        uint256 futureHigh = (before >> 128) & ((uint256(1) << 128) - 1);

        // Inflate futurePrizePool by more than all backing and inflow.
        uint256 injected = startingBacking + handler.ghost_realInflow() + 1_000 ether;
        uint256 broken = ((futureHigh + injected) << 128) | nextLow;
        vm.store(address(game), bytes32(PRIZE_POOLS_PACKED_SLOT), bytes32(broken));

        assertEq(game.futurePrizePoolView(), futureHigh + injected, "the seeded futurePrizePool inflation is in effect");
        vm.expectRevert();
        this.invariant_totalPoolsFullyBacked();
        vm.expectRevert();
        this.invariant_noUnbackedCreditMinted();

        // Restore: both pass again.
        vm.store(address(game), bytes32(PRIZE_POOLS_PACKED_SLOT), bytes32(before));
        invariant_totalPoolsFullyBacked();
        invariant_noUnbackedCreditMinted();
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    function _sumFourPools() internal view returns (uint256) {
        return
            game.currentPrizePoolView() +
            game.nextPrizePoolView() +
            game.futurePrizePoolView() +
            game.claimablePoolView();
    }
}
