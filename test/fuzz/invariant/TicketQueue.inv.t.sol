// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ChainCallTally, ChainStallProbe} from "../helpers/ChainCallJudge.sol";
import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {VRFHandler} from "../helpers/VRFHandler.sol";
import {TicketTrackingHandler} from "../handlers/TicketTrackingHandler.sol";
import {RunFloors, RunTally} from "../helpers/RunFloors.sol";

/// @title TicketQueueInvariant -- Proves ticket queue ordering holds
/// @notice _queueEntries appends a wallet to a level's queue only when it holds no entry there yet.
///         Every queued position must name a valid wallet, and each actor's address-facing view must
///         match the position records.
contract TicketQueueInvariant is DeployProtocol, RunTally {
    TicketTrackingHandler public ticketHandler;
    VRFHandler public vrfHandler;
    /// @dev Handler counts once setUp has primed the opening round.
    uint256 private openingAdvances;
    uint256 private openingVrf;

    function setUp() public virtual {
        _deployProtocol();
        _openGame();

        ticketHandler = new TicketTrackingHandler(game, 10);
        vrfHandler = new VRFHandler(mockVRF, game);
        _primeTrackedRound();

        targetContract(address(ticketHandler));
        targetContract(address(vrfHandler));
    }

    /// @dev Takes a fresh deployment to the game the campaign starts on; a variant suite overrides it.
    function _openGame() internal virtual {
        vm.warp(block.timestamp + 1 days);
    }

    /// Seed real handler-observed progress before random thirty-day warps can end the game.
    /// Leave the delivered round open so the campaign checks its queue consumption too.
    function _primeTrackedRound() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 prior = mockVRF.lastRequestId();
        for (uint256 i; i < 250 && mockVRF.lastRequestId() == prior; ++i) ticketHandler.advance(0);
        assertGt(mockVRF.lastRequestId(), prior, "fixture: one tracked fresh request");
        vrfHandler.fulfillVrf(uint256(keccak256("ticket-queue-opening")));
        assertGt(ticketHandler.ghost_advances(), 0, "fixture: handler drove the request");
        assertGt(vrfHandler.ghost_vrfFulfillments(), 0, "fixture: handler fulfilled its word");
        for (uint256 lvl; lvl <= uint256(game.currentLvl()) + 5; ++lvl) ticketHandler.verifyConsistency(lvl);
        openingAdvances = ticketHandler.ghost_advances();
        openingVrf = vrfHandler.ghost_vrfFulfillments();
    }

    /// @notice No consistency violations in ticket tracking
    /// @dev verifyConsistency asserts (and so reverts on a violation) the three cohort queues against the raw
    ///      position records and every actor's address-facing view, at every level up to level + 5.
    function invariant_noConsistencyViolations() public view {
        ticketHandler.judgeCheck("TicketQueue");
        for (uint256 lvl; lvl <= uint256(game.currentLvl()) + 5; ++lvl) ticketHandler.verifyConsistency(lvl);
    }

    /// @notice Ticket owed view should return 0 for addresses that never purchased
    /// @dev Pick an address that was never used as an actor. Their ticketsOwed
    ///      at any level should be 0.
    function invariant_nonParticipantHasNoTickets() public view {
        // Address 0xDEAD was never registered as an actor
        address nonParticipant = address(0xDEAD);
        uint24 currentLevel = game.currentLvl();

        // Check current level and next level
        assertEq(
            game.entriesOwedView(currentLevel, nonParticipant),
            0,
            "TicketQueue: non-participant has tickets at current level"
        );
        assertEq(
            game.entriesOwedView(currentLevel + 1, nonParticipant),
            0,
            "TicketQueue: non-participant has tickets at next level"
        );
    }

    /// @dev Non-vacuity. The campaign itself, past the opening round, must drain the queue and feed it
    ///      words (RunFloors). Purchases can legitimately all fail in one run (an early daily-RNG lock;
    ///      127 of 771 default-profile runs had none), so purchases and queued entries are accumulated
    ///      over the process (unique TQ_ prefix) and must be non-zero once MIN_RUNS runs have completed.
    uint256 private constant MIN_RUNS = 16;

    function afterInvariant() public {
        ChainCallTally.tally("TicketQueue", ticketHandler);
        ChainStallProbe.check("TicketQueue", address(game), mockVRF);
        assertEq(vrfHandler.ghost_vrfCallbackFailures(), 0, "VRF callback reverted");
        RunFloors.check("advances", ticketHandler.ghost_advances() > openingAdvances, "vacuous: mineFlip never succeeded");
        RunFloors.check("vrf", vrfHandler.ghost_vrfFulfillments() > openingVrf, "vacuous: no VRF word was fulfilled");
        uint256 runs = _acc("TQ_RUNS", 1);
        uint256 purchases = _acc("TQ_purchases", ticketHandler.ghost_purchases());
        uint256 entries = _acc("TQ_entries", ticketHandler.ghost_totalEntries());
        if (runs < MIN_RUNS) return;
        assertGt(purchases, 0, "vacuous: no ticket purchase ever succeeded");
        assertGt(entries, 0, "vacuous: no purchase ever left queued entries");
    }

}
