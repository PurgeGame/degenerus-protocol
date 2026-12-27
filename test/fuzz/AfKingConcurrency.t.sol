// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {Vm} from "forge-std/Vm.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title AfKingConcurrency -- the game-resident subscriber-set mutation correctness: the per-sub buy
///        runs INSIDE `mineFlip()`'s required-path subscriber pass, strictly pre-RNG, and the pass is the
///        single per-day buy driver.
///
/// @notice The set-mutation floor:
///   - Exactly-once / no double-buy: a full pass over a new day buys every funded member EXACTLY ONCE.
///   - Daily reset: the first advance into a new day flips `subsFullyProcessed=false` + `_subCursor=0`
///     so the new day buys for every member once.
///   - Cancel removes at once: `subscribe(_, 0)` settles both sides and swap-removes the member from
///     the set, so a signup after it is a plain new entry with no duplicate membership. The set only
///     changes outside the lock window, so no active member is ever skipped by a cancel.
///   - Expiry swap-pop no-miss: an unfunded member removed during the pass is replaced by its section's
///     tail, which is processed at the same cursor in the same pass.
contract AfKingConcurrency is DeployProtocol {
    uint256 private constant SUBCURSOR_SLOT = GameSlots.SUB_CURSOR; // _subCursor uint16 at offset 0 (the pass cursor)

    /// @dev SubscriptionExpired(uint32 indexed player, uint8 reason): 1 = unfunded, 2 = seized.
    bytes32 private constant SUB_EXPIRED_SIG = keccak256("SubscriptionExpired(uint32,uint8)");

    /// @dev Snapshot of SubscriptionExpired(player, reason) emissions, drained by `_drainLogs()`.
    address[] private _expiredPlayers;
    uint8[] private _expiredReasons;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        _finishSubscriptionWindow();
    }


    /// @notice Daily reset gate: a pass drives `_subCursor` to the set end and sets `subsFullyProcessed = true`
    ///         (afking done for THIS day). A new day reopens the pass by itself, and it buys for each member
    ///         exactly once again.
    function testStageResetGateReopensProcessingPerDay() public {
        uint256 N = 4;
        address[] memory subs = _setupHealthyBuyingSubs(N, "daily_");
        uint256 price = game.mintPrice();

        _snapshotFunding(subs);
        _runStageNewDay();
        for (uint256 i; i < N; i++) {
            assertEq(_boughtFor(subs[i]), price, "day-1: each sub bought exactly once");
        }
        assertTrue(_subsFullyProcessed(), "post-pass: subsFullyProcessed == true (gate closed for the day)");
        assertEq(_subCursorVal(), uint16(1 << 15), "all-box pass ended at the empty ticket section");

        // A real new day re-opens the gate by itself: each member buys exactly once again.
        _snapshotFunding(subs);
        _runStageNewDay();
        for (uint256 i; i < N; i++) {
            assertEq(_boughtFor(subs[i]), price, "day-2: each sub bought exactly once again");
        }
    }

    /// @notice Cancel removes the member at once (no tombstone); a later signup is a plain new entry that
    ///         never double-adds, and the new run buys on the next pass like any other.
    function testCancelRemovesAtOnceAndResubscribeNeverDoubleAdds() public {
        address[] memory subs = _setupHealthyBuyingSubs(1, "react_");
        address sub = subs[0];

        uint256 lenBefore = _subscriberCount();
        assertGt(_subscriberIndexOf(sub), 0);

        vm.prank(sub);
        game.subscribe(0, false, 0, 0); // cancel
        assertEq(_subscriberIndexOf(sub), 0, "cancel removed the member at once");
        assertEq(_subscriberCount(), lenBefore - 1, "no tombstone stays in the set");

        uint256 seat = _grantSeat(sub);
        vm.prank(sub);
        game.subscribe(0, false, 3, seat);
        assertGt(_subscriberIndexOf(sub), 0, "re-subscribe re-added the member");
        assertEq(_subscriberCount(), lenBefore, "re-subscribe adds exactly one entry");
        assertEq(_dailyQtyOf(sub), 3, "re-subscribe restored the quantity");

        _snapshotFunding(subs);
        vm.recordLogs();
        _runStageNewDay();
        _drainLogs();
        assertEq(_countExpiredFor(sub, 1), 0, "the new run is not expired");
        assertEq(_boughtFor(sub), 3 * game.mintPrice(), "the new run buys once at its quantity");
    }

    /// @notice Cancelling a member ahead of the others moves the section tail into its place; every
    ///         remaining member is still bought exactly once on the next pass.
    function testCancelSwapPopSkipsNoActiveMember() public {
        address[] memory subs = _setupHealthyBuyingSubs(4, "swap_");
        vm.prank(subs[0]);
        game.subscribe(0, false, 0, 0);
        _snapshotFunding(subs);
        _runStageNewDay();
        uint256 price = game.mintPrice();
        assertEq(_boughtFor(subs[0]), 0, "the cancelled member is gone");
        for (uint256 i = 1; i < 4; i++) assertEq(_boughtFor(subs[i]), price, "each remaining member bought once");
    }

    /// @notice An unfunded member expiring mid-pass is replaced by its section's tail, which is processed
    ///         at the same cursor in the same pass: no funded member is skipped.
    function testExpiryMoverIsStillProcessedThisPass() public {
        address[] memory subs = _setupHealthyBuyingSubs(4, "mover_");
        vm.prank(subs[0]);
        game.withdrawAfkingFunding(0, 1 ether);
        _snapshotFunding(subs);
        vm.recordLogs();
        _runStageNewDay();
        _drainLogs();
        uint256 price = game.mintPrice();
        assertEq(_countExpiredFor(subs[0], 1), 1, "the unfunded member expired");
        assertEq(_subscriberIndexOf(subs[0]), 0);
        for (uint256 i = 1; i < 4; i++) assertEq(_boughtFor(subs[i]), price, "each funded member bought once");
    }

    /// @notice A cancelled sub's prepaid afking ETH stays withdrawable.
    function testCancelledSubFundingWithdrawable() public {
        address[] memory subs = _setupHealthyBuyingSubs(1, "strandfund_");
        address sub = subs[0];

        _fundAfkingFor(sub, 3 ether);
        uint256 fundedBefore = game.afkingFundingOf(sub);
        assertGt(fundedBefore, 0, "sub has prepaid afking ETH");

        vm.prank(sub);
        game.subscribe(0, false, 0, 0); // cancel
        assertEq(_subscriberIndexOf(sub), 0, "cancel removed the member");
        assertEq(game.afkingFundingOf(sub), fundedBefore, "cancel did not confiscate the afking ETH");

        uint256 balBefore = sub.balance;
        vm.prank(sub);
        game.withdrawAfkingFunding(0, fundedBefore);
        assertEq(game.afkingFundingOf(sub), 0, "afking ETH drained on withdraw");
        assertEq(sub.balance - balBefore, fundedBefore, "prepaid afking ETH returned to the cancelled sub");
    }


    // =========================================================================
    // Internal helpers
    // =========================================================================

    /// @dev Drive the subscriber pass for a NEW day: warp a day forward and crank the whole day, so
    ///      the pass buys for the funded set and every box opens before the next day.
    function _runStageNewDay() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _finishSubscriptionWindow();
    }

    /// @dev Seat, fund and subscribe `n` fresh players as lootbox-mode members of quantity 1, each
    ///      paying from its own prepaid bucket.
    function _setupHealthyBuyingSubs(uint256 n, string memory prefix) internal returns (address[] memory subs) {
        subs = new address[](n);
        for (uint256 i; i < n; i++) {
            address who = makeAddr(string(abi.encodePacked(prefix, vm.toString(i))));
            subs[i] = who;
            uint256 seat = _grantSeat(who); // the AFKing Subscription Token is the subscribe credential (sub <=> coin)
            _fundAfkingFor(who, 1 ether);
            vm.prank(who);
            game.subscribe(0, false, 1, seat); // self, lootbox mode, qty 1
        }
    }

    /// @dev `subsFullyProcessed` (slot 0, offset 28, bool) — the per-day afking-done gate.
    function _subsFullyProcessed() internal view returns (bool) {
        uint256 p0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        return uint8(p0 >> (28 * 8)) != 0;
    }

    /// @dev `_subCursor` (uint16 at offset 0) — the STAGE walk cursor.
    function _subCursorVal() internal view returns (uint16) {
        return uint16(uint256(vm.load(address(game), bytes32(uint256(SUBCURSOR_SLOT)))));
    }

    // ---- Buy oracle: the prepaid funding delta across a pass ----

    mapping(address => uint256) private _fundingBefore;

    function _snapshotFunding(address[] memory tracked) internal {
        for (uint256 i; i < tracked.length; i++) _fundingBefore[tracked[i]] = game.afkingFundingOf(tracked[i]);
    }

    /// @dev Wei debited from `who`'s prepaid bucket since the snapshot.
    function _boughtFor(address who) internal view returns (uint256) {
        return _fundingBefore[who] - game.afkingFundingOf(who);
    }

    // ---- Event drain (emitter == address(game) — the game-resident module emits via delegatecall) ----

    function _drainLogs() internal {
        delete _expiredPlayers;
        delete _expiredReasons;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == SUB_EXPIRED_SIG && logs[i].topics.length >= 2) {
                _expiredPlayers.push(_fixturePayee(uint32(uint256(logs[i].topics[1]))));
                _expiredReasons.push(uint8(uint256(bytes32(logs[i].data))));
            }
        }
    }

    function _countExpiredFor(address who, uint8 reason) internal view returns (uint256 count) {
        for (uint256 i; i < _expiredPlayers.length; i++) {
            if (_expiredPlayers[i] == who && _expiredReasons[i] == reason) count++;
        }
    }
}
