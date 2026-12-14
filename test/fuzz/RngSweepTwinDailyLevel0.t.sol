// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngSweepTwin} from "../helpers/RngSweepTwin.sol";

/// @title RngSweepTwinDailyLevel0 -- the door sweep inside the level-0 daily window
/// @notice The daily request of a level-0 purchase-phase day is out. Its word is consumed by the
///         crank with no doors (world A) and with the full door sweep after the request, after
///         the word, and between crank calls (worlds B). Every record the crank emits while it
///         consumes the word is the same in each world.
contract RngSweepTwinDailyLevel0 is RngSweepTwin {
    function setUp() public {
        _twinLevel0Fixture();
    }

    /// @dev The day's work for the word: tickets to roll, a box to open, a Degenerette bet to
    ///      resolve; then the next day's daily request (not fulfilled).
    function _stageAndRequest() internal {
        _twinBuy(4000);
        _twinBox(1 ether);
        _twinBet();
        _twinToDayStart();
        _twinMineToRequest();
        require(game.rngLocked(), "fixture: the daily lock is set");
    }

    function _appliedTopic() internal pure override returns (bytes32) {
        return T_DAILY_APPLIED;
    }

    function _kinds() internal pure override returns (string[][] memory k) {
        k = new string[][](10);
        k[0] = _kind("TraitsGenerated(uint32,uint256,uint32)");
        k[1] = _kind("CoinflipDayResolved(uint24,bool,uint16,uint128)");
        k[2] = _kind("DailyWinningTraits(uint24,uint32)");
        k[3] = _kind("JackpotFlipWin(uint32,uint24,uint8,uint256,uint256)", "JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
        k[4] = _kind("SubDrawWon(uint32,uint24,uint24,uint256)");
        k[5] = _boxKind();
        k[6] = _kind("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
        k[7] = _kind("CrapsBetSettled(uint256,uint32,uint256,uint256)");
        k[8] = _kind("JackpotBattleStarted(uint64,uint24,uint256,uint256,uint256)");
        k[9] = _kind("CrapsBattleFinalized(bytes32,uint8,uint64,uint256,uint256,uint256,uint256)");
    }

    /// @dev The standing guards and the daily window's guards for the state at the sweep. The
    ///      closing battle the fixture leaves has closed a day earlier, so closeBattle lands.
    function _pinDoors(uint8 point) internal override {
        point;
        bytes4[DOOR_COUNT] memory e = _standingGuards();
        _dailyGuards(e, game.rngLocked(), twinDailyApplied);
        _pinTable(e);
    }

    function test_dailyLevel0WordSelectsTheSameWithTheSweep() public {
        _stageAndRequest();
        uint256[2] memory words = [
            uint256(0x5eed0001_9a3c_77e1_d00d_4b1d_2c3e_8f90_a1b2_c3d4_e5f6_0718_293a_4b5c_6d7e),
            0x0d1e_2f30_4152_6374_8596_a7b8_c9da_ebfc_0d1e_2f30_4152_6374_8596_a7b8_c9da_ebfc
        ];
        for (uint256 i; i < words.length; ++i) {
            _twin(words[i], 0);
        }
    }
}
