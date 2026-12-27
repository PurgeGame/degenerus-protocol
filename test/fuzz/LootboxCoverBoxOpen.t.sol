// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LootboxDriveFixture} from "./helpers/LootboxDriveFixture.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

/// @dev The production EV multiplier at a frozen activity score.
contract CoverBoxEvProbe is DegenerusGameStorage {
    function evBps(uint256 score) external pure returns (uint256) {
        return _lootboxEvMultiplierFromScore(score);
    }
}

/// @title LootboxCoverBoxOpen -- a pass purchase's boxes open one per pass at their value
/// @notice A whale pass appends its own entry through `recordCoverBox`: one custom box worth
///         10% of a pass per pass bought; the entry's open resolves that many equal boxes, each
///         on the same EV scaling a bought custom box of the same size gets, plus whatever boost
///         the buyer earned. A missing pass box roll fails this test.
///         A fresh wallet's 0.24 ETH custom box opened in the same buffer is the yardstick; the
///         word is searched until no box draws a spin, so a missing box can never hide behind
///         a spin.
contract LootboxCoverBoxOpen is LootboxDriveFixture {
    /// @dev What each box of an unboosted queued entry opens at: its recorded size scaled by the
    ///      EV multiplier at its frozen score. These orders are far below the per-level EV
    ///      allowance, so a bonus multiplier applies to the whole box.
    function _openValue(CoverBoxEvProbe probe, uint48 buffer, uint256 position) internal view returns (uint256) {
        uint256 entry = RecyclingState.boxEntry(address(game), buffer, position);
        assertEq(BoxOrderLib.boBoostBps(entry), 0, "a fresh wallet has no boost");
        return BoxOrderLib.boSizeWei(entry) * probe.evBps(BoxOrderLib.boScore(entry)) / 10_000;
    }

    /// @dev Count the opens for `who` under entry tag `tag`, with the smallest and largest amount opened.
    function _openedOf(Vm.Log[] memory logs, address who, uint48 tag)
        internal
        view
        returns (uint256 n, uint256 lo, uint256 hi)
    {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != OPENED) continue;
            if (uint32(uint256(logs[i].topics[1])) != game.walletIdOf_g3120(who)) continue;
            if (uint48(uint256(logs[i].topics[2])) != tag) continue;
            (uint256 a,,,,) = abi.decode(logs[i].data, (uint256, uint24, uint32, uint256, bool));
            if (n == 0 || a < lo) lo = a;
            if (a > hi) hi = a;
            n++;
        }
    }

    function test_whalePassCoverBoxesOpenOnePerPassAtTheirValue() public {
        _driveDailyCycleOnce();
        assertFalse(game.rngLocked(), "stage: mid-day path reachable");
        uint48 N = _idx();

        // Five whale passes cover 1.2 ETH as five 0.24 ETH boxes; the yardstick is a fresh
        // wallet's 0.24 ETH custom box. Together they clear the mid-day request threshold.
        address whale = makeAddr("whaleBuyer");
        address plain = makeAddr("plainBuyer");
        vm.deal(whale, 20 ether);
        vm.deal(plain, 10 ether);
        uint256 whalePos = RecyclingState.boxCount(address(game), N);
        vm.prank(whale);
        game.purchaseWhalePass{value: 12 ether}(0, 5, bytes32(0));
        uint256 plainPos = RecyclingState.boxCount(address(game), N);
        assertEq(plainPos, whalePos + 1, "the pass purchase is one entry");
        vm.prank(plain);
        game.purchaseOrderFor{value: 0.24 ether + 1 ether}(0, 400, BoxOrderLib.boCustom(0.24 ether), bytes32(0), MintPaymentKind.DirectEth, false);
        CoverBoxEvProbe probe = new CoverBoxEvProbe();
        uint256 coverWant = _openValue(probe, N, whalePos);
        uint256 plainWant = _openValue(probe, N, plainPos);
        uint256 reqId = _mineMiddayRequestAs(actor);

        // A box that draws a spin reports through the spin contracts, so search the word for a
        // draw where both boxes open plainly; the word never changes what a box is WORTH.
        uint256 coverLo;
        uint256 coverHi;
        uint256 plainAmt;
        bool found;
        for (uint256 w = 1; w <= 64 && !found; w++) {
            uint256 snap = vm.snapshotState();
            mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode("cover_word", w))) | 1);
            // The engine publishes the word and opens the read cohort's entries as read consumers.
            vm.recordLogs();
            vm.prank(actor);
            game.mineRun(0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertGt(_word(N), 0, "the word landed for the entries' buffer");
            assertTrue(game.boxIndexComplete(N), "the walk opened the entries");
            (uint256 nCover, uint256 cLo, uint256 cHi) = _openedOf(logs, whale, _tag(N, whalePos));
            (uint256 nPlain, uint256 q,) = _openedOf(logs, plain, _tag(N, plainPos));
            assertLe(nCover, 5, "one box per pass, never more");
            assertLe(nPlain, 1, "one custom box was bought");
            if (nCover == 5 && nPlain == 1) {
                (coverLo, coverHi, plainAmt, found) = (cLo, cHi, q, true);
            } else {
                vm.revertToState(snap);
            }
        }
        assertTrue(found, "some word opens all six boxes plainly: the pass IS five boxes");
        assertEq(coverLo, coverWant, "every pass box opens at its recorded value on the buyer's EV scaling");
        assertEq(coverHi, coverWant, "no pass box opens above it");
        assertEq(plainAmt, plainWant, "the bought box opens on the same scaling");
        assertGe(coverLo, plainAmt, "a 0.24 ETH pass box is worth at least a bought 0.24 ETH box");
    }
}
