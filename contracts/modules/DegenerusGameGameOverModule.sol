// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {MineFlipGasBounds as GasBounds} from "../libraries/MineFlipGasBounds.sol";

/*
 * TERMS OF INTERACTION — submitting a transaction to this contract accepts them.
 *
 * THIS IS GAMBLING. Outcomes are decided by chance. You can lose everything you put in
 * simply by being unlucky. That is the software working exactly as intended. Do not
 * commit funds you are not prepared to lose entirely.
 *
 * The deployed bytecode is the entire agreement and the exclusive source of truth; any
 * comment, name, document or statement that disagrees with it is in error. It may
 * contain defects the author did not find, and by interacting with it you accept that
 * risk in full.
 *
 * Any state transition the code permits is authorised — including one that exploits a
 * defect, and including sequences the author did not intend or foresee. A bug is not a
 * breach of these terms. There is no unwritten rule behind the code for a permitted
 * transaction to violate, and no unauthorised access to this contract.
 *
 * You bear all resulting loss, whether it follows from chance or from a defect. There is
 * no refund, no rollback and no privileged party able to restore a position.
 *
 * Provided AS IS, without warranty of any kind. Full text: TERMS.md
 */

import {BoundedCall} from "../libraries/BoundedCall.sol";
import {MineFlipGas} from "../libraries/MineFlipGas.sol";

import {IDegenerusGame, MintPaymentKind} from "../interfaces/IDegenerusGame.sol";
import {DegenerusGameRngUtils} from "./DegenerusGameRngUtils.sol";
import {IDegenerusGameTicketModule, IDegenerusGameDegenesisModule} from "../interfaces/IDegenerusGameModules.sol";
import {IDeityPassSeize} from "../interfaces/ILiquidation.sol";
import {BitPackingLib} from "../libraries/BitPackingLib.sol";
import {IGameAfkingModule} from "../interfaces/IDegenerusGameModules.sol";
import {PriceLookupLib} from "../libraries/PriceLookupLib.sol";
import {ContractAddresses} from "../ContractAddresses.sol";
import {
    IVRFCoordinator,
    VRFRandomWordsRequest
} from "../interfaces/IVRFCoordinator.sol";

/// @dev Minimal stETH interface (ERC20 subset)
interface IStETH {
    /// @notice Transfer stETH to a recipient.
    /// @param to Recipient address.
    /// @param amount Transfer amount in wei.
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @dev Admin interface for VRF shutdown during final sweep.
interface IDegenerusAdminShutdown {
    /// @notice Cancel the VRF subscription and sweep native ETH to the vault (DegenerusAdmin,
    ///         game-over only).
    function shutdownVrf() external;
}

/// @dev GNRUS interface for gameover GNRUS cleanup.
interface IGNRUSGameOver {
    /// @notice Burn GNRUS's remaining unallocated balance at game over (GNRUS, one-shot).
    function burnAtGameOver() external;
    /// @notice Record the final-sweep timestamp on GNRUS, anchoring its post-sweep recovery gates,
    ///         and cash out GNRUS's sDGNRS and DGNRS holdings (a refused burn is caught).
    function onFinalSweep() external;
}

/// @dev FLIP interface for the gameover worthless-token tombstone flood.
interface IFlipTombstone {
    /// @notice Flood FLIP's vault mint allowance with the one-shot worthless-token
    ///         tombstone signal.
    function tombstoneAtGameOver() external;
}

/**
 * @title DegenerusGameGameOverModule
 * @notice Handles game over logic including jackpot distribution and final sweeps.
 * @dev Executed via delegatecall from DegenerusGame. Inherits storage layout.
 */
contract DegenerusGameGameOverModule is DegenerusGameRngUtils {
    event LoanSeized(uint32 indexed accountId, uint32 indexed lenderId);

    /// @notice Hand a defaulted borrower's account to its lender. Borrowing admits only ordinary
    ///         accounts, so `id`'s key is the borrower wallet: burn its native sDGNRS, clear its
    ///         current default ID, write the lender's ID into the owner lane, stop the account's
    ///         AFKing run and move its deity pass to the lender.
    function seizeLoan(uint32 id, uint32 lender) external {
        if (address(this) != ContractAddresses.GAME) revert OnlyDelegatecall();
        uint256 slot = _walletSlot(id);
        uint256 element;
        assembly ("memory-safe") { element := sload(slot) }
        address seller = address(uint160(element));
        dgnrs.burnForLiquidation(seller);
        walletIds[seller] &= uint64(type(uint32).max) << 32;
        uint256 acquired = (element & (type(uint256).max << 192)) | (uint256(lender) << 160) | uint160(seller);
        assembly ("memory-safe") { sstore(slot, acquired) }
        (bool ok, bytes memory data) = ContractAddresses.GAME_AFKING_MODULE.delegatecall(
            abi.encodeWithSelector(IGameAfkingModule.cancelLiquidatedSubscription.selector, id)
        );
        if (!ok) { assembly ("memory-safe") { revert(add(data, 32), mload(data)) } }
        _seizeDeityPass(id, lender == VAULT_WALLET_ID ? ContractAddresses.VAULT : ContractAddresses.SDGNRS);
        _loans[id] = LOAN_RETAINED;
        emit LoanSeized(id, lender);
    }

    function _seizeDeityPass(uint32 id, address to) private {
        if (mintPacked_[id] >> BitPackingLib.HAS_DEITY_PASS_SHIFT & 1 == 0) return;
        for (uint8 symbol; symbol < 32; ++symbol) {
            if (deityBySymbol[symbol] == id) {
                IDeityPassSeize(ContractAddresses.DEITY_PASS).seize(symbol, to);
                return;
            }
        }
    }

    uint8 private constant SNAP_SHIFT_MAX = 8;
    uint256 private constant SNAP_FLOOR_ENTRIES = 40_000_000;

    /// @notice Declare a future level a thanos level: every entry drained for
    ///         targetLevel onward divides by 2^shift. A pure prospective price
    ///         increase — declarations land at least 3 levels ahead, strictly
    ///         before the target's first materialization (its frozen pool and write
    ///         buffer first mint after the last-purchase seal of target - 1, while
    ///         level == target - 2), so no materialized ticket is touched and one
    ///         level's entries always share one exponent. Already-queued
    ///         raw entries for covered levels divide with everyone else's at
    ///         drain; the uniform division cancels in the pot-share fraction, so
    ///         a raw entry's replacement cost and expected pot share are both
    ///         unchanged by any declaration.
    /// @dev Runs in the Game's storage context via the facade stub. Access: vault owner
    ///      only (DGVE governance executor). Bounds: 3-level notice; shift capped at
    ///      SNAP_SHIFT_MAX (raising and lowering both allowed — fairness needs only that
    ///      each level's exponent is fixed before its first ticket materializes); a
    ///      non-zero shift must leave the target level's projected entries at or above
    ///      SNAP_FLOOR_ENTRIES, so snapping is undeclarable below runaway scale; a pending
    ///      declaration locks once its 3-level window opens and clears when its level commits.
    /// @custom:reverts OnlyVault If caller is not the vault owner.
    /// @custom:reverts ThanosBounds If any declaration bound is violated.
    function setThanosLevel(uint24 targetLevel, uint8 shift) external {
        if (address(this) != ContractAddresses.GAME) revert E();
        if (!IVaultOwnerCheck(ContractAddresses.VAULT).isVaultOwner(msg.sender)) revert OnlyVault();
        uint24 lvl = level;
        if (
            targetLevel < lvl + 3 ||
            shift > SNAP_SHIFT_MAX ||
            // A pending declaration whose materialization window has opened is
            // immutable until its level commits and folds it into snapShift.
            (snapLevel != 0 && lvl + 3 > snapLevel)
        ) revert ThanosBounds();
        if (shift != 0) {
            // Projected entries for the target at the PREVIOUS level's final pool
            // target — settled history whose _endPhase (including the x00
            // futurePool*0.4 rewrite) has already run, so the floor's basis can
            // never decrease after the declaration. _levelPrizePool(level) would
            // be live: an x00's value shrinks to 40% of futurePool at its phase end,
            // letting a jackpot-phase declaration overstate the floor.
            uint256 projected = (_levelPrizePool(lvl == 0 ? 0 : lvl - 1) << 2) /
                PriceLookupLib.priceForLevel(targetLevel);
            if ((projected >> shift) < SNAP_FLOOR_ENTRIES) revert ThanosBounds();
        }
        snapLevel = targetLevel;
        snapPendingShift = shift;
        emit ThanosLevelSet(targetLevel, shift);
    }

    uint8 private constant STAGE_GAMEOVER = 0;
    uint8 private constant STAGE_TICKETS_WORKING = 5;

    /// @notice stETH token contract for liquid staking rewards
    IStETH private constant steth = IStETH(ContractAddresses.STETH_TOKEN);

    /// @notice GNRUS contract for gameover cleanup
    IGNRUSGameOver private constant charityGameOver =
        IGNRUSGameOver(ContractAddresses.GNRUS);

    /// @notice FLIP coin contract for the gameover worthless-token tombstone flood
    IFlipTombstone private constant flip =
        IFlipTombstone(ContractAddresses.COIN);

    /// @notice Refund cap per deity pass on a deterministic (VRF-dead) ending at levels 0-9
    uint256 private constant DEITY_PASS_EARLY_GAMEOVER_REFUND =
        20 ether;

    /// @dev VRF request parameters (mirror the advance module's daily/mid-day lanes).
    ///      The callback gas limit is the value wired at deployment; rotation may replace it.
    uint32 private constant VRF_CALLBACK_GAS_LIMIT = 150_000;
    uint16 private constant VRF_REQUEST_CONFIRMATIONS = 6;
    uint16 private constant VRF_MIDDAY_CONFIRMATIONS = 4;

    /// @notice Emitted when the VRF coordinator is wired or rotated.
    event VrfCoordinatorUpdated(
        address indexed previous,
        address indexed current
    );

    /// @dev Deity-pass refunds of the deterministic ending below level 10, as one aggregate.
    ///      `totalRefunded` bounds the refund credits exactly, without a separate refund event
    ///      per holder.
    event DeityPassRefundsSettled(uint256 totalRefunded);

    /// @notice The Vault's Degenesis budget and sDGNRS's whole AFKing balance left claimablePool
    ///         for the final prizes.
    event DegenesisFundsReleased(uint256 vaultBudget, uint256 sdgnrsAfking);

    /// @notice The deterministic (VRF-dead) ending fixed its payout: `pot` is shared by every
    ///         ticket of `level`. Uncreated entries (queued or in an undrained foil pack, whose
    ///         traits were never rolled) take pot * weight / total each, weight in QTY_SCALE
    ///         units. Created tickets share pot * created * QTY_SCALE / total, split equally
    ///         across the `traits` non-empty trait buckets and equally within each.
    event DeadVrfPayoutFixed(
        uint24 indexed level,
        uint256 pot,
        uint256 created,
        uint256 uncreated,
        uint256 traits
    );

    /// @notice A deterministic-ending claim credited `amount` to `player`'s claimable winnings.
    event DeadVrfClaimed(uint32 indexed player, uint256 amount);

    error RngNotReady();

    // Memory-only accounting shared by terminal checkpoints; no persistent progress marker.
    struct TerminalWork {
        bool progressed;
        bytes refusal;
    }

    /// @dev claimDeadVrf reference kinds, in the top byte of each reference.
    uint256 private constant DEAD_REF_CREATED = 0;
    uint256 private constant DEAD_REF_QUEUED = 1;

    /// @dev Handles the game-over trigger and post-game sweep. Returns (shouldReturn, stage, unlock,
    ///      progressed); unlock is true only after normal payout. shouldReturn is false only when
    ///      no ending applies, which the Advance caller has already excluded.
    ///      Stages used:
    ///         STAGE_GAMEOVER -- a step of the ending, the payout, or the final sweep
    ///         STAGE_TICKETS_WORKING -- a drain or tally batch; the caller retries
    ///
    ///      Two endings:
    ///      - Deterministic, for a hard stall: a request unanswered for _VRF_DEAD_TIMEOUT
    ///        (_vrfDead) or no day completed for _VRF_DEAD_TIMEOUT (_vrfDeadmanFired). A hard stall
    ///        always ends here, even if VRF would answer. Latched on first entry and never undone.
    ///        No entropy at all: _tallyDeadVrf counts the terminal level's tickets over as many
    ///        calls as it needs, then the game-over drain fixes the pot they share (claimDeadVrf).
    ///      - Normal, for the purchase deadline only. The terminal word
    ///        is one this path requests itself after liveness froze purchases, and every
    ///        cohort at the terminal level draws on it. There is no retry here. No daily
    ///        session completes after terminal entry, so the dead ending takes over once
    ///        _VRF_DEAD_TIMEOUT has passed since the last completed daily session, which is
    ///        never later than the terminal request's own timeout.
    function runGameOverAdvance(uint24 day, uint24 lvl, uint256 allowance) external returns (bool, uint8, bool, bool) {
        return _runGameOverAdvance(day, lvl, allowance);
    }

    function _runGameOverAdvance(uint24 day, uint24 lvl, uint256 allowance)
        private returns (bool shouldReturn, uint8 stage, bool unlock, bool progressed)
    {
        MineFlipGas.Meter memory meter = MineFlipGas.start(allowance);
        TerminalWork memory work;
        (shouldReturn, stage, unlock) = _handleGameOverAdvance(day, lvl, meter, work);
        progressed = work.progressed;
        MineFlipGas.finish(meter);
        if (!progressed && work.refusal.length != 0) {
            bytes memory reason = work.refusal;
            assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
        }
    }

    function _handleGameOverAdvance(uint24 day, uint24 lvl, MineFlipGas.Meter memory meter, TerminalWork memory work)
        private returns (bool shouldReturn, uint8 stage, bool unlock)
    {
        if (gameOver) {
            if (_goRead(GO_JACKPOT_PAID_SHIFT, GO_JACKPOT_PAID_MASK) == 0) {
                bool done = _handleGameOverDrain(day, meter, work);
                return (true, STAGE_GAMEOVER, done);
            }
            if (MineFlipGas.canRun(meter, GasBounds.TERMINAL_FINAL_SWEEP, GasBounds.TERMINAL_SWEEP_TAIL)) {
                uint256 swept = _goRead(GO_SWEPT_SHIFT, GO_SWEPT_MASK);
                _handleFinalSweep(meter);
                work.progressed = swept != _goRead(GO_SWEPT_SHIFT, GO_SWEPT_MASK);
            }
            return (true, STAGE_GAMEOVER, false);
        }

        EndingReason reason = _endingReason();
        if (reason == EndingReason.None) return (false, 0, false);
        bool dead = reason == EndingReason.HardStall;

        // Record which bucket the ending pays from before anything below can take the RNG
        // lock: the unlatched _gameOverTicketLevel reads the lock as "the last-purchase request
        // already promoted level", so the bucket would move between transactions.
        uint24 drainLevel = _gameOverTicketLevel(lvl);
        if (_lrRead(LR_GO_LVL_SHIFT, LR_GO_LVL_MASK) == 0) {
            _lrWrite(LR_GO_LVL_SHIFT, LR_GO_LVL_MASK, drainLevel == lvl ? 1 : 2);
            _setRngTerminal();
            rngRequestDay = 0;
            // Completed award groups already balanced their source and liabilities.
            // Retire only the unpaid normal-day continuation; its remaining funds
            // join the terminal pot. No paid award is repeated or clawed back. BAF awards
            // reserved their ETH in claimablePool at consolidation: the uncredited part
            // leaves the reservation and joins the distributable total.
            if (jackpotWork.kind == 7) claimablePool -= jackpotWork.paid;
            _retireJackpotWork();
            dailyTicketBudgetsPacked = DAILY_TICKET_BUDGET_RETAINED;
            dailyJackpotCoinTicketsPending = false;
            work.progressed = true;
            MineFlipGas.markProgress(meter);
            // Decided with VRF alive: every outstanding loan settles, repaying at the current
            // repayment price or seized, before the terminal request (the Advance module's
            // terminal loan stage runs next). A VRF already dead leaves loans as they stand.
            // Later VRF failure never revisits this.
            if (!dead) {
                _goWrite(GO_LOAN_STEP_SHIFT, GO_LOAN_STEP_MASK, 1);
                return (true, STAGE_GAMEOVER, false);
            }
        }

        // Every box order still unopened becomes tickets of the terminal level. This runs before the
        // terminal swap and request, and before the deterministic ending's tally, so both endings
        // count them with every other ticket. The pass that empties the queue returns too: the steps
        // below aren't in its tail.
        if (boxCursor < boxReadCount || _lrRead(LR_BOX_COUNT_SHIFT, LR_COUNT_MASK) != 0) {
            _boxesToTickets(drainLevel, meter, work);
            return (true, STAGE_TICKETS_WORKING, false);
        }

        // --- Deterministic ending ---
        if (dead) {
            if (_lrRead(LR_GO_DEAD_SHIFT, LR_GO_DEAD_MASK) == 0) {
                _latchDeadEnding();
                work.progressed = true;
                MineFlipGas.markProgress(meter);
            }
            // These are the persisted tally frontiers, including empty-cohort stage advances.
            bytes32 beforeTally = _deadTallyCheckpoint();
            bool tallied = _tallyDeadVrf(drainLevel, meter);
            work.progressed = work.progressed || beforeTally != _deadTallyCheckpoint();
            if (!tallied) return (true, STAGE_TICKETS_WORKING, false);
            _handleGameOverDrain(day, meter, work);
            return (true, STAGE_GAMEOVER, false);
        }

        // --- Normal ending ---
        // The terminal word is always this path's own request, sent after liveness froze entry;
        // LR_GO_SWAP latches when it goes out. A daily request from before that (the purchase deadline
        // cutting off a day stuck in processing, or a backlog) never supplies it: its word, once
        // delivered, only finalizes the lootbox index its request reserved, so the cohort that
        // request committed still drains on a word requested after it; then the request is
        // dropped together with the day it was processing, whose jackpot never pays (its funds
        // stay in the terminal pot). Until delivered it is waited out like any request in flight.
        if (_rngRequestActive() && _lrRead(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK) == 0) {
            uint256 preFreeze = _currentRngWord();
            if (preFreeze == 0) {
                if (!work.progressed) revert RngNotReady();
                return (true, STAGE_GAMEOVER, false);
            }
            _finalizeLootboxRng(preFreeze);
            if (rngLockedFlag) _clearAppliedNudges();
            _clearRngRequest();
            rngLockedFlag = false;
            work.progressed = true;
            MineFlipGas.markProgress(meter);
            return (true, STAGE_GAMEOVER, false);
        }

        // Terminal scope: the payout samples only lvlTraitEntry[(drainLevel) & 1], so every probe here
        // is drainLevel-only; every other windowed cohort is dead value and is never touched.
        if (!_terminalWordApplied()) {
            if (!_rngRequestActive() || rngWordCurrent == RNG_WORD_WAITING) {
                // No terminal word yet. Wait out this path's own terminal request in flight; any
                // earlier request was waited out above.
                if (_rngRequestActive()) {
                    if (!work.progressed) revert RngNotReady();
                    return (true, STAGE_GAMEOVER, false);
                }
                if (_ticketQueueLength(_tqReadKey(drainLevel)) != 0 || _foilDrainPending()) {
                    // Before the ending's own swap, the read side is a cohort an earlier request
                    // committed (a mid-day swap, or a dropped pre-freeze daily request) and its
                    // word has landed: drain it on that word first, so the write cohort can be
                    // swapped in behind it before the terminal request. After the swap the read
                    // side is the ending's own cohort, and it drains only on the terminal word:
                    // the last delivered word predates it.
                    if (
                        _lrRead(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK) == 0
                            && _lootboxWord(_rngReadBuffer()) != 0
                            && _terminalDrainBatch(drainLevel, meter, work)
                    ) return (true, STAGE_TICKETS_WORKING, false);
                }
                if (!MineFlipGas.canRun(meter, GasBounds.RNG_TERMINAL_REQUEST + 100_000, GasBounds.TERMINAL_TAIL)) {
                    return (true, STAGE_GAMEOVER, false);
                }
                if (
                    (_ticketQueueLength(_tqWriteKey(drainLevel)) != 0 || foilWriteCount != 0)
                        && _lrRead(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK) == 0
                ) {
                    // ONE terminal swap, ever, and always before the terminal request: every
                    // entry at drainLevel then predates the terminal word. Without the bound a
                    // queue created after the word went public could still be drawn.
                    _swapTicketSlot();
                    _swapFoilSlot();
                }
                // The swap window closes as the terminal request goes out (sent below, or
                // retried by later calls if the coordinator refuses it).
                if (_lrRead(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK) == 0) {
                    _lrWrite(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK, 1);
                    work.progressed = true;
                    MineFlipGas.markProgress(meter);
                }
            }
            // Request the terminal word, or apply it once it has landed. Either way this
            // transaction ends here, so applying the one terminal cohort never shares
            // a transaction with a drain batch.
            _applyTerminalRng(meter, work);
            return (true, STAGE_GAMEOVER, false);
        }

        // Terminal word recorded: drain the committed cohort and the foil tail on it, one batch
        // per transaction. A finishing batch still returns, so the payout runs in its own.
        if (
            (_ticketQueueLength(_tqReadKey(drainLevel)) != 0 || _foilDrainPending())
                && _terminalDrainBatch(drainLevel, meter, work)
        ) {
            return (true, STAGE_TICKETS_WORKING, false);
        }

        bool payoutDone = _handleGameOverDrain(day, meter, work);
        return (true, STAGE_GAMEOVER, payoutDone);
    }


    /// @dev Request the ending's entropy without consulting any read consumer. The first attempt
    ///      arms the request day and time and asks in the same call, so the request's own 30-day
    ///      clock (_vrfDead) starts when VRF is first asked; a coordinator refusal leaves them
    ///      armed and records the refusal. The no-completed-day clock (_vrfDeadmanFired) started
    ///      at the last completed daily session and expires no later.
    function _requestTerminalRng(MineFlipGas.Meter memory meter, TerminalWork memory work) private {
        if (!MineFlipGas.canRun(meter, GasBounds.RNG_TERMINAL_REQUEST, GasBounds.TERMINAL_TAIL)) return;
        if (rngRequestDay == 0) {
            rngRequestDay = dailyIdx + 1;
            rngRequestTime = uint48(block.timestamp);
            _rearmRngRetry();
            _setRngSessionPublished(false);
            rngWordCurrent = RNG_WORD_WAITING;
            work.progressed = true;
        }
        // Arming and asking are one indivisible unit; a refusal still commits
        // the timeout origin, while acceptance commits the request below.
        (bool ok, uint256 id) = _boundedVrfRequest(VRF_REQUEST_CONFIRMATIONS, meter);
        if (!ok) {
            if (work.progressed) MineFlipGas.markProgress(meter);
            work.refusal = abi.encodeWithSelector(ExternalRequestRefused.selector);
            return;
        }
        _swapRngBuffers();
        _setRngRequest(id);
        rngWordCurrent = RNG_WORD_WAITING;
        // Acceptance retains the separately committed timeout origin.
        rngLockedFlag = true;
        _setDecDayOneActive(false);
        if (jackpotPhaseFlag && _isFinalJackpotDay(jackpotCounter, jackpotFlags)) _setTicketRedemptionOpen(false);
        work.progressed = true;
        MineFlipGas.markProgress(meter);
    }

    /// @dev Queue each unopened box order as entries of `lvl` worth its price at the level's ticket
    ///      price: no boost, score or last-day bonus, those are for boxes. The read buffer goes from
    ///      its cursor on, then the write buffer from its last entry down; the cursor and the write
    ///      count keep the place between calls. The ticket write side is free of any requested word
    ///      here: the terminal swap comes after the last entry.
    function _boxesToTickets(uint24 lvl, MineFlipGas.Meter memory meter, TerminalWork memory work) private {
        uint256 price = PriceLookupLib.priceForLevel(lvl);
        uint48 buffer = _boxWriteBuffer();
        uint256 cursor = boxCursor;
        uint256 sealed_ = boxReadCount;
        uint256 open = _lrRead(LR_BOX_COUNT_SHIFT, LR_COUNT_MASK);
        while (cursor < sealed_ || open != 0) {
            if (!MineFlipGas.canRun(meter, GasBounds.BOX_TO_TICKETS, GasBounds.BOX_TO_TICKETS_TAIL)) break;
            // At most 50 boxes of 2,000 ETH at 0.01 ETH a ticket: 4.0e9 units, below 2^32.
            unchecked {
                uint256 entry = cursor < sealed_
                    ? _boxEntryAt(buffer ^ 1, cursor++)
                    : _boxEntryAt(buffer, --open);
                uint256 paid = ((entry >> LB_UNITS_SHIFT) & LB_UNITS_MASK) * LB_VALUE_UNIT * _boxEntryCount(entry);
                _queuePurchaseEntries(uint32(entry), lvl, uint32(paid * (4 * QTY_SCALE) / price));
            }
            work.progressed = true;
            MineFlipGas.markProgress(meter);
        }
        boxCursor = uint48(cursor);
        _lrWrite(LR_BOX_COUNT_SHIFT, LR_COUNT_MASK, open);
    }

    /// @dev Latch the deterministic ending. Revokes callback authority and discards late
    ///      entropy, retaining metadata; the dead latch and unpublished session keep the
    ///      terminal fallback reachable.
    function _latchDeadEnding() private {
        _goWrite(GO_LOAN_STEP_SHIFT, GO_LOAN_STEP_MASK, 0);
        _lrWrite(LR_GO_DEAD_SHIFT, LR_GO_DEAD_MASK, 1);
        _clearRngRequest();
        _setRngSessionPublished(false);
        rngWordCurrent = RNG_WORD_WAITING;
    }

    function _terminalWordApplied() private view returns (bool) {
        return rngRequestDay != 0 && _rngRequestActive() && _rngSessionPublished()
            && _lrRead(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK) != 0;
    }

    /// @dev The ending's own request has its word, applied or not: nothing needs VRF any more. A
    ///      swap latched without an accepted request still holds an older word, so both are checked.
    function _terminalWordDelivered() private view returns (bool) {
        return _rngRequestActive() && _currentRngWord() != 0
            && _lrRead(LR_GO_SWAP_SHIFT, LR_GO_SWAP_MASK) != 0;
    }

    function _applyTerminalRng(MineFlipGas.Meter memory meter, TerminalWork memory work) private {
        uint256 currentWord = _currentRngWord();
        if (_rngRequestActive() && currentWord != 0) {
            if (!MineFlipGas.canRun(meter, GasBounds.DAILY_APPLY, GasBounds.TERMINAL_TAIL)) return;
            _applyDailyRng(rngRequestDay, currentWord);
            // A settling sDGNRS redemption batch whose live settlement never started resolves at
            // a flat 100: every ending pays it at 100, never from a word.
            dgnrs.resolveTerminalRedemptions();
            _finalizeLootboxRng(currentWord);
            work.progressed = true;
            MineFlipGas.markProgress(meter);
            return;
        }
        if (!_rngRequestActive()) _requestTerminalRng(meter, work);
    }

    /// @dev One terminal drain batch: TICKET_SLOT_BIT on the anchor asks the worker for its
    ///      single-key terminal mode, draining exactly drainLevel's read side plus the foil
    ///      tail — every queued ticket at any other level is worthless at game over.
    ///      FUND-RELEASE FALLBACK: a worker revert that carries any error other than a gas
    ///      failure (an unforeseen error in ticket processing) is swallowed and reported as no
    ///      batch, so the ending moves on: undrained tickets forfeit trait-bucket eligibility, but
    ///      terminal fund release is never blocked.
    ///      A gas failure (empty return data, InsufficientExecutionGas, WorkGasBound, or
    ///      EmptyRevert from a nested module call) is re-raised instead, before the ending's swap
    ///      and after it. A batch is gas-bounded well under the per-transaction cap, so that is a caller
    ///      withholding gas. Before the swap, swallowing it would close the one swap window with
    ///      the write cohort left out. After it, the payout the call falls through to is cheap
    ///      when no winning bucket is populated yet — a starved call could afford it and forfeit
    ///      the whole undrained cohort.
    /// @return ran True if a batch ran, finished or not.
    function _terminalDrainBatch(uint24 drainLevel, MineFlipGas.Meter memory meter, TerminalWork memory work) private returns (bool ran) {
        uint256 allowance = MineFlipGas.child(meter, 100_000);
        (bool ok, bytes memory data) = ContractAddresses.GAME_TICKET_MODULE.delegatecall(
            abi.encodeWithSelector(IDegenerusGameTicketModule.runTicketWork_g1150.selector,
                drainLevel | TICKET_SLOT_BIT, allowance)
        );
        if (!ok) {
            MineFlipGas.rethrowGasFailure(data);
            return false;
        }
        // A successful no-progress checkpoint still owns this transaction: low
        // supplied gas must not turn unprocessed entries into forfeited entries.
        MineFlipGas.Result memory result = abi.decode(data, (MineFlipGas.Result));
        work.progressed = work.progressed || result.progressed;
        if (result.progressed) MineFlipGas.markProgress(meter);
        return true;
    }

    /// @dev Process game over by distributing remaining funds. Runs when the game-over trigger
    ///      fires: the purchase deadline (next prize pool, with the pending credit of a frozen pool,
    ///      still at or below its target 30 game days into the level's purchase window), or a hard stall (no day completed, or a VRF request unanswered, for
    ///      30 days). Sets terminal gameOver flag.
    ///
    ///      Distribution logic:
    ///      - Deterministic ending at levels 0-9 only: refund of the price paid (capped at 20 ETH) per
    ///        deity pass, FIFO by purchase order, budget-capped to available funds minus claimablePool.
    ///        A normal ending refunds nothing; its distributable balance goes to the terminal tickets
    ///      - Normal ending: everything to the terminal level's ticket cohort by the terminal jackpot
    ///      - Deterministic (VRF-dead) ending: no draw; the remainder is
    ///        fixed as the pot every terminal-level ticket claims from (claimDeadVrf)
    ///      - Any uncredited remainder later swept by _handleFinalSweep three-way to vault / sDGNRS / GNRUS
    ///
    ///      The normal ending needs the terminal word. With distributable funds and no word it
    ///      latches the deterministic ending instead, which reads no word.
    function _handleGameOverDrain(uint24 day, MineFlipGas.Meter memory meter, TerminalWork memory work) private returns (bool done) {
        if (_goRead(GO_JACKPOT_PAID_SHIFT, GO_JACKPOT_PAID_MASK) != 0) return true;
        if (gameOver) return _resumeTerminalPayout(meter, work);
        // At most 32 deity refunds, terminal burns and accounting, with no draw
        // admitted until the remaining allowance is measured after this setup.
        if (!MineFlipGas.canRun(meter, GasBounds.TERMINAL_SETUP + GasBounds.DEGENESIS_TERMINAL_GAS, GasBounds.TERMINAL_TAIL)) {
            return false;
        }
        work.progressed = true;
        // Keep the first-unit allowance through the mandatory balance read and
        // accounting; only the later resumable prize draw is optional.

        // Every unsplit Degenesis cohort splits first, so none of its volume stays reserved. The
        // split is idempotent, and once the seventh cohort closes every cohort is split.
        if (degenesisClosed < DEGENESIS_DAYS) {
            _endgameSplitDegenesis();
        }

        bool dead = _lrRead(LR_GO_DEAD_SHIFT, LR_GO_DEAD_MASK) != 0;
        uint24 lvl = level;

        uint256 totalFunds = address(this).balance + _boundedStethBalance(meter, GasBounds.TERMINAL_SETUP);

        // Compute available funds FIRST (before any side effects)
        // Deity pass refunds have not happened yet, so claimablePool is pre-refund.
        // The Game-held redemption reserve is already in claimablePool.
        uint256 reserved = uint256(claimablePool);
        uint256 preRefundAvailable = totalFunds > reserved ? totalFunds - reserved : 0;

        // The normal ending draws on the terminal word. Without one, distributable funds take
        // the deterministic ending: the next terminal call tallies the cohort and fixes the
        // pot, so fund release never waits on a word that is not there. Nothing is paid here.
        // Funds released below count as distributable even when nothing else is.
        if ((preRefundAvailable != 0 || degenesisVaultBudget != 0 || _afkingOf(SDGNRS_WALLET_ID) != 0)
            && !dead && _lootboxWord(_rngReadBuffer()) == 0) {
            _latchDeadEnding();
            return false;
        }

        // === All side effects below this line (word confirmed, dead, or no funds to distribute) ===

        // The deterministic ending resolves a settling sDGNRS redemption batch at a flat 100, as
        // every ending does. Accounting inside sDGNRS only: it moves nothing out of the game's
        // balance. The open batch is not closed; its claims unwind at the game-over price.
        if (dead) dgnrs.resolveTerminalRedemptions();

        // Deity pass refunds (deterministic ending, levels 0-9 only): refund each owner what they
        // paid, capped at the flat DEITY_PASS_EARLY_GAMEOVER_REFUND so a boon-discounted deity
        // (paid < 20 ETH) never refunds more than it paid, then clamped to the remaining
        // distributable budget (FIFO). A normal ending skips this block.
        if (dead && lvl < 10) {
            uint256 ownerCount = _deityCount();
            uint256 budget = preRefundAvailable;
            uint256 totalRefunded;
            for (uint256 i; i < ownerCount; ) {
                uint32 owner = _deityIdAt(i);
                uint256 refund = deityPassPricePaid[owner];
                if (refund != 0) {
                    if (refund > DEITY_PASS_EARLY_GAMEOVER_REFUND) {
                        refund = DEITY_PASS_EARLY_GAMEOVER_REFUND;
                    }
                    if (refund > budget) {
                        refund = budget;
                    }
                    if (refund != 0) {
                        _creditClaimableLogged(owner, refund);
                        unchecked {
                            totalRefunded += refund;
                            budget -= refund;
                        }
                    }
                    if (budget == 0) break;
                }
                unchecked {
                    ++i;
                }
            }
            if (totalRefunded != 0) {
                claimablePool += uint128(totalRefunded); // Safe: totalRefunded bounded by preRefundAvailable which fits uint128
                // The per-owner credits above carry no domain event; one aggregate event
                // carries the refund total.
                emit DeityPassRefundsSettled(totalRefunded);
            }
        }

        // After the refund budget is fixed and before the prize budget is: the Vault's Degenesis
        // budget and all sDGNRS AFKing funding leave claimablePool for the final prizes. The
        // gameOver latch below makes this exactly once.
        uint256 degVault = degenesisVaultBudget;
        uint256 sdgnrsPacked = balancesPacked[SDGNRS_WALLET_ID];
        uint256 degSdgnrs = sdgnrsPacked >> 128;
        if (degVault + degSdgnrs != 0) {
            degenesisVaultBudget = 0;
            balancesPacked[SDGNRS_WALLET_ID] = uint128(sdgnrsPacked);
            claimablePool -= uint128(degVault + degSdgnrs);
            emit DegenesisFundsReleased(degVault, degSdgnrs);
        }

        // Latch terminal state
        gameOver = true;

        // Burn unallocated tokens and the DGNRS that never vested
        charityGameOver.burnAtGameOver();
        dgnrs.burnAtGameOver();
        // Unresolved Degenesis orders are forfeited with the burned inventory.
        degenesisActive = 0;
        // Flood FLIP's VAULT mint allowance as a one-shot worthless-token tombstone
        flip.tombstoneAtGameOver();

        // next|future share one slot: zero both in a single SSTORE. currentPrizePool shares slot 1
        // with claimablePool and is cleared through its own setter.
        _setPrizePools(0, 0);
        _setCurrentPrizePool(0);
        yieldAccumulator = 0;
        // Terminal state also clears the freeze: with the live pools drained, _unlockRng's
        // _unfreezePool must not resurrect the pending pool back into them, and no
        // post-gameOver box/Degenerette resolution may draw ETH from a phantom pending pool.
        prizePoolPendingPacked = 0;
        prizePoolFrozen = false;
        // All three pools are drained to zero at game over. Emit the terminal snapshot here —
        // before the available==0 early return below — so every game-over path logs it once. The
        // daily snapshot in _unlockRng skips game-over (gameOver is set above) to avoid a duplicate.
        emit PrizePoolDailySnapshot(
            0,
            0,
            0,
            claimablePool,
            totalFunds, // unchanged since read above: the burns and tombstone move no ETH or stETH
            0, // yieldAccumulator was just zeroed above
            day
        );

        // Recalculate available after refunds (claimablePool may have grown).
        // claimablePool includes the Game-held redemption reserve exactly once.
        uint256 postRefundReserved = uint256(claimablePool);
        uint256 available = totalFunds > postRefundReserved ? totalFunds - postRefundReserved : 0;
        MineFlipGas.markProgress(meter);

        if (available == 0) { _finishTerminalPayout(); return true; }

        emit GameOverDrained(lvl, available, claimablePool);

        uint256 remaining = available;

        // The terminal ticket level, latched (LR_GO_LVL) on the ending's first entry.
        uint24 terminalLevel = _gameOverTicketLevel(lvl);

        // Deterministic ending: no draw. Fix the pot and the total weight
        // it divides by (tallied by _tallyDeadVrf before this ran); every terminal-level ticket
        // then claims its share through claimDeadVrf until the final sweep.
        if (dead) {
            uint256 created = deadCreated;
            uint256 uncreated = deadUncreated;
            deadPot = uint96(remaining);
            deadTotal = uint80(created * QTY_SCALE + uncreated);
            deadUncreatedLeft = uint80(uncreated);
            emit DeadVrfPayoutFixed(terminalLevel, remaining, created, uncreated, deadTraitCount);
            _finishTerminalPayout();
            return true;
        }
        // All remaining funds go to the terminal ticket cohort, paid from the same latched level
        // the terminal drain materialized. This ending starts only in the purchase phase outside
        // the last-purchase day, so that level is `lvl + 1`. Any leftover from empty trait buckets
        // stays in the contract until _handleFinalSweep (30 days later) folds it into the
        // three-way split to vault / sDGNRS / GNRUS.
        // Pin the pot before returning even if this call has too little allowance
        // left to roll a first quadrant. 255 denotes priced but not yet initialized.
        _startJackpotWork(uint128(remaining), 0, terminalLevel, 3, 255, false, false);
        return _resumeTerminalPayout(meter, work);
    }

    function _endgameSplitDegenesis() internal virtual {
        (bool ok, bytes memory data) = ContractAddresses.GAME_DEGENESIS_MODULE.delegatecall(
            abi.encodeWithSelector(IDegenerusGameDegenesisModule.splitDegenesis.selector)
        );
        if (!ok) {
            assembly ("memory-safe") { revert(add(data, 32), mload(data)) }
        }
    }

    function _resumeTerminalPayout(MineFlipGas.Meter memory meter, TerminalWork memory work) private returns (bool done) {
        uint256 allowance = MineFlipGas.child(meter, 100_000);
        (MineFlipGas.Result memory result,) = IDegenerusGame(address(this)).runTerminalJackpotWork(
            jackpotWork.budget, jackpotWork.lvl, _lootboxWord(_rngReadBuffer()), allowance
        );
        work.progressed = work.progressed || result.progressed;
        if (result.progressed) MineFlipGas.markProgress(meter);
        if (result.done) { _finishTerminalPayout(); work.progressed = true; MineFlipGas.markProgress(meter); }
        return result.done;
    }

    function _finishTerminalPayout() private {
        _goWrite(GO_JACKPOT_PAID_SHIFT, GO_JACKPOT_PAID_MASK, 1);
        _goWrite(GO_TIME_SHIFT, GO_TIME_MASK, uint48(block.timestamp));
    }

    /// @notice Final sweep of all remaining funds 30 days after the terminal payout completes.
    /// @dev Pays each sink (vault, sDGNRS, GNRUS) its whole game-side balance still
    ///      owed to it — claimable plus prepaid afking — then splits the remainder ~1/3
    ///      each (GNRUS absorbs the rounding wei). All other unclaimed player balances
    ///      are forfeited.
    ///      After GO_SWEPT=1, claimClaimable() reverts, so this is the last
    ///      chance for the three sinks to receive what they earned in-game.
    ///      Also shuts down the VRF subscription and sweeps native ETH to vault.
    /// @custom:reverts TransferFailed When ETH or stETH transfer fails
    function _handleFinalSweep(MineFlipGas.Meter memory meter) private {
        uint256 goTime = _goRead(GO_TIME_SHIFT, GO_TIME_MASK);
        if (goTime == 0) return; // payout not finished
        if (block.timestamp < goTime + 30 days) return; // Too early
        if (_goRead(GO_SWEPT_SHIFT, GO_SWEPT_MASK) != 0) return; // Already swept

        _goWrite(GO_SWEPT_SHIFT, GO_SWEPT_MASK, 1);

        _releaseRedemptionReserve();
        uint256 owedV  = _takeSinkBalance(VAULT_WALLET_ID);
        uint256 owedSD = _takeSinkBalance(SDGNRS_WALLET_ID);
        uint256 owedG  = _takeSinkBalance(GNRUS_WALLET_ID);
        claimablePool = 0;

        uint256 ethBal = address(this).balance;
        // The sweep is one-shot: a read that starts short of gas must revert, never read as zero.
        BoundedCall.admitFirst(meter, BoundedCall.STETH_READ_MIN_GAS, GasBounds.TERMINAL_SWEEP_AFTER_READ);
        uint256 stBal = _boundedStethBalance(meter, GasBounds.TERMINAL_SWEEP_AFTER_READ);
        uint256 totalFunds = ethBal + stBal;

        emit FinalSwept(totalFunds);

        if (totalFunds == 0) { charityGameOver.onFinalSweep(); _shutdownVrf(meter); return; }

        // Protocol balances are fully backed apart from the three unbacked 1-wei sentinels, so
        // totalFunds >= owedV + owedSD + owedG - 3. A game holding exactly its obligations, or an
        // stETH loss (a negative rebase) larger than the unclaimed cushion, takes the pro-rata
        // branch; the sweep must still complete, and the three legs still sum to exactly totalFunds.
        uint256 owed = owedV + owedSD + owedG;
        uint256 remainder;
        if (totalFunds >= owed) {
            remainder = totalFunds - owed;
        } else {
            owedV = (owedV * totalFunds) / owed;
            owedSD = (owedSD * totalFunds) / owed;
            owedG = totalFunds - owedV - owedSD;
        }
        uint256 thirdShare = remainder / 3;
        uint256 gnrusExtra = remainder - thirdShare - thirdShare;

        stBal = _sendStethFirst(ContractAddresses.VAULT,  owedV  + thirdShare, stBal);
        stBal = _sendStethFirst(ContractAddresses.SDGNRS, owedSD + thirdShare, stBal);
        _sendStethFirst(ContractAddresses.GNRUS,          owedG  + gnrusExtra, stBal);
        // After every sink is paid: stamp GNRUS's recovery gates and let it cash out its sDGNRS.
        charityGameOver.onFinalSweep();
        _shutdownVrf(meter);
    }

    function _shutdownVrf(MineFlipGas.Meter memory meter) private {
        // Admin needs the cancellation minimum plus its shutdown tail.
        // A failed trusted frame must roll back GO_SWEPT and all asset transfers:
        // otherwise the live subscription cannot be recovered by retrySubCancel.
        (bool ok,) = BoundedCall.callRemaining(meter, ContractAddresses.ADMIN, 1_000_000, 250_000,
            abi.encodeWithSelector(IDegenerusAdminShutdown.shutdownVrf.selector, MineFlipGas.child(meter, 250_000)), 0);
        if (!ok) revert MineFlipGas.InsufficientExecutionGas();
    }

    /// @dev Zero a sink's packed balance — claimable (low half) and prepaid afking (high half),
    ///      both inside claimablePool apart from the claimable's unbacked 1-wei sentinel — and
    ///      return the total the final sweep owes it.
    function _takeSinkBalance(uint32 sink) private returns (uint256 owed) {
        uint256 claimable = _claimableOf(sink);
        uint256 afking = _afkingOf(sink);
        _debitClaimableAndAfking(sink, claimable, afking);
        if (claimable != 0) emit ClaimableSpent(sink, claimable, 0, MintPaymentKind.Internal, claimable);
        if (afking != 0) emit AfkingSpent(sink, afking);
        owed = claimable + afking;
    }

    /*+========================================================================================+
      |                    DETERMINISTIC (VRF-DEAD) ENDING                                     |
      +========================================================================================+
      |  A hard stall (30 days with no day completed, or a request unanswered) ends the game   |
      |  with no entropy at all.                                                               |
      |  Every ticket of the terminal level shares the pot: an uncreated one (queued, or in an |
      |  undrained foil pack, its traits never rolled) takes the average; the created ones     |
      |  share the rest equally per non-empty trait bucket, then equally within each bucket.   |
      +========================================================================================+*/

    function _deadTallyCheckpoint() private view returns (bytes32) {
        return keccak256(abi.encode(deadTallyStage, deadTallyPos, deadTallyFoilDay, deadTallyFoilIdx));
    }

    /// @dev Count the terminal level's tickets for the deterministic ending, from
    ///      _handleGameOverAdvance once the dead ending latched.
    ///      No ticket or foil drain runs once it is latched and every entry point that could
    ///      add a ticket is closed by the liveness trigger, so what is counted here stays
    ///      put. Actual-gas checkpoints retain exact record cursors and totals.
    ///      Three stages:
    ///        0 — uncreated queued entries: the terminal read, write and future queues, snap-adjusted as the ticket drain would have applied it, in QTY_SCALE
    ///            units (a fractional remainder counts as its fraction of an entry);
    ///        1 — foil packs of `lvl` not yet filed (at or past their cohort's cursor and not
    ///            marked ready), FOIL_PACK_ENTRIES entries each;
    ///        2 — created tickets: every trait bucket's occurrence count, and how many of the
    ///            256 buckets are non-empty.
    /// @param lvl The latched terminal ticket level.
    /// @return finished True once all three stages are done.
    function _tallyDeadVrf(uint24 lvl, MineFlipGas.Meter memory meter) private returns (bool finished) {
        uint256 stage = deadTallyStage;
        if (stage == 3) return true;
        uint256 uncreated = deadUncreated;
        uint24 dd = deadTallyFoilDay;
        uint256 idx = deadTallyFoilIdx;

        if (stage == 0) {
            uint256 pos = deadTallyPos;
            uint8 shift = _snapShiftFor(lvl);
            while (dd < 3) {
                uint24 key = dd == 0 ? _tqReadKey(lvl) : (dd == 1 ? _tqWriteKey(lvl) : _tqFarFutureKey(lvl));
                uint256[] storage queue = ticketQueue[_ticketQueueStorageKey(key)];
                uint256 len = _ticketQueueLength(key);
                while (pos < len) {
                    if (!MineFlipGas.canRun(meter, GasBounds.TERMINAL_TALLY_RECORD, GasBounds.TERMINAL_TALLY_TAIL)) {
                        deadTallyPos = uint32(pos);
                        deadTallyFoilDay = dd;
                        deadUncreated = uint80(uncreated);
                        return false;
                    }
                    uint32 id = _tqPositionAt(queue, pos);
                    uncreated += _deadWeight(_entryPacked(key, id), shift);
                    unchecked { ++pos; }
                    MineFlipGas.markProgress(meter);
                }
                pos = 0;
                unchecked { ++dd; }
            }
            deadTallyPos = 0;
            stage = 1;
            // Both frozen read and accumulating write cohorts remain paid inventory.
            // dd uses 1/2 as progress markers for physical queue keys 0/1.
            dd = 1;
            idx = _foilReadKey() == 0 ? foilCursor : 0;
        }

        if (stage == 1) {
            while (dd != 0 && dd <= 2) {
                uint256 n = _foilCount(dd - 1);
                if (idx < n) {
                    uint256 packs = _foilSlot(dd - 1, 0);
                    do {
                        if (!MineFlipGas.canRun(meter, GasBounds.TERMINAL_TALLY_RECORD, GasBounds.TERMINAL_TALLY_TAIL)) {
                            _saveDeadTally(1, dd, idx, uncreated);
                            return false;
                        }
                        // idx < n proves this cached-base read is within the cohort's queue.
                        uint256 pack;
                        assembly ("memory-safe") { pack := sload(add(packs, idx)) }
                        // A filed pack's sixteen tickets are counted in stage 2, wherever its
                        // cohort's cursor stands.
                        if (
                            uint24(pack >> 160) == lvl
                                && _foilRecordWord(uint32(pack >> 192), lvl) & _FOIL_READY == 0
                        ) {
                            uncreated += FOIL_PACK_ENTRIES * QTY_SCALE;
                        }
                        unchecked {
                            ++idx;
                            MineFlipGas.markProgress(meter);
                        }
                    } while (idx < n);
                }
                // Charge the step to the next cohort too, so an empty cohort stays metered.
                if (!MineFlipGas.canRun(meter, GasBounds.TERMINAL_TALLY_RECORD, GasBounds.TERMINAL_TALLY_TAIL)) {
                    _saveDeadTally(1, dd, idx, uncreated);
                    return false;
                }
                unchecked {
                    ++dd;
                    MineFlipGas.markProgress(meter);
                }
                idx = dd <= 2 && dd - 1 == _foilReadKey() ? foilCursor : 0;
            }
            stage = 2;
        }

        // Stage 2: reserve the entire fixed 256-bucket scan before starting it.
        if (!MineFlipGas.canRun(meter, GasBounds.TERMINAL_TALLY_FINAL, GasBounds.TERMINAL_TALLY_TAIL)) {
            _saveDeadTally(2, dd, idx, uncreated);
            return false;
        }
        uint256 created;
        uint256 traits;
        // No calls or bucket mutations occur during this scan. Only a buffer stamped with
        // this level holds created tickets; any other stamp (unprepared or retired) counts
        // none, so the ending always completes and the pot divides over the queued weight.
        uint256 live = _traitBitmap(lvl);
        uint256 base = _traitBatchBase(lvl);
        for (uint256 t; t < 256; ) {
            if (live & (uint256(1) << t) != 0) {
                uint256 n;
                assembly ("memory-safe") { n := and(sload(add(base, t)), 0xffffffff) }
                if (n != 0) {
                    created += n;
                    unchecked {
                        ++traits;
                    }
                }
            }
            unchecked {
                ++t;
            }
        }
        deadCreated = uint64(created);
        deadTraitCount = uint16(traits);
        _saveDeadTally(3, dd, idx, uncreated);
        return true;
    }

    /// @dev Persist a paused (or finished) tally.
    function _saveDeadTally(uint256 stage, uint24 dd, uint256 idx, uint256 uncreated) private {
        deadTallyStage = uint8(stage);
        deadTallyFoilDay = dd;
        deadTallyFoilIdx = uint32(idx);
        deadUncreated = uint80(uncreated);
    }

    /// @dev An owed word's uncreated weight in QTY_SCALE units, snap-adjusted exactly as the
    ///      ticket drain applies it on first touch (_snapOwedPacked).
    function _deadWeight(uint80 packed, uint8 shift) private pure returns (uint256) {
        uint256 weight = uint256(uint32(packed >> 8)) * QTY_SCALE + uint8(packed);
        // Only the scaled weight is needed here. The drain's snap helper repacks the
        // quotient and remainder for storage; unpacking those again gives weight >> shift.
        if (shift != 0 && packed & SNAP_DONE_BIT == 0) return weight >> shift;
        return weight;
    }

    /// @notice Claim deterministic-ending shares for account `id`'s terminal-level tickets.
    /// @dev Delegatecall target of DegenerusGame.claimDeadVrf. Permissionless: every share
    ///      credits the holding's owner account by ID, never the caller. Open from the dead ending's payout
    ///      until the final sweep. Each reference names one holding; the top byte is its kind:
    ///        DEAD_REF_CREATED (0) — a created ticket: trait at bits 64..71, occurrence index
    ///          at bits 0..63 of the reference, selecting a holding in the level's trait bucket.
    ///          Pays the trait's equal share of
    ///          the created pot, divided equally among that trait's tickets.
    ///        DEAD_REF_QUEUED (1) — uncreated queued entries: permanent wallet ID at
    ///          bits 0..31 and absolute queue key (including its domain flags) at bits
    ///          32..55. Pays pot * weight / total for that ID's balance in that queue.
    ///        any other kind — an undrained foil pack: physical cohort (0/1) at bits 64..87, index into
    ///          foilQueue[cohort] at bits 0..63. Pays pot * FOIL_PACK_ENTRIES * QTY_SCALE / total.
    ///          A pack marked ready is not one: its tickets are DEAD_REF_CREATED holdings.
    ///      Each holding pays once: a created ticket sets its claimed bit, a queued position
    ///      has its owed balance zeroed, a foil pack has its bucket word zeroed. Uncreated
    ///      weight claimed is debited from the tallied total, so claims can never exceed it.
    ///      Rounding dust stays in the contract for the final sweep.
    /// @param id Owner account of every referenced holding (0 = caller, which must hold an ID;
    ///        otherwise allocated).
    /// @param refs The holdings to claim.
    /// @custom:reverts E When no deterministic payout is open, the account is unknown, or a
    ///      reference is invalid, not the account's, or already claimed.
    function claimDeadVrf(uint32 id, uint256[] calldata refs) external {
        uint256 total = deadTotal;
        if (total == 0 || _goRead(GO_SWEPT_SHIFT, GO_SWEPT_MASK) != 0) revert E();
        uint256 pot = deadPot;
        uint24 lvl = _gameOverTicketLevel(level);
        uint256 traits = deadTraitCount;
        uint256 perTrait = traits == 0 ? 0 : (pot * uint256(deadCreated) * QTY_SCALE) / total / traits;
        uint8 shift = _snapShiftFor(lvl);
        uint256 amount;
        uint256 weight;
        // Holdings are verified by wallet ID; a caller with no ID holds nothing.
        uint32 playerId = _creditAccountId(id);
        for (uint256 i; i < refs.length; ) {
            uint256 ref = refs[i];
            uint256 kind = ref >> 248;
            if (kind == DEAD_REF_CREATED) {
                uint8 trait = uint8(ref >> 64);
                uint256 k = uint64(ref);
                uint256 n = _bucketLength(lvl, trait);
                if (k >= n || _bucketIdAtUnchecked(lvl, trait, k) != playerId) revert E();
                uint256 key = (uint256(trait) << 64) | (k >> 8);
                uint256 bits = deadClaimed[key];
                uint256 bit = uint256(1) << (k & 255);
                if (bits & bit != 0) revert E();
                deadClaimed[key] = bits | bit;
                amount += perTrait / n;
            } else if (kind == DEAD_REF_QUEUED) {
                uint32 pos = uint32(ref);
                // Queue-domain key is carried above the stable ID in bits 32..55.
                uint24 key = uint24(ref >> 32);
                if (key != _tqReadKey(lvl) && key != _tqWriteKey(lvl) && key != _tqFarFutureKey(lvl)) revert E();
                if (pos != playerId) revert E();
                uint256 w = _deadWeight(_entryPacked(key, pos), shift);
                if (w == 0) revert E();
                _setEntryOwed(key, pos, 0);
                weight += w;
                amount += (pot * w) / total;
            } else {
                uint24 cohort = uint24(ref >> 64);
                uint256 idx = uint64(ref);
                if (cohort > 1 || (cohort == _foilReadKey() && idx < foilCursor)) revert E();
                if (idx >= _foilCount(cohort)) revert E();
                uint256 packSlot = _foilSlot(cohort, idx);
                uint256 pack;
                assembly ("memory-safe") { pack := sload(packSlot) }
                // A filed pack is paid through its created tickets.
                if (
                    uint32(pack >> 192) != playerId || uint24(pack >> 160) != lvl
                        || _foilRecordWord(playerId, lvl) & _FOIL_READY != 0
                ) revert E();
                assembly ("memory-safe") { sstore(packSlot, 0) }
                uint256 w = FOIL_PACK_ENTRIES * QTY_SCALE;
                weight += w;
                amount += (pot * w) / total;
            }
            unchecked {
                ++i;
            }
        }
        uint256 left = deadUncreatedLeft;
        if (weight > left) revert E();
        deadUncreatedLeft = uint80(left - weight);
        if (amount != 0) {
            _creditClaimableLogged(playerId, amount);
            claimablePool += uint128(amount);
            emit DeadVrfClaimed(playerId, amount);
        }
    }

    /// @dev Send stETH first to a recipient, then ETH for the remainder. Returns updated stETH balance.
    ///      IMPORTANT: Hard-reverts on stETH/ETH transfer failure. _handleFinalSweep latches
    ///      GO_SWEPT before transferring, so a stuck stETH transfer reverts the whole sweep
    ///      (GO_SWEPT rolls back), blocking the final sweep until the transfer succeeds.
    /// @param to Recipient address.
    /// @param amount Total amount to send (stETH preferred, ETH as fallback).
    /// @param stethBal Remaining stETH balance available for transfers.
    /// @return Updated stETH balance after transfer.
    function _sendStethFirst(address to, uint256 amount, uint256 stethBal) private returns (uint256) {
        if (amount == 0) return stethBal;
        if (amount <= stethBal) {
            if (!steth.transfer(to, amount)) revert TransferFailed();
            return stethBal - amount;
        }
        if (stethBal != 0) {
            if (!steth.transfer(to, stethBal)) revert TransferFailed();
        }
        uint256 ethAmount = amount - stethBal;
        if (ethAmount != 0) {
            (bool ok, ) = payable(to).call{value: ethAmount}("");
            if (!ok) revert TransferFailed();
        }
        return 0;
    }

    /*+========================================================================================+
      |                    ADMIN VRF FUNCTIONS                                                 |
      +========================================================================================+
      |  Deploy-only VRF setup called from the ContractAddresses.ADMIN constructor, and the    |
      |  governance-gated emergency coordinator rotation. Cold administrative paths hosted     |
      |  here for the advance module's EIP-170 headroom; both operate on the shared VRF        |
      |  storage the daily request path reads.                                                 |
      +========================================================================================+*/

    /// @notice Wire VRF config, called once from the ADMIN constructor during deployment.
    /// @dev Access: ContractAddresses.ADMIN only. No post-deploy caller exists on ADMIN;
    ///      emergency VRF rotation uses updateVrfCoordinatorAndSub instead.
    /// @param coordinator_ Chainlink VRF V2.5 coordinator address.
    /// @param subId VRF subscription ID for native billing.
    /// @param keyHash_ VRF key hash for gas lane selection.
    function initVrf(
        address coordinator_,
        uint256 subId,
        bytes32 keyHash_
    ) external {
        if (msg.sender != ContractAddresses.ADMIN) revert OnlyAdmin();

        address current = address(vrfCoordinator);
        _setVrfConfig(coordinator_, subId, keyHash_, VRF_CALLBACK_GAS_LIMIT);
        lastVrfProcessedTimestamp = uint48(block.timestamp);
        emit VrfCoordinatorUpdated(current, coordinator_);
    }

    /// @notice Emergency VRF coordinator rotation (governance-gated).
    /// @dev Access: ContractAddresses.ADMIN only. The Admin contract enforces
    ///      stall duration via sDGNRS-holder governance (propose/vote/execute).
    ///      Open while a word can still count, a normal ending's terminal word included. Once that
    ///      word is delivered, or the 30-day VRF-dead deadline has passed, none can: the swap
    ///      reverts as a whole and the final sweep cancels the subscription the game ended with.
    /// @custom:reverts GameOver If the terminal word was delivered, the VRF-dead deadline has
    ///                 passed, or the game has ended.
    /// @param newCoordinator New VRF coordinator address.
    /// @param newSubId New subscription ID.
    /// @param newKeyHash New key hash for the gas lane.
    /// @param newCallbackGasLimit Callback gas limit for every later request.
    function updateVrfCoordinatorAndSub(
        address newCoordinator,
        uint256 newSubId,
        bytes32 newKeyHash,
        uint32 newCallbackGasLimit
    ) external {
        if (msg.sender != ContractAddresses.ADMIN) revert OnlyAdmin();
        if (gameOver || _vrfDeadmanFired() || _vrfDead() || _terminalWordDelivered()) revert GameOver();

        address current = address(vrfCoordinator);
        _setVrfConfig(newCoordinator, newSubId, newKeyHash, newCallbackGasLimit);

        // A cancel refused while a request is pending leaves Admin no refund to forward, so
        // the replacement subscription is refilled here, before any reissue. Governance calls
        // carry no meter; the reissue that follows is kept back as the tail.
        MineFlipGas.Meter memory unmetered;
        _refillVrfNative(unmetered, VRF_REQUEST_MIN_GAS);

        // Detect what is in flight and re-issue on the new coordinator. A re-issue is the same
        // request sent again: rngRequestTime is left as it was, so the request keeps the day it
        // was first issued for and the VRF-dead window keeps running from the original send.
        // One re-issue site. Mid-day: only an active unanswered request; delivery does not clear
        // its ID, and a delivered word awaiting miner publication must remain unchanged.
        // Daily in flight (rngLockedFlag stays true): only a word not yet delivered. A delivered
        // daily word is preserved: its request was fulfilled once and the new coordinator never
        // issued it. Either kind's re-issue gives the vault owner one retry, due 20 hours after
        // the swap rather than after the original send, so it cannot replace a request the new
        // coordinator answers in time. A replacement that stalls past that is recovered by the
        // retry, another swap or the VRF-dead ending.
        bool locked = rngLockedFlag;
        if (rngWordCurrent == RNG_WORD_WAITING && (locked || _rngRequestActive())) {
            _rearmRngRetry();
            vrfReissuedAt = uint48(block.timestamp);
            vrfRequestId = _requestVrfWord(locked ? VRF_REQUEST_CONFIRMATIONS : VRF_MIDDAY_CONFIRMATIONS);
        }

        // The nudge count is not reset here. Nudges were bought with irreversible FLIP
        // burns before or during the stall; they carry over to the first post-swap daily
        // word via _applyDailyRng.

        emit VrfCoordinatorUpdated(current, newCoordinator);
    }

    /// @dev Write the VRF coordinator, subscription, key hash and callback gas limit together.
    /// @param coord VRF coordinator address.
    /// @param sub VRF subscription ID for native billing.
    /// @param key VRF key hash for gas lane selection.
    /// @param callbackGas Callback gas limit for VRF requests.
    function _setVrfConfig(address coord, uint256 sub, bytes32 key, uint32 callbackGas) private {
        vrfCoordinator = IVRFCoordinator(coord);
        vrfCallbackGasLimit = callbackGas;
        vrfSubscriptionId = sub;
        vrfKeyHash = key;
    }

    /// @dev Submit a single-word VRF request on the current coordinator.
    /// @param confirmations Block confirmations for this request's gas lane.
    /// @return id The low 64 bits of the Chainlink request ID.
    function _requestVrfWord(uint16 confirmations) private returns (uint64 id) {
        id = uint64(vrfCoordinator.requestRandomWords(
            VRFRandomWordsRequest({
                keyHash: vrfKeyHash,
                subId: vrfSubscriptionId,
                requestConfirmations: confirmations,
                callbackGasLimit: vrfCallbackGasLimit,
                numWords: 1,
                extraArgs: VRF_NATIVE_EXTRA_ARGS
            })
        ));
        // A zero low-64 ID could never match a callback.
        if (id == 0) revert ExternalRequestRefused();
    }
}

interface IVaultOwnerCheck {
    function isVaultOwner(address account) external view returns (bool);
}
