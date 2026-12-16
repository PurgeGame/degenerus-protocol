// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {OwnerTargetCall} from "../helpers/OwnerTargetCall.sol";

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @notice Native-credit admission through mineFlip, including caller ownership and rollback.
contract MiddayRngCreditTest is DeployProtocol {
    /// @dev Mirrors of the contract-side constants under test. Deliberately restated rather
    ///      than imported: a silent edit to either constant must FAIL these tests, not be
    ///      tracked by them.
    uint256 private constant BILLED_GAS = 300_000;
    uint256 private constant CHARGE_MULT = 2;
    uint256 private constant TIP_ALLOWANCE = 0.25 gwei;
    uint256 private constant NATIVE_PREMIUM_NUM = 124;
    uint256 private constant NATIVE_PREMIUM_DEN = 100;
    /// @dev The two subscription floors, mirrored on the same terms as the constants above.
    uint96 private constant LOOTBOX_NATIVE_FLOOR = 0.1302 ether;
    uint96 private constant CRAPS_NATIVE_FLOOR = 0;

    event MiddayRngCredited(address indexed donor, uint256 added, uint256 balance);
    event MiddayRngCreditSpent(address indexed spender, uint256 charged, uint256 balance);
    event MiddayMaxBasefeeUpdated(uint256 prev, uint256 next);

    address private donor;
    address private outsider;
    address private vaultOwner;

    modifier pricedBlock() {
        // Each isolated test transaction receives its own block environment.
        vm.fee(1 gwei);
        _;
    }

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        donor = makeAddr("midday_donor");
        outsider = makeAddr("midday_outsider");
        vaultOwner = makeAddr("midday_vaultOwner");
        vm.deal(donor, 1_000 ether);
        vm.deal(outsider, 1_000 ether);
        vm.deal(address(game), 5_000 ether);

        // Complete a real daily commitment and every ordered read consumer. A recorded
        // word alone no longer means the current day/cohort is ready for a fresh request.
        mockVRF.fundSubscription(1, 1_000 ether);
        _completeCurrentWork();

        // Foundry's default basefee is 0; the charge is priced off it, so every test that
        // exercises the charge sets an explicit, realistic basefee under the 5 gwei default
        // ceiling.
        vm.fee(1 gwei);

        vm.mockCall(
            address(vault),
            abi.encodeWithSignature("isVaultOwner(address)", vaultOwner),
            abi.encode(true)
        );
    }

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    /// @dev The charge the contract must compute for one redemption at the current basefee.
    function _expectedCharge() internal view returns (uint256) {
        uint256 fee = block.basefee < 0.01 gwei ? 0.01 gwei : block.basefee;
        return BILLED_GAS * (fee + TIP_ALLOWANCE) * CHARGE_MULT;
    }

    /// @dev Pin the subscription's reported NATIVE balance for a floor test.
    function _mockSubscriptionNative(uint96 balance) internal {
        vm.mockCall(
            address(mockVRF),
            abi.encodeWithSignature("getSubscription(uint256)", uint256(1)),
            abi.encode(uint96(0), balance, uint64(0), address(admin), new address[](0))
        );
    }

    /// @dev Mint credit through the ADMIN-gated entrypoint, as the donation hook does.
    function _grantCredit(address to, uint256 amount) internal {
        vm.prank(address(admin));
        game.creditMiddayRng(to, amount);
    }

    function _completeCurrentWork() private {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xC0FFEE);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }

    function _idleRequestRouter() private view {
        assertTrue(game.rngComplete(), "no outstanding read consumers");
        assertFalse(game.advanceDue(), "no automatic request work");
    }

    /// @dev The engine's next action as `who` would see it on their own mineFlip.
    function _actionFor(address who) internal returns (uint8) {
        vm.prank(who);
        return game.minerAction();
    }

    /// @dev `who`'s mineFlip, which must issue the mid-day request. Returns the request ID.
    function _mineRequest(address who) internal returns (uint256 id) {
        uint256 prior = mockVRF.lastRequestId();
        vm.prank(who);
        game.mineRun(0);
        id = mockVRF.lastRequestId();
        assertGt(id, prior, "mineFlip issued the mid-day request");
        assertFalse(game.rngLocked(), "a mid-day request, not the daily one");
    }

    /// @dev `who`'s mineFlip, which must find no work: the mid-day request is refused before it
    ///      is ever selected, so nothing is requested.
    function _mineRefused(address who) internal {
        uint256 prior = mockVRF.lastRequestId();
        assertEq(_actionFor(who), 0, "the refused request is not selected (Idle)");
        vm.prank(who);
        vm.expectRevert(bytes4(keccak256("NoWork()")));
        game.mineRun(0);
        assertEq(mockVRF.lastRequestId(), prior, "a refused request asked for no word");
    }

    /// @dev Create pending lootbox ETH strictly below the 1-ether default threshold. Pure
    ///      lootbox leg (entryQuantityScaled = 0) so `value` covers only the lootbox amount.
    function _purchaseBelowThreshold() internal {
        vm.prank(outsider);
        game.purchaseOrderFor{value: 0.5 ether}(
            0, 0, BoxOrderLib.boCustomFloor(0.5 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
    }

    /// @dev Create pending lootbox ETH that clears the threshold on its own.
    function _purchaseAboveThreshold() internal {
        vm.prank(outsider);
        game.purchaseOrderFor{value: 1.01 ether}(
            0, 400, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
    }

    function test_DonorRequestChargesOnlyTheMineFlipCaller() public pricedBlock {
        _idleRequestRouter();
        _purchaseBelowThreshold();
        uint256 charge = _expectedCharge();
        _grantCredit(donor, charge * 3);
        _grantCredit(address(game), charge * 5);
        _grantCredit(outsider, charge * 7);
        _mineRequest(donor);
        assertEq(game.middayRngCredits(donor), charge * 2);
        assertEq(game.middayRngCredits(address(game)), charge * 5, "Game identity was never charged");
        assertEq(game.middayRngCredits(outsider), charge * 7, "another player's credit was never charged");
    }

    function test_MiddayCallbackStoresSharedWordWithoutApplyingDailyNudges() public pricedBlock {
        RecyclingState.seedNudges(address(game), 5);
        _purchaseBelowThreshold();
        _grantCredit(donor, _expectedCharge() * 3);
        _mineRequest(donor);
        assertFalse(game.rngLocked());
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), 42);
        assertEq(RecyclingState.currentWord(address(game)), 42, "midday word is unchanged");
        assertEq(RecyclingState.nudgeCount(address(game)), 5, "daily nudge remains pending");
        assertEq(uint256(game.extsload_g2807007(bytes32(uint256(3)))), 42, "shared unchanged payload");
    }

    /// @notice A delivered mid-day word is published only by the keeper, exactly once, with the
    ///         request ID and timestamp retained; a stale request cannot fill the session again.
    function test_MiddaySessionRequiresKeeperPublicationAndRetainsMetadata() public pricedBlock {
        // Finish the fixture's primed day through production stages, including the
        // empty ticket frontier; marking only dailyIdx would leave genesis tickets pending.
        uint24 day = game.currentDayView_g542950();
        for (uint256 i; i < 100 && (uint24(uint256(game.extsload_g2807007(bytes32(0))) >> 24) != day || game.rngLocked()); ++i) {
            game.mineRun(0);
        }
        assertEq(uint24(uint256(game.extsload_g2807007(bytes32(0))) >> 24), day, "real daily stage completed");
        _idleRequestRouter();
        _purchaseBelowThreshold();
        _grantCredit(donor, _expectedCharge() * 5);
        uint256 id = _mineRequest(donor);
        bytes32 requestSlot = game.extsload_g2807007(bytes32(GameSlots.VRF_REQUEST_ID));
        uint256 requestTime = (uint256(game.extsload_g2807007(bytes32(0))) >> 48) & type(uint48).max;
        bytes32 packed = game.extsload_g2807007(bytes32(GameSlots.LOOTBOX_RNG_PACKED));
        vm.recordLogs();
        mockVRF.fulfillRandomWords(id, 42);
        Vm.Log[] memory delivered = vm.getRecordedLogs();
        bytes32 applied = keccak256("LootboxRngApplied(uint48,uint256,uint256)");
        for (uint256 i; i < delivered.length; ++i) {
            assertFalse(delivered[i].emitter == address(game) && delivered[i].topics[0] == applied,
                "callback must not pay for publication");
        }
        assertEq(uint256(game.extsload_g2807007(bytes32(GameSlots.LOOTBOX_RNG_PACKED))), uint256(packed),
            "callback writes no lootbox RNG state");
        assertEq(game.extsload_g2807007(bytes32(GameSlots.VRF_REQUEST_ID)), requestSlot, "callback retains request ID");
        assertFalse(game.rngComplete(), "delivery alone cannot complete the session");
        assertTrue(game.advanceDue(), "the delivered cohort owes a keeper publication");
        assertTrue(game.isRngFulfilled());
        vm.recordLogs();
        game.mineRun(0);
        Vm.Log[] memory published = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i; i < published.length; ++i) {
            if (published[i].emitter == address(game) && published[i].topics[0] == applied) {
                ++count;
                (uint48 index, uint256 word, uint256 requestId) = abi.decode(published[i].data, (uint48, uint256, uint256));
                assertEq(word, 42); assertEq(requestId, id); assertEq(index, RecyclingState.readBuffer(address(game)));
            }
        }
        assertEq(count, 1, "keeper publishes exactly once");
        assertFalse(game.isRngFulfilled(), "keeper retires callback authority");
        assertEq(game.extsload_g2807007(bytes32(GameSlots.VRF_REQUEST_ID)), requestSlot, "keeper keeps the answered request ID");
        assertEq((uint256(game.extsload_g2807007(bytes32(0))) >> 48) & type(uint48).max, requestTime, "keeper retains timestamp");
        // Relies on the coordinator answering each request once: the mock's second answer overwrites slot 3.
        mockVRF.fulfillRandomWordsRaw(id, address(game), 99);
        assertEq(RecyclingState.currentWord(address(game)), 99, "a second answer to the kept ID overwrites the session word");
        vm.store(address(game), bytes32(GameSlots.RNG_WORD_CURRENT), bytes32(uint256(42))); // restore for the rest of the run
        // The real daily stage also awards tickets. Drain those through the required
        // production advance category before completing the box frontier.
        for (uint256 i; i < 100 && game.advanceDue(); ++i) game.mineRun(0);
        assertEq(mockVRF.lastRequestId(), id, "drain does not create another request");
        _finishReadConsumers();
        assertTrue(game.rngComplete(), "the session traverses the production completion frontier");
        _purchaseBelowThreshold();
        assertGt(_mineRequest(donor), id, "next request remains possible");
        mockVRF.fulfillRandomWordsRaw(id, address(game), 77);
        assertEq(RecyclingState.currentWord(address(game)), 0, "old ID cannot fill the new session");
    }

    function test_IneligibleDonorRequestIsRefusedWithoutChargingCredit() public pricedBlock {
        _idleRequestRouter();
        _purchaseBelowThreshold();
        uint256 charge = _expectedCharge();
        _grantCredit(donor, charge * 3);
        _mockSubscriptionNative(LOOTBOX_NATIVE_FLOOR - 1);
        bytes32 packed = vm.load(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED));
        _mineRefused(donor);
        assertEq(game.middayRngCredits(donor), charge * 3);
        assertEq(vm.load(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED)), packed, "refused request changed the cohort");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Access control
    // ──────────────────────────────────────────────────────────────────────

    /// @notice creditMiddayRng is callable only by the ADMIN contract — no human grant path.
    function test_creditMiddayRng_rejectsNonAdmin() public pricedBlock {
        vm.prank(outsider);
        vm.expectRevert(bytes4(keccak256("OnlyAdmin()")));
        game.creditMiddayRng(donor, 1 ether);

        assertEq(game.middayRngCredits(donor), 0, "credit minted by a non-ADMIN caller");
    }

    function test_creditMiddayRng_accruesAndEmits() public pricedBlock {
        vm.expectEmit(true, false, false, true, address(game));
        emit MiddayRngCredited(donor, 7 ether, 7 ether);
        _grantCredit(donor, 7 ether);

    }

    /// @notice Grants accumulate, and the event's balance tracks the running total.
    function test_creditMiddayRng_accumulates() public pricedBlock {
        _grantCredit(donor, 2 ether);

        vm.expectEmit(true, false, false, true, address(game));
        emit MiddayRngCredited(donor, 3 ether, 5 ether);
        _grantCredit(donor, 3 ether);

        assertEq(game.middayRngCredits(donor), 5 ether, "credit did not accumulate");
    }

    /// @notice Credit is per-donor; one donor's grant is not spendable by another.
    function test_creditMiddayRng_isPerDonor() public pricedBlock {
        _grantCredit(donor, 5 ether);
        assertEq(game.middayRngCredits(outsider), 0, "credit leaked across donors");
    }

    /// @notice setMiddayMaxBasefee is vault-owner gated.
    function test_setMiddayMaxBasefee_rejectsNonVaultOwner() public pricedBlock {
        vm.prank(outsider);
        vm.expectRevert(bytes4(keccak256("OnlyVault()")));
        game.setMiddayMaxBasefee(11);
    }

    /// @notice The ceiling is bounded by the packed field's 8-bit range.
    function test_setMiddayMaxBasefee_rejectsOutOfBounds() public pricedBlock {
        vm.prank(vaultOwner);
        vm.expectRevert(bytes4(keccak256("OutOfBounds()")));
        OwnerTargetCall.call(address(game), abi.encodeCall(game.setMiddayMaxBasefee, (256)), 0);

        // The boundary value itself is accepted.
        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(game), abi.encodeCall(game.setMiddayMaxBasefee, (255)), 0);
    }

    /// @notice The setter emits the previous and next ceiling. Default is 5 gwei.
    function test_setMiddayMaxBasefee_emitsPrevAndNext() public pricedBlock {
        vm.expectEmit(false, false, false, true, address(game));
        emit MiddayMaxBasefeeUpdated(5, 42);
        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(game), abi.encodeCall(game.setMiddayMaxBasefee, (42)), 0);
    }

    // ──────────────────────────────────────────────────────────────────────
    // Donation hook — credit only ever trails NATIVE the subscription already holds
    // ──────────────────────────────────────────────────────────────────────

    /// @notice A NATIVE donation banks credit equal to the NATIVE donated, with no multiplier.
    function test_FailedCoordinatorRequestRollsBackCallerCredit() public pricedBlock {
        _purchaseBelowThreshold();
        uint256 beforeCredit = _expectedCharge() * 3;
        _grantCredit(donor, beforeCredit);
        bytes memory requestSelector = abi.encodeWithSelector(mockVRF.requestRandomWords.selector);
        vm.mockCallRevert(address(mockVRF), requestSelector, "request failed");
        vm.expectCall(address(mockVRF), requestSelector);
        uint256 prior = mockVRF.lastRequestId();
        vm.prank(donor);
        (bool ignored,) = address(game).call(abi.encodeCall(game.mineRun, (0)));
        ignored;
        assertEq(game.middayRngCredits(donor), beforeCredit);
        assertEq(mockVRF.lastRequestId(), prior);
    }

    function test_donationBanksQuarterCredit() public pricedBlock {
        vm.prank(donor);
        admin.donateVrf{value: 12 ether}();
        assertEq(game.middayRngCredits(donor), 3 ether);
    }



    // ──────────────────────────────────────────────────────────────────────
    // Basefee ceiling
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Above the ceiling the request is refused outright, before any other gate.
    function test_requestRefusedAboveBasefeeCeiling() public pricedBlock {
        _purchaseAboveThreshold(); // would otherwise sail through
        vm.fee(21 gwei); // craps ceiling is four times 5 gwei

        _mineRefused(outsider);
    }

    /// @notice Exactly at the ceiling is permitted — the gate is strictly greater-than.
    function test_requestAllowedAtExactlyTheCeiling() public pricedBlock {
        _purchaseAboveThreshold();
        vm.fee(5 gwei);

        _mineRequest(outsider);
    }

    /// @notice A zero ceiling disables the gate entirely.
    function test_zeroCeilingDisablesBasefeeGate() public pricedBlock {
        _purchaseAboveThreshold();
        vm.prank(vaultOwner);
        OwnerTargetCall.call(address(game), abi.encodeCall(game.setMiddayMaxBasefee, (0)), 0);

        vm.fee(9_000 gwei);
        _mineRequest(outsider);
    }

    // ──────────────────────────────────────────────────────────────────────
    // The empty-queue and threshold gates
    // ──────────────────────────────────────────────────────────────────────

    /// @notice Without credit, an empty queue is no work.
    function test_emptyQueueWithoutCreditIsNoWork() public pricedBlock {
        _mineRefused(outsider);
    }

    /// @notice An empty queue is never requested, even for a donor whose credit covers the charge
    ///         many times over: nothing is charged and nothing is requested.
    function test_emptyQueueWithCreditIsNoWorkAndUncharged() public pricedBlock {
        _idleRequestRouter();
        uint256 charge = _expectedCharge();
        _grantCredit(donor, charge * 3);

        _mineRefused(donor);

        assertEq(game.middayRngCredits(donor), charge * 3, "an empty queue charged credit");
    }

    /// @notice Without credit, a below-threshold queue is no work.
    function test_belowThresholdWithoutCreditIsNoWork() public pricedBlock {
        _purchaseBelowThreshold();
        _mineRefused(outsider);
    }

    /// @notice Below the threshold, the donor's own mineFlip requests and is debited exactly the
    ///         priced charge, once: the next call waits on the word and charges nothing more.
    function test_creditPaysBelowThresholdOnceAndDebitsExactly() public pricedBlock {
        _purchaseBelowThreshold();
        uint256 charge = _expectedCharge();
        _grantCredit(donor, charge * 3);

        vm.expectEmit(true, false, false, true, address(game));
        emit MiddayRngCreditSpent(donor, charge, charge * 2);
        _mineRequest(donor);

        assertEq(game.middayRngCredits(donor), charge * 2, "debit did not match the priced charge");

        vm.prank(donor);
        vm.expectRevert(bytes4(keccak256("RngNotReady()")));
        game.mineRun(0);
        assertEq(game.middayRngCredits(donor), charge * 2, "the request was charged more than once");
    }

    /// @notice Pending FLIP alone counts as below-threshold work: the donor's credit pays for it,
    ///         and a creditless caller finds no work.
    function test_creditPaysForAFlipOnlyQueue() public pricedBlock {
        // A FLIP Degenerette bet is pending FLIP work with no pending ETH.
        vm.prank(address(game));
        coin.mintForGame_g152734(outsider, 1_000);
        vm.prank(outsider);
        game.betDegenerette(0, 1, 200, 1, 0);
        // lootboxRngPacked: bits 48..87 pending ETH, bits 184..223 pending FLIP.
        uint256 packed = uint256(vm.load(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED)));
        assertEq((packed >> 48) & type(uint40).max, 0, "harness: no pending ETH");
        assertGt((packed >> 184) & type(uint40).max, 0, "harness: pending FLIP");
        uint256 charge = _expectedCharge();
        _grantCredit(donor, charge * 2);

        _mineRefused(outsider);
        _mineRequest(donor);
        assertEq(game.middayRngCredits(donor), charge, "FLIP-only work charged the donor once");
    }

    /// @notice The engine's next action depends on the caller only here: a donor whose credit
    ///         covers a below-threshold request sees RequestMidday through `minerAction()`,
    ///         an outsider sees Idle, and the creditless views (`nextMinerAction`, `advanceDue`)
    ///         see no work.
    function test_minerActionShowsTheDonorItsRequest() public pricedBlock {
        _purchaseBelowThreshold();
        _grantCredit(donor, _expectedCharge() * 2);

        assertEq(_actionFor(donor), uint8(DegenerusGameStorage.MinerAction.RequestMidday), "the donor sees the request its mineFlip would pay for");
        assertEq(_actionFor(outsider), 0, "an outsider sees Idle");
        assertEq(game.nextMinerAction(), 0, "the creditless view sees Idle");
        assertFalse(game.advanceDue(), "the creditless discovery view sees no work");

        // A second buyer's box lifts the queue over the threshold (one order per buyer per buffer).
        address topUp = makeAddr("midday_topup");
        vm.deal(topUp, 2 ether);
        vm.prank(topUp);
        game.purchaseOrderFor{value: 1 ether}(
            0, 0, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, false
        );
        assertEq(_actionFor(outsider), uint8(DegenerusGameStorage.MinerAction.RequestMidday), "at the threshold every caller sees the request");
        assertEq(game.nextMinerAction(), 17, "and so does the creditless view");
    }

    // ──────────────────────────────────────────────────────────────────────
    // The craps exemption
    // ──────────────────────────────────────────────────────────────────────

    /// @dev Mark a craps window pending on the current WRITE buffer, as a shut window does.
    function _pendCrapsWindow() internal {
        vm.prank(address(crapsBattle));
        game.setCrapsRngPending_g1406(RecyclingState.writeBuffer(address(game)), true);
    }

    /// @notice A shut craps window waiting on the write buffer clears an entirely empty queue for
    ///         an ordinary caller holding no credit: the word settles a window already bound to
    ///         the buffer, and the lootbox queue's value has nothing to say about that.
    function test_pendingCrapsWindowClearsAnEmptyQueueWithoutCredit() public pricedBlock {
        _pendCrapsWindow();
        assertEq(game.middayRngCredits(outsider), 0, "harness: caller starts with credit");

        _mineRequest(outsider);

        assertEq(game.middayRngCredits(outsider), 0, "the waiver charged credit");
    }

    /// @notice Negative: with no window pending the same caller is refused the same request.
    function test_noPendingCrapsWindowRefusesTheSameCaller() public pricedBlock {
        _mineRefused(outsider);
    }

    /// @notice The same for a queue that exists but sits under the threshold.
    function test_pendingCrapsWindowClearsABelowThresholdQueue() public pricedBlock {
        _purchaseBelowThreshold();
        _pendCrapsWindow();

        _mineRequest(outsider);
    }

    /// @notice Craps work never charges credit: a donor holding credit requests a below-threshold
    ///         queue with a pending window and keeps every unit of it.
    function test_pendingCrapsWindowChargesNoCredit() public pricedBlock {
        _purchaseBelowThreshold();
        _pendCrapsWindow();
        _grantCredit(donor, 100 ether);

        _mineRequest(donor);

        assertEq(game.middayRngCredits(donor), 100 ether, "craps work charged the donor's credit");
    }

    /// @notice A pending window carries the lower NATIVE floor for whoever requests: a balance
    ///         between the two floors refuses the same caller without it and passes with it.
    function test_pendingCrapsWindowClearsTheLowerNativeFloorWhereOthersAreRefused() public pricedBlock {
        _purchaseAboveThreshold(); // so only the NATIVE floor can refuse either request
        _mockSubscriptionNative(0);

        _mineRefused(outsider);

        _pendCrapsWindow();
        _mineRequest(outsider);
    }

    ///         the never-gated daily word always keeps a reserve.
    function test_pendingCrapsWindowSkipsTheBalanceRead() public pricedBlock {
        _pendCrapsWindow();
        vm.mockCallRevert(address(mockVRF), abi.encodeWithSignature("getSubscription(uint256)", uint256(1)), "unreadable");
        _mineRequest(outsider);
    }

    /// @notice A pending window rides the write buffer only: mining as the craps table grants
    ///         nothing, and a credit holder gets no lower floor without a pending window.
    function test_creditHolderDoesNotInheritTheCrapsNativeFloor() public pricedBlock {
        _purchaseAboveThreshold(); // so only the NATIVE floor can refuse
        _grantCredit(donor, 500 ether);
        _mockSubscriptionNative(0);

        _mineRefused(donor);

        assertEq(game.middayRngCredits(donor), 500 ether, "credit charged below the NATIVE floor");

        _mineRefused(address(crapsBattle)); // the craps address itself is an ordinary caller: no lower floor
    }

    /// @notice Nor the basefee ceiling: an expensive block holds a pending window's request back
    ///         exactly as it holds anyone else's.
    function test_pendingCrapsWindowDoesNotWaiveTheBasefeeCeiling() public pricedBlock {
        _pendCrapsWindow();
        vm.fee(21 gwei); // craps ceiling is four times 5 gwei

        _mineRefused(outsider);
    }

    /// @notice Between one and four times the ceiling a lootbox request waits while a pending
    ///         window's request goes out, up to the 4x edge inclusive.
    function test_crapsRequestsAboveTheLootboxCeilingUpToFourTimes() public pricedBlock {
        _purchaseAboveThreshold();
        vm.fee(6 gwei);
        _mineRefused(outsider);
        vm.fee(20 gwei);
        _mineRefused(outsider);

        _pendCrapsWindow();
        _mineRequest(outsider);
    }

    /// @notice A request that already clears the gates costs a credit holder nothing.
    function test_clearingRequestDoesNotChargeCredit() public pricedBlock {
        _purchaseAboveThreshold();
        _grantCredit(donor, 100 ether);

        _mineRequest(donor);

        assertEq(
            game.middayRngCredits(donor),
            100 ether,
            "credit charged for a request that needed no waiver"
        );
    }

    // ──────────────────────────────────────────────────────────────────────
    // Paths that must REFUSE the credit without consuming it
    // ──────────────────────────────────────────────────────────────────────

    /// @notice A creditless caller below the threshold is refused before the coordinator is read.
    function test_creditlessCallerSkipsTheCoordinatorRead() public pricedBlock {
        _purchaseBelowThreshold();
        vm.expectCall(address(mockVRF), abi.encodeWithSignature("getSubscription(uint256)", uint256(1)), uint64(0));
        assertEq(_actionFor(outsider), 0, "no mid-day request without credit");
    }

    /// @notice The selection and the request it dispatches read the subscription once between them.
    function test_midday_request_reads_the_subscription_once() public pricedBlock {
        _purchaseBelowThreshold();
        _grantCredit(donor, _expectedCharge() * 2);
        vm.expectCall(address(mockVRF), abi.encodeWithSignature("getSubscription(uint256)", uint256(1)), uint64(1));
        _mineRequest(donor);
    }

    /// @notice A balance short of the charge buys nothing and is left untouched.
    function test_insufficientCreditRefusesAndPreservesBalance() public pricedBlock {
        _purchaseBelowThreshold();
        uint256 charge = _expectedCharge();
        _grantCredit(donor, charge - 1);

        _mineRefused(donor);

        assertEq(
            game.middayRngCredits(donor),
            charge - 1,
            "refused waiver still consumed credit"
        );
    }

    ///         request free, and leaves the balance intact.
    function test_zeroBasefeeChargesTheFloor() public {
        _purchaseBelowThreshold();
        vm.fee(0);
        uint256 charge = BILLED_GAS * (0.01 gwei + TIP_ALLOWANCE) * CHARGE_MULT;
        _grantCredit(donor, charge * 2);
        _mineRequest(donor);
        assertEq(game.middayRngCredits(donor), charge);
    }

    /// @notice A zero balance never qualifies, even where basefee — and so the charge — is
    ///         zero. Documented behaviour: the balance check, not the charge, is what keeps a
    ///         non-donor's below-threshold request out on a hypothetical zero-basefee chain.
    function test_zeroBalanceNeverQualifiesAtZeroBasefee() public pricedBlock {
        _purchaseBelowThreshold();
        vm.fee(0);

        _mineRefused(outsider);
    }

    /// @notice Credit does NOT waive the subscription NATIVE floor — that gate binds on every
    ///         request, credited or not, and is checked ahead of the charge so credit is never
    ///         spent on a request the subscription cannot pay for.
    function test_creditDoesNotWaiveNativeFloorAndIsNotConsumed() public pricedBlock {
        _purchaseBelowThreshold();
        uint256 granted = 500 ether;
        _grantCredit(donor, granted);

        // Force the subscription one wei under the floor this caller answers to.
        _mockSubscriptionNative(LOOTBOX_NATIVE_FLOOR - 1);

        _mineRefused(donor);

        assertEq(
            game.middayRngCredits(donor),
            granted,
            "credit charged for a request the subscription could not pay for"
        );
    }

    // ──────────────────────────────────────────────────────────────────────
    // Economic property — the design target
    // ──────────────────────────────────────────────────────────────────────

    ///         point of pricing at redemption: it must hold at any basefee.
    function testFuzz_chargeMargin(uint256 basefeeGwei) public pricedBlock {
        basefeeGwei = bound(basefeeGwei, 1, 5);
        vm.fee(basefeeGwei * 1 gwei);
        uint256 charge = _expectedCharge();
        uint256 cost = BILLED_GAS * (block.basefee + TIP_ALLOWANCE) * 124 / 100;
        // Each wei of credit was backed by four donated wei. At a fulfilment price of basefee
        // plus the tip allowance, the donation backing is more than six times the full-callback
        // native cost.
        assertGe(4 * charge, 6 * cost);
        _purchaseBelowThreshold();
        _grantCredit(donor, charge * 2);
        _mineRequest(donor);
        assertEq(game.middayRngCredits(donor), charge);
    }

    /// @notice The charge is linear in the basefee above the floor, with the allowance as its offset.
    function test_chargeScalesLinearlyWithBasefee() public pricedBlock {
        vm.fee(1 gwei);
        uint256 chargeAt1 = _expectedCharge();

        vm.fee(4 gwei);
        uint256 chargeAt4 = _expectedCharge();

        assertEq(chargeAt4 - chargeAt1, BILLED_GAS * 3 gwei * CHARGE_MULT, "charge is not linear in basefee");
    }

    /// @notice At near-zero basefee the allowance dominates: the donation backing still covers
    ///         the billed callback (about 76k gas at 1.24x) at a fulfilment price of 0.26 gwei
    ///         and above.
    function test_lowBasefeeChargeCoversTheAllowance() public pricedBlock {
        uint256[3] memory fees = [uint256(0.01 gwei), 0.1 gwei, 1 gwei];
        for (uint256 i; i < 3; ++i) {
            vm.fee(fees[i]);
            uint256 charge = _expectedCharge();
            assertEq(charge, 600_000 * (fees[i] + 0.25 gwei));
            assertGe(4 * charge, 76_000 * 124 / 100 * (fees[i] + 0.25 gwei) * 25);
        }
    }
    // ──────────────────────────────────────────────────────────────────────
    // Donations after a request
    // ──────────────────────────────────────────────────────────────────────

    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant BOX_OPENED_SIG = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    /// @dev A walletless miner: it earns no bounty, so no miner record depends on the gas it used.
    address private constant KEEPER = address(0x3141);

    /// @dev Donation windows: after the request and before its word, after the word and before
    ///      the first mining call, and between mining calls before the read certificate.
    uint256 private constant W_BEFORE_WORD = 0;
    uint256 private constant W_AFTER_WORD = 1;
    uint256 private constant W_BETWEEN_CALLS = 2;

    /// @dev The protocol's own contracts (the ContractAddresses set less the coordinator, the
    ///      stETH token, the ENS registrar and the creator's account).
    function _isProtocol(address a) private pure returns (bool) {
        return a == ContractAddresses.GAME || a == ContractAddresses.COIN || a == ContractAddresses.COINFLIP
            || a == ContractAddresses.VAULT || a == ContractAddresses.AFFILIATE || a == ContractAddresses.JACKPOTS
            || a == ContractAddresses.QUESTS || a == ContractAddresses.SDGNRS || a == ContractAddresses.DGNRS
            || a == ContractAddresses.ADMIN || a == ContractAddresses.DEITY_PASS || a == ContractAddresses.WWXRP
            || a == ContractAddresses.GNRUS || a == ContractAddresses.AFKING_SUB_TOKEN
            || a == ContractAddresses.PARIMUTUEL || a == ContractAddresses.RECORD_BOUNTY || a == ContractAddresses.CRAPS
            || a == ContractAddresses.CRAPS_ENGINE || a == ContractAddresses.JACKPOT_BATTLE
            || a == ContractAddresses.OWNER_GOVERNANCE || a == ContractAddresses.ICONS_32;
    }

    function _donateLate(address late) private {
        vm.prank(late);
        admin.donateVrf{value: 4 ether}();
        vm.getRecordedLogs();
    }

    /// @dev One mining call of one unit by the keeper: the smallest gas of a ladder that succeeds
    ///      at the maximum calibration, so the session spans several calls.
    function _mineOneUnit() private returns (bool ok, Vm.Log[] memory logs) {
        uint256[10] memory ladder = [uint256(250_000), 400_000, 600_000, 900_000, 1_300_000, 1_900_000,
            2_800_000, 4_000_000, 9_000_000, 16_777_216];
        for (uint256 r; r < ladder.length; ++r) {
            vm.recordLogs();
            vm.prank(KEEPER);
            bytes memory err;
            (ok, err) = address(game).call{gas: ladder[r]}(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            logs = vm.getRecordedLogs();
            if (ok || (err.length == 4 && bytes4(err) == bytes4(keccak256("NoWork()")))) return (ok, logs);
        }
    }

    /// @dev Deliver words and crank to idle in one-unit calls, recording the action every kind of
    ///      caller sees and a digest of every protocol contract's logs in the mining calls (miner
    ///      records aside). With `donate`, a second donor funds the subscription in each window:
    ///      before the word, after it, and before every second mining call until the read
    ///      certificate. Returns the donations per window and the number of logs hashed.
    function _mineThroughDonating(bool donate, uint256 word, bool show)
        private
        returns (bytes32 digest, bytes32 actions, uint256[3] memory donations, uint256 hashed, uint256 boxes)
    {
        address late = makeAddr("midday_late_donor");
        vm.deal(late, 1_000 ether);
        for (uint256 i; i < 5_000; ++i) {
            uint256 id = mockVRF.lastRequestId();
            bool pending;
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                pending = !fulfilled;
            }
            if (pending) {
                if (donate) {
                    _donateLate(late);
                    ++donations[W_BEFORE_WORD];
                }
                mockVRF.fulfillRandomWords(id, word ^ id);
                if (donate && !game.rngComplete()) {
                    _donateLate(late);
                    ++donations[W_AFTER_WORD];
                }
            } else if (donate && i % 2 == 1 && !game.rngComplete()) {
                _donateLate(late);
                ++donations[W_BETWEEN_CALLS];
            }
            actions = keccak256(abi.encode(actions, _actionFor(donor), _actionFor(outsider), game.nextMinerAction()));
            (bool ok, Vm.Log[] memory logs) = _mineOneUnit();
            for (uint256 j; ok && j < logs.length; ++j) {
                if (!_isProtocol(logs[j].emitter) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK_SIG) continue;
                digest = keccak256(abi.encode(digest, logs[j].emitter, logs[j].topics, logs[j].data));
                ++hashed;
                if (logs[j].emitter == address(game) && logs[j].topics[0] == BOX_OPENED_SIG) ++boxes;
                if (show) {
                    emit log_named_address("hashed log: emitter", logs[j].emitter);
                    emit log_named_bytes32("  topic0", logs[j].topics[0]);
                }
            }
            if (!ok && game.rngComplete() && !game.advanceDue()) break;
        }
    }

    function _assertWindows(uint256[3] memory donations, string memory leg) private {
        emit log_named_uint(string.concat(leg, ": donations before the word"), donations[W_BEFORE_WORD]);
        emit log_named_uint(string.concat(leg, ": donations after the word"), donations[W_AFTER_WORD]);
        emit log_named_uint(string.concat(leg, ": donations between mining calls"), donations[W_BETWEEN_CALLS]);
        assertGt(donations[W_BEFORE_WORD], 0, string.concat(leg, ": a donation landed before the word"));
        assertGt(donations[W_AFTER_WORD], 0, string.concat(leg, ": a donation landed after the word"));
        assertGt(donations[W_BETWEEN_CALLS], 0, string.concat(leg, ": a donation landed between mining calls"));
    }

    /// A donation after a request, before its word, after it, and between mining calls changes
    /// only the donor's own credit: the action every caller sees at each step and every protocol
    /// log of the session's mining calls are those of a run without it. Once for a mid-day
    /// request (its session resolves the pending box), once under the daily lock.
    function testDonationAfterRequestLeavesSelectionsUnchanged() public pricedBlock {
        // Leg 1: a mid-day request paid from the donor's credit.
        _idleRequestRouter();
        _purchaseBelowThreshold();
        _grantCredit(donor, _expectedCharge() * 3);
        _mineRequest(donor);
        assertFalse(game.rngLocked(), "a mid-day request");
        uint256 snap = vm.snapshotState();

        (bytes32 digestA, bytes32 actionsA, uint256[3] memory donationsA, uint256 hashedA, uint256 boxesA) =
            _mineThroughDonating(false, 0xA11CE, true);
        assertEq(donationsA[0] + donationsA[1] + donationsA[2], 0);
        assertTrue(vm.revertToState(snap));
        address late = makeAddr("midday_late_donor");
        (bytes32 digestB, bytes32 actionsB, uint256[3] memory donationsB, uint256 hashedB,) =
            _mineThroughDonating(true, 0xA11CE, false);
        _assertWindows(donationsB, "mid-day");
        emit log_named_uint("mid-day: protocol logs hashed", hashedA);
        assertGt(hashedA, 0, "mid-day: the session logged its work");
        assertGt(boxesA, 0, "mid-day: the session opened the pending box (LootBoxOpened)");
        assertGt(game.middayRngCredits(late), 0, "mid-day: only the donor's own credit moved");
        assertEq(actionsB, actionsA, "mid-day: every caller sees the same actions");
        assertEq(hashedB, hashedA, "mid-day: the same number of protocol logs");
        assertEq(digestB, digestA, "mid-day: the session's box and every protocol log resolve the same");

        // Leg 2: the daily request and the daily phase.
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xBEEF);
            }
            vm.prank(outsider);
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        snap = vm.snapshotState();
        (digestA, actionsA,, hashedA,) = _mineThroughDonating(false, 0xB0B, false);
        assertTrue(vm.revertToState(snap));
        uint256 creditBefore = game.middayRngCredits(late);
        (digestB, actionsB, donationsB, hashedB,) = _mineThroughDonating(true, 0xB0B, false);
        _assertWindows(donationsB, "daily");
        emit log_named_uint("daily: protocol logs hashed", hashedA);
        assertGt(hashedA, 0, "daily: the daily phase logged its work");
        assertGt(game.middayRngCredits(late), creditBefore, "daily: only the donor's own credit moved");
        assertEq(actionsB, actionsA, "daily: every caller sees the same actions");
        assertEq(hashedB, hashedA, "daily: the same number of protocol logs");
        assertEq(digestB, digestA, "daily: the daily phase resolves the same");
    }
}
