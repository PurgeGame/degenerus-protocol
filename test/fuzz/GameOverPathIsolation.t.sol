// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {Vm} from "forge-std/Vm.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

contract NormalEndingDrainSeeder is DegenerusGame {
    function normalDeadline() external {
        dailyIdx = 39;
        purchaseStartDay = 9;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - 1 days);
        lastDailyRequestWallDay = _wallDay() - 1;
    }
}

/// @title GameOverBestEffortDrainTest -- game-over best-effort ticket drain
/// @notice The game-over path drains the terminal level's queued tickets before the payout,
///         running `runTicketWork_g1150` by delegatecall, so they are eligible for the terminal
///         jackpot. With a normal-deadline ending and tickets queued, game over completes and
///         the buyer's tickets are drained.
///         A drain revert other than a gas failure is swallowed by `_terminalDrainBatch` in the
///         game-over module, so fund release is never blocked; a gas failure is re-raised. This
///         test does not force a failing drain.
///
/// @dev Instrumentation: vm.recordLogs() counts the TraitsGenerated emissions that carry the
///      buyer's wallet ID.
contract GameOverBestEffortDrainTest is DeployProtocol {
    /// @dev Keccak topic-0 for the frozen TraitsGenerated(uint32 indexed walletId, uint256 baseKey,
    ///      uint32 take) — the slimmed 3-arg event in DegenerusGameStorage. This test only
    ///      COUNTS drain emissions (not the removed entropy field), so the count is faithful.
    bytes32 internal constant TOPIC_TRAITS_GENERATED =
        keccak256("TraitsGenerated(uint32,uint256,uint32)");

    /// @dev Keccak topic-0 for Advance(uint8 stage, uint24 level).
    bytes32 internal constant TOPIC_ADVANCE =
        keccak256("Advance(uint8,uint24)");

    address internal buyer;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        buyer = makeAddr("gameOverBuyer");
        vm.deal(buyer, 100 ether);
        mockVRF.fundSubscription(1, 100e18);
    }

    /// @dev Count logs matching a given topic-0 in the recorded batch.
    function _countLogsWithTopic(Vm.Log[] memory logs, bytes32 topic0)
        internal
        pure
        returns (uint256 count)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                count++;
            }
        }
    }

    /// @dev Count the logs matching `topic0` whose first indexed argument is `walletId`.
    function _countLogsForWallet(Vm.Log[] memory logs, bytes32 topic0, uint32 walletId)
        internal
        pure
        returns (uint256 count)
    {
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].topics.length > 1 && logs[i].topics[0] == topic0
                    && logs[i].topics[1] == bytes32(uint256(walletId))
            ) {
                count++;
            }
        }
    }

    /// @dev Drive game-over to completion (gameOver=true) via the liveness
    ///      timeout path. Returns the TraitsGenerated count for `walletId` and the
    ///      Advance count observed across the transition sequence.
    function _driveToGameOver(uint32 walletId)
        internal
        returns (uint256 walletTraits, uint256 totalAdvances)
    {
        vm.recordLogs();
        for (uint256 i = 0; i < 30; i++) {
            try game.mineRun(0) {} catch {
                // Revert is acceptable while waiting on VRF.
            }
            Vm.Log[] memory iterLogs = vm.getRecordedLogs();
            walletTraits += _countLogsForWallet(iterLogs, TOPIC_TRAITS_GENERATED, walletId);
            totalAdvances += _countLogsWithTopic(iterLogs, TOPIC_ADVANCE);

            uint256 reqId = mockVRF.lastRequestId();
            (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
            if (reqId > 0 && !fulfilled) {
                uint256 word = uint256(keccak256(abi.encode("gameover-word", i)));
                try mockVRF.fulfillRandomWords(reqId, word) {} catch {}
            }
            if (game.gameOver()) break;
        }
    }

    // =========================================================================
    // Game over completes and the best-effort drain fires with queued tickets
    // =========================================================================

    /// @notice Queue tickets, trigger liveness timeout, drive game-over.
    ///         The game-over transition MUST (a) set gameOver=true and
    ///         (b) generate the buyer's traits, proving the best-effort drain
    ///         reached the buyer's queued tickets.
    function testGameOverDrainsQueuedTickets() public {
        // Step 1: purchase tickets on level 0; writes to write slot.
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        vm.prank(buyer);
        game.purchaseOrderFor{value: priceWei}(
            0,
            400,
            0,
            bytes32(0),
            MintPaymentKind.DirectEth, false
        );

        // Seed the normal thirty-completed-round boundary. Hard expiry deliberately
        // bypasses the ticket worker.
        vm.warp(vm.getBlockTimestamp() + 30 days);
        bytes memory original = address(game).code;
        vm.etch(address(game), type(NormalEndingDrainSeeder).runtimeCode);
        NormalEndingDrainSeeder(payable(address(game))).normalDeadline();
        vm.etch(address(game), original);
        _syncCoinflipFixtureDay(39);

        uint32 buyerId = game.walletIdOf_g3120(buyer);
        assertGt(buyerId, 0, "fixture: the buyer has a wallet ID");

        (uint256 buyerTraits, uint256 totalAdvances) = _driveToGameOver(buyerId);

        // (a) game-over transition completed.
        assertGt(
            totalAdvances,
            0,
            "Advance event never fired -- test vacuously satisfied"
        );
        assertTrue(
            game.gameOver(),
            "gameOver flag not set after 30 advance attempts"
        );

        // (b) best-effort drain fired and generated traits for the queued
        //     tickets, making them eligible for terminal jackpot distribution.
        assertGt(
            buyerTraits,
            0,
            "Best-effort drain did NOT fire -- tickets skipped terminal jackpot eligibility"
        );
    }
}
