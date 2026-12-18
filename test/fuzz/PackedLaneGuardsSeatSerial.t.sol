// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {AFKingSubscriptionToken} from "../../contracts/AFKingSubscriptionToken.sol";

contract SerialGuardGame {
    function subscriberSetLength() external pure returns (uint256) {
        return 0;
    }
}

contract SerialGuardVault {
    function isVaultOwner(address) external pure returns (bool) {
        return false;
    }
}

contract SerialGuardIcons {
    function data(uint256) external pure returns (string memory) {
        return "";
    }

    function symbol(uint256, uint8) external pure returns (string memory) {
        return "";
    }
}

/// @dev Exposes where `nextSerial` and `freeClaims` sit in the token's layout.
contract SerialSlotToken is AFKingSubscriptionToken {
    function serialSlot() external pure returns (uint256 slot, uint256 offset) {
        assembly ("memory-safe") {
            slot := nextSerial.slot
            offset := nextSerial.offset
        }
    }

    function freeClaimsSlot() external pure returns (uint256 slot, uint256 offset) {
        assembly ("memory-safe") {
            slot := freeClaims.slot
            offset := freeClaims.offset
        }
    }
}

/// @title PackedLaneGuardsSeatSerial -- seat serials never wrap back onto a live seat
/// @notice `nextSerial` is a uint32 packed beside the renderer address and the seat counters. A
///         vault mint is at most SEAT_CAP seats (the cap check), so vault mints stop once fewer
///         than SEAT_CAP serials remain below 2^32 - 1: the serial is written to that boundary with
///         vm.store; at it a mint proceeds as usual, one past it refuses with SeatCapReached and
///         leaves every serial, the earlier seats and the shared slot unchanged.
contract PackedLaneGuardsSeatSerial is Test {
    uint256 private constant MAX = type(uint32).max;
    uint256 private constant LAST_OPEN = MAX - 10_002; // type(uint32).max - SEAT_CAP
    SerialSlotToken private token;
    address private alice = makeAddr("serialAlice");
    address private bob = makeAddr("serialBob");

    function setUp() public {
        vm.etch(ContractAddresses.GAME, address(new SerialGuardGame()).code);
        vm.etch(ContractAddresses.VAULT, address(new SerialGuardVault()).code);
        vm.etch(ContractAddresses.ICONS_32, address(new SerialGuardIcons()).code);
        token = new SerialSlotToken();
        // The free tranche is out, so the vault path is open.
        (uint256 slot, uint256 offset) = token.freeClaimsSlot();
        _storeLane(slot, offset, 0xFFFF, 5000);
        assertEq(token.freeClaims(), 5000, "free tranche closed");
        // An earlier live seat at serial 1.
        vm.prank(ContractAddresses.VAULT);
        token.vaultMintSeats(alice, 1);
        assertEq(token.ownerOf(1), alice);
    }

    function _storeLane(uint256 slot, uint256 offset, uint256 mask, uint256 value) private {
        uint256 w = uint256(vm.load(address(token), bytes32(slot)));
        w = (w & ~(mask << (8 * offset))) | (value << (8 * offset));
        vm.store(address(token), bytes32(slot), bytes32(w));
    }

    function _setNextSerial(uint256 serial) private {
        (uint256 slot, uint256 offset) = token.serialSlot();
        _storeLane(slot, offset, MAX, serial);
        assertEq(token.nextSerial(), serial, "the serial reads back what was stored");
    }

    function _slotWord() private view returns (uint256) {
        (uint256 slot,) = token.serialSlot();
        return uint256(vm.load(address(token), bytes32(slot)));
    }

    /// @notice At the boundary a vault mint behaves as before.
    function test_mintsUpToTheLastSerial() public {
        assertEq(token.SEAT_CAP(), MAX - LAST_OPEN, "boundary matches SEAT_CAP");
        _setNextSerial(LAST_OPEN);
        vm.prank(ContractAddresses.VAULT);
        token.vaultMintSeats(bob, 2);
        assertEq(token.ownerOf(LAST_OPEN), bob);
        assertEq(token.ownerOf(LAST_OPEN + 1), bob);
        assertEq(token.balanceOf(bob), 2, "two seats minted");
        assertEq(token.nextSerial(), LAST_OPEN + 2, "the serial advances by the mint");
        assertEq(token.ownerOf(1), alice, "the earlier seat keeps its owner");
    }

    /// @notice Past the boundary every vault mint refuses; nothing moves.
    function test_mintPastTheLastSerialRefuses() public {
        _setNextSerial(LAST_OPEN + 1);
        uint256 before = _slotWord();
        vm.prank(ContractAddresses.VAULT);
        vm.expectRevert(AFKingSubscriptionToken.SeatCapReached.selector);
        token.vaultMintSeats(bob, 1);
        assertEq(_slotWord(), before, "the refused mint leaves the shared slot unchanged");

        _setNextSerial(MAX);
        before = _slotWord();
        vm.prank(ContractAddresses.VAULT);
        vm.expectRevert(AFKingSubscriptionToken.SeatCapReached.selector);
        token.vaultMintSeats(bob, 1);
        assertEq(_slotWord(), before, "the shared slot is unchanged");
        assertEq(token.balanceOf(bob), 0, "no seat minted");
        assertEq(token.ownerOf(1), alice, "serial 1 is never re-minted");
        assertEq(token.balanceOf(alice), 1, "the earlier holder's balance is intact");
    }
}
