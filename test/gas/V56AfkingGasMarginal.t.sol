// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {OpenVrfRequest} from "../helpers/OpenVrfRequest.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {IGameAfkingModule} from "../../contracts/interfaces/IDegenerusGameModules.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title AFKing marginal measurements and resumable lifecycle witnesses.
/// @notice N versus N-1 measurements are comparative diagnostics, not standalone cold
///         operation proofs. Live admission uses MineFlipGasBounds and caller gas.
///         SubscriberAfkingNativeGas measures complete cold operations and their tails.
///         This suite retains funding/stamp non-vacuity, forced ETH spins, AFKing-first
///         ordering, bounded eviction/resume and gap recovery through the live engine.
contract V56AfkingGasMarginal is DeployProtocol {
    // -------------------------------------------------------------------------
    // Game-resident storage slots (forge inspect DegenerusGame storageLayout)
    // -------------------------------------------------------------------------

    uint256 private constant SUBCURSOR_SLOT = GameSlots.SUB_CURSOR;       // _subCursor (uint16 @ byte 0) + _subOpenCursor (uint16 @ byte 2) + _afkingResetDay (uint24 @ byte 4) + boxCursor (uint48 @ byte 7) + boxReadCount (uint32 @ byte 13)

    /// @dev The packed header slot 0 holds `purchaseStartDay` (uint24 @ byte 0) + `dailyIdx` (uint24 @ byte 3)
    ///      + `rngRequestTime` (uint48 @ byte 6) + `level` (uint24 @ byte 12), per
    ///      `forge inspect DegenerusGame storageLayout`.
    ///      Neither of the first two has a public getter, so the tests read them via vm.load on slot 0.
    uint256 private constant HEADER_SLOT = 0;
    uint256 private constant OFF_PURCHASE_START_DAY = 0; // uint24 @ byte 0
    uint256 private constant OFF_DAILY_IDX = 3;          // uint24 @ byte 3
    uint256 private constant OFF_SUBS_FULLY_PROCESSED = 28; // bool @ byte 28 (afking STAGE drain-complete flag)

    // -------------------------------------------------------------------------
    // Dual-bound + worst-case / measurement constants
    // -------------------------------------------------------------------------

    /// @dev Sizing target for an indivisible operation plus its checkpoint tail.
    uint256 internal constant GAS_TARGET = 10_000_000;

    /// @dev Historical transaction allowance used by bounded progress witnesses.
    uint256 internal constant EIP7825_TX_GAS_CAP = 16_777_216;

    /// @dev A multi-reset stall that remains inside the fourteen-day hard completion timeout.
    uint256 internal constant STALL_DAYS = 8;

    /// @dev Regression-lock LOOSE ceilings — generous bounds over the measured marginals (lootbox buy
    ///      ~7k / ticket buy ~54k / afking open ~70-75k), NOT brittle exact pins. A FUTURE regression (a
    ///      re-introduced per-buy cross-contract storm ~206k, or a cold-ledger walk creeping into the open leg)
    ///      blows these; normal measurement variance stays well under. The gate is a ceiling, not an equality.
    uint256 internal constant REG_LOCK_LOOTBOX_BUY_CEIL = 80_000;  // ~11x the ~7k measured lootbox marginal
    uint256 internal constant REG_LOCK_TICKET_BUY_CEIL = 150_000;  // ~3x the ~54k measured ticket marginal
    uint256 internal constant REG_LOCK_OPEN_CEIL = 200_000;        // ~3x the ~70-75k measured open marginal

    /// @dev N for the two-near-N marginal: measure N vs N−1 from one clean baseline (snapshot/revert). Big
    ///      enough that the funded set + the 2 deploy subs fit the measurement allowance (one advance stamps all in
    ///      the first chunk), so the everything-else of the advance is identical across N and N−1.
    uint256 internal constant N_HI = 24;
    uint256 internal constant N_LO = 23;

    uint256 private constant DRAIN_MAX_ITERATIONS = 60;
    uint256 private constant NATIVE_EVICTION_CALL_GAS = 4_000_000;
    mapping(address => bool) private _nativeEvictionExpected;
    mapping(address => bool) private _nativeEvictionSeen;

    function setUp() public {
        _deployProtocol();
        // Advance one day off the deploy boundary so the day index is a clean, stable index.
        vm.warp(block.timestamp + 1 days);
        vm.deal(address(game), 10_000_000 ether);
        _finishSubscriptionWindow();
    }


    // =========================================================================
    // (a) per-buy LOOTBOX marginal
    // =========================================================================

    /// @notice Measure the extra funded lootbox subscription against the current item reservation.
    function testPerBuyLootboxMarginal() public {
        uint256 snap = vm.snapshotState();
        uint256 gasN = _measureStageAdvanceGas(N_HI, "blMhi_", false);
        vm.revertToState(snap);
        uint256 gasNm1 = _measureStageAdvanceGas(N_LO, "blMlo_", false);

        assertGt(gasN, gasNm1, "per-buy lootbox marginal: N subs cost strictly more than N-1 (the Nth sub did real work)");
        uint256 perBuyLootbox = gasN - gasNm1; // (gas for N − gas for N−1) / 1 — the loop-N-divide MARGINAL

        assertLe(perBuyLootbox, GasBounds.SUBSCRIBER_ITEM_GAS, "lootbox marginal exceeds the current item reservation");
        assertLt(perBuyLootbox, REG_LOCK_LOOTBOX_BUY_CEIL, "per-buy lootbox marginal under the recorded loose ceiling (no cross-contract storm regression)");

        emit log_named_uint("per_buy_lootbox_marginal_gas", perBuyLootbox);
        emit log_named_uint("per_buy_lootbox_gas_n", gasN);
        emit log_named_uint("per_buy_lootbox_gas_n_minus_1", gasNm1);
    }

    // =========================================================================
    // (b) per-buy TICKET marginal — the new minimal-write primitive
    // =========================================================================

    /// @notice Measure the extra funded ticket subscription against the current item reservation.
    function testPerBuyTicketMarginal() public {
        uint256 snap = vm.snapshotState();
        uint256 gasN = _measureStageAdvanceGas(N_HI, "btMhi_", true);
        vm.revertToState(snap);
        uint256 gasNm1 = _measureStageAdvanceGas(N_LO, "btMlo_", true);

        assertGt(gasN, gasNm1, "per-buy ticket marginal: N subs cost strictly more than N-1 (the Nth sub did real work)");
        uint256 perBuyTicket = gasN - gasNm1;

        assertLe(perBuyTicket, GasBounds.SUBSCRIBER_ITEM_GAS, "ticket marginal exceeds the current item reservation");
        assertLt(perBuyTicket, REG_LOCK_TICKET_BUY_CEIL, "per-buy ticket marginal under the recorded loose ceiling (minimal-write primitive intact)");

        emit log_named_uint("per_buy_ticket_marginal_gas", perBuyTicket);
        emit log_named_uint("per_buy_ticket_gas_n", gasN);
        emit log_named_uint("per_buy_ticket_gas_n_minus_1", gasNm1);
    }

    // =========================================================================
    // (c) Per-box marginal against the native open reservation
    // =========================================================================

    /// @notice Measure one additional stamp-day box; complete cold envelopes are covered by the native suite.
    function testPerOpenMarginal() public {
        uint256 snap = vm.snapshotState();
        // SHARED prefix across the N and N-1 runs: each box's boon-roll seed is keccak(stamp-day word, player,
        // amount), all prefix-derived. A shared prefix makes the first N-1 boxes byte-identical between the two
        // runs (same players, same word), so they cancel exactly and the marginal IS one real box's open cost
        // (always positive). Distinct hi/lo prefixes would roll different boons in each run -> the marginal
        // becomes a noisy difference of two unequal box-cost sums that can go negative on seed variance.
        uint256 gasN = _measureOpenLegGas(N_HI, "opM_");
        vm.revertToState(snap);
        uint256 gasNm1 = _measureOpenLegGas(N_LO, "opM_");

        assertGt(gasN, gasNm1, "per-open marginal: N opens cost strictly more than N-1 (the Nth box materialized)");
        uint256 perOpen = gasN - gasNm1; // (gas for N − gas for N−1) / 1 — the loop-N-divide MARGINAL

        emit log_named_uint("per_open_marginal_gas", perOpen);
        emit log_named_uint("per_open_gas_n", gasN);
        emit log_named_uint("per_open_gas_n_minus_1", gasNm1);
        // A marginal can detect regressions but does not include a complete cold
        // call and return tail; the native suite measures that envelope directly.
        assertLe(perOpen, GasBounds.AFKING_OPEN_GAS, "per-open marginal fits the declared AFKING checkpoint bound");
        assertLt(perOpen, REG_LOCK_OPEN_CEIL, "per-open afking marginal under the recorded loose ceiling (uniform O(1) open intact)");
        assertLe(GasBounds.AFKING_OPEN_GAS + GasBounds.AFKING_TAIL_GAS, GAS_TARGET, "AFKING checkpoint bound inside the 10M chunk limit");
    }

    // =========================================================================
    // (d) per-EVICT-finalize marginal — the heavier in-stage branch
    // =========================================================================

    /// @notice Measure one additional funding expiry, including its quest finalization.
    function testEvictFinalizeMarginal() public {
        uint256 snap = vm.snapshotState();
        uint256 gasN = _measureEvictStageGas(N_HI, "evHi_", false);
        vm.revertToState(snap);
        uint256 gasNm1 = _measureEvictStageGas(N_LO, "evLo_", false);

        assertGt(gasN, gasNm1, "per-evict marginal: N evicting subs cost strictly more than N-1");
        uint256 perEvict = gasN - gasNm1;
        assertLe(perEvict, GasBounds.SUBSCRIBER_ITEM_GAS, "eviction marginal exceeds the current item reservation");
        assertLt(perEvict, 400_000, "eviction marginal is a bounded O(1) (no magnitude scaling)");

        emit log_named_uint("per_evict_finalize_marginal_gas", perEvict);
    }


    // =========================================================================
    // (f) Logical resume: each first unit fits; elapsed resets create no extra rounds.
    // =========================================================================

    function testLogicalResumePerCheckpointCeilingWithoutBackfill() public {
        address[] memory subs = _setupFundedSubs(N_HI, "logical_resume_", 5 ether, false);
        _settleClean(uint256(keccak256("logical_resume_clean")) | 1);
        _finishReadConsumers();
        uint24 previous = game.currentDayView_g542950();
        uint24 oldWall = game.currentWallDayView();
        uint32 purchaseBaseline = _purchaseStartDay();
        (bool complete,, uint48 completedAt) = game.dailySessionState();
        assertTrue(complete, "stall begins after final daily completion");

        vm.warp(vm.getBlockTimestamp() + STALL_DAYS * 1 days);
        assertEq(game.currentDayView_g542950(), previous, "calendar stalls cannot create logical rounds");
        assertEq(game.currentWallDayView(), oldWall + STALL_DAYS);
        assertFalse(game.livenessTriggered(), "eight days remain inside the hard timeout");
        uint256 peak;
        for (uint256 i; i < 500 && game.currentDayView_g542950() == previous; ++i) {
            uint256 used = _logicalResumeStep();
            if (used > peak) peak = used;
        }
        uint24 requested = previous + 1;
        assertEq(game.currentDayView_g542950(), requested, "resume accepts exactly the next round");
        assertTrue(_subsFullyProcessed(), "all subscribers are stamped before requesting");
        assertTrue(game.rngLocked());
        uint48 atRequest;
        (complete,, atRequest) = game.dailySessionState();
        assertFalse(complete, "request does not certify completion");
        assertEq(atRequest, completedAt);
        assertEq(_purchaseStartDay(), purchaseBaseline, "stall grants no purchase-age extension");
        assertEq(rngWordByDay(requested), 0, "no result before the callback");
        uint256 requestId = mockVRF.lastRequestId();
        uint256 word = uint256(keccak256("logical_resume_word")) | 1;
        _fulfillPending(word);
        for (uint256 i; i < 2000; ++i) {
            (complete,,) = game.dailySessionState();
            if (complete) break;
            uint256 used = _logicalResumeStep();
            if (used > peak) peak = used;
            assertEq(game.currentDayView_g542950(), requested, "all consumers use the one requested round");
        }
        (complete,,) = game.dailySessionState();
        assertTrue(complete, "the full normal chain finishes at bounded checkpoints");
        assertEq(mockVRF.lastRequestId(), requestId, "no calendar-debt request");
        assertEq(rngWordByDay(requested), word, "every consumer shares the committed word");
        (uint16 percent,) = coinflip.getCoinflipDayResult(requested);
        assertGt(percent, 0, "the actual requested flip resolves");
        (percent,) = coinflip.getCoinflipDayResult(requested + 1);
        assertEq(percent, 0, "no synthetic next-day flip");
        assertEq(_purchaseStartDay(), purchaseBaseline);
        emit log_named_uint("logical_resume_subscribers", subs.length);
        emit log_named_uint("logical_resume_peak_first_unit_gas", peak);
    }

    function _logicalResumeStep() private returns (uint256 used) {
        uint256 beforeGas = gasleft();
        game.mineRun{gas: EIP7825_TX_GAS_CAP}(type(uint32).max);
        used = beforeGas - gasleft();
        assertLe(used, GAS_TARGET, "each indivisible resume checkpoint fits the existing 10M target");
    }

    // =========================================================================
    // (g) residual R1 — cold eviction against the native subscriber item reservation
    // =========================================================================

    /// @notice The production worker admits complete items from caller-supplied gas.
    ///         Calibrate actual cold eviction work against its named item reservation. An unfunded
    ///         self-sub may attempt stETH and fail before the ordinary eviction.
    function testResidualR1StageWeightModelFidelity() public {
        uint256 snap = vm.snapshotState();

        // The funding-kill finalize iter (the heavier in-stage finalize branch), measured COLD
        // (vm.cool first-touch) — the realistic daily-advance regime where a killed sub's slots are cold (it
        // was funded/stamped on a prior tx). This is the regime the binding all-evict chunk actually runs in.
        uint256 coldEvN = _measureEvictStageGas(N_HI, "r1evHi_", true);
        vm.revertToState(snap);
        uint256 coldEvNm1 = _measureEvictStageGas(N_LO, "r1evLo_", true);
        require(coldEvN > coldEvNm1, "R1: the Nth cold evicting sub did real work");
        uint256 coldPerEvict = coldEvN - coldEvNm1;

        emit log_named_uint("r1_cold_per_evict_marginal_gas", coldPerEvict);
        emit log_named_uint("r1_native_item_reservation_gas", GasBounds.SUBSCRIBER_ITEM_GAS);

        // The measured marginal is an independent check of the safety floor used
        // by MineFlipGas.canRun. The full-stipend hostile-failure cases are covered
        // separately in AfkingStethGas.t.sol; this is ordinary no-allowance expiry.
        assertLe(coldPerEvict, GasBounds.SUBSCRIBER_ITEM_GAS, "R1: cold eviction fits its native item reservation");
        assertLt(coldPerEvict, 200_000, "R1: cold evict marginal is a bounded O(1)");
        assertLe(GasBounds.SUBSCRIBER_ITEM_GAS + GasBounds.SUBSCRIBER_TAIL_GAS + MineFlipGas.CHECK_RESERVE,
            10_000_000, "R1: item and checkpoint meet the chunk sizing guideline");

        // Derive conservative throughput from reservations. Actual cheap expirations can admit more items;
        // the LIVE test independently checks progress and correct resumption.
        uint256 fixedEvictOverhead = coldEvN > coldPerEvict * N_HI ? coldEvN - coldPerEvict * N_HI : 0;
        uint256 fixedReservation = fixedEvictOverhead + GasBounds.SUBSCRIBER_TAIL_GAS + MineFlipGas.CHECK_RESERVE;
        assertLt(fixedReservation, NATIVE_EVICTION_CALL_GAS, "R1: caller budget leaves room for subscriber work");
        uint256 conservativelyFundedItems = (NATIVE_EVICTION_CALL_GAS - fixedReservation) / GasBounds.SUBSCRIBER_ITEM_GAS;
        assertGt(conservativelyFundedItems, 0, "R1: bounded caller budget admits whole items");
        emit log_named_uint("r1_conservatively_funded_items", conservativelyFundedItems);
    }


    // =========================================================================
    // (i) Forced ETH-spin box marginal
    // =========================================================================

    /// @notice Force each stamp-day box to take the ETH-spin branch and check its marginal.
    function testResidualR3ForcedEthSpinBoxMarginal() public {
        // A box always opens in the session of its own stamp day (the next request waits for every read
        // consumer, and only today's/yesterday's words are retained); each box is one AFKing checkpoint
        // admitted under AFKING_OPEN_GAS. The worst case: every box FORCED to the
        // ETH-spin (roll 19), which credits ETH and may recirc a winning payout into a fresh box (the
        // deepest single-box work), measured as the N vs N-1 marginal against the declared bound.
        uint256 snap = vm.snapshotState();
        (uint256 gasN, uint256 ethSpins) = _forceEthSpinSession(N_HI, "r3eth_");
        vm.revertToState(snap);
        (uint256 gasLo, uint256 spinsLo) = _forceEthSpinSession(12, "r3eth_");
        assertEq(spinsLo, 12, "R3: every low-run box rolled the ETH-spin");
        // One box's difference is smaller than the session's call-to-call variation, so the per-box
        // cost is the mean over the 12 extra boxes.
        uint256 perBox = (gasN - gasLo) / (N_HI - 12);

        emit log_named_uint("r3_forced_eth_spin_session_gas_n", gasN);
        emit log_named_uint("r3_forced_eth_spin_count", ethSpins);
        emit log_named_uint("r3_forced_eth_spin_per_box_gas", perBox);

        // Non-vacuity: every box actually took the ETH-spin path (proves the worst-case forcing worked).
        assertEq(ethSpins, N_HI, "R3: every forced box rolled the ETH-spin (the heaviest outcome)");
        // Per-chunk: the heaviest single box fits its declared checkpoint bound.
        assertLe(perBox, GasBounds.AFKING_OPEN_GAS, "R3: a forced ETH-spin box fits the declared AFKING checkpoint bound");
    }

    /// @dev `m` funded lootbox subs whose next-day box rolls the ETH-spin under the session word: the
    ///      seed is hash4(sessionWord, walletId, AFKING_BOX_TAG, stampDay) and the roll uint16(seed >> 40)
    ///      % 20 == 19, so wallet IDs are brute-forced against the chosen word (no nudges in this fixture,
    ///      so the session word is the delivered word) and the known next stamp day: each candidate is
    ///      registered for its ID, and the non-rolling ones stay plain registered wallets. Returns the
    ///      stamp day's session gas and the count of first-level ETH-type BoxSpin events.
    function _forceEthSpinSession(uint256 m, string memory prefix) internal returns (uint256 sessionGas, uint256 ethSpins) {
        uint256 word = uint256(keccak256(abi.encodePacked(prefix, "w"))) | 1;
        uint32 day = _logicalDay() + 1;
        address[] memory subs = new address[](m);
        uint256 found;
        for (uint256 k; found < m; ++k) {
            require(k < 50_000, "fixture: ETH-spin players");
            address who = makeAddr(string(abi.encodePacked(prefix, vm.toString(k))));
            uint256 seed = uint256(keccak256(abi.encode(uint256(13), word, uint256(_giveWalletId(who)))));
            if (uint16(seed >> 40) % 20 == 19) subs[found++] = who;
        }
        for (uint256 i; i < m; ++i) {
            uint256 seat = _grantSeat(subs[i]);
            _fundAfkingFor(subs[i], 5 ether);
            vm.prank(subs[i]);
            game.subscribe(0, false, 1, seat);
        }
        _stampNewDay(word);
        require(_logicalDay() == day && GameSlotKeys.pendingBoxCount(address(game)) >= m, "fixture: the forced boxes are stamped for the predicted day");
        vm.recordLogs();
        sessionGas = _sessionGas(word);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        bytes32 boxSpinSig = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == boxSpinSig) {
                (uint64 betId, , , ) = abi.decode(logs[i].data, (uint64, uint256, uint256, uint256));
                // Count only the forced stamp's spin ID, excluding the unrelated human boxes.
                uint32 playerId = uint32(uint256(logs[i].topics[1]));
                uint256 seed = uint256(keccak256(abi.encode(uint256(13), word, uint256(playerId))));
                uint256 spinSeed = uint256(keccak256(abi.encode(uint256(17), seed)));
                uint64 expected = uint64((uint256(1) << 63) | (uint256(2) << 60) | (spinSeed & ((uint256(1) << 60) - 1)));
                if (betId == expected) ++ethSpins;
            }
        }
        for (uint256 i; i < m; ++i) require(!_isPending(subs[i]), "fixture: each forced box opened");
    }

    // =========================================================================
    // (k) the engine's box stages: afking-first + bounded drain + selector isolation
    // =========================================================================

    /// @notice (a) afking-first ordering: with both backlogs populated, mineFlip's first action is the
    ///         AFKing stage, which drains the afking backlog before the human-box stage runs with the
    ///         remaining allowance.
    function testLive01AfkingFirstOrdering() public {
        // The engine serves the session's consumer stages (AFKing, then human boxes), so the fixture
        // stops at the AFKing stage with the subject still pending (padding subs ahead in the ring).
        _setupFundedSubs(AFKING_PADS, "v_pad_", 5 ether, false);
        // AFKING backlog: a funded lootbox sub gets a stamped box.
        address afk = makeAddr("v_afk");
        uint256 seat = _grantSeat(afk);
        _fundAfkingFor(afk, 5 ether); // fund BEFORE subscribe
        vm.prank(afk);
        game.subscribe(0, false, 1, seat);

        // HUMAN backlog: a real lootbox buyer queues a box entry on the human path (boxQueue), committed by
        // the same daily request as the afking stamp. Bought after the reset, while that request is due,
        // so no mid-day request can take it first.
        address human = makeAddr("v_human");
        vm.deal(human, 5 ether);
        _openNewDay(0xA0F1);
        vm.prank(human);
        game.purchaseOrderFor{value: 1.01 ether}(0, 400, BoxOrderLib.boCustom(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        _requestNewDay();
        address[] memory subject = new address[](1);
        subject[0] = afk;
        _toAfkingStageWithPending(subject, 0xA0F2);

        // One unbounded engine call: enough for BOTH the afking box AND the human box.
        assertEq(game.nextMinerAction(), uint8(DegenerusGameStorage.MinerAction.Afking), "the AFKing stage is the engine's next work");
        vm.recordLogs();
        vm.prank(makeAddr("v_opener"));
        game.mineRun(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_minerFirstAction(logs), uint8(DegenerusGameStorage.MinerAction.Afking), "afking-first -- the call opened with the AFKing stage");

        // Afking-first: the afking box opened (no longer pending).
        assertFalse(_isPending(afk), "afking-first -- the afking box opened by the engine");
        // The human leg ran with the REMAINING allowance: every box roll emits one settlement record.
        uint32 humanId = game.walletIdOf_g3120(human);
        bytes32 opened = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
        bytes32 spin = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
        uint256 humanSettled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] != opened && logs[i].topics[0] != spin) continue;
            if (uint32(uint256(logs[i].topics[1])) == humanId) ++humanSettled;
        }
        assertGt(humanSettled, 0, "the human box opened with the remaining allowance");
    }

    /// @notice (b) repeated bounded mineFlip calls fully DRAIN a multi-box afking backlog (no stuck box).
    ///         Uses tiny per-call budgets so the drain genuinely spans multiple bounded calls.
    function testLive01DrainAfkingBacklogBounded() public {
        uint256 n = 8;
        // Stop at the session's AFKing stage with the subjects pending (padding subs ahead in the ring).
        _setupFundedSubs(AFKING_PADS, "vd_pad_", 5 ether, false);
        address[] memory subs = _setupFundedSubs(n, "vd_", 5 ether, false);
        _stampNewDay(0xB0F1);

        _toAfkingStageWithPending(subs, 0xB0F2);
        // Drain in tiny bounded engine chunks. The AFKing stage drains the afking backlog first, then the
        // human-box stage the sealed cohort's human orders — a 1.5M allowance admits AFKing opens but can
        // never admit a human entry, so the bounded phase ends after a few consecutive chunks open none of
        // the subjects' boxes (a refused chunk opens nothing).
        uint256 totalOpened;
        uint256 zeroStreak;
        for (uint256 c; c < 80; ++c) {
            uint256 before = _openedCount(subs);
            vm.prank(makeAddr(string(abi.encodePacked("vd_op_", vm.toString(c)))));
            (bool ok,) = address(game).call{gas: 1_500_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            uint256 op = ok ? _openedCount(subs) - before : 0;
            totalOpened += op;
            if (op == 0) {
                if (++zeroStreak >= 3) break;
            } else {
                zeroStreak = 0;
            }
        }
        // Finish whatever the tiny chunks left — the drained-state assertions below need the
        // genuinely-dry state.
        uint256 beforeFinish = _openedCount(subs);
        vm.startPrank(makeAddr("vd_finish"));
        _mineAll(64);
        vm.stopPrank();
        totalOpened += _openedCount(subs) - beforeFinish;

        // (b) the whole afking backlog DRAINED — every sub's box opened (no longer pending),
        // no stuck box.
        assertEq(_openedCount(subs), n, "repeated bounded mineFlip calls fully drained the afking backlog (no stuck box)");

        emit log_named_uint("live01_total_opened", totalOpened);
    }

    /// @notice (e) selector isolation: the Game exposes no standalone selector for the AFKing stage
    ///         worker (runAfkingWork_g8553); it reaches Game storage only through mineFlip's delegatecall.
    function testLive01AfkingWorkerSelectorIsolation() public {
        (bool ok,) = address(game).call(abi.encodeCall(IGameAfkingModule.runAfkingWork_g8553, (1_000_000)));
        assertFalse(ok, "the Game refuses a direct AFKing worker call");
    }

    // =========================================================================
    // Internal helpers (new-design driving harness)
    // =========================================================================

    /// @dev Drive a new-day STAGE advance over N grounded subs that all FUNDING-KILL this cycle (their
    ///      afkingFunding bucket drained to 0 after signup, so the STAGE cannot fund the purchase and each
    ///      routes through _finalizeAfking + swap-pop — SubscriptionExpired reason 1). Returns the
    ///      bracketed advance gas. Both runs from one clean baseline. With `cold`, game storage is
    ///      vm.cool'd before the advance so each killed sub's cross-contract finalize is a cold first-touch.
    function _measureEvictStageGas(uint256 n, string memory prefix, bool cold) internal returns (uint256 advGas) {
        _prepareNativeEvictionCohort(n, prefix);
        uint256 preCount = _subscriberCount();
        require(preCount >= n, "fixture: N funding-killable subs in the set");

        if (cold) vm.cool(address(game));
        uint256 gasBefore = gasleft();
        game.mineRun(0);
        advGas = gasBefore - gasleft();

        require(_subscriberCount() < preCount, "evict non-vacuity: the stage funding-killed subs");
    }


    // =========================================================================
    // Driving harness (ported + extended)
    // =========================================================================

    /// @dev Measure a fresh-state new-day advance whose STAGE processes N funded LOOTBOX subs, returning the
    ///      bracketed advance gas. Settles to a clean baseline FIRST (so a prior measurement's unfulfilled
    ///      RNG cannot leave the game rngLocked). The small cohort fits the supplied gas, so one advance stamps
    ///      the whole set in the first chunk; the everything-else of the advance (empty ticket queue) is
    ///      identical across N and N−1 — the (gasN − gasNm1) difference isolates the Nth sub's STAGE cost.
    function _measureStageAdvanceGas(uint256 n, string memory prefix, bool isTicket)
        internal
        returns (uint256 advGas)
    {
        _settleClean(uint256(keccak256(abi.encodePacked(prefix, "base"))) | 1);
        address[] memory subs = _setupFundedSubs(n, prefix, 5 ether, isTicket);
        uint32 endpointBefore = _endpoint();
        uint256 pendingBefore = GameSlotKeys.pendingBoxCount(address(game));

        _warpToNextDay();
        require(game.advanceDue(), "fixture: advanceDue on the new day");
        uint256 gasBefore = gasleft();
        game.mineRun(0);
        advGas = gasBefore - gasleft();

        // Non-vacuity: the pass completed and every measured lootbox sub bought its box.
        require(_endpoint() > endpointBefore, "marginal non-vacuity: the pass completed");
        if (!isTicket) require(GameSlotKeys.pendingBoxCount(address(game)) >= pendingBefore + n, "marginal non-vacuity: each funded sub stamped a box");
    }

    /// @dev Finish pending read consumers, then warp one day so the next advance is due.
    function _warpToNextDay() internal {
        _finishReadConsumers();
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    /// @dev Measure the afking open-leg gas over N freshly-stamped + ready LOOTBOX afking boxes, returning
    ///      the bracketed `mineFlip()` open-leg gas. The 2 deploy subs add a CONSTANT 2 ready boxes to BOTH
    ///      the N and N−1 measurements, so they cancel in the (gasN − gasNm1) difference — the marginal
    ///      isolates exactly one box. Each call stamps N subs (new-day STAGE), lands the stamp-day word,
    ///      settles clean (so mineFlip routes to OPEN), opens all.
    function _measureOpenLegGas(uint256 n, string memory prefix) internal returns (uint256 openGas) {
        address[] memory subs = _setupFundedSubs(n, prefix, 5 ether, false);
        // The boxes open in the session of their stamp day (its AFKing consumer step), so the open leg
        // is measured as that whole session's keeper gas; N and N-1 differ by exactly one open.
        uint256 word = uint256(keccak256(abi.encodePacked(prefix, "word"))) | 1;
        _stampNewDay(word);
        uint32 stampDay = _logicalDay();
        require(_endpoint() == stampDay, "fixture: subs stamped for the new day");
        for (uint256 i; i < n; ++i) {
            require(_isPending(subs[i]), "marginal pre: each box queued");
        }

        openGas = _sessionGas(word);
        require(rngWordByDay(stampDay) != 0, "fixture: stamp-day word landed");

        for (uint256 i; i < n; ++i) {
            require(!_isPending(subs[i]), "marginal non-vacuity: each box opened");
        }
    }

    /// @dev Finish the current day, then open a NEW day up to its daily request: the subscriber STAGE
    ///      stamps each funded sub's box for that day and the request commits the day's word, left
    ///      undelivered (the boxes stay pending until the session's AFKing consumer step opens them).
    function _stampNewDay(uint256 vrfWord) internal {
        _openNewDay(vrfWord);
        _requestNewDay();
    }

    /// @dev Finish the current day and its read consumers, then warp to the next one.
    function _openNewDay(uint256 vrfWord) internal {
        _settleGame(vrfWord ^ 0xF00D);
        _warpToNextDay();
    }

    /// @dev Run the engine until the open day's daily request is in flight.
    function _requestNewDay() internal {
        uint256 before = mockVRF.lastRequestId();
        for (uint256 i; i < DRAIN_MAX_ITERATIONS && mockVRF.lastRequestId() == before; ++i) game.mineRun(0);
        require(mockVRF.lastRequestId() > before, "fixture: the new day's request is in flight");
    }

    /// @dev Deliver the in-flight request's word and run its whole session (daily work, then the read
    ///      consumers, the AFKing opens among them) to completion; returns the summed keeper gas. N and
    ///      N-1 runs share everything but the Nth box, so their difference is one box's open cost.
    function _sessionGas(uint256 vrfWord) internal returns (uint256 total) {
        _fulfillPending(vrfWord);
        // The session ends when no engine work remains. A shut Craps window arms a mid-day request in
        // the closing call; it only waits for its word (no work), and is not part of this session.
        for (uint256 i; i < 200 && game.advanceDue(); ++i) {
            uint256 g0 = gasleft();
            game.mineRun(0);
            total += g0 - gasleft();
        }
        require(!game.advanceDue() && !game.rngLocked(), "fixture: the session completed");
    }

    function _allPending(address[] memory subs) internal view returns (bool) {
        for (uint256 i; i < subs.length; ++i) if (!_isPending(subs[i])) return false;
        return true;
    }

    /// @dev Deliver the in-flight word and advance with bounded allowances until the session's AFKing
    ///      stage (rngConsumerStage_g379 2) is open with every subject box still pending. The engine admits
    ///      chunks while the allowance covers the next declared bound, so the call that finishes the
    ///      daily work opens queue-head boxes with its spare gas: padding subs ahead of the subjects in
    ///      the ring absorb that, and a step reaching a subject is replayed with a smaller allowance.
    function _toAfkingStageWithPending(address[] memory subjects, uint256 vrfWord) internal {
        _fulfillPending(vrfWord);
        for (uint256 i; i < 200 && game.rngConsumerStage_g379() != 2; ++i) {
            uint256 snap = vm.snapshotState();
            bool stepped;
            for (uint256 g = 9_000_000; g >= 400_000 && !stepped; g -= 100_000) {
                try game.mineRun{gas: g}(0) {
                    if (_allPending(subjects)) stepped = true;
                    else require(vm.revertToState(snap), "snapshot");
                } catch {
                    require(vm.revertToState(snap), "snapshot");
                }
            }
            require(stepped, "fixture: a bounded allowance stops at the AFKing stage");
        }
        require(game.rngConsumerStage_g379() == 2, "fixture: the AFKing stage is open");
        require(_allPending(subjects), "fixture: every subject box pending at the AFKing stage");
    }

    uint256 internal constant AFKING_PADS = 100;

    function _settleGame(uint256 vrfWord) internal {
        for (uint256 d; d < DRAIN_MAX_ITERATIONS; d++) {
            // Fulfill any in-flight request FIRST (before advancing) — a stamping advance can leave the game
            // rngLocked with an unfilled word, and mineFlip() would revert RngNotReady if called while the
            // word is 0. A trailing mid-day request (a shut Craps window arms one) waits the same way and
            // reports no advance work, so it is answered before the idle check.
            _fulfillPending(vrfWord);
            if (!game.advanceDue() && !game.rngLocked()) break;
            game.mineRun(0);
        }
    }

    /// @dev Settle to a required clean (`!advanceDue && !rngLocked`) state.
    function _settleClean(uint256 vrfWord) internal {
        for (uint256 d; d < 240; d++) {
            _fulfillPending(vrfWord);
            if (!game.advanceDue() && !game.rngLocked()) return;
            game.mineRun(0);
        }
        require(!game.advanceDue() && !game.rngLocked(), "fixture: settled to a clean state");
    }

    /// @dev Fulfill the latest pending mock-VRF request (idempotent — no-op if already fulfilled / none).
    function _fulfillPending(uint256 vrfWord) internal {
        OpenVrfRequest.answer(mockVRF, vrfWord);
    }

    // ---- Subscriber reads ----

    /// @dev True while `who` holds an unopened box of the current cohort.
    function _isPending(address who) internal view returns (bool) {
        return GameSlotKeys.afkingBoxPending(address(game), game.walletIdOf_g3120(who));
    }

    /// @dev The last day whose subscriber pass completed.
    function _endpoint() internal view returns (uint32) {
        uint256 p = uint256(vm.load(address(game), bytes32(GameSlots.AFKING_ENDPOINT_DAY)))
            >> (8 * GameSlots.AFKING_ENDPOINT_DAY_OFFSET);
        return uint32(p & 0xFFFFFF);
    }

    /// @dev `who`'s lane word in the subscriber set (0 when not a member).
    function _laneOf(address who) internal view returns (uint256 lane) {
        (lane,) = GameSlotKeys.subLane(address(game), game.walletIdOf_g3120(who));
    }

    /// @dev Read `purchaseStartDay` (slot 0 byte 0, uint24) — the death-clock anchor.
    function _purchaseStartDay() internal view returns (uint32) {
        uint256 p = uint256(vm.load(address(game), bytes32(uint256(HEADER_SLOT)))) >> (OFF_PURCHASE_START_DAY * 8);
        return uint32(p & 0xFFFFFF);
    }

    /// @dev Read `dailyIdx` (slot 0 byte 3, uint24) — the logical day index, advanced by the daily request.
    function _dailyIdx() internal view returns (uint32) {
        uint256 p = uint256(vm.load(address(game), bytes32(uint256(HEADER_SLOT)))) >> (OFF_DAILY_IDX * 8);
        return uint32(p & 0xFFFFFF);
    }

    /// @dev Read `subsFullyProcessed` (slot 0 byte 28, bool) — set once the afking STAGE drains the funded
    ///      set for the cycle.
    function _subsFullyProcessed() internal view returns (bool) {
        return ((uint256(vm.load(address(game), bytes32(uint256(HEADER_SLOT)))) >> (OFF_SUBS_FULLY_PROCESSED * 8)) & 0xFF) != 0;
    }

    /// @dev Read the STAGE cursor `_subCursor` (slot 56, byte 0, uint16) — advances across admitted subscribers on a
    ///      full chunk.
    function _subCursor() internal view returns (uint256) {
        return uint256(vm.load(address(game), bytes32(uint256(SUBCURSOR_SLOT)))) & 0xFFFF;
    }

    /// @dev How many of `subs` have opened their box for `stampDay`.
    function _openedCount(address[] memory subs) internal view returns (uint256 c) {
        for (uint256 i; i < subs.length; ++i) if (!_isPending(subs[i])) ++c;
    }

    /// @dev The first action of the single mineFlip recorded in `logs` (MinerWork.firstAction).
    function _minerFirstAction(Vm.Log[] memory logs) internal view returns (uint8 first) {
        bytes32 sig = keccak256("MinerWork(address,uint8,uint256,uint256)");
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics.length != 0 && logs[i].topics[0] == sig) {
                (first,,) = abi.decode(logs[i].data, (uint8, uint256, uint256));
                ++seen;
            }
        }
        assertEq(seen, 1, "one MinerWork per mineFlip");
    }

    /// @dev Read the DAY-keyed afking word `_recordedDailyWord(day)` (the open leg's seed + readiness gate).
    function rngWordByDay(uint32 day) internal view returns (uint256) {
        return RecyclingState.dailyWord(address(game), uint24(day));
    }

    /// @dev The simulated day index the next advance stamps with — read in-context via the game's view
    ///      (`currentDayView_g542950()` == `_wallDayAt(block.timestamp)`, the exact `processDay` the STAGE
    ///      stamps with).
    function _logicalDay() internal view returns (uint32) {
        return game.currentDayView_g542950();
    }

    // =========================================================================
    // (m) cold marginal ceilings (vm.cool first-touch)
    // =========================================================================

    /// @notice Funded buys with cooled game storage (the realistic daily advance) stay bounded per subscriber.
    function testColdMarginalCalibration() public {
        uint256 snap = vm.snapshotState();

        uint256 lN = _measureStageAdvanceGasCold(N_HI, "cdlbHi_", false);
        vm.revertToState(snap);
        uint256 lNm1 = _measureStageAdvanceGasCold(N_LO, "cdlbLo_", false);
        require(lN > lNm1, "cold-calib: the Nth cold lootbox sub did real work");
        uint256 coldLootbox = lN - lNm1;
        vm.revertToState(snap);
        uint256 tN = _measureStageAdvanceGasCold(N_HI, "cdtkHi_", true);
        vm.revertToState(snap);
        uint256 tNm1 = _measureStageAdvanceGasCold(N_LO, "cdtkLo_", true);
        require(tN > tNm1, "cold-calib: the Nth cold ticket sub did real work");
        uint256 coldTicket = tN - tNm1;

        emit log_named_uint("cold_lootbox_marginal_gas", coldLootbox);
        emit log_named_uint("cold_ticket_marginal_gas", coldTicket);
        assertLt(coldLootbox, 200_000, "cold-calib: cold lootbox marginal is a bounded O(1)");
        assertLt(coldTicket, 200_000, "cold-calib: cold ticket marginal is a bounded O(1)");
    }

    /// @dev COLD variant of _measureStageAdvanceGas: identical setup, but vm.cool's the game storage right
    ///      before the bracketed advance so the STAGE reads each sub's Sub slot + afkingFunding entry as a COLD
    ///      first-touch (the realistic daily advance — subs funded/stamped on a prior tx). The marginal isolates
    ///      the Nth sub's COLD STAGE cost, the regime the native subscriber reservation must cover.
    function _measureStageAdvanceGasCold(uint256 n, string memory prefix, bool isTicket)
        internal
        returns (uint256 advGas)
    {
        _settleClean(uint256(keccak256(abi.encodePacked(prefix, "base"))) | 1);
        address[] memory subs = _setupFundedSubs(n, prefix, 5 ether, isTicket);
        uint32 endpointBefore = _endpoint();
        uint256 pendingBefore = GameSlotKeys.pendingBoxCount(address(game));

        _warpToNextDay();
        require(game.advanceDue(), "fixture: advanceDue on the new day");
        vm.cool(address(game)); // re-cold all game storage -> each Sub slot is a cold first-touch in the STAGE
        uint256 gasBefore = gasleft();
        game.mineRun(0);
        advGas = gasBefore - gasleft();

        require(_endpoint() > endpointBefore, "cold marginal non-vacuity: the pass completed");
        if (!isTicket) require(GameSlotKeys.pendingBoxCount(address(game)) >= pendingBefore + n, "cold marginal non-vacuity: each funded sub stamped a box");
    }

    /// @dev Exercise native admission through the real router. A deliberately small
    ///      call must defer, then bounded calls must evict every unpaid subscriber
    ///      exactly once while preserving the untouched records behind each checkpoint.
    ///      The caller chooses the gas envelope; there is no fixed 312-item batch.
    function test_AllEvictSaturatedChunk_LIVE_Measured() public {
        uint256 count = 320;
        address[] memory players = _prepareNativeEvictionCohort(count, "liveAllEv_");
        uint256 protocolMembers = _subscriberCount() - count;
        bytes32[] memory originalSubs = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            _nativeEvictionExpected[players[i]] = true;
            originalSubs[i] = _nativeSubWord(players[i]);
            assertTrue(originalSubs[i] != bytes32(0), "fixture: every ordinary subscriber has a live record");
            assertFalse(_isPending(players[i]), "fixture: no pending paid box");
        }

        // Even before retaining the router's own boundary/return gas this is
        // below a complete worker item. It must not let a caller buy an eviction
        // by starving an otherwise admitted optional token pull.
        uint256 insufficient = GasBounds.SUBSCRIBER_ITEM_GAS + GasBounds.SUBSCRIBER_TAIL_GAS
            + MineFlipGas.CHECK_RESERVE - 1;
        vm.recordLogs();
        vm.cool(address(game));
        game.mineRun{gas: insufficient}(0);
        assertEq(_recordNativeEvictions(vm.getRecordedLogs()), 0, "LIVE: no eviction before complete-item admission");
        assertEq(_subscriberCount(), count + protocolMembers);
        _assertNativeEvictionCheckpoint(players, originalSubs);

        uint256 totalEvicted;
        uint256 calls;
        uint256 peak;
        // Reserve two outer boundary/return envelopes conservatively as well as
        // the worker tail; the remaining named item reservations must do useful
        // work, not merely return successfully under the caller's gas limit.
        uint256 guaranteedItems = (NATIVE_EVICTION_CALL_GAS
            - 2 * (GasBounds.ENGINE_BOUNDARY + GasBounds.ENGINE_RETURN)
            - GasBounds.SUBSCRIBER_TAIL_GAS - MineFlipGas.CHECK_RESERVE)
            / GasBounds.SUBSCRIBER_ITEM_GAS;
        assertGt(guaranteedItems, 0);
        while (totalEvicted < count && calls < count) {
            uint256 membersBefore = _subscriberCount();
            uint256 cursorBefore = _subCursor();
            vm.recordLogs();
            vm.cool(address(game));
            uint256 gasBefore = gasleft();
            game.mineRun{gas: NATIVE_EVICTION_CALL_GAS}(0);
            uint256 callGas = gasBefore - gasleft();
            uint256 evicted = _recordNativeEvictions(vm.getRecordedLogs());
            uint256 remaining = count - totalEvicted;
            assertGe(evicted, remaining < guaranteedItems ? remaining : guaranteedItems,
                "LIVE: each funded call commits the work its conservative reservations admit");
            assertEq(membersBefore - _subscriberCount(), evicted, "LIVE: each expiry removes exactly one member");
            assertGe(_subCursor(), cursorBefore, "LIVE: swap-pop checkpoint never moves behind completed work");
            assertLe(_subCursor() & 0x7fff, _subscriberCount(), "LIVE: section offset remains within the live set");
            _assertNativeEvictionCheckpoint(players, originalSubs);
            totalEvicted += evicted;
            ++calls;
            if (callGas > peak) peak = callGas;
            if (totalEvicted < count) {
                assertFalse(_subsFullyProcessed(), "LIVE: partial chunk keeps subscription work pending");
                assertTrue(game.advanceDue(), "LIVE: unfinished cohort remains reachable by the next miner");
                assertFalse(game.rngLocked(), "LIVE: RNG cannot start before every subscription is processed");
            }
        }
        assertGt(calls, 1, "LIVE: the fixture really crosses admission checkpoints");
        assertEq(totalEvicted, count, "LIVE: repeated bounded calls finish every unpaid subscriber");
        assertEq(_subscriberCount(), protocolMembers, "LIVE: only the exempt protocol subscriptions remain");
        assertTrue(_subsFullyProcessed(), "LIVE: completed cohort is committed");
        for (uint256 i; i < count; ++i) assertTrue(_nativeEvictionSeen[players[i]], "LIVE: no subscriber omitted");
        emit log_named_uint("live_native_eviction_call_budget_gas", NATIVE_EVICTION_CALL_GAS);
        emit log_named_uint("live_native_eviction_call_count", calls);
        emit log_named_uint("live_native_eviction_peak_call_gas", peak);
        emit log_named_uint("live_native_eviction_total_unique_expirations", totalEvicted);
    }

    function _prepareNativeEvictionCohort(uint256 count, string memory prefix)
        private returns (address[] memory players)
    {
        _settleClean(uint256(keccak256(abi.encodePacked(prefix, "base"))) | 1);
        players = _setupFundedSubs(count, prefix, 5 ether, false);
        for (uint256 i; i < count; ++i) {
            uint256 funding = game.afkingFundingOf(players[i]);
            if (funding != 0) {
                vm.prank(players[i]);
                game.withdrawAfkingFunding(0, funding);
            }
        }
        _warpToNextDay();
        require(game.advanceDue(), "fixture: the new subscription day is due");
    }

    /// @dev The player's lane: unchanged while it waits, zero once its expiry removed it.
    function _nativeSubWord(address player) private view returns (bytes32) {
        return bytes32(_laneOf(player));
    }

    function _assertNativeEvictionCheckpoint(address[] memory players, bytes32[] memory originalSubs) private view {
        for (uint256 i; i < players.length; ++i) {
            assertEq(_nativeSubWord(players[i]), _nativeEvictionSeen[players[i]] ? bytes32(0) : originalSubs[i],
                "LIVE: each record is either fully evicted or unchanged for a later call");
        }
    }

    function _recordNativeEvictions(Vm.Log[] memory logs) private returns (uint256 evicted) {
        bytes32 expired = keccak256("SubscriptionExpired(uint32,uint8)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length != 2 || logs[i].topics[0] != expired) continue;
            address player = _fixturePayee(uint32(uint256(logs[i].topics[1])));
            assertTrue(_nativeEvictionExpected[player], "LIVE: no unrelated subscriber is evicted");
            assertFalse(_nativeEvictionSeen[player], "LIVE: no duplicate expiry across resumed calls");
            assertEq(abi.decode(logs[i].data, (uint8)), 1, "LIVE: ordinary insufficient-funding expiry");
            _nativeEvictionSeen[player] = true;
            ++evicted;
        }
    }


    /// @notice A delayed daily commitment keeps its identity and subscription freeze across
    ///         resets. Its locked processing never repeats subscription preparation.
    function test_DelayedCommittedDayKeepsSubscriptionPreparationOutsideLock() public {
        _setupFundedSubs(1, "frzbuf_old_", 50 ether, false);
        _settleClean(uint256(keccak256("frzbuf_base")) | 1);
        vm.startPrank(makeAddr("frzbuf_open"));
        _mineAll(64);
        vm.stopPrank();
        require(!game.advanceDue() && !game.rngLocked(), "fixture: clean idle baseline");

        uint32 initialDay = _dailyIdx();
        uint24 initialWall = game.currentWallDayView();
        vm.warp(vm.getBlockTimestamp() + 4 days);
        assertGt(game.currentWallDayView(), initialWall + 1, "several resets elapsed");
        assertEq(_dailyIdx(), initialDay, "elapsed resets create no logical rounds");
        assertTrue(game.advanceDue(), "a fresh daily commitment is due");
        for (uint256 i; i < DRAIN_MAX_ITERATIONS && !game.rngLocked(); ++i) game.mineRun(0);
        assertTrue(game.rngLocked(), "bounded preparation reaches the daily request");
        assertEq(_dailyIdx(), initialDay + 1, "one accepted request advances once");

        _fulfillPending(uint256(keccak256("frzbuf_word")) | 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(_dailyIdx(), initialDay + 1, "delivery and another reset preserve commitment");
        assertTrue(game.rngLocked(), "the delivered cohort still owns the lock");

        address newBuyer = makeAddr("frzbuf_newbuyer");
        uint256 seat = _grantSeat(newBuyer);
        _fundAfkingFor(newBuyer, 50 ether);
        vm.prank(newBuyer);
        vm.expectRevert(bytes4(keccak256("RngLocked()")));
        game.subscribe(0, false, 1, seat);

        bytes32 deliveredSig = keccak256("AfkingDelivered(uint32,uint256)");
        uint256 consumeCalls;
        while (game.rngLocked() && consumeCalls < DRAIN_MAX_ITERATIONS) {
            vm.recordLogs();
            // One mandatory unit isolates each still-locked step from later unlocked work.
            game.mineRun{gas: 16_777_216}(type(uint32).max);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; ++i) {
                assertTrue(logs[i].topics.length == 0 || logs[i].topics[0] != deliveredSig,
                    "subscription preparation never runs while the commitment is locked");
            }
            ++consumeCalls;
        }
        assertGt(consumeCalls, 0, "the test processed a real delivered commitment");
        assertFalse(game.rngLocked(), "the same committed daily phase unlocks within the bound");
        assertEq(_dailyIdx(), initialDay + 1, "unlock does not advance or backfill days");
        emit log_named_uint("delayed_locked_consuming_calls", consumeCalls);
    }



}
