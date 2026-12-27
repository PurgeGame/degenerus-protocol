// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RedemptionFixture} from "./RedemptionFixture.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev A redemption batch queued by many holders, its settlement, and a digest of the awards
///      that settlement paid.
abstract contract RedemptionAwardsBase is RedemptionFixture {
    /// @dev How many holders queue a burn into the batch.
    function _ownerCount() internal pure virtual returns (uint256);
    function _owner(uint256 i) private pure returns (address) { return address(uint160(0xB1AD00 + i)); }
    function _queue() internal returns (uint32 id) {
        id = _openBatch();
        for (uint256 i; i < _ownerCount(); ++i) {
            // A real pool payout funds each owner, without writing token storage.
            _sdgnrsFromPool(_owner(i), 1_000_000_000e12);
            _burn(_owner(i), 500_000_000e12);
        }
    }
    function _awardDigest(Vm.Log[] memory logs, uint32 id) private view returns (bytes32 digest) {
        // Ignore miner rewards and request lifecycle events; compare every redemption's
        // claimed values and all player reward events emitted during that settlement.
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory e = logs[i];
            if (e.emitter == address(sdgnrs) && e.topics[0] == CLAIMED_TOPIC
                && uint32(uint256(e.topics[2])) == id) digest = keccak256(abi.encode(digest, e.topics, e.data));
        }
        for (uint256 i; i < _ownerCount(); ++i) {
            address owner = _owner(i);
            digest = keccak256(abi.encode(digest, game.claimableWinningsOf(owner), coinflip.coinflipAmount(owner),
                sdgnrs.balanceOf(owner), wwxrp.balanceOf(owner)));
            for (uint24 lvl = 1; lvl <= 51; ++lvl) digest = keccak256(abi.encode(digest, game.entriesOwedView(lvl, owner)));
        }
    }
    function _settle(uint32 id, uint256 allowance, uint256 word) internal returns (bytes32) {
        vm.recordLogs();
        uint32 settling;
        for (uint256 i; i < 200; ++i) {
            (, settling,,) = sdgnrs.redemptionBatchState();
            if (settling != id) break;
            game.mineRun{gas: allowance}(0);
        }
        (, settling,,) = sdgnrs.redemptionBatchState();
        assertTrue(settling != id, "the committed batch finished");
        assertEq(_batchRoll(id), _roll(word));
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
        for (uint256 i; i < _ownerCount(); ++i) assertEq(_claimTokens(_owner(i), id), 0);
        return _awardDigest(vm.getRecordedLogs(), id);
    }
}
