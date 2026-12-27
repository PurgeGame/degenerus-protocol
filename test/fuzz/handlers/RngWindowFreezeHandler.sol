// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {ChainCallJudge} from "../helpers/ChainCallJudge.sol";
import {RecyclingState} from "../../helpers/RecyclingState.sol";

import "forge-std/Test.sol";
import {DegenerusGame} from "../../../contracts/DegenerusGame.sol";
import {MockVRFCoordinator} from "../../../contracts/mocks/MockVRFCoordinator.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../../helpers/BoxOrderLib.sol";
import {GameSlots, GameSlotKeys} from "../../helpers/GameSlots.sol";

/// @title RngWindowFreezeHandler — the RNG-FREEZE durable-invariant action handler.
///
/// @notice One always-on fuzzed property: across any action sequence, no player-controllable call
///         taken WHILE THE VRF WINDOW IS OPEN mutates a storage slot the pending consumption reads.
///         Method: trace BACKWARD from the daily/lootbox consumer, ENUMERATE every in-window SLOAD
///         (not only the VRF-derived seeds; the non-VRF cursors read alongside the word are a
///         distinct bug class), and assert byte-equality across an isolated in-window player action.
///
/// @dev THE FREEZE WINDOW. `mineFlip()` at the day boundary fires the daily VRF request and
///      latches `rngLockedFlag = true` / `rngRequestTime = block.timestamp` (AdvanceModule). From
///      that moment until a later `mineFlip()` processes the delivered word and clears the latch,
///      `rngLocked() == true` — that interval IS the open window. A player must not be able to
///      steer any slot the daily consumption reads while the outcome is still unknown.
///
///      ISOLATION. mineFlip is the exempt mutator that progresses the window, so every in-window
///      player action snapshots the enumerated set immediately before the call and re-reads it
///      immediately after, with no advance in between. The invariant requires
///      ghost_frozenSlotMutations == 0 and floors the window and action counts against vacuity.
///
///      Test-only. The only vm.store calls are the seeded violations in the two falsifiability
///      hooks, each restored before returning. Slot reads are vm.load against GameSlots.
contract RngWindowFreezeHandler is Test, ChainCallJudge {
    DegenerusGame public game;
    MockVRFCoordinator public vrf;

    // -------------------------------------------------------------------------
    // Storage layout (GameSlots)
    // -------------------------------------------------------------------------
    uint256 private constant RNG_WORD_BY_DAY_SLOT = GameSlots.RNG_WORD_BY_DAY; // uint256[2] day-word ring, day & 1
    uint256 private constant LOOTBOX_RNG_PACKED_SLOT = GameSlots.LOOTBOX_RNG_PACKED; // lootboxRngPacked
    uint256 private constant LOOTBOX_RNG_WORD_SLOT = GameSlots.RNG_WORD_CURRENT; // reusable uint256 lootbox payload
    uint256 private constant DAILY_IDX_BYTE_OFF = 3; // dailyIdx uint24 @ slot 0 byte 3
    uint256 private constant DAILY_IDX_MASK = 0xFFFFFF; // uint24

    // Mid-day lootbox window fields (slot-0 roots are the
    // StorageFoundation-canaried offsets).
    uint256 private constant RNG_LOCKED_FLAG_BYTE_OFF = 19; // bool rngLockedFlag @ slot 0 byte 19
    uint256 private constant TICKET_WRITE_SLOT_BYTE_OFF = 25; // bool ticketWriteSlot @ slot 0 byte 25
    uint256 private constant LR_MID_DAY_SHIFT = 224; // LR_MID_DAY flag bits of lootboxRngPacked
    uint256 private constant LR_MID_DAY_MASK = 0xFF;
    uint256 private constant LR_THRESHOLD_SHIFT = 88; // lootboxRngThreshold (milli-ETH) bits 88..119
    uint256 private constant LR_THRESHOLD_MASK = 0xFFFFFFFF;
    uint256 private constant LR_ETH_SCALE = 1e15; // milli-ETH packing scale

    // -------------------------------------------------------------------------
    // Ghost surface (the invariant reads these)
    // -------------------------------------------------------------------------

    /// @notice Count of drive calls that found or made a daily VRF window open (rngLocked() == true);
    ///         a window already open counts again. Must be > 0 for the property to be non-vacuous.
    uint256 public ghost_windowsOpened;

    /// @notice Count of player-controllable actions ATTEMPTED while the window was open. Must be
    ///         > 0 for the freeze property to be non-vacuous (an attempt is counted whether the
    ///         contract's freeze guard reverts it or it runs — both are valid freeze outcomes).
    uint256 public ghost_inWindowActions;

    /// @notice THE PROPERTY. Count of in-window player actions that, in ISOLATION (no advance in
    ///         between), mutated an enumerated consumed slot. MUST stay 0 — any increment is a
    ///         freeze violation (a player steered an as-yet-unknown random outcome).
    uint256 public ghost_frozenSlotMutations;

    /// @notice Which enumerated slot last flipped (diagnostic): 1=rngWordByDay or rngDayTags,
    ///         2=rngWordCurrent or readiness bits, 3=write-buffer selector, 4=dailyIdx; mid-day set:
    ///         5=write-buffer selector, 6=rngWordCurrent or readiness bits, 7=LR_MID_DAY flag,
    ///         8=ticketWriteSlot, 9=vrfRequestId, 10=rngRequestTime, 11=rngLockedFlag; also
    ///         12=_nudgeCount, 13=dailyFoilDraw, 14=rngRequestDay. 0 = none observed.
    uint256 public ghost_lastMutatedSlotTag;

    /// @notice Count of drive calls that found or made a MID-DAY lootbox VRF window open (request
    ///         pending with rngLocked() == false); a window already open counts again. Must be > 0
    ///         for the mid-day freeze property to be non-vacuous.
    uint256 public ghost_midDayWindowsOpened;

    /// @notice Count of player-controllable actions ATTEMPTED while a MID-DAY window was open.
    ///         Must be > 0 for the mid-day freeze property to be non-vacuous.
    uint256 public ghost_midDayInWindowActions;

    /// @notice In-window placements / purchases that the contract ACCEPTED (an attempt the window rejects
    ///         holds the freeze trivially; an accepted one is the case the isolation check exists for).
    uint256 public ghost_inWindowSuccesses;
    uint256 public ghost_midDaySuccesses;

    // -------------------------------------------------------------------------
    // Actors — disjoint base 0x60000 (unoccupied by every existing handler)
    // -------------------------------------------------------------------------
    address[] public actors;
    address internal currentActor;

    modifier useActor(uint256 seed) {
        currentActor = actors[bound(seed, 0, actors.length - 1)];
        _;
    }

    constructor(DegenerusGame game_, MockVRFCoordinator vrf_, uint256 numActors) {
        game = game_;
        vrf = vrf_;

        for (uint256 i = 0; i < numActors; i++) {
            address actor = address(uint160(0x60000 + i));
            actors.push(actor);
            vm.deal(actor, 1_000 ether);
        }

        // Buffer0 is a valid write buffer at deployment; no synthetic counter is needed.

    }

    // =========================================================================
    // Action: openWindow — drive the daily VRF request so rngLocked() latches true
    // =========================================================================

    /// @notice Satisfy the daily purchase gate with a small actor buy, then mineFlip() to fire
    ///         the daily VRF request — which latches rngLockedFlag = true (the window opens). Does
    ///         NOT fulfill the request (that is closeWindow's job), so the window stays open for the
    ///         in-window action handlers. Idempotent: if the window is already open it just records.
    function openWindow(uint256 actorSeed) external useActor(actorSeed) {
        _driveWindowOpen(actorSeed);
    }

    /// @dev Drive the daily VRF window OPEN with the current actor and return whether rngLocked() latched.
    ///      Factored out so the in-window actions can SELF-PRIME the window (guaranteeing they execute
    ///      inside an open window regardless of fuzzer call ordering — the freeze property is otherwise
    ///      vacuously green if an in-window action never coincides with an open window). On a successful
    ///      latch it records ghost_windowsOpened and snapshots the enumerated consumed set at request time.
    function _driveWindowOpen(uint256 actorSeed) internal returns (bool open) {
        if (game.gameOver()) return false;

        // If a window is already open, nothing to drive — record (re-counts an already-open observation)
        // and reuse the existing request-time snapshot.
        if (game.rngLocked()) {
            ghost_windowsOpened++;
            return true;
        }

        _drainReadConsumers();

        // Small daily-gate buy so mineFlip has a reason to request the daily word.
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        // 400 entries == 1 price
        if (priceWei != 0 && priceWei <= currentActor.balance) {
            vm.prank(currentActor);
            try game.purchaseOrderFor{value: priceWei}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false) {} catch {}
        }

        // Advance until a daily request is in flight (rngLocked latches). The daily request only fires at a
        // NEW day boundary; after a prior window closed, the game sits on the current day until time passes.
        // Each iteration warps a full day forward (crossing the JACKPOT_RESET_TIME boundary) so a fresh
        // daily request becomes due, then advances. Capped; intermediate non-daily (lootbox) requests are
        // fulfilled to keep progressing (they are NOT the window we measure — windowsOpened is recorded only
        // when rngLocked() is observed true after the advance). Time passing between days is the heartbeat's
        // natural rhythm (the exempt progression), not a player-attributable mutation.
        for (uint256 i; i < 8 && !game.rngLocked(); i++) {
            _drainReadConsumers();
            vm.warp(block.timestamp + 1 days);
            vm.prank(currentActor);
            _mine(address(game), 0, OK_IDLE_WAIT, 1);
            if (game.rngLocked()) break;
            // Not yet latched — clear any non-daily in-flight request to keep progressing.
            uint256 reqId = vrf.lastRequestId();
            if (reqId != 0) {
                (, , bool fulfilled) = vrf.pendingRequests(reqId);
                if (!fulfilled) {
                    try vrf.fulfillRandomWords(reqId, uint256(keccak256(abi.encode("openw", actorSeed, i))) | 1) {} catch {}
                }
            }
        }

        open = game.rngLocked();
        if (open) {
            ghost_windowsOpened++;
            _snapshotEnumeratedSet();
        }
    }

    // =========================================================================
    // Player calls and VRF delivery shared by the daily and mid-day actions
    // =========================================================================

    /// @dev One Degenerette bet by the current actor; true when the contract accepted it.
    function _attemptBet(uint128 amtSeed, uint32 ticketSeed) private returns (bool accepted) {
        uint128 amt = uint128(bound(uint256(amtSeed), 0.001 ether, 0.05 ether));
        if (amt > currentActor.balance) return false;
        vm.prank(currentActor);
        try game.betDegenerette{value: amt}(0, 0, amt, 1, uint8(ticketSeed & 7)) {
            accepted = true;
        } catch {}
    }

    /// @dev One ticket + box purchase by the current actor; true when the contract accepted it.
    function _attemptPurchase(uint256 qtySeed, uint256 boxSeed) private returns (bool accepted) {
        uint256 qty = bound(qtySeed, 400, 2000); // whole-ticket multiples
        uint256 boxAmt = bound(boxSeed, 0, 1 ether);
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        uint256 cost = (priceWei * qty) / 400 + boxAmt + 0.01 ether;
        if (cost > currentActor.balance) return false;
        vm.prank(currentActor);
        try game.purchaseOrderFor{value: cost}(0, qty, BoxOrderLib.boCustomFloor(boxAmt), bytes32(0), MintPaymentKind.DirectEth, false) {
            accepted = true;
        } catch {}
    }

    /// @dev Deliver the word for `reqId` if it is still pending. The callback accepts entropy; it cannot
    ///      move the logical day.
    function _fulfillPending(uint256 reqId, string memory tag, uint256 wordSeed) private {
        (, , bool fulfilled) = vrf.pendingRequests(reqId);
        if (fulfilled) return;
        uint24 requestDayBefore = _rngRequestDay();
        try vrf.fulfillRandomWords(reqId, uint256(keccak256(abi.encode(tag, wordSeed))) | 1) {} catch {}
        _checkRequestDay(requestDayBefore);
    }

    // =========================================================================
    // In-window action: degenerette placement (the placement-guard surface)
    // =========================================================================

    /// @notice Attempt a degenerette placement WHILE the window is open. The contract's freeze
    ///         guard (RngNotReady once an index has a word, DegeneretteModule) may revert it — that
    ///         is a valid freeze outcome. Either way the action was attempted; the isolation check
    ///         asserts it did not move any enumerated consumed slot in isolation.
    function tryInWindowPlacement(uint256 actorSeed, uint128 amtSeed, uint32 ticketSeed) external useActor(actorSeed) {
        // Self-prime: open the window if the fuzzer did not just open one, so this action always runs
        // INSIDE an open window (else the freeze property would be vacuous). _driveWindowOpen snapshots
        // the enumerated set at request time on a fresh latch.
        if (!_driveWindowOpen(actorSeed)) return; // could not open (gameOver) — nothing to exercise
        ghost_inWindowActions++;

        _snapshotEnumeratedSet();
        if (_attemptBet(amtSeed, ticketSeed)) ghost_inWindowSuccesses++;
        _checkFrozenAfterIsolatedAction();
    }

    // =========================================================================
    // In-window action: a ticket / lootbox purchase
    // =========================================================================

    /// @notice Attempt a purchase WHILE the window is open. mineFlip is the only exempt mutator;
    ///         a plain purchase must not touch the frozen word/cursor set. Isolation-checked.
    function tryInWindowPurchase(uint256 actorSeed, uint256 qtySeed, uint256 boxSeed) external useActor(actorSeed) {
        // Self-prime the window so the purchase always runs inside an open window (non-vacuity).
        if (!_driveWindowOpen(actorSeed)) return;
        ghost_inWindowActions++;

        _snapshotEnumeratedSet();
        if (_attemptPurchase(qtySeed, boxSeed)) ghost_inWindowSuccesses++;
        _checkFrozenAfterIsolatedAction();
    }

    // =========================================================================
    // In-window action: a box-open attempt (the lootbox-resolve freeze surface)
    // =========================================================================

    /// @notice Attempt to open boxes WHILE the window is open. Boxes open only inside mineFlip's
    ///         afking and human-box stages, so the attempt is a player's mineFlip; with the word
    ///         still pending the engine can only wait. The isolation check asserts the call did not
    ///         move the frozen word/cursor set.
    function tryInWindowOpenBoxes(uint256 actorSeed, uint256) external useActor(actorSeed) {
        // Self-prime the window so the attempt always runs inside an open window (non-vacuity).
        if (!_driveWindowOpen(actorSeed)) return;
        // Once the word has landed, mineFlip is the exempt heartbeat consuming it, not a player
        // action on a pending outcome: finish that window and take a fresh one.
        if (game.isRngFulfilled()) {
            _closeDailyWindow(actorSeed);
            if (!_driveWindowOpen(actorSeed) || game.isRngFulfilled()) return;
        }
        ghost_inWindowActions++;

        _snapshotEnumeratedSet();
        vm.prank(currentActor);
        _mine(address(game), 0, OK_IDLE_WAIT, 2);
        _checkFrozenAfterIsolatedAction();
    }

    // =========================================================================
    // Action: closeWindow — fulfill the pending VRF (the exempt heartbeat completion)
    // =========================================================================

    /// @notice Close the window: fulfill the in-flight daily VRF request (which STORES rngWordCurrent but
    ///         leaves rngLockedFlag set — RngModule.rawFulfillRandomWords only buffers the word for the
    ///         daily branch), THEN mineFlip to drive the day processing that calls _unlockRng (clearing
    ///         rngLockedFlag). This is the EXEMPT heartbeat completing — it is NOT measured against the
    ///         freeze property; it simply re-opens the fuzzer to drive a fresh window next round. The
    ///         player-attributable freeze check already ran in isolation at each in-window action above.
    function closeWindow(uint256 wordSeed) external {
        _closeDailyWindow(wordSeed);
    }

    /// @dev Internal body of closeWindow, factored out so the mid-day driver can clear a daily
    ///      window that stands in the way of opening a mid-day one (mineFlip makes no mid-day
    ///      request while the daily window is open).
    function _closeDailyWindow(uint256 wordSeed) internal {
        if (!game.rngLocked()) return;
        uint256 reqId = vrf.lastRequestId();
        if (reqId == 0) return;
        _fulfillPending(reqId, "closew", wordSeed);
        // Fulfillment only buffers the daily word; the lock clears when a subsequent mineFlip processes
        // the day (the EXEMPT heartbeat). Drive it until rngLocked() falls (capped).
        for (uint256 i; i < 8 && game.rngLocked(); i++) {
            _mine(address(game), 0, OK_IDLE_WAIT, 3);
        }
    }

    /// @dev Real permissionless work, outside the measured freeze window. A fresh request
    ///      requires the preceding cohort's boxes, bets, tickets and Craps to finish, and mineFlip
    ///      runs every one of those stages in order.
    ///      Never seed a completion cursor: failed progress must remain visible to the test.
    function _drainReadConsumers() internal {
        if (game.rngLocked()) return;
        if (_requestActive()) {
            if (game.isRngFulfilled()) _mine(address(game), 0, OK_IDLE_WAIT, 4);
            else return;
        }
        uint48 read = RecyclingState.readBuffer(address(game));
        if (RecyclingState.word(address(game), read) == 0) return;
        for (uint256 i; i < 32; ++i) {
            // A request the drain itself made is the next window's, not this cohort's work.
            if (_requestActive() && !game.isRngFulfilled()) return;
            uint256 packed = uint256(vm.load(address(game), bytes32(LOOTBOX_RNG_PACKED_SLOT)));
            bool ticketsDone = (uint256(vm.load(address(game), bytes32(0))) >> (24 * 8)) & 0xff != 0;
            bool midDayDone = (packed >> LR_MID_DAY_SHIFT) & LR_MID_DAY_MASK == 0;
            if (ticketsDone && midDayDone && game.boxIndexComplete(read) && packed & (uint256(1) << (250 + (read & 1))) == 0) return;
            _mine(address(game), 0, OK_IDLE_WAIT, 5);
        }
    }

    // =========================================================================
    // MID-DAY LOOTBOX WINDOW — the second freeze window shape.
    //
    // mineFlip's mid-day request (RngModule `requestMinerRng_g4954`) opens a lootbox-only VRF window that sets NEITHER
    // rngLockedFlag NOR prizePoolFrozen: the in-flight marker is rngRequestTime != 0 with
    // rngLocked() == false. The pending consumption is the mid-day rawFulfillRandomWords branch, which
    // writes the reusable rngWordCurrent payload, and the NEXT advance, which processes the ticket batch
    // frozen (buffer swap + LR_MID_DAY=1) at request time. The backward trace of that consumption gives
    // the enumerated mid-day SLOAD set:
    //   (5)  write-buffer selector      — slot 0 bit 252 : which box buffer the request left open.
    //   (6)  rngWordCurrent + readiness — the landing payload (unchanged until the exempt
    //                                                      fulfillment writes it).
    //   (7)  LR_MID_DAY flag            — lootboxRngPacked bits 224.. : routes the frozen ticket batch.
    //   (8)  ticketWriteSlot            — slot 0 byte 25 : the read/write buffer selector frozen
    //                                                      by the request-time swap.
    //   (9)  vrfRequestId               — coordinator slot: the fulfillment's request-match gate.
    //   (10) rngRequestTime             — slot 0 bytes 6-11 : the in-flight marker (a player
    //                                                      clear would permit an entropy reroll).
    //   (11) rngLockedFlag              — slot 0 byte 19 : the fulfillment branch selector (flip
    //                                                      would reroute the word to the daily buffer).
    // Same isolation discipline as the daily set: snapshot immediately before the player action,
    // re-read immediately after it alone; mineFlip (with the mid-day request it makes) and the VRF
    // callback are the exempt machinery and are never measured.
    // =========================================================================

    /// @dev A VRF request is in flight, daily or mid-day.
    function _requestActive() private view returns (bool) {
        return uint256(vm.load(address(game), bytes32(0))) & (uint256(1) << 254) != 0;
    }
    /// @dev The mid-day window predicate: a request is in flight, the daily lock is NOT held, and the word
    ///      is still pending. A delivered word waiting for mineFlip to publish it is the exempt
    ///      heartbeat's to consume, not a window a player action can be measured in.
    function _midDayWindowOpen() internal view returns (bool) {
        return _requestActive() && !game.rngLocked() && !game.isRngFulfilled();
    }

    /// @notice Drive a mid-day lootbox VRF window open so the fuzzer can act inside it.
    function openMidDayWindow(uint256 actorSeed) external useActor(actorSeed) {
        _driveMidDayOpen(actorSeed);
    }

    /// @dev Drive the MID-DAY window open with the current actor; returns whether it latched.
    ///      Preconditions of the mid-day request, satisfied in order: no daily lock (close it),
    ///      today's daily word recorded (drive a full daily cycle), pending lootbox ETH above the
    ///      packed threshold (a box purchase), then mineFlip, which makes the request once nothing
    ///      it orders earlier is due. Capped ladder — every sub-step is the exempt machinery, never
    ///      measured against the property.
    function _driveMidDayOpen(uint256 actorSeed) internal returns (bool open) {
        for (uint256 i; i < 3; i++) {
            if (game.gameOver()) return false;

            if (_midDayWindowOpen()) {
                ghost_midDayWindowsOpened++;
                _snapshotMidDaySet();
                return true;
            }

            // A daily window blocks the mid-day request — complete it first.
            if (game.rngLocked()) {
                _closeDailyWindow(actorSeed + i);
                if (game.rngLocked()) return false; // could not complete the heartbeat
            }

            // The mid-day request needs TODAY's daily word consumed and recorded.
            if (_rngWordByDay(game.currentDayView_g542950()) == 0) {
                if (!_driveWindowOpen(actorSeed + i)) return false;
                _closeDailyWindow(actorSeed + i);
                if (game.rngLocked() || game.gameOver()) return false;
            }

            _drainReadConsumers();

            // Pending lootbox ETH must clear the packed milli-ETH threshold (default 1 ether).
            uint256 thresholdWei =
                ((uint256(vm.load(address(game), bytes32(LOOTBOX_RNG_PACKED_SLOT))) >> LR_THRESHOLD_SHIFT) &
                    LR_THRESHOLD_MASK) * LR_ETH_SCALE;
            uint256 boxAmt = thresholdWei + 0.1 ether;
            (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
            uint256 cost = priceWei + boxAmt; // 1 whole ticket (400 entries) + the box leg
            if (cost > currentActor.balance) return false;
            vm.prank(currentActor);
            try game.purchaseOrderFor{value: cost}(0, 400, BoxOrderLib.boCustomFloor(boxAmt), bytes32(0), MintPaymentKind.DirectEth, false) {} catch {}

            for (uint256 j; j < 4 && !_midDayWindowOpen(); j++) {
                vm.prank(currentActor);
                (bool mrOk,) = _mine(address(game), 0, OK_IDLE_WAIT, 6);
                if (!mrOk) { break; }
            }

            if (_midDayWindowOpen()) {
                ghost_midDayWindowsOpened++;
                _snapshotMidDaySet();
                return true;
            }
        }
        return false;
    }

    /// @notice Attempt a degenerette placement WHILE the mid-day window is open. Isolation-checked
    ///         against the enumerated mid-day set.
    function tryMidDayPlacement(uint256 actorSeed, uint128 amtSeed, uint32 ticketSeed) external useActor(actorSeed) {
        if (!_driveMidDayOpen(actorSeed)) return;
        ghost_midDayInWindowActions++;

        _snapshotMidDaySet();
        if (_attemptBet(amtSeed, ticketSeed)) ghost_midDaySuccesses++;
        _checkMidDayFrozenAfterIsolatedAction();
    }

    /// @notice Attempt a ticket/lootbox purchase WHILE the mid-day window is open. New purchases
    ///         must accrue to the NEXT lootbox index / the WRITE ticket buffer — never move the
    ///         reserved leaf, the landing cursor, or the frozen buffer selector. Isolation-checked.
    function tryMidDayPurchase(uint256 actorSeed, uint256 qtySeed, uint256 boxSeed) external useActor(actorSeed) {
        if (!_driveMidDayOpen(actorSeed)) return;
        ghost_midDayInWindowActions++;

        _snapshotMidDaySet();
        if (_attemptPurchase(qtySeed, boxSeed)) ghost_midDaySuccesses++;
        _checkMidDayFrozenAfterIsolatedAction();
    }

    /// @notice Attempt to open boxes WHILE the mid-day window is open: a player's mineFlip, the
    ///         only box door. With the reserved index still word-less the engine can only wait;
    ///         either way the call must not move the enumerated mid-day set. Isolation-checked.
    function tryMidDayOpenBoxes(uint256 actorSeed, uint256) external useActor(actorSeed) {
        if (!_driveMidDayOpen(actorSeed)) return;
        ghost_midDayInWindowActions++;

        _snapshotMidDaySet();
        vm.prank(currentActor);
        _mine(address(game), 0, OK_IDLE_WAIT, 7);
        _checkMidDayFrozenAfterIsolatedAction();
    }

    /// @notice Close the mid-day window: fulfill the in-flight lootbox request. The mid-day
    ///         callback stores the accepted word while preserving request metadata and logical day;
    ///         mineFlip publishes it before read consumers. Callback machinery is exempt from payload freeze.
    function closeMidDayWindow(uint256 wordSeed) external {
        if (!_midDayWindowOpen()) return;
        uint256 reqId = vrf.lastRequestId();
        if (reqId == 0) return;
        _fulfillPending(reqId, "closemid", wordSeed);
    }

    // =========================================================================
    // The enumerated-slot snapshot + isolation freeze check
    // =========================================================================

    // Snapshot storage of the enumerated consumed set, captured at request time / before each
    // isolated in-window action.
    // dailyFoilDraw: both reusable physical slots, including their day tags.
    uint256[2] private _snapFoilDraws;

    /// @dev Count a change to an enumerated slot and record which one.
    function _flag(bool changed, uint256 tag) private {
        if (changed) {
            ghost_frozenSlotMutations++;
            ghost_lastMutatedSlotTag = tag;
        }
    }

    function _snapshotFoilDraws() private {
        for (uint256 i; i < 2; ++i) {
            _snapFoilDraws[i] = uint256(vm.load(address(game), bytes32(GameSlots.DAILY_FOIL_DRAW + i)));
        }
    }

    function _checkFoilDraws() private {
        for (uint256 i; i < 2; ++i) {
            _flag(uint256(vm.load(address(game), bytes32(GameSlots.DAILY_FOIL_DRAW + i))) != _snapFoilDraws[i], 13);
        }
    }

    uint256 private _snapDayPayload0;
    uint256 private _snapDayPayload1;
    uint256 private _snapDayTags; // rngDayTags
    uint256 private _snapLootboxReadiness;
    uint24 private _snapRequestDay; // rngRequestDay, immutable within the committed session.
    uint256 private _snapNudges; // _nudgeCount frozen by the daily lock; midday nudges remain writable.
    uint256 private _snapLootboxWord; // rngWordCurrent
    uint256 private _snapLootboxCursor; // write-buffer selector
    uint256 private _snapDailyIdx; // dailyIdx (the non-VRF day cursor)
    uint24 private _snapDay; // the day the snapshot was taken on

    /// @dev Snapshot every enumerated in-window SLOAD.
    function _snapshotEnumeratedSet() internal {
        _snapshotFoilDraws();
        _snapDay = game.currentDayView_g542950();
        _snapNudges = _nudgeCount();
        _snapRequestDay = _rngRequestDay();
        _snapDayTags = uint256(vm.load(address(game), bytes32(GameSlots.RNG_DAY_TAGS))); // rngDayTags
        _snapDayPayload0 = uint256(vm.load(address(game), bytes32(RNG_WORD_BY_DAY_SLOT)));
        _snapDayPayload1 = uint256(vm.load(address(game), bytes32(RNG_WORD_BY_DAY_SLOT + 1)));
        _snapLootboxWord = _lootboxRngWord();
        _snapLootboxReadiness = uint256(vm.load(address(game), bytes32(0))) & (uint256(7) << 253);
        _snapLootboxCursor = _lootboxRngIndexCursor();
        _snapDailyIdx = _dailyIdx();
    }

    /// @dev Re-read the enumerated set after an ISOLATED in-window player action (no advance ran in
    ///      between) and flag any change. Because mineFlip — the only legitimate mutator of this
    ///      set — was NOT called between the snapshot and here, any delta is attributable to the
    ///      player action alone.
    function _checkFrozenAfterIsolatedAction() internal {
        _checkFoilDraws();
        _checkRequestDay(_snapRequestDay);
        _flag(_nudgeCount() != _snapNudges, 12);
        _flag(_dailyRingChanged(), 1);
        _flag(
            _lootboxRngWord() != _snapLootboxWord
                || (uint256(vm.load(address(game), bytes32(0))) & (uint256(7) << 253)) != _snapLootboxReadiness,
            2
        );
        _flag(_lootboxRngIndexCursor() != _snapLootboxCursor, 3);
        _flag(_dailyIdx() != _snapDailyIdx, 4);
    }

    // =========================================================================
    // The enumerated MID-DAY snapshot + isolation freeze check
    // =========================================================================

    uint24 private _snapMidRequestDay; // A midday request retains logical day zero across player actions.
    uint256 private _snapMidCursor; // write-buffer selector
    uint256 private _snapMidReadiness;
    uint256 private _snapMidLeafWord; // rngWordCurrent
    uint256 private _snapMidMidDayFlag; // LR_MID_DAY bits
    uint256 private _snapMidTicketWriteSlot; // ticketWriteSlot byte
    uint256 private _snapMidVrfRequestId; // vrfRequestId
    uint256 private _snapMidRngRequestTime; // rngRequestTime (uint48)
    uint256 private _snapMidRngLockedFlag; // rngLockedFlag byte

    /// @dev Snapshot every enumerated mid-day SLOAD.
    function _snapshotMidDaySet() internal {
        _snapshotFoilDraws();
        _snapMidRequestDay = _rngRequestDay();
        _snapMidCursor = _lootboxRngIndexCursor();
        _snapMidLeafWord = _lootboxRngWord();
        _snapMidReadiness = uint256(vm.load(address(game), bytes32(0))) & (uint256(7) << 253);
        _snapMidMidDayFlag = _lrMidDayFlag();
        _snapMidTicketWriteSlot = _ticketWriteSlotRaw();
        _snapMidVrfRequestId = GameSlotKeys.vrfRequestId(address(game));
        _snapMidRngRequestTime = GameSlotKeys.rngRequestTime(address(game));
        _snapMidRngLockedFlag = _rngLockedFlagRaw();
    }

    /// @dev Re-read the enumerated mid-day set after an ISOLATED in-window player action (no
    ///      advance / request / fulfillment ran in between) and flag any change — identical
    ///      discipline to _checkFrozenAfterIsolatedAction, over the mid-day consumption's set.
    function _checkMidDayFrozenAfterIsolatedAction() internal {
        _checkFoilDraws();
        _checkRequestDay(_snapMidRequestDay);
        _flag(_lootboxRngIndexCursor() != _snapMidCursor, 5);
        _flag(
            _lootboxRngWord() != _snapMidLeafWord
                || (uint256(vm.load(address(game), bytes32(0))) & (uint256(7) << 253)) != _snapMidReadiness,
            6
        );
        _flag(_lrMidDayFlag() != _snapMidMidDayFlag, 7);
        _flag(_ticketWriteSlotRaw() != _snapMidTicketWriteSlot, 8);
        _flag(GameSlotKeys.vrfRequestId(address(game)) != _snapMidVrfRequestId, 9);
        _flag(GameSlotKeys.rngRequestTime(address(game)) != _snapMidRngRequestTime, 10);
        _flag(_rngLockedFlagRaw() != _snapMidRngLockedFlag, 11);
    }

    // =========================================================================
    // Authoritative slot reads (vm.load against the storage layout)
    // =========================================================================

    function _dailyRingChanged() private view returns (bool) {
        return uint256(vm.load(address(game), bytes32(GameSlots.RNG_DAY_TAGS))) != _snapDayTags
            || uint256(vm.load(address(game), bytes32(RNG_WORD_BY_DAY_SLOT))) != _snapDayPayload0
            || uint256(vm.load(address(game), bytes32(RNG_WORD_BY_DAY_SLOT + 1))) != _snapDayPayload1;
    }

    function _rngWordByDay(uint24 day) internal view returns (uint256) {
        return RecyclingState.dailyWord(address(game), day);
    }

    /// @dev Check the retained rngWordCurrent payload even while readiness makes it unusable.
    function _lootboxRngWord() internal view returns (uint256) {
        return uint256(vm.load(address(game), bytes32(LOOTBOX_RNG_WORD_SLOT)));
    }

    function _rngRequestDay() private view returns (uint24) {
        return uint24(uint256(vm.load(address(game), bytes32(GameSlots.RNG_REQUEST_DAY))));
    }

    function _checkRequestDay(uint24 expected) private {
        _flag(_rngRequestDay() != expected, 14);
    }

    function _nudgeCount() private view returns (uint256) {
        uint256 state = uint256(vm.load(address(game), bytes32(0))) >> 240;
        return state & 0xFF;
    }

    function _lootboxRngIndexCursor() internal view returns (uint256) {
        return RecyclingState.writeBuffer(address(game));
    }

    function _dailyIdx() internal view returns (uint256) {
        uint256 raw = uint256(vm.load(address(game), bytes32(uint256(0))));
        return (raw >> (DAILY_IDX_BYTE_OFF * 8)) & DAILY_IDX_MASK;
    }

    function _rngLockedFlagRaw() internal view returns (uint256) {
        uint256 raw = uint256(vm.load(address(game), bytes32(uint256(0))));
        return (raw >> (RNG_LOCKED_FLAG_BYTE_OFF * 8)) & 0xFF;
    }

    function _ticketWriteSlotRaw() internal view returns (uint256) {
        uint256 raw = uint256(vm.load(address(game), bytes32(uint256(0))));
        return (raw >> (TICKET_WRITE_SLOT_BYTE_OFF * 8)) & 0xFF;
    }

    function _lrMidDayFlag() internal view returns (uint256) {
        return
            (uint256(vm.load(address(game), bytes32(LOOTBOX_RNG_PACKED_SLOT))) >> LR_MID_DAY_SHIFT) & LR_MID_DAY_MASK;
    }

    // =========================================================================
    // Falsifiability seam (test-only) — proves the freeze detector is not vacuous
    // =========================================================================

    /// @notice FALSIFIABILITY HOOK. Flips the snapshotted day's ring word, runs
    ///         _checkFrozenAfterIsolatedAction against the last daily snapshot, and returns true only if
    ///         it counted exactly that one change under tag 1. The slot and both ghosts are restored, so
    ///         the seeded break never reaches the campaign's invariant (which also excludes this
    ///         selector).
    function debugSeedInWindowMutationAndCheck() external returns (bool detected) {
        bytes32 slot = bytes32(RNG_WORD_BY_DAY_SLOT + uint256(_snapDay & 1));
        bytes32 original = vm.load(address(game), slot);
        uint256 count = ghost_frozenSlotMutations;
        uint256 tag = ghost_lastMutatedSlotTag;

        vm.store(address(game), slot, original ^ keccak256("rngfreeze_falsify"));
        _checkFrozenAfterIsolatedAction();
        detected = ghost_frozenSlotMutations == count + 1 && ghost_lastMutatedSlotTag == 1;

        ghost_frozenSlotMutations = count;
        ghost_lastMutatedSlotTag = tag;
        vm.store(address(game), slot, original);
    }

    /// @notice FALSIFIABILITY HOOK (mid-day counterpart). Flips the rngWordCurrent payload, runs
    ///         _checkMidDayFrozenAfterIsolatedAction against the last mid-day snapshot, and returns true
    ///         only if it counted exactly that one change under tag 6. State is restored likewise.
    function debugSeedMidDayMutationAndCheck() external returns (bool detected) {
        bytes32 slot = bytes32(LOOTBOX_RNG_WORD_SLOT);
        bytes32 original = vm.load(address(game), slot);
        uint256 count = ghost_frozenSlotMutations;
        uint256 tag = ghost_lastMutatedSlotTag;

        vm.store(address(game), slot, original ^ keccak256("midday_falsify"));
        _checkMidDayFrozenAfterIsolatedAction();
        detected = ghost_frozenSlotMutations == count + 1 && ghost_lastMutatedSlotTag == 6;

        ghost_frozenSlotMutations = count;
        ghost_lastMutatedSlotTag = tag;
        vm.store(address(game), slot, original);
    }
}
