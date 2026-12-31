// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {KeeperResolveBetWorstCaseGas} from "./KeeperResolveBetWorstCaseGas.t.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {EntropyLib} from "../../contracts/libraries/EntropyLib.sol";
import {RngTags} from "../../contracts/libraries/RngTags.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";
import {GameSlots} from "../helpers/GameSlots.sol";
import {PessimalRaise} from "../helpers/PessimalRaise.sol";
import {MineFlipGasBounds as GasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";

/// @title BoxLimitBetGas -- cold bets that hit the box ticket limit or the FLIP win limit.
/// @notice A limited win box rolls tickets AND a second outcome, so it writes a ticket queue and
///         a reward lane where one box used to write one of them. Each measured stage is held to
///         the admission the engine charges, on Osaka and re-priced for Glamsterdam.
contract BoxLimitBetGas is KeeperResolveBetWorstCaseGas {
    uint48 private constant IDX = 1;
    uint8 private constant SYMBOL = 3;

    /// One win box per second outcome (8..18) and per near/far target, each from the same cold state.
    function test_LimitedWinBoxesFitTheirBet() public {
        address who = makeAddr("limitedBoxWinner");
        vm.deal(who, 100_000 ether);
        uint256 base = vm.snapshotState();
        uint256 seen;
        uint256 worst;
        uint256 worstWord;
        for (uint256 k; k < 400_000 && seen != 0x3FFFFF; ++k) {
            uint256 word = uint256(keccak256(abi.encode("limited box", k)));
            uint256 kind = _kind(word);
            if (kind == 99 || (seen >> kind) & 1 == 1) continue;
            seen |= uint256(1) << kind;
            uint256 used = _run(who, word);
            emit log_named_uint(string.concat("second outcome ", vm.toString(8 + kind % 11), kind > 10 ? " far" : " near"), used);
            if (used > worst) (worst, worstWord) = (used, word);
            vm.revertToState(base);
        }
        assertEq(seen, 0x3FFFFF, "every second outcome, near and far");
        uint256 bound = _ethStageBound(1, 0);
        emit log_named_uint("WORST cold Osaka stage", worst);
        emit log_named_uint("declared", bound);
        assertLe(worst, bound, "limited win box stays inside its bet's admission");
        _run(who, worstWord);
        _assertGlamsterdam(preRun, bound, "limited_win_box");
    }

    uint256 private preRun;

    function _run(address who, uint256 word) private returns (uint256 stage) {
        vm.prank(who);
        game.betDegenerette{value: 2_000 ether}(0, 0, 2_000 ether, 1, SYMBOL);
        _setFuturePool(200 ether);
        _injectLootboxRngWord(IDX, word);
        _advanceActiveIndexPast(IDX);
        preRun = vm.snapshotState();
        (, stage) = _crankResolve();
    }

    /// 0..10: second outcome 8..18 near, 11..21 the same far, 99: no limited ticket box.
    function _kind(uint256 word) private pure returns (uint256) {
        (uint8 s,) = Ref.score(Ref.player(word, SYMBOL, 0), Ref.house(word, 0));
        if (s < 5 || s > 6) return 99;
        uint256 seed = EntropyLib.hash2(RngTags.BOX_DIRECT, EntropyLib.hash3(RngTags.BET_BOX, word, 1));
        uint256 roll = uint16(seed >> 40) % 20;
        if (roll >= 8 && roll != 19) return 99;
        uint256 second = uint16(EntropyLib.hash2(RngTags.BOX_REST, seed) >> 40) % 11;
        return uint16(seed) % 100 < 25 ? second + 11 : second;
    }

    /// 15 FLIP spins whose surviving total passes the limit, so the bet also banks passes.
    function test_LimitedFlipBetFitsItsAdmission() public {
        address who = makeAddr("limitedFlipWinner");
        vm.prank(address(game));
        coin.mintForGame_g152734(who, 300_000_000);
        for (uint256 k;; ++k) {
            uint256 word = uint256(keccak256(abi.encode("limited flip", k)));
            uint256 paying;
            for (uint8 i; i < MAX_SPINS_FLIP; ++i) {
                (uint8 s,) = Ref.score(Ref.player(word, SYMBOL, i), Ref.house(word, i));
                if (s >= 3) ++paying;
            }
            if (paying < 9 || EntropyLib.hash3(RngTags.BET_SURVIVAL, word, 1) & 1 == 0) continue;
            vm.prank(who);
            game.betDegenerette(0, 1, 15_000_000, MAX_SPINS_FLIP, SYMBOL);
            _injectLootboxRngWord(IDX, word);
            _advanceActiveIndexPast(IDX);
            uint256 pre = vm.snapshotState();
            (, uint256 stage) = _crankResolve();
            uint256 bound = _betBound(1, MAX_SPINS_FLIP, 0) + 350_000; // tail and engine boundary
            emit log_named_uint("limited FLIP bet, cold Osaka stage", stage);
            emit log_named_uint("declared", bound);
            assertGe(coin.balanceOf(who), 50_000_000, "the limit applied");
            assertLe(stage, bound, "limited FLIP bet stays inside its admission");
            _assertGlamsterdam(pre, bound, "limited_flip_bet");
            return;
        }
    }

    // ---- The dearest single bets, forced ----

    /// @dev A bet is admitted on its own bound plus the tail. Its work also pays the owner before it.
    struct Stage {
        uint256 total;
        uint256 pessimal;
    }

    function _word(uint256 k) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(uint256(0xB0C5), k)));
    }

    /// @dev Rewrites queued bet `betId`: activity score, record flag and, when `noStake`, a zero stake.
    function _rewriteBet(uint256 betId, uint256 activity, bool flag, bool noStake) private {
        bytes32 slot = bytes32(uint256(keccak256(abi.encode(uint256(GameSlots.DEGENERETTE_QUEUE) + IDX))) + (betId - 1) / 2);
        uint256 shift = ((betId - 1) & 1) * 128;
        uint256 word = uint256(vm.load(address(game), slot));
        uint256 bet = uint128(word >> shift);
        bet = (bet & ~(uint256(0xFFFF) << 44) & ~(uint256(1) << 43)) | (activity << 44) | (flag ? uint256(1) << 43 : 0);
        if (noStake) bet &= ~(uint256(type(uint64).max) << 60);
        vm.store(address(game), slot, bytes32((word & ~(uint256(type(uint128).max) << shift)) | (bet << shift)));
    }

    function _setReadCount(uint256 count) private {
        uint256 shift = GameSlots.DEGENERETTE_READ_COUNT_OFFSET * 8;
        uint256 word = uint256(vm.load(address(game), bytes32(GameSlots.DEGENERETTE_READ_COUNT)));
        vm.store(address(game), bytes32(GameSlots.DEGENERETTE_READ_COUNT),
            bytes32((word & ~(uint256(type(uint32).max) << shift)) | (count << shift)));
    }

    /// @dev The whole Degenerette stage of `count` bets less an empty queue's, Glamsterdam without a reservoir.
    function _stage(uint256 count) private returns (Stage memory s) {
        uint256 snap = vm.snapshotState();
        _setReadCount(0);
        Glam memory base = this.glamsterdamRun();
        vm.revertToState(snap);
        _setReadCount(count);
        Glam memory full = this.glamsterdamRun();
        vm.revertToState(snap);
        s.total = full.exec + full.state - base.exec - base.state;
        PessimalRaise.Raise memory w = PessimalRaise.minus(full.w, base.w);
        s.pessimal = s.total + (w.first > w.steady ? w.first : w.steady);
    }

    /// @dev Six wallets already wait on every far level, so the next one opens a new data word and
    ///      rewrites the header: the dearest append.
    function _sixWaiting() private {
        uint256 level = uint24(uint256(vm.load(address(game), bytes32(GameSlots.LEVEL))) >> (GameSlots.LEVEL_OFFSET * 8));
        for (uint256 lvl = level + 2; lvl <= level + 99; ++lvl) {
            uint256 header = 6 | (lvl << 32);
            for (uint256 i; i < 6; ++i) header |= uint256(1) << (56 + 32 * i);
            vm.store(address(game), keccak256(abi.encode(0x400001 + (lvl - 1) % 100, uint256(GameSlots.TICKET_QUEUE))),
                bytes32(header));
        }
    }

    function _seal(uint256 word) private {
        _injectLootboxRngWord(IDX, word);
        _advanceActiveIndexPast(IDX);
    }

    /// @dev The owner whose two wins, FLIP and ETH, the next owner's bet has to pay out: a fresh FLIP
    ///      balance and a fresh ETH claim. Score 3 pays its ETH in full and opens no box.
    function _twoWinsFirst(address first, uint8 symbol) private {
        vm.startPrank(first);
        game.betDegenerette(0, 1, 1_000_000, 1, symbol);
        game.betDegenerette{value: 1 ether}(0, 0, 1 ether, 1, symbol);
        vm.stopPrank();
        _rewriteBet(1, 0, false, false);
        _rewriteBet(2, 0, false, false);
    }

    /// @dev Runs the whole stage for real: the first owner got both payments and `who` got a win.
    function _assertBothPaid(address first, address who, bool boxed) private {
        uint256 claim = game.claimableWinningsOf(first);
        game.mineRun(0);
        assertGt(coin.balanceOf(first), 0, "the owner before won FLIP");
        assertGt(game.claimableWinningsOf(first), claim, "and ETH");
        if (boxed) assertGt(game.claimableWinningsOf(who), 0, "the dear ETH bet won");
        else assertGe(coin.balanceOf(who), 50_000_000, "the dear FLIP bet passes the limit");
    }

    /// A one-spin ETH bet scoring 7 or more behind another owner's FLIP win and ETH win. It pays that
    /// owner both, takes the sDGNRS award, rolls tickets on a fresh level and a FLIP second outcome
    /// above the box limit (stake, day pass and banked passes), draws a boon and credits a fresh referrer.
    function test_DearestEthBetFitsItsAdmission() public {
        uint256[8] memory k = [uint256(80_357), 99_900, 253_303, 430_733, 98_994, 141_031, 275_537, 342_560];
        uint8[8] memory eth = [1, 23, 21, 17, 22, 8, 7, 9];
        uint8[8] memory flip = [0, 4, 0, 2, 1, 0, 2, 0];
        address first = makeAddr("dearestFirst");
        address who = makeAddr("dearestWho");
        address referrer = makeAddr("dearestReferrer");
        vm.prank(referrer);
        affiliate.createAffiliateCode("DEAREST", 0);
        vm.prank(who);
        affiliate.referPlayer("DEAREST");
        vm.prank(address(game));
        coin.mintForGame_g152734(first, 1_000_000);
        vm.deal(first, 1 ether);
        vm.deal(who, 100_000 ether);
        uint256 base = vm.snapshotState();
        Stage memory worst;
        for (uint256 i; i < 8; ++i) {
            _twoWinsFirst(first, flip[i]);
            vm.prank(who);
            game.betDegenerette{value: 2_000 ether}(0, 0, 2_000 ether, 1, eth[i]);
            _rewriteBet(3, 305, false, false);
            _setFuturePool(200 ether);
            _sixWaiting();
            _seal(_word(k[i]));
            Stage memory s = _stage(3);
            emit log_named_uint("round", k[i]);
            emit log_named_uint("  stage, three bets", s.total);
            emit log_named_uint("  stage, three bets, pessimal", s.pessimal);
            if (s.total > worst.total) worst.total = s.total;
            if (s.pessimal > worst.pessimal) worst.pessimal = s.pessimal;
            _assertBothPaid(first, who, true);
            vm.revertToState(base);
        }
        uint256 bound = _betBound(0, 1, 0) + GasBounds.DEGENERETTE_TAIL_GAS;
        emit log_named_uint("WORST", worst.total);
        emit log_named_uint("WORST pessimal", worst.pessimal);
        emit log_named_uint("declared with tail", bound);
        assertLe(worst.pessimal, bound, "the dearest ETH bet stays inside its own admission");
    }

    /// A limited FLIP win behind another owner's FLIP win and ETH win: two fresh FLIP balances, a fresh
    /// ETH claim and fresh banked passes.
    function test_DearestFlipBetFitsItsAdmission() public {
        address first = makeAddr("dearestFirst");
        address who = makeAddr("dearestWho");
        vm.startPrank(address(game));
        coin.mintForGame_g152734(first, 1_000_000);
        coin.mintForGame_g152734(who, 400_000_000);
        vm.stopPrank();
        vm.deal(first, 1 ether);
        uint256 word;
        uint8 symbol = 24;
        for (uint256 i; symbol == 24; ++i) {
            word = _word(i);
            (uint8 s,) = Ref.score(Ref.player(word, SYMBOL, 0), Ref.house(word, 0));
            if (s < 4 || EntropyLib.hash3(RngTags.BET_SURVIVAL, word, 1) & 1 == 0
                || EntropyLib.hash3(RngTags.BET_SURVIVAL, word, 3) & 1 == 0) continue;
            for (symbol = 0; symbol < 24; ++symbol) {
                (s,) = Ref.score(Ref.player(word, symbol, 0), Ref.house(word, 0));
                if (s == 3) break;
            }
        }
        _twoWinsFirst(first, symbol);
        vm.prank(who);
        game.betDegenerette(0, 1, 400_000_000, 1, SYMBOL);
        _rewriteBet(3, 305, false, false);
        _seal(word);
        Stage memory all = _stage(3);
        _assertBothPaid(first, who, false);
        uint256 bound = _betBound(1, 1, 0) + GasBounds.DEGENERETTE_TAIL_GAS;
        emit log_named_uint("WORST", all.total);
        emit log_named_uint("WORST pessimal", all.pessimal);
        emit log_named_uint("declared with tail", bound);
        assertLe(all.pessimal, bound, "the dearest FLIP bet stays inside its own admission");
    }

    /// The biggest-spin bounty whose chain passes the FLIP win limit: a fresh balance and banked passes.
    function test_DearestRecordBountyFitsItsAdmission() public {
        address who = makeAddr("dearestWho");
        vm.deal(who, 1 ether);
        uint256 worst;
        uint256 worstPessimal;
        uint256[3] memory k = [uint256(990_546), 976_188, 938_029];
        uint256 base = vm.snapshotState();
        for (uint256 i; i < 3; ++i) {
            vm.prank(who);
            game.betDegenerette{value: 0.01 ether}(0, 0, 0.01 ether, 1, SYMBOL);
            vm.store(address(game), keccak256(abi.encode((uint256(IDX) << 64) | 1, GameSlots.DEGENERETTE_RECORD_BOUNTY)),
                bytes32(uint256(20_000_000)));
            _seal(_word(k[i]));
            _rewriteBet(1, 305, false, false);
            Stage memory plain = _stage(1);
            _rewriteBet(1, 305, true, false);
            Stage memory flagged = _stage(1);
            if (flagged.total - plain.total > worst) worst = flagged.total - plain.total;
            if (flagged.pessimal - plain.pessimal > worstPessimal) worstPessimal = flagged.pessimal - plain.pessimal;
            uint256 before = coin.balanceOf(who);
            game.mineRun(0);
            uint256 paid = coin.balanceOf(who) - before;
            assertGe(paid, 50_000_000, "the chain passes the limit");
            assertLt(paid, 50_000_000 + 520_800, "and pays at most the limit and less than one pass more");
            vm.revertToState(base);
        }
        emit log_named_uint("WORST", worst);
        emit log_named_uint("WORST pessimal", worstPessimal);
        emit log_named_uint("declared", GasBounds.DEGENERETTE_RECORD_GAS);
        assertLe(worstPessimal, GasBounds.DEGENERETTE_RECORD_GAS, "the dearest bounty stays inside its admission");
    }
}
