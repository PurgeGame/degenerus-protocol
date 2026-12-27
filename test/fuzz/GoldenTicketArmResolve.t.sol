// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {JackpotBoardFixtures} from "./helpers/JackpotBoardFixtures.sol";
import {GoldSixLib} from "../../contracts/libraries/GoldSixLib.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DegenerusGameJackpotDrawModule} from "../../contracts/modules/DegenerusGameJackpotDrawModule.sol";
import {DegenerusGameDailyModule} from "../../contracts/modules/DegenerusGameDailyModule.sol";
import {DegenerusGameJackpotModule} from "../../contracts/modules/DegenerusGameJackpotModule.sol";
import {DegenerusGamePassModule} from "../../contracts/modules/DegenerusGamePassModule.sol";
import {JackpotBucketLib} from "../../contracts/libraries/JackpotBucketLib.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {BucketSeed} from "../helpers/BucketSeed.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title GoldenTicketHarness -- drives the live runDailyJackpot arm/resolve surface
/// @notice Extends the production DegenerusGameJackpotModule so the inherited external
///         `runDailyJackpot` executes the live golden-ticket arm/resolve path in THIS
///         contract's storage. Adds only storage seeders and read-only views; overrides
///         NO production logic.
/// @dev Test-only. NO contracts/*.sol is mutated; this harness lives entirely under test/.
contract GoldenTicketHarness is DegenerusGameJackpotModule, BucketSeed {
    function seedBucket(uint24 lvl, uint8 traitId, uint256 count, uint160 base) external {
        _seedBucketDistinct(lvl, traitId, count, base);
    }

    function setLevel(uint24 v) external {
        level = v;
    }

    function setJackpotCounter(uint8 v) external {
        jackpotCounter = v;
    }

    function setDailyIdx(uint24 v) external {
        dailyIdx = v;
        rngRequestDay = v;
    }

    function setCurrentPool(uint256 v) external {
        _setCurrentPrizePool(v);
    }

    function setPools(uint128 nextBal, uint128 futBal) external {
        _setPrizePools(nextBal, futBal);
    }

    function setGoldenTicketRaw(uint256 v) external {
        goldenTicket = v;
    }

    function setPending(uint128 nextPending, uint128 futPending) external {
        _setPendingPools(nextPending, futPending);
    }

    function setYieldAcc(uint256 v) external {
        yieldAccumulator = v;
    }

    /// @dev Seed the preceding pool committed to the requested draw day.
    function setHeroWager(uint24 requestDay, uint8 q, uint8 s, uint32 amount) external {
        if (q >= 3) return;
        uint24 day = requestDay - 1;
        uint256 meta = lootboxRngPacked;
        uint256 key = ((meta >> HERO_WRITE_SHIFT) & 1) ^ 1;
        uint256 bit = uint256(1) << (24 + key * 3 + q);
        if (uint24(meta) != uint256(day) + 1) meta &= ~(uint256(7) << (24 + key * 3));
        uint256 packed = meta & bit != 0 ? dailyHeroWagers[key][q] : 0;
        dailyHeroWagers[key][q] = packed | (uint256(amount) << (uint256(s) * 32));
        lootboxRngPacked = (meta & ~uint256(type(uint24).max)) | (uint256(day) + 1) | bit;
    }

    function heroWord(uint24 day, uint8 q) external view returns (uint256) {
        return _dailyHeroWagerWord(day, q);
    }

    function goldenTicketRaw() external view returns (uint256) {
        return goldenTicket;
    }

    function walletKeyOf(uint32 id) external view returns (address) {
        return _walletKey(id);
    }

    function walletIdOf_g3120(address who) external view returns (uint32) {
        return _walletIdOf(who);
    }

    function claimableOf(address who) external view returns (uint256) {
        return _claimableOf(_walletIdOf(who));
    }

    function whalePassOf(address who) external view returns (uint256) {
        return _halfPassesOf(who);
    }

    function claimablePoolView() external view returns (uint256) {
        return uint256(claimablePool);
    }

    function currentPoolView() external view returns (uint256) {
        return _getCurrentPrizePool();
    }

    function poolsView() external view returns (uint128 nextBal, uint128 futBal) {
        (nextBal, futBal) = _getPrizePools();
    }

    function foilDrawFor(uint256 day) external view returns (bool present, uint32 mainSet, uint24 lvl) {
        return _foilDrawFor(day);
    }
}

/// @dev Recorder etched at ContractAddresses.COINFLIP: captures creditFlip_g317 calls.
contract CoinflipRecorder {
    uint32 public lastPlayer;
    uint256 public lastAmount;
    uint256 public calls;

    function creditFlip_g317(uint32 p, uint256 a) external {
        lastPlayer = p;
        lastAmount = a;
        ++calls;
    }

    fallback() external payable {
        assembly {
            mstore(0, 0)
            return(0, 32)
        }
    }
}

/// @dev Recorder etched at ContractAddresses.WWXRP: captures creditPrize calls.
contract WwxrpRecorder {
    uint32 public lastTo;
    uint256 public lastAmount;
    uint256 public calls;

    function creditPrize(uint32 to, uint256 a) external {
        lastTo = to;
        lastAmount = a;
        ++calls;
    }

    fallback() external payable {
        assembly {
            mstore(0, 0)
            return(0, 32)
        }
    }
}

/// @dev Zero-returning sink for incidental external reads (stETH etc.).
contract ReturnZeroSink {
    fallback() external payable {
        assembly {
            mstore(0, 0)
            return(0, 32)
        }
    }
}

/// @title GoldenTicketArmResolve -- cross-day golden-ticket arm/resolve/ban proofs
/// @notice Locks the drafted mechanic:
///         - a 4-gold main board arms the solo bucket winner (slot fields + event)
///         - non-4-gold and same-idx draws neither arm nor resolve
///         - the next draw (any dailyIdx gap) resolves by ITS gold count: every ladder
///           rung pays the ruled amounts (WWXRP / passes / fp percents / flip credit)
///         - grand = 4 golds + armed-quadrant symbol repeat; headline remainder split
///         - the hero is banned from the armed quadrant on the resolve draw (armed rule)
///           and on same-idx re-rolls after resolution (prevBan rule)
///         - resolution rewrites the slot exactly once (no double fire); a chain arm
///           preserves the resolve-day ban fields
contract GoldenTicketArmResolve is Test {
    GoldenTicketHarness internal h;
    CoinflipRecorder internal flipRec;
    WwxrpRecorder internal wwxrpRec;

    uint24 internal constant LVL = 5;
    uint24 internal constant ARM_IDX = 10;
    uint256 internal constant CUR_POOL = 1000 ether;
    uint128 internal constant NEXT_POOL = 200 ether;
    uint128 internal constant FUT_POOL = 1000 ether;
    uint256 internal constant HALF_PASS = 2.25 ether;
    uint256 internal constant COIN_UNIT = 1000;



    function setUp() public {
        vm.setNonce(address(this), vm.getNonce(address(this)) + 1024);
        h = new GoldenTicketHarness();
        // The golden-ticket payout is delegated to the draw module; an empty address would
        // succeed silently and pay nothing.
        vm.etch(ContractAddresses.GAME_JACKPOT_DRAW_MODULE, address(new DegenerusGameDailyModule()).code);
        vm.etch(ContractAddresses.GAME_WHALE_MODULE, address(new DegenerusGamePassModule()).code);

        CoinflipRecorder fr = new CoinflipRecorder();
        vm.etch(ContractAddresses.COINFLIP, address(fr).code);
        flipRec = CoinflipRecorder(payable(ContractAddresses.COINFLIP));

        WwxrpRecorder wr = new WwxrpRecorder();
        vm.etch(ContractAddresses.WWXRP, address(wr).code);
        wwxrpRec = WwxrpRecorder(payable(ContractAddresses.WWXRP));

        ReturnZeroSink sink = new ReturnZeroSink();
        vm.etch(ContractAddresses.STETH_TOKEN, address(sink).code);
        vm.etch(ContractAddresses.JACKPOTS, address(sink).code);

        h.setLevel(LVL);
        h.setJackpotCounter(1); // day 2: no early-bird, not final
        h.setDailyIdx(ARM_IDX);
        h.setCurrentPool(CUR_POOL);
        h.setPools(NEXT_POOL, FUT_POOL);
    }

    // -- board crafting -------------------------------------------------------

    /// @dev A verified tagged-word preimage for the exact board; later salts choose
    ///      a second preimage so repeat boards can have distinct draw roots.
    function wordFor(
        uint8[4] memory colors,
        uint8[4] memory syms,
        uint256 salt
    ) internal pure returns (uint256 w) {
        return JackpotBoardFixtures.wordFor(colors, syms, salt == 0xBEEF || salt == 0xFEED);
    }

    function allGoldWord(uint8[4] memory syms, uint256 salt) internal pure returns (uint256) {
        return wordFor([7, 7, 7, 7], syms, salt);
    }

    /// @dev Trait byte for quadrant i on a board word: 64*i + 6-bit group.
    function traitOf(uint256 word, uint8 i) internal pure returns (uint8) {
        return JackpotBucketLib.getRandomTraits(word)[i];
    }

    function seedBoardBuckets(uint256 word, uint160 base) internal {
        for (uint8 i; i < 4; ++i) {
            h.seedBucket(LVL, traitOf(word, i), 5, base + uint160(i) * 100);
        }
    }

    // -- flows ----------------------------------------------------------------

    /// @dev Runs an arm day at ARM_IDX with an all-gold board and returns the armed
    ///      winner/quadrant/symbol read back from the slot.
    function armDay(
        uint8[4] memory syms
    ) internal returns (address winner, uint8 quadrant, uint8 symbol, uint256 word) {
        word = allGoldWord(syms, 0xA11CE);
        seedBoardBuckets(word, 0x1000);
        h.runDailyJackpot(true, LVL, word, gasleft());

        uint256 g = h.goldenTicketRaw();
        assertEq((g >> 189) & 1, 1, "armed flag set");
        winner = h.walletKeyOf(uint32(g));
        quadrant = uint8((g >> 160) & 3);
        symbol = uint8((g >> 162) & 7);
        assertEq(uint256(uint24((g >> 165) & 0xFFFFFF)), ARM_IDX, "armedIdx == arm draw idx");
        assertEq(symbol, syms[quadrant], "armed symbol == official solo symbol");
        assertTrue(winner != address(0), "armed winner nonzero");
    }

    /// @dev Runs a resolve draw at `idx` with `word`, returning the GoldenTicketWin payload.
    function resolveDay(
        uint24 idx,
        uint256 word
    )
        internal
        returns (uint8 golds, bool grand, uint256 eth, uint256 passes, uint256 flip, uint256 wwxrp)
    {
        h.setDailyIdx(idx);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256(
            "GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)"
        );
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                found = true;
                uint8 route;
                (route, golds, grand, eth, passes, flip, wwxrp) = abi.decode(
                    logs[i].data,
                    (uint8, uint8, bool, uint256, uint256, uint256, uint256)
                );
                assertEq(route, 0, "board route");
            }
        }
        assertTrue(found, "GoldenTicketWin emitted");
    }

    function officialMainBoard(Vm.Log[] memory logs) internal pure returns (uint32 mainPacked) {
        bytes32 topic = keccak256("DailyWinningTraits(uint24,uint32)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                mainPacked = abi.decode(logs[i].data, (uint32));
            }
        }
    }

    /// @dev The event's `day` topic, for tests that need it alongside the board.
    function officialDay(Vm.Log[] memory logs) internal pure returns (uint24 day, bool found) {
        bytes32 topic = keccak256("DailyWinningTraits(uint24,uint32)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                day = uint24(uint256(logs[i].topics[1]));
                found = true;
            }
        }
    }

    function testDiceWagersCannotBoostAnyJackpotDie() public {
        for (uint8 symbol; symbol < 8; ++symbol) h.setHeroWager(ARM_IDX, 3, symbol, type(uint32).max);
        assertEq(h.heroWord(ARM_IDX, 3), 0, "the fourth quadrant has no hero storage");
        uint256 state = vm.snapshotState();
        for (uint256 word = 1; word <= 64; ++word) {
            vm.recordLogs();
            vm.prank(ContractAddresses.GAME);
            h.emitDailyWinningTraits(word);
            uint32 actual = officialMainBoard(vm.getRecordedLogs());
            uint8[4] memory expected = JackpotBucketLib.getRandomTraits(word);
            expected[3] = GoldSixLib.daily(expected[3], word);
            assertEq(actual, JackpotBucketLib.packWinningTraits(expected),
                "dice-only wagers cannot change the adjusted daily board");
            assertTrue(vm.revertToState(state));
        }
    }

    function testNonDiceHeroStillWinsAgainstMaxDiceWagers() public {
        for (uint8 symbol; symbol < 8; ++symbol) h.setHeroWager(ARM_IDX, 3, symbol, type(uint32).max);
        assertEq(h.heroWord(ARM_IDX, 3), 0, "the fourth quadrant has no hero storage");
        h.setHeroWager(ARM_IDX, 1, 2, 1);
        uint256 state = vm.snapshotState();
        for (uint256 word = 1; word <= 64; ++word) {
            vm.recordLogs();
            vm.prank(ContractAddresses.GAME);
            h.emitDailyWinningTraits(word);
            uint32 actual = officialMainBoard(vm.getRecordedLogs());
            uint8[4] memory expected = JackpotBucketLib.getRandomTraits(word);
            expected[3] = GoldSixLib.daily(expected[3], word);
            uint32 natural = JackpotBucketLib.packWinningTraits(expected);
            assertEq(actual, (natural & ~(uint32(7) << 8)) | (uint32(2) << 8),
                "only the eligible Zodiac hero may override the board");
            assertTrue(vm.revertToState(state));
        }
    }

    // -- arm ------------------------------------------------------------------

    function testArmSetsSlotAndEmits() public {
        vm.recordLogs();
        (address winner, uint8 quadrant, uint8 symbol, ) = armDay([1, 2, 3, 4]);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("GoldenTicketArmed(uint32,uint24,uint8,uint8)");
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                found = true;
                assertEq(uint32(uint256(logs[i].topics[1])), h.walletIdOf_g3120(winner), "event winner");
                (uint8 q, uint8 s) = abi.decode(logs[i].data, (uint8, uint8));
                assertEq(q, quadrant, "event quadrant");
                assertEq(s, symbol, "event symbol");
            }
        }
        assertTrue(found, "GoldenTicketArmed emitted");
    }

    function testNoArmWithoutFourGolds() public {
        uint256 word = wordFor([7, 7, 7, 6], [1, 2, 3, 4], 0xA11CE);
        seedBoardBuckets(word, 0x1000);
        h.runDailyJackpot(true, LVL, word, gasleft());
        assertEq(h.goldenTicketRaw(), 0, "3 golds never arms");
    }

    function testNoArmOnPurchasePhase() public {
        uint256 word = allGoldWord([1, 2, 3, 4], 0xA11CE);
        seedBoardBuckets(word, 0x1000);
        h.runDailyJackpot(false, LVL, word, gasleft());
        assertEq(h.goldenTicketRaw(), 0, "purchase phase never arms (no solo bucket)");
    }

    // -- resolve gating -------------------------------------------------------

    function testNoResolveOnSameIdx() public {
        (address winner, , , uint256 word) = armDay([1, 2, 3, 4]);
        uint256 gBefore = h.goldenTicketRaw();
        // Same frozen idx (a re-run of the arm draw's index) must not resolve.
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256(
            "GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)"
        );
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != topic, "no GoldenTicketWin at armedIdx");
        }
        // Same-day re-arm overwrites with identical armedIdx; winner may differ but
        // the armed flag and idx are unchanged.
        uint256 gAfter = h.goldenTicketRaw();
        assertEq((gAfter >> 189) & 1, 1, "still armed");
        assertEq((gAfter >> 165) & 0xFFFFFF, (gBefore >> 165) & 0xFFFFFF, "armedIdx unchanged");
        assertTrue(winner != address(0));
    }

    function testSealedFoilDrawIgnoresDifferentRngWordWithoutRevert() public {
        armDay([1, 2, 3, 4]);
        bytes32 slot = bytes32(GameSlots.DAILY_FOIL_DRAW + uint256((ARM_IDX + 1) & 1));
        bytes32 sealedDraw = vm.load(address(h), slot);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, allGoldWord([1, 2, 3, 4], 0xBEEF), gasleft());
        assertEq(vm.load(address(h), slot), sealedDraw, "first sealed board/level/seed stays intact");
        (, bool replacementEmitted) = officialDay(vm.getRecordedLogs());
        assertFalse(replacementEmitted, "no replacement board event");
    }

    function testResolveAfterIdxGap() public {
        (address winner, , , ) = armDay([1, 2, 3, 4]);
        // Gap of 3 draws (stall / skipped daily-jackpot day) still resolves.
        (uint8 golds, bool grand, , , , ) = resolveDay(
            ARM_IDX + 3,
            wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D)
        );
        assertEq(golds, 0, "0 golds on resolve board");
        assertFalse(grand);
        assertEq(wwxrpRec.lastTo(), h.walletIdOf_g3120(winner), "wwxrp consolation to armed winner");
    }

    function testNoDoubleFire() public {
        armDay([1, 2, 3, 4]);
        resolveDay(ARM_IDX + 1, wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D));
        // Next draw: armed flag is gone, nothing fires.
        h.setDailyIdx(ARM_IDX + 2);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xFEED), gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256(
            "GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)"
        );
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != topic, "resolution fires exactly once");
        }
    }

    // -- ladder rungs ---------------------------------------------------------

    function testRungZeroGolds() public {
        (address winner, , , ) = armDay([1, 2, 3, 4]);
        uint256 claimBefore = h.claimableOf(winner);
        uint256 passBefore = h.whalePassOf(winner);
        (uint8 golds, bool grand, uint256 eth, uint256 passes, uint256 flip, uint256 wwxrp) =
            resolveDay(ARM_IDX + 1, wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D));
        assertEq(golds, 0);
        assertFalse(grand);
        assertEq(eth, 0);
        assertEq(passes, 0);
        assertEq(flip, 0);
        assertEq(wwxrp, 100, "0 golds = 100 WWXRP");
        assertEq(wwxrpRec.calls(), 1);
        assertEq(wwxrpRec.lastTo(), h.walletIdOf_g3120(winner));
        assertEq(wwxrpRec.lastAmount(), 100);
        assertEq(h.claimableOf(winner), claimBefore, "no ETH leg");
        assertEq(h.whalePassOf(winner), passBefore, "no pass leg");
    }

    function testRungOneGold() public {
        (address winner, , , ) = armDay([1, 2, 3, 4]);
        uint256 passBefore = h.whalePassOf(winner);
        (uint8 golds, , uint256 eth, uint256 passes, uint256 flip, uint256 wwxrp) =
            resolveDay(ARM_IDX + 1, wordFor([7, 1, 2, 3], [5, 5, 5, 5], 0xD00D));
        assertEq(golds, 1);
        assertEq(eth, 0);
        assertEq(passes, 2, "1 gold = one whole pass = 2 half-passes");
        assertEq(flip, 0);
        assertEq(wwxrp, 0);
        assertEq(h.whalePassOf(winner) - passBefore, 2);
    }

    function testRungTwoGolds() public {
        (address winner, , , ) = armDay([1, 2, 3, 4]);
        uint256 claimBefore = h.claimableOf(winner);
        uint256 passBefore = h.whalePassOf(winner);
        (, uint128 futBefore) = h.poolsView();
        uint256 poolBefore = h.claimablePoolView();
        (uint8 golds, , uint256 eth, uint256 passes, , ) =
            resolveDay(ARM_IDX + 1, wordFor([7, 7, 2, 3], [5, 5, 5, 5], 0xD00D));
        assertEq(golds, 2);
        uint256 expEth = uint256(futBefore) / 50;
        assertEq(eth, expEth, "2 golds = 2% of futurePrizePool");
        assertEq(passes, expEth / HALF_PASS, "equal value in half-passes, rounded down");
        assertEq(h.claimableOf(winner) - claimBefore, expEth, "ETH credited claimable");
        assertEq(h.whalePassOf(winner) - passBefore, passes);
        assertEq(h.claimablePoolView() - poolBefore, expEth, "liability tracks ETH leg only");
    }

    function testRungThreeGolds() public {
        armDay([1, 2, 3, 4]);
        (, uint128 futBefore) = h.poolsView();
        (uint8 golds, , uint256 eth, uint256 passes, , ) =
            resolveDay(ARM_IDX + 1, wordFor([7, 7, 7, 3], [5, 5, 5, 5], 0xD00D));
        assertEq(golds, 3);
        assertEq(eth, uint256(futBefore) / 20, "3 golds = 5% of futurePrizePool");
        assertEq(passes, eth / HALF_PASS);
    }

    function testRungFourGoldsNoMatch() public {
        (address winner, , uint8 symbol, ) = armDay([1, 2, 3, 4]);
        (, uint128 futBefore) = h.poolsView();
        // All-gold resolve board whose symbols all differ from the armed symbol.
        uint8 miss = (symbol + 1) & 7;
        (uint8 golds, bool grand, uint256 eth, uint256 passes, uint256 flip, ) =
            resolveDay(ARM_IDX + 1, allGoldWord([miss, miss, miss, miss], 0xD00D));
        assertEq(golds, 4);
        assertFalse(grand, "symbol miss = no grand");
        uint256 expEth = uint256(futBefore) / 10;
        assertEq(eth, expEth, "4 golds = 10% of futurePrizePool");
        assertEq(passes, (2 * expEth) / HALF_PASS, "double the ETH leg in passes");
        uint256 expFlipValue = uint256(futBefore) / 20;
        uint256 expFlip = (expFlipValue * COIN_UNIT) / PriceLookupLib.priceForLevel(LVL + 1);
        expFlip = (expFlip / 100) * 100;
        assertEq(flip, expFlip, "5% fp as flip credit at ticket rate");
        assertEq(flipRec.calls(), 1);
        assertEq(flipRec.lastPlayer(), h.walletIdOf_g3120(winner));
        assertEq(flipRec.lastAmount(), expFlip);
    }

    function testGrand() public {
        (address winner, , uint8 symbol, ) = armDay([1, 2, 3, 4]);
        // Zero the current pool so the resolve draw's normal daily distribution
        // pays nothing: the all-gold grand board necessarily shares the armed
        // quadrant's trait with a seeded arm-day bucket, and a daily win there
        // would pollute the winner's claimable delta.
        h.setCurrentPool(0);
        uint256 claimBefore = h.claimableOf(winner);
        // The yield accumulator (advance-written only) counts toward the
        // headline; the pending accumulators and claimable do not — both move
        // with player actions inside the RNG window.
        h.setPending(3 ether, 5 ether);
        h.setYieldAcc(7 ether);
        (uint128 nextBefore, uint128 futBefore) = h.poolsView();
        uint256 headline = uint256(nextBefore) + uint256(futBefore) + 7 ether;
        // All-gold board repeating the armed symbol in every quadrant: the armed
        // quadrant matches whichever quadrant was stored.
        (uint8 golds, bool grand, uint256 eth, uint256 passes, uint256 flip, uint256 wwxrp) =
            resolveDay(ARM_IDX + 1, allGoldWord([symbol, symbol, symbol, symbol], 0xD00D));
        assertEq(golds, 4);
        assertTrue(grand, "4 golds + symbol repeat = grand");
        uint256 expEth = uint256(futBefore) / 4;
        assertEq(eth, expEth, "grand ETH leg = 25% of futurePrizePool");
        uint256 remainder = headline - expEth;
        uint256 passValue = (remainder * 3) / 4;
        assertEq(passes, passValue / HALF_PASS, "75% of remainder in half-passes");
        uint256 expFlip = ((remainder - passValue) * COIN_UNIT) /
            PriceLookupLib.priceForLevel(LVL + 1);
        expFlip = (expFlip / 100) * 100;
        assertEq(flip, expFlip, "25% of remainder, truncated to whole 100-FLIP credit");
        assertEq(wwxrp, 0);
        assertEq(h.claimableOf(winner) - claimBefore, expEth, "only ETH leg hits claimable");
        (, uint128 futAfterRaw) = h.poolsView();
        // The zeroed current pool prices the day's own ticket budget at zero, so the only
        // move left on the future pool this call is the grand's own debit.
        assertEq(
            uint256(futAfterRaw),
            uint256(futBefore) - expEth,
            "future pool: only the grand resolve debit"
        );
    }

    // -- hero ban -------------------------------------------------------------

    function testHeroBannedFromArmedQuadrantOnResolveDay() public {
        (, uint8 quadrant, , ) = armDay([1, 2, 3, 4]);
        // Whale the resolve-day hero pool onto the armed quadrant with a symbol
        // that would flip the grand match.
        h.setHeroWager(ARM_IDX + 1, quadrant, 6, type(uint32).max);
        uint256 word = wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D);
        h.setDailyIdx(ARM_IDX + 1);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint32 mainPacked = officialMainBoard(logs);
        uint8[4] memory official = JackpotBucketLib.unpackWinningTraits(mainPacked);
        // Sole wagered slot was banned -> pool empty -> no hero anywhere: the
        // armed quadrant keeps its base symbol on the official board.
        assertEq(official[quadrant] & 7, 5, "armed quadrant keeps base symbol");
        for (uint8 i; i < 4; ++i) {
            assertEq(official[i], traitOf(word, i), "board is the pure base roll");
        }
    }

    function testHeroStillLandsElsewhereOnResolveDay() public {
        (, uint8 quadrant, , ) = armDay([1, 2, 3, 4]);
        uint8 other = (quadrant + 1) & 3;
        h.setHeroWager(ARM_IDX + 1, quadrant, 6, type(uint32).max);
        h.setHeroWager(ARM_IDX + 1, other, 2, 1000);
        uint256 word = wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D);
        h.setDailyIdx(ARM_IDX + 1);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        uint8[4] memory official = JackpotBucketLib.unpackWinningTraits(
            officialMainBoard(vm.getRecordedLogs())
        );
        assertEq(official[quadrant] & 7, 5, "armed quadrant still base");
        assertEq(official[other] & 7, 2, "hero lands on the unbanned quadrant");
    }

    function testPrevBanRuleBansAfterResolution() public {
        // Slot in resolved state only: prevBan flag, quadrant 2, idx == current.
        uint24 idx = 42;
        h.setDailyIdx(idx);
        h.setGoldenTicketRaw(
            (uint256(1) << 190) | (uint256(2) << 191) | (uint256(idx) << 193)
        );
        h.setHeroWager(idx, 2, 6, type(uint32).max);
        uint256 word = wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 winTopic = keccak256(
            "GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)"
        );
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != winTopic, "prevBan-only state never pays");
        }
        uint8[4] memory official = JackpotBucketLib.unpackWinningTraits(
            officialMainBoard(logs)
        );
        assertEq(official[2] & 7, 5, "prevBan keeps hero off quadrant on same idx");
    }

    function testPrevBanExpiresNextIdx() public {
        uint24 idx = 42;
        h.setDailyIdx(idx + 1);
        h.setGoldenTicketRaw(
            (uint256(1) << 190) | (uint256(2) << 191) | (uint256(idx) << 193)
        );
        h.setHeroWager(idx + 1, 2, 6, type(uint32).max);
        uint256 word = wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        uint8[4] memory official = JackpotBucketLib.unpackWinningTraits(
            officialMainBoard(vm.getRecordedLogs())
        );
        assertEq(official[2] & 7, 6, "stale prevBan does not ban the next draw");
    }

    // -- slot lifecycle -------------------------------------------------------

    function testResolutionWritesPrevBan() public {
        (, uint8 quadrant, , ) = armDay([1, 2, 3, 4]);
        resolveDay(ARM_IDX + 1, wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D));
        uint256 g = h.goldenTicketRaw();
        assertEq((g >> 189) & 1, 0, "armed cleared");
        assertEq((g >> 190) & 1, 1, "prevBan flag set");
        assertEq((g >> 191) & 3, quadrant, "prevBan quadrant = armed quadrant");
        assertEq((g >> 193) & 0xFFFFFF, ARM_IDX + 1, "prevBan idx = resolve idx");
    }

    function testChainArmPreservesPrevBan() public {
        (, uint8 oldQuadrant, uint8 symbol, ) = armDay([1, 2, 3, 4]);
        // Resolve board is itself all-gold (symbols miss the grand) with seeded
        // buckets: resolves the old rush AND arms a new one in the same draw.
        uint8 miss = (symbol + 1) & 7;
        uint256 word = allGoldWord([miss, miss, miss, miss], 0xD00D);
        seedBoardBuckets(word, 0x9000);
        h.setDailyIdx(ARM_IDX + 1);
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 winTopic = keccak256(
            "GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)"
        );
        bytes32 armTopic = keccak256("GoldenTicketArmed(uint32,uint24,uint8,uint8)");
        bool sawWin;
        bool sawArm;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == winTopic) sawWin = true;
            if (logs[i].topics[0] == armTopic) sawArm = true;
        }
        assertTrue(sawWin, "chain draw resolves the old rush");
        assertTrue(sawArm, "chain draw arms a new rush");
        uint256 g = h.goldenTicketRaw();
        assertEq((g >> 189) & 1, 1, "new armed flag");
        assertEq((g >> 165) & 0xFFFFFF, ARM_IDX + 1, "new armedIdx = chain draw idx");
        assertEq((g >> 190) & 1, 1, "prevBan preserved through chain arm");
        assertEq((g >> 191) & 3, oldQuadrant, "prevBan quadrant is the OLD quadrant");
        assertEq((g >> 193) & 0xFFFFFF, ARM_IDX + 1, "prevBan pinned to chain draw idx");
    }

    // -- daily winning traits event shape --------------------------------------

    /// @dev DailyWinningTraits carries the day's one board: `day` indexed, one uint32
    ///      data field equal to the set the foil claim reads back from dailyFoilDraw.
    function testDailyGoldSixRedirectsAndFoilUsesTheSameBoard() public {
        uint256 kept;
        uint256 redirected;
        for (uint256 word = 2; word < 4096; ++word) {
            uint8[4] memory raw = JackpotBucketLib.getRandomTraits(word);
            if (raw[3] != 253) continue;
            uint32 expected = JackpotBucketLib.packWinningTraits(raw);
            uint8 dice = GoldSixLib.daily(253, word);
            expected = (expected & 0x00ffffff) | (uint32(dice) << 24);
            if (dice == 253) ++kept;
            else ++redirected;
            h.setDailyIdx(uint24(word));
            vm.prank(ContractAddresses.GAME);
            h.emitDailyWinningTraits(word);
            (bool present, uint32 board,) = h.foilDrawFor(word);
            assertTrue(present);
            assertEq(board, expected, "daily published and foil boards share the adjustment");
        }
        assertGt(kept, 0);
        assertGt(redirected, kept);
    }

    function testDailyWinningTraitsCarriesOneBoardMatchingTheFoilRecord() public {
        uint256 word = wordFor([0, 1, 2, 3], [5, 5, 5, 5], 0xD00D);
        seedBoardBuckets(word, 0x1000);
        vm.warp(vm.getBlockTimestamp() + 40 days); // wall day diverges from the committed logical draw
        vm.recordLogs();
        h.runDailyJackpot(true, LVL, word, gasleft());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("DailyWinningTraits(uint24,uint32)");
        bool found;
        uint24 day;
        uint32 mainPacked;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != topic) continue;
            found = true;
            assertEq(logs[i].topics.length, 2, "day is the only indexed field");
            day = uint24(uint256(logs[i].topics[1]));
            assertEq(logs[i].data.length, 32, "exactly one uint32 data field");
            mainPacked = abi.decode(logs[i].data, (uint32));
        }
        assertTrue(found, "DailyWinningTraits emitted with the (uint24,uint32) signature");
        assertEq(day, ARM_IDX, "event identifies the requested logical day");
        (bool present, uint32 recordedMain, ) = h.foilDrawFor(day);
        assertTrue(present, "the day's foil record was written");
        assertEq(mainPacked, recordedMain, "the event's board equals the one recorded for foil claims");
        uint256 draw = uint256(vm.load(address(h), bytes32(GameSlots.DAILY_FOIL_DRAW + uint256(day & 1))));
        assertEq(uint128(draw >> 88), uint128(uint256(keccak256(abi.encode(uint256(64), word)))), "word-only payout seed; packed record independently binds the day");
        assertTrue(draw & (uint256(1) << 216) != 0);
        assertEq(uint24(draw >> 217), day, "draw ring authenticates the logical day");

    }
}
