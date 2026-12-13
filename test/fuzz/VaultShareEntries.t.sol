// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {SeatFixture} from "./SeatConsumption.t.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";

/// @notice The two share tokens the Vault constructor deploys (DGVF, then DGVE) move balances
///         through transfer and an approved transferFrom; DGVE balance is the vault-owner weight.
contract VaultShareEntriesTest is SeatFixture {
    function setUp() public {
        _setUpSeats();
    }

    function _move(DegenerusVaultShare share) private {
        address a = makeAddr("shareHolderA");
        address b = makeAddr("shareHolderB");
        uint256 amount = share.balanceOf(address(this)) / 4; // CREATOR is this test contract.
        assertGt(amount, 0);
        assertTrue(share.transfer(a, amount));
        assertEq(share.balanceOf(a), amount);
        vm.prank(a);
        assertTrue(share.approve(address(this), amount));
        assertTrue(share.transferFrom(a, b, amount));
        assertEq(share.balanceOf(a), 0);
        assertEq(share.balanceOf(b), amount);
    }

    function test_dgvfTransferAndTransferFromMoveBalances() public {
        DegenerusVaultShare dgvf = DegenerusVaultShare(computeCreateAddress(address(vault), 1));
        assertEq(dgvf.symbol(), "DGVF");
        _move(dgvf);
        address c = makeAddr("shareHolderC");
        assertTrue(dgvf.transfer(c, 1));
        vm.prank(c);
        assertTrue(dgvf.approve(address(this), 1));
        assertTrue(dgvf.transferFrom(c, address(this), 1));
    }

    function test_dgveTransferAndTransferFromMoveOwnerWeight() public {
        DegenerusVaultShare dgve = DegenerusVaultShare(vault.dgve());
        assertEq(dgve.symbol(), "DGVE");
        _move(dgve);
        address c = makeAddr("shareHolderC");
        assertTrue(dgve.transfer(c, 1));
        vm.prank(c);
        assertTrue(dgve.approve(address(this), 1));
        assertTrue(dgve.transferFrom(c, address(this), 1));
    }
}
