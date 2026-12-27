// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegeneretteQueue as DQ} from "../helpers/DegeneretteQueue.sol";
import {DegeneretteReference as Ref} from "../helpers/DegeneretteReference.sol";
import {Vm} from "forge-std/Vm.sol";
import {PriceLookupLib} from "../../contracts/libraries/PriceLookupLib.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {MineFlipGasBounds} from "../../contracts/libraries/MineFlipGasBounds.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title KeeperFaucetResistance -- Faucet bounds on the permissionless miner reward
///        (`game.mineRun(0)`, including the queued-bet sweep):
///        (1) the purchase-gate (an item must already be a real, purchased, RNG-ready bet/box/stamp),
///        (2) the reward: the measured gas above an unpaid first `MineFlipGas.MIN_REWARDED_GAS`,
///            x min(basefee, cap) x (0.3x + 0.45x per 30 minutes, x2 pass, x2 lock), in FLIP at the
///            ticket price (`GameMiner._mineFlip` / `_minerRewardTerms`), and
///        (3) the coinflip-credit illiquidity (creditFlip_g317 = pending stake, not liquid FLIP).
///
/// @notice The tests read the measured gas and the pay from each call's MinerWork event and pin them
///         to that formula, check that placing and cranking one's own bets stays net negative at the
///         fixture's sub-1x multiplier, and check that a drained queue reverts NoWork.
///
/// @dev Pinned slots are derived via `forge inspect storage DegenerusGame`.
contract KeeperFaucetResistance is DeployProtocol {
    // -------------------------------------------------------------------------
    // Router reward peg mirror (the contract's own FIXED constants)
    // -------------------------------------------------------------------------

    /// @dev FLIP per-ETH conversion unit (DegenerusGameStorage / Coinflip).
    uint256 private constant PRICE_COIN_UNIT = 1000 ether;

    uint48 private constant INDEX = 1; // default lootboxRngIndex seeded in setUp

    /// @dev Lowest gas price the self-keeper round trip is checked at (see the bet-sweep round-trip test).
    uint256 private constant MIN_GAS_PRICE = 0.1 gwei;

    /// @dev A fixed RNG word for the deterministic bet-sweep round trip.
    uint256 private constant FIXED_WORD = uint256(keccak256("crank_faucet_fixed_word"));

    // -------------------------------------------------------------------------
    // Miner reward mirror. There is no flat unit (BOUNTY_ETH_TARGET, ADVANCE_RATIO_NUM,
    // OPEN_KNEE): mineFlip pays the call's measured gas above an unpaid first
    // MIN_REWARDED_GAS, at min(basefee, cap), times 0.3x + 0.45x per 30 minutes on one clock (the
    // later of the last accepted callback and the day reset; cap 0.5 gwei doubling per step, four
    // steps max), x2 for an active pass holder, x2 when the daily lock is held at call start, in FLIP
    // at the active ticket price. The guards below read the measured gas and the paid amount off the
    // call's MinerWork event and cross-check them against this mirror, so a drift trips a test.
    // -------------------------------------------------------------------------

    uint256 private constant INITIAL_REWARD_BASEFEE_CAP = 0.5 gwei;

    address private player;   // bet owner
    address private sybil;    // a distinct Sybil cranker

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);

        player = makeAddr("crank_player");
        sybil = makeAddr("crank_sybil");
        vm.deal(player, 1000 ether);
        vm.deal(sybil, 1000 ether);
        vm.deal(address(game), 500 ether);

        // Bets queue on write buffer INDEX; the tests land its word after placement.
        RecyclingState.seedWriteBuffer(address(game), INDEX);
    }

    // =========================================================================
    // One reward per item and the miner reward formula
    // =========================================================================

    /// @notice One-reward-per-item: a bet is marked processed in its queue once the engine's
    ///         Degenerette stage resolves it, so a second crank over the same drained queue finds no
    ///         work (NoWork) and pays nothing; no path pays for it twice.
    function testReResolveResolvedBetRevertsNoSecondReward() public {
        // The day's request is not due, so the first crank stops after the queue it resolves.
        _seedLogicalFixtureDay(game.currentDayView_g542950());
        uint64 betId = _placeLosingBet(player);
        _injectLootboxRngWord(INDEX, _losingWord());
        _openSweepFor(INDEX);

        uint256 stakeBefore = coinflip.coinflipAmount(player);
        assertGt(game.degeneretteBetInfo(INDEX, betId), 0, "the bet is queued before the crank");

        vm.fee(1 gwei);
        vm.recordLogs();
        vm.prank(player);
        game.mineRun(0);
        (, uint256 measured, uint256 reward) = _soleMinerWork(vm.getRecordedLogs());
        assertEq(game.degeneretteBetInfo(INDEX, betId), 0, "resolved bet is marked processed (one-reward lock)");
        assertEq(reward, _expectedPay(measured, false, false), "the resolving crank is paid its measured gas only");
        assertEq(coinflip.coinflipAmount(player), stakeBefore + reward, "the only credit is the measured-gas bounty");

        vm.prank(sybil);
        vm.expectRevert(bytes4(keccak256("NoWork()")));
        game.mineRun(0);
    }


    /// @notice GUARD-the-guard / test-mirror sync: the advance reward mineFlip() actually credits equals
    ///         the measured-gas formula evaluated on the call's own MinerWork-reported gas.
    ///         This binds the mirror (unpaid first million, capped base fee, 0.3x base, lock doubling,
    ///         FLIP at the ticket price) to the deployed engine: a contract change without a re-sync
    ///         trips RED rather than the round-trip guards silently mis-pricing.
    function testRouterAdvanceRewardMatchesMeasuredGasFormula() public {
        // A fresh new-day advance at the START of the day window: the clock is the day reset, so the
        // request call runs at the base 0.3x and the 0.5 gwei cap.
        uint32 dayNow = _today();
        uint256 nextDayStart = (uint256(dayNow + 1) * 1 days) + 82_620;
        vm.warp(nextDayStart + 1 minutes);
        assertTrue(game.advanceDue(), "pre: a fresh day-advance is due");
        vm.fee(1 gwei);

        address keeper = makeAddr("advMatch_keeper");
        vm.deal(keeper, 1000 ether);
        _giveWalletId(keeper);
        // The day's preparation (subscriber stamp, scheduled table upkeep) and its request may take
        // more than one call; every one is paid exactly its measured-gas formula.
        uint256 pre;
        for (uint256 i; i < 16 && !game.rngLocked(); ++i) {
            pre = coinflip.coinflipAmount(keeper);
            vm.recordLogs();
            vm.prank(keeper);
            game.mineRun(0);
            (, uint256 prepGas, uint256 prepReward) = _soleMinerWork(vm.getRecordedLogs());
            assertEq(prepReward, _expectedPay(prepGas, false, false), "preparation call: reward == measured-gas formula");
            assertEq(coinflip.coinflipAmount(keeper) - pre, prepReward, "preparation call: the credit is the reported reward");
        }
        assertTrue(game.rngLocked(), "the request took the daily lock");

        // The day's processing after its word lands: the accepted callback restarts the clock (base
        // rate) and the lock is held at call start (x2).
        mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), uint256(keccak256("advMatch_word")));
        pre = coinflip.coinflipAmount(keeper);
        vm.recordLogs();
        vm.prank(keeper);
        game.mineRun(0);
        (, uint256 measured, uint256 reward) = _soleMinerWork(vm.getRecordedLogs());
        emit log_named_uint("advance call measured gas", measured);
        emit log_named_uint("advance call reward", reward);
        assertGt(measured, MineFlipGas.MIN_REWARDED_GAS, "non-vacuity: the advance measured past the unpaid first million");
        assertEq(reward, _expectedPay(measured, false, true), "advance reward == measured-gas formula (mirror in sync)");
        assertEq(coinflip.coinflipAmount(keeper) - pre, reward, "the credit is the reported reward");
    }

    // =========================================================================
    // Bet-sweep bounty round trip
    //
    // Queued bets resolve as mineFlip's Degenerette read consumer, and the miner reward is priced
    // on the gas the call measured (never the declared worst-case budget). A self-keeper who
    // places the cheapest bets purely to crank them must pay more gas placing and cranking than
    // the bounty is worth. The house edge is ignored (it only deepens the loss), so this is the
    // high-activity player's best case.
    // =========================================================================

    /// @notice Placing N bets and cranking them yourself costs more gas than the bounty is
    ///         worth at the level price, down to MIN_GAS_PRICE, for every cheap shape at every
    ///         batch size one crank can resolve: ETH and FLIP minimums at 1 spin and at the maximum
    ///         spins, and an ETH minimum on a protocol-deity symbol whose two-day boon-draw ring is
    ///         already warm. The bounty is priced on the call's measured gas above an unpaid first
    ///         `MineFlipGas.MIN_REWARDED_GAS`. The keeper's gas is
    ///         discounted by the largest EIP-3529 refund it could get (a fifth), and the house edge
    ///         is ignored (it only deepens the loss), so this is the self-keeper's best case.
    /// forge-config: default.fuzz.runs = 256
    function testFuzz_BetSweepSelfKeeperRoundTripNonPositive(uint16 nSel, uint256 gasPriceWei, uint8 shapeSel) public {
        gasPriceWei = bound(gasPriceWei, MIN_GAS_PRICE, 2000 gwei);
        // shape: 0 ETH 1 spin, 1 FLIP 1 spin, 2 ETH 1 spin on symbol 0 (warm ring),
        //        3 ETH 25 spins, 4 FLIP 15 spins. Caps keep every bet inside one crank's budget.
        uint8 shape = shapeSel % 5;
        // The day's request is not due, so the sweep call is the bets' resolution alone.
        _seedLogicalFixtureDay(game.currentDayView_g542950());
        uint16[5] memory caps = [uint16(48), 300, 48, 21, 95];
        uint8[5] memory spinsOf = [uint8(1), 1, 1, 25, 15];
        uint256 n = (uint256(nSel) % caps[shape]) + 1;
        bool flip = shape == 1 || shape == 4;
        if (flip) {
            vm.prank(address(game));
            coin.mintForGame_g152734(player, 100_000_000);
        }
        if (shape == 2) _warmBoonRing(1, n + 5);
        uint256 placeGas;
        for (uint256 i; i < n; ++i) {
            vm.prank(player);
            uint256 g = gasleft();
            if (flip) game.betDegenerette(0, 1, 100, spinsOf[shape], 9);
            else game.betDegenerette{value: uint256(0.005 ether) * spinsOf[shape]}(
                0, 0, 0.005 ether, spinsOf[shape], shape == 2 ? 0 : 9
            );
            placeGas += g - gasleft();
        }
        if (shape == 2) {
            // The warm-ring shape really entered the boon draw: the ring slot now holds today.
            uint24 d = game.currentDayView_g542950();
            uint256 w = uint256(vm.load(address(game), bytes32(uint256(GameSlots.PROTOCOL_BOON_POOLS) + uint256(d & 1))));
            assertEq(uint24(w >> 216), d, "ring slot not retagged to today");
            assertEq(uint32(w >> 176), n, "every bet entered the boon draw");
        }
        _injectLootboxRngWord(INDEX, FIXED_WORD);
        _openSweepFor(INDEX);
        // The sweep consumes the queue, so its length is read before the crank.
        assertEq(DQ.lastBetId(vm, address(game), INDEX), n, "n bets queued");

        // The keeper pays the base fee as its gas price; the bounty is priced at min(basefee, cap).
        vm.fee(gasPriceWei);
        vm.txGasPrice(gasPriceWei);
        // A winning bet's win box credits its own FLIP to the bettor's stake, so the sweep runs from a
        // separate address and its stake delta is the bounty alone; the gas is the same either way.
        address sweeper = makeAddr("faucet_sweeper");
        _giveWalletId(sweeper);
        uint256 preStake = coinflip.coinflipAmount(sweeper);
        vm.recordLogs();
        vm.prank(sweeper);
        uint256 g0 = gasleft();
        game.mineRun(0);
        uint256 crankGas = g0 - gasleft();
        Vm.Log[] memory sweepLogs = vm.getRecordedLogs();
        uint256 bounty = coinflip.coinflipAmount(sweeper) - preStake;
        (, uint256 measured, uint256 reported) = _soleMinerWork(sweepLogs);

        for (uint64 id = 1; id <= n; ++id) assertEq(game.degeneretteBetInfo(INDEX, id), 0, "sweep resolved every bet");
        assertEq(bounty, reported, "the credit is the reported bounty");
        assertEq(reported, _expectedPay(measured, false, false), "the bounty is the measured-gas formula");
        // The fixture's clock is one half-hour step into the day (0.75x, cap 1 gwei), no pass, no lock:
        // below 1x, so the measured-gas bounty can never cover the gas the self-keeper burned.
        // The bounty is whole FLIP; value it in wei of ETH at the level price.
        uint256 bountyEth = (bounty * 1 ether * PriceLookupLib.priceForLevel(_lvl())) / PRICE_COIN_UNIT;
        assertLt(bountyEth, ((placeGas + crankGas) * 4 / 5) * gasPriceWei, "self-keeping bets is net-negative");
    }

    /// @dev Steady state of the protocol boon draw's two-day ring: the pool slot two days back holds
    ///      an older, drawn day and its entry slots hold old entries, so a new day's entries rewrite
    ///      warm-shaped slots (the cheapest boon-draw placement there is).
    function _warmBoonRing(uint32 issuer, uint256 entries) internal {
        uint24 d = game.currentDayView_g542950();
        uint256 ring = uint256(d & 1);
        bytes32 poolRoot = bytes32(GameSlots.PROTOCOL_BOON_POOLS + (issuer == 1 ? 0 : 2) + ring);
        bytes32 entryRoot = bytes32(GameSlots.PROTOCOL_BOON_ENTRIES + (issuer == 1 ? 0 : 2) + ring);
        uint256 old = uint256(d - 2);
        vm.store(address(game), poolRoot,
            bytes32((old << 216) | (uint256(7) << 208) | (uint256(entries) << 176) | (uint256(1) << 112) | 1));
        for (uint256 i; i < entries; ++i) {
            vm.store(address(game), keccak256(abi.encode(i, entryRoot)), bytes32((uint256(i + 1) << 32) | _fixtureId(player)));
        }
    }

    /// @notice The credit is work-based: a queue of cheap losing bets earns far less than the
    ///         worst-case budget price the sweep charged for them.
    function testBetSweepCreditsWorkNotBudget() public {
        for (uint256 i; i < 8; ++i) {
            vm.prank(player);
            game.betDegenerette{value: 0.005 ether}(0, 0, 0.005 ether, 1, 9);
        }
        _injectLootboxRngWord(INDEX, _losingWord());
        _openSweepFor(INDEX);
        vm.fee(1 gwei);
        uint256 preStake = coinflip.coinflipAmount(player);
        vm.recordLogs();
        vm.prank(player);
        game.mineRun(0);
        uint256 bounty = coinflip.coinflipAmount(player) - preStake;
        (, uint256 measured,) = _soleMinerWork(vm.getRecordedLogs());
        for (uint64 id = 1; id <= 8; ++id) assertEq(game.degeneretteBetInfo(INDEX, id), 0, "the crank resolved every bet");
        // Eight ETH 1-spin bets are admitted at their declared worst-case bounds (base + one spin
        // each), but the bounty is priced on the gas the crank actually measured.
        uint256 budget = 8 * (MineFlipGasBounds.DEGENERETTE_ETH_BASE_GAS + MineFlipGasBounds.DEGENERETTE_ETH_SPIN_GAS);
        emit log_named_uint("measured crank gas", measured);
        emit log_named_uint("declared admission budget", budget);
        assertLt(measured, budget, "the crank measured less than the declared budget it admitted");
        assertEq(bounty, _expectedPay(measured, false, false), "the credit is priced on measured work");
        assertLt(bounty, _expectedPay(budget, false, false), "cheap bets do not buy the budget's price");
    }

    // =========================================================================
    // Internal helpers
    // =========================================================================

    /// @dev Active ticket level the crank reward peg is priced at (level==0, not jackpot => 1).
    function _lvl() internal view returns (uint24) {
        return game.currentLvl() + 1;
    }

    function _today() internal view returns (uint32) {
        return uint32((block.timestamp - 82620) / 1 days);
    }

    /// @dev Place a 1-spin ETH bet on symbol 9. With `_losingWord` landed it resolves but pays no
    ///      winnings, isolating the crank reward as the only creditFlip_g317. Returns the betId.
    function _placeLosingBet(address better) internal returns (uint64 betId) {
        uint128 betAmount = 0.01 ether; // >= MIN_BET_ETH (0.005 ether)
        vm.prank(better);
        game.betDegenerette{value: betAmount}(0, 0, betAmount, 1, 9);
        betId = DQ.lastBetId(vm, address(game), INDEX);
    }

    /// @dev Ready the delivered cohort at `idx` on a sealed day, 30+ minutes into it: dailyIdx = today
    ///      and the cohort's tickets certified (slot 0 bits 24..47 and bit 192, golden layout), the
    ///      scheduled Craps table quiet. Its read consumers (boxes, then bets) are then the engine's
    ///      only work (consumer order); `advanceDue()` now reports any engine work, so the
    ///      settled precondition is the next selected action.
    function _openSweepFor(uint48 idx) internal {
        assertEq(RecyclingState.readBuffer(address(game)), idx, "the cohort was delivered at idx");
        uint256 elapsed = (vm.getBlockTimestamp() - 82620) % 1 days;
        if (elapsed < 30 minutes) vm.warp(vm.getBlockTimestamp() + 30 minutes - elapsed);
        uint256 slot0 = uint256(vm.load(address(game), bytes32(0)));
        slot0 = (slot0 & ~(uint256(0xFFFFFF) << 24)) | (uint256(game.currentDayView_g542950()) << 24) | (uint256(1) << 192);
        vm.store(address(game), bytes32(0), bytes32(slot0));
        _quietCrapsTable();
        uint8 next = game.nextMinerAction();
        assertTrue(
            next == uint8(DegenerusGameStorage.MinerAction.HumanBoxes)
                || next == uint8(DegenerusGameStorage.MinerAction.Degenerette),
            "advance settled"
        );
    }

    /// @dev Inject a lootbox RNG word for an index.
    function _injectLootboxRngWord(uint48 index, uint256 rngWord) internal {
        RecyclingState.seedWord(address(game), uint48(index), bytes32(rngWord));
    }

    /// @dev A word whose spin 0 pays nothing (score below 3) for a bet on symbol 9.
    function _losingWord() internal pure returns (uint256 word) {
        for (uint256 k; ; ++k) {
            word = uint256(keccak256(abi.encodePacked("faucet_losing_word", k)));
            (uint8 score,) = Ref.score(Ref.player(word, 9, 0), Ref.house(word, 0));
            if (score < 3) return word;
        }
    }

    // -------------------------------------------------------------------------
    // Miner reward helpers
    // -------------------------------------------------------------------------

    /// @dev Mirror of the miner pay for `measured` gas at the current base fee and clock.
    function _expectedPay(uint256 measured, bool pass, bool locked) internal view returns (uint256) {
        if (measured <= MineFlipGas.MIN_REWARDED_GAS) return 0;
        uint256 ts = vm.getBlockTimestamp();
        uint256 due = _rewardDueAt();
        uint256 steps = (ts > due ? ts - due : 0) / 30 minutes;
        if (steps > 4) steps = 4;
        uint256 cap = INITIAL_REWARD_BASEFEE_CAP << steps;
        uint256 bps = 3_000 + 4_500 * steps;
        if (pass) bps <<= 1;
        if (locked) bps <<= 1;
        uint256 rate = block.basefee < cap ? block.basefee : cap;
        uint256 raw = (measured - MineFlipGas.MIN_REWARDED_GAS) * rate * PRICE_COIN_UNIT * bps / (game.mintPrice() * 10_000);
        // Whole-FLIP normalization at the payment site: 0 stays 0, positive sub-FLIP pays 1 FLIP.
        if (raw == 0) return 0;
        return raw < 1 ether ? 1 : raw / 1 ether;
    }
}
