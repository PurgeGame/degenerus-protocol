// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGameWhaleModule} from "../../contracts/modules/DegenerusGameWhaleModule.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title LazyPassCenturyGate
/// @notice At a century level x00 the lazy pass opens only once that level's jackpots have ended.
///         It is refused from the request that promotes the level to x00 (the last-purchase latch
///         with the daily lock held, before the jackpot flag is set) through the jackpot phase.
///         An ordinary x0 level stays open in every phase.
contract LazyPassCenturyGate is DeployProtocol {
    address private alice = address(0xA11CE);

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        _giveWalletId(alice);
        vm.deal(alice, 100 ether);
    }

    function _setLevel(uint24 lvl) private {
        TQ.retireCompleted(address(game), lvl + 1);
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        s0 &= ~(uint256(0xFFFFFF) << (GameSlots.LEVEL_OFFSET * 8));
        s0 |= uint256(lvl) << (GameSlots.LEVEL_OFFSET * 8);
        vm.store(address(game), bytes32(uint256(0)), bytes32(s0));
    }

    function _setPhase(bool jackpotPhase, bool lastPurchase, bool rngLocked) private {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        s0 = _withFlag(s0, GameSlots.JACKPOT_PHASE_FLAG_OFFSET, jackpotPhase);
        s0 = _withFlag(s0, GameSlots.LAST_PURCHASE_DAY_OFFSET, lastPurchase);
        s0 = _withFlag(s0, GameSlots.RNG_LOCKED_FLAG_OFFSET, rngLocked);
        vm.store(address(game), bytes32(uint256(0)), bytes32(s0));
    }

    function _withFlag(uint256 word, uint256 offset, bool on) private pure returns (uint256) {
        word &= ~(uint256(0xFF) << (offset * 8));
        return on ? word | (uint256(1) << (offset * 8)) : word;
    }

    function _pass() private view returns (uint8 passType, uint24 frozenUntil) {
        uint256 word = game.mintPackedFor(alice);
        passType = uint8((word >> BitPackingLib.WHALE_PASS_TYPE_SHIFT) & 3);
        frozenUntil = uint24((word >> BitPackingLib.FROZEN_UNTIL_LEVEL_SHIFT) & BitPackingLib.MASK_24);
    }

    function _clearPass() private {
        bytes32 slot = GameSlotKeys.mintPacked(game.walletIdOf_g3120(alice));
        uint256 word = uint256(vm.load(address(game), slot));
        word &= ~(uint256(3) << BitPackingLib.WHALE_PASS_TYPE_SHIFT);
        word &= ~(BitPackingLib.MASK_24 << BitPackingLib.FROZEN_UNTIL_LEVEL_SHIFT);
        vm.store(address(game), slot, bytes32(word));
    }

    function _buy() private {
        vm.prank(alice);
        game.purchaseLazyPass{value: 5 ether}(0, bytes32(0));
    }

    /// @dev A first pass queues alice's tickets on levels lvl+1..lvl+10; with the pass record
    ///      cleared she holds a ticket lane on every level a second pass would cover, so that
    ///      purchase needs no new lane and the daily lock alone does not refuse it.
    function _holdTicketsOnEveryCoveredLevel(uint24 lvl) private {
        _setLevel(lvl);
        _buy();
        (, uint24 frozenUntil) = _pass();
        assertEq(frozenUntil, lvl + 10, "first pass covers lvl+1..lvl+10");
        _clearPass();
    }

    function _assertBought(uint24 lvl) private view {
        (uint8 passType, uint24 frozenUntil) = _pass();
        assertEq(passType, 1, "lazy pass recorded");
        assertEq(frozenUntil, lvl + 10, "ten levels from lvl + 1");
    }

    /// @dev Level x00 with its jackpots over (the x01 purchase phase): open.
    function test_centuryOpenOnceItsJackpotsHaveEnded() public {
        _setLevel(100);
        _buy();
        _assertBought(100);
    }

    /// @dev The x01 purchase phase's last day: the latch is set, the daily lock is not held and
    ///      `level` is still x00. Open.
    function test_centuryOpenOnTheLatchedLastPurchaseDay() public {
        _setLevel(100);
        _setPhase(false, true, false);
        _buy();
        _assertBought(100);
    }

    /// @dev The x01 purchase phase under an ordinary daily lock: the lock is held and the latch is
    ///      not set. Open, for the holder of every covered level, whom the lock does not stop.
    function test_centuryOpenUnderAnOrdinaryDailyLockForAHolderOfEveryCoveredLevel() public {
        _holdTicketsOnEveryCoveredLevel(100);
        _setPhase(false, false, true);
        _buy();
        _assertBought(100);
    }

    /// @dev The x00 jackpot phase: refused.
    function test_centuryRefusedInItsJackpotPhase() public {
        _setLevel(100);
        _setPhase(true, false, false);
        vm.prank(alice);
        vm.expectRevert(DegenerusGameWhaleModule.InvalidLevelForPass.selector);
        game.purchaseLazyPass{value: 5 ether}(0, bytes32(0));
    }

    /// @dev From the request that promotes the level to x00 until consolidation sets the jackpot
    ///      flag: the latch and the daily lock are both set. Refused by the level gate.
    function test_centuryRefusedFromThePromotingRequest() public {
        _setLevel(100);
        _setPhase(false, true, true);
        vm.prank(alice);
        vm.expectRevert(DegenerusGameWhaleModule.InvalidLevelForPass.selector);
        game.purchaseLazyPass{value: 5 ether}(0, bytes32(0));
    }

    /// @dev The same state for a buyer who already holds tickets on every covered level, whom
    ///      the daily lock does not stop: refused by the level gate.
    function test_centuryRefusedFromThePromotingRequestForAHolderOfEveryCoveredLevel() public {
        _holdTicketsOnEveryCoveredLevel(100);
        _setPhase(false, true, true);
        vm.prank(alice);
        vm.expectRevert(DegenerusGameWhaleModule.InvalidLevelForPass.selector);
        game.purchaseLazyPass{value: 5 ether}(0, bytes32(0));
    }

    /// @dev An ordinary x0 level is open in its jackpot phase.
    function test_ordinaryDecadeOpenInItsJackpotPhase() public {
        _setLevel(110);
        _setPhase(true, false, false);
        _buy();
        _assertBought(110);
    }

    /// @dev An ordinary x0 level is open from its promoting request too: the same holder of
    ///      every covered level buys under the latch and the daily lock.
    function test_ordinaryDecadeOpenFromThePromotingRequestForAHolderOfEveryCoveredLevel() public {
        _holdTicketsOnEveryCoveredLevel(110);
        _setPhase(false, true, true);
        _buy();
        _assertBought(110);
    }
}
