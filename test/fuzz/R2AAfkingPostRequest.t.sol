// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {AutoOpenCursorRing} from "./AutoOpenCursorRing.t.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @dev The Craps table's player doors, by their account-keyed signatures.
interface ICrapsDoors {
    function applyCrapsPasses(uint32 id, uint24 startDay, uint8 count, bool high, uint32 chips) external;
    function buyFutureCrapsDays(uint32 id, uint24 startDay, uint8 count, bool high, uint32 chips) external;
    function donate(bool custom, uint256 index, uint24 granules) external returns (uint256);
    function enterBattle(uint32 id, uint64 slot, uint32 chips, uint16 multiple) external returns (uint256);
    function playCraps(uint32 id, uint32 chips, uint16 multiple) external returns (uint256);
    function throwCraps(uint32 id, uint256 period, uint32 chips, uint16 multiple) external returns (uint256);
    function upgradeDayWindows(uint32 id, uint24 day, uint8 periodMask) external returns (uint256);
}

/// @title R2AAfkingPostRequest -- player writes after a request leave the AFKing selections alone.
/// @notice The Vault owner's direct route cannot pause the Vault's seat while a stamped cohort is
///         unopened or a daily request is out, and streak writes by members (a claim, a purchase
///         that completes a quest) touch only the checkpoint and streak fields of their lane, so the
///         stamped cohort's opening, every day's openings of the watched subscribers and every
///         day's subscriber draw match a run without them. A day's openings are the Game's
///         `LootBoxOpened`, `LootBoxReward`, `BoxSpin`, `TraitsGenerated` and `SubDrawWon` records,
///         and the anonymous `EntryTraitsRevealed` records, that name a watched subscriber; every
///         day has some, and each day ends sealed.
contract R2AAfkingPostRequest is AutoOpenCursorRing {
    bytes32 private constant SUB_DRAW_WON = keccak256("SubDrawWon(uint32,uint24,uint24,uint256)");
    bytes32 private constant LOOTBOX_OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant LOOTBOX_REWARD = keccak256("LootBoxReward(uint32,uint8,uint256,uint256)");
    bytes32 private constant BOX_SPIN = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
    bytes32 private constant TRAITS = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes4 private constant RNG_LOCKED = bytes4(keccak256("RngLocked()"));
    uint256 private constant STREAK_FIELDS = (((uint256(1) << 22) - 1) << 46) | (uint256(0xffff) << 69);
    uint32 private constant VAULT_ID = 1;

    uint256 private now_;
    bool private enrolled;
    // Streak writes by the member in the acting run: windows acted in, purchases that landed, and
    // windows where the member's own claim or purchase moved the checkpoint or streak fields.
    uint256 private streakWindows;
    uint256 private streakBuysLanded;
    uint256 private streakMoved;
    // Subscribers whose daily openings are compared.
    uint32[] private watched;

    struct Outcome {
        bytes32 openDigest;
        uint256 opened;
        bytes32 drawDigest;
        uint256 draws;
        bytes32[] dayDigest;
        uint256[] dayRecords;
        uint256[] dayDraws;
        uint256 changed;
    }

    // ------------------------------------------------------------------------------------------
    // Vault pause through the owner's direct route
    // ------------------------------------------------------------------------------------------

    /// With the Vault's box stamped and unopened, and again after each of the next daily requests
    /// and their words, the pause is refused; the cohort opens exactly as in a run without the
    /// attempt and the subscriber draws name the same winners with the same prizes.
    function test_VaultPauseIsRefusedWhileACohortIsPendingAndAfterTheRequest() public {
        _fundPool(address(vault), 80 ether);
        address[] memory subs = _stampSealedOpenableSubs(3);
        assertTrue(GameSlotKeys.afkingBoxPending(address(game), VAULT_ID), "the Vault's stamped box is pending");
        assertTrue(_protocolFlags() & 1 != 0, "the Vault's purchase bit is set");
        watched.push(VAULT_ID);
        for (uint256 i; i < subs.length; ++i) watched.push(game.walletIdOf_g3120(subs[i]));
        now_ = vm.getBlockTimestamp();
        uint256 flagsBefore = _protocolFlags();
        uint256 snap = vm.snapshotState();

        Outcome memory a = _scenario(MODE_NONE, address(0), 0);

        assertTrue(vm.revertToState(snap));
        now_ = vm.getBlockTimestamp();
        Outcome memory b = _scenario(MODE_PAUSE, address(0), 0);
        _assertSameOutcome(a, b);
        assertEq(_protocolFlags() & 4, flagsBefore & 4, "the owner-pause bit was never set");
    }

    uint8 private constant MODE_NONE = 0;
    uint8 private constant MODE_PAUSE = 1;
    uint8 private constant MODE_STREAK = 2;
    uint256 private constant DAYS = 5;

    /// @dev Open the stamped cohort, then run DAYS daily cycles (request, word, the day's work),
    ///      acting between the stamp and the opening, after each request and after each word.
    function _scenario(uint8 mode, address member, uint32 memberId) private returns (Outcome memory o) {
        o.dayDigest = new bytes32[](DAYS);
        o.dayRecords = new uint256[](DAYS);
        o.dayDraws = new uint256[](DAYS);
        _act(mode, member, memberId, 0);
        vm.recordLogs();
        o.opened = _openAfkRing();
        o.openDigest = _digest(vm.getRecordedLogs(), bytes32(0));
        for (uint256 d = 1; d <= DAYS; ++d) {
            now_ += 1 days;
            vm.warp(now_);
            vm.recordLogs();
            for (uint256 i; i < 256 && !game.rngLocked(); ++i) {
                _fulfillPending(uint256(keccak256(abi.encode("r2a-mid", d, i))) | 1);
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
            assertTrue(game.rngLocked(), "the daily request is out");
            _fold(o, d - 1, vm.getRecordedLogs());
            // The doors' own records and the word's delivery are not part of the day's openings.
            _act(mode, member, memberId, d * 2);
            _fulfillPending(uint256(keccak256(abi.encode("r2a-word", d))) | 1);
            _act(mode, member, memberId, d * 2 + 1);
            vm.getRecordedLogs();
            vm.recordLogs();
            for (uint256 i; i < 240; ++i) {
                if (_daySealed()) break;
                _fulfillPending(uint256(keccak256(abi.encode("r2a-late", d, i))) | 1);
                (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
                if (!ok) break;
            }
            assertTrue(_daySealed(), "the day ends sealed");
            _fold(o, d - 1, vm.getRecordedLogs());
        }
        o.changed = streakMoved;
    }

    /// @dev Fold the day's records that name a watched subscriber into its digest, and its draws.
    function _fold(Outcome memory o, uint256 day, Vm.Log[] memory logs) private view {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            bytes32 t0 = logs[i].topics[0];
            bool named;
            if (t0 == SUB_DRAW_WON || t0 == LOOTBOX_OPENED || t0 == LOOTBOX_REWARD || t0 == BOX_SPIN || t0 == TRAITS) {
                named = logs[i].topics.length > 1 && _isWatched(uint256(logs[i].topics[1]));
            } else if (logs[i].topics.length == 4 && logs[i].data.length == 32) {
                // EntryTraitsRevealed: each topic is (level << 160) | walletId, or zero.
                for (uint256 q; q < 4 && !named; ++q) {
                    uint256 t = uint256(logs[i].topics[q]);
                    named = t >> 160 != 0 && t >> 184 == 0 && (t >> 32) & ((uint256(1) << 128) - 1) == 0
                        && _isWatched(uint32(t));
                }
            }
            if (!named) continue;
            o.dayDigest[day] = keccak256(abi.encode(o.dayDigest[day], logs[i].topics, logs[i].data));
            ++o.dayRecords[day];
            if (t0 == SUB_DRAW_WON) {
                o.drawDigest = keccak256(abi.encode(o.drawDigest, logs[i].topics, logs[i].data));
                ++o.draws;
                ++o.dayDraws[day];
            }
        }
    }

    function _isWatched(uint256 id) private view returns (bool) {
        for (uint256 k; k < watched.length; ++k) if (watched[k] == id) return true;
        return false;
    }

    function _assertSameOutcome(Outcome memory a, Outcome memory b) private {
        assertGt(a.opened, 0, "the stamped cohort opened boxes");
        assertEq(b.opened, a.opened, "the stamped cohort opens the same number of boxes");
        assertEq(b.openDigest, a.openDigest, "the stamped cohort opens the same");
        assertGt(a.draws, 0, "the days drew subscriber winners");
        assertEq(b.draws, a.draws, "same number of subscriber draws");
        assertEq(b.drawDigest, a.drawDigest, "the subscriber draws name the same winners and prizes");
        for (uint256 d; d < DAYS; ++d) {
            emit log_named_uint("day", d + 1);
            emit log_named_uint("watched records", a.dayRecords[d]);
            emit log_named_uint("subscriber draws", a.dayDraws[d]);
            assertGt(a.dayRecords[d], 0, "the day opened boxes for the watched subscribers");
            assertEq(b.dayRecords[d], a.dayRecords[d], "the day's watched records: same count");
            assertEq(b.dayDigest[d], a.dayDigest[d], "the day's openings of the watched subscribers match");
            assertEq(b.dayDraws[d], a.dayDraws[d], "the day's draws: same count");
        }
    }

    function _act(uint8 mode, address member, uint32 memberId, uint256 round) private {
        if (mode == MODE_PAUSE) _pauseRefused();
        else if (mode == MODE_STREAK) {
            _streakWrites(member, memberId, round);
            _registrationsAndApprovals(member, memberId, round);
        }
    }

    /// @dev The Vault's own pause (subscribe with quantity zero) through the owner's direct route.
    function _pauseRefused() private {
        address owner = ContractAddresses.CREATOR;
        DegenerusVaultShare token = ownerGovernance.dgve();
        if (!enrolled) {
            uint256 amount = token.balanceOf(owner);
            vm.startPrank(owner);
            token.approve(address(ownerGovernance), amount);
            ownerGovernance.deposit(amount, address(0));
            vm.stopPrank();
            vm.roll(vm.getBlockNumber() + 1);
            enrolled = true;
        }
        address[] memory owners = new address[](1);
        owners[0] = owner;
        bytes memory pause = abi.encodeWithSignature("subscribe(uint32,bool,uint8,uint256)", uint32(0), false, uint8(0), uint256(0));
        bytes memory action = abi.encodeCall(vault.playerAction, (address(game), pause, 0));
        uint256 flags = _protocolFlags();
        vm.prank(owner);
        (bool ok, bytes memory err) = address(ownerGovernance).call(abi.encodeCall(ownerGovernance.directAction, (action, owners)));
        assertFalse(ok, "the pause is refused");
        assertEq(bytes4(err), RNG_LOCKED, "it is refused by the lock on the member set");
        assertEq(_protocolFlags(), flags, "the protocol flags are unchanged");
    }

    // ------------------------------------------------------------------------------------------
    // Streak writes
    // ------------------------------------------------------------------------------------------

    /// A claim and a quest-completing purchase by a member between the stamp and the opening, and
    /// between each request and its draw, change only the member's checkpoint and streak fields;
    /// the stamped cohort's opening, the openings of every day of the subscriber no door acts for,
    /// and every day's draws are those of a run without them. Ten fresh registrations, an operator approval
    /// toggle and twenty-one writers acting for the member are called between the same points; which of
    /// the writers land, and which are refused in every window, is pinned in `_pinnedOutcome`.
    function test_StreakWritesBetweenRequestAndDrawKeepOpeningsAndWinner() public {
        address[] memory subs = _stampSealedOpenableSubs(3);
        otherMember = subs[1];
        otherMemberId = game.walletIdOf_g3120(subs[1]);
        // The acting member's own purchases add boxes of its own, and the second subscriber buys a
        // deity pass and receives Craps comps through the doors, so the watched subscriber is the
        // third, which no door acts for.
        watched.push(game.walletIdOf_g3120(subs[2]));
        // Two deities for the boon door: one gives after each request, the other after each word,
        // so no deity reuses a day's slot.
        deity = address(0xDE17);
        deity2 = address(0xDE18);
        vm.deal(deity, 500 ether);
        vm.deal(deity2, 500 ether);
        vm.prank(deity);
        game.purchaseDeityPass{value: 200 ether}(0, 9, bytes32(0));
        vm.prank(deity2);
        game.purchaseDeityPass{value: 200 ether}(0, 13, bytes32(0));
        now_ = vm.getBlockTimestamp();
        dayZero = crapsBattle.currentDayIndex();
        uint32 memberId = game.walletIdOf_g3120(subs[0]);
        uint256 snap = vm.snapshotState();

        Outcome memory a = _scenario(MODE_NONE, subs[0], memberId);
        assertTrue(vm.revertToState(snap));
        now_ = vm.getBlockTimestamp();
        streakWindows = 0;
        streakBuysLanded = 0;
        streakMoved = 0;
        Outcome memory b = _scenario(MODE_STREAK, subs[0], memberId);

        assertEq(streakWindows, 2 * DAYS + 1, "the member acted at the stamp and at every request and word");
        assertEq(streakBuysLanded, streakWindows, "the member's purchase landed in every window");
        _assertDoorOutcomes();
        assertGt(b.changed, 0, "the member's own claim or purchase moved the checkpoint and streak fields");
        _assertSameOutcome(a, b);
    }

    /// @dev Ten fresh addresses register through paid entries and the member toggles an operator
    ///      approval: neither feeds a selection of the day.
    function _registrationsAndApprovals(address member, uint32 memberId, uint256 round) private {
        uint256 before = uint256(vm.load(address(game), bytes32(GameSlots.WALLETS)));
        for (uint256 i; i < 10; ++i) {
            address fresh = address(uint160(0xFE5A0000 + round * 100 + i));
            vm.deal(fresh, 2 ether);
            vm.prank(fresh);
            (bool ok,) = address(game).call{value: 1.01 ether}(abi.encodeWithSignature(
                "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)",
                uint32(0), uint256(400), uint256(0), bytes32(0), uint8(0), false));
            assertTrue(ok, "a fresh address's paid entry lands");
        }
        assertGt(uint256(vm.load(address(game), bytes32(GameSlots.WALLETS))), before, "fresh wallets registered");
        vm.prank(member);
        game.setOperatorApproval(memberId, address(0x0B3A70E), true);
        vm.prank(member);
        game.setOperatorApproval(memberId, address(0x0B3A70E), false);
        vm.getRecordedLogs();
    }

    function _streakWrites(address member, uint32 memberId, uint256 round) private {
        (uint256 before,) = GameSlotKeys.subLane(address(game), memberId);
        uint32[] memory ids = new uint32[](1);
        ids[0] = memberId;
        vm.prank(member);
        game.claimAfkingFlip(ids);
        vm.deal(member, member.balance + 5 ether);
        vm.prank(member);
        (bool ok, bytes memory err) = address(game).call{value: 1.01 ether}(abi.encodeCall(
            game.purchaseOrderFor,
            (uint32(0), uint256(400), BoxOrderLib.boCustomFloor(0), bytes32(0), MintPaymentKind.DirectEth, false)));
        if (!ok) emit log_named_bytes("the purchase reverted with", err);
        vm.getRecordedLogs();
        (uint256 after_,) = GameSlotKeys.subLane(address(game), memberId);
        ++streakWindows;
        if (ok) ++streakBuysLanded;
        // Only the checkpoint day and the streak may move, and the change is the member's own.
        if ((after_ & STREAK_FIELDS) != (before & STREAK_FIELDS)) ++streakMoved;
        assertEq(after_ & ~STREAK_FIELDS, before & ~STREAK_FIELDS, "other lane fields are untouched");
        _doors(member, memberId, round);
        (uint256 end,) = GameSlotKeys.subLane(address(game), memberId);
        assertEq(end & ~STREAK_FIELDS, before & ~STREAK_FIELDS, "the doors left the other lane fields untouched");
    }

    // ------------------------------------------------------------------------------------------
    // The streak-hook writers, each acting for the member
    // ------------------------------------------------------------------------------------------

    uint256 private constant DOORS = 21;
    uint256 private constant ROUNDS = 2 * DAYS + 2;
    bytes4 private constant LANDED = bytes4(0);
    bytes4 private constant UNPINNED = bytes4(0xdeadbeef);
    bytes4 private constant NO_EFFECT = bytes4(0x00000002);

    // Outcome of every door in every window of the streak run: a landed call, or its refusal selector.
    bytes4[DOORS][ROUNDS] private doorOutcome;
    address private deity;
    address private deity2;
    uint24 private dayZero;
    address private otherMember;
    uint32 private otherMemberId;

    /// @dev One door call. It counts as landed only when the called contract logs a record of it;
    ///      a call that succeeds with no record of its own is NO_EFFECT.
    function _try(address from, address to, uint256 value, bytes memory data) private returns (bytes4 sel) {
        vm.recordLogs();
        vm.prank(from);
        (bool ok, bytes memory err) = to.call{value: value}(data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!ok) return err.length >= 4 ? bytes4(err) : bytes4(0x00000001);
        for (uint256 i; i < logs.length; ++i) if (logs[i].emitter == to) return LANDED;
        return NO_EFFECT;
    }

    function _doors(address member, uint32 id, uint256 round) private {
        vm.deal(member, member.balance + 600 ether);
        vm.prank(address(game));
        coin.mintForGame_g152734(member, 100_000 ether);
        uint24 today = crapsBattle.currentDayIndex();
        bytes4[DOORS] memory out;
        // Each window reserves its own future day, so no window meets a seat an earlier one took.
        out[0] = _try(member, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).buyFutureCrapsDays, (id, uint24(dayZero + 2 + round), 1, false, uint32(0))));
        out[1] = _try(member, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).donate, (false, 0, uint24(1))));
        out[2] = _try(member, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).enterBattle, (id, uint64(0), uint32(0), uint16(1))));
        out[3] = _try(member, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).playCraps, (id, uint32(0), uint16(1))));
        out[4] = _try(member, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).throwCraps, (id, 0, uint32(0), uint16(1))));
        out[5] = _try(member, address(crapsBattle), 0, abi.encodeCall(ICrapsDoors(address(crapsBattle)).upgradeDayWindows, (id, today, uint8(1))));
        out[6] = _try(member, address(game), 0.005 ether, abi.encodeCall(game.betDegenerette, (id, 0, uint128(0.005 ether), 1, 0)));
        out[7] = _try(member, address(game), 0, abi.encodeCall(game.claimFoilMatch, (id, uint256(today), 0)));
        {
            uint32[] memory ids = new uint32[](1);
            uint24[] memory days_ = new uint24[](1);
            uint8[] memory idx = new uint8[](1);
            ids[0] = id;
            days_[0] = today;
            out[8] = _try(member, address(game), 0, abi.encodeCall(game.claimFoilMatchMany, (ids, days_, idx)));
        }
        address giver = round % 2 == 0 ? deity : deity2;
        out[9] = _try(giver, address(game), 0, abi.encodeCall(game.giveBoon, (game.walletIdOf_g3120(giver), id, 0)));
        vm.deal(otherMember, otherMember.balance + 300 ether);
        out[10] = _try(otherMember, address(game), 200 ether, abi.encodeCall(game.purchaseDeityPass, (otherMemberId, uint8(12), bytes32(0))));
        out[11] = _try(member, address(game), 10 ether, abi.encodeCall(game.purchaseLazyPass, (id, bytes32(0))));
        out[12] = _try(member, address(game), 100 ether, abi.encodeCall(game.purchaseWhalePass, (id, 1, bytes32(0))));
        out[13] = _try(member, address(game), 0, abi.encodeCall(game.redeemFlip, (id, 400)));
        {
            uint32[] memory subs = new uint32[](1);
            subs[0] = id;
            out[14] = _try(member, address(affiliate), 0, abi.encodeCall(affiliate.claim, (subs)));
        }
        out[15] = _try(member, address(coin), 0, abi.encodeCall(coin.decimatorBurn, (id, 100 ether, uint32(0))));
        out[16] = _try(member, address(coinflip), 0, abi.encodeCall(coinflip.playCoinflip, (id, 1_000)));
        out[17] = _try(member, address(parimutuel), 0, abi.encodeCall(parimutuel.placeBet, (id, true)));
        out[18] = _try(member, address(sdgnrs), 0, abi.encodeCall(sdgnrs.claimRedemption, (id, uint32(0))));
        {
            uint256[] memory codes = new uint256[](1);
            codes[0] = uint256(otherMemberId) | (uint256(2) << 160) | (uint256(dayZero + 3 + round) << 176) | (uint256(1) << 200);
            out[19] = _try(ContractAddresses.OWNER_GOVERNANCE, address(vault), 0, abi.encodeCall(vault.crapsComp, (codes)));
        }
        out[20] = _try(ContractAddresses.OWNER_GOVERNANCE, address(vault), 0, abi.encodeCall(vault.crapsCompDonate, (false, 0, uint24(1))));
        for (uint256 d; d < DOORS; ++d) doorOutcome[round][d] = out[d];
        vm.getRecordedLogs();
    }

    /// @dev The pinned outcome of a door in a window: round 0 is the stamp window, even rounds follow a
    ///      daily request and odd rounds follow its word. Zero means the call landed and the called
    ///      contract logged a record of it; NO_EFFECT means it succeeded with no record.
    ///      Landing in every window: 0 (future Craps days), 6 (Degenerette bet), 9 (deity boon),
    ///      12 (whale pass), 16 (coinflip stake), 19 (Vault Craps comp).
    ///      NO_EFFECT in every window: 14 (affiliate claim: the member has nothing to claim).
    ///      Landing in the stamp window only, refused after a request or word by design: 10 (deity
    ///      pass purchase, `RngLocked`), 11 (lazy pass, `PassNotExpired` once the member holds one).
    ///      Refused in every window, so this test witnesses no landing of them (refusal-only):
    ///      1, 2, 4, 20 (`BonusPeriodSpent`: no Craps bonus period in this fixture), 3 (`RngNotReady`
    ///      after a request, `BonusPeriodSpent` at the stamp), 5 (`NoSuchBet` or `BonusPeriodSpent`),
    ///      7, 8 (foil claims: no claimable match at the stamp, `RngLocked` under
    ///      the lock), 13 (`E()`), 15 (`NotDecimatorWindow`), 17 (`MarketClosed`), 18 (`NotResolved`).
    function _pinnedOutcome(uint256 door, uint256 round) private pure returns (bytes4) {
        bool even = round % 2 == 0;
        if (door == 0 || door == 19) return LANDED;
        if (door == 1 || door == 2 || door == 4 || door == 20) return _sel("BonusPeriodSpent()");
        if (door == 3) return round == 0 ? _sel("BonusPeriodSpent()") : _sel("RngNotReady()");
        if (door == 6 || door == 12 || door == 16) return LANDED;
        if (door == 14) return NO_EFFECT;
        if (door == 7) return round == 0 ? _sel("NoClaimableMatch()") : _sel("RngLocked()");
        if (door == 8) return round == 0 ? _sel("StaleBatch()") : _sel("RngLocked()");
        if (door == 9) return LANDED;
        if (door == 10) return round == 0 ? LANDED : _sel("RngLocked()");
        if (door == 11) return round == 0 ? LANDED : _sel("PassNotExpired()");
        if (door == 13) return _sel("E()");
        if (door == 15) return _sel("NotDecimatorWindow()");
        if (door == 17) return _sel("MarketClosed()");
        if (door == 18) return _sel("NotResolved()");
        return UNPINNED;
    }

    function _sel(string memory sig) private pure returns (bytes4) {
        return bytes4(keccak256(bytes(sig)));
    }

    function _assertDoorOutcomes() private {
        for (uint256 r; r < ROUNDS; ++r) {
            if (r == 1) continue;
            for (uint256 d; d < DOORS; ++d) {
                emit log_named_uint("door", d);
                emit log_named_uint("window", r);
                emit log_named_bytes32("outcome (zero: landed)", bytes32(doorOutcome[r][d]));
            }
        }
        for (uint256 r; r < ROUNDS; ++r) {
            if (r == 1) continue;
            for (uint256 d; d < DOORS; ++d) {
                if (d == 5) {
                    // Which of its two refusals meets the day ticket depends on the reserved days.
                    bytes4 got = doorOutcome[r][d];
                    assertTrue(got == _sel("NoSuchBet()") || got == _sel("BonusPeriodSpent()"), "door 5 is refused");
                    continue;
                }
                bytes4 want = _pinnedOutcome(d, r);
                if (want != UNPINNED) assertEq(doorOutcome[r][d], want, "the door met its pinned outcome");
            }
        }
    }

    // ------------------------------------------------------------------------------------------

    function _protocolFlags() private view returns (uint256) {
        return uint8(uint256(vm.load(address(game), bytes32(GameSlots.AFKING_PROTOCOL_FLAGS))) >> (8 * GameSlots.AFKING_PROTOCOL_FLAGS_OFFSET));
    }

    function _digest(Vm.Log[] memory logs, bytes32 seed) private view returns (bytes32 digest) {
        digest = seed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game)) continue;
            digest = keccak256(abi.encode(digest, logs[i].topics, logs[i].data));
        }
    }
}
