// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {BoonBatchParityHarness, BoonBatchQuestRecorder} from "../fuzz/BoonBatchParity.t.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @notice Audit witnesses. Each test pins a level-keyed behavior as it stands; a passing run
///         confirms the behavior, not a fix.
contract PostRequestBoonControls is Test {
    BoonBatchParityHarness private boon;
    uint32 private boonId;
    bytes32 private constant REWARD = keccak256("LootBoxReward(uint32,uint8,uint256,uint256)");

    function setUp() public {
        vm.warp(1_900_000_000);
        BoonBatchParityHarness implementation = new BoonBatchParityHarness();
        vm.etch(ContractAddresses.GAME, address(implementation).code);
        boon = BoonBatchParityHarness(ContractAddresses.GAME);
        boonId = boon.seed(address(0xB00B));
        BoonBatchQuestRecorder quests = new BoonBatchQuestRecorder();
        vm.etch(ContractAddresses.QUESTS, address(quests).code);
    }

    function _reward(uint256 seed, uint24 lvl) private returns (uint256 rewardType) {
        vm.recordLogs();
        boon.rollBoxBoons(boonId, 0.025 ether, 1, 0.25 ether, lvl, seed, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == REWARD) return uint256(logs[i].topics[2]);
        }
    }

    /// @dev The type comes from the lane hash's own bits, so a fixed seed delivers the same boon
    ///      type at any open level; only whether it hits depends on the level-keyed chance.
    function testSameSeedSameBoonTypeAtEveryLiveLevel() public {
        uint256 bothHit;
        for (uint256 seed = 1; seed < 1000; ++seed) {
            uint256 snapshot = vm.snapshotState();
            uint256 first = _reward(seed, 100);
            assertTrue(vm.revertToState(snapshot));
            snapshot = vm.snapshotState();
            uint256 second = _reward(seed, 101);
            assertTrue(vm.revertToState(snapshot));
            if (first != 0 && second != 0) {
                ++bothHit;
                assertEq(first, second, "same seed, same boon type at both levels");
            }
        }
        assertGt(bothHit, 10, "enough seeds hit at both levels to compare");
    }
}
