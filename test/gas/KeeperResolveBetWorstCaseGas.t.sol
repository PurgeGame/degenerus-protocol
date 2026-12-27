// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {GameTimeLib} from "../../contracts/libraries/GameTimeLib.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {PessimalRaise} from "../helpers/PessimalRaise.sol";
import {ColdAccessPremium} from "../helpers/ColdAccessPremium.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title Keeper resolve gas stress cases at the per-currency spin caps.
/// @notice Searches 2,000 rounds for a high count of paying spins, then injects a
/// small pool so every paying spin takes the cap-conversion path. Assertions check
/// the actual generated-ticket score, cap count, settlement and the declared gas admission.
/// The candidate search supplies a reproducible stress case, not an exhaustive
/// upper bound over every possible ticket sequence. Each measured stage is also re-priced
/// under Glamsterdam without a state-gas reservoir from a cold-transaction Osaka frame
/// (ColdAccessPremium), and both are held to the same admission.
contract KeeperResolveBetWorstCaseGas is DeployProtocol {
    // -------------------------------------------------------------------------
    // Worst-case / measurement constants
    // -------------------------------------------------------------------------

    /// @dev Per-currency spin caps (`MAX_SPINS_ETH` / `MAX_SPINS_FLIP` in `GameDegeneretteBet`). The ETH cap (25) is the
    ///      structural spin-loop ceiling for the 25-spin worst case — 2.5x the 10-spin reference.
    uint8 internal constant MAX_SPINS_ETH = 25;
    uint8 internal constant MAX_SPINS_FLIP = 15;

    /// @dev The 10-spin reference: the per-1-spin-item marginal and the 25-spin absorption check
    ///      (under 2.5x) are both measured against it.
    uint8 internal constant LEGACY_WORST_SPINS = 10;

    uint48 private constant INDEX = 1; // default lootboxRngIndex seeded in setUp
    /// @dev Per-ticket bet amount: large enough that every winning spin's payout exceeds the
    ///      injected pool's 10% ETH-win cap, flipping the excess into the lootbox branch.
    uint128 private constant AMOUNT_PER_TICKET = 1 ether;
    /// @dev Small futurePrizePool injected so the 10%-of-pool ETH win cap is tiny (0.05 ETH); any
    ///      winning spin's payout (>= 0.45x of a 1-ETH bet) far exceeds it -> lootbox materialization.
    uint128 private constant SMALL_POOL_WEI = 0.5 ether;
    /// @dev Word-search budget (single combined pass in _findWorstCase). Maximizes the Variant-2
    ///      winning-spin count for the gas worst case. Bounded so the keccak/memory work in setUp stays
    ///      under the EVM memory limit (Solidity never frees per-iteration loop memory).
    uint256 private constant WORD_SEARCH_BUDGET = 2000;

    /// @dev PayoutCapped topic0 — emitted once per spin whose ETH share exceeds the 10% pool cap and
    ///      flips into the lootbox branch (`DegenerusGameDegeneretteModule._distributePayout`).
    bytes32 private constant PAYOUT_CAPPED_SIG =
        keccak256("PayoutCapped(uint32,uint256,uint256)");

    address private player;
    address private cranker;

    /// @dev The 10-spin reference (RNG word, ticket): the searched pair with the most paying spins
    ///      (score >= 3); pinned in setUp for determinism.
    uint256 private worstCaseWord;
    uint32 private worstCaseTicket;

    /// @dev The 25-spin (word, ticket) pair with the most paying spins found.
    uint256 private worstCaseWord25;
    uint32 private worstCaseTicket25;

    /// @dev One measured mineRun: its cold Osaka frame and the no-reservoir Glamsterdam re-pricing.
    struct Glam {
        uint256 osaka;
        uint256 exec;
        uint256 state;
        // Declared pessimal raise of the same records.
        PessimalRaise.Raise w;
    }

    /// @dev State snapshot from just before the last `_crankResolve`, for its later re-pricing.
    uint256 private lastCrankPre;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        player = makeAddr("resolve_worst_player");
        cranker = makeAddr("resolve_worst_cranker");
        vm.deal(player, 1_000_000 ether);
        vm.deal(cranker, 1_000_000 ether);
        vm.deal(address(game), 10_000_000 ether);

        // Select write buffer 1; its word is injected only after the bets are placed.
        RecyclingState.seedWriteBuffer(address(game), INDEX);

        // The sweep (mineFlip) is permissionless (any caller may settle any queued bet;
        // payouts always credit the bet's owner), so no operator-approval dance is needed for
        // the cranker/keeper to resolve `player`'s bets.

        // Pin the 10-spin reference.
        (worstCaseWord, worstCaseTicket) = _findWorstCase(LEGACY_WORST_SPINS);
        // Pin the 25-spin case with the most paying spins.
        (worstCaseWord25, worstCaseTicket25) = _findWorstCase(MAX_SPINS_ETH);
    }

    // =========================================================================
    // Test A — 10-spin worst case (the fit-check)
    // =========================================================================

    /// @notice A single sweep-resolved 10-spin ETH bet in which every paying spin flips into the
    ///         lootbox branch. Asserts ticketCount == 10, all 10 spins resolved and one cap flip per
    ///         paying spin, and that the stage stays inside its declared admission (at most 10M).
    function testWorstCaseResolveBet10SpinFitsBlockGasLimit() public {
        uint64 betId = _placeWorstCaseBet(player);
        // Inject a small pool so the 10% ETH-win cap flips every winning spin into the lootbox branch.
        _setFuturePool(SMALL_POOL_WEI);
        _injectLootboxRngWord(INDEX, worstCaseWord);

        // assert-is-worst-case precondition (1/2): the placed bet's ticketCount IS the 10-spin reference.
        assertEq(_betTicketCount(betId), LEGACY_WORST_SPINS, "legacy worst case: ticketCount == 10");
        _advanceActiveIndexPast(INDEX);

        uint64[] memory betIds = new uint64[](1);
        betIds[0] = betId;
        uint256 bound = _ethStageBound(LEGACY_WORST_SPINS, game.degeneretteBetInfo(INDEX, betId));

        // Measure the worst-case bet's resolve as its own engine stage (the mineFlip that resolves
        // it, minus the same call with the bet queue emptied).
        (uint256 gasUsed, uint256 stageGas) = _crankResolve();

        (uint256 spinResults, uint256 lootboxFlips) = _countResolveEffects(betIds);

        // assert-is-worst-case precondition (2/2): all 10 spins ran and EVERY WINNING spin drove the
        // lootbox materialization branch (one PayoutCapped per winning spin whose payout flipped into
        // the lootbox). Under Variant-2 a single fixed ticket cannot win (score >= 3) on all 10
        // independent result reels, so the harness maximizes the winning-spin count; we assert the loop ran fully
        // (10) and that the achieved cap-flip count equals the achieved winning-spin count (every
        // winning spin flips — the per-spin max branch) and is materially non-vacuous.
        assertEq(spinResults, LEGACY_WORST_SPINS, "all 10 spins resolved (packed into the one DegeneretteResolved event)");
        uint8 winningSpins10 = _countWinningSpins(worstCaseWord, worstCaseTicket, LEGACY_WORST_SPINS);
        assertEq(
            lootboxFlips,
            uint256(winningSpins10),
            "legacy worst case: every WINNING spin materialized a lootbox (one PayoutCapped each)"
        );
        assertGt(lootboxFlips, 0, "legacy worst case non-vacuity: >= 1 spin materialized the lootbox branch");

        // Non-vacuity: the bet was actually resolved (queue word zeroed), not silently skipped.
        assertEq(game.degeneretteBetInfo(INDEX, betId), 0, "non-vacuity: worst-case bet resolved (word zeroed)");

        // The headline assertion, per checkpoint: the worst case resolves inside the
        // admission the engine charges for it (the declared bound, itself far under 10M).
        assertLe(stageGas, bound, "10-spin resolve stays inside its declared admission");
        _assertGlamsterdam(lastCrankPre, bound, "10-spin resolve");
        assertLe(bound, 10_000_000, "the declared admission is one realistic chunk");

        emit log_named_uint("worst_case_resolve_bet_10spin_gas", stageGas);
        emit log_named_uint("worst_case_resolve_bet_10spin_mineflip_gas", gasUsed);
        emit log_named_uint("declared_10spin_admission", bound);
        emit log_named_uint("worst_case_resolve_bet_lootbox_materializations", lootboxFlips);
    }

    // =========================================================================
    // Test B — per-1-spin-item MARGINAL (the calibration target)
    // =========================================================================

    /// @notice Isolate the per-1-spin-item MARGINAL gas — the marginal cost of adding one
    ///         typical (1-spin) resolve item to the sweep (`mineFlip`'s Degenerette stage); this
    ///         is a pure gas-shape measurement. Measured by the loop-N-divide
    ///         micro-bench idiom: crank N independent 1-spin items in one batch and divide the
    ///         delta by N. Asserts the per-1-spin marginal is materially BELOW the 10-spin worst
    ///         case, confirming per-item gas scales with spin work, not a flat charge.
    function testPerOneSpinItemMarginalBelowWorstCase() public {
        uint256 nItems = 8;

        // Place N independent 1-spin bets for the same player (distinct betIds).
        uint64[] memory betIds = new uint64[](nItems);
        for (uint256 i; i < nItems; ++i) {
            betIds[i] = _placeOneSpinBet(player);
        }
        _setFuturePool(SMALL_POOL_WEI);
        _injectLootboxRngWord(INDEX, worstCaseWord);

        // Sanity: each placed item is a 1-spin bet (the typical case the marginal calibrates against).
        assertEq(_betTicketCount(betIds[0]), 1, "Test B item is a 1-spin bet (the typical case)");
        _advanceActiveIndexPast(INDEX);

        uint256 declared = GasBounds.DEGENERETTE_TAIL_GAS + GasBounds.ENGINE_BOUNDARY;
        for (uint256 i; i < nItems; ++i) declared += _betBound(0, 1, game.degeneretteBetInfo(INDEX, betIds[i]));

        // Bracket the whole N-item stage; divide by N for the per-1-spin-item marginal.
        (, uint256 totalGas) = _crankResolve();
        uint256 itemsPre = lastCrankPre;
        uint256 perItemMarginal = totalGas / nItems;

        // Non-vacuity: every item resolved (queue words zeroed), so the marginal is a real per-item cost.
        for (uint256 i; i < nItems; ++i) {
            assertEq(game.degeneretteBetInfo(INDEX, betIds[i]), 0, "non-vacuity: each 1-spin item resolved");
        }

        // Re-measure the 10-spin worst case in this test's own state for an apples-to-apples compare.
        uint256 worstCaseGas = _measureTenSpinWorstCase();

        // The per-1-spin marginal is materially below the 10-spin worst case (the per-spin peg under-reimburses
        // big wins): a 1-spin item drives at most ONE lootbox materialization vs the worst case's ten,
        // so the marginal must be a small fraction of the worst case.
        assertLt(
            perItemMarginal,
            worstCaseGas,
            "per-1-spin marginal is materially below the 10-spin worst case (per-spin peg under-reimburses)"
        );
        assertLe(totalGas, declared, "the N-item stage stays inside the admissions its bets were charged");
        emit log_named_uint("declared_n_item_admission", declared);

        // The calibration input, read from the test log.
        emit log_named_uint("per_1spin_item_resolve_marginal_gas", perItemMarginal);
        emit log_named_uint("per_1spin_item_resolve_batch_total_gas", totalGas);
        emit log_named_uint("worst_case_resolve_bet_10spin_gas", worstCaseGas);
        _assertGlamsterdam(itemsPre, declared, "8 one-spin items");
    }

    // =========================================================================
    // Test C — 25-spin ETH worst case (DERIVE-THEN-MEASURE)
    // =========================================================================

    /// @notice The ETH cap's stress case: one bet of MAX_SPINS_ETH = 25 spins, every paying spin
    ///         over the 10%-of-pool ETH cap. Settlement flushes once per bet (one claimable write,
    ///         one pool write, one box), not once per spin, so the cost stays under 2.5x the 10-spin
    ///         reference. Asserts ticketCount == 25, all 25 spins resolved and the stage inside its
    ///         declared admission (at most 10M).
    function testWorstCaseResolveBet25SpinFitsBlockGasLimit() public {
        // Take the 10-spin reference FIRST, from the same cold fixture Test A measures it in.
        // Measured after the 25-spin bet instead, the reference inherits whatever one-time
        // slot initialization that bet's placement performed — most visibly the all-time
        // record bootstrap, whose claim writes the bettor's day stake — and reads ~30%
        // cheaper than the cold 10-spin case it is supposed to stand for, tightening this
        // ratio against a numerator that never moved. Ordering it first makes the 25-spin
        // figure below a steady-state resolve rather than a cold-start one; Test A keeps the
        // cold reading, and both sit orders of magnitude under the block limit either way.
        uint256 legacyGas = _measureTenSpinWorstCase();

        // _measureTenSpinWorstCase leaves the active index moved past whatever fresh index it
        // used; the sweep only ever reaches an index once, so this 25-spin bet places at the
        // NEW current index and derives its own worst-case word/ticket for it (the setUp-pinned
        // worstCaseWord25/worstCaseTicket25 are entropy-specific to index 1 and would not be a
        // genuine worst case at a different index).
        uint48 idx = _currentActiveIndex();
        (uint256 word25, uint32 ticket25) = _findWorstCase(MAX_SPINS_ETH);
        uint64 betId = _placeWorstCaseBetN(player, MAX_SPINS_ETH, ticket25);
        // Small pool so the 10% ETH-win cap flips every winning spin into the lootbox branch.
        _setFuturePool(SMALL_POOL_WEI);
        _injectLootboxRngWord(idx, word25);
        _advanceActiveIndexPast(idx);

        // assert-is-worst-case (1/2): ticketCount IS the structural ETH cap (25).
        assertEq(DQ.spinCount(game.degeneretteBetInfo(idx, betId)), MAX_SPINS_ETH, "ticketCount == MAX_SPINS_ETH (25)");

        uint64[] memory betIds = new uint64[](1);
        betIds[0] = betId;
        uint256 bound = _ethStageBound(MAX_SPINS_ETH, game.degeneretteBetInfo(idx, betId));

        (, uint256 gasUsed) = _crankResolve();

        (uint256 spinResults, uint256 lootboxFlips) = _countResolveEffects(betIds);

        // assert-is-worst-case (2/2): the full 25-iteration spin loop ran (the structural gas driver),
        // and the WINNING spins all drove the cap-flip branch (each winning ETH spin's share exceeds
        // the 10% pool cap -> PayoutCapped). A single fixed ticket cannot win on all 25 independent
        // result tickets, so the worst case maximizes the winning+cap-flip count; we assert the loop
        // ran fully (25) and that the achieved cap-flip count equals the achieved winning-spin count
        // (every winning spin flips, the per-spin max branch) and is materially non-vacuous.
        assertEq(spinResults, MAX_SPINS_ETH, "all 25 spins resolved (full loop; packed into the one DegeneretteResolved event)");
        uint8 winningSpins = _countWinningSpins(word25, ticket25, MAX_SPINS_ETH);
        assertEq(
            lootboxFlips,
            uint256(winningSpins),
            "every WINNING spin flipped into the lootbox branch (one PayoutCapped each)"
        );
        assertGt(lootboxFlips, 0, "non-vacuity: at least one spin materialized the lootbox branch");

        // Non-vacuity: the bet was actually resolved (queue word zeroed), not silently skipped.
        assertEq(game.degeneretteBetInfo(idx, betId), 0, "non-vacuity: 25-spin worst-case bet resolved (word zeroed)");

        // Headline assertion, per checkpoint: the 25-spin worst case resolves inside the
        // admission the engine charges for it (the declared bound, itself far under 10M).
        assertLe(gasUsed, bound, "25-spin resolve stays inside its declared admission");
        _assertGlamsterdam(lastCrankPre, bound, "25-spin resolve");
        assertLe(bound, 10_000_000, "the declared admission is one realistic chunk");

        // Absorption: compare with the 10-spin reference measured above in this test's own state, and assert
        // the 25-spin cost is BELOW a naive 2.5x of it — demonstrating the single-flush write savings
        // absorb the 25-spin cap (the marginal per-spin work is roll-only, not write-per-spin).
        assertLt(
            gasUsed,
            (legacyGas * 5) / 2,
            "absorption: 25-spin cost < 2.5x the 10-spin worst case (single-flush savings)"
        );

        emit log_named_uint("worst_case_resolve_bet_25spin_gas", gasUsed);
        emit log_named_uint("legacy_10spin_worst_case_gas", legacyGas);
        emit log_named_uint("worst_case_resolve_bet_25spin_lootbox_materializations", lootboxFlips);
        emit log_named_uint("declared_25spin_admission", bound);
    }

    // =========================================================================
    // Sweep-path variants — the SAME worst-case bet shapes, resolved at a fresh, untouched
    // index using the setUp-pinned word/ticket directly (Tests A-C above derive their own
    // per-index word/ticket instead, since some reuse the sweep more than once per test).
    // =========================================================================

    /// @notice The 25-spin ETH case on the setUp-pinned word and ticket, resolved by `mineFlip`
    ///         once the index's word lands and the active lootbox index moves past it (the sweep's
    ///         own trigger condition — see DegeneretteSweep.t.sol `_landWord`).
    function testWorstCaseResolveBet25SpinViaSweepFitsBlockGasLimit() public {
        uint64 betId = _placeWorstCaseBetN(player, MAX_SPINS_ETH, worstCaseTicket25);
        _setFuturePool(SMALL_POOL_WEI);
        _injectLootboxRngWord(INDEX, worstCaseWord25);
        _advanceActiveIndexPast(INDEX);

        assertEq(_betTicketCount(betId), MAX_SPINS_ETH, "sweep: ticketCount == MAX_SPINS_ETH (25)");
        uint256 bound = _ethStageBound(MAX_SPINS_ETH, game.degeneretteBetInfo(INDEX, betId));

        (uint256 callGas, uint256 gasUsed) = _crankResolve();

        uint64[] memory betIds = new uint64[](1);
        betIds[0] = betId;
        (uint256 spinResults, uint256 lootboxFlips) = _countResolveEffects(betIds);
        assertEq(spinResults, MAX_SPINS_ETH, "sweep: all 25 spins resolved");
        uint8 winningSpins = _countWinningSpins(worstCaseWord25, worstCaseTicket25, MAX_SPINS_ETH);
        assertEq(
            lootboxFlips,
            uint256(winningSpins),
            "sweep: every WINNING spin flipped into the lootbox branch"
        );
        assertGt(lootboxFlips, 0, "sweep non-vacuity: at least one spin materialized the lootbox branch");

        assertEq(game.degeneretteBetInfo(INDEX, betId), 0, "non-vacuity: bet resolved via the sweep");

        assertLe(gasUsed, bound, "sweep: 25-spin resolve stays inside its declared admission");
        _assertGlamsterdam(lastCrankPre, bound, "sweep: 25-spin resolve");
        assertLe(bound, 10_000_000, "the declared admission is one realistic chunk");

        emit log_named_uint("worst_case_resolve_bet_25spin_via_sweep_gas", gasUsed);
        emit log_named_uint("worst_case_resolve_bet_25spin_mineflip_gas", callGas);
        emit log_named_uint("declared_25spin_admission", bound);
    }

    /// @notice Mixed-currency batch via the sweep: a MAX_SPINS_ETH (25) ETH bet plus
    ///         a MAX_SPINS_FLIP (15) FLIP bet in one batch, resolved automatically by `mineFlip`.
    function testWorstCaseMixedCurrencyBatchGasViaSweep() public {
        uint128 flipPerTicket = 200; // FLIP has 0 decimals; minimum is 100 whole FLIP.
        _mintFlipAsGame(player, uint256(flipPerTicket) * MAX_SPINS_FLIP + 1);

        uint64 ethBet = _placeWorstCaseBetN(player, MAX_SPINS_ETH, worstCaseTicket25);
        uint64 flipBet = _placeCurrencyBet(player, 1, flipPerTicket, MAX_SPINS_FLIP, worstCaseTicket25);

        _setFuturePool(SMALL_POOL_WEI);
        _injectLootboxRngWord(INDEX, worstCaseWord25);
        _advanceActiveIndexPast(INDEX);

        uint64[] memory betIds = new uint64[](2);
        betIds[0] = ethBet;
        betIds[1] = flipBet;
        uint256 bound = _ethStageBound(MAX_SPINS_ETH, game.degeneretteBetInfo(INDEX, ethBet))
            + _betBound(1, MAX_SPINS_FLIP, game.degeneretteBetInfo(INDEX, flipBet));

        (uint256 callGas, uint256 gasUsed) = _crankResolve();

        (uint256 spinResults, ) = _countResolveEffects(betIds);
        assertEq(spinResults, uint256(MAX_SPINS_ETH) + MAX_SPINS_FLIP,
            "mixed batch via sweep: all 40 spins resolved (ETH 25 + FLIP 15)");
        assertEq(game.degeneretteBetInfo(INDEX, ethBet), 0, "non-vacuity: ETH bet resolved via sweep");
        assertEq(game.degeneretteBetInfo(INDEX, flipBet), 0, "non-vacuity: FLIP bet resolved via sweep");

        assertLe(gasUsed, bound, "sweep: max mixed-currency batch stays inside its declared admissions");
        _assertGlamsterdam(lastCrankPre, bound, "sweep: max mixed-currency batch");
        assertLe(bound, 10_000_000, "the declared admissions fit one realistic chunk");

        emit log_named_uint("worst_case_mixed_currency_batch_via_sweep_gas", gasUsed);
        emit log_named_uint("worst_case_mixed_currency_batch_mineflip_gas", callGas);
        emit log_named_uint("mixed_batch_total_spins", spinResults);
        emit log_named_uint("declared_mixed_admission", bound);
    }

    // =========================================================================
    // Internal helpers
    // =========================================================================

    /// @dev One same-symbol cohort makes every owner's high-score spins correlate.
    ///      Cold calls include sDGNRS awards, win boxes, the human sweep and bounty. Each call gets
    ///      a realistic 10M allowance and must succeed and progress; the cohort's actual cold work
    ///      exceeds one such allowance, so it splits across calls.
    function test_ColdMineFlipCorrelatedMaxSpinEthBetsStayUnderOrdinaryTier() public {
        (uint256 word, uint8 symbol) = _findHighAwardWord();
        // 48 owners: resolved cold, the cohort measures past one 10M allowance (20 measured 5.5M),
        // so the engine's checkpoints must split it across calls.
        uint64[48] memory ids;
        for (uint256 i; i < 48; ++i) {
            address owner = address(uint160(0xA77000 + i));
            vm.deal(owner, 100 ether);
            ids[i] = _placeWorstCaseBetN(owner, MAX_SPINS_ETH, symbol);
        }
        _setFuturePool(SMALL_POOL_WEI);
        _injectLootboxRngWord(INDEX, word);
        _advanceActiveIndexPast(INDEX);
        uint256 done;
        uint256 calls;
        uint256 awards;
        bytes32 awardTopic = keccak256("PoolTransfer(uint8,address,uint256)");
        while (done < ids.length && calls < 20) {
            // A realistic allowance: the engine admits bets only while the remaining allowance
            // covers each one's declared bound, so a saturated cohort splits across calls.
            DQ.coolResolveAccounts(vm);
            vm.recordLogs();
            vm.prank(cranker);
            game.mineRun{gas: 10_000_000 - 21_000}(0);
            uint256 used = vm.snapshotGasLastCall("correlated-eth-bet-keeper");
            emit log_named_uint("correlated keeper gross call gas", used);
            Vm.Log[] memory rows = vm.getRecordedLogs();
            for (uint256 i; i < rows.length; ++i) {
                if (rows[i].emitter == address(sdgnrs) && rows[i].topics.length != 0 && rows[i].topics[0] == awardTopic) ++awards;
            }
            uint256 prior = done;
            done = 0;
            for (uint256 i; i < ids.length; ++i) if (game.degeneretteBetInfo(INDEX, ids[i]) == 0) ++done;
            assertGt(done, prior, "each realistic-allowance call makes progress");
            ++calls;
        }
        assertEq(done, ids.length);
        assertGt(awards, 0, "nonvacuity: high-score sDGNRS tail actually executed");
        assertGt(calls, 1, "saturated cohort is split into bounded calls");
    }

    function _findHighAwardWord() private pure returns (uint256 word, uint8 symbol) {
        for (uint256 k; k < WORD_SEARCH_BUDGET; ++k) {
            uint256 candidate = uint256(keccak256(abi.encode("correlated high-score gas", k)));
            for (uint8 hero; hero < 8; ++hero) {
                for (uint8 spin; spin < MAX_SPINS_ETH; ++spin) {
                    (uint8 score,) = Ref.score(Ref.player(candidate, hero, spin),
                        Ref.house(candidate, spin));
                    if (score >= 7) return (candidate, hero);
                }
            }
        }
        revert("no high-score stress word found");
    }

    /// @dev Place an ETH bet of `spins` spins on `ticket`'s symbol. Placement adds totalBet to the
    ///      pool; the caller resets the pool to SMALL_POOL_WEI afterward so the 10% cap flips each
    ///      paying spin into the lootbox.
    function _placeWorstCaseBetN(address better, uint8 spins, uint32 ticket)
        internal
        returns (uint64 betId)
    {
        uint256 totalBet = uint256(AMOUNT_PER_TICKET) * spins;
        vm.prank(better);
        game.betDegenerette{value: totalBet}(0, 0, AMOUNT_PER_TICKET, spins, uint8(ticket & 7));
        betId = DQ.lastBetId(vm, address(game), INDEX);
    }

    /// @dev Place the 10-spin reference bet.
    function _placeWorstCaseBet(address better) internal returns (uint64 betId) {
        betId = _placeWorstCaseBetN(better, LEGACY_WORST_SPINS, worstCaseTicket);
    }

    /// @dev Place a FLIP bet at `spins` tickets. No msg.value; funds
    ///      are burned from the player's seeded token balance.
    function _placeCurrencyBet(
        address better,
        uint8 currency,
        uint128 perTicket,
        uint8 spins,
        uint32 ticket
    ) internal returns (uint64 betId) {
        vm.prank(better);
        game.betDegenerette(0, currency, perTicket, spins, uint8(ticket & 7));
        betId = DQ.lastBetId(vm, address(game), INDEX);
    }

    /// @dev Place a single 1-spin winning bet (the typical item the marginal calibrates against).
    function _placeOneSpinBet(address better) internal returns (uint64 betId) {
        vm.prank(better);
        game.betDegenerette{value: AMOUNT_PER_TICKET}(0, 0, AMOUNT_PER_TICKET, 1, uint8(worstCaseTicket & 7));
        betId = DQ.lastBetId(vm, address(game), INDEX);
    }

    /// @dev Place a 10-spin reference bet at the CURRENT active index and crank it via the sweep,
    ///      returning the measured gas, so Test B and Test C compare in their own state. The sweep
    ///      reaches an index only once, so each measurement needs a fresh index and its own searched
    ///      word and ticket, not the ones setUp pinned for index 1.
    function _measureTenSpinWorstCase() internal returns (uint256 gasUsed) {
        uint48 idx = _currentActiveIndex();
        (uint256 word, uint32 ticket) = _findWorstCase(LEGACY_WORST_SPINS);
        uint64 betId = _placeWorstCaseBetN(player, LEGACY_WORST_SPINS, ticket);
        _setFuturePool(SMALL_POOL_WEI);
        _injectLootboxRngWord(idx, word);
        _advanceActiveIndexPast(idx);

        (, gasUsed) = _crankResolve();
        assertEq(game.degeneretteBetInfo(idx, betId), 0, "the reference 10-spin bet resolved");
    }

    /// @dev The current active lootbox RNG index (low 48 bits of lootboxRngPacked).
    function _currentActiveIndex() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    /// @dev Search bounded candidate rounds for the most paying spins with a single
    /// hero. The player ticket is generated afresh for each spin, exactly as in production.
    /// This stresses the full loop plus the most cap conversions found in the search;
    /// it is a sampled stress case, not proof of the absolute gas maximum.
    function _findWorstCase(uint8 spins) internal pure returns (uint256 word, uint32 ticket) {
        uint8 bestWins;
        for (uint256 k; k < WORD_SEARCH_BUDGET; ++k) {
            uint256 candidate = uint256(keccak256(abi.encodePacked("crank_resolve_worst_case_word", k, spins)));
            uint32 t = Ref.house(candidate, 0);
            uint8 wins = _countWinningSpins(candidate, t, spins);
            if (wins > bestWins) {
                bestWins = wins;
                word = candidate;
                ticket = t;
            }
            if (wins == spins) break;
        }
        require(bestWins > 0, "no winning word found");
    }

    function _countWinningSpins(uint256 word, uint32 ticket, uint8 spins)
        internal pure returns (uint8 wins)
    {
        uint8 symbol = uint8(ticket & 7);
        for (uint8 spinIdx; spinIdx < spins; ++spinIdx) {
            (uint8 score,) = Ref.score(
                Ref.player(word, symbol, spinIdx),
                Ref.house(word, spinIdx));
            if (score >= 3) ++wins;
        }
    }

    /// @dev Inject a lootbox RNG word for an index (lootboxRngWordByIndex mapping at slot 35).
    function _injectLootboxRngWord(uint48 index, uint256 rngWord) internal {
        // Sealing the write buffer latches its bet and box counts into the read lengths, restarts
        // both read cursors and starts the new write buffer's counts at zero, as the request's seal
        // does, so a later cohort's bets sit at positions the Degenerette cursor reads.
        RecyclingState.seedWord(address(game), uint48(index), bytes32(rngWord));
        // The day itself is sealed, as after a mid-day request: the delivered cohort's read
        // consumers are the engine's only work, so a measured call ends when the cohort completes.
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        uint24 wallDay = GameTimeLib.currentDayIndex();
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(wallDay) << 24) | (uint256(1) << 192);
        uint256 requestDay = uint256(vm.load(address(game), bytes32(GameSlots.LAST_DAILY_REQUEST_WALL_DAY)));
        uint256 shift = GameSlots.LAST_DAILY_REQUEST_WALL_DAY_OFFSET * 8;
        vm.store(address(game), bytes32(GameSlots.LAST_DAILY_REQUEST_WALL_DAY),
            bytes32((requestDay & ~(uint256(type(uint24).max) << shift)) | (uint256(wallDay) << shift)));
        vm.store(address(game), bytes32(0), bytes32(slot0));
    }

    /// @dev Resolve the delivered cohort with one cold mineFlip. Bets resolve only as the engine's
    ///      Degenerette read consumer; `stageGas` isolates that stage: the same call against the
    ///      same state with the read bet count zeroed is the baseline every other stage shares.
    ///      Logs are recorded for the measured call only. `lastCrankPre` keeps the pre-state for
    ///      `_assertGlamsterdam`.
    function _crankResolve() internal returns (uint256 gasUsed, uint256 stageGas) {
        lastCrankPre = vm.snapshotState();
        uint256 snap = vm.snapshotState();
        uint256 readSlot = uint256(vm.load(address(game), bytes32(GameSlots.DEGENERETTE_READ_COUNT)));
        vm.store(address(game), bytes32(GameSlots.DEGENERETTE_READ_COUNT),
            bytes32(readSlot & ~(uint256(type(uint32).max) << (GameSlots.DEGENERETTE_READ_COUNT_OFFSET * 8))));
        DQ.coolResolveAccounts(vm);
        vm.prank(cranker);
        uint256 g = gasleft();
        game.mineRun(0);
        uint256 baseline = g - gasleft();
        vm.revertToStateAndDelete(snap);
        DQ.coolResolveAccounts(vm);
        vm.recordLogs();
        vm.prank(cranker);
        g = gasleft();
        game.mineRun(0);
        gasUsed = g - gasleft();
        stageGas = gasUsed - baseline;
        emit log_named_uint("cold mineFlip gas", gasUsed);
        emit log_named_uint("Degenerette stage gas (mineFlip minus empty-queue baseline)", stageGas);
    }

    /// @dev The cranker's mineRun re-priced under Glamsterdam without a state-gas reservoir. Its
    ///      Osaka frame is a fully warm replay after the recorded run plus the cold-access premium
    ///      of the recorded accesses (ColdAccessPremium). State is unchanged.
    function glamsterdamRun() external returns (Glam memory r) {
        require(msg.sender == address(this), "fixture self-call");
        uint256 snap = vm.snapshotState();
        vm.prank(cranker);
        vm.startStateDiffRecording();
        (bool ok, bytes memory ret) = address(game).call(abi.encodeCall(game.mineRun, (0)));
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        if (!ok) assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
        vm.revertToState(snap);
        vm.prank(cranker);
        (ok,) = address(game).call(abi.encodeCall(game.mineRun, (0)));
        require(ok, "warm replay");
        VmSafe.Gas memory used = vm.lastCallGas();
        vm.revertToStateAndDelete(snap);
        uint256 count;
        for (uint256 i; i < acc.length; ++i) {
            address a = acc[i].account;
            // The cranker is the transaction's sender, warm in a real transaction.
            if (a == address(vm) || a == cranker
                || (a == address(this) && acc[i].kind != VmSafe.AccountAccessKind.Resume)) continue;
            acc[count++] = acc[i];
        }
        assembly ("memory-safe") { mstore(acc, count) }
        (uint256 premium,,) = ColdAccessPremium.premium(acc, address(game));
        GlamsterdamReprice.Result memory p = GlamsterdamReprice.reprice(
            uint256(used.gasLimit) - uint256(used.gasRemaining) + premium, acc, address(game));
        (r.osaka, r.exec, r.state) = (p.osakaExec, p.glamsterdamExec, p.stateGas);
        r.w = PessimalRaise.raise(uint256(used.gasLimit) - uint256(used.gasRemaining) + premium, acc, address(game));
    }

    /// @dev The crank from snapshot `pre` re-priced: the same measured call and empty-queue baseline,
    ///      each a cold Osaka frame and a no-reservoir Glamsterdam total, against the admission the
    ///      stage was charged. State-diff recording leaves what it touches warm for the rest of the
    ///      test, so this runs after the test's last plain crank; the current state is restored.
    function _assertGlamsterdam(uint256 pre, uint256 admission, string memory label) internal {
        uint256 post = vm.snapshotState();
        vm.revertToState(pre);
        uint256 readSlot = uint256(vm.load(address(game), bytes32(GameSlots.DEGENERETTE_READ_COUNT)));
        vm.store(address(game), bytes32(GameSlots.DEGENERETTE_READ_COUNT),
            bytes32(readSlot & ~(uint256(type(uint32).max) << (GameSlots.DEGENERETTE_READ_COUNT_OFFSET * 8))));
        Glam memory base = this.glamsterdamRun();
        vm.revertToState(pre);
        Glam memory full = this.glamsterdamRun();
        assertTrue(vm.revertToStateAndDelete(post), "restore the post-crank state");
        uint256 osaka = full.osaka - base.osaka;
        uint256 total = full.exec + full.state - base.exec - base.state;
        emit log_named_uint(string.concat("glamsterdam osaka frame: ", label), osaka);
        emit log_named_uint(string.concat("glamsterdam exec: ", label), full.exec - base.exec);
        emit log_named_int(string.concat("glamsterdam state: ", label), int256(full.state) - int256(base.state));
        emit log_named_uint(string.concat("glamsterdam total: ", label), total);
        emit log_named_uint(string.concat("glamsterdam admission: ", label), admission);
        _checkPessimal(label, admission, osaka, total, full.w, base.w);
        assertLe(osaka, admission, string.concat(label, ": cold Osaka frame exceeds its declared admission"));
        assertLe(total, admission, string.concat(label, ": Glamsterdam total exceeds its declared admission"));
    }

    /// @dev The stage's pessimal figures: the crank's raise less the empty-queue baseline's.
    function _checkPessimal(string memory label, uint256 admission, uint256 osaka, uint256 total,
        PessimalRaise.Raise memory full, PessimalRaise.Raise memory base) private pure
    {
        PessimalRaise.Raise memory w = PessimalRaise.minus(full, base);
        PessimalRaise.check(label, "declared stage admission", admission, osaka, total, w);
    }

    /// @dev The engine's admission for one ETH bet of `spins` (MineFlipGasBounds), plus the stage's
    ///      dispatch boundary and tail that its first admitted bet carries.
    function _ethStageBound(uint8 spins, uint256 betWord) internal pure returns (uint256) {
        return _betBound(0, spins, betWord) + GasBounds.DEGENERETTE_TAIL_GAS + GasBounds.ENGINE_BOUNDARY;
    }

    /// @dev One bet's declared admission: currency base + per-spin, plus the record-claim spin
    ///      when the bet armed one (record flag, bit 43 of the queued word).
    function _betBound(uint8 currency, uint8 spins, uint256 betWord) internal pure returns (uint256 b) {
        b = currency == 0
            ? GasBounds.DEGENERETTE_ETH_BASE_GAS + uint256(spins) * GasBounds.DEGENERETTE_ETH_SPIN_GAS
            : GasBounds.DEGENERETTE_FLIP_BASE_GAS + uint256(spins) * GasBounds.DEGENERETTE_FLIP_SPIN_GAS;
        if ((betWord >> 43) & 1 != 0) b += GasBounds.DEGENERETTE_RECORD_GAS;
    }

    /// @dev Decode the spinCount from the bet word at `INDEX` (DQ.spinCount, bits 37..41).
    function _betTicketCount(uint64 id) internal view returns (uint8) {
        return DQ.spinCount(game.degeneretteBetInfo(INDEX, id));
    }

    /// @dev Advance the active lootbox index past `idx`, the sweep's own trigger condition once
    ///      `idx`'s word has landed (mirrors DegeneretteSweep.t.sol's `_landWord`).
    function _advanceActiveIndexPast(uint48 idx) internal {
        RecyclingState.seedWriteBuffer(address(game), idx ^ 1);
    }

    /// @dev Count the on-chain resolve effects from the recorded logs: DegeneretteResolved's packed
    ///      `spins` payload (one entry per spin, five bytes each) for the bets under test, and
    ///      PayoutCapped emissions (one per spin that flipped into the lootbox branch).
    function _countResolveEffects(uint64[] memory realBetIds)
        internal
        returns (uint256 spinResults, uint256 lootboxFlips)
    {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            bytes32 t0 = logs[i].topics[0];
            if (t0 == DQ.RESOLVED_SIG) {
                // One DegeneretteResolved per resolved bet; count only the bets under test.
                if (logs[i].topics.length > 3) {
                    uint64 bid = uint64(uint256(logs[i].topics[3]));
                    for (uint256 j; j < realBetIds.length; ++j) {
                        if (bid == realBetIds[j]) {
                            (, , bytes memory spins) = abi.decode(logs[i].data, (uint256, uint32, bytes));
                            spinResults += spins.length / 5;
                            break;
                        }
                    }
                }
            } else if (t0 == PAYOUT_CAPPED_SIG) ++lootboxFlips;
        }
    }
}
