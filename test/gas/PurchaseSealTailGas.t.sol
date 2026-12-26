// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {DegenerusGameAdvanceModule} from "../../contracts/modules/DegenerusGameAdvanceModule.sol";
import {IDegenerusGameJackpotModule} from "../../contracts/interfaces/IDegenerusGameModules.sol";
import {WalletSeed} from "../helpers/WalletSeed.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {MineFlipGasBounds as Bounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {GameTimeLib} from "../../contracts/libraries/GameTimeLib.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {PessimalRaise} from "../helpers/PessimalRaise.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {PeripheralSlots} from "../helpers/PeripheralSlots.sol";
import {CoinflipStakeSetter} from "../helpers/CoinflipStakeSetter.sol";

/// @dev The daily leg's child. Returns a finished leg the way the jackpot module returns it; with
///      the burn switch on it first spends the whole allowance it is handed (the last word of its
///      calldata, low 192 bits), as a leg that uses its full admitted budget.
contract SealTailChild {
    bytes32 private constant BURN = keccak256("seal tail child burns");

    fallback(bytes calldata data) external returns (bytes memory) {
        bytes32 key = BURN;
        uint256 burn;
        assembly ("memory-safe") { burn := sload(key) }
        if (burn != 0) {
            uint256 allowance = uint256(bytes32(data[data.length - 32:])) & type(uint192).max;
            uint256 g = gasleft();
            uint256 stop = allowance < g ? g - allowance : 0;
            while (gasleft() > stop + 300) {}
        }
        return abi.encode(MineFlipGas.Result(true, true, 1));
    }
}

/// @dev Occupies a wallet's ring word for the next credit's page with a live later page, so the
///      next credit spills into a fresh overflow word and re-flags the ring word.
contract SealTailSpillSeed is CoinflipStakeSetter {
    function occupy(uint32 id) external returns (uint256 index) {
        uint24 page = (requestedDailyIdx + 1) / 7;
        index = page % 15;
        coinflipStakeRing[id][index] = (uint256(page + 16) << 224) | 1;
    }
}

/// @dev A stETH that consumes just under the read's 50,000 callee minimum, then returns a word.
contract SealTailStethNearCap {
    fallback(bytes calldata) external returns (bytes memory) {
        uint256 g = gasleft();
        while (gasleft() + 49_600 > g) {}
        return abi.encode(uint256(1 ether));
    }
}

/// @dev The production advance module etched over the Game. Its two daily legs that can seal the
///      day (the purchase leg, `_dailyRunJackpot`, and the jackpot-day coin and ticket leg,
///      `_dailyRunTickets`) delegatecall the stub child; in probe mode the call reverts with the
///      gas left at the child's return, before the return data is decoded. Everything after that
///      point is production code. Any other call to the Game (a Coinflip callback) runs the
///      production Game's code by delegatecall, which adds that forwarding to the measured tail.
contract SealTailHost is DegenerusGameAdvanceModule {
    address internal constant CHILD = address(uint160(uint256(keccak256("purchase seal tail child"))));
    address internal constant GAME_CODE = address(uint160(uint256(keccak256("purchase seal tail game code"))));
    bytes32 private constant PROBE = keccak256("purchase seal tail probe");
    bytes32 private constant BURN = keccak256("seal tail child burns");

    error ChildReturned(uint256 gasLeft);

    fallback() external payable {
        address target = GAME_CODE;
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            if iszero(ok) { revert(0, returndatasize()) }
            return(0, returndatasize())
        }
    }

    /// @dev The probe switch is copied to transient slot zero (unused by the production code)
    ///      before the child call and checked from it after the gas reading, so no extra value stays
    ///      live across the delegatecall. The check adds a transient read after the return.
    function _child(bytes memory payload) private returns (MineFlipGas.Result memory) {
        bytes32 key = PROBE;
        assembly ("memory-safe") { tstore(0, sload(key)) }
        bytes memory data = _componentDelegate(CHILD, payload);
        bytes4 sel = ChildReturned.selector;
        assembly ("memory-safe") {
            let g := gas()
            if tload(0) {
                mstore(0, sel)
                mstore(4, g)
                revert(0, 36)
            }
        }
        return abi.decode(data, (MineFlipGas.Result));
    }

    function _dailyRunJackpot(bool inJackpot, uint24 lvl, uint256 word, uint256 allowance)
        internal override returns (MineFlipGas.Result memory)
    {
        return _child(abi.encodeWithSelector(
            IDegenerusGameJackpotModule.runDailyJackpot.selector, inJackpot, lvl, word, allowance));
    }

    function _dailyRunTickets(uint256 word, uint256 allowance) internal override returns (MineFlipGas.Result memory) {
        return _child(abi.encodeWithSelector(
            IDegenerusGameJackpotModule.runDailyJackpotTickets.selector, word, allowance));
    }

    function setSwitches(bool probe, bool burn) external {
        (bytes32 p, bytes32 b) = (PROBE, BURN);
        assembly ("memory-safe") {
            sstore(p, probe)
            sstore(b, burn)
        }
    }


}

/// @dev Fixture writes and the read measured alone, etched over the Game between measured calls
///      (the Game keeps its storage), so the measured host holds only the production advance module
///      and its child stub and the unlock is the host's one call site of the bounded read.
contract SealTailSeeder is WalletSeed {
    /// @dev The bounded stETH read as the unlock makes it, on the unfloored meter at its default
    ///      calibration the measured stage calls run with: the gas at the start and the read's
    ///      whole cost (encoding, admission, call, decode).
    function measureRead() external view returns (uint256 start, uint256 used, uint256 value) {
        MineFlipGas.Meter memory meter = MineFlipGas.start(type(uint128).max);
        start = gasleft();
        value = _boundedStethBalance(meter, Bounds.DAILY_UNLOCK_AFTER_READ);
        used = start - gasleft();
    }

    /// @dev The daily word for `day` published and recorded and the read cohort's other consumers
    ///      done, so the unlock certifies the session and completes the day (dailyIdx is the day
    ///      requested); the pools frozen with pending credits to fold.
    function _seedRngDay(uint24 day, uint256 word) private {
        dailyIdx = day;
        dailyComplete = false;
        lastDailyCompletedAt = uint48(block.timestamp - 1 hours);
        rngRequestDay = day;
        rngRequestTime = uint48(block.timestamp - 1 hours);
        rngWordCurrent = word;
        _recordDailyRng(day, word);
        rngLockedFlag = true;
        ticketsFullyProcessed = true;
        humanReadComplete = true;
        subsFullyProcessed = true;
        _setRngSessionPublished(true);
        _setRngComplete(false);
        vaultFlipSettledDay = day - 1;
        phaseTransitionActive = false;
        dailyTicketBudgetsPacked = DAILY_TICKET_BUDGET_RETAINED;
        prizePoolFrozen = true;
        prizePoolPendingPacked = POOL_PENDING_SENTINEL | (uint256(5 ether) << POOL_FUTURE_SHIFT) | 3 ether;
    }

    /// @dev A purchase day at level `lvl` (purchase level lvl + 1) whose purchase leg finishes in the
    ///      measured call, with the next pool above the target (the latch) and the current level's
    ///      generation window open (the latch writes the next one's).
    function seedPurchaseDay(uint24 lvl, uint24 day, uint256 word) external {
        _seedRngDay(day, word);
        level = lvl;
        jackpotPhaseFlag = false;
        lastPurchaseDay = false;
        jackpotFlags = 0;
        purchaseStartDay = day - 1;
        _startJackpotWork(1 ether, 0, lvl + 1, 1, 4, false, false);
        _setPrizePools(uint128(_prizePoolTarget(lvl + 1) + 100 ether), 500 ether);
        ticketGenerationStartBlock = (block.number << 24) | (lvl + 1);
    }

    /// @dev A jackpot day at level `lvl` whose coin and ticket leg finishes in the measured call:
    ///      an ordinary day (the unlock) or the final day (`_endPhase`, with the level's prize
    ///      pool on record so the record pool is funded).
    function seedJackpotDay(uint24 lvl, uint24 day, uint256 word, bool finalDay) external {
        _seedRngDay(day, word);
        level = lvl;
        jackpotPhaseFlag = true;
        lastPurchaseDay = false;
        jackpotFlags = 0;
        jackpotCounter = finalDay ? JACKPOT_DAYS : 1;
        dailyJackpotCoinTicketsPending = true;
        purchaseStartDay = day - 5;
        _retireJackpotWork();
        _setLevelPrizePool(lvl, 1_000 ether);
        _setPrizePools(50 ether, 500 ether);
    }

    /// @dev A Degenesis day (level 0, before the main launch) whose daily phase closes the day by
    ///      unlocking RNG. No Degenesis day has latched a purchase, so the live pool word can still
    ///      be empty while the prior request's cohort split left credits in the frozen pending
    ///      buffer (_splitDegenesisCohorts, _addPrizeContribution): the unlock folds them into an
    ///      empty word.
    function seedDegenesisDay(uint24 day, uint256 word) external {
        _seedRngDay(day, word);
        level = 0;
        jackpotPhaseFlag = false;
        lastPurchaseDay = false;
        jackpotFlags = 0;
        _retireJackpotWork();
        prizePoolsPacked = 0;
    }

    /// @dev The seat draw's winner is a fresh wallet with a live run span.
    function seedSeatDraw(uint256 word) external returns (uint32 winner) {
        while (_subscribers.length < 2) _seedSubscriber(_seedWallet(address(uint160(0x5EA70000 + _subscribers.length))), false);
        uint256 len = _subscribers.length;
        uint256 idx = 1 + uint256(EntropyLib.hash2(RngTags.SUBSCRIBER_DRAW, word)) % (len - 1);
        uint256 boxes = _subBoxCount;
        uint256 position = idx < boxes ? idx : SUBSCRIBER_CAP - (idx - boxes);
        winner = _seedWallet(address(uint160(0x5EA7F000)));
        _setSubLaneAt(position, uint256(winner));
        _setSubMetaLane(winner, (position + 1) | (uint256(1) << SUB_META_RUN_START_SHIFT));
        _afkingEndpointDay = 200;
    }

    function sealState() external view returns (bool latched, bool locked, bool complete, bool dayDone, bool transition) {
        return (lastPurchaseDay, rngLockedFlag, _rngComplete(), dailyComplete, phaseTransitionActive);
    }
}


/// @notice The tails of the daily-phase legs that seal the day, kept back as DAILY_PHASE_TAIL
///         (the purchase seal adds BAF_VAULT_SETTLE on an x0 level), and the Degenesis day close:
///         - purchase seal: after the purchase leg returns done, `_sealPurchaseDay` (latch branch)
///           and `_unlockRng`;
///         - jackpot-day seal: after the coin and ticket leg returns done, `_unlockRng` on an
///           ordinary day or `_endPhase` on the final one;
///         - Degenesis day close: the branch admitted at DEGENESIS_DAY_CLOSE + DAILY_PHASE_TAIL,
///           which runs `_unlockRng` itself.
///         The unlock splits at its bounded stETH read: S1 runs from the child's return to the
///         read, S2 is the read (argument encoding, admission, call and decode), S3 runs from after
///         the read to the end of runDailyPhase_g2582 (the pool snapshot, the seat draw,
///         `_tryCompleteRng`, the finish, the stage event, the return). The read keeps
///         DAILY_UNLOCK_AFTER_READ + CALL_OVERHEAD (10,000) above the meter floor, admits its call
///         only with EXTERNAL_READ_GAS (50,000) and its 1/63 above that, and forwards all the rest.
///         Three requirements follow, each asserted at the Osaka and the steady and first-write
///         pessimal Glamsterdam figures:
///         (a) after the read, S3 and the read's return handling fit its reserve;
///         (b) at the child's return, what DAILY_PHASE_TAIL + CALL_RESERVE leaves after the child
///             call's own overhead covers S1, the read's encoding, the read's admitted minimum and
///             that reserve (the admission the code enforces);
///         (c) S1 + S2 + S3 with a read at its admitted minimum fits DAILY_PHASE_TAIL (the spend).
///
///         Measured on production code: a probe run reverts at the child's return with the gas
///         left; a stETH answering with the gas it was handed fixes the gas at the read's
///         admission (unfloored meter, so its operand is that gas less the reserve); the read
///         alone, on the same meter shape, gives its encoding and the rest. A second pass has the
///         leg spend all it is handed (its stop leaves at most BURN_SLACK unspent, counted into
///         the child-call overhead), so the tail runs on what the reserve left, with a stETH that
///         consumes everything it is given and with one that stays just under 50,000.
///
///         The costliest seat-draw credit: `creditFlip_g317` reaches only `_addFlipStake` for the
///         winner on the target day. Its costliest branch is the spill: the ring word holds
///         another page's live stake (the reuse test reads the resolved frontier and the winner's
///         claim cursor), the ring word is rewritten with the overflow marker and the credit takes
///         a fresh overflow slot. A ring word already marked for this page sends the credit to the
///         overflow slot it marked, which holds that page; a marker matches an unrelated page only
///         1,920 pages (about 37 years) apart.
contract PurchaseSealTailGasTest is DeployProtocol {
    SealTailHost private host;
    uint256 private constant WORD = uint256(keccak256("purchase seal tail word")) | 1;
    uint256 private constant CALL_GAS = 6_000_000;
    // BoundedCall's CALL_OVERHEAD, kept with the caller's tail above the floor of every bounded read.
    uint256 private constant READ_CALL_OVERHEAD = 10_000;
    uint256 private constant READ_RESERVE = Bounds.DAILY_UNLOCK_AFTER_READ + READ_CALL_OVERHEAD;
    // EXTERNAL_READ_GAS (50,000) plus its EIP-150 share, 50,000 / 63, the least gas above the
    // reserve that admits the read.
    uint256 private constant READ_ADMITTED_MINIMUM = 50_794;
    // Gas the burning child can leave unspent of its allowance (its stop margin and one loop step).
    uint256 private constant BURN_SLACK = 330;
    // The answering stETH's own execution (GAS PUSH0 MSTORE PUSH1 PUSH0 RETURN).
    uint256 private constant ANSWER_EXECUTION = 15;
    // Passes runDailyPhase_g2582's own 100,000 + 150,000 check and refuses the Degenesis branch.
    uint256 private constant DEGENESIS_REFUSED = 100_000 + 150_000 + 2_000 + 8_000;
    address private constant CHILD = address(uint160(uint256(keccak256("purchase seal tail child"))));
    address private constant GAME_CODE = address(uint160(uint256(keccak256("purchase seal tail game code"))));
    bytes32 private constant SNAPSHOT =
        keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)");

    // stETH variants.
    uint8 private constant ANSWER = 0;
    uint8 private constant MOCK = 1;
    uint8 private constant NEAR_CAP = 2;
    uint8 private constant CONSUME_ALL = 3;

    struct Segment {
        uint256 osaka;
        uint256 exec;
        uint256 state;
        PessimalRaise.Raise w;
    }

    /// @dev The read alone: its whole cost with each stETH and its encoding before the admission.
    struct Read {
        uint256 answer;
        uint256 encode;
        uint256 mock;
        uint256 nearCap;
    }

    bytes private mockCode;

    function test_UnlockReadKeepsDailyUnlockAfterRead() public view {
        assertTrue(vm.contains(vm.readFile("contracts/modules/DegenerusGameAdvanceModule.sol"),
            "_boundedStethBalance(meter, GasBounds.DAILY_UNLOCK_AFTER_READ)"),
            "the unlock keeps DAILY_UNLOCK_AFTER_READ after its stETH read");
    }

    /// @dev The Game as the fixture seeder; `_host` puts the measured host back.
    function _seeder() private returns (SealTailSeeder) {
        vm.etch(address(game), type(SealTailSeeder).runtimeCode);
        return SealTailSeeder(payable(address(game)));
    }

    function _host() private {
        vm.etch(address(game), type(SealTailHost).runtimeCode);
    }

    function _deploy(uint256 afterDeploy) private returns (uint24 day) {
        _deployProtocol();
        vm.warp(block.timestamp + afterDeploy);
        _installHost();
        day = uint24(GameTimeLib.currentDayIndex());
        _seedSpill(_seeder().seedSeatDraw(WORD));
        _host();
    }

    function _installHost() private {
        mockCode = ContractAddresses.STETH_TOKEN.code;
        vm.etch(GAME_CODE, address(game).code);
        _host();
        host = SealTailHost(payable(address(game)));
        vm.etch(CHILD, type(SealTailChild).runtimeCode);
    }

    /// @dev The costliest credit: the winner's ring word for the credited page holds another live
    ///      page, so the credit spills.
    function _seedSpill(uint32 winner) private {
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(SealTailSpillSeed).runtimeCode);
        uint256 index = SealTailSpillSeed(address(coinflip)).occupy(winner);
        vm.etch(address(coinflip), code);
        // B: the spill flags the ring word only when it holds another page's live stake
        // (_addFlipStake); an empty ring word takes the credit itself, one fresh slot as here.
        PessimalRaise.declare(address(coinflip),
            bytes32(uint256(PessimalRaise.mapSlot(winner, PeripheralSlots.CF_STAKE_RING)) + index), PessimalRaise.B);
    }

    function _steth(uint8 variant) private {
        // ANSWER: GAS PUSH0 MSTORE PUSH1 32 PUSH0 RETURN, answering with the gas it was handed less 2.
        if (variant == ANSWER) vm.etch(ContractAddresses.STETH_TOKEN, hex"5a5f5260205ff3");
        else if (variant == MOCK) vm.etch(ContractAddresses.STETH_TOKEN, mockCode);
        else if (variant == NEAR_CAP) vm.etch(ContractAddresses.STETH_TOKEN, type(SealTailStethNearCap).runtimeCode);
        // CONSUME_ALL: JUMPDEST PUSH0 JUMP, looping until its gas runs out.
        else vm.etch(ContractAddresses.STETH_TOKEN, hex"5b5f56");
    }

    /// @dev Every account the call reaches starts cold, touched again to keep the call's writes.
    ///      The suite also runs isolated, every top-level call its own transaction.
    function _cool() private {
        address[9] memory accounts = [address(game), CHILD, GAME_CODE, ContractAddresses.GAME_AFKING_MODULE,
            ContractAddresses.COINFLIP, ContractAddresses.STETH_TOKEN, ContractAddresses.VAULT,
            ContractAddresses.JACKPOTS, ContractAddresses.SDGNRS];
        for (uint256 i; i < accounts.length; ++i) {
            vm.cool(accounts[i]);
            vm.deal(accounts[i], accounts[i].balance);
        }
    }

    function _call() private {
        host.runDailyPhase_g2582{gas: CALL_GAS}(type(uint128).max);
    }

    /// @dev Gas left at the child's return (probe run) and at the end of the identical call (zero
    ///      when it reverts), and the stETH answer the pool snapshot carried.
    function _ends(bool burn) private returns (uint256 atReturn, uint256 atEnd, uint256 answer, bool ok) {
        uint256 snap = vm.snapshotState();
        atReturn = _atReturn(burn);
        assertTrue(vm.revertToState(snap));
        host.setSwitches(false, burn);
        (, atEnd, answer, ok) = _plain(type(uint128).max);
        assertTrue(vm.revertToStateAndDelete(snap));
    }

    /// @dev Gas left at the child's return, read from the probe revert.
    function _atReturn(bool burn) private returns (uint256 atReturn) {
        host.setSwitches(true, burn);
        _cool();
        try host.runDailyPhase_g2582{gas: CALL_GAS}(type(uint128).max) {
            revert("the probe run returns at the child");
        } catch (bytes memory err) {
            require(bytes4(err) == SealTailHost.ChildReturned.selector, "probe revert");
            assembly ("memory-safe") { atReturn := mload(add(err, 36)) }
        }
    }

    /// @dev One cold call at `allowance`: its whole gas, the gas left at its end (zero when it
    ///      reverts) and the stETH answer the pool snapshot carried.
    function _plain(uint256 allowance) private returns (uint256 used, uint256 atEnd, uint256 answer, bool ok) {
        uint256 snap = vm.snapshotState();
        _cool();
        uint256 selfBalance = address(game).balance;
        vm.recordLogs();
        try host.runDailyPhase_g2582{gas: CALL_GAS}(allowance) {
            ok = true;
            VmSafe.Gas memory g = vm.lastCallGas();
            atEnd = g.gasRemaining;
            used = g.gasTotalUsed;
        } catch {}
        uint256 total = _snapshotTotal();
        if (total != 0) answer = total - selfBalance;
        assertTrue(vm.revertToStateAndDelete(snap));
    }

    /// @dev The last pool snapshot's fifth word: the total balance (ETH plus the stETH read).
    function _snapshotTotal() private returns (uint256 total) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != SNAPSHOT) continue;
            bytes memory data = logs[i].data;
            assembly ("memory-safe") { total := mload(add(data, 160)) }
        }
    }

    /// @dev The read alone with `variant`, from a call small enough that its operand (the gas less
    ///      READ_RESERVE) stays under EIP-150's 63/64: the read's whole cost, and for the answering
    ///      stETH the part before its admission reads the gas (the argument encoding and meter
    ///      arithmetic).
    function _readAlone(uint8 variant) private returns (uint256 used, uint256 encode) {
        _steth(variant);
        uint256 snap = vm.snapshotState();
        vm.cool(ContractAddresses.STETH_TOKEN);
        uint256 start;
        uint256 answer;
        (start, used, answer) = _seeder().measureRead{gas: 500_000}();
        if (variant == ANSWER) encode = start - (answer + 2 + READ_RESERVE);
        assertTrue(vm.revertToStateAndDelete(snap));
        _host();
    }

    function _reads() private returns (Read memory r) {
        (r.answer, r.encode) = _readAlone(ANSWER);
        (r.mock,) = _readAlone(MOCK);
        (r.nearCap,) = _readAlone(NEAR_CAP);
        emit log_named_uint("S2 encoding before the admission's gas reading", r.encode);
        emit log_named_uint("S2 with the answering stETH, osaka", r.answer);
        emit log_named_uint("S2 with the test stETH (MockStETH), osaka", r.mock);
        emit log_named_uint("S2 with a stETH consuming just under 50,000, osaka", r.nearCap);
    }

    /// @dev Accesses of a measured call with the answering stETH, cut after the child (zero when the
    ///      branch calls none) and at the read.
    function _records(uint256 allowance) private returns (VmSafe.AccountAccess[] memory acc, uint256 child, uint256 read) {
        uint256 snap = vm.snapshotState();
        _cool();
        vm.startStateDiffRecording();
        host.runDailyPhase_g2582{gas: CALL_GAS}(allowance);
        acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        assertTrue(vm.revertToStateAndDelete(snap));
        uint256 n;
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].account == address(vm) || acc[i].account == address(this)) continue;
            assertFalse(acc[i].reverted, "repricing assumes successful frames");
            if (acc[i].account == CHILD && child == 0) child = n + 1;
            if (acc[i].account == ContractAddresses.STETH_TOKEN && read == 0) read = n;
            acc[n++] = acc[i];
        }
        assembly ("memory-safe") { mstore(acc, n) }
    }

    function _prefix(VmSafe.AccountAccess[] memory acc, uint256 k) private pure returns (VmSafe.AccountAccess[] memory p) {
        p = new VmSafe.AccountAccess[](k);
        for (uint256 i; i < k; ++i) p[i] = acc[i];
    }

    /// @dev Glamsterdam figures and raise of the records `b` adds to its prefix `a`.
    function _between(VmSafe.AccountAccess[] memory pa, VmSafe.AccountAccess[] memory pb, uint256 osaka)
        private returns (Segment memory s)
    {
        GlamsterdamReprice.Result memory ra = GlamsterdamReprice.reprice(osaka, pa, address(game));
        GlamsterdamReprice.Result memory rb = GlamsterdamReprice.reprice(osaka, pb, address(game));
        s.osaka = osaka;
        s.exec = uint256(int256(osaka) + rb.execDelta - ra.execDelta);
        s.state = rb.stateGas > ra.finalStateGas ? rb.stateGas - ra.finalStateGas : 0;
        s.w = _raiseBetween(pa, pb, osaka);
    }

    function _raiseBetween(VmSafe.AccountAccess[] memory pa, VmSafe.AccountAccess[] memory pb, uint256 osaka)
        private returns (PessimalRaise.Raise memory)
    {
        return PessimalRaise.minus(PessimalRaise.raise(osaka, pb, address(game)), PessimalRaise.raise(osaka, pa, address(game)));
    }

    function _plus(Segment memory a, Segment memory b) private pure returns (Segment memory s) {
        s.osaka = a.osaka + b.osaka;
        s.exec = a.exec + b.exec;
        s.state = a.state + b.state;
        s.w = PessimalRaise.plus(a.w, b.w);
    }

    /// @dev `a` plus a fixed amount of gas the same under both schedules.
    function _fixed(Segment memory a, uint256 gas) private pure returns (Segment memory) {
        return Segment(a.osaka + gas, a.exec + gas, a.state, a.w);
    }

    function _log(string memory label, Segment memory s) private {
        emit log_named_string("segment", label);
        emit log_named_uint("  osaka", s.osaka);
        emit log_named_uint("  glamsterdam exec", s.exec);
        emit log_named_uint("  glamsterdam state", s.state);
        emit log_named_uint("  glamsterdam total", s.exec + s.state);
        emit log_named_uint("  osaka with raise", s.osaka + s.w.osaka);
        emit log_named_uint("  steady with raise", s.exec + s.state + s.w.steady);
        emit log_named_uint("  first write with raise", s.exec + s.state + s.w.first);
    }

    function _check(string memory label, string memory boundName, uint256 bound, Segment memory s) private pure {
        PessimalRaise.check(label, boundName, bound, s.osaka, s.exec + s.state, s.w);
    }

    /// @dev S2's caller side after the gas reading (the call, its cold account, the decode) and S2
    ///      with the near-cap stETH, from the answering run's S2 segment.
    /// @dev The read's return handling: the answering S2 less its encoding and the answer's execution.
    function _returning(Segment memory s2, Read memory r) private pure returns (Segment memory) {
        uint256 front = r.encode + ANSWER_EXECUTION;
        return Segment(s2.osaka - front, s2.exec - front, s2.state, s2.w);
    }

    /// @dev S2 with the near-cap stETH: the answering S2 plus the difference of the reads alone.
    function _nearCap(Segment memory s2, Read memory r) private pure returns (Segment memory) {
        return _fixed(s2, r.nearCap - r.answer);
    }

    /// @dev S1 and S3 of the answering run, Osaka.
    function _sealOsaka(Read memory r) private returns (uint256 s1, uint256 s3) {
        _steth(ANSWER);
        (uint256 atReturn, uint256 atEnd, uint256 answer, bool ok) = _ends(false);
        assertTrue(ok, "the measured call completes");
        assertGt(answer, 0, "the read reported its operand");
        uint256 atAdmission = answer + 2 + READ_RESERVE;
        s1 = atReturn - atAdmission - r.encode;
        s3 = atAdmission - (r.answer - r.encode) - atEnd;
        assertEq(s1 + r.answer + s3, atReturn - atEnd, "segments add up to the tail");
    }

    /// @dev S1, the answering S2 and S3 repriced from the recorded call.
    function _sealSegments(uint256 s1, uint256 s3, Read memory r, bool purchase) private returns (Segment[3] memory g) {
        (VmSafe.AccountAccess[] memory acc, uint256 child, uint256 read) = _records(type(uint128).max);
        assertGt(child, 0, "the child is recorded");
        assertGt(read, child, "the read is recorded after the child");
        if (purchase) _declareLatchPool();
        g[0] = _between(_prefix(acc, child), _prefix(acc, read), s1);
        g[1] = _between(_prefix(acc, read), _prefix(acc, read + 1), r.answer);
        g[2] = _between(_prefix(acc, read + 1), acc, s3);
    }

    /// @dev Requirements (a), (b) and (c) of a seal behind a child leg kept back as `tail`.
    function _seal(string memory label, uint256 tail, string memory tailName, bool purchase) private {
        Read memory r = _reads();
        Segment[3] memory g = _measuredSeal(r, purchase);
        _logSeal(label, g, r);
        uint256 overhead = _childOverhead(label, tail);
        // (a) S3 and the read's return handling against the read's reserve.
        _check(string.concat(label, " (a) S3 + read return"), "DAILY_UNLOCK_AFTER_READ + 10,000",
            READ_RESERVE, _plus(g[2], _returning(g[1], r)));
        _checkAdmission(label, tail, tailName, _fixed(g[0], r.encode + READ_ADMITTED_MINIMUM + READ_RESERVE + overhead));
        // (c) The spend with the read at its admitted minimum.
        _check(string.concat(label, " (c) S1 + S2 (near-cap) + S3"), tailName, tail,
            _plus(_plus(g[0], _nearCap(g[1], r)), g[2]));
    }

    function _measuredSeal(Read memory r, bool purchase) private returns (Segment[3] memory) {
        (uint256 s1, uint256 s3) = _sealOsaka(r);
        _assertCostliestBranches(purchase);
        return _sealSegments(s1, s3, r, purchase);
    }

    function _logSeal(string memory label, Segment[3] memory g, Read memory r) private {
        _log(string.concat(label, " S1"), g[0]);
        _log(string.concat(label, " S2 (answering stETH)"), g[1]);
        _log(string.concat(label, " S2 (near-cap stETH)"), _nearCap(g[1], r));
        _log(string.concat(label, " S3"), g[2]);
    }

    /// @dev (b) At the child's return; under EIP-8038 the child's cold account costs 400 more.
    function _checkAdmission(string memory label, uint256 tail, string memory tailName, Segment memory admission)
        private pure
    {
        admission.exec += 400;
        _check(string.concat(label, " (b) admission at the child's return"),
            string.concat(tailName, " + CALL_RESERVE"), tail + MineFlipGas.CALL_RESERVE, admission);
    }

    /// @dev The child-call overhead: the leg spends all it is handed and the tail starts with what
    ///      `tail` + CALL_RESERVE left. With a stETH that consumes everything it is given, and with
    ///      the near-cap one, the call completes (Osaka gas).
    function _childOverhead(string memory label, uint256 tail) private returns (uint256 overhead) {
        _steth(CONSUME_ALL);
        (uint256 atReturn, uint256 atEnd,, bool okAll) = _ends(true);
        overhead = tail + MineFlipGas.CALL_RESERVE - atReturn + BURN_SLACK;
        emit log_named_string("inside the reserve", label);
        emit log_named_uint("  gas left at the child's return", atReturn);
        emit log_named_uint("  child-call overhead (burn slack included)", overhead);
        if (okAll) emit log_named_uint("  tail with a consuming stETH, osaka", atReturn - atEnd);
        _steth(NEAR_CAP);
        bool okCap;
        (atReturn, atEnd,, okCap) = _ends(true);
        if (okCap) emit log_named_uint("  tail with the near-cap stETH, osaka", atReturn - atEnd);
        assertTrue(okAll, "a leg spending its whole budget leaves the tail a consuming stETH cannot break");
        assertTrue(okCap, "a leg spending its whole budget leaves the read admitted");
        _steth(ANSWER);
    }

    /// @dev The measured call takes the costliest branches: the latch on a purchase day, the
    ///      certification with the day's completion in `_tryCompleteRng`.
    function _assertCostliestBranches(bool purchase) private {
        uint256 snap = vm.snapshotState();
        _call();
        (bool latched, bool locked, bool complete, bool dayDone,) = _seeder().sealState();
        _host();
        assertTrue(vm.revertToStateAndDelete(snap));
        if (purchase) assertTrue(latched, "the seal latches the last purchase day");
        assertFalse(locked, "the seal unlocks RNG");
        assertTrue(complete && dayDone, "the unlock certifies the session and completes the day");
    }

    /// @dev B for the purchase seal: the latch requires the next pool above the level's target
    ///      (_sealPurchaseDay), so the unfreeze folds the pending credits into a nonzero live pool
    ///      word (_unfreezePool). The jackpot-day unlock and the Degenesis day keep it charged from
    ///      empty.
    function _declareLatchPool() private {
        PessimalRaise.declare(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), PessimalRaise.B);
    }

    /// @dev x5 purchase level (purchase level 15): the latch sets the Decimator turbo flag.
    function test_PurchaseSealX5() public {
        uint24 day = _deploy(40 days);
        _seeder().seedPurchaseDay(14, day, WORD);
        _host();
        _seal("purchase seal x5", Bounds.DAILY_PHASE_TAIL, "DAILY_PHASE_TAIL", true);
    }

    /// @dev x0 purchase level (purchase level 20): the seal also arms the BAF draw, settles the
    ///      Vault's flips (nothing to settle here; BAF_VAULT_SETTLE is VaultBafSettleGas's) and
    ///      latches the BAF turbo.
    function test_PurchaseSealX0() public {
        uint24 day = _deploy(40 days);
        _seeder().seedPurchaseDay(19, day, WORD);
        _host();
        _seal("purchase seal x0", Bounds.DAILY_PHASE_TAIL + Bounds.BAF_VAULT_SETTLE,
            "DAILY_PHASE_TAIL + BAF_VAULT_SETTLE", true);
    }

    /// @dev An ordinary jackpot day: the coin and ticket leg's done unlocks RNG.
    function test_JackpotDaySealUnlock() public {
        uint24 day = _deploy(40 days);
        _seeder().seedJackpotDay(14, day, WORD, false);
        _host();
        _seal("jackpot-day seal unlock", Bounds.DAILY_PHASE_TAIL, "DAILY_PHASE_TAIL", false);
    }

    /// @dev The final jackpot day of an x00 level: `_endPhase` funds the record pool and rewrites
    ///      the century's level prize pool; no unlock and no read.
    function test_JackpotDaySealEndPhaseCentury() public {
        uint24 day = _deploy(40 days);
        _seeder().seedJackpotDay(100, day, WORD, true);
        _host();
        _steth(MOCK);
        (uint256 atReturn, uint256 atEnd,, bool ok) = _ends(false);
        assertTrue(ok, "the measured call completes");
        (VmSafe.AccountAccess[] memory acc, uint256 child,) = _records(type(uint128).max);
        Segment memory s = _between(_prefix(acc, child), acc, atReturn - atEnd);
        _log("jackpot-day seal end phase x00", s);
        uint256 snap = vm.snapshotState();
        _call();
        (,,,, bool transition) = _seeder().sealState();
        _host();
        assertTrue(transition, "the final day opens the phase transition");
        assertTrue(vm.revertToStateAndDelete(snap));
        _check("jackpot-day seal end phase x00", "DAILY_PHASE_TAIL", Bounds.DAILY_PHASE_TAIL, s);
    }

    uint256 private degenesisEncode;

    /// @dev The Degenesis day close's Osaka head (before the read) and S3: the admitted call less
    ///      the identical call refused at the branch.
    function _degenesisOsaka(Read memory r) private returns (uint256 headOsaka, uint256 s3) {
        _steth(ANSWER);
        (uint256 usedFull, uint256 atEnd, uint256 answer, bool ok) = _plain(type(uint128).max);
        assertTrue(ok, "the admitted call completes");
        (uint256 usedRefused,,, bool okRefused) = _plain(DEGENESIS_REFUSED);
        assertTrue(okRefused, "the refused call returns");
        s3 = answer + 2 + READ_RESERVE - (r.answer - r.encode) - atEnd;
        headOsaka = usedFull - usedRefused - r.answer - s3;
    }

    /// @dev Head (the admitted call's records beyond the refused call's), the answering S2 and S3.
    function _degenesisSegments(uint256 headOsaka, uint256 s3, uint256 answer) private returns (Segment[3] memory g) {
        (VmSafe.AccountAccess[] memory acc,, uint256 read) = _records(type(uint128).max);
        assertGt(read, 0, "the read is recorded");
        g[0] = _between(_refusedRecords(), _prefix(acc, read), headOsaka);
        g[1] = _between(_prefix(acc, read), _prefix(acc, read + 1), answer);
        g[2] = _between(_prefix(acc, read + 1), acc, s3);
    }

    function _refusedRecords() private returns (VmSafe.AccountAccess[] memory refused) {
        (refused,,) = _records(DEGENESIS_REFUSED);
    }

    /// @dev The Degenesis day close as its own unit: [head, S2 near-cap, S3, read return].
    function _degenesisUnit() private returns (Segment[4] memory g) {
        _deploy(0);
        // The default deployment opens on the main launch day; the Degenesis branch keys on the
        // processed day, so the fixture processes Degenesis day 4.
        uint24 day = 4;
        _seeder().seedDegenesisDay(day, WORD);
        _host();
        Read memory r = _reads();
        degenesisEncode = r.encode;
        (uint256 headOsaka, uint256 s3) = _degenesisOsaka(r);
        _assertCostliestBranches(false);
        Segment[3] memory m = _degenesisSegments(headOsaka, s3, r.answer);
        g[0] = m[0];
        g[1] = _nearCap(m[1], r);
        g[2] = m[2];
        g[3] = _returning(m[1], r);
        _log("Degenesis day close head (before the read)", g[0]);
        _log("Degenesis day close S2 (near-cap stETH)", g[1]);
        _log("Degenesis day close S3", g[2]);
    }

    /// @dev The Degenesis day close inside its admission, DEGENESIS_DAY_CLOSE + DAILY_PHASE_TAIL:
    ///      (a) after the read, (b) the admission form at the unit's start (head, encoding, the
    ///      read's admitted minimum and its reserve) and (c) the spend.
    function test_DegenesisDayCloseInsideItsAdmission() public {
        Segment[4] memory g = _degenesisUnit();
        uint256 admitted = Bounds.DEGENESIS_DAY_CLOSE + Bounds.DAILY_PHASE_TAIL;
        _check("Degenesis day close (a) S3 + read return", "DAILY_UNLOCK_AFTER_READ + 10,000", READ_RESERVE,
            _plus(g[2], g[3]));
        _check("Degenesis day close (b) admission at the unit's start", "DEGENESIS_DAY_CLOSE + DAILY_PHASE_TAIL",
            admitted, _fixed(g[0], degenesisEncode + READ_ADMITTED_MINIMUM + READ_RESERVE));
        _check("Degenesis day close (c) unit spend", "DEGENESIS_DAY_CLOSE + DAILY_PHASE_TAIL", admitted,
            _plus(_plus(g[0], g[1]), g[2]));
    }

    /// @dev The Degenesis day close's spend against DEGENESIS_DAY_CLOSE alone, the unit its canRun
    ///      names.
    function test_DegenesisDayCloseUnit() public {
        Segment[4] memory g = _degenesisUnit();
        _check("Degenesis day close unit spend", "DEGENESIS_DAY_CLOSE", Bounds.DEGENESIS_DAY_CLOSE,
            _plus(_plus(g[0], g[1]), g[2]));
    }
}
