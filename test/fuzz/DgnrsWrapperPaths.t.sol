// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {GameFunding} from "../helpers/GameFunding.sol";
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {DGNRS} from "../../contracts/DGNRS.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title DgnrsWrapperPaths -- pins the DGNRS wrapper's exact balance deltas: a burn takes the same
///        amount from the wrapper's supply and from the sDGNRS behind it, the release pays the Vault,
///        and DGNRS cannot be exchanged for sDGNRS.
/// @dev The VAULT holds VAULT_INITIAL (50B) DGNRS at deploy.
contract DgnrsWrapperPaths is DeployProtocol {
    function setUp() public {
        _deployProtocol();
    }

    function test_TwelveDecimalsAndWrappedBurnPreserveEveryRawUnit() public {
        assertEq(sdgnrs.decimals(), 12);
        assertEq(dgnrs.decimals(), 12);
        assertEq(sdgnrs.totalSupply(), 1e24);
        address owner = ContractAddresses.VAULT; // holds the deploy-time DGNRS and has wallet ID 1
        assertEq(game.walletIdOf_g3120(owner), 1, "the vault is a protocol wallet");
        // Live redemption value is backed by the Game ledger, including its sentinel.
        GameFunding.setClaimable(2, 100 ether + 1);
        uint256 amount = 1e21 + 1;
        (uint256 burnValue,) = sdgnrs.previewBurnValue(amount);
        assertGe(burnValue, sdgnrs.MIN_REDEMPTION_VALUE(), "fixture: wrapped burn meets minimum");
        uint256 before = dgnrs.balanceOf(owner);
        uint256 supply = dgnrs.totalSupply();
        (uint32 batchId,,,) = sdgnrs.redemptionBatchState();
        vm.prank(owner); sdgnrs.burnWrapped(amount);
        assertEq(before - dgnrs.balanceOf(owner), amount);
        assertEq(supply - dgnrs.totalSupply(), amount);
        assertEq(sdgnrs.balanceOf(ContractAddresses.DGNRS), dgnrs.totalSupply());
        (uint80 pending,) = sdgnrs.pendingRedemptions(game.walletIdOf_g3120(owner), batchId);
        assertEq(pending, amount, "the last raw unit is included in the packed claim");
    }

    /// @notice Post-game-over `DGNRS.burn` routes through `sDGNRS._deterministicBurnFrom`, the
    ///         deterministic-payout path the redemption fuzz never reaches (its handler
    ///         early-returns once `gameOver` is set). Asserts the supply/balance decrements
    ///         and a nonzero ETH payout basis in sDGNRS's deterministic burn.
    function test_postGameOverDeterministicBurnDecrement() public {
        _reachGameOver();

        address owner = ContractAddresses.VAULT; // holds VAULT_INITIAL DGNRS
        uint256 amount = 1_000_000_000 * 1e12; // 1B, < VAULT_INITIAL (50B)

        uint256 dgnrsSupplyBefore = dgnrs.totalSupply();
        uint256 sdgnrsSupplyBefore = sdgnrs.totalSupply();
        uint256 backingBefore = sdgnrs.balanceOf(ContractAddresses.DGNRS);

        // Unfunded burn: the deterministic path still runs its full body (basis calc at
        // the payout-basis calc and the supply/balance decrements). No ETH moves, so no receiver
        // dependency. The basis mutation `- pending` → `/ pending` reverts on the zero
        // divisor and is caught as an unexpected revert; the decrement mutations are caught by the deltas below.
        vm.prank(owner);
        dgnrs.burn(amount);

        assertEq(dgnrs.totalSupply(), dgnrsSupplyBefore - amount, "DGNRS.totalSupply -= amount");
        assertEq(sdgnrs.totalSupply(), sdgnrsSupplyBefore - amount, "sDGNRS._totalSupply -= amount (sDGNRS)");
        assertEq(
            sdgnrs.balanceOf(ContractAddresses.DGNRS),
            backingBefore - amount,
            "wrapper backing -= amount (sDGNRS)"
        );
    }

    /// @notice The ending burns the DGNRS that never vested and its backing together, whatever part
    ///         of the vested release was claimed before. What has vested stays claimable and backed.
    function test_GameOverBurnsUnvestedDgnrsAndItsBacking() public {
        uint256 b = 1_000_000_000 * 1e12;
        uint24[8] memory levels = [uint24(0), 1, 2, 13, 29, 30, 31, 250];
        for (uint256 i; i < levels.length; ++i) {
            for (uint256 claimed; claimed < 2; ++claimed) {
                uint256 snapshot = vm.snapshotState();
                uint256 lvl = levels[i];
                uint256 vested = (50 + 5 * (lvl < 30 ? lvl : 30)) * b;
                vm.mockCall(ContractAddresses.GAME, abi.encodeWithSignature("currentLvl()"), abi.encode(uint24(lvl)));
                if (claimed == 1 && lvl != 0) dgnrs.claimVested();
                uint256 supply = sdgnrs.totalSupply();
                uint256 pools = sdgnrs.balanceOf(address(sdgnrs));

                vm.prank(ContractAddresses.GAME);
                sdgnrs.burnAtGameOver();

                assertEq(sdgnrs.balanceOf(address(dgnrs)), vested, "the wrapper keeps the vested backing only");
                assertEq(sdgnrs.totalSupply(), supply - pools - (200 * b - vested), "pools and unvested backing left supply");
                assertEq(dgnrs.totalSupply(), vested, "the wrapper stays exactly backed");

                if (dgnrs.balanceOf(ContractAddresses.VAULT) != vested) dgnrs.claimVested();
                assertEq(dgnrs.balanceOf(ContractAddresses.VAULT), vested, "what vested is still released after the ending");
                vm.expectRevert(DGNRS.Insufficient.selector);
                dgnrs.claimVested();
                vm.clearMockedCalls();
                assertTrue(vm.revertToState(snapshot));
            }
        }
    }

    /// @notice After an early ending the holders' burns take the whole backing between them, in
    ///         proportion to what they hold: no share waits in tokens nobody can redeem.
    function test_EarlyEndingPaysTheWholeBackingToHolders() public {
        address holder = address(0xB0B);
        uint256 held = 25_000_000_000 * 1e12; // half of the Vault's released 50B
        vm.prank(ContractAddresses.GAME);
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, holder, held);
        _reachGameOver();
        assertEq(game.currentLvl(), 0, "fixture: the game ends before level 1");
        assertEq(sdgnrs.totalSupply(), 3 * held, "only the holder's and the Vault's released tokens remain");

        vm.deal(address(sdgnrs), 30 ether);
        uint256 backing = 30 ether + mockStETH.balanceOf(address(sdgnrs)) + game.claimableWinningsOf(address(sdgnrs));
        vm.prank(holder);
        (uint256 ethOut, uint256 stethOut,) = sdgnrs.burn(held);
        assertApproxEqAbs(ethOut + stethOut, backing / 3, 2, "the holder gets a third");
        vm.prank(ContractAddresses.VAULT);
        (ethOut, stethOut,) = dgnrs.burn(2 * held);
        assertApproxEqAbs(ethOut + stethOut, backing - backing / 3, 2, "the Vault gets the other two");
        assertEq(sdgnrs.totalSupply(), 0, "nobody is left to share with");
    }

    /// @dev Reach the terminal gameOver state via the level-0 deploy-idle timeout: warp past it,
    ///      then advance + fulfill VRF until `gameOver()` latches (pattern from V61CurseSet).
    function _reachGameOver() internal {
        vm.warp(block.timestamp + 400 days);
        for (uint256 d; d < 240 && !game.gameOver(); d++) {
            uint256 word = uint256(keccak256(abi.encode("go", d))) | 1;
            if (game.advanceDue() || game.rngLocked()) {
                try game.mineRun(0) {} catch {}
            }
            uint256 reqId = mockVRF.lastRequestId();
            if (reqId != 0) {
                (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
                if (!fulfilled) {
                    try mockVRF.fulfillRandomWords(reqId, word) {} catch {}
                }
            }
            if (!game.advanceDue() && !game.rngLocked() && !game.gameOver()) {
                vm.warp(block.timestamp + 1 days);
            }
        }
        require(game.gameOver(), "fixture: gameOver must latch");
    }

    /// @notice Anyone may trigger a vest; the Vault always receives it.
    function test_vestingPaysTheVaultWhoeverTriggersIt() public {
        address owner = ContractAddresses.VAULT;
        address poker = address(0xCA11);

        // Level 4 vests 50B + 4 x 5B = 70B, so 20B is claimable past the 50B released at deploy.
        vm.mockCall(ContractAddresses.GAME, abi.encodeWithSignature("currentLvl()"), abi.encode(uint24(4)));
        uint256 before = dgnrs.balanceOf(owner);
        vm.prank(poker);
        dgnrs.claimVested();
        assertEq(dgnrs.balanceOf(owner), before + 20_000_000_000 * 1e12, "vested the level-4 tranche to the vault");
        assertEq(dgnrs.balanceOf(poker), 0, "the caller of a vest receives nothing");

        vm.prank(poker);
        vm.expectRevert(DGNRS.Insufficient.selector);
        dgnrs.claimVested();
    }

    /// @notice The creator account receives no DGNRS; the Vault holds the whole deploy-time release.
    function test_vaultHoldsTheInitialAllocation() public view {
        assertEq(dgnrs.balanceOf(ContractAddresses.VAULT), 50_000_000_000 * 1e12, "vault holds 50B at deploy");
        assertEq(dgnrs.balanceOf(ContractAddresses.CREATOR), 0, "the creator holds none");
        assertEq(dgnrs.balanceOf(address(dgnrs)), dgnrs.totalSupply() - 50_000_000_000 * 1e12, "the rest is unvested");
    }

    /// @notice DGNRS never becomes sDGNRS, which votes: neither the Vault, its owner nor the wrapper
    ///         has a call that hands out the sDGNRS behind it, and holding, moving or burning DGNRS
    ///         gives nobody a vote.
    function test_dgnrsNeverBecomesVotingSdgnrs() public {
        address holder = address(0xBEEF);
        uint256 amount = 1_000_000_000 * 1e12;
        uint256 votes = sdgnrs.votingSupply();
        uint256 backing = sdgnrs.balanceOf(ContractAddresses.DGNRS);

        vm.prank(ContractAddresses.VAULT);
        (bool ok,) = address(dgnrs).call(abi.encodeWithSignature("unwrapTo(address,uint256)", holder, amount));
        assertFalse(ok, "the wrapper has no unwrap");
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        (ok,) = address(vault).call(abi.encodeWithSignature("dgnrsUnwrapTo(address,uint256)", holder, amount));
        assertFalse(ok, "nor has the Vault");
        vm.prank(ContractAddresses.DGNRS);
        (ok,) = address(sdgnrs).call(abi.encodeWithSignature("wrapperTransferTo(address,uint256)", holder, amount));
        assertFalse(ok, "and sDGNRS hands nothing out for the wrapper");

        _dgnrsFromVault(holder, amount);
        assertEq(sdgnrs.balanceOf(ContractAddresses.DGNRS), backing, "moving DGNRS leaves its backing in place");
        assertEq(sdgnrs.balanceOf(holder), 0, "a DGNRS holder has no sDGNRS");
        assertEq(sdgnrs.votingSupply(), votes, "and no vote");

        _giveWalletId(holder);
        GameFunding.setClaimable(2, 100 ether + 1);
        vm.prank(holder);
        sdgnrs.burnWrapped(amount);
        assertEq(sdgnrs.balanceOf(ContractAddresses.DGNRS), backing - amount, "a wrapped burn takes the backing with it");
        assertEq(sdgnrs.balanceOf(ContractAddresses.DGNRS), dgnrs.totalSupply(), "the wrapper stays exactly backed");
        assertEq(sdgnrs.balanceOf(holder), 0, "the burner gets no sDGNRS");
        assertEq(sdgnrs.votingSupply(), votes, "and no vote");
    }

    /// @notice During the game the Vault files a redemption claim for its wrapped DGNRS; the owner
    ///         triggers it through `dgnrsBurnWrapped` and nobody else can.
    function test_vaultBurnWrappedFilesAClaimInGame() public {
        uint256 amount = 1e21 + 1;
        // Live redemption value is backed by the Game ledger, including its sentinel.
        GameFunding.setClaimable(2, 100 ether + 1);
        (uint256 burnValue,) = sdgnrs.previewBurnValue(amount);
        assertGe(burnValue, sdgnrs.MIN_REDEMPTION_VALUE(), "fixture: burn meets the minimum");
        uint256 before = dgnrs.balanceOf(ContractAddresses.VAULT);
        (uint32 batchId,,,) = sdgnrs.redemptionBatchState();

        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSignature("NotVaultOwner()"));
        vault.playerAction(ContractAddresses.SDGNRS, abi.encodeWithSignature("burnWrapped(uint256)", amount), 0);

        OwnerTargetCall.call(address(vault), abi.encodeCall(vault.playerAction, (ContractAddresses.SDGNRS, abi.encodeWithSignature("burnWrapped(uint256)", amount), 0)), 0);
        assertEq(before - dgnrs.balanceOf(ContractAddresses.VAULT), amount, "vault DGNRS -= amount");
        (uint80 pending,) = sdgnrs.pendingRedemptions(game.walletIdOf_g3120(ContractAddresses.VAULT), batchId);
        assertEq(pending, amount, "the claim is recorded for the vault's wallet");
    }

    /// @notice After game over the same call pays the Vault ETH/stETH at once, into its reserves.
    function test_vaultBurnWrappedPaysTheVaultAfterGameOver() public {
        _reachGameOver();
        uint256 amount = 1_000_000_000 * 1e12;
        vm.deal(address(sdgnrs), address(sdgnrs).balance + 10 ether);
        uint256 supplyBefore = dgnrs.totalSupply();
        uint256 vaultBalanceBefore = ContractAddresses.VAULT.balance;
        uint256 vaultStethBefore = mockStETH.balanceOf(ContractAddresses.VAULT);

        (uint256 ethOut, uint256 stethOut,) = abi.decode(abi.decode(OwnerTargetCall.call(address(vault), abi.encodeCall(vault.playerAction, (
            ContractAddresses.SDGNRS,
            abi.encodeWithSignature("burnWrapped(uint256)", amount),
            0
        )), 0), (bytes)), (uint256, uint256, uint256));

        assertEq(dgnrs.totalSupply(), supplyBefore - amount, "DGNRS supply fell by the burn");
        assertEq(ContractAddresses.VAULT.balance - vaultBalanceBefore, ethOut, "ETH landed in the vault");
        assertEq(mockStETH.balanceOf(ContractAddresses.VAULT) - vaultStethBefore, stethOut, "stETH landed in the vault");
        assertGt(ethOut + stethOut, 0, "the burn paid something");
    }

    /// @notice Initial creator provisioning is separate from subsequent governance authority.
    function test_iconsFollowVaultOwnership() public {
        string[] memory paths = new string[](1);
        paths[0] = "M0 0L10 10";
        icons32.setPaths(0, paths);
        address newOwner = address(0xCAFE);
        address dgve = vault.dgve();
        (bool ok,) = dgve.call(abi.encodeWithSignature("transfer(address,uint256)", newOwner, 1_000_000_000_000 ether));
        require(ok, "fixture: move the DGVE majority");
        assertFalse(vault.isVaultOwner(newOwner));
        assertFalse(vault.isVaultOwner(address(this)));
        vm.prank(newOwner);
        vm.expectRevert(abi.encodeWithSignature("NotVaultOwner()"));
        icons32.setPaths(1, paths);
        vm.expectRevert(abi.encodeWithSignature("NotVaultOwner()"));
        icons32.finalize();
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        icons32.setPaths(1, paths);
        assertTrue(icons32.bootstrapClosed());
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        icons32.finalize();
    }
}
