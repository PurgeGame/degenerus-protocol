// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngSweepTwin} from "../helpers/RngSweepTwin.sol";

/// @title RngSweepTwinDecimatorClose -- the door sweep inside the request that closes a Decimator round
/// @notice A real-money opening reaches level 10; real play climbs to level 14, whose promoting
///         request opened the Decimator window. A Decimator burn lands while the window is open.
///         The 14 -> 15 request closes the window and its word resolves the round. That word is
///         consumed by the crank with no doors (world A) and with the full door sweep after the
///         request, after the word, and between crank calls (worlds B). Every record the crank
///         emits while it consumes the word is the same in each world.
contract RngSweepTwinDecimatorClose is RngSweepTwin {
    function setUp() public {
        _twinMatureFixture();
    }

    /// @dev Climbs to level 14, burns FLIP into the open Decimator window, then climbs to the
    ///      request that promotes level 14 and closes the window.
    function _toClosingRequest() internal {
        _twinClimbToTransition(13, 60, 1500 ether);
        _twinSettle(6000);
        require(game.currentLvl() == 14, "fixture: level 14");
        assertTrue(game.decimatorActive(), "the Decimator window is open at level 14");
        vm.prank(SWEEP_A);
        (bool ok,) = address(coin).call(
            abi.encodeWithSignature("decimatorBurn(uint32,uint256,uint32)", uint32(0), uint256(50_000), uint32(1))
        );
        assertTrue(ok, "a Decimator burn lands while the window is open");
        _twinClimbToTransition(14, 60, 1500 ether);
        assertFalse(game.decimatorActive(), "the promoting request closed the Decimator window");
    }

    function _appliedTopic() internal pure override returns (bytes32) {
        return T_DAILY_APPLIED;
    }

    function _kinds() internal pure override returns (string[][] memory k) {
        k = new string[][](13);
        k[0] = _kind("TraitsGenerated(uint32,uint256,uint32)");
        k[1] = _kind("CoinflipDayResolved(uint24,bool,uint16,uint128)");
        k[2] = _kind("DailyWinningTraits(uint24,uint32)");
        k[3] = _kind("PoolsSettled(uint24,uint24,uint24,uint256,uint256,uint256,uint256,uint256,uint256)");
        k[4] = _kind("DecimatorJackpotPlan(uint24,uint256,uint96,uint64,uint40,uint128,uint96,uint128,uint32,uint40,uint64)");
        k[5] = _kind("DecimatorResolved(uint24,uint256,uint256,uint64)");
        k[6] = _kind("DecimatorRanked(uint24,uint64,uint8)");
        k[7] = _kind("DecimatorRun(uint24,uint64,uint256)");
        k[8] = _kind("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)", "JackpotFlipWin(uint32,uint24,uint8,uint256,uint256)");
        k[9] = _kind("JackpotTicketBatchWin(uint24,uint24,uint16,uint16,uint8,uint32,uint256[4],uint256[4])", "JackpotTicketWin(uint32,uint24,uint16,uint32,uint24,uint256,bool)");
        k[10] = _boxKind();
        k[11] = _kind("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
        k[12] = _kind("CrapsBetSettled(uint256,uint32,uint256,uint256)");
    }

    /// @dev The standing guards, the daily window's guards for the state at the sweep, the
    ///      growth market's and the whale claim's own guards. At this level the vested DGNRS and
    ///      a probed bingo row land; the lazy pass is not sold at the promoted level; the
    ///      affiliate DGNRS claim has nothing for this account. The closed window refuses the
    ///      Decimator burn at every point (the standing NotDecimatorWindow entry).
    function _pinDoors(uint8 point) internal override {
        point;
        bytes4[DOOR_COUNT] memory e = _standingGuards();
        _dailyGuards(e, game.rngLocked(), twinDailyApplied);
        _levelGuards(e);
        _growthGuard(e);
        _whaleGuard(e);
        e[D_DGNRS_CLAIM_VESTED] = bytes4(0);
        e[D_GAME_CLAIM_BINGO] = bytes4(0);
        e[D_GAME_LAZY_PASS] = _err("InvalidLevelForPass()");
        e[D_GAME_AFF_DGNRS] = _err("ZeroValue()");
        _pinTable(e);
    }

    function test_decimatorCloseWordSelectsTheSameWithTheSweep() public {
        _toClosingRequest();
        emit log_named_uint("level at the request", game.currentLvl());
        uint256[2] memory words = [
            uint256(0xdec1_3a5e_77b0_4c21_9e8f_6d5c_4b3a_2918_0706_f5e4_d3c2_b1a0_9f8e_7d6c),
            0x0de1_c2b3_a495_8677_6859_4a3b_2c1d_0e0f_f1e2_d3c4_b5a6_9788_796a_5b4c
        ];
        for (uint256 i; i < words.length; ++i) {
            _twin(words[i], 0);
        }
    }
}
