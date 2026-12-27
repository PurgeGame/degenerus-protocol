// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsBattle} from "../../contracts/CrapsBattle.sol";
import {DecimatorSampleReference as Sample} from "../helpers/DecimatorSamplingReference.sol";
import {Test} from "forge-std/Test.sol";
import {DecimatorBattleHarness} from "../fuzz/helpers/DecimatorBattleHarness.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {CrapsEngine} from "../../contracts/CrapsEngine.sol";
import {Craps} from "../../contracts/Craps.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {GlamsterdamMeterReplay} from "../helpers/GlamsterdamMeterReplay.sol";
import {console2} from "forge-std/console2.sol";
import {PessimalRaise} from "../helpers/PessimalRaise.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @dev A cold external frame around one engine run, as the module's run calls it.
contract DecimatorEngineMeter {
    function run(uint256 chips, bytes32 seed, uint256 bankroll, uint256 boost)
        external view returns (uint256 used, uint256 rolls)
    {
        uint256 beforeGas = gasleft();
        Craps.SlipResult memory r = CrapsEngine(ContractAddresses.CRAPS_ENGINE).settleSlipBounded(
            chips, 60, uint256(keccak256(abi.encode("board", seed))), 3, seed, bankroll, 0xD1CE, boost,
            (511 << 16) | 48
        );
        used = beforeGas - gasleft();
        rolls = r.totalRolls;
    }
}

/// @dev Every run peaks at its starting bankroll after thirty rolls, so ranking follows the
///      stacks alone and the heap shape is chosen by the test.
contract DecimatorPricingFlatProbe {
    function settleSlipBounded(uint256, uint256, uint256, uint256, bytes32, uint256 bankroll, uint256, uint256, uint256)
        external
        pure
        returns (Craps.SlipResult memory r)
    {
        r.peakBankroll = bankroll;
        r.totalRolls = 30;
    }
}

/// @dev Native calls measured within an external frame; vm.cool and isolate exclude setup warmth.
contract DecimatorPricingMeter {
    function settle(DecimatorBattleHarness h, uint256 allowance)
        external returns (uint256 used, MineFlipGas.Result memory result)
    {
        uint256 beforeGas = gasleft();
        result = h.runDecimatorWork(allowance);
        used = beforeGas - gasleft();
    }
}

/// @dev Etched over sDGNRS: no redemption settlement is ever pending.
contract DecimatorPricingRedemptionState {
    function redemptionSettlementPending_g153837() external pure returns (bool) { return false; }
}

/// @notice Native Decimator worker progression under small and large gas allocations.
///         Real dice and forced heap/payout shapes preserve all semantic work boundaries.
contract DecimatorPricingTest is GlamsterdamMeterReplay {
    DecimatorBattleHarness private h;
    DecimatorPricingMeter private meter;
    uint256 private maxRunGas;
    uint256 private maxRankGas;
    uint256 private maxPayGas;
    uint256 private maxCallGas;
    uint24 private nextLevel = 5;
    uint256 private fieldPool = 100 ether;

    function setUp() public {
        vm.warp(uint256(ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_621);
        vm.etch(ContractAddresses.SDGNRS, type(DecimatorPricingRedemptionState).runtimeCode);
        h = new DecimatorBattleHarness();
        meter = new DecimatorPricingMeter();
        vm.etch(ContractAddresses.CRAPS_ENGINE, type(CrapsEngine).runtimeCode);
    }

    /// @dev Valid boards naming 0..7 chips under the normal battle rules.
    function _board(uint256 i) private pure returns (uint32) {
        // Legs: pass line at bit 0, place 6 at 9, hard 8 at 24, don't pass at 27.
        uint32[8] memory boards = [
            uint32(0),
            uint32(1),
            uint32(2),
            uint32(3),
            uint32(3 | 1 << 9),
            uint32(3 << 27 | 2 << 9),
            uint32(3 | 3 << 9),
            uint32(3 | 3 << 9 | 1 << 24)
        ];
        return boards[i % 8];
    }

    function _field(uint256 n, uint256 salt, bool boards, uint8 shape) private returns (uint24 lvl) {
        lvl = nextLevel;
        nextLevel += 10;
        h.open(lvl);
        vm.startPrank(ContractAddresses.COIN);
        for (uint256 i = 1; i <= n; ++i) {
            uint256 amount;
            if (shape == 1) amount = (n + 1 - i) * 1000; // each sampled entry is the new minimum
            else if (shape == 2) amount = i * 1000; // each sampled entry is the new maximum
            else if (shape == 3) amount = 1000; // every score ties
            else amount = 1000 + uint256(keccak256(abi.encode(salt, i))) % (1_000_000);
            h.recordFor(address(uint160(salt * 1_000_000 + i)), lvl, amount, 10_000, boards ? _board(i) : 0);
        }
        vm.stopPrank();
        h.seal(lvl, uint128(fieldPool + salt), uint256(keccak256(abi.encode("pricing", salt))));
    }

    function _settleAll(uint256 allowance) private {
        for (uint256 guard; uint24(h.queue()) != 0 && guard < 20_000; ++guard) {
            uint24 lvl = uint24(h.queue());
            uint8 phase = h.roundOf(lvl).phase;
            bool ranking = phase == 1 && h.roundOf(lvl).cursor == Sample.count(h.roundOf(lvl).count);
            vm.cool(address(h));
            vm.cool(ContractAddresses.CRAPS_ENGINE);
            (uint256 used, MineFlipGas.Result memory result) = meter.settle{gas: 15_000_000}(h, allowance);
            assertTrue(result.progressed, "admitted native action progresses");
            assertLe(used, allowance + 20_000, "native allowance plus measured call frame");
            if (ranking) {
                if (used > maxRankGas) maxRankGas = used;
            } else if (phase == 2) {
                if (used > maxPayGas) maxPayGas = used;
            } else if (used > maxRunGas) maxRunGas = used;
            if (used > maxCallGas) maxCallGas = used;
        }
        assertEq(uint24(h.queue()), 0, "settled");
    }

    uint256 private maxOneRun;
    uint256 private maxOnePay;

    function _measure(uint256 allowance) private returns (uint256 used) {
        vm.cool(address(h));
        vm.cool(ContractAddresses.CRAPS_ENGINE);
        MineFlipGas.Result memory result;
        (used, result) = meter.settle{gas: 15_000_000}(h, allowance);
        assertTrue(result.progressed, "one-item allowance admits its item");
    }

    /// @dev Settle with allowances that admit one sampled run, the
    ///      ranking or one payment per call, so each priced call is a single kind of step plus
    ///      the worker's fixed frame. A simulation call whose slack also covers the ranking is not
    ///      priced; the ranking is priced alone instead, over the entries already run.
    function _settleOneByOne() private {
        // The worker's frame before its first admission check, but less than one more item.
        uint256 tail = GasBounds.DECIMATOR_WORK_TAIL_GAS;
        uint256 runAllowance = GasBounds.DECIMATOR_RUN_GAS_MAX + tail + 40_000;
        // Include the cold split-module preamble before the one-item admission check.
        uint256 rankAllowance = GasBounds.DECIMATOR_RANK_GAS_MAX + tail + 40_000;
        uint256 payAllowance = GasBounds.DECIMATOR_PAYMENT_GAS_MAX + tail + 40_000;
        for (uint256 guard; uint24(h.queue()) != 0 && guard < 20_000; ++guard) {
            uint24 lvl = uint24(h.queue());
            DegenerusGameStorage.DecBattleRound memory r = h.roundOf(lvl);
            if (r.phase == 2) {
                uint256 used = _measure(payAllowance);
                if (used > maxOnePay) maxOnePay = used;
            } else if (r.cursor == Sample.count(r.count)) {
                uint256 used = _measure(rankAllowance);
                if (used > maxRankGas) maxRankGas = used;
            } else {
                uint256 allowance = runAllowance;
                uint256 snapshot = vm.snapshotState();
                uint256 used = _measure(allowance);
                if (h.roundOf(lvl).phase == 1) {
                    vm.deleteStateSnapshot(snapshot);
                    if (used > maxOneRun) maxOneRun = used;
                    continue;
                }
                // Snapshots also restore this contract's maxima, so the alone figure stays local.
                vm.revertToState(snapshot);
                h.forceCursor(lvl, Sample.count(r.count));
                uint256 rankUsed = _measure(rankAllowance);
                assertTrue(vm.revertToStateAndDelete(snapshot));
                if (rankUsed > maxRankGas) maxRankGas = rankUsed;
                _measure(allowance);
            }
        }
        assertEq(uint24(h.queue()), 0, "settled");
        assertGt(maxRankGas, 0, "a ranking call including any admitted payout tail was measured");
    }

    uint256 private maxFinal;
    // Glamsterdam maxima by no-reservoir total, each from its own one-unit call.
    Priced private glamRun;
    Priced private glamRank;
    Priced private glamPay;
    Priced private glamFinal;

    /// @dev A kind's largest declared pessimal figures over its calls, each figure on its own.
    struct Worst {
        uint256 osaka;
        uint256 steady;
        uint256 first;
    }

    Worst private worstRun;
    Worst private worstRank;
    Worst private worstPay;
    Worst private worstFinal;

    function _keep(Priced storage best, Priced memory p) private {
        if (_glam(p) > best.exec + best.state) {
            best.osaka = p.osaka;
            best.exec = p.exec;
            best.state = p.state;
        }
    }

    function _keepWorst(Worst storage worst, Priced memory p) private {
        uint256 total = _glam(p);
        if (p.osaka + p.w.osaka > worst.osaka) worst.osaka = p.osaka + p.w.osaka;
        if (total + p.w.steady > worst.steady) worst.steady = total + p.w.steady;
        if (total + p.w.first > worst.first) worst.first = total + p.w.first;
    }

    /// @dev Class B declarations for the next worker call on round `lvl`, from the round before the
    ///      call. Each holds whenever the worker reaches the write:
    ///      - the round's first word holds its entry count, at least one: runDecimatorJackpot queues
    ///        only a round with entries, and round records are never deleted;
    ///      - the round's second word holds the cursor once a stratum has run, so it is set for
    ///        every later run and for the ranking, which needs the cursor at the sampled count;
    ///      - every heap position below the round's winner count holds one of the round's entries,
    ///        whose low 64 bits are its id (at least one); _insert writes only those positions and,
    ///        when filling, the next one, the one heap write that can find an empty slot;
    ///      - a ranking's claimable pool word: _releaseToFuture subtracts the released amount from
    ///        claimablePool, so from an empty word it reverts on a nonzero amount and leaves the word
    ///        empty otherwise;
    ///      - a payment's recipient is the entry's wallet, a registered wallet
    ///        (PessimalRaise.declareWallet).
    function _declareRound(uint24 lvl, DegenerusGameStorage.DecBattleRound memory r) private {
        PessimalRaise.clear();
        bytes32 first = PessimalRaise.mapSlot(lvl, GameSlots.DEC_BATTLE_ROUNDS);
        PessimalRaise.declare(address(h), first, PessimalRaise.B);
        if (r.cursor != 0) PessimalRaise.declare(address(h), bytes32(uint256(first) + 1), PessimalRaise.B);
        if (r.winners != 0) PessimalRaise.declareRange(address(h), GameSlots.DEC_BATTLE_HEAP, r.winners);
        if (r.phase == 1 && r.cursor == Sample.count(r.count)) {
            PessimalRaise.declare(address(h), bytes32(GameSlots.CLAIMABLE_POOL), PessimalRaise.B);
        }
        uint256 id = r.phase == 2 && r.paid < r.winners
            ? uint64(uint256(vm.load(address(h), bytes32(GameSlots.DEC_BATTLE_HEAP + r.paid)))) : 0;
        if (id != 0 && id <= r.count) {
            uint256 lane = id - 1;
            bytes32 entries = PessimalRaise.mapSlot(lane >> 1, GameSlots.DEC_BATTLE_ENTRIES);
            uint256 word = uint256(vm.load(address(h), entries));
            PessimalRaise.declareWallet(address(h), uint32(word >> ((lane & 1) * 128)));
        }
    }

    /// @dev The figure a call's pessimal bound must exceed to raise any of the kind's figures.
    function _least(Worst storage worst) private view returns (uint256 least) {
        least = worst.osaka;
        if (worst.steady < least) least = worst.steady;
        if (worst.first < least) least = worst.first;
    }

    /// @dev The kind's pessimal figures fit the bound it is admitted against.
    function _checkWorst(string memory label, string memory boundName, uint256 bound, Worst memory worst)
        private
        pure
    {
        console2.log("pessimal_unit:", label);
        console2.log("  pessimal_bound:", boundName, bound);
        console2.log("  pessimal_osaka_pessimal:", worst.osaka);
        console2.log("  pessimal_steady:", worst.steady);
        console2.log("  pessimal_first_write:", worst.first);
        assertLe(worst.osaka, bound, "pessimal Osaka figure exceeds the bound");
        assertLe(worst.steady, bound, "steady pessimal Glamsterdam figure exceeds the bound");
        assertLe(worst.first, bound, "first-write pessimal Glamsterdam figure exceeds the bound");
    }

    /// @dev Settle one unit per call, recorded and repriced. A first-progress budget with no
    ///      allowance admits exactly the next run, ranking, payment or finalization whatever the
    ///      gas, so recording cannot change the unit and the rebuilt cold figure is exact. A call
    ///      is repriced unless its records show it can raise neither its kind's measured maximum
    ///      nor any of its kind's pessimal figures.
    function _settleGlamsterdam(Pass memory pass) private {
        uint256 oneUnit = MineFlipGas.budget(0, MineFlipGas.DEFAULT_MULTIPLIER, true);
        for (uint256 guard; uint24(h.queue()) != 0 && guard < 20_000; ++guard) {
            DegenerusGameStorage.DecBattleRound memory r = h.roundOf(uint24(h.queue()));
            bool finalization = r.phase == 2 && r.paid == r.winners;
            Priced storage best = finalization ? glamFinal
                : r.phase == 2 ? glamPay : r.cursor == Sample.count(r.count) ? glamRank : glamRun;
            Worst storage worst = finalization ? worstFinal
                : r.phase == 2 ? worstPay : r.cursor == Sample.count(r.count) ? worstRank : worstRun;
            _declareRound(uint24(h.queue()), r);
            vm.cool(address(h));
            vm.cool(ContractAddresses.CRAPS_ENGINE);
            (Priced memory p, bytes memory ret) = _recorded(address(meter),
                abi.encodeCall(meter.settle, (h, oneUnit)), pass, best.exec + best.state, _least(worst));
            (, MineFlipGas.Result memory result) = abi.decode(ret, (uint256, MineFlipGas.Result));
            assertTrue(result.progressed, "the forced unit progresses");
            assertEq(result.rewardBasis, finalization ? 0 : 1, "exactly one unit per call");
            _keep(best, p);
            _keepWorst(worst, p);
            if (finalization) {
                if (p.osaka > maxFinal) maxFinal = p.osaka;
            } else if (r.phase == 2) {
                if (p.osaka > maxOnePay) maxOnePay = p.osaka;
            } else if (r.cursor == Sample.count(r.count)) {
                if (p.osaka > maxRankGas) maxRankGas = p.osaka;
            } else if (p.osaka > maxOneRun) {
                maxOneRun = p.osaka;
            }
        }
        PessimalRaise.clear();
        assertEq(uint24(h.queue()), 0, "settled");
        assertGt(maxFinal, 0, "a finalization was priced alone");
    }

    /// @dev The per-item fixtures: heaviest heap shapes (flat engine) and whale-pass and ETH
    ///      payouts to fresh recipients, then the 511-roll engine ceiling on the heaviest board.
    ///      The first round fills a fresh heap, so its deep fills each create a heap slot, and
    ///      every round's first run creates its cursor slot.
    function _singleItemFixtures(Pass memory pass) private returns (uint256 flatRun, Priced memory engine) {
        vm.etch(ContractAddresses.CRAPS_ENGINE, type(DecimatorPricingFlatProbe).runtimeCode);
        for (uint8 shape = 1; shape <= 3; ++shape) {
            _field(2000, 400 + shape, false, shape);
            if (pass.glam) _settleGlamsterdam(pass);
            else _settleOneByOne();
        }
        flatRun = maxOneRun;
        fieldPool = 2000 ether;
        _field(2000, 410, false, 0);
        if (pass.glam) _settleGlamsterdam(pass);
        else _settleOneByOne();
        fieldPool = 100 ether;
        _field(2000, 411, false, 0);
        if (pass.glam) _settleGlamsterdam(pass);
        else _settleOneByOne();

        // The engine's ceiling: 511 rolls before 48 shooters, the heaviest named board, a
        // bankroll no run can bust. Seeds are searched for runs that reach the roll bound.
        vm.etch(ContractAddresses.CRAPS_ENGINE, type(CrapsEngine).runtimeCode);
        DecimatorEngineMeter em = new DecimatorEngineMeter();
        uint256 chips = 3 | 3 << 9 | 1 << 24; // seven named chips
        uint256 boost = (0x050c070c0a0c0e0c120c140c190c1e0c >> (7 << 4)) & 0xFFFF;
        uint256 ceilingRuns;
        uint256 engineSeed;
        for (uint256 i; i < 400 && ceilingRuns < 4; ++i) {
            vm.cool(ContractAddresses.CRAPS_ENGINE);
            (uint256 used, uint256 rolls) = em.run(chips, keccak256(abi.encode("ceiling", i)), 1e45, boost);
            if (rolls == 511) {
                ++ceilingRuns;
                if (used > engine.osaka) (engine.osaka, engineSeed) = (used, i);
            }
        }
        assertGt(ceilingRuns, 0, "a run reached the 511-roll ceiling");
        // The engine touches no slot, so recording leaves its cold figure unchanged.
        if (pass.glam) {
            (engine,) = _reprice(vm.snapshotState(), address(em),
                abi.encodeCall(em.run, (chips, keccak256(abi.encode("ceiling", engineSeed)), 1e45, boost)), engine.osaka);
        }
    }

    /// @dev Per-item cold maxima against their declared bounds: one sampled run (heaviest heap
    ///      shapes, flat engine), the 511-roll engine ceiling on the heaviest board, one ranking,
    ///      and one payment (whale-pass and ETH shapes, fresh recipients).
    function test_SingleItemColdMaximaAgainstDeclaredBounds() public {
        (uint256 flatRun, Priced memory engine) = _singleItemFixtures(Pass(false, false));
        uint256 engineMax = engine.osaka;
        uint256 runWorst = flatRun + engineMax;
        emit log_named_uint("DEC one sampled run, flat engine, worst heap (cold)", flatRun);
        emit log_named_uint("DEC engine 511-roll ceiling run (cold)", engineMax);
        emit log_named_uint("DEC run worst = flat run + engine ceiling", runWorst);
        emit log_named_uint("DEC RANK cold max", maxRankGas);
        emit log_named_uint("DEC one payment cold max", maxOnePay);
        assertLe(runWorst, GasBounds.DECIMATOR_RUN_GAS_MAX + GasBounds.DECIMATOR_WORK_TAIL_GAS, "run fits its bound");
        assertLe(maxRankGas, GasBounds.DECIMATOR_RANK_GAS_MAX + GasBounds.DECIMATOR_WORK_TAIL_GAS, "rank fits its bound");
        assertLe(maxOnePay, GasBounds.DECIMATOR_PAYMENT_GAS_MAX + GasBounds.DECIMATOR_WORK_TAIL_GAS, "payment fits its bound");
        assertLe(GasBounds.DECIMATOR_RUN_GAS_MAX + GasBounds.DECIMATOR_WORK_TAIL_GAS + 2_000, 10_000_000);
    }

    /// @dev The same fixtures one unit per call, each recorded and repriced under Glamsterdam:
    ///      the ranking alone and the finalization alone, which the Osaka settlement folds into a
    ///      payment call. Each kind's maximum is taken by no-reservoir total, and each kind's
    ///      pessimal figures (every written slot priced at its costliest start) are held to the
    ///      same bound; a run is its flat run plus the engine's ceiling run.
    function test_SingleItemGlamsterdamMaximaAgainstDeclaredBounds() public {
        (, Priced memory engine) = _singleItemFixtures(Pass(true, false));
        uint256 tail = GasBounds.DECIMATOR_WORK_TAIL_GAS;
        emit log_named_uint("DEC one run, cold max", maxOneRun);
        emit log_named_uint("DEC rank alone, cold max", maxRankGas);
        emit log_named_uint("DEC one payment, cold max", maxOnePay);
        emit log_named_uint("DEC finalization alone, cold max", maxFinal);
        assertLe(maxFinal, GasBounds.DECIMATOR_FINAL_GAS_MAX + tail, "finalization fits its bound");
        _logPriced("DEC one run, flat engine, worst heap", glamRun, GasBounds.DECIMATOR_RUN_GAS_MAX + tail);
        _logPriced("DEC engine 511-roll ceiling run", engine, GasBounds.DECIMATOR_RUN_GAS_MAX + tail);
        uint256 runWorst = _glam(glamRun) + _glam(engine);
        emit log_named_uint("DEC Glamsterdam run worst = flat run + engine ceiling", runWorst);
        _logPriced("DEC rank alone", glamRank, GasBounds.DECIMATOR_RANK_GAS_MAX + tail);
        _logPriced("DEC one payment", glamPay, GasBounds.DECIMATOR_PAYMENT_GAS_MAX + tail);
        _logPriced("DEC finalization alone", glamFinal, GasBounds.DECIMATOR_FINAL_GAS_MAX + tail);
        assertLe(runWorst, GasBounds.DECIMATOR_RUN_GAS_MAX + tail,
            "Glamsterdam run fits DECIMATOR_RUN_GAS_MAX + DECIMATOR_WORK_TAIL_GAS");
        assertLe(_glam(glamRank), GasBounds.DECIMATOR_RANK_GAS_MAX + tail,
            "Glamsterdam rank fits DECIMATOR_RANK_GAS_MAX + DECIMATOR_WORK_TAIL_GAS");
        assertLe(_glam(glamPay), GasBounds.DECIMATOR_PAYMENT_GAS_MAX + tail,
            "Glamsterdam payment fits DECIMATOR_PAYMENT_GAS_MAX + DECIMATOR_WORK_TAIL_GAS");
        assertLe(_glam(glamFinal), GasBounds.DECIMATOR_FINAL_GAS_MAX + tail,
            "Glamsterdam finalization fits DECIMATOR_FINAL_GAS_MAX + DECIMATOR_WORK_TAIL_GAS");
        uint256 engineTotal = _glam(engine);
        Worst memory run = Worst(worstRun.osaka + engine.osaka + engine.w.osaka,
            worstRun.steady + engineTotal + engine.w.steady, worstRun.first + engineTotal + engine.w.first);
        _checkWorst("DEC run: flat run plus engine ceiling", "DECIMATOR_RUN_GAS_MAX + DECIMATOR_WORK_TAIL_GAS",
            GasBounds.DECIMATOR_RUN_GAS_MAX + tail, run);
        _checkWorst("DEC rank alone", "DECIMATOR_RANK_GAS_MAX + DECIMATOR_WORK_TAIL_GAS",
            GasBounds.DECIMATOR_RANK_GAS_MAX + tail, worstRank);
        _checkWorst("DEC one payment", "DECIMATOR_PAYMENT_GAS_MAX + DECIMATOR_WORK_TAIL_GAS",
            GasBounds.DECIMATOR_PAYMENT_GAS_MAX + tail, worstPay);
        _checkWorst("DEC finalization alone", "DECIMATOR_FINAL_GAS_MAX + DECIMATOR_WORK_TAIL_GAS",
            GasBounds.DECIMATOR_FINAL_GAS_MAX + tail, worstFinal);
    }

    function _report(string memory label) private {
        emit log_named_uint(string.concat(label, ": cold RUN batch max"), maxRunGas);
        emit log_named_uint(string.concat(label, ": cold RANK max"), maxRankGas);
        emit log_named_uint(string.concat(label, ": cold PAY batch max"), maxPayGas);
        emit log_named_uint(string.concat(label, ": heaviest native call"), maxCallGas);
    }

    /// @dev Real dice on every board size: full-budget calls and small-allowance calls.
    function test_RealEngineCallsWithAvailableGas() public {
        for (uint256 salt = 1; salt <= 3; ++salt) {
            _field(700, salt, true, 0);
            _settleAll(14_000_000);
        }
        _field(300, 9, true, 0);
        _settleAll(1_000_000); // small allowance still reserves the largest indivisible run
        _report("real engine");
        assertLt(maxCallGas, 15_000_000, "worker fits its supplied execution gas");
    }

    /// @dev A hot round of the 200,000-run simulation (round 259: two of its 200 entries ran past
    ///      400 rolls, 24 past 300), rebuilt exactly, so its longest runs settle through the
    ///      module.
    function test_HotRoundCappedRunsWithAvailableGas() public {
        uint24 lvl = nextLevel; // level 5, the simulation's
        nextLevel += 10;
        h.open(lvl);
        vm.startPrank(ContractAddresses.COIN);
        for (uint64 id = 1; id <= 200; ++id) {
            h.recordFor(address(uint160(id) + 0x1000), lvl, 1000 + uint256(id), 10_000, _board(id));
        }
        vm.stopPrank();
        h.seal(lvl, 50 ether, uint256(keccak256(abi.encode("round200k", uint256(259)))));
        _settleAll(1_000_000);
        _report("hot round, small allowance");
        uint24 again = nextLevel;
        nextLevel += 10;
        h.open(again);
        vm.startPrank(ContractAddresses.COIN);
        for (uint64 id = 1; id <= 200; ++id) {
            h.recordFor(address(uint160(id) + 0x1000), again, 1000 + uint256(id), 10_000, _board(id));
        }
        vm.stopPrank();
        h.seal(again, 50 ether, uint256(keccak256(abi.encode("round200k", uint256(259)))));
        _settleAll(14_000_000);
        _report("hot round, full calls");
    }

    /// @dev A pool big enough that every share buys half passes: payouts alternate ETH credits and
    ///      half-pass awards to fresh addresses, small allowance and in full calls.
    function test_WhalePassPayoutsWithAvailableGas() public {
        vm.etch(ContractAddresses.CRAPS_ENGINE, type(DecimatorPricingFlatProbe).runtimeCode);
        fieldPool = 2000 ether;
        _field(2000, 300, false, 0);
        _settleAll(1_000_000);
        _field(2000, 301, false, 0);
        _settleAll(14_000_000);
        _report("whale pass payouts");
    }

    /// @dev Heaviest heap shapes on fresh slots, then again on the reused slots of later rounds.
    function test_HeapShapesWithAvailableGasFreshAndReused() public {
        vm.etch(ContractAddresses.CRAPS_ENGINE, type(DecimatorPricingFlatProbe).runtimeCode);
        for (uint8 pass; pass < 2; ++pass) {
            for (uint8 shape = 1; shape <= 3; ++shape) {
                _field(2000, 100 + pass * 10 + shape, false, shape);
                _settleAll(1_000_000);
                _field(2000, 200 + pass * 10 + shape, false, shape);
                _settleAll(14_000_000);
            }
        }
        _report("heap shapes");
    }
}
