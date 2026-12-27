// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RedemptionAwardsBase} from "./helpers/RedemptionAwardsBase.sol";

/// @notice A wrapped burn after a request joins the next batch.
/// @dev The request fixes the open batch's price, roll and word. A holder who burns DGNRS (the
///      wrapped token) between the request and the settlement, before the word arrives or after it,
///      joins the batch after it: the committed batch keeps its base, its awards and its roll, and
///      the next batch keeps roll 0.
contract BurnWrappedAfterRequestTest is RedemptionAwardsBase {
    function _ownerCount() internal pure override returns (uint256) { return 10; }
    function _request() private {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertTrue(_runUntilNewRequestOrIdle());
    }
    function _joinsNextBatch(uint256 word, bool beforeWord) private {
        uint32 id = _queue();
        _request();
        if (!beforeWord) _fulfillPending(word);
        (uint128 batchTokens,,uint96 base,,,) = sdgnrs.redemptionBatches(id);
        assertGt(batchTokens, 0);
        assertGt(base, 0);
        assertEq(_openBatch(), id + 1);
        uint256 snap = vm.snapshotState();
        if (beforeWord) _fulfillPending(word);
        bytes32 quiet = _settle(id, 15_000_000, word);
        assertTrue(vm.revertToState(snap));

        // After the request: a holder of wrapped DGNRS burns it.
        address late = address(0x1A7E);
        uint256 amount = _minimumLiveBurn();
        _giveWalletId(late);
        _dgnrsFromVault(late, amount);
        vm.prank(late);
        sdgnrs.burnWrapped(amount);
        assertEq(_claimTokens(late, id + 1), amount, "the wrapped burn joined the next batch");
        assertEq(_claimTokens(late, id), 0, "and not the committed one");
        (,,uint96 unchanged,,,) = sdgnrs.redemptionBatches(id);
        assertEq(unchanged, base, "the committed batch base is unchanged");
        if (beforeWord) _fulfillPending(word);
        assertEq(_settle(id, 15_000_000, word), quiet, "the committed batch settles as without the burn");
        assertEq(_claimTokens(late, id + 1), amount, "the next batch was not consumed by the known word");
        assertEq(_batchRoll(id + 1), 0, "the next batch keeps roll 0");
    }

    function test_BurnWrappedAfterRequestJoinsNextBatch() public { _joinsNextBatch(7419, false); }
    function test_BurnWrappedAfterRequestJoinsNextBatchEvenWord() public { _joinsNextBatch(7076, false); }
    function test_BurnWrappedBeforeTheWordJoinsNextBatch() public { _joinsNextBatch(7419, true); }
    function test_BurnWrappedBeforeTheWordJoinsNextBatchEvenWord() public { _joinsNextBatch(7076, true); }
}
