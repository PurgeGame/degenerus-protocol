// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {GamePoolSlots} from "../helpers/GamePoolSlots.sol";

import {TicketQueueStorage} from "../fuzz/helpers/TicketQueueStorage.sol";

import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";
import {Vm} from "forge-std/Vm.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";

/// @title MiddaySwapJackpotCohort — the mid-day lootbox freeze against a jackpot-phase cohort.
///
/// @notice The mid-day request (mineFlip's RequestMidday stage) freezes the ticket buffer with
///         `_swapTicketSlot()`, the SAME
///         single global toggle the daily request uses. In the JACKPOT phase player buys
///         route to `level`, not `level + 1` (`_activeTicketLevel`), while the daily jackpot
///         queues its ticket AWARDS at `level + 1`. The global swap therefore re-points BOTH
///         keys at once, and every drain that follows the swap must name both — the routed
///         cohort first, then the award queue — before the mid-day latch clears. The same
///         holds for the new-day pre-RNG gate when a mid-day batch crosses the day boundary.
///
///         The unified sweep drains every read-side key in the trailing window
///         [purchaseLevel-1 .. purchaseLevel+4], so a retired level keeps being named until
///         both its parities are empty: leftovers that a boundary crossing, promotion, or
///         turbo collapse parks on the write side are re-committed by a later swap and
///         drained instead of stranding.
///
///         Suite shape:
///           A  mechanism   — an early-day swap commits the routed cohort and the mid-day
///                            drain empties BOTH read keys before releasing the latch.
///           B  regression  — a mid-day request on the penultimate jackpot day must not
///                            strand the cohort (the original defect's trigger day).
///           C  control     — identical drive with no mid-day request strands nothing.
///           D  permanence  — nothing lingers a further full level after the B scenario.
///           E  early day   — a request on the FIRST jackpot day strands nothing.
///           F  promotion   — a penultimate-day request whose word NEVER arrives promotes
///                            onto the final day; the stall-window buys must not strand.
///           F2 crossing    — a latched batch left undrained across a non-final boundary is
///                            finished by the pre-RNG gate at both keys; nothing strands.
///           G  awards-only — a swap fired with no routed buys pending drains the award
///                            queue alone; nothing strands.
///           H  freeze      — a buy placed AFTER the mid-day request stays on the write
///                            side through the whole mid-day drain (it can never resolve
///                            against that request's word) and still materializes.
///           I  guard       — the penultimate-day request is served without a swap: no
///                            latch, read slot stays drained.
/// @dev The production Game with a read of the foil queue counters.
contract FoilCountProbe is DegenerusGame {
    function foilCounts() external view returns (uint32 write, uint32 read) {
        return (foilWriteCount, foilReadCount);
    }
}

abstract contract MiddaySwapHarness is DeployProtocol {
    address internal buyer = address(0xB4A1);
    address internal crank = address(0xC4A9);

    uint256 internal simTime;

    uint24 internal constant TICKET_SLOT_BIT = uint24(1) << 23;
    uint24 internal constant TICKET_FAR_FUTURE_BIT = uint24(1) << 22;
    uint8 internal constant FIRST_DAY_COUNTER = 1;
    uint8 internal constant PENULTIMATE_DAY_COUNTER = 2;
    uint8 internal constant MIDDAY_NEVER = 255;

    // Day-runner modes for the day after the mid-day request.
    uint8 internal constant MODE_DRAIN_SAME_DAY = 0;
    uint8 internal constant MODE_CROSS_FULFILLED = 1;
    uint8 internal constant MODE_CROSS_PROMOTED = 2;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        simTime = block.timestamp;
        vm.deal(address(game), 10_000 ether);
        vm.deal(buyer, 200_000 ether);
        vm.deal(crank, 10 ether);
        // Clear the mid-day native floor. The admin ctor creates subId 1.
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    /// @dev Hook for suites that add state after the last live day settles and before the ending starts.
    function _beforeLivenessCrossing() internal virtual {}

    function _toTerminalRequest() internal returns (uint24 L) {
        L = _toLivenessCrossing();
        _sendTerminalRequest();
    }

    function _toLivenessCrossing() internal returns (uint24 L) {
        vm.pauseGasMetering();
        (L, , ) = _runJackpotPhase(MIDDAY_NEVER, MODE_DRAIN_SAME_DAY, true);
        _buyTickets();
        assertGt(_queueLen(_writeKeyOf(L + 1)), 0, "harness: a live write cohort exists");
        {
            bytes32 poolSlot = bytes32(GameSlots.PRIZE_POOLS_PACKED);
            uint256 pools = uint256(vm.load(address(game), poolSlot));
            vm.store(address(game), poolSlot, bytes32(pools & ~((uint256(1) << 128) - 1)));
            uint256 header = uint256(vm.load(address(game), bytes32(0)));
            vm.store(address(game), bytes32(0), bytes32(header & ~(uint256(0xff) << 136)));
        }
        _setRequestedFixtureDay(game.currentDayView_g542950() + 31);
        // Settle the day in flight, then cross one boundary without delivering any word.
        _settleIdle();
        _beforeLivenessCrossing();
        simTime += 1 days + 1;
        vm.warp(simTime);
        assertTrue(game.livenessTriggered(), "the purchase deadline decided the ending");
    }

    function _sendTerminalRequest() internal {
        // The first terminal crank latches, swaps and sends the terminal request.
        uint256 priorRequest = mockVRF.lastRequestId();
        for (uint256 i; i < 300 && mockVRF.lastRequestId() == priorRequest; ++i) {
            (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertGt(mockVRF.lastRequestId(), priorRequest, "the terminal request is in flight");
        assertFalse(game.gameOver(), "the ending has not finished");
    }

    /// @dev Data words that are only amounts the donated funding moves, per event; every other
    ///      word of every other Game log stays in the digest (so DailyWinningTraits and
    ///      JackpotTicketBatchTraits keep their traits and owners). Bit w drops data word w:
    ///      - DegenesisFundsReleased(uint256,uint256): both words (ETH amounts);
    ///      - MinerWork(address indexed,uint8,uint256,uint256): the measured gas and its reward;
    ///      - JackpotEthWin(walletId, level, trait indexed; amount, entryIndex): the amount;
    ///      - GameOverDrained(level, available, claimablePool): the two balances;
    ///      - PrizePoolDailySnapshot(next, future, current, claimable, totalBalance, yield, day): the
    ///        six balances, the day stays;
    ///      - DeadVrfPayoutFixed(level indexed; pot, created, uncreated, traits): the pot, while the
    ///        created and uncreated ticket counts and the trait count stay.
    function _dropMask(bytes32 topic0) internal pure returns (uint256) {
        if (topic0 == keccak256("DegenesisFundsReleased(uint256,uint256)")) return 0x3;
        if (topic0 == keccak256("MinerWork(address,uint8,uint256,uint256)")) return 0x6;
        if (topic0 == keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)")) return 0x1;
        if (topic0 == keccak256("GameOverDrained(uint24,uint256,uint256)")) return 0x6;
        if (topic0 == keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) return 0x3f;
        if (topic0 == keccak256("DeadVrfPayoutFixed(uint24,uint256,uint256,uint256,uint256)")) return 0x1;
        return 0;
    }

    function _identityEntry(bytes32 head, bytes32[] memory topics, bytes memory data) internal pure returns (bytes32) {
        uint256 mask = _dropMask(head);
        if (mask == 0) return keccak256(abi.encode(topics, data));
        bytes memory kept = bytes.concat(data);
        for (uint256 w; (w + 1) * 32 <= kept.length && w < 8; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            assembly ("memory-safe") { mstore(add(add(kept, 32), mul(w, 32)), 0) }
        }
        return keccak256(abi.encode(topics, kept));
    }

    /// @dev The terminal run to game over (answering the request, or past the dead timeout), with
    ///      the digest above, a per-log record for `_listDifferences`, and the log count.
    function _terminalRun(bool noWord) internal returns (bytes32 digest, uint256 count) {
        vm.recordLogs();
        if (noWord) {
            for (uint256 i; i < 10 && !game.gameOver(); ++i) {
                simTime += 90 days;
                vm.warp(simTime);
                for (uint256 j; j < 40; ++j) {
                    (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                    if (!ok) break;
                }
            }
        } else {
            for (uint256 i; i < 300 && !game.gameOver(); ++i) {
                _fulfillPending();
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
        }
        assertTrue(game.gameOver(), "the ending ran to game over");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        delete _trail;
        delete _heads;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game)) continue;
            bytes32 head = logs[i].topics.length == 0 ? bytes32(0) : logs[i].topics[0];
            digest = keccak256(abi.encode(digest, _identityEntry(head, logs[i].topics, logs[i].data)));
            _trail.push(keccak256(abi.encode(logs[i].topics, logs[i].data)));
            _heads.push(head);
            ++count;
        }
    }

    /// @dev Name every event kind whose data differs between the two runs (diagnostic).
    function _listDifferences(bytes32[] memory otherTrail, bytes32[] memory otherHeads) internal {
        bytes32[] memory seen = new bytes32[](_trail.length);
        uint256 n;
        for (uint256 i; i < otherTrail.length && i < _trail.length; ++i) {
            if (otherTrail[i] == _trail[i]) continue;
            bool known;
            for (uint256 k; k < n; ++k) if (seen[k] == otherHeads[i]) known = true;
            if (known) continue;
            seen[n++] = otherHeads[i];
            emit log_named_bytes32("event kind whose data differs", otherHeads[i]);
        }
    }

    function _fundSdgnrsAfking() internal {
        vm.deal(address(this), 10 ether);
        game.depositAfkingFunding{value: 5 ether}(2);
    }

    /// @dev One mining call of one unit: the smallest gas of a ladder that succeeds at the maximum
    ///      calibration.
    function _mineOneUnit() internal returns (bool ok) {
        uint256[7] memory ladder = [uint256(2_700_000), 4_500_000, 6_000_000, 9_000_000, 16_777_216, 30_000_000,
            60_000_000];
        for (uint256 r; r < ladder.length && !ok; ++r) {
            bytes memory err;
            (ok, err) = address(game).call{gas: ladder[r]}(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok && bytes4(err) != MineFlipGas.InsufficientExecutionGas.selector) return false;
        }
    }

    /// @dev Deliver the word and crank to game over in one-unit calls; a digest of every Game log
    ///      from there on. With `tryWriters`, every ticket writer is tried (and must be refused)
    ///      between two mining calls of the drain; `tries` counts those rounds.
    function _finishTerminal(bool tryWriters) internal returns (bytes32 digest, uint256 count, uint256 left, uint256 tries) {
        delete _trail;
        delete _heads;
        for (uint256 i; i < 600 && !game.gameOver(); ++i) {
            vm.recordLogs();
            _fulfillPending();
            bool ok = _mineOneUnit();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game)) continue;
                digest = keccak256(abi.encode(digest, logs[j].topics, logs[j].data));
                _trail.push(keccak256(abi.encode(logs[j].topics, logs[j].data)));
                _heads.push(logs[j].topics.length == 0 ? bytes32(0) : logs[j].topics[0]);
                ++count;
            }
            if (!ok) break;
            if (tryWriters && !game.gameOver()) {
                assertEq(_tryEveryWriter(), 12, "every writer is refused between two calls of the drain");
                ++tries;
            }
        }
        assertTrue(game.gameOver(), "the ending ran to game over");
        left = _queueLen(_level() + 1) + _queueLen((_level() + 1) | TICKET_SLOT_BIT);
    }

    /// @dev Per-log digests and first topics of the last `_finishTerminal` (diagnostics).
    bytes32[] internal _trail;
    bytes32[] internal _heads;

    /// @dev One attempt of each ticket writer; counts the refusals (the logs it leaves are dropped).
    function _tryEveryWriter() internal returns (uint256 refused) {
        vm.deal(buyer, buyer.balance + 1_000 ether);
        uint32 buyerId = game.walletIdOf_g3120(buyer);
        bytes[9] memory calls;
        uint256[9] memory values;
        calls[0] = abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(4000), uint256(0), bytes32(0), uint8(0), false);
        values[0] = 10 ether;
        calls[1] = abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0));
        values[1] = 100 ether;
        calls[2] = abi.encodeWithSignature("purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0));
        values[2] = 10 ether;
        calls[3] = abi.encodeWithSignature("purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(7), bytes32(0));
        values[3] = 100 ether;
        calls[4] = abi.encodeWithSignature("claimWhalePass(uint32)", buyerId);
        calls[5] = abi.encodeWithSignature("borrow(uint32,uint24,uint256,uint256)", buyerId, uint24(_level() + 2), uint256(1 ether), uint256(0));
        calls[6] = abi.encodeWithSignature("redeemFlip(uint32,uint256)", buyerId, uint256(4000));
        calls[7] = abi.encodeWithSignature("claimFoilMatch(uint32,uint256,uint256)", buyerId, uint256(1), uint256(0));
        {
            bytes4[8] memory gate =
                [E_GATE, GAME_OVER, GAME_OVER, RNG_LOCKED, GAME_OVER, E_GATE, E_GATE, GAME_OVER];
            for (uint256 i; i < 8; ++i) {
                vm.prank(buyer);
                (bool ok, bytes memory err) = address(game).call{value: values[i]}(calls[i]);
                if (_refusedWith(ok, err, gate[i], i)) ++refused;
            }
        }
        // The Vault owner's direct route to the same purchase.
        if (_vaultDirectRefused()) ++refused;
        // The redemption claim, refused until game over.
        if (_claimRedemptionIsRefused()) ++refused;
        vm.getRecordedLogs();
        // The foil leg of an order: a foil pack alone, and tickets with a foil pack. Neither moves
        // the foil write counter.
        (uint32 writeBefore, uint32 readBefore) = _foilCounts();
        for (uint256 k; k < 2; ++k) {
            vm.prank(buyer);
            (bool okFoil, bytes memory errFoil) = address(game).call{value: 10 ether}(abi.encodeWithSignature(
                "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
                uint32(0), k == 0 ? uint256(0) : uint256(4000), uint256(0), bytes32(0), uint8(0), true));
            if (_refusedWith(okFoil, errFoil, k == 0 ? GAME_OVER : E_GATE, 9 + k)) ++refused;
        }
        (uint32 writeAfter, uint32 readAfter) = _foilCounts();
        assertEq(writeAfter, writeBefore, "the foil write counter is unchanged");
        assertEq(readAfter, readBefore, "the foil read counter is unchanged");
    }

    function _foilCounts() internal returns (uint32 write, uint32 read) {
        bytes memory code = address(game).code;
        vm.etch(address(game), type(FoilCountProbe).runtimeCode);
        (write, read) = FoilCountProbe(payable(address(game))).foilCounts();
        vm.etch(address(game), code);
    }

    /// @dev The exact refusal each writer gives once the ending has latched, before and after the
    ///      word. The selector is the writer's own gate:
    ///      - `E()` (the purchase head): purchaseOrderFor tickets and the tickets of a foil order, the
    ///        FLIP ticket buy (redeemFlip) and the Vault's directAction purchase all stop at
    ///        `_livenessTriggered()` with the bare error; borrow stops at its combined loan gate
    ///        (liveness or the late window), also the bare error;
    ///      - `GameOver()`: purchaseWhalePass, purchaseLazyPass, claimWhalePass, claimFoilMatch and
    ///        a foil pack alone check `_livenessTriggered()` and name the ending;
    ///      - `RngLocked()`: purchaseDeityPass checks the daily lock first, and the latch holds it.
    bytes4 internal constant E_GATE = bytes4(keccak256("E()"));
    bytes4 internal constant GAME_OVER = bytes4(keccak256("GameOver()"));
    bytes4 internal constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));

    function _refusedWith(bool ok, bytes memory err, bytes4 want, uint256 which) internal returns (bool) {
        assertFalse(ok, string.concat("writer ", vm.toString(which), " is refused"));
        assertEq(bytes4(err), want, string.concat("writer ", vm.toString(which), " is refused by its own gate"));
        return !ok && bytes4(err) == want;
    }

    /// @dev directAction forwarding a Vault ticket purchase is refused like the player's own.
    function _vaultDirectRefused() internal returns (bool) {
        (bool ok, bytes memory err) = _vaultDirect();
        return _refusedWith(ok, err, E_GATE, 8);
    }

    /// @dev The Vault owner's directAction forwarding a Vault purchase of ten tickets.
    function _vaultDirect() internal returns (bool ok, bytes memory err) {
        address owner = ContractAddresses.CREATOR;
        DegenerusVaultShare token = ownerGovernance.dgve();
        uint256 amount = token.balanceOf(owner);
        if (amount != 0) {
            vm.startPrank(owner);
            token.approve(address(ownerGovernance), amount);
            ownerGovernance.deposit(amount, address(0));
            vm.stopPrank();
            vm.roll(vm.getBlockNumber() + 1);
        }
        vm.deal(address(vault), 100 ether);
        address[] memory owners = new address[](1);
        owners[0] = owner;
        bytes memory purchase = abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
            uint32(0), uint256(4000), uint256(0), bytes32(0), uint8(0), false);
        bytes memory action = abi.encodeCall(vault.playerAction, (address(game), purchase, 10 ether));
        vm.prank(owner);
        (ok, err) = address(ownerGovernance).call(abi.encodeCall(ownerGovernance.directAction, (action, owners)));
    }

    bytes4 internal constant SDGNRS_NOT_GAME_OVER = bytes4(keccak256("NotGameOver()"));

    /// @dev SDGNRS.claimRedemption on the open batch: refused before game over by its own gate.
    function _claimRedemptionIsRefused() internal returns (bool) {
        (bool okState, bytes memory state) = address(sdgnrs).staticcall(abi.encodeWithSignature("redemptionBatchState()"));
        require(okState, "harness: batch state");
        (uint32 openBatch,,,) = abi.decode(state, (uint32, uint32, uint32, uint256));
        vm.prank(buyer);
        (bool ok, bytes memory err) = address(sdgnrs).call(
            abi.encodeWithSignature("claimRedemption(uint32,uint32)", uint32(0), openBatch));
        assertFalse(ok, "claimRedemption is refused before game over");
        assertEq(bytes4(err), SDGNRS_NOT_GAME_OVER, "claimRedemption is refused by its game-over gate");
        return !ok && bytes4(err) == SDGNRS_NOT_GAME_OVER;
    }

    /// @dev Half-passes owed to `id`, written into its wallet element (a vm.store).
    function _seedHalfPasses(uint32 id, uint256 n) internal {
        bytes32 slot = GameSlotKeys.walletElement(id);
        uint256 element = uint256(vm.load(address(game), slot));
        vm.store(address(game), slot, bytes32((element & ((uint256(1) << 192) - 1)) | (n << 192)));
    }

    /// @dev `who`'s whole owed entries on the read side and on the write side of the near keys of
    ///      levels `lo`..`lo + 4`, on the far-future keys of `lo`..`lo + 100`, and the read-side
    ///      queue lengths of those near keys.
    function _sidesOf(address who, uint24 lo)
        internal
        view
        returns (uint256 readOwed, uint256 writeOwed, uint256 farOwed, uint256 readLen)
    {
        for (uint24 l = lo; l <= lo + 4; ++l) {
            readOwed += _owedOf(_readKeyOf(l), who);
            writeOwed += _owedOf(_writeKeyOf(l), who);
            readLen += _queueLen(_readKeyOf(l));
        }
        for (uint24 l = lo; l <= lo + 100; ++l) farOwed += _owedOf(l | TICKET_FAR_FUTURE_BIT, who);
    }

    /// @dev One writer call by `who`: whether it landed. A refusal must carry `refusal` (zero:
    ///      the writer must land) and is logged as refusal-only.
    function _writer(string memory name, address who, uint256 value, bytes memory data, bytes4 refusal)
        internal
        returns (bool landed)
    {
        vm.prank(who);
        bytes memory err;
        (landed, err) = address(game).call{value: value}(data);
        if (landed) return true;
        emit log_named_bytes(string.concat(name, " refused (refusal only here)"), err);
        assertTrue(refusal != bytes4(0), string.concat(name, " lands after the request"));
        assertEq(bytes4(err), refusal, string.concat(name, " is refused by its pinned gate"));
    }

    /// @dev The cited ticket writers other than the player's own purchase, each by its own
    ///      account, right after a request: purchaseWhalePass, claimWhalePass (half-passes seeded
    ///      by `_seedHalfPasses`), with `withFlip` redeemFlip (FLIP minted to the account), the
    ///      Vault's purchase through OWNER_GOVERNANCE.directAction, and SDGNRS.claimRedemption,
    ///      which is refused before game over (refusal only). A pass writer may be refused only
    ///      with `passRefusal`. Returns a bit per account that wrote (0xB4A2, 0xB4A3, 0xB4A4,
    ///      the Vault).
    function _otherWritersAfterRequest(bool withFlip, bytes4 passRefusal) internal returns (uint256 wrote) {
        address whale = address(0xB4A2);
        address claimant = address(0xB4A3);
        address flipper = address(0xB4A4);
        vm.deal(whale, 100 ether);
        _giveWalletId(whale);
        if (_writer("purchaseWhalePass", whale, 10 ether,
            abi.encodeWithSignature("purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)),
            passRefusal)) wrote |= 1;
        _seedHalfPasses(_giveWalletId(claimant), 6);
        if (_writer("claimWhalePass", claimant, 0, abi.encodeWithSignature("claimWhalePass(uint32)", uint32(0)),
            passRefusal)) wrote |= 2;
        if (withFlip) {
            _giveWalletId(flipper);
            vm.prank(address(game));
            coin.mintForGame_g152734(flipper, 100_000_000);
            if (_writer("redeemFlip", flipper, 0,
                abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(4000)), bytes4(0))) wrote |= 4;
        }
        (bool okVault, bytes memory errVault) = _vaultDirect();
        if (!okVault) emit log_named_bytes("directAction refused", errVault);
        assertTrue(okVault, "the Vault's purchase through directAction lands after the request");
        wrote |= 8;
        assertTrue(_claimRedemptionIsRefused(), "claimRedemption is refused");
    }

    /// @dev Terminal end-state: the PAYOUT key is fully drained on both parities and
    ///      its owed fully materialized. Queues at every other level are worthless at
    ///      game over and are deliberately never touched (no assertion on them).
    function _assertPayoutKeyClear(uint24 payoutKey) internal view {
        assertEq(
            _queueLen(payoutKey),
            0,
            "terminal: payout plain-parity queue must be empty"
        );
        assertEq(
            _queueLen(payoutKey | TICKET_SLOT_BIT),
            0,
            "terminal: payout alt-parity queue must be empty"
        );
        assertEq(
            _owedOf(payoutKey, buyer) +
                _owedOf(payoutKey | TICKET_SLOT_BIT, buyer),
            0,
            "terminal: the payout key's owed must be fully materialized"
        );
    }

    // ---------------------------------------------------------------------
    // Drive
    // ---------------------------------------------------------------------

    /// @dev Reach the jackpot phase, buy on every jackpot day (except, when buyOnMiddayDay
    ///      is false, the request day itself), fire ONE mid-day lootbox request on the day
    ///      whose jackpotCounter reads `middayAtCounter` (255 = never), run the following
    ///      day per `mode`, and run the phase out through the transition. Returns the level
    ///      that just finished, its whole-ticket price, and whether the request swapped.
    function _runJackpotPhase(
        uint8 middayAtCounter,
        uint8 mode,
        bool buyOnMiddayDay
    ) internal returns (uint24 L, uint256 priceWei, bool swapped) {
        _driveToJackpotPhase();
        _drainUntilUnlocked();
        require(game.jackpotPhase(), "harness: must be inside the jackpot phase");
        L = _level();
        (, , , , priceWei) = game.purchaseInfo_g1027();

        bool requested;
        for (uint256 d = 0; d < 12 && game.jackpotPhase(); d++) {
            uint8 counter = _jackpotCounter();
            bool middayDay = counter == middayAtCounter;
            if (buyOnMiddayDay || !middayDay) {
                _buyTickets();
            }
            if (middayDay) {
                requested = true;
                if (!buyOnMiddayDay) {
                    // Main daily awards now materialize directly into the live level + 1 buffer
                    // (95d88f68b), so an awards-only day stages its queue-path award entry
                    // explicitly: the probe then finds only the award queue at level + 1.
                    _settleReadsWithoutRequest();
                    TicketQueueStorage.seed(
                        address(game), _writeKeyOf(L + 1), L + 1, address(0xA3A2D), uint80(4) << 8
                    );
                }
                swapped = _middayRequest();
                if (mode == MODE_DRAIN_SAME_DAY) {
                    _drainMidday();
                } else if (mode == MODE_CROSS_PROMOTED) {
                    // Stall-window buys land after the request, before any word.
                    _buyTickets();
                    _runPromotedCrossingDay();
                    continue;
                }
                // MODE_CROSS_FULFILLED: leave the batch for the next day's gate;
                // _runFullDay fulfills the word before its first advance.
            }
            _runFullDay();
        }
        require(middayAtCounter == MIDDAY_NEVER || requested, "harness: mid-day request must run");
        require(!game.jackpotPhase(), "harness: the phase must have transitioned");
        // Settle the transition tail.
        _runFullDay();
    }

    /// @dev Cross the boundary WITHOUT fulfilling the outstanding mid-day word: the first
    ///      advance runs the stalled-request promotion (or the daily RNG re-fire), and only
    ///      then does the (new) request get its word and the day drain out.
    function _runPromotedCrossingDay() internal {
        simTime += 1 days + 1;
        vm.warp(simTime);
        (bool ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        ok; // the promotion entry may or may not revert once its stage breaks
        for (uint256 i = 0; i < 300; i++) {
            _fulfillPending();
            (ok, ) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _fulfillPending() internal {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return;
        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return;
        uint256 word = uint256(keccak256(abi.encode(simTime, reqId)));
        try mockVRF.fulfillRandomWords(reqId, word) {} catch {}
    }

    function _buyTickets() internal {
        (, , , bool rngLocked_, uint256 priceWei) = game.purchaseInfo_g1027();
        if (rngLocked_) return;
        vm.prank(buyer);
        game.purchaseOrderFor{value: (priceWei * 4000) / 400}(
            0,
            4000,
            0,
            bytes32(0),
            MintPaymentKind.DirectEth,
            false
        );
    }

    /// @dev Mid-stall purchase: ticket buys stay open under the daily RNG lock and
    ///      land on the write buffer; the checked helper's lock-skip would silently
    ///      drop a stall-window cohort.
    function _buyTicketsUnchecked() internal {
        (, , , , uint256 priceWei) = game.purchaseInfo_g1027();
        vm.prank(buyer);
        game.purchaseOrderFor{value: (priceWei * 4000) / 400}(
            0,
            4000,
            0,
            bytes32(0),
            MintPaymentKind.DirectEth,
            false
        );
    }

    /// @dev Buy a 2-ETH lootbox (clears the 1-ETH mid-day threshold) then fire the
    ///      mid-day request through an unrelated account's mineFlip. True iff the
    ///      global ticket buffer toggled.
    function _middayRequest() internal returns (bool swapped) {
        // The miner sends its own mid-day request whenever one is eligible (a shut Craps window
        // on the write buffer, or pending box value). Finish any session in flight with
        // maximum calibration to defer continuations after first progress, so this explicit
        // request is the one that commits the cohort under test.
        _settleReadsWithoutRequest();
        vm.prank(buyer);
        game.purchaseOrderFor{value: 2 ether}(
            0,
            0,
            BoxOrderLib.boCustom(2 ether),
            bytes32(0),
            MintPaymentKind.DirectEth,
            false
        );
        bool before = _ticketWriteSlot();
        uint256 priorReq = mockVRF.lastRequestId();
        vm.prank(crank);
        (bool ok, ) = address(game).call(
            abi.encodeWithSignature("mineRun(uint32)", uint32(0))
        );
        require(ok && mockVRF.lastRequestId() > priorReq, "harness: mineFlip must issue the mid-day request");
        swapped = _ticketWriteSlot() != before;
    }

    /// @dev Run the current day to idle: fulfil every request (including the miner's own mid-day
    ///      requests) and drain its consumers, ending with nothing in flight.
    function _settleIdle() internal {
        for (uint256 i; i < 300; ++i) {
            _fulfillPending();
            (bool ok, bytes memory err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) {
                require(bytes4(err) == bytes4(keccak256("NoWork()")), "harness: the day must settle idle");
                return;
            }
        }
        revert("harness: the day never settled");
    }

    function _settleReadsWithoutRequest() internal {
        for (uint256 i; i < 300; ++i) {
            _fulfillPending();
            uint256 id = mockVRF.lastRequestId();
            (,, bool fulfilled) = mockVRF.pendingRequests(id);
            if (game.rngComplete() && (id == 0 || fulfilled)) return;
            // Escalate only for actual first-work cost. Maximum calibration defers the next
            // request regardless of its bound; the guard below proves it did not compose.
            uint256[6] memory ladder = [uint256(2_700_000), 3_500_000, 4_500_000, 6_000_000, 9_000_000, 16_777_216];
            bool progressed;
            for (uint256 r; r < ladder.length && !progressed; ++r) {
                (bool ok, bytes memory err) = address(game).call{gas: ladder[r]}(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
                if (ok) progressed = true;
                else if (bytes4(err) == bytes4(keccak256("NoWork()"))) return;
                else require(bytes4(err) == MineFlipGas.InsufficientExecutionGas.selector, "harness: reads settle");
            }
            require(progressed, "harness: reads settle within a realistic allowance");
            require(mockVRF.lastRequestId() == id, "harness: no request composed into the read settle");
        }
        revert("harness: reads never settled");
    }

    function _drainMidday() internal {
        _fulfillPending();
        for (uint256 i = 0; i < 100; i++) {
            (bool ok, ) = address(game).call(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (!ok) break;
        }
    }

    /// @dev Cross the day boundary and run the whole advance chain to the day seal.
    function _runFullDay() internal {
        simTime += 1 days + 1;
        vm.warp(simTime);
        for (uint256 i = 0; i < 300; i++) {
            _fulfillPending();
            (bool ok, ) = address(game).call(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (!ok) break;
        }
    }

    function _driveToJackpotPhase() internal {
        uint256 stalledDays;
        for (uint256 i = 0; i < 4000; i++) {
            require(!game.gameOver(), "harness: gameOver before jackpot phase");
            if (game.jackpotPhase()) return;
            _fulfillPending();
            (bool ok, ) = address(game).call(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (!ok) {
                simTime += 1 days + 1;
                vm.warp(simTime);
                // Cross the target after 4+ purchase days: even slow targets must
                // select the three-day schedule (counter 0 -> 1 -> 2 -> 3).
                unchecked {
                    ++stalledDays;
                }
                if (stalledDays >= 5) {
                    _seedNextPrizePool(49.9 ether);
                }
                _buyTickets();
            }
        }
        revert("harness: did not reach jackpot phase");
    }

    /// @dev Drive to the seal of a purchase phase's last purchase day: lastPurchaseDay
    ///      latched, RNG not yet locked, jackpot phase not yet entered. This is the
    ///      point _sealPurchaseDay (or the same-day turbo latch) has already run —
    ///      opening the ceiling to level + 2 and thereby crossing the (level + 2)
    ///      far-future key — but strictly before the level-promoting RNG request that
    ///      follows on the next day boundary and performs the actual drain. Mirrors
    ///      QuestRetryDoubleRoll's _driveToLastPurchaseDay. Returns the un-promoted
    ///      storage `level` value observed at the seal.
    function _driveToSealedLastPurchaseDay() internal returns (uint24 programLevel) {
        uint256 stalledDays;
        for (uint256 i = 0; i < 4000; i++) {
            require(!game.gameOver(), "harness: gameOver before the seal");
            (uint24 lvl, bool inJackpot, bool lpd, bool rngL, ) = game.purchaseInfo_g1027();
            if (!inJackpot && lpd && !rngL) return lvl;
            _fulfillPending();
            (bool ok, ) = address(game).call(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (!ok) {
                simTime += 1 days + 1;
                vm.warp(simTime);
                unchecked {
                    ++stalledDays;
                }
                if (stalledDays >= 5) {
                    _seedNextPrizePool(49.9 ether);
                }
                _buyTickets();
            }
        }
        revert("harness: did not reach the last-purchase-day seal");
    }

    function _drainUntilUnlocked() internal {
        for (uint256 i = 0; i < 200; i++) {
            if (!game.rngLocked()) return;
            _fulfillPending();
            (bool ok, ) = address(game).call(
                abi.encodeWithSignature("mineRun(uint32)", uint32(0))
            );
            if (!ok) return;
        }
    }

    /// @dev _levelPrizePool(lvl) — the mapping sits at slot 23; _levelPrizePool(L) is the
    ///      target the level-(L+1) pool must exceed.
    function _levelPrizePool(uint24 lvl) internal view returns (uint256) {
        uint256 v = GamePoolSlots.read(address(game), lvl);
        return v < 50 ether ? 50 ether : v;
    }

    /// @dev Seed the live next-pool half (slot 2, low 128 bits) up to targetNext.
    function _seedNextPrizePool(uint256 targetNext) internal {
        uint256 packed = uint256(vm.load(address(game), bytes32(uint256(2))));
        uint256 currentNext = packed & ((uint256(1) << 128) - 1);
        if (currentNext >= targetNext) return;
        vm.store(
            address(game),
            bytes32(uint256(2)),
            bytes32((packed & ~((uint256(1) << 128) - 1)) | targetNext)
        );
    }

    // ---- storage probes ----

    function _readKeyOf(uint24 lvl) internal view returns (uint24) {
        return _ticketWriteSlot() ? lvl : lvl | TICKET_SLOT_BIT;
    }

    function _writeKeyOf(uint24 lvl) internal view returns (uint24) {
        return _ticketWriteSlot() ? lvl | TICKET_SLOT_BIT : lvl;
    }

    /// @dev Authenticate the absolute level before reading its reusable physical root.
    function _queueLen(uint24 key) internal view returns (uint256) {
        return TicketQueueStorage.length(address(game), key);
    }

    /// @dev _owedOf(key, player) >> 8 — the mapping sits at slot 13.
    function _owedOf(
        uint24 key,
        address player
    ) internal view returns (uint256) {
        return uint32(TicketQueueStorage.owed(address(game), key, player) >> 8);
    }

    /// @dev ticketWriteSlot — slot 0, byte 25.
    function _ticketWriteSlot() internal view returns (bool) {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        return ((s0 >> 200) & 1) != 0;
    }

    /// @dev ticketsFullyProcessed — slot 0, byte 24.
    function _ticketsFullyProcessed() internal view returns (bool) {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        return ((s0 >> 192) & 1) != 0;
    }

    /// @dev level — slot 0, bytes [12:15).
    function _level() internal view returns (uint24) {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        return uint24(s0 >> 96);
    }

    /// @dev jackpotCounter — slot 0, byte 16.
    function _jackpotCounter() internal view returns (uint8) {
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        return uint8(s0 >> 128);
    }
}

/// @notice The mid-day swap and terminal-latch scenarios, on the shared harness above.
contract MiddaySwapJackpotCohort is MiddaySwapHarness {
    // ---------------------------------------------------------------------
    // A. Mechanism
    // ---------------------------------------------------------------------

    /// An early-day mid-day request commits the routed jackpot-phase cohort (the global swap
    /// flips its key into the read slot), and the mid-day drain that follows empties BOTH
    /// read keys — the routed cohort at `level` and the award queue at `level + 1` — before
    /// the latch releases.
    function testMiddayRequestCommitsAndDrainsTheRoutedCohort() public {
        vm.pauseGasMetering();
        _driveToJackpotPhase();
        _drainUntilUnlocked();
        _settleIdle();
        assertTrue(game.jackpotPhase(), "harness: must be inside the jackpot phase");
        uint24 L = _level();

        // Award tickets queued at level + 1. Main daily awards now materialize directly into the
        // live level + 1 buffer (95d88f68b) and the miner's own mid-day request may already have
        // committed the day-1 early-bird queue, so stage one queued award entry at level + 1
        // (the queue-path award shape) on the write side.
        TicketQueueStorage.seed(address(game), _writeKeyOf(L + 1), L + 1, address(0xA3A2D), uint80(4) << 8);
        assertGt(
            _queueLen(_writeKeyOf(L + 1)),
            0,
            "reachability: an award entry is queued at level + 1"
        );
        assertTrue(
            _ticketsFullyProcessed(),
            "reachability: the sealed day leaves the read slot drained"
        );

        // A jackpot-phase buy routes to `level` (_activeTicketLevel), into the write slot.
        _buyTickets();
        uint24 cohortKey = _writeKeyOf(L);
        assertGt(_queueLen(cohortKey), 0, "harness: the cohort must stage at the current level");

        bool parityBefore = _ticketWriteSlot();
        require(_middayRequest(), "harness: the early-day mid-day flip must fire");
        assertTrue(
            _ticketWriteSlot() != parityBefore,
            "the mid-day request must flip the global ticket buffer"
        );
        assertEq(
            _readKeyOf(L),
            cohortKey,
            "the flip re-points the routed cohort into the READ slot"
        );

        _drainMidday();
        assertEq(_queueLen(_readKeyOf(L)), 0, "the mid-day drain clears the routed level");
        assertEq(_queueLen(_readKeyOf(L + 1)), 0, "and the award queue at level + 1");
        assertTrue(
            _ticketsFullyProcessed(),
            "the latch releases only once both read keys are empty"
        );
    }

    // ---------------------------------------------------------------------
    // B. Regression: the penultimate-day request
    // ---------------------------------------------------------------------

    /// ONE permissionless mid-day request on the penultimate jackpot day — the original
    /// defect's trigger: the probe hardcoded level + 1, the swap flipped the routed cohort
    /// out of reach, the final day's swap flipped it further, and the transition retired the
    /// level's keys for good. The windowed sweep drains every committed key, so nothing
    /// strands.
    function testSingleMiddayRequestOnThePenultimateJackpotDayStrandsTheCohort() public {
        vm.pauseGasMetering();
        (uint24 L, uint256 priceWei, ) = _runJackpotPhase(
            PENULTIMATE_DAY_COUNTER,
            MODE_DRAIN_SAME_DAY,
            true
        );

        uint256 strandedA = _queueLen(L);
        uint256 strandedB = _queueLen(L | TICKET_SLOT_BIT);
        uint256 owedA = _owedOf(L, buyer);
        uint256 owedB = _owedOf(L | TICKET_SLOT_BIT, buyer);

        emit log_named_uint("stranded queue addresses (slot A)", strandedA);
        emit log_named_uint("stranded queue addresses (slot B)", strandedB);
        emit log_named_uint("buyer entries owed (slot A)", owedA);
        emit log_named_uint("buyer entries owed (slot B)", owedB);
        emit log_named_uint("whole-ticket price at the level (wei)", priceWei);
        emit log_named_uint(
            "buyer face value stranded (wei)",
            ((owedA + owedB) * priceWei) / 4
        );

        assertEq(
            strandedA + strandedB,
            0,
            "no paid cohort may strand at the finished level after the transition"
        );
    }

    // ---------------------------------------------------------------------
    // C. Control
    // ---------------------------------------------------------------------

    /// The identical drive with the mid-day request removed. Every jackpot day's cohort is
    /// picked up by the next daily swap, and the final day routes buys to level + 1 — so
    /// the level's keys end empty.
    function testControlWithoutTheMiddayRequestNothingStrands() public {
        vm.pauseGasMetering();
        (uint24 L, , ) = _runJackpotPhase(MIDDAY_NEVER, MODE_DRAIN_SAME_DAY, true);

        assertEq(
            _queueLen(L),
            0,
            "control: slot A must be empty at the finished level"
        );
        assertEq(
            _queueLen(L | TICKET_SLOT_BIT),
            0,
            "control: slot B must be empty at the finished level"
        );
    }

    // ---------------------------------------------------------------------
    // D. Permanence probe
    // ---------------------------------------------------------------------

    /// Drive the whole NEXT level (purchase phase to target, jackpot phase to transition)
    /// after a penultimate-day mid-day request: nothing may linger at the finished level.
    function testNothingLingersAFurtherFullLevel() public {
        vm.pauseGasMetering();
        (uint24 L, , ) = _runJackpotPhase(
            PENULTIMATE_DAY_COUNTER,
            MODE_DRAIN_SAME_DAY,
            true
        );

        // A whole further level: purchase phase to target, then its jackpot phase out.
        for (uint256 i = 0; i < 60 && _level() <= L + 1; i++) {
            if (!game.jackpotPhase()) {
                _seedNextPrizePool(500 ether);
            }
            _buyTickets();
            _runFullDay();
            if (game.gameOver()) break;
        }

        assertGt(_level(), L, "harness: the game must have moved past the level");
        assertEq(
            _queueLen(L) + _queueLen(L | TICKET_SLOT_BIT),
            0,
            "no queue entries may remain at the retired level"
        );
        assertEq(
            _owedOf(L, buyer) + _owedOf(L | TICKET_SLOT_BIT, buyer),
            0,
            "no owed entries may remain at the retired level"
        );
    }

    // ---------------------------------------------------------------------
    // E. An earlier jackpot day
    // ---------------------------------------------------------------------

    /// A request on the FIRST jackpot day (counter == 1): the cohort resolves and nothing
    /// strands at the level once the phase runs out.
    function testMiddayRequestOnTheFirstJackpotDayStrandsNothing() public {
        vm.pauseGasMetering();
        (uint24 L, uint256 priceWei, bool swapped) = _runJackpotPhase(
            1,
            MODE_DRAIN_SAME_DAY,
            true
        );
        assertTrue(swapped, "harness: an early-day request must commit the buffer");

        uint256 stranded = _queueLen(L) + _queueLen(L | TICKET_SLOT_BIT);
        uint256 owed = _owedOf(L, buyer) +
            _owedOf(L | TICKET_SLOT_BIT, buyer);
        emit log_named_uint("first-day: stranded addresses", stranded);
        emit log_named_uint("first-day: buyer entries owed", owed);
        emit log_named_uint(
            "first-day: buyer face value stranded (wei)",
            (owed * priceWei) / 4
        );

        assertEq(
            stranded,
            0,
            "an early-day mid-day request must not strand the cohort"
        );
    }

    // ---------------------------------------------------------------------
    // F. Penultimate-day request, word never arrives (promotion crossing)
    // ---------------------------------------------------------------------

    /// The mid-day request fires on the penultimate day, buys land after it, and its word
    /// NEVER arrives that day. The next (final) morning the stalled request is promoted to
    /// the daily request. Every cohort — pre-request, stall-window, and award queue — must
    /// still materialize; nothing may strand past the transition.
    function testPenultimateStalledWordPromotionStrandsNothing() public {
        vm.pauseGasMetering();
        (uint24 L, uint256 priceWei, ) = _runJackpotPhase(
            PENULTIMATE_DAY_COUNTER,
            MODE_CROSS_PROMOTED,
            true
        );

        uint256 stranded = _queueLen(L) + _queueLen(L | TICKET_SLOT_BIT);
        uint256 owed = _owedOf(L, buyer) +
            _owedOf(L | TICKET_SLOT_BIT, buyer);
        emit log_named_uint("promotion: stranded addresses", stranded);
        emit log_named_uint("promotion: buyer entries owed", owed);
        emit log_named_uint(
            "promotion: buyer face value stranded (wei)",
            (owed * priceWei) / 4
        );

        assertEq(
            stranded,
            0,
            "a stalled-word promotion onto the final day must not strand any cohort"
        );
    }

    // ---------------------------------------------------------------------
    // F2. Latched batch crossing a non-final boundary
    // ---------------------------------------------------------------------

    /// A committed mid-day batch (two swaps still ahead) left undrained across the day
    /// boundary: the new-day pre-RNG gate must finish BOTH read keys — the routed cohort at
    /// lvl and the flipped award queue at lvl + 1 — before the daily swap re-points the
    /// read slot. Nothing strands once the phase runs out.
    function testMiddayBatchCrossingTheDayBoundaryStrandsNothing() public {
        vm.pauseGasMetering();
        (uint24 L, uint256 priceWei, bool swapped) = _runJackpotPhase(
            FIRST_DAY_COUNTER,
            MODE_CROSS_FULFILLED,
            true
        );
        assertTrue(swapped, "harness: the non-penultimate flip must fire");

        uint256 stranded = _queueLen(L) + _queueLen(L | TICKET_SLOT_BIT);
        uint256 owed = _owedOf(L, buyer) +
            _owedOf(L | TICKET_SLOT_BIT, buyer);
        emit log_named_uint("crossing: stranded addresses", stranded);
        emit log_named_uint("crossing: buyer entries owed", owed);
        emit log_named_uint(
            "crossing: buyer face value stranded (wei)",
            (owed * priceWei) / 4
        );

        assertEq(
            stranded,
            0,
            "a mid-day batch crossing the day boundary must not strand the cohort"
        );
    }

    // ---------------------------------------------------------------------
    // G. Awards-only request
    // ---------------------------------------------------------------------

    /// No routed buys pending on the request day: the probe finds only the award queue at
    /// level + 1, commits it, and the mid-day drain resolves it. Nothing strands once the
    /// phase runs out.
    function testAwardsOnlyMiddayRequestStrandsNothing() public {
        vm.pauseGasMetering();
        (uint24 L, , bool swapped) = _runJackpotPhase(
            FIRST_DAY_COUNTER,
            MODE_DRAIN_SAME_DAY,
            false
        );
        assertTrue(swapped, "harness: the awards-only flip must fire");

        assertEq(
            _queueLen(L) + _queueLen(L | TICKET_SLOT_BIT),
            0,
            "an awards-only mid-day request must not strand anything at the level"
        );
    }

    // ---------------------------------------------------------------------
    // H. The freeze property
    // ---------------------------------------------------------------------

    /// A buy placed AFTER the mid-day request lands on the write side and stays there
    /// through the whole mid-day drain — the request's word can never reach it — and the
    /// cohort still materializes by the end of the phase (no strand). On a branch, every other
    /// cited writer (purchaseWhalePass, claimWhalePass, redeemFlip, the Vault's purchase through
    /// directAction) stages on the write side after the request and the drain leaves it there;
    /// SDGNRS.claimRedemption is refused before game over. After the phase, a FLIP ticket buy
    /// following a purchase-phase mid-day request meets its pool gate (refused with the target
    /// unmet, admitted over it) and stages on the write side of level + 1.
    function testBuyAfterMiddayRequestIsFrozenOutOfThatWord() public {
        vm.pauseGasMetering();
        _driveToJackpotPhase();
        _drainUntilUnlocked();
        assertTrue(game.jackpotPhase(), "harness: must be inside the jackpot phase");
        uint24 L = _level();

        // Reach a day with two swaps still ahead, buying daily so every day has a cohort.
        for (
            uint256 d = 0;
            d < 12 && _jackpotCounter() != FIRST_DAY_COUNTER;
            d++
        ) {
            _buyTickets();
            _runFullDay();
            require(game.jackpotPhase(), "harness: phase ended before the target day");
        }

        _buyTickets(); // pre-request cohort
        require(_middayRequest(), "harness: the mid-day flip must fire");
        uint24 committedKey = _readKeyOf(L);

        // Post-request buy: must land on the (fresh) write side of the routed level.
        uint24 frozenKey = _writeKeyOf(L);
        uint256 lenBefore = _queueLen(frozenKey);
        uint256 owedBefore = _owedOf(frozenKey, buyer);
        uint256 readOwedBefore = _owedOf(committedKey, buyer);
        _buyTickets();
        uint256 lenAfter = _queueLen(frozenKey);
        uint256 owedAfter = _owedOf(frozenKey, buyer);
        assertGt(lenAfter, lenBefore, "the post-request buy must stage on the write side");
        assertGt(owedAfter, owedBefore, "the post-request buy's entries are owed on the write side");
        assertEq(_owedOf(committedKey, buyer), readOwedBefore, "the post-request buy leaves the read side alone");

        // Every other cited writer, on a branch from here: each stages on the write side, the read
        // side keeps what the request committed, and the mid-day drain leaves the writers' entries
        // at the keys they staged on (a drain that completes may swap parity again, so the keys
        // are fixed before it).
        {
            uint256 branch = vm.snapshotState();
            address[4] memory who = [address(0xB4A2), address(0xB4A3), address(0xB4A4), address(vault)];
            uint24[5] memory wkeys;
            for (uint24 l; l < 5; ++l) wkeys[l] = _writeKeyOf(L + l);
            uint256[4] memory readBefore;
            uint256[4] memory stagedBefore;
            uint256 readLenBefore;
            for (uint256 k; k < 4; ++k) (readBefore[k], stagedBefore[k],, readLenBefore) = _sidesOf(who[k], L);
            uint256 wrote = _otherWritersAfterRequest(true, bytes4(0));
            assertEq(wrote, 15, "every writer landed");
            uint256[4] memory staged;
            uint256[4] memory far;
            for (uint256 k; k < 4; ++k) {
                (uint256 readOwed, uint256 writeOwed, uint256 farOwed, uint256 readLen) = _sidesOf(who[k], L);
                far[k] = farOwed;
                string memory tag = vm.toString(k);
                assertEq(readLen, readLenBefore, string.concat("writer ", tag, ": the read side's queues are unchanged"));
                assertEq(readOwed, readBefore[k], string.concat("writer ", tag, ": nothing new is owed on the read side"));
                assertGt(writeOwed, stagedBefore[k], string.concat("writer ", tag, ": its entries stage on the write side"));
                staged[k] = writeOwed;
            }
            _drainMidday();
            for (uint256 k; k < 4; ++k) {
                uint256 kept;
                for (uint256 l; l < 5; ++l) kept += _owedOf(wkeys[l], who[k]);
                assertEq(kept, staged[k], string.concat("writer ", vm.toString(k), ": the mid-day drain leaves its entries"));
                (,, uint256 farAfter,) = _sidesOf(who[k], L);
                assertEq(farAfter, far[k], string.concat("writer ", vm.toString(k), ": the mid-day drain leaves its far-future entries"));
            }
            assertTrue(vm.revertToStateAndDelete(branch));
        }

        _drainMidday();
        assertEq(
            _queueLen(frozenKey),
            lenAfter,
            "the mid-day drain must never consume the write side: the post-request buy is frozen out of the word"
        );
        assertEq(_owedOf(frozenKey, buyer), owedAfter, "the post-request buy's entries stay owed through the drain");
        // Completing this cohort may request its successor and swap parity again.
        assertEq(_queueLen(committedKey), 0, "while the committed read side fully drains");

        // Run the phase out: the frozen cohort must still materialize (no strand).
        for (uint256 d = 0; d < 12 && game.jackpotPhase(); d++) {
            _runFullDay();
        }
        _runFullDay();
        assertEq(
            _queueLen(L) + _queueLen(L | TICKET_SLOT_BIT),
            0,
            "the post-request cohort must materialize by the end of the phase"
        );

        // The FLIP ticket buy after a purchase-phase mid-day request (GamePurchase._redeemFlipFor):
        // with the prize target unmet its gate refuses; with the pool over the target (seeded, a
        // vm.store) the tickets stage on the write side of level + 1 and the drain leaves them.
        require(!game.jackpotPhase(), "harness: the purchase phase follows");
        _buyTickets();
        require(_middayRequest(), "harness: the purchase-phase flip must fire");
        uint24 next = _level() + 1;
        address flipper = address(0xB4A5);
        _giveWalletId(flipper);
        vm.prank(address(game));
        coin.mintForGame_g152734(flipper, 100_000_000);
        uint256 readLenNext = _queueLen(_readKeyOf(next));
        emit log_named_uint("next pool before the FLIP buy", game.nextPrizePoolView());
        emit log_named_uint("prize target", game.prizePoolTargetView());
        if (game.nextPrizePoolView() <= game.prizePoolTargetView()) {
            vm.prank(flipper);
            (bool okShut, bytes memory errShut) = address(game).call(
                abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(4000)));
            assertFalse(okShut, "the FLIP buy is refused while the prize target is unmet");
            assertEq(bytes4(errShut), E_GATE, "the FLIP buy is refused by its pool gate");
            _seedNextPrizePool(game.prizePoolTargetView() + 25 ether);
        } else {
            // The pool is over the target already: empty the next pool for one attempt (a
            // vm.store), which the gate refuses, then restore it.
            bytes32 poolSlot = bytes32(GameSlots.PRIZE_POOLS_PACKED);
            bytes32 pools = vm.load(address(game), poolSlot);
            vm.store(address(game), poolSlot, bytes32(uint256(pools) & ~((uint256(1) << 128) - 1)));
            vm.prank(flipper);
            (bool okShut, bytes memory errShut) = address(game).call(
                abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(4000)));
            assertFalse(okShut, "the FLIP buy is refused while the prize target is unmet");
            assertEq(bytes4(errShut), E_GATE, "the FLIP buy is refused by its pool gate");
            vm.store(address(game), poolSlot, pools);
        }
        vm.prank(flipper);
        (bool okFlip, bytes memory errFlip) = address(game).call(
            abi.encodeWithSignature("redeemFlip(uint32,uint256)", uint32(0), uint256(4000)));
        if (!okFlip) emit log_named_bytes("redeemFlip refused", errFlip);
        assertTrue(okFlip, "the FLIP buy lands once the pool is over the target");
        uint256 flipStaged = _owedOf(_writeKeyOf(next), flipper);
        assertGt(flipStaged, 0, "the FLIP buy's entries stage on the write side of level + 1");
        assertEq(_owedOf(_readKeyOf(next), flipper), 0, "the FLIP buy owes nothing on the read side");
        assertEq(_queueLen(_readKeyOf(next)), readLenNext, "the FLIP buy leaves the read side's queue alone");
        uint24 flipKey = _writeKeyOf(next);
        _drainMidday();
        assertEq(_owedOf(flipKey, flipper), flipStaged, "the mid-day drain leaves the FLIP buy's entries");
    }

    // ---------------------------------------------------------------------
    // I. The penultimate-day eligibility guard
    // ---------------------------------------------------------------------

    /// On the penultimate day the request is served — the word still resolves pending
    /// lootboxes — but the buffer swap is refused. The sweep's trailing window would
    /// drain a crossing cohort safely either way, but only AFTER the level retired
    /// (drawless); the guard keeps the whole evening cohort together on the write side
    /// for the final request's own commit, which its chain drains before the final draw.
    function testPenultimateDayRequestIsServedWithoutASwap() public {
        vm.pauseGasMetering();
        _driveToJackpotPhase();
        _drainUntilUnlocked();
        assertTrue(game.jackpotPhase(), "harness: must be inside the jackpot phase");

        for (
            uint256 d = 0;
            d < 12 && _jackpotCounter() != PENULTIMATE_DAY_COUNTER;
            d++
        ) {
            _buyTickets();
            _runFullDay();
            require(game.jackpotPhase(), "harness: phase ended before penultimate day");
        }

        _buyTickets();
        bool swapped = _middayRequest();
        assertFalse(swapped, "the penultimate-day request must not flip the buffer");
        assertTrue(
            _ticketsFullyProcessed(),
            "the read window stays drained: no latch, no pending mid-day batch"
        );
    }

    // ---------------------------------------------------------------------
    // J. Turbo-arm crossing
    // ---------------------------------------------------------------------

    /// A latched mid-day batch from a fresh purchase-phase evening crosses the boundary
    /// into a morning whose pool already exceeds the next target — the turbo-arm state.
    /// The promotion cannot swap (read slot busy) and the collapsed same-lock jackpot
    /// phase issues no sentinel swap, so the post-request buys sit on the write side
    /// through the whole collapse. The trailing window keeps naming that level through
    /// the following purchase phase: the next request's swap re-commits them and the
    /// sweep drains them. Nothing strands at the building level's keys.
    function testTurboArmCrossingStrandsNothing() public {
        vm.pauseGasMetering();
        _driveToJackpotPhase();
        _drainUntilUnlocked();
        require(game.jackpotPhase(), "harness: must be inside the jackpot phase");
        uint24 L = _level();

        // Run the jackpot phase out; the transition completes during the last day, so
        // the current sealed day IS purchaseStartDay (tomorrow has purchaseDays == 1).
        for (uint256 d = 0; d < 12 && game.jackpotPhase(); d++) {
            _buyTickets();
            _runFullDay();
        }
        require(!game.jackpotPhase(), "harness: the phase must have transitioned");
        uint24 building = _level() + 1;

        // Fresh-phase evening: pre-request cohort, latched mid-day request, buys after
        // it, and a pool seeded over the next target so tomorrow is turbo-armable.
        _buyTickets();
        require(_middayRequest(), "harness: the purchase-phase flip must fire");
        _buyTickets();
        _seedNextPrizePool(_levelPrizePool(_level()) + 25 ether);

        // Cross without fulfilling: the promotion resolves the stalled request.
        _runPromotedCrossingDay();

        // Run the building level's phase out on its selected one- or three-day schedule.
        for (uint256 d = 0; d < 15 && !(_level() >= building && !game.jackpotPhase()); d++) {
            _buyTickets();
            _runFullDay();
            require(!game.gameOver(), "harness: gameOver before the level completed");
        }
        _runFullDay();

        assertEq(
            _queueLen(building) + _queueLen(building | TICKET_SLOT_BIT),
            0,
            "no cohort may strand at the building level after a turbo-arm crossing"
        );
        assertEq(
            _owedOf(building, buyer) +
                _owedOf(building | TICKET_SLOT_BIT, buyer),
            0,
            "no owed entries may strand at the building level"
        );
    }

    // ---------------------------------------------------------------------
    // M. Terminal two-case entropy
    // ---------------------------------------------------------------------

    /// Purchase-deadline death with working VRF — the normal ending. Thirty game days pass
    /// with the target unmet, so the ending decision fires before the next request's normal
    /// work: the terminal swap commits everything, the FRESH terminal word resolves it in a
    /// single drain, and no window key on either parity survives. Wall time alone never
    /// ends the game, so the logical day is moved thirty-one days past the level's start
    /// instead of grinding thirty live days.
    function testTerminalFreshWordClearsEverythingInOneCohort() public {
        vm.pauseGasMetering();
        (uint24 L, , ) = _runJackpotPhase(MIDDAY_NEVER, MODE_DRAIN_SAME_DAY, true);

        // Purchase phase: queue a live cohort, then age the level past the purchase deadline
        // and let days complete with VRF fully working (every request fulfilled).
        _buyTickets();
        assertGt(
            _queueLen(_writeKeyOf(L + 1)),
            0,
            "harness: the evening cohort must stage on the write side"
        );
        // The target stays unmet through those days: the next pool is empty and the target-met
        // latch is clear (the fixture's own AFKing buyers would otherwise meet the target and
        // promote the level every few days).
        {
            bytes32 poolSlot = bytes32(GameSlots.PRIZE_POOLS_PACKED);
            uint256 pools = uint256(vm.load(address(game), poolSlot));
            vm.store(address(game), poolSlot, bytes32(pools & ~((uint256(1) << 128) - 1)));
            uint256 header = uint256(vm.load(address(game), bytes32(0)));
            vm.store(address(game), bytes32(0), bytes32(header & ~(uint256(0xff) << 136)));
        }
        _setRequestedFixtureDay(game.currentDayView_g542950() + 31);
        for (uint256 d = 0; d < 8 && !game.gameOver(); d++) {
            _runFullDay();
            _fulfillPending();
        }
        assertTrue(game.gameOver(), "harness: the purchase deadline must latch game over");

        _assertPayoutKeyClear(L + 1);
    }

    /// Dead-VRF death — the deterministic ending. A daily request commits a cohort and is
    /// never fulfilled; stall-window buys land on the write side. With nothing delivered for
    /// 14 days the ending runs no draw and no drain: both cohorts stay queued at the payout
    /// key, where the tally counted them, and are claimed as uncreated entries.
    function testTerminalDeadVrfLeavesBothCohortsQueuedForClaims() public {
        vm.pauseGasMetering();
        (uint24 L, , ) = _runJackpotPhase(MIDDAY_NEVER, MODE_DRAIN_SAME_DAY, true);

        // Evening buys -> next day's request fires and swaps them committed; the
        // word never arrives; stall-window buys land on the fresh write side.
        _buyTickets();
        assertGt(
            _queueLen(_writeKeyOf(L + 1)),
            0,
            "harness: the evening cohort must stage on the write side"
        );
        simTime += 1 days + 1;
        vm.warp(simTime);
        for (uint256 i; i < 512 && !game.rngLocked(); ++i) game.mineRun(0);
        require(game.rngLocked(), "harness: the daily request must be in flight");
        // A target met at the evening seal makes this request the level transition. Until
        // the final jackpot request, tickets keep routing to the promoted level L + 1.
        assertEq(_level(), L + 1, "harness: this request must promote L + 1");
        // Stall-window cohort: the daily lock does not block ticket buys (they land
        // on the fresh write buffer), so bypass the checked helper's lock-skip.
        uint256 stallWriteBefore = _owedOf(_writeKeyOf(L + 1), buyer);
        _buyTicketsUnchecked();
        assertGt(
            _owedOf(_writeKeyOf(L + 1), buyer),
            stallWriteBefore,
            "harness: the stall-window cohort must stage on L + 1's write side"
        );
        assertEq(
            _owedOf(L + 2, buyer) + _owedOf((L + 2) | TICKET_SLOT_BIT, buyer),
            0,
            "the transition request must not route the stall-window cohort one level up"
        );

        uint256 owedBefore = _owedOf(L + 1, buyer) + _owedOf((L + 1) | TICKET_SLOT_BIT, buyer);
        assertGt(owedBefore, 0, "harness: the buyer holds queued entries at the payout key");

        // Dead VRF: never fulfill again; past the 14-day window the ending is deterministic.
        for (uint256 i = 0; i < 10 && !game.gameOver(); i++) {
            simTime += 90 days;
            vm.warp(simTime);
            for (uint256 j = 0; j < 40; j++) {
                (bool ok, ) = address(game).call(
                    abi.encodeWithSignature("mineRun(uint32)", uint32(0))
                );
                if (!ok) break;
            }
        }
        assertTrue(game.gameOver(), "harness: dead-VRF death must latch game over");

        assertGt(
            _queueLen(L + 1) + _queueLen((L + 1) | TICKET_SLOT_BIT),
            0,
            "dead ending: no drain, the cohorts stay queued"
        );
        assertEq(
            _owedOf(L + 1, buyer) + _owedOf((L + 1) | TICKET_SLOT_BIT, buyer),
            owedBefore,
            "dead ending: every queued entry is left for its claim"
        );
    }

    /// The deterministic ending latches only when no terminal word exists. A prepaid AFKing balance
    /// of sDGNRS counts toward distributable funds; with a word present it changes nothing, and
    /// with no word the ending takes the dead path whether or not it is funded.
    function testR3ATerminalDrainNoWord() public {
        uint24 L = _toTerminalRequest();
        L;
        uint256 snap = vm.snapshotState();

        // Word present: the terminal request is answered.
        (bytes32 plain, uint256 plainLogs) = _terminalRun(false);
        assertGt(plainLogs, 0, "the terminal draw logged its work");
        bytes32[] memory plainTrail = _trail;
        bytes32[] memory plainHeads = _heads;
        assertTrue(vm.revertToState(snap));
        _fundSdgnrsAfking();
        (bytes32 funded, uint256 fundedLogs) = _terminalRun(false);
        _listDifferences(plainTrail, plainHeads);
        assertEq(fundedLogs, plainLogs, "word present: the funded run logs the same events");
        assertEq(funded, plain, "word present: the same draw, recipients and traits (amount words excepted)");
        for (uint256 i; i < plainHeads.length; ++i) {
            assertTrue(plainHeads[i] != keccak256("DeadVrfPayoutFixed(uint24,uint256,uint256,uint256,uint256)"),
                "word present: the ending does not take the dead path");
        }

        // No word: the request is never answered; past the dead timeout both runs end the same way.
        assertTrue(vm.revertToState(snap));
        (bytes32 deadPlain, uint256 deadPlainLogs) = _terminalRun(true);
        plainTrail = _trail;
        plainHeads = _heads;
        assertTrue(vm.revertToState(snap));
        _fundSdgnrsAfking();
        (bytes32 deadFunded, uint256 deadFundedLogs) = _terminalRun(true);
        _listDifferences(plainTrail, plainHeads);
        assertGt(deadPlainLogs, 0, "the dead ending logged its work");
        bytes32 deadPayout = keccak256("DeadVrfPayoutFixed(uint24,uint256,uint256,uint256,uint256)");
        uint256 deadPlainPayouts;
        uint256 deadFundedPayouts;
        for (uint256 i; i < plainHeads.length; ++i) if (plainHeads[i] == deadPayout) ++deadPlainPayouts;
        for (uint256 i; i < _heads.length; ++i) if (_heads[i] == deadPayout) ++deadFundedPayouts;
        assertGt(deadPlainPayouts, 0, "no word: the ending took the dead path (DeadVrfPayoutFixed)");
        assertGt(deadFundedPayouts, 0, "no word, funded: the ending took the dead path (DeadVrfPayoutFixed)");
        assertEq(deadFundedLogs, deadPlainLogs, "no word: the same events");
        assertEq(deadFunded, deadPlain, "no word: the dead ending is the same with sDGNRS funded (amount words excepted)");
    }

    /// The terminal entry latches the ending before it swaps and sends its request. From that
    /// request until game over (before the word, after it, and between two calls of the drain)
    /// every ticket writer is refused, so the cohort the terminal word resolves is the one the
    /// latch found: the terminal drain and draw match a run with no attempts. Both runs drain in
    /// one-unit calls, so the drain spans several calls.
    function testTerminalWritersClosedFromTheLatch() public {
        uint24 L = _toTerminalRequest();
        uint256 snap = vm.snapshotState();

        // Twin A: no attempts.
        (bytes32 baseline, uint256 baselineLogs, uint256 baselineLeft,) = _finishTerminal(false);
        assertGt(baselineLogs, 0, "the terminal draw logged its work");

        // Twin B: every writer is tried before and after the word, and each is refused.
        assertTrue(vm.revertToState(snap));
        uint256 lenBefore = _queueLen(_writeKeyOf(L + 1)) + _queueLen(_readKeyOf(L + 1));
        uint256 refused = _tryEveryWriter();
        assertEq(refused, 12, "every writer is refused before the word");
        assertEq(
            _queueLen(_writeKeyOf(L + 1)) + _queueLen(_readKeyOf(L + 1)),
            lenBefore,
            "the attempts leave the queues alone"
        );
        _fulfillPending();
        assertEq(_tryEveryWriter(), 12, "every writer is refused after the word");
        (bytes32 attempted, uint256 attemptedLogs, uint256 attemptedLeft, uint256 tries) = _finishTerminal(true);
        emit log_named_uint("writer rounds between two calls of the drain", tries);
        assertGt(tries, 0, "the writers were tried between two calls of the drain");
        assertEq(attemptedLogs, baselineLogs, "the terminal draw logs the same events");
        assertEq(attempted, baseline, "the terminal drain and draw match the no-attempt run");
        assertEq(attemptedLeft, baselineLeft, "the payout key ends in the same state");
        assertTrue(game.gameOver(), "the ending finished");
    }

    // ---------------------------------------------------------------------
    // L. The far-future barrier
    // ---------------------------------------------------------------------

    /// The crossing contract: ordinary purchase dailies keep the next-level far key
    /// unminted for their jackpots. The last-purchase seal opens the ceiling to level + 2
    /// and freezes that key. A fresh mid-day request may drain it after the seal; otherwise
    /// the last-purchase transition must drain it before jackpotPhaseFlag flips. By the jackpot phase
    /// for the promoted level L (= programLevel + 1) is observably active, the
    /// (L + 1) far key must already be WHOLE-drained, and from there on routing never
    /// sends a target <= the (now-near) ceiling back to that far-future key, so it
    /// never holds content again. On a branch, every cited writer (a ticket purchase,
    /// purchaseWhalePass, claimWhalePass, the Vault's purchase through directAction, and
    /// SDGNRS.claimRedemption, refused before game over) runs while the level-promoting request
    /// waits for its word: none writes the far key that word drains, and the key drains whole.
    function testFarFutureBarrierCrossesWholeAndNeverRefills() public {
        vm.pauseGasMetering();

        // Observe the untouched cohort before the ordinary target-met daily request.
        // That request's jackpot must leave it waiting through the last-purchase seal.
        uint24 programLevel = _level();
        uint24 ffKey = (programLevel + 2) | TICKET_FAR_FUTURE_BIT;

        // Non-vacuity: the deploy-time perpetual seeding guarantees far-future
        // content at the crossing key before the transition drains it.
        assertGt(
            _queueLen(ffKey),
            0,
            "reachability: the crossing key must hold content before the target-met request"
        );
        assertEq(_driveToSealedLastPurchaseDay(), programLevel,
            "the last-purchase seal must not promote the purchase level");
        assertGt(_queueLen(ffKey), 0,
            "the ordinary target-met daily jackpot leaves the future pool waiting at its seal");

        // Every cited writer while the level-promoting request waits for its word, on a branch:
        // none writes the far key that word drains, each writes elsewhere, and the key still
        // drains whole before the jackpot phase.
        {
            uint256 branch = vm.snapshotState();
            _buyTickets();
            simTime += 1 days + 1;
            vm.warp(simTime);
            for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
                _fulfillPending();
                (bool okMine,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!okMine) break;
            }
            require(game.rngLocked(), "harness: the level-promoting request is in flight");
            assertEq(_level(), programLevel + 1, "harness: the request promoted the level");
            uint256 ffLen = _queueLen(ffKey);
            address[5] memory who = [buyer, address(0xB4A2), address(0xB4A3), address(0xB4A4), address(vault)];
            uint256[5] memory ffOwed;
            uint256[5] memory elsewhere;
            for (uint256 k; k < 5; ++k) {
                ffOwed[k] = _owedOf(ffKey, who[k]);
                (uint256 r_, uint256 w_, uint256 f_,) = _sidesOf(who[k], programLevel + 1);
                elsewhere[k] = r_ + w_ + f_;
            }
            _buyTicketsUnchecked();
            // The pass writers are refused by the daily lock (refusal only here): only the Vault's
            // purchase lands. Bits by `who` index; the buyer always writes.
            uint256 landed = _otherWritersAfterRequest(false, RNG_LOCKED);
            assertEq(landed, 8, "under the daily lock both pass writers are refused with RngLocked; the Vault lands");
            uint256 wrote = (landed << 1) | 1;
            emit log_named_uint("writers that landed under the daily lock (bit per account)", wrote);
            assertEq(_queueLen(ffKey), ffLen, "no post-request writer adds to the far key the pending word drains");
            for (uint256 k; k < 5; ++k) {
                string memory tag = vm.toString(k);
                assertEq(_owedOf(ffKey, who[k]), ffOwed[k], string.concat("writer ", tag, ": nothing new is owed at the far key"));
                if (wrote & (uint256(1) << k) == 0) continue; // refused under the daily lock
                (uint256 r_, uint256 w_, uint256 f_,) = _sidesOf(who[k], programLevel + 1);
                assertGt(r_ + w_ + f_, elsewhere[k], string.concat("writer ", tag, ": its entries land on other keys"));
            }
            for (uint256 i; i < 300 && !game.jackpotPhase(); ++i) {
                _fulfillPending();
                (bool okMine,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!okMine) break;
            }
            require(game.jackpotPhase(), "harness: the branch reached the jackpot phase");
            assertEq(_queueLen(ffKey), 0, "with the post-request writers, the far key still drains whole");
            assertTrue(vm.revertToStateAndDelete(branch));
        }

        // With no intervening mid-day request, the fresh level-promoting request must
        // still drain that mandatory frozen cohort before entering the jackpot phase.
        for (uint256 d = 0; d < 12 && !game.jackpotPhase(); d++) {
            _buyTickets();
            _runFullDay();
        }
        require(game.jackpotPhase(), "harness: the phase must have transitioned");
        uint24 L = _level();
        assertEq(L, programLevel + 1, "harness: the level must have promoted exactly once");

        assertEq(
            _queueLen(ffKey),
            0,
            "the crossing drain must empty the WHOLE far key before the jackpot phase starts"
        );

        // Drive the following level with daily buys and lootbox purchases (whose award
        // rolls exercise the near-offset routing): the crossed key must never refill.
        for (uint256 i = 0; i < 12 && _level() <= L; i++) {
            if (!game.jackpotPhase()) {
                _seedNextPrizePool(500 ether);
            }
            _buyTickets();
            vm.prank(buyer);
            game.purchaseOrderFor{value: 2 ether}(
                0,
                0,
                BoxOrderLib.boCustom(2 ether),
                bytes32(0),
                MintPaymentKind.DirectEth,
                false
            );
            _runFullDay();
            assertEq(
                _queueLen(ffKey),
                0,
                "a crossed far key must never be written again"
            );
            if (game.gameOver()) break;
        }
        assertGt(_level(), L, "harness: the game must have moved past the level");

        // The barrier moved exactly one level: the NEXT crossing key (L's own seal,
        // one full purchase phase later) drained at the next transition.
        assertEq(
            _queueLen((programLevel + 3) | TICKET_FAR_FUTURE_BIT),
            0,
            "the next level's transition must have crossed the next far key"
        );
    }
}
