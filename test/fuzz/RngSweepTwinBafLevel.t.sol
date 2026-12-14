// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngSweepTwin} from "../helpers/RngSweepTwin.sol";

/// @title RngSweepTwinBafLevel -- the door sweep inside an x0 level-transition request (the BAF)
/// @notice A real-money opening reaches level 10; real play climbs to level 19. The 19 -> 20
///         request is an x0 transition: its word runs the BAF awards with the transition's draws.
///         That word is consumed by the crank with no doors (world A) and with the full door sweep
///         after the request, after the word, and between crank calls (worlds B). Every record the
///         crank emits while it consumes the word is the same in each world.
contract RngSweepTwinBafLevel is RngSweepTwin {
    function setUp() public {
        _twinMatureFixture();
    }

    function _appliedTopic() internal pure override returns (bytes32) {
        return T_DAILY_APPLIED;
    }

    function _kinds() internal pure override returns (string[][] memory k) {
        k = new string[][](10);
        k[0] = _kind("TraitsGenerated(uint32,uint256,uint32)");
        k[1] = _kind("CoinflipDayResolved(uint24,bool,uint16,uint128)");
        k[2] = _kind("DailyWinningTraits(uint24,uint32)");
        k[3] = _kind("PoolsSettled(uint24,uint24,uint24,uint256,uint256,uint256,uint256,uint256,uint256)");
        k[4] = _kind("BafCandidates(uint24,uint16,uint32[])");
        k[5] = _kind("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
        k[6] = _kind("JackpotTicketBatchWin(uint24,uint24,uint16,uint16,uint8,uint32,uint256[4],uint256[4])", "JackpotTicketWin(uint32,uint24,uint16,uint32,uint24,uint256,bool)");
        k[7] = _boxKind();
        k[8] = _kind("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
        k[9] = _kind("CrapsBetSettled(uint256,uint32,uint256,uint256)");
    }

    /// @dev The standing guards, the daily window's guards for the state at the sweep, the
    ///      growth market's and the whale claim's own guards. At this level the vested DGNRS and
    ///      a probed bingo row land; the affiliate DGNRS claim has nothing for this account. The
    ///      long climb spent the prepared custom battle's periods (donate, entry, Vault comp
    ///      donation) and let the prepared proposal lapse; the prepared slip is refused
    ///      NotYourBet until the crank applies the day's word.
    function _pinDoors(uint8 point) internal override {
        point;
        bytes4[DOOR_COUNT] memory e = _standingGuards();
        _dailyGuards(e, game.rngLocked(), twinDailyApplied);
        _levelGuards(e);
        _growthGuard(e);
        _whaleGuard(e);
        bytes4 spent = _err("BonusPeriodSpent()");
        e[D_DGNRS_CLAIM_VESTED] = bytes4(0);
        e[D_GAME_CLAIM_BINGO] = bytes4(0);
        e[D_GAME_AFF_DGNRS] = _err("ZeroValue()");
        e[D_CRAPS_DONATE] = spent;
        e[D_CRAPS_ENTER_BATTLE] = spent;
        e[D_VAULT_COMP_DONATE] = spent;
        e[D_OG_EXECUTE] = _err("InactiveProposal()");
        if (!twinDailyApplied) e[D_CRAPS_AMEND] = _err("NotYourBet()");
        _pinTable(e);
    }

    function test_bafLevelWordSelectsTheSameWithTheSweep() public {
        _twinClimbToTransition(19, 120, 1500 ether);
        emit log_named_uint("level at the request", game.currentLvl());
        uint256[2] memory words = [
            uint256(0xbaf0_2000_1a2b_3c4d_5e6f_7081_92a3_b4c5_d6e7_f809_1a2b_3c4d_5e6f_7081),
            0x0baf_9e8d_7c6b_5a49_3827_1605_f4e3_d2c1_b0a9_9887_7665_5443_3221_100f
        ];
        for (uint256 i; i < words.length; ++i) {
            _twin(words[i], 0);
        }
    }
}
