// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {CoinflipCore} from "../../contracts/modules/CoinflipCore.sol";

import {CoinflipStorage} from "../helpers/CoinflipStorage.sol";
import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {Coinflip} from "../../contracts/Coinflip.sol";
import {CoinflipStakeSetter} from "../helpers/CoinflipStakeSetter.sol";
import {CoinflipCopy} from "../helpers/CoinflipCopy.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameTimeLib} from "../../contracts/libraries/GameTimeLib.sol";

/// @dev Exposes the stake codec for lane-level checks. Deployed off the pinned address, so it
///      shares nothing with the protocol fixture.
contract CoinflipCodecHarness is CoinflipStakeSetter {
    function setStake(uint24 day, uint32 p, uint256 weiAmount) external returns (uint256) {
        return _setFlipStake(day, p, weiAmount);
    }

    function stake(uint24 day, uint32 p) external view returns (uint256) {
        return _flipStake(day, p);
    }

    function word(uint24 key, uint32 p) external view returns (uint256) {
        return _flipStakePage(key, p);
    }
}

/// @title CoinflipPackedStake — seven whole-FLIP uint32 lanes per tagged stake word
/// @notice Pins the stake codec (page = day / 7, lane = (day % 7) * 32, whole FLIP) and the
///         accounting rules every stake-writing route follows: whole-FLIP flooring once per
///         addition, saturation at the per-player-day cap for automatic credits, a dedicated
///         revert for manual deposits over the cap, and CoinflipStakeUpdated reporting the
///         stake actually accepted.
contract CoinflipPackedStake is DeployProtocol {
    address internal constant GAME = ContractAddresses.GAME;
    address internal constant COIN = ContractAddresses.COIN;
    address internal constant VAULT = ContractAddresses.VAULT;
    address internal constant SDGNRS = ContractAddresses.SDGNRS;

    uint256 internal constant UNIT = 1;
    uint256 internal constant LANE_MAX = type(uint32).max;
    uint256 internal constant CAP = LANE_MAX * UNIT;
    uint256 internal constant SEED = 200_000;
    bytes32 internal constant STAKE_SIG = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");

    CoinflipCodecHarness internal codec;
    address internal player;
    address internal operator;
    address internal gifter;
    uint32 internal playerId;

    function setUp() public {
        _deployProtocol();
        CoinflipCopy.admit();
        codec = new CoinflipCodecHarness();
        player = makeAddr("packed_player");
        operator = makeAddr("packed_operator");
        gifter = makeAddr("packed_gifter");
        playerId = _giveWalletId(player);
        vm.prank(player);
        game.setOperatorApproval(0, operator, true);
        _warpToDay(2);
    }

    function _warpToDay(uint24 d) internal {
        _setRequestedFixtureDay(d);
        vm.warp((uint256(d - 1) + ContractAddresses.DEPLOY_DAY_BOUNDARY) * 1 days + 82_620 + 1);
    }

    function _targetDay() internal view returns (uint24) {
        return game.currentDayView_g542950() + 1;
    }

    /// @dev Raw lane read against the production contract: slot 0, wallet ring of tagged seven-day pages.
    function _rawStake(uint24 day, address p) internal view returns (uint256) {
        return CoinflipStorage.read(address(coinflip), game.walletIdOf_g3120(p), day);
    }

    function _whole(uint256 x) internal pure returns (uint256) {
        return (x / UNIT) * UNIT;
    }

    function _mint(address to, uint256 amount) internal {
        vm.prank(GAME);
        coin.mintForGame_g152734(to, amount);
    }

    function _credit(address p, uint256 amount) internal {
        uint32 id = _giveWalletId(p);
        vm.prank(GAME);
        coinflip.creditFlip_g317(id, amount);
    }

    /// @dev The single CoinflipStakeUpdated for `p` in the recorded logs.
    function _stakeEvent(Vm.Log[] memory logs, address p) internal returns (uint24 day, uint256 amount, uint256 total) {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(coinflip) && logs[i].topics[0] == STAKE_SIG
                    && uint32(uint256(logs[i].topics[1])) == game.walletIdOf_g3120(p)
            ) {
                day = uint24(uint256(logs[i].topics[2]));
                (amount, total) = abi.decode(logs[i].data, (uint256, uint256));
                ++seen;
            }
        }
        assertEq(seen, 1, "exactly one stake event for the player");
    }

    // =====================================================================
    //                           1. CODEC
    // =====================================================================

    function test_SevenLanesPerWordWithSlotBoundaries() public {
        uint32 p = 0xA11CE;
        for (uint24 d = 14; d < 28; ++d) codec.setStake(d, p, d);
        for (uint24 d = 14; d < 28; ++d) assertEq(codec.stake(d, p), d);
        uint256 expected2 = uint256(3) << 224;
        uint256 expected3 = uint256(4) << 224;
        for (uint256 i; i < 7; ++i) {
            expected2 |= (14 + i) << (i * 32);
            expected3 |= (21 + i) << (i * 32);
        }
        assertEq(codec.word(2, p), expected2);
        assertEq(codec.word(3, p), expected3);
        assertEq(codec.stake(13, p), 0);
        assertEq(codec.stake(28, p), 0);
        codec.setStake(19, p, 0);
        for (uint24 d = 14; d < 21; ++d) assertEq(codec.stake(d, p), d == 19 ? 0 : d);
        assertEq(uint24(codec.word(2, p) >> 224), 3, "tag retained");
    }

    function test_WritePreservesWholeFlipAndSaturates() public {
        uint32 p = 0xB0B;
        assertEq(codec.setStake(9, p, 1234), 1234, "write returns the stored whole FLIP");
        assertEq(codec.stake(9, p), 1234);
        assertEq(codec.setStake(9, p, 0), 0, "zero clears the lane");
        assertEq(codec.setStake(9, p, CAP), CAP, "the lane holds exactly type(uint32).max FLIP");
        assertEq(codec.setStake(9, p, CAP + UNIT), CAP, "one FLIP over the cap saturates");
        assertEq(codec.setStake(9, p, type(uint256).max), CAP, "an oversized input saturates");
        assertEq(codec.stake(8, p), 0, "the saturated lane spilled nowhere below");
        assertEq(codec.stake(10, p), 0, "the saturated lane spilled nowhere above");
    }

    function testFuzz_WriteTouchesOnlyItsOwnLaneAndPlayer(
        uint24 day,
        uint256 amount,
        uint24 otherDay,
        uint32 otherPlayer,
        uint256 otherAmount
    ) public {
        uint32 pid = _giveWalletId(player);
        vm.assume(otherPlayer != pid);
        vm.assume(day != otherDay);
        codec.setStake(otherDay, pid, otherAmount);
        codec.setStake(day, otherPlayer, otherAmount);
        uint256 expectedOtherDay = codec.stake(otherDay, pid);
        uint256 expectedOtherPlayer = codec.stake(day, otherPlayer);

        uint256 stored = codec.setStake(day, pid, amount);
        uint256 expected = amount / UNIT > LANE_MAX ? CAP : _whole(amount);
        assertEq(stored, expected, "stored = min(floor(amount), cap)");
        assertEq(codec.stake(day, pid), expected);
        assertEq(codec.stake(otherDay, pid), expectedOtherDay, "another day of the same player is untouched");
        assertEq(codec.stake(day, otherPlayer), expectedOtherPlayer, "the same day of another player is untouched");
        // Every lane except the written one is unchanged.
        for (uint24 i; i < 7; ++i) {
            uint256 siblingWide = uint256(day / 7) * 7 + i;
            if (siblingWide > type(uint24).max) continue;
            uint24 sibling = uint24(siblingWide);
            if (sibling == day) continue;
            if (sibling == otherDay) continue;
            assertEq(codec.stake(sibling, pid), 0, "sibling lane stays zero");
        }
    }

    // =====================================================================
    //                 2. AUTOMATIC CREDITS: floor + saturate
    // =====================================================================

    function test_IntegerCreditsPreserveUnitsWithExactEvents() public {
        uint24 day = _targetDay();
        vm.recordLogs();
        _credit(player, 1);
        (uint24 d, uint256 amount, uint256 total) = _stakeEvent(vm.getRecordedLogs(), player);
        assertEq(d, day);
        assertEq(amount, 1);
        assertEq(total, 1);
        _credit(player, 0);
        assertEq(coinflip.coinflipAmount(player), 1, "zero credit adds nothing");
        vm.recordLogs();
        _credit(player, 1001);
        (, amount, total) = _stakeEvent(vm.getRecordedLogs(), player);
        assertEq(amount, 1001);
        assertEq(total, 1002);
        assertEq(_rawStake(day, player), 1002, "raw lane agrees with the view");
    }

    function test_CreditSaturatesAtTheCapWithPartialAcceptance() public {
        _credit(player, CAP - UNIT);
        assertEq(coinflip.coinflipAmount(player), CAP - UNIT);

        vm.recordLogs();
        _credit(player, 5);
        (, uint256 amount, uint256 total) = _stakeEvent(vm.getRecordedLogs(), player);
        assertEq(amount, UNIT, "only the room left is accepted");
        assertEq(total, CAP);

        vm.recordLogs();
        _credit(player, 5);
        (, amount, total) = _stakeEvent(vm.getRecordedLogs(), player);
        assertEq(amount, 0, "a credit at the cap adds nothing but still reports");
        assertEq(total, CAP);
        assertEq(coinflip.coinflipAmount(player), CAP);
        assertEq(_rawStake(_targetDay() + 1, player), 0, "no spill into the next day");
    }

    function test_BatchAndPairDuplicatesCreditEachLeg() public {
        uint32[] memory players = new uint32[](2);
        uint256[] memory amounts = new uint256[](2);
        players[0] = _giveWalletId(player);
        players[1] = players[0];
        amounts[0] = 1;
        amounts[1] = 1;
        vm.prank(GAME);
        coinflip.creditFlipBatch(players, amounts);
        assertEq(coinflip.coinflipAmount(player), 2, "duplicate batch recipients accumulate both legs");

        vm.recordLogs();
        vm.prank(GAME);
        coinflip.creditFlipPair_g578(players[0], 1, players[0], 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 events;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(coinflip) && logs[i].topics[0] == STAKE_SIG) {
                (uint256 amount, uint256 total) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(amount, 1, "each integer leg adds one token");
                assertEq(total, 3 + events);
                ++events;
            }
        }
        assertEq(events, 2, "both nonzero legs report");
        assertEq(coinflip.coinflipAmount(player), 4);

        // A recipient already at the cap never bricks a batch.
        _credit(player, CAP);
        vm.prank(GAME);
        coinflip.creditFlipBatch(players, amounts);
        assertEq(coinflip.coinflipAmount(player), CAP);
    }

    // =====================================================================
    //                 3. MANUAL DEPOSITS: normalize + cap revert
    // =====================================================================

    function test_SelfDepositSpendsExactIntegerPrincipal() public {
        _mint(player, 200);
        vm.recordLogs();
        vm.prank(player);
        coinflip.playCoinflip(0, 100);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, uint256 amount, uint256 total) = _stakeEvent(logs, player);
        assertEq(coin.balanceOf(player), 100, "only the principal leaves the wallet");
        assertEq(total, _whole(total), "the stake is whole FLIP");
        assertGe(amount, 100, "the normalized principal (plus any quest bonus) is staked");
        bytes32 depositSig = keccak256("CoinflipDeposit(uint32,uint256)");
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(coinflip) && logs[i].topics[0] == depositSig) {
                assertEq(abi.decode(logs[i].data, (uint256)), 100, "CoinflipDeposit reports the funded principal");
                seen = true;
            }
        }
        assertTrue(seen, "CoinflipDeposit emitted");
        assertEq(coinflip.coinflipAmount(player), total);

        vm.prank(player);
        vm.expectRevert(CoinflipCore.AmountLTMin.selector);
        coinflip.playCoinflip(0, 99);
    }

    function test_SelfDepositOverTheCapRevertsAndRollsBack() public {
        _credit(player, CAP - 100_000);
        _mint(player, 200_000);
        vm.prank(player);
        coinflip.playCoinflip(0, 100);
        uint256 stake = coinflip.coinflipAmount(player);
        assertGe(stake, CAP - 100_000 + 100, "a deposit inside the cap is accepted");
        uint256 wallet = coin.balanceOf(player);

        vm.prank(player);
        vm.expectRevert(CoinflipCore.StakeAboveDailyCap.selector);
        coinflip.playCoinflip(0, 100_000);
        assertEq(coin.balanceOf(player), wallet, "the burn rolled back");
        assertEq(coinflip.coinflipAmount(player), stake, "nothing was added");
    }

    function test_RecycleBonusPushingOverTheCapRevertsAndRestoresTheBank() public {
        // Bank a win: the payout is whole FLIP, its 0.75% recycle bonus is what overflows.
        uint256 stake = 10_000;
        _mint(player, stake);
        vm.prank(operator);
        coinflip.playCoinflip(playerId, stake);
        _resolveDay(3, true);
        uint256 payout = coinflip.previewClaimCoinflips(player);
        assertGt(payout, 0, "fixture: a banked win");
        _warpToDay(3);

        // Fill tomorrow's lane so principal fits but principal + bonus does not.
        uint256 fill = CAP - payout - UNIT;
        _mint(gifter, fill);
        vm.prank(gifter);
        coinflip.playCoinflip(playerId, fill);
        assertEq(coinflip.coinflipAmount(player), fill);

        vm.prank(player);
        vm.expectRevert(CoinflipCore.StakeAboveDailyCap.selector);
        coinflip.playCoinflip(0, payout);
        assertEq(coinflip.previewClaimCoinflips(player), payout, "the claimable draw rolled back with the revert");
        assertEq(coinflip.coinflipAmount(player), fill, "nothing was added");
    }

    function test_OperatorAndGiftDepositsOverTheCapRevert() public {
        _credit(player, CAP - 50);
        _mint(player, 100);
        _mint(gifter, 100);

        vm.prank(operator);
        vm.expectRevert(CoinflipCore.StakeAboveDailyCap.selector);
        coinflip.playCoinflip(playerId, 100);

        vm.prank(gifter);
        vm.expectRevert(CoinflipCore.StakeAboveDailyCap.selector);
        coinflip.playCoinflip(playerId, 100);

        assertEq(coin.balanceOf(player), 100);
        assertEq(coin.balanceOf(gifter), 100);
    }

    function test_GiftDepositBelowMinimumIsRejected() public {
        _mint(gifter, 100);
        vm.prank(gifter);
        vm.expectRevert(CoinflipCore.AmountLTMin.selector);
        coinflip.playCoinflip(playerId, 100 - 1);
    }

    // =====================================================================
    //                 4. SEEDS and sDGNRS backing
    // =====================================================================

    function test_ConstructorSeedWritesNoLane() public view {
        for (uint24 d; d <= 24; ++d) {
            assertEq(_rawStake(d, VAULT), 0, "the deploy seed is not stored in a vault lane");
            assertEq(_rawStake(d, SDGNRS), 0, "the deploy seed is not stored in an sDGNRS lane");
        }
        assertEq(coinflip.coinflipAmount(VAULT), SEED, "the deploy window seeds day 3");
        assertEq(coinflip.coinflipAmount(SDGNRS), SEED);
    }

    function test_SeedRidesOnTopOfTheLaneWithoutWritingIt() public {
        uint24 first = _targetDay();
        assertLe(first, 20, "non-vacuous: the target day is inside the deploy window");
        // sDGNRS already holds a stake on a window day.
        _credit(SDGNRS, 5_000);
        assertEq(_rawStake(first, SDGNRS), 5_000, "the lane keeps its stored stake only");
        assertEq(_rawStake(first, VAULT), 0, "no vault lane written");
        assertEq(coinflip.coinflipAmount(SDGNRS), 5_000 + SEED, "the seed adds to the lane");
        assertEq(coinflip.coinflipAmount(VAULT), SEED);

        // A lane at the cap clamps; the seed rides on top of the clamped lane.
        _credit(SDGNRS, type(uint128).max);
        assertEq(_rawStake(first, SDGNRS), CAP);
        assertEq(coinflip.coinflipAmount(SDGNRS), CAP + SEED, "the seed is held outside the lane");
    }

    function test_NoSeedOutsideTheDeployWindow() public {
        _warpToDay(40);
        assertGt(_targetDay(), 20);
        _credit(SDGNRS, 5_000);
        assertEq(coinflip.coinflipAmount(SDGNRS), 5_000, "no seed past day 20");
        assertEq(coinflip.coinflipAmount(VAULT), 0);
    }

    function test_SdgnrsBackingMatchesTheWholeTransfer() public {
        // Day 3 is a deploy-window day: the view carries the seed, the lane and its event do not.
        uint256 before = coinflip.coinflipAmount(SDGNRS);
        assertEq(before, SEED);
        vm.recordLogs();
        vm.prank(COIN);
        coinflip.creditSdgnrsBacking(100);
        (, uint256 amount, uint256 total) = _stakeEvent(vm.getRecordedLogs(), SDGNRS);
        assertEq(amount, 100);
        assertEq(total, 100, "the event reports the stored lane");
        assertEq(coinflip.coinflipAmount(SDGNRS), before + 100);

        // A real transfer into sDGNRS: FLIP removes the full amount from supply.
        _mint(player, 50);
        uint256 supply = coin.totalSupply();
        uint256 stake = coinflip.coinflipAmount(SDGNRS);
        vm.prank(player);
        coin.transfer(SDGNRS, 50);
        assertEq(supply - coin.totalSupply(), 50, "the whole transfer left circulation");
        assertEq(coinflip.coinflipAmount(SDGNRS) - stake, 50, "the full transfer becomes stake");

        // Backing at the cap saturates without reverting FLIP's transfer path.
        _credit(SDGNRS, CAP);
        vm.prank(COIN);
        coinflip.creditSdgnrsBacking(1);
        assertEq(_rawStake(_targetDay(), SDGNRS), CAP, "the stored lane saturates");
        assertEq(coinflip.coinflipAmount(SDGNRS), CAP + SEED, "the seed rides on top of the saturated lane");
    }

    // =====================================================================
    //                 5. Preview/claim agree on packed stakes
    // =====================================================================

    function test_PreviewMatchesClaimAndRetainedLanesCannotReplay() public {
        _mint(player, 1_000);
        vm.prank(player);
        coinflip.playCoinflip(0, 1_000);
        uint256 stakeDay3 = coinflip.coinflipAmount(player);
        _resolveDay(3, true);
        (uint16 r,) = coinflip.getCoinflipDayResult(3);
        uint256 payout = stakeDay3 + (stakeDay3 * uint256(r)) / 100;
        assertEq(coinflip.previewClaimCoinflips(player), payout);
        vm.prank(player);
        assertEq(coinflip.claimCoinflips(0, type(uint256).max), payout, "claim pays the preview");
        assertEq(_rawStake(3, player), stakeDay3, "stake word retained; cursor prevents replay");
        vm.prank(player);
        assertEq(coinflip.claimCoinflips(0, type(uint256).max), 0, "no replay");
    }

    function _resolveDay(uint24 epoch, bool win) internal {
        _warpToDay(epoch);
        uint256 word = uint256(keccak256(abi.encodePacked("packed_word", epoch)));
        word = win ? (word | 1) : (word & ~uint256(1));
        vm.prank(GAME);
        coinflip.processCoinflipPayouts(0, word, epoch);
    }
}
