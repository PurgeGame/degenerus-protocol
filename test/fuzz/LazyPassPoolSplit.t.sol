// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {TicketQueueStorage as TQ} from "./helpers/TicketQueueStorage.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title LazyPassPoolSplit
/// @notice A lazy pass covers ten levels, so only a small share of its price goes to the level the
///         next pool is filling: 30% at level 0 (the whale pass split), 10% at every later level.
///         The rest goes to the future pool, and the two shares always add up to the price paid.
contract LazyPassPoolSplit is DeployProtocol {
    address private alice = address(0xA11CE);

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        _giveWalletId(alice);
        vm.deal(alice, 100 ether);
    }

    function _setLevel(uint24 lvl) private {
        TQ.retireCompleted(address(game), lvl + 1);
        uint256 s0 = uint256(vm.load(address(game), bytes32(uint256(0))));
        s0 &= ~(uint256(0xFFFFFF) << (GameSlots.LEVEL_OFFSET * 8));
        s0 |= uint256(lvl) << (GameSlots.LEVEL_OFFSET * 8);
        vm.store(address(game), bytes32(uint256(0)), bytes32(s0));
    }

    /// @dev The overpayment goes to alice's AFKing balance, never to the pools.
    function _buy() private returns (uint256 toNext, uint256 toFuture) {
        uint256 next = game.nextPrizePoolView();
        uint256 future = game.futurePrizePoolView();
        vm.prank(alice);
        game.purchaseLazyPass{value: 5 ether}(0, bytes32(0));
        toNext = game.nextPrizePoolView() - next;
        toFuture = game.futurePrizePoolView() - future;
    }

    function _price(uint24 lvl) private pure returns (uint256 total) {
        if (lvl <= 2) return 0.24 ether;
        for (uint24 i = 1; i <= 10; ++i) {
            total += PriceLookupLib.priceForLevel(lvl + i);
        }
    }

    function _assertLaterSplit(uint24 lvl) private {
        _setLevel(lvl);
        (uint256 toNext, uint256 toFuture) = _buy();
        uint256 price = _price(lvl);
        assertEq(toNext, price / 10, "10% to the next pool");
        assertEq(toFuture, price - price / 10, "90% to the future pool");
    }

    function test_levelZeroSplitsThirtySeventy() public {
        (uint256 toNext, uint256 toFuture) = _buy();
        assertEq(toNext, 0.072 ether, "30% of 0.24 ETH to the next pool");
        assertEq(toFuture, 0.168 ether, "70% of 0.24 ETH to the future pool");
    }

    function test_levelOneSplitsTenNinety() public {
        _assertLaterSplit(1);
    }

    function test_levelTwoSplitsTenNinety() public {
        _assertLaterSplit(2);
    }

    function test_levelNineSplitsTenNinety() public {
        _assertLaterSplit(9);
    }

    function test_levelTenSplitsTenNinety() public {
        _assertLaterSplit(10);
    }

    function test_windowHoldingACenturySplitsTenNinety() public {
        _assertLaterSplit(90);
    }

    function test_centurySplitsTenNinety() public {
        _assertLaterSplit(100);
    }
}
