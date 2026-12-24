// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {PeripheralSlots} from "../helpers/PeripheralSlots.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {FreshWordLeg} from "./PurchaseDailyWorstCase.t.sol";
import {CenturyBafScores, CenturyNativeGasHost} from "./AdvanceCenturyConsolidationGas.t.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {RequestCostCoordinator} from "../helpers/RequestCostCoordinator.sol";
import {GlamsterdamFrameProbe} from "../helpers/GlamsterdamFrameProbe.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {SourceConstant} from "../helpers/SourceConstant.sol";

/// @dev Last-purchase-day state one level below `lvl`; the real request pre-increments the level.
///      A Decimator event of `decEntrants` entrants is open for `lvl` (sealing is constant work
///      regardless of the entrant population).
contract ConsolidationLevelSeeder is DegenerusGame {
    function seed(uint24 lvl, uint128 nextPool, uint128 futurePool, uint40 decEntrants) external {
        uint24 day = _wallDay();
        level = lvl - 1;
        purchaseStartDay = day - 8;
        dailyIdx = day - 1;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - 1 days);
        lastDailyRequestWallDay = _wallDay() - 1;
        lastPurchaseDay = true;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        _afkingResetDay = day;
        currentPrizePool = 0;
        _setPrizePools(nextPool, futurePool);
        _setLevelPrizePool(lvl - 2, (uint256(nextPool) * 8) / 10);
        _setLevelPrizePool(lvl - 1, (uint256(nextPool) * 9) / 10);
        yieldAccumulator = 18.25 ether + uint256(nextPool) / 400;
        if (decEntrants != 0) {
            _setDecWindowOpen(true);
            decBattleRounds[lvl].count = decEntrants;
        }
    }
}

/// @dev Coordinator stand-in for the level-entry funding split: every call runs the request-cost
///      coordinator's code on this account's storage; after the funding call's own work it pauses
///      gas metering (or, for the reference run, makes the same no-op resume call), so a paused run
///      meters exactly up to the start of the work VRF_LEVEL_FUND_TAIL holds back.
contract FundingSplitCoordinator {
    VmSafe private constant VM = VmSafe(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private immutable implementation;
    bool private immutable pauseAtFund;

    constructor(address target, bool pause) {
        implementation = target;
        pauseAtFund = pause;
    }

    fallback(bytes calldata input) external payable returns (bytes memory output) {
        bool ok;
        (ok, output) = implementation.delegatecall(input);
        if (!ok) assembly ("memory-safe") { revert(add(output, 32), mload(output)) }
        if (msg.sig == RequestCostCoordinator.fundSubscriptionWithNative.selector) {
            if (pauseAtFund) VM.pauseGasMetering();
            else VM.resumeGasMetering();
        }
    }
}

/// @title PoolConsolidationGas — the consolidation chunk of every level kind, cold.
/// @notice The chunk is `runDailyPhase_g2582`'s last-purchase-day branch: level prize pool record, the
///         century prize pool push at x00, the growth round seal, the yield surplus distribution,
///         `_consolidatePoolsAndRewardJackpots` (skim, x00 yield dump, BAF arming on a winning x0
///         flip or the skip mark plus the x00 incinerator resolve on a losing one, the Decimator
///         seal at x5 / x00, the x00 keep roll, the house's high-roller passes, the drawdown and the
///         pool settlement), the phase flags and the level quest roll. Each case seeds the level
///         below, drives the real request and VRF answer, the word application and the purchase
///         battle through the production modules, then measures the consolidation call alone with
///         every engine account cold. The three yield surplus recipients hold the claimable
///         sentinel from deployment, so no surplus credit is a zero-to-nonzero write. Each case is
///         also re-priced under Glamsterdam from the same state.
abstract contract PoolConsolidationFixture is FreshWordLeg, GlamsterdamFrameProbe {
    uint8 internal constant STAGE_PURCHASE_BATTLE = 17;
    uint8 internal constant STAGE_ENTERED_JACKPOT = 7;
    uint24 internal constant DAY = 400;
    uint128 internal constant NEXT_POOL = 3500 ether;
    uint128 internal constant FUTURE_POOL = 100 ether;
    /// @dev Both words are even; the winning cases queue one reverse flip, which turns the coin.
    uint256 internal constant WIN_WORD = 4;
    uint256 internal constant SKIP_WORD = 2;
    // WWXRP incinerator storage: `_incinHeader` slot 6, `_incinEntry` slot 7 (cum, player).
    uint256 internal constant INCIN_HEADER_SLOT = PeripheralSlots.WW_INCIN_HEADER;
    uint256 internal constant INCIN_ENTRY_SLOT = PeripheralSlots.WW_INCIN_ENTRY;
    // DegenerusGameStorage.VRF_FUND_MIN_GAS and BoundedCall's value-call overhead (private), read
    // from the sources: the funding call admits its minimum, the minimum's EIP-150 share and the
    // overhead above its tail.
    function _vrfFundMinGas() internal view returns (uint256) {
        return SourceConstant.read("contracts/storage/DegenerusGameStorage.sol",
            "uint256 internal constant VRF_FUND_MIN_GAS = ");
    }

    function _valueCallOverhead() internal view returns (uint256) {
        return SourceConstant.read("contracts/libraries/BoundedCall.sol",
            "uint256 private constant VALUE_CALL_OVERHEAD = ");
    }

    CenturyNativeGasHost internal host;
    uint32 internal incineratorWinner;

    function _level() internal pure virtual returns (uint24);

    function _word() internal pure virtual returns (uint256);

    function _label() internal pure virtual returns (string memory);

    function _wins() internal pure returns (bool) {
        return _word() == WIN_WORD;
    }

    function _decEntrants() internal pure virtual returns (uint40) {
        return 0;
    }

    /// @dev Entries in the x00 incinerator book (a binary search of log2 steps).
    function _incineratorEntries() internal pure virtual returns (uint32) {
        return 0;
    }

    function setUp() public {
        _deployProtocol();
        vm.warp((399 + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_620 + 3 hours);
        uint24 lvl = _level();
        bytes memory original = address(game).code;
        vm.etch(address(game), type(ConsolidationLevelSeeder).runtimeCode);
        ConsolidationLevelSeeder(payable(address(game))).seed(lvl, NEXT_POOL, FUTURE_POOL, _decEntrants());
        vm.etch(address(game), original);
        // Total obligations plus real surplus; nonzero stETH takes the mock's shares path.
        vm.deal(address(game), uint256(NEXT_POOL) + FUTURE_POOL + 68.25 ether + uint256(NEXT_POOL) / 400);
        mockStETH.mint(address(game), 50 ether);
        if (_wins()) RecyclingState.seedNudges(address(game), 1);
        _armFreshWord(_word(), DAY);
        assertEq(game.currentLvl(), lvl, "the real request pre-increments the level");
        if (lvl % 100 == 0) CenturyBafScores.seedHead(address(jackpots), address(coinflip), address(game), DAY);
        if (_incineratorEntries() != 0) incineratorWinner = _seedIncinerator(lvl, _incineratorEntries(), _word());

        vm.etch(address(game), type(CenturyNativeGasHost).runtimeCode);
        host = CenturyNativeGasHost(payable(address(game)));
        host.publishOnly();
        for (uint256 reads; !host.prepareTicketsOnly{gas: 12_000_000}(); ++reads) {
            assertLt(reads, 64, "ticket prerequisites stalled");
        }
        host.applyOnly{gas: 12_000_000}();
        assertEq(game.rngWordForDay(DAY), _word(), "the day's word is the fulfilled word");
        // The purchase battle runs first; the first call that is not a battle step is the
        // consolidation, which is rolled back here and measured cold by the test.
        for (uint256 steps;; ++steps) {
            assertLt(steps, 40, "the purchase battle stalled");
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            MineFlipGas.Result memory r = host.dailyWith{gas: 12_000_000}(9_000_000);
            assertTrue(r.progressed, "the daily phase progresses");
            uint8 stage = _stageOf(vm.getRecordedLogs());
            if (stage == STAGE_PURCHASE_BATTLE || stage == 22) continue;
            assertEq(stage, STAGE_ENTERED_JACKPOT, "consolidation follows the battle");
            vm.revertToState(snap);
            break;
        }
        assertTrue(game.rngLocked(), "the daily lock is held at consolidation");
    }

    /// @dev A book of `count` unit-weight entries; only the binary search's probes and the found
    ///      entry are written (cum = (index + 1) ether, player 0x1C1E0000 + index), which yields the
    ///      same search path as a fully written book.
    function _seedIncinerator(uint24 bracket, uint32 count, uint256 rngWord) private returns (uint32 winner) {
        uint256 total = uint256(count) * 1 ether;
        vm.store(
            address(wwxrp),
            bytes32(PeripheralSlots.WW_INCIN_HEADER),
            bytes32(total | (uint256(count) << 192) | (uint256(bracket) << 224))
        );
        uint256 roll = uint256(
            keccak256(abi.encode(uint256(110), rngWord))
        ) % total;
        uint32 lo;
        uint32 hi = count - 1;
        while (lo < hi) {
            uint32 mid = lo + (hi - lo) / 2;
            _storeIncinEntry(bracket, mid);
            if ((uint256(mid) + 1) * 1 ether > roll) hi = mid;
            else lo = mid + 1;
        }
        _storeIncinEntry(bracket, lo);
        winner = 0x1C1E0000 + lo;
        (uint256 score, uint32 entries) = wwxrp.incineratorInfo(bracket);
        assertEq(score, total, "incinerator header layout");
        assertEq(entries, count, "incinerator header layout");
        (uint32 playerId, uint256 cum) = wwxrp.incineratorEntryAt(bracket, lo);
        assertEq(playerId, winner, "incinerator entry layout");
        assertEq(cum, (uint256(lo) + 1) * 1 ether, "incinerator entry layout");
    }

    function _storeIncinEntry(uint24, uint32 index) private {
        bytes32 base = keccak256(abi.encode(uint256(index), INCIN_ENTRY_SLOT));
        vm.store(address(wwxrp), base, bytes32(((uint256(0x1C1E0000) + index) << 192) | ((uint256(index) + 1) * 1 ether)));
    }

    /// @dev Every account the consolidation can touch starts the measured call cold.
    function _coolAll() private {
        address[18] memory accounts = [
            address(game), address(advanceModule), address(jackpotModule), address(jackpotDrawModule),
            address(decimatorModule), address(jackpots), address(coinflip), address(wwxrp), address(quests),
            address(parimutuel), address(crapsBattle), address(crapsEngine), address(mockStETH), address(sdgnrs),
            address(vault), address(coin), address(gnrus), address(dgnrs)
        ];
        for (uint256 i; i < accounts.length; ++i) vm.cool(accounts[i]);
    }

    function _stageOf(Vm.Log[] memory logs) private pure returns (uint8 stage) {
        stage = 255;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == keccak256("Advance(uint8,uint24)")) {
                (stage,) = abi.decode(logs[i].data, (uint8, uint24));
            }
        }
    }

    function _housePasses(Vm.Log[] memory logs) private pure returns (uint256 passes) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].topics.length > 1 && logs[i].topics[0] == keccak256("CrapsPassesCredited(uint32,bool,uint256)")
                    && uint256(logs[i].topics[1]) == 2 // sDGNRS wallet ID
            ) {
                (bool high, uint256 n) = abi.decode(logs[i].data, (bool, uint256));
                if (high) passes += n;
            }
        }
    }

    /// @dev Balance slot (`balancesPacked`, keyed by wallet ID) of a yield surplus recipient.
    function _balanceSlot(address who) private view returns (bytes32) {
        return keccak256(abi.encode(uint256(game.walletIdOf_g3120(who)), GameSlots.BALANCES_PACKED));
    }

    /// @dev How many of the three yield surplus recipients hold an empty balance slot (a credit to one
    ///      is a zero-to-nonzero write).
    function _emptyRecipientSlots() private view returns (uint256 n) {
        address[3] memory who = [ContractAddresses.VAULT, ContractAddresses.SDGNRS, ContractAddresses.GNRUS];
        for (uint256 i; i < 3; ++i) {
            if (game.extsload_g2807007(_balanceSlot(who[i])) == bytes32(0)) ++n;
        }
    }

    function test_ConsolidationCold() public {
        uint24 lvl = _level();
        bool x0 = lvl % 10 == 0;
        bool win = _wins();
        (, bool coinWon) = coinflip.getCoinflipDayResult(DAY);
        assertEq(coinWon, win, "the reverse flip decides the day's coin");
        assertEq(_emptyRecipientSlots(), 0, "protocol recipients keep their claimable sentinel");
        uint256 seeded = vm.snapshotState();
        _coolAll();
        vm.recordLogs();
        MineFlipGas.Result memory result = host.dailyWith{gas: 12_000_000}(9_000_000);
        uint256 used = vm.lastCallGas().gasTotalUsed;
        if (!vm.envOr("FOUNDRY_ISOLATE", false)) used += 21_064;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        emit log_named_uint(string.concat("consolidation_", _label(), "_cold_including_intrinsic"), used);
        emit log_named_uint("house_high_passes", _housePasses(logs));

        assertTrue(result.progressed && result.done, "the consolidation completes in one call");
        assertEq(_stageOf(logs), STAGE_ENTERED_JACKPOT, "the jackpot phase is entered");
        assertTrue(game.jackpotPhase(), "jackpot phase flag set");
        (uint8 kind,,,) = host.bafWork();
        assertEq(kind, x0 && win ? 7 : 0, "a winning x0 flip arms the BAF award stage");
        assertEq(_countTopic(logs, keccak256("BafSkipped(uint24,uint24)")), x0 && !win ? 1 : 0, "a losing x0 flip skips");
        uint256 resolved = _countTopic(logs, keccak256("IncineratorResolved(uint24,uint32,uint256,uint256,uint256)"));
        assertEq(resolved, lvl % 100 == 0 && !win ? 1 : 0, "a skipped century resolves the incinerator");
        if (resolved != 0) _checkIncinerator(logs);
        assertEq(
            _countTopic(logs, keccak256("DecimatorResolved(uint24,uint256,uint256,uint64)")),
            _decEntrants() != 0 ? 1 : 0,
            "an entered Decimator event seals"
        );
        assertEq(_countTopic(logs, keccak256("YieldSurplusDistributed(uint256)")), 1, "surplus distributes");
        assertEq(_countTopic(logs, keccak256("GrowthRoundSealed(uint24,bool)")), 1, "growth round seals");
        assertEq(_countTopic(logs, keccak256("LevelQuestRolled(uint24,uint24,uint8,uint256)")), 0, "level quest rolled at the request");
        assertEq(_dailyLegLogs(logs), 0, "consolidation pays no award");
        assertLt(used, GasBounds.POOL_CONSOLIDATION, "consolidation exceeds its declared bound");

        vm.revertToState(seeded);
        vm.deleteStateSnapshot(seeded);
        _glamsterdamConsolidation(_label(), used);
    }

    /// @dev The consolidation call from the current state, measured cold as `osakaTx`, re-priced
    ///      under Glamsterdam. The whole frame (the phase preamble and tail included) must fit the
    ///      consolidation bound alone.
    function _glamsterdamConsolidation(string memory label, uint256 osakaTx)
        internal
        returns (GlamsterdamReprice.Result memory r, VmSafe.AccountAccess[] memory acc)
    {
        _declareConsolidation(_level());
        (r, acc,) = _glamsterdamRecorded(address(host), _consolidationCall(), osakaTx);
        _logGlamsterdam(string.concat("consolidation_", label), r, GasBounds.POOL_CONSOLIDATION);
        assertLe(_glamsterdamTotal(r), GasBounds.POOL_CONSOLIDATION,
            "Glamsterdam consolidation call (phase preamble and tail included) exceeds POOL_CONSOLIDATION");
        _assertPessimal(r, GasBounds.POOL_CONSOLIDATION);
    }

    function _consolidationCall() internal pure returns (bytes memory) {
        return abi.encodeCall(CenturyNativeGasHost.dailyWith, (uint256(9_000_000)));
    }

    /// @dev The level-entry funding call included: a source-shaped live subscription below the
    ///      funding threshold.
    function _fundingCase() private {
        address implementation = address(new RequestCostCoordinator(125_000));
        bytes memory referenceCode = address(new FundingSplitCoordinator(implementation, false)).code;
        bytes memory pausingCode = address(new FundingSplitCoordinator(implementation, true)).code;
        vm.etch(address(mockVRF), address(new RequestCostCoordinator(125_000)).code);
        RequestCostCoordinator(address(mockVRF)).seed(address(game), 1);
        // balances[1]: nonzero request count, 0.01 ETH native balance.
        vm.store(address(mockVRF), keccak256(abi.encode(uint256(1), uint256(2))),
            bytes32((uint256(100) << 192) | (uint256(0.01 ether) << 96)));
        uint256 seeded = vm.snapshotState();
        _coolAll();
        vm.cool(address(mockVRF));
        vm.recordLogs();
        MineFlipGas.Result memory result = host.dailyWith{gas: 12_000_000}(9_000_000);
        uint256 used = vm.lastCallGas().gasTotalUsed;
        if (!vm.envOr("FOUNDRY_ISOLATE", false)) used += 21_064;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        string memory label = string.concat(_label(), "_funded");
        emit log_named_uint(string.concat("consolidation_", label, "_cold_including_intrinsic"), used);
        assertTrue(result.progressed && result.done, "the consolidation completes in one call");
        assertEq(_stageOf(logs), STAGE_ENTERED_JACKPOT, "the jackpot phase is entered");
        assertEq(_countTopic(logs, keccak256("VrfFunded(uint24,uint256,uint256)")), 1, "funding outcome");
        assertEq(_countTopic(logs, keccak256("YieldSurplusDistributed(uint256)")), 1, "surplus distributes");
        assertLt(used, GasBounds.POOL_CONSOLIDATION, "consolidation exceeds its declared bound");

        // Cold measurements first: the stand-in's reference run and its paused run.
        vm.revertToState(seeded);
        uint256 referenceTx = _coldFundedRun(referenceCode);
        vm.revertToState(seeded);
        uint256 prefixTx = _coldFundedRun(pausingCode);
        vm.resumeGasMetering();
        vm.revertToState(seeded);
        (GlamsterdamReprice.Result memory plain,) = _glamsterdamConsolidation(label, used);
        vm.revertToState(seeded);
        vm.etch(address(mockVRF), referenceCode);
        (GlamsterdamReprice.Result memory whole, VmSafe.AccountAccess[] memory acc,) =
            _glamsterdamRecorded(address(host), _consolidationCall(), referenceTx);
        vm.revertToState(seeded);
        vm.deleteStateSnapshot(seeded);
        // A state revert also reverts this contract's storage, so the declarations made for the
        // plain run are gone: declare them again for the prefix repricing.
        _declareConsolidation(_level());
        _glamsterdamFundingSplit(label, plain.osakaExec, whole, acc, prefixTx - _intrinsicGas(_consolidationCall()));
    }

    /// @dev The funded consolidation with `code` at the coordinator, cold; its transaction gas.
    function _coldFundedRun(bytes memory code) private returns (uint256) {
        vm.etch(address(mockVRF), code);
        _coolAll();
        vm.cool(address(mockVRF));
        MineFlipGas.Result memory result = host.dailyWith{gas: 12_000_000}(9_000_000);
        assertTrue(result.progressed && result.done, "the stand-in run completes the consolidation");
        return vm.lastCallGas().gasTotalUsed;
    }

    /// @dev The funded consolidation split at the funding call, under Glamsterdam. The stand-in's
    ///      paused run gives the Osaka prefix (`prefixOsaka`, frame gas); its reference run gives the
    ///      whole frame (`whole`) and its accesses, cut after the funding call's records. Two checks:
    ///      the work after the call (yield split, the rest of the consolidation and the phase tail)
    ///      fits VRF_LEVEL_FUND_TAIL; and the prefix leaves the funding admission (its tail, overhead,
    ///      minimum and the worker's call reserve) inside the consolidation admission.
    function _glamsterdamFundingSplit(
        string memory label,
        uint256 plainOsaka,
        GlamsterdamReprice.Result memory whole,
        VmSafe.AccountAccess[] memory acc,
        uint256 prefixOsaka
    ) internal {
        // The stand-in adds only its forwarding frames and one cheatcode call to the plain run.
        assertGe(whole.osakaExec, plainOsaka, "the reference run meters the whole consolidation");
        assertLe(whole.osakaExec, plainOsaka + 20_000, "the reference run meters the whole consolidation");
        assertGt(prefixOsaka, 50_000, "the paused run meters the work before the funding call");
        // A run that never paused differs from the whole frame by at most the stand-in's frames
        // (20k, above); the post-funding work (yield split, consolidation rest, phase tail) is about 80k.
        assertLt(prefixOsaka + 50_000, whole.osakaExec, "the paused run stops metering at the funding call");

        uint256 cut = _afterFundingCall(acc);
        assembly ("memory-safe") { mstore(acc, cut) }
        GlamsterdamReprice.Result memory prefix = GlamsterdamReprice.reprice(prefixOsaka, acc, address(host));
        uint256 tailOsaka = whole.osakaExec - prefixOsaka;
        int256 tailExec = int256(tailOsaka) + whole.execDelta - prefix.execDelta;
        uint256 tail = uint256(tailExec) + whole.stateGas - prefix.finalStateGas;
        uint256 prefixTotal = _glamsterdamTotal(prefix);
        uint256 admitted = GasBounds.POOL_CONSOLIDATION + GasBounds.DAILY_PHASE_TAIL + MineFlipGas.CHECK_RESERVE;
        uint256 fundMinGas = _vrfFundMinGas();
        uint256 fundingAdmission = GasBounds.VRF_LEVEL_FUND_TAIL + _valueCallOverhead() + fundMinGas
            + fundMinGas / 63 + MineFlipGas.CALL_RESERVE;

        emit log_named_string("glamsterdam_unit", string.concat("level_entry_tail_", label));
        emit log_named_uint("  whole_osaka_frame", whole.osakaExec);
        emit log_named_uint("  whole_glamsterdam_total", _glamsterdamTotal(whole));
        emit log_named_uint("  prefix_osaka", prefixOsaka);
        emit log_named_uint("  prefix_glamsterdam_exec", prefix.glamsterdamExec);
        emit log_named_uint("  prefix_glamsterdam_state_peak", prefix.stateGas);
        emit log_named_uint("  prefix_glamsterdam_total", prefixTotal);
        emit log_named_uint("  tail_osaka", tailOsaka);
        emit log_named_uint("  tail_glamsterdam_exec", uint256(tailExec));
        emit log_named_uint("  tail_glamsterdam_state", whole.stateGas - prefix.finalStateGas);
        emit log_named_uint("  tail_glamsterdam_total", tail);
        emit log_named_uint("  tail_bound", GasBounds.VRF_LEVEL_FUND_TAIL);
        emit log_named_uint("  prefix_plus_funding_admission", prefixTotal + fundingAdmission);
        emit log_named_uint("  consolidation_admission", admitted);
        assertLe(tail, GasBounds.VRF_LEVEL_FUND_TAIL, "Glamsterdam level entry after its VRF top-up exceeds VRF_LEVEL_FUND_TAIL");
        assertLe(prefixTotal + fundingAdmission, admitted,
            "Glamsterdam prefix plus the funding admission exceeds POOL_CONSOLIDATION + DAILY_PHASE_TAIL");
        // The prefix priced from its costliest storage contents (the consolidation's declarations
        // apply). The funding call counts at its admission (its forwarded gas), so a slot the
        // coordinator writes inside it is priced as found (the funded figures).
        _fundingCallee = address(mockVRF);
        GlamsterdamReprice.Result memory pess = _repriceDeclared(prefixOsaka, acc, address(host));
        _fundingCallee = address(0);
        _logRaised(pess);
        emit log_named_uint("  prefix_glamsterdam_pessimal_steady", pess.fundedSteadyGlamsterdamPessimal);
        emit log_named_uint("  prefix_glamsterdam_pessimal_first_write", pess.fundedGlamsterdamPessimal);
        assertLe(pess.fundedSteadyGlamsterdamPessimal + fundingAdmission, admitted,
            "steady pessimal prefix plus the funding admission exceeds POOL_CONSOLIDATION + DAILY_PHASE_TAIL");
        assertLe(pess.fundedGlamsterdamPessimal + fundingAdmission, admitted,
            "first-write pessimal prefix plus the funding admission exceeds POOL_CONSOLIDATION + DAILY_PHASE_TAIL");
    }

    /// @dev Index of the first record after the funding call's own records: the value call to the
    ///      coordinator and everything it runs.
    function _afterFundingCall(VmSafe.AccountAccess[] memory acc) private view returns (uint256) {
        uint256 i;
        while (!(acc[i].account == address(mockVRF) && acc[i].kind == VmSafe.AccountAccessKind.Call && acc[i].value != 0)) {
            ++i;
        }
        uint64 depth = acc[i].depth;
        for (++i; i < acc.length; ++i) {
            bool resumes = acc[i].account == address(mockVRF) && acc[i].kind == VmSafe.AccountAccessKind.Resume;
            if (acc[i].depth <= depth && !resumes) return i;
        }
        revert("no access after the funding call");
    }

    function test_ConsolidationColdFunded() public { _fundingCase(); }

    function _checkIncinerator(Vm.Log[] memory logs) private {
        bytes32 sig = keccak256("IncineratorResolved(uint24,uint32,uint256,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != sig) continue;
            assertEq(uint32(uint256(logs[i].topics[2])), incineratorWinner, "the seeded book's winner");
            (uint256 award,,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            assertGt(award, 0, "the lost armed-day book funds a FLIP award");
            emit log_named_uint("incinerator_flip_award", award);
        }
    }
}

/// @notice x00, winning flip: BAF arming (20%), Decimator seal, century pool push, yield dump, keep
///         roll and house passes.
contract PoolConsolidationCenturyWinGas is PoolConsolidationFixture {
    function _level() internal pure override returns (uint24) {
        return 100;
    }

    function _word() internal pure override returns (uint256) {
        return WIN_WORD;
    }

    function _label() internal pure override returns (string memory) {
        return "x00_win";
    }

    function _decEntrants() internal pure override returns (uint40) {
        return 1_000_000;
    }
}

/// @notice x00, losing flip: the skip mark and the incinerator resolve over a 2^20-entry burner
///         book (20 binary-search probes) paying the armed day's lost book as a FLIP credit to a
///         fresh wallet, plus the Decimator seal and the century steps.
contract PoolConsolidationCenturySkipGas is PoolConsolidationFixture {
    function _level() internal pure override returns (uint24) {
        return 100;
    }

    function _word() internal pure override returns (uint256) {
        return SKIP_WORD;
    }

    function _label() internal pure override returns (string memory) {
        return "x00_skip_incinerator";
    }

    function _decEntrants() internal pure override returns (uint40) {
        return 1_000_000;
    }

    function _incineratorEntries() internal pure override returns (uint32) {
        return 1 << 20;
    }
}

/// @notice x0 (level 90), winning flip: BAF arming (10%), house passes, drawdown.
contract PoolConsolidationX0WinGas is PoolConsolidationFixture {
    function _level() internal pure override returns (uint24) {
        return 90;
    }

    function _word() internal pure override returns (uint256) {
        return WIN_WORD;
    }

    function _label() internal pure override returns (string memory) {
        return "x0_win";
    }
}

/// @notice x0 (level 90), losing flip: the skip mark.
contract PoolConsolidationX0SkipGas is PoolConsolidationFixture {
    function _level() internal pure override returns (uint24) {
        return 90;
    }

    function _word() internal pure override returns (uint256) {
        return SKIP_WORD;
    }

    function _label() internal pure override returns (string memory) {
        return "x0_skip";
    }
}

/// @notice Level 50, winning flip: BAF arming at 20%.
contract PoolConsolidationFiftyWinGas is PoolConsolidationFixture {
    function _level() internal pure override returns (uint24) {
        return 50;
    }

    function _word() internal pure override returns (uint256) {
        return WIN_WORD;
    }

    function _label() internal pure override returns (string memory) {
        return "x50_win";
    }
}

/// @notice x5 (level 85): the Decimator seal of an entered event (10% of the future pool).
contract PoolConsolidationX5DecimatorGas is PoolConsolidationFixture {
    function _level() internal pure override returns (uint24) {
        return 85;
    }

    function _word() internal pure override returns (uint256) {
        return WIN_WORD;
    }

    function _label() internal pure override returns (string memory) {
        return "x5_decimator";
    }

    function _decEntrants() internal pure override returns (uint40) {
        return 1_000_000;
    }
}

/// @notice An ordinary level (87): no BAF, no Decimator.
contract PoolConsolidationOrdinaryGas is PoolConsolidationFixture {
    function _level() internal pure override returns (uint24) {
        return 87;
    }

    function _word() internal pure override returns (uint256) {
        return WIN_WORD;
    }

    function _label() internal pure override returns (string memory) {
        return "ordinary";
    }
}
