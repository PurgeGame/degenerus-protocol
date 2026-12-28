// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {RecyclingState} from "../helpers/RecyclingState.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Everyone on a symbol shares a spin until it scores 7 or more. From there each bet draws
///         its own card against the same house reel, out of exactly the cards that score 7 or more.
contract DegeneretteOwnTopCardsTest is DeployProtocol {
    uint8 private constant SYMBOL = 11;

    function setUp() public {
        _deployProtocol();
        vm.deal(address(game), 10_000 ether);
        RecyclingState.seedWriteBuffer(address(game), 1);
        vm.store(address(game), bytes32(GameSlots.PRIZE_POOLS_PACKED), bytes32(uint256(10_000 ether) << 128));
    }

    // ---------------------------------------------------------------------
    // Whole bets
    // ---------------------------------------------------------------------

    function _placeAll(uint256 count, uint8 spins) private {
        for (uint256 i; i < count; ++i) {
            address who = vm.addr(uint256(keccak256(abi.encode("bettor", i))));
            vm.deal(who, 1 ether);
            _giveWalletId(who);
            vm.prank(who);
            game.betDegenerette{value: uint256(0.005 ether) * spins}(0, 0, 0.005 ether, spins, SYMBOL);
        }
    }

    function _settle(uint256 word) private returns (Vm.Log[] memory logs) {
        RecyclingState.seedWord(address(game), 1, bytes32(word));
        RecyclingState.seedDailyWord(address(game), game.currentDayView_g542950(), word);
        vm.recordLogs();
        for (uint256 i; i < 20 && game.degeneretteBetInfo(1, DQ.lastBetId(vm, address(game), 1)) != 0; ++i) {
            game.mineRun{gas: 15_000_000}(0);
        }
        logs = vm.getRecordedLogs();
    }

    /// @dev Thirty people on one symbol. The first spin scores 7 or more for all of them, on their own cards;
    ///      the other spins stay the same for everyone.
    function testSharedTopSpinGivesEachBetItsOwnCard() public {
        uint256 count = 30;
        uint8 spins = 3;
        _placeAll(count, spins);
        uint256 word = Ref.wordScoring("own_top_cards", SYMBOL, 7);
        Vm.Log[] memory logs = _settle(word);
        uint256 seen;
        uint256 different;
        uint32 firstCard;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != DQ.RESOLVED_SIG) continue;
            uint64 betId = uint64(uint256(logs[i].topics[3]));
            (,, bytes memory packed) = abi.decode(logs[i].data, (uint256, uint32, bytes));
            for (uint8 spin; spin < spins; ++spin) {
                (uint32 card, uint8 score, uint8 wilds) = DQ.spinAt(packed, spin);
                uint32 house = Ref.house(word, spin);
                (uint8 s, uint8 w) = Ref.score(card, house);
                assertEq(score, s, "the event's score is the card's");
                assertEq(wilds, w, "and so are its wilds");
                assertEq(card, Ref.card(word, betId, SYMBOL, spin), "independent reference");
                if (spin == 0) {
                    assertGe(score, 7, "nobody drops below 7");
                    if (seen == 0) firstCard = card;
                    else if (card != firstCard) ++different;
                } else {
                    (uint8 shared,) = Ref.score(Ref.player(word, SYMBOL, spin), house);
                    assertLt(shared, 7, "fixture: only the first spin is a top one");
                    assertEq(card, Ref.player(word, SYMBOL, spin), "ordinary spins stay shared");
                }
            }
            ++seen;
        }
        assertEq(seen, count, "every bet resolved");
        assertGt(different, count / 2, "the cards are each bet's own");
    }
}
