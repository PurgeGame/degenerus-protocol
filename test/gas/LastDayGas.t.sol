// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGasBounds as Bounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {MineFlipRequestFixture, RequestGameSeeder} from "./MineFlipRequestGas.t.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {GlamsterdamReprice} from "../helpers/GlamsterdamReprice.sol";
import {VmSafe} from "forge-std/Vm.sol";

contract LastDayGasHost is RequestGameSeeder {
    /// @dev `n` one-box orders of `n` new players are queued; the level on sale needs `need` wei.
    function seedOrders(uint256 n, uint256 need, bool over) external {
        uint24 today = _wallDay();
        level = 13;
        jackpotFlags = 0;
        lastPurchaseDay = false;
        purchaseStartDay = today - 30 - (over ? 1 : 0);
        dailyIdx = today - (over ? 1 : 0);
        dailyComplete = true;
        rngLockedFlag = false;
        lastDailyCompletedAt = uint48(block.timestamp - (over ? 1 days : 0));
        _setLevelPrizePool(13, 5_000 ether);
        _setPrizePools(uint128(5_000 ether + 1 - need), 1_000 ether);
        for (uint256 i; i < n; ++i) {
            (uint32 id,) = _registerWallet(address(uint160(0x10000 + i)), 1 ether);
            _appendBoxEntries(uint256(id) | (uint256(1_000) << LB_UNITS_SHIFT) | LB_DISTRESS, 1, 1 ether, false);
        }
    }

    /// @dev Day DAY is a last day and sDGNRS has the money, or has nothing to spend.
    function seedLastDay(uint256 claimable, uint256 afking) external {
        purchaseStartDay = _afkingResetDay - 30;
        (lastPurchaseDay, jackpotFlags, snapLevel, snapPendingShift) = (false, 0, 0, 0);
        _setTicketRedemptionOpen(false);
        _setLevelPrizePool(13, 50_000 ether);
        uint256 old = balancesPacked[SDGNRS_WALLET_ID];
        balancesPacked[SDGNRS_WALLET_ID] = claimable | (afking << 128);
        claimablePool = uint128(claimablePool + claimable + afking - uint128(old) - (old >> 128));
    }

    function call(address module, bytes calldata data) external returns (bytes memory result) {
        bool ok;
        (ok, result) = module.delegatecall(data);
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
    }

    function ordersLeft() external view returns (uint256) { return _lrRead(LR_BOX_COUNT_SHIFT, LR_COUNT_MASK); }
    function endLevel() external { _lrWrite(LR_GO_LVL_SHIFT, LR_GO_LVL_MASK, _gameOverTicketLevel(level) == level ? 1 : 2); _setRngTerminal(); }
}

/// @notice The last-day steps against their bounds, at Osaka and at Glamsterdam prices: cold accounts and slots,
///         every new slot paid for. Run with --isolate.
contract LastDayGasTest is MineFlipRequestFixture {
    LastDayGasHost private last;

    function _base() private { _base(Scenario.Daily); }

    function _base(Scenario scenario) private {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "requires isolation");
        this.configure(scenario);
        vm.etch(address(game), type(LastDayGasHost).runtimeCode);
        last = LastDayGasHost(payable(address(game)));
        vm.deal(address(game), 200_000 ether);
    }

    /// @dev Osaka and Glamsterdam gas of `data`, the pessimal figure counting every slot it may find empty. Once a
    ///      test: only the first run after a fresh snapshot is cold; the recorded replay is warm.
    function _measure(string memory label, bytes memory data) private returns (uint256 glamsterdam, uint256 pessimal) {
        uint256 snap = vm.snapshotState();
        uint256 osaka = this.timed(data);
        vm.revertToState(snap);
        vm.startStateDiffRecording();
        uint256 replay = this.timed(data);
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        assertGt(osaka, replay + 5_000, "the measured run was cold");
        uint256 count;
        for (uint256 i; i < acc.length; ++i) {
            if (acc[i].account == address(vm)) continue;
            if (acc[i].account == address(this) && acc[i].kind != VmSafe.AccountAccessKind.Resume) continue;
            acc[count++] = acc[i];
        }
        assembly ("memory-safe") { mstore(acc, count) }
        // Never empty: this word counts the queued orders; the subscription's word
        // counts its requests, and the coordinator's total holds every other subscription's balance too.
        address[] memory account = new address[](3);
        bytes32[] memory slot_ = new bytes32[](3);
        (account[0], slot_[0]) = (address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED));
        (account[1], slot_[1]) = (address(coordinator), keccak256(abi.encode(uint256(1), uint256(2))));
        (account[2], slot_[2]) = (address(coordinator), bytes32(uint256(5)));
        for (uint256 i; i < 3; ++i) assertTrue(vm.load(account[i], slot_[i]) != 0, "never empty");
        GlamsterdamReprice.Result memory r = GlamsterdamReprice.repriceKnown(osaka, acc, address(game), account, slot_);
        (glamsterdam, pessimal) = (r.glamsterdamExec + r.stateGas, r.glamsterdamPessimal);
        emit log_named_uint(string.concat(label, ", osaka"), osaka);
        emit log_named_uint(string.concat(label, ", glamsterdam"), glamsterdam);
        emit log_named_uint(string.concat(label, ", glamsterdam pessimal"), pessimal);
    }

    function timed(bytes calldata data) external returns (uint256) {
        require(msg.sender == address(this));
        vm.fee(1 gwei);
        (bool ok, bytes memory result) = address(game).call{gas: 30_000_000}(data);
        VmSafe.Gas memory g = vm.lastCallGas();
        if (!ok) assembly ("memory-safe") { revert(add(result, 32), mload(result)) }
        return uint256(g.gasLimit) - uint256(g.gasRemaining);
    }

    /// @dev `n` orders in one cold call fit `n` units and one tail, the call's own frame included.
    function _tickets(uint256 n) private {
        _base();
        last.seedOrders(n, 2_000 ether, true);
        last.endLevel();
        (, uint256 p) = _measure(string.concat("tickets for ", vm.toString(n)), abi.encodeCall(last.call, (
            ContractAddresses.GAME_ADVANCE_MODULE, abi.encodeWithSignature("runTerminalPhase(uint256)", uint256(20_000_000)))));
        assertEq(last.ordersLeft(), 0);
        assertLe(p, n * Bounds.BOX_TO_TICKETS + Bounds.BOX_TO_TICKETS_TAIL);
    }

    function test_TicketsForOne() public { _tickets(1); }
    function test_TicketsForSeven() public { _tickets(7); }

    /// @notice sDGNRS's last-day order rides the day's request, which then prices no Degenesis cohort and can't end the
    ///         purchase phase. Each request is measured with and without the order.
    function test_LastDayRequest() public { _request(Scenario.Daily, true, "last-day request with the order"); }
    function test_LastDayRequestWithoutMoney() public { _request(Scenario.Daily, false, "last-day request without money"); }

    /// @notice With a paid craps field and a redemption batch to close: the heaviest last-day request.
    function test_HeaviestLastDayRequest() public { _request(Scenario.DailyPaidRedeem, true, "heaviest last-day request with the order"); }
    function test_HeaviestLastDayRequestWithoutMoney() public {
        _request(Scenario.DailyPaidRedeem, false, "heaviest last-day request without money");
    }

    /// @notice The heaviest one on a day that also tops up the Chainlink subscription.
    function test_HeaviestLastDayRequestWithRefill() public {
        _base(Scenario.DailyPaidRedeem);
        // RequestCostCoordinator.balances[1]: no native balance left.
        vm.store(address(coordinator), keccak256(abi.encode(uint256(1), uint256(2))), bytes32(uint256(100) << 192));
        last.seedLastDay(10_000 ether, 10 ether);
        (uint256 g, uint256 p) = _measure("heaviest last-day request with the order and a refill", abi.encodeCall(last.requestOnly, (true)));
        assertEq(last.ordersLeft(), 1, "sDGNRS's order");
        (, uint96 funded,,,) = coordinator.getSubscription(1);
        assertGt(funded, 0, "topped up");
        assertLe(p, Bounds.RNG_DAILY_REQUEST, "the miner's admission, every slot at its worst");
        assertLe(g, Bounds.VRF_DAILY_REFILL_TAIL, "all of it fits what the top-up leaves");
    }

    function _request(Scenario scenario, bool money, string memory label) private {
        _base(scenario);
        if (money) last.seedLastDay(10_000 ether, 10 ether);
        else last.seedLastDay(1, 1 ether);
        (uint256 g, uint256 p) = _measure(label, abi.encodeCall(last.requestOnly, (true)));
        assertEq(last.ordersLeft(), money ? 1 : 0, "sDGNRS's order");
        assertLe(p, Bounds.RNG_DAILY_REQUEST, "the miner's admission, every slot at its worst");
        assertLe(g, Bounds.VRF_DAILY_REFILL_TAIL, "what a refill leaves");
    }
}
