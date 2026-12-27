// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @title FlipRedeemWindow -- regression suite for the FLIP purchase-window gate in
///        GamePurchase._redeemFlipFor.
///
/// @notice FLIP redemptions buy only a level whose prize pool is full: blocked during an open/stalled
///         purchase phase, allowed once a jackpot is locked in or live, so bonus tickets and prize ETH
///         accrue to real-ETH buyers. A redeem routed to the current level (its jackpot phase) needs no
///         window. One routed to level + 1 meets the `_redeemFlipFor` gate (reached through
///         `redeemFlip`): if the window is not open, revert when
///         rngLockedFlag is set OR (purchase phase AND nextPrizePool <= _prizePoolTarget(level + 1),
///         the plain ratchet raised to a curved multiple of the previous century pool at x00
///         purchase levels);
///         otherwise latch ticketRedemptionOpen=true. Once latched the gate is bypassed; the window is
///         closed again at the final jackpot day's RNG request (verified separately in the advance
///         chain). These tests pin the player-facing open/close truth table by forcing the slot-0
///         flags + prize pool directly.
contract FlipRedeemWindowTest is DeployProtocol {
    // Slot 0 byte offsets (confirmed via `forge inspect DegenerusGame storageLayout`).
    uint256 private constant SLOT_0 = 0;
    uint256 private constant RNG_LOCKED_SHIFT = 152; // byte 19: rngLockedFlag
    uint256 private constant WINDOW_OPEN_SHIFT = 249; // bit 9 of the uint16 at bytes 30..31: _ticketRedemptionOpen()
    uint256 private constant PRIZE_POOLS_PACKED_SLOT = GameSlots.PRIZE_POOLS_PACKED; // [future:128][next:128]

    // Level-0 prize pool = BOOTSTRAP_PRIZE_POOL (DegenerusGame constructor).
    uint128 private constant BOOTSTRAP_PRIZE_POOL = 50 ether;
    // One whole ticket = 4 * TICKET_SCALE = 400 purchase units; 4000 = 10 tickets, safely above
    // the 0.0025 ETH min buy-in so a redeem that clears the gate also clears the purchase floor.
    uint256 private constant REDEEM_QTY = 4000;

    address private buyer;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        buyer = makeAddr("flip_buyer");
        vm.deal(address(game), 5_000 ether);
        // Fund enough FLIP that the in-path burn (the only cost on the redeem leg) never binds.
        _mintFlipAsGame(buyer, 1_000_000 ether);
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _windowOpen() internal view returns (bool) {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(SLOT_0))));
        return ((s0 >> WINDOW_OPEN_SHIFT) & 1) != 0;
    }

    function _setFlag(uint256 shift, bool v) internal {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(SLOT_0))));
        // Whole-byte flags clear their byte; the window latch is a single bit inside the packed uint16.
        s0 &= ~((shift == WINDOW_OPEN_SHIFT ? uint256(1) : uint256(0xFF)) << shift);
        if (v) s0 |= (uint256(1) << shift);
        vm.store(address(game), bytes32(uint256(SLOT_0)), bytes32(s0));
    }

    function _setNextPool(uint128 next) internal {
        uint256 packed = uint256(
            vm.load(address(game), bytes32(uint256(PRIZE_POOLS_PACKED_SLOT)))
        );
        vm.store(
            address(game),
            bytes32(uint256(PRIZE_POOLS_PACKED_SLOT)),
            bytes32((packed & ~((uint256(1) << 128) - 1)) | uint256(next))
        );
    }

    function _redeem() internal returns (bool ok) {
        vm.prank(buyer);
        (ok, ) = address(game).call(
            abi.encodeWithSignature(
                "redeemFlip(uint32,uint256)",
                uint32(0),
                REDEEM_QTY
            )
        );
    }

    // ---------------------------------------------------------------------
    // Window CLOSED -> redeem reverts
    // ---------------------------------------------------------------------

    /// @notice Open/stalled purchase phase (target unmet, no jackpot, RNG unlocked): redeem reverts
    ///         and the window stays shut.
    function testStalledPurchasePhaseBlocksRedeem() public {
        _setNextPool(BOOTSTRAP_PRIZE_POOL - 1); // strictly below _levelPrizePool(0)
        assertFalse(_windowOpen(), "window must start closed");
        assertFalse(_redeem(), "redeem must revert in an open/stalled purchase phase");
        assertFalse(_windowOpen(), "window must stay closed after a blocked redeem");
    }

    /// @notice RNG in flight (rngLockedFlag set): the window cannot be opened even with target met.
    function testRngLockedBlocksWindowOpen() public {
        _setNextPool(BOOTSTRAP_PRIZE_POOL + 10 ether); // target met
        _setFlag(RNG_LOCKED_SHIFT, true); // but RNG locked
        assertFalse(_redeem(), "redeem must revert while RNG is locked");
        assertFalse(_windowOpen(), "window must not open while RNG is locked");
    }

    // ---------------------------------------------------------------------
    // Window OPENS -> redeem succeeds and latches
    // ---------------------------------------------------------------------

    /// @notice Prize target met in the purchase phase: the window opens and latches.
    function testTargetMetOpensWindow() public {
        _setNextPool(BOOTSTRAP_PRIZE_POOL + 10 ether); // >= _levelPrizePool(0)
        assertTrue(_redeem(), "redeem should succeed once the prize target is met");
        assertTrue(_windowOpen(), "window must latch open after a target-met redeem");
    }

    // A jackpot-phase redeem of the current level (no window needed) and the cut-off at the final
    // jackpot request are exercised through the real advance in
    // test/fuzz/PromotionIntervalRouting.t.sol (test_FlipRedeemOnJackpotDaysNeedsNoWindow,
    // test_FlipRedeemAfterTheFinalJackpotRequestWaitsForTheNextTarget). Forcing slot-0 phase flags
    // here would leave the ticket queues in a state the game never reaches.

    /// @notice Already-open window: the gate is bypassed (idempotent latch) and the redeem proceeds
    ///         even from an otherwise-blocking state.
    function testOpenWindowLatchIsHonored() public {
        _setNextPool(BOOTSTRAP_PRIZE_POOL - 1); // target NOT met, no jackpot, RNG unlocked
        _setFlag(WINDOW_OPEN_SHIFT, true); // pre-latched open
        assertTrue(_redeem(), "redeem should proceed when the window is already open");
        assertTrue(_windowOpen(), "window must remain open");
    }

    // ---------------------------------------------------------------------
    // Ending -> an open window no longer admits a redeem
    // ---------------------------------------------------------------------

    /// @notice An open window with the target met admits redeems up to the last second before the
    ///         daily completion deadline; from the second the game is ending, redeem reverts.
    function testEndingRefusesRedeemThroughAnOpenWindow() public {
        _setNextPool(BOOTSTRAP_PRIZE_POOL + 10 ether); // target met
        assertTrue(_redeem(), "the target-met redeem opens the window");

        uint256 deadline = uint48(
            uint256(vm.load(address(game), bytes32(GameSlots.LAST_DAILY_COMPLETED_AT)))
                >> (GameSlots.LAST_DAILY_COMPLETED_AT_OFFSET * 8)
        ) + 14 days;
        vm.warp(deadline - 1);
        assertFalse(game.livenessTriggered(), "the game is not ending one second earlier");
        assertTrue(_redeem(), "the open window still admits a redeem");

        vm.warp(deadline);
        assertTrue(game.livenessTriggered(), "the game is ending");
        assertTrue(_windowOpen(), "the window is still latched open");
        vm.prank(buyer);
        vm.expectRevert(DegenerusGameStorage.E.selector);
        game.redeemFlip(0, REDEEM_QTY);
    }
}
