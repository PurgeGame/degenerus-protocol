// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RngDoorSweep} from "../helpers/RngDoorSweep.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title RngDoorSweepSelfCheck -- the door sweep's arguments are valid
/// @notice Outside any lock every door lands or is refused only by its own documented guard. In the
///         daily-request window, the mid-day window and after the ending each door's outcome is
///         recorded and pinned: landed with its effect, landed as a no-op, or refused with the
///         guard's selector. Every state here is a level-0 game.
contract RngDoorSweepSelfCheck is RngDoorSweep {
    address internal constant BUYER = address(0xB0E5);
    address internal constant MINER = address(0x3E11);
    bytes4 internal constant NO_WORK = bytes4(keccak256("NoWork()"));
    bytes4 internal constant RNG_NOT_READY = bytes4(keccak256("RngNotReady()"));

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000_000 ether);
        vm.deal(BUYER, 10_000 ether);
        vm.deal(MINER, 10 ether);
        for (uint256 d; d < 3; ++d) {
            _buy(4000);
            _driveDay(d);
        }
        _toDayStart();
        _settleIdle(50);
        _sweepPrepare();
        _settleIdle(100);
    }

    function _buy(uint256 qty) internal {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        vm.prank(BUYER);
        game.purchaseOrderFor{value: priceWei * qty / 400}(0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    function _fulfill(uint256 salt) internal returns (bool) {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return false;
        (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return false;
        try mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode("sweep", salt, reqId))) | 1) {
            return true;
        } catch {
            return false;
        }
    }

    function _mine() internal returns (bool ok, bytes4 sel) {
        vm.prank(MINER);
        bytes memory err;
        (ok, err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        if (!ok) sel = bytes4(err);
    }

    function _settleIdle(uint256 salt) internal {
        for (uint256 i; i < 400; ++i) {
            _fulfill(salt * 1000 + i);
            (bool ok, bytes4 sel) = _mine();
            if (ok) continue;
            if (sel == NO_WORK) return;
            if (sel == RNG_NOT_READY && _fulfill(salt * 1000 + i + 500)) continue;
            revert("self-check: the day did not settle");
        }
        revert("self-check: the day never settled");
    }

    /// @dev One minute into the next game day (22:57 UTC reset), when Craps period 0 is open.
    function _toDayStart() internal {
        uint256 start = block.timestamp - ((block.timestamp - 82_620) % 1 days);
        vm.warp(start + 1 days + 60);
    }

    function _driveDay(uint256 salt) internal {
        vm.warp(block.timestamp + 1 days);
        _settleIdle(salt);
    }

    /// @dev Warp into the next day and mine until the daily request is out (not yet fulfilled).
    function _toDailyRequest() internal {
        _toDayStart();
        uint256 before = mockVRF.lastRequestId();
        for (uint256 i; i < 200 && mockVRF.lastRequestId() == before; ++i) {
            (bool ok,) = _mine();
            if (!ok) break;
        }
        require(mockVRF.lastRequestId() > before, "self-check: the daily request is out");
        require(game.rngLocked(), "self-check: the daily lock is set");
    }

    /// @dev Settle the day and reach the next daily request on the first word whose tickets complete
    ///      an eight-color row for SWEEP_A: the bingo door needs one.
    function _toDailyRequestWithBingo() internal {
        for (uint256 salt = 200; salt < 264; ++salt) {
            uint256 snap = vm.snapshotState();
            _settleIdle(salt);
            _toDailyRequest();
            if (_sweepBingoReady()) return;
            vm.revertToState(snap);
        }
        revert("self-check: no word completes a bingo row");
    }

    /// @dev Buy a box past the mid-day threshold and mine until the mid-day request is out.
    function _toMiddayRequest() internal {
        vm.prank(BUYER);
        game.purchaseOrderFor{value: 2 ether}(
            0, 0, BoxOrderLib.boCustom(2 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        uint256 before = mockVRF.lastRequestId();
        for (uint256 i; i < 50 && mockVRF.lastRequestId() == before; ++i) {
            (bool ok,) = _mine();
            if (!ok) break;
        }
        require(mockVRF.lastRequestId() > before, "self-check: the mid-day request is out");
        require(!game.rngLocked(), "self-check: a mid-day request leaves the daily lock clear");
    }

    /// @dev Past the dead-VRF timeout with no completed day: the miner ends the game.
    function _toGameOver() internal {
        vm.warp(block.timestamp + 31 days);
        for (uint256 i; i < 300 && !game.gameOver(); ++i) {
            (bool ok, bytes4 sel) = _mine();
            if (!ok && sel != RNG_NOT_READY && sel != NO_WORK) revert("self-check: the ending failed");
        }
        require(game.gameOver(), "self-check: the game is over");
    }

    /// @dev The daily request is out and its word is not delivered.
    function _expectDaily() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e = _standingGuards();
        bytes4 locked = _err("RngLocked()");
        // The daily lock refuses these doors.
        e[D_CF_AUTO_REBUY] = locked;
        e[D_CF_TAKE_PROFIT] = locked;
        e[D_CF_CLAIM_CARRY] = locked;
        e[D_GAME_SUBSCRIBE] = locked;
        e[D_GAME_FOIL_MATCH] = locked;
        e[D_GAME_FOIL_MATCH_MANY] = locked;
        e[D_GAME_LAZY_PASS] = locked;
        e[D_GAME_DEITY_PASS] = locked;
        e[D_GAME_REVERSE_FLIP] = locked;
        // The Craps table's own gates for a day whose word is pending.
        e[D_CRAPS_PREFERRED] = _err("BetLocked()");
        e[D_CRAPS_UPGRADE_RESERVED] = _err("DayNotReservable()");
        e[D_CRAPS_PLAY] = _err("RngNotReady()");
        e[D_CRAPS_UPGRADE_WINDOWS] = _err("NoSuchBet()"); // no day ticket: playCraps was refused
        e[D_CRAPS_THROW] = _err("BonusPeriodSpent()");
        e[D_SDGNRS_ADVANCE] = _err("RngNotReady()");
        e[D_WWXRP_CLAIM] = _err("WordUnavailable()");
        // Located by the probe in this state: `_toDailyRequestWithBingo` leaves one row open.
        e[D_GAME_CLAIM_BINGO] = bytes4(0);
        // The prepared proposal ran in the open window.
        e[D_OG_EXECUTE] = _err("InactiveProposal()");
        // The day's purchases gave SWEEP_A's subscription an affiliate base to drain.
        e[D_AFF_CLAIM] = bytes4(0);
    }

    /// @dev A mid-day request is out; the daily lock is clear.
    function _expectMidday() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e = _standingGuards();
        e[D_GAME_CLAIM_BINGO] = _err("AlreadyClaimed()"); // claimed in the daily window
        e[D_OG_EXECUTE] = _err("InactiveProposal()");
        e[D_SDGNRS_ADVANCE] = _err("RngNotReady()");
    }

    /// @dev After a dead-VRF ending (31 days with no completed day). The ETH and redemption claims
    ///      that wait for the ending open; the purchase, pass, wager and loan doors close. FLIP,
    ///      WWXRP and Craps doors stay open by design: nothing after the ending reads them.
    function _expectGameOver() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e = _standingGuards();
        bytes4 over = _err("GameOver()");
        bytes4 closed = _err("E()");
        e[D_DGNRS_BURN] = bytes4(0);
        e[D_GAME_CLAIM_DEAD_VRF] = bytes4(0);
        e[D_SDGNRS_CLAIM_REDEMPTION] = bytes4(0);
        e[D_ADMIN_PROPOSE] = over;
        e[D_ADMIN_DONATE_VRF] = over;
        e[D_GAME_CLAIM_BINGO] = over;
        e[D_GAME_SUBSCRIBE] = over;
        e[D_GAME_CLAIM_AFKING_FLIP] = over;
        e[D_GAME_FOIL_MATCH] = over;
        e[D_GAME_GOLDEN_TICKET] = over;
        e[D_GAME_WHALE_PASS] = over;
        e[D_GAME_LAZY_PASS] = over;
        e[D_GAME_DEITY_PASS] = over;
        e[D_GAME_DEGENERETTE] = over;
        e[D_GAME_DEPOSIT_AFKING] = over;
        e[D_GAME_CLAIM_WHALE_PASS] = over;
        e[D_GAME_RECEIVE] = over;
        e[D_GAME_BORROW] = closed;
        e[D_GAME_CLEAR_DEBT] = closed;
        e[D_GAME_PURCHASE] = closed;
        e[D_GAME_PURCHASE_FOIL] = over;
        e[D_GAME_REVERSE_FLIP] = closed;
        e[D_OG_DIRECT_ACTION] = closed; // the Vault's forwarded purchase meets the closed purchase door
        e[D_OG_EXECUTE] = _err("InactiveProposal()"); // the prepared proposal ran in the first sweep
        e[D_SDGNRS_ADVANCE] = _err("NoWork()");
        // The prepared custom battle closed days ago, so its entry, donation and slip doors close.
        e[D_CRAPS_ENTER_BATTLE] = _err("BonusPeriodSpent()");
        e[D_CRAPS_DONATE] = _err("BonusPeriodSpent()");
        e[D_VAULT_COMP_DONATE] = _err("BonusPeriodSpent()");
        e[D_CRAPS_AMEND] = _err("NotYourBet()");
        e[D_CRAPS_THROW] = _err("BonusPeriodSpent()");
        e[D_CRAPS_PLAY] = _err("BonusPeriodSpent()");
        e[D_CRAPS_UPGRADE_WINDOWS] = _err("NothingToUpgrade()");
        e[D_CRAPS_UPGRADE_RESERVED] = _err("DayNotReservable()");
    }

    /// @dev Pins every door to its entry of `e`: landed with its effect, landed as a no-op, or
    ///      refused with the selector; logs every mismatch, then fails if any.
    function _check(string memory window, bytes4[DOOR_COUNT] memory e) internal {
        _logDoors(window);
        _pinDoorTable(window, e, 0);
    }

    /// The sweep's arguments are valid: outside any lock each door lands or meets its documented
    /// guard; in the daily-request window and the mid-day window each door's outcome is pinned.
    function test_sweepOutcomesInEveryWindow() public {
        _sweepDoors();
        _check("open", _standingGuards());

        _toDailyRequestWithBingo();
        _sweepDoors();
        _check("daily request", _expectDaily());

        _settleIdle(300);
        _toMiddayRequest();
        _sweepDoors();
        _check("mid-day request", _expectMidday());
    }

    /// After the ending, the doors that settle only then are reachable; the rest close.
    function test_sweepOutcomesAfterTheEnding() public {
        _sweepDoors(); // files SWEEP_A's gambling burn in the open batch
        _toGameOver();
        _sweepDoors();
        _check("game over", _expectGameOver());
    }
}
