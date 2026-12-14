// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {GoldenTicketFoilClaimFreezeTest} from "./GoldenTicketCommitmentFreeze.t.sol";
import {BingoStakeProbe} from "./FlipCreditDuringDailyLock.t.sol";
import {DegenerusTraitUtils} from "../../contracts/DegenerusTraitUtils.sol";

/// @title FoilGoldClaimDuringDailyLock -- a golden-ticket claim under the daily lock.
/// @notice A cohort pack with three or more golds is generated on one day's word. With the next day's
///         request out and its word not applied, the gold claim credits its FLIP to the stake ring
///         of the day after the requested one: the requested day's stake, its coinflip result, the
///         claim preview and the day's Game logs equal the twin without the claim. Every pack the
///         word gives three golds at the smallest foil multiplier claims; every other pack's claim
///         lands or is refused with `NoGoldenTicket`.
contract FoilGoldClaimDuringDailyLock is GoldenTicketFoilClaimFreezeTest {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");

    function _lane(uint24 day, uint32 id) internal returns (uint256 v) {
        bytes memory code = address(coinflip).code;
        vm.etch(address(coinflip), type(BingoStakeProbe).runtimeCode);
        v = BingoStakeProbe(address(coinflip)).lane(day, id);
        vm.etch(address(coinflip), code);
    }

    function _lanes(uint24 day) internal returns (uint256 total) {
        for (uint256 i; i < COHORT; ++i) total += _lane(day, packId[i]);
    }

    function _finishNextDay() internal returns (bytes32 digest, uint256 count) {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), uint256(keccak256("gold-lock-next")));
        for (uint256 i; i < 600; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete) break;
            vm.recordLogs();
            _step();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].emitter != address(game) || logs[j].topics.length == 0) continue;
                if (logs[j].topics[0] == MINER_WORK_SIG) continue;
                digest = keccak256(abi.encode(digest, logs[j].topics, logs[j].data));
                ++count;
            }
        }
        (bool done,,) = game.dailySessionState();
        assertTrue(done && !game.rngLocked(), "the next day's chain completed");
    }

    /// @dev Every cohort pack's gold claim, in its own frame: a pack with three golds at the smallest multiplier lands,
    ///      any other lands or is refused with `NoGoldenTicket`.
    function claimUnderLock(uint256 word) external returns (uint256 claimed) {
        require(msg.sender == address(this));
        uint256[7] memory cut = DegenerusTraitUtils.foilCuts(20_000);
        for (uint256 i; i < COHORT; ++i) {
            (uint256 golds,) = _packGold(word, packId[i], cut);
            vm.prank(cohort[i]);
            (bool ok, bytes memory err) =
                address(game).call(abi.encodeCall(game.claimGoldenTicket, (packId[i], packLevel)));
            if (ok) ++claimed;
            else assertEq(bytes4(err), bytes4(keccak256("NoGoldenTicket()")), "a refused claim is NoGoldenTicket");
            if (golds >= 3) assertTrue(ok, "a pack with three golds claims under the daily lock");
        }
    }

    function test_GoldTicketClaimDuringDailyLockLandsOnNextDay() public {
        // The cohort's packs are generated on a word that gives some pack three golds.
        uint256 word = _goldWord(0);
        _deliver(word);
        (, uint256 generated) = _finishDay(false, 0);
        assertEq(generated, COHORT, "every cohort pack generated");
        // The next daily request is out and unanswered.
        _warpNextDay();
        _mineToRequest();
        assertTrue(game.rngLocked(), "the daily lock is held");
        uint24 day = coinflip.requestedDailyIdx();
        uint256 atRequest = _lanes(day);
        uint256 nextBefore = _lanes(day + 1);
        uint256 snap = vm.snapshotState();

        (bytes32 quiet, uint256 quietLogs) = _finishNextDay();
        (uint16 rewardA, bool winA) = coinflip.getCoinflipDayResult(day);
        uint256 previewA;
        for (uint256 i; i < COHORT; ++i) previewA += coinflip.previewClaimCoinflips(cohort[i]);

        assertTrue(vm.revertToState(snap));
        assertGt(this.claimUnderLock(word), 0, "a gold claim landed under the daily lock");
        assertEq(_lanes(day), atRequest, "the requested day's stakes did not move");
        assertGt(_lanes(day + 1), nextBefore, "the gold credit sits on the next day");
        (bytes32 acted, uint256 actedLogs) = _finishNextDay();
        assertEq(_lanes(day), atRequest, "the requested day's stakes still did not move");
        (uint16 rewardB, bool winB) = coinflip.getCoinflipDayResult(day);
        assertEq(rewardB, rewardA, "same coinflip reward");
        assertEq(winB, winA, "same coinflip result");
        uint256 previewB;
        for (uint256 i; i < COHORT; ++i) previewB += coinflip.previewClaimCoinflips(cohort[i]);
        assertEq(previewB, previewA, "same claim of the requested day");
        assertEq(actedLogs, quietLogs, "same number of Game logs");
        assertEq(acted, quiet, "the day's logs are the twin's");
    }
}
