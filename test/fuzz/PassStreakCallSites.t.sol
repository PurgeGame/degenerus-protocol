// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";

/// @notice The lazy and whale pass purchases through the Game: in the purchase phase tickets route
///         to the next level, so a pass continues a mint streak that reached the current level and
///         starts over one whose last level's window closed unminted. A pass counts each level it
///         covers once in the level count and the streak, so a whole ticket bought for the pass's
///         first level before the pass leaves the same statistics as one bought after it. Full
///         protocol; the level and the buyer's stored streak are seeded with vm.store.
contract PassStreakCallSites is DeployProtocol {
    uint256 private constant LEVEL_OFFBYTES = 12; // `level` uint24 @ slot 0, byte 12

    address private alice = address(0xA11CE);

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.deal(address(game), 5_000_000 ether);
    }

    function test_LazyPassAfterAMissedLevelStartsTheStreakOver() public {
        _giveWalletId(alice);
        _setLevel(9);
        assertFalse(game.jackpotPhase(), "non-vacuity: purchase phase, tickets route to level 10");
        _setStreak(alice, 8, 8);

        _buyLazyPass();

        assertEq(_streak(alice), 10, "level 9 closed unminted: the streak is the pass span");
        assertEq(_lastCompleted(alice), 19, "lastCompleted moves to the pass horizon");
    }

    function test_LazyPassOnALiveRunContinuesIt() public {
        _giveWalletId(alice);
        _setLevel(9);
        _setStreak(alice, 9, 9);

        _buyLazyPass();

        assertEq(_streak(alice), 19, "the run through level 9 continues");
        assertEq(_lastCompleted(alice), 19);
    }

    /// @notice Control: nothing minted ahead of the pass, so all ten levels count.
    function test_LazyPassWithNothingMintedAheadCountsTenLevels() public {
        _giveWalletId(alice);
        _setLevel(9);
        _setStreak(alice, 9, 9);
        uint256 count0 = _count(alice);

        _buyLazyPass();

        assertEq(_count(alice), count0 + 10, "levels 10-19 count once each");
        assertEq(_streak(alice), 19, "levels 10-19 extend the run through level 9");
    }

    /// @notice A whole ticket for level 10, recorded in both statistics, then a lazy pass over
    ///         levels 10-19: those ten levels add 10 to the count and the streak, not 11.
    function test_LazyPassAfterAMintOnItsFirstLevelCountsItOnce() public {
        uint256 count0 = _mintFirstLevel();

        _buyLazyPass();

        assertEq(_count(alice), count0 + 10, "levels 10-19 count once each");
        assertEq(_streak(alice), 19, "levels 10-19 extend the run through level 9 once each");
        assertEq(_lastCompleted(alice), 19);
    }

    /// @notice The same for a whale pass over levels 10-109: one hundred, not 101.
    function test_WhalePassAfterAMintOnItsFirstLevelCountsItOnce() public {
        uint256 count0 = _mintFirstLevel();

        _buyWhalePass();

        assertEq(_count(alice), count0 + 100, "levels 10-109 count once each");
        assertEq(_streak(alice), 109, "levels 10-109 extend the run through level 9 once each");
        assertEq(_lastCompleted(alice), 109);
    }

    /// @notice A whole ticket for level 10 bought before or after a lazy pass over levels 10-19
    ///         leaves the same level count and streak.
    function test_LazyPassAndMintOrderGiveTheSameStats() public {
        _assertOrderIndependent(false, 10);
    }

    /// @notice The same for a whale pass over levels 10-109.
    function test_WhalePassAndMintOrderGiveTheSameStats() public {
        _assertOrderIndependent(true, 100);
    }

    function _assertOrderIndependent(bool whale, uint256 span) private {
        _giveWalletId(alice);
        _setLevel(9);
        _setStreak(alice, 9, 9);
        uint256 count0 = _count(alice);
        uint256 snap = vm.snapshotState();

        _buyTicket();
        _buyPass(whale);
        uint256 mintFirst = game.mintPackedFor(alice);

        assertTrue(vm.revertToState(snap));
        _buyPass(whale);
        _buyTicket();
        uint256 passFirst = game.mintPackedFor(alice);

        assertEq(_countOf(passFirst), count0 + span, "pass first: each covered level counts once");
        assertEq(_countOf(mintFirst), _countOf(passFirst), "the count does not depend on the order");
        assertEq(_streakOf(passFirst), 9 + span, "pass first: the run through level 9 gains the span");
        assertEq(_streakOf(mintFirst), _streakOf(passFirst), "the streak does not depend on the order");
    }

    /// @dev Level 9, purchase phase, a live run through level 9; alice buys one whole ticket, which
    ///      routes to level 10 and counts it. The streak is then seeded with the record a MINT_ETH
    ///      completion at level 10 writes: the run through level 10. Returns the level count before
    ///      the ticket.
    function _mintFirstLevel() private returns (uint256 count0) {
        _giveWalletId(alice);
        _setLevel(9);
        _setStreak(alice, 9, 9);
        count0 = _count(alice);

        _buyTicket();
        assertEq(
            (game.mintPackedFor(alice) >> BitPackingLib.LAST_LEVEL_SHIFT) & BitPackingLib.MASK_24,
            10,
            "non-vacuity: the ticket recorded level 10"
        );
        assertEq(_count(alice), count0 + 1, "non-vacuity: the ticket counted level 10");
        _setStreak(alice, 10, 10);
    }

    function _buyTicket() private {
        uint256 price = game.mintPrice();
        vm.deal(alice, price);
        vm.prank(alice);
        game.purchaseOrderFor{value: price}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    function _buyPass(bool whale) private {
        if (whale) _buyWhalePass();
        else _buyLazyPass();
    }

    function _buyLazyPass() private {
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        game.purchaseLazyPass{value: 2 ether}(0, bytes32(0));
    }

    function _buyWhalePass() private {
        vm.deal(alice, 4 ether);
        vm.prank(alice);
        game.purchaseWhalePass{value: 4 ether}(0, 1, bytes32(0));
    }

    function _count(address who) private view returns (uint256) {
        return _countOf(game.mintPackedFor(who));
    }

    function _countOf(uint256 word) private pure returns (uint256) {
        return (word >> BitPackingLib.LEVEL_COUNT_SHIFT) & BitPackingLib.MASK_24;
    }

    function _streak(address who) private view returns (uint256) {
        return _streakOf(game.mintPackedFor(who));
    }

    function _streakOf(uint256 word) private pure returns (uint256) {
        return (word >> BitPackingLib.LEVEL_STREAK_SHIFT) & BitPackingLib.MASK_24;
    }

    function _lastCompleted(address who) private view returns (uint256) {
        return (game.mintPackedFor(who) >> BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT) & BitPackingLib.MASK_24;
    }

    function _setStreak(address who, uint24 lastCompleted, uint24 streak) private {
        bytes32 slot = GameSlotKeys.mintPacked(game.walletIdOf_g3120(who));
        uint256 word = uint256(vm.load(address(game), slot));
        word &= ~(BitPackingLib.MASK_24 << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT);
        word &= ~(BitPackingLib.MASK_24 << BitPackingLib.LEVEL_STREAK_SHIFT);
        word |= uint256(lastCompleted) << BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT;
        word |= uint256(streak) << BitPackingLib.LEVEL_STREAK_SHIFT;
        vm.store(address(game), slot, bytes32(word));
    }

    function _setLevel(uint24 lvl) private {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        if (lvl > uint24(s0 >> (LEVEL_OFFBYTES * 8))) TQ.retireCompleted(address(game), lvl + 1);
        s0 &= ~(uint256(0xFFFFFF) << (LEVEL_OFFBYTES * 8));
        s0 |= uint256(lvl) << (LEVEL_OFFBYTES * 8);
        vm.store(address(game), bytes32(uint256(0)), bytes32(s0));
    }
}
