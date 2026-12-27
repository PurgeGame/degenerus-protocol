// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {TicketQueueStorage} from "../fuzz/helpers/TicketQueueStorage.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {CrapsBattle} from "../../contracts/CrapsBattle.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {RecyclingState} from "./RecyclingState.sol";

/// @dev Fixture write compiled against the live storage layout, etched over the Game for one call:
///      an idle purchase day at `lvl` with Degenesis closed.
abstract contract LevelSeeder is DegenerusGameStorage {
    function seedLevel(uint24 lvl) public virtual {
        level = lvl;
        purchaseStartDay = _wallDay();
        dailyIdx = purchaseStartDay;
        dailyComplete = true;
        lastDailyRequestWallDay = _wallDay();
        lastDailyCompletedAt = uint48(block.timestamp);
        rngRequestTime = uint48(block.timestamp);
        jackpotPhaseFlag = false;
        lastPurchaseDay = false;
        rngLockedFlag = false;
        phaseTransitionActive = false;
        degenesisClosed = 7;
        _setPrizePools(10 ether, 10 ether);
        prizePoolPendingPacked = POOL_PENDING_SENTINEL;
    }
}

/// @dev Base of the gas suites that start at level 24 with today's quest rolled and a write buffer.
abstract contract Level24Fixture is DeployProtocol {
    bytes private gameCode;

    function _setUpLevel24(bytes memory seederCode) internal {
        _deployProtocol();
        vm.etch(address(crapsBattle), type(CrapsBattle).runtimeCode);
        vm.warp(block.timestamp + 20 days);
        TicketQueueStorage.retireCompleted(address(game), 24);
        LevelSeeder(_etchGame(seederCode)).seedLevel(24);
        _restoreGame();
        vm.deal(address(game), 1_000 ether);
        uint24 day = uint24(game.currentDayView_g542950());
        _syncCoinflipFixtureDay(day);
        vm.prank(address(game));
        quests.rollDailyQuest(day, 123, false, false, false);
        RecyclingState.seedWriteBuffer(address(game), 1);
    }

    /// @dev Replace the Game's code with a harness until `_restoreGame`.
    function _etchGame(bytes memory code) internal returns (address) {
        if (gameCode.length == 0) gameCode = address(game).code;
        vm.etch(address(game), code);
        return address(game);
    }

    function _restoreGame() internal virtual { vm.etch(address(game), gameCode); }

    function _price() internal view returns (uint256) { return PriceLookupLib.priceForLevel(game.currentLvl() + 1); }
}
