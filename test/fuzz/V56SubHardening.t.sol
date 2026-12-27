// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {AfkingDayFixture} from "./helpers/CompleteDayFixtures.sol";
import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";

/// @title V56SubHardening -- the subscribe-hardening gates and the drain stub reachability.
///
/// @notice The gates as built (GameAfkingModule.subscribe):
///   - Seat burn: a new non-exempt run calls the token's `consumeSeat(payee, seatId)`, which reverts
///     `InvalidToken` unless the payee holds `seatId`; checked at subscribe ONLY. Deity confers nothing
///     for afking gating; any payee holding a seat clears it regardless of level.
///   - Completed-pass signup: a new ordinary run needs today's subscriber pass to be complete (`RngLocked`
///     otherwise), buys nothing, needs no funding, and checkpoints today; its first purchase and first
///     credited day are the next day's.
///   - Protocol exemption: VAULT / sDGNRS subscribed in their own constructors (before the token exists),
///     keyed on the resolved wallet ID, and later changes to their runs never call the token.
///   - Membership ends only via cancel or an unfunded pass (SubscriptionExpired reason 1); a level change
///     never evicts.
///   - Same-day churn credits nothing: rewards derive from the checkpoint, so subscribe / cancel /
///     subscribe on one day neither buys nor pays.
///
/// @notice drainAffiliateBases Game dispatch stub: the guard-less delegatecall to the AFKing module whose
///   AFFILIATE-only gate sees the Game stub's caller. The affiliate path settles the sub (pays its own
///   share, moves the checkpoint) and returns the settled affiliate base.
contract V56SubHardening is AfkingDayFixture {
    /// @dev Whole FLIP a box-mode member earns per credited day.
    uint256 private constant SLOT0_FLIP_PER_BUY = 100;

    /// @dev SubscriptionExpired(player indexed, uint8 reason): reason 1 = unfunded; reason 2 = seized.
    bytes32 private constant SUB_EXPIRED_SIG = keccak256("SubscriptionExpired(uint32,uint8)");

    function setUp() public {
        _deployProtocol();
        // The unified miner also requests midday RNG after the read consumers finish.
        // Fund the mock so a clean-state fixture cannot stall on InsufficientNativeBalance.
        mockVRF.fundSubscription(admin.subscriptionId(), 1_000 ether);
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
    }

    // =========================================================================
    // Seat-required subscribe (InvalidToken on the new-run branch)
    // =========================================================================

    /// @notice Deity confers nothing for afking gating: a deity holder WITHOUT an AFKing Subscription Token still
    ///         reverts InvalidToken(). Deity ownership has no bearing on the afking credential.
    function testD11DeityHolderWithoutSeatRevertsInvalidToken() public {
        address p = makeAddr("d11_deity_nocoin");
        GameSlotKeys.grantDeityBit(address(game), _aid(p));           // deity bit set — confers nothing for the coin gate
        _fundAfkingFor(p, 50 ether);       // funded, so the revert can ONLY be InvalidToken (not a funding revert)
        uint256 seat = _grantSeat(makeAddr("d11_other_holder")); // a seat p does not hold
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSignature("InvalidToken()"));
        game.subscribe(0, false, 1, seat);
        assertEq(_subscriberIndexOf(p), 0, "a deity holder without a coin is still rejected (InvalidToken)");
    }

    // =========================================================================
    // Signup — completed pass, no purchase, no funding requirement
    // =========================================================================

    /// @notice A seated but UNFUNDED EOA starts a run: signup buys nothing, so it needs no funds.
    ///         The run checkpoints today and the next daily pass expires it for lack of funding.
    function testSignupNeedsNoFundingAndBuysNothing() public {
        address p = makeAddr("sig_unfunded");
        uint256 seat = _grantSeat(p);
        _aid(p);
        vm.prank(p);
        game.subscribe(0, false, 1, seat); // MUST NOT revert
        assertGt(_subscriberIndexOf(p), 0, "unfunded run created");
        assertEq(_checkpointDayOf(p), uint32(game.currentDayView_g542950()), "checkpointed today");
        assertEq(game.afkingFundingOf(p), 0);
        assertFalse(GameSlotKeys.afkingBoxPending(address(game), game.walletIdOf_g3120(p)), "no box at signup");

        vm.recordLogs();
        _deliverDay(0x51671);
        assertEq(_countExpired(vm.getRecordedLogs(), p, 1), 1, "the next pass expires the unfunded run");
        assertEq(_subscriberIndexOf(p), 0);
    }

    /// @notice A funded signup debits nothing, and the first purchase is the next day's.
    function testFundedSignupDebitsNothingFirstBuyNextDay() public {
        address p = makeAddr("sig_funded");
        uint256 seat = _grantSeat(p);
        _fundAfkingFor(p, 50 ether);
        uint256 poolBefore = game.afkingFundingOf(p);
        vm.prank(p);
        game.subscribe(0, false, 1, seat);
        assertEq(game.afkingFundingOf(p), poolBefore, "signup debits nothing");
        _deliverDay(0x51672);
        assertLt(game.afkingFundingOf(p), poolBefore, "the next day's pass bought");
    }

    /// @notice A new run needs today's subscriber pass to be complete: after the day rolls and before
    ///         the pass runs, signup reverts RngLocked.
    function testNewRunBeforeTodaysPassReverts() public {
        address p = makeAddr("sig_early");
        uint256 seat = _grantSeat(p);
        _fundAfkingFor(p, 50 ether);
        _t += 1 days;
        vm.warp(_t);
        vm.prank(p);
        vm.expectRevert(abi.encodeWithSignature("RngLocked()"));
        game.subscribe(0, false, 1, seat);
        assertEq(_subscriberIndexOf(p), 0);
        _finishSubscriptionWindow();
        vm.prank(p);
        game.subscribe(0, false, 1, seat); // the completed pass opens signup
        assertGt(_subscriberIndexOf(p), 0);
    }

    /// @notice An active run changed after a delivered day keeps its run; the change buys nothing.
    function testActiveResubAfterDeliveredDayBuysNothing() public {
        address p = makeAddr("sig_resub");
        _fundAfkingFor(p, 80 ether);
        _subscribeLootbox(p, 1);
        _deliverDay(0xD12E50);
        assertGt(_subscriberIndexOf(p), 0, "non-vacuity: the sub is active");
        uint256 poolBefore = game.afkingFundingOf(p);
        vm.prank(p);
        game.subscribe(0, false, 2, 0); // a live run burns no seat
        assertGt(_subscriberIndexOf(p), 0, "re-sub stays active");
        assertEq(_dailyQtyOf(p), 2);
        assertEq(game.afkingFundingOf(p), poolBefore, "the change buys nothing");
    }

    // =========================================================================
    // VAULT / sDGNRS bootstrap exemption (no coin + unfunded still subscribes)
    // =========================================================================

    /// @notice The protocol seats subscribed in their own constructors, seatless and unfunded, at box
    ///         positions 0 (Vault) and 1 (sDGNRS) with quantity 1 — load-bearing because the token
    ///         does not exist yet at construction.
    function testD13ProtocolSeatsBootstrapSeatlessAtBoxPositions() public view {
        (uint256 vaultLane, uint256 vaultPos) = GameSlotKeys.subLane(address(game), 1);
        (uint256 sdgnrsLane, uint256 sdgnrsPos) = GameSlotKeys.subLane(address(game), 2);
        assertEq(vaultPos, 1, "Vault at box position 0");
        assertEq(sdgnrsPos, 2, "sDGNRS at box position 1");
        assertEq(((vaultLane >> 32) & 7) + 1, 1, "Vault quantity 1");
        assertEq(((sdgnrsLane >> 32) & 7) + 1, 1, "sDGNRS quantity 1");
        assertEq(vaultLane & (uint256(1) << 35), 0, "Vault lootbox mode");
    }

    /// @notice The exempt Vault changes its own run with no seat: no consumeSeat call.
    function testD13VaultChangeNeverCallsTheToken() public {
        vm.expectCall(address(afkingSubToken), abi.encodeWithSignature("consumeSeat(address,uint256)"), 0);
        vm.prank(ContractAddresses.VAULT);
        game.subscribe(0, false, 2, 0); // no seat, unfunded
        assertEq(_dailyQtyOf(ContractAddresses.VAULT), 2, "VAULT change succeeded without a seat");
    }

    /// @notice The exempt sDGNRS changes its own run with no seat, and cannot cancel.
    function testD13SdgnrsChangeNeverCallsTheTokenAndCannotCancel() public {
        vm.expectCall(address(afkingSubToken), abi.encodeWithSignature("consumeSeat(address,uint256)"), 0);
        vm.prank(ContractAddresses.SDGNRS);
        game.subscribe(0, false, 2, 0);
        assertEq(_dailyQtyOf(ContractAddresses.SDGNRS), 2, "sDGNRS change succeeded without a seat");
        vm.prank(ContractAddresses.SDGNRS);
        vm.expectRevert(abi.encodeWithSignature("E()"));
        game.subscribe(0, false, 0, 0);
    }

    // =========================================================================
    // No crossing eviction: a seated sub survives level changes / STAGE
    // processing without eviction. There is no pass/horizon crossing gate. Membership
    // is not level-dependent at all: it ends only via cancel, funding-skip
    // kill (SubscriptionExpired reason 1); the coin's seat lock blocks an active sub's last-coin transfer.
    // =========================================================================

    /// @notice A seated (coin-holding) sub is carried through an arbitrary level change across the STAGE
    ///         with NO eviction: still in the set, dailyQuantity intact, no SubscriptionExpired of any
    ///         reason.
    function testSeatedSubSurvivesLevelCrossingNoEviction() public {
        address p = makeAddr("crossing_survives");
        _fundAfkingFor(p, 50 ether);
        _subscribeLootbox(p, 1);
        _deliverDay(0xC10551); // an active afking run; box opened (no pending-box skip)
        assertGt(_subscriberIndexOf(p), 0, "non-vacuity: sub active before the crossing");

        vm.recordLogs();
        _settleGame(uint256(keccak256("cross_pre")) | 1);
        _t += 1 days;
        vm.warp(_t);
        _writeLevel(10);               // poke the level up across a fresh-day STAGE pass
        _settleGame(uint256(keccak256("cross_go")) | 1); // STAGE runs -> no eviction branch exists anymore

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_countExpired(logs, p, 1), 0, "crossing: no unfunded expiry fired (the sub stayed funded)");
        assertEq(_countExpired(logs, p, 2), 0, "crossing: no seizure removal fired (never seized)");
        assertGt(_subscriberIndexOf(p), 0, "crossing: the seated sub was NOT evicted by the level change");
        assertGt(_dailyQtyOf(p), 0, "crossing: dailyQuantity preserved across the crossing");
    }

    // =========================================================================
    // CHURN-IDEMPOTENCY — rewards derive from the checkpoint, never accumulate per cycle
    // =========================================================================

    /// @notice A seated + funded EOA subscribes, then churns cancel -> subscribe N times in the SAME
    ///         day. Signup buys nothing and checkpoints today, and a cancel settles nothing (no elapsed
    ///         day), so the churn pays no FLIP, debits no funding and leaves no stranded record. The
    ///         next completed pass credits the single day exactly once.
    function testChurnSameDayCreditsNothingThenOneDayOnce() public {
        address p = makeAddr("churn_idempotency");
        _fundAfkingFor(p, 200 ether);
        uint256 fundingBefore = game.afkingFundingOf(p);
        uint32 id = game.walletIdOf_g3120(p);

        _subscribeLootbox(p, 1);
        uint32 today = uint32(game.currentDayView_g542950());
        assertEq(_checkpointDayOf(p), today, "signup checkpoints today");
        uint256 setLen = game.subscriberSetLength();

        for (uint256 i; i < 5; i++) {
            _subscribeLootbox(p, 0);   // cancel: settles both sides (nothing elapsed) and removes the record
            assertEq(_subscriberIndexOf(p), 0, "cancel removed the record at once");
            assertEq(game.subscriberSetLength(), setLen - 1, "no tombstone stays in the set");
            _subscribeLootbox(p, 1);   // a new run: burns another seat
            assertEq(_dailyQtyOf(p), 1, "re-subscribe restored the run");
            assertEq(_checkpointDayOf(p), today, "the new run checkpoints today");
            assertEq(coinflip.coinflipAmount(p), 0, "churn paid no FLIP");
            assertEq(game.afkingFundingOf(p), fundingBefore, "churn bought nothing");
        }

        _deliverDay(0xC4012);
        assertLt(game.afkingFundingOf(p), fundingBefore, "the next day bought once");
        uint32[] memory ids = new uint32[](1);
        ids[0] = id;
        vm.recordLogs();
        game.claimAfkingFlip(ids);
        assertEq(_flipClaimed(p), SLOT0_FLIP_PER_BUY, "one day credited exactly once");
        vm.recordLogs();
        game.claimAfkingFlip(ids);
        assertEq(_flipClaimed(p), 0, "a repeat claim credits nothing");
    }

    // =========================================================================
    // The drainAffiliateBases Game dispatch stub is reachable from the affiliate path
    // =========================================================================

    /// @notice Reachability: the GameFacade.drainAffiliateBases dispatch stub is reachable
    ///         from the affiliate path. Pranked as ContractAddresses.AFFILIATE (the caller the
    ///         DegenerusAffiliate.claim() loop routes through), the stub delegatecalls the module past
    ///         its AFFILIATE-only gate, settles the sub and returns the elapsed affiliate base
    ///         (70 per unit per day); a second drain finds nothing.
    function testDrainAffiliateBaseReachableFromAffiliatePath() public {
        address p = makeAddr("drain_reach");
        _fundAfkingFor(p, 50 ether);
        _subscribeLootbox(p, 1);
        _deliverDay(0xD4A10B); // one completed pass after signup
        uint32 subscriberId = game.walletIdOf_g3120(p);
        uint256 cpBefore = _checkpointDayOf(p);

        vm.recordLogs();
        vm.prank(ContractAddresses.AFFILIATE);
        (uint256 drained,,) = game.drainAffiliateBases(subscriberId, 0);
        assertEq(drained, 70, "F-356-01: the stub returned the one elapsed day's base");
        assertEq(_checkpointDayOf(p), cpBefore + 1, "the drain settled the sub to the endpoint");
        assertEq(_flipClaimed(p), SLOT0_FLIP_PER_BUY, "the drain paid the sub's own share");

        vm.recordLogs();
        vm.prank(ContractAddresses.AFFILIATE);
        (drained,,) = game.drainAffiliateBases(subscriberId, 0);
        assertEq(drained, 0, "a second drain finds nothing");
        assertEq(_flipClaimed(p), 0, "and pays nothing");
    }

    // =========================================================================
    // Mining participation is open to every address. The compatibility view does
    // not promise payment: successful work must independently clear the gas floor.
    // Subscription credentials and RNG lifecycle controls still apply.
    // =========================================================================

    function testAdvanceGameLivenessFreshNonMinterNotGated() public {
        _settleClean(uint256(keccak256("live_settle")) | 1);
        _warpToDayBoundary(5);
        assertTrue(game.advanceDue(), "fixture: fresh day has work");
        address miner = makeAddr("fresh_miner");
        assertTrue(game.bountyEligible(miner), "mining has no participant gate");
        vm.recordLogs();
        vm.prank(miner);
        game.mineRun(0);
        _assertMinerProgress(miner);
    }

    function testBountyEligibleIsOpenAcrossRolesAndDayWindows() public {
        _settleClean(uint256(keccak256("be_settle")) | 1);
        _warpToDayBoundary(5);
        _finishSubscriptionWindow();
        address fresh = makeAddr("be_fresh");
        address deity = makeAddr("be_deity");
        address sub = makeAddr("be_sub");
        assertTrue(game.bountyEligible(fresh), "fresh address needs no purchase or pass");
        assertTrue(game.bountyEligible(deity), "open before receiving a deity pass");
        assertTrue(game.bountyEligible(sub), "open before subscribing");
        assertTrue(game.bountyEligible(address(0)), "compatibility view is unconditional");
        GameSlotKeys.grantDeityBit(address(game), _aid(deity));
        _fundAfkingFor(sub, 50 ether);
        _subscribeLootbox(sub, 1);
        assertGt(_dailyQtyOf(sub), 0, "fixture: subscription exists");
        assertTrue(game.bountyEligible(deity), "deity status does not change participation");
        assertTrue(game.bountyEligible(sub), "subscription does not change participation");
        assertTrue(game.bountyEligible(ContractAddresses.CREATOR), "vault ownership is irrelevant to mining");
        _t += 16 minutes;
        vm.warp(_t);
        assertTrue(game.bountyEligible(fresh), "no fifteen-minute participation window");
        _t += 15 minutes;
        vm.warp(_t);
        assertTrue(game.bountyEligible(fresh), "no thirty-minute participation window");
    }

    function testDeityPassDoesNotBypassPendingRng() public {
        _settleClean(uint256(keccak256("deity_rng_settle")) | 1);
        _warpToDayBoundary(5);
        address miner = makeAddr("deity_miner");
        GameSlotKeys.grantDeityBit(address(game), _aid(miner));
        assertTrue(game.bountyEligible(miner));
        // Maintenance may checkpoint before the request. The same unrestricted miner
        // runs each necessary step, without supplying a VRF response.
        for (uint256 i; i < 16 && !game.rngLocked(); ++i) {
            vm.prank(miner);
            game.mineRun(0);
        }
        assertTrue(game.rngLocked(), "fixture: request is waiting for fulfillment");
        vm.prank(miner);
        vm.expectRevert(abi.encodeWithSignature("RngNotReady()"));
        game.mineRun(0);
    }

    function testOpenMiningDoesNotBypassSubscriptionCoinRequirement() public {
        _settleClean(uint256(keccak256("subscription_gate_settle")) | 1);
        _warpToDayBoundary(5);
        _finishSubscriptionWindow();
        address miner = makeAddr("coinless_miner");
        _fundAfkingFor(miner, 50 ether);
        assertTrue(game.bountyEligible(miner));
        uint256 seat = _grantSeat(makeAddr("miner_other_holder")); // a seat the miner does not hold
        vm.prank(miner);
        vm.expectRevert(abi.encodeWithSignature("InvalidToken()"));
        game.subscribe(0, false, 1, seat);
        assertEq(_subscriberIndexOf(miner), 0, "subscription credential still required");
        _warpToDayBoundary(6);
        vm.recordLogs();
        vm.prank(miner);
        game.mineRun(0);
        _assertMinerProgress(miner);
    }

    /// @notice Vault.playerAction and sDGNRS.gameAdvance forward the caller's gas multiplier to mineRun
    ///         unchanged.
    function test_WrappersForwardCallerCalibration() public {
        bytes memory callData = abi.encodeWithSignature("mineRun(uint32)", uint32(50_000));
        vm.mockCall(address(game), callData, bytes(""));
        vm.expectCall(address(game), callData, 2);
        abi.decode(OwnerTargetCall.call(address(vault), abi.encodeCall(vault.playerAction, (ContractAddresses.GAME, abi.encodeWithSignature("mineRun(uint32)", 50_000), 0)), 0), (bytes));
        sdgnrs.gameAdvance(50_000);
    }

    /// @notice Vault keeper routing: Vault.playerAction runs the crank when work is due and reverts
    ///         NoWork() when idle. The vault is owner-gated (onlyVaultOwner), so OwnerTargetCall makes
    ///         the call as OWNER_GOVERNANCE. Mining participation itself has no ownership requirement.
    ///         Both arms asserted.
    function testVaultGameAdvanceRoutesThroughMintFlip() public {
        // Idle arm first: settle clean, do NOT roll the day -> nothing due -> NoWork().
        _settleClean(uint256(keccak256("vault_idle")) | 1);
        // Mine any remaining read-cohort housekeeping first; the wrapper's idle assertion is
        // about a genuinely stationary router.
        _mineAll(64);
        require(!game.advanceDue(), "fixture: clean so the idle arm is genuine");
        // The crank has a craps arm now, so a NoWork probe has to quiet the table too or it is
        // asserting an idleness it never set up.
        _quietCrapsTable();
        vm.prank(ContractAddresses.CREATOR);
        vm.expectRevert(abi.encodeWithSignature("NoWork()"));
        abi.decode(OwnerTargetCall.call(address(vault), abi.encodeCall(vault.playerAction, (ContractAddresses.GAME, abi.encodeWithSignature("mineRun(uint32)", 0), 0)), 0), (bytes));

        // Work-due arm: roll a fresh day -> advance due -> gameAdvance cranks via mineFlip (no revert).
        _warpToDayBoundary(5);
        assertTrue(game.advanceDue(), "fixture: advance due for the vault crank");
        vm.recordLogs();
        abi.decode(OwnerTargetCall.call(address(vault), abi.encodeCall(vault.playerAction, (
            ContractAddresses.GAME,
            abi.encodeWithSignature("mineRun(uint32)", 50_000),
            0
        )), 0), (bytes));           // MUST NOT revert — routes through mineFlip and does the work
        _assertMinerProgress(address(vault));
    }

    /// @notice sDGNRS keeper routing: sDGNRS.gameAdvance(0) routes through game.mineRun(0)
    ///         and is PERMISSIONLESS (no owner gate). It performs the crank when work is due and reverts
    ///         NoWork() when idle. These assertions cover routing, without assuming that a small
    ///         call earns compensation.
    function testSdgnrsGameAdvanceRoutesThroughMintFlip() public {
        // Idle arm: clean, no day-roll -> NoWork().
        _settleClean(uint256(keccak256("sdgnrs_idle")) | 1);
        // Mine any remaining read-cohort housekeeping first; the wrapper's idle assertion is
        // about a genuinely stationary router.
        _mineAll(64);
        require(!game.advanceDue(), "fixture: clean so the idle arm is genuine");
        // The crank has a craps arm now, so a NoWork probe has to quiet the table too or it is
        // asserting an idleness it never set up.
        _quietCrapsTable();
        vm.prank(makeAddr("anyone_sdgnrs")); // permissionless — any caller
        vm.expectRevert(abi.encodeWithSignature("NoWork()"));
        sdgnrs.gameAdvance(0);

        // Work-due arm: roll a fresh day -> advance due -> gameAdvance cranks via mineFlip (no revert).
        _warpToDayBoundary(5);
        assertTrue(game.advanceDue(), "fixture: advance due for the sDGNRS crank");
        vm.recordLogs();
        vm.prank(makeAddr("anyone_sdgnrs2"));
        sdgnrs.gameAdvance(50_000);          // MUST NOT revert — routes through mineFlip and does the work
        _assertMinerProgress(address(sdgnrs));
    }

    /// @dev MinerWork is emitted only after committed progress. A checkpoint can leave
    ///      more work due without locking RNG, and a small successful step may be unpaid.
    function _assertMinerProgress(address miner) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 signature = keccak256("MinerWork(address,uint8,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2
                || logs[i].topics[0] != signature
                || logs[i].topics[1] != bytes32(uint256(uint160(miner)))) continue;
            (, uint256 executionGas,) = abi.decode(logs[i].data, (uint8, uint256, uint256));
            assertGt(executionGas, 0, "committed work has a positive measured gas delta");
            return;
        }
        fail("miner did not commit progress");
    }

    // =========================================================================
    // Protocol-driving helpers
    // =========================================================================

    /// @dev Warp to a fresh day boundary + `offsetSeconds` (the daily reset is 82620s past midnight).
    ///      Lands deterministically in the first seconds of a NEW day so advanceDue() is true and the
    ///      removed participation windows cannot be hidden by a late-day timestamp.
    function _warpToDayBoundary(uint256 offsetSeconds) internal {
        uint256 dayLen = 1 days;
        uint256 reset = 82620;
        uint256 cur = block.timestamp;
        uint256 idx = (cur - reset) / dayLen;
        uint256 nextBoundary = (idx + 1) * dayLen + reset + offsetSeconds;
        _t = nextBoundary;
        vm.warp(_t);
    }

    /// @dev Fails if the drain runs out of rounds.
    function _settleClean(uint256 vrfWord) internal override {
        _finishReadConsumers();
        if (!_drainDelivering(vrfWord, 240)) fail("fixture: miner consumers did not settle");
    }

    function _countExpired(Vm.Log[] memory logs, address who, uint8 reason) internal view returns (uint256 count) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(game) || logs[i].topics.length < 2) continue;
            if (logs[i].topics[0] != SUB_EXPIRED_SIG) continue;
            if (uint32(uint256(logs[i].topics[1])) != game.walletIdOf_g3120(who)) continue;
            if (uint8(uint256(bytes32(logs[i].data))) == reason) count++;
        }
    }
}
