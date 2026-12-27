// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {WalletIdGameExt} from "./helpers/WalletIdHarness.sol";
import {CoinflipStorage} from "../helpers/CoinflipStorage.sol";

/// @title FlipCreditDuringDailyLockLandsOnNextDay -- a bingo claim under the daily lock.
/// @notice A bingo row claimed between a daily request and its word credits its FLIP to the stake
///         ring of the day after the requested one. The requested day's stake, its coinflip result
///         and the day's Game logs equal the twin without the claim.
contract FlipCreditDuringDailyLock is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    address private player = address(0xB146);
    uint32 private playerId;
    WalletIdGameExt private ext;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.etch(address(game), address(new WalletIdGameExt()).code);
        ext = WalletIdGameExt(payable(address(game)));
        vm.deal(address(game), 1_000 ether);
        playerId = ext.x_seedWallet(player);
        _mineToIdle();
        // One entry of the player in each of the eight trait columns of level 1.
        for (uint256 c; c < 8; ++c) ext.x_bucketAppend(1, uint8(c << 3), playerId, 1);
    }

    function _lane(uint24 day) private view returns (uint256) {
        return CoinflipStorage.read(address(coinflip), playerId, day);
    }

    function test_FlipCreditDuringDailyLockLandsOnNextDay() public {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerUnlockedRequest(777);
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        uint24 day = coinflip.requestedDailyIdx();
        uint256 atRequest = _lane(day);
        uint256 next = _lane(day + 1);
        uint256 snap = vm.snapshotState();

        (bytes32 quiet, uint256 quietLogs) = _finish();
        (uint16 rewardA, bool winA) = coinflip.getCoinflipDayResult(day);
        uint256 previewA = coinflip.previewClaimCoinflips(player);

        assertTrue(vm.revertToState(snap));
        _claim();
        assertEq(_lane(day), atRequest, "the requested day's stake did not move");
        assertEq(_lane(day + 1) - next, 1_000, "the bingo credit sits on the next day");
        (bytes32 acted, uint256 actedLogs) = _finish();
        assertEq(_lane(day), atRequest, "the requested day's stake still did not move");
        (uint16 rewardB, bool winB) = coinflip.getCoinflipDayResult(day);
        assertEq(rewardB, rewardA, "same coinflip reward");
        assertEq(winB, winA, "same coinflip result");
        assertEq(coinflip.previewClaimCoinflips(player), previewA, "same claim of the requested day");
        assertEq(actedLogs, quietLogs, "same number of Game logs");
        assertEq(acted, quiet, "the day's logs are the twin's");
    }

    function _claim() private {
        uint32[8] memory slots;
        game.claimBingo(playerId, 1, 0, slots);
    }

    function _finish() private returns (bytes32 digest, uint256 count) {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0xB146);
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            _answerUnlockedRequest(777);
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK_SIG) continue;
                digest = keccak256(abi.encode(digest, logs[j].topics, logs[j].data));
                ++count;
            }
            if (!ok) break;
        }
        // The loop ends by completion: the day's chain is sealed with nothing pending, so the twin
        // compare cannot pass on a mining call that stopped early.
        assertTrue(
            game.rngComplete() && !game.advanceDue() && !game.rngLocked(), "the day's chain completed"
        );
    }
}
