// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DecimatorPurchaseSeeder} from "./DecimatorAdvanceFlow.t.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Forty Decimator burns at x4 and the closing request that moves the level to x5, unanswered.
abstract contract DecimatorCloseRequestFixture is DeployProtocol {
    DegenerusGameLens internal lens;
    uint256 internal constant WORD = 777;
    uint24 private constant DAY = 20;

    function setUp() public virtual {
        _deployProtocol();
        mockVRF.fundSubscription(1, 1000e18);
        vm.warp(uint256(ContractAddresses.DEPLOY_DAY_BOUNDARY + DAY - 1) * 1 days + 82_621);
        lens = new DegenerusGameLens();
        bytes memory code = address(game).code;
        vm.etch(address(game), type(DecimatorPurchaseSeeder).runtimeCode);
        DecimatorPurchaseSeeder(address(game)).seed(true);
        vm.etch(address(game), code);
        _syncCoinflipFixtureDay(DAY - 1);
        _seedCrapsFixtureCursor(DAY - 1);
        vm.deal(address(game), 600 ether);
        vm.prank(address(0xA100));
        crapsBattle.setPreferredBoard(0, 3);
        _beforeBurns();
        for (uint160 i = 1; i <= 40; ++i) {
            address player = address(0xD000 + i);
            vm.prank(address(game));
            coin.mintForGame_g152734(player, 2000);
            vm.prank(player);
            coin.decimatorBurn(0, 2000, 0);
        }
        // The closing request.
        uint256 beforeRequest = mockVRF.lastRequestId();
        for (uint256 calls; mockVRF.lastRequestId() == beforeRequest; ++calls) {
            require(calls < 1000, "harness: public request stalled");
            game.mineRun{gas: 10_000_000}(0);
        }
        require(game.rngLocked(), "harness: the closing request is in flight");
    }

    /// @dev Runs just before the burns.
    function _beforeBurns() internal virtual {}
}

/// @title DecimatorBurnAfterCloseRequest -- the closing request seals the Decimator round.
/// @notice The request that moves the level to x5 closes the burn window and resolves the round on its
///         own word. A burn after that request is refused, a top-up by an entrant is refused, and a
///         smite that adds curse stacks to entrants leaves the stored entries alone, so ranking,
///         winners and claims equal a run without the attempts. The entrants only burned FLIP, so
///         their live activity score is zero before and after the smites (asserted): a score drop
///         is not witnessed here.
contract DecimatorBurnAfterCloseRequest is DecimatorCloseRequestFixture {
    uint8 private constant DEITY_SYMBOL = 11;
    address private deity = address(0xDE17);
    /// @dev The burn's own gate: the closing request has already shut the window.
    bytes4 private constant NOT_DECIMATOR_WINDOW = bytes4(keccak256("NotDecimatorWindow()"));

    function _beforeBurns() internal override {
        vm.deal(deity, 1_000 ether);
        vm.prank(deity);
        game.purchaseDeityPass{value: 500 ether}(0, DEITY_SYMBOL, bytes32(0));
        vm.prank(address(game));
        coin.mintForGame_g152734(deity, 10_000 ether);
    }

    function _round() private view returns (bytes32) {
        return keccak256(abi.encode(lens.decBattleRoundOf(address(game), 5)));
    }

    /// @dev Deliver the word and crank the round to its end; a digest of every Game log from there.
    /// @dev The miner's own work record carries the call's measured execution gas and the reward
    ///      priced from it; storage the earlier smites warmed changes the gas, never a selection.
    bytes32 private constant MINER_WORK = keccak256("MinerWork(address,uint8,uint256,uint256)");

    function _settle() private returns (bytes32 digest, uint256 count) {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), WORD);
        for (uint256 calls; calls < 1000; ++calls) {
            vm.recordLogs();
            game.mineRun{gas: 10_000_000}(0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
                if (logs[i].topics[0] == MINER_WORK) continue;
                digest = keccak256(abi.encode(digest, logs[i].topics, logs[i].data));
                ++count;
            }
            if (lens.decBattleRoundOf(address(game), 5).phase == 3) break;
            require(calls < 999, "harness: the round stalled");
        }
    }

    function test_BurnAfterClosingRequestRevertsAndRoundIsUnchanged() public {
        assertEq(game.currentLvl(), 5, "the request moved the level to x5");
        bytes32 roundAtRequest = _round();
        uint256 snap = vm.snapshotState();

        (bytes32 baseline, uint256 baselineLogs) = _settle();
        assertGt(baselineLogs, 0, "the round settled");
        bytes32 roundA = _round();
        assertEq(lens.decBattleRoundOf(address(game), 5).phase, 3);

        assertTrue(vm.revertToState(snap));
        // A new burner and an existing entrant both try after the request.
        address fresh = address(0xFEED01);
        vm.prank(address(game));
        coin.mintForGame_g152734(fresh, 5000);
        vm.prank(fresh);
        vm.expectRevert(NOT_DECIMATOR_WINDOW);
        coin.decimatorBurn(0, 2000, 0);
        address entrant = address(0xD000 + 3);
        vm.prank(address(game));
        coin.mintForGame_g152734(entrant, 5000);
        vm.prank(entrant);
        vm.expectRevert(NOT_DECIMATOR_WINDOW);
        coin.decimatorBurn(0, 2000, 0);
        assertEq(_round(), roundAtRequest, "the refused burns left the round alone");

        (bytes32 attempted, uint256 attemptedLogs) = _settle();
        assertEq(attemptedLogs, baselineLogs, "the same events settle the round");
        assertEq(attempted, baseline, "ranking, winners and claims match the run without the attempts");
        assertEq(_round(), roundA, "the final round matches");
    }

    function test_SmiteAfterClosingRequestLeavesTheDecimatorEntriesAndResolution() public {
        bytes32 roundAtRequest = _round();
        uint256 snap = vm.snapshotState();
        (bytes32 baseline, uint256 baselineLogs) = _settle();
        assertTrue(vm.revertToState(snap));

        uint256 smitten;
        uint256 scoreBefore;
        uint256 scoreAfter;
        for (uint160 i = 1; i <= 40; ++i) {
            address player = address(0xD000 + i);
            uint8 before = game.curseCountOf(player);
            uint32 victim = game.walletIdOf_g3120(player);
            (uint256 s0,) = game.playerActivityScore(player);
            vm.prank(deity);
            (bool ok, bytes memory err) = address(game).call(abi.encodeCall(game.smite, (DEITY_SYMBOL, victim)));
            if (ok) {
                assertGt(game.curseCountOf(player), before, "a landed smite adds a curse stack");
                ++smitten;
            } else {
                assertEq(bytes4(err), bytes4(keccak256("SmiteCeilingReached()")), "a refused smite is at the ceiling");
            }
            (uint256 s1,) = game.playerActivityScore(player);
            scoreBefore += s0;
            scoreAfter += s1;
        }
        emit log_named_uint("entrants' live activity score before the smites", scoreBefore);
        emit log_named_uint("entrants' live activity score after the smites", scoreAfter);
        assertGt(smitten, 0, "smites added curse stacks to entrants after the request");
        assertEq(scoreBefore, 0, "the entrants carry no live activity score in this fixture");
        assertEq(scoreAfter, 0, "and none after the smites");
        assertEq(_round(), roundAtRequest, "the stored round is unchanged by the smites");
        (bytes32 attempted, uint256 attemptedLogs) = _settle();
        assertEq(attemptedLogs, baselineLogs, "same events");
        assertEq(attempted, baseline, "ranking, winners and claims match the run without the smites");
    }
}
