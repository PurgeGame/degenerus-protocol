// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RedemptionFixture} from "./helpers/RedemptionFixture.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {GameFunding} from "../helpers/GameFunding.sol";

/// @notice Regression coverage for request-bound, forward-priced redemption batches.
contract RedemptionEdgeCasesTest is RedemptionFixture {

    function testFuzz_MinimumBurn(uint256 seed) public {
        uint256 amount = bound(seed, 1, _minimumLiveBurn() - 1);
        vm.expectRevert(sDGNRS.BurnTooSmall.selector);
        vm.prank(alice); sdgnrs.burn(amount);
    }
    function test_ZeroAndExcessBalanceRejected() public {
        vm.expectRevert(sDGNRS.Insufficient.selector); vm.prank(alice); sdgnrs.burn(0);
        uint256 excess = sdgnrs.balanceOf(alice) + 1;
        vm.expectRevert(sDGNRS.Insufficient.selector); vm.prank(alice); sdgnrs.burn(excess);
    }
    function test_NoDailyCapAcrossBatches() public {
        uint256 n = sdgnrs.totalSupply() * 16 / 1000;
        _burn(alice, n);
        _resolveLive(100); assertTrue(_work(9_000_000));
        uint256 next = _minimumLiveBurn();
        _burn(alice, next);
        assertEq(_claimTokens(alice, _openBatch()), next);
    }
    function test_UncappedBurnsAccumulateAcrossDays() public {
        uint256 n = sdgnrs.totalSupply() * 8 / 1000;
        uint32 id = _openBatch();
        _burn(alice, 2 * n);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _burn(alice, n);
        assertEq(_openBatch(), id);
        assertEq(_claimTokens(alice, id), 3 * n);
    }
    function test_BatchCanExceedHalfSupply() public {
        GameFunding.setClaimable(2, 1 ether + 1);
        uint256 supply = sdgnrs.totalSupply();
        vm.prank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Affiliate, alice, supply * 3 / 10);
        vm.prank(address(game));
        sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Lootbox, alice, supply / 5);
        _burn(alice, supply / 2);
        uint256 extra = _minimumLiveBurn();
        _burn(bob, extra);
        (uint32 id,) = _state();
        (uint104 burned,,,,,) = sdgnrs.redemptionBatches(id);
        assertEq(burned, supply / 2 + extra);
    }
    function test_CloseEmptyOrWhilePriorBatchSettlesIsNoOp() public {
        uint32 id = _openBatch();
        assertEq(_closeAsGame(), 0); assertEq(_openBatch(), id);
        _burn(alice, sdgnrs.totalSupply() / 1000); _closeAsGame();
        _burn(bob, sdgnrs.totalSupply() / 1000);
        uint256 escrow = _escrow();
        assertEq(_closeAsGame(), 0);
        assertEq(_escrow(), escrow); assertEq(_openBatch(), id + 1);
    }
    function testFuzz_UnknownBatchClaimRejected(uint32 seed) public {
        uint32 id = uint32(bound(seed, 2, type(uint32).max));
        _latchGameOver();
        vm.expectRevert(sDGNRS.NotResolved.selector);
        vm.prank(alice); sdgnrs.claimRedemption(0, id);
    }
    function test_BurnBlockedDuringLiveness() public {
        vm.warp(vm.getBlockTimestamp() + 31 days);
        assertTrue(game.livenessTriggered());
        vm.expectRevert(sDGNRS.BurnsBlockedDuringLiveness.selector);
        vm.prank(alice); sdgnrs.burn(1e18);
    }
    function test_DustLootboxReturnsToBacking() public {
        uint256 n = sdgnrs.totalSupply() / 1_000_000;
        _burn(alice, n);
        uint32 id = _resolveLive(100);
        uint256 base = _batchBase(alice, id);
        uint256 before = game.claimableWinningsOf(alice);
        assertTrue(_work(9_000_000));
        assertEq(game.claimableWinningsOf(alice) - before, base / 2);
        assertEq(sdgnrs.pendingRedemptionEthValue(), 0);
    }
    function test_ActivityScoreFrozenOnFirstBurn() public {
        vm.mockCall(address(game), abi.encodeWithSelector(game.playerActivityScore.selector, alice), abi.encode(uint256(100), game.walletIdOf_g3120(alice)));
        uint32 id = _openBatch();
        _burn(alice, 1e18);
        vm.mockCall(address(game), abi.encodeWithSelector(game.playerActivityScore.selector, alice), abi.encode(uint256(200), game.walletIdOf_g3120(alice)));
        _burn(alice, 1e18);
        (,uint16 score) = sdgnrs.pendingRedemptions(game.walletIdOf_g3120(alice), id);
        assertEq(score, 101);
    }
    function testFuzz_TerminalClaimPaysExactlyOnce(uint16 seed) public {
        _burn(alice, sdgnrs.totalSupply() / 1000);
        uint16 roll = uint16(bound(seed, 21, 175));
        uint32 id = _resolveLive(roll);
        uint256 expected = _batchBase(alice,id) * roll / 100;
        _terminalize();
        uint256 before = _received(alice);
        vm.prank(alice); sdgnrs.claimRedemption(0, id);
        assertEq(_received(alice) - before, expected);
        vm.expectRevert(sDGNRS.NoClaim.selector);
        vm.prank(alice); sdgnrs.claimRedemption(0, id);
    }

}
