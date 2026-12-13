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
        assertGt(hit.refused, 0, "new far lanes were refused under the lock");
        assertGt(hit.toppedUp, 0, "the top-up on the existing lane succeeded");
        assertEq(hit.rounds, base.rounds, "same rounds");
        assertEq(hit.topperCandidates, base.topperCandidates, "same sampled topper lanes");
        assertEq(hit.farDigest, base.farDigest, "far-future lengths and lane ids are unchanged");
        assertEq(hit.awardDigest, base.awardDigest, "candidates, winners and awards are unchanged");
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
        for (uint24 t = LVL + 2; t <= LVL + 99; ++t) {
            uint256 len = TQ.length(address(game), t | FAR_BIT);
            r.farDigest = keccak256(abi.encode(r.farDigest, t, len));
            for (uint256 i; i < len; ++i) {
                r.farDigest = keccak256(abi.encode(r.farDigest, TQ.ownerIdAt(address(game), t | FAR_BIT, i)));
            }
        }
    }

    function _attack(Run memory r) private {
        // Fresh accounts that would need new far lanes.
        address stranger = address(uint160(0xF00D0000 + r.refused));
        vm.deal(stranger, 1_000 ether);
        r.refused += _refusedLocked(stranger, 50 ether,
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        r.refused += _refusedLocked(stranger, 10 ether,
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0)));
        r.refused += _refusedLocked(stranger, 100 ether,
            abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(9), bytes32(0)));
        uint32 claimer = host.seedWallet(address(uint160(0xC1A100 + r.refused)));
        fhost.giveHalfPasses(claimer, 8);
        r.refused += _refusedLocked(host.walletKeyOf(claimer), 0,
            abi.encodeWithSignature("claimWhalePass(uint32)", claimer));
        // Near tickets for a fresh account land on the near write side.
        vm.prank(stranger);
        (bool nearOk,) = address(game).call{value: 5 ether}(abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
        nearOk;
        // A top-up on lanes the topper already holds.
        uint256 before = fhost.farLane(topperId, probe) & 0x3fffffff;
        vm.prank(topper);
        (bool ok,) = address(game).call{value: 50 ether}(
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        if (ok && (fhost.farLane(topperId, probe) & 0x3fffffff) > before) ++r.toppedUp;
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
///         the battle, the word applies, and the walk reads far lanes while writers try to add or
///         top up lanes.
contract FarFutureBattleLockFreeze is PurchaseBattleStagesBase {
    uint24 private constant FAR_BIT = uint24(1) << 22;
    bytes4 private constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));
    uint256 private strangers;

    function setUp() public {
        _start(_shape(128, 0, FF_HOLDERS, NEXT_POOL_QUIET, PREV_POOL_OPEN25));
    }

    function testFarDrawsIgnorePostRequestWrites() public {
        uint256 snap = vm.snapshotState();

        // Baseline: the word applies and the battle walks the far queues.
        _apply();
        (bytes32 baseDigest, uint256 baseEntries) = _battle();
        assertGt(baseEntries, 0, "the battle drew entries from the far queues");
        bytes32 baseFar = _farState();

        // Attack: writers after the request, after the word, and the same walk.
        assertTrue(vm.revertToStateAndDelete(snap));
        bytes32 farAtRequest = _farState();
        uint256 refused = _attackWriters();
        assertEq(_farState(), farAtRequest, "far lengths and lane ids do not move after the request");
        _apply();
        refused += _attackWriters();
        assertGt(refused, 0, "new far lanes were refused under the lock");
        (bytes32 hitDigest, uint256 hitEntries) = _battle();
        assertEq(hitEntries, baseEntries, "same battle entries");
        assertEq(hitDigest, baseDigest, "battle seats and winners are unchanged");
        assertEq(_farState(), baseFar, "far lengths and lane ids after the walk match the baseline");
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

    function _attackWriters() private returns (uint256 refused) {
        address stranger = address(uint160(0xF00D0000 + strangers++));
        vm.deal(stranger, 1_000 ether);
        refused += _locked(stranger, 50 ether,
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        refused += _locked(stranger, 10 ether,
            abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0)));
        refused += _locked(stranger, 100 ether,
            abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(9), bytes32(0)));
        vm.prank(stranger);
        (bool nearOk,) = address(game).call{value: 5 ether}(abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
        nearOk;
        vm.getRecordedLogs();
    }

    function _locked(address who, uint256 value, bytes memory call_) private returns (uint256) {
        vm.prank(who);
        (bool ok, bytes memory err) = address(game).call{value: value}(call_);
        return !ok && bytes4(err) == RNG_LOCKED ? 1 : 0;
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
}

/// @title F2DoorsAfterBafRequest -- FLIP doors through the BAF award stage.
/// @notice After the level-x0 request, claims, deposits, gifts, transfers, a Decimator burn, a FLIP
///         redemption and a sweep credit FLIP stakes and settle winning days. Every credit they record
///         lands in the next bracket; the closing bracket's board, its winners and its prizes equal the
///         door-free run at every award chunk.
contract F2DoorsAfterBafRequest is BafBracketFixture {
    uint24 private constant LVL = 20;
    uint256 private word;
    bytes32 private constant CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    bytes32 private constant RECORDED = keccak256("BafFlipRecorded(uint32,uint24,uint256,uint256)");
    uint256 private constant ONE = GasBounds.BAF_AWARD_GROUP + GasBounds.BAF_AWARD_TAIL
        + GasBounds.DAILY_PHASE_TAIL + 150_000;

    address private actor = address(0xAC70F);
    address private victim = address(0x71C71);
    uint32 private actorId;
    uint32 private victimId;

    struct Run {
        bytes32 awardDigest;
        uint256 rounds;
        uint256 nextBracket;
        uint256 closingBracket;
        uint256 landed;
    }

    function setUp() public {
        word = uint256(keccak256("f2-baf-doors")) | 1;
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
        // Both accounts hold unsettled winning days: the claim walk records them for the bracket.
        uint24 latest = game.currentDayView_g542950();
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(WinningDaysSeeder).runtimeCode);
        WinningDaysSeeder(address(coinflip)).seed(actorId, latest, 5);
        WinningDaysSeeder(address(coinflip)).seed(victimId, latest, 5);
        vm.etch(address(coinflip), code);
        vm.prank(address(game));
        coin.mintForGame_g152734(actor, 1_000_000);
        vm.deal(actor, 100 ether);
    }

    function testF2DoorsAfterBafRequest() public {
        host.seedSession(LVL, word, false);
        host.daily(9_500_000);
        assertEq(host.workView().kind, 7, "the BAF award stage is armed");
        (uint64 epoch0, uint8 top0, bool skipped0, uint256 board0) = _bracketBoard(LVL);
        uint256 armed = vm.snapshotState();

        Run memory base = _run(false);
        assertEq(base.rounds, 48, "every scatter round logged its slate");
        (uint64 epochA, uint8 topA, bool skippedA, uint256 boardA) = _bracketBoard(LVL);

        assertTrue(vm.revertToStateAndDelete(armed));
        Run memory hit = _run(true);
        assertGt(hit.landed, 0, "the doors landed during the award stage");
        assertGt(hit.nextBracket, 0, "credits recorded after the request landed in the next bracket");
        assertEq(hit.closingBracket, 0, "no credit was recorded in the closing bracket");
        assertEq(hit.rounds, base.rounds, "same rounds");
        assertEq(hit.awardDigest, base.awardDigest, "candidates, winners and prizes equal the door-free run");
        (uint64 epochB, uint8 topB, bool skippedB, uint256 boardB) = _bracketBoard(LVL);
        assertEq(epochB, epochA);
        assertEq(topB, topA);
        assertEq(skippedB, skippedA);
        assertEq(boardB, boardA, "the closing bracket's board is the door-free run's");
        epoch0; top0; skipped0; board0;
    }

    function _run(bool doors) private returns (Run memory r) {
        for (uint256 calls; host.workView().kind == 7; ++calls) {
            assertLt(calls, 40, "BAF completes");
            if (doors) _doors(r, calls);
            vm.recordLogs();
            host.daily(ONE);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                r.awardDigest = keccak256(abi.encode(r.awardDigest, logs[j].topics, logs[j].data));
                if (logs[j].topics[0] == CANDIDATES) ++r.rounds;
            }
        }
    }

    function _doors(Run memory r, uint256 round) private {
        bool ok;
        if (round == 0) {
            emit log_named_uint("last BAF resolved day", jackpots.getLastBafResolvedDay());
            emit log_named_uint("actor claimable preview", coinflip.previewClaimCoinflips(actor));
            emit log_named_uint("flips claimable day", coinflip.requestedDailyIdx());
            emit log_named_uint("game day", game.currentDayView_g542950());
        }
        vm.recordLogs();
        vm.prank(actor);
        (ok,) = address(coinflip).call(abi.encodeWithSignature("playCoinflip(uint32,uint256)", uint32(0), uint256(100 + round)));
        if (ok) ++r.landed;
        vm.prank(actor);
        (ok,) = address(coinflip).call(abi.encodeWithSignature("playCoinflip(uint32,uint256)", victimId, uint256(0)));
        if (ok) ++r.landed;
        vm.prank(actor);
        (ok,) = address(coinflip).call(abi.encodeWithSignature("claimCoinflips(uint32,uint256)", uint32(0), type(uint256).max));
        if (ok) ++r.landed;
        vm.prank(actor);
        (ok,) = address(coin).call(abi.encodeWithSignature("transfer(address,uint256)", victim, uint256(10)));
        if (ok) ++r.landed;
        vm.prank(actor);
        (ok,) = address(coin).call(abi.encodeWithSignature("decimatorBurn(uint32,uint256,uint32)", uint32(0), uint256(100), uint32(0)));
        if (ok) ++r.landed;
        vm.prank(actor);
        (ok,) = address(game).call(abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(400)));
        if (ok) ++r.landed;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != address(jackpots) || logs[j].topics.length == 0 || logs[j].topics[0] != RECORDED) continue;
            uint256 lvl = uint256(logs[j].topics[2]);
            if (lvl == LVL) ++r.closingBracket;
            else if (lvl == LVL + 10) ++r.nextBracket;
        }
    }
}

/// @title BafAwardIgnoresMidStageClaims -- claims between the award stage's calls do not reach the draw.
/// @notice Between the calls of `runBafAwards`, a challenger claims its winning coinflip days, another
///         account pulls a FLIP shortfall through a transfer, and a skipped bracket's consolation is
///         claimed. The award stage's candidates, winners, prizes, head winners and board equal the
///         claim-free run at every chunk; each credit the claims record lands in the next bracket, and
///         the challenger sitting in the sampled slates keeps its closing-bracket score.
contract BafAwardIgnoresMidStageClaims is BafBracketFixture {
    uint24 private constant LVL = 20;
    uint256 private word;
    bytes32 private constant CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    bytes32 private constant RECORDED = keccak256("BafFlipRecorded(uint32,uint24,uint256,uint256)");
    bytes32 private constant CONSOLATION = keccak256("BafConsolationClaimed(uint32,uint24,uint256,uint256)");
    uint256 private constant ONE = GasBounds.BAF_AWARD_GROUP + GasBounds.BAF_AWARD_TAIL
        + GasBounds.DAILY_PHASE_TAIL + 150_000;

    address private actor = address(0xAC70F);
    address private victim = address(0x71C71);
    address private bystander = address(0xC0115);
    uint32 private actorId;
    uint32 private victimId;
    uint32 private bystanderId;
    address private drawer = address(0xD4A7);
    uint32 private drawerId;
    bool private throughEntries;

    struct Run {
        bytes32 awardDigest;
        bytes32 boardDigest;
        uint256 rounds;
        uint256 nextBracket;
        uint256 closingBracket;
        uint256 consolations;
        uint256 claimLanded;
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

        // The challenger holds a closing-bracket score and sits in every trait bucket of the stage's
        // bands, so every sampled slate can name it; both challengers hold unclaimed winning days.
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
        vm.etch(address(coinflip), code);
        vm.deal(drawer, 10 ether);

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

    /// The same stage with the winning days settled through entries only: a FLIP bet and a FLIP
    /// ticket redemption by an account with no FLIP pull their shortfall from its winning days.
    function testBafCreditThroughEntriesAfterX0Request() public {
        throughEntries = true;
        testBafAwardIgnoresMidStageClaims();
    }

    function testBafAwardIgnoresMidStageClaims() public {
        host.seedSession(LVL, word, false);
        host.daily(9_500_000);
        assertEq(host.workView().kind, 7, "the BAF award stage is armed");
        uint256 challenger = _score(actorId, LVL);
        assertGt(challenger, 0, "fixture: the challenger holds a closing-bracket score");
        assertEq(_score(bystanderId, LVL), 0, "fixture: the bystander holds no closing-bracket score");
        uint32[3] memory heads = _heads();
        uint256 armed = vm.snapshotState();

        Run memory base = _run(false);
        assertEq(base.rounds, 48, "every scatter round logged its slate");
        uint32[3] memory headsAfterBase = _heads();
        uint256 challengerAfterBase = _score(actorId, LVL);

        assertTrue(vm.revertToStateAndDelete(armed));
        Run memory hit = _run(true);
        assertGt(hit.claimLanded, 0, "the claims landed during the award stage");
        assertGt(hit.nextBracket, 0, "credits recorded by the claims landed in the next bracket");
        assertEq(hit.closingBracket, 0, "no credit was recorded in the closing bracket");
        if (!throughEntries) assertEq(hit.consolations, 1, "the skipped bracket's consolation was claimed mid-stage");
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
        heads;
    }

    function _heads() private view returns (uint32[3] memory h) {
        for (uint8 i; i < 3; ++i) h[i] = jackpots.bafHeadWinner(LVL, word, i);
    }

    function _run(bool claims) private returns (Run memory r) {
        for (uint256 calls; host.workView().kind == 7; ++calls) {
            assertLt(calls, 40, "BAF completes");
            if (claims) _claims(r, calls);
            vm.recordLogs();
            host.daily(ONE);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                r.awardDigest = keccak256(abi.encode(r.awardDigest, logs[j].topics, logs[j].data));
                if (logs[j].topics[0] == CANDIDATES) ++r.rounds;
            }
            (uint64 epoch, uint8 topLen, bool skipped, uint256 topBits) = _bracketBoard(LVL);
            r.boardDigest = keccak256(abi.encode(r.boardDigest, epoch, topLen, skipped, topBits));
        }
    }

    function _entries(Run memory r, uint256 round) private {
        bool ok;
        vm.recordLogs();
        vm.prank(drawer);
        (ok,) = address(game).call(abi.encodeWithSignature(
            "betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(1), uint128(100 + round), uint8(1), uint8(5)));
        if (ok) ++r.claimLanded;
        vm.prank(drawer);
        (ok,) = address(game).call(abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(400)));
        if (ok) ++r.claimLanded;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != address(jackpots) || logs[j].topics.length == 0 || logs[j].topics[0] != RECORDED) continue;
            uint256 lvl = uint256(logs[j].topics[2]);
            if (lvl == LVL) ++r.closingBracket;
            else if (lvl == LVL + 10) ++r.nextBracket;
        }
    }

    function _claims(Run memory r, uint256 round) private {
        if (throughEntries) return _entries(r, round);
        bool ok;
        if (round == 0) {
            emit log_named_uint("last BAF resolved day", jackpots.getLastBafResolvedDay());
            emit log_named_uint("actor claimable preview", coinflip.previewClaimCoinflips(actor));
            emit log_named_uint("game level", game.currentLvl());
        }
        vm.recordLogs();
        vm.prank(actor);
        (ok,) = address(coinflip).call(abi.encodeWithSignature("claimCoinflips(uint32,uint256)", uint32(0), type(uint256).max));
        if (ok) ++r.claimLanded;
        // The victim holds no FLIP: the transfer pulls the shortfall from its winning days.
        vm.prank(victim);
        (ok,) = address(coin).call(abi.encodeWithSignature("transfer(address,uint256)", bystander, uint256(50 + round)));
        if (ok) ++r.claimLanded;
        vm.prank(bystander);
        (ok,) = address(jackpots).call(abi.encodeWithSignature("claimBafConsolation(uint32,uint24)", bystanderId, uint24(0)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter != address(jackpots) || logs[j].topics.length == 0) continue;
            if (logs[j].topics[0] == CONSOLATION) ++r.consolations;
            if (logs[j].topics[0] != RECORDED) continue;
            uint256 lvl = uint256(logs[j].topics[2]);
            if (lvl == LVL) ++r.closingBracket;
            else if (lvl == LVL + 10) ++r.nextBracket;
        }
    }
}
