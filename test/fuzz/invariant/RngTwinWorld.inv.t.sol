// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {AnyInputSafety} from "./AnyInputSafety.inv.t.sol";
import {AnyInputHandler} from "../handlers/AnyInputHandler.sol";
import {RngTwinHandler, RngTwinReport} from "../handlers/RngTwinHandler.sol";
import {sDGNRS} from "../../../contracts/sDGNRS.sol";
import {GameSlots} from "../../helpers/GameSlots.sol";
import {GameFunding} from "../../helpers/GameFunding.sol";
import {EndingWitness} from "../helpers/EndingWitness.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../../helpers/BoxOrderLib.sol";

/// @title RngTwinWorld -- the any-input campaign with clock-matched twin worlds for VRF requests
/// @notice Property (t), checked by RngTwinHandler for the requests of the campaign: the first
///         request a handler call finds pending and two in three of the rest of its chain. From
///         one snapshot it runs a door-free world A and a world B with player doors before the
///         fulfilment, between the fulfilment and the first mining call and, in half of the
///         windows, between the gas-bounded mining calls that consume the word. Both worlds
///         follow one seeded clock and gas schedule, and each runs under the word W and under a
///         second word W'. What depends on the word must be the same with and without doors:
///         A(W) minus A(W') equals B(W) minus B(W') as multisets, and the same with the words
///         swapped. B(W) runs last and is kept, so the campaign carries every door's effect.
///
///         What fails, by mode:
///           every mode       Identity tier: a record that names a selection (a winner or
///                            recipient, a trait, a bucket, an entry index, a roll, a tier, a win
///                            flag; the whitelist is RngTwinHandler._idSpec) is lost or gained,
///                            in any phase of the window, late doors included.
///                            Integrity: a window rolled back by a reverting handler call, a
///                            window at the mining call cap, a request that is not fulfilled.
///                            Non-vacuity floors (_twinFloors), from the suite's CI run count on.
///           default          The amount tier is counted and listed, not failed: payouts that
///                            read live balances at settlement, and requests whose timing moves
///                            with the crank's work, are part of the game, and a campaign can
///                            meet such an amount that no projection names.
///           RNGTWIN_STRICT=true   Amount tier as well: a compared event, after the projections
///                            of the live fields (RngTwinHandler._project), is lost, or is gained
///                            before a late door landed. A gained bookkeeping record after a
///                            late door is reported apart.
///         The self-tests check both tiers in every mode. The base suite's per-call checks
///         (a)-(c), (e)-(h) run after every call as well; the liveness drive (d) runs once per
///         run, in afterInvariant. Check (b) lets the bystander's coinflip preview fall only at
///         a check that finds the coinflip's resolved-day cursor moved past day 90: the window
///         clocks add days, and a win older than the 90-day claim window leaves the preview
///         (RngTwinHandler._followFlipExpiry).
///
///         A failure carries the differing window (clock, doors, events) in its revert reason.
///         Every shrink candidate replays whole windows, so a diagnosis run sets
///         FOUNDRY_INVARIANT_SHRINK_RUN_LIMIT=0.
///         CI budget: the inline config below, which the environment does not override. A big
///         campaign runs the three RngTwinWorld files with
///         FOUNDRY_INVARIANT_SHRINK_RUN_LIMIT=0, under FOUNDRY_PROFILE=deep (the deep inline
///         numbers) or with the default inline numbers raised in a scratch copy of the tree.
///         Every run prints the campaign totals (TWIN_REPORT, TWIN_FAMILY, TWIN_MID, TWIN_PROFILE).
///         Three dedicated tests cover what a campaign of this size rarely reaches:
///         test/fuzz/GoldenTicketCommitmentFreeze.t.sol (golden ticket, foil gold claim, foil
///         match claim), CenturyRefillCommitmentFreeze.t.sol and
///         WWXRPIncineratorCommitmentFreeze.t.sol. The share of a record claim armed by a
///         purchase, a wager or a deposit is computed inside that call, which no mining call
///         reaches and no world records; test/fuzz/RecordShareLiveReads.t.sol holds it against
///         the balances a wallet can move.
contract RngTwinWorld is AnyInputSafety {
    function _counterKey(string memory k) internal pure virtual override returns (string memory) {
        return string.concat("TWN_", k);
    }

    function _makeHandler() internal override returns (AnyInputHandler) {
        return new RngTwinHandler(game, mockVRF, mockStETH, actors, BYSTANDER, bystanderSeat, dgve, dgvf, _counterKey(""));
    }

    function _selectors() internal pure override returns (bytes4[] memory) {
        return twinSelectors(super._selectors());
    }

    /// @dev The base door floors are measured on the base door table. The twin table trades most
    ///      whole-day drives for single day-start calls, so a campaign covers fewer days and that
    ///      measurement does not carry over; RngTwinReport.floors states this suite's own.
    function _requiredDoors(uint256 n) internal pure override returns (bool[] memory) {
        return new bool[](n);
    }

    /// @dev Inline config is not inherited: the budget is stated on this suite.
    /// forge-config: default.invariant.runs = 30
    /// forge-config: default.invariant.depth = 64
    /// forge-config: deep.invariant.runs = 96
    /// forge-config: deep.invariant.depth = 96
    function invariant_anyInputSafety() public virtual override {
        _checkSolvency();
        _followFlipFloor();
        _checkBystander();
        _checkConservation();
        _checkClaimablePoolIdentity();
        _checkEndings();
        _checkGuided();
        _checkSurplusLedger();
        RngTwinReport.check(RngTwinHandler(address(handler)));
    }

    /// @dev The twin report prints before the base floors, which revert on a vacuous campaign.
    function afterInvariant() public virtual override {
        RngTwinHandler t = RngTwinHandler(address(handler));
        t.settle();
        _followFlipFloor();
        RngTwinReport.check(t);
        RngTwinReport.accumulate(t, _counterKey(""));
        RngTwinReport.print(t, _counterKey(""));
        RngTwinReport.integrity(_counterKey(""));
        RngTwinReport.floors(_counterKey(""), _twinFloors());
        super.afterInvariant();
    }

    /// @dev Check (b) also holds every bystander holding at its setUp value. A coinflip win that
    ///      aged out of the 90-day claim window (RngTwinHandler._followFlipExpiry) lowers that one
    ///      baseline with it.
    function _followFlipFloor() internal {
        uint256 floor = RngTwinHandler(address(handler)).bystanderFlipFloor();
        if (floor < baseline[3]) baseline[3] = floor;
    }

    /// @dev Non-vacuity at the CI budget (30 runs of 64 calls), set well under the measured campaign:
    ///      windows compared, windows with a door before the fulfilment, between the fulfilment and
    ///      the first mining call and between mining calls of an unfinished session, the share of
    ///      requests twinned, claim records, and word-varied windows of the listed families.
    function _twinFloors() internal pure virtual returns (RngTwinReport.Floors memory f) {
        f.runs = 30;
        f.windows = 600;
        f.doorsBefore = 300;
        f.doorsAfter = 300;
        f.doorsMid = 80;
        f.twinnedPct = 50;
        f.claims = 50;
        f.families = 0x3833a;
        f.familyWindows = 50;
    }

    // =====================================================================================
    // Self-tests (not fuzz targets)
    // =====================================================================================

    /// @notice One daily window with scripted doors on both sides of the fulfilment: a lootbox
    ///         order and a Degenerette wager after the request, another order after the
    ///         fulfilment. The window is twinned, both orders land, and both checks hold.
    function test_TwinWindowWithDoorsMatches() public virtual {
        RngTwinHandler t = RngTwinHandler(address(handler));
        bytes[] memory d1 = new bytes[](2);
        d1[0] = abi.encodeCall(handler.prog_buy, (1, 400, 0.5 ether));
        d1[1] = abi.encodeCall(handler.gd_placeDegenerette, (2, 0, 0, 9, 4, 5));
        bytes[] memory d2 = new bytes[](1);
        d2[0] = abi.encodeCall(handler.prog_buy, (3, 400, 0.5 ether));
        t.scriptWindow(d1, d2);
        handler.prog_warp(2 days);
        // The mining call sends the daily request; the settle hook runs its window.
        handler.prog_mineFlip(0);
        t.settle();
        assertGe(t.compared(), 1, "the daily window was twinned and compared");
        assertGe(t.scriptedD1(77), 1, "an order landed between request and fulfilment");
        assertGe(t.scriptedD1(86), 1, "the wager landed between request and fulfilment");
        assertGe(t.scriptedD2(77), 1, "an order landed between fulfilment and first mining call");
        assertGt(t.wdEventsCompared(), 0, "word-dependent events were compared");
        assertGt(t.idWdEvents(), 0, "identity records that depend on the word were compared");
        RngTwinReport.checkStrict(t);
    }

    /// @notice One daily window whose doors move sDGNRS balances, pools and supply: a whale pass, a
    ///         wrapped and a plain sDGNRS burn, a coinflip deposit and a Degenerette wager before the
    ///         fulfilment; a whale pass, a coinflip deposit and a plain burn after it. Each door is
    ///         pinned to take effect (its record) in its own phase. The window is twinned and the
    ///         identity tier holds: winners, ids, entries, BAF board keys and stake keys match the
    ///         door-free world, pool and supply amounts aside.
    /// @dev The scripted-window self-tests below start from the genesis fixture (level 0). The other
    ///      suites that inherit this contract start from other states, so they skip these.
    function _genesisFixture() internal view returns (bool) {
        return game.currentLvl() == 0 && !game.livenessTriggered() && !game.gameOver();
    }

    function test_TwinWindowSdgnrsAmountDoorsKeepIdentity() public virtual {
        if (!_genesisFixture()) vm.skip(true);
        RngTwinHandler t = RngTwinHandler(address(handler));
        // Orders that the window's word settles, and ETH backing so a burn clears the redemption floor.
        handler.prog_buy(1, 400, 0.5 ether);
        handler.prog_buy(2, 400, 0.5 ether);
        vm.deal(address(sdgnrs), address(sdgnrs).balance + 200 ether);
        uint256 sdBal = sdgnrs.balanceOf(actors[5]);
        uint256 dgBal = dgnrs.balanceOf(actors[4]);
        uint256[5] memory poolsBefore;
        for (uint256 p; p < 5; ++p) poolsBefore[p] = sdgnrs.poolBalance(sDGNRS.Pool(p));
        // Doors expected to land at the genesis fixture. The affiliate claim (NotStarted at level 0) and the
        // bingo claim (no row at level 0) cannot land here; the matured window covers them separately.
        bytes[] memory d1 = new bytes[](5);
        d1[0] = abi.encodeCall(handler.g_purchaseWhalePass, (3, 0, 1, bytes32(0), 5 ether));
        d1[1] = abi.encodeCall(handler.s_burnWrapped, (4, dgBal / 2));
        d1[2] = abi.encodeCall(handler.s_burn, (5, sdBal / 2));
        d1[3] = abi.encodeCall(handler.cf_deposit, (6, 0, 100));
        d1[4] = abi.encodeCall(handler.gd_placeDegenerette, (2, 0, 0, 9, 4, 5));
        bytes[] memory d2 = new bytes[](3);
        d2[0] = abi.encodeCall(handler.g_purchaseWhalePass, (3, 0, 1, bytes32(0), 5 ether));
        d2[1] = abi.encodeCall(handler.cf_deposit, (6, 0, 100));
        d2[2] = abi.encodeCall(handler.s_burn, (5, sdBal / 4));
        uint256[5] memory ids1 = [uint256(29), 43, 42, 0, 86];
        string[5] memory names1 = ["whale pass", "wrapped burn", "plain burn", "coinflip deposit", "Degenerette wager"];
        uint256[3] memory ids2 = [uint256(29), 0, 42];
        string[3] memory names2 = ["whale pass", "coinflip deposit", "plain burn"];
        uint256[5] memory before1;
        uint256[3] memory before2;
        for (uint256 i; i < ids1.length; ++i) before1[i] = t.scriptedD1(ids1[i]);
        for (uint256 i; i < ids2.length; ++i) before2[i] = t.scriptedD2(ids2[i]);
        t.scriptWindow(d1, d2);
        handler.prog_warp(2 days);
        handler.prog_mineFlip(0);
        t.settle();
        assertGe(t.compared(), 1, "the daily window was twinned and compared");
        for (uint256 i; i < ids1.length; ++i) _assertPhaseLanded(t, 1, ids1[i], before1[i], names1[i]);
        for (uint256 i; i < ids2.length; ++i) _assertPhaseLanded(t, 2, ids2[i], before2[i], names2[i]);
        uint256 moved;
        for (uint256 p; p < 5; ++p) if (sdgnrs.poolBalance(sDGNRS.Pool(p)) != poolsBefore[p]) ++moved;
        emit log_named_uint("sDGNRS pools that moved in the window", moved);
        assertGt(moved, 0, "an sDGNRS pool the rows rely on moved in the window");
        assertGt(t.wdEventsCompared(), 0, "word-dependent events were compared");
        RngTwinReport.checkStrict(t);
    }

    /// @notice A purchase deadline inside a window. A mid-day request goes out on the last of the
    ///         level's 30 purchase days with the next pool under its target, and its word arrives
    ///         after the next reset. Without doors the level times out there and the ending starts;
    ///         an order that meets the target before that reset keeps the game going. The worlds part
    ///         at the first mining phase: the window is compared on the phases before it and counted.
    function test_TwinWindowDeadlineMetByDoors() public virtual {
        if (!_genesisFixture()) vm.skip(true);
        RngTwinHandler t = _deadlineNight(20 ether);
        assertEq(t.deadlineWindows(), 1, "the worlds parted at the purchase deadline");
        assertFalse(game.livenessTriggered() || game.gameOver(), "the paid level goes on");
        RngTwinReport.checkStrict(t);
    }

    /// @notice The same night with an order that leaves the target unmet: every world times out, and
    ///         the window is compared whole.
    function test_TwinWindowDeadlineMissedByDoors() public virtual {
        if (!_genesisFixture()) vm.skip(true);
        RngTwinHandler t = _deadlineNight(1 ether);
        assertEq(t.deadlineWindows(), 0, "no world met the target");
        assertTrue(game.livenessTriggered() || game.gameOver(), "the unpaid level ends");
        RngTwinReport.checkStrict(t);
    }

    /// @dev Drive the genesis fixture to its level's last purchase day, send a mid-day request for
    ///      two wagers, order `eth` of tickets while it is out and deliver its word a day later. Two
    ///      box orders wait meanwhile: on a last day no request takes them before the target is met,
    ///      so without the wagers none would go out. sDGNRS's claimable is taken out the day
    ///      before, or the request that opens the last day would meet the target with it.
    function _deadlineNight(uint256 eth) internal returns (RngTwinHandler t) {
        t = RngTwinHandler(address(handler));
        uint32 sd = game.walletIdOf_g3120(address(sdgnrs));
        for (uint256 d; d < 40 && !_timesOutAtNextReset(); ++d) {
            if (_lastDayComesNext()) GameFunding.setClaimable(sd, 0);
            _driveDay(9_000 + d);
        }
        assertTrue(_timesOutAtNextReset(), "the level's last purchase day is complete and unpaid");
        // The fixture's words win every flip, 30 days in a row: GNRUS would buy its full million
        // tickets with that when the level closes, more than four worlds can hold in memory.
        vm.mockCall(address(coinflip), abi.encodeWithSignature("previewFlipBackingById(uint32)", uint32(3)), abi.encode(0));
        handler.prog_buy(1, 400, 1 ether);
        handler.prog_buy(3, 400, 1 ether);
        uint256 id = mockVRF.lastRequestId();
        handler.prog_mineFlip(0);
        assertEq(mockVRF.lastRequestId(), id, "no request for waiting box orders alone");
        handler.gd_placeDegenerette(1, 0, 0, 9, 4, 5);
        handler.gd_placeDegenerette(3, 0, 0, 9, 4, 6);
        handler.prog_mineFlip(0);
        assertEq(mockVRF.lastRequestId(), id + 1, "the mid-day request went out");
        assertTrue(_timesOutAtNextReset(), "the orders and wagers left the target unmet");
        bytes[] memory d1 = new bytes[](1);
        d1[0] = abi.encodeCall(handler.prog_bigBuy, (2, eth));
        t.scriptWindow(d1, new bytes[](0));
        t.scriptDelay(1 days);
        t.settle();
        assertEq(t.compared(), t.windows(), "every window was compared");
        assertGe(t.landedD1(78), 1, "the ticket order landed between request and fulfilment");
    }

    function _lastDayComesNext() internal view returns (bool) {
        uint256 s0 = uint256(vm.load(address(game), bytes32(GameSlots.PURCHASE_START_DAY)));
        uint256 next = uint24(s0 >> (GameSlots.DAILY_IDX_OFFSET * 8)) + 1;
        return next == uint24(s0) + EndingWitness.PURCHASE_TIMEOUT_DAYS;
    }

    function _timesOutAtNextReset() internal returns (bool due) {
        uint256 at = vm.getBlockTimestamp();
        vm.warp(at + 1 days);
        due = EndingWitness.purchaseTimeoutDue(address(game));
        vm.warp(at);
    }

    /// @notice Boxes around the ticket limit. A ticket roll makes tickets for at most a tenth of the live
    ///         futurepool and the rest takes a second roll, so a purchase after the request moves how much
    ///         of a limited box becomes tickets, and can lift a box at the edge over the limit. Forty
    ///         wallets hold one box each, of 30 to 69 ETH, against a futurepool of about 400 ETH; three
    ///         ticket orders of 100 ETH land in the window. Every box keeps its owner and its level, every
    ///         wallet limited in both worlds keeps its second roll, and everything else is compared whole.
    function test_TwinWindowBoxTicketLimitKeepsIdentity() public virtual {
        if (!_genesisFixture()) vm.skip(true);
        RngTwinHandler t = RngTwinHandler(address(handler));
        for (uint256 i; i < 40; ++i) {
            address owner = address(uint160(0xB0B0000 + i));
            uint256 size = (30 + i) * 1 ether;
            vm.deal(owner, size);
            vm.prank(owner);
            game.purchaseOrderFor{value: size}(0, 0, BoxOrderLib.boCustom(size), bytes32(0), MintPaymentKind.DirectEth, false);
        }
        // The orders' own ETH stays in the Game; the pools are set to a next pool short of its target
        // and the futurepool whose tenth the sizes straddle.
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32((uint256(400 ether) << 128) | 1 ether));
        bytes[] memory d1 = new bytes[](2);
        d1[0] = abi.encodeCall(handler.prog_bigBuy, (1, 100 ether));
        d1[1] = abi.encodeCall(handler.prog_bigBuy, (3, 100 ether));
        bytes[] memory d2 = new bytes[](1);
        d2[0] = abi.encodeCall(handler.prog_bigBuy, (4, 100 ether));
        t.scriptWindow(d1, d2);
        handler.prog_warp(2 days);
        handler.prog_mineFlip(0);
        t.settle();
        assertGe(t.compared(), 1, "the daily window was twinned and compared");
        assertGe(t.landedD1(78), 1, "an order landed between request and fulfilment");
        assertGe(t.landedD2(78), 1, "an order landed between fulfilment and first mining call");
        assertGt(t.limitedBoxes(), 0, "a box above the ticket limit took a second roll");
        assertEq(t.limitSplitWindows(), 1, "an order moved a box over the limit");
        RngTwinReport.checkIdentity(t);
    }

    /// @notice The same doors on a matured game. Real play takes the game to level 3 with daily FLIP
    ///         stakes, an affiliate code earns score from two buyers at the current level, sDGNRS
    ///         holds ETH backing, and boxes and a wager are pending. One window then runs an affiliate
    ///         claim, a plain and a wrapped sDGNRS burn, a Degenerette wager, a coinflip claim, a whale
    ///         pass, a coinflip deposit and two orders before the word, and a wager, a coinflip claim,
    ///         a plain burn and an order after it. Each door is pinned to take effect (its record) in
    ///         its own phase, except the second coinflip claim, pinned to land as a no-op (the first
    ///         took everything), and the affiliate claim, refused at this level and only reported. A box roll's DGNRS award is read from the
    ///         Lootbox pool it draws.
    function test_TwinWindowMatureDoorsLand() public virtual {
        if (!_genesisFixture()) vm.skip(true);
        RngTwinHandler t = RngTwinHandler(address(handler));
        // Real play takes the game to a mature level first: daily FLIP stakes and box orders, pools seeded
        // to the level target, one mined day each. No random door runs before the scripted window, so every
        // holder still has what its door needs.
        for (uint256 d; d < 60 && game.currentLvl() < 3; ++d) {
            uint256 packed = uint256(vm.load(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED)));
            uint256 target = game.prizePoolTargetView() + 0.01 ether;
            if (uint128(packed) < target) {
                vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED),
                    bytes32((packed & ~uint256(type(uint128).max)) | target));
            }
            handler.cf_deposit(1, 0, 3_000);
            handler.prog_buy(2, 400, 0.5 ether);
            _driveDay(10_000 + d);
        }
        assertGe(game.currentLvl(), 3, "real play reached a mature level");
        // Idle: nothing pending, so the next window is the scripted one.
        for (uint256 i; i < 300 && !_idle(); ++i) _driveDay(11_000 + i);
        _bankAWin();
        // Under the lock a pass may only top up queue lanes its buyer already has: actor 3 holds the levels first.
        vm.prank(actors[3]);
        game.purchaseWhalePass{value: 8 ether}(0, 2, bytes32(0));
        // An affiliate code with two buyers under it books score for the next level; the claim door reads the
        // current one, so it is refused here (ScoreTooLow or ZeroValue) and is reported, not asserted.
        bytes32 code = bytes32("MATURE01");
        vm.prank(actors[0]);
        affiliate.createAffiliateCode(code, 0);
        for (uint256 k; k < 2; ++k) {
            (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
            address referred = address(uint160(0xFEED00 + k));
            vm.deal(referred, 100 ether);
            vm.prank(referred);
            game.purchaseOrderFor{value: priceWei * 4}(0, 1600, 0, code, MintPaymentKind.DirectEth, false);
        }
        vm.deal(address(sdgnrs), address(sdgnrs).balance + 200 ether);
        // Many boxes pending at the request, so the word's rolls reach the DGNRS outcome (roll in [7,11),
        // 15% each) against a nonzero Lootbox pool.
        assertGt(sdgnrs.poolBalance(sDGNRS.Pool.Lootbox), 0, "the Lootbox pool holds DGNRS");
        for (uint256 b; b < 32; ++b) handler.prog_buy(b % 8, 400, 0.3 ether);

        uint256 sdBal = sdgnrs.balanceOf(actors[5]);
        uint256 dgBal = dgnrs.balanceOf(actors[4]);
        bytes[] memory d1 = new bytes[](9);
        d1[7] = abi.encodeCall(handler.prog_buy, (6, 400, 0.3 ether));
        d1[8] = abi.encodeCall(handler.prog_buy, (7, 400, 0.3 ether));
        d1[0] = abi.encodeCall(handler.g_claimAffiliateDgnrs, (0, 0));
        d1[1] = abi.encodeCall(handler.s_burn, (5, sdBal / 2));
        d1[2] = abi.encodeCall(handler.s_burnWrapped, (4, dgBal / 2));
        d1[3] = abi.encodeCall(handler.gd_placeDegenerette, (2, 0, 0, 9, 4, 5));
        d1[4] = abi.encodeCall(handler.cf_claim, (1, 0, type(uint256).max));
        d1[5] = abi.encodeCall(handler.g_purchaseWhalePass, (3, 0, 1, bytes32(0), 5 ether));
        d1[6] = abi.encodeCall(handler.cf_deposit, (1, 0, 3_000));
        bytes[] memory d2 = new bytes[](4);
        d2[3] = abi.encodeCall(handler.prog_buy, (5, 400, 0.3 ether));
        d2[0] = abi.encodeCall(handler.gd_placeDegenerette, (3, 0, 0, 7, 3, 2));
        d2[1] = abi.encodeCall(handler.cf_claim, (1, 0, type(uint256).max));
        d2[2] = abi.encodeCall(handler.s_burn, (5, sdBal / 4));
        uint256[8] memory ids1 = [uint256(14), 42, 43, 86, 1, 29, 0, 77];
        string[8] memory names1 = ["affiliate claim", "plain sDGNRS burn", "wrapped sDGNRS burn", "Degenerette wager",
            "coinflip claim", "whale pass", "coinflip deposit", "order"];
        // The coinflip claim after the word lands as a no-op: the claim before it took everything.
        uint256[3] memory ids2 = [uint256(86), 42, 77];
        string[3] memory names2 = ["Degenerette wager", "plain sDGNRS burn", "order"];
        uint256 claimNoopBefore = t.scriptedNoopD2(1);
        uint256 claimEffectBefore = t.scriptedD2(1);
        uint256 lootboxBefore = sdgnrs.poolBalance(sDGNRS.Pool.Lootbox);
        uint256 rewardBefore = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        uint256[8] memory before1;
        uint256[3] memory before2;
        for (uint256 i; i < ids1.length; ++i) before1[i] = t.scriptedD1(ids1[i]);
        for (uint256 i; i < ids2.length; ++i) before2[i] = t.scriptedD2(ids2[i]);
        t.scriptWindow(d1, d2);
        handler.prog_warp(2 days);
        handler.prog_mineFlip(0);
        t.settle();
        assertGe(t.compared(), 1, "the daily window was twinned and compared");
        emit log_named_uint("affiliate claim landed before the word (reported)", t.scriptedD1(14) - before1[0]);
        for (uint256 i = 1; i < ids1.length; ++i) _assertPhaseLanded(t, 1, ids1[i], before1[i], names1[i]);
        for (uint256 i; i < ids2.length; ++i) _assertPhaseLanded(t, 2, ids2[i], before2[i], names2[i]);
        assertEq(t.scriptedD2(1), claimEffectBefore, "the second coinflip claim takes no effect");
        assertGt(t.scriptedNoopD2(1), claimNoopBefore, "the second coinflip claim lands as a no-op");
        // The handler consumes the window's own recording, so the award is read from the pools it draws:
        // a box roll in [7,11) pays DGNRS out of the Lootbox pool, a 7-9 match out of the Reward pool.
        uint256 lootboxAfter = sdgnrs.poolBalance(sDGNRS.Pool.Lootbox);
        uint256 rewardAfter = sdgnrs.poolBalance(sDGNRS.Pool.Reward);
        emit log_named_uint("Lootbox pool before the window", lootboxBefore);
        emit log_named_uint("Lootbox pool after the window", lootboxAfter);
        emit log_named_uint("Reward pool before the window", rewardBefore);
        emit log_named_uint("Reward pool after the window", rewardAfter);
        assertLt(lootboxAfter, lootboxBefore, "a box roll paid DGNRS from the Lootbox pool inside the window");
        assertGt(t.wdEventsCompared(), 0, "word-dependent events were compared");
        RngTwinReport.checkStrict(t);
    }

    function _idle() private view returns (bool) {
        return game.rngComplete() && !game.advanceDue() && !game.rngLocked();
    }

    /// @dev Leaves the game idle with coinflip winnings for actor 1 to claim. The fixture's auto-rebuy rolls every
    ///      win, so it is turned off; then actor 1 stakes one day, played with the first word that wins.
    function _bankAWin() private {
        vm.prank(actors[1]);
        coinflip.setCoinflipAutoRebuy(0, false, 0);
        handler.cf_deposit(1, 0, 3_000);
        assertGt(coinflip.coinflipAmount(actors[1]), 0, "actor 1 has a stake");
        uint256 snap = vm.snapshotState();
        for (uint256 w; w < 64; ++w) {
            _driveDay(20_000 + w);
            if (_idle() && coinflip.previewClaimCoinflips(actors[1]) != 0) return;
            assertTrue(vm.revertToState(snap));
        }
        revert("no word banks a win for actor 1");
    }

    /// @dev The door `id` landed with its effect record in phase `phase` (1: after the request,
    ///      before the fulfilment; 2: after the fulfilment, before the first mining call) of the
    ///      scripted window's kept world; later windows the settle runs do not count.
    function _assertPhaseLanded(RngTwinHandler t, uint256 phase, uint256 id, uint256 before, string memory name)
        internal
    {
        uint256 landed = (phase == 1 ? t.scriptedD1(id) : t.scriptedD2(id)) - before;
        uint256 noop = phase == 1 ? t.scriptedNoopD1(id) : t.scriptedNoopD2(id);
        emit log_named_uint(string.concat(name, " took effect in phase ", vm.toString(phase)), landed);
        emit log_named_uint(string.concat(name, " no-op landings in phase ", vm.toString(phase), " (all time)"), noop);
        assertGt(landed, 0, string.concat(name, " took effect in phase ", vm.toString(phase)));
    }

    // =====================================================================================
    // Base self-tests that belong to the base suite only
    // =====================================================================================

    /// @dev Five inherited self-tests script the base handler from the genesis fixture and assert
    ///      its exact course: which packs are ready, which claims settle, that an account is sold,
    ///      that no ending is due. The twin handler runs a whole window with its own doors
    ///      wherever a request is pending, and the level and ending suites start from other
    ///      states. AnyInputSafety runs them as written; the suites built on this one skip them.
    function test_queueOracleAcceptsSeizedRoot() public virtual override {
        vm.skip(true);
    }

    function test_OracleFlagsPrematureEnding() public virtual override {
        vm.skip(true);
    }

    function test_guidedPostGameOverClaims() public virtual override {
        vm.skip(true);
    }

    function test_guidedLiveDoors() public virtual override {
        vm.skip(true);
    }

    function test_guidedFoilProbeReadsPacks() public virtual override {
        vm.skip(true);
    }
}

/// @dev The base door table with two changes: all but one prog_driveDay and one
///      prog_driveDayAligned slot become tw_dayStart (one mining call in the next day, whose request
///      starts a window), and the donation doors and tw_dayStart are added twice.
function twinSelectors(bytes4[] memory base) pure returns (bytes4[] memory s) {
    s = new bytes4[](base.length + 6);
    uint256 i;
    bool keptDay;
    bool keptAligned;
    for (; i < base.length; ++i) {
        bytes4 sel = base[i];
        if (sel == AnyInputHandler.prog_driveDay.selector) {
            if (keptDay) sel = RngTwinHandler.tw_dayStart.selector;
            keptDay = true;
        } else if (sel == AnyInputHandler.prog_driveDayAligned.selector) {
            if (keptAligned) sel = RngTwinHandler.tw_dayStart.selector;
            keptAligned = true;
        }
        s[i] = sel;
    }
    for (uint256 w; w < 2; ++w) {
        s[i++] = RngTwinHandler.tw_donateEth.selector;
        s[i++] = RngTwinHandler.tw_donateSteth.selector;
        s[i++] = RngTwinHandler.tw_dayStart.selector;
    }
}
