// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {Vm} from "forge-std/Vm.sol";

import {BafDriveBase} from "./VaultBafSettlement.t.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlotKeys} from "../helpers/GameSlots.sol";
import {GamePoolSlots} from "../helpers/GamePoolSlots.sol";

/// @title BafDrawArming — the game arms exactly one draw day per BAF bracket.
///
/// @notice Drives the real advance path (turbo-chained levels from genesis, the same
///         rig as TurboBafTicketFloor) to the level-10 evening latch and pins:
///         - No arm exists before the x0 latch: levels 1-9 latch lastPurchaseDay
///           without arming (their purchase levels are not x0).
///         - The x0 latch arms day+1 — the flip day the sealed window's deposits
///           stake and the day the transition word resolves.
///         - A 100-FLIP deposit inside the sealed window enters the draw, survives
///           the turbo collapse, and is the winner the transition word selects.
///         - The x0 evening latch keeps a real last-purchase window even under a
///           one-day turbo collapse (flag 2), so the armed day is depositable.
///         - The level-10 BAF and the armed day's coinflip are one coin, reverse
///           flips included: the BAF pays when that flip wins and skips when it loses.
contract BafDrawArming is BafDriveBase {
    address private minnow = address(0x314A);

    uint256 private simTime;

    /// @dev When set, answers every request instead of the winning default.
    uint256 private forcedWord;

    function setUp() public {
        _deployProtocol();
        simTime = block.timestamp + 1 days + 1;
        vm.warp(simTime);
        vm.deal(address(game), 10_000 ether);
        vm.deal(buyer, 500_000 ether);
        mockVRF.fundSubscription(1, 1_000 ether);
        deal(address(coin), buyer, 5_000_000 ether, true);
        deal(address(coin), minnow, 1_000 ether, true);
    }

    function testLevelTenLatchArmsTheDrawAndTheMinnowCanWin() public {
        vm.pauseGasMetering();
        _driveToLevelTenLatchDay();

        // The latch armed tomorrow's flip day; nothing was armed before it
        // (asserted every pre-latch day inside the driver).
        uint24 today = game.currentDayView_g542950();
        (uint24 armedDay, uint96 totalBefore, uint32 countBefore) = coinflip.bafDrawInfo();
        assertEq(armedDay, today + 1, "the x0 latch arms day + 1");
        assertEq(totalBefore, 0, "the armed day's book opens empty");
        assertEq(countBefore, 0, "no entries precede the sealed window");

        // A minimum-size deposit inside the sealed last-purchase window enters.
        vm.prank(minnow);
        coinflip.playCoinflip(0, 100);

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 1, "the sealed-window deposit entered the draw");
        assertEq(total, 100, "weight is the raw 100-FLIP principal");

        // Run the turbo collapse out: the transition resolves the level-10 BAF.
        _runFullDay();
        assertGe(GameSlotKeys.jackpotFlags(address(game)), 2, "harness: level 10 must have collapsed under turbo");
        assertEq(_bafEpoch(10), 1, "harness: the level-10 BAF must have resolved, not skipped");

        // The deciding word selects the minnow — the book's only interval.
        uint256 word = game.rngWordForDay(armedDay);
        assertTrue(word != 0, "harness: the transition word must be recorded");
        assertEq(
            coinflip.bafDrawWinner(word),
            game.walletIdOf_g3120(minnow),
            "the sole sealed-window entrant wins the draw"
        );
    }

    /// @notice Either parity of the word, with none to three reverse flips bought before its
    ///         request: the BAF pays exactly when the armed day's coinflip wins.
    function testLevelTenBafFollowsTheArmedDaysCoin() public {
        vm.pauseGasMetering();
        _driveToLevelTenLatchDay();
        (uint24 armedDay, , ) = coinflip.bafDrawInfo();
        uint256 latched = vm.snapshotState();

        uint256 paid;
        for (uint256 c; c < 8; ++c) {
            uint256 flips = c >> 1;
            uint256 word = (uint256(keccak256(abi.encode("one coin", c))) & ~uint256(1)) | (c & 1);
            forcedWord = word;
            for (uint256 i; i < flips; ++i) {
                (, uint256 cost) = game.rngNudgeQuote();
                vm.prank(buyer);
                game.reverseFlip(cost);
            }

            vm.recordLogs();
            _runFullDay();
            assertEq(game.rngWordForDay(armedDay), word, "the armed day records the raw word");

            bool wins = (word + flips) & 1 == 1;
            (, bool coinWon) = coinflip.getCoinflipDayResult(armedDay);
            assertEq(coinWon, wins, "every reverse flip turns the coin once");
            assertEq(_bafEpoch(10), wins ? 1 : 0, "the BAF pays exactly when the coin wins");
            assertEq(_skips(vm.getRecordedLogs(), armedDay), wins ? 0 : 1, "and skips exactly when it loses");
            if (wins) ++paid;
            assertTrue(vm.revertToState(latched), "back to the sealed window");
        }
        assertEq(paid, 4, "half of the cases pay");
    }

    /// @dev Level-10 BafSkipped records in `logs`, each stamped with the armed day.
    function _skips(Vm.Log[] memory logs, uint24 armedDay) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(jackpots)) continue;
            if (logs[i].topics[0] != keccak256("BafSkipped(uint24,uint24)")) continue;
            assertEq(uint256(logs[i].topics[1]), 10, "the level-10 bracket");
            assertEq(abi.decode(logs[i].data, (uint24)), armedDay, "skipped on the armed day");
            ++n;
        }
    }

    // ---------------------------------------------------------------------
    // Driver (shared shape with TurboBafTicketFloor)
    // ---------------------------------------------------------------------

    /// @dev Turbo-chain levels 1-9, stopping ON the day the level-10 evening latch
    ///      fires (lastPurchaseDay with the tier-2 flag; purchaseInfo_g1027's lvl reads 9).
    ///      Every pre-latch day asserts the draw is still un-armed: the levels
    ///      1-9 latches must never arm it.
    function _driveToLevelTenLatchDay() internal {
        _settleToday();
        for (uint256 i = 0; i < 120; i++) {
            require(!game.gameOver(), "harness: gameOver before the level-10 latch");
            (uint24 lvl, , bool lastPurchaseDay_, , ) = game.purchaseInfo_g1027();
            if (lastPurchaseDay_ && lvl == 9) {
                require(GameSlotKeys.jackpotFlags(address(game)) == 1, "harness: the x0 latch must be tier 2");
                return;
            }
            (uint24 armedDay, , ) = coinflip.bafDrawInfo();
            assertEq(armedDay, 0, "no non-x0 latch may arm the draw");
            if (!game.jackpotPhase()) {
                _raiseNextPool(GamePoolSlots.latchTarget(address(game), GameSlotKeys.level(address(game))) + 25 ether);
                _buy4000Entries(buyer);
                _tryCoinflipDeposit();
            }
            _runFullDay();
        }
        revert("harness: never reached the level-10 latch day");
    }

    function _fulfillPending() internal override {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return;
        (, , bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return;
        // An odd word wins the daily flip, and with it the level-10 BAF.
        uint256 word = forcedWord != 0 ? forcedWord : uint256(keccak256(abi.encode(simTime, reqId))) | 1;
        try mockVRF.fulfillRandomWords(reqId, word) {} catch {}
    }

    /// @dev Cross the day boundary and run the whole advance chain to the day seal.
    function _runFullDay() internal {
        simTime += 1 days + 1;
        vm.warp(simTime);
        _settleToday();
    }
}
