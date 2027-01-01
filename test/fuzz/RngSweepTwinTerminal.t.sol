// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {GamePoolSlots} from "../helpers/GamePoolSlots.sol";
import {RngSweepTwin} from "../helpers/RngSweepTwin.sol";

/// @title RngSweepTwinTerminal -- the door sweep inside the terminal window
/// @notice Level 0 never reaches its target, which is raised past what sDGNRS's last-day order
///         can cover: after the purchase timeout the liveness ending
///         latches and the terminal path takes its request. Its word is consumed by the crank
///         (the game-over drains and the terminal jackpot) with no doors (world A) and with the
///         full door sweep after the request, after the word, and between crank calls (worlds B).
///         Every record the crank emits while it consumes the word is the same in each world.
contract RngSweepTwinTerminal is RngSweepTwin {
    uint8 internal constant ACTION_IDLE = 0;

    function setUp() public {
        _twinLevel0Fixture();
        GamePoolSlots.write(address(game), 0, 200 ether);
    }

    /// @dev Drives whole level-0 days (a small ticket purchase and a box each day, never the
    ///      target) until the ending latches, then mines the terminal path to its request.
    function _toTerminalRequest() internal {
        for (uint256 d; d < 60; ++d) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            if (game.livenessTriggered()) {
                _twinMineToRequest();
                return;
            }
            _twinSettle(3000 + d);
            (,,, bool locked,) = game.purchaseInfo_g1027();
            if (!locked) {
                _twinBuy(400);
                _twinBox(0.5 ether);
            }
        }
        revert("fixture: the ending never latched");
    }

    function _wordConsumed() internal view override returns (bool) {
        return game.gameOver() && game.nextMinerAction() == ACTION_IDLE;
    }

    function _kinds() internal pure override returns (string[][] memory k) {
        k = new string[][](2);
        k[0] = _kind("TraitsGenerated(uint32,uint256,uint32)");
        k[1] = _kind("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
    }


    /// @dev The standing guards and the terminal window's guards. From the latch the ending
    ///      closes purchases, passes, wagers, loans and AFKing (GameOver or E()), the daily lock
    ///      holds (RngLocked), sDGNRS burns wait (BurnsBlockedDuringLiveness), and the closing
    ///      battle's periods are spent. Once the crank has applied the terminal word a boon cannot
    ///      be given (RngNotReady). Once the game is over the Admin and Game receive doors close,
    ///      DGNRS and sDGNRS burns open, and the redemption claim finds nothing to claim.
    function _pinDoors() internal override {
        bytes4[DOOR_COUNT] memory e = _standingGuards();
        bytes4 over = _err("GameOver()");
        bytes4 closed = _err("E()");
        bytes4 spent = _err("BonusPeriodSpent()");
        e[D_CRAPS_DONATE] = spent;
        e[D_CRAPS_UPGRADE_RESERVED] = _err("DayNotReservable()");
        e[D_CRAPS_PREFERRED] = _err("BetLocked()");
        e[D_CRAPS_AMEND] = _err("NotYourBet()");
        e[D_CRAPS_ENTER_BATTLE] = spent;
        e[D_CRAPS_UPGRADE_WINDOWS] = _err("NoSuchBet()");
        e[D_CRAPS_THROW] = spent;
        e[D_CRAPS_PLAY] = spent;
        e[D_VAULT_COMP_DONATE] = spent;
        e[D_GAME_CLAIM_BINGO] = over;
        e[D_GAME_SUBSCRIBE] = over;
        e[D_GAME_CLAIM_AFKING_FLIP] = over;
        e[D_GAME_BORROW] = closed;
        e[D_GAME_CLEAR_DEBT] = closed;
        e[D_GAME_PURCHASE] = closed;
        e[D_GAME_PURCHASE_FOIL] = over;
        e[D_OG_DIRECT_ACTION] = closed; // the Vault's forwarded purchase meets the closed purchase door
        e[D_GAME_FOIL_MATCH] = over;
        e[D_GAME_FOIL_MATCH_MANY] = _err("RngLocked()");
        e[D_GAME_GOLDEN_TICKET] = over;
        e[D_GAME_WHALE_PASS] = over;
        e[D_GAME_LAZY_PASS] = over;
        e[D_GAME_DEITY_PASS] = _err("RngLocked()");
        e[D_GAME_DEGENERETTE] = over;
        e[D_GAME_CLAIM_WHALE_PASS] = over;
        e[D_GAME_REVERSE_FLIP] = _err("RngLocked()");
        e[D_OG_EXECUTE] = _err("InactiveProposal()"); // the prepared proposal ran before the ending
        e[D_SDGNRS_BURN] = _err("BurnsBlockedDuringLiveness()");
        e[D_SDGNRS_BURN_WRAPPED] = _err("BurnsBlockedDuringLiveness()");
        if (twinDailyApplied) e[D_GAME_GIVE_BOON] = _err("RngNotReady()");
        if (game.gameOver()) {
            e[D_ADMIN_PROPOSE] = over;
            e[D_ADMIN_DONATE_VRF] = over;
            e[D_GAME_DEPOSIT_AFKING] = over;
            e[D_GAME_RECEIVE] = over;
            e[D_DGNRS_BURN] = bytes4(0);
            e[D_SDGNRS_BURN] = bytes4(0);
            e[D_SDGNRS_BURN_WRAPPED] = bytes4(0);
            e[D_SDGNRS_CLAIM_REDEMPTION] = _err("NoClaim()");
        }
        _pinTable(e);
    }

    function test_terminalWordSelectsTheSameWithTheSweep() public {
        _toTerminalRequest();
        emit log_named_uint("level at the request", game.currentLvl());
        uint256[2] memory words = [
            uint256(0x7e3a90c1_d2b4_45f6_a817_29c3_0d4e_5f60_7182_93a4_b5c6_d7e8_f901_2a3b),
            0x5c4b_3a29_1807_f6e5_d4c3_b2a1_9087_7654_3210_fedc_ba98_7654_3210_0fed
        ];
        for (uint256 i; i < words.length; ++i) {
            _twin(words[i]);
        }
    }
}
