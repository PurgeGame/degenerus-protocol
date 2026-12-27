// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "../../fuzz/helpers/DeployProtocol.sol";
import {BoxOrderLib} from "../../helpers/BoxOrderLib.sol";
import {GameSlots} from "../../helpers/GameSlots.sol";
import {MintPaymentKind} from "../../../contracts/interfaces/IDegenerusGame.sol";
import {DegenerusGameLens} from "../../../contracts/DegenerusGameLens.sol";

/// @dev Actual purchases, callbacks and keeper calls; no queue/completion/storage seeding.
abstract contract KeeperLifecycleBase is DeployProtocol {
    DegenerusGameLens lens;
    address[4] buyers;
    uint24[4] boughtFoilAt;
    uint256 purchaseGas;
    uint256 callbackGas;
    uint256 keeperGas;
    uint256 maxKeeperGas;
    uint256 purchaseRefund;
    uint256 callbackRefund;
    uint256 keeperRefund;
    uint24[2] lastStamp;
    uint256 retirements;

    function setUp() public {
        _deployProtocol();
        lens = new DegenerusGameLens();
        mockVRF.fundSubscription(1, 1_000e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 4; ++i) {
            buyers[i] = address(uint160(0xCAFE00 + i));
            vm.deal(buyers[i], 10_000 ether);
        }
    }

    /// @dev Refund metadata is diagnostic only. Under FOUNDRY_ISOLATE=true this
    ///      Foundry build already includes intrinsic gas and applies refunds in
    ///      snapshotGasLastCall; never subtract this proxy from the snapshot.
    function _refundLastCall() internal view returns (uint256) {
        Vm.Gas memory meter = vm.lastCallGas();
        if (meter.gasRefunded <= 0) return 0;
        uint256 refund = uint256(uint64(meter.gasRefunded));
        uint256 cap = meter.gasTotalUsed / 5;
        return refund < cap ? refund : cap;
    }

    function _purchaseDay() internal {
        for (uint256 i; i < 4; ++i) {
            (, , , , uint256 price) = game.purchaseInfo_g1027();
            uint24 active = lens.activeTicketLevelOf(address(game));
            bool foil = boughtFoilAt[i] != active;
            uint256 quantity = (20 ether / price) * 400;
            uint256 value = price * quantity / 400 + 1 ether + (foil ? price * 10 : 0);
            vm.prank(buyers[i]);
            game.purchaseOrderFor{value: value}(0, quantity, BoxOrderLib.boCustomFloor(1 ether), bytes32(0), MintPaymentKind.DirectEth, foil);
            purchaseRefund += _refundLastCall();
            purchaseGas += vm.snapshotGasLastCall("lifecycle-purchase");
            if (foil) boughtFoilAt[i] = active;
            vm.prank(buyers[i]);
            game.betDegenerette{value: 0.01 ether}(0, 0, 0.01 ether, 1, 0);
            purchaseRefund += _refundLastCall();
            purchaseGas += vm.snapshotGasLastCall("lifecycle-bet");
        }
    }

    function _fulfillPending(uint256 daySeed) internal {
        uint256 request = mockVRF.lastRequestId();
        if (request != 0) {
            (, , bool fulfilled) = mockVRF.pendingRequests(request);
            if (!fulfilled) {
                mockVRF.fulfillRandomWords(request, uint256(keccak256(abi.encode(daySeed, request))) | 1);
                callbackRefund += _refundLastCall();
                callbackGas += vm.snapshotGasLastCall("lifecycle-callback");
            }
        }
    }

    /// @dev Count each parity buffer whose level stamp advanced past a previous one.
    function _trackRetirements() internal {
        uint48 stamps = uint48(uint256(game.extsload_g2807007(bytes32(GameSlots.TICKET_BUFFER_LEVELS))) >> 80);
        for (uint256 slot; slot < 2; ++slot) {
            uint24 stamp = uint24(stamps >> (slot * 24));
            if (lastStamp[slot] != 0 && stamp > lastStamp[slot]) ++retirements;
            lastStamp[slot] = stamp;
        }
    }

    function _logGasTotals() internal {
        emit log_named_uint("purchase plus bet gas", purchaseGas);
        emit log_named_uint("purchase/bet capped call refunds", purchaseRefund);
        emit log_named_uint("callback gas", callbackGas);
        emit log_named_uint("callback capped call refunds", callbackRefund);
        emit log_named_uint("keeper gas", keeperGas);
        emit log_named_uint("keeper capped call refunds", keeperRefund);
        emit log_named_uint("max individual keeper gas", maxKeeperGas);
    }
}
