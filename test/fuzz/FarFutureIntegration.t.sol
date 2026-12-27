// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @title FFKeyComputer -- Exposes internal key computation helpers for test inspection
/// @notice Inherits DegenerusGameStorage solely to access _tqFarFutureKey as public pure.
contract FFKeyComputer is DegenerusGameStorage {
    /// @notice Compute the far-future key for a level.
    function tqFarFutureKey(uint24 lvl) external pure returns (uint24) {
        return _tqFarFutureKey(lvl);
    }
}

/// @title FarFutureIntegrationTest -- Multi-level lifecycle proving zero FF ticket stranding
/// @notice Deploys the full protocol via DeployProtocol, drives the game through
///         level transitions past level 8 (where genesis FF entries exist), and
///         verifies that `runTicketWork_g1150` (`_drainQueue`) drains FF
///         queues after the lastPurchaseDay latch.
///
///         Genesis deity initialisation (`initProtocolDeity`) queues 4 entries each for sDGNRS and
///         VAULT at levels 1-100. At that point (level=0), `_mintCeiling()` = level+1 = 1, so only level 1
///         is "near" (write key); levels 2-100 have targetLevel > _mintCeiling(), so they route to
///         FF key. This test proves those entries are processed (drained) when the game reaches
///         those levels. Unlike the near-window read side (which sweeps a live range every
///         advance), the far-future pool for level L+2 mints only once, one level at a time,
///         inside the sweep that follows level L's lastPurchaseDay latch — there is no
///         standalone "process levels L+2..L+5" sweep function; the far-future queue is
///         drained only through `runTicketWork_g1150`.
///
///         Key assertions:
///         1. Genesis queues 2 wallets in the FF key at levels 2+ (sDGNRS + VAULT)
///            (ticketQueue packs wallet IDs, not ticket counts; each wallet's entries are
///            tracked separately); level 1 itself is near, not FF.
///         2. Game advances past level 7 without reverting (proves FF processing works)
///         3. FF queues for processed levels drain to zero (addresses removed after processing)
///
/// @dev To fast-track level transitions, this test seeds the nextPrizePool via vm.store
///      to just below the BOOTSTRAP_PRIZE_POOL target (50 ETH). A small purchase then triggers
///      the level transition without burning gas on prize pool accumulation.
///      Storage layout: prizePoolsPacked at slot 2 = [future:128 | next:128].
contract FarFutureIntegrationTest is DeployProtocol {
    FFKeyComputer private ffComputer;
    address private buyer;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        // Deploy key computer for FF key calculation
        ffComputer = new FFKeyComputer();

        // Create and fund buyer
        buyer = makeAddr("integration_buyer");
        vm.deal(buyer, 10_000 ether);

        // Seed the game contract with ETH to back the prize pool we'll inject.
        // This ensures solvency: the game contract balance covers pool obligations.
        vm.deal(address(game), 500 ether);
    }

    /// @notice Main integration test: drive game through multiple levels, verify zero FF stranding
    function testMultiLevelAdvancementWithFFTickets() public {
        // --- Phase 1: Verify initial state ---
        assertEq(game.currentLvl(), 0, "Initial level should be 0");

        // Verify genesis queued FF entries at levels 6, 7, 8.
        // The queue packs wallet IDs: 2 wallets (sDGNRS and VAULT) at each level, so its length
        // is 2. Each wallet's entry count is tracked outside the queue.
        uint256 ffLen6 = _ffQueueLength(6);
        assertEq(ffLen6, 2, "Genesis should queue 2 FF wallets at level 6 (sDGNRS + VAULT)");

        uint256 ffLen7 = _ffQueueLength(7);
        assertEq(ffLen7, 2, "Genesis should queue 2 FF wallets at level 7 (sDGNRS + VAULT)");

        uint256 ffLen8 = _ffQueueLength(8);
        assertEq(ffLen8, 2, "Genesis should queue 2 FF wallets at level 8 (sDGNRS + VAULT)");

        // Verify level 1 is NOT in FF key (1 <= _mintCeiling()=1 at deploy, routes to write key).
        uint256 ffLen1 = _ffQueueLength(1);
        assertEq(ffLen1, 0, "Level 1 should NOT have FF entries (1 <= _mintCeiling()=1)");

        // --- Phase 2: Drive game through levels ---
        // Each level requires:
        //   1. nextPrizePool > _levelPrizePool(level) (prize pool target met)
        //   2. mineFlip daily cycles: ticket processing -> VRF -> daily jackpot -> if target met,
        //      transition to jackpot phase -> 1 or 3 jackpot days -> phase transition -> level++

        uint256 simTime = block.timestamp; // start at 86400 (deploy time)

        // The far-future pool for level L+2 drains only when level L itself latches
        // lastPurchaseDay (one level at a time, no ahead-of-time range sweep) — the drain
        // happens strictly before the L->L+1 transition. Draining level 8's pool needs
        // level 6's own latch, which has necessarily already fired once level reaches 7;
        // target level 9 for a full level of margin over that.
        for (uint256 day = 0; day < 500; day++) {
            if (game.currentLvl() >= 9) break;
            if (game.gameOver()) break;

            // Advance to next day
            simTime += 1 days + 1;
            vm.warp(simTime);

            // Seed next prize pool high enough to trigger transition.
            // prizePoolsPacked = [future:128] [next:128]
            // Set next to 49.9 ether (just below 50 ether BOOTSTRAP_PRIZE_POOL target)
            // Future stays at 0.
            // This only takes effect if the pool hasn't already been filled.
            _raiseNextPool(49.9 ether);

            // Buy tickets to push over the target and create actual ticket entries
            _tryBuyTickets(buyer, 4000, 10 ether);

            // Drive mineFlip + VRF fulfillment until nothing more to do today
            for (uint256 j = 0; j < 50; j++) {
                _fulfillVrfIfPending();

                (bool ok, ) = address(game).call(
                    abi.encodeWithSignature("mineRun(uint32)", uint32(0))
                );
                if (!ok) break; // NotTimeYet = done for this day
            }
        }

        // --- Phase 3: Assert game advanced past FF-containing levels ---
        uint256 finalLevel = game.currentLvl();
        emit log_named_uint("Final level reached", finalLevel);
        assertGe(finalLevel, 7, "Game should advance past level 6, whose latch drains the level-8 FF pool");

        // --- Phase 4: Verify FF queues for processed levels are drained ---
        // Levels 6, 7, 8's far-future pools each drain at the corresponding level-4/5/6
        // lastPurchaseDay latch, all of which have fired by the time level reaches 7.
        uint256 ffLen6After = _ffQueueLength(6);
        assertEq(ffLen6After, 0, "FF queue for level 6 should be drained to zero after processing");

        uint256 ffLen7After = _ffQueueLength(7);
        assertEq(ffLen7After, 0, "FF queue for level 7 should be drained to zero after processing");

        uint256 ffLen8After = _ffQueueLength(8);
        assertEq(ffLen8After, 0, "FF queue for level 8 should be drained to zero after processing");
    }

    // ==================== Internal Helpers ====================

    /// @notice Read the length of the FF queue for a given level from game contract storage
    /// @dev Authenticate the absolute level before reading its recycled physical root.
    function _ffQueueLength(uint24 lvl) internal view returns (uint256) {
        uint24 ffKey = ffComputer.tqFarFutureKey(lvl);
        return TQ.length(address(game), ffKey);
    }

    /// @notice Check for pending VRF request and fulfill it with a deterministic random word
    function _fulfillVrfIfPending() internal {
        OpenVrfRequest.answer(
            mockVRF, uint256(keccak256(abi.encode(block.timestamp, game.currentLvl(), mockVRF.lastRequestId())))
        );
    }
}
