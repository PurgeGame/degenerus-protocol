// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {TicketQueueStorage as TQ} from "../fuzz/helpers/TicketQueueStorage.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title AdvancePrepareCursorStall — a jackpot-phase current-level ticket drain that spans
///        several transactions resumes from its persisted cursor and finishes the day.
///
/// @notice The drain is `runTicketWork_g1150` (`_drainQueue`), which keeps one resume cursor
///         (`ticketCursor`/`ticketLevel`): each call continues from the persisted frontier of the
///         same queue until it is drained, so a cohort larger than one write budget never restarts
///         at index 0.
///
///         The cohort is fed only by real permissionless `game.purchaseOrderFor` calls. vm.store and
///         vm.load touch ONLY test-side prize-pool seeding and read-only storage inspection, never
///         the queue contents.
///
///         Run: forge test --match-path test/repro/AdvancePrepareCursorStall.t.sol -vv
contract AdvancePrepareCursorStall is DeployProtocol {
    /// @dev ticketCursor (uint32 @ slot 11 offset 0) + ticketLevel (uint24 @ slot 11 offset 4).
    uint256 private constant TICKET_CURSOR_SLOT = GameSlots.TICKET_CURSOR;
    /// @dev Storage.TICKET_SLOT_BIT = 1 << 23 (double-buffer read/write key discriminator).
    uint24 private constant TICKET_SLOT_BIT = uint24(1) << 23;

    /// @dev Distinct jackpot-phase buyers. More than one drain chunk holds, so a broken resume
    ///      would strand a tail; a correct resume drains all of them in a handful of calls.
    uint256 private constant N_BUYERS = 420;
    /// @dev One whole ticket per buyer = 4 entries = 4 * QTY_SCALE(100) = 400 scaled entries → owed=4.
    uint256 private constant QTY_ONE_TICKET = 400;

    address private buyer;
    uint256 private lastFulfilledReqId;
    uint256 private vrfNonce;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        buyer = makeAddr("cursorstall_driver");
        vm.deal(buyer, 1_000_000 ether);
        vm.deal(address(game), 5_000 ether);
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    // ==================== The regression ====================

    function testRegression_JackpotTicketDrainResumesToCompletion() public {
        // 1) Reach real jackpot phase, then seal its entry day so RNG unlocks and purchases open.
        _driveToJackpotPhase();
        _drainUntilUnlocked();
        _settleMidday();
        require(game.jackpotPhase(), "must be in jackpot phase");
        require(!game.rngLocked(), "entry day must be unlocked before buying");
        require(!game.gameOver(), "must be live");

        uint24 lvl = game.currentLvl();
        emit log_named_uint("jackpot level", lvl);

        // 2) Fill the current jackpot level's WRITE slot with N distinct permissionless buyers,
        //    one whole ticket each (owed=4). Per-address dedup => distinct addresses == entries.
        for (uint256 i = 0; i < N_BUYERS; i++) {
            _tryBuyTickets(address(uint160(0x100000 + i)), QTY_ONE_TICKET, 10 ether);
        }
        uint256 writeLen = _queueLen(_writeKey(lvl));
        emit log_named_uint("write-slot queue length (pre-swap)", writeLen);
        require(writeLen >= 349, "need >= 349 queued buyers to exercise the multi-tx resume");
        uint256 N = writeLen;

        // 3) Cross the wall-day. Advances first finish the previous word's consumers,
        //    then request the daily word and swap write->read (_swapTicketSlot + _freezePool).
        vm.warp(block.timestamp + 1 days + 1);
        for (uint256 i; i < 512 && !game.rngLocked(); ++i) game.mineRun(0);
        require(game.rngLocked(), "daily VRF request is in flight (word swapped in)");

        uint24 rk = _readKey(lvl);
        require(_queueLen(rk) == N, "swapped read cohort holds all buyers");

        // Fulfill the daily word so the next advance begins draining the read cohort.
        _fulfillVrf();

        // 4) Drive mineFlip with NO further time warp (the liveness game-over cannot fire, so
        //    completion must come from real drain progress). A correct resume drains the whole
        //    cohort in a bounded number of calls; a lost cursor would wedge it below N.
        bool drained = false;
        uint32 maxCursor = 0;
        uint256 iters = 0;
        // Owner rule: the engine spends whatever allowance it is given, so an unbounded call
        // drains everything at once; each call here gets a realistic 10M allowance.
        for (uint256 i = 0; i < 200; i++) {
            iters++;
            _fulfillVrf();
            (bool ok, ) = address(game).call{gas: 10_000_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            require(ok, "mineFlip must not revert");
            require(!game.gameOver(), "must not escape via game-over");

            uint32 cur = _cursor();
            if (cur > maxCursor) maxCursor = cur;
            if (i < 10) {
                emit log_named_uint("iter", i);
                emit log_named_uint("  cursor", cur);
            }

            // The drain deletes ticketQueue[_ticketQueueStorageKey(rk)] when the cohort fully materializes.
            if (_queueLen(rk) == 0) {
                drained = true;
                break;
            }
        }

        emit log_named_uint("iterations driven", iters);
        emit log_named_uint("max cursor reached", maxCursor);
        emit log_named_uint("cohort N", N);

        // ---- Regression assertions: the cohort drains to completion, the day is not wedged ----
        // The read queue is deleted only when every entry has been materialized (idx >= total,
        // TicketModule `_drainQueue` completion), so an emptied queue proves the full cohort minted. The mint
        // cursor persisted a partial chunk's frontier (non-zero between calls) and the next call
        // resumed from it instead of rescanning from 0.
        assertTrue(drained, "current-level cohort fully materialized (read queue emptied)");
        assertGt(iters, 1, "the cohort spans more than one drain chunk, so a resume was exercised");
        assertGt(uint256(maxCursor), 0, "a partial chunk persisted its frontier for the resume");
    }

    // ==================== Drive helpers (from RngReuseJackpotStraddle) ====================

    function _driveToJackpotPhase() internal {
        for (uint256 i = 0; i < 4000; i++) {
            require(!game.gameOver(), "gameOver before jackpot phase");
            if (game.jackpotPhase()) return;

            _fulfillVrf();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) {
                vm.warp(block.timestamp + 1 days + 1);
                _raiseNextPool(49.9 ether);
                _tryBuyTickets(buyer, 4000, 10 ether);
            }
        }
        revert("did not reach jackpot phase");
    }

    /// @dev Answer and drain the mid-day work the state engine requests on its own once a day
    ///      is sealed (a closed Craps window rides a mid-day request whenever the subscription
    ///      covers it), until the engine is idle with nothing in flight.
    function _settleMidday() internal {
        _runMiddayWork(_fulfillVrf);
    }

    function _drainUntilUnlocked() internal {
        for (uint256 i = 0; i < 120; i++) {
            if (!game.rngLocked()) return;
            _fulfillVrf();
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) return;
        }
    }

    // ==================== Low-level helpers ====================

    function _fulfillVrf() internal {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0 || reqId == lastFulfilledReqId) return;
        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) {
            lastFulfilledReqId = reqId;
            return;
        }
        vrfNonce++;
        uint256 w = uint256(keccak256(abi.encode("cursorstall-vrf", reqId, vrfNonce)));
        if (w == 0) w = 1;
        mockVRF.fulfillRandomWords(reqId, w);
        lastFulfilledReqId = reqId;
    }

    // ==================== Read-only storage inspectors (test-side vm.load only) ====================

    /// @dev Mirrors Storage._tqReadKey: !ticketWriteSlot ? lvl|BIT : lvl.
    function _readKey(uint24 lvl) internal view returns (uint24) {
        return _ticketWriteSlot() ? lvl : (lvl | TICKET_SLOT_BIT);
    }

    /// @dev Mirrors Storage._tqWriteKey: ticketWriteSlot ? lvl|BIT : lvl.
    function _writeKey(uint24 lvl) internal view returns (uint24) {
        return _ticketWriteSlot() ? (lvl | TICKET_SLOT_BIT) : lvl;
    }

    /// @dev Queue slots recycle 1..100 under an absolute-level tag; read the length
    ///      through the authenticated physical slot.
    function _queueLen(uint24 key) internal view returns (uint256) {
        return TQ.length(address(game), key);
    }

    function _cursor() internal view returns (uint32) {
        return uint32(uint256(vm.load(address(game), bytes32(TICKET_CURSOR_SLOT))));
    }
}
