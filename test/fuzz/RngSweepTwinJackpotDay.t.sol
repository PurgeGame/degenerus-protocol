// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngSweepTwin} from "../helpers/RngSweepTwin.sol";

/// @title RngSweepTwinJackpotDay -- the door sweep inside a jackpot-phase daily window
/// @notice Real purchases fill the level-0 prize pool; the game enters level 1 and its jackpot
///         phase. The next daily request is out. Its word is consumed by the crank with no doors
///         (world A) and with the full door sweep after the request, after the word, and between
///         crank calls (worlds B). Every record the crank emits while it consumes the word (the
///         daily jackpot draws, ticket traits, the coinflip day, boxes and bets) is the same in
///         each world.
contract RngSweepTwinJackpotDay is RngSweepTwin {
    function setUp() public {
        _twinLevel0Fixture();
        _driveToJackpotPhase();
    }

    /// @dev Buys tickets past each target with real purchases and drives whole days until the
    ///      jackpot phase of a level >= 1 is live and the engine idle.
    function _driveToJackpotPhase() internal {
        for (uint256 d; d < 40; ++d) {
            if (game.jackpotPhase() && game.currentLvl() >= 1 && !game.rngLocked()) return;
            if (!game.jackpotPhase()) {
                (,,, bool locked, uint256 priceWei) = game.purchaseInfo_g1027();
                if (!locked) {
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
            }
            _twinDriveDay(1000 + d);
        }
        revert("fixture: no live jackpot phase");
    }

    /// @dev Tickets, a box and a Degenerette bet for the day's word, then the daily request.
    function _stageAndRequest() internal {
        _twinBuy(4000);
        _twinBox(1 ether);
        _twinBet();
        _twinToDayStart();
        _twinMineToRequest();
        require(game.rngLocked(), "fixture: the daily lock is set");
        require(game.jackpotPhase(), "fixture: the request is a jackpot-phase day");
        emit log_named_uint("level at the request", game.currentLvl());
    }

    function _appliedTopic() internal pure override returns (bytes32) {
        return T_DAILY_APPLIED;
    }

    function _kinds() internal pure override returns (string[][] memory k) {
        k = new string[][](8);
        k[0] = _kind("TraitsGenerated(uint32,uint256,uint32)");
        k[1] = _kind("CoinflipDayResolved(uint24,bool,uint16,uint128)");
        k[2] = _kind("DailyWinningTraits(uint24,uint32)");
        k[3] = _kind("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
        k[4] = _kind("JackpotTicketBatchWin(uint24,uint24,uint16,uint16,uint8,uint32,uint256[4],uint256[4])", "JackpotTicketWin(uint32,uint24,uint16,uint32,uint24,uint256,bool)");
        k[5] = _boxKind();
        k[6] = _kind("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
        k[7] = _kind("CrapsBetSettled(uint256,uint32,uint256,uint256)");
    }

    /// @dev The standing guards and the daily window's guards for the state at the sweep. At
    ///      level 1 the vested DGNRS, a probed bingo row, the FLIP window and the growth market are
    ///      open, so those doors land; the affiliate DGNRS claim has nothing for this account.
    function _pinDoors(uint8 point) internal override {
        point;
        bytes4[DOOR_COUNT] memory e = _standingGuards();
        _dailyGuards(e, game.rngLocked(), twinDailyApplied);
        _levelGuards(e);
        e[D_DGNRS_CLAIM_VESTED] = bytes4(0);
        e[D_GAME_CLAIM_BINGO] = bytes4(0);
        e[D_GAME_REDEEM_FLIP] = bytes4(0);
        e[D_GAME_AFF_DGNRS] = _err("ZeroValue()");
        _growthGuard(e);
        _pinTable(e);
    }

    function test_jackpotDayWordSelectsTheSameWithTheSweep() public {
        _stageAndRequest();
        uint256[2] memory words = [
            uint256(0x9c1e5a77_0b3d_4f21_8e6a_5d4c_3b2a_1908_f7e6_d5c4_b3a2_9180_7f6e_5d4c),
            0x6a5b_4c3d_2e1f_0a9b_8c7d_6e5f_4a3b_2c1d_0e9f_8a7b_6c5d_4e3f_2a1b_0c9d
        ];
        for (uint256 i; i < words.length; ++i) {
            _twin(words[i], 0);
        }
    }
}
