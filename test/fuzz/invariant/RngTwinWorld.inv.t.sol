// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {AnyInputSafety} from "./AnyInputSafety.inv.t.sol";
import {AnyInputHandler} from "../handlers/AnyInputHandler.sol";
import {RngTwinHandler, RngTwinReport} from "../handlers/RngTwinHandler.sol";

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
        assertGe(t.landedD1(77), 1, "an order landed between request and fulfilment");
        assertGe(t.landedD2(77), 1, "an order landed between fulfilment and first mining call");
        assertGt(t.wdEventsCompared(), 0, "word-dependent events were compared");
        assertGt(t.idWdEvents(), 0, "identity records that depend on the word were compared");
        RngTwinReport.checkStrict(t);
    }

    /// @notice One daily window whose doors move sDGNRS balances, pools and supply: affiliate and
    ///         bingo claims, a whale pass, a wrapped and a plain sDGNRS burn, a coinflip deposit and a
    ///         Degenerette wager before the fulfilment; an affiliate claim and a burn after it. The
    ///         window is twinned and the identity tier holds: winners, ids, entries, BAF board keys
    ///         and stake keys match the door-free world, pool and supply amounts aside.
    function test_TwinWindowSdgnrsAmountDoorsKeepIdentity() public virtual {
        RngTwinHandler t = RngTwinHandler(address(handler));
        // Orders and wagers that the window's word settles.
        handler.prog_buy(1, 400, 0.5 ether);
        handler.prog_buy(2, 400, 0.5 ether);
        bytes[] memory d1 = new bytes[](7);
        d1[0] = abi.encodeCall(handler.g_claimAffiliateDgnrs, (1, 0));
        d1[1] = abi.encodeCall(handler.g_purchaseWhalePass, (3, 0, 1, bytes32(0), 5 ether));
        d1[2] = abi.encodeCall(handler.s_burnWrapped, (4, 1e12));
        d1[3] = abi.encodeCall(handler.s_burn, (5, 1e12));
        d1[4] = abi.encodeCall(handler.cf_deposit, (6, 0, 100));
        d1[5] = abi.encodeCall(handler.gd_placeDegenerette, (2, 0, 0, 9, 4, 5));
        d1[6] = abi.encodeCall(handler.g_claimBingo, (7, 0, 1, 0, [uint32(0), 0, 0, 0, 0, 0, 0, 0]));
        bytes[] memory d2 = new bytes[](3);
        d2[0] = abi.encodeCall(handler.g_claimAffiliateDgnrs, (1, 0));
        d2[1] = abi.encodeCall(handler.g_purchaseWhalePass, (3, 0, 1, bytes32(0), 5 ether));
        d2[2] = abi.encodeCall(handler.cf_deposit, (6, 0, 100));
        t.scriptWindow(d1, d2);
        handler.prog_warp(2 days);
        handler.prog_mineFlip(0);
        t.settle();
        assertGe(t.compared(), 1, "the daily window was twinned and compared");
        uint256 landed1;
        uint256 landed2;
        uint8[7] memory ids1 = [uint8(14), 29, 43, 42, 0, 24, 9];
        for (uint256 i; i < ids1.length; ++i) landed1 += t.landedD1(ids1[i]);
        landed2 += t.landedD2(29) + t.landedD2(0);
        for (uint256 i; i < ids1.length; ++i) {
            emit log_named_uint(string.concat("door ", vm.toString(ids1[i]), " landed before the word"), t.landedD1(ids1[i]));
        }
        emit log_named_uint("whale pass landed after the word", t.landedD2(29));
        emit log_named_uint("coinflip deposit landed after the word", t.landedD2(0));
        assertGe(landed1, 1, "a scripted door landed between request and fulfilment");
        assertGe(landed2, 1, "a scripted door landed between fulfilment and the first mining call");
        assertGt(t.wdEventsCompared(), 0, "word-dependent events were compared");
        RngTwinReport.checkStrict(t);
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
