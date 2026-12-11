// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {GlamsterdamReprice} from "./GlamsterdamReprice.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlots, CrapsSlots} from "./GameSlots.sol";
import {PeripheralSlots} from "./PeripheralSlots.sol";

/// @notice Storage-content declarations for the pessimal gas figures, shared by the gas probes.
///         A slot declared never empty has its first write priced as a change of a nonzero value
///         instead of a write into an empty slot. Three kinds:
///         - A (genesis sticky): nonzero once deployment and wiring are complete, and no code path
///           stores a zero word. Declared for every probed unit.
///         - B (unit precondition): may be zero in general, but the unit cannot reach its write
///           while it is. Declared only by the unit families whose guard holds.
///         - F (first write only): empty only until its first write of the game. Declared for the
///           steady figure only; the first-write figure prices it from empty.
///         A declared slot the recorded run found empty is priced from empty (the fixture holds a
///         state the declaration does not cover) and counted in `declared_found_empty`.
///         Slot numbers come from the pinned constants in GameSlots (StorageSlotPins.t.sol) and
///         PeripheralSlots (scripts/layout/check_peripheral_layouts.py, StorageSlotPins.t.sol).
abstract contract GasDeclarations is Test {
    uint8 internal constant DECL_A = 1;
    uint8 internal constant DECL_B = 2;
    uint8 internal constant DECL_F = 3;


    address[] private _strictAccount;
    bytes32[] private _strictSlot;
    address[] private _declAccount;
    bytes32[] private _declSlot;
    uint8[] private _declKind;
    address[] private _existAccount;
    /// @dev When set, the repricing also computes the funded figures: a slot of this account written
    ///      inside the first value call to it is priced as found, since the call is admitted at its
    ///      forwarded gas.
    address internal _fundingCallee;

    /// @dev Names a slot that holds a nonzero value whenever the probed units run; the repricing
    ///      refuses the claim if the recorded run found it empty. Each call site states, from the
    ///      contract code, why the slot cannot be empty there.
    function _neverEmpty(address account, bytes32 slot) internal {
        _strictAccount.push(account);
        _strictSlot.push(slot);
    }

    /// @dev A family declaration (kind B or F) for the units probed after it.
    function _declare(address account, bytes32 slot, uint8 kind) internal {
        _declAccount.push(account);
        _declSlot.push(slot);
        _declKind.push(kind);
    }

    /// @dev Ends the family declarations, so a later unit in the same test is priced without them.
    function _clearDeclarations() internal {
        delete _declAccount;
        delete _declSlot;
        delete _declKind;
        _fundingCallee = address(0);
    }

    /// @dev Names a codeless account that exists whenever the probed units run, so a value call to
    ///      it is not priced as a new account in the pessimal figures.
    function _alwaysExists(address account) internal {
        _existAccount.push(account);
    }

    /// @dev Ends the existing-account declarations.
    function _clearExisting() internal {
        delete _existAccount;
    }

    function _mapSlot(uint256 key, uint256 slot) internal pure returns (bytes32) {
        return keccak256(abi.encode(key, slot));
    }

    function _arrayData(bytes32 slot) internal pure returns (bytes32) {
        return keccak256(abi.encode(slot));
    }

    function _balancesSlot(uint32 id) internal pure returns (bytes32) {
        return _mapSlot(id, GameSlots.BALANCES_PACKED);
    }

    function _walletElementSlot(uint32 id) internal pure returns (bytes32) {
        return bytes32(uint256(_arrayData(bytes32(GameSlots.WALLETS))) + id);
    }

    /// @dev Slots declared for every probed unit: class A everywhere, and class B slots whose guard
    ///      holds for every live unit, with their F slots for the steady figure.
    function _globalDeclarations()
        internal
        pure
        returns (address[] memory a, bytes32[] memory s, uint8[] memory k)
    {
        uint256 cap = 300;
        a = new address[](cap);
        s = new bytes32[](cap);
        k = new uint8[](cap);
        uint256 n;
        address game = ContractAddresses.GAME;
        // dailyIdx is 1 at construction (the GameFacade constructor); its only other write, in
        // requestDailyRng_g8190, stores a day that function checked equals dailyIdx + 1.
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.DAILY_IDX), DECL_A);
        // rngWordCurrent is declared holding RNG_WORD_WAITING; every write stores WAITING or a
        // word >= 2 (rawFulfillRandomWords).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.RNG_WORD_CURRENT), DECL_A);
        // lastDailyRequestWallDay = _wallDay() >= 1 (the GameFacade constructor and
        // requestDailyRng_g8190; day 1 is the deploy day, GameTimeLib.currentDayIndexAt).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.LAST_DAILY_REQUEST_WALL_DAY), DECL_A);
        // lastDailyCompletedAt = block.timestamp (its declaration, the GameFacade constructor and
        // _certifyRngComplete).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.LAST_DAILY_COMPLETED_AT), DECL_A);
        // vrfCallbackGasLimit is 150,000 from initVrf; the only other writer, the rotation
        // (updateVrfCoordinatorAndSub), needs a nonzero limit (DegenerusAdmin.propose).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.VRF_CALLBACK_GAS_LIMIT), DECL_A);
        // foilSlotRetained is set true in the GameFacade constructor and never assigned again.
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.FOIL_SLOT_RETAINED), DECL_A);
        // ticketGenerationStartBlock = (block.number << 24) | lvl (_markTicketGenerationStart,
        // first called by the GameFacade constructor).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.TICKET_GENERATION_START_BLOCK), DECL_A);
        // _redemptionReserveStored is declared holding 1 and holds amount + 1 after
        // (_setRedemptionReserve).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.REDEMPTION_RESERVE_STORED), DECL_A);
        // levelPrizePool[0]: written in the GameFacade constructor; the only writer stores
        // (lvl + 1) << 128 | amount (_setLevelPrizePool).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.LEVEL_PRIZE_POOL), DECL_A);
        for (uint32 id = 1; id <= 3; ++id) {
            // wallets[1..3]: the GameFacade constructor registers the Vault, sDGNRS and GNRUS
            // with a nonzero owner (_registerWallet); every element writer keeps the low 160 bits
            // (_addHalfPasses, _takeHalfPasses, seizeLoan).
            (a[n], s[n], k[n++]) = (game, _walletElementSlot(id), DECL_A);
            // balancesPacked[1..3] (B for live units): the registration sentinel of 1 wei
            // (_registerWallet) is kept by every debit; only the final sweep zeroes the sinks
            // (_handleFinalSweep, _takeSinkBalance), after which no probed unit runs.
            (a[n], s[n], k[n++]) = (game, _balancesSlot(id), DECL_B);
        }
        // B for live units: prizePoolPendingPacked keeps POOL_PENDING_SENTINEL (the GameFacade
        // constructor, _unfreezePool, _addPrizeContribution); only the terminal setup stores 0
        // (_handleGameOverDrain).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.PRIZE_POOL_PENDING_PACKED), DECL_B);
        // Queue roots: the genesis protocol deities queue levels 1..100 (initProtocolDeity),
        // level 1 on root 1 and levels 2..100 on far-future roots 2..100. A release clears only the
        // length and keeps the occupying level (_releaseTicketQueue); data words are never cleared.
        {
            bytes32 root = _mapSlot(1, GameSlots.TICKET_QUEUE);
            (a[n], s[n], k[n++]) = (game, root, DECL_A);
            (a[n], s[n], k[n++]) = (game, _arrayData(root), DECL_A);
        }
        for (uint256 lvl = 2; lvl <= 100; ++lvl) {
            bytes32 root = _mapSlot(GameSlots.TICKET_FAR_FUTURE_KEY_BIT | lvl, GameSlots.TICKET_QUEUE);
            (a[n], s[n], k[n++]) = (game, root, DECL_A);
            (a[n], s[n], k[n++]) = (game, _arrayData(root), DECL_A);
        }
        // farFutureOwed[1] and [2]: the genesis deities write lanes for levels 2..100 in all 13
        // words (initProtocolDeity); a drained lane stores 0x40000000 (_setEntryOwed) and a top-up
        // 0x80000000 | owed (_queueEntryRangeStridedCore).
        for (uint32 id = 1; id <= 2; ++id) {
            bytes32 base = _mapSlot(id, GameSlots.FAR_FUTURE_OWED);
            for (uint256 w; w < 13; ++w) (a[n], s[n], k[n++]) = (game, bytes32(uint256(base) + w), DECL_A);
        }
        // _afkingEndpointDay (in the subscriber cursor word) is 1 from the GameFacade constructor
        // and is only ever set to a processed day (_runSubscriberWork).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.AFKING_ENDPOINT_DAY), DECL_A);
        // lootboxRngPacked holds lootboxRngThreshold = 1000 from its declaration; the only writer
        // of that field refuses zero (_actionSetLootboxRngThreshold) and every other write masks
        // its own fields.
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.LOOTBOX_RNG_PACKED), DECL_A);
        // F: dailyTicketBudgetsPacked keeps bit 73 in every write (_handleGameOverAdvance,
        // _startDailyEth, _runTicketWork); empty only before its first write.
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.DAILY_TICKET_BUDGETS_PACKED), DECL_F);
        // F: dailyFoilDraw[0..1] are written only with a day stamp (_emitDailyWinningTraits).
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.DAILY_FOIL_DRAW), DECL_F);
        (a[n], s[n], k[n++]) = (game, bytes32(GameSlots.DAILY_FOIL_DRAW + 1), DECL_F);

        address sdgnrs = ContractAddresses.SDGNRS;
        // sDGNRS _openBatch is declared holding 1 and is only ever id + 1
        // (closeRedemptionBatch_g165517).
        (a[n], s[n], k[n++]) = (sdgnrs, bytes32(PeripheralSlots.SD_OPEN_BATCH), DECL_A);
        // _escrowedSupply is stored plus one (its declaration, closeRedemptionBatch_g165517,
        // _submitGamblingClaimFrom, _unwindOpenClaim).
        (a[n], s[n], k[n++]) = (sdgnrs, bytes32(PeripheralSlots.SD_ESCROWED_SUPPLY), DECL_A);
        // centurySupplyCheckpoint = _totalSupply in the sDGNRS constructor; recycleCentury writes
        // only with century >= 1 and sets lastRecycledCentury.
        (a[n], s[n], k[n++]) = (sdgnrs, bytes32(PeripheralSlots.SD_CENTURY_CHECKPOINT), DECL_A);

        // DeityPass _balances of the Vault and sDGNRS: initProtocolDeity mints each its protocol
        // pass; passes are soulbound and leave an account only through seize, which takes them from
        // a borrower's account, and the Vault and sDGNRS never borrow.
        (a[n], s[n], k[n++]) = (ContractAddresses.DEITY_PASS, _mapSlot(uint160(ContractAddresses.VAULT), PeripheralSlots.DP_BALANCES), DECL_A);
        (a[n], s[n], k[n++]) = (ContractAddresses.DEITY_PASS, _mapSlot(uint160(sdgnrs), PeripheralSlots.DP_BALANCES), DECL_A);
        // JackpotBattle: _firstWindowDay is set only in the CrapsBattleCore constructor;
        // _highRollerReserve is 1 from that constructor and only ever = 1 or +=
        // (_settleHighRollerReserve, lockJackpotBattle).
        (a[n], s[n], k[n++]) = (ContractAddresses.JACKPOT_BATTLE, bytes32(CrapsSlots.FIRST_WINDOW_DAY), DECL_A);
        (a[n], s[n], k[n++]) = (ContractAddresses.JACKPOT_BATTLE, bytes32(CrapsSlots.HIGH_ROLLER_RESERVE), DECL_A);
        // Coinflip playerState[GNRUS] first word: the CoinflipCore constructor sets its lastClaim,
        // auto-rebuy start day and initialized flag; initialized is never cleared and lastClaim only
        // advances (_claimCoinflipsInternal).
        (a[n], s[n], k[n++]) = (ContractAddresses.COINFLIP, _mapSlot(3, PeripheralSlots.CF_PLAYER_STATE), DECL_A);
        // Coinflip recordDayFlip is 1 from the CoinflipCore constructor and otherwise a logical
        // day (_stampRecordDay).
        (a[n], s[n], k[n++]) = (ContractAddresses.COINFLIP, bytes32(PeripheralSlots.CF_RECORD_DAY_FLIP), DECL_A);
        // Parimutuel growthSettlement is declared holding 1; the settlement round only advances
        // (runGrowthWork) and the skip writes round + 1 (recordGrowth).
        (a[n], s[n], k[n++]) = (ContractAddresses.PARIMUTUEL, bytes32(PeripheralSlots.PM_GROWTH_SETTLEMENT), DECL_A);
        // Quests root (activeQuestsPacked): the DegenerusQuests constructor stores the level quest
        // and the day-1 pair; every later store keeps a nonzero day and type (_storeActiveQuests,
        // _packQuestRecord).
        (a[n], s[n], k[n++]) = (ContractAddresses.QUESTS, PeripheralSlots.QUESTS_ROOT, DECL_A);
        // F: GNRUS currentLevel holds level + 1 from the first pickCharity.
        (a[n], s[n], k[n++]) = (ContractAddresses.GNRUS, bytes32(PeripheralSlots.GNR_CURRENT_LEVEL), DECL_F);
        // F: WWXRP stores claimable + 1 on every write (creditPrize, _withdrawPrize,
        // _consumePrize); GNRUS's word is empty only before its first credit.
        (a[n], s[n], k[n++]) = (ContractAddresses.WWXRP, _mapSlot(3, PeripheralSlots.WW_CLAIMABLE), DECL_F);
        assembly ("memory-safe") { mstore(a, n) mstore(s, n) mstore(k, n) }
    }

    /// @dev Declarations for a level consolidation consolidating level `lvl` (B unless noted):
    ///      - prizePoolsPacked: consolidation runs only after lastPurchaseDay latched with the next
    ///        pool above its target (_sealPurchaseDay in AdvanceModule).
    ///      - yieldAccumulator: every consolidation adds insuranceSkim and the x00 dump keeps 60%
    ///        (_consolidatePoolsAndRewardJackpots), _distributeYieldSurplus only adds, and only
    ///        game over zeroes it (_handleGameOverDrain); F at the game's first consolidation.
    ///      - DegenerusJackpots lastBafResolvedDay = day >= 1 from the first BAF (beginBafOn,
    ///        markBafSkippedAt), which resolves at level 10; F there.
    ///      - decBattleRounds[k] word 0 for an x00 or x5 round: openedDay is written when the level
    ///        before it starts (a level ending in 99, or in 4 other than 94; the Decimator window
    ///        opening in AdvanceModule), before round k's level consolidates, and the struct is
    ///        never deleted.
    function _declareConsolidation(uint24 lvl) internal {
        address game = ContractAddresses.GAME;
        _declare(game, bytes32(GameSlots.PRIZE_POOLS_PACKED), DECL_B);
        _declare(game, bytes32(GameSlots.YIELD_ACCUMULATOR), lvl > 1 ? DECL_B : DECL_F);
        if (lvl > 10) _declare(ContractAddresses.JACKPOTS, bytes32(PeripheralSlots.JP_LAST_BAF_RESOLVED_DAY), DECL_B);
        else if (lvl == 10) _declare(ContractAddresses.JACKPOTS, bytes32(PeripheralSlots.JP_LAST_BAF_RESOLVED_DAY), DECL_F);
        for (uint24 k = lvl; k <= lvl + 1; ++k) {
            if (k % 100 == 0 || (k % 10 == 5 && k % 100 != 95)) {
                _declare(game, _mapSlot(k, GameSlots.DEC_BATTLE_ROUNDS), DECL_B);
            }
        }
    }

    /// @dev sDGNRS redemption batch words (both parities): a closing or settling batch holds
    ///      tokens (closeRedemptionBatch_g165517 refuses an empty batch; only the open batch's
    ///      game-over unwind, _unwindOpenClaim, lowers them) and its id (written at its first burn,
    ///      _submitGamblingClaimFrom).
    function _declareRedemptionBatches() internal {
        for (uint256 w; w < 4; ++w) _declare(ContractAddresses.SDGNRS, bytes32(PeripheralSlots.SD_BATCHES + w), DECL_B);
    }

    /// @dev The first recorded access to (account, slot) found a nonzero value.
    function _foundNonzero(VmSafe.AccountAccess[] memory acc, address account, bytes32 slot)
        private
        pure
        returns (bool seen, bool nonzero)
    {
        for (uint256 i; i < acc.length; ++i) {
            VmSafe.StorageAccess[] memory sa = acc[i].storageAccesses;
            for (uint256 j; j < sa.length; ++j) {
                if (sa[j].account == account && sa[j].slot == slot) return (true, sa[j].previousValue != bytes32(0));
            }
        }
    }

    /// @dev Reprices with the declarations: the result carries the first-write figures (A and B
    ///      declared) and the steady figures (A, B and F declared).
    function _repriceDeclared(uint256 used, VmSafe.AccountAccess[] memory acc, address target)
        internal
        returns (GlamsterdamReprice.Result memory r)
    {
        (address[] memory la, bytes32[] memory ls, address[] memory sa, bytes32[] memory ss) = _declaredLists(acc);
        r = GlamsterdamReprice.repriceFull(used, acc, target, la, ls, _existAccount);
        if (sa.length != la.length) {
            GlamsterdamReprice.Result memory steady = GlamsterdamReprice.repriceFull(used, acc, target, sa, ss, _existAccount);
            r.steadyOsakaPessimal = steady.osakaPessimal;
            r.steadyGlamsterdamPessimal = steady.glamsterdamPessimal;
        }
        r.fundedGlamsterdamPessimal = r.glamsterdamPessimal;
        r.fundedSteadyGlamsterdamPessimal = r.steadyGlamsterdamPessimal;
        if (_fundingCallee != address(0)) _fundedFigures(r, used, acc, target, la, ls, sa, ss);
    }

    /// @dev The declared slots the recorded run meets nonzero: `la`/`ls` the strict, A and B
    ///      slots (the first-write figure), `sa`/`ss` those plus the F slots (the steady figure).
    function _declaredLists(VmSafe.AccountAccess[] memory acc)
        private
        returns (address[] memory la, bytes32[] memory ls, address[] memory sa, bytes32[] memory ss)
    {
        (address[] memory ga, bytes32[] memory gs, uint8[] memory gk) = _globalDeclarations();
        uint256 total = _strictAccount.length + ga.length + _declAccount.length;
        la = new address[](total);
        ls = new bytes32[](total);
        address[] memory fa = new address[](total);
        bytes32[] memory fs = new bytes32[](total);
        uint256 n;
        uint256 nf;
        uint256 foundEmpty;
        for (uint256 i; i < _strictAccount.length; ++i) (la[n], ls[n++]) = (_strictAccount[i], _strictSlot[i]);
        for (uint256 i; i < ga.length + _declAccount.length; ++i) {
            address a;
            bytes32 s;
            uint8 k;
            if (i < ga.length) {
                (a, s, k) = (ga[i], gs[i], gk[i]);
            } else {
                uint256 j = i - ga.length;
                (a, s, k) = (_declAccount[j], _declSlot[j], _declKind[j]);
            }
            (bool seen, bool nonzero) = _foundNonzero(acc, a, s);
            if (!seen) continue;
            if (!nonzero) {
                ++foundEmpty;
                continue;
            }
            if (k == DECL_F) (fa[nf], fs[nf++]) = (a, s);
            else (la[n], ls[n++]) = (a, s);
        }
        if (foundEmpty != 0) emit log_named_uint("declared_found_empty", foundEmpty);
        assembly ("memory-safe") { mstore(la, n) mstore(ls, n) mstore(fa, nf) mstore(fs, nf) }
        (sa, ss) = _joined(la, ls, fa, fs);
    }

    /// @dev Sets the funded figures of `r`: the first-write (`la`/`ls`) and steady (`sa`/`ss`)
    ///      declarations plus the callee's slots written inside the funding call, priced as found.
    function _fundedFigures(
        GlamsterdamReprice.Result memory r,
        uint256 used,
        VmSafe.AccountAccess[] memory acc,
        address target,
        address[] memory la,
        bytes32[] memory ls,
        address[] memory sa,
        bytes32[] memory ss
    ) private {
        (address[] memory wa, bytes32[] memory ws) = _fundingWritten(acc);
        _logFundingWritten(acc, wa, ws);
        (address[] memory ja, bytes32[] memory js) = _joined(la, ls, wa, ws);
        r.fundedGlamsterdamPessimal = GlamsterdamReprice.repriceFull(used, acc, target, ja, js, _existAccount)
            .glamsterdamPessimal;
        (ja, js) = _joined(sa, ss, wa, ws);
        r.fundedSteadyGlamsterdamPessimal = GlamsterdamReprice.repriceFull(used, acc, target, ja, js, _existAccount)
            .glamsterdamPessimal;
        emit log_named_uint("funded_glamsterdam_pessimal_steady", r.fundedSteadyGlamsterdamPessimal);
        emit log_named_uint("funded_glamsterdam_pessimal_first_write", r.fundedGlamsterdamPessimal);
    }

    function _logFundingWritten(VmSafe.AccountAccess[] memory acc, address[] memory wa, bytes32[] memory ws) private {
        emit log_named_uint("funding_written_declared", wa.length);
        if (!vm.envOr("GLAM_DETAIL", false)) return;
        for (uint256 i; i < wa.length; ++i) {
            emit log_named_address("funding_written_account", wa[i]);
            emit log_named_bytes32("  funding_written_slot", ws[i]);
            emit log_named_bytes32("  funding_written_found", _foundValue(acc, wa[i], ws[i]));
        }
    }

    function _foundValue(VmSafe.AccountAccess[] memory acc, address account, bytes32 slot)
        private
        pure
        returns (bytes32)
    {
        for (uint256 i; i < acc.length; ++i) {
            VmSafe.StorageAccess[] memory sa = acc[i].storageAccesses;
            for (uint256 j; j < sa.length; ++j) {
                if (sa[j].account == account && sa[j].slot == slot) return sa[j].previousValue;
            }
        }
        return bytes32(0);
    }

    /// @dev A record of `callee`'s frame continuing after a call it made (not a new call to it).
    function _resumes(VmSafe.AccountAccess memory a, address callee) private pure returns (bool) {
        return a.account == callee && a.kind == VmSafe.AccountAccessKind.Resume;
    }

    /// @dev The callee's own slots written inside the first value call to `_fundingCallee` (and
    ///      every frame under it) that the recorded run found nonzero, each once. A slot found empty
    ///      is measured from empty already; a slot of any other account, and a slot the callee
    ///      writes in a later call, stay priced from empty.
    function _fundingWritten(VmSafe.AccountAccess[] memory acc)
        private
        view
        returns (address[] memory wa, bytes32[] memory ws)
    {
        address callee = _fundingCallee;
        uint256 i;
        while (i < acc.length && !(acc[i].account == callee && acc[i].kind == VmSafe.AccountAccessKind.Call
            && acc[i].value != 0)) ++i;
        require(i != acc.length, "funding call not recorded");
        uint64 depth = acc[i].depth;
        uint256 end = i + 1;
        while (end < acc.length && (acc[end].depth > depth || _resumes(acc[end], callee))) ++end;
        uint256 count;
        for (uint256 j = i; j < end; ++j) count += acc[j].storageAccesses.length;
        wa = new address[](count);
        ws = new bytes32[](count);
        uint256 n;
        for (uint256 j = i; j < end; ++j) {
            VmSafe.StorageAccess[] memory sa = acc[j].storageAccesses;
            for (uint256 k; k < sa.length; ++k) {
                if (!sa[k].isWrite || sa[k].account != callee) continue;
                (, bool nonzero) = _foundNonzero(acc, callee, sa[k].slot);
                bool seen;
                for (uint256 m; m < n && !seen; ++m) seen = ws[m] == sa[k].slot;
                if (nonzero && !seen) (wa[n], ws[n++]) = (callee, sa[k].slot);
            }
        }
        assembly ("memory-safe") { mstore(wa, n) mstore(ws, n) }
    }

    function _joined(address[] memory xa, bytes32[] memory xs, address[] memory ya, bytes32[] memory ys)
        private
        pure
        returns (address[] memory za, bytes32[] memory zs)
    {
        za = new address[](xa.length + ya.length);
        zs = new bytes32[](xa.length + ya.length);
        for (uint256 i; i < xa.length; ++i) (za[i], zs[i]) = (xa[i], xs[i]);
        for (uint256 i; i < ya.length; ++i) (za[xa.length + i], zs[xa.length + i]) = (ya[i], ys[i]);
    }

    /// @dev Logs the slots the first-write Glamsterdam figure raised (GLAM_DETAIL=true), with the
    ///      mapping parent and key where mapping recording resolves them, under a per-case marker.
    ///      Call while mapping recording is still on.
    function _logRaised(GlamsterdamReprice.Result memory r) internal {
        if (!vm.envOr("GLAM_DETAIL", false)) return;
        emit log_named_uint("raised_case_osaka", r.osakaExec);
        emit log_named_uint("glam_raised_slots", r.glamsterdamPessimalRaised);
        emit log_named_uint("glam_dead_accounts", r.deadAccountsRaised);
        for (uint256 i; i < r.raisedSlot.length; ++i) {
            emit log_named_address("raised_account", r.raisedAccount[i]);
            emit log_named_bytes32("  raised_slot", r.raisedSlot[i]);
            emit log_named_bytes32("  raised_found", r.raisedFound[i]);
            emit log_named_uint("  raised_glamsterdam", r.raisedGlamsterdam[i]);
            (bool found, bytes32 key, bytes32 parent) = vm.getMappingKeyAndParentOf(r.raisedAccount[i], r.raisedSlot[i]);
            if (found) {
                emit log_named_bytes32("  raised_parent", parent);
                emit log_named_bytes32("  raised_key", key);
            }
        }
    }

    /// @dev The unit's pessimal figures fit the bound it is admitted against: Osaka, and the
    ///      Glamsterdam total both in the steady state and on a first write of the game.
    function _assertPessimal(GlamsterdamReprice.Result memory r, uint256 bound) internal pure {
        assertLe(r.osakaPessimal, bound, "pessimal Osaka figure exceeds the bound");
        assertLe(r.steadyGlamsterdamPessimal, bound, "steady pessimal Glamsterdam figure exceeds the bound");
        assertLe(r.glamsterdamPessimal, bound, "first-write pessimal Glamsterdam figure exceeds the bound");
    }

    /// @dev As `_assertPessimal` with the funded Glamsterdam figures: a slot the funding call's
    ///      callee wrote inside that call is priced as found, since the call is admitted at its
    ///      forwarded gas.
    function _assertPessimalFunded(GlamsterdamReprice.Result memory r, uint256 bound) internal pure {
        assertLe(r.osakaPessimal, bound, "pessimal Osaka figure exceeds the bound");
        assertLe(r.fundedSteadyGlamsterdamPessimal, bound, "steady pessimal funded Glamsterdam figure exceeds the bound");
        assertLe(r.fundedGlamsterdamPessimal, bound, "first-write pessimal funded Glamsterdam figure exceeds the bound");
    }

    /// @dev As `_assertPessimal`, with the first-write Glamsterdam figure held to its own bound.
    function _assertPessimalSteady(GlamsterdamReprice.Result memory r, uint256 bound, uint256 firstWriteBound)
        internal
        pure
    {
        assertLe(r.osakaPessimal, bound, "pessimal Osaka figure exceeds the bound");
        assertLe(r.steadyGlamsterdamPessimal, bound, "steady pessimal Glamsterdam figure exceeds the bound");
        assertLe(r.glamsterdamPessimal, firstWriteBound, "first-write pessimal Glamsterdam figure exceeds its bound");
    }
}
