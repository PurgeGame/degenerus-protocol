// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title WwxrpHostileSupply — a hostile WWXRP authority cannot brick the game.
///
/// @notice The vault owner can mint WWXRP freely, up to the supply ceiling. Mints and prize
///         credits saturate instead of overflowing, so the daily advance keeps running and a mint
///         past the ceiling mints what fits.
contract WwxrpHostileSupply is DeployProtocol {
    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        require(vault.isVaultOwner(ContractAddresses.OWNER_GOVERNANCE), "fixture: CREATOR owns the vault");
    }

    function _fulfill() internal {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool done) = mockVRF.pendingRequests(id);
        if (!done) mockVRF.fulfillRandomWords(id, uint256(keccak256(abi.encode(id, vm.getBlockTimestamp()))));
    }

    /// @dev Crank one wall day to its seal; returns false if any advance reverted or the day
    ///      did not seal.
    function _runDay() internal returns (bool clean) {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 200; ++i) {
            _fulfill();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) return false;
            if (!game.rngLocked() && !game.advanceDue()) return true;
        }
        return false;
    }

    function test_supplyAtCeilingDoesNotBrickTheAdvance() public {
        // The vault owner (this contract) mints the whole remaining supply range to itself.
        OwnerTargetCall.call(address(wwxrp), abi.encodeCall(wwxrp.vaultMintTo, (address(this), type(uint256).max - wwxrp.totalSupply())), 0);
        assertEq(wwxrp.totalSupply(), type(uint256).max, "harness: supply at the ceiling");

        // Thirty real days: sDGNRS's seeded coinflip stake loses on about half of them, and each
        // loss credits WWXRP inside the advance. Every day must still seal.
        uint32 sdgnrsId = game.walletIdOf_g3120(ContractAddresses.SDGNRS);
        uint256 creditBefore = wwxrp.claimable(sdgnrsId);
        for (uint256 d; d < 30; ++d) {
            assertTrue(_runDay(), "an advance reverted with WWXRP at its supply ceiling");
        }
        assertGt(wwxrp.claimable(sdgnrsId), creditBefore, "no sDGNRS loss was credited during the advance");
        assertFalse(game.gameOver(), "the game is still live");
    }

    function test_mintPastTheCeilingSaturates() public {
        OwnerTargetCall.call(address(wwxrp), abi.encodeCall(wwxrp.vaultMintTo, (address(this), type(uint256).max - wwxrp.totalSupply())), 0);
        OwnerTargetCall.call(address(wwxrp), abi.encodeCall(wwxrp.vaultMintTo, (address(0xBEEF), 1)), 0);
        assertEq(wwxrp.totalSupply(), type(uint256).max, "a mint past the ceiling mints nothing");
        assertEq(wwxrp.balanceOf(address(0xBEEF)), 0, "and credits nobody");
    }
}
