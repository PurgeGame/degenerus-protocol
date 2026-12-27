// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {OpenVrfRequest} from "../../helpers/OpenVrfRequest.sol";

/// @dev Drives the game to an unlocked last purchase day by seeding the next prize pool, buying
///      tickets as `buyer`, answering VRF and mining. The inheriting suite funds `buyer`.
abstract contract LastPurchaseDayDrive is DeployProtocol {
    address internal buyer;

    /// @dev Drive to a last-purchase-day window (level >= 1) with the daily RNG unlocked.
    function _driveToLastPurchaseDay() internal returns (uint24) {
        uint256 simTime = vm.getBlockTimestamp();
        for (uint256 day = 0; day < 800; day++) {
            require(!game.gameOver(), "gameOver before reaching last-purchase-day");
            (, , bool lpd, bool rngL, ) = game.purchaseInfo_g1027();
            if (game.currentLvl() >= 1 && lpd && !rngL) {
                _settleMidday();
                (, , lpd, rngL, ) = game.purchaseInfo_g1027();
                if (lpd && !rngL) return game.currentLvl();
            }
            simTime += 1 days + 1;
            vm.warp(simTime);
            _raiseNextPool(49.9 ether);
            _tryBuyTickets(buyer, 4000, 10 ether);
            for (uint256 j = 0; j < 80; j++) {
                _fulfillVrfIfPending();
                (, , bool lpd2, bool rngL2, ) = game.purchaseInfo_g1027();
                if (game.currentLvl() >= 1 && lpd2 && !rngL2) {
                    // Settle the engine's own mid-day work (closed Craps windows) so the window
                    // is idle.
                    _settleMidday();
                    (, , lpd2, rngL2, ) = game.purchaseInfo_g1027();
                    if (lpd2 && !rngL2) return game.currentLvl();
                }
                (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
        }
        revert("did not reach a last-purchase-day window");
    }

    /// @dev Answer and drain the mid-day work the state engine requests on its own once a day
    ///      is sealed, until the engine is idle with nothing in flight.
    function _settleMidday() internal {
        _runMiddayWork(_fulfillVrfIfPending);
    }

    function _fulfillVrfIfPending() internal {
        OpenVrfRequest.tryAnswer(
            mockVRF, uint256(keccak256(abi.encode(block.timestamp, game.currentLvl(), mockVRF.lastRequestId())))
        );
    }
}
