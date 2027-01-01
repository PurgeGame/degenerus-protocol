// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm, VmSafe} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";
import {DegenerusGame} from "../../../contracts/DegenerusGame.sol";
import {MockVRFCoordinator} from "../../../contracts/mocks/MockVRFCoordinator.sol";
import {MockStETH} from "../../../contracts/mocks/MockStETH.sol";
import {ContractAddresses} from "../../../contracts/ContractAddresses.sol";
import {RngTags} from "../../../contracts/libraries/RngTags.sol";
import {GameSlots, GameSlotKeys} from "../../helpers/GameSlots.sol";
import {PeripheralSlots} from "../../helpers/PeripheralSlots.sol";
import {AnyInputHandler} from "./AnyInputHandler.sol";
import {EndingWitness} from "../helpers/EndingWitness.sol";

interface ITwinGame {
    function minerAction() external returns (uint8);
}

interface ITwinWwxrp {
    function bucketInfo(uint24 day, uint8 bucket) external view returns (uint256, uint256, uint32);
    function findWinningEntry(uint24 day) external view returns (bool found, uint32 entryIndex, uint32 id);
    function dayClaimed(uint24 day) external view returns (bool);
}

interface ITwinCoinflip {
    function recordPool() external view returns (uint128);
}

interface ITwinSdgnrs {
    function poolBalance(uint8 pool) external view returns (uint256);
}

interface ITwinFlip {
    function vaultMintAllowance() external view returns (uint256);
}

/// @title RngTwinHandler -- clock-matched twin worlds for the VRF requests of the campaign
/// @notice A request R pending at the start of a handler call is settled before the call's own
///         action, in a window run four times from one state snapshot under one seeded plan:
///           A(W)   the plan's clock, the word W, mining by the keeper, no player action;
///           A(W')  the same with a second word W' (the opposite coin bit);
///           B(W')  the plan's clock and mining with the plan's player doors, word W';
///           B(W)   the same doors with W, run last and kept as the campaign's state.
///         A call that settles a window skips its own action, so no revert of that action rolls a
///         window back; windows begun and kept are counted outside EVM state and must agree.
///         A chain of requests inside one call is sampled: the first request is twinned, each
///         later one two times in three, and the rest are delivered and drained with no door.
///         The plan fixes every timestamp (the fulfilment, the first mining phase, up to two later
///         phases) and the gas of every mining call (1M, 2M, 4M, 8M or 16M plus up to 1M; a call
///         refused for gas is repeated at the per-transaction cap, and from the 49th call of a
///         phase on every call carries that cap). A session spans several
///         calls and the four worlds follow one schedule, so no difference is a clock or gas
///         effect. A phase ends when the miner has nothing to do, waits for a word or would send
///         a mid-day request; a world that sends the next daily request runs no later phase.
///         World B adds doors before the fulfilment (D1), between the fulfilment and the first
///         mining call (D2) and, in half of the windows, between mining calls and before later
///         phases (late doors). Between two mining calls every second door is one that creates a
///         word consumer (order, wager, entry, burn). A door that lands while the miner's next
///         action is 4 to 13 (Storage.MinerAction, tickets to the read certificate) landed while
///         the word was published and its consumers were not done; these are counted apart.
///         Recorded: the events of the fulfilment and of every mining call, and one claim record
///         per world. Three results are computed inside a player's claim (the WWXRP draw winner,
///         a foil match with its payout spin, a foil gold claim), so each world makes the claims
///         itself: the pack claims at the first boundary between mining calls with the daily lock
///         released (undone at once), and at its end the claim of the one draw day the window's
///         word settles (day d - 1 of a daily request for day d). That claim is open at the end
///         of every world wherever the world's next request fell. The claims of doors and probes
///         are compared.
///
///         Property (non-interference): what depends on the word is the same with and without
///         doors. With dA = A(W) minus A(W') and dB = B(W) minus B(W') as multisets (and the same
///         with the words swapped), dA must equal dB.
///           lost:   a record of dA not in dB. A word-dependent outcome of the door-free world
///                   changed or vanished when players acted after the request.
///           gained: a record of dB not in dA. A record that exists only with doors depends on
///                   the word that was already requested (late work resolved by that word), or is
///                   the changed form of a lost record.
///         A door that changes or adds a record equally under both words cancels out: that is
///         work the door created for a later word, or a live field with no word in it.
///
///         Two tiers compare the same records:
///           identity  The whitelisted fields of the kinds that name a selection (_idSpec: winner
///                     or recipient, trait, bucket, entry index, roll, tier, win flag). Nothing is
///                     masked, every phase counts, late doors included. Three flows are left out,
///                     each stated with its source in _idExcluded and counted in the report. A
///                     lost or gained identity record fails in every mode.
///           amount    Every compared event in full after the projections of the fields that read
///                     live state (_project), without the bookkeeping kinds (_ignored), with the
///                     kinds that are live by an owner ruling tallied apart (_split) and two
///                     credit kinds netted per wallet (_net). A lost record, or a record gained
///                     before a late door landed, is listed (amounts that read live balances or
///                     follow the crank's timing are part of the game) and fails only under
///                     RNGTWIN_STRICT=true; a gained bookkeeping record after a late door is
///                     reported apart. A window whose
///                     next request found another state with doors than without, or was sent
///                     under one word only, is not evaluated in this tier (_cut, _requestSplit).
///         A window can hold a level's purchase deadline. The money in the next pool at that reset
///         decides whether the level goes on (Storage._endingReason), so orders among the doors
///         decide it: without them the level times out and the ending starts, with them the target
///         is met and the game goes on. From that mining phase on the two worlds do different work
///         by rule, and the window is compared on the phases before it, without its claim record
///         (_deadlinePhase). Only that direction is taken out: a level that goes on without doors
///         and times out with them stays in the comparison.
///         A campaign cannot be replayed from its seed: in another forge process the fuzzer
///         calls the same doors with other arguments. The first differing window of each tier
///         therefore carries its facts in the failure reason (_noteWorlds): the plan's clocks and,
///         per world, the miner's next action before every mining call, the call that sent the
///         next request, the state at the closing probe and the doors that ran.
///         RNGTWIN_DUMP=true adds, to the first noted amount difference, every event of the
///         differing kinds in all four worlds.
///         Every mining call, in every world, is made by one walletless keeper, so miner
///         compensation (no outcome domain) is the same record in all of them and is not compared.
contract RngTwinHandler is AnyInputHandler {
    struct Ev {
        bytes32 key;
        bytes32 keyD;
        bytes32 kind;
        bytes32 tkey;
        uint32 src;
        uint32 t1;
        uint8 phase;
        bytes32 idKey;
    }

    struct World {
        Rec rec;
        uint256[] mintDelta;
        Ev[] evs;
        Vm.Log[] raw;
        uint8 last;
        bool requested;
        bool fulfilled;
        bool capped;
        bool donated;
        bool probed;
        bool recordTouched;
        bytes32 reqState;
        uint32 mines;
        uint64 msDoor;
        uint64 msProbe;
        uint64 msAll;
        bool packProbed;
        bool packLocked;
        Vm.Log[] packLogs;
        uint32[] settled;
        bytes acts;
        uint32[] doors;
        uint256 end;
        uint8 timedOut;
        uint8 deadlineMet;
    }

    struct Plan {
        uint256 seed;
        uint256 tF;
        uint256[3] tP;
        uint8 phases;
        uint8 nD1;
        uint8 nD2;
        bool late;
        bool terminal;
        uint24 drawDay;
        uint256 msDoor;
    }

    struct Win {
        uint256 id;
        uint256 tR;
        bool donated;
        bool questLive;
        bool packProbeOff;
        uint256 limited;
        uint256 limitSplit;
        uint24 openDay;
        Plan p;
        World a1;
        World a2;
        World b1;
        World b2;
    }

    /// @dev One world's record while it runs: the logs of the fulfilment and of each mining
    ///      call with their phase, and whether a late door has run.
    struct Rec {
        Vm.Log[][] parts;
        uint8[] phaseOf;
        uint256 k;
        uint8 afterLate;
    }

    /// @dev What a window's projection needs beyond the log itself: whether the window is
    ///      terminal, the bits door batches changed in each wallet's mint record, whether a door
    ///      batch moved the record pool or the sDGNRS Reward pool, whether the four worlds differ
    ///      in the pass purchase sDGNRS makes from its balance; and, per world in log order, the
    ///      first position its mining calls appended to each box buffer, the record bounties it
    ///      paid as (wallet id << 128) | FLIP paid, and the wallets whose spin hit the pool cap
    ///      with the records of that spin still to come (CAP_BOX, CAP_SPIN, CAP_CREDIT). The last four:
    ///      the two wallet sets of _boxLimits, the wallet whose limited box is being reported, and the
    ///      words the record at hand leaves out of its identity key on top of _idSpec.
    struct Ctx {
        bool terminal;
        uint256[] mintDelta;
        uint256[2] boxBase;
        uint256[] bounties;
        uint256 nBounties;
        bool protoBuy;
        bool recordTouched;
        uint256[] capId;
        uint256[] capOpen;
        uint256 nCap;
        uint256 limited;
        uint256 limitSplit;
        uint256 restOf;
        uint256 idDrop;
    }

    struct Cmp {
        Ev[] a1;
        Ev[] a2;
        Ev[] b1;
        Ev[] b2;
        Ev[] dA1;
        Ev[] dA2;
        Ev[] dB1;
        Ev[] dB2;
        Ev[] l1;
        Ev[] g1;
        Ev[] l2;
        Ev[] g2;
        Ev[] m1;
        Ev[] x1;
        Ev[] vl1;
        Ev[] vg1;
        Ev[] vl2;
        Ev[] vg2;
        bool loanDiff;
        uint8 cut;
    }

    /// @dev What decides whether a differing event is live by ruling in this window.
    struct LiveCtx {
        bool quest;
        bool loan;
        address[] owners;
        uint256[] amounts;
        uint256 nAmounts;
        uint32[] settledB1;
        uint32[] settledB2;
    }

    address internal constant KEEPER = address(uint160(0x7717E4));
    address internal constant GAME_ADDR = ContractAddresses.GAME;
    address internal constant SDGNRS_ADDR = ContractAddresses.SDGNRS;
    address internal constant QUESTS_ADDR = ContractAddresses.QUESTS;
    bytes32 internal constant SALT = keccak256("rng-twin-world");
    /// @dev Mining calls one phase of one world may make. A window that reaches it fails the campaign.
    uint256 internal constant MINE_CAP = 400;
    /// @dev From this call of a phase on, every mining call carries the per-transaction cap.
    uint256 internal constant FULL_GAS_FROM = 48;
    /// @dev The per-transaction gas cap: the retry of a mining call its seeded gas could not admit.
    uint256 internal constant GAS_FULL = 16_777_216;
    /// @dev Requests one handler call settles. The first is always twinned, the rest two in three.
    uint256 internal constant CHAIN_CAP = 8;
    uint256 internal constant TWIN_ODDS = 3;
    bytes4 internal constant NO_WORK = bytes4(keccak256("NoWork()"));
    bytes4 internal constant RNG_NOT_READY = bytes4(keccak256("RngNotReady()"));
    /// @dev Storage.MinerAction values the mining loops read.
    uint8 internal constant ACT_IDLE = 0;
    uint8 internal constant ACT_WAIT = 2;
    uint8 internal constant ACT_TICKETS = 4;
    uint8 internal constant ACT_CERTIFY = 13;
    uint8 internal constant ACT_REQUEST_MIDDAY = 17;
    /// @dev Advance stage of a sent request (RngModule.STAGE_RNG_REQUESTED).
    uint256 internal constant STAGE_REQUESTED = 1;
    uint8 internal constant REWARD_POOL = 3;
    uint256 internal constant CAP_BOX = 1;
    uint256 internal constant CAP_SPIN = 2;
    uint256 internal constant CAP_CREDIT = 4;
    uint256 internal constant CAP_TAIL = 8;
    /// @dev Phase flag of a world B event recorded after that world's first late door.
    uint8 internal constant AFTER_LATE = 0x80;
    /// @dev Phase flag of a record logged by the step that sent the next daily request.
    uint8 internal constant REQ_STEP = 0x20;
    uint8 internal constant PHASE_MASK = 0x5f;
    /// @dev Phase of the claim record: WWXRP draw claims made by doors and by the closing probe.
    uint8 internal constant PROBE = 0x40;
    /// @dev The request-state fields of the Game's packed header word: logical day, level, jackpot
    ///      phase, jackpot counter, last purchase day, decimator flags (bit 0 window open, bit 1
    ///      opening day) and jackpot flags. The constructor checks that they share one slot.
    uint256 internal constant REQUEST_STATE_MASK = (uint256(0xffffff) << (8 * GameSlots.DAILY_IDX_OFFSET))
        | (uint256(0xffffff) << (8 * GameSlots.LEVEL_OFFSET))
        | (uint256(0xff) << (8 * GameSlots.JACKPOT_PHASE_FLAG_OFFSET))
        | (uint256(0xff) << (8 * GameSlots.JACKPOT_COUNTER_OFFSET))
        | (uint256(0xff) << (8 * GameSlots.LAST_PURCHASE_DAY_OFFSET))
        | (uint256(0x03) << (8 * GameSlots.DECIMATOR_FLAGS_OFFSET))
        | (uint256(0xff) << (8 * GameSlots.JACKPOT_FLAGS_OFFSET));
    /// @dev Gas a call must still hold to start another window of a request chain.
    uint256 internal constant CHAIN_GAS_FLOOR = 60_000_000_000;
    /// @dev Draw days a foil match is tried against.
    uint256 internal constant PROBE_MATCH_DAYS = 3;
    /// @dev A world's action trail (World.acts): one byte per mining call, the miner's next action
    ///      before it, between these markers.
    uint256 internal constant ACTS_CAP = 1_400;
    uint8 internal constant ACT_PHASE = 0xF0;
    uint8 internal constant ACT_FAILED = 0xFD;
    uint8 internal constant ACT_REQ = 0xFE;
    /// @dev Wallet ids whose mint record is watched across door batches.
    uint256 internal constant MINT_IDS = 64;
    uint256 internal constant BOUNTY_CAP = 32;
    uint256 internal constant CAPPED_CAP = 16;
    /// @dev Kinds compared as a net amount per wallet (see _net).
    bytes32 internal constant K_BAF_FLIP = keccak256(abi.encode(ContractAddresses.JACKPOTS, BAF_FLIP_TOPIC));
    bytes32 internal constant K_CLAIM_STATE = keccak256(abi.encode(ContractAddresses.COINFLIP, CLAIM_STATE_TOPIC));
    bytes32 internal constant K_PRIZE_CREDITED = keccak256(abi.encode(ContractAddresses.WWXRP, PRIZE_CREDITED_TOPIC));
    bytes32 internal constant K_DRAW_CLAIMED = keccak256(abi.encode(ContractAddresses.WWXRP, DRAW_CLAIMED_TOPIC));
    bytes32 internal constant K_BOX_REST = keccak256(abi.encode(ContractAddresses.GAME, BOX_REST_TOPIC));
    bytes32 internal constant K_BOX_SPIN = keccak256(abi.encode(ContractAddresses.GAME, BOX_SPIN_TOPIC));
    bytes32 internal constant K_BOX_DGNRS = keccak256(abi.encode(ContractAddresses.GAME, BOX_DGNRS_TOPIC));
    bytes32 internal constant K_BOX_PASSES = keccak256(abi.encode(ContractAddresses.GAME, BOX_PASSES_TOPIC));
    bytes32 internal constant K_TRAITS = keccak256(abi.encode(ContractAddresses.GAME, TRAITS_GENERATED_TOPIC));
    bytes32 internal constant K_QUEST_SLOT = keccak256(abi.encode(ContractAddresses.QUESTS, QUEST_SLOT_TOPIC));
    bytes32 internal constant K_QUEST_LEVEL = keccak256(abi.encode(ContractAddresses.QUESTS, QUEST_LEVEL_TOPIC));
    bytes32 internal constant K_FLIP_TRANSFER = keccak256(abi.encode(ContractAddresses.COIN, TRANSFER_TOPIC));
    bytes32 internal constant K_VAULT_ESCROW = keccak256(abi.encode(ContractAddresses.COIN, VAULT_ESCROW_TOPIC));
    bytes32 internal constant K_VAULT_SPENT = keccak256(abi.encode(ContractAddresses.COIN, VAULT_SPENT_TOPIC));
    bytes32 internal constant K_STAKE_UPDATED = keccak256(abi.encode(ContractAddresses.COINFLIP, STAKE_UPDATED_TOPIC));
    bytes32 internal constant FOIL_MATCH_TOPIC = keccak256("FoilMatchClaimed(uint32,uint24,uint256,uint8,uint256)");
    bytes32 internal constant GOLDEN_FOIL_TOPIC = keccak256("GoldenTicketFoil(uint32,uint24,uint8,uint8,uint256)");
    bytes32 internal constant DEGENERETTE_TOPIC = keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");
    bytes32 internal constant DRAW_CLAIMED_TOPIC = keccak256("DrawClaimed(uint24,uint32,bool,uint256,uint8,uint32)");
    uint256 internal constant NOTE_CAP = 160;
    uint256 internal constant RAW_CAP = 320;
    bytes32 internal constant MINER_WORK_TOPIC = keccak256("MinerWork(address,uint8,uint256,uint256)");
    bytes32 internal constant MINER_BOUNTY_TOPIC = keccak256("MinerBounty(uint8,address,uint256)");
    bytes32 internal constant STAKE_UPDATED_TOPIC = keccak256("CoinflipStakeUpdated(uint32,uint24,uint256,uint256)");
    bytes32 internal constant DAILY_SNAPSHOT_TOPIC =
        keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)");
    bytes32 internal constant DAY_RESOLVED_TOPIC = keccak256("CoinflipDayResolved(uint24,bool,uint16,uint128)");
    bytes32 internal constant CLAIM_STATE_TOPIC = keccak256("CoinflipClaimState(uint32,uint128,uint128,uint24)");
    bytes32 internal constant POOLS_SETTLED_TOPIC =
        keccak256("PoolsSettled(uint24,uint24,uint24,uint256,uint256,uint256,uint256,uint256,uint256)");
    bytes32 internal constant CLAIMABLE_SPENT_TOPIC = keccak256("ClaimableSpent(uint32,uint256,uint256,uint8,uint256)");
    bytes32 internal constant LOOTBOX_BUY_TOPIC = keccak256("LootBoxBuy(uint32,uint48,uint32,uint256)");
    bytes32 internal constant SLIP_PLACED_TOPIC = keccak256("CrapsSlipPlaced(uint32,uint256)");
    bytes32 internal constant AFF_EARNINGS_TOPIC = keccak256("AffiliateEarningsRecorded(uint32,uint256)");
    bytes32 internal constant AFF_TOP_TOPIC = keccak256("AffiliateTopUpdated(uint24,uint32,uint96)");
    bytes32 internal constant MINT_RECORDED_TOPIC = keccak256("MintRecorded(uint32,uint256)");
    bytes32 internal constant BATCH_CLOSED_TOPIC = keccak256("RedemptionBatchClosed(uint32,uint256,uint256,uint256)");
    bytes32 internal constant PAYOUT_CAPPED_TOPIC = keccak256("PayoutCapped(uint32,uint256,uint256)");
    bytes32 internal constant PLAYER_CREDITED_TOPIC = keccak256("PlayerCredited(uint32,uint256)");
    bytes32 internal constant BOX_SPIN_TOPIC = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
    bytes32 internal constant BOX_REST_TOPIC = keccak256("BoxRestRolled(uint32,uint256,uint256,uint8)");
    bytes32 internal constant BOX_DGNRS_TOPIC = keccak256("LootBoxDgnrsBatch(uint32,uint256,uint256)");
    bytes32 internal constant BOX_PASSES_TOPIC = keccak256("LootBoxCrapsPasses(uint32,uint32,uint32,uint24)");
    bytes32 internal constant LOOTBOX_REWARD_TOPIC = keccak256("LootBoxReward(uint32,uint8,uint256,uint256)");
    bytes32 internal constant LOOTBOX_OPENED_TOPIC =
        keccak256("LootBoxOpened(uint32,uint48,uint256,uint24,uint32,uint256,bool)");
    bytes32 internal constant LOAN_SEIZED_TOPIC = keccak256("LoanSeized(uint32,uint32)");
    bytes32 internal constant LOAN_REPAID_TOPIC = keccak256("LoanRepaid(uint32,address,uint256)");
    bytes32 internal constant VAULT_ESCROW_TOPIC = keccak256("VaultEscrowRecorded(address,uint256)");
    bytes32 internal constant VAULT_SPENT_TOPIC = keccak256("VaultAllowanceSpent(address,uint256)");
    bytes32 internal constant WHALE_PASS_TOPIC = keccak256("WhalePassPurchased(uint32,uint256,uint256)");
    bytes32 internal constant ENTRIES_RANGE_TOPIC = keccak256("EntriesQueuedRange(uint32,uint24,uint24,uint24,uint32)");
    bytes32 internal constant ENTRIES_QUEUED_TOPIC = keccak256("EntriesQueued(uint32,uint24,uint32)");
    bytes32 internal constant CRAPS_PASSES_TOPIC = keccak256("CrapsPassesCredited(uint32,bool,uint256)");
    bytes32 internal constant AFFILIATE_TOPIC = keccak256("Affiliate(uint256,bytes32,uint32)");
    bytes32 internal constant STREAK_BONUS_TOPIC = keccak256("QuestStreakBonusAwarded(uint32,uint16,uint24,uint24)");
    bytes32 internal constant STREAK_RESET_TOPIC = keccak256("QuestStreakReset(uint32,uint24,uint24)");
    bytes32 internal constant STREAK_SHIELD_TOPIC = keccak256("QuestStreakShieldUsed(uint32,uint16,uint16,uint24)");
    bytes32 internal constant BAF_FLIP_TOPIC = keccak256("BafFlipRecorded(uint32,uint24,uint256,uint256)");
    bytes32 internal constant AFKING_SPENT_TOPIC = keccak256("AfkingSpent(uint32,uint256)");
    bytes32 internal constant BATTLE_LOCKED_TOPIC = keccak256("JackpotBattleLocked(uint64,uint24,uint256,uint256)");
    bytes32 internal constant BIG_RECORD_TOPIC = keccak256("BigRecordUpdated(uint8,uint32,uint256,uint128,uint256)");
    bytes32 internal constant POOL_TRANSFER_TOPIC = keccak256("PoolTransfer(uint8,address,uint256)");
    bytes32 internal constant PRIZE_CREDITED_TOPIC = keccak256("PrizeCredited(uint32,uint256,uint256)");
    bytes32 internal constant QUEST_SLOT_TOPIC = keccak256("QuestSlotRolled(uint24,uint8,uint8,uint8,uint24)");
    bytes32 internal constant QUEST_LEVEL_TOPIC = keccak256("LevelQuestRolled(uint24,uint24,uint8,uint256)");
    bytes32 internal constant TRAITS_GENERATED_TOPIC = keccak256("TraitsGenerated(uint32,uint256,uint32)");
    bytes32 internal constant TICKET_GEN_STARTED_TOPIC = keccak256("TicketGenerationStarted(uint24,uint256)");
    bytes32 internal constant JACKPOT_ETH_WIN_TOPIC = keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");
    bytes32 internal constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 internal constant ADVANCE_TOPIC = keccak256("Advance(uint8,uint24)");
    bytes32 internal constant ENTRY_TRAITS_TOPIC =
        keccak256("EntryTraitsRevealed(uint256,uint256,uint256,uint256,uint144)");
    uint256 public constant ID_DONATE_ETH = 8;
    uint256 public constant ID_DONATE_STETH = 45;
    uint256 public constant ID_DAY_START = 52;

    // ------------------------------------------------------------------ door table
    mapping(bytes4 => bytes) internal _doorTypes;
    mapping(bytes4 => uint256) internal _doorId;
    bytes4[] internal _doorList;
    /// @dev The doors that create something a word resolves: orders, wagers, entries, burns.
    bytes4[] internal _consumerDoors;

    // ------------------------------------------------------------------ window state
    bool internal _inWindow;
    /// @dev The suite that deployed this handler. A call from anyone else is a campaign call, whose
    ///      verdicts and window counts are mirrored outside EVM state (see _reconcile).
    address internal immutable _suite;
    bool internal _campaign;
    bytes32 internal _entropy;
    uint256 internal _stuck;
    string internal _prefix;
    /// @dev The kept world's doors: successes by phase (1 = before the fulfilment,
    ///      2 = fulfilment to first consuming mining call, 3 = later), and the calls in order.
    uint256[4] internal _wLand;
    uint32[] internal _trace;
    bool internal _wDonated;
    bool internal _wRecordTouched;
    /// @dev The kept world's doors that landed while its session was published and not complete.
    uint256 internal _wMid;
    /// @dev WWXRP draw claims logged by door calls of the running world (ABI-encoded logs).
    bytes[] internal _stash;
    /// @dev Wallets whose coinflip a door of the running world settled, and the Vault (1) when a
    ///      door batch moved its FLIP mint allowance (see _isLive).
    uint32[] internal _wSettled;
    uint24 internal _flipDaySeen;
    uint256 public bystanderFlipExpiries;
    /// @dev The lowest coinflip preview an aged-out win left the bystander with.
    uint256 public bystanderFlipFloor = type(uint256).max;
    uint256 public packProbeOffWindows;
    uint256 public reqLiveWindows;
    uint256 public questDayWindows;
    /// @dev Per wallet id: the bits of mintPacked_ that the running world's door batches changed.
    uint256[64] internal _mintDelta;
    bytes[] internal _script1;
    bytes[] internal _script2;
    bool internal _scripted;
    uint256 internal _scriptDelay;

    // ------------------------------------------------------------------ word-dependent kinds
    mapping(bytes32 => uint8) internal _wdState;
    bytes32[] public seenKinds;
    mapping(bytes32 => bool) internal _seen;
    mapping(bytes32 => address) public kindEmitter;
    mapping(bytes32 => bytes32) public kindTopic;
    mapping(bytes32 => uint256) public kindWindows;
    mapping(bytes32 => uint256) public kindWdWindows;
    mapping(bytes32 => uint256) public kindEvents;
    mapping(bytes32 => uint256) public lostOf;
    mapping(bytes32 => uint256) public gainedOf;
    mapping(bytes32 => uint256) public lateGainedOf;
    mapping(bytes32 => uint256) public softOf;
    mapping(bytes32 => uint256) public softTopicOf;
    mapping(bytes32 => uint256) public liveOf;

    // ------------------------------------------------------------------ counters
    uint256 public windows;
    uint256 public compared;
    uint256 public plainDrains;
    uint256 public unfulfilled;
    uint256 public cappedWindows;
    uint256 public truncatedWindows;
    /// @dev Windows cut at a purchase deadline that the doors' orders met (see _deadlinePhase).
    uint256 public deadlineWindows;
    uint256 public terminalWindows;
    uint256 public doorRequests;
    uint256 public lateWindows;
    uint256 public donationWindows;
    uint256 public winsD1;
    uint256 public winsD2;
    uint256 public winsLate;
    uint256 public winsNoDoor;
    /// @dev Windows with a door landed while the session was published and not complete, and those
    ///      doors by the miner's next action at that moment (Storage.MinerAction, 4 to 13).
    uint256 public midWindows;
    uint256[21] public midLandedAt;
    /// @dev Mining calls of kept worlds that needed the per-transaction cap, and more than it.
    uint256 public gasRetries;
    uint256 public gasOverCap;
    /// @dev Identity records of door and probe claims in A(W) compared (every claim kind).
    uint256 public claimsCompared;
    uint256 public probedWindows;
    uint256 public drawClaimsCompared;
    uint256 public eventsCompared;
    uint256 public wdEventsCompared;
    uint256 public extraEvents;
    uint256 public wdPairEvents;
    uint256 public softEvents;
    uint256 public softTopicEvents;
    /// @dev Events live by ruling that differ with doors, reported apart (see _split).
    uint256 public liveEvents;
    /// @dev Windows where the four worlds differ in the pass purchase sDGNRS makes from its balance.
    uint256 public protoBuyWindows;
    /// @dev Second rolls of boxes above the ticket limit in world A(W), and windows where doors moved a
    ///      box over that limit, so that one world of a pair holds a second roll the other does not.
    uint256 public limitedBoxes;
    uint256 public limitSplitWindows;
    /// @dev Windows where a door changed a loan settlement (repaid instead of seized, or the reverse).
    uint256 public loanDiffWindows;
    bool internal _liveNoted;
    /// @dev Strict results: windows with a lost event, or with a gained event recorded before the
    ///      world's first late door.
    uint256 public diffWindows;
    uint256 public lostWindows;
    uint256 public lostEvents;
    uint256 public gainedWindows;
    uint256 public gainedEvents;
    /// @dev Gained events recorded after a late door, reported apart.
    uint256 public lateGainedWindows;
    uint256 public lateGainedEvents;
    mapping(uint256 => uint256) public landedD1;
    mapping(uint256 => uint256) public landedD2;
    /// @dev For a scripted window only (`scriptWindow`), so a self-test reads the phase its own
    ///      doors landed in, not a later window's: doors that landed with their effect record
    ///      (`_scriptedEffect`), and doors that landed without it.
    mapping(uint256 => uint256) public scriptedD1;
    mapping(uint256 => uint256) public scriptedD2;
    mapping(uint256 => uint256) public scriptedNoopD1;
    mapping(uint256 => uint256) public scriptedNoopD2;
    /// @dev Whether the door call just made wrote its effect record (set from the door's own logs).
    bool internal _doorTookEffect;
    mapping(uint256 => uint256) public landedLate;
    /// @dev Per draw family (1-24, see _familyOf): windows whose A(W) or B(W) record holds
    ///      one of its kinds; of those, windows where the family's A events differ between the two
    ///      words; windows with a successful door before the fulfilment, between fulfilment and
    ///      first consuming mining call, and later; and the family's A(W) events compared.
    uint256[25] public famWindows;
    uint256[25] public famWd;
    uint256[25] public famD1;
    uint256[25] public famD2;
    uint256[25] public famLate;
    uint256[25] public famEvents;
    /// @dev Identity tier: A(W) identity records compared, those that depend on the word (in one
    ///      of A(W), A(W') only), per family, and the windows and records that differ with doors.
    uint256 public idEventsCompared;
    uint256 public idWdEvents;
    uint256[25] public famIdEvents;
    uint256 public idDiffWindows;
    uint256 public idLostEvents;
    uint256 public idGainedEvents;
    string[] internal _notes;
    uint256 internal _notedWindows;
    bool internal _noteUncapped;
    bool internal _softNoted;

    constructor(
        DegenerusGame game_,
        MockVRFCoordinator vrf_,
        MockStETH steth_,
        address[] memory actors_,
        address bystander_,
        uint256 seatId_,
        address dgve_,
        address dgvf_,
        string memory prefix_
    ) AnyInputHandler(game_, vrf_, steth_, actors_, bystander_, seatId_, dgve_, dgvf_) {
        require(
            GameSlots.LEVEL == GameSlots.DAILY_IDX && GameSlots.JACKPOT_PHASE_FLAG == GameSlots.DAILY_IDX
                && GameSlots.JACKPOT_COUNTER == GameSlots.DAILY_IDX && GameSlots.LAST_PURCHASE_DAY == GameSlots.DAILY_IDX
                && GameSlots.DECIMATOR_FLAGS == GameSlots.DAILY_IDX && GameSlots.JACKPOT_FLAGS == GameSlots.DAILY_IDX,
            "request-state fields left the header word"
        );
        _suite = msg.sender;
        _prefix = prefix_;
        _names[ID_DONATE_ETH] = "tw_donateEth";
        _names[ID_DONATE_STETH] = "tw_donateSteth";
        _names[ID_DAY_START] = "tw_dayStart";
        _initDoors();
    }

    // =====================================================================================
    // Donation doors: value reaches the Game outside every ledger
    // =====================================================================================

    /// @notice ETH forced onto the Game (a self-destruct send): no receive hook runs.
    function tw_donateEth(uint256 a, uint256 amount) external act(a) {
        _lastId = ID_DONATE_ETH;
        ++calls[ID_DONATE_ETH];
        amount = bound(amount, 1 gwei, 200 ether);
        if (amount > currentActor.balance || game.gameOver()) return;
        if (_inWindow) _wDonated = true;
        int256 s0 = signedSurplus();
        _ethSent[currentActor] += amount;
        vm.deal(currentActor, currentActor.balance - amount);
        vm.deal(address(game), address(game).balance + amount);
        surplusSeen += signedSurplus() - s0;
        ++oks[ID_DONATE_ETH];
    }

    /// @notice stETH minted by an actor and transferred to the Game.
    function tw_donateSteth(uint256 a, uint256 amount) external act(a) {
        _lastId = ID_DONATE_STETH;
        ++calls[ID_DONATE_STETH];
        amount = bound(amount, 1 gwei, 200 ether);
        if (amount > currentActor.balance || game.gameOver()) return;
        if (_inWindow) _wDonated = true;
        int256 s0 = signedSurplus();
        _ethSent[currentActor] += amount;
        vm.prank(currentActor);
        steth.submit{value: amount}(address(0));
        uint256 held = steth.balanceOf(currentActor);
        vm.prank(currentActor);
        steth.transfer(address(game), held);
        surplusSeen += signedSurplus() - s0;
        ++oks[ID_DONATE_STETH];
    }

    /// @notice Move to a point inside the next game day and make one mining call: the day's request
    ///         goes out and its window runs.
    function tw_dayStart(uint256 a, uint256 offset) external act(a) {
        _lastId = ID_DAY_START;
        ++calls[ID_DAY_START];
        uint24 lvl = game.currentLvl();
        vm.warp(_nextReset(block.timestamp) + bound(offset, 1 minutes, 6 hours));
        if (_mine(currentActor)) ++oks[ID_DAY_START];
        if (game.currentLvl() > lvl) ghost_levels += game.currentLvl() - lvl;
        if (game.gameOver()) ghost_gameOver = 1;
    }

    /// @notice Run-end and self-test hook (not a fuzz target): settle the pending requests.
    function settle() external {
        _reconcile();
        _settle();
        _commit();
    }

    /// @notice Self-test hook (not a fuzz target): the word of the next scripted window arrives
    ///         `delay` seconds after its first doors.
    function scriptDelay(uint256 delay) external {
        _scriptDelay = delay;
    }

    /// @notice Self-test hook (not a fuzz target): the next window runs these door calls (handler
    ///         calldata) before the fulfilment and between fulfilment and first consuming mining
    ///         call, with no clock move but `scriptDelay` and one mining phase.
    function scriptWindow(bytes[] calldata d1, bytes[] calldata d2) external {
        delete _script1;
        delete _script2;
        for (uint256 i; i < d1.length; ++i) _script1.push(d1[i]);
        for (uint256 i; i < d2.length; ++i) _script2.push(d2[i]);
        _scripted = true;
    }

    /// @notice The environment key of one per-run record (the report library reads verdicts there).
    function runKey(string memory k) public view returns (string memory) {
        return string.concat(_prefix, k, "_", vm.toString(vm.envOr(string.concat(_prefix, "TW_RUNS"), uint256(0))));
    }

    // =====================================================================================
    // Choke points
    // =====================================================================================

    /// @dev Start of every actor-carrying handler call. A request pending here is settled now, and
    ///      the call is taken: its own action does not run, so nothing after a window can revert
    ///      the call and roll the window back. Windows run nowhere else (bar the run-end hook).
    function _enter() internal override returns (bool taken) {
        if (_inWindow) return false;
        _campaign = msg.sender != _suite;
        _reconcile();
        _entropy = keccak256(abi.encode(_entropy, msg.data));
        uint24 lvl = game.currentLvl();
        uint256 n = windows + plainDrains;
        _settle();
        if (game.currentLvl() > lvl) ghost_levels += game.currentLvl() - lvl;
        if (game.gameOver()) ghost_gameOver = 1;
        taken = windows + plainDrains != n;
    }

    function _exit() internal override {
        if (!_inWindow) _commit();
    }

    /// @dev Window counts are mirrored in the environment, which a reverted call does not undo:
    ///      windows begun and windows whose handler call returned. A gap at the next call is a
    ///      window that a revert rolled back; the campaign fails on any (RngTwinReport.integrity).
    function _reconcile() internal {
        if (!_campaign) return;
        uint256 begun = vm.envOr(runKey("TW_BEGUN"), uint256(0));
        uint256 kept = vm.envOr(runKey("TW_KEPT"), uint256(0));
        if (begun <= kept) return;
        string memory k = string.concat(_prefix, "TW_ROLLED_BACK");
        vm.setEnv(k, vm.toString(vm.envOr(k, uint256(0)) + begun - kept));
        k = string.concat(_prefix, "TW_ROLLED_NOTE");
        string memory prev = vm.envOr(k, string(""));
        if (bytes(prev).length < 600) {
            vm.setEnv(k, string.concat(prev, " | ", vm.envOr(runKey("TW_CRUMB"), string("?"))));
        }
        vm.setEnv(runKey("TW_KEPT"), vm.toString(begun));
    }

    function _commit() internal {
        if (!_campaign) return;
        vm.setEnv(runKey("TW_KEPT"), vm.toString(vm.envOr(runKey("TW_BEGUN"), uint256(0))));
    }

    function _crumb(uint256 id, string memory stage) internal {
        if (!_campaign) return;
        vm.setEnv(
            runKey("TW_CRUMB"),
            string.concat(
                "req=", vm.toString(id), " action=", vm.toString(_lastId), " at=", stage, " gasLeftM=",
                vm.toString(gasleft() / 1e6)
            )
        );
    }

    /// @dev A mining call of the campaign itself, outside every window: it sends the request a
    ///      later call's prefix settles. No word is delivered here.
    function _mine(address) internal override returns (bool ok) {
        if (_inWindow) return false;
        _flush();
        ok = super._mine(KEEPER);
        _take();
    }

    /// @dev Words are delivered inside windows only.
    function _fulfill(uint256) internal pure override returns (bool) {
        return false;
    }

    /// @dev The record a scripted door writes when it takes effect, by door id: an order's entries
    ///      or box (77), a Degenerette bet (86), a whale pass (29), an sDGNRS burn's redemption or
    ///      payout (42, 43), a coinflip deposit (0), a coinflip claim's FLIP mint (1), an affiliate
    ///      DGNRS claim (14). A door without an entry here never counts as taking effect.
    function _scriptedEffect(uint256 id, Vm.Log[] memory logs) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            address e = logs[i].emitter;
            bytes32 t = logs[i].topics[0];
            if (id == 77 && e == GAME_ADDR && (t == keccak256("EntriesBought(uint32,uint256,uint256)")
                || t == LOOTBOX_BUY_TOPIC)) return true;
            if (id == 86 && e == GAME_ADDR && t == keccak256("DegeneretteBetPlaced(uint32,uint32,uint64,uint256)")) {
                return true;
            }
            if (id == 29 && e == GAME_ADDR && t == WHALE_PASS_TOPIC) return true;
            if ((id == 42 || id == 43) && e == SDGNRS_ADDR && (t == keccak256("RedemptionSubmitted(uint32,uint256,uint32)")
                || t == keccak256("Burn(address,uint256,uint256,uint256,uint256)"))) return true;
            if (id == 0 && e == COINFLIP && t == keccak256("CoinflipDeposit(uint32,uint256)")) return true;
            if (id == 1 && e == COIN && t == TRANSFER_TOPIC
                && logs[i].topics.length > 1 && logs[i].topics[1] == bytes32(0)) return true;
            if (id == 14 && e == GAME_ADDR
                && t == keccak256("AffiliateDgnrsClaimed(uint32,uint24,address,uint256,uint256)")) return true;
        }
        return false;
    }

    /// @dev End of every action. Inside a window the action is a door or a probe: when it logged a
    ///      claim (a result the claim itself computes from a recorded word), the identity records
    ///      of that call join the world's claim record before the base checks read the log buffer.
    function _checkBystander(uint256 id) internal override {
        _followFlipExpiry();
        if (_inWindow) {
            Vm.Log[] memory logs = _take();
            if (_scripted) _doorTookEffect = _scriptedEffect(id, logs);
            bool claim;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].emitter == COINFLIP && logs[i].topics.length == 2 && logs[i].topics[0] == CLAIM_STATE_TOPIC
                    && _wSettled.length < 32) _wSettled.push(uint32(uint256(logs[i].topics[1])));
            }
            for (uint256 i; i < logs.length && !claim; ++i) claim = _claimKind(logs[i]);
            for (uint256 i; claim && i < logs.length; ++i) {
                (bool isId,,) = _idSpec(_topicOf(logs[i]));
                if (isId) _stash.push(abi.encode(logs[i]));
            }
        }
        super._checkBystander(id);
    }

    /// @dev Coinflip winnings stay claimable for 90 flip days: CoinflipCore._viewClaimableCoin starts
    ///      its walk at flipsClaimableDay - COIN_CLAIM_DAYS, so an older win leaves the preview the
    ///      base oracle (b) reads for the bystander, who never claims. The window clocks add days a
    ///      base campaign does not reach. The bystander's baseline follows that preview down only
    ///      at a check that finds the resolved-day cursor (flipsClaimableDay) moved and past day 90;
    ///      any other decrease still fails (b).
    function _followFlipExpiry() internal {
        uint24 flipDay = uint24(
            uint256(vm.load(COINFLIP, bytes32(PeripheralSlots.CF_FLIPS_CLAIMABLE_DAY)))
                >> (8 * PeripheralSlots.CF_FLIPS_CLAIMABLE_DAY_OFFSET)
        );
        if (flipDay == _flipDaySeen) return;
        _flipDaySeen = flipDay;
        if (flipDay <= 90) return;
        uint256 preview = holdings()[3];
        if (preview >= lastSeen[3]) return;
        lastSeen[3] = preview;
        if (preview < bystanderFlipFloor) bystanderFlipFloor = preview;
        ++bystanderFlipExpiries;
    }

    function _claimKind(Vm.Log memory l) internal pure returns (bool) {
        if (l.topics.length == 0) return false;
        bytes32 t = l.topics[0];
        if (l.emitter == WWXRP_) return t == DRAW_CLAIMED_TOPIC;
        return l.emitter == GAME_ADDR && (t == FOIL_MATCH_TOPIC || t == GOLDEN_FOIL_TOPIC);
    }

    /// @dev The closing probe of every world. Three results are computed inside a player's claim
    ///      and logged by no mining call: the WWXRP draw winner (WWXRP.claim, from the day's
    ///      recorded word), a foil ticket's match against a recorded board
    ///      (FoilCore._tryClaimFoilMatch) with its payout spin, and a pack's gold claim
    ///      (FoilCore._foilClaimGoldenTicket). All three are open to any caller and credit the
    ///      winner's account, so the probe makes the claims itself, by direct calls: whoever
    ///      claims, door or probe, each world ends with the same claims made, and the claim record
    ///      joins the compared identity records. The kept world's probe is undone.
    ///      A bingo claim is left out: GameBingo._claimBingo rolls nothing, it checks a row the
    ///      claimant names over traits whose generation records are compared already.
    function _probeClaims(World memory w, Rec memory r, uint24 drawDay, bool kept) internal {
        uint256 t0 = vm.unixTime();
        _flush();
        w.end = _endFacts(drawDay);
        uint256 snap;
        if (kept) snap = vm.snapshotState();
        // Found and not claimed: claim the located entry.
        if ((w.end >> 72) & 3 == 1) {
            bytes memory claim = abi.encodeWithSignature("claim(uint24,uint32)", drawDay, uint32(w.end >> 80));
            (bool s,) = WWXRP_.call(claim);
            s;
        }
        if (!w.packProbed) {
            if (game.rngLocked()) w.packLocked = true;
            else _probePacks();
        }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n = _stash.length;
        Vm.Log[] memory claims = new Vm.Log[](n + w.packLogs.length + logs.length);
        for (uint256 i; i < n; ++i) claims[i] = abi.decode(_stash[i], (VmSafe.Log));
        n = _addClaims(claims, n, w.packLogs);
        n = _addClaims(claims, n, logs);
        assembly ("memory-safe") {
            mstore(claims, n)
        }
        if (kept) vm.revertToStateAndDelete(snap);
        _push(r, claims, PROBE);
        w.probed = true;
        w.msProbe += uint64(_ms(t0));
    }

    /// @dev The pack claims of a world, made at the first boundary between two mining calls where
    ///      the daily lock is released and undone at once (a state snapshot): FoilCore's match
    ///      claim reverts under the daily lock, and both pack claims count their open days from
    ///      the logical day, so they are made before a later call can send the next daily request.
    ///      A world that never shows such a boundary makes them at its closing probe when the
    ///      lock is open then, and is marked when it is not.
    function _packProbe(World memory w) internal {
        if (w.packProbed || game.rngLocked()) return;
        w.packProbed = true;
        uint256 t0 = vm.unixTime();
        _flush();
        uint256 snap = vm.snapshotState();
        _probePacks();
        w.packLogs = vm.getRecordedLogs();
        vm.revertToStateAndDelete(snap);
        w.msProbe += uint64(_ms(t0));
    }

    /// @dev Append the identity records of `logs` that `claims` does not hold yet: a claim the
    ///      pack probe made (and undid) and a door made later is one claim when both gave the
    ///      same record, and two records when they did not.
    function _addClaims(Vm.Log[] memory claims, uint256 n, Vm.Log[] memory logs) internal pure returns (uint256) {
        for (uint256 i; i < logs.length; ++i) {
            (bool isId,,) = _idSpec(_topicOf(logs[i]));
            if (!isId) continue;
            bytes32 h = keccak256(abi.encode(logs[i].emitter, logs[i].topics, logs[i].data));
            bool dup;
            for (uint256 j; j < n && !dup; ++j) {
                dup = keccak256(abi.encode(claims[j].emitter, claims[j].topics, claims[j].data)) == h;
            }
            if (!dup) claims[n++] = logs[i];
        }
        return n;
    }

    /// @dev A world's state at its closing probe, packed: requested day (bits 0-23), daily lock
    ///      (24), last request id (32-63), the miner's next action (64-71) and, for the draw day the
    ///      window's word settles, the winning entry lookup: found (72), claimed (73), entry index
    ///      (80-111), winner id (112-143). The probe claims a found, unclaimed entry.
    ///      WWXRP.claim computes the result from rngWordForDay(day + 1), the word of this window,
    ///      and from the day's entry bank, which took its last entry before the request
    ///      (WWXRP._enterDraw files under the requested day). WWXRP._drawClaimOpen keeps the claim
    ///      open until the request for day + 3, and a world ends at its next request at the latest,
    ///      so the claim is open at the end of every world, whichever phase that request fell in.
    function _endFacts(uint24 drawDay) internal returns (uint256 f) {
        f = uint256(GameSlotKeys.dailyIdx(address(game))) | (game.rngLocked() ? uint256(1) << 24 : 0)
            | (uint256(uint32(vrf.lastRequestId())) << 32) | (uint256(_nextAction()) << 64);
        if (drawDay == 0) return f;
        (bool found, uint32 idx, uint32 winner) = ITwinWwxrp(WWXRP_).findWinningEntry(drawDay);
        if (found) f |= (uint256(1) << 72) | (uint256(idx) << 80) | (uint256(winner) << 112);
        if (ITwinWwxrp(WWXRP_).dayClaimed(drawDay)) f |= uint256(1) << 73;
    }

    function _newActs() internal pure returns (bytes memory a) {
        a = new bytes(ACTS_CAP);
        assembly ("memory-safe") {
            mstore(a, 0)
        }
    }

    /// @dev Append one byte to a world's action trail (dropped past the cap).
    function _act(World memory w, uint8 code) internal pure {
        bytes memory a = w.acts;
        uint256 n = a.length;
        if (n >= ACTS_CAP) return;
        assembly ("memory-safe") {
            mstore8(add(add(a, 32), n), code)
            mstore(a, add(n, 1))
        }
    }

    /// @dev For every actor: the gold claim of a pack at each level a live pack can sit at, and
    ///      each of its four tickets against the recent draw days. A claim with nothing to pay
    ///      reverts and changes nothing.
    function _probePacks() internal {
        if (game.gameOver() || game.livenessTriggered()) return;
        uint24 cur = game.currentLvl();
        uint24 today = GameSlotKeys.dailyIdx(address(game));
        for (uint256 i; i < actors.length; ++i) {
            uint32 wid = _wid(actors[i]);
            if (wid == 0) continue;
            for (uint24 lvl = cur == 0 ? 0 : cur - 1; lvl <= cur + 1; ++lvl) {
                (bool s,) = address(game).call(abi.encodeWithSignature("claimGoldenTicket(uint32,uint24)", wid, lvl));
                s;
            }
            for (uint256 back; back < PROBE_MATCH_DAYS && back < today; ++back) {
                for (uint256 ticket; ticket < 4; ++ticket) {
                    (bool s,) = address(game).call(
                        abi.encodeWithSignature("claimFoilMatch(uint32,uint256,uint256)", wid, uint256(today - back), ticket)
                    );
                    s;
                }
            }
        }
    }

    function _pending(uint256 id) internal view returns (bool) {
        if (id == 0 || id == _stuck) return false;
        (,, bool fulfilled) = vrf.pendingRequests(id);
        return !fulfilled;
    }

    /// @dev Settle the pending requests, up to CHAIN_CAP in one call. The first gets its window;
    ///      each later one of the chain is twinned by a seeded coin (two in three), so the twinned
    ///      requests are a uniform sample along the chain, and the others are delivered and drained
    ///      with no door. A request past the cap waits for the next call.
    function _settle() internal {
        if (_inWindow) return;
        uint256 id = vrf.lastRequestId();
        for (uint256 n; n < CHAIN_CAP && _pending(id); ++n) {
            // A later request of the chain waits for the next call when this call's gas could not
            // carry another window (the call would revert and roll its windows back).
            if (n != 0 && gasleft() < CHAIN_GAS_FLOOR) break;
            // Nothing a window allocates is read after it: its memory is handed back, so a chain
            // of windows reuses one region instead of growing the call's memory with each window.
            uint256 free;
            assembly ("memory-safe") {
                free := mload(0x40)
            }
            if (n == 0 || uint256(keccak256(abi.encode(SALT, id, _entropy, uint256(7)))) % TWIN_ODDS != 0) {
                _runWindow(id);
            } else {
                _plainDrain(id);
            }
            assembly ("memory-safe") {
                mstore(0x40, free)
            }
            if (_pending(id)) {
                _stuck = id;
                ++unfulfilled;
            }
            id = vrf.lastRequestId();
        }
    }

    function _plainDrain(uint256 id) internal {
        ++plainDrains;
        _flush();
        try vrf.fulfillRandomWords(id, _wordFor(id)) {
            ++ghost_vrf;
        } catch {}
        _take();
        for (uint256 m; m < MINE_CAP; ++m) {
            _flush();
            bool ok = super._mine(KEEPER);
            _take();
            if (!ok) break;
            ++ghost_mines;
        }
    }

    // =====================================================================================
    // The window
    // =====================================================================================

    function _runWindow(uint256 id) internal {
        uint256 gas0 = gasleft();
        _inWindow = true;
        uint256 lastId = _lastId;
        _flush();
        delete _trace;
        delete _wLand;
        delete _stash;
        delete _wSettled;
        delete _mintDelta;
        _wDonated = false;
        _wRecordTouched = false;
        _wMid = 0;
        if (_campaign) vm.setEnv(runKey("TW_BEGUN"), vm.toString(vm.envOr(runKey("TW_BEGUN"), uint256(0)) + 1));
        _crumb(id, "plan");
        Win memory x;
        x.id = id;
        x.tR = block.timestamp;
        x.openDay = GameSlotKeys.dailyIdx(address(game));
        x.p = _plan(id);
        x.p.terminal = game.livenessTriggered() || game.gameOver();
        // A daily request for day d is the one that settles the WWXRP draw of day d - 1.
        if (!x.p.terminal && game.rngLocked() && x.openDay > 1) x.p.drawDay = x.openDay - 1;
        uint256 w = _wordFor(id);
        // Two daily windows in three: a word under which the WWXRP draw it settles pays.
        if (!_scripted && !x.p.terminal && _r(x.p.seed, 77) % 3 != 0) w = _prizeWord(id, w);
        uint256 w2 = _altWord(id, w);

        uint256 snap = vm.snapshotState();
        _crumb(id, "A(W)");
        x.a1 = _worldA(id, w, x.p);
        vm.revertToState(snap);
        _crumb(id, "A(W')");
        x.a2 = _worldA(id, w2, x.p);
        vm.revertToState(snap);
        _crumb(id, "B(W')");
        x.b2 = _worldB(id, w2, x.p, false);
        vm.revertToStateAndDelete(snap);
        _crumb(id, "B(W)");
        x.b1 = _worldB(id, w, x.p, true);
        _crumb(id, "compare");
        if (x.b1.fulfilled) ++ghost_vrf;
        ghost_mines += x.b1.mines;

        ++windows;
        if (x.p.terminal) ++terminalWindows;
        bool capped = x.a1.capped || x.a2.capped || x.b1.capped || x.b2.capped;
        if (capped) ++cappedWindows;
        if (_scripted) {
            _scripted = false;
            _scriptDelay = 0;
            delete _script1;
            delete _script2;
        }
        // A phase cut off by the call cap holds a partial drain, which is not comparable.
        uint256 tc = vm.unixTime();
        if (!capped && x.a1.fulfilled && x.a2.fulfilled && x.b1.fulfilled && x.b2.fulfilled) _compare(x);
        if (_campaign) _profile(x, _ms(tc));
        _crumb(id, "done");
        _lastId = lastId;
        _inWindow = false;
        if (_campaign) {
            string memory gk = string.concat(_prefix, "TW_GAS_MAX_WINDOW");
            uint256 used = (gas0 - gasleft()) / 1e6;
            if (used > vm.envOr(gk, uint256(0))) vm.setEnv(gk, vm.toString(used));
        }
    }

    /// @dev Wall time of the window's parts, in milliseconds, summed over the campaign in the
    ///      environment (never in storage, which the fuzzer's dictionary reads): worlds A, worlds
    ///      B without their doors and probes, the doors, the probes of all four worlds, the compare.
    function _profile(Win memory x, uint256 msCompare) internal {
        uint256 probes = uint256(x.a1.msProbe) + x.a2.msProbe + x.b1.msProbe + x.b2.msProbe;
        uint256 doors = uint256(x.b1.msDoor) + x.b2.msDoor;
        uint256 msA = _less(uint256(x.a1.msAll) + x.a2.msAll, uint256(x.a1.msProbe) + x.a2.msProbe);
        uint256 msB = _less(uint256(x.b1.msAll) + x.b2.msAll, uint256(x.b1.msProbe) + x.b2.msProbe + doors);
        RngTwinReport._add(_prefix, "TW_MS_A", msA);
        RngTwinReport._add(_prefix, "TW_MS_B", msB);
        RngTwinReport._add(_prefix, "TW_MS_DOORS", doors);
        RngTwinReport._add(_prefix, "TW_MS_PROBES", probes);
        RngTwinReport._add(_prefix, "TW_MS_COMPARE", msCompare);
    }

    /// @dev The window's schedule, from the request, the clock and the fuzzer's calldata so far.
    function _plan(uint256 id) internal view returns (Plan memory p) {
        uint256 s = uint256(keccak256(abi.encode(SALT, id, block.timestamp, _entropy, keccak256(msg.data), windows)));
        p.seed = s;
        p.tF = block.timestamp;
        p.tP[0] = block.timestamp;
        p.phases = 1;
        if (_scripted) {
            p.tF += _scriptDelay;
            p.tP[0] = p.tF;
            return p;
        }
        p.nD1 = uint8(_r(s, 1) % 4 == 0 ? 0 : 1 + _r(s, 2) % 6);
        p.nD2 = uint8(_r(s, 3) % 4 == 0 ? 0 : 1 + _r(s, 4) % 6);
        p.late = _r(s, 5) % 2 == 0;
        p.tF += _gap(_r(s, 6));
        p.tP[0] = p.tF + _gap(_r(s, 7));
        p.phases = uint8(1 + _r(s, 8) % 3);
        for (uint256 i = 1; i < p.phases; ++i) p.tP[i] = p.tP[i - 1] + _tailGap(_r(s, 8 + i), p.tP[i - 1]);
    }

    function _r(uint256 seed, uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, i)));
    }

    /// @dev A clock move before the fulfilment or before the first consuming mining call: none in
    ///      six of ten windows, minutes to hours in two, up to two and a half days in two.
    function _gap(uint256 r) internal pure returns (uint256) {
        uint256 c = r % 10;
        if (c < 6) return 0;
        if (c < 8) return 1 minutes + (r >> 8) % 6 hours;
        return 6 hours + (r >> 8) % 60 hours;
    }

    /// @dev The move to a later mining phase: inside the day, just past the next reset, or a day on.
    function _tailGap(uint256 r, uint256 from) internal pure returns (uint256) {
        uint256 c = r % 3;
        if (c == 0) return 20 minutes + (r >> 8) % 3 hours;
        if (c == 1) return _nextReset(from) - from + 1 minutes + (r >> 8) % 6 hours;
        return 1 days + (r >> 8) % 1 days;
    }

    /// @dev The first daily reset (22:57 UTC) strictly after `ts`.
    function _nextReset(uint256 ts) internal pure returns (uint256) {
        return ts - ((ts - 82_620) % 1 days) + 1 days;
    }

    function _wordFor(uint256 id) internal view returns (uint256) {
        return uint256(keccak256(abi.encode(SALT, id, _entropy, uint256(0)))) | (uint256(1) << 255);
    }

    /// @dev The second word: other bits throughout and the opposite coin bit (bit 0) of `w`.
    function _altWord(uint256 id, uint256 w) internal view returns (uint256) {
        uint256 v = uint256(keccak256(abi.encode(SALT, id, _entropy, uint256(1)))) | (uint256(1) << 255);
        return (v & ~uint256(1)) | ((w & 1) ^ 1);
    }

    /// @dev For a daily request whose word settles a WWXRP draw day with entries: a word whose
    ///      gate hits (WWXRP._outcome: BIG one in 365, else SMALL one in 30) and whose bucket
    ///      holds an entry, so the draw has a winner to compare. `natural` when there is none.
    function _prizeWord(uint256 id, uint256 natural) internal view returns (uint256) {
        uint24 today = GameSlotKeys.dailyIdx(address(game));
        if (!game.rngLocked() || today < 2) return natural;
        uint256 filled;
        for (uint8 b; b < 10; ++b) {
            (,, uint32 count) = ITwinWwxrp(WWXRP_).bucketInfo(today - 1, b);
            if (count != 0) filled |= uint256(1) << b;
        }
        if (filled == 0) return natural;
        for (uint256 k; k < 600; ++k) {
            uint256 w = uint256(keccak256(abi.encode(SALT, id, _entropy, 1000 + k))) | (uint256(1) << 255);
            if (
                uint256(keccak256(abi.encode(RngTags.WWXRP_BIG, w))) % 365 != 0
                    && uint256(keccak256(abi.encode(RngTags.WWXRP_SMALL, w))) % 30 != 0
            ) continue;
            if (filled & (uint256(1) << (uint256(keccak256(abi.encode(RngTags.WWXRP_BUCKET, w))) % 10)) != 0) return w;
        }
        return natural;
    }

    function _newRec() internal pure returns (Rec memory r) {
        r.parts = new Vm.Log[][](2 + 3 * MINE_CAP);
        r.phaseOf = new uint8[](r.parts.length);
    }

    function _push(Rec memory r, Vm.Log[] memory logs, uint8 phase) internal pure {
        r.parts[r.k] = logs;
        r.phaseOf[r.k++] = phase;
    }

    /// @dev World A: the plan's clock, the word, mining by the keeper, no door.
    function _worldA(uint256 id, uint256 word, Plan memory p) internal returns (World memory w) {
        uint256 t0 = vm.unixTime();
        Rec memory r = _newRec();
        w.acts = _newActs();
        vm.getRecordedLogs();
        vm.warp(p.tF);
        _noteDeadline(w, 1);
        try vrf.fulfillRandomWords(id, word) {
            w.fulfilled = true;
        } catch {}
        _push(r, vm.getRecordedLogs(), 0);
        for (uint8 ph = 1; ph <= p.phases && !w.requested; ++ph) {
            vm.warp(p.tP[ph - 1]);
            _noteDeadline(w, ph);
            w.last = ph;
            _minePhase(w, r, p, id, ph, false);
        }
        if (w.requested) w.reqState = _phaseState();
        _probeClaims(w, r, p.drawDay, false);
        w.rec = r;
        w.msAll = uint64(_ms(t0));
    }

    /// @dev What the running level's purchase deadline says after a clock move, before any door or
    ///      mining call at the new time, read by the ending witness from raw storage: the first
    ///      mining phase that meets the level timed out, and the first that meets the deadline passed
    ///      with the target met. The move to the fulfilment counts for the first phase.
    function _noteDeadline(World memory w, uint8 ph) internal view {
        if (EndingWitness.purchaseTimeoutDue(address(game))) {
            if (w.timedOut == 0) w.timedOut = ph;
        } else if (w.deadlineMet == 0 && EndingWitness.purchaseDeadlinePassed(address(game))) {
            w.deadlineMet = ph;
        }
    }

    /// @dev The first mining phase that finds a level timed out without doors and paid with them,
    ///      under either word; zero when the window holds none.
    function _deadlinePhase(Win memory x) internal pure returns (uint8 ph) {
        if (x.p.terminal) return 0;
        if (x.a1.timedOut != 0 && x.a1.timedOut == x.b1.deadlineMet) ph = x.a1.timedOut;
        if (x.a2.timedOut != 0 && x.a2.timedOut == x.b2.deadlineMet && (ph == 0 || x.a2.timedOut < ph)) {
            ph = x.a2.timedOut;
        }
    }

    function _nextAction() internal returns (uint8 a) {
        vm.prank(KEEPER);
        a = ITwinGame(address(game)).minerAction();
    }

    function _phaseDone(uint8 a) internal pure returns (bool) {
        return a == ACT_IDLE || a == ACT_WAIT || a == ACT_REQUEST_MIDDAY;
    }

    /// @dev Gas of mining call `m` of phase `ph`: 1M, 2M, 4M, 8M or 16M plus up to 1M, seeded by
    ///      the plan, so the four worlds follow one schedule and a session spans several calls.
    function _gasFor(Plan memory p, uint8 ph, uint256 m) internal pure returns (uint256) {
        // A phase that is still working after 48 calls (a long maintenance catch-up, one small step
        // per call) continues at the per-transaction cap, as a keeper facing a backlog would.
        if (m >= FULL_GAS_FROM) return GAS_FULL;
        uint256 r = _r(p.seed, 5000 + uint256(ph) * 1000 + m);
        return (uint256(1_000_000) << (r % 5)) + (r >> 8) % 1_000_000;
    }

    /// @dev Milliseconds since `t0` on the host clock, never negative (the clock can be set back).
    function _ms(uint256 t0) internal view returns (uint256) {
        uint256 t = vm.unixTime();
        return t > t0 ? t - t0 : 0;
    }

    function _less(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    /// @dev True when a failed mining call says there is nothing to do at any gas.
    function _settledRevert(bytes memory ret) internal pure returns (bool) {
        if (ret.length < 4) return false;
        bytes4 sel = bytes4(ret);
        return sel == NO_WORK || sel == RNG_NOT_READY;
    }

    /// @dev One mining step: the seeded gas; refused for gas, the per-transaction cap; refused
    ///      again, all gas.
    function _step(Plan memory p, uint8 ph, uint256 m) internal returns (bool ok) {
        bytes memory ret;
        (ok, ret) = _mineWith(KEEPER, _gasFor(p, ph, m));
        if (ok || _settledRevert(ret)) return ok;
        ++gasRetries;
        (ok, ret) = _mineWith(KEEPER, GAS_FULL);
        if (ok || _settledRevert(ret)) return ok;
        ++gasOverCap;
        (ok,) = _mineWith(KEEPER, type(uint256).max);
    }

    /// @dev What the next request was and found (zero when the world sent none): the fields of
    ///      the Game's header word that AdvanceModule.prepareRequestBoundary reads for the level quest and the
    ///      forced daily slot (logical day, level, jackpot phase, jackpot counter, last purchase
    ///      day, decimator window and opening-day bits, jackpot flags) and whether the daily lock
    ///      is held (a daily request; a mid-day request, which a door can send through
    ///      sDGNRS.gameAdvance, leaves it open).
    function _phaseState() internal view returns (bytes32) {
        uint256 header = uint256(vm.load(address(game), bytes32(GameSlots.DAILY_IDX)));
        return keccak256(abi.encode(header & REQUEST_STATE_MASK, game.rngLocked()));
    }

    /// @dev World B: the same clock, word and gas schedule with the plan's doors. A door never
    ///      runs once the next request is out: that request's own window covers what follows it.
    function _worldB(uint256 id, uint256 word, Plan memory p, bool kept) internal returns (World memory w) {
        uint256 t0 = vm.unixTime();
        p.msDoor = 0;
        Rec memory r = _newRec();
        w.acts = _newActs();
        vm.getRecordedLogs();
        uint256 half = _scripted ? _script1.length : p.nD1 / 2;
        w.requested = _doors(p, 10, 0, half, id, 1);
        vm.warp(p.tF);
        _noteDeadline(w, 1);
        if (!w.requested) w.requested = _doors(p, 11, half, _scripted ? 0 : p.nD1 - half, id, 1);
        _flush();
        try vrf.fulfillRandomWords(id, word) {
            w.fulfilled = true;
        } catch {}
        _push(r, _take(), 0);
        half = _scripted ? _script2.length : p.nD2 / 2;
        if (!w.requested) w.requested = _doors(p, 20, 0, half, id, 2);
        for (uint8 ph = 1; ph <= p.phases && !w.requested; ++ph) {
            vm.warp(p.tP[ph - 1]);
            _noteDeadline(w, ph);
            w.last = ph;
            if (ph == 1) {
                if (!_scripted) w.requested = _doors(p, 21, half, p.nD2 - half, id, 2);
            } else if (p.late) {
                uint256 landed = _wLand[3];
                w.requested = _doors(p, 30 + ph, 0, 2 + _r(p.seed, 40 + ph) % 3, id, 3);
                if (_wLand[3] != landed) r.afterLate = AFTER_LATE;
            }
            _minePhase(w, r, p, id, ph, true);
        }
        if (w.requested) w.reqState = _phaseState();
        w.donated = _wDonated;
        w.recordTouched = _wRecordTouched;
        w.settled = _wSettled;
        w.doors = _trace;
        _probeClaims(w, r, p.drawDay, kept);
        w.mintDelta = new uint256[](MINT_IDS);
        for (uint256 i = 1; i < MINT_IDS; ++i) w.mintDelta[i] = _mintDelta[i];
        w.rec = r;
        w.msDoor = uint64(p.msDoor);
        w.msAll = uint64(_ms(t0));
    }

    /// @dev One mining phase at the current timestamp: gas-bounded calls until the miner has
    ///      nothing to do, waits for a word, or would send a mid-day request. A mid-day request
    ///      follows from box orders, which only the door world holds, so it is left to the
    ///      campaign's next mining call and gets its own window; a daily request is due by the
    ///      clock in every world and is sent here. With `doors`, the plan's late doors run between calls.
    function _minePhase(World memory w, Rec memory r, Plan memory p, uint256 id, uint8 ph, bool doors) internal {
        _act(w, ACT_PHASE + ph);
        for (uint256 m; m < MINE_CAP; ++m) {
            uint8 a = _nextAction();
            _act(w, a);
            if (_phaseDone(a)) break;
            _packProbe(w);
            _flush();
            bool ok = _step(p, ph, m);
            _push(r, _take(), ph | r.afterLate);
            if (!ok) {
                _act(w, ACT_FAILED);
                break;
            }
            ++w.mines;
            if (vrf.lastRequestId() != id && !w.requested) {
                w.requested = true;
                _act(w, ACT_REQ);
            }
            if (m + 1 == MINE_CAP) w.capped = true;
            if (doors && p.late && !w.requested) _between(w, r, p, id, ph, m);
        }
    }

    /// @dev Doors between two mining calls of a phase: none in half the gaps, else one or two. The
    ///      miner's next action says where the session stands: from ticket generation to the read
    ///      certificate (Storage.MinerAction 4 to 13) the word is published and its consumers are not
    ///      done.
    ///      The world's later records carry the late flag only once such a door has landed.
    function _between(World memory w, Rec memory r, Plan memory p, uint256 id, uint8 ph, uint256 m) internal {
        uint256 n = _r(p.seed, 9000 + uint256(ph) * 1000 + m) % 6;
        n = n < 3 ? 0 : (n < 5 ? 1 : 2);
        if (n == 0) return;
        uint8 a = _nextAction();
        uint256 before = _wLand[3];
        w.requested = _doors(p, 1000 * uint256(ph) + m, 0, n, id, 3);
        uint256 landed = _wLand[3] - before;
        if (landed == 0) return;
        r.afterLate = AFTER_LATE;
        if (a >= ACT_TICKETS && a <= ACT_CERTIFY) {
            _wMid += landed;
            midLandedAt[a] += landed;
        }
    }

    /// @dev Run `n` door calls of one slot of the plan: the handler's own door functions, called
    ///      like the fuzzer calls them, with arguments drawn from the plan's seed. Returns whether
    ///      a door sent a VRF request.
    function _doors(Plan memory p, uint256 slot, uint256 first, uint256 n, uint256 id, uint256 phase)
        internal
        returns (bool requested)
    {
        if (n == 0) return false;
        uint256 t0 = vm.unixTime();
        uint256[] memory before = _mintRecords();
        uint256 funding = _sdgnrsFunding();
        bytes32 pools = _recordPools();
        requested = _doorBatchWatched(p, slot, first, n, id, phase);
        _noteMintDelta(before);
        if (_recordPools() != pools) _wRecordTouched = true;
        // GameOverModule._handleGameOverDrain releases all AFKing funding held for sDGNRS from
        // claimablePool into the final prizes. depositAfkingFunding takes any payer and any
        // allocated wallet, so a deposit to wallet 2 in the terminal window is a donation to
        // the terminal budget, like ETH sent to the Game.
        if (p.terminal && _sdgnrsFunding() > funding) _wDonated = true;
        p.msDoor += _ms(t0);
    }

    /// @dev A door batch that moves the Vault's FLIP mint allowance marks the Vault (wallet 1) like
    ///      a wallet whose coinflip a door settled; see _isLive.
    function _doorBatchWatched(Plan memory p, uint256 slot, uint256 first, uint256 n, uint256 id, uint256 phase)
        internal
        returns (bool requested)
    {
        uint256 allowance = ITwinFlip(COIN).vaultMintAllowance();
        requested = _doorBatch(p, slot, first, n, id, phase);
        if (ITwinFlip(COIN).vaultMintAllowance() != allowance && _wSettled.length < 32) _wSettled.push(1);
    }

    /// @dev The two pools a record bounty is a share of: the coinflip record pool and the sDGNRS
    ///      Reward pool. A door moves them only by winning a bounty or a Reward-pool award itself.
    function _recordPools() internal view returns (bytes32) {
        return keccak256(abi.encode(
            ITwinCoinflip(COINFLIP).recordPool(), ITwinSdgnrs(SDGNRS_ADDR).poolBalance(REWARD_POOL)
        ));
    }

    /// @dev AFKing funding held for sDGNRS: the high half of its packed balance.
    function _sdgnrsFunding() internal view returns (uint256) {
        return uint256(vm.load(address(game), GameSlotKeys.balances(2))) >> 128;
    }

    function _mintRecords() internal view returns (uint256[] memory rec) {
        rec = new uint256[](MINT_IDS);
        for (uint256 i = 1; i < MINT_IDS; ++i) {
            rec[i] = uint256(vm.load(address(game), GameSlotKeys.mintPacked(uint32(i))));
        }
    }

    function _noteMintDelta(uint256[] memory before) internal {
        for (uint256 i = 1; i < MINT_IDS; ++i) {
            uint256 d = before[i] ^ uint256(vm.load(address(game), GameSlotKeys.mintPacked(uint32(i))));
            if (d != 0) _mintDelta[i] |= d;
        }
    }

    function _doorBatch(Plan memory p, uint256 slot, uint256 first, uint256 n, uint256 id, uint256 phase)
        internal
        returns (bool requested)
    {
        for (uint256 i = first; i < first + n; ++i) {
            bytes memory data;
            if (_scripted) {
                data = phase == 1 ? _script1[i] : _script2[i];
            } else {
                uint256 r = uint256(keccak256(abi.encode(p.seed, slot, i)));
                bytes4 pick = _doorList[r % _doorList.length];
                // Between two mining calls (slots from 1000 up) every second door is one that creates
                // a word consumer, so the published and unfinished session meets late orders, wagers
                // and entries in a campaign of CI size.
                if (slot >= 1000 && (r >> 128) & 1 == 0) pick = _consumerDoors[(r >> 136) % _consumerDoors.length];
                data = _doorData(pick, _doorTypes[pick], r);
            }
            uint256 aid = _doorId[bytes4(data)];
            uint256 ok0 = oks[aid];
            _doorTookEffect = false;
            (bool s,) = address(this).call(data);
            s;
            bool landed = oks[aid] != ok0;
            if (landed) {
                ++_wLand[phase];
                if (phase == 1) ++landedD1[aid];
                else if (phase == 2) ++landedD2[aid];
                else ++landedLate[aid];
                if (_scripted && phase == 1) {
                    if (_doorTookEffect) ++scriptedD1[aid];
                    else ++scriptedNoopD1[aid];
                } else if (_scripted && phase == 2) {
                    if (_doorTookEffect) ++scriptedD2[aid];
                    else ++scriptedNoopD2[aid];
                }
            }
            if (_trace.length < 160) _trace.push(uint32(phase * 10_000 + aid * 2 + (landed ? 1 : 0)));
            if (vrf.lastRequestId() != id) {
                ++doorRequests;
                return true;
            }
        }
    }

    // =====================================================================================
    // Door table and argument encoding
    // =====================================================================================

    function _setDoor(string memory sig, string memory types, uint256 id, uint256 weight) internal {
        bytes4 sel = bytes4(keccak256(bytes(sig)));
        _doorTypes[sel] = bytes(types);
        _doorId[sel] = id;
        for (uint256 i; i < weight; ++i) _doorList.push(sel);
    }

    /// @dev Calldata for one door: each argument from the seed, with a random bit length so small
    ///      and large values both occur. Type codes: u uint256, h bytes32, b bool, 1 uint8,
    ///      2 uint16, 3 uint24, 4 uint32, 5 uint40, 6 uint64, 7 uint128, U uint256[], T uint24[],
    ///      E uint8[], F uint32[8].
    function _doorData(bytes4 sel, bytes memory t, uint256 seed) internal pure returns (bytes memory) {
        uint256 headWords;
        for (uint256 i; i < t.length; ++i) headWords += t[i] == "F" ? 8 : 1;
        bytes memory head = new bytes(headWords * 32);
        bytes memory tail;
        uint256 h;
        for (uint256 i; i < t.length; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i, "arg")));
            bytes1 c = t[i];
            if (c == "F") {
                for (uint256 j; j < 8; ++j) _put(head, h++, _shape(uint256(keccak256(abi.encode(r, j))), 32));
            } else if (c == "U" || c == "T" || c == "E") {
                _put(head, h++, headWords * 32 + tail.length);
                uint256 n = r % 4;
                uint256 bits = c == "U" ? 256 : (c == "T" ? 24 : 8);
                tail = bytes.concat(tail, bytes32(n));
                for (uint256 j; j < n; ++j) {
                    tail = bytes.concat(tail, bytes32(_shape(uint256(keccak256(abi.encode(r, j))), bits)));
                }
            } else {
                _put(head, h++, _shape(r, _bits(c)));
            }
        }
        return bytes.concat(sel, head, tail);
    }

    function _bits(bytes1 c) internal pure returns (uint256) {
        if (c == "u") return 256;
        if (c == "h") return 0;
        if (c == "b") return 1;
        if (c == "1") return 8;
        if (c == "2") return 16;
        if (c == "3") return 24;
        if (c == "4") return 32;
        if (c == "5") return 40;
        if (c == "6") return 64;
        return 128;
    }

    function _shape(uint256 r, uint256 bits) internal pure returns (uint256 v) {
        if (bits == 0) return r;
        v = (r >> 8) >> (r & 0xff);
        if (bits < 256) v &= (uint256(1) << bits) - 1;
    }

    function _put(bytes memory buf, uint256 word, uint256 value) internal pure {
        assembly ("memory-safe") {
            mstore(add(add(buf, 32), mul(word, 32)), value)
        }
    }

    // =====================================================================================
    // Comparison
    // =====================================================================================

    function _compare(Win memory x) internal {
        Cmp memory c;
        c.cut = x.a1.last;
        if (x.a2.last < c.cut) c.cut = x.a2.last;
        if (x.b1.last < c.cut) c.cut = x.b1.last;
        if (x.b2.last < c.cut) c.cut = x.b2.last;
        if (x.a1.last != c.cut || x.a2.last != c.cut || x.b1.last != c.cut || x.b2.last != c.cut) {
            ++truncatedWindows;
            _notePhases(x);
        }
        uint8 deadline = _deadlinePhase(x);
        if (deadline != 0) {
            ++deadlineWindows;
            if (deadline <= c.cut) c.cut = deadline - 1;
        }
        x.donated = x.b1.donated || x.b2.donated;
        // A request that found another level or phase, or came in another phase of the plan, rolls
        // its quests under other forced slots (AdvanceModule.prepareRequestBoundary); see _isLive.
        x.questLive = x.a1.reqState != x.b1.reqState || x.a2.reqState != x.b2.reqState
            || x.a1.last != x.b1.last || x.a2.last != x.b2.last;
        if (x.questLive) ++reqLiveWindows;
        // A world whose daily lock was never seen released between two mining calls, and that had
        // sent the next daily request by its closing probe, made no pack claim (_packProbe).
        x.packProbeOff = x.a1.packLocked || x.a2.packLocked || x.b1.packLocked || x.b2.packLocked;
        if (x.packProbeOff) ++packProbeOffWindows;
        {
            Ctx memory ctx;
            ctx.capId = new uint256[](CAPPED_CAP);
            ctx.capOpen = new uint256[](CAPPED_CAP);
            ctx.recordTouched = x.b1.recordTouched || x.b2.recordTouched;
            {
                bytes32 h = _protoBuy(x.a1.rec, c.cut);
                ctx.protoBuy = h != _protoBuy(x.a2.rec, c.cut) || h != _protoBuy(x.b1.rec, c.cut)
                    || h != _protoBuy(x.b2.rec, c.cut);
                if (ctx.protoBuy) ++protoBuyWindows;
            }
            _boxLimits(x, c.cut);
            ctx.limited = x.limited;
            ctx.limitSplit = x.limitSplit;
            ctx.terminal = x.p.terminal;
            ctx.mintDelta = x.b1.mintDelta;
            for (uint256 i = 1; i < MINT_IDS; ++i) ctx.mintDelta[i] |= x.b2.mintDelta[i];
            _ingest(x.a1, ctx);
            _ingest(x.a2, ctx);
            _ingest(x.b1, ctx);
            _ingest(x.b2, ctx);
        }
        // The same test read from the records: the worlds of a pair hold other quest rolls, or the
        // same rolls another number of times (a refused request attempt, see _idExcluded).
        if (!x.questLive && (_questDays(x.a1, c.cut) != _questDays(x.b1, c.cut)
                || _questDays(x.a2, c.cut) != _questDays(x.b2, c.cut))) {
            x.questLive = true;
            ++reqLiveWindows;
            ++questDayWindows;
            if (questDayWindows == 1) {
                _note(string.concat("TWINW LIVE quest days differ, req=", vm.toString(x.id), _reqInfo(x)));
                _noteEvents("live-quest-A(W)", x.a1.evs, x.a1.raw, K_QUEST_SLOT, 4);
                _noteEvents("live-quest-A(W')", x.a2.evs, x.a2.raw, K_QUEST_SLOT, 4);
                _noteEvents("live-quest-B(W)", x.b1.evs, x.b1.raw, K_QUEST_SLOT, 4);
                _noteEvents("live-quest-B(W')", x.b2.evs, x.b2.raw, K_QUEST_SLOT, 4);
            }
        }
        _metaAll(x.a1);
        _metaAll(x.a2);
        _metaAll(x.b1);
        _metaAll(x.b2);
        // The claim record is compared only when every world ran its closing probe and no purchase
        // deadline parted them: the probe claims at the end of a world.
        bool probed = deadline == 0 && x.a1.probed && x.a2.probed && x.b1.probed && x.b2.probed;
        if (probed) ++probedWindows;
        if (!x.questLive && _requestSplit(x)) ++reqLiveWindows;
        c.a1 = _cut(x.a1.evs, x.a1.raw, c.cut, x.donated, x.questLive || _requestSplit(x));
        c.a2 = _cut(x.a2.evs, x.a2.raw, c.cut, x.donated, x.questLive || _requestSplit(x));
        c.b1 = _cut(x.b1.evs, x.b1.raw, c.cut, x.donated, x.questLive || _requestSplit(x));
        c.b2 = _cut(x.b2.evs, x.b2.raw, c.cut, x.donated, x.questLive || _requestSplit(x));
        _identity(x, c.cut, probed);

        (c.dA1, c.dA2) = _diff(c.a1, c.a2);
        (c.dB1, c.dB2) = _diff(c.b1, c.b2);
        _markWd(c.dA1);
        _markWd(c.dA2);
        _markWd(c.dB1);
        _markWd(c.dB2);
        _netDiff(x, c);
        (c.m1, c.x1) = _diff(c.a1, c.b1);
        _soft(x, c);
        _liveSplit(x, c);
        if (c.loanDiff) ++loanDiffWindows;
        _noteLive(x, c);

        ++compared;
        _coverage(x, c);
        uint256 nLost = c.l1.length + c.l2.length;
        uint256 nGained = c.g1.length + c.g2.length;
        if (x.donated) ++donationWindows;
        if (x.p.late) ++lateWindows;
        if (nLost == 0 && nGained == 0) return;

        uint256 nStrict = _countGained(c.g1) + _countGained(c.g2);
        if (nLost != 0 || nStrict != 0) ++diffWindows;
        if (nLost != 0) {
            ++lostWindows;
            lostEvents += nLost;
            _count(c.l1, lostOf);
            _count(c.l2, lostOf);
        }
        if (nStrict != 0) {
            ++gainedWindows;
            gainedEvents += nStrict;
        }
        if (nGained != nStrict) {
            ++lateGainedWindows;
            lateGainedEvents += nGained - nStrict;
        }
        _noteWindow(x, c, nStrict != 0);
        if (_campaign && (nLost != 0 || nStrict != 0) && diffWindows == 1) {
            vm.setEnv(runKey(nLost != 0 ? "TW_VLOST" : "TW_VGAIN"), _joinNotes(false));
        }
    }

    /// @dev Informational: events of world A, of a kind that is word-dependent somewhere in the
    ///      campaign, that doors changed while they are the same under both words in this window
    ///      (so they are in neither dA nor dB); and the events B(W) adds to A(W).
    function _soft(Win memory x, Cmp memory c) internal {
        Ev[] memory x1 = c.x1;
        extraEvents += x1.length;
        Ev[] memory m1 = _onlyWd(c.m1);
        (Ev[] memory softOnly,) = _diff(m1, c.l1);
        if (softOnly.length == 0) return;
        softEvents += softOnly.length;
        _count(softOnly, softOf);
        // A soft event with no B event of the same kind and topics changed an indexed field or
        // vanished; one with such a twin differs in data only.
        for (uint256 i; i < softOnly.length; ++i) {
            bool twin;
            for (uint256 j; j < x1.length && !twin; ++j) twin = x1[j].tkey == softOnly[i].tkey;
            if (!twin) {
                ++softTopicEvents;
                ++softTopicOf[softOnly[i].kind];
            }
        }
        string memory sk = string.concat(_prefix, "TW_S_SOFT_", _kindId(softOnly[0].kind));
        uint256 sampled = vm.envOr(sk, uint256(0));
        if (sampled >= 2 || _softNoted) return;
        vm.setEnv(sk, vm.toString(sampled + 1));
        _softNoted = true;
        _note(string.concat(
            "TWINW SOFT req=", vm.toString(x.id), " donated=", x.donated ? "1" : "0", " doors=", _traceString()
        ));
        bytes32[] memory kinds = _distinctKinds(softOnly);
        for (uint256 i; i < kinds.length && i < 4; ++i) {
            _noteEvents("soft-A", softOnly, x.a1.raw, kinds[i], 2);
            _noteEvents("soft-B", x1, x.b1.raw, kinds[i], 2);
        }
    }

    function _hasFoilRun(Ev[] memory evs, Vm.Log[] memory raw) internal view returns (bool) {
        for (uint256 i; i < evs.length; ++i) {
            Vm.Log memory l = raw[evs[i].src];
            if (l.emitter == GAME_ADDR && kindTopic[evs[i].kind] == TRAITS_GENERATED_TOPIC
                && _word(l.data, 0) >> 248 == 0x23) {
                return true;
            }
        }
        return false;
    }

    /// @dev Coverage of one compared window, per draw family and per event kind.
    function _coverage(Win memory x, Cmp memory c) internal {
        uint256 fam = _familyMask(c.a1) | _familyMask(c.b1);
        uint256 famWdMask = _familyMask(c.dA1);
        bool d1 = _wLand[1] != 0;
        bool d2 = _wLand[2] != 0;
        bool d3 = _wLand[3] != 0;
        if (d1) ++winsD1;
        if (d2) ++winsD2;
        if (d3) ++winsLate;
        if (!d1 && !d2 && !d3) ++winsNoDoor;
        if (_wMid != 0) ++midWindows;
        for (uint256 f = 1; f < 25; ++f) {
            uint256 bit = uint256(1) << f;
            if (fam & bit == 0) continue;
            ++famWindows[f];
            if (famWdMask & bit != 0) ++famWd[f];
            if (d1) ++famD1[f];
            if (d2) ++famD2[f];
            if (d3) ++famLate[f];
        }
        eventsCompared += c.a1.length;
        wdPairEvents += c.dA1.length + c.dA2.length;
        for (uint256 i; i < c.a1.length; ++i) {
            bytes32 kind = c.a1[i].kind;
            ++kindEvents[kind];
            if (_isWd(kind)) ++wdEventsCompared;
            uint256 f = _familyOf(kindTopic[kind]);
            if (f != 0) ++famEvents[f];
        }
        // Foil pack lines (family 12) are generated under TraitsGenerated with the FOIL stream tag
        // in the top byte of baseKey (FoilCore), a kind ticket generation shares.
        if (_hasFoilRun(c.a1, x.a1.raw)) {
            ++famWindows[12];
            if (_hasFoilRun(c.dA1, x.a1.raw)) ++famWd[12];
            if (d1) ++famD1[12];
            if (d2) ++famD2[12];
            if (d3) ++famLate[12];
        }
        bytes32[] memory kinds = _distinctKinds(c.a1);
        for (uint256 i; i < kinds.length; ++i) ++kindWindows[kinds[i]];
        kinds = _distinctKinds(c.dA1);
        for (uint256 i; i < kinds.length; ++i) ++kindWdWindows[kinds[i]];
    }

    function _metaAll(World memory w) internal {
        for (uint256 i; i < w.evs.length; ++i) {
            bytes32 kind = w.evs[i].kind;
            if (_seen[kind]) continue;
            _seen[kind] = true;
            seenKinds.push(kind);
            kindEmitter[kind] = w.raw[i].emitter;
            kindTopic[kind] = _topicOf(w.raw[i]);
        }
    }

    /// @dev True when only one word's worlds sent the next request inside the window. A mining
    ///      call that still has work runs on into the request, so the word decides whether it goes
    ///      out before the window ends. The request step's own records (the redemption batch
    ///      close and reserve release of Storage._sealRngWriteBuffer, the seals) are then in one
    ///      word's record by timing, and differ with doors wherever a door created work for that
    ///      step (a burn joins the open redemption batch). The window is compared in the identity
    ///      tier only, like one whose request found another state (counted with those).
    function _requestSplit(Win memory x) internal pure returns (bool) {
        return x.a1.requested != x.a2.requested || x.b1.requested != x.b2.requested;
    }

    /// @dev The events of phases up to `cut` (and the claim record when `probed`), keyed for a
    ///      donation window or not, sorted by key.
    function _cut(Ev[] memory evs, Vm.Log[] memory raw, uint8 cut, bool donated, bool identityOnly)
        internal
        pure
        returns (Ev[] memory out)
    {
        // The next request found another state with doors than without (level or phase moved by
        // purchases): from the last day seal on, the two worlds do different work, and the step
        // that sends the request pays the level's top affiliate, closes the redemption batch and
        // rolls the quests from the state it finds. Such a window is compared in the identity
        // tier only; the amount tier would compare two different days.
        if (identityOnly) return new Ev[](0);
        out = new Ev[](evs.length);
        uint256 n;
        for (uint256 i; i < evs.length; ++i) {
            // The claim record (PROBE, 0x40) is compared in the identity tier only.
            if (evs[i].phase & PHASE_MASK > cut) continue;
            Ev memory e = evs[i];
            out[n++] = Ev(donated ? e.keyD : e.key, e.keyD, e.kind, e.tkey, e.src, e.t1, e.phase, e.idKey);
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
        _sort(out);
        _mergeRuns(out, raw);
    }

    function _kindId(bytes32 kind) internal view returns (string memory) {
        return string.concat(vm.toString(kindEmitter[kind]), "_", vm.toString(kindTopic[kind]));
    }

    /// @dev Word dependence of a kind, shared by the suite's runs through the process environment.
    function _isWd(bytes32 kind) internal returns (bool) {
        uint8 s = _wdState[kind];
        if (s == 0) {
            s = vm.envOr(string.concat(_prefix, "TW_WD_", _kindId(kind)), uint256(0)) != 0 ? 2 : 1;
            _wdState[kind] = s;
        }
        return s == 2;
    }

    function _markWd(Ev[] memory evs) internal {
        for (uint256 i; i < evs.length; ++i) {
            bytes32 kind = evs[i].kind;
            if (_wdState[kind] == 2) continue;
            if (!_isWd(kind)) {
                _wdState[kind] = 2;
                vm.setEnv(string.concat(_prefix, "TW_WD_", _kindId(kind)), "1");
            }
        }
    }

    function _onlyWd(Ev[] memory evs) internal returns (Ev[] memory out) {
        out = new Ev[](evs.length);
        uint256 n;
        for (uint256 i; i < evs.length; ++i) if (_isWd(evs[i].kind)) out[n++] = evs[i];
        assembly ("memory-safe") {
            mstore(out, n)
        }
    }

    /// @dev Events that are live by an owner ruling leave the strict result and are tallied apart.
    ///      Quest rolls, under the condition of _idExcluded: the request found another level or
    ///      phase with doors than without (quest types are knowable in advance,
    ///      the promoting buyer picks the day). With the same level and phase they are compared.
    ///      Loan outcome: when the worlds differ in a LoanSeized or LoanRepaid record, a door
    ///      changed whether a due loan was repaid or its account seized (ruling: seeing the word
    ///      before the settlement is within the rules). The account's FLIP wins are minted to the
    ///      account's payee (DegeneretteModule._flushOwner): a wallet Transfer to the owner when
    ///      the loan was repaid, a stake credit for sDGNRS or an escrow record for the Vault when
    ///      the account was seized (FLIP._mint). Only those legs are live: a FLIP Transfer to the
    ///      owner of an account whose loan record differs, and a stake credit of wallet 1 or 2 or
    ///      a Vault escrow record of the same amount as such a transfer.
    function _liveSplit(Win memory x, Cmp memory c) internal {
        LiveCtx memory lc;
        lc.quest = x.questLive;
        lc.settledB1 = x.b1.settled;
        lc.settledB2 = x.b2.settled;
        {
            (Ev[] memory m2, Ev[] memory x2) = _diff(c.a2, c.b2);
            c.loanDiff = _loanDiff(c.m1, c.x1) || _loanDiff(m2, x2);
            if (c.loanDiff) lc.owners = _loanOwners(c.m1, c.x1, m2, x2);
        }
        lc.loan = lc.owners.length != 0;
        if (lc.loan) {
            lc.amounts = new uint256[](c.l1.length + c.g1.length + c.l2.length + c.g2.length);
            _loanAmounts(c.l1, x.a1.raw, lc);
            _loanAmounts(c.g1, x.b1.raw, lc);
            _loanAmounts(c.l2, x.a2.raw, lc);
            _loanAmounts(c.g2, x.b2.raw, lc);
        }
        (c.l1, c.vl1) = _split(c.l1, x.a1.raw, lc);
        (c.g1, c.vg1) = _split(c.g1, x.b1.raw, lc);
        (c.l2, c.vl2) = _split(c.l2, x.a2.raw, lc);
        (c.g2, c.vg2) = _split(c.g2, x.b2.raw, lc);
    }

    function _split(Ev[] memory evs, Vm.Log[] memory raw, LiveCtx memory lc)
        internal
        returns (Ev[] memory strict, Ev[] memory live)
    {
        strict = new Ev[](evs.length);
        live = new Ev[](evs.length);
        uint256 n;
        uint256 m;
        for (uint256 i; i < evs.length; ++i) {
            if (_isLive(evs[i], raw[evs[i].src], lc)) {
                ++liveEvents;
                ++liveOf[evs[i].kind];
                live[m++] = evs[i];
            } else {
                strict[n++] = evs[i];
            }
        }
        assembly ("memory-safe") {
            mstore(strict, n)
            mstore(live, m)
        }
    }

    function _isLive(Ev memory e, Vm.Log memory l, LiveCtx memory lc) internal pure returns (bool) {
        if (e.kind == K_QUEST_SLOT || e.kind == K_QUEST_LEVEL) return lc.quest;
        // CoinflipCore._claimCoinflipsInternal settles every unclaimed day of a wallet in one step
        // (one BafFlipRecorded, one PrizeCredited, the CoinflipClaimState after it), for whoever
        // touches the wallet's coinflip first: the crank at a day seal, or a door. A door of the
        // window that settled wallet w (its call logged CoinflipClaimState(w)) took that step out
        // of the mining calls, so w's settle records differ by where the step ran, not by a word.
        if (e.kind == K_BAF_FLIP || e.kind == K_PRIZE_CREDITED || e.kind == K_CLAIM_STATE) {
            uint32 id = uint32(uint256(l.topics[1]));
            for (uint256 i; i < lc.settledB1.length; ++i) if (lc.settledB1[i] == id) return true;
            for (uint256 i; i < lc.settledB2.length; ++i) if (lc.settledB2[i] == id) return true;
        }
        // The Vault's crank-side FLIP spend (CrapsBattleCore._seatBody: its daily seat, paid by
        // FLIP.burnCoin_g27673) takes the Vault's mint allowance first and its unclaimed coinflip
        // winnings only for the shortfall (FLIP._consumeCoinflipShortfall counts the allowance as
        // the Vault's balance; the shortfall is settled by the same step as above). FLIP sent to
        // the Vault's address joins that allowance (FLIP._transfer). In a window where a door
        // batch moved it, the Vault's settle records above and its VaultAllowanceSpent follow
        // the source the seat was paid from.
        if (e.kind == K_VAULT_SPENT) {
            for (uint256 i; i < lc.settledB1.length; ++i) if (lc.settledB1[i] == 1) return true;
            for (uint256 i; i < lc.settledB2.length; ++i) if (lc.settledB2[i] == 1) return true;
        }
        if (!lc.loan) return false;
        if (e.kind == K_FLIP_TRANSFER) {
            return l.topics.length == 3 && _in(lc.owners, address(uint160(uint256(l.topics[2]))));
        }
        if (e.kind == K_VAULT_ESCROW || (e.kind == K_STAKE_UPDATED && (e.t1 == 1 || e.t1 == 2))) {
            uint256 amount = _word(l.data, 0);
            for (uint256 i; i < lc.nAmounts; ++i) if (lc.amounts[i] == amount) return true;
        }
        return false;
    }

    function _in(address[] memory set, address who) internal pure returns (bool) {
        for (uint256 i; i < set.length; ++i) if (set[i] == who) return true;
        return false;
    }

    /// @dev The actors whose account has a loan record on one side of a difference only.
    function _loanOwners(Ev[] memory a, Ev[] memory b, Ev[] memory c2, Ev[] memory d)
        internal
        view
        returns (address[] memory owners)
    {
        owners = new address[](actors.length);
        uint256 n;
        for (uint256 i; i < actors.length; ++i) {
            uint32 wid = game.walletIdOf_g3120(actors[i]);
            if (wid == 0) continue;
            if (_hasLoan(a, wid) || _hasLoan(b, wid) || _hasLoan(c2, wid) || _hasLoan(d, wid)) owners[n++] = actors[i];
        }
        assembly ("memory-safe") {
            mstore(owners, n)
        }
    }

    function _hasLoan(Ev[] memory evs, uint32 wid) internal view returns (bool) {
        for (uint256 i; i < evs.length; ++i) if (evs[i].t1 == wid && _loanKind(evs[i].kind)) return true;
        return false;
    }

    /// @dev Amounts of the FLIP transfers to those owners among one list of differing events.
    function _loanAmounts(Ev[] memory evs, Vm.Log[] memory raw, LiveCtx memory lc) internal pure {
        for (uint256 i; i < evs.length; ++i) {
            if (evs[i].kind != K_FLIP_TRANSFER) continue;
            Vm.Log memory l = raw[evs[i].src];
            if (l.topics.length == 3 && _in(lc.owners, address(uint160(uint256(l.topics[2]))))) {
                lc.amounts[lc.nAmounts++] = _word(l.data, 0);
            }
        }
    }

    /// @dev True when the two sorted event lists differ in a loan settlement record.
    function _loanDiff(Ev[] memory onlyA, Ev[] memory onlyB) internal view returns (bool) {
        for (uint256 i; i < onlyA.length; ++i) if (_loanKind(onlyA[i].kind)) return true;
        for (uint256 i; i < onlyB.length; ++i) if (_loanKind(onlyB[i].kind)) return true;
        return false;
    }

    function _loanKind(bytes32 kind) internal view returns (bool) {
        bytes32 t = kindTopic[kind];
        return kindEmitter[kind] == GAME_ADDR && (t == LOAN_SEIZED_TOPIC || t == LOAN_REPAID_TOPIC);
    }

    /// @dev Count gained events per kind: those recorded before the world's first late door are
    ///      strict; later ones are reported apart. Returns the strict count.
    function _countGained(Ev[] memory evs) internal returns (uint256 strict) {
        for (uint256 i; i < evs.length; ++i) {
            // Set apart only: a record outside the identity whitelist, after a late door landed.
            if (evs[i].phase & AFTER_LATE == 0 || evs[i].idKey != bytes32(0)) {
                ++strict;
                ++gainedOf[evs[i].kind];
            } else {
                ++lateGainedOf[evs[i].kind];
            }
        }
    }

    function _count(Ev[] memory evs, mapping(bytes32 => uint256) storage counter) internal {
        for (uint256 i; i < evs.length; ++i) ++counter[evs[i].kind];
    }

    function _distinctKinds(Ev[] memory evs) internal pure returns (bytes32[] memory done) {
        done = new bytes32[](evs.length);
        uint256 n;
        for (uint256 i; i < evs.length; ++i) {
            bool dup;
            for (uint256 j; j < n; ++j) {
                if (done[j] == evs[i].kind) {
                    dup = true;
                    break;
                }
            }
            if (!dup) done[n++] = evs[i].kind;
        }
        assembly ("memory-safe") {
            mstore(done, n)
        }
    }

    // =====================================================================================
    // Notes: one block per differing window, sampled per kind over the suite's runs
    // =====================================================================================

    function _noteWindow(Win memory x, Cmp memory c, bool strictGain) internal {
        bool lost = c.l1.length + c.l2.length != 0;
        string memory cls = lost ? "LOST" : (strictGain ? "GAINED" : "GAINED_LATE");
        bytes32 first = lost
            ? (c.l1.length != 0 ? c.l1[0].kind : c.l2[0].kind)
            : (c.g1.length != 0 ? c.g1[0].kind : c.g2[0].kind);
        string memory sk = string.concat(_prefix, "TW_S_", cls, "_", _kindId(first));
        uint256 sampled = vm.envOr(sk, uint256(0));
        if (_notedWindows != 0 && (_notedWindows >= 3 || sampled >= 3)) return;
        vm.setEnv(sk, vm.toString(sampled + 1));
        ++_notedWindows;
        _note(string.concat(
            "TWINW ", cls, " req=", vm.toString(x.id), " lvl=", vm.toString(uint256(game.currentLvl())),
            " tR=", vm.toString(x.tR), " dF=", vm.toString(x.p.tF - x.tR), " dP=", vm.toString(x.p.tP[0] - x.tR), ",",
            vm.toString(x.p.phases > 1 ? x.p.tP[1] - x.tR : 0), ",", vm.toString(x.p.phases > 2 ? x.p.tP[2] - x.tR : 0)
        ));
        _note(string.concat(
            "TWINW   late=", x.p.late ? "1" : "0", " donated=", x.donated ? "1" : "0", " cut=", vm.toString(uint256(c.cut)),
            " last=", _four(x.a1.last, x.a2.last, x.b1.last, x.b2.last),
            " mines=", _four(x.a1.mines, x.a2.mines, x.b1.mines, x.b2.mines), " loanDiff=", c.loanDiff ? "1" : "0",
            " doors=", _traceString()
        ));
        if (_notedWindows == 1) _noteWorlds(x, "TWINW  ");
        bytes32[] memory kinds = _distinctKinds(_join(_join(c.l1, c.l2), _join(c.g1, c.g2)));
        for (uint256 i; i < kinds.length && i < 6; ++i) {
            _noteEvents("lost-W", c.l1, x.a1.raw, kinds[i], 2);
            _noteEvents("gained-W", c.g1, x.b1.raw, kinds[i], 2);
            _noteEvents("lost-W'", c.l2, x.a2.raw, kinds[i], 2);
            _noteEvents("gained-W'", c.g2, x.b2.raw, kinds[i], 2);
        }
        // A diagnosis run can ask for every event of the differing kinds in all four worlds.
        if (!vm.envOr("RNGTWIN_DUMP", false)) return;
        for (uint256 i; i < kinds.length && i < 3; ++i) {
            _noteEvents("all-A(W)", x.a1.evs, x.a1.raw, kinds[i], 6);
            _noteEvents("all-A(W')", x.a2.evs, x.a2.raw, kinds[i], 6);
            _noteEvents("all-B(W)", x.b1.evs, x.b1.raw, kinds[i], 6);
            _noteEvents("all-B(W')", x.b2.evs, x.b2.raw, kinds[i], 6);
        }
    }

    function _four(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (string memory) {
        return string.concat(vm.toString(a), "/", vm.toString(b), "/", vm.toString(c), "/", vm.toString(d));
    }

    /// @dev One sampled block for a window whose only differences are live by ruling.
    function _noteLive(Win memory x, Cmp memory c) internal {
        Ev[] memory all = _join(_join(c.vl1, c.vl2), _join(c.vg1, c.vg2));
        if (all.length == 0 || _liveNoted) return;
        string memory sk = string.concat(_prefix, "TW_S_LIVE_", _kindId(all[0].kind));
        uint256 sampled = vm.envOr(sk, uint256(0));
        if (sampled >= 2) return;
        vm.setEnv(sk, vm.toString(sampled + 1));
        _liveNoted = true;
        _note(string.concat(
            "TWINW LIVE req=", vm.toString(x.id), " loanDiff=", c.loanDiff ? "1" : "0", " doors=", _traceString()
        ));
        bytes32[] memory kinds = _distinctKinds(all);
        for (uint256 i; i < kinds.length && i < 4; ++i) {
            _noteEvents("live-lost-W", c.vl1, x.a1.raw, kinds[i], 2);
            _noteEvents("live-gained-W", c.vg1, x.b1.raw, kinds[i], 2);
            _noteEvents("live-lost-W'", c.vl2, x.a2.raw, kinds[i], 2);
            _noteEvents("live-gained-W'", c.vg2, x.b2.raw, kinds[i], 2);
        }
    }

    function _join(Ev[] memory a, Ev[] memory b) internal pure returns (Ev[] memory all) {
        all = new Ev[](a.length + b.length);
        for (uint256 i; i < a.length; ++i) all[i] = a[i];
        for (uint256 i; i < b.length; ++i) all[a.length + i] = b[i];
    }

    function _noteEvents(string memory tag, Ev[] memory evs, Vm.Log[] memory raw, bytes32 kind, uint256 cap) internal {
        uint256 total;
        for (uint256 i; i < evs.length; ++i) if (evs[i].kind == kind) ++total;
        if (total == 0) return;
        string memory head = string.concat("TWINE ", tag, " n=", vm.toString(total), " phase=");
        string memory tail =
            string.concat(" emitter=", vm.toString(kindEmitter[kind]), " topic0=", vm.toString(kindTopic[kind]), " raw=");
        for (uint256 i; i < evs.length && cap != 0; ++i) {
            if (evs[i].kind != kind) continue;
            --cap;
            _noteEvent(head, tail, evs[i].phase, raw[evs[i].src]);
        }
    }

    function _noteEvent(string memory head, string memory tail, uint8 phase, Vm.Log memory l) internal {
        bytes memory r = abi.encodePacked(l.topics, l.data);
        if (r.length > RAW_CAP) {
            assembly ("memory-safe") {
                mstore(r, RAW_CAP)
            }
        }
        string memory at = string.concat(
            vm.toString(uint256(phase & PHASE_MASK)), phase & AFTER_LATE != 0 ? "L" : "", phase & REQ_STEP != 0 ? "R" : ""
        );
        _note(string.concat(head, at, tail, vm.toString(r)));
    }

    function _note(string memory s) internal {
        if (_noteUncapped || _notes.length < NOTE_CAP) _notes.push(s);
    }

    /// @dev A failing campaign cannot be replayed: forge draws other door arguments in another
    ///      process, seed and tree unchanged. The first differing window therefore carries its
    ///      own facts: the plan, and per world the action trail, the state at the closing probe
    ///      and the doors.
    function _noteWorlds(Win memory x, string memory head) internal {
        Plan memory p = x.p;
        _note(string.concat(
            head, " plan day=", vm.toString(uint256(x.openDay)),
            p.terminal ? " terminal" : (p.drawDay != 0 ? " daily" : " midday"),
            " drawDay=", vm.toString(uint256(p.drawDay)), " tR=", vm.toString(x.tR), " tF=+", vm.toString(p.tF - x.tR),
            " phases=", vm.toString(uint256(p.phases)), " tP=+", vm.toString(p.tP[0] - x.tR),
            "/+", vm.toString(p.phases > 1 ? p.tP[1] - x.tR : 0), "/+", vm.toString(p.phases > 2 ? p.tP[2] - x.tR : 0)
        ));
        _note(string.concat(head, " A(W) ", _worldLine(x.a1)));
        _note(string.concat(head, " A(W') ", _worldLine(x.a2)));
        _note(string.concat(head, " B(W) ", _worldLine(x.b1)));
        _note(string.concat(head, " B(W') ", _worldLine(x.b2)));
    }

    /// @dev Information, two windows per campaign: worlds that ended in different phases (one sent
    ///      its next request earlier than another), with their facts.
    function _notePhases(Win memory x) internal {
        string memory sk = string.concat(_prefix, "TW_S_PHASES");
        uint256 sampled = vm.envOr(sk, uint256(0));
        if (sampled >= 2) return;
        vm.setEnv(sk, vm.toString(sampled + 1));
        _note(string.concat("TWINW LIVE phases differ, req=", vm.toString(x.id), _reqInfo(x)));
        _noteWorlds(x, "TWINW LIVE");
    }

    /// @dev One world: where its closing probe stood, what the settled draw's lookup returned, the
    ///      action trail (per phase, the miner's next action before each mining call; R after the
    ///      call that sent the next request, F after a call that failed at every gas) and its doors
    ///      as phase:door id with + for landed. A request with no R in the trail came from a door.
    function _worldLine(World memory w) internal pure returns (string memory out) {
        uint256 f = w.end;
        out = string.concat(
            "end day=", vm.toString(f & 0xffffff), " lock=", (f >> 24) & 1 == 1 ? "1" : "0",
            " req=", vm.toString((f >> 32) & 0xffffffff), " next=", vm.toString((f >> 64) & 0xff),
            " draw=", (f >> 72) & 1 == 1 ? "found" : "none", (f >> 73) & 1 == 1 ? "/claimed" : "/open",
            " idx=", vm.toString((f >> 80) & 0xffffffff), " id=", vm.toString((f >> 112) & 0xffffffff), " acts="
        );
        bytes memory a = w.acts;
        for (uint256 i; i < a.length; ++i) {
            uint8 c = uint8(a[i]);
            if (c > ACT_PHASE && c < ACT_FAILED) {
                out = string.concat(out, " ph", vm.toString(uint256(c - ACT_PHASE)), ":");
            } else if (c == ACT_REQ) {
                out = string.concat(out, "R");
            } else if (c == ACT_FAILED) {
                out = string.concat(out, "F");
            } else {
                out = string.concat(out, vm.toString(uint256(c)), ",");
            }
        }
        if (w.doors.length == 0) return out;
        out = string.concat(out, " doors=", _doorText(w.doors));
    }

    function _traceString() internal view returns (string memory) {
        return _doorText(_trace);
    }

    function _doorText(uint32[] memory trail) internal pure returns (string memory out) {
        for (uint256 i; i < trail.length; ++i) {
            uint256 t = trail[i];
            out = string.concat(
                out, i == 0 ? "" : ",", vm.toString(t / 10_000), ":", vm.toString((t % 10_000) / 2), t % 2 == 1 ? "+" : "-"
            );
        }
    }

    // =====================================================================================
    // Events: kind, projection, multisets
    // =====================================================================================

    function _flush() internal {
        _carry(vm.getRecordedLogs());
    }

    function _take() internal returns (Vm.Log[] memory logs) {
        logs = vm.getRecordedLogs();
        _carry(logs);
    }

    /// @dev The surplus ledger reads the recorded logs at the end of each action; the logs this handler
    ///      takes earlier carry their logged sink amounts into the ledger's starting point instead.
    function _carry(Vm.Log[] memory logs) internal {
        uint256 logged;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length == 0) continue;
            bytes32 t = logs[i].topics[0];
            if (t == VRF_FUNDED_TOPIC) {
                (, uint256 fromYield,) = abi.decode(logs[i].data, (uint24, uint256, uint256));
                logged += fromYield;
            } else if (t == YIELD_SPLIT_TOPIC) {
                logged += 4 * abi.decode(logs[i].data, (uint256));
            }
        }
        if (logged == 0) return;
        surplusSeen -= int256(logged);
        if (!_surplusEnded) surplusLoggedTotal += logged;
    }

    /// @dev Turn a world's record into compared events. The first pass finds, per box buffer, the
    ///      lowest position this world's mining calls appended at (see LootBoxBuy in _project).
    function _ingest(World memory w, Ctx memory ctx) internal pure {
        Rec memory r = w.rec;
        ctx.boxBase[0] = type(uint256).max;
        ctx.boxBase[1] = type(uint256).max;
        ctx.bounties = new uint256[](BOUNTY_CAP);
        ctx.nBounties = 0;
        ctx.nCap = 0;
        ctx.restOf = 0;
        uint256 n;
        for (uint256 q; q < r.k; ++q) {
            for (uint256 i; i < r.parts[q].length; ++i) {
                Vm.Log memory l = r.parts[q][i];
                if (_ignored(l)) continue;
                ++n;
                if (l.emitter == COINFLIP && l.topics.length == 3 && l.topics[0] == BIG_RECORD_TOPIC
                    && _word(l.data, 1) != 0 && ctx.nBounties < BOUNTY_CAP) {
                    ctx.bounties[ctx.nBounties++] = (uint256(l.topics[2]) << 128) | _word(l.data, 1);
                }
                if (l.emitter == GAME_ADDR && l.topics.length == 3 && l.topics[0] == LOOTBOX_BUY_TOPIC
                    && uint256(l.topics[2]) < 2) {
                    uint256 pos = _word(l.data, 0);
                    if (pos < ctx.boxBase[uint256(l.topics[2])]) ctx.boxBase[uint256(l.topics[2])] = pos;
                }
            }
        }
        w.raw = new Vm.Log[](n);
        w.evs = new Ev[](n);
        _build(w, r, ctx);
    }

    /// @dev The world's compared events in log order. Two things are fixed after the fact, both
    ///      read from the log sequence alone (never from how the work split into mining calls):
    ///      the records between the miner's last daily-phase marker and the marker of the next
    ///      request (Advance with RngModule.STAGE_RNG_REQUESTED) carry REQ_STEP; and the last
    ///      PlayerCredited of wallet 2 among them has its amount masked. That credit is the
    ///      redemption reserve left over from a settled batch, which returns to sDGNRS inside the
    ///      request (RngUtils._closeRedemptionBatch starts with Storage._releaseRedemptionReserve):
    ///      an accounting remainder that every redemption paid in between lowers.
    function _build(World memory w, Rec memory r, Ctx memory ctx) internal pure {
        uint256 j;
        uint256 step;
        uint256 release = type(uint256).max;
        for (uint256 q; q < r.k; ++q) {
            for (uint256 i; i < r.parts[q].length; ++i) {
                Vm.Log memory l = r.parts[q][i];
                if (l.emitter == GAME_ADDR && l.topics.length == 1 && l.topics[0] == ADVANCE_TOPIC) {
                    if (_word(l.data, 0) == STAGE_REQUESTED) {
                        if (release != type(uint256).max) _maskRelease(w, release);
                        for (uint256 k = step; k < j; ++k) w.evs[k].phase |= REQ_STEP;
                    }
                    release = type(uint256).max;
                    step = j;
                }
                if (_ignored(l)) continue;
                w.raw[j] = l;
                w.evs[j] = _event(l, uint32(j), r.phaseOf[q], ctx);
                if (l.emitter == GAME_ADDR && l.topics.length == 2 && l.topics[0] == PLAYER_CREDITED_TOPIC
                    && uint256(l.topics[1]) == 2) release = j;
                ++j;
            }
        }
    }

    function _maskRelease(World memory w, uint256 at) internal pure {
        Ev memory e = w.evs[at];
        Vm.Log memory l = w.raw[at];
        e.key = keccak256(abi.encode(e.kind, l.topics, _maskWords(l.data, 0x01)));
        e.keyD = e.key;
    }

    /// @dev A spin whose ETH share hit the pool cap arms three one-shot marks for its wallet: the
    ///      box its excess converts into, its own spin record and its ETH credit (see _project).
    ///      The box's summary sets a fourth, for the records the box logs after it.
    function _capArm(Ctx memory ctx, uint256 id) internal pure {
        for (uint256 i; i < ctx.nCap; ++i) {
            if (ctx.capId[i] == id) {
                ctx.capOpen[i] = CAP_BOX | CAP_SPIN | CAP_CREDIT;
                return;
            }
        }
        if (ctx.nCap == CAPPED_CAP) return;
        ctx.capId[ctx.nCap] = id;
        ctx.capOpen[ctx.nCap++] = CAP_BOX | CAP_SPIN | CAP_CREDIT;
    }

    function _capHas(Ctx memory ctx, uint256 id, uint256 mark) internal pure returns (bool) {
        for (uint256 i; i < ctx.nCap; ++i) if (ctx.capId[i] == id) return ctx.capOpen[i] & mark != 0;
        return false;
    }

    function _capSet(Ctx memory ctx, uint256 id, uint256 mark) internal pure {
        for (uint256 i; i < ctx.nCap; ++i) {
            if (ctx.capId[i] != id) continue;
            ctx.capOpen[i] |= mark;
            return;
        }
    }

    /// @dev True once per armed mark: the first record of that kind after the capped spin.
    function _capTake(Ctx memory ctx, uint256 id, uint256 mark) internal pure returns (bool hit) {
        for (uint256 i; i < ctx.nCap; ++i) {
            if (ctx.capId[i] != id) continue;
            hit = ctx.capOpen[i] & mark != 0;
            ctx.capOpen[i] &= ~mark;
            return hit;
        }
    }

    /// @dev Digest of the whale pass purchases sDGNRS made inside the compared phases
    ///      (WhaleModule.purchaseWhalePassForSdgnrs_g470, run by the day's processing).
    function _protoBuy(Rec memory r, uint8 cut) internal pure returns (bytes32 h) {
        for (uint256 q; q < r.k; ++q) {
            if (r.phaseOf[q] & 0x7f > cut) continue;
            for (uint256 i; i < r.parts[q].length; ++i) {
                Vm.Log memory l = r.parts[q][i];
                if (l.emitter == GAME_ADDR && l.topics.length == 2 && l.topics[0] == WHALE_PASS_TOPIC
                    && uint256(l.topics[1]) == 2) h = keccak256(abi.encode(h, l.data));
            }
        }
    }

    /// @dev A ticket roll makes tickets for at most a tenth of the live futurepool (at least 10 ETH) and
    ///      the rest of the box takes a second roll (LootboxModule._ticketPart, _rollRest), logged as
    ///      BoxRestRolled ahead of the box's own LootBoxOpened. An order that moves the pool after the
    ///      request moves that split, and lifts a box at the edge over the limit. Finds the wallets with
    ///      such a box in any world, and those whose number of second rolls differs within a pair.
    function _boxLimits(Win memory x, uint8 cut) internal {
        int256[256] memory p1;
        int256[256] memory p2;
        limitedBoxes += _countRests(x.a1.rec, cut, p1, 1, x);
        _countRests(x.b1.rec, cut, p1, -1, x);
        _countRests(x.a2.rec, cut, p2, 1, x);
        _countRests(x.b2.rec, cut, p2, -1, x);
        for (uint256 i; i < 256; ++i) if (p1[i] != 0 || p2[i] != 0) x.limitSplit |= uint256(1) << i;
        if (x.limitSplit != 0) ++limitSplitWindows;
    }

    function _countRests(Rec memory r, uint8 cut, int256[256] memory per, int256 step, Win memory x)
        internal
        pure
        returns (uint256 n)
    {
        for (uint256 q; q < r.k; ++q) {
            if (r.phaseOf[q] & 0x7f > cut) continue;
            for (uint256 i; i < r.parts[q].length; ++i) {
                Vm.Log memory l = r.parts[q][i];
                if (l.emitter != GAME_ADDR || l.topics.length != 2 || l.topics[0] != BOX_REST_TOPIC) continue;
                uint256 id = uint256(l.topics[1]) & 0xff;
                per[id] += step;
                x.limited |= uint256(1) << id;
                ++n;
            }
        }
    }

    /// @dev Whether wallet `id` is in a set of `_boxLimits` (sets hold ids modulo 256).
    function _inSet(uint256 set, uint256 id) internal pure returns (bool) {
        return (set >> (id & 0xff)) & 1 != 0;
    }

    /// @dev The record of one event: hashes and small values only. The projections and encodings
    ///      built on the way are read once, so their memory is handed back: a window's four worlds
    ///      can hold tens of thousands of events, and a compare that outgrows the EVM memory limit
    ///      of the test runner reverts the handler call and rolls the window back.
    function _event(Vm.Log memory l, uint32 src, uint8 phase, Ctx memory ctx) internal pure returns (Ev memory e) {
        uint256 free;
        assembly ("memory-safe") {
            free := mload(0x40)
        }
        e.kind = _kindOf(l);
        ctx.idDrop = 0;
        (bytes memory plain, bytes memory donation) = _project(l, ctx);
        e.key = keccak256(abi.encode(e.kind, l.topics, plain));
        e.keyD = keccak256(abi.encode(e.kind, l.topics, donation));
        e.tkey = keccak256(abi.encode(e.kind, l.topics));
        e.src = src;
        e.t1 = l.topics.length > 1 ? uint32(uint256(l.topics[1])) : 0;
        e.phase = phase;
        e.idKey = _idKey(l, e.kind, ctx.idDrop);
        assembly ("memory-safe") {
            mstore(0x40, free)
        }
    }

    // =====================================================================================
    // Identity tier
    // =====================================================================================

    /// @dev The identity whitelist: for each event kind that names a selection (a winner or
    ///      recipient by id, a trait, a bucket, an entry index, a roll, a tier, a win flag), the
    ///      fields that state the selection. Topics always count. Of the data words, `drop`
    ///      lists the ones left out (amounts, running balances) and `flag` the ones reduced to
    ///      zero or nonzero (which reward came out, not how much). The comment above each line
    ///      names what is compared. No field of this tier is masked by window or by wallet, except
    ///      what a box above the ticket limit turned into (see _project and _idExcluded (4)).
    ///      A lootbox's DGNRS tier has no record of its own: LootBoxDgnrsBatch logs only token
    ///      amounts priced off the live Lootbox pool (LootboxModule._lootboxDgnrsReward). The
    ///      tier is a slice of the box seed, the same seed whose other slices decide the branch
    ///      and the rolled level, which LootBoxOpened states here; the amount is compared in the
    ///      amount tier.
    function _idSpec(bytes32 t) internal pure returns (bool id, uint256 drop, uint256 flag) {
        // players and packed traits of one revealed batch (the anonymous EntryTraitsRevealed)
        if (t == ENTRY_TRAITS_TOPIC) return (true, 0x00, 0x00);
        // wallet, stream (the run offset is cleared in _idKey), entries summed per stream (_mergeRuns)
        if (t == TRAITS_GENERATED_TOPIC) return (true, 0x02, 0x00);
        // winner, entry level, trait, source level, entry index, rounding
        if (t == keccak256("JackpotTicketWin(uint32,uint24,uint16,uint32,uint24,uint256,bool)")) {
            return (true, 0x01, 0x00);
        }
        // level, count, owners, traits
        if (t == keccak256("JackpotTicketBatchTraits(uint24,uint8,uint256[4],uint256[4])")) return (true, 0x00, 0x00);
        // levels, trait, first winner, count, owners, source indexes
        if (t == keccak256("JackpotTicketBatchWin(uint24,uint24,uint16,uint16,uint8,uint32,uint256[4],uint256[4])")) {
            return (true, 0x04, 0x00);
        }
        // winner, level, trait, entry index
        if (t == JACKPOT_ETH_WIN_TOPIC) return (true, 0x01, 0x00);
        // winner, level, trait, entry index
        if (t == keccak256("JackpotFlipWin(uint32,uint24,uint8,uint256,uint256)")) return (true, 0x01, 0x00);
        // winner, source
        if (t == keccak256("JackpotWhalePassWin(uint32,uint256,uint8)")) return (true, 0x01, 0x00);
        // day, the four main traits
        if (t == keccak256("DailyWinningTraits(uint24,uint32)")) return (true, 0x00, 0x00);
        // day, win flag, reward percent
        if (t == DAY_RESOLVED_TOPIC) return (true, 0x04, 0x00);
        // level, round, candidate list
        if (t == keccak256("BafCandidates(uint24,uint16,uint32[])")) return (true, 0x00, 0x00);
        // level, day
        if (t == keccak256("BafSkipped(uint24,uint24)")) return (true, 0x00, 0x00);
        // level, entry, normalized peak
        if (t == keccak256("DecimatorRun(uint24,uint64,uint256)")) return (true, 0x00, 0x00);
        // level, word, entrants
        if (t == keccak256("DecimatorResolved(uint24,uint256,uint256,uint64)")) return (true, 0x02, 0x00);
        // level, champion, winner count
        if (t == keccak256("DecimatorRanked(uint24,uint64,uint8)")) return (true, 0x00, 0x00);
        // level, entry, recipient, quadrant, chips, peak, score
        if (t == keccak256("DecimatorGenerated(uint24,uint64,uint32,uint8,uint32,uint256,uint256)")) {
            return (true, 0x00, 0x00);
        }
        // level, word, entry count, traits, generated entries, weights
        if (
            t == keccak256("DecimatorJackpotPlan(uint24,uint256,uint96,uint64,uint40,uint128,uint96,uint128,uint32,uint40,uint64)")
        ) return (true, 0x76, 0x00);
        // level, field entries, capacity
        if (t == keccak256("DecimatorFieldBound(uint24,uint40,uint8)")) return (true, 0x00, 0x00);
        // wallet, level, entry
        if (t == keccak256("DecimatorClaimed(uint32,uint24,uint64,uint256,uint256)")) return (true, 0x03, 0x00);
        // player, index, bet, result traits, spins
        if (t == DEGENERETTE_TOPIC) return (true, 0x01, 0x00);
        // wallet, box index, rolled level, rounding, whether tickets and whether FLIP came out
        if (t == LOOTBOX_OPENED_TOPIC) return (true, 0x01, 0x0c);
        // wallet, second roll of a box above the ticket limit
        if (t == BOX_REST_TOPIC) return (true, 0x03, 0x00);
        // player, bet, packed spins
        if (t == BOX_SPIN_TOPIC) return (true, 0x0c, 0x00);
        // wallet (the DGNRS branch was rolled)
        if (t == BOX_DGNRS_TOPIC) return (true, 0x03, 0x00);
        // wallet, day, whether normal and whether high-roller passes came out
        if (t == BOX_PASSES_TOPIC) return (true, 0x00, 0x03);
        // wallet, boon kind, boon tier
        if (t == LOOTBOX_REWARD_TOPIC) return (true, 0x01, 0x00);
        // wallet, target level, entries per level, stats boost, freeze level
        if (t == keccak256("LootBoxWhalePassJackpot(uint32,uint256,uint24,uint32,uint24,uint24)")) {
            return (true, 0x01, 0x00);
        }
        // batch, roll, FLIP reward percent
        if (t == keccak256("RedemptionResolved(uint32,uint16,uint16)")) return (true, 0x00, 0x00);
        // player, batch, roll
        if (t == keccak256("RedemptionClaimed(uint32,uint32,uint16,uint256,uint256,uint256)")) {
            return (true, 0x0e, 0x00);
        }
        // wallet, level, golds, all-gold tickets
        if (t == GOLDEN_FOIL_TOPIC) return (true, 0x04, 0x00);
        // wallet, level, quadrant, symbol
        if (t == keccak256("GoldenTicketArmed(uint32,uint24,uint8,uint8)")) return (true, 0x00, 0x00);
        // wallet, level, route, gold count, grand flag
        if (t == keccak256("GoldenTicketWin(uint32,uint24,uint8,uint8,bool,uint256,uint256,uint256,uint256)")) {
            return (true, 0x78, 0x00);
        }
        // issuer, winner, day, slot, entry index, boon type
        if (t == keccak256("ProtocolBoonDrawAwarded(uint32,uint32,uint24,uint8,uint32,uint8)")) {
            return (true, 0x00, 0x00);
        }
        // deity, recipient, day, slot, boon type
        if (t == keccak256("DeityBoonIssued(uint32,uint32,uint24,uint8,uint8)")) return (true, 0x00, 0x00);
        // player, days awarded
        if (t == STREAK_BONUS_TOPIC) return (true, 0x06, 0x00);
        // battle, winning stop, winner, peak, end, score
        if (t == keccak256("CrapsBattleFinalized(bytes32,uint8,uint64,uint256,uint256,uint256,uint256)")) {
            return (true, 0x20, 0x00);
        }
        // bet, battle, player
        if (t == keccak256("CrapsBattlePaid(uint256,bytes32,uint32,uint256)")) return (true, 0x01, 0x00);
        // bet, player, whether it won
        if (t == keccak256("CrapsBetSettled(uint256,uint32,uint256,uint256)")) return (true, 0x02, 0x01);
        // bet, battle, player, rolls
        if (t == keccak256("CrapsHottestShooterPaid(uint256,bytes32,uint32,uint16,uint256)")) {
            return (true, 0x02, 0x00);
        }
        // battle, slot, seed
        if (t == keccak256("CrapsBonusOpened(bytes32,uint48,uint256,uint128,uint128,uint256,uint256)")) {
            return (true, 0x1e, 0x00);
        }
        // day, multiplier
        if (t == keccak256("CrapsHighRollerDayOpened(uint24,uint16,uint256,uint256)")) return (true, 0x06, 0x00);
        // bet, battle, player, rare flag, pool share, peak, score
        if (
            t == keccak256("CrapsProgressivePaid(uint256,bytes32,uint32,bool,uint16,uint256,uint256,uint256,uint256,uint256)")
        ) return (true, 0x70, 0x00);
        // battle, player, source
        if (t == keccak256("CrapsProtocolAwardSplit(bytes32,uint32,uint8,uint256,uint256)")) {
            return (true, 0x03, 0x00);
        }
        // bet, battle, player, rider flag
        if (t == keccak256("CrapsHighRollerPaid(uint256,bytes32,uint32,uint256,bool)")) return (true, 0x01, 0x00);
        // slot, level, word
        if (t == keccak256("JackpotBattleStarted(uint64,uint24,uint256,uint256,uint256)")) return (true, 0x06, 0x00);
        // slot, bet, player
        if (t == keccak256("JackpotBattleEntry(uint64,uint256,uint32,uint256,uint32)")) return (true, 0x03, 0x00);
        // slot, multiplier
        if (t == keccak256("JackpotSubsidyRolled(uint64,uint32,uint256)")) return (true, 0x02, 0x00);
        // slot, winner
        if (t == keccak256("HighRollerReserveDrawn(uint64,uint32,uint32,uint256,uint256)")) return (true, 0x07, 0x00);
        // winner, day, span
        if (t == keccak256("SubDrawWon(uint32,uint24,uint24,uint256)")) return (true, 0x04, 0x00);
        // completed level, refill percent
        if (t == keccak256("CenturyRecycled(uint24,uint256,uint256,uint256,uint256,uint256,uint256,uint256)")) {
            return (true, 0x7e, 0x00);
        }
        // bracket, winner, roll, total score
        if (t == keccak256("IncineratorResolved(uint24,uint32,uint256,uint256,uint256)")) return (true, 0x01, 0x00);
        // day, winner, big flag, prize, bucket, entry index
        if (t == DRAW_CLAIMED_TOPIC) return (true, 0x00, 0x00);
        // wallet, day, order, boon types
        if (t == keccak256("DegenesisBoonsRolled(uint32,uint8,uint32,uint24)")) return (true, 0x00, 0x00);
        // wallet, day, order, which rewards came out
        if (
            t == keccak256("DegenesisOrderResolved(uint32,uint8,uint32,uint256,uint256,uint256,uint256,uint32,uint32)")
        ) return (true, 0x04, 0xf8);
        // level, credited stack, entrants
        if (t == keccak256("DecimatorReferenceUpdated(uint24,uint64,uint40)")) return (true, 0x00, 0x00);
        // day, slot, quest type, flags, version (left out when the request found another level or phase)
        if (t == QUEST_SLOT_TOPIC) return (true, 0x00, 0x00);
        // level, version, quest type, target (same condition)
        if (t == QUEST_LEVEL_TOPIC) return (true, 0x00, 0x00);
        // wallet, draw day, ticket, tier, faces
        if (t == FOIL_MATCH_TOPIC) return (true, 0x00, 0x00);
    }

    /// @dev An identity record's key: kind, topics and the whitelisted data. Zero for a kind
    ///      outside the whitelist. `live` names words of this one record a live read moves (_project).
    function _idKey(Vm.Log memory l, bytes32 kind, uint256 live) internal pure returns (bytes32) {
        (bool id, uint256 drop, uint256 flag) = _idSpec(_topicOf(l));
        if (!id) return bytes32(0);
        drop |= live;
        bytes memory data = bytes.concat(l.data);
        if (kind == K_TRAITS) data = _streamOnly(data);
        for (uint256 w; w < 16 && (w + 1) * 32 <= data.length; ++w) {
            uint256 bit = uint256(1) << w;
            if ((drop | flag) & bit == 0) continue;
            bool dropped = drop & bit != 0;
            assembly ("memory-safe") {
                let ptr := add(add(data, 32), mul(w, 32))
                switch dropped
                case 1 { mstore(ptr, 0) }
                default { mstore(ptr, iszero(iszero(mload(ptr)))) }
            }
        }
        return keccak256(abi.encode("identity", kind, l.topics, data));
    }

    /// @dev TraitsGenerated is logged per run: TicketModule._solo generates one owner entry in runs
    ///      sized by the gas at hand and logs (stream | run offset | replay flag, entries of the
    ///      run), so one entry is one record under ample gas and several under little. The stream
    ///      (TicketEntropy.identity: domain, level, queue index, wallet) names the entry; the
    ///      offset (bits 0..31) and the event-only flag (bit 255) are cleared and the run sizes
    ///      are summed per stream by _mergeRuns, in both tiers.
    function _streamOnly(bytes memory data) internal pure returns (bytes memory out) {
        out = _maskBits(data, 0, (uint256(1) << 255) | type(uint32).max);
        out = _maskWords(out, 0x02);
    }

    /// @dev Merge the run records of one stream in a key-sorted list into one record whose key
    ///      also carries the entries summed over the runs; the list is sorted again.
    function _mergeRuns(Ev[] memory a, Vm.Log[] memory raw) internal pure {
        uint256 n;
        bool merged;
        for (uint256 i; i < a.length;) {
            Ev memory e = a[i];
            uint256 j = i + 1;
            if (e.kind == K_TRAITS) {
                uint256 total = _word(raw[e.src].data, 1);
                for (; j < a.length && a[j].key == e.key; ++j) total += _word(raw[a[j].src].data, 1);
                e.key = keccak256(abi.encode(e.key, total));
                e.keyD = e.key;
                merged = true;
            }
            a[n++] = e;
            i = j;
        }
        assembly ("memory-safe") {
            mstore(a, n)
        }
        if (merged) _sort(a);
    }

    /// @dev The four conditions under which an identity record is left out, each with its flow.
    ///      (1) A WWXRP DrawClaimed of a day other than the one the window's word settles
    ///      (Plan.drawDay: day d - 1 of a daily request for day d). WWXRP.claim computed it from a
    ///      word recorded before the window and from an entry bank closed at that word's request
    ///      (banks are per day modulo three; an entry made in the window files under the requested
    ///      day or the next one), so the word of this window and its doors decide only whether and
    ///      when it is claimed: WWXRP._drawClaimOpen closes the day at the request for day + 3,
    ///      which the worlds of a window reach at different points or not at all. A mid-day window
    ///      settles no draw. Neither does a terminal window: WWXRP's draw notes state that the
    ///      terminal request records its word as day d + 1 without advancing the day, so day d
    ///      stays enterable after its deciding word is public, and the prize is a FLIP stake on a
    ///      day that never resolves.
    ///      (2) A quest roll of a request that found another state with doors than without
    ///      (_phaseState) or came in another phase of the plan. DegenerusQuests.rollDailyQuest
    ///      forces slot 1 on a decimator opening day, a final jackpot day and a first jackpot day,
    ///      and rollLevelQuest runs on a level transition; AdvanceModule.prepareRequestBoundary
    ///      derives all of them from the state it finds, which a purchase that fills the next pool
    ///      before that request changes. With the same state the rolls are
    ///      compared. The amount tier is not evaluated in such a window (_cut).
    ///      The same holds when the two worlds of a pair logged a day's rolls a different number
    ///      of times (_questDays). GameMiner rolls back a refused request step alone (the step is
    ///      atomic: RngModule.requestDailyRng_g8190 reverts when the coordinator call cannot be
    ///      paid) and the next mining call runs it again; vm.getRecordedLogs keeps the logs of the
    ///      rolled-back frame, so that world holds the rolls twice. Which mining call meets the
    ///      request follows the work doors added.
    ///      (3) A pack claim (foil match with its spin, gold claim) in a window where a world could
    ///      make none: FoilCore._foilClaimFoilMatch reverts under the daily lock and both claims count
    ///      their open days from the logical day, so a world probes its packs at the first boundary
    ///      between mining calls with the lock released (_packProbe). A world that shows no such
    ///      boundary before it sends the next daily request has no pack record to compare.
    ///      (4) What the second roll of a box above the ticket limit paid (_boxLimits). How many Craps
    ///      passes it makes, and of which kind, follows its size, so the wallet's pass record is left
    ///      out; the roll itself is compared. Where doors moved a box over the limit, one world has no
    ///      second roll to compare, so that wallet's second rolls and the two kinds of record they can
    ///      add are left out. Every box of the wallet still has its owner and its level compared.
    function _idExcluded(Ev memory e, Win memory x) internal pure returns (bool) {
        if (e.kind == K_BOX_PASSES && _inSet(x.limited, e.t1)) return true;
        if ((e.kind == K_BOX_REST || e.kind == K_BOX_SPIN || e.kind == K_BOX_DGNRS) && _inSet(x.limitSplit, e.t1)) {
            return true;
        }
        if (e.kind == K_DRAW_CLAIMED) return e.t1 != x.p.drawDay;
        if (e.kind == K_QUEST_SLOT || e.kind == K_QUEST_LEVEL) return x.questLive;
        if (e.phase & PHASE_MASK == PROBE) return x.packProbeOff;
        return false;
    }

    /// @dev One world's identity records within the compared phases, keyed and sorted by identity.
    function _cutId(Ev[] memory evs, Vm.Log[] memory raw, uint8 cut, bool probed, Win memory x)
        internal
        pure
        returns (Ev[] memory out)
    {
        out = new Ev[](evs.length);
        uint256 n;
        for (uint256 i; i < evs.length; ++i) {
            Ev memory e = evs[i];
            if (e.idKey == bytes32(0)) continue;
            uint8 ph = e.phase & PHASE_MASK;
            if (ph == PROBE ? !probed : ph > cut) continue;
            if (_idExcluded(e, x)) continue;
            out[n++] = Ev(e.idKey, e.idKey, e.kind, e.tkey, e.src, e.t1, e.phase, e.idKey);
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
        _sort(out);
        _mergeRuns(out, raw);
    }

    /// @dev The identity tier of one window. With iA = idA(W) minus idA(W') and iB the same for
    ///      the door world (and both with the words swapped), iA must equal iB. A lost record
    ///      is a selection of the door-free world that doors changed; a gained record is a
    ///      selection that exists only with doors and depends on the requested word. Both fail
    ///      in every mode and in every phase: no word later than the window's own is delivered
    ///      inside it, so nothing a door creates after the request can be resolved there.
    function _identity(Win memory x, uint8 cut, bool probed) internal {
        Cmp memory k;
        k.a1 = _cutId(x.a1.evs, x.a1.raw, cut, probed, x);
        k.a2 = _cutId(x.a2.evs, x.a2.raw, cut, probed, x);
        k.b1 = _cutId(x.b1.evs, x.b1.raw, cut, probed, x);
        k.b2 = _cutId(x.b2.evs, x.b2.raw, cut, probed, x);
        (k.dA1, k.dA2) = _diff(k.a1, k.a2);
        (k.dB1, k.dB2) = _diff(k.b1, k.b2);
        for (uint256 i; i < k.a1.length; ++i) {
            if (k.a1[i].phase & PHASE_MASK != PROBE) continue;
            ++claimsCompared;
            if (k.a1[i].kind == K_DRAW_CLAIMED) ++drawClaimsCompared;
        }
        idEventsCompared += k.a1.length;
        idWdEvents += k.dA1.length + k.dA2.length;
        for (uint256 i; i < k.dA1.length; ++i) {
            uint256 f = _familyOf(kindTopic[k.dA1[i].kind]);
            if (f != 0) ++famIdEvents[f];
        }
        (k.l1, k.g1) = _diff(k.dA1, k.dB1);
        (k.l2, k.g2) = _diff(k.dA2, k.dB2);
        uint256 lost = k.l1.length + k.l2.length;
        uint256 gained = k.g1.length + k.g2.length;
        if (lost + gained == 0) return;
        ++idDiffWindows;
        idLostEvents += lost;
        idGainedEvents += gained;
        if (idDiffWindows == 1) {
            _noteIdentity(x, k);
            // The verdict also rides outside EVM state: a later revert of this call cannot erase it.
            if (_campaign) vm.setEnv(runKey("TW_VID"), _joinNotes(true));
        }
    }

    /// @dev The identity notes, or the first amount-tier notes, joined for a verdict record.
    function _joinNotes(bool identity) internal view returns (string memory out) {
        out = RngTwinReport._detail(_notes, identity);
        if (bytes(out).length == 0) out = " || (no note)";
    }

    /// @dev Sum of the (kind, topics) of a world's quest rolls within the compared phases: which
    ///      days, slots and levels it rolled and how many times, whatever the types.
    function _questDays(World memory w, uint8 cut) internal pure returns (uint256 acc) {
        for (uint256 i; i < w.evs.length; ++i) {
            Ev memory e = w.evs[i];
            if ((e.kind != K_QUEST_SLOT && e.kind != K_QUEST_LEVEL) || e.phase & PHASE_MASK > cut) continue;
            unchecked {
                acc += uint256(keccak256(abi.encode(e.kind, w.raw[e.src].topics)));
            }
        }
    }

    /// @dev The four worlds' next-request facts for a note: sent or not, request state, mining calls.
    function _reqInfo(Win memory x) internal pure returns (string memory) {
        return string.concat(
            " requested=", _four(x.a1.requested ? 1 : 0, x.a2.requested ? 1 : 0, x.b1.requested ? 1 : 0, x.b2.requested ? 1 : 0),
            " state=", _four(uint32(uint256(x.a1.reqState)), uint32(uint256(x.a2.reqState)), uint32(uint256(x.b1.reqState)), uint32(uint256(x.b2.reqState))),
            " last=", _four(x.a1.last, x.a2.last, x.b1.last, x.b2.last),
            " mines=", _four(x.a1.mines, x.a2.mines, x.b1.mines, x.b2.mines)
        );
    }

    /// @dev The first differing window of a run, in full: these lines ride in the failure reason.
    function _noteIdentity(Win memory x, Cmp memory k) internal {
        _notes.push(string.concat(
            "TWINW IDENTITY req=", vm.toString(x.id), " lvl=", vm.toString(uint256(game.currentLvl())),
            " terminal=", x.p.terminal ? "1" : "0", " late=", x.p.late ? "1" : "0",
            " last=", _four(x.a1.last, x.a2.last, x.b1.last, x.b2.last)
        ));
        _notes.push(string.concat("TWINW IDENTITY", _reqInfo(x)));
        // A full note log must not hide these lines.
        _noteUncapped = true;
        _noteWorlds(x, "TWINW IDENTITY");
        bytes32[] memory kinds = _distinctKinds(_join(_join(k.l1, k.l2), _join(k.g1, k.g2)));
        for (uint256 i; i < kinds.length && i < 6; ++i) {
            _noteEvents("id-lost-W", k.l1, x.a1.raw, kinds[i], 2);
            _noteEvents("id-gained-W", k.g1, x.b1.raw, kinds[i], 2);
            _noteEvents("id-lost-W'", k.l2, x.a2.raw, kinds[i], 2);
            _noteEvents("id-gained-W'", k.g2, x.b2.raw, kinds[i], 2);
        }
        _noteUncapped = false;
    }

    /// @dev Records with no outcome in them, not compared. No field of any of them is derived
    ///      from a word, and none names a winner, a roll, a bucket, a trait or a prize.
    ///      MinerWork, MinerBounty (GameMiner.mineRun): the caller, the gas it used and a reward
    ///      priced from that gas and the base fee.
    ///      Advance(stage, lvl): the stage marker AdvanceModule.runDailyPhase_g2582 emits once per
    ///      call that progressed (and the RNG module once per request). How many calls a stage
    ///      takes follows how the work splits across calls, which door-created work moves; the
    ///      one word-driven branch, the BAF awards, logs BafSkipped or BafCandidates.
    ///      ClaimableSpent(wallet, amount, newBalance, payKind, cost): the ledger echo of a debit
    ///      that drew on claimable (AFKing drain, shortfall settle, loan repayment, redemption
    ///      reserve pull, final sweep). The wallet is the one debited, the amounts a price, a debt
    ///      or a pull; the record exists only when the wallet's live claimable covers part of the
    ///      debit instead of its prepaid balance, so a claim door by that wallet adds or removes it.
    ///      TicketGenerationStarted(level, blockNumber): Storage._markTicketGenerationStart, "discovery
    ///      metadata, not a payout gate". It is logged the first time the next pool is found above
    ///      its target (the day seal's last-purchase latch, the early turbo check of a request, the
    ///      early ticket activation of a mid-day request), which a purchase in the window decides;
    ///      the tickets it announces are generated from a word requested after it.
    ///      stETH Transfer(0 -> Game, amount): AdvanceModule._autoStakeExcessEth stakes the Game's
    ///      ETH above claimablePool when there is any; whether there is any, and how much, follows
    ///      the live ETH balance and claim reserve.
    function _ignored(Vm.Log memory l) internal pure returns (bool) {
        if (l.topics.length == 0) return false;
        bytes32 t = l.topics[0];
        if (l.emitter == GAME_ADDR) {
            // ClaimableSpent and AfkingSpent are the two debit legs of one cost: claimable pays
            // first, AFKing funding the rest (AdvanceModule._autoRepayLoan,
            // Storage._settleShortfallNoPool), so the split follows the payer's live claimable.
            // The cost is logged whole by the record it pays for (LoanRepaid.owed, the order).
            return t == MINER_WORK_TOPIC || t == MINER_BOUNTY_TOPIC || t == ADVANCE_TOPIC
                || t == CLAIMABLE_SPENT_TOPIC || t == AFKING_SPENT_TOPIC || t == TICKET_GEN_STARTED_TOPIC;
        }
        // DegenerusQuests._questSyncState bills a wallet's missed days at the first touch of a
        // day: the reset and the shields spent follow the wallet's own calendar, and the call
        // that touches the wallet logs what it does.
        if (l.emitter == QUESTS_ADDR) return t == STREAK_RESET_TOPIC || t == STREAK_SHIELD_TOPIC;
        return l.emitter == ContractAddresses.STETH_TOKEN && t == TRANSFER_TOPIC && l.topics.length == 3
            && uint256(l.topics[1]) == 0 && address(uint160(uint256(l.topics[2]))) == GAME_ADDR;
    }

    function _kindOf(Vm.Log memory l) internal pure returns (bytes32) {
        return keccak256(abi.encode(l.emitter, _topicOf(l)));
    }

    /// @dev topic0, except for the Game's anonymous EntryTraitsRevealed, whose four topics are
    ///      (level << 160) | walletId values: those share one pseudo topic.
    function _topicOf(Vm.Log memory l) internal pure returns (bytes32) {
        if (l.topics.length == 0) return bytes32(0);
        if (l.emitter == GAME_ADDR && l.topics.length == 4 && uint256(l.topics[0]) >> 184 == 0) return ENTRY_TRAITS_TOPIC;
        return l.topics[0];
    }

    /// @dev The compared data of an event. `plain` masks the fields that are live by design in
    ///      every window; `donation` also masks the amounts read from the Game's own custody, and
    ///      is the compared form only in a window where a donation door succeeded. Topics are
    ///      never masked, and no masked field names a winner, a roll, a bucket or a trait.
    function _project(Vm.Log memory l, Ctx memory ctx) internal pure returns (bytes memory plain, bytes memory donation) {
        plain = l.data;
        bytes32 t = l.topics.length == 0 ? bytes32(0) : l.topics[0];
        if (l.emitter == COINFLIP) {
            // CoinflipCore._addFlipStake: newTotal (word 1) is the id's stored stake for the target
            // day after this credit; every other credit and deposit for that id and day adds to
            // it. `amount` (word 0), the credit itself, stays compared.
            if (t == STAKE_UPDATED_TOPIC) {
                plain = _maskWords(plain, 0x02);
                // The Vault's affiliate stake from the sDGNRS pass purchase (see WhalePassPurchased).
                if (ctx.protoBuy && uint256(l.topics[1]) == 1) plain = _maskWords(plain, 0x01);
                // The one stake credit whose amount (word 0) is itself a live read: the FLIP leg
                // of a record bounty, recognised by a BigRecordUpdated of this world for the same
                // wallet with paid equal to this amount (see BigRecordUpdated below).
                uint256 pair = (uint256(l.topics[1]) << 128) | _word(l.data, 0);
                for (uint256 i; ctx.recordTouched && i < ctx.nBounties; ++i) {
                    if (ctx.bounties[i] == pair) {
                        plain = _maskWords(plain, 0x01);
                        break;
                    }
                }
            }
            // CoinflipCore record claims (_claimRecord paths, armDiceRunRecord): paid (word 1) is
            // the accrued share of the live record pool, which every earlier claim of the day
            // lowers by its own share; sdgnrsPaid (word 2) is the same share of sDGNRS's live
            // Reward pool (Game.payRecordSdgnrs). The record kind and its holder are topics and
            // the new mark, value (word 0), stays compared.
            // A door moves neither pool except by winning a bounty or a Reward-pool award
            // itself (the record pool is otherwise fed by the crank alone), so the two amounts
            // are masked only in a window where a door batch moved one of them; in every other
            // window they are compared, and with them the share the claim accrued (shareBps).
            else if (t == BIG_RECORD_TOPIC) {
                if (ctx.recordTouched) plain = _maskWords(plain, 0x06);
            }
            // CoinflipCore._settleCoinflipDay: recordPoolAfter (word 2) is the shared record pool
            // after the daily drip; fundRecordPool raises it and every record bounty a purchase or
            // deposit wins lowers it. win (word 0) and rewardPercent (word 1) stay compared.
            else if (t == DAY_RESOLVED_TOPIC) plain = _maskWords(plain, 0x04);
            // CoinflipCore._emitClaimState mirrors playerState[id]: claimableStored (word 0) and
            // autoRebuyCarry (word 1) are running balances every claim, deposit and withdrawal
            // of that id moves. The id is a topic and the lastClaim cursor (word 2) stays.
            else if (t == CLAIM_STATE_TOPIC) plain = _maskWords(plain, 0x03);
        } else if (l.emitter == GAME_ADDR) {
            // Run-shaped: the stream stays, the run sizes are summed per stream (_streamOnly).
            if (t == TRAITS_GENERATED_TOPIC) {
                plain = _streamOnly(plain);
                return (plain, plain);
            }
            if (t == DAILY_SNAPSHOT_TOPIC) {
                // AdvanceModule._unlockRng, the day-seal mirror of the pools. next and future
                // (words 0, 1) are read after _unfreezePool folded in the revenue received while
                // the pools were frozen (purchases after the request); claimable (word 3) is
                // claimablePool, which every claim lowers and every credit raises; totalBalance
                // (word 4) is the Game's ETH + stETH. current (word 2) and day (word 6) stay.
                plain = _maskWords(plain, 0x1B);
                // yieldAccumulator (word 5) grows by a share of custody minus obligations
                // (JackpotModule._distributeYieldSurplus), which only a donation moves.
                donation = _maskWords(plain, 0x20);
                return (plain, donation);
            }
            if (t == POOLS_SETTLED_TOPIC) {
                // AdvanceModule consolidation (PoolsSettled): claimablePool (word 6) is the
                // aggregate claim liability, moved by every claim, credit and afking deposit.
                // The frozen pools next, future, current (words 2-4) and the transition's own
                // claimableDelta (word 7) stay compared.
                plain = _maskWords(plain, 0x40);
                // yieldAccumulator (word 5): see the snapshot above.
                donation = _maskWords(plain, 0x20);
                return (plain, donation);
            }
            // DegeneretteModule._distributePayout caps a spin's ETH share at 10% of the live
            // future pool (ETH_WIN_CAP_BPS on _getFuturePrizePool()) and turns the excess into a
            // fresh box; PayoutCapped logs both parts (words 0, 1). The split is a live read, so
            // the same parts are masked where that spin echoes them, each once, in log order
            // after its PayoutCapped: the first single-box LootBoxOpened of the wallet
            // (lootboxIndex 0: amount, futureTickets, flip and the rounding of the ticket count, words
            // 0, 2, 3, 4; the rounding in the identity tier too) with the
            // LootBoxReward.lootboxAmount records before it, the first BoxSpin.ethShare (word 3;
            // a Degenerette bet closes with DegeneretteResolved instead, which drops the mark)
            // and the first PlayerCredited.amount (the owner's flush). What the box rolled and
            // the spin itself are compared in the identity tier.
            // The excess box is resolved by LootboxModule._localboxResolveLootboxDirect, which
            // logs the box summary first (_resolveLootboxCommon), then the ticket award
            // (_flushBoxAcc: EntriesQueued, entries scaled from the box amount) and then the boon
            // draw (_rollSingleBoxBoons: LootBoxReward with the box amount). Those records of the
            // wallet are the box's tail: entries (word 1) and lootboxAmount (word 0) are masked
            // until the wallet's next spin, box, credit or cap record. The target level, the
            // reward type and the boon tier stay compared.
            if (t == PAYOUT_CAPPED_TOPIC) {
                plain = _maskWords(plain, 0x03);
                _capArm(ctx, uint256(l.topics[1]));
            }
            // A box above the ticket limit (_boxLimits): the part that took the second roll (word 1) is
            // the live read, and so are, on the LootBoxOpened that follows for that wallet, the ticket
            // count, the FLIP of the second roll and the rounding of the count (words 2, 3, 4), and the
            // entries the wallet is then queued. In a window where doors moved a box of the wallet over
            // the limit, the same words of all its boxes. The second roll's own payout events keep their
            // amounts in the amount tier.
            else if (t == BOX_REST_TOPIC) {
                plain = _maskWords(plain, _capHas(ctx, uint256(l.topics[1]), CAP_BOX) ? 0x03 : 0x02);
                ctx.restOf = uint256(l.topics[1]);
            } else if (t == BOX_SPIN_TOPIC) {
                _capTake(ctx, uint256(l.topics[1]), CAP_TAIL);
                if (_capTake(ctx, uint256(l.topics[1]), CAP_SPIN)) plain = _maskWords(plain, 0x08);
            } else if (t == DEGENERETTE_TOPIC) {
                _capTake(ctx, uint256(l.topics[1]), CAP_SPIN | CAP_TAIL);
            } else if (t == LOOTBOX_REWARD_TOPIC) {
                if (_capHas(ctx, uint256(l.topics[1]), CAP_BOX | CAP_TAIL)) plain = _maskWords(plain, 0x01);
            } else if (t == ENTRIES_QUEUED_TOPIC) {
                if (_capHas(ctx, uint256(l.topics[1]), CAP_TAIL) || _inSet(ctx.limited, uint256(l.topics[1]))) {
                    plain = _maskWords(plain, 0x02);
                }
            } else if (t == LOOTBOX_OPENED_TOPIC) {
                _capTake(ctx, uint256(l.topics[1]), CAP_TAIL);
                if (uint256(l.topics[2]) == 0 && _capTake(ctx, uint256(l.topics[1]), CAP_BOX)) {
                    plain = _maskWords(plain, 0x1D);
                    ctx.idDrop = 0x10;
                    _capSet(ctx, uint256(l.topics[1]), CAP_TAIL);
                }
                if (ctx.restOf == uint256(l.topics[1]) || _inSet(ctx.limitSplit, uint256(l.topics[1]))) {
                    plain = _maskWords(plain, 0x1C);
                    ctx.idDrop = 0x1C;
                }
                ctx.restOf = 0;
            } else if (t == PLAYER_CREDITED_TOPIC) {
                _capTake(ctx, uint256(l.topics[1]), CAP_TAIL);
                if (_capTake(ctx, uint256(l.topics[1]), CAP_CREDIT)) plain = _maskWords(plain, 0x01);
            }
            // sDGNRS buys whale passes during the day's processing with a share of its live
            // claimable balance (WhaleModule.purchaseWhalePassForSdgnrs_g470: budget =
            // _claimableOf(sDGNRS) / SDGNRS_WHALE_BUDGET_DIVISOR, in groups of five). A window
            // whose four worlds differ in that purchase has the purchase's size masked where it
            // is logged for wallet 2: quantity and price here, the per-level entries, the bundled
            // box amount, the Craps passes, the affiliate amount and the Vault's affiliate stake.
            else if (t == WHALE_PASS_TOPIC) {
                if (ctx.protoBuy && uint256(l.topics[1]) == 2) plain = _maskWords(plain, 0x03);
            } else if (t == ENTRIES_RANGE_TOPIC) {
                if (ctx.protoBuy && uint256(l.topics[1]) == 2) plain = _maskWords(plain, 0x08);
            }
            // MintRecorded carries the wallet's whole mintPacked_ word after a write, an absolute
            // mirror: a field a door rewrote earlier in the window rides along in every later
            // record of that wallet. Only the bits this window's door batches changed in that
            // wallet's word are cleared (measured around each batch, both words); with no such
            // door the word is compared whole, so a rolled grant (GameBoonActions._creditActivity
            // adds a boon's units to LEVEL_COUNT) stays compared.
            else if (t == MINT_RECORDED_TOPIC) {
                if (uint256(l.topics[1]) < MINT_IDS) plain = _maskBits(plain, 0, ctx.mintDelta[uint256(l.topics[1])]);
                // LEVEL_UNITS (bits 208..223) is the saturating count of units a wallet bought at
                // the level (MintStreakUtils._recordMintData). For sDGNRS (wallet 2) every unit
                // comes from the protocol's own automated purchases, sized from its live balance.
                if (uint256(l.topics[1]) == 2) plain = _maskBits(plain, 0, uint256(0xFFFF) << 208);
            }
            // LootBoxBuy: position (word 0) is the entry's place in the write buffer, the queue
            // the next request seals, so every order a door appended first shifts it. It is
            // compared relative to the first position this world's mining calls appended at in
            // that buffer: the order and spacing of the crank's own appends stay compared.
            else if (t == LOOTBOX_BUY_TOPIC) {
                if (uint256(l.topics[2]) < 2) {
                    plain = _setWord(plain, 0, _word(plain, 0) - ctx.boxBase[uint256(l.topics[2])]);
                }
                if (ctx.protoBuy && uint256(l.topics[1]) == 2) plain = _maskWords(plain, 0x02);
            }
            else if (ctx.terminal && t == JACKPOT_ETH_WIN_TOPIC) {
                // The ending pays the Game's whole live balance (GameOverModule._handleGameOverDrain
                // sizes the pot from address(this).balance + stETH), so a donation scales every
                // terminal award amount (word 0). The winner, level and trait are topics and the
                // entry index (word 1) stays compared.
                donation = _maskWords(plain, 0x01);
                return (plain, donation);
            }
        } else if (l.emitter == CRAPS) {
            // CrapsBattleCore._writeSlip: bits 0..29 of the slip word are the owner's ten chip
            // counts, the owner's own board (saved by _rememberBoard, re-spread by amendSlip until
            // the slot closes; a closed slot binds to the write buffer and settles on a later
            // word). The bet id (slot and seat), multiple, boon and high flags stay compared.
            if (t == SLIP_PLACED_TOPIC) plain = _maskBits(plain, 0, (uint256(1) << 30) - 1);
            // JackpotBattle's entry lock (run by the next daily request) logs paidEntries
            // (word 2), the count of seats bought for the slot until then: every entry door
            // before the lock adds one. requestDay and the pot, added (words 0, 1), stay compared.
            else if (t == BATTLE_LOCKED_TOPIC) plain = _maskWords(plain, 0x04);
            else if (t == CRAPS_PASSES_TOPIC) {
                if (ctx.protoBuy && uint256(l.topics[1]) == 2) plain = _maskWords(plain, 0x02);
            }
        }
        // On the glamsterdam profile Coinflip, Affiliate and Quests are one address, so the next two are not
        // branches of the chain above. Every rule here also names its topic.
        if (l.emitter == AFFILIATE) {
            // DegenerusAffiliate._recordEarnings: packed is level (bits 0..23) | the affiliate's
            // running total at that level (bits 24+), which every referred purchase adds to.
            if (t == AFF_EARNINGS_TOPIC) plain = _maskBits(plain, 0, ~uint256(0xFFFFFF));
            // The leaderboard write beside it: score (word 0) is that running total. The level
            // and the leading affiliate are topics and stay compared.
            else if (t == AFF_TOP_TOPIC) plain = _maskWords(plain, 0x01);
            else if (t == AFFILIATE_TOPIC) {
                if (ctx.protoBuy && _word(l.data, 1) == 2) plain = _maskWords(plain, 0x01);
            }
        }
        if (l.emitter == QUESTS_ADDR) {
            // DegenerusQuests.awardQuestStreakBonus and _foilStreakFloor log the days added
            // (word 0) and the streak after them (word 1), a running total that also counts the
            // wallet's own completions. With a nonzero award the award is the compared part.
            if (t == STREAK_BONUS_TOPIC && _word(l.data, 0) != 0) plain = _maskWords(plain, 0x02);
        } else if (l.emitter == WWXRP_) {
            // WWXRP.creditPrize: claimableAfter (word 1) is the account's unminted WWXRP after the
            // credit, a running balance every other credit and draw entry of that account moves.
            // The account is a topic and the prize itself, amount (word 0), stays compared.
            if (t == PRIZE_CREDITED_TOPIC) plain = _maskWords(plain, 0x02);
        } else if (l.emitter == SDGNRS_ADDR) {
            // sDGNRS.closeRedemptionBatch_g165517 prices a batch when the next request closes it:
            // ethBase (word 1) from sDGNRS's live claimable on the Game and flipEscrow (word 2)
            // from its live coinflip backing. The batch id is a topic; tokens (word 0) stay.
            if (t == BATCH_CLOSED_TOPIC) plain = _maskWords(plain, 0x06);
            // sDGNRS.transferFromPool_g106128 pays out of a reward pool: every caller sizes the
            // amount (word 0) as a share of that pool's live balance or clamps it to what the
            // pool holds, so any earlier draw on the pool moves it. The pool and the recipient
            // are topics and stay compared; the ERC20 leg (Transfer from sDGNRS itself, to the
            // recipient or to zero for a self-win) carries the same amount.
            else if (t == POOL_TRANSFER_TOPIC) plain = _maskWords(plain, 0x01);
            else if (t == TRANSFER_TOPIC && l.topics.length == 3
                && address(uint160(uint256(l.topics[1]))) == SDGNRS_ADDR) {
                plain = _maskWords(plain, 0x01);
            }
        }
        donation = plain;
    }

    function _setWord(bytes memory data, uint256 w, uint256 value) internal pure returns (bytes memory out) {
        out = bytes.concat(data);
        if (out.length < (w + 1) * 32) return out;
        assembly ("memory-safe") {
            mstore(add(add(out, 32), mul(w, 32)), value)
        }
    }

    /// @dev Clear the bits of `mask` in data word `w`.
    function _maskBits(bytes memory data, uint256 w, uint256 mask) internal pure returns (bytes memory out) {
        out = bytes.concat(data);
        if (out.length < (w + 1) * 32) return out;
        assembly ("memory-safe") {
            let ptr := add(add(out, 32), mul(w, 32))
            mstore(ptr, and(mload(ptr), not(mask)))
        }
    }

    function _word(bytes memory data, uint256 w) internal pure returns (uint256 v) {
        if (data.length < (w + 1) * 32) return 0;
        assembly ("memory-safe") {
            v := mload(add(add(data, 32), mul(w, 32)))
        }
    }

    /// @dev Clear every 32-byte data word whose bit is set in `mask`.
    function _maskWords(bytes memory data, uint256 mask) internal pure returns (bytes memory out) {
        out = bytes.concat(data);
        for (uint256 w; w < 16; ++w) {
            if (mask & (uint256(1) << w) == 0 || out.length < (w + 1) * 32) continue;
            assembly ("memory-safe") {
                mstore(add(add(out, 32), mul(w, 32)), 0)
            }
        }
    }

    struct Net {
        Ev[] p;
        Ev[] q;
        uint256 np;
        uint256 nq;
        bytes32[] groups;
        uint256 ng;
    }

    function _netDiff(Win memory x, Cmp memory c) internal pure {
        (Ev[] memory a1, Ev[] memory a2) = _net(c.dA1, x.a1.raw, c.dA2, x.a2.raw);
        (Ev[] memory b1, Ev[] memory b2) = _net(c.dB1, x.b1.raw, c.dB2, x.b2.raw);
        (c.l1, c.g1) = _diff(a1, b1);
        (c.l2, c.g2) = _diff(a2, b2);
    }

    /// @dev Two kinds are compared as a net amount per wallet instead of record by record:
    ///      BafFlipRecorded (DegenerusJackpots.recordBafFlip: winning flip payout added to the
    ///      wallet's score for the bracket) and WWXRP PrizeCredited (creditPrize). Both are
    ///      written when a wallet's resolved coinflip days are claimed, and a claim settles every
    ///      day not yet claimed: a door that touches the wallet first (a stake credit claims the
    ///      resolved days) leaves the crank only the newest day, so one credit of old + new
    ///      becomes a door-side credit of old and a crank credit of new. For each wallet (and
    ///      bracket) the word's effect is the sum under W minus the sum under W', and that net
    ///      amount is what both pairs of worlds must agree on. The wallet and bracket topics stay
    ///      in the key; the running totals (newTotal, claimableAfter) follow the sums.
    function _net(Ev[] memory p, Vm.Log[] memory rawP, Ev[] memory q, Vm.Log[] memory rawQ)
        internal
        pure
        returns (Ev[] memory, Ev[] memory)
    {
        Net memory s;
        s.groups = new bytes32[](_additiveCount(p) + _additiveCount(q));
        if (s.groups.length == 0) return (p, q);
        s.p = new Ev[](p.length);
        s.q = new Ev[](q.length);
        s.np = _netCopy(p, s.p, s);
        s.nq = _netCopy(q, s.q, s);
        for (uint256 g; g < s.ng; ++g) _netGroup(p, rawP, q, rawQ, s, s.groups[g]);
        return (_netClose(s.p, s.np), _netClose(s.q, s.nq));
    }

    function _netGroup(
        Ev[] memory p,
        Vm.Log[] memory rawP,
        Ev[] memory q,
        Vm.Log[] memory rawQ,
        Net memory s,
        bytes32 tkey
    ) internal pure {
        (uint256 sp, uint256 fp, uint8 lp) = _netSum(p, rawP, tkey);
        (uint256 sq, uint256 fq, uint8 lq) = _netSum(q, rawQ, tkey);
        if (sp > sq) s.p[s.np++] = _netEv(p[fp], sp - sq, lp | lq);
        else if (sq > sp) s.q[s.nq++] = _netEv(q[fq], sq - sp, lp | lq);
    }

    function _netClose(Ev[] memory out, uint256 n) internal pure returns (Ev[] memory) {
        assembly ("memory-safe") {
            mstore(out, n)
        }
        _sort(out);
        return out;
    }

    function _additive(bytes32 kind) internal pure returns (bool) {
        return kind == K_BAF_FLIP || kind == K_PRIZE_CREDITED;
    }

    function _additiveCount(Ev[] memory evs) internal pure returns (uint256 n) {
        for (uint256 i; i < evs.length; ++i) if (_additive(evs[i].kind)) ++n;
    }

    /// @dev Copy the records compared one by one and collect the groups of the netted kinds.
    function _netCopy(Ev[] memory evs, Ev[] memory out, Net memory s) internal pure returns (uint256 n) {
        for (uint256 i; i < evs.length; ++i) {
            if (!_additive(evs[i].kind)) {
                out[n++] = evs[i];
                continue;
            }
            uint256 g;
            while (g < s.ng && s.groups[g] != evs[i].tkey) ++g;
            if (g == s.ng) s.groups[s.ng++] = evs[i].tkey;
        }
    }

    /// @dev Sum of the amount word over one group, its first member and the late flag of any member.
    function _netSum(Ev[] memory evs, Vm.Log[] memory raw, bytes32 tkey)
        internal
        pure
        returns (uint256 sum, uint256 first, uint8 late)
    {
        first = type(uint256).max;
        for (uint256 i; i < evs.length; ++i) {
            if (evs[i].tkey != tkey) continue;
            if (first == type(uint256).max) first = i;
            sum += _word(raw[evs[i].src].data, 0);
            late |= evs[i].phase & AFTER_LATE;
        }
    }

    function _netEv(Ev memory e, uint256 net, uint8 late) internal pure returns (Ev memory) {
        bytes32 key = keccak256(abi.encode(e.tkey, net));
        return Ev(key, key, e.kind, e.tkey, e.src, e.t1, e.phase | late, bytes32(0));
    }

    function _diff(Ev[] memory a, Ev[] memory b) internal pure returns (Ev[] memory onlyA, Ev[] memory onlyB) {
        onlyA = new Ev[](a.length);
        onlyB = new Ev[](b.length);
        uint256 i;
        uint256 j;
        uint256 na;
        uint256 nb;
        while (i < a.length || j < b.length) {
            if (j == b.length || (i < a.length && a[i].key < b[j].key)) {
                onlyA[na++] = a[i++];
            } else if (i == a.length || b[j].key < a[i].key) {
                onlyB[nb++] = b[j++];
            } else {
                ++i;
                ++j;
            }
        }
        assembly ("memory-safe") {
            mstore(onlyA, na)
            mstore(onlyB, nb)
        }
    }

    function _sort(Ev[] memory a) internal pure {
        if (a.length > 1) _qsort(a, 0, int256(a.length - 1));
    }

    /// @dev By key, then by phase: equal records stand in recording order (a late record carries
    ///      the late flag in its phase), so _diff pairs the earliest instances and a surplus
    ///      instance is the latest one.
    function _qsort(Ev[] memory a, int256 lo, int256 hi) internal pure {
        while (lo < hi) {
            Ev memory pv = a[uint256(lo + (hi - lo) / 2)];
            bytes32 pk = pv.key;
            uint8 pp = pv.phase;
            int256 i = lo;
            int256 j = hi;
            while (i <= j) {
                while (_before(a[uint256(i)], pk, pp)) ++i;
                while (_before2(pk, pp, a[uint256(j)])) --j;
                if (i <= j) {
                    (a[uint256(i)], a[uint256(j)]) = (a[uint256(j)], a[uint256(i)]);
                    ++i;
                    --j;
                }
            }
            if (j - lo < hi - i) {
                _qsort(a, lo, j);
                lo = i;
            } else {
                _qsort(a, i, hi);
                hi = j;
            }
        }
    }

    function _before(Ev memory e, bytes32 key, uint8 phase) internal pure returns (bool) {
        return e.key < key || (e.key == key && e.phase < phase);
    }

    function _before2(bytes32 key, uint8 phase, Ev memory e) internal pure returns (bool) {
        return key < e.key || (key == e.key && phase < e.phase);
    }

    // =====================================================================================
    // Draw families
    // =====================================================================================

    /// @dev The draw family (1-24) an event kind's topic belongs to; 0 for none.
    function _familyOf(bytes32 t) internal pure returns (uint256) {
        if (t == 0x1c70aa5220e1599a058527ca5627f96ae7bf535209c59e5eea267fa94d26fd0a) return 1; // JackpotEthWin
        if (t == 0x256e82d9874fbe19a2376f177f768996b027ab01ad0f3ef805e8fcc58bee2756) return 1; // DailyWinningTraits
        if (t == 0x5f07d948cc970264e4b4b4e1fdbed534acf90f41ab8c3eda850691c885d89ea2) return 1; // JackpotWhalePassWin
        if (t == 0xbe59bb8e580a780782f4c5287db7847f42e51384e1fadbd6ca245164e304d88e) return 2; // JackpotFlipWin
        if (t == 0xa13481a10df7aec5a107e35b3082a573c68cba49e6a82fcbff07da79e55a1059) return 3; // TraitsGenerated
        if (t == ENTRY_TRAITS_TOPIC) return 3;
        if (t == 0x48edcf033a4eb0ef621dd7437fd5eed1071a3e2f5465f5eb0f20c3a6964b13f6) return 3; // TicketGenerationStarted
        if (t == 0x482a4e946db69f12fac2f50de69bbb87909157c27a64f0a038d7d19afe8425f5) return 4; // JackpotTicketBatchTraits
        if (t == 0x26b196e4efb53cd9da9acaf0e1e8383c6b02476f898416635317b69c2ed0519a) return 4; // JackpotTicketBatchWin
        if (t == 0x70003b5fa0539bfa9afb06ae231e3723f8d6e8736f47d619fca7cc778739707f) return 4; // JackpotTicketWin
        if (t == 0x4d47a628d6c54daf2e9c8e24256f67d828ea50c90212820ef8fc59ad2a17da26) return 4; // EntriesQueued
        if (t == 0x50d24e296e7f31de93fae6df299a388f90a8032ba295f67049300a521321ab86) return 4; // EntriesQueuedRange
        if (t == 0x0962a90d0d697633b73e5cf099ce5a089e49e58555d1a1f11f0f5899bf19ecec) return 4; // EntriesQueuedScaled
        if (t == 0x9c34ac87b3fbee7eda14f56f3f3469f4269a3417c699910f9e2b76c7d1051167) return 5; // CoinflipDayResolved
        if (t == 0x17a1515a32fbca02fcdfcabffa3faf99a4ba5ce0ab79df8f246d052cc4415a2b) return 5; // BigRecordUpdated
        if (t == 0x96ac8b41bcc2d84366ef18750dbbd21fc522a0a34583f36fe0dda3851434c92a) return 6; // BafCandidates
        if (t == 0x247a2c347c1fda5ced6361e45589ea9e463c35b1a924459c9ae87dc3da217f39) return 6; // BafSkipped
        if (t == 0x3d50148cd1157d66d3f3cafc77887b1c798ff20c10bb8a26b622af0d6dbb15ee) return 6; // BafFlipRecorded
        if (t == 0x09fa09e27a84215401f87ccc080f63614d073c8ad891fba9522ce516779a37f7) return 6; // BafDrawArmed
        if (t == 0xb856bf5da2c3ec116eb0585953a4539d2d921de9257eec8b1816303597fcc29d) return 6; // BafConsolationClaimed
        if (t == 0x7b0e7beaf4f347f1db9291704b2b0f8063fb431769318c5b7cc1d7e5e60c0491) return 7; // DecimatorRun
        if (t == 0x9bdf190a2f7892ebae8b4e630b957f3a31bb247fcdbe16f79904a1e640716173) return 7; // DecimatorResolved
        if (t == 0x462cb1e57b9dfebf3190b1a6e9aa0fd9019f1bf22d2f7d125298a045164033ca) return 7; // DecimatorRanked
        if (t == 0x4af7de3132f21a83afa913935082b521ea165c6737cde21b344f7ecd12a5748c) return 7; // DecimatorGenerated
        if (t == 0xf8fd2e8f183a62c52a0cc78d17bafaffe3b056f6fb69124738baa6ad7255efc4) return 7; // DecimatorJackpotPlan
        if (t == 0x5f3f7881d65ab2543e6c44d9766ce4063b4e484d481a1525cd37a928356d1705) return 7; // DecimatorFieldBound
        if (t == 0x9344e0033259b857adc6bfdd1e4419a7a4acf9a80dca634237e088a9dcbb1c43) return 7; // DecimatorClaimed
        if (t == 0x71f782c53110506170b2c2fdb124bd0514425586c35256c3cf90130968da0030) return 8; // DegeneretteResolved
        if (t == 0x5230c56a3134173993250f07fb9fc00e2bbb69405d8a5141dab75a773305877b) return 9; // LootBoxOpened
        if (t == 0xaf54de18405fee6a9b2a04bbc29fee2fd455db0cb5c40018d8f335288383f207) return 9; // BoxSpin
        if (t == 0x1b45226a90e177c8233f8dc38b2584eb4b024732bc6a63e99246219b625845dc) return 9; // BoxRestRolled
        if (t == 0x698ac7708d17ce5cceb9c89043556272a4458a68c143e1d7909dc066d168c3ad) return 9; // LootBoxDgnrsBatch
        if (t == 0x0e2d5969aedbdcc6a499102f44525002ef2496952536920c5d25eac834703ea6) return 9; // LootBoxCrapsPasses
        if (t == 0xaae9481ad8d26782061c9ed9d2cb533e983079c1e25591e81dd610de7b7ccbc5) return 9; // LootBoxReward
        if (t == 0xa50dbaab6373273bc703bc9cdfdcecbab5a30a8e61bdd306cf0eb5fe16ebd22d) return 9; // LootBoxWhalePassJackpot
        if (t == 0x4adc95d7c15dbdb71a382e19ecbbe76ba3e4618b1b4205e58e501bbfb9f196ce) return 9; // PrizeCredited
        if (t == 0x3bbb4dd9f19112b6e58142519509361fc08aab25fdea3a90c897581a4850ec41) return 10; // AfkingDelivered
        if (t == 0xc0f4ef89f96f9fb66b8c2795a10b54e0ca7309476a4f7acfffc1e37391ba64e7) return 11; // RedemptionResolved
        if (t == 0x86a331ca735a7bd3b96c6524ebfedffbf7e9deee477b1499db9b94deb1f19005) return 11; // RedemptionClaimed
        if (t == 0xaf0184746157762e7f7dc347d21abe6fb5db97401031335c80580ecc51c8a542) return 12; // GoldenTicketFoil
        if (t == 0xcb697a2e1c825fafdb19d7409d6398facebe59de9e7342b9fb25ac666c093c39) return 13; // GoldenTicketArmed
        if (t == 0xc782c75e27c4f964ea0dcee35f5a1c984626e97e76095ccc776a6b27c9b75994) return 13; // GoldenTicketWin
        if (t == 0x3932a04f137fb80d0e9f313410132d3cd8a0db077c98b89354eb72d028422445) return 14; // ProtocolBoonDrawAwarded
        if (t == 0x7038c134c2985f27bcbef1a0cbfb4ffb41706b43ce374270b2110f69961d75c4) return 14; // DeityBoonIssued
        if (t == 0xccf03fbc67d9547092fc01743ea0143d5c703aa0bc5367928464466ee19efbb8) return 15; // QuestSlotRolled
        if (t == 0x91fce5bd4cb5e16f28fea29ada453ccba81ed56d9807e0ce92355fab63a5c802) return 15; // LevelQuestRolled
        if (t == 0x9e3b05dc95a030e72f13349d9d0d55d30738bc31173eab635e177adb4257ab58) return 16; // CrapsBattleFinalized
        if (t == 0x18b4edd9851f2906b52b5436244c637341e61d563141f4337ada8fd0743bdd40) return 16; // CrapsBetSettled
        if (t == 0xc61764f5efcb47ddef0dda583d5643caa95bbe7548a4cbc040bd6c9d77f21f9c) return 16; // CrapsBattlePaid
        if (t == 0xdfe0e2d061e6cdcdc273fb0b3919a128b7be39e5b82e62f711f8529feb145b06) return 16; // CrapsHottestShooterPaid
        if (t == 0x9e4de5f8dc565a49bdf29c7f7ee2a5a4bb830c3c404b662aae89cc81daa716a1) return 16; // CrapsBonusOpened
        if (t == 0x126ed8d3def5187976a0cc9a7d1a2c4de56c4329225a45f4b23f8dfa653ae7d9) return 16; // CrapsHighRollerDayOpened
        if (t == 0x7f6b1f7aa37200a54ff3e51175b2d2753ecca411ece9a3ad59052d096cc1f469) return 16; // CrapsPassesCredited
        if (t == 0xb606c390b04ab3d721e5dd2d932dcd809f6daa30ce26948af11b4caa7b6b4395) return 16; // CrapsProgressivePaid
        if (t == 0xdccdb23238ab2997b96193e3f04c5c4828dba202095beda6305796f250f61659) return 16; // CrapsDayReserved
        if (t == 0x1de523b86d9a1c41888293cace91474ffa19630767dd0dc9b606734249eba216) return 16; // CrapsSlipPlaced
        if (t == 0x31b5f1b003a9f3adb6f674dce8b0762f39f9943cc3f3021b6463c982641dc109) return 16; // CrapsProtocolAwardSplit
        if (t == 0x4151723fe1f9ca2c478ceff77143fb03c3237546ec8b74993c98dbe3310ad6de) return 16; // CrapsCompsAccrued
        if (t == 0x297b75cdfd6bce438a218f0671abb245778e90e7158c67a4e8bceb55a989bf1d) return 16; // CrapsHighRollerPaid
        if (t == 0xfd5e705a961b05693f31069c041ceb7ce7427ef61811029bce8a71d12a93c6cc) return 16; // CrapsScheduledExpired
        if (t == 0x69e5f46f96c3f4905e5ae4826f1e6f1640cba6630ec944aa274ed8edbf871723) return 16; // CrapsDayLapsed
        if (t == 0xcde84e712fe581b1b45effa0f79ada30d04d021c7dca5a709f94b610caad9ccd) return 17; // JackpotBattleStarted
        if (t == 0x620ef6bdaf4e04f0a9fdd32a700e9b44b3da5af4e49c905a56cecde18b4453e4) return 17; // JackpotBattleEntry
        if (t == 0xba7f8e5b58bae398aef7d96e29740f2443c9f5ac5b2bd86d9a91aba9f32e2525) return 17; // JackpotSubsidyRolled
        if (t == 0x43d479acd2cac3acddce8000d9da76b56faada22843d3097216d886a121e774f) return 17; // JackpotBattleLocked
        if (t == 0x9ee40e610b6619c7bd53ceaa71c8ea90af085dad1d71f50dadd99489500c602c) return 17; // HighRollerReserveDrawn
        if (t == 0xb8344da9919caabd10dde742306a5ae5d284ca3fdb0e72a657122027415d28d9) return 17; // JackpotHighCompsAccrued
        if (t == 0xa45843fe5cf81fb3ecf6386601bb1727923f6394453e5d9c987d51e108b020ef) return 18; // CenturyRecycled
        if (t == 0x7588fbeb2d8dbc265c5ee69c25007b5b36121414e757af915fabc42c2f11d29a) return 19; // DegenesisOrderResolved
        if (t == 0xcdd307225fbb850d4868be81fb154b0c69da33547de9c397b9dbbbecefb599fc) return 19; // DegenesisBoonsRolled
        if (t == 0x576f8742253aeedd77930f606b89a9f6f5ac204807b69954438ad3b5cc9717d8) return 19; // DegenesisCohortClosed
        if (t == 0x6eb32f2012a9724bec20dafb7780fbf09bb7faf03c8bf585e2cb44f79e6ed7fa) return 19; // DegenesisCohortPriced
        if (t == 0x7c7e4a5892e1fb1206084d6535425f0cc00a1afe154b440070e24606a159dd9e) return 19; // DegenesisCohortSplit
        if (t == 0xb415c92fa834cfa7df6fed5ca2c62a8a2ad40eee722ec70ac61b8009b823ef34) return 20; // DrawClaimed
        if (t == 0x148ea035a487a31d83b53f6dc0e798a36043b8de7a3120e48a28f8bd41eb82fe) return 21; // IncineratorResolved
        if (t == 0x52daa84cc997eaf4ad4ee3a9b76fe7fffc8b4db87a91d7e529c90c8804009950) return 22; // SubDrawWon
        if (t == 0x905733e67d0b7f70f5c3debc6c5cf6d1432c29a16a3170be8c86852483060964) return 23; // PoolSkimApplied
        if (t == 0x3c6060838cc9718314f7534e4fdc0c43cd70b8da14dcb041661d5935468a1488) return 23; // PoolsSettled
        if (t == 0xf6ebc84162b8a791d3a85e92f3d00bad90b770af9bafeaa20e3b66ac48610e8d) return 24; // GameOverDrained
        if (t == 0x9f7b25190bdb09ccfc1cb6b3058333fc6d06b125525560c3940709303e9dff3a) return 24; // GameOverFinalized
        if (t == 0x558419ef5e588dbcd9f7af351d2226679aca4fdfd92ed02e4c1eecd712131e47) return 24; // DeadVrfPayoutFixed
        return 0;
    }

    function _familyMask(Ev[] memory evs) internal view returns (uint256 mask) {
        for (uint256 i; i < evs.length; ++i) {
            uint256 f = _familyOf(kindTopic[evs[i].kind]);
            if (f != 0) mask |= uint256(1) << f;
        }
    }

    // =====================================================================================
    // Reporting
    // =====================================================================================

    function notes() external view returns (string[] memory) {
        return _notes;
    }

    function seenKindCount() external view returns (uint256) {
        return seenKinds.length;
    }

    function _initDoors() internal {
        _setDoor("cf_deposit(uint256,uint256,uint256)", "uuu", 0, 3);
        _setDoor("cf_claim(uint256,uint256,uint256)", "uuu", 1, 1);
        _setDoor("cf_claimCarry(uint256,uint256,uint256)", "uuu", 2, 1);
        _setDoor("cf_setAutoRebuy(uint256,uint256,bool,uint256)", "uubu", 3, 1);
        _setDoor("cf_setTakeProfit(uint256,uint256,uint256)", "uuu", 4, 1);
        _setDoor("g_purchase(uint256,uint256,uint256,uint256,bytes32,uint8,bool,uint256)", "uuuuh1bu", 5, 1);
        _setDoor("g_redeemFlip(uint256,uint256,uint256)", "uuu", 6, 1);
        _setDoor("g_borrow(uint256,uint256,uint256)", "uuu", 7, 1);
        _setDoor("g_repay(uint256,uint256,uint256)", "uuu", 51, 1);
        _setDoor("g_claimBingo(uint256,uint256,uint24,uint8,uint32[8])", "uu31F", 9, 1);
        _setDoor("g_claimDeadVrf(uint256,uint256,uint256[])", "uuU", 10, 1);
        _setDoor("g_claimFoilMatch(uint256,uint256,uint256,uint256)", "uuuu", 11, 1);
        _setDoor("g_claimFoilMatchMany(uint256,uint256[],uint24[],uint8[])", "uUTE", 12, 1);
        _setDoor("g_claimGoldenTicket(uint256,uint256,uint24)", "uu3", 13, 1);
        _setDoor("g_claimAffiliateDgnrs(uint256,uint256)", "uu", 14, 1);
        _setDoor("g_claimAffiliateDgnrsMany(uint256,uint256[])", "uU", 15, 1);
        _setDoor("g_claimWhalePass(uint256,uint256)", "uu", 16, 1);
        _setDoor("g_claimAfkingFlip(uint256,uint256[])", "uU", 17, 1);
        _setDoor("g_withdrawAfking(uint256,uint256)", "uu", 18, 1);
        _setDoor("g_depositAfking(uint256,uint256,uint256)", "uuu", 19, 2);
        _setDoor("g_reverseFlip(uint256,uint256)", "uu", 20, 1);
        _setDoor("g_issueDeityBoon(uint256,uint256,uint256,uint8)", "uuu1", 21, 1);
        _setDoor("g_subscribe(uint256,uint256,bool,uint8,uint256,uint256)", "uub1uu", 22, 2);
        _setDoor("g_setOperatorApproval(uint256,uint256,bool)", "uub", 23, 1);
        _setDoor("g_placeDegeneretteBet(uint256,uint256,uint8,uint128,uint8,uint8,uint256)", "uu1711u", 24, 1);
        _setDoor("g_claimWinnings(uint256,uint256)", "uu", 25, 1);
        _setDoor("g_claimWinningsAmount(uint256,uint256,uint256)", "uuu", 26, 1);
        _setDoor("g_decurse(uint256,uint256)", "uu", 27, 1);
        _setDoor("g_smite(uint256,uint256,uint256)", "uuu", 28, 1);
        _setDoor("g_purchaseWhalePass(uint256,uint256,uint256,bytes32,uint256)", "uuuhu", 29, 1);
        _setDoor("g_purchaseLazyPass(uint256,uint256,bytes32,uint256)", "uuhu", 30, 1);
        _setDoor("g_purchaseDeityPass(uint256,uint256,uint8,bytes32,uint256)", "uu1hu", 31, 1);
        _setDoor("g_buyDegenesisBox(uint256,uint256,uint256,uint256)", "uuuu", 32, 1);
        _setDoor("g_claimWinningsStethFirst(uint256)", "u", 33, 1);
        _setDoor("f_transfer(uint256,uint256,uint256)", "uuu", 34, 1);
        _setDoor("f_transferFrom(uint256,uint256,uint256,uint256)", "uuuu", 35, 1);
        _setDoor("f_approve(uint256,uint256,uint256)", "uuu", 36, 1);
        _setDoor("f_decimatorBurn(uint256,uint256,uint256,uint32)", "uuu4", 37, 1);
        _setDoor("d_transfer(uint256,uint256,uint256)", "uuu", 38, 1);
        _setDoor("d_transferFrom(uint256,uint256,uint256,uint256)", "uuuu", 39, 1);
        _setDoor("d_approve(uint256,uint256,uint256)", "uuu", 40, 1);
        _setDoor("d_burn(uint256,uint256)", "uu", 41, 1);
        _setDoor("s_burn(uint256,uint256)", "uu", 42, 1);
        _setDoor("s_burnWrapped(uint256,uint256)", "uu", 43, 1);
        _setDoor("s_claimRedemption(uint256,uint256,uint32)", "uu4", 44, 1);
        _setDoor("v_burnEth(uint256,uint256)", "uu", 46, 1);
        _setDoor("v_burnCoin(uint256,uint256)", "uu", 47, 1);
        _setDoor("gn_burn(uint256,uint256)", "uu", 48, 1);
        _setDoor("gn_vote(uint256,uint8)", "u1", 49, 1);
        _setDoor("pm_placeBet(uint256,uint256,bool)", "uub", 50, 1);
        _setDoor("af_createCode(uint256,bytes32,uint8)", "uh1", 53, 1);
        _setDoor("af_referPlayer(uint256,bytes32)", "uh", 54, 1);
        _setDoor("af_claim(uint256,uint256[])", "uU", 55, 1);
        _setDoor("wx_enter(uint256,uint256)", "uu", 56, 1);
        _setDoor("wx_claim(uint256,uint24,uint32)", "u34", 57, 1);
        _setDoor("cr_setPreferredBoard(uint256,uint32)", "u4", 58, 1);
        _setDoor("cr_enterBattle(uint256,uint64,uint32,uint16)", "u642", 59, 1);
        _setDoor("cr_enterBonusBattle(uint256,uint256,uint32,uint16)", "uu42", 60, 1);
        _setDoor("cr_enterBonusDay(uint256,uint32,uint16)", "u42", 61, 1);
        _setDoor("cr_amendSlip(uint256,uint256,uint32)", "uu4", 62, 1);
        _setDoor("cr_buyFutureCrapsDays(uint256,uint24,uint8,bool,uint32)", "u31b4", 63, 1);
        _setDoor("cr_applyCrapsPasses(uint256,uint24,uint8,bool,uint32)", "u31b4", 64, 1);
        _setDoor("cr_convertNormalToHigh(uint256,uint32)", "u4", 65, 1);
        _setDoor("cr_upgradeReservedDay(uint256,uint24)", "u3", 66, 1);
        _setDoor("cr_upgradeDayWindows(uint256,uint24,uint8)", "u31", 67, 1);
        _setDoor("cr_donate(uint256,bool,uint256,uint24)", "ubu3", 68, 1);
        _setDoor("cr_createBattle(uint256,uint32,uint8,uint16,uint24,uint40,bool,uint16)", "u41235b2", 69, 1);
        _setDoor("st_transferFrom(uint256,uint256,uint256,uint256)", "uuuu", 71, 1);
        _setDoor("st_safeTransferFrom(uint256,uint256,uint256,uint256)", "uuuu", 72, 1);
        _setDoor("st_approve(uint256,uint256,uint256)", "uuu", 73, 1);
        _setDoor("st_setApprovalForAll(uint256,uint256,bool)", "uub", 74, 1);
        _setDoor("st_setSeatTraits(uint256,uint256,uint8,uint24,uint24)", "uu133", 76, 1);
        _setDoor("prog_buy(uint256,uint256,uint256)", "uuu", 77, 6);
        _setDoor("prog_bigBuy(uint256,uint256)", "uu", 78, 4);
        _setDoor("gd_borrow(uint256,uint256,uint256)", "uuu", 84, 2);
        _setDoor("gd_issueDeityBoon(uint256,uint256,uint8)", "uu1", 85, 2);
        _setDoor("gd_placeDegenerette(uint256,uint256,uint256,uint256,uint256,uint256)", "uuuuuu", 86, 4);
        _setDoor("gd_enterBonusBattle(uint256,uint256,uint256,uint256)", "uuuu", 87, 3);
        _setDoor("gd_enterBonusDay(uint256,uint256,uint256)", "uuu", 88, 3);
        _setDoor("gd_createBattle(uint256,uint256)", "uu", 89, 2);
        _setDoor("gd_enterBattle(uint256,uint256)", "uu", 90, 2);
        _setDoor("gd_amendSlip(uint256,uint256,uint256)", "uuu", 91, 2);
        _setDoor("gd_reverseFlip(uint256)", "u", 92, 3);
        _setDoor("gd_transferOwnSeat(uint256,uint256)", "uu", 93, 3);
        _setDoor("gd_claimFoilMatch(uint256,uint256,uint256,uint256)", "uuuu", 94, 3);
        _setDoor("gd_smite(uint256,uint256)", "uu", 95, 2);
        _setDoor("gd_sdgnrsBurn(uint256,uint256)", "uu", 96, 3);
        _setDoor("gd_burnWrapped(uint256,uint256)", "uu", 97, 2);
        _setDoor("gd_referPlayer(uint256,uint256)", "uu", 98, 3);
        _setDoor("gd_setOwnSeatTraits(uint256,uint8,uint24,uint24)", "u133", 100, 3);
        _setDoor("gd_buyDegenesisBox(uint256,uint256)", "uu", 103, 3);
        _setDoor("gd_claimRedemption(uint256)", "u", 104, 3);
        _setDoor("gd_decimatorBurn(uint256,uint256,uint256)", "uuu", 105, 3);
        _setDoor("gd_gnrusVote(uint256,uint256)", "uu", 106, 2);
        _setDoor("gd_gnrusBurn(uint256,uint256)", "uu", 107, 3);
        _setDoor("gd_vaultClaimStethFirst(uint256)", "u", 108, 3);
        _setDoor("gd_wwxrpEnter(uint256,uint256)", "uu", 109, 3);
        _setDoor("gd_wwxrpClaim(uint256)", "u", 110, 2);
        _setDoor("gd_claimDeadVrf(uint256)", "u", 111, 3);
        _setDoor("gd_claimBingo(uint256)", "u", 112, 2);
        _setDoor("gd_buyFoilPack(uint256)", "u", 113, 3);
        _setDoor("gd_claimGoldenTicket(uint256)", "u", 114, 2);
        _setDoor("gd_claimFoilMatchOpen(uint256)", "u", 115, 2);
        _setDoor("gd_claimFoilMatchMany(uint256,uint256,uint24,uint8)", "uu31", 116, 3);
        _setDoor("gd_claimWhalePass(uint256)", "u", 117, 2);
        _setDoor("tw_donateEth(uint256,uint256)", "uu", 8, 2);
        _consumerDoors.push(bytes4(keccak256("prog_buy(uint256,uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("prog_buy(uint256,uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("gd_placeDegenerette(uint256,uint256,uint256,uint256,uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("gd_placeDegenerette(uint256,uint256,uint256,uint256,uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("gd_wwxrpEnter(uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("cf_deposit(uint256,uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("gd_buyFoilPack(uint256)")));
        _consumerDoors.push(bytes4(keccak256("gd_decimatorBurn(uint256,uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("gd_enterBattle(uint256,uint256)")));
        _consumerDoors.push(bytes4(keccak256("gd_sdgnrsBurn(uint256,uint256)")));
        _setDoor("tw_donateSteth(uint256,uint256)", "uu", 45, 2);
    }
}

/// @title RngTwinReport -- campaign totals of the twin-world property, accumulated over runs in the
///        process environment under a suite's key prefix
library RngTwinReport {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @dev Property (t): no window changes a selection. Under RNGTWIN_STRICT=true, also no window
    ///      loses a word-dependent event or gains one before its first late door.
    function check(RngTwinHandler t) internal view {
        string memory kept = vm.envOr(t.runKey("TW_VID"), string(""));
        if (t.idDiffWindows() != 0 || bytes(kept).length != 0) {
            revert(string.concat(IDENTITY_FAILED, t.idDiffWindows() != 0 ? _detail(t.notes(), true) : kept));
        }
        if (!vm.envOr("RNGTWIN_STRICT", false)) return;
        string memory lost = vm.envOr(t.runKey("TW_VLOST"), string(""));
        string memory gained = vm.envOr(t.runKey("TW_VGAIN"), string(""));
        if (t.diffWindows() != 0) checkAmounts(t);
        if (bytes(lost).length != 0) revert(string.concat(LOST_FAILED, lost));
        if (bytes(gained).length != 0) revert(string.concat(GAINED_FAILED, gained));
    }

    /// @dev Both tiers from the handler's own counters, with no report mode: the self-tests use it.
    function checkStrict(RngTwinHandler t) internal view {
        checkIdentity(t);
        checkAmounts(t);
    }

    /// @dev Identity tier alone, from the handler's own counters.
    function checkIdentity(RngTwinHandler t) internal view {
        if (t.idDiffWindows() != 0) revert(string.concat(IDENTITY_FAILED, _detail(t.notes(), true)));
    }

    /// @dev Amount tier: every compared event in full, after the projections of the live fields.
    function checkAmounts(RngTwinHandler t) internal view {
        if (t.diffWindows() == 0) return;
        string memory detail = _detail(t.notes(), false);
        if (t.lostWindows() != 0) revert(string.concat(LOST_FAILED, detail));
        revert(string.concat(GAINED_FAILED, detail));
    }

    string private constant IDENTITY_FAILED =
        "(t) TWIN IDENTITY: a selection (winner, trait, bucket, entry, roll, tier, win flag) differs with player doors after the request";
    string private constant LOST_FAILED =
        "(t) TWIN: a word-dependent event of the door-free world changed or vanished with player doors";
    string private constant GAINED_FAILED = "(t) TWIN: an event that exists only with player doors depends on the requested word";

    /// @dev Campaign integrity, failing in every mode: a window a reverting call rolled back, a
    ///      window dropped at the mining call cap, a request that could not be fulfilled. Each is
    ///      a place a difference could go unseen.
    function integrity(string memory p) internal view {
        require(
            _get(p, "TW_ROLLED_BACK") == 0,
            string.concat(
                "(t) TWIN: a window was rolled back by a reverting handler call",
                vm.envOr(string.concat(p, "TW_ROLLED_NOTE"), string(""))
            )
        );
        require(_get(p, "TW_CAPPED") == 0, "(t) TWIN: a window hit the mining call cap and was not compared");
        require(_get(p, "TW_UNFULFILLED") == 0, "(t) TWIN: a request could not be fulfilled");
    }

    /// @dev Non-vacuity floors of one suite, evaluated from run `runs` of the accumulated campaign
    ///      (the suite's CI run count, so the end of every CI campaign evaluates them).
    struct Floors {
        uint256 runs;
        uint256 windows;
        uint256 doorsBefore;
        uint256 doorsAfter;
        uint256 doorsMid;
        uint256 twinnedPct;
        uint256 claims;
        uint256 families;
        uint256 familyWindows;
    }

    function floors(string memory p, Floors memory f) internal view {
        if (_get(p, "TW_RUNS") < f.runs) return;
        require(_get(p, "TW_COMPARED") >= f.windows, "vacuous: too few windows compared");
        require(_get(p, "TW_WINS_D1") >= f.doorsBefore, "vacuous: too few windows with a door landed before the fulfilment");
        require(
            _get(p, "TW_WINS_D2") >= f.doorsAfter,
            "vacuous: too few windows with a door landed between fulfilment and first mining call"
        );
        require(
            _get(p, "TW_MID_WINDOWS") >= f.doorsMid,
            "vacuous: too few windows with a door landed while the session was published and not complete"
        );
        require(
            _get(p, "TW_WINDOWS") * 100 >= f.twinnedPct * (_get(p, "TW_WINDOWS") + _get(p, "TW_PLAIN")),
            "vacuous: too small a share of the requests was twinned"
        );
        require(_get(p, "TW_CLAIMS") >= f.claims, "vacuous: too few claim records compared");
        require(_get(p, "TW_ID_WD") != 0, "vacuous: no identity record depended on the word");
        for (uint256 fam = 1; fam < 25; ++fam) {
            if (f.families & (uint256(1) << fam) == 0) continue;
            require(
                _get(p, string.concat("TW_FV_", vm.toString(fam))) >= f.familyWindows,
                string.concat("vacuous: too few word-varied windows of family ", vm.toString(fam))
            );
        }
    }

    /// @dev The notes of one tier. Identity notes start "TWINW IDENTITY" / "TWINE id-"; soft and
    ///      live notes ("TWINW SOFT", "TWINE soft-", "TWINW LIVE", "TWINE live-") are
    ///      informational and stay out of both reasons.
    function _detail(string[] memory n, bool identity) internal view returns (string memory detail) {
        uint256 taken;
        uint256 cap = vm.envOr("RNGTWIN_DUMP", false) ? 60 : 20;
        for (uint256 i; i < n.length && taken < cap; ++i) {
            bytes memory b = bytes(n[i]);
            if (b.length < 8) continue;
            bool isId = b[6] == "I" || (b[6] == "i" && b[7] == "d");
            bool soft = b[6] == "S" || b[6] == "s";
            bool live = (b[6] == "L" && b[7] == "I") || (b[6] == "l" && b[7] == "i");
            if (isId != identity || soft || live) continue;
            detail = string.concat(detail, " || ", n[i]);
            ++taken;
        }
    }

    function _add(string memory p, string memory k, uint256 v) internal {
        if (v == 0) return;
        string memory key = string.concat(p, k);
        vm.setEnv(key, vm.toString(vm.envOr(key, uint256(0)) + v));
    }

    function _get(string memory p, string memory k) private view returns (uint256) {
        return vm.envOr(string.concat(p, k), uint256(0));
    }

    function accumulate(RngTwinHandler t, string memory p) internal {
        _add(p, "TW_RUNS", 1);
        _add(p, "TW_WINDOWS", t.windows());
        _add(p, "TW_COMPARED", t.compared());
        _add(p, "TW_PLAIN", t.plainDrains());
        _add(p, "TW_UNFULFILLED", t.unfulfilled());
        _add(p, "TW_CAPPED", t.cappedWindows());
        _add(p, "TW_TRUNCATED", t.truncatedWindows());
        _add(p, "TW_DEADLINE", t.deadlineWindows());
        _add(p, "TW_TERMINAL", t.terminalWindows());
        _add(p, "TW_DOOR_REQ", t.doorRequests());
        _add(p, "TW_LATE", t.lateWindows());
        _add(p, "TW_DONATION", t.donationWindows());
        _add(p, "TW_WINS_D1", t.winsD1());
        _add(p, "TW_WINS_D2", t.winsD2());
        _add(p, "TW_WINS_LATE", t.winsLate());
        _add(p, "TW_WINS_NODOOR", t.winsNoDoor());
        _add(p, "TW_MID_WINDOWS", t.midWindows());
        for (uint256 a = 4; a < 14; ++a) _add(p, string.concat("TW_MIDAT_", vm.toString(a)), t.midLandedAt(a));
        _add(p, "TW_GAS_RETRIES", t.gasRetries());
        _add(p, "TW_GAS_OVERCAP", t.gasOverCap());
        _add(p, "TW_CLAIMS", t.claimsCompared());
        _add(p, "TW_FLIP_EXPIRY", t.bystanderFlipExpiries());
        _add(p, "TW_PACK_PROBE_OFF", t.packProbeOffWindows());
        _add(p, "TW_REQ_LIVE", t.reqLiveWindows());
        _add(p, "TW_QUEST_DAYS", t.questDayWindows());
        _add(p, "TW_PROBED", t.probedWindows());
        _add(p, "TW_DRAW_CLAIMS", t.drawClaimsCompared());
        _add(p, "TW_EVENTS", t.eventsCompared());
        _add(p, "TW_WD_EVENTS", t.wdEventsCompared());
        _add(p, "TW_EXTRA_EVENTS", t.extraEvents());
        _add(p, "TW_DIFF_WINDOWS", t.diffWindows());
        _add(p, "TW_WD_PAIR_EVENTS", t.wdPairEvents());
        _add(p, "TW_ID_EVENTS", t.idEventsCompared());
        _add(p, "TW_ID_WD", t.idWdEvents());
        _add(p, "TW_ID_WINDOWS", t.idDiffWindows());
        _add(p, "TW_ID_LOST", t.idLostEvents());
        _add(p, "TW_ID_GAINED", t.idGainedEvents());
        _add(p, "TW_SOFT_EVENTS", t.softEvents());
        _add(p, "TW_SOFT_TOPIC_EVENTS", t.softTopicEvents());
        _add(p, "TW_LIVE_EVENTS", t.liveEvents());
        _add(p, "TW_LOAN_DIFF", t.loanDiffWindows());
        _add(p, "TW_PROTO_BUY", t.protoBuyWindows());
        _add(p, "TW_LIMITED", t.limitedBoxes());
        _add(p, "TW_LIMIT_SPLIT", t.limitSplitWindows());
        _add(p, "TW_LOST_WINDOWS", t.lostWindows());
        _add(p, "TW_LOST_EVENTS", t.lostEvents());
        _add(p, "TW_GAINED_WINDOWS", t.gainedWindows());
        _add(p, "TW_GAINED_EVENTS", t.gainedEvents());
        _add(p, "TW_LATE_GAINED_WINDOWS", t.lateGainedWindows());
        _add(p, "TW_LATE_GAINED_EVENTS", t.lateGainedEvents());
        if (t.diffWindows() != 0) _add(p, "TW_DIFF_RUNS", 1);
        for (uint256 id; id < 118; ++id) {
            string memory k = vm.toString(id);
            _add(p, string.concat("TW_L1_", k), t.landedD1(id));
            _add(p, string.concat("TW_L2_", k), t.landedD2(id));
            _add(p, string.concat("TW_L3_", k), t.landedLate(id));
        }
        for (uint256 f = 1; f < 25; ++f) {
            string memory k = vm.toString(f);
            _add(p, string.concat("TW_FW_", k), t.famWindows(f));
            _add(p, string.concat("TW_FV_", k), t.famWd(f));
            _add(p, string.concat("TW_F1_", k), t.famD1(f));
            _add(p, string.concat("TW_F2_", k), t.famD2(f));
            _add(p, string.concat("TW_F3_", k), t.famLate(f));
            _add(p, string.concat("TW_FE_", k), t.famEvents(f));
            _add(p, string.concat("TW_FI_", k), t.famIdEvents(f));
        }
        string memory listKey = string.concat(p, "TW_KINDS");
        string memory list = vm.envOr(listKey, string(""));
        uint256 n = t.seenKindCount();
        for (uint256 i; i < n; ++i) {
            bytes32 kind = t.seenKinds(i);
            string memory id = string.concat(vm.toString(t.kindEmitter(kind)), "_", vm.toString(t.kindTopic(kind)));
            if (vm.envOr(string.concat(p, "TW_KSEEN_", id), uint256(0)) == 0) {
                list = string.concat(list, " ", id);
                _add(p, string.concat("TW_KSEEN_", id), 1);
            }
            _add(p, string.concat("TW_KWIN_", id), t.kindWindows(kind));
            _add(p, string.concat("TW_KWDW_", id), t.kindWdWindows(kind));
            _add(p, string.concat("TW_KEV_", id), t.kindEvents(kind));
            _add(p, string.concat("TW_KLOST_", id), t.lostOf(kind));
            _add(p, string.concat("TW_KGAIN_", id), t.gainedOf(kind));
            _add(p, string.concat("TW_KLGAIN_", id), t.lateGainedOf(kind));
            _add(p, string.concat("TW_KSOFT_", id), t.softOf(kind));
            _add(p, string.concat("TW_KSOFTT_", id), t.softTopicOf(kind));
            _add(p, string.concat("TW_KLIVE_", id), t.liveOf(kind));
        }
        vm.setEnv(listKey, list);
        string[] memory notes = t.notes();
        string memory nk = string.concat(p, "TW_NOTES");
        uint256 have = _get(p, "TW_NOTE_COUNT");
        string memory acc = vm.envOr(nk, string(""));
        for (uint256 i; i < notes.length && have < 1200; ++i) {
            acc = string.concat(acc, "|", notes[i]);
            ++have;
        }
        vm.setEnv(nk, acc);
        vm.setEnv(string.concat(p, "TW_NOTE_COUNT"), vm.toString(have));
    }

    function print(RngTwinHandler t, string memory p) internal view {
        console.log("TWIN_REPORT runs", _get(p, "TW_RUNS"));
        console.log("TWIN_REPORT windows (requests twinned)", _get(p, "TW_WINDOWS"));
        console.log("TWIN_REPORT windows compared", _get(p, "TW_COMPARED"));
        console.log("TWIN_REPORT requests drained with no door (chain sample)", _get(p, "TW_PLAIN"));
        console.log("TWIN_REPORT requests whose fulfilment failed", _get(p, "TW_UNFULFILLED"));
        console.log("TWIN_REPORT windows hitting the mining call cap", _get(p, "TW_CAPPED"));
        console.log("TWIN_REPORT windows compared on fewer phases than planned", _get(p, "TW_TRUNCATED"));
        console.log(
            "TWIN_REPORT windows compared up to a purchase deadline that the doors' orders met",
            _get(p, "TW_DEADLINE")
        );
        console.log("TWIN_REPORT terminal windows", _get(p, "TW_TERMINAL"));
        console.log("TWIN_REPORT requests sent by a door inside a window", _get(p, "TW_DOOR_REQ"));
        console.log("TWIN_REPORT windows with a door landed before the fulfilment", _get(p, "TW_WINS_D1"));
        console.log("TWIN_REPORT windows with a door landed between fulfilment and first mining call", _get(p, "TW_WINS_D2"));
        console.log("TWIN_REPORT windows with a door landed between mining calls or before a later phase", _get(p, "TW_WINS_LATE"));
        console.log("TWIN_REPORT windows with no door landed", _get(p, "TW_WINS_NODOOR"));
        console.log(
            "TWIN_REPORT windows with a door landed while the session was published and not complete",
            _get(p, "TW_MID_WINDOWS")
        );
        for (uint256 a = 4; a < 14; ++a) {
            console.log(string.concat(
                "TWIN_MID nextMinerAction=", vm.toString(a), " doorsLanded=",
                vm.toString(_get(p, string.concat("TW_MIDAT_", vm.toString(a))))
            ));
        }
        console.log(string.concat(
            "TWIN_PROFILE ms worldsA=", vm.toString(_get(p, "TW_MS_A")), " worldsB=", vm.toString(_get(p, "TW_MS_B")),
            " doors=", vm.toString(_get(p, "TW_MS_DOORS")), " probes=", vm.toString(_get(p, "TW_MS_PROBES")),
            " compare=", vm.toString(_get(p, "TW_MS_COMPARE"))
        ));
        console.log("TWIN_REPORT largest window, gas in millions (per-call limit 100,000)", _get(p, "TW_GAS_MAX_WINDOW"));
        console.log("TWIN_REPORT mining calls that needed the per-transaction gas cap", _get(p, "TW_GAS_RETRIES"));
        console.log("TWIN_REPORT mining calls that needed more than the cap", _get(p, "TW_GAS_OVERCAP"));
        console.log("TWIN_REPORT claim records in A(W) compared (all claim kinds)", _get(p, "TW_CLAIMS"));
        console.log("TWIN_REPORT windows rolled back by a reverting call", _get(p, "TW_ROLLED_BACK"));
        console.log("TWIN_REPORT bystander coinflip wins aged out of the 90-day claim window", _get(p, "TW_FLIP_EXPIRY"));
        console.log(
            "TWIN_REPORT windows whose worlds rolled quests for other days with doors (same request state; counted in the next line too)",
            _get(p, "TW_QUEST_DAYS")
        );
        console.log(
            "TWIN_REPORT windows whose next request found another state with doors (identity tier only, quest rolls left out)",
            _get(p, "TW_REQ_LIVE")
        );
        console.log(
            "TWIN_REPORT windows whose pack claims were left out (a world had no boundary with the daily lock released)",
            _get(p, "TW_PACK_PROBE_OFF")
        );
        console.log("TWIN_REPORT windows whose claim record was compared", _get(p, "TW_PROBED"));
        console.log("TWIN_REPORT WWXRP draw claims in A(W) compared", _get(p, "TW_DRAW_CLAIMS"));
        console.log("TWIN_REPORT windows planned with late doors", _get(p, "TW_LATE"));
        console.log("TWIN_REPORT windows with a donation landed", _get(p, "TW_DONATION"));
        console.log("TWIN_REPORT A(W) events compared (all kinds)", _get(p, "TW_EVENTS"));
        console.log("TWIN_REPORT A(W) events compared (kinds word-dependent in the campaign)", _get(p, "TW_WD_EVENTS"));
        console.log("TWIN_REPORT word-dependent events (in one of A(W), A(W') only)", _get(p, "TW_WD_PAIR_EVENTS"));
        console.log("TWIN_REPORT B(W) events not in A(W) (door-created or door-changed)", _get(p, "TW_EXTRA_EVENTS"));
        console.log(
            "TWIN_REPORT soft: door-changed A events of word-dependent kinds, same under both words",
            _get(p, "TW_SOFT_EVENTS")
        );
        console.log(
            "TWIN_REPORT soft: of those, with no B event of the same kind and topics", _get(p, "TW_SOFT_TOPIC_EVENTS")
        );
        console.log(
            "TWIN_REPORT events live by ruling that differ with doors (quest rolls, settled flips, loan payee; apart)",
            _get(p, "TW_LIVE_EVENTS")
        );
        console.log("TWIN_REPORT windows where a door changed a loan settlement", _get(p, "TW_LOAN_DIFF"));
        console.log("TWIN_REPORT windows where the worlds differ in the sDGNRS pass purchase", _get(p, "TW_PROTO_BUY"));
        console.log("TWIN_REPORT boxes above the ticket limit in A(W)", _get(p, "TW_LIMITED"));
        console.log("TWIN_REPORT windows where doors moved a box over the ticket limit", _get(p, "TW_LIMIT_SPLIT"));
        console.log("TWIN_REPORT identity tier: A(W) identity records compared", _get(p, "TW_ID_EVENTS"));
        console.log("TWIN_REPORT identity tier: records that depend on the word", _get(p, "TW_ID_WD"));
        console.log("TWIN_REPORT IDENTITY windows with differences", _get(p, "TW_ID_WINDOWS"));
        console.log("TWIN_REPORT identity tier: lost records", _get(p, "TW_ID_LOST"));
        console.log("TWIN_REPORT identity tier: gained records", _get(p, "TW_ID_GAINED"));
        console.log("TWIN_REPORT STRICT windows with differences", _get(p, "TW_DIFF_WINDOWS"));
        console.log("TWIN_REPORT STRICT runs with differences", _get(p, "TW_DIFF_RUNS"));
        console.log("TWIN_REPORT lost: windows", _get(p, "TW_LOST_WINDOWS"));
        console.log("TWIN_REPORT lost: events", _get(p, "TW_LOST_EVENTS"));
        console.log("TWIN_REPORT gained before any late door: windows", _get(p, "TW_GAINED_WINDOWS"));
        console.log("TWIN_REPORT gained before any late door: events", _get(p, "TW_GAINED_EVENTS"));
        console.log("TWIN_REPORT gained after a late door (reported apart): windows", _get(p, "TW_LATE_GAINED_WINDOWS"));
        console.log("TWIN_REPORT gained after a late door (reported apart): events", _get(p, "TW_LATE_GAINED_EVENTS"));
        for (uint256 id; id < 118; ++id) {
            string memory k = vm.toString(id);
            uint256 a = _get(p, string.concat("TW_L1_", k));
            uint256 b = _get(p, string.concat("TW_L2_", k));
            uint256 c = _get(p, string.concat("TW_L3_", k));
            if (a + b + c == 0) continue;
            console.log(string.concat(
                "TWIN_LANDED ", t.actionName(id), " req->fulfil=", vm.toString(a), " fulfil->mine=", vm.toString(b),
                " later=", vm.toString(c)
            ));
        }
        for (uint256 f = 1; f < 25; ++f) {
            string memory k = vm.toString(f);
            console.log(string.concat(
                "TWIN_FAMILY ", k, " windows=", vm.toString(_get(p, string.concat("TW_FW_", k))),
                " wordVaried=", vm.toString(_get(p, string.concat("TW_FV_", k))),
                " doorsBeforeFulfil=", vm.toString(_get(p, string.concat("TW_F1_", k))),
                " doorsFulfilToMine=", vm.toString(_get(p, string.concat("TW_F2_", k))),
                " doorsLater=", vm.toString(_get(p, string.concat("TW_F3_", k))),
                " events=", vm.toString(_get(p, string.concat("TW_FE_", k))),
                " identityWordVaried=", vm.toString(_get(p, string.concat("TW_FI_", k)))
            ));
        }
        string[] memory ids = vm.split(vm.envOr(string.concat(p, "TW_KINDS"), string("")), " ");
        for (uint256 i; i < ids.length; ++i) {
            if (bytes(ids[i]).length == 0) continue;
            console.log(string.concat(
                "TWIN_KIND ", ids[i],
                " wd=", vm.toString(_get(p, string.concat("TW_WD_", ids[i])) != 0 ? 1 : 0),
                " windows=", vm.toString(_get(p, string.concat("TW_KWIN_", ids[i]))),
                " wordVaried=", vm.toString(_get(p, string.concat("TW_KWDW_", ids[i]))),
                " events=", vm.toString(_get(p, string.concat("TW_KEV_", ids[i]))),
                " lost=", vm.toString(_get(p, string.concat("TW_KLOST_", ids[i]))),
                " gained=", vm.toString(_get(p, string.concat("TW_KGAIN_", ids[i]))),
                " lateGained=", vm.toString(_get(p, string.concat("TW_KLGAIN_", ids[i]))),
                " soft=", vm.toString(_get(p, string.concat("TW_KSOFT_", ids[i]))),
                " softTopic=", vm.toString(_get(p, string.concat("TW_KSOFTT_", ids[i]))),
                " live=", vm.toString(_get(p, string.concat("TW_KLIVE_", ids[i])))
            ));
        }
        string[] memory notes = vm.split(vm.envOr(string.concat(p, "TW_NOTES"), string("")), "|");
        for (uint256 i; i < notes.length; ++i) if (bytes(notes[i]).length != 0) console.log(notes[i]);
    }
}
