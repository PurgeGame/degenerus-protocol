// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RedemptionFixture} from "./helpers/RedemptionFixture.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice A wrapped burn after a request joins the next batch.
/// @dev The request fixes the open batch's price, roll and word. A holder who burns DGNRS (the
///      wrapped token) between the request and the settlement, before the word arrives or after it,
///      joins the batch after it: the committed batch keeps its base, its awards and its roll, and
///      the next batch keeps roll 0.
contract BurnWrappedAfterRequestTest is RedemptionFixture {
    uint256 private constant OWNERS = 10;
    function _owner(uint256 i) private pure returns (address) { return address(uint160(0xB1AD00 + i)); }
    function _queue() private returns (uint32 id) {
        id = _openBatchId();
        for (uint256 i; i < OWNERS; ++i) {
            // Real vault unwrap funds each owner, without writing token storage.
            _unwrapFromVault(_owner(i), 1_000_000_000e12);
            _burn(_owner(i), 500_000_000e12);
        }
    }
    function _request() private {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertTrue(_runUntilNewRequestOrIdle());
    }
    function _awardDigest(Vm.Log[] memory logs, uint32 id) private view returns (bytes32 digest) {
        // Ignore miner rewards and request lifecycle events; compare every redemption's
        // claimed values and all player reward events emitted during that settlement.
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory e = logs[i];
            if (e.emitter == address(sdgnrs) && e.topics[0] == CLAIMED_TOPIC
                && uint32(uint256(e.topics[2])) == id) digest = keccak256(abi.encode(digest, e.topics, e.data));
        }
        for (uint256 i; i < OWNERS; ++i) {
            address owner = _owner(i);
            digest = keccak256(abi.encode(digest, game.claimableWinningsOf(owner), coinflip.coinflipAmount(owner),
                sdgnrs.balanceOf(owner), wwxrp.balanceOf(owner)));
            for (uint24 lvl = 1; lvl <= 51; ++lvl) digest = keccak256(abi.encode(digest, game.entriesOwedView(lvl, owner)));
        }
    }
    function _settle(uint32 id, uint256 allowance, uint256 word) private returns (bytes32) {
        vm.recordLogs();
        uint32 settling;
        for (uint256 i; i < 200; ++i) {
            (, settling,,) = sdgnrs.redemptionBatchState();
            if (settling != id) break;
            game.mineRun{gas: allowance}(0);
        }
        (, settling,,) = sdgnrs.redemptionBatchState();
        assertTrue(settling != id, "the committed batch finished");
        assertEq(_rollOf(id), _roll(word));
        // The same keeper call may close the next batch and request its fresh word.
        // Its unresolved reservation is independent of the batch just consumed.
        uint256 nextReserve;
        if (settling != 0) {
            assertEq(settling, id + 1);
            (,,uint96 nextBase,,uint16 nextRoll,) = sdgnrs.redemptionBatches(settling);
            assertEq(nextRoll, 0, "the next batch cannot consume this word");
            nextReserve = uint256(nextBase) * 175 / 100;
        }
        assertEq(sdgnrs.pendingRedemptionEthValue(), nextReserve);
        // Whether the call that finished the batch also requested the next day's word depends on
        // the gas partition and the later burns; run every variant to the same request point so
        // the owners' live stake reads (which target the requested day) compare like for like.
        for (uint256 i; i < 50; ++i) {
            uint8 next = game.nextMinerAction();
            if (next == 0 || next == 2) break; // idle, or waiting on the request just issued
            game.mineRun{gas: allowance}(0);
        }
        for (uint256 i; i < OWNERS; ++i) assertEq(_claimTokens(_owner(i), id), 0);
        return _awardDigest(vm.getRecordedLogs(), id);
    }
    function _joinsNextBatch(uint256 word, bool beforeWord) private {
        uint32 id = _queue();
        _request();
        if (!beforeWord) _fulfillPending(word);
        (uint128 batchTokens,,uint96 base,,,) = sdgnrs.redemptionBatches(id);
        assertGt(batchTokens, 0);
        assertGt(base, 0);
        assertEq(_openBatchId(), id + 1);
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
        assertEq(_rollOf(id + 1), 0, "the next batch keeps roll 0");
    }

    function test_BurnWrappedAfterRequestJoinsNextBatch() public { _joinsNextBatch(7419, false); }
    function test_BurnWrappedAfterRequestJoinsNextBatchEvenWord() public { _joinsNextBatch(7076, false); }
    function test_BurnWrappedBeforeTheWordJoinsNextBatch() public { _joinsNextBatch(7419, true); }
    function test_BurnWrappedBeforeTheWordJoinsNextBatchEvenWord() public { _joinsNextBatch(7076, true); }
}
