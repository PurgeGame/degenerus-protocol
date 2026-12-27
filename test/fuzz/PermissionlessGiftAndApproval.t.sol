// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title PermissionlessGiftAndApproval
/// @notice Covers permissionless actions on another account: the caller-funded coinflip deposit
///         gift, rejection of an unsupported bet currency on a gift, claimBingo settlement, and the
///         claimAffiliateDgnrs blank array as a self claim. The security property under test is NO
///         DRAIN: a gift never debits a non-consenting target.
contract PermissionlessGiftAndApproval is DeployProtocol {
    uint8 private constant CURRENCY_WWXRP = 3;

    // Same selectors across the contracts that declare them.
    error UnsupportedCurrency();
    error NotSlotOwner();

    address private player; // the bet/stake owner (the target)
    address private gifter; // an unrelated third party that funds gifts
    uint32 private playerId; // the target's wallet ID (gifts name accounts by ID)

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        player = makeAddr("gift_player");
        gifter = makeAddr("gift_gifter");
        vm.deal(player, 1000 ether);
        vm.deal(gifter, 1000 ether);
        vm.deal(address(game), 500 ether);
        playerId = _giveWalletId(player);
    }

    // ----- Degenerette gift placement -----

    /// @notice WWXRP is unsupported even when an unrelated caller tries to gift the bet.
    function testWwxrpGiftReverts() public {
        vm.prank(gifter);
        vm.expectRevert(UnsupportedCurrency.selector);
        game.betDegenerette(playerId, CURRENCY_WWXRP, 1 ether, 1, 0);
    }

    // ----- Coinflip gift deposit -----

    /// @notice A coinflip deposit gift burns the FUNDER's FLIP, leaves the player's FLIP untouched,
    ///         and credits the stake to the player (the CoinflipDeposit event is keyed on player).
    function testCoinflipDepositGiftNoDrain() public {
        uint256 amt = 100; // MIN
        _mintFlipAsGame(gifter, amt);
        _mintFlipAsGame(player, 500);
        uint256 playerBefore = coin.balanceOf(player);
        uint256 gifterBefore = coin.balanceOf(gifter);

        vm.expectEmit(true, false, false, false, address(coinflip));
        emit CoinflipDeposit(_fixtureId(player), 0); // assert topic1 (player) only; amount not checked

        vm.prank(gifter);
        coinflip.playCoinflip(playerId, amt);

        assertEq(coin.balanceOf(player), playerBefore, "no drain: player FLIP untouched");
        assertEq(coin.balanceOf(gifter), gifterBefore - amt, "funder's FLIP funded the stake");
    }

    event CoinflipDeposit(uint32 indexed player, uint256 creditedFlip);

    // ----- claimBingo permissionless -----

    /// @notice A non-approved third party may settle another player's bingo: there is no approval
    ///         gate, so the call falls through to the 8-color slot-ownership check.
    function testClaimBingoThirdPartyPassesGate() public {
        uint32[8] memory slots;
        vm.prank(gifter);
        vm.expectRevert(NotSlotOwner.selector);
        game.claimBingo(playerId, 1, 0, slots);
    }

    /// @notice Self-claim (ID 0) resolves to msg.sender (fails later on slot ownership).
    function testClaimBingoSelfPassesGate() public {
        uint32[8] memory slots;
        vm.prank(player);
        vm.expectRevert(NotSlotOwner.selector);
        game.claimBingo(0, 1, 0, slots);
    }

    // ----- claimAffiliateDgnrs array overload -----

    /// @notice A blank array claims the caller's own — so it propagates the (ineligible) revert.
    function testAffiliateBlankArrayIsSelf() public {
        uint32[] memory empty = new uint32[](0);
        // Past level 0, so the claim reaches its ID/score gate instead of stopping at NotStarted().
        bytes32 levelSlot = bytes32(GameSlots.LEVEL);
        uint256 slot0 = uint256(vm.load(address(game), levelSlot));
        uint256 levelMask = uint256(0xFFFFFF) << (GameSlots.LEVEL_OFFSET * 8);
        vm.store(address(game), levelSlot, bytes32((slot0 & ~levelMask) | (uint256(1) << (GameSlots.LEVEL_OFFSET * 8))));
        assertEq(game.currentLvl(), 1, "fixture: level 1");
        vm.prank(player);
        vm.expectRevert(bytes4(keccak256("ScoreTooLow()")));
        game.claimAffiliateDgnrs(empty);
    }
}
