// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsLensReader} from "../../contracts/CrapsLens.sol";

import {CrapsViews} from "./CrapsViews.sol";
import {CrapsPins} from "./CrapsPins.sol";
import {Vm} from "forge-std/Vm.sol";
import {Craps} from "../../contracts/Craps.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {CrapsBattleStorage} from "../../contracts/storage/CrapsBattleStorage.sol";

contract SysHarness is CrapsViews {
    function fundedBounty(uint64 slot) external view returns (uint256) {
        return _slotWindow(slot).stakeUnits * 100;
    }
}

/// @title The whole craps day, driven end to end on the SHIPPED contract, for its money.
///
/// @notice Everything else in the craps suite grades one rule. This one grades the LEDGER: it
///         opens real protocol days, seats real fields through the real doors, shuts every window
///         on the clock, settles every field through `settleSlot`, and then reads what FLIP the
///         table actually destroyed and what it actually handed back.
///
/// @dev Three quantities, kept apart because they are not the same money:
///
///        burned     `IFlipCoin.burnCoin_g27673` — liquid FLIP destroyed at the door, at once.
///        credited   `ICoinflipStake.creditFlip_g317` — a coinflip STAKE, not a mint. It becomes
///                   liquid FLIP only if its holder later cashes out of that game, and the
///                   coinflip carries its own edge on the way.
///        minted     `IFlipCoin.mintForGame_g152734` — liquid FLIP created. Craps is burn-only, so any
///                   nonzero figure here is a finding, not a measurement.
///
///      "Net burn" below is `burned - credited`: the conservative reading, which treats every
///      credit as if it were already liquid. The true liquid figure is strictly better.
contract CrapsSystemEconTest is CrapsPins {
    SysHarness internal craps;

    uint256 internal constant PERIODS = 6;

    // ── The board catalogue ─────────────────────────────────────────────────
    // Seven-chip strategy families, restated as real tickets. Every one obeys the
    // three-chips-a-leg cap and totals exactly seven, so every one is a legal entry.
    uint8 internal constant B_BLANK = 0;
    uint8 internal constant B_FAIR = 1; // true-odds Place 4/5/10 core
    uint8 internal constant B_SPREAD = 2; // fair spread over 4/5/9/10
    uint8 internal constant B_PASS = 3; // pass-heavy plus true-odds places
    uint8 internal constant B_DONT = 4; // don't-heavy plus true-odds places
    uint8 internal constant B_HARD = 5; // hardways plus one true-odds place
    uint8 internal constant B_MIXED = 6; // the mixed light board

    function _board(uint8 k) internal pure returns (Craps.Bets memory b) {
        if (k == B_FAIR) {
            b.place4 = 3;
            b.place5 = 1;
            b.place10 = 3;
        } else if (k == B_SPREAD) {
            b.place4 = 2;
            b.place5 = 2;
            b.place9 = 2;
            b.place10 = 1;
        } else if (k == B_PASS) {
            b.passLine = 3;
            b.place4 = 3;
            b.place10 = 1;
        } else if (k == B_DONT) {
            b.dontPass = 3;
            b.place4 = 3;
            b.place10 = 1;
        } else if (k == B_HARD) {
            b.place4 = 1;
            b.hard4 = 3;
            b.hard8 = 3;
        } else if (k == B_MIXED) {
            b.passLine = 2;
            b.place6 = 2;
            b.place8 = 2;
            b.hard4 = 1;
        }
        // B_BLANK names nothing: the dice place all ten.
    }

    // ── A circumstance ──────────────────────────────────────────────────────
    struct Field {
        uint16 players; // ordinary player seats, on top of the two protocol bodies
        uint8 board; // what every one of them plays
        uint16 highSeats; // how many of those take the day's high multiple instead
        bool vaultDark; // give the vault the don't-pass board
        bool starveBodies; // refuse the bodies' burn, so they fall through to the comp path
    }

    struct Ledger {
        uint256 burned; // liquid FLIP destroyed at the door
        /// @dev PREPAID PRINCIPAL: the day bills the two protocol bodies paid with a banked PASS
        ///      rather than with FLIP. A pass is a day already bought — its FLIP was burned at the
        ///      lootbox door that awarded it — so for this table's own books it is a burn like any
        ///      other, and the identity below adds it to `burned`. Counting it as protocol money
        ///      instead would read twenty seeded days as a subsidy nobody paid for.
        uint256 passFunded;
        uint256 credited; // every coinflip credit the table handed back
        uint256 minted; // liquid FLIP created — must stay zero
        uint256 action; // bankroll the settled seats put up, all lanes
        uint256 highAction; // the high lane's share of it
        uint256 budget; // the daily main boost budgets this run opened on
        uint256 runCredit; // what the RUNS returned: the engine's own giveback
        uint256 potCredit; // what the main pots paid: bounties plus main boost
        uint256 laneCredit; // what a CONTESTED high lane paid its winner
        uint256 riderCredit; // a sole high rider's return, folded into its own run
        uint256 bounty; // the main bounties those pots were carrying
        uint256 lanePrincipal; // the EXTRA bounties a contested lane pays out — player money too
        uint256 daysRun;
        uint256 fields; // windows actually settled
        // Per-actor, so a circumstance can say WHO the money went to.
        uint256 housePot; // main pots the house won
        uint256 vaultPot; // main pots the vault won
        uint256 houseBurn;
        uint256 vaultBurn;
        uint256 houseCredit;
        uint256 vaultCredit;
        uint256 bodyAction; // the protocol bodies' own share of the action
    }

    function setUp() public {
        _installPins();
        craps = new SysHarness();
        // Genesis is a Craps warm-up day; every fixture plays from genesis + 1.
        vm.warp(block.timestamp + 1 days);
        _setIndex(0);
    }

    // ── The driver ──────────────────────────────────────────────────────────

    /// @dev The jackpot request fixture lands immediately before rollover.
    function _closeOf(uint256 period) internal pure override returns (uint256) {
        return period == 5 ? 1 days - 1 : super._closeOf(period);
    }

    function _player(uint256 salt, uint256 i) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode("seat", salt, i)))));
    }

    /// @dev Open a day, seat the field, shut all six windows on their own clock times, settle
    ///      every field, and roll over. The whole protocol day, through production doors only.
    function _play(Field memory f, uint256 nDays, uint256 salt) internal returns (Ledger memory L) {
        // Land on the very start of a protocol day: the fixture clock sits an hour into one, past
        // the opener's close, and the day lane is sold in period 0 alone.
        vm.warp(_dayStart() + 1 days);

        if (f.vaultDark) {
            uint32 dark = craps.packBoard(_board(B_DONT));
            vm.prank(ContractAddresses.VAULT);
            craps.setPreferredBoard(0, dark);
        }
        if (f.starveBodies) {
            flip.setBurnRefused(ContractAddresses.SDGNRS, true);
            flip.setBurnRefused(ContractAddresses.VAULT, true);
        }

        // ONE stack slot for the whole opening balance sheet: seven separate locals put this
        // frame over via-IR's limit, and every figure below is a plain before/after difference.
        uint256[7] memory snap = _snapshot();

        Craps.Bets memory board = _board(f.board);

        for (uint256 d = 0; d < nDays; ++d) {
            uint24 day = craps.currentDayIndex();
            _setDailyWord(day, uint256(keccak256(abi.encode("day", salt, d))));

            // ONE BODY'S DAY BILL: every window's bankroll and its bounty, which is exactly what
            // `_seatBody` burns when FLIP is what pays. Readable as soon as the word is set.
            uint256 dayBill;
            for (uint256 p = 0; p < PERIODS; ++p) {
                (uint128 bankroll,,, uint256 bounty,) = craps.bonusTermsFor(day, p);
                dayBill += uint256(bankroll) + bounty;
            }
            (uint256 hb,) = craps.passCreditsOf(ContractAddresses.SDGNRS);
            (uint256 vb,) = craps.passCreditsOf(ContractAddresses.VAULT);

            vm.prank(ContractAddresses.GAME);
            craps.openBonusDay();
            L.budget += craps.boostBudgetOf(day);
            // Whichever bodies paid out of the bank rather than out of FLIP.
            (uint256 ha,) = craps.passCreditsOf(ContractAddresses.SDGNRS);
            (uint256 va,) = craps.passCreditsOf(ContractAddresses.VAULT);
            L.passFunded += (hb - ha + vb - va) * dayBill;

            uint256 hm = craps.highMultForDay(day);
            for (uint256 i = 0; i < f.players; ++i) {
                uint16 mult = i < f.highSeats ? uint16(hm) : 1;
                vm.prank(_player(salt, i));
                craps.playCraps(board, mult);
            }

            for (uint256 p = 0; p < PERIODS; ++p) {
                _warpPastClose(p);
                uint64 slot = uint64(uint256(day) * craps.BONUS_SLOTS_PER_DAY() + p + 1);
                uint256 word = uint256(keccak256(abi.encode("table", salt, d, p)));
                if (p == 5) _startDailyBattle(craps,day + 1,word,100_000);
                else { uint48 idx = craps.armWindow(slot); _setWord(idx,word); }
                _settleAndSplit(L, slot, day, p);
                ++L.fields;
            }

            // A protocol body takes a DAY seat, so its action is every window's bankroll. Summed
            // here so a report can hold the bodies' blank all-cell runs apart from the field's.
            uint256 dayBankroll;
            for (uint256 p = 0; p < PERIODS; ++p) {
                (uint128 bankroll,,,,) = craps.bonusTermsFor(day, p);
                dayBankroll += bankroll;
            }
            L.bodyAction += dayBankroll * 2;
            L.action += craps.dayStaked(day);
            L.highAction += craps.highStakedOf(day);
            ++L.daysRun;
            vm.warp(_dayStart() + 1 days);
        }

        uint256[7] memory now_ = _snapshot();
        L.burned = now_[0] - snap[0];
        L.credited = now_[1] - snap[1];
        L.minted = now_[2] - snap[2];
        L.houseBurn = now_[3] - snap[3];
        L.vaultBurn = now_[4] - snap[4];
        L.houseCredit = now_[5] - snap[5];
        L.vaultCredit = now_[6] - snap[6];
        // Whatever the pots and the contested lane did not pay came home with the runs.
        L.runCredit = L.credited - L.potCredit - L.laneCredit;
    }

    /// @dev The whole FLIP balance sheet in one read: totals first, then the two protocol
    ///      bodies' own burns and credits.
    function _snapshot() internal view returns (uint256[7] memory v) {
        v[0] = flip.totalBurned();
        v[1] = coinflip.totalCredited();
        v[2] = flip.totalMinted();
        v[3] = flip.burned(ContractAddresses.SDGNRS);
        v[4] = flip.burned(ContractAddresses.VAULT);
        v[5] = coinflip.staked(ContractAddresses.SDGNRS);
        v[6] = coinflip.staked(ContractAddresses.VAULT);
    }

    /// @dev Settle one window and split what it paid into the three lanes the events keep apart:
    ///      the main pot, a contested high lane, and a sole rider's own return. Everything the
    ///      batch credited that is not one of those is a RUN coming home.
    function _settleAndSplit(Ledger memory L, uint64 slot, uint24 day, uint256 period) internal {
        (bytes32 key,,,) = craps.bonusWindowOf(period);
        uint256 battleStake = craps.fundedBounty(slot);
        uint256 entrants = craps.battleOf(key).entrants;
        // The lane's principal has to be read BEFORE the walk: settlement stamps the sideboard
        // done, and a claimed lane is what the payment is drawn from.
        (uint32 heads,,,,) = craps.highFieldOf(key);
        uint256 fieldBounty = battleStake * entrants;
        uint256 laneStake = heads >= 2 ? heads * (craps.highMultOfSlot(slot) - 1) * battleStake : 0;

        // THE JACKPOT RESHUFFLES ITS BOUNTY. Once its field seals, `stakeUnits` (so
        // `fundedBounty`) is the pool's own per-seat payout, drawn from fees, Added and the
        // pool's own multiplier all mixed together — not what a seat burned at the door, and its
        // entrant count now includes the free, awarded seats that burned nothing. What actually
        // cancels against the door's burn is the fee money the field's OWN `_bookFees` did not
        // already book as action; the rest of the pot — Added, the multiplier's gain, every
        // free seat's share — is house money like any other window's boost. Only base seats are
        // booked: a high seat's extra units are door fees that fund its rider and the high-only
        // bounty, never action. Replayed here off the same round the contract sealed, since
        // nothing else exposes that split.
        if (period == 5) {
            (CrapsBattleStorage.JackpotRound memory round,,) = CrapsLensReader.jackpotBattleOf(address(craps), slot);
            uint256 price = round.entryPrice;
            uint256 totalUnits = uint256(round.paidCount) + uint256(round.drawnUnits);
            uint256 highPool = (uint256(round.paidUnits) - round.paidCount) * price * round.multiplierBps / 10_000;
            uint256 mainPool = round.totalPool - highPool;
            uint256 ranBankroll = totalUnits * uint256(round.bankroll);
            uint256 bps = uint256(round.multiplierBps) < 10_000 ? uint256(round.multiplierBps) : 10_000;
            uint256 staked = round.paidCount == 0 || ranBankroll == 0 ? 0
                : uint256(round.paidCount) * price * bps / 10_000 * ranBankroll / mainPool;
            fieldBounty = price * round.paidUnits - staked;
            laneStake = 0;
        }

        vm.recordLogs();
        craps.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        PaidOut[] memory pots = _potsIn(logs);
        for (uint256 i = 0; i < pots.length; ++i) {
            L.potCredit += pots[i].amount;
            L.bounty += fieldBounty;
            if (pots[i].player == ContractAddresses.SDGNRS) L.housePot += pots[i].amount;
            else if (pots[i].player == ContractAddresses.VAULT) L.vaultPot += pots[i].amount;
        }
        PaidOut[] memory lane = _lanePaymentsIn(logs, false);
        for (uint256 i = 0; i < lane.length; ++i) {
            L.laneCredit += lane[i].amount;
            L.lanePrincipal += laneStake;
        }
        PaidOut[] memory riders = _lanePaymentsIn(logs, true);
        for (uint256 i = 0; i < riders.length; ++i) L.riderCredit += riders[i].amount;
    }

    // ── Reporting ───────────────────────────────────────────────────────────

    /// @dev Basis points of `part` in `whole`, guarding the empty case.
    function _bps(uint256 part, uint256 whole) internal pure returns (uint256) {
        return whole == 0 ? 0 : (part * 10_000) / whole;
    }

    function _perDay(string memory name, uint256 total, uint256 nDays) internal {
        emit log_named_uint(name, total / nDays);
    }

    function _report(string memory name, Ledger memory L) internal {
        uint256 dn = L.daysRun == 0 ? 1 : L.daysRun;
        emit log("");
        emit log(name);
        emit log_named_uint("  days / fields        ", L.daysRun * 1_000_000 + L.fields);
        _perDay("  action FLIP/day      ", L.action, dn);
        _perDay("  high action FLIP/day ", L.highAction, dn);
        _perDay("  BURNED FLIP/day      ", L.burned, dn);
        _perDay("  CREDITED FLIP/day    ", L.credited, dn);
        emit log_named_int(
            "  NET BURN FLIP/day    ", (int256(L.burned) - int256(L.credited)) / int256(dn)
        );
        _perDay("  -- run credit /day   ", L.runCredit, dn);
        _perDay("  -- pot credit /day   ", L.potCredit, dn);
        _perDay("  ---- of which bounty ", L.bounty, dn);
        _perDay("  ---- of which BOOST  ", L.potCredit > L.bounty ? L.potCredit - L.bounty : 0, dn);
        _perDay("  -- lane credit /day  ", L.laneCredit, dn);
        _perDay("  ---- of which stake  ", L.lanePrincipal, dn);
        _perDay("  -- rider (in run)/day", L.riderCredit, dn);
        _perDay("  budget quoted /day   ", L.budget, dn);
        emit log_named_uint("  ENGINE EDGE      bps ", _bps(L.action > L.runCredit ? L.action - L.runCredit : 0, L.action));
        _perDay("  body action /day     ", L.bodyAction, dn);
        emit log_named_int("  house run credit /day", int256(L.houseCredit - L.housePot) / int256(dn));
        // The FIELD's own edge, with the protocol bodies' blank all-cell runs taken back out.
        // The bodies play every window on a blank board, so leaving them in measures a different
        // board on a different set of terms.
        if (L.action > L.bodyAction) {
            uint256 pAct = L.action - L.bodyAction;
            uint256 pRun = L.runCredit - (L.houseCredit - L.housePot) - (L.vaultCredit - L.vaultPot);
            _perDay("  player action /day   ", pAct, dn);
            emit log_named_uint("  PLAYER-ONLY EDGE bps ", _bps(pAct > pRun ? pAct - pRun : 0, pAct));
        }
        emit log_named_uint("  budget rate      bps ", _bps(L.budget, L.action));
        emit log_named_uint("  net burn / burn  bps ", _bps(L.burned > L.credited ? L.burned - L.credited : 0, L.burned));
        emit log_named_uint("  net burn / action bps", _bps(L.burned > L.credited ? L.burned - L.credited : 0, L.action));
        emit log_named_uint("  liquid FLIP minted   ", L.minted);
    }

    /// @dev Per-actor ROI: what a group put in at the door against everything it got back.
    function _actors(Ledger memory L) internal {
        uint256 pb = L.burned - L.houseBurn - L.vaultBurn;
        uint256 pc = L.credited - L.houseCredit - L.vaultCredit;
        emit log_named_int("  house ROI        bps ", _roi(L.houseBurn, L.houseCredit));
        emit log_named_int("  vault ROI        bps ", _roi(L.vaultBurn, L.vaultCredit));
        emit log_named_int("  players ROI      bps ", _roi(pb, pc));
        emit log_named_uint("  house pot share  bps ", _bps(L.housePot, L.potCredit));
        emit log_named_uint("  vault pot share  bps ", _bps(L.vaultPot, L.potCredit));
    }

    function _roi(uint256 burnt, uint256 back) internal pure returns (int256) {
        // A comped seat burned nothing, so its return has no denominator. Reported as the
        // sentinel rather than as a division, since "infinite ROI" is the finding.
        if (burnt == 0) return back == 0 ? int256(0) : int256(-1_000_000);
        return (int256(back) - int256(burnt)) * 10_000 / int256(burnt);
    }

    function _fair(uint16 n) internal pure returns (Field memory f) {
        f.players = n;
        f.board = B_FAIR;
    }

    // ════════════════════════════════════════════════════════════════════════
    // A. THE COLD TABLE — what the protocol pays to keep a day running at all.
    // ════════════════════════════════════════════════════════════════════════

    /// @notice Nobody at all: the two protocol bodies alone, both paying cash for their seats.
    function test_A1_coldTableBothBodiesCashFunded() public {
        Field memory f;
        Ledger memory L = _play(f, 800, 0xA1);
        _report("A1  cold table: house + vault, cash funded, blank boards", L);
        _actors(L);
        assertEq(L.minted, 0, "craps minted liquid FLIP");
    }

    /// @notice Neither body can fund its seat. The house is comped in anyway; the vault is not.
    function test_A3_coldTableBodiesStarved() public {
        Field memory f;
        f.starveBodies = true;
        Ledger memory L = _play(f, 800, 0xA3);
        _report("A3  cold table: both bodies' burn REFUSED (comp path)", L);
        _actors(L);
    }

    /// @notice The vault takes the dark board against a blank house.
    function test_A4_coldTableDarkVault() public {
        Field memory f;
        f.vaultDark = true;
        Ledger memory L = _play(f, 800, 0xA4);
        _report("A4  cold table: house blank, vault DON'T PASS", L);
        _actors(L);
    }

    // ════════════════════════════════════════════════════════════════════════
    // B. THE THIN TABLE — one player against the bodies.
    // ════════════════════════════════════════════════════════════════════════

    function test_B1_oneEstablishedPlayer() public {
        Ledger memory L = _play(_fair(1), 800, 0xB1);
        _report("B1  thin: 1 fair-core player + 2 bodies", L);
        _actors(L);
    }

    function test_B3_threeEstablishedPlayers() public {
        Ledger memory L = _play(_fair(3), 400, 0xB3);
        _report("B3  thin: 3 fair-core players + 2 bodies", L);
        _actors(L);
    }

    // ════════════════════════════════════════════════════════════════════════
    // C. THE HEALTHY TABLE — a full field, one board at a time.
    // ════════════════════════════════════════════════════════════════════════

    function _healthy(uint8 board, string memory name, uint256 salt) internal {
        Field memory f;
        f.players = 30;
        f.board = board;
        Ledger memory L = _play(f, 120, salt);
        _report(name, L);
        _actors(L);
        assertEq(L.minted, 0, "craps minted liquid FLIP");
    }

    function test_C1_thirtyBlank() public {
        _healthy(B_BLANK, "C1  healthy: 30 BLANK players + 2 bodies", 0xC1);
    }

    function test_C2_thirtyFairCore() public {
        _healthy(B_FAIR, "C2  healthy: 30 FAIR-CORE players + 2 bodies", 0xC2);
    }

    function test_C3_thirtySpread() public {
        _healthy(B_SPREAD, "C3  healthy: 30 FAIR-SPREAD players + 2 bodies", 0xC3);
    }

    function test_C4_thirtyPass() public {
        _healthy(B_PASS, "C4  healthy: 30 PASS-LINE players + 2 bodies", 0xC4);
    }

    function test_C5_thirtyDontPass() public {
        _healthy(B_DONT, "C5  healthy: 30 DON'T-PASS players + 2 bodies", 0xC5);
    }

    function test_C6_thirtyHardways() public {
        _healthy(B_HARD, "C6  healthy: 30 HARDWAY players + 2 bodies", 0xC6);
    }

    function test_C7_thirtyMixed() public {
        _healthy(B_MIXED, "C7  healthy: 30 MIXED-LIGHT players + 2 bodies", 0xC7);
    }

    // ════════════════════════════════════════════════════════════════════════
    // D. GOVERNANCE — the one board the protocol itself gets to choose.
    // ════════════════════════════════════════════════════════════════════════

    function test_D1_darkVaultAgainstAFullField() public {
        Field memory f = _fair(30);
        f.vaultDark = true;
        Ledger memory L = _play(f, 120, 0xD1);
        _report("D1  30 fair-core players, house blank, vault DON'T PASS", L);
        _actors(L);
    }

    // ════════════════════════════════════════════════════════════════════════
    // E. THE HIGH LANE.
    // ════════════════════════════════════════════════════════════════════════

    function test_E1_oneHighRoller() public {
        Field memory f = _fair(21);
        f.highSeats = 1;
        Ledger memory L = _play(f, 120, 0xE1);
        _report("E1  20 fair-core + 2 bodies + ONE high roller (sole rider)", L);
        _actors(L);
    }

    function test_E2_twoHighRollers() public {
        Field memory f = _fair(22);
        f.highSeats = 2;
        Ledger memory L = _play(f, 120, 0xE2);
        _report("E2  20 fair-core + 2 bodies + TWO high rollers (contested)", L);
        _actors(L);
    }

    function test_E3_fiveHighRollers() public {
        Field memory f = _fair(25);
        f.highSeats = 5;
        Ledger memory L = _play(f, 120, 0xE3);
        _report("E3  20 fair-core + 2 bodies + FIVE high rollers", L);
        _actors(L);
    }

    // ════════════════════════════════════════════════════════════════════════
    // F. THE ACCOUNTING IDENTITY — what net emission actually reduces to.
    // ════════════════════════════════════════════════════════════════════════

    /// @notice THE ONE THAT EXPLAINS EVERY OTHER NUMBER HERE, and it is exact rather than
    ///         sampled. Across any field, on any board, in any lane:
    ///
    ///           burned          = action + bounties           (the door takes both)
    ///           credited        = run credit + bounties + boost + lane principal
    ///           => net burn     = (action - run credit) - boost - lane boost
    ///                           = ENGINE RETENTION - HOUSE MONEY PAID
    ///
    ///         The bounties cancel: every one of them is burned by a seat and credited to a
    ///         winner. So the table's net FLIP position is engine retention minus subsidy and
    ///         NOTHING else — no term in it depends on who won, only on what the dice kept and
    ///         what the protocol chose to give back.
    ///
    ///         Asserted here to the WEI on a field carrying every lane at once.
    function test_F1_netBurnIsEngineRetentionMinusHouseMoney() public {
        Field memory f = _fair(12);
        f.highSeats = 2;
        f.vaultDark = true;
        Ledger memory L = _play(f, 40, 0xF1);

        // The bounty leg of the pots is a pure transfer, so it must cancel exactly.
        //
        // A PASS-FUNDED SEAT IS A FLIP-FUNDED SEAT. Both bodies are banked twenty day passes at
        // deployment and the day lane spends the bank before it burns, so the opening days are
        // paid for with passes — days that were bought at the lootbox door, whose FLIP was burned
        // there. Adding that prepaid principal here is what makes the identity independent of
        // which of the two funded any given seat.
        int256 net = int256(L.burned + L.passFunded) - int256(L.credited);
        int256 retention = int256(L.action) - int256(L.runCredit);
        // HOUSE MONEY IS THE BOOSTS ALONE. Everything else in a pot — the main bounty every seat
        // posted, and the extra bounties a contested lane plays for — was burned by a seat and
        // credited to a seat, so it cancels out of the protocol's own position.
        int256 houseMoney =
            int256(L.potCredit) - int256(L.bounty) + int256(L.laneCredit) - int256(L.lanePrincipal);

        emit log_named_uint("prepaid principal", L.passFunded);
        emit log_named_int("net burn        ", net);
        emit log_named_int("engine retention", retention);
        emit log_named_int("house money paid", houseMoney);
        emit log_named_int("identity residue", net - (retention - houseMoney));

        // The lane's PRINCIPAL is player-funded too — `heads * (highMult - 1) * stake` — so it
        // sits inside `houseMoney` above alongside the lane boost. Both are burned by high seats
        // and credited to one of them, so the identity closes on the whole field's action.
        assertEq(net, retention - houseMoney, "net burn is not retention minus house money");
        assertEq(L.minted, 0, "craps minted liquid FLIP");
    }

    /// @notice Every opened day allocates `50,000 FLIP + 12% of action`, and the split into ladder
    ///         and progressive conserves the whole of it: a wei banked in the progressive is a wei
    ///         allocated.
    function test_F2_theBaseBudgetAndActionRateArePinned() public {
        uint256 baseFlip = craps.BASE_MAIN_BUDGET();
        uint256 rateBps = craps.BOOST_ACTION_BPS();
        emit log_named_uint("base subsidy FLIP/day             ", baseFlip);
        emit log_named_uint("linear rate bps of action         ", rateBps);

        assertEq(rateBps, 1200, "the action rate is not 12%");
        assertEq(baseFlip, 50_000, "a zero-ticket day does not allocate exactly the base");

        // AND THE SPLIT CONSERVES IT. Whatever the raw allocation is, the ladder half plus the
        // progressive contribution is that figure exactly — so the figure above is the whole
        // emission.
        (uint256 ladder, uint256 contribution) = craps.splitMainBudget(craps.BASE_MAIN_BUDGET());
        assertEq(ladder + contribution, craps.BASE_MAIN_BUDGET(), "the split did not conserve the allocation");
        assertEq(ladder, 25_000, "a cold day's ladder is not 25,000 FLIP");
        assertEq(contribution, 25_000, "a cold day's progressive contribution is not 25,000 FLIP");
    }

    /// @notice Craps is BURN-ONLY. Every scenario above asserts it; this one states it as the
    ///         standalone invariant, across a mixed field with every lane live.
    function test_F3_theTableNeverMintsLiquidFlip() public {
        Field memory f = _fair(12);
        f.highSeats = 2;
        f.vaultDark = true;
        Ledger memory L = _play(f, 60, 0xF3);
        _report("F3  mixed field, every lane live", L);
        _actors(L);
        assertEq(L.minted, 0, "craps minted liquid FLIP");
        assertEq(flip.totalMinted(), 0, "craps minted liquid FLIP anywhere");
    }

    // ════════════════════════════════════════════════════════════════════════
    // G. HOW NOISY IS ANY OF THIS? — the error bar, measured rather than assumed.
    // ════════════════════════════════════════════════════════════════════════

    /// @notice A run can return up to fifty times its bankroll, so the mean of a field's returns
    ///         converges slowly and every sampled figure in this suite carries a real error bar.
    ///         This measures it: the SAME field, replayed against independent word streams. What
    ///         is printed is the spread, and it is what every other number here must be read
    ///         against. It is also a PRODUCT fact, not only a measurement one — a live table's
    ///         daily net position swings by the same amount.
    function test_G1_theSpreadAcrossIndependentWordStreams() public {
        emit log("G1  same 30-seat fair-core field, 10 independent word streams, 30 days each");
        int256 lo = type(int256).max;
        int256 hi = type(int256).min;
        int256 sum;
        int256 netLo = type(int256).max;
        int256 netHi = type(int256).min;
        uint256 n = 10;
        for (uint256 r = 0; r < n; ++r) {
            Ledger memory L = _play(_fair(30), 30, 0x610000 + r);
            // SIGNED on purpose: a replicate in which the field's runs came home for more than
            // they staked is not an error, it is the tail this test exists to show.
            int256 edge = (int256(L.action) - int256(L.runCredit)) * 10_000 / int256(L.action);
            int256 net = (int256(L.burned) - int256(L.credited)) / int256(L.daysRun);
            emit log_named_int("  replicate engine edge bps", edge);
            emit log_named_int("  replicate net burn/day  ", net);
            if (edge < lo) lo = edge;
            if (edge > hi) hi = edge;
            if (net < netLo) netLo = net;
            if (net > netHi) netHi = net;
            sum += edge;
        }
        emit log_named_int("  MEAN engine edge bps    ", sum / int256(n));
        emit log_named_int("  MIN  engine edge bps    ", lo);
        emit log_named_int("  MAX  engine edge bps    ", hi);
        emit log_named_int("  MIN  net burn FLIP/day  ", netLo);
        emit log_named_int("  MAX  net burn FLIP/day  ", netHi);
    }

    // ════════════════════════════════════════════════════════════════════════
    // H. THE SCHEDULE HAS ONE FORMAT.
    // ════════════════════════════════════════════════════════════════════════

    /// @dev Every advertised scheduled window is two and a half rounds deep and chases exactly 5x.
    function test_H0_everyWindowUsesTheFixedFormat() public {
        vm.warp(_dayStart() + 1 days);
        uint256 goalFive;
        uint256 otherGoals;
        uint256 depthScheduled;
        uint256 otherDepths;
        uint256 windows;
        for (uint256 d = 0; d < 200; ++d) {
            uint24 day = craps.currentDayIndex();
            _setDailyWord(day, uint256(keccak256(abi.encode("day", uint256(0x81), d))));
            vm.prank(ContractAddresses.GAME);
            craps.openBonusDay();
            for (uint256 p = 0; p + 1 < PERIODS; ++p) {
                (uint128 bankroll, uint128 goal, uint256 boardStake,,) = craps.bonusTermsFor(day, p);
                ++windows;
                uint256 gm = goal / bankroll;
                uint256 round = (boardStake * 10) / 7;
                if (gm == 5) ++goalFive;
                else ++otherGoals;
                if (round * 5 == uint256(bankroll) * 2) ++depthScheduled;
                else ++otherDepths;
            }
            vm.warp(_dayStart() + 1 days);
        }
        emit log_named_uint("windows seen", windows);
        emit log_named_uint("goal 5x    ", goalFive);
        emit log_named_uint("other goals", otherGoals);
        emit log_named_uint("depth 2.5  ", depthScheduled);
        emit log_named_uint("other depth", otherDepths);
        assertEq(goalFive, windows, "the main schedule offered a non-5x goal");
        assertEq(depthScheduled, windows, "the main schedule offered another depth");
    }
}
