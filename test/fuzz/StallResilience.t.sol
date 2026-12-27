// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MockVRFCoordinator} from "../../contracts/mocks/MockVRFCoordinator.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {Vm} from "forge-std/Vm.sol";

/// @title StallResilience -- Proves VRF stall -> coordinator swap -> resume cycle
/// @notice Integration test for a box open after a swap re-sends a stalled request. The reissued
///         word finishes the day the request was sent for: a stall creates no logical days.
contract StallResilience is DeployProtocol {
    address private buyer;
    uint48 private sealedBuffer; // the buffer the stalled day's orders accumulate in

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        buyer = makeAddr("lootBuyer");
        vm.deal(buyer, 200 ether);
    }

    // ── Helpers ──────────────────────────────────────────────────────

    /// @dev Complete a full day: mineFlip -> VRF fulfill -> loop until unlocked.
    function _completeDay(uint256 vrfWord) internal {
        _finishReadConsumers();
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        mockVRF.fulfillRandomWords(reqId, vrfWord);
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }
        _finishReadConsumers();
    }

    /// @dev The tag of the buffer new box orders accumulate in (0 or 1).
    function _writeBuffer() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    /// @dev The word for `buffer` (nonzero only for the published read buffer).
    function _bufferWord(uint48 buffer) internal view returns (uint256) {
        return RecyclingState.word(address(game), buffer);
    }

    /// @dev Warp forward by gapDays, then do coordinator swap.
    function _stallAndSwap(uint256 gapDays) internal returns (MockVRFCoordinator newVRF) {
        vm.warp(block.timestamp + gapDays * 1 days);
        return _rotateCoordinator(0);
    }

    bytes4 private constant RNG_NOT_READY = bytes4(keccak256("RngNotReady()"));
    bytes4 private constant NO_WORK = bytes4(keccak256("NoWork()"));

    /// @dev One engine step. The miner's explicit stop signals (waiting on a word, nothing to
    ///      do) end a drive loop; any other revert is a real failure and fails the test.
    function _step() internal returns (bool moved) {
        try game.mineRun(0) {
            return true;
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(sel == RNG_NOT_READY || sel == NO_WORK, "engine stopped on an unexpected error");
            return false;
        }
    }

    // ── Lootbox open after a stall and coordinator swap ────

    /// @notice Proves the buffer sealed by a stalled daily request gets a word once the
    ///         swap-reissued request is answered, and the engine opens the box on that word.
    function test_lootboxOpenAfterStallAndCoordinatorSwap() public {
        // Day 1: purchase with lootbox amount
        vm.prank(buyer);
        game.purchaseOrderFor{value: 1.01 ether}(0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);

        _completeDay(0x10070001);

        sealedBuffer = _writeBuffer();

        // Warp to day 2
        vm.warp(block.timestamp + 1 days);

        // Purchase with lootbox amount BEFORE mineFlip so the order lands in sealedBuffer
        vm.prank(buyer);
        game.purchaseOrderFor{value: 1.01 ether}(0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false);

        // mineFlip triggers the VRF request, which seals sealedBuffer as the read side
        game.mineRun(0);
        assertTrue(game.rngLocked(), "Day 2 VRF pending");

        assertEq(_bufferWord(sealedBuffer), 0, "Sealed buffer has no RNG word before swap");

        // Stall + swap: the swap re-sends the request for the same sealed buffer
        MockVRFCoordinator newVRF = _stallAndSwap(3);
        assertEq(_writeBuffer(), sealedBuffer ^ 1, "Swap keeps the sealed buffer");
        assertEq(_bufferWord(sealedBuffer), 0, "Sealed buffer has no word before the reissued word");

        // Resume: the reissued request's word finalizes the sealed buffer. Publication is the
        // first action of the next call, before any consumer reads the word.
        uint256 reissued = newVRF.lastRequestId();
        newVRF.fulfillRandomWords(reissued, 0x1007CAFE);
        uint24 sealedBefore = _fixtureGameDay();
        vm.recordLogs();
        game.mineRun(0);

        // The engine steps on that buffer without an unexpected error, and the box bought into
        // the stalled cohort resolves on that word in the engine's human-box stage, which must
        // finish before any later request may retire the buffer: its queue entry opens
        // (the open reports an event indexed by the buyer).
        for (uint256 i = 0; i < 50 && _fixtureGameDay() == sealedBefore; i++) {
            if (!_step()) break;
        }
        assertGt(_fixtureGameDay(), sealedBefore, "the stalled day sealed");
        uint256 entry = RecyclingState.boxEntry(address(game), sealedBuffer, 0);
        assertTrue(entry != 0, "the stalled cohort's box entry exists");
        assertEq(BoxOrderLib.boId(entry), game.walletIdOf_g3120(buyer), "the entry belongs to the buyer");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        // The completing call may issue the next request, recycling this buffer: the
        // publication event is the witness that the reissued word finalized the buffer.
        uint256 applied;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0
                || logs[i].topics[0] != keccak256("LootboxRngApplied(uint48,uint256,uint256)")) continue;
            (uint48 idx, uint256 w, uint256 rid) = abi.decode(logs[i].data, (uint48, uint256, uint256));
            if (idx == sealedBuffer && rid == reissued && w != 0) ++applied;
        }
        assertEq(applied, 1, "Sealed buffer finalized by the reissued word");
        bool opened;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(game) && logs[i].topics.length > 1
                && (logs[i].topics[0] == keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)")
                    || logs[i].topics[0] == keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)"))
                && uint32(uint256(logs[i].topics[1])) == game.walletIdOf_g3120(buyer)) opened = true;
        }
        assertTrue(opened, "the stalled cohort's box opened on the reissued word");
    }
}
