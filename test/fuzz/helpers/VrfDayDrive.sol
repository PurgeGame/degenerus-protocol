// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {OpenVrfRequest} from "../../helpers/OpenVrfRequest.sol";

/// @dev Answers an open VRF request with a word derived from the time, the level and the request.
abstract contract VrfAnswerFixture is DeployProtocol {
    function _fulfillVrfIfPending() internal {
        OpenVrfRequest.answer(
            mockVRF, uint256(keccak256(abi.encode(block.timestamp, game.currentLvl(), mockVRF.lastRequestId())))
        );
    }
}

/// @dev Whole-day driver. The inheriting suite starts `simTime` at its own clock.
abstract contract VrfDayDrive is VrfAnswerFixture {
    uint256 internal simTime;

    function _driveDay() internal {
        simTime += 1 days + 1;
        vm.warp(simTime);
        for (uint256 j = 0; j < 200; j++) {
            _fulfillVrfIfPending();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
    }
}

/// @dev Drives the game to the daily request that ends level 0, then through the rest of that day.
///      The inheriting suite funds `buyer`.
abstract contract LevelRequestDrive is VrfAnswerFixture {
    address internal buyer;

    function _driveToTheLevelRequest() internal {
        uint256 simTime = block.timestamp;
        for (uint256 day; day < 500 && game.currentLvl() < 1; ++day) {
            simTime += 1 days + 1;
            vm.warp(simTime);
            _raiseNextPool(500 ether);
            _tryBuyTickets(buyer, 4000, 0);
            for (uint256 j; j < 80 && game.currentLvl() < 1; ++j) {
                _fulfillVrfIfPending();
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
        }
    }

    function _finishTheDay() internal {
        for (uint256 j; j < 120; ++j) {
            _fulfillVrfIfPending();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        // The loop ends by completion: the day's chain is sealed, not stopped by an early revert.
        (bool complete,,) = game.dailySessionState();
        assertTrue(complete && !game.rngLocked(), "the day's chain completed after the word");
    }
}
