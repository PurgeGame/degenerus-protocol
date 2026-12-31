// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ShareProbe} from "./BoxTicketShare.t.sol";
import {DeployProtocol} from "../fuzz/helpers/DeployProtocol.sol";
import {CrapsPriceLib} from "../../contracts/libraries/CrapsPriceLib.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";

/// FLIP above 5M per box order, or 50M per golden ticket, foil match or FLIP bet, pays whole high-roller passes.
contract FlipWinLimit is DeployProtocol {
    bytes32 private constant OPENED = keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 private constant BOX_PASSES = keccak256("LootBoxCrapsPasses(uint32,uint32,uint32,uint24)");
    bytes32 private constant CREDITED = keccak256("CrapsPassesCredited(uint32,bool,uint256)");
    bytes32 private constant STAKED = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");
    bytes32 private constant RESOLVED = keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
    bytes32 private constant GOLDEN = keccak256("GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)");
    bytes32 private constant SPIN = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
    uint256 private constant HIGH = CrapsPriceLib.HIGH_VALUE;
    uint48 private constant IDX = 1;
    uint8 private constant SYMBOL = 9;
    address private player;
    uint32 private id;
    ShareProbe private probe;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        vm.etch(address(0xCA9001), address(game).code);
        vm.etch(address(game), address(new ShareProbe()).code);
        probe = ShareProbe(payable(address(game)));
        player = makeAddr("flipWinner");
        id = probe.walletId(player);
        vm.deal(address(game), 1_000_000 ether);
        RecyclingState.seedWriteBuffer(address(game), IDX);
        probe.setFuture(700 ether);
    }

    struct Seen { uint256 rolled; uint256 staked; uint256 boxHigh; uint256 credited; uint256 paid; uint256 wins; uint256 bets; uint256 golden; }

    function _read(Vm.Log[] memory logs, uint256 most) private view returns (Seen memory s) {
        for (uint256 i; i < logs.length; ++i) {
            bytes32 t = logs[i].topics[0];
            if (t == OPENED) (,,, s.rolled,) = abi.decode(logs[i].data, (uint256, uint24, uint256, uint256, bool));
            else if (t == BOX_PASSES) (, s.boxHigh,) = abi.decode(logs[i].data, (uint256, uint256, uint256));
            else if (t == STAKED && uint256(logs[i].topics[1]) == id) { (uint256 a,) = abi.decode(logs[i].data, (uint256, uint256)); s.staked += a; }
            else if (t == CREDITED && uint256(logs[i].topics[1]) == id) { (bool h, uint256 n) = abi.decode(logs[i].data, (bool, uint256)); if (h) s.credited += n; }
            else if (t == GOLDEN) (,,,,, s.golden,) = abi.decode(logs[i].data, (uint8, uint8, bool, uint256, uint256, uint256, uint256));
            else if (t == RESOLVED) {
                (uint256 p,,) = abi.decode(logs[i].data, (uint256, uint32, bytes));
                ++s.bets;
                s.paid += p;
                if (p != 0) ++s.wins;
                assertLt(p, most + HIGH, "a bet pays at most the limit and less than one pass more");
            }
        }
    }

    function test_BoxFlipLimit() public {
        uint256[4] memory size = [uint256(1 ether), 60 ether, 2_000 ether, 500_000 ether];
        for (uint256 k; k < 4; ++k) {
            uint256 most; uint256 n; uint256 limited;
            for (uint256 w = 1; n < 25; ++w) {
                if (uint16(uint256(keccak256(abi.encode(uint256(16), w))) >> 40) % 20 != 14) continue;
                ++n;
                uint256 snap = vm.snapshotState();
                vm.recordLogs();
                probe.dispatch(address(lootboxModule), abi.encodeWithSelector(bytes4(keccak256("resolveLootboxDirect(uint32,uint256,uint256,uint16,uint256)")), id, size[k], w, uint16(100), uint256(0)));
                Seen memory s = _read(vm.getRecordedLogs(), type(uint128).max);
                vm.revertToState(snap);
                if (s.rolled <= 5_000_000) {
                    assertEq(s.staked, s.rolled, "below the limit it is all FLIP");
                    assertEq(s.boxHigh, 0, "and no passes");
                } else {
                    assertEq(s.boxHigh, (s.rolled - 5_000_000) / HIGH, "whole passes for the rest");
                    assertEq(s.staked + s.boxHigh * HIGH, s.rolled, "nothing lost");
                    ++limited;
                }
                if (s.staked > most) most = s.staked;
            }
            emit log_named_uint("box, ETH", size[k] / 1 ether);
            emit log_named_uint("  FLIP rolls above the limit, of 25", limited);
            emit log_named_uint("  most FLIP paid", most);
        }
    }

    function _bets(uint256 count, uint128 stake) private returns (Seen memory s, uint256 minted, uint256 used) {
        vm.prank(address(game));
        coin.mintForGame_g152734(player, count * stake);
        for (uint256 i; i < count; ++i) { vm.prank(player); game.betDegenerette(0, 1, stake, 1, SYMBOL); }
        uint256 word;
        for (uint256 k;; ++k) {
            word = uint256(keccak256(abi.encodePacked("flip_limit", k)));
            (uint8 sc,) = Ref.score(Ref.player(word, SYMBOL, 0), Ref.house(word, 0));
            if (sc == 6) break;
        }
        RecyclingState.seedWord(address(game), IDX, bytes32(word));
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
        vm.store(address(game), bytes32(0), bytes32(slot0));
        uint256 before = coin.balanceOf(player);
        vm.recordLogs();
        uint256 a = gasleft();
        game.mineRun{gas: 90_000_000}(0);
        used = a - gasleft();
        s = _read(vm.getRecordedLogs(), 50_000_000);
        minted = coin.balanceOf(player) - before;
    }

    function test_FlipBetLimit() public {
        (Seen memory s, uint256 minted, uint256 used) = _bets(8, 1_000_000);
        assertEq(s.bets, 8);
        assertGt(s.wins, 0, "some bets survive");
        assertEq(minted, s.paid, "the event says what was minted");
        assertGe(s.paid, s.wins * 50_000_000, "each win pays the full limit");
        assertGt(s.credited, s.wins * 200, "and passes for the rest");
        emit log_named_uint("wins of 8", s.wins);
        emit log_named_uint("FLIP a win before the limit", (s.paid + s.credited * HIGH) / s.wins);
        emit log_named_uint("GAS 8 bets, limited", used);
    }

    function test_FlipBetBelowLimit() public {
        (Seen memory s, uint256 minted, uint256 used) = _bets(8, 100_000);
        assertGt(s.wins, 0);
        assertEq(minted, s.paid);
        assertEq(s.credited, 0, "no passes below the limit");
        emit log_named_uint("GAS 8 bets, below the limit", used);
    }

    function test_GoldenTicketLimit() public {
        uint256[3] memory pools = [uint256(700 ether), 6_000 ether, 1_000_000 ether];
        for (uint256 k; k < 3; ++k) {
            uint256 snap = vm.snapshotState();
            probe.setFuture(pools[k]);
            vm.recordLogs();
            uint256 g = probe.dispatch(address(jackpotDrawModule), abi.encodeWithSignature("payGoldenTicket(uint32,uint24,uint8,uint8,bool)", id, uint24(1), uint8(0), uint8(4), true));
            Seen memory s = _read(vm.getRecordedLogs(), type(uint128).max);
            assertEq(s.staked, s.golden, "the event says what was paid");
            assertLt(s.golden, 50_000_000 + HIGH);
            if (s.credited != 0) assertGe(s.golden, 50_000_000);
            emit log_named_uint("futurepool, ETH", pools[k] / 1 ether);
            emit log_named_uint("  FLIP", s.golden);
            emit log_named_uint("  high-roller passes", s.credited);
            emit log_named_uint("  GAS", g);
            vm.revertToState(snap);
        }
    }

    /// The same bets at a tenth of the stake stay under the limit, so ten times what they pay is what
    /// the limited bets won: FLIP plus passes add up to it.
    function test_LimitedFlipBetsLoseNothing() public {
        uint256 snap = vm.snapshotState();
        (Seen memory small,,) = _bets(8, 100_000);
        vm.revertToState(snap);
        (Seen memory big,,) = _bets(8, 1_000_000);
        assertEq(big.wins, small.wins, "the stake never changes the outcome");
        assertEq(small.credited, 0, "the small bets stay under the limit");
        assertGt(big.credited, 0, "the big bets pass it");
        assertApproxEqAbs(big.paid + big.credited * HIGH, small.paid * 10, big.wins * 1_100,
            "FLIP and passes add up to the win");
    }

    function test_GoldenTicketLosesNothing() public {
        uint256[3] memory pools = [uint256(700 ether), 6_000 ether, 1_000_000 ether];
        uint256 unit;
        for (uint256 k; k < 3; ++k) {
            uint256 snap = vm.snapshotState();
            probe.setFuture(pools[k]);
            vm.recordLogs();
            probe.dispatch(address(jackpotDrawModule),
                abi.encodeWithSignature("payGoldenTicket(uint32,uint24,uint8,uint8,bool)", id, uint24(1), uint8(0), uint8(4), true));
            Seen memory s = _read(vm.getRecordedLogs(), type(uint128).max);
            vm.revertToState(snap);
            uint256 perEth = (s.golden + s.credited * HIGH) * 1 ether / pools[k];
            if (k == 0) unit = perEth;
            else assertApproxEqRel(perEth, unit, 0.01 ether, "the whole award follows the pool, whatever is paid in passes");
        }
    }

    /// Orders of twelve boxes: every FLIP roll of the order counts toward one 5M limit, and what is
    /// above it comes back as passes to the FLIP.
    /// @notice A foil match with all four doubles stakes 80M FLIP over three spins. What a claim wins above
    ///         50M is paid in whole high passes, also where the win is more than one coinflip day can hold.
    function test_FoilMatchFlipLimit() public {
        uint256 day = game.currentDayView_g542950();
        uint256 lvl = 1;
        uint32 board = 0xC9824100;
        uint256 record = (uint256(1) << 255) | (lvl << 208) | (uint256(305) << 40) | (day - 1);
        for (uint256 line; line < 4; ++line) record |= uint256(board) << (56 + 32 * line);
        vm.store(address(game), keccak256(abi.encode(uint256(id), GameSlots.FOIL_RECORD + (lvl & 3))), bytes32(record));
        uint256 below;
        uint256 limited;
        uint256 huge;
        uint256 snap = vm.snapshotState();
        for (uint256 k; k < 6_000 && (limited < 40 || huge == 0); ++k) {
            uint256 entropy = uint128(uint256(keccak256(abi.encode("foil", k))));
            // Only claims that roll the FLIP currency.
            uint256 currency = uint256(EntropyLib.hash3(RngTags.FOIL_CURRENCY, entropy, uint256(id) << 8)) % 100;
            if (currency < 40 || currency >= 80) continue;
            uint256 draw = (day << 217) | (uint256(1) << 216) | (entropy << 88) | (lvl << 64) | board;
            vm.store(address(game), bytes32(GameSlots.DAILY_FOIL_DRAW + (day & 1)), bytes32(draw));
            vm.recordLogs();
            game.claimFoilMatch(id, uint24(day), 0);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            Seen memory s = _read(logs, 0);
            uint256 won = _flipSpinWin(logs);
            vm.revertToState(snap);
            if (won <= 50_000_000) {
                assertEq(s.staked, won, "below the limit it is all FLIP");
                assertEq(s.credited, 0, "and no passes");
                if (won != 0) ++below;
                continue;
            }
            assertEq(s.credited, (won - 50_000_000) / HIGH, "whole passes for the rest");
            assertEq(s.staked + s.credited * HIGH, won, "nothing lost");
            ++limited;
            if (won > type(uint32).max) ++huge;
        }
        emit log_named_uint("FLIP wins below the limit", below);
        emit log_named_uint("limited", limited);
        emit log_named_uint("larger than a coinflip day holds", huge);
        assertGt(below, 0, "some wins stay below the limit");
        assertGe(limited, 40, "the limit applied");
        assertGt(huge, 0, "a win above the coinflip day's cap is paid in full");
    }

    /// @dev What the claim's FLIP spins won before the limit.
    function _flipSpinWin(Vm.Log[] memory logs) private pure returns (uint256 won) {
        uint256 spins;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != SPIN) continue;
            ++spins;
            (,, won,) = abi.decode(logs[i].data, (uint64, uint256, uint256, uint256));
        }
        assertEq(spins, 1, "one FLIP spin chain per claim");
    }

    function test_OrderFlipLimitAddsEveryRoll() public {
        uint256 limited;
        uint256 full;
        for (uint256 w = 1; limited < 12 || full < 4; ++w) {
            uint256 root = EntropyLib.hash3(20, w, 0);
            bool flips;
            bool other;
            for (uint256 i = 1; i <= 12; ++i) {
                uint256 roll = uint16(EntropyLib.hash3(19, root, i) >> 40) % 20;
                if (roll == 14 || roll == 17 || roll == 18) flips = true;
                if (roll == 15 || roll == 16 || roll == 19) other = true; // rolled passes, nested boxes
            }
            if (!flips || other) continue;
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            probe.dispatch(address(lootboxModule), abi.encodeWithSignature(
                "resolveHumanBoxOrder(uint48,uint256,uint256,uint256,uint24)", uint48(0), uint256(0),
                BoxOrderLib.boEntry(id, 25_000, 0, 0, 12, false), w, uint24(1)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            vm.revertToState(snap);
            uint256 won;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].topics[0] == OPENED) {
                    (,,, uint256 f,) = abi.decode(logs[i].data, (uint256, uint24, uint256, uint256, bool));
                    won += f;
                } else if (logs[i].topics[0] == keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)")) {
                    (uint256 betId,, uint256 payout,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
                    if ((betId >> 60) & 7 == 1) won += payout;
                }
            }
            Seen memory s = _read(logs, type(uint128).max);
            if (won <= 5_000_000) {
                assertEq(s.staked, won, "all of it FLIP");
                assertEq(s.boxHigh, 0, "no passes");
                ++full;
            } else {
                assertEq(s.boxHigh, (won - 5_000_000) / HIGH, "whole passes for what is above");
                assertEq(s.staked + s.boxHigh * HIGH, won, "nothing lost");
                ++limited;
            }
        }
    }
}
