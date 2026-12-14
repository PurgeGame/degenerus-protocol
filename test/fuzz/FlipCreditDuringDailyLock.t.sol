// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {CoinflipStakeSetter} from "../helpers/CoinflipStakeSetter.sol";

/// @dev The production Game with a bucket seeder for a bingo row.
contract BingoSeedGame is DegenerusGame {
    function x_seedWallet(address a) external returns (uint32 id) {
        (id, ) = _registerWallet(a, type(uint256).max);
    }

    function x_bucketAppend(uint24 lvl, uint8 trait, uint32 id, uint256 n) external {
        _setTicketBufferLevel(lvl);
        _bucketAppendRun(_traitBufferBase(lvl), trait, id, n, lvl);
    }
}

/// @dev The production Coinflip with a read of one stake lane.
contract BingoStakeProbe is CoinflipStakeSetter {
    function lane(uint24 day, uint32 id) external view returns (uint256) {
        return _flipStake(day, id);
    }
}

/// @title FlipCreditDuringDailyLockLandsOnNextDay -- a bingo claim under the daily lock.
/// @notice A bingo row claimed between a daily request and its word credits its FLIP to the stake
///         ring of the day after the requested one. The requested day's stake, its coinflip result
///         and the day's Game logs equal the twin without the claim.
contract FlipCreditDuringDailyLock is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    address private player = address(0xB146);
    uint32 private playerId;
    BingoSeedGame private ext;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.etch(address(game), address(new BingoSeedGame()).code);
        ext = BingoSeedGame(payable(address(game)));
        vm.deal(address(game), 1_000 ether);
        playerId = ext.x_seedWallet(player);
        _complete();
        // One entry of the player in each of the eight trait columns of level 1.
        for (uint256 c; c < 8; ++c) ext.x_bucketAppend(1, uint8(c << 3), playerId, 1);
    }

    function _lane(uint24 day) private returns (uint256 v) {
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(BingoStakeProbe).runtimeCode);
        v = BingoStakeProbe(address(coinflip)).lane(day, playerId);
        vm.etch(address(coinflip), code);
    }

    function test_FlipCreditDuringDailyLockLandsOnNextDay() public {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answerStale();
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
        vm.recordLogs();
        game.claimBingo(playerId, 1, 0, slots);
        vm.getRecordedLogs();
    }

    function _finish() private returns (bytes32 digest, uint256 count) {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 0xB146);
        for (uint256 i; i < 300; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) break;
            _answerStale();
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

    function _answerStale() private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, 777);
    }

    function _complete() private {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xC0FFEE);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }
}
