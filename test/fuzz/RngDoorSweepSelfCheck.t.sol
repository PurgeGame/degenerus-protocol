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

    /// @dev Opens a battle that closes a second later, then moves the clock past its close, so
    ///      the closeBattle door has a closed, unarmed battle.
    function _closingBattle() internal {
        _sweepCreateClosingBattle();
        vm.warp(block.timestamp + 2);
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

    function _err(string memory sig) internal pure returns (bytes4) {
        return bytes4(keccak256(bytes(sig)));
    }

    /// @dev Outside any lock: every door lands except those its own documented guard refuses in
    ///      this fixture (level 0, purchase phase, no stall, no ending, no acquired account).
    function _expectOpen() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e[D_ADMIN_PROPOSE] = _err("NotStalled()"); // a coordinator swap needs a VRF stall
        e[D_ADMIN_VOTE] = _err("ProposalNotActive()"); // no swap proposal exists without a stall
        e[D_FLIP_DECIMATOR_BURN] = _err("NotDecimatorWindow()"); // no Decimator window at level 0
        e[D_DGNRS_CLAIM_VESTED] = _err("Insufficient()"); // nothing vests until a level is gained
        e[D_DGNRS_BURN] = _err("GameNotOver()"); // DGNRS redeems only after the game ends
        e[D_GAME_CLAIM_BINGO] = _err("NotSlotOwner()"); // no eight-color row is held yet
        e[D_GAME_CLAIM_DEAD_VRF] = _err("E()"); // dead-VRF holdings settle only after the ending
        e[D_GAME_SWEEP_ACCOUNTS] = _err("E()"); // no acquired (seized) account exists
        e[D_GAME_REDEEM_FLIP] = _err("E()"); // the FLIP purchase window opens at a full prize pool
        e[D_GAME_DEGENESIS_BOX] = _err("E()"); // the Degenesis sale is over at deploy
        e[D_GAME_FOIL_MATCH] = _err("NoClaimableMatch()"); // the pack holds no scoring ticket
        e[D_GAME_FOIL_MATCH_MANY] = _err("StaleBatch()"); // the same, through the batch door
        e[D_GAME_GOLDEN_TICKET] = _err("NoGoldenTicket()"); // the pack holds fewer than three golds
        e[D_GAME_AFF_DGNRS] = _err("NotStarted()"); // affiliate DGNRS claims start after level 0
        e[D_GAME_CLAIM_WHALE_PASS] = _err("NothingToClaim()"); // no deferred half-passes
        e[D_GNRUS_BURN] = _err("InsufficientBalance()"); // GNRUS reaches only a charity winner
        e[D_BAF_CONSOLATION] = _err("NothingToClaim()"); // no skipped BAF bracket
        e[D_PARI_BET] = _err("MarketClosed()"); // the growth market opens after round 0
        e[D_SDGNRS_YEAR_SWEEP] = _err("SweepNotReady()"); // a year after the ending
        e[D_SDGNRS_CLAIM_REDEMPTION] = _err("NotGameOver()"); // redemption claims settle after the ending
        e[D_WWXRP_WITHDRAW_ACQUIRED] = _err("NotApproved()"); // no acquired account exists
        e[D_WWXRP_CLAIM] = _err("NoPrize()"); // the located draw day pays no prize
        // Doors that land and change nothing in this fixture.
        e[D_AFF_CLAIM] = DOOR_NOOP; // SWEEP_A's subscription holds no affiliate base to drain
        e[D_CF_CLAIM] = DOOR_NOOP; // SWEEP_A rolls on auto-rebuy: nothing is stored to claim
        e[D_CF_CLAIM_CARRY] = DOOR_NOOP; // SWEEP_A's carry holds nothing withdrawable
        e[D_GAME_CLAIM_AFKING_FLIP] = DOOR_NOOP; // SWEEP_A's subscription holds no AFKing FLIP
        e[D_GAME_AFF_DGNRS_MANY] = DOOR_NOOP; // the batch skips an account with nothing to claim
        e[D_GAME_ACTIVITY_CACHE] = DOOR_NOOP; // SWEEP_B's cache already holds this level
        e[D_GAME_ACTIVITY_CACHE_ID] = DOOR_NOOP; // SWEEP_A's cache already holds this level
    }

    /// @dev The daily request is out and its word is not delivered.
    function _expectDaily() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e = _expectOpen();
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
        // Located by the probe in this state: an eight-color row of the actors is open.
        e[D_GAME_CLAIM_BINGO] = bytes4(0);
        // The prepared proposal ran in the open window.
        e[D_OG_EXECUTE] = _err("InactiveProposal()");
        // The day's purchases gave SWEEP_A's subscription an affiliate base to drain.
        e[D_AFF_CLAIM] = bytes4(0);
    }

    /// @dev A mid-day request is out; the daily lock is clear.
    function _expectMidday() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e = _expectOpen();
        e[D_GAME_CLAIM_BINGO] = _err("AlreadyClaimed()"); // claimed in the daily window
        e[D_OG_EXECUTE] = _err("InactiveProposal()");
        e[D_SDGNRS_ADVANCE] = _err("RngNotReady()");
    }

    /// @dev After a dead-VRF ending (31 days with no completed day). The ETH and redemption claims
    ///      that wait for the ending open; the purchase, pass, wager and loan doors close. FLIP,
    ///      WWXRP and Craps doors stay open by design: nothing after the ending reads them.
    function _expectGameOver() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e = _expectOpen();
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
        _closingBattle();
        _sweepDoors();
        _check("open", _expectOpen());

        _settleIdle(200);
        _toDailyRequest();
        _closingBattle();
        _sweepDoors();
        _check("daily request", _expectDaily());

        _settleIdle(300);
        _toMiddayRequest();
        _closingBattle();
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
