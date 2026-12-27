// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {Vm} from "forge-std/Vm.sol";
import {GameSlotKeys} from "../../helpers/GameSlots.sol";

/// @dev Moves a suite one day on: settle the current day on `vrfWord ^ 0xF00D`, warp a day, settle the
///      new day on `vrfWord`. `_t` accumulates the clock, because a re-read `block.timestamp` can be
///      stale after a warp in the same frame. Suites with a different settle override `_settleGame`.
abstract contract StageDayFixture is DeployProtocol {
    uint256 internal _t;

    function _runStageNewDay(uint256 vrfWord) internal {
        _settleGame(vrfWord ^ 0xF00D);
        _t += 1 days;
        vm.warp(_t);
        _settleGame(vrfWord);
    }

    /// @dev Delivers `vrfWord` and mines until no advance is due and the RNG is unlocked, in at most
    ///      60 rounds.
    function _settleGame(uint256 vrfWord) internal virtual {
        _drainDelivering(vrfWord, 60);
    }
}

/// @dev The AFKing suites' day drive and readers. `_deliverDay` runs one funded day and opens every
///      stamped box; both settles finish the read consumers first. Suites with a different settle
///      override `_settleGame` or `_settleClean`.
abstract contract AfkingDayFixture is StageDayFixture {
    uint256 internal constant DRAIN_MAX_ITERATIONS = 60;
    uint256 internal _deliverNonce;

    /// @dev A new-day STAGE buy (stamps each pending box, debits the spend and accrues), then a clean
    ///      settle and every pending box opened, so the next day's buy is not skipped. The stage word
    ///      and the clean word differ on every call.
    function _deliverDay(uint256 vrfWord) internal {
        uint256 w = uint256(keccak256(abi.encode("dlv", vrfWord, _deliverNonce++))) | 1;
        _runStageNewDay(w);
        _settleClean(uint256(keccak256(abi.encode("dlvc", w))) | 1);
        vm.startPrank(makeAddr("deliver_opener"));
        _mineAll(64);
        vm.stopPrank();
    }

    function _settleGame(uint256 vrfWord) internal virtual override {
        _finishReadConsumers();
        _drainDelivering(vrfWord, DRAIN_MAX_ITERATIONS);
    }

    /// @dev The longer settle run before an open, so that mineRun takes the open leg.
    function _settleClean(uint256 vrfWord) internal virtual {
        _finishReadConsumers();
        _drainDelivering(vrfWord, 240);
    }

    /// @dev Whole FLIP the AfkingFlipClaimed events recorded since the last vm.recordLogs() paid `who`.
    function _flipClaimed(address who) internal returns (uint256 total) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("AfkingFlipClaimed(uint32,uint256)");
        uint32 id = game.walletIdOf_g3120(who);
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2 || logs[i].topics[0] != sig) continue;
            if (uint32(uint256(logs[i].topics[1])) != id) continue;
            total += abi.decode(logs[i].data, (uint256));
        }
    }

    function _checkpointDayOf(address who) internal view returns (uint32) {
        (uint256 lane,) = GameSlotKeys.subLane(address(game), game.walletIdOf_g3120(who));
        return uint32((lane >> 46) & ((uint256(1) << 22) - 1));
    }

    function _singleton(address a) internal pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = a;
    }

    function _pair(address a, address b) internal pure returns (address[] memory arr) {
        arr = new address[](2);
        arr[0] = a;
        arr[1] = b;
    }
}

/// @dev The AFKing day drive with one settle for the stage and before the open: the plain 60-round
///      drain, or the suite's own `_settleGame`.
abstract contract OneSettleDayFixture is AfkingDayFixture {
    function _settleGame(uint256 vrfWord) internal virtual override {
        StageDayFixture._settleGame(vrfWord);
    }

    function _settleClean(uint256 vrfWord) internal override {
        _settleGame(vrfWord);
    }
}

/// @dev Runs one day on `vrfWord`: mine, answer the fresh request, mine until unlocked, with the
///      read consumers drained on both sides.
abstract contract CompleteDayFixture is DeployProtocol {
    uint256 private _lastFulfilledReqId;

    function _completeDay(uint256 vrfWord) internal {
        _finishReadConsumers();
        game.mineRun(0);
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId != _lastFulfilledReqId && reqId > 0) {
            mockVRF.fulfillRandomWords(reqId, vrfWord);
            _lastFulfilledReqId = reqId;
        }
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            game.mineRun(0);
        }
        _finishReadConsumers();
    }
}

/// @dev The foil suites' day drive: a refused mine ("nothing to do") or fulfilment is tolerated, a
///      zero word is sent as 1, and the read consumers are drained only beforehand, when unlocked.
abstract contract TolerantDayFixture is DeployProtocol {
    uint256 internal _lastFulfilledReqId;

    function _advance() internal {
        try game.mineRun(0) {} catch {}
    }

    function _completeDay(uint256 vrfWord) internal {
        if (!game.rngLocked()) _finishReadConsumers();
        _advance();
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId != _lastFulfilledReqId && reqId > 0) {
            try mockVRF.fulfillRandomWords(reqId, vrfWord == 0 ? 1 : vrfWord) {} catch {}
            _lastFulfilledReqId = reqId;
        }
        for (uint256 i = 0; i < 50; i++) {
            if (!game.rngLocked()) break;
            _advance();
        }
    }
}
