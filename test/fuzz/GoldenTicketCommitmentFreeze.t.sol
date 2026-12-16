// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {BucketSeed} from "../helpers/BucketSeed.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {TicketQueueStorage} from "./helpers/TicketQueueStorage.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {DegenerusTraitUtils} from "../../contracts/DegenerusTraitUtils.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";

/// @dev Initial conditions only: the first jackpot day of level 4, with every gold trait bucket
///      of levels 4 and 5 held by three owners of distinct weight (the one gold six by one).
///      No request and no settlement runs under this runtime.
contract GoldenTicketWindowSeeder is DegenerusGame, BucketSeed {
    function seed() external {
        uint24 day = _wallDay();
        level = 4;
        purchaseStartDay = day - 3;
        dailyIdx = day - 1;
        dailyComplete = true;
        lastDailyCompletedAt = uint48(block.timestamp - 1 days);
        lastDailyRequestWallDay = _wallDay() - 1;
        jackpotPhaseFlag = true;
        jackpotCounter = 0;
        jackpotFlags = 0;
        lastPurchaseDay = false;
        phaseTransitionActive = false;
        gameOver = false;
        ticketsFullyProcessed = true;
        subsFullyProcessed = true;
        _afkingResetDay = day;
        rngLockedFlag = false;
        rngRequestTime = 0;
        rngWordCurrent = RNG_WORD_WAITING;
        vrfRequestId = 0;
        dailyTicketBudgetsPacked = 0;
        dailyJackpotCoinTicketsPending = false;
        goldenTicket = 0;
        _setPrizePools(30 ether, 100 ether);
        currentPrizePool = 80 ether;
        claimablePool = 0;
        yieldAccumulator = 0;
        _recordDailyRng(day - 1, 123_456);
        rngFlagsAndNudges = (rngFlagsAndNudges & ~(uint16(1) << 12)) | (uint16(1) << 12);
        for (uint24 lvl = 4; lvl <= 5; ++lvl) {
            for (uint256 q; q < 4; ++q) {
                for (uint256 s; s < 8; ++s) {
                    uint8 trait = uint8(q * 64 + 56 + s);
                    uint256 owners = trait == 253 ? 1 : 3;
                    for (uint256 k; k < owners; ++k) {
                        _seedBucket(lvl, trait, goldOwner(lvl, trait, k), 8 << k);
                    }
                }
            }
        }
    }

    function goldOwner(uint24 lvl, uint8 trait, uint256 k) public pure returns (address) {
        return address(uint160(0x60000000 + (uint256(lvl) << 16) + (uint256(trait) << 4) + k));
    }
}

/// @title GoldenTicketCommitmentFreeze
/// @notice The golden ticket arms on a jackpot day whose main board rolls four gold colors, for
///         the first winner of that draw's solo bucket, and resolves on the next main board: its
///         gold count picks the rung and four golds with the armed quadrant repeating the armed
///         symbol is the grand. These tests drive the real daily requests and their delivery,
///         act after each request (before delivery, after delivery and between mining calls),
///         and compare with the same word and no action. A third comparison acts between the
///         two draws, where the armed quadrant and symbol are public.
contract GoldenTicketCommitmentFreezeTest is DeployProtocol {
    uint256 private constant LATE = 8;
    bytes32 private constant ARMED = keccak256("GoldenTicketArmed(uint32,uint24,uint8,uint8)");
    bytes32 private constant WIN =
        keccak256("GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)");
    bytes32 private constant ETH_WIN = keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
    bytes32 private constant BOARD = keccak256("DailyWinningTraits(uint24,uint32)");

    address[LATE] private late;
    uint256[4] private landedByKind;
    /// @dev A four-gold word whose solo quadrant is one a hero can reach (0, 1 or 2), and what
    ///      it arms with no action in the window.
    uint256 private armWord;
    uint32 private armedWinner;
    uint8 private armedQuadrant;
    uint8 private armedSymbol;

    struct Day {
        bytes32 digest;
        uint256 records;
        bool armed;
        uint32 armWinner;
        uint8 armQuadrant;
        uint8 armSymbol;
        bool resolved;
        uint32 winWinner;
        uint8 golds;
        bool grand;
    }

    function setUp() public {
        _deployProtocol();
        uint256 start = (399 + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_620;
        vm.warp(start);
        vm.deal(address(game), 210 ether);
        bytes memory runtime = address(game).code;
        vm.etch(address(game), type(GoldenTicketWindowSeeder).runtimeCode);
        GoldenTicketWindowSeeder(payable(address(game))).seed();
        vm.etch(address(game), runtime);
        // The fixture jumps to level 4: the deploy-time queues of the levels behind it are spent, so
        // a ticket award to a protocol wallet meets no stale record.
        TicketQueueStorage.retireCompleted(address(game), 5);
        _syncCoinflipFixtureDay(game.currentDayView_g542950());
        vm.warp(start - 1 days);
        vm.prank(address(game));
        crapsBattle.openBonusDay();
        vm.warp(start);
        for (uint256 i; i < LATE; ++i) {
            late[i] = makeAddr(string(abi.encodePacked("late", i)));
            _giveWalletId(late[i]);
            vm.deal(late[i], 10_000 ether);
        }
        assertTrue(game.jackpotPhase(), "jackpot-phase fixture");
        _mineToRequest();

        // The arm word: four gold colors, and a solo quadrant that takes a hero.
        uint256 snap = vm.snapshotState();
        uint256 word = uint256(keccak256("golden-ticket-arm"));
        Day memory d;
        for (uint256 tries; tries < 24; ++tries) {
            word = _goldWord(word + 1, 4, 4, 0, false);
            _deliver(word);
            d = _finishDay(false, 0);
            _rewind(snap, start);
            if (d.armed && d.armQuadrant < 3) break;
        }
        assertTrue(d.armed && d.armQuadrant < 3, "fixture: an arm word with a hero quadrant");
        armWord = word;
        armedWinner = d.armWinner;
        armedQuadrant = d.armQuadrant;
        armedSymbol = d.armSymbol;
    }

    // ──────────────────────────────────────────────────────────────────────
    // Tests
    // ──────────────────────────────────────────────────────────────────────

    /// @notice The arm draw. Hero wagers, ticket purchases, box orders and foil packs placed
    ///         after the request leave the board, every ETH winner and the armed ticket (winner,
    ///         quadrant, symbol) equal to the run with the same word and no action.
    function test_ArmDayDoorsLeaveTheArmedTicketUnchanged() public {
        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        _deliver(armWord);
        Day memory quiet = _finishDay(false, 0);
        assertTrue(quiet.armed, "the four-gold board armed the ticket");
        assertEq(quiet.armSymbol, _baseSymbol(armWord, quiet.armQuadrant), "armed symbol is the board's own roll");
        assertEq(quiet.armWinner, armedWinner, "fixture winner");

        for (uint256 seed = 1; seed <= 3; ++seed) {
            _rewind(snap, clock);
            uint256 acted = _perturb(seed);
            _deliver(armWord);
            Day memory busy = _finishDay(true, seed);
            assertEq(busy.digest, quiet.digest, "doors after the request moved the arm draw");
            assertEq(busy.records, quiet.records, "same board, winners and armed ticket records");
            assertGt(acted, 0, "vacuous: no action landed before delivery");
            for (uint256 i; i < LATE; ++i) {
                assertTrue(_fixtureId(late[i]) != busy.armWinner, "a late wallet holds the ticket");
            }
        }
    }

    /// @notice The resolve draw, for a grand word, a four-gold word that misses the symbol and a
    ///         two-gold word. Doors after the resolve request leave the board, every winner and
    ///         the whole golden payout record (winner, rung, grand flag and every amount: the
    ///         rungs are sized from pools frozen at the request) equal to the quiet run.
    function test_ResolveDayDoorsLeaveTheGoldenRungUnchanged() public {
        _deliver(armWord);
        _finishDay(false, 0);
        _warpNextDay();
        _mineToRequest();

        uint256[3] memory words = [
            _goldWord(uint256(keccak256("grand")), 4, armedQuadrant, armedSymbol, true),
            _goldWord(uint256(keccak256("miss")), 4, armedQuadrant, armedSymbol, false),
            _goldWord(uint256(keccak256("two")), 2, 4, 0, false)
        ];
        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        for (uint256 k; k < 3; ++k) {
            _rewind(snap, clock);
            _deliver(words[k]);
            Day memory quiet = _finishDay(false, 0);
            assertTrue(quiet.resolved, "the armed ticket resolved on the next board");
            assertEq(quiet.winWinner, armedWinner, "paid to the armed winner");
            assertEq(quiet.golds, k == 2 ? 2 : 4, "rung is the board's gold count");
            assertEq(quiet.grand, k == 0, "grand only when the armed quadrant repeats the armed symbol");

            _rewind(snap, clock);
            uint256 acted = _perturb(100 + k);
            _deliver(words[k]);
            Day memory busy = _finishDay(true, 100 + k);
            assertEq(busy.digest, quiet.digest, "doors after the request moved the resolve draw");
            assertEq(busy.records, quiet.records, "same board, winners and golden payout records");
            assertGt(acted, 0, "vacuous: no action landed before delivery");
        }
    }

    /// @notice Between the two draws the armed quadrant and symbol are public and the hero pool of
    ///         the resolve draw is still open. Heavy hero wagers on the armed quadrant, naming the
    ///         armed symbol against a word that misses it and another symbol against a grand
    ///         word, enter the pool that draw reads and move neither the rung nor the grand flag.
    function test_HeroWagersBetweenTheDrawsCannotMoveTheGrand() public {
        _deliver(armWord);
        _finishDay(false, 0);
        uint256 grandWord = _goldWord(uint256(keccak256("grand")), 4, armedQuadrant, armedSymbol, true);
        uint256 missWord = _goldWord(uint256(keccak256("miss")), 4, armedQuadrant, armedSymbol, false);

        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        for (uint256 k; k < 2; ++k) {
            uint256 word = k == 0 ? grandWord : missWord;
            _rewind(snap, clock);
            _warpNextDay();
            _mineToRequest();
            _deliver(word);
            Day memory quiet = _finishDay(false, 0);
            assertTrue(quiet.resolved, "resolved with no wager");
            assertEq(quiet.grand, k == 0, "word kind");

            _rewind(snap, clock);
            // Against the grand word a rival symbol, against the miss word the armed symbol.
            uint8 symbol = k == 0 ? (armedSymbol + 1) % 8 : armedSymbol;
            for (uint256 i; i < LATE; ++i) {
                vm.prank(late[i]);
                game.betDegenerette{value: 0.25 ether}(0, 0, 0.05 ether, 5, (armedQuadrant << 3) | symbol);
            }
            _warpNextDay();
            _mineToRequest();
            uint24 requestDay = game.currentDayView_g542950();
            assertGt(
                game.getDailyHeroWager(requestDay - 1, armedQuadrant, symbol), 0, "the wagers are in the draw's hero pool"
            );
            _deliver(word);
            Day memory busy = _finishDay(false, 0);
            assertTrue(busy.resolved, "resolved with the wagers");
            assertEq(busy.winWinner, quiet.winWinner, "winner");
            assertEq(busy.golds, quiet.golds, "rung");
            assertEq(busy.grand, quiet.grand, "a hero wager on the armed quadrant moved the grand");
        }
    }

    /// @notice Each kind of action lands in the window over a fixed set of seeds, and lands
    ///         where the next draw, not this one, reads it.
    function test_EveryPerturbationKindLandsInTheWindow() public {
        uint24 requestDay = game.currentDayView_g542950();
        uint256 heroBefore = _heroUnits(requestDay);
        uint256 sealedHero = _heroUnits(requestDay - 1);
        uint256 future = game.futurePrizePoolView();
        for (uint256 seed = 1; seed <= 4; ++seed) _perturb(seed);
        assertGt(landedByKind[0], 0, "hero wagers land");
        assertGt(landedByKind[1], 0, "ticket purchases land");
        assertGt(landedByKind[2], 0, "box orders land");
        assertGt(landedByKind[3], 0, "foil packs land");
        assertGt(_heroUnits(requestDay), heroBefore, "late wagers are in the next draw's hero pool");
        assertEq(_heroUnits(requestDay - 1), sealedHero, "the sealed hero pool is unchanged");
        assertEq(game.futurePrizePoolView(), future, "late revenue waits outside the frozen future pool");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    /// @dev Mine until the daily request for the next logical day is outstanding. A stale
    ///      mid-day request on the way is answered so the crank can proceed.
    function _mineToRequest() private {
        uint24 beforeDay = game.currentDayView_g542950();
        for (uint256 i; i < 1000 && game.currentDayView_g542950() == beforeDay; ++i) {
            uint256 old = mockVRF.lastRequestId();
            if (old != 0 && !_fulfilled(old)) mockVRF.fulfillRandomWords(old, 777);
            game.mineRun(0);
        }
        assertEq(game.currentDayView_g542950(), beforeDay + 1, "daily request went out");
        assertTrue(game.rngLocked(), "daily lock held");
        assertFalse(_fulfilled(mockVRF.lastRequestId()), "request outstanding");
    }

    function _deliver(uint256 word) private {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
    }

    function _fulfilled(uint256 id) private view returns (bool result) {
        (,, result) = mockVRF.pendingRequests(id);
    }

    function _warpNextDay() private {
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    /// @dev Back to a snapshot and to the clock it was taken at.
    function _rewind(uint256 snap, uint256 clock) private {
        vm.revertToState(snap);
        vm.warp(clock);
    }

    /// @dev One mining call at the smallest allowance of a fixed ladder that makes progress, so a
    ///      day takes several calls and the busy run can act between them.
    function _step() private {
        uint256[5] memory ladder = [uint256(2_000_000), 3_500_000, 6_000_000, 10_000_000, 16_700_000];
        for (uint256 r; r < ladder.length; ++r) {
            try game.mineRun{gas: ladder[r]}(0) {
                return;
            } catch {}
        }
        game.mineRun(0);
    }

    /// @dev Mine the delivered day to its end. The busy run acts before each of the first eight
    ///      mining calls. Returns the day's board, winner and golden ticket records.
    function _finishDay(bool busy, uint256 seed) private returns (Day memory d) {
        vm.recordLogs();
        for (uint256 i; i < 600; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete && !game.rngLocked()) break;
            if (busy && i < 8) _perturb(uint256(keccak256(abi.encode(seed, "between", i))));
            _step();
        }
        assertFalse(game.rngLocked(), "the daily chain sealed");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter != address(game) || l.topics.length == 0) continue;
            bytes32 t = l.topics[0];
            if (t != ARMED && t != WIN && t != ETH_WIN && t != BOARD) continue;
            d.digest = keccak256(abi.encode(d.digest, l.topics, l.data));
            ++d.records;
            if (t == ARMED) {
                d.armed = true;
                d.armWinner = uint32(uint256(l.topics[1]));
                (d.armQuadrant, d.armSymbol) = abi.decode(l.data, (uint8, uint8));
            } else if (t == WIN) {
                d.resolved = true;
                d.winWinner = uint32(uint256(l.topics[1]));
                (, d.golds, d.grand,,,,) = abi.decode(l.data, (uint8, uint8, bool, uint256, uint256, uint256, uint256));
            }
        }
    }

    /// @dev The board hash of a word (JackpotBucketLib.getRandomTraits): six bits per quadrant,
    ///      symbol in the low three and color in the high three, gold being color 7.
    function _board(uint256 word) private pure returns (uint256) {
        return EntropyLib.hash2(RngTags.JACKPOT_BOARD, word);
    }

    function _baseSymbol(uint256 word, uint8 quadrant) private pure returns (uint8) {
        return uint8((_board(word) >> (6 * uint256(quadrant))) & 7);
    }

    /// @dev The first word at or after `from` whose board holds exactly `golds` gold colors.
    ///      With `quadrant` below 4 its symbol in that quadrant equals `symbol` when `matching`
    ///      and differs from it otherwise.
    function _goldWord(uint256 from, uint256 golds, uint8 quadrant, uint8 symbol, bool matching)
        private
        pure
        returns (uint256 w)
    {
        for (w = from;; ++w) {
            uint256 board = _board(w);
            uint256 n;
            for (uint256 q; q < 4; ++q) {
                if ((board >> (6 * q + 3)) & 7 == 7) ++n;
            }
            if (n != golds) continue;
            if (quadrant < 4 && (uint8((board >> (6 * uint256(quadrant))) & 7) == symbol) != matching) continue;
            return w;
        }
    }

    function _heroUnits(uint24 day) private view returns (uint256 total) {
        for (uint8 q; q < 3; ++q) {
            for (uint8 s; s < 8; ++s) total += game.getDailyHeroWager(day, q, s);
        }
    }

    /// @dev One seeded action of each kind through real doors. Returns how many landed.
    function _perturb(uint256 seed) private returns (uint256 landed) {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        for (uint256 k; k < 4; ++k) {
            uint256 s = uint256(keccak256(abi.encode(seed, k)));
            bool ok;
            vm.prank(late[(s >> 8) % LATE]);
            if (k == 0) {
                // An ETH Degenerette bet naming a hero in one of the three hero quadrants.
                try game.betDegenerette{value: 0.05 ether}(0, 0, 0.05 ether, 1, uint8((s >> 16) % 24)) {
                    ok = true;
                } catch {}
            } else if (k == 1) {
                // Tickets for the level the jackpot draws its winners from.
                uint256 qty = 400 * (1 + (s >> 16) % 8);
                try game.purchaseOrderFor{value: priceWei * qty / 400}(
                    0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false
                ) {
                    ok = true;
                } catch {}
            } else if (k == 2) {
                // A box order: ETH for the pools the golden rungs are sized from.
                try game.purchaseOrderFor{value: priceWei + 0.5 ether}(
                    0, 400, BoxOrderLib.boCustomFloor(0.5 ether), bytes32(0), MintPaymentKind.DirectEth, false
                ) {
                    ok = true;
                } catch {}
            } else {
                // A foil pack: sixteen boosted entries for its buyer.
                try game.purchaseOrderFor{value: priceWei * 20}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true) {
                    ok = true;
                } catch {}
            }
            if (ok) {
                ++landed;
                ++landedByKind[k];
            }
        }
    }
}

/// @title GoldenTicketFoilClaimFreeze
/// @notice The foil route into the golden ladder: a pack's four lines are generated from the word
///         of the daily request that follows its purchase, and the gold claim pays from those
///         stored lines. These tests buy the packs, drive the real request and its delivery, act
///         in the window, and compare the generated packs and every gold claim with the run that
///         took no action.
///         The match claim of a foil ticket is compared the same way: FoilCore._tryClaimFoilMatch
///         scores the stored line against the day's sealed board and FoilCore._payFoilTier rolls the
///         payout currency and the spin from the seed sealed with that board. The claimant picks
///         the moment of the claim; nothing else done after the request may change its result.
contract GoldenTicketFoilClaimFreezeTest is DeployProtocol {
    uint256 internal constant COHORT = 6;
    uint256 internal constant LATE = 8;
    bytes32 internal constant FOIL_GOLD = keccak256("GoldenTicketFoil(uint32,uint24,uint8,uint8,uint256)");
    bytes32 internal constant PACK_BOUGHT = keccak256("FoilPackBought(uint32,uint24,uint16,uint256)");
    bytes32 internal constant TRAITS = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes32 internal constant FOIL_MATCH = keccak256("FoilMatchClaimed(uint32,uint24,uint256,uint8,uint256)");
    bytes32 internal constant BOX_SPIN = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");

    address[COHORT] internal cohort;
    address[LATE] internal late;
    uint32[COHORT] internal packId;
    uint24 internal packLevel;
    uint256[4] internal landedByKind;
    uint256[3] internal flipMovesLanded;

    struct Claims {
        bytes32 digest;
        uint256 entries;
        uint256 claimed;
    }

    /// @dev The match claims of the cohort: `identity` covers who matched on which ticket, the
    ///      tier and faces, and each spin's currency lane and packed result; `whole` adds the
    ///      amounts each spin paid. Both are sums over the claims, so the claim order is free.
    struct Matches {
        uint256 identity;
        uint256 whole;
        uint256 claimed;
        uint256 spins;
    }

    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < COHORT; ++i) {
            cohort[i] = makeAddr(string(abi.encodePacked("cohort", i)));
            _giveWalletId(cohort[i]);
            vm.deal(cohort[i], 10_000 ether);
        }
        for (uint256 i; i < LATE; ++i) {
            late[i] = makeAddr(string(abi.encodePacked("late", i)));
            _giveWalletId(late[i]);
            vm.deal(late[i], 10_000 ether);
        }
        // One completed day, then the cohort buys its packs ahead of the next daily request.
        _mineToRequest();
        _deliver(uint256(keccak256("boot")));
        _finishDay(false, 0);
        for (uint256 i; i < COHORT; ++i) {
            (uint32 id, uint24 lvl) = _buyPack(cohort[i]);
            assertEq(id, _fixtureId(cohort[i]), "pack recorded for its buyer");
            if (i != 0) assertEq(lvl, packLevel, "one cycle level");
            packId[i] = id;
            packLevel = lvl;
        }
        _warpNextDay();
        _mineToRequest();
    }

    /// @notice Twin runs from the same request with a word that gives a cohort pack a gold claim.
    ///         Late foil packs, ticket purchases by the cohort (which move its activity score),
    ///         box orders and hero wagers in the window leave the generated packs and every
    ///         gold claim (who can claim, gold count, all-gold lines, FLIP credited) equal.
    function test_InWindowActionsLeaveFoilGoldClaimsUnchanged() public {
        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        for (uint256 round; round < 3; ++round) {
            vm.revertToState(snap);
            vm.warp(clock);
            uint256 word = _goldWord(round);
            _deliver(word);
            (, uint256 generated) = _finishDay(false, 0);
            assertEq(generated, COHORT, "every cohort pack generated on this word");
            Claims memory quiet = _claimAll();
            assertEq(quiet.entries, 16 * COHORT, "sixteen entries filed per pack");
            assertGt(quiet.claimed, 0, "vacuous: no cohort pack has a gold claim on this word");

            vm.revertToState(snap);
            vm.warp(clock);
            uint256 acted = _perturb(round + 1);
            _deliver(word);
            uint256 between;
            (between, generated) = _finishDay(true, round + 1);
            assertEq(generated, COHORT, "packs bought in the window wait for the next word");
            Claims memory busy = _claimAll();
            assertEq(busy.digest, quiet.digest, "in-window actions moved a pack or its gold claim");
            assertEq(busy.entries, quiet.entries, "same entries filed");
            assertEq(busy.claimed, quiet.claimed, "same gold claims");
            assertGt(acted + between, 0, "vacuous: no in-window action landed");
        }
    }

    /// @notice Each kind of in-window action lands over a fixed set of seeds.
    function test_EveryPerturbationKindLandsInTheWindow() public {
        for (uint256 seed = 1; seed <= 4; ++seed) _perturb(seed);
        assertGt(landedByKind[0], 0, "late foil packs land");
        assertGt(landedByKind[1], 0, "cohort ticket purchases land");
        assertGt(landedByKind[2], 0, "box orders land");
        assertGt(landedByKind[3], 0, "hero wagers land");
    }

    /// @notice Twin runs from the same request with a word under which a cohort ticket matches the
    ///         day's board. Moving the claimants' FLIP balances between the day's end and the
    ///         claim (transfers in and out, a coinflip deposit) leaves every claim record equal,
    ///         amounts included. In-window packs, purchases, box orders and hero wagers, the same
    ///         balance moves and the opposite claim order leave who matched, the tier, the payout
    ///         currency and the spin equal.
    function test_PostRequestActionsLeaveFoilMatchClaimsUnchanged() public {
        _fundFlip();
        uint256 snap = vm.snapshotState();
        uint256 clock = vm.getBlockTimestamp();
        uint256 word = _matchWord(snap, clock);

        vm.revertToState(snap);
        vm.warp(clock);
        _deliver(word);
        _finishDay(false, 0);
        Matches memory quiet = _claimMatches(false);
        assertGt(quiet.claimed, 0, "vacuous: no cohort ticket matches the board on this word");
        assertGe(quiet.spins, quiet.claimed, "every matched tier pays a spin");

        for (uint256 v = 1; v <= 6; ++v) {
            vm.revertToState(snap);
            vm.warp(clock);
            _deliver(word);
            _finishDay(false, 0);
            assertGt(_moveFlip(v), 0, "vacuous: no FLIP balance moved");
            Matches memory moved = _claimMatches(false);
            assertEq(moved.claimed, quiet.claimed, "same match claims");
            assertEq(moved.identity, quiet.identity, "a FLIP balance move changed a match claim's tier, currency or spin");
            assertEq(moved.whole, quiet.whole, "a FLIP balance move changed what a match claim paid");
        }

        for (uint256 round; round < 3; ++round) {
            vm.revertToState(snap);
            vm.warp(clock);
            uint256 acted = _perturb(round + 1);
            _deliver(word);
            (uint256 between,) = _finishDay(true, round + 1);
            assertGt(acted + between, 0, "vacuous: no in-window action landed");
            _moveFlip(round + 7);
            Matches memory busy = _claimMatches(true);
            assertEq(busy.claimed, quiet.claimed, "same match claims");
            assertEq(busy.identity, quiet.identity, "post-request actions changed a match claim's tier, currency or spin");
        }
    }

    /// @notice Each kind of FLIP balance move lands.
    function test_EveryFlipBalanceMoveLands() public {
        _fundFlip();
        _deliver(uint256(keccak256("flip-moves")));
        _finishDay(false, 0);
        for (uint256 v = 1; v <= 3; ++v) _moveFlip(v);
        assertGt(flipMovesLanded[0], 0, "transfers to the cohort land");
        assertGt(flipMovesLanded[1], 0, "transfers out of the cohort land");
        assertGt(flipMovesLanded[2], 0, "coinflip deposits land");
    }

    // ──────────────────────────────────────────────────────────────────────
    // Helpers
    // ──────────────────────────────────────────────────────────────────────

    function _mineToRequest() internal {
        uint24 beforeDay = game.currentDayView_g542950();
        for (uint256 i; i < 200 && game.currentDayView_g542950() == beforeDay; ++i) {
            uint256 old = mockVRF.lastRequestId();
            if (old != 0 && !_fulfilled(old)) mockVRF.fulfillRandomWords(old, 777);
            game.mineRun(0);
        }
        assertEq(game.currentDayView_g542950(), beforeDay + 1, "daily request went out");
        assertFalse(_fulfilled(mockVRF.lastRequestId()), "request outstanding");
    }

    function _deliver(uint256 word) internal {
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), word);
    }

    function _fulfilled(uint256 id) internal view returns (bool result) {
        (,, result) = mockVRF.pendingRequests(id);
    }

    function _warpNextDay() internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
    }

    function _step() internal {
        uint256[5] memory ladder = [uint256(2_000_000), 3_500_000, 6_000_000, 10_000_000, 16_700_000];
        for (uint256 r; r < ladder.length; ++r) {
            try game.mineRun{gas: ladder[r]}(0) {
                return;
            } catch {}
        }
        game.mineRun(0);
    }

    /// @dev Mine the delivered day to its end; the busy run acts before each of the first eight
    ///      mining calls. Returns the actions landed and the foil packs generated on the way.
    function _finishDay(bool busy, uint256 seed) internal returns (uint256 acted, uint256 generated) {
        vm.recordLogs();
        for (uint256 i; i < 600; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete) break;
            if (busy && i < 8) acted += _perturb(uint256(keccak256(abi.encode(seed, "between", i))));
            _step();
        }
        (bool done,,) = game.dailySessionState();
        assertTrue(done, "daily consumers completed");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (_foilGenerated(logs[i])) ++generated;
        }
    }

    /// @dev A foil pack's generation record: TraitsGenerated under the foil stream domain.
    function _foilGenerated(Vm.Log memory l) internal view returns (bool) {
        if (l.emitter != address(game) || l.topics.length == 0 || l.topics[0] != TRAITS) return false;
        (uint256 baseKey,) = abi.decode(l.data, (uint256, uint32));
        return uint8(baseKey >> 248) == 0x23;
    }

    function _buyPack(address who) internal returns (uint32 id, uint24 lvl) {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        vm.recordLogs();
        vm.prank(who);
        game.purchaseOrderFor{value: priceWei * 20}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 3 && logs[i].topics[0] == PACK_BOUGHT) {
                return (uint32(uint256(logs[i].topics[1])), uint24(uint256(logs[i].topics[2])));
            }
        }
        fail("no foil pack recorded");
    }

    /// @dev Gold quadrants and all-gold lines of a pack under `word`, from the line seeds of
    ///      FoilCore._deriveFoilLines at the smallest foil multiplier. The gold band only widens
    ///      with the multiplier, so a quadrant gold here is gold for every pack.
    function _packGold(uint256 word, uint32 id, uint256[7] memory cut) internal view returns (uint256 golds, uint256 lines) {
        for (uint256 i; i < 4; ++i) {
            uint256 seed = EntropyLib.hash4(RngTags.FOIL_LINES, word, (uint256(id) << 24) | packLevel, i);
            uint256 inLine;
            for (uint256 q; q < 4; ++q) {
                if ((DegenerusTraitUtils.foilTrait(uint64(seed >> (64 * q)), cut) >> 3) & 7 == 7) ++inLine;
            }
            golds += inLine;
            if (inLine == 4) ++lines;
        }
    }

    /// @dev A word that gives some cohort pack three or more golds and no pack the drain-paid grand.
    function _goldWord(uint256 salt) internal view returns (uint256 w) {
        uint256[7] memory cut = DegenerusTraitUtils.foilCuts(20_000);
        for (w = uint256(keccak256(abi.encode("foil-gold", salt)));; ++w) {
            bool found;
            bool grand;
            for (uint256 i; i < COHORT; ++i) {
                (uint256 golds, uint256 lines) = _packGold(w, packId[i], cut);
                if (golds >= 3) found = true;
                if (lines >= 2) grand = true;
            }
            if (found && !grand) return w;
        }
    }

    /// @dev Read back the traits each cohort pack filed at its level, then try every pack's gold
    ///      claim. The digest covers each pack's traits, who claimed and each claim's whole record.
    function _claimAll() internal returns (Claims memory c) {
        for (uint256 i; i < COHORT; ++i) {
            for (uint256 trait; trait < 256; ++trait) {
                (uint24 count,,) = game.getEntries(uint8(trait), packLevel, 0, type(uint32).max, cohort[i]);
                if (count == 0) continue;
                c.entries += count;
                c.digest = keccak256(abi.encode(c.digest, i, trait, count));
            }
        }
        vm.recordLogs();
        for (uint256 i; i < COHORT; ++i) {
            bool ok;
            try game.claimGoldenTicket(packId[i], packLevel) {
                ok = true;
                ++c.claimed;
            } catch {}
            c.digest = keccak256(abi.encode(c.digest, i, ok));
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (l.emitter != address(game) || l.topics.length == 0 || l.topics[0] != FOIL_GOLD) continue;
            c.digest = keccak256(abi.encode(c.digest, l.topics, l.data));
        }
    }

    /// @dev FLIP for the balance moves, minted the way the Game mints it: every cohort wallet and
    ///      one outside holder. The same funding precedes every compared run.
    function _fundFlip() internal {
        for (uint256 i; i < COHORT; ++i) {
            vm.prank(address(game));
            coin.mintForGame_g152734(cohort[i], 50_000);
        }
        vm.prank(address(game));
        coin.mintForGame_g152734(late[0], 1_000_000);
    }

    /// @dev Move every cohort wallet's FLIP balance by an amount of its own: a transfer from the
    ///      holder, a transfer back out from two of them and a coinflip deposit by one.
    function _moveFlip(uint256 v) internal returns (uint256 landed) {
        for (uint256 i; i < COHORT; ++i) {
            vm.prank(late[0]);
            try coin.transfer(cohort[i], v * 1_000 + v * 37 + i * 11 + 1) {
                ++landed;
                ++flipMovesLanded[0];
            } catch {}
        }
        for (uint256 k; k < 2; ++k) {
            vm.prank(cohort[(v + 3 * k) % COHORT]);
            try coin.transfer(late[1], 1_000 + v * 13 + k) {
                ++landed;
                ++flipMovesLanded[1];
            } catch {}
        }
        vm.prank(cohort[(v + 1) % COHORT]);
        (bool ok,) = address(coinflip).call(abi.encodeWithSignature("playCoinflip(uint32,uint256)", uint32(0), 2_000 + v));
        if (ok) {
            ++landed;
            ++flipMovesLanded[2];
        }
    }

    /// @dev A word under which some cohort ticket matches the board it seals, found by running
    ///      the day on the request's snapshot.
    function _matchWord(uint256 snap, uint256 clock) internal returns (uint256 w) {
        for (uint256 k; k < 120; ++k) {
            vm.revertToState(snap);
            vm.warp(clock);
            w = uint256(keccak256(abi.encode("foil-match", k)));
            _deliver(w);
            _finishDay(false, 0);
            if (_claimMatches(false).claimed != 0) return w;
        }
        fail("no word gives a cohort ticket a match");
    }

    /// @dev Try every cohort ticket against the latest sealed board, in pack order or reversed.
    function _claimMatches(bool reversed) internal returns (Matches memory c) {
        uint24 day = game.currentDayView_g542950();
        for (uint256 n; n < COHORT * 4; ++n) {
            uint256 at = reversed ? COHORT * 4 - 1 - n : n;
            uint256 i = at / 4;
            vm.recordLogs();
            try game.claimFoilMatch(packId[i], day, at % 4) {} catch {
                continue;
            }
            ++c.claimed;
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bytes32 identity = keccak256(abi.encode(i, at % 4));
            bytes32 whole = identity;
            for (uint256 j; j < logs.length; ++j) {
                Vm.Log memory l = logs[j];
                if (l.emitter != address(game) || l.topics.length == 0) continue;
                if (l.topics[0] == FOIL_MATCH) {
                    identity = keccak256(abi.encode(identity, l.topics, l.data));
                    whole = keccak256(abi.encode(whole, l.topics, l.data));
                } else if (l.topics[0] == BOX_SPIN) {
                    (uint64 betId, uint256 packedSpins,,) = abi.decode(l.data, (uint64, uint256, uint256, uint256));
                    identity = keccak256(abi.encode(identity, l.topics, betId, packedSpins));
                    whole = keccak256(abi.encode(whole, l.topics, l.data));
                    ++c.spins;
                }
            }
            unchecked {
                c.identity += uint256(identity);
                c.whole += uint256(whole);
            }
        }
    }

    /// @dev One seeded action of each kind through real doors. Returns how many landed.
    function _perturb(uint256 seed) internal returns (uint256 landed) {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        for (uint256 k; k < 4; ++k) {
            uint256 s = uint256(keccak256(abi.encode(seed, k)));
            bool ok;
            if (k == 0) {
                // A late wallet buys its pack: a later cohort, generated on the next word.
                vm.prank(late[(s >> 8) % LATE]);
                try game.purchaseOrderFor{value: priceWei * 20}(0, 0, 0, bytes32(0), MintPaymentKind.DirectEth, true) {
                    ok = true;
                } catch {}
            } else if (k == 1) {
                // A cohort member buys tickets, which moves its activity score.
                uint256 qty = 400 * (1 + (s >> 16) % 8);
                vm.prank(cohort[(s >> 8) % COHORT]);
                try game.purchaseOrderFor{value: priceWei * qty / 400}(
                    0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false
                ) {
                    ok = true;
                } catch {}
            } else if (k == 2) {
                vm.prank(late[(s >> 8) % LATE]);
                try game.purchaseOrderFor{value: priceWei + 0.5 ether}(
                    0, 400, BoxOrderLib.boCustomFloor(0.5 ether), bytes32(0), MintPaymentKind.DirectEth, false
                ) {
                    ok = true;
                } catch {}
            } else {
                vm.prank(cohort[(s >> 8) % COHORT]);
                try game.betDegenerette{value: 0.05 ether}(0, 0, 0.05 ether, 1, uint8((s >> 16) % 24)) {
                    ok = true;
                } catch {}
            }
            if (ok) {
                ++landed;
                ++landedByKind[k];
            }
        }
    }
}
