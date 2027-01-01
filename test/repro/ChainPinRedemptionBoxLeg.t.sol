// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {ChainPinFundHarness} from "./ChainPinRedemptionLedger.t.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {TicketQueueStorage} from "../fuzz/helpers/TicketQueueStorage.sol";

contract ChainPinQueueHarness is DegenerusGame {
    /// @dev Queued tickets stay on the levels whose roots can't meet: near ones on the two levels being sold or
    ///      drawn, far-future ones on the 100 after `level`.
    function assertTicketLevels() external view {
        uint24 first = jackpotPhaseFlag || (lastPurchaseDay && rngLockedFlag) ? level : level + 1;
        for (uint24 root = 1; root <= 2; ++root) {
            _within(root, first, first + 1);
            _within(root | uint24(1 << 23), first, first + 1);
        }
        for (uint24 root = 1; root <= 100; ++root) _within(root | uint24(1 << 22), level + 1, level + 100);
    }

    function _within(uint24 root, uint24 low, uint24 high) private view {
        uint256 header = _rootHeader(root);
        if (uint32(header) == 0) return;
        uint24 lvl = uint24(header >> 32);
        if (lvl == 0) lvl = root & 0x7f;
        require(lvl >= low && lvl <= high, "a ticket queue holds another level's tickets");
    }

    function _rootHeader(uint24 root) private view returns (uint256 header) {
        uint256[] storage q = ticketQueue[root];
        assembly ("memory-safe") { header := sload(q.slot) }
    }
}

/// @notice The inline redemption box leg (`Game.resolveRedemptionLootbox`, reached from
///         `sDGNRS.runRedemptionWork`) must never revert: that stops stage 1 and with it every later daily
///         request. And no two levels may ever need one ticket-queue root: nothing in the contracts checks
///         that, so `ChainPinQueueHarness.assertTicketLevels` does after every step.
///
///         The driver plays the real engine day by day (purchases with boxes, whale, lazy and deity passes,
///         ticket-mode AFKing subscribers, real sDGNRS burns that close into live batches, pool seeding that
///         turns levels over every few days, optional level teleports between days that stress queue parity
///         and the 100-slot far-future ring). The miner is called with small gas so its chain stops between stages.
///         At every state where an RNG consumer stage is open (stage 1 runs first in it), a probe calls the
///         box leg as sDGNRS with a fuzzed beneficiary, size (0.01 ETH to 2,000 ETH, one to twenty boxes),
///         activity score, entropy and batch tag. The probe is a harness call: sDGNRS reaches the leg only
///         from stage 1, so probes at stages 2 to 6 test the leg against states the organic path does not
///         reach. Real settlements run in the same loop: a selected Redemption action that reverts, or that
///         the Game's stage view would block, fails the test, and so does a mining call that fails at 28M
///         gas with anything but an engine refusal (NoWork, RngNotReady, InsufficientExecutionGas,
///         WorkGasBound). A requested level teleport that cannot run (the game is not settled between
///         days) is counted and logged.
///         The funding identities (reserve <= claimablePool, custody + reserve >= pending value) are checked
///         at every step of the real engine as well.
contract ChainPinRedemptionBoxLeg is DeployProtocol {
    uint256 internal constant N = 6;
    bytes32 internal constant ENTRIES_QUEUED = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 internal constant BAF_CANDIDATES = keccak256("BafCandidates(uint24,uint16,uint32[])");
    bytes4 internal constant BARE_E = 0x92bbf6e8; // E()
    bytes4 internal constant NO_WORK = bytes4(keccak256("NoWork()"));
    bytes4 internal constant RNG_NOT_READY = bytes4(keccak256("RngNotReady()"));
    bytes4 internal constant INSUFFICIENT_GAS = bytes4(keccak256("InsufficientExecutionGas()"));
    bytes4 internal constant WORK_GAS_BOUND = bytes4(keccak256("WorkGasBound()"));
    /// @dev Gas metering stays on (the miner's meters must see real gas), so the day loops stop before the test's
    ///      own gas runs out.
    uint256 internal constant GAS_FLOOR = 1_500_000_000;

    address[] internal cast;
    uint32[] internal ids;
    uint256[] internal seats;
    uint256 internal simTime;
    uint256 internal salt;

    // Non-vacuity tallies.
    uint256 internal nProbes;
    uint256 internal nQueueChecks;
    uint256 internal nProbeNormal;
    uint256 internal nProbeFar;
    uint256 internal nBurns;
    uint256 internal nRedemptionSteps;
    uint256 internal nBatchesSettled;
    uint256 internal nSubscribed;
    uint256 internal nPasses;
    uint256 internal nSteps;
    uint256 internal nFails;
    uint256 internal nWaitBreaks;
    uint256 internal nCapHits;
    uint256 internal nTeleportSkips;
    uint256 internal lastCapAct;
    uint256 internal lastFailAct;
    bytes4 internal lastFailSel;
    /// @dev Organic BAF scenario: words that win the daily flip, FLIP deposits each day, and a tally of the
    ///      award stage's candidate rounds seen in the crank's own logs.
    bool internal bafMode;
    uint256 internal nBafRounds;
    uint256 internal nFlipDeposits;
    uint24 internal startLevel;
    uint24 internal maxLevel;
    mapping(uint256 => uint256) internal offsetHits; // target level - level at the probe

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 50_000 ether);
        _etchFund(abi.encodeCall(ChainPinFundHarness.fund, (5_000 ether)));
        simTime = block.timestamp;
        for (uint256 i; i < N; ++i) {
            address who = address(uint160(0xB0B0000 + i));
            cast.push(who);
            vm.deal(who, 200_000 ether);
            ids.push(_giveWalletId(who));
        }
        ids.push(1); // the Vault, a claimant through its allowlisted burn doors
        uint256 share = sdgnrs.totalSupply() * 15 / 1000;
        vm.startPrank(address(game));
        for (uint256 i; i < N; ++i) sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, cast[i], share);
        vm.stopPrank();
        _finishSubscriptionWindow();
        for (uint256 i; i < 3; ++i) seats.push(_grantSeat(cast[i]));
    }

    // ---------------------------------------------------------------------
    // Test entry points
    // ---------------------------------------------------------------------

    /// @notice Fuzz over action schedules and the level teleport (queue parity and ring slot of the start level).
    /// forge-config: default.fuzz.runs = 6
    function testFuzz_boxLegNeverTripsTicketGuard(uint256 seed, uint256 jumpSel) public {
        _run(seed, jumpSel, 30);
        console.log("teleport requested", jumpSel % 5 != 0, "skipped", nTeleportSkips);
    }

    /// @notice The schedule whose level-2 jackpot day stops at the driver's step cap mid-day: the teleport to
    ///         259 waits for that day to finish, and the jumped game keeps cranking.
    function test_teleportWaitsForTheDayToFinish() public {
        _run(11334, 512, 30);
        assertEq(startLevel, 259, "the teleport ran");
        assertGt(maxLevel, 259, "the jumped game turned a level over");
    }

    /// @notice Non-vacuity: a fixed organic run reaches several levels, opens real settlements, probes at
    ///         near-level and far-future keys, and queues tickets for many different target offsets.
    function test_driverExercisesTheBoxLegNonVacuously() public {
        _run(0xA11CE, 0, 40);
        console.log("maxLevel", maxLevel);
        console.log("level", game.currentLvl(), "steps", nSteps);
        console.log("fails", nFails, "waits", nWaitBreaks);
        console.log("capHits", nCapHits, "lastCapAct", lastCapAct);
        console.log("teleport skips", nTeleportSkips);
        console.log("lastFailAct", lastFailAct);
        console.logBytes4(lastFailSel);
        console.log("probes", nProbes, "burns", nBurns);
        console.log("settled", nBatchesSettled, "subs", nSubscribed);
        assertGe(maxLevel, startLevel + 3, "the engine turned levels over");
        assertGt(nProbes, 12, "probes ran");
        assertGt(nProbeNormal, 0, "probes wrote normal-key tickets");
        assertGt(nProbeFar, 0, "probes wrote far-future tickets");
        assertGt(nBurns, 0, "real sDGNRS burns were submitted");
        assertGt(nBatchesSettled, 0, "real redemption batches settled inline");
        assertGt(nRedemptionSteps, 0, "the miner selected the Redemption action");
        assertGt(nSubscribed, 0, "ticket-mode AFKing subscribers existed");
        assertGt(nPasses, 0, "whale/lazy/deity passes queued far-future tickets");
        uint256 distinct;
        for (uint256 o = 1; o <= 51; ++o) if (offsetHits[o] != 0) ++distinct;
        assertGt(distinct, 10, "box rolls reached many target levels");
    }

    /// @notice Organic level-x0 BAF award: real play from level 0 (no level teleport) reaches level 10 on words
    ///         that win the daily flip, with cast members holding near-level tickets (purchases, boxes, ticket
    ///         AFKing) and far-future lanes (whale, lazy and deity passes), daily FLIP stakes and claims. The
    ///         award stage runs candidate rounds and the drain behind it completes with no `E()` reverting a
    ///         crank on any action `_drive` selects, and no ticket queue ever holding two levels.
    function test_organicX0BafAwardAndDrainNeverTripTheTicketGuard() public {
        bafMode = true;
        salt = 0xBAF10;
        startLevel = game.currentLvl();
        uint256 bafDay;
        uint256 d;
        for (; d < 140 && !game.gameOver() && gasleft() > GAS_FLOOR; ++d) {
            _playDay(_rand());
            if (bafDay == 0 && nBafRounds != 0) bafDay = d + 1;
            if (bafDay != 0 && d >= bafDay + 2) break;
        }
        console.log("days", d, "bafDay", bafDay);
        console.log("maxLevel", maxLevel);
        console.log("bafRounds", nBafRounds, "flipDeposits", nFlipDeposits);
        console.log("fails", nFails, "waits", nWaitBreaks);
        console.log("probesFar", nProbeFar, "passes", nPasses);
        console.logBytes4(lastFailSel);
        assertEq(startLevel, 0, "the run starts from a fresh game");
        assertGe(maxLevel, 10, "real play reached level 10");
        assertGt(nBafRounds, 0, "the BAF award stage ran candidate rounds at the x0 level");
        assertGt(nFlipDeposits, 0, "cast members staked FLIP");
        assertGt(nPasses, 0, "far-future lanes were queued by passes");
        assertGt(nProbeFar, 0, "far-future ticket keys were written");
        assertGt(nProbeNormal, 0, "near-level ticket keys were written");
        assertGt(nSubscribed, 0, "ticket-mode AFKing subscribers held near lanes");
        assertGt(game.currentLvl(), 10, "the x0 transition and its drain completed");
    }

    // ---------------------------------------------------------------------
    // Driver
    // ---------------------------------------------------------------------

    function _assertTicketLevels() internal {
        // Two contract codes a step: reuse the same memory, or a long run exhausts it.
        uint256 free;
        assembly ("memory-safe") { free := mload(0x40) }
        bytes memory code = address(game).code;
        vm.etch(address(game), type(ChainPinQueueHarness).runtimeCode);
        ChainPinQueueHarness(payable(address(game))).assertTicketLevels();
        vm.etch(address(game), code);
        assembly ("memory-safe") { mstore(0x40, free) }
        ++nQueueChecks;
    }

    function _etchFund(bytes memory call_) internal {
        bytes memory code = address(game).code;
        vm.etch(address(game), type(ChainPinFundHarness).runtimeCode);
        (bool ok,) = address(game).call(call_);
        require(ok, "fund harness");
        vm.etch(address(game), code);
    }

    function _rand() internal returns (uint256) {
        salt = uint256(keccak256(abi.encode(salt, block.timestamp, nSteps)));
        return salt;
    }

    function _run(uint256 seed, uint256 jumpSel, uint256 days_) internal {
        salt = seed;
        startLevel = game.currentLvl();
        // Organic play to level 2 (the teleport needs a live level >= 2).
        uint256 d;
        for (; d < 80 && game.currentLvl() < 2 && !game.gameOver() && gasleft() > GAS_FLOOR; ++d) _playDay(_rand());
        bool jumped;
        if (jumpSel % 5 != 0 && game.currentLvl() >= 2 && !game.gameOver() && _settle(_rand())) {
            jumped = true;
            uint24 target = jumpSel % 2 == 0
                ? uint24(3 + (jumpSel >> 1) % 330)
                : uint24(100 * (1 + (jumpSel >> 1) % 4) - 1 - (jumpSel >> 4) % 3);
            vm.mockCall(ContractAddresses.GNRUS, abi.encodeWithSignature("pickCharity(uint24)"), abi.encode());
            _jumpLevel(target);
            vm.deal(address(game), address(game).balance + 20_000 ether);
            startLevel = target;
        }
        if (jumpSel % 5 != 0 && !jumped) ++nTeleportSkips;
        for (uint256 k; k < days_ && !game.gameOver() && gasleft() > GAS_FLOOR; ++k) _playDay(_rand());
    }

    /// @dev Finish the day on the real engine so the teleport lands between days: the miner idle, the lock
    ///      free and no ticket-work record live. Real play moves the level only there (the boundary request
    ///      needs a completed day outside the jackpot phase), and the teleport rewrites the level and the
    ///      buffer stamps alone, so a record left mid-day would name a level the new stamps mark retired.
    function _settle(uint256 r) internal returns (bool) {
        uint8 idle = uint8(DegenerusGameStorage.MinerAction.Idle);
        for (uint256 i; i < 8 && game.nextMinerAction() != idle && gasleft() > GAS_FLOOR; ++i) {
            _drive(uint256(keccak256(abi.encode(r, i))));
        }
        return game.nextMinerAction() == idle && !game.rngLocked() && _jackpotWorkKind() == 0;
    }

    /// @dev jackpotWork: slot 1 bits 72-79 = kind; zero means no record is live.
    function _jackpotWorkKind() internal view returns (uint8) {
        return uint8(uint256(vm.load(address(game), bytes32(GameSlots.JACKPOT_WORK + 1))) >> 72);
    }

    /// @dev Teleport a settled game (level >= 2) to `lvl`: the level, both trait-buffer stamps, and every
    ///      skipped level's queues retired (same recipe as the census boundary campaigns).
    function _jumpLevel(uint24 lvl) internal {
        require(_jackpotWorkKind() == 0 && !game.rngLocked(), "teleport only between days");
        uint256 s0 = uint256(vm.load(address(game), bytes32(0)));
        s0 = (s0 & ~(uint256(0xFFFFFF) << 96)) | (uint256(lvl) << 96);
        vm.store(address(game), bytes32(0), bytes32(s0));
        uint256 s5 = uint256(vm.load(address(game), bytes32(GameSlots.RNG_REQUEST_DAY)));
        uint48 stamps = uint48(uint256(lvl) << ((lvl & 1) * 24) | uint256(lvl + 1) << (((lvl + 1) & 1) * 24));
        vm.store(address(game), bytes32(GameSlots.RNG_REQUEST_DAY), bytes32((s5 & ~(uint256(type(uint48).max) << 80)) | (uint256(stamps) << 80)));
        TicketQueueStorage.retireCompleted(address(game), lvl + 1);
    }

    function _fulfillPending(uint256 r) internal {
        uint256 req = mockVRF.lastRequestId();
        if (req == 0) return;
        (,, bool done) = mockVRF.pendingRequests(req);
        if (done) return;
        uint256 word = uint256(keccak256(abi.encode(r, req))) | 2;
        if (bafMode) word |= 1;
        mockVRF.fulfillRandomWords(req, word);
    }

    function _playDay(uint256 r) internal {
        simTime += 1 days + 1;
        vm.warp(simTime);
        if (r % 5 != 0) _raiseNextPool(game.prizePoolTargetView() + 0.01 ether);
        for (uint256 a; a < 4; ++a) _act(uint256(keccak256(abi.encode(r, a))));
        if (bafMode) _flipPlay(r);
        _drive(r);
        // Signup opens once the day is complete: ticket-mode AFKing subscribers join for tomorrow.
        for (uint256 i; i < 3; ++i) {
            if ((r >> (i * 4)) % 3 != 0) continue;
            vm.prank(cast[i]);
            try game.subscribe{value: 20 ether}(0, true, uint8(1 + (r >> (i * 8 + 12)) % 3), seats[i]) {
                ++nSubscribed;
            } catch {}
        }
        uint24 lvl = game.currentLvl();
        if (lvl > maxLevel) maxLevel = lvl;
    }

    /// @dev Real coinflip play by every cast member: a stake each day and a claim of what earlier days won,
    ///      so winning days exist for the BAF bracket to draw from.
    function _flipPlay(uint256 r) internal {
        for (uint256 i; i < N; ++i) {
            address who = cast[i];
            vm.prank(address(game));
            coin.mintForGame_g152734(who, 5_000);
            vm.startPrank(who);
            try coinflip.playCoinflip(0, 1_000 + (r >> (i * 4)) % 3_000) {
                ++nFlipDeposits;
            } catch {}
            try coinflip.claimCoinflips(0, type(uint256).max) {} catch {}
            vm.stopPrank();
        }
    }

    function _act(uint256 r) internal {
        address who = cast[(r >> 8) % N];
        uint256 kind = r % 11;
        uint256 price = game.mintPrice();
        if (kind <= 3) {
            uint256 tix = 1 + (r >> 16) % 30;
            uint256 pick = (r >> 24) % 5;
            uint256 box = pick == 0 ? 0 : pick == 1 ? 0.05 ether : pick == 2 ? 1 ether : pick == 3 ? 6 ether : 40 ether;
            vm.prank(who);
            try game.purchaseOrderFor{value: tix * price + box + 1 ether}(
                0, tix * 400, box == 0 ? 0 : BoxOrderLib.boCustomFloor(box), bytes32(0), MintPaymentKind.DirectEth, false
            ) {} catch {}
        } else if (kind == 4 || kind == 5) {
            vm.prank(who);
            try game.purchaseWhalePass{value: 4 ether * (1 + (r >> 16) % 3) + 1 ether}(0, 1 + (r >> 16) % 3, bytes32(0)) {
                ++nPasses;
            } catch {}
        } else if (kind == 6) {
            vm.prank(who);
            try game.purchaseLazyPass{value: 10 ether}(0, bytes32(0)) {
                ++nPasses;
            } catch {}
        } else if (kind == 7) {
            vm.prank(who);
            try game.purchaseDeityPass{value: 150 ether}(0, uint8((r >> 16) % 32), bytes32(0)) {
                ++nPasses;
            } catch {}
        } else if (kind == 9) {
            uint256 bal = sdgnrs.balanceOf(who);
            if (bal != 0) {
                vm.prank(who);
                try sdgnrs.burn(bal / (3 + (r >> 16) % 40) + 1) {
                    ++nBurns;
                } catch {}
            }
        }
        // kind 10: idle.
    }

    function _drive(uint256 r) internal {
        bool wasSettling = sdgnrs.redemptionSettlementPending_g153837();
        for (uint256 j; j < 400; ++j) {
            if (j == 399) {
                ++nCapHits;
                lastCapAct = game.nextMinerAction();
            }
            ++nSteps;
            uint256 rj = uint256(keccak256(abi.encode(r, j)));
            _fulfillPending(rj);
            uint8 act = game.nextMinerAction();
            if (act == uint8(DegenerusGameStorage.MinerAction.Idle)) break;
            if (act == uint8(DegenerusGameStorage.MinerAction.Wait)) {
                ++nWaitBreaks;
                break; // Wait on a word nobody can answer
            }
            if (act == uint8(DegenerusGameStorage.MinerAction.Redemption)) {
                ++nRedemptionSteps;
                assertEq(game.rngConsumerStage_g379(), 1, "A-F1: a selected Redemption action meets RedemptionStageBlocked");
            }
            if (rj % 3 != 0) _probe(rj);
            uint256 gas_ = [uint256(900_000), 1_500_000, 3_000_000, 6_000_000][(rj >> 8) & 3];
            bool ok;
            bytes memory data;
            // A refusal for gas is retried with more; anything else on stage 1 is the brick.
            if (bafMode) vm.recordLogs();
            for (uint256 attempt; attempt < 3; ++attempt) {
                (ok, data) = address(game).call{gas: attempt == 0 ? gas_ : attempt == 1 ? 16_000_000 : 28_000_000}(
                    abi.encodeWithSignature("mineRun(uint32)", uint32(0))
                );
                if (ok) break;
            }
            if (bafMode) {
                Vm.Log[] memory crankLogs = vm.getRecordedLogs();
                for (uint256 i; i < crankLogs.length; ++i) {
                    if (crankLogs[i].emitter == address(game) && crankLogs[i].topics[0] == BAF_CANDIDATES) ++nBafRounds;
                }
            }
            if (!ok && act == uint8(DegenerusGameStorage.MinerAction.Redemption)) revert(string.concat("STAGE 1 REVERTED: ", vm.toString(data)));
            // About ninety sites share the bare `E()` (0x92bbf6e8). Any of them reverting a crank at 28M gas, on any action (BAF award, jackpot leg, AFKing,
            // sDGNRS whale buy, deity award, box leg), fails the run; a trace names the site.
            if (!ok && bytes4(data) == BARE_E) {
                revert(string.concat("CRANK REVERTED WITH E() on miner action ", vm.toString(uint256(act))));
            }
            if (!ok) {
                bytes4 sel = bytes4(data);
                bool refusal = data.length == 4
                    && (sel == NO_WORK || sel == RNG_NOT_READY || sel == INSUFFICIENT_GAS || sel == WORK_GAS_BOUND);
                if (!refusal) {
                    revert(string.concat("CRANK REVERTED on miner action ", vm.toString(uint256(act)), ": ",
                        vm.toString(data)));
                }
            }
            _assertFunding();
            _assertTicketLevels();
            bool settling = sdgnrs.redemptionSettlementPending_g153837();
            if (wasSettling && !settling) ++nBatchesSettled;
            wasSettling = settling;
            if (!ok) {
                ++nFails;
                lastFailAct = act;
                lastFailSel = bytes4(data);
                break;
            }
        }
    }

    function _assertFunding() internal {
        uint256 reserve = game.redemptionReserve();
        assertLe(reserve, game.claimablePoolView(), "A-F4: redemption reserve exceeds claimablePool");
        assertGe(reserve, sdgnrs.pendingRedemptionEthValue(), "A-F3: Game reserve < pending redemption value");
    }

    // ---------------------------------------------------------------------
    // Probe: the box leg at the current state
    // ---------------------------------------------------------------------

    function _amount(uint256 r) internal pure returns (uint256) {
        uint256 pick = r % 8;
        if (pick == 0) return 0.01 ether;
        if (pick == 1) return 0.01 ether + (r >> 8) % 1 ether;
        if (pick == 2) return 1 ether + (r >> 8) % 19 ether;
        if (pick == 3) return 19 ether + (r >> 8) % 3 ether; // straddles the 20-box switch
        if (pick == 4) return 20 ether + (r >> 8) % 400 ether;
        if (pick == 5) return 1_000 ether + (r >> 8) % 2_000 ether;
        if (pick == 6) return 40_000 ether + (r >> 8) % 4_000_000 ether;
        return 1 ether;
    }

    function _probe(uint256 r) internal {
        uint8 stage = game.rngConsumerStage_g379();
        if (stage == 0 || stage == 7) return; // no consumer open: stage 1 cannot run here
        uint32 id = ids[(r >> 3) % ids.length];
        uint256 amount = _amount(r >> 11);
        uint16 score = uint16((r >> 40) % 65535);
        uint256 word = uint256(keccak256(abi.encode(r, "box")));
        uint32 batch = uint32(r >> 90);
        uint24 lvl = game.currentLvl();
        // Sizes beyond what an actor buys are probed on a snapshot: their ticket and prize-pool consequences would
        // otherwise swamp the engine that the later steps drive.
        bool isolate = amount > 420 ether;
        uint256 snap;
        if (isolate) snap = vm.snapshotState();
        // The leg draws the protected reserve: stock it with exactly this order's value (ETH included).
        vm.deal(address(game), address(game).balance + amount);
        _etchFund(abi.encodeCall(ChainPinFundHarness.fundReserve, (amount)));
        vm.recordLogs();
        vm.prank(address(sdgnrs));
        (bool ok, bytes memory data) = address(game).call(
            abi.encodeCall(game.resolveRedemptionLootbox, (id, amount, word, score, batch))
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) {
            string memory why = bytes4(data) == BARE_E ? "BOX LEG REVERTED WITH E()" : "BOX LEG REVERTED";
            revert(string.concat(
                why, " level ", vm.toString(uint256(lvl)), " amount ", vm.toString(amount), " id ", vm.toString(uint256(id)),
                " data ", vm.toString(data)
            ));
        }
        if (isolate) {
            assertTrue(vm.revertToStateAndDelete(snap));
            return;
        }
        ++nProbes;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics[0] != ENTRIES_QUEUED) continue;
            (uint24 target,) = abi.decode(logs[i].data, (uint24, uint32));
            uint256 off = uint256(target) - lvl;
            if (off <= 51) ++offsetHits[off];
            if (off <= 1) ++nProbeNormal;
            else ++nProbeFar;
        }
    }
}
