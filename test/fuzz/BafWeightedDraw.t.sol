// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {BafViews} from "../helpers/BafViews.sol";
import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {IDegenerusGame} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title BafWeightedDrawTest — pins the BAF Slice A2 amount-weighted draw in Coinflip.
///
/// @notice One armed flip day per BAF bracket (the x0 level's last purchase day stakes
///         it). Every direct self-funded deposit staking the armed day appends a
///         cumulative interval weighted by its raw FLIP principal; the BAF slice pays
///         5% of the pool to ONE winner drawn over those intervals with a
///         domain-separated roll of the transition word, located by binary search.
///         An empty book returns wallet ID 0: head slot 1 stays unfilled and its reserved
///         ETH returns to the pending future pool when the award stage completes.
///
/// @dev The behaviours pinned here are the ones a refactor would quietly break:
///      - The normal 100-FLIP minimum is the only entry bar — no whale floor.
///      - Weight is the raw principal (whole FLIP): bonuses, boon boosts, record
///        claims, recycle legs, gifts, operator deposits, and protocol credits all
///        carry zero weight.
///      - Probability is interval measure: repeat deposits are additive and
///        splitting moves no probability.
///      - Ordinary (un-armed) days write NO draw state.
///      - Entries key the deposit's target day, so the book closes at the day
///        boundary — before the deciding word can be requested.
///      - The draw perturbs no other BAF slot for a fixed word and state.
contract BafWeightedDrawTest is DeployProtocol {
    address internal constant GAME = ContractAddresses.GAME;
    bytes32 internal constant TAG = "COINFLIP_BAF_DRAW_WINNER";

    address private alice;
    address private bob;
    address private carol;
    address private operator;

    function setUp() public {
        _deployProtocol();
        alice = makeAddr("draw_alice");
        bob = makeAddr("draw_bob");
        carol = makeAddr("draw_carol");
        operator = makeAddr("draw_operator");
        // Wall clock at day 2 so deposits target day 3 (clear of the day-1/2 seeds).
        _warpToDay(2);
    }

    // ---------------------------------------------------------------------
    // Arming surface
    // ---------------------------------------------------------------------

    function testArmBafDrawIsGameOnly() public {
        vm.prank(alice);
        vm.expectRevert(bytes4(keccak256("OnlyDegenerusGame()")));
        coinflip.armBafDraw(3);

        vm.prank(GAME);
        coinflip.armBafDraw(3);
        (uint24 day, , ) = coinflip.bafDrawInfo();
        assertEq(day, 3, "the game arms the draw day");
    }

    // ---------------------------------------------------------------------
    // Eligibility: the 100-FLIP minimum is the only bar
    // ---------------------------------------------------------------------

    /// @notice A minimum-size (100 FLIP) direct deposit on the armed day enters the
    ///         draw and, as the only entry, wins it for every word.
    function testMinimumDepositEntersAndCanWin() public {
        _arm(3);
        _selfDeposit(alice, 100);

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(total, 100, "weight is the whole-FLIP principal");
        assertEq(count, 1, "one entry recorded");

        (uint32 p, uint96 cum) = coinflip.bafDrawEntryAt(3, 0);
        assertEq(p, game.walletIdOf_g3120(alice), "the entry belongs to the depositor");
        assertEq(cum, 100, "cumulative endpoint equals the sole weight");

        assertEq(
            coinflip.bafDrawWinner(uint256(keccak256("any_word"))), game.walletIdOf_g3120(alice),
            "a 100-FLIP entry can win"
        );
    }

    /// @notice No 200k threshold survives anywhere in the draw path: a whale-size
    ///         deposit records exactly its principal, same rule as the minnow.
    function testNoWhaleFloorRemains() public {
        _arm(3);
        _selfDeposit(alice, 100);
        _selfDeposit(bob, 200_000);

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 2, "both sizes enter under one rule");
        assertEq(total, 100 + 200_000, "weights are raw principal at every size");
    }

    // ---------------------------------------------------------------------
    // Interval boundaries and additivity
    // ---------------------------------------------------------------------

    /// @notice Alice 100 / Bob 300: alice owns [0,100), bob [100,400) — pinned at
    ///         the exact boundary rolls.
    function testExactOneToThreeIntervalBoundaries() public {
        _arm(3);
        _selfDeposit(alice, 100);
        _selfDeposit(bob, 300);

        (, uint96 total, ) = coinflip.bafDrawInfo();
        assertEq(total, 400, "total weight");

        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 0)), game.walletIdOf_g3120(alice), "roll 0");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 99)), game.walletIdOf_g3120(alice), "roll 99");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 100)), game.walletIdOf_g3120(bob), "roll 100");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 399)), game.walletIdOf_g3120(bob), "roll 399");
    }

    /// @notice Alice 100, Bob 100, Alice 200: three separate intervals, and alice's
    ///         combined measure is 300/400 — repeat deposits are additive with no
    ///         per-player aggregation.
    function testRepeatDepositsRemainAdditive() public {
        _arm(3);
        _selfDeposit(alice, 100);
        _selfDeposit(bob, 100);
        _selfDeposit(alice, 200);

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 3, "repeat deposits append separate intervals");
        assertEq(total, 400, "total weight");

        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 0)), game.walletIdOf_g3120(alice), "[0,100) alice");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 99)), game.walletIdOf_g3120(alice), "[0,100) alice hi");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 100)), game.walletIdOf_g3120(bob), "[100,200) bob");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 199)), game.walletIdOf_g3120(bob), "[100,200) bob hi");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 200)), game.walletIdOf_g3120(alice), "[200,400) alice");
        assertEq(coinflip.bafDrawWinner(_wordForRoll(3, 400, 399)), game.walletIdOf_g3120(alice), "[200,400) alice hi");
    }

    /// @notice Binary search agrees with a linear reference walk over the recorded
    ///         cumulative endpoints for arbitrary entry sets and words.
    function testFuzzBinarySearchMatchesLinearReference(uint256 seed, uint256 word) public {
        _arm(3);
        uint256 n = 1 + (seed % 24);
        for (uint256 i; i < n; ++i) {
            address p = makeAddr(string(abi.encodePacked("fz", uint8(i % 7))));
            uint256 amount = (100 + (uint256(keccak256(abi.encode(seed, i))) % 50_000)) * 1;
            _selfDeposit(p, amount);
        }

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, n, "every deposit appended");

        uint256 roll = uint256(
            keccak256(abi.encode(uint256(3), word))
        ) % uint256(total);

        uint32 expected;
        for (uint32 i; i < count; ++i) {
            (uint32 p, uint96 cum) = coinflip.bafDrawEntryAt(3, i);
            if (uint256(cum) > roll) {
                expected = p;
                break;
            }
        }
        assertTrue(expected != 0, "reference walk must find a winner");
        assertEq(coinflip.bafDrawWinner(word), expected, "binary == linear reference");
    }

    // ---------------------------------------------------------------------
    // Ordinary days and the day boundary
    // ---------------------------------------------------------------------

    /// @notice With no armed day, a direct deposit writes NO draw state and emits
    ///         no entry event.
    function testOrdinaryDayDepositWritesNoDrawState() public {
        vm.recordLogs();
        _selfDeposit(alice, 5_000);

        (uint24 day, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(day, 0, "nothing armed");
        assertEq(total, 0, "no weight recorded");
        assertEq(count, 0, "no entries recorded");
        (uint32 p, uint96 cum) = coinflip.bafDrawEntryAt(3, 0);
        assertEq(p, 0, "no entry at the target day");
        assertEq(cum, 0, "no endpoint at the target day");
        _assertNoDrawEnteredLog();
    }

    /// @notice An armed day's book closes at the day boundary: a deposit made the
    ///         next day targets a later flip day and appends nothing.
    function testEntriesCloseAtTheDayBoundaryOnTheSeededDay() public {
        _arm(3);
        _selfDeposit(alice, 100); // day-2 deposit stakes day 3: enters

        _warpToDay(3);
        vm.recordLogs();
        _selfDeposit(bob, 100_000); // stakes day 4: locked out of day 3's book

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 1, "the boundary closed the book");
        assertEq(total, 100, "no late weight joined");
        _assertNoDrawEnteredLog();
        assertEq(
            coinflip.bafDrawWinner(uint256(keccak256("boundary_word"))), game.walletIdOf_g3120(alice),
            "the sole in-window entry still wins"
        );
    }

    // ---------------------------------------------------------------------
    // Exclusions: only direct self-funded principal carries weight
    // ---------------------------------------------------------------------

    /// @notice Gifts, operator deposits, protocol flip credits, and sDGNRS backing
    ///         all carry zero draw weight on the armed day.
    function testGiftOperatorAndCreditsCarryNoWeight() public {
        _arm(3);
        uint32 aliceId = _giveWalletId(alice);

        // Permissionless gift: bob funds a stake credited to alice.
        vm.prank(GAME);
        coin.mintForGame_g152734(bob, 1_000);
        vm.prank(bob);
        coinflip.playCoinflip(aliceId, 1_000);

        // Approved-operator deposit: operator spends alice's FLIP for her stake.
        vm.prank(alice);
        game.setOperatorApproval(0, operator, true);
        vm.prank(GAME);
        coin.mintForGame_g152734(alice, 1_000);
        vm.prank(operator);
        coinflip.playCoinflip(aliceId, 1_000);

        // Protocol flip credit (quest-reward shape).
        vm.prank(ContractAddresses.QUESTS);
        coinflip.creditFlip_g317(aliceId, 1_000);

        // sDGNRS backing credit (FLIP de-circulation shape).
        vm.prank(ContractAddresses.COIN);
        coinflip.creditSdgnrsBacking(1_000);

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 0, "no indirect leg may enter the draw");
        assertEq(total, 0, "no indirect weight recorded");
        assertEq(
            coinflip.bafDrawWinner(uint256(keccak256("excl_word"))),
            0,
            "an all-indirect day draws nobody"
        );
    }

    /// @notice A boon boost inflates the stake but not the draw weight.
    function testBoonBoostCarriesNoWeight() public {
        _arm(3);
        vm.mockCall(
            GAME,
            abi.encodeWithSelector(IDegenerusGame.consumeCoinflipBoon_g2902.selector),
            abi.encode(uint16(2500))
        );
        _selfDeposit(alice, 1_000);
        vm.clearMockedCalls();

        assertGe(
            coinflip.coinflipAmount(alice),
            1_250,
            "harness: the 25% boon boost must have landed on the stake"
        );
        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 1, "the deposit itself enters once");
        assertEq(total, 1_000, "weight is the raw principal, not the boosted stake");
    }

    /// @notice A rebet funded from settled winnings weighs its raw principal — the
    ///         recycling bonus rides the stake, never the draw.
    function testRecycleLegCarriesNoWeight() public {
        // Bank a win: day-2 deposit stakes day 3; resolve day 3 as a win.
        _selfDeposit(alice, 1_000);
        _resolveDay(3, true);

        // Day-3 deposits stake day 4: arm day 4 and rebet out of the winnings.
        _arm(4);
        vm.prank(alice);
        coinflip.playCoinflip(0, 500);

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 1, "the rebet enters once");
        assertEq(total, 500, "weight is the raw principal, not principal + recycle bonus");
        assertGt(
            coinflip.coinflipAmount(alice),
            500,
            "harness: the recycle bonus must have landed on the stake"
        );
    }

    /// @notice A flip-record claim folded into the deposit inflates the stake but
    ///         not the draw weight.
    function testRecordClaimCarriesNoWeight() public {
        _arm(3);
        uint256 amount = 250_000; // clears the record floor; bootstrap claim pays
        _selfDeposit(alice, amount);

        assertEq(coinflip.biggestFlipEver(), amount, "harness: the record must have armed");
        assertGt(
            coinflip.coinflipAmount(alice),
            amount,
            "harness: the record claim must have joined the stake"
        );
        (, uint96 total, ) = coinflip.bafDrawInfo();
        assertEq(total, 250_000, "weight is the raw principal, not principal + claim");
    }

    // ---------------------------------------------------------------------
    // Jackpots wiring: empty slot and slot isolation
    // ---------------------------------------------------------------------

    /// @notice An armed day nobody entered leaves head slot 1 (`bafHeadWinner` slot 1) empty;
    ///         with no other BAF state every slot is empty, so the award stage credits nothing and
    ///         the whole reservation returns to the pending future pool at completion.
    function testEmptyDrawLeavesHeadSlotOneEmpty() public {
        _arm(3);
        uint256 word = uint256(keccak256("empty_word"));
        _assertAllSlotsEmpty(word, true);
    }

    /// @notice With one recorded entry, head slot 1 (the 5% award) names the drawn winner and
    ///         every other slot stays empty.
    function testSoleEntryTakesTheFivePercentSlot() public {
        _arm(3);
        _selfDeposit(alice, 100);
        uint256 word = uint256(keccak256("sole_word"));
        assertEq(jackpots.bafHeadWinner(10, word, 1), game.walletIdOf_g3120(alice), "the sole entrant wins the draw slot");
        _assertAllSlotsEmpty(word, false);
    }

    /// @notice For a fixed word and fixed BAF state, adding draw entries changes ONLY head
    ///         slot 1: every scatter pair (`bafPairWinners`) and the other head slots are
    ///         identical with and without the draw.
    function testOtherSlotsUnperturbedByTheDraw() public {
        _arm(3);
        // Build board + score state through the real credit path.
        uint32 aliceId = _giveWalletId(alice);
        uint32 bobId = _giveWalletId(bob);
        uint32 carolId = _giveWalletId(carol);
        vm.startPrank(ContractAddresses.COINFLIP);
        jackpots.recordBafFlip(aliceId, 10, 900);
        jackpots.recordBafFlip(bobId, 10, 700);
        jackpots.recordBafFlip(carolId, 10, 500);
        vm.stopPrank();

        uint256 word = uint256(keccak256("isolation_word"));
        bytes32 before = _otherSlots(word);
        assertEq(jackpots.bafHeadWinner(10, word, 1), 0, "no entry, no draw winner");

        _selfDeposit(alice, 100);
        _selfDeposit(bob, 300);
        uint32 drawn = jackpots.bafHeadWinner(10, word, 1);
        assertTrue(drawn == aliceId || drawn == bobId, "the draw names an entrant");
        assertEq(_otherSlots(word), before, "every other slot is unchanged by the draw");
        assertEq(jackpots.bafHeadWinner(10, word, 0), aliceId, "slot 0 stays the top bettor");
    }

    /// @dev Every scatter pair of the 48-round schedule and head slots 0 and 2 for bracket 10.
    function _otherSlots(uint256 word) internal view returns (bytes32 h) {
        for (uint256 pair; pair < 24; ++pair) {
            h = keccak256(abi.encode(h, BafViews.pair(address(jackpots), 10, word, pair, 48)));
        }
        h = keccak256(abi.encode(h, jackpots.bafHeadWinner(10, word, 0), jackpots.bafHeadWinner(10, word, 2)));
    }

    function _assertAllSlotsEmpty(uint256 word, bool includeDraw) internal view {
        for (uint256 pair; pair < 24; ++pair) {
            uint32[4] memory drawn = BafViews.pair(address(jackpots), 10, word, pair, 48);
            for (uint256 k; k < 4; ++k) assertEq(drawn[k], 0, "no scored candidate takes a scatter place");
        }
        assertEq(jackpots.bafHeadWinner(10, word, 0), 0, "no top bettor");
        assertEq(jackpots.bafHeadWinner(10, word, 2), 0, "no third or fourth place");
        if (includeDraw) assertEq(jackpots.bafHeadWinner(10, word, 1), 0, "an empty book draws nobody");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _arm(uint24 day) internal {
        vm.prank(GAME);
        coinflip.armBafDraw(day);
    }

    /// @dev Wall clock just inside GameTimeLib day `d`.
    function _warpToDay(uint24 d) internal {
        _setRequestedFixtureDay(d);
        vm.warp(
            (uint256(d - 1) + ContractAddresses.DEPLOY_DAY_BOUNDARY) *
                1 days +
                82_620 +
                1
        );
    }

    /// @dev Resolve day `epoch` as the GAME, wall clock at `epoch`.
    function _resolveDay(uint24 epoch, bool win) internal {
        _warpToDay(epoch);
        uint256 word = uint256(keccak256(abi.encodePacked("draw_day_word", epoch)));
        word = win ? (word | 1) : (word & ~uint256(1));
        vm.prank(GAME);
        coinflip.processCoinflipPayouts(0, word, epoch);
    }

    /// @dev Mint wallet FLIP and self-deposit it (direct — carries draw weight).
    function _selfDeposit(address who, uint256 amount) internal {
        vm.prank(GAME);
        coin.mintForGame_g152734(who, amount);
        vm.prank(who);
        coinflip.playCoinflip(0, amount);
    }

    /// @dev Scan words until the draw's domain hash lands exactly on `target`.
    function _wordForRoll(
        uint24 day,
        uint256 total,
        uint256 target
    ) internal view returns (uint256 word) {
        for (uint256 i; i < 200_000; ++i) {
            word = uint256(keccak256(abi.encode("roll_scan", i)));
            uint256 roll = uint256(
                keccak256(abi.encode(uint256(3), word))
            ) % total;
            if (roll == target) return word;
        }
        revert("no word found for target roll");
    }

    /// @dev Assert the recorded logs carry no BafDrawEntered event.
    function _assertNoDrawEnteredLog() internal {
        bytes32 sig = keccak256("BafDrawEntered(uint24,uint32,uint32,uint96,uint96)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != sig, "no draw entry may be recorded");
        }
    }
}

/// @dev The day-boundary witness on the real protocol: no header store, no fixed day numbers. The
///      real daily request opens the next logical day; a deposit made after it stakes the day after,
///      so it cannot enter the armed day's book. The word then lands and the crank consumes it.
contract BafBoundaryWitness is DeployProtocol {
    address private constant GAME_ADDR = ContractAddresses.GAME;
    address private alice;
    address private bob;

    function setUp() public {
        _deployProtocol();
        alice = makeAddr("draw_alice");
        bob = makeAddr("draw_bob");
        mockVRF.fundSubscription(1, 1_000 ether);
    }

    function _selfDeposit(address who, uint256 amount) private {
        vm.prank(GAME_ADDR);
        coin.mintForGame_g152734(who, amount);
        vm.prank(who);
        coinflip.playCoinflip(0, amount);
    }

    function _requestInFlight() private {
        for (uint256 i; i < 200 && !game.rngLocked(); ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) vm.warp(block.timestamp + 1 days + 1);
        }
        require(game.rngLocked(), "witness: a daily request must be in flight");
    }

    function testEntriesCloseAtTheDayBoundary() public {
        uint24 armed = game.currentDayView_g542950() + 1;
        vm.prank(GAME_ADDR);
        coinflip.armBafDraw(armed);
        _selfDeposit(alice, 100); // stakes the armed day: enters

        vm.warp(block.timestamp + 1 days);
        _requestInFlight();
        assertEq(game.currentDayView_g542950(), armed, "the request opened the armed day");
        vm.recordLogs();
        _selfDeposit(bob, 100_000); // stakes the day after: locked out of the armed day's book

        (, uint96 total, uint32 count) = coinflip.bafDrawInfo();
        assertEq(count, 1, "the boundary closed the book");
        assertEq(total, 100, "no late weight joined");
        bytes32 sig = keccak256("BafDrawEntered(uint24,uint32,uint32,uint96,uint96)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != sig, "no draw entry may be recorded");
        }
        assertEq(
            coinflip.bafDrawWinner(uint256(keccak256("boundary_word"))), game.walletIdOf_g3120(alice),
            "the sole in-window entry still wins"
        );

        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), uint256(keccak256("boundary_fulfil")));
        for (uint256 i; i < 300 && game.rngLocked(); ++i) {
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (!ok) break;
        }
        assertFalse(game.rngLocked(), "the crank consumed the word");
    }
}
