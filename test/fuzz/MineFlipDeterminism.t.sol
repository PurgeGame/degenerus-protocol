// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {MultiLevelHandler} from "./handlers/MultiLevelHandler.sol";
import {sDGNRS} from "../../contracts/sDGNRS.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {GameFunding} from "../helpers/GameFunding.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {Coinflip} from "../../contracts/Coinflip.sol";
import {RngTwinHandler} from "./handlers/RngTwinHandler.sol";
import {DegenerusGame} from "../../contracts/DegenerusGame.sol";
import {MockVRFCoordinator} from "../../contracts/mocks/MockVRFCoordinator.sol";
import {MockStETH} from "../../contracts/mocks/MockStETH.sol";
import {DegenerusGameStorage} from "../../contracts/storage/DegenerusGameStorage.sol";

interface IMineEntries {
    function mineRun(uint32 gasMultiplierBps) external;
    function gameAdvance(uint32 gasMultiplierBps) external;
}

/// @notice A player and miner whose hooks misbehave: every ETH receipt, unknown call and ERC-721
///         receipt logs `Hook`, then reverts (mode 0), burns all its gas (mode 1) or re-enters both
///         crank entries before accepting (mode 2). As a miner it calls a crank entry and bubbles
///         the result.
contract MineFlipHostile {
    event Hook(uint8 mode, uint256 value, bytes4 selector);

    uint8 public immutable mode;
    address private immutable game;
    address private immutable sdgnrsAddr;

    constructor(uint8 mode_, address game_, address sdgnrs_) {
        mode = mode_;
        game = game_;
        sdgnrsAddr = sdgnrs_;
    }

    receive() external payable { _hook(); }

    fallback() external payable { _hook(); }

    function onERC721Received(address, address, uint256, bytes calldata) external returns (bytes4) {
        _hook();
        return this.onERC721Received.selector;
    }

    function _hook() private {
        emit Hook(mode, msg.value, msg.sig);
        if (mode == 0) revert("hostile hook");
        if (mode == 1) {
            uint256 x;
            while (true) x = uint256(keccak256(abi.encode(x)));
        }
        try IMineEntries(game).mineRun(0) {} catch {}
        try IMineEntries(sdgnrsAddr).gameAdvance(0) {} catch {}
    }

    /// @notice Mine through `entry`: 0 the Game's mineRun, 1 sDGNRS.gameAdvance, 2 both in one
    ///         transaction (the second's failure is swallowed).
    function mine(uint8 entry, uint32 mult) external {
        if (entry == 1) {
            IMineEntries(sdgnrsAddr).gameAdvance(mult);
            return;
        }
        IMineEntries(game).mineRun(mult);
        if (entry == 2) {
            try IMineEntries(sdgnrsAddr).gameAdvance(mult) {} catch {}
        }
    }
}

/// @dev The production Coinflip, used only for the storage locations of one wallet's stake lanes.
contract MineFlipStakeSlots is Coinflip {
    function ringBase(uint32 id) external view returns (bytes32 s) {
        uint256[15] storage r = coinflipStakeRing[id];
        assembly ("memory-safe") { s := r.slot }
    }

    function overflowBase(uint32 id) external view returns (bytes32 s) {
        mapping(uint24 => uint256) storage m = coinflipStakeOverflow[id];
        assembly ("memory-safe") { s := m.slot }
    }
}

/// @dev The storage locations of the Game's trait buckets (DegenerusGameStorage): the two parity
///      buffers' headers, their live bitmaps, the stale stamps and the buffer levels.
contract MineFlipTraitSlots is DegenerusGameStorage {
    function slots() external pure returns (uint256[6] memory s) {
        uint256 entry;
        uint256 live;
        uint256 staleSlot;
        uint256 staleOff;
        uint256 levelsSlot;
        uint256 levelsOff;
        assembly ("memory-safe") {
            entry := lvlTraitEntry.slot
            live := traitBucketLive.slot
            staleSlot := traitBucketStale.slot
            staleOff := traitBucketStale.offset
            levelsSlot := ticketBufferLevels.slot
            levelsOff := ticketBufferLevels.offset
        }
        s = [entry, live, staleSlot, staleOff, levelsSlot, levelsOff];
    }
}

/// @dev The identity tier of the twin-world campaign (RngTwinHandler._idSpec): for each record
///      that names a selection, a key of its selection fields.
contract MineFlipIdProbe is RngTwinHandler {
    constructor(DegenerusGame g, MockVRFCoordinator v, MockStETH st, address[] memory a, address e, address f)
        RngTwinHandler(g, v, st, a, address(0xB0B5), 0, e, f, "MFD_") {}

    function idKeyOf(Vm.Log memory l) external pure returns (bytes32) {
        return _idKey(l, _kindOf(l));
    }
}

/// @title MineFlipDeterminism -- the crank is a pure function of state and the VRF words
/// @notice From one snapshot of a mature game (level 14's purchase phase, the Decimator window
///         open) the same staged days run under a fixed VRF word sequence (each word is a
///         function of its request id) twice: a reference run of large calls (1e9 gas, 1x) by a
///         walletless keeper, and a variant run whose calls differ in gas, multiplier, miner,
///         entry and order. The staged days hold ticket purchases near and far (whale passes),
///         boxes, Degenerette bets in ETH and FLIP, Decimator burns, Craps windows and the
///         jackpot battle, AFKing subscribers and draws, growth bets, loans due at the next two
///         levels, sDGNRS redemption burns, coinflip deposits, WWXRP entries and deity boons.
///         Every protocol event, in order, and every storage slot either run writes, in every
///         account, plus every touched account's ETH balance, must end equal. Block time and
///         base fee are the same in both runs, every call of a day runs at the same timestamp,
///         and no miner holds mid-day credit. Left out (the allowlist), each with its reason
///         at its definition:
///         - per-call bookkeeping: MinerWork and Advance (`_collectLogs`, `_reportStages`);
///         - records whose grouping follows the chunk boundaries, compared as sums per key
///           (`_aggregate`);
///         - sDGNRS `_settlingReserveLeft`, a between-calls scratch field (`_differs`);
///         - with paid miners only: MinerBounty, the miners' own CoinflipStakeUpdated credits and
///           stake lanes (`_keepRecord`, `_allowedSlot`).
///         A protocol frame that fails inside a successful call (a declined unit rolled back at
///         its checkpoint) leaves its logs in the recording; that call's committed logs are
///         re-derived at the largest lower gas at which nothing fails (`cleanStep`).
///         In the minimum-gas run every list worker of a staged day must resume mid-list in a
///         later call (`_assertResumes`), so a worker that restarts its list each call diverges.
///         The interleaved variant runs player doors from the daily request to the read
///         certificate, while the request waits for its word and between mining calls after it.
///         Its identity records (RngTwinHandler._idSpec) must match the reference in order and
///         the Game's trait buckets at the certificate must equal the reference's; its amount
///         differences are listed. A control run under other words must differ in both.
///         Each run starts with `log_named_uint("rng-chunk-variant", k)` (0 for a reference);
///         after the assertion that variant k equals the reference, the test emits
///         `log_named_uint("rng-chunk-matched", k)`.
contract MineFlipDeterminism is DeployProtocol {

    address private constant KEEPER = address(0x3141);
    address private constant PAID = address(0x3142);
    address private constant CALLER = address(0x3143);
    uint256 private constant N_EOA = 4;
    uint256 private constant REF_GAS = 1_000_000_000;
    uint256 private constant MAX_GAS = 60_000_000;
    uint256 private constant CAPACITY = 32_768;
    uint256 private constant MAX_RECORDS = 65_536;
    uint256 private constant WORD_SEED = 0x6d696e65666c6970;

    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 private constant MINER_BOUNTY_SIG = keccak256("MinerBounty(uint8,address,uint256)");
    bytes32 private constant ADVANCE_SIG = keccak256("Advance(uint8,uint24)");
    bytes32 private constant TRAITS_SIG = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes32 private constant STAKE_SIG = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");
    bytes32 private constant HOOK_SIG = keccak256("Hook(uint8,uint256,bytes4)");
    bytes32 private constant COMPS_SIG = keccak256("CrapsCompsAccrued(uint256,uint256)");
    bytes32 private constant PLAYER_CREDITED_SIG = keccak256("PlayerCredited(uint32,uint256)");
    bytes32 private constant TRANSFER_SIG = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant GROWTH_PAID_SIG = keccak256("GrowthWinnersPaid(uint24,uint8,uint256,uint256,uint256)");
    bytes32 private constant PASSES_CREDITED_SIG = keccak256("CrapsPassesCredited(uint32,bool,uint256)");
    bytes32 private constant DGNRS_BATCH_SIG = keccak256("LootBoxDgnrsBatch(uint32,uint256,uint256)");
    bytes32 private constant SESSION_COMPLETED_SIG = keccak256("DailySessionCompleted(uint24,uint48)");
    bytes32 private constant JACKPOT_ETH_WIN_SIG = keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
    bytes4 private constant NO_WORK = bytes4(keccak256("NoWork()"));
    bytes4 private constant RNG_NOT_READY = bytes4(keccak256("RngNotReady()"));
    bytes4 private constant INSUFFICIENT = bytes4(keccak256("InsufficientExecutionGas()"));
    bytes4 private constant WORK_GAS_BOUND = bytes4(keccak256("WorkGasBound()"));

    uint8 private constant K_REFERENCE = 0;
    uint8 private constant K_MIN_GAS = 1;
    uint8 private constant K_MIN_PLUS = 2;
    uint8 private constant K_RANDOM = 3;
    uint8 private constant K_MINERS = 4;
    uint8 private constant K_BOUNTY = 5;
    uint8 private constant K_INTERLEAVE = 6;
    uint8 private constant K_EDGE = 7;

    uint8 private constant OP_STAGE = 0;
    uint8 private constant OP_FULFIL = 1;
    uint8 private constant OP_MINE = 2;
    uint8 private constant OP_NOOP = 3;
    uint8 private constant OP_DOOR = 4;

    struct Spec {
        uint8 op;
        uint8 entry;
        address miner;
        uint256 gas;
        uint32 mult;
        uint256 arg;
    }

    struct StepOut {
        bool ok;
        bytes err;
        address[] wAccount;
        bytes32[] wSlot;
        bytes32[] wPrev;
        address[] accounts;
        uint256[] oldBalances;
        bytes32[] recs;
        bytes32[] tops;
        bytes32[] t1s;
        bytes32[] idks;
        bool[] agg;
        uint256[] a1;
        uint256[] a2;
        uint256[] advs;
        uint8 first;
        bool ambiguous;
        uint256 swallowed;
        uint256 hooks;
        uint256 rawLogs;
        uint256 maxEntry;
    }

    struct Outcome {
        address[] kAccount;
        bytes32[] kSlot;
        bytes32[] initial;
        bytes32[] finals;
        bytes32[] keyTable;
        uint256 keyCount;
        address[] accounts;
        uint256[] initialBalances;
        uint256[] balances;
        bytes32[] accountTable;
        uint256 accountCount;
        bytes32[] recs;
        bytes32[] tops;
        bytes32[] t1s;
        bytes32[] idks;
        uint256 recCount;
        uint256 windowEnd;
        bool windowOpened;
        bytes32[] akeys;
        bytes32[] atops;
        bytes32[] at1s;
        uint256[] a1;
        uint256[] a2;
        uint256[] apos;
        uint256 aggCount;
        uint256[] advs;
        uint256 advCount;
        StepOut pend;
        bool hasPend;
        uint256 trimmed;
        uint256 unresolved;
        uint256 cleaned;
        uint256[] stops;
        uint256 stopCount;
        uint256 calls;
        uint256 failed;
        uint256 noops;
        uint256 ambiguous;
        uint256 swallowed;
        uint256 edgeProbes;
        uint256 edgeSwallowed;
        uint256 edgeCalls;
        uint256 hooks;
        uint256 firsts;
        uint256 stopKinds;
        uint256 doors;
        uint256 doorMined;
        uint256 maxEntry;
        uint256 doorsPending;
        uint256 doorsWord;
        uint256 entriesOk;
        uint256[24] resumes;
        uint256[32] landed;
        bytes32 traitOpen;
        bytes32 traitClose;
        uint256 traitOccOpen;
        uint256 traitOccClose;
        bytes32[] traitHeads;
    }

    MineFlipHostile[3] private hostile;
    MineFlipHostile private bountyMiner;
    uint32 private hostileMinerId;
    address[] private actors;
    uint32[] private ids;
    uint256[] private seats;
    uint32 private paidId;
    uint256 private rng;
    uint256[32] private doorLanded;
    mapping(address => bool) private harness;
    address private slotProbe;
    uint256 private edgeProbes;
    uint256 private edgeSwallowed;
    uint256 private edgeCalls;
    address private idProbe;
    bool private debugIds;
    uint256 private dayBase;
    uint256 private freshGame;
    /// @dev Nonzero only in the interleaved test's control run: every word then differs.
    uint256 private wordSalt;
    /// @dev The trait-bucket storage locations (MineFlipTraitSlots); set when `traitCheck` is on.
    uint256[6] private traitSlots;
    bool private traitCheck;

    // =====================================================================================
    // Fixture
    // =====================================================================================

    function setUp() public {
        _deployProtocol();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        freshGame = vm.snapshotState();
        MultiLevelHandler opening = new MultiLevelHandler(game, mockVRF, 1);
        opening.scriptedOpening();
        assertGe(game.currentLvl(), 10, "fixture: real mature opening");
        harness[address(opening)] = true;
        _setupActors();
    }

    /// @dev Players (four EOAs and the three hostile contracts) with ETH, FLIP, WWXRP, passes,
    ///      sDGNRS and seats; a paid EOA miner and a paid contract miner.
    function _setupActors() private {
        vm.deal(address(this), 400 ether);
        mockVRF.fundSubscriptionWithNative{value: 200 ether}(1);
        GameFunding.credit(2, 100 ether);
        for (uint256 i; i < N_EOA; ++i) actors.push(address(uint160(0xD7E0000 + i)));
        for (uint256 i; i < 3; ++i) {
            hostile[i] = new MineFlipHostile(uint8(i), address(game), address(sdgnrs));
            actors.push(address(hostile[i]));
            harness[address(hostile[i])] = true;
        }
        harness[address(this)] = true;
        harness[KEEPER] = true;
        harness[PAID] = true;
        harness[CALLER] = true;
        harness[address(vm)] = true;
        for (uint256 i; i < actors.length; ++i) {
            vm.deal(actors[i], 100_000 ether);
            vm.startPrank(address(game));
            coin.mintForGame_g152734(actors[i], 50_000_000);
            wwxrp.mintPrize(actors[i], 1_000_000);
            vm.stopPrank();
        }
        _settle();
        for (uint256 i; i < actors.length; ++i) {
            bool passed = _door(2, actors[i], address(game), 20 ether, abi.encodeWithSignature(
                "purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
            console2.log("fixture whale pass", i, passed);
            if (game.walletIdOf_g3120(actors[i]) == 0) _giveWalletId(actors[i]);
            ids.push(game.walletIdOf_g3120(actors[i]));
        }
        console2.log("fixture deity pass", _door(2, actors[0], address(game), 400 ether, abi.encodeWithSignature(
            "purchaseDeityPass(uint32,uint8,bytes32)", uint32(0), uint8(3), bytes32(0))));
        uint256 allocation = sdgnrs.totalSupply() / 60;
        for (uint256 i; i < actors.length; i += 2) {
            vm.prank(address(game));
            sdgnrs.transferFromPool_g106128(sDGNRS.Pool.Reward, actors[i], allocation / 4);
        }
        for (uint256 i; i < actors.length; ++i) seats.push(_grantSeat(actors[i]));
        paidId = _giveWalletId(PAID);
        bountyMiner = new MineFlipHostile(2, address(game), address(sdgnrs));
        harness[address(bountyMiner)] = true;
        hostileMinerId = _giveWalletId(address(bountyMiner));
        slotProbe = address(0x51075);
        vm.etch(slotProbe, type(MineFlipStakeSlots).runtimeCode);
        harness[slotProbe] = true;
        _settle();
    }

    /// @dev A window whose day seals a growth round that has winners: from the live window, stage
    ///      and settle day by day (growth bets land while betting is open) until a day's crank
    ///      pays growth winners; the state before that day's staging is restored and the day's
    ///      staging index is kept in `dayBase`.
    function _toGrowthWindow() private {
        _toWindow();
        for (uint256 d; d < 30; ++d) {
            uint256 snap = vm.snapshotState();
            _stageDay(100 + d);
            vm.warp(vm.getBlockTimestamp() + 1 days + 1);
            vm.recordLogs();
            _settle();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bool paid;
            for (uint256 i; i < logs.length && !paid; ++i) {
                paid = logs[i].emitter == address(parimutuel) && logs[i].topics.length != 0
                    && logs[i].topics[0] == GROWTH_PAID_SIG;
            }
            if (paid) {
                assertTrue(vm.revertToStateAndDelete(snap));
                dayBase = 100 + d;
                emit log_named_uint("fixture: growth winners are paid on window day", d);
                return;
            }
            vm.deleteStateSnapshot(snap);
        }
        fail("fixture: no growth round with winners sealed");
    }

    /// @dev The compared windows of the live game start in level 14's purchase phase, with the
    ///      Decimator window open, so the 14 -> 15 transition and its Decimator round fall
    ///      inside them.
    function _toWindow() private {
        _climb(14, 60, 1_500 ether);
        assertTrue(game.decimatorActive(), "fixture: the Decimator window is open");
        (,,, uint24 round, bool open, uint8 phaseDay) = game.getGrowth(0);
        emit log_named_uint("fixture: growth bets placed", doorLanded[11]);
        emit log_named_uint("fixture: growth round", round);
        emit log_named_uint("fixture: growth betting open", open ? 1 : 0);
        emit log_named_uint("fixture: growth phase day", phaseDay);
    }

    function _word(uint256 request) private view returns (uint256) {
        if (wordSalt == 0) return uint256(keccak256(abi.encode(WORD_SEED, request))) | 2;
        return uint256(keccak256(abi.encode(WORD_SEED, wordSalt, request))) | 2;
    }

    function _pending() private view returns (bool) {
        uint256 request = mockVRF.lastRequestId();
        if (request == 0) return false;
        (,, bool done) = mockVRF.pendingRequests(request);
        return !done;
    }

    function _settle() private {
        for (uint256 i; i < 4_000; ++i) {
            if (_pending()) mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), _word(mockVRF.lastRequestId()));
            if (game.nextMinerAction() == 0) return;
            vm.prank(KEEPER);
            game.mineRun{gas: 30_000_000}(0);
        }
        fail("fixture: engine did not settle");
    }

    function _rand() private returns (uint256) {
        rng = uint256(keccak256(abi.encode(rng)));
        return rng;
    }

    // =====================================================================================
    // Player doors (staged identically in every run; the interleaved variant also uses them
    // between mining calls)
    // =====================================================================================

    function _door(uint256 k, address who, address target, uint256 value, bytes memory data) private returns (bool ok) {
        vm.prank(who);
        (ok,) = target.call{value: value}(data);
        if (ok) ++doorLanded[k];
    }

    function _purchase(uint256 k, address who, uint256 qty, uint256 boxOrder, uint256 value) private returns (bool) {
        return _door(k, who, address(game), value, abi.encodeWithSignature(
            "purchaseOrderFor(uint32,uint256,uint256,bytes32,uint8,bool)", uint32(0), qty, boxOrder, bytes32(0),
            uint8(MintPaymentKind.DirectEth), false));
    }

    /// @dev One day's player actions. Every run stages the same day from the same state.
    function _stageDay(uint256 day) private {
        (,,,, uint256 price) = game.purchaseInfo_g1027();
        uint256 box = (20 + uint256(keccak256(abi.encode(WORD_SEED, day, "box"))) % 101) * 1 ether;
        uint256 qty = 400 * (8 + uint256(keccak256(abi.encode(WORD_SEED, day, "qty"))) % 40);
        _purchase(0, actors[1], qty, BoxOrderLib.boCustomFloor(box), price * qty / 400 + box);
        _purchase(1, actors[3], 0, BoxOrderLib.boLarges(3), 25 * price * 3);
        _purchase(2, actors[5], 4_000, BoxOrderLib.boCustomFloor(5 ether), price * 10 + 5 ether);
        _purchase(3, actors[6], 400 * 30, 0, price * 30);
        _door(4, actors[4], address(game), 20 ether, abi.encodeWithSignature(
            "purchaseWhalePass(uint32,uint256,bytes32)", uint32(0), uint256(1), bytes32(0)));
        _door(5, actors[1], address(game), 0.05 ether, abi.encodeWithSignature(
            "betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(0), uint128(0.01 ether), uint8(5),
            uint8(day % 24)));
        _door(6, actors[6], address(game), 0, abi.encodeWithSignature(
            "betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(1), uint128(2_000), uint8(10), uint8(7)));
        _door(7, actors[2], address(coin), 0, abi.encodeWithSignature(
            "decimatorBurn(uint32,uint256,uint32)", uint32(0), uint256(50_000), uint32(0)));
        _door(8, actors[4], address(coin), 0, abi.encodeWithSignature(
            "decimatorBurn(uint32,uint256,uint32)", uint32(0), uint256(20_000), uint32(1)));
        _door(9, actors[0], ContractAddresses.CRAPS, 0, abi.encodeWithSignature(
            "playCraps(uint32,uint32,uint16)", uint32(0), uint32(0), uint16(1)));
        for (uint256 p; p < 6; ++p) {
            _door(10, actors[5], ContractAddresses.CRAPS, 0, abi.encodeWithSignature(
                "throwCraps(uint32,uint256,uint32,uint16)", uint32(0), p, uint32(1), uint16(1)));
        }
        for (uint256 i; i < actors.length; ++i) {
            _door(11, actors[i], address(parimutuel), 0, abi.encodeWithSignature(
                "placeBet(uint32,bool)", uint32(0), (day + i) % 2 == 0));
        }
        // Several loans due at the next level, so their seizure spans calls at minimum gas.
        for (uint256 b; b < 3; ++b) {
            _door(12, actors[b == 0 ? 6 : (b == 1 ? 0 : 3)], address(game), 0, abi.encodeWithSignature(
                "borrow(uint32,uint24,uint256,uint256)", uint32(0), uint24(game.currentLvl() + 1), type(uint256).max,
                uint256(0)));
        }
        _door(13, actors[2], address(game), 0, abi.encodeWithSignature(
            "borrow(uint32,uint24,uint256,uint256)", uint32(0), uint24(game.currentLvl() + 2), type(uint256).max,
            uint256(0)));
        for (uint256 i; i < actors.length; i += 2) {
            uint256 holding = sdgnrs.balanceOf(actors[i]);
            if (holding > 16) _door(14, actors[i], address(sdgnrs), 0, abi.encodeWithSignature("burn(uint256)", holding / 16));
        }
        _door(15, actors[1], address(wwxrp), 0, abi.encodeWithSignature("enterDraw(uint32,uint256)", uint32(0), uint256(500)));
        _door(16, actors[3], address(coinflip), 0, abi.encodeWithSignature(
            "playCoinflip(uint32,uint256)", uint32(0), uint256(10_000)));
        _door(17, actors[5], address(coinflip), 0, abi.encodeWithSignature(
            "playCoinflip(uint32,uint256)", uint32(0), uint256(25_000)));
        if (day == 0) {
            _door(18, actors[2], address(game), 3 ether, abi.encodeWithSignature(
                "subscribe(uint32,bool,uint8,uint256)", uint32(0), false, uint8(3), seats[2]));
            _door(19, actors[4], address(game), 3 ether, abi.encodeWithSignature(
                "subscribe(uint32,bool,uint8,uint256)", uint32(0), true, uint8(4), seats[4]));
            _door(20, actors[5], address(game), 3 ether, abi.encodeWithSignature(
                "subscribe(uint32,bool,uint8,uint256)", uint32(0), true, uint8(2), seats[5]));
        }
        _door(21, actors[0], address(game), 1 ether, abi.encodeWithSignature("depositAfkingFunding(uint32)", ids[4]));
        _door(22, actors[0], address(game), 0, abi.encodeWithSignature(
            "giveBoon(uint32,uint32,uint8)", uint32(0), ids[1 + day % 6], uint8(day % 3)));
        _door(23, actors[3], address(game), 0.5 ether, abi.encodeWithSignature(
            "purchaseLazyPass(uint32,bytes32)", uint32(0), bytes32(0)));
    }

    /// @dev Doors a player may use between mining calls (whatever the lock state allows), for the
    ///      interleaved variant. Returns whether it landed.
    function _liveDoor(uint256 pick) private returns (bool) {
        address who = actors[pick % actors.length];
        uint256 which = (pick >> 8) % 8;
        if (debugIds) {
            emit log_named_uint("door kind", which);
            emit log_named_uint("  actor wallet", ids[pick % actors.length]);
        }
        if (which == 0) {
            (,,,, uint256 price) = game.purchaseInfo_g1027();
            return _purchase(24, who, 800, BoxOrderLib.boCustomFloor(1 ether), price * 2 + 1 ether);
        }
        if (which == 1) {
            return _door(25, who, address(coinflip), 0, abi.encodeWithSignature(
                "playCoinflip(uint32,uint256)", uint32(0), uint256(3_000)));
        }
        if (which == 2) {
            return _door(26, who, address(game), 0.5 ether, abi.encodeWithSignature("depositAfkingFunding(uint32)", uint32(0)));
        }
        if (which == 3) {
            return _door(27, who, address(game), 0.02 ether, abi.encodeWithSignature(
                "betDegenerette(uint32,uint8,uint128,uint8,uint8)", uint32(0), uint8(0), uint128(0.01 ether), uint8(2),
                uint8(pick % 24)));
        }
        if (which == 4) {
            uint256 holding = sdgnrs.balanceOf(who);
            return holding > 64 && _door(28, who, address(sdgnrs), 0, abi.encodeWithSignature("burn(uint256)", holding / 64));
        }
        if (which == 5) {
            return _door(29, who, address(game), 0, abi.encodeWithSignature("claimClaimable(uint32)", uint32(0)));
        }
        if (which == 6) {
            return _door(30, who, address(coinflip), 0, abi.encodeWithSignature(
                "claimCoinflips(uint32,uint256)", uint32(0), uint256(0)));
        }
        return _door(31, who, address(wwxrp), 0, abi.encodeWithSignature("enterDraw(uint32,uint256)", uint32(0), uint256(100)));
    }

    // =====================================================================================
    // One recorded step
    // =====================================================================================

    function _exec(Spec memory s) private returns (bool ok, bytes memory err) {
        if (s.op == OP_STAGE) {
            _stageDay(s.arg);
            return (true, "");
        }
        if (s.op == OP_FULFIL) {
            if (!_pending()) return (false, "");
            uint256 request = mockVRF.lastRequestId();
            mockVRF.fulfillRandomWords(request, _word(request));
            return (true, "");
        }
        if (s.op == OP_DOOR) return (_liveDoor(s.arg), "");
        if (s.op == OP_NOOP) {
            vm.prank(s.miner);
            if (s.arg % 3 == 0) return address(game).call(abi.encodeWithSignature("minerAction()"));
            if (s.arg % 3 == 1) return address(game).call(abi.encodeWithSignature("nextMinerAction()"));
            return address(game).call{gas: 60_000}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
        }
        if (s.entry == 0) {
            vm.prank(s.miner);
            try IMineEntries(address(game)).mineRun{gas: s.gas}(s.mult) {
                return (true, "");
            } catch (bytes memory e) {
                return (false, e);
            }
        }
        if (s.entry == 1) {
            vm.prank(s.miner);
            try IMineEntries(address(sdgnrs)).gameAdvance{gas: s.gas}(s.mult) {
                return (true, "");
            } catch (bytes memory e) {
                return (false, e);
            }
        }
        try MineFlipHostile(payable(s.miner)).mine{gas: s.gas}(s.entry - 2, s.mult) {
            return (true, "");
        } catch (bytes memory e) {
            return (false, e);
        }
    }

    /// @dev One step, run as an external self-call so its recording memory is freed on return.
    function recordedStep(Spec memory s) external returns (StepOut memory o) {
        require(msg.sender == address(this), "self only");
        vm.getRecordedLogs();
        vm.recordLogs();
        vm.startStateDiffRecording();
        (o.ok, o.err) = _exec(s);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (s.op == OP_DOOR) logs = _hookMinedLogs(logs);
        if (s.op == OP_MINE) logs = _toLastMinerWork(logs);
        _collectWrites(o, acc);
        _collectLogs(o, logs);
        if (debugIds) _debugLogs(s, o, logs);
        if (o.ok) o.swallowed = _swallowed(acc);
        if (o.swallowed != 0) _reportSwallowed(acc);
    }

    /// @dev Diagnostics for the interleaved variant: every identity record of a step, and the
    ///      door each door step ran.
    function _debugLogs(Spec memory s, StepOut memory o, Vm.Log[] memory logs) private {
        if (s.op == OP_DOOR) {
            emit log_named_uint(o.ok ? "door landed (pick)" : "door refused (pick)", s.arg);
            return;
        }
        if (!o.ok) return;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            if (harness[l.emitter] || l.topics.length == 0) continue;
            if (MineFlipIdProbe(idProbe).idKeyOf(l) == bytes32(0) && l.topics[0] != TRAITS_SIG) continue;
            emit log_named_bytes32("id record", l.topics[0]);
            if (l.topics.length > 1) emit log_named_bytes32("  t1", l.topics[1]);
            if (l.topics.length > 2) emit log_named_bytes32("  t2", l.topics[2]);
            emit log_named_uint("  w0", _w(l.data, 0));
            emit log_named_uint("  w1", _w(l.data, 1));
        }
    }

    function _reportSwallowed(Vm.AccountAccess[] memory acc) private {
        for (uint256 i; i < acc.length; ++i) {
            if (!acc[i].reverted || acc[i].depth < 2 || harness[acc[i].account]) continue;
            if (acc[i].kind == VmSafe.AccountAccessKind.Resume) continue;
            for (uint256 j = i; j > 0; --j) {
                Vm.AccountAccess memory p = acc[j - 1];
                if (p.depth + 1 != acc[i].depth) continue;
                if (!p.reverted && !harness[p.account]) {
                    emit log_named_address("swallowed inner failure: callee", acc[i].account);
                    emit log_named_address("  caller", acc[i].accessor);
                    emit log_named_uint("  kind", uint256(acc[i].kind));
                    emit log_named_uint("  depth", acc[i].depth);
                    emit log_named_bytes("  calldata head", _head(acc[i].data));
                }
                break;
            }
        }
    }

    /// @dev The logs of mining that a hostile player's hook ran inside a door call (mode 2
    ///      re-enters both crank entries when paid): from the first Hook record to the last
    ///      MinerWork the Game logged after it. The door's own records (before the payment and
    ///      after its hook returns) are left out; the mined records are compared like any
    ///      mining call's.
    function _hookMinedLogs(Vm.Log[] memory logs) private view returns (Vm.Log[] memory out) {
        uint256 first = type(uint256).max;
        uint256 last;
        for (uint256 i; i < logs.length; ++i) {
            bytes32 t0_ = logs[i].topics.length == 0 ? bytes32(0) : logs[i].topics[0];
            if (first == type(uint256).max) {
                if (harness[logs[i].emitter] && t0_ == HOOK_SIG) first = i;
            } else if (logs[i].emitter == address(game) && t0_ == MINER_WORK_SIG) {
                last = i;
            }
        }
        if (first == type(uint256).max || last <= first) return new Vm.Log[](0);
        out = new Vm.Log[](last - first + 1);
        for (uint256 i = first; i <= last; ++i) out[i - first] = logs[i];
    }

    /// @dev A mining step's logs up to the Game's last MinerWork record. A crank call logs
    ///      MinerWork last, so later logs come from a crank call that failed inside the step and
    ///      was swallowed by a contract miner (`MineFlipHostile.mine` entry 2: the gameAdvance
    ///      after the mineRun); the recording keeps a failed frame's logs, and its state is
    ///      rolled back, so they are left out.
    function _toLastMinerWork(Vm.Log[] memory logs) private view returns (Vm.Log[] memory) {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(game) && logs[i].topics.length != 0 && logs[i].topics[0] == MINER_WORK_SIG) {
                n = i + 1;
            }
        }
        assembly ("memory-safe") { mstore(logs, n) }
        return logs;
    }

    function _head(bytes memory d) private pure returns (bytes memory h) {
        h = new bytes(d.length < 4 ? d.length : 4);
        for (uint256 i; i < h.length; ++i) h[i] = d[i];
    }

    /// @dev Calls of a successful step that failed while the protocol frame that made them went
    ///      on: a protocol frame that swallowed a failure (a try/catch, a low-level call, a
    ///      bounded dependency call). Frames of harness accounts (hostile hooks) are left out.
    function _swallowed(Vm.AccountAccess[] memory acc) private view returns (uint256 n) {
        for (uint256 i; i < acc.length; ++i) {
            if (!acc[i].reverted || acc[i].depth < 2 || harness[acc[i].account]) continue;
            if (acc[i].kind == VmSafe.AccountAccessKind.Resume) continue;
            for (uint256 j = i; j > 0; --j) {
                Vm.AccountAccess memory p = acc[j - 1];
                if (p.depth + 1 != acc[i].depth) continue;
                if (!p.reverted && !harness[p.account]) ++n;
                break;
            }
        }
    }

    function _collectWrites(StepOut memory o, Vm.AccountAccess[] memory acc) private view {
        uint256 writes;
        for (uint256 i; i < acc.length; ++i) {
            for (uint256 j; j < acc[i].storageAccesses.length; ++j) {
                if (acc[i].storageAccesses[j].isWrite) ++writes;
            }
            if (o.ok && acc[i].reverted && !harness[acc[i].account] && acc[i].kind != VmSafe.AccountAccessKind.StaticCall
                && acc[i].kind != VmSafe.AccountAccessKind.Resume) o.ambiguous = true;
        }
        o.wAccount = new address[](writes);
        o.wSlot = new bytes32[](writes);
        o.wPrev = new bytes32[](writes);
        o.accounts = new address[](acc.length);
        o.oldBalances = new uint256[](acc.length);
        uint256 k;
        for (uint256 i; i < acc.length; ++i) {
            o.accounts[i] = acc[i].account;
            o.oldBalances[i] = acc[i].oldBalance;
            for (uint256 j; j < acc[i].storageAccesses.length; ++j) {
                Vm.StorageAccess memory st = acc[i].storageAccesses[j];
                if (!st.isWrite) continue;
                o.wAccount[k] = st.account;
                o.wSlot[k] = st.slot;
                o.wPrev[k] = st.previousValue;
                ++k;
            }
        }
    }

    function _w(bytes memory d, uint256 k) private pure returns (uint256 v) {
        if (d.length < (k + 1) * 32) return 0;
        assembly ("memory-safe") { v := mload(add(add(d, 32), mul(k, 32))) }
    }

    /// @dev The records whose grouping follows the chunk boundaries while their sums do not,
    ///      compared as sums per key instead of one by one, in order. Each returns its key (the
    ///      emitter, every topic and the data words that name something) and up to two summed
    ///      words; a running balance word is left out (the final balance is in storage):
    ///      - TraitsGenerated: one record per solo run, sized by the gas at hand
    ///        (TicketModule._solo); key: wallet and stream (run offset and replay bit cleared),
    ///        sum: entries.
    ///      - CoinflipStakeUpdated: one per credit batch; Craps and jackpot settlements credit
    ///        a batch per chunk (Coinflip.creditFlipBatch); key: wallet and day, sum: amount.
    ///      - CrapsCompsAccrued: one per sweep chunk (JackpotBattle); sum: amount.
    ///      - PlayerCredited and every ERC-20 Transfer (three topics, one data word, any
    ///        emitter): Degenerette flushes credits per owner run within a chunk
    ///        (DegeneretteModule); key: emitter and wallet or (from, to), sum: amount.
    ///      - GrowthWinnersPaid: one per paid run (Parimutuel._payRun); key: round, outcome and the
    ///        per-winner payout, sum: count (the run's first index is left out).
    ///      - CrapsPassesCredited: one per batch; key: wallet and lane, sum: count.
    ///      - LootBoxDgnrsBatch: one per ETH-spin batch; key: wallet, sums: requested and paid.
    function _aggregate(Vm.Log memory l, bytes32 t0_)
        private
        view
        returns (bool agg, bytes32 key, uint256 s1, uint256 s2)
    {
        bytes memory d = l.data;
        if (l.emitter == address(game) && t0_ == TRAITS_SIG) {
            uint256 base = _w(d, 0) & ~((uint256(1) << 255) | type(uint32).max);
            return (true, keccak256(abi.encode(l.emitter, l.topics, base)), _w(d, 1), 0);
        }
        if (t0_ == STAKE_SIG || t0_ == COMPS_SIG || t0_ == PLAYER_CREDITED_SIG
            || (t0_ == TRANSFER_SIG && l.topics.length == 3 && d.length == 32)) {
            return (true, keccak256(abi.encode(l.emitter, l.topics)), _w(d, 0), 0);
        }
        if (t0_ == GROWTH_PAID_SIG) {
            return (true, keccak256(abi.encode(l.emitter, l.topics, _w(d, 0), _w(d, 3))), _w(d, 2), 0);
        }
        if (t0_ == PASSES_CREDITED_SIG) return (true, keccak256(abi.encode(l.emitter, l.topics, _w(d, 0))), _w(d, 1), 0);
        if (t0_ == DGNRS_BATCH_SIG) return (true, keccak256(abi.encode(l.emitter, l.topics)), _w(d, 0), _w(d, 1));
    }

    /// @dev The compared records of one step, in emission order: ordered records (keyed by
    ///      the whole log) and summed records (`_aggregate`, keyed by their key). MinerWork and
    ///      Advance are taken apart (see `_keepRecord`); a failed call's logs are dropped.
    function _collectLogs(StepOut memory o, Vm.Log[] memory logs) private view {
        o.rawLogs = logs.length;
        o.recs = new bytes32[](logs.length);
        o.tops = new bytes32[](logs.length);
        o.t1s = new bytes32[](logs.length);
        o.idks = new bytes32[](logs.length);
        o.agg = new bool[](logs.length);
        o.a1 = new uint256[](logs.length);
        o.a2 = new uint256[](logs.length);
        o.advs = new uint256[](logs.length);
        o.first = 255;
        uint256 n;
        uint256 a;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            bytes32 t0_ = l.topics.length == 0 ? bytes32(0) : l.topics[0];
            if (harness[l.emitter]) {
                if (t0_ == HOOK_SIG) ++o.hooks;
                continue;
            }
            if (!o.ok) continue;
            if (l.emitter == address(game) && t0_ == MINER_WORK_SIG) {
                (uint8 first,,) = abi.decode(l.data, (uint8, uint256, uint256));
                o.first = first;
                continue;
            }
            if (l.emitter == address(game) && t0_ == JACKPOT_ETH_WIN_SIG && _w(l.data, 1) > o.maxEntry) {
                o.maxEntry = _w(l.data, 1);
            }
            if (l.emitter == address(game) && t0_ == ADVANCE_SIG) {
                (uint8 stage, uint24 lvl) = abi.decode(l.data, (uint8, uint24));
                o.advs[a++] = (uint256(stage) << 32) | lvl;
                continue;
            }
            (bool isAgg, bytes32 key, uint256 s1, uint256 s2) = _aggregate(l, t0_);
            o.agg[n] = isAgg;
            o.recs[n] = isAgg ? key : keccak256(abi.encode(l.emitter, l.topics, l.data));
            o.a1[n] = s1;
            o.a2[n] = s2;
            o.tops[n] = t0_;
            o.t1s[n] = l.topics.length > 1 ? l.topics[1] : bytes32(0);
            if (!isAgg && idProbe != address(0)) o.idks[n] = MineFlipIdProbe(idProbe).idKeyOf(l);
            ++n;
        }
        _shrink(o.recs, n);
        _shrink(o.tops, n);
        _shrink(o.t1s, n);
        _shrink(o.idks, n);
        _shrinkU(o.a1, n);
        _shrinkU(o.a2, n);
        uint256[] memory advs = o.advs;
        assembly ("memory-safe") { mstore(advs, a) }
        bool[] memory flags = o.agg;
        assembly ("memory-safe") { mstore(flags, n) }
    }

    function _shrink(bytes32[] memory x, uint256 n) private pure {
        assembly ("memory-safe") { mstore(x, n) }
    }

    function _shrinkU(uint256[] memory x, uint256 n) private pure {
        assembly ("memory-safe") { mstore(x, n) }
    }

    // =====================================================================================
    // Folding steps into a run's outcome
    // =====================================================================================

    function _newOutcome() private pure returns (Outcome memory o) {
        o.kAccount = new address[](CAPACITY);
        o.kSlot = new bytes32[](CAPACITY);
        o.initial = new bytes32[](CAPACITY);
        o.finals = new bytes32[](CAPACITY);
        o.keyTable = new bytes32[](CAPACITY * 2);
        o.accounts = new address[](CAPACITY / 8);
        o.initialBalances = new uint256[](CAPACITY / 8);
        o.balances = new uint256[](CAPACITY / 8);
        o.accountTable = new bytes32[](CAPACITY / 4);
        o.recs = new bytes32[](MAX_RECORDS);
        o.tops = new bytes32[](MAX_RECORDS);
        o.t1s = new bytes32[](MAX_RECORDS);
        o.idks = new bytes32[](MAX_RECORDS);
        o.akeys = new bytes32[](MAX_RECORDS);
        o.atops = new bytes32[](MAX_RECORDS);
        o.at1s = new bytes32[](MAX_RECORDS);
        o.a1 = new uint256[](MAX_RECORDS);
        o.a2 = new uint256[](MAX_RECORDS);
        o.apos = new uint256[](MAX_RECORDS);
        o.advs = new uint256[](MAX_RECORDS / 8);
        o.stops = new uint256[](MAX_RECORDS / 8);
    }

    function _hash(address account, bytes32 slot) private pure returns (bytes32 h) {
        h = keccak256(abi.encode(account, slot));
        if (h == bytes32(0)) h = bytes32(uint256(1));
    }

    function _insert(bytes32[] memory table, bytes32 h) private pure returns (bool added) {
        uint256 mask = table.length - 1;
        for (uint256 i = uint256(h) & mask; ; i = (i + 1) & mask) {
            if (table[i] == h) return false;
            if (table[i] == bytes32(0)) {
                table[i] = h;
                return true;
            }
        }
    }

    function _contains(bytes32[] memory table, bytes32 h) private pure returns (bool) {
        uint256 mask = table.length - 1;
        for (uint256 i = uint256(h) & mask; ; i = (i + 1) & mask) {
            if (table[i] == h) return true;
            if (table[i] == bytes32(0)) return false;
        }
    }

    function _fold(Outcome memory o, StepOut memory st, bool records) private view {
        for (uint256 i; i < st.wAccount.length; ++i) {
            if (harness[st.wAccount[i]]) continue;
            if (!_insert(o.keyTable, _hash(st.wAccount[i], st.wSlot[i]))) continue;
            require(o.keyCount < CAPACITY, "harness: raise CAPACITY");
            o.kAccount[o.keyCount] = st.wAccount[i];
            o.kSlot[o.keyCount] = st.wSlot[i];
            o.initial[o.keyCount] = st.wPrev[i];
            ++o.keyCount;
        }
        for (uint256 i; i < st.accounts.length; ++i) {
            if (harness[st.accounts[i]]) continue;
            if (!_insert(o.accountTable, _hash(st.accounts[i], bytes32(0)))) continue;
            require(o.accountCount < CAPACITY / 8, "harness: raise CAPACITY");
            o.accounts[o.accountCount] = st.accounts[i];
            o.initialBalances[o.accountCount] = st.oldBalances[i];
            ++o.accountCount;
        }
        // Advance records: each distinct stage record once, in order of first appearance.
        for (uint256 i; i < st.advs.length; ++i) {
            bool seen;
            for (uint256 k; k < o.advCount && !seen; ++k) seen = o.advs[k] == st.advs[i];
            if (!seen && o.advCount < MAX_RECORDS / 8) o.advs[o.advCount++] = st.advs[i];
        }
        records;
        if (st.first != 255) o.firsts |= uint256(1) << st.first;
        if (st.ambiguous) ++o.ambiguous;
        if (st.maxEntry > o.maxEntry) o.maxEntry = st.maxEntry;
        o.swallowed += st.swallowed;
        o.hooks += st.hooks;
    }

    function _foldLogs(Outcome memory o, StepOut memory st, uint256 count) private pure {
        for (uint256 i; i < count; ++i) {
            if (st.agg[i]) {
                require(o.aggCount < MAX_RECORDS, "harness: raise MAX_RECORDS");
                o.akeys[o.aggCount] = st.recs[i];
                o.atops[o.aggCount] = st.tops[i];
                o.at1s[o.aggCount] = st.t1s[i];
                o.a1[o.aggCount] = st.a1[i];
                o.a2[o.aggCount] = st.a2[i];
                o.apos[o.aggCount] = o.recCount;
                ++o.aggCount;
            } else {
                require(o.recCount < MAX_RECORDS, "harness: raise MAX_RECORDS");
                o.recs[o.recCount] = st.recs[i];
                o.tops[o.recCount] = st.tops[i];
                o.t1s[o.recCount] = st.t1s[i];
                o.idks[o.recCount] = st.idks[i];
                ++o.recCount;
            }
        }
    }

    /// @dev The longest tail of `p` that the start of `nx` repeats (summed records match by key,
    ///      ordered records by the whole log).
    function _overlap(StepOut memory p, StepOut memory nx) private pure returns (uint256) {
        uint256 lp = p.recs.length;
        uint256 max = lp < nx.recs.length ? lp : nx.recs.length;
        for (uint256 k = max; k > 0; --k) {
            bool same = true;
            for (uint256 i; i < k && same; ++i) {
                same = p.recs[lp - k + i] == nx.recs[i] && p.agg[lp - k + i] == nx.agg[i];
            }
            if (same) return k;
        }
        return 0;
    }

    function _settlePending(Outcome memory o, StepOut memory nx) private pure {
        if (!o.hasPend) return;
        uint256 lp = o.pend.recs.length;
        uint256 k = nx.recs.length == 0 && !nx.ok ? 0 : _overlap(o.pend, nx);
        if (k == 0 && lp != 0) ++o.unresolved;
        o.trimmed += k;
        _foldLogs(o, o.pend, lp - k);
        o.hasPend = false;
    }

    /// @dev A successful call in which a protocol frame failed and the call went on (a worker's
    ///      declined or overrun unit, rolled back at its checkpoint) still carries that frame's
    ///      logs in the recording. The frame is the call's last unit and runs again first in the
    ///      next call, so its logs are the tail of this call's records that the next mining
    ///      call's records start with: that tail is dropped (`trimmed`). A tail that the next call
    ///      does not repeat stays, is compared with the reference like any record, and is
    ///      counted (`unresolved`).
    /// @notice The committed logs of a mining call in which a protocol frame failed and the call
    ///         went on. From the state before the call (`pre`), bisect the call's gas down to
    ///         the largest gas at which no frame fails; the engine then stops before the failing
    ///         unit (its admission is checked before it is called), so that call commits the
    ///         same writes and logs only what committed. `digest` (the original call's written
    ///         slots and their values) must match, or `found` is false. Restores the state after
    ///         the original call before returning.
    function cleanStep(Spec memory s, uint256 pre, address[] memory wa, bytes32[] memory ws, bytes32 digest)
        external
        returns (StepOut memory c, bool found)
    {
        require(msg.sender == address(this), "self only");
        uint256 post = vm.snapshotState();
        uint256 lo = 21_000;
        uint256 hi = s.gas;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(pre);
            (bool ok,, uint256 sw) = _probeTree(s, mid, address(0), address(0));
            if (ok && sw != 0) hi = mid;
            else lo = mid;
        }
        vm.revertToState(pre);
        Spec memory t = s;
        t.gas = lo;
        c = this.recordedStep(t);
        found = c.ok && c.swallowed == 0 && _digest(wa, ws) == digest;
        vm.revertToStateAndDelete(post);
    }

    function _digest(address[] memory wa, bytes32[] memory ws) private view returns (bytes32 h) {
        for (uint256 i; i < wa.length; ++i) h = keccak256(abi.encode(h, wa[i], ws[i], vm.load(wa[i], ws[i])));
    }

    function _step(Outcome memory o, Spec memory s) private returns (StepOut memory st) {
        uint256 pre = s.op == OP_MINE ? vm.snapshotState() : 0;
        st = this.recordedStep(s);
        if (s.op == OP_MINE && st.ok && st.swallowed != 0) {
            (StepOut memory c, bool found) = this.cleanStep(s, pre, st.wAccount, st.wSlot, _digest(st.wAccount, st.wSlot));
            if (found) {
                ++o.cleaned;
                st.recs = c.recs;
                st.tops = c.tops;
                st.t1s = c.t1s;
                st.idks = c.idks;
                st.agg = c.agg;
                st.a1 = c.a1;
                st.a2 = c.a2;
                st.advs = c.advs;
                st.swallowed = 0;
            }
        }
        if (s.op == OP_MINE) vm.deleteStateSnapshot(pre);
        _fold(o, st, s.op != OP_DOOR);
        if (st.recs.length == 0 && s.op != OP_MINE) return st;
        if (s.op == OP_DOOR) o.doorMined += st.recs.length;
        if (s.op == OP_MINE && !st.ok) return st;
        _settlePending(o, st);
        if (s.op == OP_MINE && st.swallowed != 0) {
            o.pend = st;
            o.hasPend = true;
            return st;
        }
        _foldLogs(o, st, st.recs.length);
    }

    // =====================================================================================
    // Call choice
    // =====================================================================================

    function _mult() private returns (uint32) {
        uint256 r = _rand() % 6;
        if (r == 0) return 0;
        if (r == 1) return 2_500;
        if (r == 2) return uint32(2_500 + _rand() % 7_500);
        if (r == 3) return uint32(10_000 + _rand() % 90_000);
        if (r == 4) return 40_000;
        return type(uint32).max;
    }

    /// @dev Log-uniform gas between 150k and 40M.
    function _randomGas() private returns (uint256 g) {
        g = 150_000;
        uint256 doublings = _rand() % 8;
        for (uint256 i; i < doublings; ++i) g *= 2;
        g += _rand() % g;
        if (g > 40_000_000) g = 40_000_000;
    }

    function _probe(Spec memory s, uint256 gas) private returns (bool ok, uint256 logs) {
        uint256 snap = vm.snapshotState();
        s.gas = gas;
        vm.recordLogs();
        (ok,) = _exec(s);
        logs = vm.getRecordedLogs().length;
        vm.revertToStateAndDelete(snap);
    }

    /// @dev The least gas at which the call succeeds (0 when it fails at MAX_GAS), by doubling and
    ///      then bisection to the unit.
    function _minGas(Spec memory s) private returns (uint256) {
        uint256 lo = 50_000;
        uint256 hi = 200_000;
        while (true) {
            (bool ok,) = _probe(s, hi);
            if (ok) break;
            lo = hi;
            if (hi == MAX_GAS) return 0;
            hi = hi * 2 > MAX_GAS ? MAX_GAS : hi * 2;
        }
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (bool ok,) = _probe(s, mid);
            if (ok) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    /// @dev The least gas above `gmin` at which the call logs more than at `gmin`: the point
    ///      where a second unit is admitted (0 when none is). Gas just above it leaves that unit
    ///      and the calls inside it the least gas the admission allows.
    function _boundaryGas(Spec memory s, uint256 gmin) private returns (uint256) {
        (, uint256 base) = _probe(s, gmin);
        (bool okHi, uint256 top) = _probe(s, MAX_GAS);
        if (!okHi || top <= base) return 0;
        uint256 lo = gmin;
        uint256 hi = MAX_GAS;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (bool ok, uint256 n) = _probe(s, mid);
            if (ok && n > base) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    /// @dev One probe at `gas` with its call tree: whether the call succeeded, whether it reached
    ///      `target` (from `from`, or from anyone when `from` is zero) without that call failing,
    ///      and how many inner failures a protocol frame swallowed while the call committed.
    function _probeTree(Spec memory s, uint256 gas, address target, address from)
        private
        returns (bool ok, bool clean, uint256 swallowed)
    {
        uint256 snap = vm.snapshotState();
        s.gas = gas;
        vm.startStateDiffRecording();
        (ok,) = _exec(s);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopMappingRecording();
        vm.revertToStateAndDelete(snap);
        if (!ok) return (false, false, 0);
        swallowed = _swallowed(acc);
        for (uint256 i; i < acc.length && !clean; ++i) {
            clean = acc[i].account == target && (from == address(0) || acc[i].accessor == from) && !acc[i].reverted
                && acc[i].kind != VmSafe.AccountAccessKind.Resume;
        }
    }

    /// @notice The gas edges of one call's dependency calls: for the stETH token (every read and
    ///         transfer) and for GNRUS's cash-out burns on sDGNRS, the least outer gas at which the
    ///         call reaches it cleanly, then gas just below that edge, where the 63/64 rule leaves
    ///         the dependency call less than its declared minimum. Every probe that commits must
    ///         not have swallowed a failure. Returns a gas for the recorded call (0 when the call
    ///         has no such dependency) and the probe counts. A self-call, so the probes' call
    ///         trees are freed on return.
    function edgeSearch(Spec memory s, uint256 gmin, uint256 pick)
        external
        returns (uint256 gas, uint256 probes, uint256 swallowedProbes)
    {
        require(msg.sender == address(this), "self only");
        address[2] memory targets = [ContractAddresses.STETH_TOKEN, ContractAddresses.SDGNRS];
        address[2] memory froms = [address(0), ContractAddresses.GNRUS];
        uint256[24] memory below = [uint256(0), 1, 2, 3, 4, 5, 6, 8, 12, 16, 24, 32, 48, 64, 96, 128, 192, 256, 512,
            1_024, 2_048, 4_096, 8_192, 16_384];
        for (uint256 t; t < 2; ++t) {
            (bool okTop, bool cleanTop,) = _probeTree(s, MAX_GAS, targets[t], froms[t]);
            ++probes;
            if (!okTop || !cleanTop) continue;
            uint256 lo = gmin - 1;
            uint256 hi = MAX_GAS;
            while (hi - lo > 1) {
                uint256 mid = (lo + hi) / 2;
                (bool ok, bool clean, uint256 sw) = _probeTree(s, mid, targets[t], froms[t]);
                ++probes;
                if (sw != 0) {
                    ++swallowedProbes;
                    emit log_named_uint("a committed probe swallowed an inner failure at gas", mid);
                }
                if (ok && clean) hi = mid;
                else lo = mid;
            }
            emit log_named_address("dependency edge for", targets[t]);
            emit log_named_uint("  least outer gas reaching it cleanly", hi);
            uint256 chosen;
            uint256 seen;
            for (uint256 k; k < below.length; ++k) {
                if (below[k] >= hi || hi - below[k] < gmin) break;
                uint256 g = hi - below[k];
                (bool ok, bool clean, uint256 sw) = _probeTree(s, g, targets[t], froms[t]);
                ++probes;
                if (sw != 0) {
                    ++swallowedProbes;
                    emit log_named_uint("a committed probe swallowed an inner failure at gas", g);
                }
                if (ok) {
                    ++seen;
                    if (chosen == 0 || (pick >> k) & 1 != 0) chosen = g;
                }
                clean;
            }
            if (chosen != 0) gas = chosen;
        }
    }

    /// @notice `_minGas` (gmin 0) or `_boundaryGas` (above gmin), as a self-call so the probes'
    ///         memory is freed on return.
    function searchGas(Spec memory s, uint256 gmin) external returns (uint256) {
        require(msg.sender == address(this), "self only");
        return gmin == 0 ? _minGas(s) : _boundaryGas(s, gmin);
    }

    function _miner(uint8 kind, uint8 entry) private returns (address) {
        if (entry >= 2) return address(hostile[_rand() % 3]);
        uint256 r = _rand() % 3;
        if (kind == K_MINERS || kind == K_BOUNTY) {
            if (r == 0) return PAID;
            if (r == 1) return CALLER;
        }
        return KEEPER;
    }

    function _choose(uint8 kind, uint256 fails) private returns (Spec memory s) {
        s.op = OP_MINE;
        s.miner = KEEPER;
        if (kind == K_REFERENCE) {
            s.gas = REF_GAS;
            return s;
        }
        s.mult = _mult();
        if (kind == K_MINERS) {
            s.entry = uint8(_rand() % 5);
            s.miner = _miner(kind, s.entry);
        } else if (kind == K_BOUNTY) {
            // Paid miners that hold no game position: an EOA and a contract with wallet IDs, and
            // the walletless keeper.
            uint256 r = _rand() % 3;
            s.entry = r == 2 ? 2 : 0;
            s.miner = r == 0 ? PAID : (r == 1 ? KEEPER : address(bountyMiner));
        }
        if (kind == K_MIN_GAS || kind == K_MIN_PLUS || kind == K_EDGE || kind == K_INTERLEAVE || fails >= 6) {
            uint256 gmin = this.searchGas(s, 0);
            s.gas = gmin;
            if (kind == K_EDGE && gmin != 0) {
                (uint256 g, uint256 probes, uint256 sw) = this.edgeSearch(s, gmin, _rand());
                edgeProbes += probes;
                edgeSwallowed += sw;
                if (g != 0) {
                    s.gas = g;
                    ++edgeCalls;
                }
                return s;
            }
            if (kind == K_INTERLEAVE && gmin != 0) {
                s.gas = gmin + _rand() % 200_000;
                return s;
            }
            if (kind != K_MIN_PLUS || gmin == 0) return s;
            uint256 r = _rand() % 3;
            if (r == 0) {
                uint256 gb = this.searchGas(s, gmin);
                if (gb != 0) {
                    uint256[5] memory near = [uint256(0), 1, 2, 64, 1_000];
                    s.gas = gb + near[_rand() % 5];
                    return s;
                }
            }
            uint256[12] memory offsets = [uint256(1), 2, 31, 63, 64, 65, 500, 2_000, 10_000, 50_000, 250_000, 1_000_000];
            s.gas = gmin + offsets[_rand() % 12];
            return s;
        }
        s.gas = _randomGas();
    }

    // =====================================================================================
    // Runs
    // =====================================================================================

    function _allowedFailure(bytes memory err) private pure returns (bool) {
        if (err.length == 0) return true;
        if (err.length != 4) return false;
        bytes4 sel = bytes4(err);
        return sel == NO_WORK || sel == RNG_NOT_READY || sel == INSUFFICIENT || sel == WORK_GAS_BOUND;
    }

    /// @dev Player doors until `want` land or `tries` run; returns how many landed.
    /// @dev A door can end the window itself (a hostile player's hook mines the cohort to its
    ///      certificate and sends the next request), so the window is checked after every door.
    function _doorBurst(Outcome memory o, uint256 tries, uint256 want, uint256 firstRequest)
        private
        returns (uint256 landed)
    {
        for (uint256 k; k < tries && landed < want && _inWindow(o, firstRequest); ++k) {
            if (_step(o, Spec(OP_DOOR, 0, address(0), 0, 0, _rand())).ok) ++landed;
        }
        _inWindow(o, firstRequest);
        o.doors += landed;
    }

    /// @dev A resumption: a successful mining call whose first action is the first action of the
    ///      day's previous successful mining call, after which that action was still next. The
    ///      worker stopped inside its list and the later call carried on from its cursor.
    function _crankDay(Outcome memory o, uint8 kind) private {
        uint256 fails;
        uint256 firstRequest = mockVRF.lastRequestId();
        uint8 prevFirst = 255;
        uint8 prevStop = 255;
        for (uint256 i; ; ++i) {
            require(i < 30_000, "harness: crank did not finish");
            // Doors while the daily request waits for its word.
            if (kind == K_INTERLEAVE && _pending() && _inWindow(o, firstRequest)) {
                o.doorsPending += _doorBurst(o, 24, 4, firstRequest);
            }
            if (_pending() && (kind != K_MINERS && kind != K_BOUNTY || fails > 2 || _rand() % 3 != 0)) {
                _step(o, Spec(OP_FULFIL, 0, address(0), 0, 0, 0));
            }
            if (game.nextMinerAction() == 0 && !_pending()) break;
            // Doors between mining calls once the word is in, until the read certificate.
            if (kind == K_INTERLEAVE && _inWindow(o, firstRequest)) {
                uint256 landed = _doorBurst(o, 3, 3, firstRequest);
                if (_pending()) o.doorsPending += landed;
                else o.doorsWord += landed;
            }
            if ((kind == K_MINERS || kind == K_BOUNTY) && _rand() % 4 == 0) {
                _step(o, Spec(OP_NOOP, 0, _miner(kind, 0), 0, 0, _rand()));
                ++o.noops;
            }
            Spec memory s = _choose(kind, fails);
            if (s.gas == 0) {
                ++fails;
                require(fails < 50, "harness: no call succeeds");
                continue;
            }
            StepOut memory st = _step(o, s);
            _inWindow(o, firstRequest);
            if (st.ok) {
                ++o.calls;
                fails = 0;
                o.stops[o.stopCount++] = o.recCount;
                uint8 stop = game.nextMinerAction();
                o.stopKinds |= uint256(1) << stop;
                o.entriesOk |= uint256(1) << s.entry;
                if (st.first != 255) {
                    if (st.first == prevFirst && prevStop == st.first) ++o.resumes[st.first];
                    prevFirst = st.first;
                    prevStop = stop;
                }
            } else {
                ++o.failed;
                ++fails;
                if (!_allowedFailure(st.err)) {
                    emit log_named_bytes("mining call failed with an unexpected error", st.err);
                    revert("a mining call failed with an unexpected error");
                }
            }
        }
        if (o.windowEnd == 0) _closeWindow(o);
    }

    /// @dev The interleaved window: from the day's first request (the daily) until its read
    ///      cohort is certified or another request goes out, whichever comes first. Its end is
    ///      fixed the first time it is seen closed. With `traitCheck`, the trait buckets are
    ///      read when it opens and when it closes.
    function _inWindow(Outcome memory o, uint256 firstRequest) private view returns (bool) {
        uint256 last = mockVRF.lastRequestId();

        if (last <= firstRequest || o.windowEnd != 0) return false;
        bool complete = game.rngComplete();
        if ((o.windowOpened && complete) || last > firstRequest + 1) {
            _closeWindow(o);
            return false;
        }
        if (!o.windowOpened && traitCheck) (o.traitOpen, o.traitOccOpen,) = _traitState(false);
        o.windowOpened = true;
        return true;
    }

    function _closeWindow(Outcome memory o) private view {
        o.windowEnd = o.recCount;
        if (traitCheck && o.windowOpened) (o.traitClose, o.traitOccClose, o.traitHeads) = _traitState(true);
    }

    /// @dev A digest of the Game's trait buckets: the two buffer levels and, for every live
    ///      bucket of either parity buffer, its header (occurrence count and tail lanes) and
    ///      every complete occurrence word (eight wallet IDs each), in bucket order. `occ` is the
    ///      total occurrence count; `heads` (with `withHeads`) holds each bucket's digest at
    ///      parity * 256 + trait.
    function _traitState(bool withHeads) private view returns (bytes32 h, uint256 occ, bytes32[] memory heads) {
        uint256[6] memory t = traitSlots;
        if (withHeads) heads = new bytes32[](512);
        uint256 stale = uint256(vm.load(address(game), bytes32(t[2]))) >> (t[3] * 8);
        h = keccak256(abi.encode((uint256(vm.load(address(game), bytes32(t[4]))) >> (t[5] * 8)) & type(uint48).max));
        for (uint256 p; p < 2; ++p) {
            uint256 bits = (stale >> p) & 1 != 0 ? 0 : uint256(vm.load(address(game), bytes32(t[1] + p)));
            for (uint256 trait; trait < 256; ++trait) {
                if (bits & (uint256(1) << trait) == 0) continue;
                uint256 elem = t[0] + p * 256 + trait;
                uint256 header = uint256(vm.load(address(game), bytes32(elem)));
                uint256 len = header & type(uint32).max;
                uint256 words = uint256(keccak256(abi.encode(elem)));
                bytes32 th = keccak256(abi.encode(p, trait, header));
                for (uint256 w; w < len / 8; ++w) th = keccak256(abi.encode(th, vm.load(address(game), bytes32(words + w))));
                occ += len;
                h = keccak256(abi.encode(h, th));
                if (withHeads) heads[p * 256 + trait] = th;
            }
        }
    }

    function _label(uint8 kind) private pure returns (string memory) {
        string[8] memory names = ["reference", "minimum-gas", "minimum-plus-and-admission-edges", "random-gas",
            "miners-entries-order", "paid-miners-bounty", "interleaved-player-doors", "dependency-gas-edges"];
        return names[kind];
    }

    function _run(uint8 kind, uint256 entropy, uint256 dayCount) private returns (Outcome memory o) {
        // The evidence loader groups crank calls by this marker (0 = the reference; 200 and up =
        // a control run under other words).
        emit log_named_uint("rng-chunk-variant", wordSalt == 0 ? kind : 200 + kind);
        emit log_string(_label(kind));
        o = _newOutcome();
        uint256[32] memory landedBefore = doorLanded;
        edgeProbes = 0;
        edgeSwallowed = 0;
        edgeCalls = 0;
        rng = entropy;
        uint256 start = vm.getBlockTimestamp();
        for (uint256 d; d < dayCount; ++d) {
            _step(o, Spec(OP_STAGE, 0, address(0), 0, 0, dayBase + d));
            vm.warp(start + (d + 1) * (1 days + 1));
            _crankDay(o, kind);
        }
        _finish(o);
        for (uint256 k; k < 32; ++k) o.landed[k] = doorLanded[k] - landedBefore[k];
    }

    function _finish(Outcome memory o) private view {
        if (o.hasPend) {
            ++o.unresolved;
            _foldLogs(o, o.pend, o.pend.recs.length);
            o.hasPend = false;
        }
        for (uint256 k; k < o.keyCount; ++k) o.finals[k] = vm.load(o.kAccount[k], o.kSlot[k]);
        for (uint256 a; a < o.accountCount; ++a) o.balances[a] = o.accounts[a].balance;
        o.edgeProbes = edgeProbes;
        o.edgeSwallowed = edgeSwallowed;
        o.edgeCalls = edgeCalls;
    }

    // =====================================================================================
    // The allowlist
    // =====================================================================================

    /// @dev Records left out of the event comparison, by run kind. In every kind: nothing here;
    ///      MinerWork (one per successful call: the caller, its first action and the gas it used)
    ///      and Advance (one per call that progressed a stage) are per-call bookkeeping and are
    ///      kept apart in `_collectLogs` (Advance is compared with repeats collapsed), and the
    ///      runs of one TraitsGenerated stream, whose sizes follow the gas at hand
    ///      (TicketModule._solo), are merged into one record per stream. With paid miners
    ///      (K_BOUNTY) also the bounty: MinerBounty, and the CoinflipStakeUpdated credit of a
    ///      miner's own wallet (GameMiner._mineFlip -> Coinflip.creditFlip_g317).
    function _keepRecord(uint8 kind, bytes32 top, bytes32 t1) private view returns (bool) {
        if (kind != K_BOUNTY) return true;
        if (top == MINER_BOUNTY_SIG) return false;
        if (top == STAKE_SIG && _isPaidMiner(uint32(uint256(t1)))) return false;
        return true;
    }

    function _isPaidMiner(uint32 id) private view returns (bool) {
        return id != 0 && (id == paidId || id == hostileMinerId);
    }

    /// @dev Storage left out, by run kind. K_BOUNTY: the stake lanes of the paid miners' own
    ///      wallets in Coinflip (`coinflipStakeRing[id]`, `coinflipStakeOverflow[id][page]`),
    ///      which the bounty credit writes and nothing else of another wallet reads.
    function _allowedSlot(uint8 kind, address account, bytes32 slot) private view returns (bool) {
        if (account != address(coinflip) || kind != K_BOUNTY) return false;
        uint32[2] memory miners = [paidId, hostileMinerId];
        for (uint256 m; m < 2; ++m) {
            uint256 ring = uint256(MineFlipStakeSlots(slotProbe).ringBase(miners[m]));
            if (uint256(slot) >= ring && uint256(slot) < ring + 15) return true;
            bytes32 over = MineFlipStakeSlots(slotProbe).overflowBase(miners[m]);
            uint24 day = coinflip.requestedDailyIdx();
            for (uint24 page = day / 7 > 4 ? day / 7 - 4 : 0; page <= day / 7 + 2; ++page) {
                if (keccak256(abi.encode(page, over)) == slot) return true;
            }
        }
        return false;
    }

    // =====================================================================================
    // Comparison
    // =====================================================================================

    function _filtered(Outcome memory o, uint8 kind) private view returns (bytes32[] memory recs, bytes32[] memory tops) {
        recs = new bytes32[](o.recCount);
        tops = new bytes32[](o.recCount);
        uint256 n;
        for (uint256 i; i < o.recCount; ++i) {
            if (!_keepRecord(kind, o.tops[i], o.t1s[i])) continue;
            recs[n] = o.recs[i];
            tops[n] = o.tops[i];
            ++n;
        }
        _shrink(recs, n);
        _shrink(tops, n);
    }

    function _compareRecords(Outcome memory v, Outcome memory r, uint8 kind) private returns (uint256 diffs) {
        (bytes32[] memory vr, bytes32[] memory vt) = _filtered(v, kind);
        (bytes32[] memory rr, bytes32[] memory rt) = _filtered(r, kind);
        uint256 n = vr.length < rr.length ? vr.length : rr.length;
        for (uint256 i; i < n; ++i) {
            if (vr[i] == rr[i]) continue;
            emit log_named_uint("first differing event", i);
            for (uint256 j = i > 3 ? i - 3 : 0; j < i + 4 && j < n; ++j) {
                emit log_named_bytes32(string.concat("  variant   topic0 #", vm.toString(j)), vt[j]);
                emit log_named_bytes32(string.concat("  reference topic0 #", vm.toString(j)), rt[j]);
            }
            ++diffs;
            break;
        }
        if (vr.length != rr.length) {
            emit log_named_uint("events in the variant", vr.length);
            emit log_named_uint("events in the reference", rr.length);
            ++diffs;
        }
        diffs += _compareAggregates(v, r, kind, v.recCount, r.recCount, false);
        _reportStages(v, r);
        // Listed, not counted: a tail kept here is compared record by record above, so a
        // rolled-back frame's leftover logs fail that comparison; a frame that failed without
        // logging (a declined mid-day request, say) leaves nothing to repeat.
        if (v.unresolved != 0) emit log_named_uint("rolled-back frame logs the next call did not repeat", v.unresolved);
    }

    /// @dev Advance(stage, level) is logged once per runDailyPhase call that progressed, naming
    ///      the leg it last ran (DegenerusGameAdvanceModule.runDailyPhase): a call that runs two
    ///      legs logs the second, two calls log both. It labels the call, so it is reported here
    ///      and not compared.
    function _reportStages(Outcome memory v, Outcome memory r) private {
        for (uint256 side; side < 2; ++side) {
            Outcome memory a = side == 0 ? v : r;
            Outcome memory b = side == 0 ? r : v;
            for (uint256 i; i < a.advCount; ++i) {
                bool seen;
                for (uint256 k; k < b.advCount && !seen; ++k) seen = b.advs[k] == a.advs[i];
                if (seen) continue;
                emit log_named_uint(side == 0 ? "stage label only in the variant (stage << 32 | level)"
                    : "stage label only in the reference (stage << 32 | level)", a.advs[i]);
            }
        }
    }

    /// @dev The summed records (`_aggregate`) of `v` before position `vEnd` against those of `r`
    ///      before `rEnd`: per key, the sums must be equal. `traitsOnly` compares only the
    ///      TraitsGenerated sums (the identity tier).
    function _compareAggregates(Outcome memory v, Outcome memory r, uint8 kind, uint256 vEnd, uint256 rEnd,
        bool traitsOnly) private returns (uint256 diffs)
    {
        uint256 size = 1;
        while (size < 2 * (v.aggCount + r.aggCount) + 2) size <<= 1;
        bytes32[] memory keys = new bytes32[](size);
        bytes32[] memory tops_ = new bytes32[](size);
        uint256[] memory d1 = new uint256[](size);
        uint256[] memory d2 = new uint256[](size);
        uint256[] memory nv = new uint256[](size);
        uint256[] memory nr = new uint256[](size);
        for (uint256 side; side < 2; ++side) {
            Outcome memory o = side == 0 ? v : r;
            uint256 end = side == 0 ? vEnd : rEnd;
            for (uint256 i; i < o.aggCount && o.apos[i] <= end; ++i) {
                if (traitsOnly && o.atops[i] != TRAITS_SIG) continue;
                if (!_keepRecord(kind, o.atops[i], o.at1s[i])) continue;
                bytes32 h = o.akeys[i] == bytes32(0) ? bytes32(uint256(1)) : o.akeys[i];
                uint256 mask = size - 1;
                uint256 at = uint256(h) & mask;
                while (keys[at] != bytes32(0) && keys[at] != h) at = (at + 1) & mask;
                keys[at] = h;
                tops_[at] = o.atops[i];
                unchecked {
                    if (side == 0) {
                        d1[at] += o.a1[i];
                        d2[at] += o.a2[i];
                        ++nv[at];
                    } else {
                        d1[at] -= o.a1[i];
                        d2[at] -= o.a2[i];
                        ++nr[at];
                    }
                }
            }
        }
        for (uint256 at; at < size; ++at) {
            if (keys[at] == bytes32(0) || (d1[at] == 0 && d2[at] == 0)) continue;
            if (diffs < 10) {
                emit log_named_bytes32("summed record differs, topic0", tops_[at]);
                emit log_named_uint("  records in the variant", nv[at]);
                emit log_named_uint("  records in the reference", nr[at]);
            }
            ++diffs;
        }
    }

    function _report(uint256 diffs, address account, bytes32 slot, bytes32 variant, bytes32 ref) private returns (uint256) {
        if (diffs < 30) {
            emit log_named_address("slot differs: account", account);
            emit log_named_bytes32("  slot", slot);
            emit log_named_bytes32("  variant", variant);
            emit log_named_bytes32("  reference", ref);
        }
        return diffs + 1;
    }

    /// @dev Storage left out in every kind: sDGNRS `_settlingReserveLeft` (slot 7, bytes 20..31),
    ///      the settling batch's unassigned rolled total carried between settlement calls only.
    ///      A settlement that spans calls writes it before each break; the call that finishes the
    ///      batch reads it and leaves it stale; a one-call settlement never writes it. It is read
    ///      only while the same batch is mid-settlement, so a stale value is dead. The other
    ///      fields of the word stay compared (as in WholeDayChunkingIndependence).
    function _differs(address account, bytes32 slot, bytes32 a, bytes32 b) private pure returns (bool) {
        uint256 ignored = account == ContractAddresses.SDGNRS && slot == bytes32(uint256(7)) ? ~uint256(0) << 160 : 0;
        return (uint256(a) & ~ignored) != (uint256(b) & ~ignored);
    }

    /// @dev `v` finished first; its state has been replaced by `r`'s (the live state).
    function _compareStorage(Outcome memory v, Outcome memory r, uint8 kind) private returns (uint256 diffs) {
        for (uint256 i; i < v.keyCount; ++i) {
            bytes32 live = vm.load(v.kAccount[i], v.kSlot[i]);
            if (!_differs(v.kAccount[i], v.kSlot[i], live, v.finals[i]) || _allowedSlot(kind, v.kAccount[i], v.kSlot[i])) continue;
            diffs = _report(diffs, v.kAccount[i], v.kSlot[i], v.finals[i], live);
        }
        for (uint256 i; i < r.keyCount; ++i) {
            if (_contains(v.keyTable, _hash(r.kAccount[i], r.kSlot[i]))) continue;
            if (!_differs(r.kAccount[i], r.kSlot[i], r.finals[i], r.initial[i]) || _allowedSlot(kind, r.kAccount[i], r.kSlot[i])) continue;
            diffs = _report(diffs, r.kAccount[i], r.kSlot[i], r.initial[i], r.finals[i]);
        }
        for (uint256 i; i < v.accountCount; ++i) {
            if (v.accounts[i].balance == v.balances[i]) continue;
            ++diffs;
            emit log_named_address("ETH balance differs", v.accounts[i]);
        }
        for (uint256 i; i < r.accountCount; ++i) {
            if (_contains(v.accountTable, _hash(r.accounts[i], bytes32(0)))) continue;
            if (r.balances[i] == r.initialBalances[i]) continue;
            ++diffs;
            emit log_named_address("ETH balance differs (reference only)", r.accounts[i]);
        }
    }

    /// @dev Whether some call of `v` stopped at a point no call of `r` stopped at (counted in
    ///      compared events before the stop).
    function _stoppedElsewhere(Outcome memory v, Outcome memory r) private pure returns (bool) {
        for (uint256 i; i < v.stopCount; ++i) {
            bool seen;
            for (uint256 j; j < r.stopCount && !seen; ++j) seen = r.stops[j] == v.stops[i];
            if (!seen) return true;
        }
        return false;
    }

    function _summary(string memory name, Outcome memory o) private {
        emit log_string(name);
        emit log_named_uint("  successful mining calls", o.calls);
        emit log_named_uint("  failed mining calls", o.failed);
        emit log_named_uint("  no-op calls", o.noops);
        emit log_named_uint("  player doors between calls", o.doors);
        emit log_named_uint("  records mined inside door calls (hostile hooks)", o.doorMined);
        emit log_named_uint("  events compared", o.recCount);
        emit log_named_uint("  slots written", o.keyCount);
        emit log_named_uint("  calls with a reverted inner protocol frame", o.ambiguous);
        emit log_named_uint("  calls whose committed logs were re-derived at lower gas", o.cleaned);
        emit log_named_uint("  rolled-back frame records trimmed", o.trimmed);
        emit log_named_uint("  rolled-back frame tails not repeated", o.unresolved);
        emit log_named_uint("  hostile hooks reached", o.hooks);
        emit log_named_uint("  swallowed inner failures in recorded calls", o.swallowed);
        emit log_named_uint("  calls run at a dependency gas edge", o.edgeCalls);
        emit log_named_uint("  edge probes", o.edgeProbes);
        emit log_named_uint("  edge probes that committed with a swallowed failure", o.edgeSwallowed);
        emit log_named_uint("  largest winning entry index of a jackpot ETH draw", o.maxEntry);
        emit log_named_uint("  first actions (bit per MinerAction)", o.firsts);
        emit log_named_uint("  next actions after each call (bit per MinerAction)", o.stopKinds);
        emit log_named_uint("  player doors while a request waited for its word", o.doorsPending);
        emit log_named_uint("  player doors after the word", o.doorsWord);
        emit log_named_uint("  entries with a successful call (bit per entry)", o.entriesOk);
        for (uint256 k; k < 24; ++k) {
            if (o.resumes[k] != 0) emit log_named_uint(string.concat("  resumptions of MinerAction ", vm.toString(k)), o.resumes[k]);
        }
        for (uint256 k; k < 32; ++k) {
            emit log_named_uint(string.concat("  door kind ", vm.toString(k), " landed"), o.landed[k]);
        }
    }

    function _differential(uint8 kind, uint256 entropy, uint256 dayCount)
        private
        returns (Outcome memory v, Outcome memory r, uint256 diffs)
    {
        _toWindow();
        return _differentialAt(kind, entropy, dayCount);
    }

    function _differentialAt(uint8 kind, uint256 entropy, uint256 dayCount)
        private
        returns (Outcome memory v, Outcome memory r, uint256 diffs)
    {
        uint256 snap = vm.snapshotState();
        v = _run(kind, entropy, dayCount);
        assertTrue(vm.revertToStateAndDelete(snap));
        r = _run(K_REFERENCE, 0, dayCount);
        _summary("variant", v);
        _summary("reference", r);
        diffs = _compareRecords(v, r, kind) + _compareStorage(v, r, kind);
    }

    // =====================================================================================
    // Tests
    // =====================================================================================

    uint256 private constant DAYS = 3;
    uint256 private constant MIN_DAYS = 2;
    /// @dev Publish, Tickets, DailyApply, DailyPhase, Redemption, Afking, HumanBoxes, Degenerette,
    ///      Decimator, Craps, PrepareSubscriptions, Maintenance, RequestDaily, RequestMidday,
    ///      SeizeLoans (MinerAction 3..19).
    ///      CertifyRead (13) is left out: the engine runs it inline right after the last read
    ///      consumer, in the same call (GameMiner: `continue` with no admission), so it is never
    ///      a call's first action; the read cohort is certified on every completed day.
    ///      GrowthSettle (18) needs a sealed round with winners; testFuzz_GrowthSettlementDay...
    ///      covers it on its own window.
    uint256 private constant REQUIRED_KINDS =
        ((uint256(1) << 20) - 1) & ~uint256(7) & ~(uint256(1) << 13) & ~(uint256(1) << 18);
    /// @dev The list workers of REQUIRED_KINDS. Left out: Publish (3), DailyApply (5),
    ///      RequestDaily (16) and RequestMidday (17), one unit each by construction (GameMiner
    ///      dispatches them without an allowance, and a request ends the call); Maintenance (15),
    ///      the Craps schedule walk, which the staged days finish in one unit, so this test does
    ///      not witness a resumption of it.
    uint256 private constant REQUIRED_RESUMES = REQUIRED_KINDS & ~(uint256(1) << 3) & ~(uint256(1) << 5)
        & ~(uint256(1) << 15) & ~(uint256(1) << 16) & ~(uint256(1) << 17);

    /// @dev Every work kind that a staged day reaches, as MinerAction bits.
    function _assertKinds(uint256 firsts, uint256 required) private {
        for (uint256 k; k < 21; ++k) {
            if (required & (uint256(1) << k) == 0) continue;
            assertTrue(firsts & (uint256(1) << k) != 0, string.concat("work kind never ran: ", vm.toString(k)));
        }
    }

    /// @dev Every work kind in `required` resumed mid-list in a later call of `o` at least once
    ///      (see `_crankDay`). A worker that keys its entries by a per-call counter rereads its
    ///      first entries in that call, which the reference (one call per list) never does.
    function _assertResumes(Outcome memory o, uint256 required) private {
        string memory missing;
        for (uint256 k; k < 24; ++k) {
            if (required & (uint256(1) << k) == 0 || o.resumes[k] != 0) continue;
            missing = string.concat(missing, " ", vm.toString(k));
        }
        assertEq(bytes(missing).length, 0, string.concat("work kinds never resumed in a later call:", missing));
    }

    function _assertChunkedElsewhere(Outcome memory v, Outcome memory r) private {
        assertGt(v.calls, r.calls, "the variant split the work into more calls");
        assertTrue(_stoppedElsewhere(v, r), "some variant call stopped at an item no reference call stopped at");
        assertTrue(v.stopKinds & ~r.stopKinds != 0, "some variant call stopped before a worker no reference call stopped before");
    }

    /// Each call carries the least gas it needs to succeed (bisected to the unit) at a random
    /// multiplier, so every call runs only its mandatory first unit, and every list worker of
    /// the staged days resumes inside its list in a later call.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_MinimumGasCallsMatchTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_MIN_GAS, entropy, MIN_DAYS);
        assertEq(diffs, 0, "minimum-gas calls diverged from the large-call reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_GAS);
        _assertChunkedElsewhere(v, r);
        _assertKinds(v.firsts, REQUIRED_KINDS);
        _assertResumes(v, REQUIRED_RESUMES);
        // A winning entry index above zero: that draw chose among two or more entries, so the
        // word, not the bucket's size, picked the winner.
        assertGt(r.maxEntry, 0, "a jackpot ETH draw chose among two or more entries");
        assertEq(v.maxEntry, r.maxEntry, "the variant's draws chose the same largest entry index");
    }

    /// The day that seals a growth round with winners, at minimum gas: the growth settlement
    /// (and every other worker of that day) runs one unit per call and matches the reference.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_GrowthSettlementDayMatchesTheReference(uint256 entropy) public {
        _toGrowthWindow();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MIN_GAS, entropy, 1);
        assertEq(diffs, 0, "minimum-gas calls on the growth settlement day diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_GAS);
        _assertChunkedElsewhere(v, r);
        assertTrue(v.firsts & (uint256(1) << 18) != 0, "the growth settlement ran as its own unit");
    }

    /// The growth settlement day at random gas and multiplier.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_GrowthSettlementDayRandomGasMatchesTheReference(uint256 entropy) public {
        _toGrowthWindow();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, entropy, 1);
        assertEq(diffs, 0, "random-gas calls on the growth settlement day diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        _assertChunkedElsewhere(v, r);
    }

    /// The growth settlement day with random miners, entries and order.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_GrowthSettlementDayMinersMatchTheReference(uint256 entropy) public {
        _toGrowthWindow();
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MINERS, entropy, 1);
        assertEq(diffs, 0, "miners on the growth settlement day changed an outcome");
        emit log_named_uint("rng-chunk-matched", K_MINERS);
        _assertChunkedElsewhere(v, r);
    }

    /// Each call carries its minimum plus a small offset, or gas just above the point where a
    /// second unit is admitted, so the admitted unit and the calls inside it run on the least
    /// gas the admission and the 63/64 rule leave.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_MinimumPlusOffsetsAndAdmissionEdges(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_MIN_PLUS, entropy, MIN_DAYS);
        assertEq(diffs, 0, "near-minimum calls diverged from the large-call reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_PLUS);
        _assertChunkedElsewhere(v, r);
    }

    /// Random gas (150k to 40M, log-uniform) and random multipliers (0.25x to type(uint32).max)
    /// over three staged days.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_RandomGasAndMultiplierMatchTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_RANDOM, entropy, DAYS);
        assertEq(diffs, 0, "random-gas calls diverged from the large-call reference");
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        _assertChunkedElsewhere(v, r);
    }

    /// Random miners and entries (walletless and wallet-holding EOAs, sDGNRS.gameAdvance, and
    /// hostile contracts as miners and players), no-op calls, and late VRF answers, at random gas
    /// and multiplier; every entry mines at least once. The hostile hooks (revert, burn gas,
    /// re-enter) fire only where a protocol path calls the contract; the staged days pay these
    /// players nothing during the crank, so the count is logged, not required. The base fee is
    /// zero, so no bounty is paid and nothing is allowlisted beyond the per-call bookkeeping.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_MinersEntriesAndOrderMatchTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_MINERS, entropy, DAYS);
        assertEq(diffs, 0, "miner, entry or order changed an outcome");
        emit log_named_uint("rng-chunk-matched", K_MINERS);
        _assertChunkedElsewhere(v, r);
        assertGt(v.noops, 0, "no-op calls ran");
        assertEq(v.entriesOk & 0x1f, 0x1f, "every entry (mineRun, gameAdvance, the three hostile routes) mined");
    }

    /// With a 1 gwei base fee, paid miners earn the FLIP bounty. Only the bounty records and
    /// the paid miners' own stake lanes may differ from a walletless reference.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_PaidMinersChangeOnlyTheirOwnBounty(uint256 entropy) public {
        vm.fee(1 gwei);
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differential(K_BOUNTY, entropy, DAYS);
        assertEq(diffs, 0, "a paid miner's bounty changed something beyond its own stake");
        emit log_named_uint("rng-chunk-matched", K_BOUNTY);
        _assertChunkedElsewhere(v, r);
        (bytes32[] memory vr,) = _filtered(v, K_REFERENCE);
        (bytes32[] memory fr,) = _filtered(v, K_BOUNTY);
        assertGt(vr.length, fr.length, "bounty records were paid and set aside");
    }

    // =====================================================================================
    // Terminal path
    // =====================================================================================

    /// @dev Stage one rich day, then let the game sit with no purchases, completing each day,
    ///      until the purchase timeout ends it. Stops before the first terminal call.
    function _driveToEnding() private {
        _stageDay(0);
        uint256 t = vm.getBlockTimestamp();
        for (uint256 d; d < 90; ++d) {
            if (d == 1) {
                // The subscriptions would keep buying; cancel them so the purchase phase starves.
                for (uint256 i; i < actors.length; ++i) {
                    _door(23, actors[i], address(game), 0, abi.encodeWithSignature(
                        "subscribe(uint32,bool,uint8,uint256)", uint32(0), false, uint8(0), uint256(0)));
                }
            }
            t += 1 days + 1;
            vm.warp(t);
            for (uint256 i; i < 4_000; ++i) {
                if (game.livenessTriggered()) {
                    emit log_named_uint("fixture: the purchase timeout ended the game; days without purchases", d);
                    return;
                }
                if (_pending()) mockVRF.fulfillRandomWords(mockVRF.lastRequestId(), _word(mockVRF.lastRequestId()));
                if (game.nextMinerAction() == 0) break;
                vm.prank(KEEPER);
                game.mineRun{gas: 30_000_000}(0);
            }
        }
        // No purchase timeout: let the game sit without a completed day until the 14-day stall
        // ends it.
        emit log_string("fixture: the purchase timeout did not fire; the 14-day stall ends the game");
        vm.warp(t + 15 days);
        assertTrue(game.livenessTriggered(), "fixture: the stall ended the game");
    }

    function _runTerminal(uint8 kind, uint256 entropy) private returns (Outcome memory o) {
        emit log_named_uint("rng-chunk-variant", kind == K_REFERENCE ? 0 : 100 + kind);
        emit log_string(string.concat("terminal ", _label(kind)));
        o = _newOutcome();
        edgeProbes = 0;
        edgeSwallowed = 0;
        edgeCalls = 0;
        rng = entropy;
        uint256 start = vm.getBlockTimestamp();
        _crankDay(o, kind);
        // The final sweep opens 30 days after the end.
        vm.warp(start + 31 days);
        _crankDay(o, kind);
        _finish(o);
    }

    /// @dev One terminal variant against the reference, as a self-call so its memory is freed.
    function terminalVariant(uint8 kind, uint256 entropy, uint256 snap) external returns (uint256 diffs) {
        require(msg.sender == address(this), "self only");
        assertTrue(vm.revertToState(snap));
        Outcome memory v = _runTerminal(kind, entropy);
        assertTrue(vm.revertToState(snap));
        Outcome memory r = _runTerminal(K_REFERENCE, 0);
        _summary(string.concat("terminal variant ", vm.toString(kind)), v);
        _summary("terminal reference", r);
        assertTrue(game.gameOver(), "the reference reached game over");
        assertGt(r.calls, 0, "the terminal path ran");
        diffs = _compareRecords(v, r, kind) + _compareStorage(v, r, kind);
        if (kind == K_MIN_GAS || kind == K_EDGE) {
            // The terminal work is a few large units: random gas often runs it in as many calls
            // as the reference, so only the minimum-gas kinds must split it.
            assertGt(v.calls, r.calls, "the terminal variant split the work into more calls");
            assertTrue(_stoppedElsewhere(v, r), "a terminal variant call stopped at an item no reference call stopped at");
        }
        assertTrue(v.firsts & (uint256(1) << 1) != 0, "the variant ran terminal work");
        assertEq(v.swallowed, 0, "a recorded terminal call committed after a swallowed inner failure");
        assertEq(r.swallowed, 0, "a reference terminal call committed after a swallowed inner failure");
        if (kind == K_EDGE) {
            assertEq(v.edgeSwallowed, 0, "an edge probe committed after a swallowed dependency failure");
            assertGt(v.edgeCalls, 0, "calls ran at a dependency gas edge");
        }
    }

    /// The terminal path (purchase-timeout ending, its jackpot, loans, payouts and the final
    /// sweep 30 days on) gives the same events and storage at minimum gas, at random gas and
    /// multiplier, and with random miners, entries and order, as with large calls.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_TerminalPathMatchesTheReference(uint256 entropy) public {
        // A young game (no scripted opening), whose purchase phase can starve.
        assertTrue(vm.revertToState(freshGame), "fixture: the fresh-game snapshot");
        _setupActors();
        _driveToEnding();
        assertFalse(game.gameOver(), "the ending has not run yet");
        uint256 snap = vm.snapshotState();
        uint8[4] memory kinds = [K_EDGE, K_MIN_GAS, K_RANDOM, K_MINERS];
        for (uint256 i; i < 4; ++i) {
            uint256 diffs = this.terminalVariant(kinds[i], uint256(keccak256(abi.encode(entropy, i))), snap);
            assertEq(diffs, 0, string.concat("terminal variant diverged: kind ", vm.toString(kinds[i])));
            emit log_named_uint("rng-chunk-matched", 100 + uint256(kinds[i]));
        }
    }

    // =====================================================================================
    // Player doors between mining calls
    // =====================================================================================

    function _identities(Outcome memory o) private pure returns (bytes32[] memory ids_, bytes32[] memory tops_) {
        ids_ = new bytes32[](o.windowEnd);
        tops_ = new bytes32[](o.windowEnd);
        uint256 n;
        for (uint256 i; i < o.windowEnd; ++i) {
            if (o.idks[i] == bytes32(0)) continue;
            ids_[n] = o.idks[i];
            tops_[n] = o.tops[i];
            ++n;
        }
        _shrink(ids_, n);
        _shrink(tops_, n);
    }

    /// @dev The control run of the interleaved test: the reference again from `snap`, under
    ///      other words. Returns its trait buckets at the certificate and its identity records.
    function controlRun(uint256 snap) external returns (bytes32 traits, uint256 occ, bytes32 idHash, uint256 idCount) {
        require(msg.sender == address(this), "self only");
        assertTrue(vm.revertToState(snap));
        wordSalt = 0xC0;
        Outcome memory c = _run(K_REFERENCE, 0, 1);
        wordSalt = 0;
        assertTrue(_cutAtCertificate(c), "the control's window holds the read certificate");
        (bytes32[] memory ci,) = _identities(c);
        emit log_named_uint("control run: identity records in the window", ci.length);
        emit log_named_uint("control run: trait occurrences at the certificate", c.traitOccClose);
        return (c.traitClose, c.traitOccClose, keccak256(abi.encode(ci)), ci.length);
    }

    /// @dev Cut a run's compared window at its read certificate: just after the day's
    ///      DailySessionCompleted record. A call (or a door whose hostile hook mines) may run past
    ///      the certificate before the window is seen closed, and how far depends on its gas, so
    ///      both runs are compared to the same logical point. Returns false when the window
    ///      holds no certificate.
    function _cutAtCertificate(Outcome memory o) private pure returns (bool found) {
        for (uint256 i; i < o.windowEnd; ++i) {
            if (o.tops[i] != SESSION_COMPLETED_SIG) continue;
            o.windowEnd = i + 1;
            return true;
        }
    }

    function _reportTraitBuckets(Outcome memory v, Outcome memory r) private returns (uint256 differing) {
        if (v.traitHeads.length != 512 || r.traitHeads.length != 512) {
            emit log_string("a run's read window never opened or closed");
            return 512;
        }
        for (uint256 i; i < 512; ++i) {
            if (v.traitHeads[i] == r.traitHeads[i]) continue;
            if (differing < 10) emit log_named_uint("trait bucket differs (parity * 256 + trait)", i);
            ++differing;
        }
    }

    /// One staged day, with player doors (purchases, coinflip deposits and claims, AFKing
    /// deposits, Degenerette bets, sDGNRS burns, claimable claims, WWXRP entries) landing while
    /// the daily request waits for its word and between mining calls after it, until the read
    /// certificate, at random gas and multiplier. Every identity record of that window
    /// (RngTwinHandler._idSpec: winners, recipients, traits, buckets, entry indexes, rolls,
    /// tiers, win flags) up to the read certificate (DailySessionCompleted) matches the
    /// reference in order, including the records of mining that a hostile player's hook runs
    /// inside a door, and the Game's trait buckets (every occurrence's wallet ID, in order, in
    /// both parity buffers) at the certificate equal the reference's. A door's own records are
    /// not compared (the reference runs no doors).
    /// Amount differences are listed, not failed: the doors move live balances that
    /// settlements read. A control run of the reference under other words must give other
    /// identity records and other trait buckets, so both comparisons see what the word selects.
    /// forge-config: default.fuzz.runs = 2
    function testFuzz_InterleavedPlayerDoorsKeepTheWordsIdentities(uint256 entropy) public {
        idProbe = address(new MineFlipIdProbe(game, mockVRF, mockStETH, actors,
            vm.computeCreateAddress(address(vault), 1), vm.computeCreateAddress(address(vault), 2)));
        harness[idProbe] = true;
        traitSlots = new MineFlipTraitSlots().slots();
        traitCheck = true;
        _toWindow();
        uint256 snap = vm.snapshotState();
        // The control first, as a self-call, so its run's memory is freed before the twins run.
        bytes32 cTraits;
        bytes32 cIds;
        uint256 cIdCount;
        try this.controlRun(snap) returns (bytes32 t_, uint256, bytes32 i_, uint256 n_) {
            (cTraits, cIds, cIdCount) = (t_, i_, n_);
        } catch (bytes memory e) {
            emit log_named_bytes("the control run reverted", e);
            revert("the control run reverted");
        }
        assertTrue(vm.revertToState(snap));
        debugIds = vm.envOr("MFD_DEBUG_IDS", false);
        Outcome memory v = _run(K_INTERLEAVE, entropy, 1);
        assertTrue(vm.revertToState(snap));
        debugIds = vm.envOr("MFD_DEBUG_IDS", false);
        Outcome memory r = _run(K_REFERENCE, 0, 1);
        _summary("interleaved variant", v);
        _summary("reference", r);
        assertTrue(_cutAtCertificate(v), "the variant's window holds the read certificate");
        assertTrue(_cutAtCertificate(r), "the reference's window holds the read certificate");
        emit log_named_uint("records to the certificate (variant)", v.windowEnd);
        emit log_named_uint("records to the certificate (reference)", r.windowEnd);
        (bytes32[] memory vi, bytes32[] memory vt) = _identities(v);
        (bytes32[] memory ri, bytes32[] memory rt) = _identities(r);
        emit log_named_uint("identity records in the window (reference)", ri.length);
        emit log_named_uint("identity records in the window (variant)", vi.length);
        emit log_named_uint("trait occurrences when the window opens (reference)", r.traitOccOpen);
        emit log_named_uint("trait occurrences at the certificate (reference)", r.traitOccClose);
        emit log_named_uint("trait occurrences at the certificate (variant)", v.traitOccClose);
        uint256 idDiffs;
        for (uint256 i; i < vi.length && i < ri.length; ++i) {
            if (vi[i] == ri[i]) continue;
            emit log_named_uint("first differing identity record", i);
            emit log_named_bytes32("  variant topic0", vt[i]);
            emit log_named_bytes32("  reference topic0", rt[i]);
            ++idDiffs;
            break;
        }
        if (vi.length != ri.length) ++idDiffs;
        idDiffs += _compareAggregates(v, r, K_INTERLEAVE, v.windowEnd, r.windowEnd, true);
        uint256 amountDiffs;
        uint256 n = v.windowEnd < r.windowEnd ? v.windowEnd : r.windowEnd;
        for (uint256 i; i < n; ++i) {
            if (v.recs[i] == r.recs[i]) continue;
            if (amountDiffs < 20) emit log_named_bytes32("amount record differs, topic0", r.tops[i]);
            ++amountDiffs;
        }
        emit log_named_uint("records that differ in amount", amountDiffs);
        uint256 bucketDiffs = _reportTraitBuckets(v, r);
        vm.deleteStateSnapshot(snap);
        assertGt(v.doorsPending, 0, "player doors landed while the daily request waited for its word");
        assertGt(v.doorsWord, 0, "player doors landed between mining calls after the word");
        assertGt(ri.length, 0, "the window produced identity records");
        assertGt(r.traitOccClose, r.traitOccOpen, "the daily word rolled traits inside the window");
        assertEq(idDiffs, 0, "a player door between mining calls changed an identity the word selects");
        assertEq(bucketDiffs, 0, "a player door changed the trait buckets the word rolled");
        assertEq(v.traitClose, r.traitClose, "the trait buckets at the certificate match the reference");
        assertTrue(cTraits != r.traitClose, "control: other words roll other trait buckets");
        assertTrue(cIdCount != ri.length || cIds != keccak256(abi.encode(ri)), "control: other words select other identities");
        assertTrue(_stoppedElsewhere(v, r), "some variant call stopped at an item no reference call stopped at");
        assertTrue(v.stopKinds & ~r.stopKinds != 0, "some variant call stopped before a worker no reference call stopped before");
    }

    /// @dev Outside every compared run: buy heavily each day and settle until `target` is the
    ///      current level (or `days_` days pass).
    function _climb(uint24 target, uint256 days_, uint256 boxEth) private returns (uint256 d) {
        for (; d < days_ && game.currentLvl() < target; ++d) {
            (,,, bool locked, uint256 price) = game.purchaseInfo_g1027();
            if (!locked) {
                vm.deal(actors[1], actors[1].balance + boxEth + price * 10);
                _purchase(0, actors[1], 4_000, BoxOrderLib.boCustomFloor(boxEth), price * 10 + boxEth);
            }
            // Growth bets on every open round, so a sealed round inside the window has winners.
            for (uint256 i; i < actors.length; ++i) {
                _door(11, actors[i], address(parimutuel), 0, abi.encodeWithSignature(
                    "placeBet(uint32,bool)", uint32(0), (d + i) % 2 == 0));
            }
            vm.warp(vm.getBlockTimestamp() + 1 days + 1);
            _settle();
        }
    }
}
