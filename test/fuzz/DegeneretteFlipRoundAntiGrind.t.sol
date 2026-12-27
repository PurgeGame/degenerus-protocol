// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RecyclingState} from "../helpers/RecyclingState.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {FlipRoundLib} from "../../contracts/libraries/FlipRoundLib.sol";

/// @title DegeneretteFlipRoundAntiGrind — the 100-FLIP collapse is fixed at VRF fulfillment,
///        not at settle time, however many bets a sweep call happens to flush together.
///
/// @notice Bets queued at an index resolve only through the permissionless FIFO sweep
///         (`mineFlip`'s Degenerette stage), which drains the queue in order and groups however many
///         bets fit one call's gas allowance into a single `acc.flipMint` flush. That
///         grouping is the one real grind this design has to defend against:
///
///           If the 100-FLIP collapse ran on the SUMMED `acc.flipMint` at the flush, a caller
///           could pick a budget that groups bets against the ALREADY-COMMITTED VRF word so the
///           remainder rounds up most often — a free, repeatable edge worth up to ~100 FLIP per
///           bet, available to anyone, on bets they do not even own.
///
///         The defence is that the collapse runs PER BET on a `betId`-keyed word
///         (`EntropyLib.hash3(BET_ROUND, rngWord, betId)`), so the outcome of every bet is
///         determined the moment the VRF word lands and how many bets one call's budget happens
///         to flush together is a pure no-op on value.
///
/// @notice This file proves that BEHAVIOURALLY, not structurally: the same queued bets, against
///         the same injected word, must mint the IDENTICAL total FLIP whether one full-budget
///         sweep drains the whole queue in a single flush or a sequence of minimal-budget sweeps
///         drains it across many smaller flushes. (The sweep is strictly FIFO and permissionless
///         over the whole queue, not a caller-chosen id list, so call size is the only remaining
///         degree of freedom over flush grouping.) The structural companion (the absence of any
///         `FlipRoundLib` reference at the flush) lives in
///         `test/stat/FlipHundredsInvariant.test.js` [04a]; this file is the one that fails if
///         the "simplify it later — just round once at the flush" refactor is ever made.
contract DegeneretteFlipRoundAntiGrind is DeployProtocol {
    // =========================================================================
    // Constants
    // =========================================================================

    /// @dev Degenerette bet currencies (DegeneretteModule).
    uint8 private constant CURRENCY_FLIP = 1;

    /// @dev Enough bets that a partition search would have real freedom, few enough that
    ///      the one-per-tx leg stays cheap.
    uint256 private constant BET_COUNT = 6;

    /// @dev Per-spin stake well above `MIN_BET_FLIP` (100 FLIP), so a winning bet's payout
    ///      clears `FLIP_ROUND_THRESHOLD` and the collapse actually engages. A stake at the
    ///      minimum would sit under the threshold and only be floored, making the test vacuous.
    uint128 private constant FLIP_PER_SPIN = 5_000;
    uint8 private constant SPINS = 3;
    /// @dev Numeric RNG domain of the FLIP survival flip (RngTags BET_SURVIVAL): hash(tag, rngWord, betId).
    uint256 private constant BET_SURVIVAL_TAG = 12;

    address private player;
    address private keeper;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        player = makeAddr("flip_round_grind_player");
        _giveWalletId(player);
        keeper = makeAddr("flip_round_grind_keeper");

        // Bets go into write buffer 1.
        RecyclingState.seedWriteBuffer(address(game), 1);
    }

    // =========================================================================
    // The anti-grind property
    // =========================================================================

    /// @notice One full-budget sweep and a sequence of minimal-budget sweeps over the same
    ///         queued bets must mint the same total FLIP. Any collapse applied to a per-call
    ///         flush aggregate instead of the per-bet word would break this, because the
    ///         remainder being rounded would differ between a one-call flush and a many-call one.
    function testSweepCallGroupingCannotMoveTheFlipTotal() public {
        uint48 index = 1;
        uint256 word = uint256(keccak256("flip-round-anti-grind"));
        // Spin 0 must pay and the first bet must win its survival flip, so FLIP mints.
        while (
            !Ref.spin0Pays(word)
                || uint256(keccak256(abi.encode(BET_SURVIVAL_TAG, word, uint256(1)))) & 1 == 0
        ) ++word;

        _placeWinningFlipBets(word);
        _landSealedDayWord(index, word);

        // Leg A — the whole queue drained by one full-budget sweep call.
        uint256 snap = vm.snapshotState();
        uint256 batchTotal = _sweepAndMeasure(type(uint256).max);
        vm.revertToState(snap);

        // Leg B — the same queue drained by a sequence of minimal-budget sweep calls. If the
        // collapse keyed on the per-call flush instead of the bet, this leg would round however
        // many separate remainders the call grouping happens to produce instead of one summed
        // remainder, and the totals would diverge.
        uint256 incrementalTotal;
        uint256 calls;
        while (!game.boxIndexComplete(index)) {
            // Each call gets the smallest gas allowance that resolves any bet, so each flush
            // groups exactly one bet.
            uint256 minted = _sweepAndMeasure(0);
            if (minted != 0) {
                // Every surviving payout here clears the threshold, so any per-call flush,
                // whether it grouped one bet or several, must land on a whole 100-FLIP multiple.
                assertEq(
                    minted % FlipRoundLib.FLIP_ROUND_UNIT,
                    0,
                    "a sweep-call FLIP mint is not a whole 100-FLIP multiple"
                );
            }
            incrementalTotal += minted;
            ++calls;
            require(calls < 20, "sweep stalled");
        }

        // Non-vacuity: the survival flip must have left something to round, and the
        // minimal-budget leg must actually have taken more than one call, or "call grouping
        // cannot move the total" is trivially true.
        assertGt(batchTotal, 0, "no FLIP was minted - the fixture pays nothing");
        assertGt(calls, 1, "the minimal-budget sweep never actually split across calls");

        assertEq(
            batchTotal,
            incrementalTotal,
            "settling across many minimal-budget sweeps paid a different total than one full sweep: the collapse is keyed on the CALL GROUPING, not the bet"
        );
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    /// @dev Place `BET_COUNT` FLIP bets that all self-match on spin 0 (so they win and have a
    ///      payout to round), funded up front.
    function _placeWinningFlipBets(uint256 word) internal {
        _mintFlipAsGame(
            player,
            uint256(FLIP_PER_SPIN) * SPINS * BET_COUNT + 1
        );
        uint32 ticket = Ref.house(word, 0);

        for (uint256 i; i < BET_COUNT; i++) {
            _placeBet(CURRENCY_FLIP, FLIP_PER_SPIN, SPINS, ticket);
        }
    }

    /// @dev Sweep index 1 with `budget` from the keeper and return the FLIP minted to `player`.
    ///      Resolution is permissionless and only ever credits the bet owner, so the keeper
    ///      needs no approval.
    ///      Bets resolve only as the engine's Degenerette read consumer (mineFlip). `budget` is
    ///      max for one unbounded call, or 0 for the smallest allowance that resolves any bet.
    function _sweepAndMeasure(uint256 budget) internal returns (uint256 minted) {
        uint256 before = coin.balanceOf(player);
        uint256 allowance = budget == type(uint256).max ? 0 : DQ.oneBetAllowance(vm, address(game), keeper);
        vm.prank(keeper);
        if (allowance == 0) game.mineRun(0);
        else game.mineRun{gas: allowance}(0);
        minted = coin.balanceOf(player) - before;
    }

    /// @dev Place a Degenerette bet for `player`.
    function _placeBet(
        uint8 currency,
        uint128 perTicket,
        uint8 spins,
        uint32 ticket
    ) internal {
        vm.prank(player);
        game.betDegenerette(0, currency, perTicket, spins, uint8(ticket & 7));
    }
}
