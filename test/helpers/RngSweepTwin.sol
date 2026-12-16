// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {RngDoorSweep} from "./RngDoorSweep.sol";
import {BoxOrderLib} from "./BoxOrderLib.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {MultiLevelHandler} from "../fuzz/handlers/MultiLevelHandler.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @title TwinLogMask -- the amount words a twin comparison drops, keyed by emitter and event
/// @notice Each entry names one (emitter, topic0) pair and the data words that are amounts read
///         live when the record is written. The ruling twin-amount-differences-part-of-game
///         (USER 12-11) names these: amounts that read live balances at settlement differ by
///         design; only identities count. No entry drops a whole record, a topic, or a word that
///         names a winner, trait, index, key, bucket, level or entry.
library TwinLogMask {
    bytes32 internal constant MINER_WORK = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 internal constant MINER_BOUNTY = keccak256("MinerBounty(uint8,address,uint256)");
    bytes32 internal constant TRANSFER = keccak256("Transfer(address,address,uint256)");

    /// @dev Bit i set = the i-th 32-byte data word is an amount under the ruling.
    function amountMask(address emitter, bytes32 topic0) internal pure returns (uint256) {
        if (emitter == ContractAddresses.COIN) {
            // CrapsCompsAccrued(amount, balance): the comp balance after accrual (word 1).
            if (topic0 == keccak256("CrapsCompsAccrued(uint256,uint256)")) return 1 << 1;
            return 0;
        }
        if (emitter == ContractAddresses.COINFLIP) {
            // CoinflipStakeUpdated(id, day, amount, newTotal): the day's stake total (word 1).
            if (topic0 == keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)")) return 1 << 1;
            return 0;
        }
        if (emitter == ContractAddresses.STETH_TOKEN) {
            // The stETH the transition stakes: the Game's live ETH balance above its claimable
            // pool, read when the crank stakes it. The amount is the mint Transfer's one word.
            if (topic0 == TRANSFER) return 1;
            return 0;
        }
        if (emitter != ContractAddresses.GAME) return 0;
        // PrizePoolDailySnapshot: the six pool balances (words 0..5); the day (word 6) stays.
        if (topic0 == keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)")) {
            return 0x3f;
        }
        // PoolsSettled(lvl, day, purchaseStartDay, next, future, current, yield, claimablePool,
        // claimableDelta): the six pool quantities (words 2..7); the level and days stay.
        if (topic0 == keccak256("PoolsSettled(uint24,uint24,uint24,uint256,uint256,uint256,uint256,uint256,uint256)")) {
            return 0xfc;
        }
        // GameOverDrained(level, available, claimablePool): the drained balances (words 1, 2).
        if (topic0 == keccak256("GameOverDrained(uint24,uint256,uint256)")) return 0x6;
        return 0;
    }

    /// @dev The per-call miner record of the Game (who mined, the gas and the bounty): it marks a
    ///      chunk boundary, not a selection.
    function isMinerRecord(Vm.Log memory l) internal pure returns (bool) {
        if (l.emitter != ContractAddresses.GAME || l.topics.length == 0) return false;
        return l.topics[0] == MINER_WORK || l.topics[0] == MINER_BOUNTY;
    }

    /// @dev A copy of `l` with its amount words zeroed.
    function masked(Vm.Log memory l) internal pure returns (Vm.Log memory m) {
        m.emitter = l.emitter;
        m.topics = l.topics;
        m.data = bytes.concat(l.data);
        if (l.topics.length == 0) return m;
        uint256 mask = amountMask(l.emitter, l.topics[0]);
        bytes memory d = m.data;
        for (uint256 w; mask != 0 && (w + 1) * 32 <= d.length; ++w) {
            if (mask & (uint256(1) << w) == 0) continue;
            mask &= ~(uint256(1) << w);
            assembly ("memory-safe") {
                mstore(add(add(d, 32), mul(w, 32)), 0)
            }
        }
    }
}

/// @title RngSweepTwin -- one VRF window, its word consumed with and without the door sweep
/// @notice A window test drives the real deployment to a request, then calls `_twin(word)`. From a
///         snapshot at the request, world A delivers `word` through the deployed coordinator and
///         cranks with `mineRun` until the word is consumed (`_wordConsumed`: the read certificate
///         is set and the daily lock is clear, unless the window ends elsewhere). Each world B runs
///         the same with the door sweep at one point:
///         after the request and before the word (PRE_FULFIL), after the word and before the first
///         crank call (PUBLIC_WORD), or between two crank calls (BETWEEN_CHUNKS). Every crank
///         call carries the same gas and the highest calibration, so each call runs one unit of
///         work and the word's processing spans many calls in every world.
///
///         The compared sequence is every log the crank calls emit, in order, from every emitter
///         (each protocol contract and the stETH token). The Game's per-call miner record
///         (MinerWork, MinerBounty) marks a chunk boundary and is taken out of both sequences;
///         every other record is kept and compared word for word, except the data words
///         `TwinLogMask.amountMask` names for one (emitter, event) pair, each under the ruling cited
///         there. A control world under another word must differ from world A, so the
///         comparison can see a changed selection.
///
///         What these twins do not witness: a selection the word makes that only a later claim
///         call reads (the coinflip claim, the foil match and golden ticket claims, the bingo
///         claim, the WWXRP draw claim, the Craps day ticket of playCraps), and a selection the
///         crank writes to storage without a record (no compared log carries it). The compared
///         window ends when the word is consumed; the dedicated claim-time and storage witnesses
///         cover those. World B3 sweeps at three call positions per word.
abstract contract RngSweepTwin is RngDoorSweep {
    /// @dev A miner without a wallet ID: unpaid, so no bounty state moves.
    address internal constant TWIN_MINER = address(0x7317A11CE);
    uint256 internal constant TWIN_CRANK_GAS = 30_000_000;
    uint32 internal constant TWIN_MULTIPLIER = type(uint32).max;
    uint256 internal constant TWIN_MAX_CALLS = 20_000;

    uint8 internal constant POINT_NONE = 0;
    uint8 internal constant POINT_PRE_FULFIL = 1;
    uint8 internal constant POINT_PUBLIC_WORD = 2;
    uint8 internal constant POINT_BETWEEN_CHUNKS = 3;

    bytes32 internal constant T_DAILY_APPLIED = keccak256("DailyRngApplied(uint24,uint256,uint256)");
    bytes32 internal constant T_LOOTBOX_APPLIED = keccak256("LootboxRngApplied(uint48,uint256,uint256)");

    struct World {
        Vm.Log[] recs;
        uint256 n;
        uint256 calls;
        uint256 markers;
        uint256 applied;
    }

    /// @dev Set before each world; the sweep runs once in a B world.
    uint8 internal twinPoint;
    uint256 internal twinChunkAt;
    uint256 internal twinWord;
    /// @dev Set once the world's crank has applied the day's word (a DailyRngApplied record).
    bool internal twinDailyApplied;
    /// @dev Set once the positive control (another word) has run in this test.
    bool internal twinControlled;

    // ------------------------------------------------------------------ fixture driving

    address internal constant TWIN_BUYER = address(0xB0E5);
    address internal constant TWIN_DRIVER = address(0x3E11);
    bytes4 internal constant TWIN_NO_WORK = bytes4(keccak256("NoWork()"));
    bytes4 internal constant TWIN_RNG_NOT_READY = bytes4(keccak256("RngNotReady()"));

    /// @dev The deployment at level 0 after three purchase days, the sweep prepared outside any
    ///      lock and the engine idle.
    function _twinLevel0Fixture() internal {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        mockVRF.fundSubscription(1, 1_000_000 ether);
        vm.deal(TWIN_BUYER, 100_000 ether);
        vm.deal(TWIN_DRIVER, 10 ether);
        for (uint256 d; d < 3; ++d) {
            _twinBuy(4000);
            _twinDriveDay(d);
        }
        _twinToDayStart();
        _twinSettle(50);
        _sweepPrepare();
        _twinSettle(100);
    }

    /// @dev A mature deployment: the real-money scripted opening to level 10 or more (no pool
    ///      seeding, no etch of protocol code), the engine idle, then the sweep prepared outside
    ///      any lock. Preparing after the opening leaves the opening's own path untouched.
    function _twinMatureFixture() internal {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        MultiLevelHandler opening = new MultiLevelHandler(game, mockVRF, 1);
        opening.scriptedOpening();
        require(game.currentLvl() >= 10, "fixture: real mature opening");
        mockVRF.fundSubscription(1, 1_000_000 ether);
        vm.deal(TWIN_BUYER, 1_000_000 ether);
        vm.deal(TWIN_DRIVER, 10 ether);
        _twinSettle(70);
        require(!game.rngLocked(), "fixture: the engine is idle");
        _sweepPrepare();
        _twinSettle(80);
    }

    /// @dev One day's real play while climbing: tickets, a box sized to move the pools, and a
    ///      small box and a Degenerette bet for the word's consumers.
    function _twinClimbDay(uint256 boxEth) internal {
        (,,, bool locked, uint256 price) = game.purchaseInfo_g1027();
        if (locked) return;
        vm.prank(TWIN_BUYER);
        game.purchaseOrderFor{value: price * 10 + boxEth}(
            0, 4000, BoxOrderLib.boCustomFloor(boxEth), bytes32(0), MintPaymentKind.DirectEth, false
        );
        _twinBox(1 ether);
        _twinBet();
    }

    /// @dev Plays day by day until a daily request promotes `fromLevel` to the next level, and
    ///      leaves that request pending. Returns the number of days played.
    function _twinClimbToTransition(uint24 fromLevel, uint256 maxDays, uint256 boxEth) internal returns (uint256 d) {
        for (; d < maxDays; ++d) {
            _twinClimbDay(boxEth);
            uint24 before = game.currentLvl();
            _twinToDayStart();
            _twinMineToRequest();
            if (game.rngLocked() && before == fromLevel && game.currentLvl() == fromLevel + 1) return d;
            require(game.currentLvl() <= fromLevel, "fixture: climbed past the transition");
            _twinSettle(5000 + d);
        }
        revert("fixture: the transition request never came");
    }

    function _twinBuy(uint256 qty) internal {
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        vm.prank(TWIN_BUYER);
        game.purchaseOrderFor{value: priceWei * qty / 400}(0, qty, 0, bytes32(0), MintPaymentKind.DirectEth, false);
    }

    function _twinBox(uint256 amount) internal {
        vm.prank(TWIN_BUYER);
        game.purchaseOrderFor{value: amount}(0, 0, BoxOrderLib.boCustom(amount), bytes32(0), MintPaymentKind.DirectEth, false);
    }

    function _twinBet() internal {
        vm.prank(TWIN_BUYER);
        (bool ok,) = address(game).call{value: 0.01 ether}(
            abi.encodeWithSignature(
                "betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(0), uint128(0.005 ether), uint8(2), uint8(3)
            )
        );
        require(ok, "fixture: Degenerette bet");
    }

    function _twinFulfillAny(uint256 salt) internal returns (bool) {
        uint256 reqId = mockVRF.lastRequestId();
        if (reqId == 0) return false;
        (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
        if (fulfilled) return false;
        mockVRF.fulfillRandomWords(reqId, uint256(keccak256(abi.encode("twin-fixture", salt, reqId))) | 2);
        return true;
    }

    function _twinMine() internal returns (bool ok, bytes4 sel) {
        vm.prank(TWIN_DRIVER);
        bytes memory err;
        (ok, err) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        if (!ok) sel = bytes4(err);
    }

    /// @dev Answers every request and mines until the engine is idle.
    function _twinSettle(uint256 salt) internal {
        for (uint256 i; i < 2000; ++i) {
            _twinFulfillAny(salt * 10_000 + i);
            (bool ok, bytes4 sel) = _twinMine();
            if (ok) continue;
            if (sel == TWIN_NO_WORK) return;
            if (sel == TWIN_RNG_NOT_READY && _twinFulfillAny(salt * 10_000 + i + 5000)) continue;
            revert("fixture: the engine did not settle");
        }
        revert("fixture: the engine never settled");
    }

    /// @dev One minute into the next game day (22:57 UTC reset).
    function _twinToDayStart() internal {
        uint256 now_ = vm.getBlockTimestamp();
        uint256 start = now_ - ((now_ - 82_620) % 1 days);
        vm.warp(start + 1 days + 60);
    }

    function _twinDriveDay(uint256 salt) internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _twinSettle(salt);
    }

    /// @dev Mines until a new request is out (not fulfilled).
    function _twinMineToRequest() internal {
        uint256 before = mockVRF.lastRequestId();
        for (uint256 i; i < 400 && mockVRF.lastRequestId() == before; ++i) {
            (bool ok,) = _twinMine();
            if (!ok) break;
        }
        require(mockVRF.lastRequestId() > before, "fixture: the request is out");
    }

    // ------------------------------------------------------------------ window hooks

    /// @dev The applied-word event of the window: DailyRngApplied or LootboxRngApplied.
    function _appliedTopic() internal view virtual returns (bytes32);

    /// @dev The selection kinds the window always runs. Each kind is a list of event signatures
    ///      (alternatives: a word may pay a daily winner in ETH or FLIP); each kind must appear.
    function _kinds() internal view virtual returns (string[][] memory kinds);

    /// @dev Pins each door's outcome after the sweep at `point`.
    function _pinDoors(uint8 point) internal virtual;

    /// @dev Doors the window does not sweep at `point` (the crank door always: it mines).
    function _skipDoors(uint8 point) internal view virtual returns (uint256) {
        point;
        return SWEEP_CRANK_DOORS;
    }

    /// @dev True once the word is consumed: the read certificate is set and no daily lock holds.
    function _wordConsumed() internal view virtual returns (bool) {
        return game.rngComplete() && !game.rngLocked();
    }


    // ------------------------------------------------------------------ door pins

    /// @dev Whether a sweep actor held deferred whale half-passes right before the sweep.
    bool internal twinWhaleClaimable;
    /// @dev Whether SWEEP_A held coinflip winnings to claim, or an auto-rebuy carry, right before
    ///      the sweep (the coinflip previews, after the settlement a claim runs first).
    bool internal twinFlipClaimable;
    bool internal twinCarryClaimable;

    /// @dev The whale-pass claim: nothing to claim without deferred half-passes; with some, the
    ///      far-future entries the claim writes are refused while the daily lock holds.
    function _whaleGuard(bytes4[DOOR_COUNT] memory e) internal view {
        if (!twinWhaleClaimable) e[D_GAME_CLAIM_WHALE_PASS] = _err("NothingToClaim()");
        else e[D_GAME_CLAIM_WHALE_PASS] = game.rngLocked() ? _err("RngLocked()") : bytes4(0);
    }

    /// @dev Doors pinned to land with their effect by the last pinned sweep, for the report.
    uint256 internal twinLandedMask;

    function _err(string memory sig) internal pure returns (bytes4) {
        return bytes4(keccak256(bytes(sig)));
    }

    /// @dev Pins every swept door: a zero entry must land with its effect, DOOR_NOOP must land
    ///      without one, any other entry is the selector of the guard that must refuse it.
    function _pinTable(bytes4[DOOR_COUNT] memory e) internal {
        // The two coinflip claims take effect exactly when SWEEP_A held something to claim at
        // the sweep: stored winnings (claimCoinflips) or an auto-rebuy carry the day's flip left
        // (claimCoinflipCarry). Which it holds depends on the word's flip.
        if (e[D_CF_CLAIM] == DOOR_NOOP && twinFlipClaimable) e[D_CF_CLAIM] = bytes4(0);
        if (e[D_CF_CLAIM_CARRY] == DOOR_NOOP && twinCarryClaimable) e[D_CF_CLAIM_CARRY] = bytes4(0);
        string memory window = string.concat(_pointName(twinPoint), " at call ", vm.toString(twinChunkAt));
        twinLandedMask = _pinDoorTable(window, e, _skipDoors(twinPoint));
    }

    /// @dev The doors each door's own standing guard refuses on a level-0 day with no lock, no
    ///      stall and no ending (the sweep self-check's open table).
    function _standingGuards() internal pure returns (bytes4[DOOR_COUNT] memory e) {
        e[D_ADMIN_PROPOSE] = _err("NotStalled()"); // a coordinator swap needs a VRF stall
        e[D_ADMIN_VOTE] = _err("ProposalNotActive()"); // no swap proposal exists without a stall
        e[D_FLIP_DECIMATOR_BURN] = _err("NotDecimatorWindow()"); // no Decimator window is open
        e[D_DGNRS_CLAIM_VESTED] = _err("Insufficient()"); // nothing vests until a level is gained
        e[D_DGNRS_BURN] = _err("GameNotOver()"); // DGNRS redeems only after the ending
        e[D_GAME_CLAIM_BINGO] = _err("NotSlotOwner()"); // no eight-color row is held
        e[D_GAME_CLAIM_DEAD_VRF] = _err("E()"); // dead-VRF holdings settle only after the ending
        e[D_GAME_SWEEP_ACCOUNTS] = _err("E()"); // no acquired (seized) account exists
        e[D_GAME_REDEEM_FLIP] = _err("E()"); // the FLIP purchase window opens at a full pool
        e[D_GAME_DEGENESIS_BOX] = _err("E()"); // the Degenesis sale is over
        e[D_GAME_FOIL_MATCH] = _err("NoClaimableMatch()"); // the pack holds no scoring ticket
        e[D_GAME_FOIL_MATCH_MANY] = _err("StaleBatch()"); // the same, through the batch door
        e[D_GAME_GOLDEN_TICKET] = _err("NoGoldenTicket()"); // the pack holds fewer than three golds
        e[D_GAME_AFF_DGNRS] = _err("NotStarted()"); // affiliate DGNRS claims start after level 0
        e[D_GAME_CLAIM_WHALE_PASS] = _err("NothingToClaim()"); // no deferred half-passes
        e[D_GNRUS_BURN] = _err("InsufficientBalance()"); // GNRUS reaches only a charity winner
        e[D_BAF_CONSOLATION] = _err("NothingToClaim()"); // no skipped BAF bracket
        e[D_PARI_BET] = _err("MarketClosed()"); // the growth market opens after round 0
        e[D_SDGNRS_YEAR_SWEEP] = _err("SweepNotReady()"); // a year after the ending
        e[D_SDGNRS_CLAIM_REDEMPTION] = _err("NotGameOver()"); // redemption claims settle after the ending
        e[D_WWXRP_WITHDRAW_ACQUIRED] = _err("NotApproved()"); // no acquired account exists
        e[D_WWXRP_CLAIM] = _err("NoPrize()"); // the located draw day pays no prize
        // Doors that land and change nothing in these windows: they are not effect witnesses.
        e[D_AFF_CLAIM] = DOOR_NOOP; // SWEEP_A's subscription holds no affiliate base to drain
        e[D_CF_CLAIM] = DOOR_NOOP; // no-op unless SWEEP_A holds stored winnings (`_pinTable`)
        e[D_CF_CLAIM_CARRY] = DOOR_NOOP; // no-op unless SWEEP_A holds a carry (`_pinTable`)
        e[D_GAME_CLAIM_AFKING_FLIP] = DOOR_NOOP; // SWEEP_A's subscription holds no AFKing FLIP
        e[D_GAME_AFF_DGNRS_MANY] = DOOR_NOOP; // the batch skips an account with nothing to claim
        e[D_GAME_ACTIVITY_CACHE_ID] = DOOR_NOOP; // SWEEP_A's cache already holds this level
        // SWEEP_B's cache holds the level it was written at: a level-0 window changes nothing, a
        // window past level 0 refreshes it (`_levelGuards`).
        e[D_GAME_ACTIVITY_CACHE] = DOOR_NOOP;
    }

    /// @dev The doors a window past level 0 opens on top of the standing ones: SWEEP_B's activity
    ///      cache, written at level 0, is refreshed.
    function _levelGuards(bytes4[DOOR_COUNT] memory e) internal pure {
        e[D_GAME_ACTIVITY_CACHE] = bytes4(0);
    }

    /// @dev The growth market takes bets only in an open round after round 0 (its own guard).
    function _growthGuard(bytes4[DOOR_COUNT] memory e) internal view {
        (bool ok, bytes memory ret) = address(game).staticcall(abi.encodeWithSignature("getGrowth(uint24)", uint24(0)));
        require(ok && ret.length >= 192, "twin: growth state");
        (,,, uint24 round, bool open,) = abi.decode(ret, (uint256, uint256, uint256, uint24, bool, uint8));
        e[D_PARI_BET] = open && round != 0 ? bytes4(0) : _err("MarketClosed()");
    }

    /// @dev The daily window's own guards on top of the standing ones, by the window's state at
    ///      the sweep: `locked` = the daily lock holds; `applied` = the crank has applied the day's
    ///      word (DailyRngApplied seen in this world).
    function _dailyGuards(bytes4[DOOR_COUNT] memory e, bool locked, bool applied) internal pure {
        bytes4 rngLocked = _err("RngLocked()");
        // AFKing subscriptions wait until the day completes (the read certificate).
        e[D_GAME_SUBSCRIBE] = rngLocked;
        if (locked) {
            e[D_GAME_FOIL_MATCH] = rngLocked; // foil claims: the daily lock
            e[D_GAME_FOIL_MATCH_MANY] = rngLocked;
            e[D_GAME_LAZY_PASS] = rngLocked; // pass purchases: the daily lock
            e[D_GAME_DEITY_PASS] = rngLocked;
            e[D_GAME_REVERSE_FLIP] = rngLocked; // the nudge: the daily lock
            e[D_CRAPS_PREFERRED] = _err("BetLocked()"); // the board of the pending day is locked
        }
        if (applied) return;
        e[D_CF_TAKE_PROFIT] = rngLocked; // coinflip settings: the requested day is unresolved
        e[D_CF_CLAIM_CARRY] = rngLocked;
        e[D_CRAPS_UPGRADE_RESERVED] = _err("DayNotReservable()"); // the pending day is not reservable
        e[D_CRAPS_PLAY] = _err("RngNotReady()"); // the day's table opens with the word
        e[D_CRAPS_UPGRADE_WINDOWS] = _err("NoSuchBet()"); // no day ticket: playCraps was refused
        e[D_CRAPS_THROW] = _err("BonusPeriodSpent()"); // the closing battle's throw period is spent
        e[D_WWXRP_CLAIM] = _err("WordUnavailable()"); // the draw day's word is not recorded yet
    }

    // ------------------------------------------------------------------ the twin

    /// @notice Runs world A, then each B point, from the pending request, and compares each B
    ///         with A. Returns world A for window-specific checks.
    function _twin(uint256 word, uint256 middleChunk) internal returns (World memory a) {
        uint256 reqId = mockVRF.lastRequestId();
        (,, bool fulfilled) = mockVRF.pendingRequests(reqId);
        assertFalse(fulfilled, "twin: the request is pending");
        assertFalse(game.rngComplete(), "twin: the request opened a read cohort");
        uint256 snap = vm.snapshotState();

        assertEq(ContractAddresses.STETH_TOKEN, address(mockStETH), "twin: the stETH mask names the deployed token");
        a = _world(word, reqId, POINT_NONE, 0);
        assertGt(a.calls, 3, "twin: the word's processing spans several crank calls");
        _logTopicCounts(a);
        _assertKinds(a, "A");
        emit log_named_uint("twin A crank calls", a.calls);
        emit log_named_uint("twin A compared records", a.n);

        // Positive control, once per test: the same window under another word differs from A.
        if (!twinControlled) {
            assertTrue(vm.revertToState(snap), "twin: revert");
            uint256 other = uint256(keccak256(abi.encode("twin-control", word)));
            World memory c = _world(other, reqId, POINT_NONE, 0);
            (uint256 cDiffs, bool cCounts) = _differences(a, c, "control", false);
            emit log_named_uint("twin control: records differing under another word", cDiffs);
            emit log_named_uint("twin control: record counts differ", cCounts ? 1 : 0);
            assertGt(cDiffs, 0, "twin: the record comparison sees a changed word");
        }

        uint256[5] memory points =
            [uint256(POINT_PRE_FULFIL), POINT_PUBLIC_WORD, POINT_BETWEEN_CHUNKS, POINT_BETWEEN_CHUNKS, POINT_BETWEEN_CHUNKS];
        uint256 mid = middleChunk == 0 ? a.calls / 2 : middleChunk;
        if (mid >= a.calls) mid = a.calls - 1;
        // B3 after the first call, in the middle, and two calls before the word's last call.
        uint256[5] memory chunkAt = [uint256(0), 0, 1, mid, a.calls - 2];
        for (uint256 p; p < points.length; ++p) {
            assertTrue(vm.revertToState(snap), "twin: revert");
            World memory b = _world(word, reqId, uint8(points[p]), chunkAt[p]);
            _compare(a, b, _label(uint8(points[p]), chunkAt[p]));
        }
        assertTrue(vm.revertToState(snap), "twin: revert");
        // Set after the last rollback, so the control runs once per test.
        twinControlled = true;
    }

    function _label(uint8 point, uint256 chunkAt) internal view returns (string memory) {
        if (point == POINT_PRE_FULFIL) return "B1 pre-fulfil";
        if (point == POINT_PUBLIC_WORD) return "B2 public word";
        return string.concat("B3 between chunks at call ", vm.toString(chunkAt));
    }

    function _world(uint256 word, uint256 reqId, uint8 point, uint256 chunkAt) internal returns (World memory w) {
        twinPoint = point;
        twinChunkAt = chunkAt;
        twinWord = word;
        twinDailyApplied = false;
        w.recs = new Vm.Log[](512);
        if (point == POINT_PRE_FULFIL) _sweepAt(point);
        mockVRF.fulfillRandomWords(reqId, word);
        if (point == POINT_PUBLIC_WORD) _sweepAt(point);
        bool swept = point == POINT_PRE_FULFIL || point == POINT_PUBLIC_WORD;
        for (uint256 i; i < TWIN_MAX_CALLS; ++i) {
            if (point == POINT_BETWEEN_CHUNKS && i == chunkAt) {
                _sweepAt(point);
                swept = true;
            }
            vm.recordLogs();
            vm.getRecordedLogs();
            vm.prank(TWIN_MINER);
            (bool ok, bytes memory err) = address(game).call{gas: TWIN_CRANK_GAS}(
                abi.encodeWithSignature("mineRun(uint32)", TWIN_MULTIPLIER)
            );
            Vm.Log[] memory logs = vm.getRecordedLogs();
            if (!ok) {
                emit log_named_uint("twin: crank call reverted at", i);
                emit log_named_bytes("twin: revert data", err);
                fail();
                return w;
            }
            ++w.calls;
            for (uint256 j; j < logs.length; ++j) {
                bytes32 t0 = logs[j].topics.length == 0 ? bytes32(0) : logs[j].topics[0];
                if (TwinLogMask.isMinerRecord(logs[j])) {
                    ++w.markers;
                    continue;
                }
                if ((t0 == T_DAILY_APPLIED || t0 == T_LOOTBOX_APPLIED) && logs[j].data.length >= 64) {
                    emit log_named_bytes32(
                        string.concat("applied-word record at call ", vm.toString(i)), t0
                    );
                    if (t0 == _appliedTopic() && _word(logs[j].data, 1) == word) ++w.applied;
                    if (t0 == T_DAILY_APPLIED) twinDailyApplied = true;
                }
                _push(w, TwinLogMask.masked(logs[j]));
            }
            if (_wordConsumed()) break;
        }
        assertTrue(_wordConsumed(), "twin: the word was consumed within the call cap");
        assertEq(w.applied, 1, string.concat("twin: the crank applied the delivered word once: ", _pointName(point)));
        if (point != POINT_NONE) assertTrue(swept, "twin: the sweep ran in this world");
    }

    function _pointName(uint8 point) internal pure returns (string memory) {
        if (point == POINT_NONE) return "A";
        if (point == POINT_PRE_FULFIL) return "B1";
        if (point == POINT_PUBLIC_WORD) return "B2";
        return "B3";
    }

    function _sweepAt(uint8 point) internal {
        assertEq(_skipDoors(point), SWEEP_CRANK_DOORS, "twin: the sweep skips only the crank door");
        twinWhaleClaimable = game.whalePassClaimAmount(SWEEP_A) != 0 || game.whalePassClaimAmount(SWEEP_B) != 0;
        uint256 claimable = coinflip.previewClaimCoinflipsById(sweepIdA);
        twinFlipClaimable = claimable != 0;
        twinCarryClaimable = coinflip.previewFlipBackingById(sweepIdA) > claimable;
        _sweepDoorsExcept(_skipDoors(point));
        _logDoors(string.concat(_pointName(point), " at call ", vm.toString(twinChunkAt)));
        emit log_named_uint(string.concat("doors landed at ", _pointName(point)), _popcount(doorsLanded));
        _pinDoors(point);
    }

    function _popcount(uint256 x) internal pure returns (uint256 c) {
        for (; x != 0; x &= x - 1) ++c;
    }

    function _push(World memory w, Vm.Log memory l) internal pure {
        if (w.n == w.recs.length) {
            Vm.Log[] memory grown = new Vm.Log[](w.recs.length * 2);
            for (uint256 i; i < w.n; ++i) grown[i] = w.recs[i];
            w.recs = grown;
        }
        w.recs[w.n++] = l;
    }

    function _word(bytes memory d, uint256 i) internal pure returns (uint256 v) {
        assembly ("memory-safe") {
            v := mload(add(add(d, 32), mul(i, 32)))
        }
    }

    function _same(Vm.Log memory x, Vm.Log memory y) internal pure returns (bool) {
        return x.emitter == y.emitter && keccak256(abi.encode(x.topics)) == keccak256(abi.encode(y.topics))
            && keccak256(x.data) == keccak256(y.data);
    }

    /// @dev Records that differ, in order, up to the first misaligned pair; and whether the
    ///      record counts differ. With `report`, the first differences are logged.
    function _differences(World memory a, World memory b, string memory label, bool report)
        internal
        returns (uint256 diffs, bool counts)
    {
        uint256 n = a.n < b.n ? a.n : b.n;
        for (uint256 i; i < n; ++i) {
            if (_same(a.recs[i], b.recs[i])) continue;
            if (report && diffs < 40) _reportDiff(i, a.recs[i], b.recs[i], label);
            ++diffs;
            bool aligned = a.recs[i].emitter == b.recs[i].emitter && a.recs[i].topics.length == b.recs[i].topics.length
                && (a.recs[i].topics.length == 0 || a.recs[i].topics[0] == b.recs[i].topics[0]);
            if (!aligned) break;
        }
        counts = a.n != b.n;
    }

    function _compare(World memory a, World memory b, string memory label) internal {
        uint256 n = a.n < b.n ? a.n : b.n;
        (uint256 diffs,) = _differences(a, b, label, true);
        if (diffs != 0) {
            emit log_named_uint(string.concat("twin: differing records in ", label), diffs);
            fail();
            return;
        }
        if (a.n != b.n) {
            emit log_named_string("twin: record counts differ", label);
            emit log_named_uint("  A records", a.n);
            emit log_named_uint("  B records", b.n);
            Vm.Log memory extra = a.n > b.n ? a.recs[n] : b.recs[n];
            emit log_named_bytes32("  first extra record topic", extra.topics.length == 0 ? bytes32(0) : extra.topics[0]);
            emit log_named_address("  first extra record emitter", extra.emitter);
            fail();
            return;
        }
        emit log_named_string("twin: identical selection records", label);
        emit log_named_uint("  records", b.n);
        emit log_named_uint("  crank calls (A)", a.calls);
        emit log_named_uint("  crank calls (B)", b.calls);
    }

    function _reportDiff(uint256 i, Vm.Log memory x, Vm.Log memory y, string memory label) internal {
        emit log_named_string("twin: first differing record", label);
        emit log_named_uint("  index", i);
        emit log_named_address("  A emitter", x.emitter);
        emit log_named_address("  B emitter", y.emitter);
        emit log_named_bytes32("  A topic0", x.topics.length == 0 ? bytes32(0) : x.topics[0]);
        emit log_named_bytes32("  B topic0", y.topics.length == 0 ? bytes32(0) : y.topics[0]);
        for (uint256 t = 1; t < x.topics.length && t < y.topics.length; ++t) {
            if (x.topics[t] != y.topics[t]) {
                emit log_named_uint("  topic differs", t);
                emit log_named_bytes32("    A", x.topics[t]);
                emit log_named_bytes32("    B", y.topics[t]);
            }
        }
        uint256 words = (x.data.length < y.data.length ? x.data.length : y.data.length) / 32;
        for (uint256 w; w < words; ++w) {
            if (_word(x.data, w) != _word(y.data, w)) {
                emit log_named_uint("  data word differs", w);
                emit log_named_uint("    A", _word(x.data, w));
                emit log_named_uint("    B", _word(y.data, w));
            }
        }
        if (x.data.length != y.data.length) emit log_string("  data lengths differ");
    }

    function _assertKinds(World memory w, string memory label) internal {
        string[][] memory kinds = _kinds();
        for (uint256 k; k < kinds.length; ++k) {
            uint256 c;
            string memory name;
            for (uint256 a; a < kinds[k].length; ++a) {
                name = a == 0 ? kinds[k][a] : string.concat(name, " | ", kinds[k][a]);
                c += _count(w, keccak256(bytes(kinds[k][a])));
            }
            emit log_named_uint(string.concat("selection records ", label, ": ", name), c);
            assertGt(c, 0, string.concat("twin: the window ran its selection kind ", name));
        }
    }

    function _count(World memory w, bytes32 t) internal pure returns (uint256 c) {
        for (uint256 i; i < w.n; ++i) {
            if (w.recs[i].topics.length != 0 && w.recs[i].topics[0] == t) ++c;
        }
    }

    /// @dev One-alternative and two-alternative kinds, for the window tables.
    function _kind(string memory sig) internal pure returns (string[] memory k) {
        k = new string[](1);
        k[0] = sig;
    }

    function _kind(string memory a, string memory b) internal pure returns (string[] memory k) {
        k = new string[](2);
        k[0] = a;
        k[1] = b;
    }

    /// @dev A box's outcome: the opening record, its spins, or the record of the path a big roll
    ///      takes.
    function _boxKind() internal pure returns (string[] memory k) {
        k = new string[](6);
        k[5] = "BoxSpin(uint32,uint64,uint256,uint256,uint256)";
        k[0] = "LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)";
        k[1] = "LootBoxReward(uint32,uint8,uint256,uint256)";
        k[2] = "LootBoxWhalePassJackpot(uint32,uint256,uint24,uint32,uint24,uint24)";
        k[3] = "LootBoxDgnrsBatch(uint32,uint256,uint256)";
        k[4] = "LootBoxCrapsPasses(uint32,uint32,uint32,uint24)";
    }

    /// @dev Logs a count of every topic in the world, for the report.
    function _logTopicCounts(World memory w) internal {
        bytes32[] memory seen = new bytes32[](w.n);
        uint256[] memory count = new uint256[](w.n);
        uint256 kinds;
        for (uint256 i; i < w.n; ++i) {
            bytes32 t = w.recs[i].topics.length == 0 ? bytes32(0) : w.recs[i].topics[0];
            uint256 k;
            while (k < kinds && seen[k] != t) ++k;
            if (k == kinds) seen[kinds++] = t;
            ++count[k];
        }
        for (uint256 k; k < kinds; ++k) {
            emit log_named_uint(string.concat("topic count ", vm.toString(seen[k])), count[k]);
        }
    }
}
