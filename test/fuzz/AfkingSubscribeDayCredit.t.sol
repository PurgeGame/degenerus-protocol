// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {QaSlots} from "../helpers/QaSlots.sol";
import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {BitPackingLib} from "../../contracts/libraries/BitPackingLib.sol";

/// @notice A run credits from the day after it starts, so a manual primary completed on the start
///         day credits like one off a run: +1 on the run's streak and the 100-FLIP slot-0 reward
///         (unless an earlier run already delivered that day).
///         Subscribing alone credits nothing, later run days stay streak-neutral, the completion
///         mask dedups within a day, and the protocol seats never take the start-day credit. After
///         a run is cancelled on a day it delivered, a manual primary that day is streak-neutral
///         and unpaid, as on a run day, and still records the level mint streak.
contract AfkingSubscribeDayCreditTest is DeployProtocol {
    uint256 private constant STATE_ROOT = QaSlots.STATE;
    uint256 private constant ACTIVE_ROOT = QaSlots.ACTIVE;
    uint256 private constant OFF_LAST_COMPLETED = 0;
    uint256 private constant OFF_LAST_ACTIVE = 3;
    uint256 private constant OFF_STREAK = 9;
    uint256 private constant OFF_MASK = 24;
    uint256 private constant OFF_AFKING_SINCE = 26;
    uint256 private constant SLOT0_REWARD = 100;

    bytes32 private constant E_COMPLETED = keccak256("QuestCompleted(uint32,uint24,uint8,uint8,uint32,uint256)");

    uint256 private price;
    uint256 private _lastFulfilledReqId;
    uint256 private _t;
    uint256 private _nonce;

    function setUp() public {
        _deployProtocol();
        (,,,, price) = game.purchaseInfo_g1027();
        _t = block.timestamp + 1 days;
        vm.warp(_t);
        vm.deal(address(game), 5_000_000 ether);
        _finishSubscriptionWindow();
        assertEq(_questDay(), _fixtureGameDay(), "non-vacuity: today's quests are rolled");
    }

    // =====================================================================
    // Scenarios
    // =====================================================================

    function test_SubscribeAloneCreditsNothing() public {
        address p = makeAddr("subOnly");
        uint32 id = _fund(p);
        uint256 streak0 = _field(id, OFF_STREAK, 16);
        uint256 flip0 = coinflip.coinflipAmountById(id);

        vm.recordLogs();
        _subscribe(p);
        (uint256 n,,) = _completions(id, vm.getRecordedLogs());

        assertEq(n, 0, "no completion");
        assertEq(_field(id, OFF_MASK, 8), 0, "no slot marked");
        assertEq(_checkpointStreak(id), streak0, "the run snapshots the streak as it was");
        assertEq(_field(id, OFF_AFKING_SINCE, 24), _fixtureGameDay(), "the run's start day");
        assertEq(coinflip.coinflipAmountById(id), flip0, "subscribing pays no FLIP");
        assertEq(coin.balanceOf(p), 0, "subscribing mints no FLIP");
    }

    function test_SubscribeThenBuyCreditsTheStartDayOnce() public {
        address p = makeAddr("subFirst");
        address control = makeAddr("control");
        uint32 id = _fund(p);
        uint32 cid = _fund(control);
        _subscribe(p);
        uint256 checkpoint0 = _checkpointStreak(id);
        uint256 manual0 = _field(id, OFF_STREAK, 16);
        uint256 flip0 = coinflip.coinflipAmountById(id);
        uint256 cflip0 = coinflip.coinflipAmountById(cid);

        vm.recordLogs();
        _buy(p);
        (uint256 n, uint256 reward, uint8 slot) = _completions(id, vm.getRecordedLogs());
        _buy(control);

        assertEq(n, 1, "one completion");
        assertEq(slot, 0, "the primary");
        assertEq(reward, SLOT0_REWARD, "the slot-0 reward");
        assertEq(_checkpointStreak(id), checkpoint0 + 1, "+1 reaches the run");
        assertEq(_field(id, OFF_STREAK, 16), manual0, "the dormant manual streak stays put");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), _questDay(), "a funded mint day");
        assertEq(
            coinflip.coinflipAmountById(id) - flip0,
            coinflip.coinflipAmountById(cid) - cflip0,
            "paid exactly like a non-afking buyer"
        );

        vm.recordLogs();
        _buy(p);
        (n,,) = _completions(id, vm.getRecordedLogs());
        assertEq(n, 0, "the mask dedups a second buy");
        assertEq(_checkpointStreak(id), checkpoint0 + 1);
    }

    function test_BuyThenSubscribeCreditsNothingExtra() public {
        address p = makeAddr("buyFirst");
        uint32 id = _fund(p);
        _buy(p);
        uint256 streak1 = _field(id, OFF_STREAK, 16);
        assertEq(_field(id, OFF_MASK, 8) & 1, 1, "non-vacuity: the buy completed the primary");

        vm.recordLogs();
        _subscribe(p);
        _buy(p);
        (uint256 n,,) = _completions(id, vm.getRecordedLogs());

        assertEq(n, 0, "no completion");
        assertEq(_checkpointStreak(id), streak1, "the snapshot already includes the buy");
    }

    function test_ResubscribeSameDayCannotDoubleCredit() public {
        address p = makeAddr("resub");
        uint32 id = _fund(p);
        _subscribe(p);
        _buy(p);
        uint256 credited = _checkpointStreak(id);
        vm.prank(p);
        game.subscribe(0, false, 0, 0);
        assertEq(_field(id, OFF_AFKING_SINCE, 24), 0, "non-vacuity: the run ended");
        assertEq(_field(id, OFF_STREAK, 16), credited, "the handback carries the start-day credit");

        vm.recordLogs();
        _subscribe(p);
        _buy(p);
        (uint256 n,,) = _completions(id, vm.getRecordedLogs());

        assertEq(n, 0, "no second credit");
        assertEq(_checkpointStreak(id), credited, "the snapshot carries the single credit");
    }

    function test_LaterDayBuyStaysNeutral() public {
        address p = makeAddr("laterDay");
        address control = makeAddr("controlLater");
        uint32 id = _fund(p);
        uint32 cid = _fund(control);
        _subscribe(p);
        _deliverDay();
        assertEq(_questDay(), _fixtureGameDay(), "non-vacuity: the next day's quests are rolled");
        assertGt(_fixtureGameDay(), _field(id, OFF_AFKING_SINCE, 24), "non-vacuity: a later run day");
        uint256 checkpoint1 = _checkpointStreak(id);
        uint256 flip1 = coinflip.coinflipAmountById(id);
        uint256 cflip1 = coinflip.coinflipAmountById(cid);

        vm.recordLogs();
        _buy(p);
        (uint256 n, uint256 reward, uint8 slot) = _completions(id, vm.getRecordedLogs());
        _buy(control);

        assertEq(n, 1);
        assertEq(slot, 0);
        assertEq(reward, 0, "the run credits this day");
        assertEq(_checkpointStreak(id), checkpoint1, "streak-neutral");
        assertEq(
            coinflip.coinflipAmountById(id) - flip1 + SLOT0_REWARD,
            coinflip.coinflipAmountById(cid) - cflip1,
            "no slot-0 reward"
        );
    }

    /// @notice The run's settlement credits its last delivered day, so cancelling after that
    ///         day's pass and then buying by hand credits nothing more for the day: the primary
    ///         completes unpaid and streak-neutral, and the buy still records the mint streak.
    function test_CancelAfterThePassThenBuyCreditsTheEndDayOnce() public {
        address p = makeAddr("cancelLater");
        address control = makeAddr("controlCancelLater");
        uint32 id = _fund(p);
        uint32 cid = _fund(control);
        _subscribe(p);
        _deliverDay();
        assertEq(_questDay(), _fixtureGameDay(), "non-vacuity: today's quests are rolled");
        assertGt(_fixtureGameDay(), _field(id, OFF_AFKING_SINCE, 24), "non-vacuity: a later run day");
        uint256 flipBefore = coinflip.coinflipAmountById(id);

        vm.prank(p);
        game.subscribe(0, false, 0, 0);
        assertEq(_field(id, OFF_AFKING_SINCE, 24), 0, "non-vacuity: the run ended");
        assertEq(coinflip.coinflipAmountById(id) - flipBefore, SLOT0_REWARD, "non-vacuity: the settlement paid the day");
        uint256 streakAfterCancel = _field(id, OFF_STREAK, 16);
        assertEq(_field(id, OFF_LAST_COMPLETED, 24), _fixtureGameDay(), "the delivered day is stamped as credited");
        assertEq(_mintLastCompleted(p), 0, "non-vacuity: no mint streak recorded before the manual buy");

        uint256 flipAfterCancel = coinflip.coinflipAmountById(id);
        uint256 cflip0 = coinflip.coinflipAmountById(cid);
        vm.recordLogs();
        _buy(p);
        (uint256 n, uint256 reward, uint8 slot) = _completions(id, vm.getRecordedLogs());
        _buy(control);
        assertEq(n, 1, "the primary completes");
        assertEq(slot, 0, "the primary");
        assertEq(reward, 0, "the run already paid this day's slot-0 reward");
        assertEq(_field(id, OFF_STREAK, 16), streakAfterCancel, "no second streak point for the day");
        assertGt(_mintLastCompleted(p), 0, "the buy records the level mint streak");
        assertEq(_mintLastCompleted(p), _mintLastCompleted(control), "at the level a non-afking buyer records");
        assertEq(
            coinflip.coinflipAmountById(id) - flipAfterCancel + SLOT0_REWARD,
            coinflip.coinflipAmountById(cid) - cflip0,
            "the buy pays its ordinary purchase bonus and no second slot-0 reward"
        );
    }

    /// @notice A run does not credit its start day, so a run cancelled on the day it began
    ///         leaves that day's primary open: the manual buy credits it once.
    function test_CancelOnTheStartDayThenBuyStillCreditsTheDay() public {
        address p = makeAddr("cancelSameDay");
        address control = makeAddr("controlSameDay");
        uint32 id = _fund(p);
        uint32 cid = _fund(control);
        _subscribe(p);
        uint256 flip0 = coinflip.coinflipAmountById(id);
        uint256 cflip0 = coinflip.coinflipAmountById(cid);
        vm.prank(p);
        game.subscribe(0, false, 0, 0);
        assertEq(_field(id, OFF_AFKING_SINCE, 24), 0, "non-vacuity: the run ended");
        assertEq(coinflip.coinflipAmountById(id), flip0, "non-vacuity: the run settled no day");
        assertEq(_field(id, OFF_MASK, 8) & 1, 0, "the start day's primary stays open");
        assertLt(_field(id, OFF_LAST_COMPLETED, 24), _fixtureGameDay(), "the start day is not stamped as credited");
        uint256 streak0 = _field(id, OFF_STREAK, 16);

        vm.recordLogs();
        _buy(p);
        (uint256 n, uint256 reward, uint8 slot) = _completions(id, vm.getRecordedLogs());
        _buy(control);
        assertEq(n, 1, "one completion");
        assertEq(slot, 0, "the primary");
        assertEq(reward, SLOT0_REWARD, "the slot-0 reward");
        assertEq(_field(id, OFF_STREAK, 16), streak0 + 1, "+1 on the manual streak");
        assertEq(
            coinflip.coinflipAmountById(id) - flip0,
            coinflip.coinflipAmountById(cid) - cflip0,
            "paid exactly like a non-afking buyer"
        );
    }

    /// @notice A run cancelled on its start day delivered nothing, so with no purchase that day is
    ///         billed as missed at the next day's buy, exactly as if no run had existed.
    function test_CancelOnTheStartDayLeavesTheDayBillable() public {
        address p = makeAddr("startDayBilled");
        uint32 id = _fund(p);
        _buy(p);
        assertEq(_field(id, OFF_STREAK, 16), 1, "non-vacuity: a live streak");
        uint256 anchor = _field(id, OFF_LAST_ACTIVE, 24);
        _deliverDay();
        assertGt(_fixtureGameDay(), anchor, "non-vacuity: the next day");
        _subscribe(p);
        vm.prank(p);
        game.subscribe(0, false, 0, 0);
        assertEq(_field(id, OFF_AFKING_SINCE, 24), 0, "non-vacuity: the run ended");
        assertEq(_field(id, OFF_LAST_ACTIVE, 24), anchor, "the start day is not an anchor");
        _deliverDay();

        _buy(p);
        assertEq(_field(id, OFF_STREAK, 16), 1, "the start day was missed: reset, then the day's primary");
    }

    /// @notice Ending a run after its delivered day and starting another the same day cannot
    ///         earn the start-day credit on top of the settled day.
    function test_CancelAfterThePassThenResubscribeCannotDoubleCredit() public {
        address p = makeAddr("cancelResub");
        uint32 id = _fund(p);
        _subscribe(p);
        _deliverDay();
        assertGt(_fixtureGameDay(), _field(id, OFF_AFKING_SINCE, 24), "non-vacuity: a later run day");
        vm.prank(p);
        game.subscribe(0, false, 0, 0);
        uint256 handed = _field(id, OFF_STREAK, 16);

        vm.recordLogs();
        _subscribe(p);
        _buy(p);
        (uint256 n, uint256 reward,) = _completions(id, vm.getRecordedLogs());
        assertEq(n, 1, "the primary completes");
        assertEq(reward, 0, "no start-day reward on a day the earlier run already credited");
        assertEq(_checkpointStreak(id), handed, "the new run keeps the single credit");
    }

    /// @notice The stamp is for the delivered day only: the next day's primary pays in full and
    ///         no day is billed as missed.
    function test_DayAfterAHandbackThePrimaryPaysInFull() public {
        address p = makeAddr("nextDay");
        uint32 id = _fund(p);
        _subscribe(p);
        _deliverDay();
        vm.prank(p);
        game.subscribe(0, false, 0, 0);
        uint256 handed = _field(id, OFF_STREAK, 16);
        _deliverDay();
        assertEq(_questDay(), _fixtureGameDay(), "non-vacuity: the next day's quests are rolled");
        assertGt(_fixtureGameDay(), _field(id, OFF_LAST_COMPLETED, 24), "non-vacuity: a day after the stamp");

        vm.recordLogs();
        _buy(p);
        (uint256 n, uint256 reward, uint8 slot) = _completions(id, vm.getRecordedLogs());
        assertEq(n, 1, "one completion");
        assertEq(slot, 0, "the primary");
        assertEq(reward, SLOT0_REWARD, "the slot-0 reward");
        assertEq(_field(id, OFF_STREAK, 16), handed + 1, "+1 on the handed-back streak, nothing billed");
    }

    /// @notice An unfunded member expires at the next daily pass with its endpoint on the last
    ///         delivered day, so the new day's primary is open and pays in full.
    function test_ExpiredRunLeavesTheNewDayOpen() public {
        address p = makeAddr("expires");
        uint32 id = _fund(p);
        _subscribe(p);
        _deliverDay();
        uint256 funding = game.afkingFundingOf(p);
        vm.prank(p);
        game.withdrawAfkingFunding(0, funding);
        _deliverDay();
        assertEq(_field(id, OFF_AFKING_SINCE, 24), 0, "non-vacuity: the unfunded run expired");
        assertEq(_questDay(), _fixtureGameDay(), "non-vacuity: today's quests are rolled");
        assertLt(_field(id, OFF_LAST_COMPLETED, 24), _fixtureGameDay(), "the stamp is the last delivered day");
        uint256 handed = _field(id, OFF_STREAK, 16);

        vm.recordLogs();
        _buy(p);
        (uint256 n, uint256 reward, uint8 slot) = _completions(id, vm.getRecordedLogs());
        assertEq(n, 1, "one completion");
        assertEq(slot, 0, "the primary");
        assertEq(reward, SLOT0_REWARD, "the slot-0 reward");
        assertEq(_field(id, OFF_STREAK, 16), handed + 1, "+1 on the handed-back streak");
    }

    function test_ProtocolSeatTakesNoStartDayCredit() public {
        uint32 id = 1; // the Vault
        uint24 day = _questDay();
        bytes32 slot = keccak256(abi.encode(uint256(id), STATE_ROOT));
        uint256 w = uint256(vm.load(address(quests), slot));
        w = (w & ~(uint256(0xffffff) << (OFF_AFKING_SINCE * 8))) | (uint256(day) << (OFF_AFKING_SINCE * 8));
        vm.store(address(quests), slot, bytes32(w));
        vm.expectCall(address(game), abi.encodeCall(game.recordAfkingSecondary_g3316, (id, 1)), 0);
        vm.recordLogs();
        vm.prank(ContractAddresses.COIN);
        (uint256 reward,,, bool completed,) =
            quests.handlePurchase_g23478(_fixtureGameDay(), id, price, 0, 0, price, price);
        (uint256 n, uint256 eventReward, uint8 slot0) = _completions(id, vm.getRecordedLogs());

        assertTrue(completed, "non-vacuity: the primary completes");
        assertEq(slot0, 0);
        assertGt(n, 0);
        assertEq(reward, 0, "no reward");
        assertEq(eventReward, 0, "no reward on any completion");
    }

    // =====================================================================
    // Helpers
    // =====================================================================

    function _fund(address p) private returns (uint32 id) {
        id = game.walletIdOf_g3120(p);
        if (id == 0) id = _giveWalletId(p);
        vm.deal(address(this), 50 ether);
        game.depositAfkingFunding{value: 50 ether}(id);
    }

    function _subscribe(address p) private {
        uint256 seat = _grantSeat(p);
        vm.prank(p);
        game.subscribe(0, false, 1, seat);
    }

    function _buy(address p) private {
        vm.deal(p, p.balance + price);
        vm.prank(p);
        game.purchaseOrderFor{value: price}(0, 400, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    function _completions(uint32 id, Vm.Log[] memory logs)
        private pure returns (uint256 n, uint256 reward, uint8 slot)
    {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.topics.length != 4 || l.topics[0] != E_COMPLETED) continue;
            if (uint256(l.topics[1]) != id) continue;
            (,, uint256 r) = abi.decode(l.data, (uint8, uint32, uint256));
            if (n == 0) slot = uint8(uint256(l.topics[3]));
            ++n;
            reward += r;
        }
    }

    function _field(uint32 id, uint256 offset, uint256 width) private view returns (uint256) {
        uint256 w = uint256(vm.load(address(quests), keccak256(abi.encode(uint256(id), STATE_ROOT))));
        return (w >> (offset * 8)) & ((uint256(1) << width) - 1);
    }

    function _questDay() private view returns (uint24) {
        return uint24(uint256(vm.load(address(quests), bytes32(ACTIVE_ROOT))));
    }

    function _mintLastCompleted(address who) private view returns (uint256) {
        return (game.mintPackedFor(who) >> BitPackingLib.MINT_STREAK_LAST_COMPLETED_SHIFT) & BitPackingLib.MASK_24;
    }

    function _checkpointStreak(uint32 id) private view returns (uint256) {
        (uint256 lane,) = GameSlotKeys.subLane(address(game), id);
        return (lane >> 69) & 0xffff;
    }

    /// @dev One funded day for the live set: the new-day pass, then open the pending boxes.
    function _deliverDay() private {
        uint256 w = uint256(keccak256(abi.encode("dayCredit", _nonce++))) | 1;
        _settle(w ^ 0xF00D);
        _t += 1 days;
        vm.warp(_t);
        _settle(w);
        _settle(uint256(keccak256(abi.encode("clean", w))) | 1);
        vm.startPrank(makeAddr("deliver_opener"));
        _mineAll(64);
        vm.stopPrank();
        _finishSubscriptionWindow();
    }

    function _settle(uint256 vrfWord) private {
        for (uint256 d; d < 240; d++) {
            if (!game.advanceDue() && !game.rngLocked()) return;
            _fulfill(vrfWord);
            if (!game.advanceDue() && !game.rngLocked()) return;
            game.mineRun(0);
            _fulfill(vrfWord);
        }
    }

    function _fulfill(uint256 vrfWord) private {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId != _lastFulfilledReqId && reqId > 0) {
            (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
            if (!fulfilled) {
                mockVRF.fulfillRandomWords(reqId, vrfWord);
                _lastFulfilledReqId = reqId;
            }
        }
    }
}

/// @notice The protocol seats begin in the Vault / sDGNRS constructors and stay out of the
///         start-day credit: bootstrap completes no quest for them.
contract AfkingSubscribeDayCreditProtocolSeatsTest is DeployProtocol {
    bytes32 private constant E_COMPLETED = keccak256("QuestCompleted(uint32,uint24,uint8,uint8,uint32,uint256)");

    function test_ProtocolSeatsUnchangedAtBootstrap() public {
        vm.recordLogs();
        _deployProtocol();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint32 id = 1; id <= 2; ++id) {
            (, uint256 position1) = GameSlotKeys.subLane(address(game), id);
            assertGt(position1, 0, "non-vacuity: the protocol seat is a member");
            uint256 w = uint256(vm.load(address(quests), keccak256(abi.encode(uint256(id), QaSlots.STATE))));
            assertGt((w >> (26 * 8)) & 0xffffff, 0, "the seat's run is marked");
            assertEq((w >> (9 * 8)) & 0xffff, 0, "no quest streak");
            for (uint256 i; i < logs.length; ++i) {
                Vm.Log memory l = logs[i];
                if (l.topics.length == 4 && l.topics[0] == E_COMPLETED) {
                    assertTrue(uint256(l.topics[1]) != id, "no completion for a protocol seat");
                }
            }
        }
    }
}
