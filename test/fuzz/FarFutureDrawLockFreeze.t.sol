// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {BafBracketFixture, BafStageHost} from "../helpers/BafStageHost.sol";
import {CoinflipStakeSetter} from "../helpers/CoinflipStakeSetter.sol";
import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {PurchaseDailySeeder} from "../gas/PurchaseDailyWorstCase.t.sol";
import {PurchaseBattleStagesBase} from "./PurchaseBattleStages.t.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {IJackpotBattle} from "../../contracts/interfaces/IJackpotBattle.sol";
import {CrapsBattleStorage} from "../../contracts/storage/CrapsBattleStorage.sol";
import {CrapsLensReader} from "../../contracts/CrapsLens.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @dev The production Game with the seams the far-lane attack needs: the lock bit, a half-pass
///      grant and a read of one far lane's owed word.
contract FarWriteHost is BafStageHost {
    function setLock(bool on) external { rngLockedFlag = on; }

    /// @dev `who` holds a far-future lane at every level of [from, to].
    function seedLanes(address who, uint24 from, uint24 to) external {
        for (uint24 t = from; t <= to; ++t) _seedQueued(_tqFarFutureKey(t), t, who, uint80(4 << 8));
    }

    function giveHalfPasses(uint32 id, uint256 halves) external { _addHalfPasses(id, halves); }

    /// @dev The far-future lane word of `id` at `lvl` (bit 31 marks an existing lane).
    function farLane(uint32 id, uint24 lvl) external view returns (uint256 lane) {
        uint256 position = (uint256(lvl) - 1) % 100;
        uint256 slot;
        assembly ("memory-safe") {
            mstore(0, id)
            mstore(32, farFutureOwed.slot)
            slot := add(keccak256(0, 64), shr(3, position))
        }
        uint256 word;
        assembly ("memory-safe") { word := sload(slot) }
        lane = (word >> ((position & 7) << 5)) & 0xffffffff;
    }
}

/// @title FarFutureDrawLockFreeze -- the far-future draws of a daily request ignore later writes.
/// @notice The purchase-phase jackpot battle's award walk and the BAF far-future sampling read the
///         far-future ticket queues while the daily lock is held. A new far lane reverts under the
///         lock, a top-up changes only the owed word, and near purchases write the other side, so
///         the lane ids and lengths those draws read cannot move after the request.
contract FarFutureBafLockFreeze is BafBracketFixture {
    uint24 private constant LVL = 20;
    uint256 private word;
    bytes32 private constant CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    uint256 private constant ONE = GasBounds.BAF_AWARD_GROUP + GasBounds.BAF_AWARD_TAIL
        + GasBounds.DAILY_PHASE_TAIL + 150_000;
    uint24 private constant FAR_BIT = uint24(1) << 22;
    bytes4 private constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));

    FarWriteHost private fhost;
    address private topper = address(0x70B9E4);
    uint32 private topperId;
    uint24 private probe;

    struct Run {
        bytes32 awardDigest;
        bytes32 farDigest;
        uint256 rounds;
        uint256 farFilled;
        uint256 topperCandidates;
        uint256 refused;
        uint256 toppedUp;
        uint256 attacks;
    }

    function setUp() public {
        // A word the independent BAF gate admits.
        word = uint256(keccak256("far-future-baf-freeze")) | 1;
        while ((EntropyLib.hash2(RngTags.BAF_GATE, word) & 1) == 0) word += 2;
        _deployProtocol();
        vm.warp(block.timestamp + 40 days);
        TQ.retireCompleted(address(game), LVL + 1);
        vm.etch(address(game), type(FarWriteHost).runtimeCode);
        host = BafStageHost(payable(address(game)));
        fhost = FarWriteHost(payable(address(game)));
        host.seedSession(LVL, word, false);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        host.seedPools(40 ether, 200 ether, 0, LVL - 1, 35 ether);
        _seedBracket(LVL);
        _armDepositDraw();
        vm.deal(address(game), address(game).balance + 2_000 ether);

        // The topper holds a far-future lane at every far level and carries the largest BAF score.
        fhost.seedLanes(topper, LVL + 2, LVL + 100);
        vm.deal(topper, 1_000 ether);
        topperId = game.walletIdOf_g3120(topper);
        vm.prank(ContractAddresses.COINFLIP);
        jackpots.recordBafFlip(topperId, LVL, 1_000_000_000 ether);
        host.seedPools(40 ether, 200 ether, 0, LVL - 1, 35 ether);
        host.seedFrozen(true, 0, 2 ether);
    }

    function testFarDrawsIgnorePostRequestWrites() public {
        // A whale pass queues every second level from its start, so the probe is an odd offset.
        probe = LVL + 31;
        assertGt(fhost.farLane(topperId, probe) & 0x80000000, 0, "fixture: the topper holds far lanes");
        host.seedSession(LVL, word, false);
        host.daily(9_500_000);
        assertEq(host.workView().kind, 7, "the BAF award stage is armed");
        uint256 armed = vm.snapshotState();

        Run memory base = _run(false);
        assertEq(base.rounds, 48, "every scatter round logged its slate");
        assertGt(base.farFilled, 0, "the far-future rounds sampled live lanes");
        assertGt(base.topperCandidates, 0, "the topper's lanes were among the sampled candidates");

        assertTrue(vm.revertToStateAndDelete(armed));
        Run memory hit = _run(true);
        assertEq(hit.refused, 4 * hit.attacks, "every new far lane was refused by the lock, at every call");
        assertEq(hit.toppedUp, hit.attacks, "the top-up on the existing lanes landed before every call");
        assertGt(hit.attacks, 1, "the writers ran between award calls");
        assertEq(hit.rounds, base.rounds, "same rounds");
        assertEq(hit.topperCandidates, base.topperCandidates, "same sampled topper lanes");
        assertEq(hit.farDigest, base.farDigest, "far-future lengths and lane ids are unchanged");
        assertEq(hit.awardDigest, base.awardDigest, "candidates, winners and awards are unchanged");

        // Control: with the lock released the same new whale pass lands and adds far lanes, so
        // the refusals above are the lock's.
        fhost.setLock(false);
        bytes32 farBefore = _farDigest();
        address control = address(0xF00DC0);
        vm.deal(control, 1_000 ether);
        vm.prank(control);
        (bool ok, bytes memory err) = address(game).call{value: 50 ether}(
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        assertTrue(ok, string.concat("unlocked, a new whale pass lands: ", vm.toString(err)));
        assertTrue(_farDigest() != farBefore, "unlocked, the new whale pass adds far lanes");
    }

    function _run(bool attack) private returns (Run memory r) {
        for (uint256 calls; host.workView().kind == 7; ++calls) {
            assertLt(calls, 40, "BAF completes");
            if (attack) _attack(r);
            vm.recordLogs();
            host.daily(ONE);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                r.awardDigest = keccak256(abi.encode(r.awardDigest, logs[j].topics, logs[j].data));
                if (logs[j].topics[0] != CANDIDATES) continue;
                (uint16 round, uint32[] memory candidates) = abi.decode(logs[j].data, (uint16, uint32[]));
                assertEq(uint256(round), r.rounds, "rounds appear in order");
                ++r.rounds;
                for (uint256 k; k < candidates.length; ++k) {
                    if (round >= 24 && candidates[k] != 0) ++r.farFilled;
                    if (candidates[k] == topperId) ++r.topperCandidates;
                }
            }
        }
        r.farDigest = _farDigest();
    }

    /// @dev Lengths and lane ids of the far-future queues the draws read (levels LVL+2..LVL+100).
    function _farDigest() private view returns (bytes32 digest) {
        for (uint24 t = LVL + 2; t <= LVL + 100; ++t) {
            uint256 len = TQ.length(address(game), t | FAR_BIT);
            digest = keccak256(abi.encode(digest, t, len));
            for (uint256 i; i < len; ++i) {
                digest = keccak256(abi.encode(digest, TQ.ownerIdAt(address(game), t | FAR_BIT, i)));
            }
        }
    }

    /// @dev Writers before one award call: a fresh account's whale, lazy and deity passes and a
    ///      half-pass claim would each add far lanes and are refused by the lock; near tickets
    ///      land; the topper's second whale pass lands and tops up a lane it owns.
    function _attack(Run memory r) private {
        ++r.attacks;
        address stranger = address(uint160(0xF00D0000 + r.attacks));
        vm.deal(stranger, 1_000 ether);
        r.refused += _refusedLocked(stranger, 50 ether,
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        r.refused += _refusedLocked(stranger, 10 ether,
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0)));
        r.refused += _refusedLocked(stranger, 100 ether,
            abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(9), bytes32(0)));
        uint32 claimer = host.seedWallet(address(uint160(0xC1A100 + r.attacks)));
        fhost.giveHalfPasses(claimer, 8);
        r.refused += _refusedLocked(host.walletKeyOf(claimer), 0,
            abi.encodeWithSignature("claimWhalePass(uint32)", claimer));
        // Near tickets for a fresh account land on the near write side.
        vm.prank(stranger);
        (bool nearOk,) = address(game).call{value: 5 ether}(abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
        assertTrue(nearOk, "near tickets for a fresh account land under the lock");
        // A top-up on lanes the topper already holds.
        uint256 before = fhost.farLane(topperId, probe) & 0x3fffffff;
        vm.prank(topper);
        (bool ok,) = address(game).call{value: 50 ether}(
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        assertTrue(ok, "the topper's whale pass lands under the lock");
        if ((fhost.farLane(topperId, probe) & 0x3fffffff) > before) ++r.toppedUp;
        vm.getRecordedLogs();
    }

    function _refusedLocked(address who, uint256 value, bytes memory call_) private returns (uint256) {
        vm.deal(who, who.balance + value);
        vm.prank(who);
        (bool ok, bytes memory err) = address(game).call{value: value}(call_);
        return !ok && bytes4(err) == RNG_LOCKED ? 1 : 0;
    }
}

/// @notice The purchase-phase battle's far-future award walk on a real request: the request locks
///         the battle, the word applies, and the walk reads far lanes while writers try to add
///         lanes (fresh accounts buying passes) and to top up lanes (a holder of every far lane
///         buying another whale pass) after the request, after the word, and between every two
///         battle steps.
contract FarFutureBattleLockFreeze is PurchaseBattleStagesBase {
    uint24 private constant FAR_BIT = uint24(1) << 22;
    bytes4 private constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));
    bytes32 private constant BATTLE_STARTED = keccak256("JackpotBattleStarted(uint64,uint24,uint256,uint256,uint256)");
    address private constant TOPPER = address(0x70B9E5);
    uint256 private strangers;

    struct Walk {
        bytes32 digest;
        uint256 entries;
        uint256 steps;
    }

    /// @dev `_start` with one change: before the request a holder buys a whale pass, so it holds
    ///      a lane at every far level the walk reads and a second pass only tops them up.
    function setUp() public {
        PurchaseDailySeeder.Shape memory s = _shape(128, 0, FF_HOLDERS, NEXT_POOL_QUIET, PREV_POOL_OPEN25);
        _seedFresh(s);
        vm.deal(TOPPER, 1_000 ether);
        vm.prank(TOPPER);
        game.purchaseWhalePass{value: 10 ether}(0, 1, bytes32(0));
        _armFreshWord(s.word, 400);
        battle = IJackpotBattle(address(crapsBattle));
        (, uint256 added, bool started,) = battle.jackpotProgress();
        assertGt(added, 0, "the request locked the battle");
        assertFalse(started, "the field waits for the word");
        assertTrue(game.rngLocked(), "the daily lock is held");
        assertGt(_topperOwed(), 0, "fixture: the holder owns far lanes");
    }

    function testFarDrawsIgnorePostRequestWrites() public {
        uint256 snap = vm.snapshotState();

        // Baseline: the word applies and the battle walks the far queues, one step at a time.
        _apply();
        Walk memory base = _walk(false);
        assertGt(base.entries, 0, "the battle drew entries from the far queues");
        assertGt(base.steps, 1, "the walk spans several steps");
        bytes32 baseFar = _farState();

        // Attack: writers after the request, after the word, and between every two steps.
        assertTrue(vm.revertToStateAndDelete(snap));
        bytes32 farAtRequest = _farState();
        _attackWriters();
        assertEq(_farState(), farAtRequest, "far lengths and lane ids do not move after the request");
        _apply();
        _attackWriters();
        Walk memory hit = _walk(true);
        assertEq(hit.steps, base.steps, "the same battle steps");
        assertEq(hit.entries, base.entries, "same battle entries");
        assertEq(hit.digest, base.digest, "battle seats and winners are unchanged");
        assertEq(_farState(), baseFar, "far lengths and lane ids after the walk match the baseline");
    }

    /// @dev The battle's steps, one mining call each, until the battle completes; with `attack`,
    ///      the writers run before every step. Digests the walk's entry and start records and the
    ///      final round.
    function _walk(bool attack) private returns (Walk memory w) {
        (uint64 slot,,,) = battle.jackpotProgress();
        uint256 from = streamCursor;
        for (;; ++w.steps) {
            (,,, bool complete) = battle.jackpotProgress();
            if (complete) break;
            assertLt(w.steps, 600, "the battle completes");
            assertTrue(game.rngLocked(), "the lock holds between battle steps");
            if (attack) _attackWriters();
            assertTrue(_streamCall(), "a battle step ran");
        }
        for (uint256 i = from; i < streamLogs.length; ++i) {
            Vm.Log storage l = streamLogs[i];
            if (l.topics.length == 0) continue;
            if (l.topics[0] == BATTLE_ENTRY_SIG) ++w.entries;
            if (l.topics[0] == BATTLE_ENTRY_SIG || l.topics[0] == BATTLE_STARTED) {
                w.digest = keccak256(abi.encode(w.digest, l.topics, l.data));
            }
        }
        (CrapsBattleStorage.JackpotRound memory round, uint256 board, uint64 cursor) =
            CrapsLensReader.jackpotBattleOf(address(crapsBattle), slot);
        w.digest = keccak256(abi.encode(w.digest, round, board, cursor));
    }

    function _farState() private view returns (bytes32 digest) {
        uint24 pl = game.currentLvl() + 1;
        for (uint24 t = pl + 1; t <= pl + 99; ++t) {
            uint256 len = TQ.length(address(game), t | FAR_BIT);
            digest = keccak256(abi.encode(digest, t, len));
            for (uint256 i; i < len; ++i) {
                digest = keccak256(abi.encode(digest, TQ.ownerIdAt(address(game), t | FAR_BIT, i)));
            }
        }
    }

    /// @dev The holder's owed far-future entries summed over its 100 lane positions.
    function _topperOwed() private view returns (uint256 owed) {
        uint32 id = game.walletIdOf_g3120(TOPPER);
        uint256 base = uint256(keccak256(abi.encode(uint256(id), GameSlots.FAR_FUTURE_OWED)));
        for (uint256 k; k < 13; ++k) {
            uint256 word = uint256(vm.load(address(game), bytes32(base + k)));
            for (uint256 j; j < 8 && k * 8 + j < 100; ++j) owed += (word >> (j * 32)) & 0x3fffffff;
        }
    }

    /// @dev One round of writers, each pinned: a fresh account's whale, lazy and deity passes are
    ///      refused by the lock (each would add far lanes); its near tickets land; the holder's
    ///      second whale pass lands and tops up the lanes it owns.
    function _attackWriters() private {
        address stranger = address(uint160(0xF00D0000 + strangers++));
        vm.deal(stranger, 1_000 ether);
        _refused(stranger, 50 ether, RNG_LOCKED, "a new whale pass is refused by the lock",
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        _refused(stranger, 10 ether, RNG_LOCKED, "a new lazy pass is refused by the lock",
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0)));
        _refused(stranger, 100 ether, RNG_LOCKED, "a new deity pass is refused by the lock",
            abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(9), bytes32(0)));
        vm.prank(stranger);
        (bool nearOk,) = address(game).call{value: 5 ether}(abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
        assertTrue(nearOk, "near tickets for a fresh account land under the lock");
        uint256 before = _topperOwed();
        vm.prank(TOPPER);
        (bool ok, bytes memory err) = address(game).call{value: 10 ether}(
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        assertTrue(ok, string.concat("the holder's top-up lands under the lock: ", vm.toString(err)));
        assertGt(_topperOwed(), before, "the top-up added to the lanes the holder owns");
        vm.getRecordedLogs();
    }

    function _refused(address who, uint256 value, bytes4 sel, string memory what, bytes memory call_) private {
        vm.prank(who);
        (bool ok, bytes memory err) = address(game).call{value: value}(call_);
        assertFalse(ok, what);
        assertEq(bytes4(err), sel, what);
    }
}

/// @dev The production Coinflip with unsettled winning days written for one account.
contract WinningDaysSeeder is CoinflipStakeSetter {
    function seed(uint32 id, uint24 latest, uint24 gap) external {
        PlayerCoinflipState storage s = playerState[id];
        s.lastClaim = latest - gap;
        flipsClaimableDay = latest;
        requestedDailyIdx = latest;
        for (uint24 d = latest - gap + 1; d <= latest; ++d) {
            _setFlipStake(d, id, 2000);
            _storeDayResult(d, 100, true);
        }
        _setFlipStake(latest + 1, id, 500);
    }

    /// @dev `id` holds an auto-rebuy position started at `startDay` (roll everything).
    function seedRebuy(uint32 id, uint24 startDay) external {
        PlayerCoinflipState storage s = playerState[id];
        s.autoRebuyEnabled = true;
        s.autoRebuyUnlimited = true;
        s.autoRebuyStop = 1;
        s.autoRebuyStartDay = startDay;
    }
}

/// @dev The BAF stage host with an owner-lane seam: an account held by a lender, as a loan
///      seizure leaves it, so the sweep door has an acquired account to collect.
contract F2BafHost is BafStageHost {
    function seedAcquired(uint32 id, uint32 lender) external {
        uint256 slot = _walletSlot(id);
        uint256 element;
        assembly ("memory-safe") { element := sload(slot) }
        element = (element & ~(uint256(type(uint32).max) << 160)) | (uint256(lender) << 160);
        assembly ("memory-safe") { sstore(slot, element) }
    }
}

/// @title F2DoorsAfterBafRequest -- FLIP doors through the BAF award stage.
/// @notice After the level-x0 request (the level is promoted and the lock is held), before the
///         call that consumes the word and again between every award call, claims, deposits, a
///         zero gift, transfers, a transferFrom that pulls winnings, a Decimator burn, a FLIP
///         redemption, the auto-rebuy toggle, take-profit and carry claim, a sweep of an acquired
///         account and the Vault's deposit through the owner's direct route credit FLIP stakes and
///         settle winning days. Every credit they record lands in the next bracket; the closing
///         bracket's board, its winners and its prizes equal the door-free run at every chunk.
///         The word sits in storage from the start (the fixture seeds the session with it); none
///         of the doors reads it.
contract F2DoorsAfterBafRequest is BafBracketFixture {
    uint24 private constant LVL = 20;
    uint256 private word;
    bytes32 private constant CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    bytes32 private constant RECORDED = keccak256("BafFlipRecorded(uint32,uint24,uint256,uint256)");
    bytes32 private constant SWEPT = keccak256("AccountSwept(uint32,uint32,uint256,uint256)");
    bytes32 private constant DIRECT = keccak256("DirectAction(address,bytes4,uint256)");
    bytes32 private constant TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes4 private constant NOT_DECIMATOR_WINDOW = bytes4(keccak256("NotDecimatorWindow()"));
    uint256 private constant ONE = GasBounds.BAF_AWARD_GROUP + GasBounds.BAF_AWARD_TAIL
        + GasBounds.DAILY_PHASE_TAIL + 150_000;
    /// @dev Window kinds: after the request before the word is consumed; between award calls.
    uint8 private constant W_PRE = 0;
    uint8 private constant W_AWARD = 1;
    uint8 private constant DOOR_COUNT = 12;

    address private actor = address(0xAC70F);
    address private victim = address(0x71C71);
    address private spender = address(0x5BE4D);
    address private toggler = address(0x7066E);
    address private carrier = address(0xCA441);
    address private held = address(0xACB01);
    uint32 private actorId;
    uint32 private victimId;
    uint32 private togglerId;
    uint32 private carrierId;
    uint32 private heldId;

    uint256[12][2] private _landed;
    uint256[12][2] private _refused;
    bytes4[12][2] private _refusal;
    uint256 private _awardWindows;
    bool private _rebuyOn;

    struct Run {
        bytes32 awardDigest;
        uint256 rounds;
        uint256 nextBracket;
        uint256 closingBracket;
    }

    function setUp() public {
        word = uint256(keccak256("f2-baf-doors")) | 1;
        while ((EntropyLib.hash2(RngTags.BAF_GATE, word) & 1) == 0) word += 2;
        _deployProtocol();
        vm.warp(block.timestamp + 40 days);
        TQ.retireCompleted(address(game), LVL + 1);
        vm.etch(address(game), type(F2BafHost).runtimeCode);
        host = BafStageHost(payable(address(game)));
        host.seedSession(LVL, word, false);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        host.seedPools(40 ether, 200 ether, 0, LVL - 1, 35 ether);
        host.seedFrozen(true, 0, 2 ether);
        _seedBracket(LVL);
        _armDepositDraw();
        vm.deal(address(game), address(game).balance + 2_000 ether);
        actorId = host.seedWallet(actor);
        victimId = host.seedWallet(victim);
        togglerId = host.seedWallet(toggler);
        carrierId = host.seedWallet(carrier);
        heldId = host.seedWallet(held);
        // Every door account holds unsettled winning days: the claim walks record them for the
        // bracket. The carrier rolls on auto-rebuy; the held account belongs to sDGNRS.
        uint24 latest = game.currentDayView_g542950();
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(WinningDaysSeeder).runtimeCode);
        WinningDaysSeeder(address(coinflip)).seed(actorId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(victimId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(togglerId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(carrierId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(heldId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seedRebuy(carrierId, latest - 5);
        vm.etch(address(coinflip), code);
        uint32 sdgnrsId = game.walletIdOf_g3120(address(sdgnrs));
        assertGt(sdgnrsId, 0, "fixture: sDGNRS holds a wallet ID");
        F2BafHost(payable(address(game))).seedAcquired(heldId, sdgnrsId);
        assertEq(game.acquiredBuyer(heldId), sdgnrsId, "fixture: the held account belongs to sDGNRS");
        vm.startPrank(address(game));
        coin.mintForGame_g152734(actor, 1_000_000);
        coin.mintForGame_g152734(address(vault), 1_000_000);
        vm.stopPrank();
        vm.deal(actor, 100 ether);
        vm.prank(victim);
        coin.approve(spender, type(uint256).max);
        // The Vault owner's DGVE sits in governance from an earlier block.
        address creator = ContractAddresses.CREATOR;
        DegenerusVaultShare token = ownerGovernance.dgve();
        uint256 shares = token.balanceOf(creator);
        vm.startPrank(creator);
        token.approve(address(ownerGovernance), shares);
        ownerGovernance.deposit(shares, address(0));
        vm.stopPrank();
        vm.roll(vm.getBlockNumber() + 1);
    }

    function testF2DoorsAfterBafRequest() public {
        host.seedSession(LVL, word, false);
        uint256 armed = vm.snapshotState();

        Run memory base = _run(false);
        assertEq(base.rounds, 48, "every scatter round logged its slate");
        (uint64 epochA, uint8 topA, bool skippedA, uint256 boardA) = _bracketBoard(LVL);

        assertTrue(vm.revertToStateAndDelete(armed));
        Run memory hit = _run(true);
        _doorTable();
        assertGt(hit.nextBracket, 0, "credits recorded after the request landed in the next bracket");
        assertEq(hit.closingBracket, 0, "no credit was recorded in the closing bracket");
        assertEq(hit.rounds, base.rounds, "same rounds");
        assertEq(hit.awardDigest, base.awardDigest, "candidates, winners and prizes equal the door-free run");
        (uint64 epochB, uint8 topB, bool skippedB, uint256 boardB) = _bracketBoard(LVL);
        assertEq(epochB, epochA);
        assertEq(topB, topA);
        assertEq(skippedB, skippedA);
        assertEq(boardB, boardA, "the closing bracket's board is the door-free run's");
        uint256 failures;
        for (uint8 d; d < DOOR_COUNT; ++d) {
            for (uint8 w; w < 2; ++w) {
                if (d == 4) {
                    // The Decimator window is open only through levels x4 (DegenerusGameAdvanceModule
                    // opens it at x4 and closes it at x5): at the x0 award stage the burn is refused
                    // by that gate in every window.
                    if (_landed[w][d] == 0 && _refused[w][d] != 0 && _refusal[w][d] == NOT_DECIMATOR_WINDOW) continue;
                    ++failures;
                    emit log(string.concat("EXPECTED REFUSED NotDecimatorWindow: window ", vm.toString(uint256(w))));
                    continue;
                }
                // Once before the word is consumed, and before every award call.
                uint256 calls = w == W_PRE ? 1 : _awardWindows;
                if (_landed[w][d] == calls) continue;
                ++failures;
                emit log(string.concat("EXPECTED LANDED AT EVERY CALL: ", _doorName(d), " window ",
                    vm.toString(uint256(w)), " landed ", vm.toString(_landed[w][d]), " of ", vm.toString(calls)));
            }
        }
        assertGt(_awardWindows, 1, "the award stage spans several calls");
        assertEq(failures, 0, "every door landed (the burn refused by its window gate) before the word was consumed and before every award call");
    }

    /// @dev The call that consumes the word (consolidation, BAF reservation), then the award calls
    ///      until the stage ends; with `doors`, the doors run before each of them.
    function _run(bool doors) private returns (Run memory r) {
        if (doors) _doors(r, W_PRE, 0);
        vm.recordLogs();
        host.daily(9_500_000);
        _digest(r, vm.getRecordedLogs());
        assertEq(host.workView().kind, 7, "the BAF award stage is armed");
        for (uint256 calls; host.workView().kind == 7; ++calls) {
            assertLt(calls, 40, "BAF completes");
            if (doors) _doors(r, W_AWARD, calls + 1);
            vm.recordLogs();
            host.daily(ONE);
            _digest(r, vm.getRecordedLogs());
        }
    }

    function _digest(Run memory r, Vm.Log[] memory logs) private pure {
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != ContractAddresses.GAME || logs[j].topics.length == 0) continue;
            r.awardDigest = keccak256(abi.encode(r.awardDigest, logs[j].topics, logs[j].data));
            if (logs[j].topics[0] == CANDIDATES) ++r.rounds;
        }
    }

    function _door(Run memory r, uint8 w, uint8 d, address caller, address target, bytes memory data, bytes32 effect)
        private
        returns (bool landed)
    {
        vm.recordLogs();
        vm.prank(caller);
        (bool ok, bytes memory err) = target.call(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        landed = ok && effect == bytes32(0);
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].topics.length == 0) continue;
            if (ok && logs[j].topics[0] == effect) landed = true;
            if (logs[j].emitter != address(jackpots) || logs[j].topics[0] != RECORDED) continue;
            uint256 lvl = uint256(logs[j].topics[2]);
            if (lvl == LVL) ++r.closingBracket;
            else if (lvl == LVL + 10) ++r.nextBracket;
        }
        if (landed) {
            ++_landed[w][d];
        } else {
            ++_refused[w][d];
            _refusal[w][d] = ok ? bytes4(0xffffffff) : bytes4(err);
        }
    }

    function _doors(Run memory r, uint8 w, uint256 round) private {
        if (w == W_AWARD) ++_awardWindows;
        _door(r, w, 0, actor, address(coinflip),
            abi.encodeWithSignature("playCoinflip(uint32,uint256)", uint32(0), uint256(100 + round)), 0);
        _door(r, w, 1, actor, address(coinflip),
            abi.encodeWithSignature("playCoinflip(uint32,uint256)", victimId, uint256(0)), 0);
        _door(r, w, 2, actor, address(coinflip),
            abi.encodeWithSignature("claimCoinflips(uint32,uint256)", uint32(0), type(uint256).max), 0);
        _door(r, w, 3, actor, address(coin),
            abi.encodeWithSignature("transfer(address,uint256)", victim, uint256(10)), 0);
        _door(r, w, 4, actor, address(coin),
            abi.encodeWithSignature("decimatorBurn(uint32,uint256,uint32)", uint32(0), uint256(2_000), uint32(0)), 0);
        _door(r, w, 5, actor, address(game), abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(400)), 0);
        // The victim holds only the actor's small transfers: the pull settles its winning days.
        _door(r, w, 6, spender, address(coin),
            abi.encodeWithSignature("transferFrom(address,address,uint256)", victim, actor, uint256(50 + round)), TRANSFER);
        bool enable = !_rebuyOn;
        if (_door(r, w, 7, toggler, address(coinflip),
            abi.encodeWithSignature("setCoinflipAutoRebuy(uint32,bool,uint256)", uint32(0), enable, uint256(0)), 0)) {
            _rebuyOn = enable;
        }
        _door(r, w, 8, carrier, address(coinflip),
            abi.encodeWithSignature("setCoinflipAutoRebuyTakeProfit(uint32,uint256)", uint32(0), uint256(1_000 + round)), 0);
        _door(r, w, 9, carrier, address(coinflip),
            abi.encodeWithSignature("claimCoinflipCarry(uint32,uint256)", uint32(0), uint256(100)), 0);
        uint32[] memory swept = new uint32[](1);
        swept[0] = heldId;
        _door(r, w, 10, spender, address(game), abi.encodeWithSignature("sweepAccounts(uint32[])", swept), SWEPT);
        bytes memory play = abi.encodeWithSignature("playCoinflip(uint32,uint256)", uint32(0), uint256(100));
        address[] memory owners = new address[](1);
        owners[0] = ContractAddresses.CREATOR;
        _door(r, w, 11, ContractAddresses.CREATOR, address(ownerGovernance), abi.encodeCall(ownerGovernance.directAction,
            (abi.encodeCall(vault.playerAction, (address(coinflip), play, 0)), owners)), DIRECT);
        if (round == 0) {
            emit log_named_uint("last BAF resolved day", jackpots.getLastBafResolvedDay());
            emit log_named_uint("game day", game.currentDayView_g542950());
        }
    }

    function _doorName(uint8 d) private pure returns (string memory) {
        if (d == 0) return "playCoinflip self";
        if (d == 1) return "playCoinflip zero gift";
        if (d == 2) return "claimCoinflips";
        if (d == 3) return "FLIP transfer";
        if (d == 4) return "decimatorBurn";
        if (d == 5) return "redeemFlip";
        if (d == 6) return "FLIP transferFrom";
        if (d == 7) return "setCoinflipAutoRebuy";
        if (d == 8) return "setCoinflipAutoRebuyTakeProfit";
        if (d == 9) return "claimCoinflipCarry";
        if (d == 10) return "sweepAccounts";
        return "OWNER_GOVERNANCE.directAction";
    }

    function _doorTable() private {
        emit log_named_uint("award windows", _awardWindows);
        for (uint8 d; d < DOOR_COUNT; ++d) {
            for (uint8 w; w < 2; ++w) {
                emit log(string.concat(_doorName(d), " | window ", vm.toString(uint256(w)), " | landed ",
                    vm.toString(_landed[w][d]), " | refused ", vm.toString(_refused[w][d]), " | last refusal ",
                    vm.toString(abi.encodePacked(_refusal[w][d]))));
            }
        }
    }
}

/// @title BafAwardIgnoresMidStageClaims -- claims after the x0 request do not reach the draw.
/// @notice After the x0 request (level promoted, lock held), before the call that consumes the word
///         and between the calls of `runBafAwards`, a challenger claims its winning coinflip days,
///         another account pulls a FLIP shortfall through a transfer, and a skipped bracket's
///         consolation is claimed. The award stage's candidates, winners, prizes, head winners and
///         board equal the claim-free run at every chunk; each credit the claims record lands in the
///         next bracket, and the challenger sitting in the sampled slates keeps its closing-bracket
///         score. The entries variant settles the winning days through paid entries instead: a FLIP
///         Degenerette bet, a FLIP ticket redemption, an ETH purchase and a growth-market bet.
contract BafAwardIgnoresMidStageClaims is BafBracketFixture {
    uint24 private constant LVL = 20;
    uint256 private word;
    bytes32 private constant CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    bytes32 private constant RECORDED = keccak256("BafFlipRecorded(uint32,uint24,uint256,uint256)");
    bytes32 private constant CONSOLATION = keccak256("BafConsolationClaimed(uint32,uint24,uint256,uint256)");
    bytes32 private constant BET_PLACED = keccak256("BetPlaced(uint32,uint24,bool,uint256)");
    bytes4 private constant MARKET_CLOSED = bytes4(keccak256("MarketClosed()"));
    uint256 private constant ONE = GasBounds.BAF_AWARD_GROUP + GasBounds.BAF_AWARD_TAIL
        + GasBounds.DAILY_PHASE_TAIL + 150_000;
    uint8 private constant W_PRE = 0;
    uint8 private constant W_AWARD = 1;
    uint8 private constant DOOR_COUNT = 8;

    address private actor = address(0xAC70F);
    address private victim = address(0x71C71);
    address private bystander = address(0xC0115);
    uint32 private actorId;
    uint32 private victimId;
    uint32 private bystanderId;
    address private drawer = address(0xD4A7);
    uint32 private drawerId;
    address[2] private bettors = [address(0xBE7701), address(0xBE7702)];
    bool private throughEntries;

    uint256[8][2] private _landed;
    uint256[8][2] private _refused;
    bytes4[8][2] private _refusal;
    bool[2] private _windowSeen;

    struct Run {
        bytes32 awardDigest;
        bytes32 boardDigest;
        uint256 rounds;
        uint256 nextBracket;
        uint256 closingBracket;
        uint256 consolations;
    }

    function setUp() public {
        word = uint256(keccak256("r3j-mid-stage-claims")) | 1;
        while ((EntropyLib.hash2(RngTags.BAF_GATE, word) & 1) == 0) word += 2;
        _deployProtocol();
        vm.warp(block.timestamp + 40 days);
        TQ.retireCompleted(address(game), LVL + 1);
        vm.etch(address(game), type(BafStageHost).runtimeCode);
        host = BafStageHost(payable(address(game)));
        host.seedSession(LVL, word, false);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        host.seedPools(40 ether, 200 ether, 0, LVL - 1, 35 ether);
        host.seedFrozen(true, 0, 2 ether);
        _seedBracket(LVL);
        _armDepositDraw();
        vm.deal(address(game), address(game).balance + 2_000 ether);
        actorId = host.seedWallet(actor);
        victimId = host.seedWallet(victim);
        bystanderId = host.seedWallet(bystander);
        drawerId = host.seedWallet(drawer);
        uint32[2] memory bettorIds = [host.seedWallet(bettors[0]), host.seedWallet(bettors[1])];

        // The challenger holds a closing-bracket score and sits in every trait bucket of the stage's
        // bands, so every sampled slate can name it; the challengers, the drawer and the bettors
        // hold unclaimed winning days and no FLIP.
        vm.startPrank(ContractAddresses.COINFLIP);
        jackpots.recordBafFlip(actorId, LVL, 500 ether);
        vm.stopPrank();
        for (uint256 t; t < 256; ++t) host.seedOneEntry(LVL, uint8(t), actor);
        uint24 latest = game.currentDayView_g542950();
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(WinningDaysSeeder).runtimeCode);
        WinningDaysSeeder(address(coinflip)).seed(actorId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(victimId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(drawerId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(bettorIds[0], latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(bettorIds[1], latest, 5);
        vm.etch(address(coinflip), code);
        vm.deal(drawer, 10 ether);
        vm.deal(bettors[0], 10 ether);
        vm.deal(bettors[1], 10 ether);

        // The bystander's only score is in bracket 0, which shares its word with bracket 20 and is
        // skipped: its consolation claim is open all through the stage.
        vm.prank(ContractAddresses.COINFLIP);
        jackpots.recordBafFlip(bystanderId, 0, 9_000 ether);
        uint24 today = game.currentDayView_g542950();
        vm.prank(ContractAddresses.GAME);
        jackpots.markBafSkippedAt(0, today);
    }

    function _scoreWord(uint32 id, uint24 lvl) private view returns (uint256) {
        return uint256(vm.load(address(jackpots),
            bytes32(uint256(keccak256(abi.encode(uint256(id), uint256(0)))) + ((lvl / 10) & 1))));
    }

    /// @dev The bracket score as the draw reads it: zero unless the word carries the bracket's tag and epoch.
    function _score(uint32 id, uint24 lvl) private view returns (uint256) {
        uint256 w = _scoreWord(id, lvl);
        if (uint24(w >> 232) != lvl) return 0;
        return uint168(w);
    }

    /// The same stage with the winning days settled through entries only: a FLIP Degenerette bet, a
    /// FLIP ticket redemption and a growth-market bet by accounts with no FLIP pull their shortfall
    /// from their winning days; an ETH purchase by the same accounts lands under the lock.
    function testBafCreditThroughEntriesAfterX0Request() public {
        throughEntries = true;
        testBafAwardIgnoresMidStageClaims();
    }

    function testBafAwardIgnoresMidStageClaims() public {
        host.seedSession(LVL, word, false);
        uint256 challenger = _score(actorId, LVL);
        assertGt(challenger, 0, "fixture: the challenger holds a closing-bracket score");
        assertEq(_score(bystanderId, LVL), 0, "fixture: the bystander holds no closing-bracket score");
        uint256 armed = vm.snapshotState();

        Run memory base = _run(false);
        assertEq(base.rounds, 48, "every scatter round logged its slate");
        uint32[3] memory headsAfterBase = _heads();
        uint256 challengerAfterBase = _score(actorId, LVL);
        bytes32[] memory baseTrail = _trail;
        bytes32[] memory baseHeads = _trailHeads;
        bytes[] memory baseData = _trailData;
        bytes32[] memory baseRaw = _rawTrail;

        assertTrue(vm.revertToStateAndDelete(armed));
        delete _trail;
        delete _rawTrail;
        delete _trailHeads;
        delete _trailData;
        Run memory hit = _run(true);
        _doorTable();
        emit log_named_uint("game logs: claim-free", baseTrail.length);
        emit log_named_uint("game logs: with doors", _trail.length);
        // Diagnostic: every event kind whose raw data differs between the runs.
        bytes32[] memory kinds = new bytes32[](16);
        uint256 kindCount;
        for (uint256 i; i < baseRaw.length && i < _rawTrail.length; ++i) {
            if (baseRaw[i] == _rawTrail[i] || baseHeads[i] != _trailHeads[i]) continue;
            bool seen;
            for (uint256 k; k < kindCount; ++k) if (kinds[k] == baseHeads[i]) seen = true;
            if (seen || kindCount == kinds.length) continue;
            kinds[kindCount++] = baseHeads[i];
            emit log_named_bytes32("event kind whose raw data differs", baseHeads[i]);
        }
        for (uint256 i; i < baseTrail.length && i < _trail.length; ++i) {
            if (baseTrail[i] == _trail[i]) continue;
            emit log_named_uint("first differing game log", i);
            emit log_named_bytes32("claim-free topic", baseHeads[i]);
            emit log_named_bytes32("doors topic", _trailHeads[i]);
            emit log_named_bytes("claim-free data", baseData[i]);
            emit log_named_bytes("doors data", _trailData[i]);
            break;
        }
        assertGt(hit.nextBracket, 0, "credits recorded by the claims landed in the next bracket");
        assertEq(hit.closingBracket, 0, "no credit was recorded in the closing bracket");
        if (!throughEntries) assertEq(hit.consolations, 1, "the skipped bracket's consolation was claimed after the request");
        assertEq(_score(bystanderId, LVL), 0, "the bystander still reads zero in the closing bracket");
        assertEq(hit.rounds, base.rounds, "same rounds");
        assertEq(hit.awardDigest, base.awardDigest, "candidates, winners and awards equal the claim-free run");
        assertEq(hit.boardDigest, base.boardDigest, "the board, its length and its lane equal the claim-free run at every chunk");
        uint32[3] memory headsAfterHit = _heads();
        for (uint256 i; i < 3; ++i) {
            assertEq(headsAfterHit[i], headsAfterBase[i], "head winners equal the claim-free run");
        }
        assertEq(_score(actorId, LVL), challenger, "the challenger's closing-bracket score is constant");
        assertEq(challengerAfterBase, challenger, "and constant in the claim-free run");

        uint256 failures;
        if (throughEntries) {
            for (uint8 w; w < 2; ++w) {
                failures += _expectLanded(3, w) + _expectLanded(4, w) + _expectLanded(5, w);
            }
            // The growth market opens with the jackpot phase, which the call consuming the word
            // starts: before it the bet is refused MarketClosed, after it the bet lands.
            failures += _expectRefused(6, W_PRE, MARKET_CLOSED) + _expectLanded(6, W_AWARD);
            failures += _expectLanded(7, W_PRE) + _expectLanded(7, W_AWARD);
        } else {
            for (uint8 w; w < 2; ++w) failures += _expectLanded(0, w) + _expectLanded(1, w);
            failures += _expectLanded(2, W_PRE);
        }
        assertEq(failures, 0, "every door landed (or was refused by its stated gate) in each window");
    }

    function _heads() private view returns (uint32[3] memory h) {
        for (uint8 i; i < 3; ++i) h[i] = jackpots.bafHeadWinner(LVL, word, i);
    }

    /// @dev The call that consumes the word, then the award calls until the stage ends; with
    ///      `claims`, the doors run before each of them.
    function _run(bool claims) private returns (Run memory r) {
        if (claims) _claims(r, W_PRE, 0);
        vm.recordLogs();
        host.daily(9_500_000);
        _digest(r, vm.getRecordedLogs());
        assertEq(host.workView().kind, 7, "the BAF award stage is armed");
        for (uint256 calls; host.workView().kind == 7; ++calls) {
            assertLt(calls, 40, "BAF completes");
            if (claims) _claims(r, W_AWARD, calls + 1);
            vm.recordLogs();
            host.daily(ONE);
            _digest(r, vm.getRecordedLogs());
        }
    }

    bytes32[] private _trail;
    bytes32[] private _rawTrail;
    bytes32[] private _trailHeads;
    bytes[] private _trailData;

    bytes32 private constant POOLS_SETTLED =
        keccak256("PoolsSettled(uint24,uint24,uint24,uint256,uint256,uint256,uint256,uint256,uint256)");
    bytes32 private constant POOL_SNAPSHOT =
        keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)");

    /// @dev In the entries variant the purchases pay ETH after the request, which moves pool and
    ///      claimable balances by design: the balance words of PoolsSettled (data words 2..7: next,
    ///      future, current, yield, claimable pool, claimable delta; the level is a topic, the day
    ///      and purchase start stay) and of PrizePoolDailySnapshot (six balances; the day stays)
    ///      are zeroed. Every other word of every Game log is compared, and the claims variant
    ///      compares every word.
    function _shown(Vm.Log memory log_) private view returns (bytes memory kept) {
        kept = bytes.concat(log_.data);
        if (!throughEntries) return kept;
        uint256 mask;
        if (log_.topics[0] == POOLS_SETTLED) mask = 0xfc;
        else if (log_.topics[0] == POOL_SNAPSHOT) mask = 0x3f;
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
    }

    function _digest(Run memory r, Vm.Log[] memory logs) private {
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != ContractAddresses.GAME || logs[j].topics.length == 0) continue;
            r.awardDigest = keccak256(abi.encode(r.awardDigest, logs[j].topics, _shown(logs[j])));
            _rawTrail.push(keccak256(abi.encode(logs[j].topics, logs[j].data)));
            _trail.push(keccak256(abi.encode(logs[j].topics, _shown(logs[j]))));
            _trailHeads.push(logs[j].topics[0]);
            _trailData.push(logs[j].data);
            if (logs[j].topics[0] == CANDIDATES) ++r.rounds;
        }
        (uint64 epoch, uint8 topLen, bool skipped, uint256 topBits) = _bracketBoard(LVL);
        r.boardDigest = keccak256(abi.encode(r.boardDigest, epoch, topLen, skipped, topBits));
    }

    function _door(Run memory r, uint8 w, uint8 d, address caller, address target, uint256 value, bytes memory data,
        bytes32 effect) private
    {
        vm.recordLogs();
        vm.prank(caller);
        (bool ok, bytes memory err) = target.call{value: value}(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool landed = ok && effect == bytes32(0);
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].topics.length == 0) continue;
            if (ok && logs[j].topics[0] == effect) landed = true;
            if (logs[j].emitter != address(jackpots)) continue;
            if (logs[j].topics[0] == CONSOLATION) ++r.consolations;
            if (logs[j].topics[0] != RECORDED) continue;
            uint256 lvl = uint256(logs[j].topics[2]);
            if (lvl == LVL) ++r.closingBracket;
            else if (lvl == LVL + 10) ++r.nextBracket;
        }
        if (landed) {
            ++_landed[w][d];
        } else {
            ++_refused[w][d];
            _refusal[w][d] = ok ? bytes4(0xffffffff) : bytes4(err);
        }
    }

    function _entries(Run memory r, uint8 w, uint256 round) private {
        bool first = !_windowSeen[w];
        _windowSeen[w] = true;
        _door(r, w, 3, drawer, address(game), 0, abi.encodeWithSignature(
            "betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(1), uint128(100 + round), uint8(1), uint8(5)), 0);
        _door(r, w, 4, drawer, address(game), 0,
            abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(400)), 0);
        _door(r, w, 5, drawer, address(game), 0.5 ether, abi.encodeCall(game.purchaseOrderFor,
            (uint32(0), uint256(400), uint256(0), bytes32(0), MintPaymentKind.DirectEth, false)), 0);
        if (first) {
            // One growth bet per wallet per round: a fresh bettor per window kind, made eligible
            // by its own purchase first.
            address bettor = bettors[w];
            _door(r, w, 7, bettor, address(game), 0.5 ether, abi.encodeCall(game.purchaseOrderFor,
                (uint32(0), uint256(400), uint256(0), bytes32(0), MintPaymentKind.DirectEth, false)), 0);
            _door(r, w, 6, bettor, address(parimutuel), 0, abi.encodeCall(parimutuel.placeBet, (uint32(0), true)), BET_PLACED);
        }
    }

    function _claims(Run memory r, uint8 w, uint256 round) private {
        if (throughEntries) return _entries(r, w, round);
        _door(r, w, 0, actor, address(coinflip), 0,
            abi.encodeWithSignature("claimCoinflips(uint32,uint256)", uint32(0), type(uint256).max), 0);
        // The victim holds no FLIP: the transfer pulls the shortfall from its winning days.
        _door(r, w, 1, victim, address(coin), 0,
            abi.encodeWithSignature("transfer(address,uint256)", bystander, uint256(50 + round)), 0);
        _door(r, w, 2, bystander, address(jackpots), 0,
            abi.encodeWithSignature("claimBafConsolation(uint32,uint24)", bystanderId, uint24(0)), CONSOLATION);
    }

    function _doorName(uint8 d) private pure returns (string memory) {
        if (d == 0) return "claimCoinflips";
        if (d == 1) return "FLIP transfer";
        if (d == 2) return "claimBafConsolation";
        if (d == 3) return "betDegenerette";
        if (d == 4) return "redeemFlip";
        if (d == 5) return "purchaseOrderFor";
        if (d == 6) return "PARIMUTUEL.placeBet";
        return "purchaseOrderFor (bettor)";
    }

    function _doorTable() private {
        for (uint8 d; d < DOOR_COUNT; ++d) {
            for (uint8 w; w < 2; ++w) {
                emit log(string.concat(_doorName(d), " | window ", vm.toString(uint256(w)), " | landed ",
                    vm.toString(_landed[w][d]), " | refused ", vm.toString(_refused[w][d]), " | last refusal ",
                    vm.toString(abi.encodePacked(_refusal[w][d]))));
            }
        }
    }

    function _expectLanded(uint8 d, uint8 w) private returns (uint256) {
        if (_landed[w][d] != 0) return 0;
        emit log(string.concat("EXPECTED LANDED: ", _doorName(d), " window ", vm.toString(uint256(w))));
        return 1;
    }

    function _expectRefused(uint8 d, uint8 w, bytes4 sel) private returns (uint256) {
        if (_landed[w][d] == 0 && _refused[w][d] != 0 && _refusal[w][d] == sel) return 0;
        emit log(string.concat("EXPECTED REFUSED: ", _doorName(d), " window ", vm.toString(uint256(w))));
        return 1;
    }
}
