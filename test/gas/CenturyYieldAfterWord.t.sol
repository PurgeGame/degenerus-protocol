// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {FreshWordLeg} from "./PurchaseDailyWorstCase.t.sol";
import {ProtocolBoonDrawSeeder} from "./helpers/ProtocolBoonDrawSeeder.sol";
import {CenturyConsolidationSeeder} from "../helpers/CenturyConsolidationSeeder.sol";
import {BafSchedule, CenturyBafScores} from "./AdvanceCenturyConsolidationGas.t.sol";

/// @dev Read-only probe of the Game's storage, etched over the Game only for the duration of one read.
contract CenturyYieldProbe is DegenerusGame {
    function yieldAcc() external view returns (uint256) {
        return yieldAccumulator;
    }

    function claimable() external view returns (uint256) {
        return claimablePool;
    }

    function pools() external view returns (uint256 next, uint256 future) {
        (uint128 n, uint128 f) = _getPrizePools();
        return (n, f);
    }

    function pending() external view returns (uint256 next, uint256 future) {
        (uint128 n, uint128 f) = _getPendingPools();
        return (n, f);
    }

    function frozen() external view returns (bool) {
        return prizePoolFrozen;
    }

    function bafWork() external view returns (uint8 kind, uint16 cursor, uint32 count, uint128 pool) {
        JackpotWork storage work = jackpotWork;
        return (work.kind, work.winner, work.traits, work.budget);
    }
}

/// @dev A balance sent to the Game between the fulfilment of the level-100 word and the mining call
///      that consolidates the pools changes no draw. The yield split reads the live balance, and
///      the x00 move of 40% of the accumulator goes to the pending future pool, which joins the
///      future pool when the day's lock clears. The BAF pool is a fifth of the future pool as the
///      consolidation finds it, and its size sets the scatter round count (48, doubled at 500 ETH).
///      Level 99 -> 100 transition, word 4 (BAF gate wins). The next pool, the future pool, the
///      trait buckets, far-future queues, bracket scores and the head board are seeded by storage
///      writes (the fixture of AdvanceCenturyConsolidationGas); the request, the fulfilment, the word
///      application, the jackpot battle, the yield distribution, the pool consolidation and the BAF
///      draw and payout are the production code driven by real `mineRun` calls.
contract CenturyYieldAfterWord is FreshWordLeg {
    uint256 internal constant WORD = 4;
    uint24 internal constant DAY = 400;
    uint256 internal constant SEED_ROUNDS = 96; // seed the doubled schedule's candidates (superset of the 48-round ones)
    uint128 internal constant NEXT_POOL = 100 ether;
    // Tuned (see AdvanceCenturyFirstScatterDeferred: 2424.445 ETH of future -> 490 ETH BAF pool at word 4):
    // 2471.945 ETH of future -> 499.5 ETH BAF pool, 0.5 ETH under the first fourfold step.
    uint128 internal constant FUTURE_POOL = 2_471_945_074_011_806_337_512;
    uint256 internal constant STEP = 500 ether;

    struct World {
        uint256 pool; // jackpotWork.budget after the consolidation (bafPoolWei)
        uint256 rounds; // (work.traits - 3) / 2
        uint256 candidateEvents; // BafCandidates logs
        uint256 yieldPre; // yieldAccumulator before the first mining call
        uint256 yieldPost; // yieldAccumulator after the consolidation
        uint256 quarter; // YieldSurplusDistributed share (23% of the surplus)
        uint256 futureAfter; // future pool right after the consolidation
        uint256 calls;
        bool shapeOk;
        uint32[] winners; // winner wallet ID of each award position
        uint256[] amounts; // schedule amount of each position
    }

    bytes32 internal constant ADVANCE = keccak256("Advance(uint8,uint24)");
    bytes32 internal constant CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    bytes32 internal constant SETTLED = keccak256("PoolsSettled(uint24,uint24,uint24,uint256,uint256,uint256,uint256,uint256,uint256)");
    bytes32 internal constant YIELD = keccak256("YieldSurplusDistributed(uint256)");
    bytes32 internal constant SKIM = keccak256("PoolSkimApplied(uint24,uint256,uint256)");

    uint256 internal snap;
    bytes internal gameCode;

    function seedBafScores(uint256 nRounds, uint24 day) external {
        require(msg.sender == address(this), "fixture self-call");
        CenturyBafScores.seedCandidatesR(address(jackpots), address(game), nRounds / 2, nRounds > 48 ? 4 : 1);
        CenturyBafScores.seedHead(address(jackpots), address(coinflip), address(game), day);
    }

    function setUp() public {
        _deployProtocol();
        vm.warp((uint256(DAY - 1) + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_620 + 3 hours);
        bytes memory original = address(game).code;
        vm.etch(address(game), type(CenturyConsolidationSeeder).runtimeCode);
        CenturyConsolidationSeeder(payable(address(game))).seedRounds(WORD, NEXT_POOL, FUTURE_POOL, SEED_ROUNDS);
        vm.etch(address(game), original);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        // Obligations + 100 ETH of actual surplus (50 ETH of it stETH), as in the consolidation fixture.
        vm.deal(address(game), uint256(NEXT_POOL) + FUTURE_POOL + 84.75 ether + uint256(NEXT_POOL) / 400 + uint256(NEXT_POOL) / 200);
        mockStETH.mint(address(game), 50 ether);
        mockVRF.fundSubscription(1, 1 ether);
        _armCenturyWord(WORD, DAY);
        assertEq(game.currentLvl(), 100, "real request pre-increments the level");
        assertEq(game.rngWordForDay(DAY), 0, "the word is fulfilled but not applied");
        this.seedBafScores(SEED_ROUNDS, DAY);
        gameCode = address(game).code;
    }

    function _armCenturyWord(uint256 word, uint24 day) private {
        for (uint24 i = 1; i <= 7; ++i) {
            vm.store(
                address(crapsBattle),
                bytes32(CRAPS_DAY_STAKED_SLOT + uint256((day - i) & 63)),
                bytes32((uint256(day - i) << 232) | (uint256(500_000) << 112) | uint256(1_000_000))
            );
        }
        vm.prank(address(game));
        coinflip.processCoinflipPayouts(0, uint256(keccak256("yesterday")) | 1, day - 1);
        uint256 beforeRequest = mockVRF.lastRequestId();
        for (uint256 calls; mockVRF.lastRequestId() == beforeRequest; ++calls) {
            assertLt(calls, 512, "century request preparation stalled");
            game.mineRun{gas: 12_000_000}(0);
        }
        assertEq(mockVRF.lastRequestId(), beforeRequest + 1, "one real daily request");
        mockVRF.fulfillRandomWords(beforeRequest + 1, word);
        bytes memory original = address(game).code;
        vm.etch(address(game), type(ProtocolBoonDrawSeeder).runtimeCode);
        ProtocolBoonDrawSeeder(address(game)).seedPools(day, word);
        vm.etch(address(game), original);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
    }

    // ------------------------------------------------------------------ probes

    function _bafWork() internal returns (uint8 kind, uint32 count, uint128 pool) {
        vm.etch(address(game), type(CenturyYieldProbe).runtimeCode);
        (kind,, count, pool) = CenturyYieldProbe(payable(address(game))).bafWork();
        vm.etch(address(game), gameCode);
    }

    function _yieldAcc() internal returns (uint256 y) {
        vm.etch(address(game), type(CenturyYieldProbe).runtimeCode);
        y = CenturyYieldProbe(payable(address(game))).yieldAcc();
        vm.etch(address(game), gameCode);
    }

    function _futurePool() internal returns (uint256 f) {
        vm.etch(address(game), type(CenturyYieldProbe).runtimeCode);
        (, f) = CenturyYieldProbe(payable(address(game))).pools();
        vm.etch(address(game), gameCode);
    }

    function _surplus() internal view returns (uint256) {
        return address(game).balance + mockStETH.balanceOf(address(game));
    }

    // ------------------------------------------------------------------ the world

    /// @dev Real mineRun calls from the current state until the BAF award stage has paid every award
    ///      (the miner composes the battle, the consolidation and the award groups into one call at 10M).
    function _run() internal returns (World memory w) {
        w.yieldPre = _yieldAcc();
        Vm.Log[] memory all = new Vm.Log[](0);
        bool sawBaf;
        for (; w.calls < 60; ++w.calls) {
            vm.recordLogs();
            (bool ok, bytes memory why) =
                address(game).call{gas: 10_000_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            if (!ok) {
                emit log_named_uint("mineRun reverted at call", w.calls);
                emit log_named_bytes("revert data", why);
                revert("mineRun reverted");
            }
            string memory seq;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].topics.length == 0) continue;
                bytes32 t0 = logs[i].topics[0];
                if (t0 == ADVANCE) {
                    (uint8 st,) = abi.decode(logs[i].data, (uint8, uint24));
                    seq = string.concat(seq, " ", vm.toString(uint256(st)));
                } else if (t0 == YIELD && logs[i].emitter == address(game)) {
                    w.quarter = abi.decode(logs[i].data, (uint256));
                } else if (t0 == CANDIDATES) {
                    ++w.candidateEvents;
                    sawBaf = true;
                } else if (t0 == SETTLED && logs[i].emitter == address(game)) {
                    (,,, w.futureAfter,, w.yieldPost,,) =
                        abi.decode(logs[i].data, (uint24, uint24, uint256, uint256, uint256, uint256, uint256, uint256));
                }
            }
            emit log_named_string("  mineRun stages", seq);
            if (sawBaf) {
                all = _concat(all, logs);
                (uint8 kind,,) = _bafWork();
                if (kind != 7) {
                    ++w.calls;
                    break;
                }
            }
        }
        require(sawBaf, "the BAF award stage ran");
        w.rounds = w.candidateEvents;
        _positions(all, w);
    }

    function _concat(Vm.Log[] memory a, Vm.Log[] memory b) internal pure returns (Vm.Log[] memory out) {
        out = new Vm.Log[](a.length + b.length);
        for (uint256 i; i < a.length; ++i) out[i] = a[i];
        for (uint256 i; i < b.length; ++i) out[a.length + i] = b[i];
    }

    /// @dev Walks the award events from the first BafCandidates log and recovers each position's winner.
    function _positions(Vm.Log[] memory all, World memory w) internal pure {
        uint256 first = all.length;
        for (uint256 i; i < all.length; ++i) {
            if (all[i].topics.length != 0 && all[i].topics[0] == CANDIDATES) {
                first = i;
                break;
            }
        }
        Vm.Log[] memory tail = new Vm.Log[](all.length - first);
        for (uint256 i; i < tail.length; ++i) tail[i] = all[first + i];
        (BafSchedule.Award[] memory got,) = BafSchedule.awardsOf(tail);
        uint256 n = 2 * w.rounds + 3;
        // A BAF event does not carry the pool and the work record is overwritten by the day's next
        // jackpot start inside the same mining call. The pool is read back from the awards: position 0
        // pays (pool / 2) / rounds in ETH (good to 2 * rounds wei for the walk's thresholds), and the
        // first head award pays floor(pool / 10) / 2 in ETH, so 20 times it is the pool to within 19 wei.
        require(got.length != 0 && got[0].sig == BafSchedule.ETH_SIG, "position 0 pays ETH");
        w.pool = got[0].value * 2 * w.rounds;
        w.winners = new uint32[](n);
        w.amounts = new uint256[](n);
        w.shapeOk = true;
        BafSchedule.Award[] memory want = new BafSchedule.Award[](3);
        uint256 ptr;
        for (uint256 i; i < n; ++i) {
            if (ptr >= got.length) {
                w.shapeOk = false;
                return;
            }
            if (i == 2 * w.rounds) w.pool = got[ptr].value * 20;
            uint32 winner = got[ptr].winner;
            w.winners[i] = winner;
            w.amounts[i] = BafSchedule.amountR(w.pool, i, w.rounds);
            (uint256 k,,) = BafSchedule.expectR(want, 0, w.pool, i, winner, w.rounds);
            if (ptr + k > got.length) {
                w.shapeOk = false;
                return;
            }
            for (uint256 j; j < k; ++j) {
                if (got[ptr + j].sig != want[j].sig || got[ptr + j].winner != winner) w.shapeOk = false;
            }
            ptr += k;
        }
    }

    // ------------------------------------------------------------------ donations

    function _donateStEth(uint256 amount) internal {
        address attacker = address(0xA77AC4E5);
        mockStETH.mint(attacker, amount);
        vm.prank(attacker);
        mockStETH.transfer(address(game), amount);
    }

    function _donateEth(uint256 amount) internal {
        vm.deal(address(game), address(game).balance + amount);
    }

    function _restore() internal {
        vm.revertToState(snap);
        snap = vm.snapshotState();
    }

    function _log(string memory tag, World memory w) internal {
        emit log_string(tag);
        emit log_named_uint("  bafPoolWei", w.pool);
        emit log_named_uint("  rounds", w.rounds);
        emit log_named_uint("  BafCandidates events", w.candidateEvents);
        emit log_named_uint("  positions", w.winners.length);
        emit log_named_uint("  yieldAccumulator before", w.yieldPre);
        emit log_named_uint("  yieldAccumulator after consolidation", w.yieldPost);
        emit log_named_uint("  23% surplus share (YieldSurplusDistributed)", w.quarter);
        emit log_named_uint("  future pool after consolidation", w.futureAfter);
        emit log_named_uint("  mineRun calls", w.calls);
        assertTrue(w.shapeOk, "award events follow the schedule position by position");
    }

    function _equalWinners(World memory a, World memory b) internal pure returns (bool) {
        if (a.winners.length != b.winners.length) return false;
        for (uint256 i; i < a.winners.length; ++i) if (a.winners[i] != b.winners[i]) return false;
        return true;
    }

    // ------------------------------------------------------------------ the test

    function _equalAmounts(World memory a, World memory b) internal pure returns (bool) {
        if (a.amounts.length != b.amounts.length) return false;
        for (uint256 i; i < a.amounts.length; ++i) if (a.amounts[i] != b.amounts[i]) return false;
        return true;
    }

    function _sameDraw(World memory a, World memory w, string memory tag) internal {
        assertEq(w.rounds, a.rounds, string.concat(tag, ": round count"));
        assertEq(w.candidateEvents, a.candidateEvents, string.concat(tag, ": candidate events"));
        assertEq(w.pool, a.pool, string.concat(tag, ": BAF pool"));
        assertEq(w.futureAfter, a.futureAfter, string.concat(tag, ": future pool after the consolidation"));
        assertTrue(_equalWinners(a, w), string.concat(tag, ": winners, position by position"));
        assertTrue(_equalAmounts(a, w), string.concat(tag, ": award amounts"));
        // The split did see the balance: the accumulator keeps 60% of its larger share.
        assertGt(w.quarter, a.quarter, string.concat(tag, ": the yield split read the sent balance"));
        assertApproxEqAbs(w.yieldPost - a.yieldPost, (w.quarter - a.quarter) * 60 / 100, 1,
            string.concat(tag, ": 60% of the split's larger share stays in the accumulator"));
    }

    function test_BalanceSentAfterTheWordLeavesTheCenturyDrawUnchanged() public {
        assertEq(EntropyLib.hash2(RngTags.BAF_GATE, WORD) & 1, 1, "the BAF gate wins for the word");
        snap = vm.snapshotState();

        // World A: nothing is sent.
        World memory a = _run();
        _log("WORLD A (nothing sent)", a);
        assertEq(a.rounds, 48, "A: 48 rounds");
        assertLt(a.pool, STEP, "setup: the pool lands under the first step");
        assertGt(a.quarter, 0, "setup: the level has a yield split");
        // A share of 0.23 * 0.40 * 0.20 = 0.0184 of each wei would lift the pool over the step if
        // the x00 move reached the future pool before the draws.
        uint256 delta = ((STEP - a.pool) * 10_000 / 184) * 105 / 100 + 1;
        emit log_named_uint("sent (gap / 0.0184 + 5%)", delta);
        _restore();

        // World B1: stETH sent by an outsider after the word is public.
        _donateStEth(delta);
        World memory b1 = _run();
        _log("WORLD B1 (stETH sent)", b1);
        _restore();

        // World B2: ETH forced in.
        _donateEth(delta);
        World memory b2 = _run();
        _log("WORLD B2 (ETH forced in)", b2);
        _restore();

        // World C: twenty times as much.
        _donateStEth(delta * 20);
        World memory c = _run();
        _log("WORLD C (twenty times as much stETH)", c);

        _sameDraw(a, b1, "B1");
        _sameDraw(a, b2, "B2");
        _sameDraw(a, c, "C");
    }

    // ------------------------------------------------------------------ where the move lands

    struct Step {
        uint256 yieldAcc;
        uint256 future;
        uint256 pendingFuture;
        bool frozen;
    }

    function _step() internal returns (Step memory s) {
        vm.etch(address(game), type(CenturyYieldProbe).runtimeCode);
        CenturyYieldProbe probe = CenturyYieldProbe(payable(address(game)));
        s.yieldAcc = probe.yieldAcc();
        (, s.future) = probe.pools();
        (, s.pendingFuture) = probe.pending();
        s.frozen = probe.frozen();
        vm.etch(address(game), gameCode);
    }

    /// @notice The x00 move leaves the accumulator for the pending future pool while the pools are
    ///         frozen, and the future pool takes it when the day's lock clears.
    function test_TheCenturyMoveWaitsInThePendingPoolUntilTheUnlock() public {
        Step memory start = _step();
        assertTrue(start.frozen, "setup: the pools are frozen from the daily request");
        Step memory prev = start;
        bool settled;
        bool unlocked;
        uint256 moved;
        for (uint256 calls; calls < 400 && !unlocked; ++calls) {
            vm.recordLogs();
            (bool ok, bytes memory why) =
                address(game).call{gas: 10_000_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            if (!ok) {
                emit log_named_uint("mineRun reverted at call", calls);
                emit log_named_bytes("revert data", why);
                revert("mineRun reverted");
            }
            uint256 quarter;
            uint256 skim;
            bool settledNow;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].topics.length == 0 || logs[i].emitter != address(game)) continue;
                if (logs[i].topics[0] == YIELD) quarter = abi.decode(logs[i].data, (uint256));
                else if (logs[i].topics[0] == SKIM) (, skim) = abi.decode(logs[i].data, (uint256, uint256));
                else if (logs[i].topics[0] == SETTLED) settledNow = true;
            }
            Step memory now_ = _step();
            if (settledNow && !settled) {
                settled = true;
                // The accumulator the move reads: its balance, the yield split's share and the
                // transition's insurance skim of the next pool.
                uint256 beforeMove = start.yieldAcc + quarter + skim;
                moved = beforeMove * 40 / 100;
                emit log_named_uint("moved (40% of the accumulator)", moved);
                assertGt(quarter, 0, "setup: the level has a yield split");
                assertGt(skim, 0, "setup: the transition skims the next pool");
                assertTrue(now_.frozen, "the pools stay frozen through the consolidation");
                assertEq(now_.yieldAcc, beforeMove - moved, "the accumulator gives up exactly the move");
                assertEq(now_.pendingFuture, start.pendingFuture + moved, "the pending future pool takes exactly the move");
            } else if (settled && !now_.frozen) {
                unlocked = true;
                emit log_named_uint("pending future pool before the unlock", prev.pendingFuture);
                assertGe(prev.pendingFuture, moved, "the move is still pending before the unlock");
                assertEq(now_.pendingFuture, 0, "the pending pool is empty after the unlock");
                assertEq(now_.future, prev.future + prev.pendingFuture, "the future pool takes the pending amount at the unlock");
            }
            prev = now_;
        }
        assertTrue(settled, "the consolidation ran");
        assertTrue(unlocked, "the day's lock cleared");
    }
}
