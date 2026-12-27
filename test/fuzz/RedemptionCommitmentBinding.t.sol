// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RedemptionAwardsBase} from "./helpers/RedemptionAwardsBase.sol";

/// @notice Public burn/request/fulfill/keeper proof of price and entropy commitment.
/// Exact reward formulas are covered by the shared human-order tests; this suite compares
/// actual award events across gas partitions, later burns, donations and delayed delivery.
contract RedemptionCommitmentBindingTest is RedemptionAwardsBase {
    function _ownerCount() internal pure override returns (uint256) { return 30; }
    function _publish(uint256 word, bool delayed) private {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertTrue(_runUntilNewRequestOrIdle());
        if (delayed) vm.warp(vm.getBlockTimestamp() + 2 days);
        _fulfillPending(word);
    }
    function _compare(uint256 word, bool delayed) private {
        uint32 id = _queue();
        uint256 escrow = _escrow();
        assertGt(escrow, 0);
        _publish(word, delayed);
        (uint128 batchTokens,,uint96 base,,,) = sdgnrs.redemptionBatches(id);
        assertEq(batchTokens, escrow);
        assertGt(base, 0);
        assertEq(_openBatch(), id + 1);
        assertEq(_escrow(), 0);
        uint256 snap = vm.snapshotState();
        bytes32 full = _settle(id, 15_000_000, word);
        assertTrue(vm.revertToState(snap));
        snap = vm.snapshotState();
        assertEq(_settle(id, 7_000_000, word), full, "gas partition cannot change owner awards");
        assertTrue(vm.revertToState(snap));
        // These mutations happen after the request fixed the price. They cannot change
        // that batch's base, score or word; new burns belong to the next request.
        mockStETH.mint(address(sdgnrs), 100 ether);
        uint256 nextAmount = _minimumLiveBurn();
        _burn(alice, nextAmount);
        assertEq(_claimTokens(alice, id + 1), nextAmount);
        (,,uint96 unchanged,,,) = sdgnrs.redemptionBatches(id);
        assertEq(unchanged, base);
        assertEq(_settle(id, 7_000_000, word), full, "later backing and burns cannot rewrite committed awards");
        assertEq(_claimTokens(alice, id + 1), nextAmount, "next batch was not consumed by the known word");
    }
    function test_NormalOddWordCommitment() public { _compare(7419, false); }
    function test_NormalEvenWordCommitment() public { _compare(7076, false); }
    function test_DelayedOddWordCommitment() public { _compare(7419, true); }
    function test_DelayedEvenWordCommitment() public { _compare(7076, true); }
}
