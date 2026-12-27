// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {IDegenerusGameDegeneretteModule} from "../../contracts/interfaces/IDegenerusGameModules.sol";
import {Vm} from "forge-std/Vm.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";

/// @title DegeneretteV73SolvencyFuzz — stateless property fuzz over single-symbol bets.
///
/// @notice Sweeps random heroes and words through manual FLIP bets and automatic WWXRP spins,
///         asserting the protocol-pillar invariants hold for EVERY reachable input — the coverage the
///         analytical EV proof and the single-config 3000-spin parity test sampled only narrowly:
///           SOLVENCY  — score S in {1..9} with at most four house wilds; the pay floor holds
///                       (S<3 → payout 0).
///           RNG       — the WWXRP rig only LIFTS (rigged S in [honestS, honestS+1]), never changes the
///                       house wild count and can NEVER fabricate the S=9 jackpot.
///           LIVENESS  — every resolve succeeds (no revert/brick) for any ticket/hero/seed.
///
/// @dev Run: forge test --match-path test/fuzz/DegeneretteV73SolvencyFuzz.t.sol
contract DegeneretteV73SolvencyFuzz is DeployProtocol {
    uint8 private constant CURRENCY_FLIP = 1;

    address private player;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        player = makeAddr("v73_fuzz_player");
        RecyclingState.seedWriteBuffer(address(game), 1);
    }

    /// forge-config: default.fuzz.runs = 400
    function testFuzz_v73_manualFlipSolvency(uint8 symbol, uint256 word) public {
        word = bound(word, 2, type(uint256).max);
        symbol %= 24;
        uint128 perTicket = 100;
        vm.prank(address(game));
        coin.mintForGame_g152734(player, uint256(perTicket) + 1);
        vm.prank(player);
        game.betDegenerette(0, CURRENCY_FLIP, perTicket, 1, symbol);
        _landSealedDayWord(1, word);
        // Bets resolve only as the engine's Degenerette read consumer (mineFlip).
        vm.recordLogs();
        vm.prank(player);
        game.mineRun(0);
        (uint256 payout, uint8 score, uint8 wilds) = _firstSpin();
        assertLe(wilds, 4, "at most four house wilds");
        assertGe(score, 1, "the hero color always scores");
        assertLe(score, 9, "score must be in {1..9}");
        if (score < 3) assertEq(payout, 0, "pay floor: S<3 must pay 0");
    }

    /// @notice WWXRP keeps its rig through the production automatic-spin resolver.
    /// forge-config: default.fuzz.runs = 400
    function testFuzz_v73_automaticWwxrpRig(uint8 symbol, uint256 word) public {
        symbol %= 24;
        bytes memory facade = address(game).code;
        vm.etch(address(game), ContractAddresses.GAME_DEGENERETTE_MODULE.code);
        vm.recordLogs();
        (bool ok, bytes memory result) = address(game).call(abi.encodeCall(
            IDegenerusGameDegeneretteModule.resolveWwxrpSpinFromBox,
            (uint32(1), 1 ether, uint16(305), word, symbol)
        ));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.etch(address(game), facade);
        assertTrue(ok, "automatic WWXRP resolution must remain live");
        bytes32 spinTopic = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != spinTopic) continue;
            (, uint256 packed, uint256 payout,) = abi.decode(logs[i].data, (uint64,uint256,uint256,uint256));
            uint8 score = uint8(packed >> 64);
            uint32 ticket = uint32(packed);
            uint32 honestReel = Ref.traits(uint256(keccak256(abi.encode(uint256(90), word))));
            (uint8 honestScore, uint8 honestWilds) = Ref.score(ticket, honestReel);
            (, uint8 wilds) = Ref.score(ticket, uint32(packed >> 32));
            assertLe(score, 9, "score outside valid range");
            assertGe(score, honestScore, "rig lowered honest score");
            assertLe(score, honestScore + 1, "rig lifted score by more than one");
            assertEq(wilds, honestWilds, "rig changed the house wild count");
            if (score == 9) assertEq(honestScore, 9, "rig manufactured the jackpot");
            if (score < 3) assertEq(payout, 0, "automatic payout below score floor");
            assertEq(abi.decode(result, (uint256)), payout, "returned payout differs from event");
            found = true;
        }
        assertTrue(found, "automatic WWXRP resolver emitted no spin");
    }

    // ---- helpers ----

    /// @dev The resolved bet's total payout with its first spin's score and house wilds.
    function _firstSpin() internal returns (uint256 total, uint8 score, uint8 wilds) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == DQ.RESOLVED_SIG) {
                bytes memory spins;
                (total,, spins) = abi.decode(logs[i].data, (uint256, uint32, bytes));
                (, score, wilds) = DQ.spinAt(spins, 0);
                return (total, score, wilds);
            }
        }
        revert("no DegeneretteResolved");
    }
}
