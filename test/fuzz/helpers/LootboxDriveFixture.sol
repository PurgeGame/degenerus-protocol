// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./DeployProtocol.sol";
import {RecyclingState} from "../../helpers/RecyclingState.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";

/// @dev One daily cycle with no trailing drain.
abstract contract DailyCycleDrive is DeployProtocol {
    /// @dev Buys a ticket as `actor_`, mines day by day until the daily lock is held, then answers and
    ///      mines until it clears, each in at most `rounds` rounds. `tag` seeds the locked words.
    function _driveDailyCycle(address actor_, uint256 rounds, string memory tag) internal {
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        if (priceWei != 0 && priceWei <= actor_.balance) {
            vm.prank(actor_);
            try game.purchaseOrderFor{value: priceWei}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false) {} catch {}
        }
        for (uint256 i; i < rounds && !game.rngLocked(); i++) {
            vm.warp(block.timestamp + 1 days);
            vm.prank(actor_);
            try game.mineRun(0) {} catch {}
            if (game.rngLocked()) break;
            uint256 reqId = mockVRF.lastRequestId();
            if (reqId != 0) {
                (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
                if (!fulfilled) {
                    try mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode("daily", i))) | 1) {} catch {}
                }
            }
        }
        for (uint256 i; i < rounds && game.rngLocked(); i++) {
            uint256 reqId = mockVRF.lastRequestId();
            if (reqId != 0) {
                (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
                if (!fulfilled) {
                    try mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode(tag, i))) | 1) {} catch {}
                }
            }
            vm.prank(actor_);
            try game.mineRun(0) {} catch {}
        }
    }
}

/// @dev Funded actor, box-queue readers and the daily and mid-day drivers of the box-open suites.
abstract contract LootboxDriveFixture is DailyCycleDrive {
    bytes32 internal constant OPENED =
        keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");

    address internal actor;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 100e18);
        actor = makeAddr("tierActor");
        vm.deal(actor, 100 ether);
    }

    function _idx() internal view returns (uint48) {
        return RecyclingState.writeBuffer(address(game));
    }

    function _word(uint48 index) internal view returns (uint256) {
        return RecyclingState.word(address(game), index);
    }

    /// @dev The `LootBoxOpened` tag of queued entry `position` in `buffer`.
    function _tag(uint48 buffer, uint256 position) internal pure returns (uint48) {
        return uint48((uint256(1) << 46) | (position << 1) | buffer);
    }

    function _driveDailyCycleOnce() internal {
        _driveDailyCycle(actor, 10, "dailyword");
        // A fresh request waits for every read consumer of the day's cohort to finish. A shut
        // craps window the day bound to the write buffer rides the next request, which the engine
        // makes as mid-day work; answer and drain it too, until the engine is idle.
        for (uint256 i; i < 20; i++) {
            uint256 reqId = mockVRF.lastRequestId();
            if (reqId != 0) {
                (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
                if (!fulfilled) mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode("trailing", i))) | 1);
            }
            _finishReadConsumers();
            if (!game.advanceDue() && game.rngComplete()) break;
            if (!game.advanceDue()) continue; // a fresh request waits for its word
            vm.prank(actor);
            game.mineRun(0);
        }
        assertTrue(game.rngComplete(), "harness: the day's cohorts all completed");
    }
}
