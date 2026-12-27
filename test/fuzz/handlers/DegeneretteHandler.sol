// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {ChainCallJudge} from "../helpers/ChainCallJudge.sol";
import {RecyclingState} from "../../helpers/RecyclingState.sol";

import "forge-std/Test.sol";
import {DegenerusGame} from "../../../contracts/DegenerusGame.sol";
import {MockVRFCoordinator} from "../../../contracts/mocks/MockVRFCoordinator.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";

/// @title DegeneretteHandler -- Handler for Degenerette slot machine betting in invariant tests
/// @notice Wraps betDegenerette and resolveBets with bounded inputs, multi-actor support,
///         and ghost variable tracking for ETH accounting invariants.
/// @dev Targets the NEVER-FUZZED Degenerette bet accounting: wager in = payout + burn.
///      Tracks ETH flows to verify no ETH is created or destroyed during bet lifecycle.
contract DegeneretteHandler is Test, ChainCallJudge {
    DegenerusGame public game;
    MockVRFCoordinator public vrf;

    // --- Ghost variables ---
    uint256 public ghost_totalEthWagered;
    uint256 public ghost_totalEthPayout;
    uint256 public ghost_betsPlaced;
    uint256 public ghost_betsResolved;

    // Track per-actor bets for resolution: a bet is (RNG index, id within that index's queue).
    struct PlacedBet {
        uint48 index;
        uint64 betId;
    }
    mapping(address => PlacedBet[]) internal actorBets;
    /// @dev Last known queue length per index. Placement appends and an index with its word
    ///      unset has no resolved bets, so the new length is found by probing upward.
    mapping(uint48 => uint64) internal knownQueueLen;

    // --- Actor management ---
    address[] public actors;
    address internal currentActor;

    modifier useActor(uint256 seed) {
        currentActor = actors[bound(seed, 0, actors.length - 1)];
        _;
    }

    constructor(DegenerusGame game_, MockVRFCoordinator vrf_, uint256 numActors) {
        game = game_;
        vrf = vrf_;
        for (uint256 i = 0; i < numActors; i++) {
            address actor = address(uint160(0xC0000 + i));
            actors.push(actor);
            vm.deal(actor, 500 ether);
        }
    }

    /// @notice Place an ETH Degenerette bet with bounded inputs
    /// @param actorSeed Seed for actor selection
    /// @param amountPerSpin Raw bet amount, bounded to [0.005 ether, 1 ether]
    /// @param ticketCount Raw ticket count, bounded to [1, 10]
    /// @param symbol Raw hero symbol, bounded to [0, 23] (no Dice)
    function placeEthBet(
        uint256 actorSeed,
        uint128 amountPerSpin,
        uint8 ticketCount,
        uint8 symbol
    ) external useActor(actorSeed) {
        if (game.gameOver()) return;

        // Bound inputs
        amountPerSpin = uint128(bound(uint256(amountPerSpin), 0.005 ether, 1 ether) / 1 gwei * 1 gwei);
        ticketCount = uint8(bound(uint256(ticketCount), 1, 10));
        symbol = uint8(bound(uint256(symbol), 0, 23));

        uint256 totalBet = uint256(amountPerSpin) * uint256(ticketCount);
        if (totalBet > currentActor.balance) return;

        // Placement always joins the write buffer; its previous session is never rewritten.
        uint48 index = RecyclingState.writeBuffer(address(game));

        vm.prank(currentActor);
        try game.betDegenerette{value: totalBet}(0, 0, amountPerSpin, ticketCount, symbol) {
            ghost_totalEthWagered += totalBet;
            ghost_betsPlaced++;
            uint64 len = knownQueueLen[index];
            while (game.degeneretteBetInfo(index, len + 1) != 0) ++len;
            knownQueueLen[index] = len;
            actorBets[currentActor].push(PlacedBet(index, len));
        } catch {}
    }

    /// @notice Resolve pending Degenerette bets for an actor
    /// @param actorSeed Seed for actor selection
    function resolveBets(uint256 actorSeed) external useActor(actorSeed) {
        uint256 count = actorBets[currentActor].length;
        if (count == 0) return;

        // Try to resolve the newest unresolved bet
        PlacedBet memory bet = actorBets[currentActor][count - 1];
        // Another actor's global sweep may already have resolved this entry.
        if (game.degeneretteBetInfo(bet.index, bet.betId) == 0) {
            actorBets[currentActor].pop();
            return;
        }

        // The fixture below stands in for a mid-day word on an idle engine. While a daily window is open
        // (rngLocked) it would clear the request-active bit of the live daily request and leave the lock set,
        // a state the engine never reaches (the miner selects the daily apply, which refuses it with E()).
        // So an open window is first closed through the engine: answer the request, crank.
        for (uint256 i; i < 8 && game.rngLocked(); ++i) {
            uint256 inFlight = vrf.lastRequestId();
            if (inFlight != 0) {
                (, , bool answered) = vrf.pendingRequests(inFlight);
                if (!answered) {
                    try vrf.fulfillRandomWords(inFlight, uint256(keccak256(abi.encode("degenerette-resolve", inFlight))) | 2) {} catch {}
                }
            }
            vm.prank(currentActor);
            _mine(address(game), 0, OK_IDLE_WAIT, 3);
        }
        if (game.rngLocked()) return;

        // Fill the bet's lootbox word so the sweep can resolve it.
        _fillLootboxWordForResolve(bet.index);

        uint256 claimableBefore = game.claimableWinningsOf(currentActor);

        // Bets resolve only as the engine's Degenerette read consumer of the published word
        // (mineFlip).
        vm.prank(currentActor);
        (bool mrOk,) = _mine(address(game), 0, OK_IDLE_WAIT, 1);
        if (mrOk) {
            uint256 claimableAfter = game.claimableWinningsOf(currentActor);
            if (claimableAfter > claimableBefore) {
                ghost_totalEthPayout += (claimableAfter - claimableBefore);
            }
            // A successful mineFlip call may do no work or stop before this bet.
            // Count an observed nonzero -> zero transition, not merely a call.
            if (game.degeneretteBetInfo(bet.index, bet.betId) == 0) {
                ghost_betsResolved++;
                actorBets[currentActor].pop();
            }
        }
    }

    /// @notice Fulfill VRF to enable bet resolution
    /// @param randomWord Random word for VRF fulfillment
    function fulfillVrf(uint256 randomWord) external {
        uint256 reqId = vrf.lastRequestId();
        if (reqId == 0) return;

        (, , bool fulfilled) = vrf.pendingRequests(reqId);
        if (fulfilled) return;

        try vrf.fulfillRandomWords(reqId, randomWord) {} catch {}
    }

    /// @notice Purchase tickets to set up lootbox RNG index
    /// @param actorSeed Seed for actor selection
    function purchaseTickets(uint256 actorSeed) external useActor(actorSeed) {
        if (game.gameOver()) return;

        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        uint256 cost = priceWei; // 1 full ticket
        if (cost == 0 || cost > currentActor.balance) return;

        vm.prank(currentActor);
        try game.purchaseOrderFor{value: cost}(
            0,
            400, // 1 full ticket
            0,
            bytes32(0),
            MintPaymentKind.DirectEth, false
        ) {
            ghost_totalEthWagered += cost;
        } catch {}
    }

    // --- Internal helpers ---

    /// @dev Make a placed bet resolvable: the sweep reverts (RngNotReady on placement, or simply
    ///      never reaching the index) unless _lootboxWord(index) is non-zero. Fill the
    ///      bet's index word with a deterministic non-zero entropy so the sweep executes its
    ///      live payout + claimable-credit path (exercising the post-resolve solvency leg too).
    function _fillLootboxWordForResolve(uint48 index) private {
        if (uint256(bytes32(RecyclingState.word(address(game), uint48(index)))) == 0) {
            // seedWord latches the queue counts as the seal does: the bet/box write counts become
            // the read lengths, the new write buffer counts from zero and both cursors restart.
            RecyclingState.seedWord(address(game), uint48(index), bytes32(uint256(keccak256(abi.encodePacked("degenerette_resolve_word", index))) | 1));
            knownQueueLen[index ^ 1] = 0;
            // The day itself is sealed (dailyIdx = today, tickets drained), as after a mid-day
            // request: the delivered cohort's read consumers are the engine's only work.
            uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
            slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
            vm.store(address(game), bytes32(0), bytes32(slot0));
        }
    }
}
