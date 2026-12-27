// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DegenerusGameDailyModule} from "../../contracts/modules/DegenerusGameDailyModule.sol";

import {DegenerusGameTicketModule} from "../../contracts/modules/DegenerusGameTicketModule.sol";
import {JackpotBucketLib} from "../../contracts/libraries/JackpotBucketLib.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusGamePassModule} from "../../contracts/modules/DegenerusGamePassModule.sol";
import {DegenerusGameWhaleModule} from "../../contracts/modules/DegenerusGameWhaleModule.sol";
import {GoldenTicketHarness, CoinflipRecorder, WwxrpRecorder, ReturnZeroSink} from "./GoldenTicketArmResolve.t.sol";

/// @title DailyEthBucketTable -- the daily ETH leg's winner targets and 0.1 ETH awards
/// @notice The purchase-phase daily jackpot sizes four trait buckets from the 32 / 16 / 4 / 1
///         targets, doubled at each fourfold step of the ETH budget from 40 ETH and rotated so
///         the entropy-picked solo quadrant is the ONE-winner bucket. Every other bucket pays
///         whole 0.1 ETH units per winner and the solo takes its share plus every rounding
///         leftover. This reads the table, the rotation and the units back off `JackpotEthWin`.
contract DailyEthBucketTable is Test {
    GoldenTicketHarness internal h;

    uint24 internal constant LVL = 4; // price(4) = 0.01, price(5) = 0.02: the granule's level is observable
    uint128 internal constant FUT_POOL = 40_123 ether;
    uint256 internal constant SEATS = 80;

    bytes32 internal constant ETH_WIN = keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
    bytes32 internal constant TICKET_WIN = keccak256("JackpotTicketWin(uint32,uint24,uint16,uint32,uint24,uint256,bool)");

    function setUp() public {
        vm.setNonce(address(this), vm.getNonce(address(this)) + 1024);
        vm.etch(ContractAddresses.GAME_JACKPOT_DRAW_MODULE, address(new DegenerusGameDailyModule()).code);
        h = new GoldenTicketHarness();
        vm.etch(ContractAddresses.COINFLIP, address(new CoinflipRecorder()).code);
        vm.etch(ContractAddresses.WWXRP, address(new WwxrpRecorder()).code);
        ReturnZeroSink sink = new ReturnZeroSink();
        vm.etch(ContractAddresses.STETH_TOKEN, address(sink).code);
        vm.etch(ContractAddresses.JACKPOTS, address(sink).code);
        vm.etch(ContractAddresses.GAME_WHALE_MODULE, address(new DegenerusGamePassModule()).code);
        h.setLevel(LVL);
        h.setJackpotCounter(1);
        h.setDailyIdx(10);
        h.setCurrentPool(1000 ether);
        h.setPools(200 ether, FUT_POOL);
        vm.etch(ContractAddresses.GAME_TICKET_MODULE, address(new DegenerusGamePassModule()).code);
    }

    /// @dev A mixed-colour board whose four trait buckets are seeded deep enough for any count.
    function _board(uint24 lvl, uint256 salt) internal returns (uint256 word, uint8[4] memory traits) {
        word = salt;

        while (true) {
            traits = JackpotBucketLib.getRandomTraits(word);
            bool hasGold;
            for (uint8 q; q < 4; ++q) if (((traits[q] >> 3) & 7) == 7) hasGold = true;
            if (!hasGold) break;
            ++word;
        }
        for (uint8 i; i < 4; ++i) {
            h.seedBucket(lvl, traits[i], SEATS, uint160(0x3000) + uint160(i) * 1000);
        }
    }

    /// @dev Winner count and ETH total per quadrant, off the ETH win events of one call.
    function _tally(Vm.Log[] memory logs, uint8[4] memory traits, uint256 unit)
        internal
        returns (uint256[4] memory count, uint256[4] memory total)
    {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != ETH_WIN || logs[i].emitter != address(h)) continue;
            uint256 trait = uint256(logs[i].topics[3]);
            (uint256 amount,) = abi.decode(logs[i].data, (uint256, uint256));
            for (uint8 q; q < 4; q++) {
                if (trait == traits[q]) {
                    count[q]++;
                    total[q] += amount;
                    assertGe(amount, unit, "a winner is never paid less than one granule");
                }
            }
        }
    }

    function test_purchasePhaseTableRotatesAroundTheSoloQuadrant() public {
        (uint256 word, uint8[4] memory traits) = _board(LVL, 0xD1CE);
        h.setLevel(LVL - 1); // the purchase level LVL is level + 1, as the advance passes it
        vm.recordLogs();
        h.runDailyJackpot(false, LVL, word, gasleft());
        // The priced ticket leg pays from the next advance stage on the same word.
        h.runPurchaseDailyTickets(word, gasleft());
        uint256 unit = 0.1 ether;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256[4] memory count, uint256[4] memory total) = _tally(logs, traits, unit);
        uint256[4] memory ticketWinners;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != TICKET_WIN || logs[i].emitter != address(h)) continue;
            uint256 trait = uint256(logs[i].topics[3]);
            for (uint8 q; q < 4; q++) if (trait == traits[q]) ticketWinners[q]++;
        }

        // A 369 ETH leg (between 160 and 640 ETH) quadruples the targets. The solo quadrant is
        // the one-winner bucket; the next three around the wheel target 128, 64 and 16
        // (`base[(i + offset) & 3]` with the offset pinned to the solo pick).
        uint256 slice = uint256(FUT_POOL) / 25;
        uint256 ethPool = slice - (slice * 7500) / 10_000 - (slice * 200) / 10_000;
        assertGe(ethPool, 160 ether, "fixture: the leg reaches the fourfold target step");
        assertLt(ethPool, 640 ether, "fixture: and stays below the next one");
        uint8 solo = 4;
        for (uint8 q; q < 4; q++) {
            if (count[q] == 1) {
                assertEq(solo, 4, "exactly one bucket has a single winner");
                solo = q;
            }
        }
        assertLt(solo, 4, "the solo quadrant's bucket has exactly one winner");
        assertEq(count[(solo + 1) & 3], 128, "the bucket after the solo quadrant targets 32 x 4");
        assertEq(count[(solo + 2) & 3], 64, "then 16 x 4");
        assertEq(count[(solo + 3) & 3], 16, "then 4 x 4");
        // The pool-backed ticket leg skips the solo quadrant and spreads its 384 winners over
        // the other three.
        assertEq(ticketWinners[solo], 0, "no ticket winner in the solo quadrant");
        for (uint8 q; q < 4; q++) {
            if (q != solo) assertEq(ticketWinners[q], 128, "each other quadrant gets a third of the winners");
        }

        // Every non-solo bucket pays its fifth of the leg in whole units per winner.
        uint256 distributed;
        for (uint8 q; q < 4; q++) {
            if (q == solo) continue;
            uint256 share = (ethPool * 2000) / 10_000;
            uint256 each = (share / (count[q] * unit)) * unit;
            assertEq(total[q], count[q] * each, "a bucket pays its fifth floored to whole units per winner");
            distributed += total[q];
        }
        // The solo bucket absorbs the leg's remainder: the 20% no bucket was assigned plus the
        // three rounding leftovers.
        assertEq(total[solo], ethPool - distributed, "the solo quadrant takes the whole remainder");
    }

    /// @dev The terminal jackpot pays exact shares (no ticket-unit flooring): its pot is read from
    ///      the balance after the terminal word is public, so a granule floor would let a 1-wei
    ///      nudge swing a whole unit between buckets. Only per-winner flooring dust is left over.
    function test_terminalJackpotPaysExactSharesNotGranules() public {
        uint24 target = LVL;
        (uint256 word, uint8[4] memory traits) = _board(target, 0xFEED);
        uint256 poolWei = 12.345678901234567891 ether;
        uint256 unit = PriceLookupLib.priceForLevel(target + 1) >> 2;
        vm.recordLogs();
        vm.prank(ContractAddresses.GAME);
        (, uint256 paid) = h.runTerminalJackpotWork(poolWei, target, word, gasleft());
        (uint256[4] memory count, uint256[4] memory total) = _tally(vm.getRecordedLogs(), traits, 0); // no per-winner floor here

        uint256 summed;
        uint256 wholeBuckets;
        uint256 winners;
        for (uint8 q; q < 4; q++) {
            summed += total[q];
            winners += count[q];
            if (count[q] != 0 && total[q] % unit == 0) wholeBuckets++;
        }
        assertEq(summed, paid, "the events account for every wei the call reports paid");
        assertLe(paid, poolWei, "never more than the pool");
        assertLt(poolWei - paid, winners, "only per-winner flooring dust is left (under a wei per winner)");
        // A per-winner granule floor would make every shared bucket a whole multiple of a quarter
        // of the next level's price; exact shares on this odd pot leave them unaligned.
        assertLt(wholeBuckets, 3, "the shared buckets are exact shares, not floored to a ticket granule");
    }
}
