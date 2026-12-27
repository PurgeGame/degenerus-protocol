// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";

/// @title BafFarFutureTicketsTest -- BAF ticket legs paid under the daily RNG lock never revert
///        on a far-future roll, so the level-10 BAF completes and the game moves past it.
///
/// @notice Path: the level-10 consolidation (`runBafJackpot`) arms the BAF award stage; the
///         stage (`runBafAwards`, Advance stage 19) pays groups of eight awards under the daily
///         RNG lock. Each ticket leg rolls through `_awardJackpotTickets` -> `_jackpotTicketRoll`,
///         which targets five to fifty levels above the floor with 5% probability per roll and
///         queues through `_queueEntries(winner, target, entries, rngBypass = true)`. The sink's
///         far-future guard (`isFarFuture && rngLockedFlag && !rngBypass` -> `RngLocked`) applies
///         to player purchases only, so a far-future roll inside the stage registers its lane
///         instead of reverting.
///
/// @dev Injects 20 scored BAF players at level 10 so the stage pays awards with ticket legs; the
///      fuzz parameter and the fixed seed vary the words, and the level-10 transition word is
///      forced odd (winning flip) so the BAF fires rather than skips. The run must report the
///      award stage. Every day is cranked under a realistic per-call allowance and any stop other
///      than mineFlip's own stop errors fails the run; a halted stage would leave the game at level
///      10, caught by assertGt(finalLevel, 10).
contract BafFarFutureTicketsTest is DeployProtocol {
    address private buyer;
    address[20] private bafPlayers;
    bool private bafAwardsRan;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        buyer = makeAddr("baf_ff_buyer");
        vm.deal(buyer, 100_000 ether);
        vm.deal(address(game), 2_000 ether);

        for (uint256 i = 0; i < 20; i++) {
            bafPlayers[i] = makeAddr(string.concat("baf_player_", vm.toString(i)));
            vm.deal(bafPlayers[i], 10_000 ether);
        }
    }

    /// @notice Fuzz: BAF must complete without RngLocked revert for any VRF word.
    /// @param vrfSeed Fuzz input used to derive VRF words during advancement.
    function testBafFarFutureTicketsNoRevert(uint256 vrfSeed) public {
        _runWithSeed(vrfSeed);
    }

    /// @notice Deterministic: one fixed seed, independent of the fuzz seed.
    function testBafFarFutureSeedRngLocked() public { _runWithSeed(uint256(keccak256("rng_locked_bug"))); }

    function _runWithSeed(uint256 vrfSeed) private {
        uint256 simTime = block.timestamp;
        bool bafInjected = false;

        for (uint256 day = 0; day < 600; day++) {
            uint24 currentLevel = game.currentLvl();
            if (game.gameOver()) break;
            if (currentLevel > 10) break;

            if (currentLevel >= 9 && !bafInjected) {
                _injectBafPlayers(10);
                bafInjected = true;
            }

            simTime += 1 days + 1;
            vm.warp(simTime);

            _raiseNextPool(49.9 ether);
            _raiseFuturePool(100 ether);
            _tryBuyTickets(buyer, 4000, 10 ether);

            _crankDay(vrfSeed);
        }

        uint24 finalLevel = game.currentLvl();
        assertTrue(bafInjected, "BAF players were injected");
        assertTrue(bafAwardsRan, "the level-10 BAF award stage ran");
        assertGt(finalLevel, 10, "Game must advance past level 10 (BAF fires here)");
    }

    // ==================== Internal Helpers ====================

    /// @dev Realistic per-call allowance. Given unbounded gas the engine keeps admitting
    ///      checkpointed chunks while the allowance covers the next declared bound, so an
    ///      unbounded call spends the whole test gas limit on a large legitimate backlog
    ///      (fuzz input 4390: a capped box-spin payout boxes ~13.7k ETH of value for sDGNRS
    ///      and queues ~2.96M far-future entries, which the Tickets stage drains at ~15M gas
    ///      per call). Bounded calls drain the same backlog through checkpoints.
    uint256 private constant CRANK_GAS = 16_700_000;
    /// @dev Calls per day: a bounded backlog drain needs far more calls than an unbounded one
    ///      did, and 1,500 x 16.7M stays under the test gas limit, so a day that never stops
    ///      fails below instead of running out of test gas.
    uint256 private constant MAX_CRANKS_PER_DAY = 1_500;

    /// @dev One day of cranking: answer any pending request, then mineFlip under the realistic
    ///      allowance until the engine stops. A call may stop only with one of mineFlip's own
    ///      stop errors; an out-of-gas or any other revert (RngLocked from a far-future BAF
    ///      roll) fails here instead of silently halting the game.
    function _crankDay(uint256 vrfSeed) private {
        for (uint256 j = 0; j < MAX_CRANKS_PER_DAY; j++) {
            _fulfillVrfIfPending(vrfSeed);
            // Logs are kept only until the level-10 award stage has been seen.
            bool watch = !bafAwardsRan && game.currentLvl() == 10;
            if (watch) vm.recordLogs();
            (bool ok, bytes memory err) = address(game).call{gas: CRANK_GAS}(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (watch && ok && _sawBafAwardStage(vm.getRecordedLogs())) bafAwardsRan = true;
            if (ok) continue;
            bytes4 sel = err.length >= 4 ? bytes4(err) : bytes4(0);
            assertTrue(
                sel == NO_WORK || sel == RNG_NOT_READY || sel == INSUFFICIENT_EXECUTION_GAS,
                "a realistic-allowance mineFlip stops only on its own stop errors"
            );
            return;
        }
        fail("day never stopped within the call budget");
    }

    /// @dev True when the game reported an `Advance` of the BAF award stage.
    function _sawBafAwardStage(Vm.Log[] memory logs) private view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0 || logs[i].topics[0] != ADVANCE_SIG) {
                continue;
            }
            (uint8 stage,) = abi.decode(logs[i].data, (uint8, uint24));
            if (stage == STAGE_BAF_AWARDS) return true;
        }
        return false;
    }

    bytes32 private constant ADVANCE_SIG = keccak256("Advance(uint8,uint24)");
    uint8 private constant STAGE_BAF_AWARDS = 19;
    bytes4 private constant NO_WORK = bytes4(keccak256("NoWork()"));
    bytes4 private constant RNG_NOT_READY = bytes4(keccak256("RngNotReady()"));
    bytes4 private constant INSUFFICIENT_EXECUTION_GAS = bytes4(keccak256("InsufficientExecutionGas()"));

    /// @notice Inject N players into BAF leaderboard at the given level.
    function _injectBafPlayers(uint24 lvl) internal {
        for (uint256 i = 0; i < bafPlayers.length; i++) {
            // Stagger stakes so multiple players appear in different BAF slices
            uint256 stake = (100 + i * 50) * 1 ether;
            uint32 id = _giveWalletId(bafPlayers[i]);
            vm.prank(address(coinflip));
            jackpots.recordBafFlip(id, lvl, stake);
        }
    }

    function _fulfillVrfIfPending(uint256 seed) internal {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return;

        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return;

        uint256 randomWord = uint256(keccak256(abi.encode(seed, block.timestamp, game.currentLvl(), reqId)));
        // The level-10 transition word decides the BAF flip: force the winning branch.
        if (game.currentLvl() == 10 && !game.jackpotPhase()) randomWord |= 1;
        try mockVRF.fulfillRandomWords(reqId, randomWord) {} catch {}
    }
}
