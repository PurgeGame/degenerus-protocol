// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngSweepTwin} from "../helpers/RngSweepTwin.sol";

/// @title RngSweepTwinLevelTransition -- the door sweep inside the level-transition window
/// @notice Real purchases fill the level-0 prize pool past its target; the next daily request is
///         the last-purchase request that promotes the level (its word runs the level-one draw,
///         the phase transition, the jackpot-phase opening and the day's other consumers). Its
///         word is consumed by the crank with no doors (world A) and with the full door sweep after
///         the request, after the word, and between crank calls (worlds B). Every record the
///         crank emits while it consumes the word is the same in each world.
contract RngSweepTwinLevelTransition is RngSweepTwin {
    uint24 internal levelBefore;

    function setUp() public {
        _twinLevel0Fixture();
    }

    /// @dev Buys past the target with real purchases, then requests day by day until a daily
    ///      request promotes the level. Leaves that request pending.
    function _toTransitionRequest() internal {
        for (uint256 d; d < 30; ++d) {
            (,,, bool locked, uint256 priceWei) = game.purchaseInfo_g1027();
            if (!locked && !game.jackpotPhase()) {
                uint256 spend = game.prizePoolTargetView() * 2;
                if (spend > 20_000 ether) spend = 20_000 ether;
                uint256 qty = spend * 400 / priceWei;
                vm.prank(TWIN_BUYER);
                (bool ok,) = address(game).call{value: priceWei * qty / 400}(
                    abi.encodeWithSignature(
                        "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
                        uint32(0), qty, uint256(0), bytes32(0), uint8(0), false
                    )
                );
                ok;
            }
            _twinBox(1 ether);
            _twinBet();
            levelBefore = game.currentLvl();
            _twinToDayStart();
            _twinMineToRequest();
            if (game.rngLocked() && game.currentLvl() > levelBefore) return;
            _twinSettle(2000 + d);
        }
        revert("fixture: no level-transition request");
    }

    function _appliedTopic() internal pure override returns (bytes32) {
        return T_DAILY_APPLIED;
    }

    function _kinds() internal pure override returns (string[][] memory k) {
        k = new string[][](9);
        k[0] = _kind("TraitsGenerated(uint32,uint256,uint32)");
        k[1] = _kind("CoinflipDayResolved(uint24,bool,uint16,uint128)");
        k[2] = _kind("DailyWinningTraits(uint24,uint32)");
        k[3] = _kind("PoolsSettled(uint24,uint24,uint24,uint256,uint256,uint256,uint256,uint256,uint256)");
        k[4] = _kind("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
        k[5] = _kind("JackpotTicketBatchWin(uint24,uint24,uint16,uint16,uint8,uint32,uint256[4],uint256[4])", "JackpotTicketWin(uint32,uint24,uint16,uint32,uint24,uint256,bool)");
        k[6] = _boxKind();
        k[7] = _kind("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
        k[8] = _kind("CrapsBetSettled(uint256,uint32,uint256,uint256)");
    }

    /// @dev The standing guards and the daily window's guards for the state at the sweep. The
    ///      promoted level opens the vested DGNRS and the FLIP window, so those doors land; the
    ///      affiliate DGNRS claim has nothing for this account; the growth market opens with the
    ///      new round.
    function _pinDoors(uint8 point) internal override {
        point;
        bytes4[DOOR_COUNT] memory e = _standingGuards();
        _dailyGuards(e, game.rngLocked(), twinDailyApplied);
        _levelGuards(e);
        e[D_DGNRS_CLAIM_VESTED] = bytes4(0);
        e[D_GAME_REDEEM_FLIP] = bytes4(0);
        e[D_GAME_AFF_DGNRS] = _err("ZeroValue()");
        _growthGuard(e);
        _pinTable(e);
    }

    function test_levelTransitionWordSelectsTheSameWithTheSweep() public {
        _toTransitionRequest();
        emit log_named_uint("level before the request", levelBefore);
        emit log_named_uint("level at the request", game.currentLvl());
        uint256[2] memory words = [
            uint256(0x41d2e9c3_6b7a_8f10_2e3d_4c5b_6a79_8897_a6b5_c4d3_e2f1_0f1e_2d3c_4b5a),
            0x2b3c_4d5e_6f70_8192_a3b4_c5d6_e7f8_0912_2334_4556_6778_899a_abbc_cdde
        ];
        for (uint256 i; i < words.length; ++i) {
            _twin(words[i], 0);
        }
    }
}
