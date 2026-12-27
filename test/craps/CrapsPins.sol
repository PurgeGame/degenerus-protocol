// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsViews} from "./CrapsViews.sol";
import {ProfileModules} from "../helpers/ProfileModules.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameTimeLib} from "../../contracts/libraries/GameTimeLib.sol";
import {Craps} from "../../contracts/Craps.sol";
import {CrapsBattle} from "../../contracts/CrapsBattle.sol";
import {JackpotBattle} from "../../contracts/JackpotBattle.sol";
import {CrapsEngine} from "../../contracts/CrapsEngine.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {GameSlots, GameSlotKeys} from "../helpers/GameSlots.sol";

/// @dev A day word whose high draw lands on `want`. Searched rather than named: the derivation
///      is a hash, so a literal would be a magic number nobody could check. `tag` keeps each
///      suite's words its own.
function highDrawWord(CrapsViews table, string memory tag, uint256 want) view returns (uint256) {
    for (uint256 i = 1; i < 500; ++i) {
        uint256 w = uint256(keccak256(abi.encode(tag, i)));
        if (table.highMultOfWord(w) == want) return w;
    }
    revert("no word draws that multiple");
}

/// @dev The two things craps reads out of the live game: the raw lootbox-RNG slots and the
///      player's mint history. One double serves both because production reads both from the
///      single `ContractAddresses.GAME` pin.
contract MockGame {
    mapping(bytes32 => bytes32) public slots;
    uint24 public level;
    function currentLvl() external view returns (uint24) { return level; }
    mapping(address => uint256) private mintHistory;
    mapping(address => bool) private hasMintHistory;
    function setLevel(uint24 value) external { level = value; }
    function setMintHistory(address player, uint256 value) external { mintHistory[player] = value; hasMintHistory[player] = true; }
    mapping(uint32 => uint256) private accountMintHistory;
    mapping(uint32 => bool) private hasAccountMintHistory;
    function setMintHistoryById(uint32 id, uint256 value) external { accountMintHistory[id] = value; hasAccountMintHistory[id] = true; }
    // Existing economic fixtures model qualified players; newcomer tests explicitly write zero.
    function mintPackedOfId_g5372(uint32 id) external view returns (uint256) {
        if (hasAccountMintHistory[id]) return accountMintHistory[id];
        address player = ownerOfId[id];
        return hasMintHistory[player] ? mintHistory[player] : uint256(3) << 24;
    }
    bool public rngLocked;

    uint8 private consumerStageOverride;
    function setRngConsumerStage(uint8 stage) external { consumerStageOverride = stage + 1; }
    function rngConsumerStage_g379() external view returns (uint8) {
        if (rngLocked) return 0;
        if (consumerStageOverride != 0) return consumerStageOverride - 1;
        uint256 read = ((uint256(slots[bytes32(0)]) >> 252) & 1) ^ 1;
        if (uint256(slots[bytes32(GameSlots.LOOTBOX_RNG_PACKED)]) & (uint256(1) << (250 + read)) != 0) {
            return uint256(slots[bytes32(0)]) & (uint256(1) << 255) != 0 ? 6 : 0;
        }
        return 7;
    }

    function setRngLocked(bool locked) external {
        rngLocked = locked;
        uint256 header = uint256(slots[bytes32(0)]);
        slots[bytes32(0)] = bytes32((header & ~(uint256(0xff) << 152)) | (locked ? uint256(1) << 152 : 0));
    }

    function set(bytes32 slot, bytes32 value) external {
        slots[slot] = value;
    }

    function setCrapsRngPending_g1406(uint48 index, bool pending) external {
        bytes32 root = bytes32(GameSlots.LOOTBOX_RNG_PACKED);
        uint256 packed = uint256(slots[root]);
        uint256 mask = uint256(1) << (250 + (index & 1));
        slots[root] = bytes32(pending ? packed | mask : packed & ~mask);
    }

    /// @dev Stable wallet IDs. By default every contact is an existing Game player and gets an ID;
    ///      strict mode applies the Game's rule (the first paying contact allocates, a non-paying
    ///      contact returns the existing ID or zero).
    mapping(address => uint32) public walletIdOf_g3120;
    function walletIdRoot() external pure returns (uint256 root) { assembly { root := walletIdOf_g3120.slot } }
    /// @dev The reverse direction, also mirrored into the wallet-table slots `extsload` serves, so
    ///      `WalletTableLib.ownerOf` resolves a mock ID exactly as it resolves a Game ID.
    mapping(uint32 => address) public ownerOfId;
    uint32 public walletCount;
    bool public strictWalletIds;

    function setStrictWalletIds(bool on) external { strictWalletIds = on; }

    function registerWallet_g9539(address owner, bool allocate) external returns (uint32 id) {
        id = walletIdOf_g3120[owner];
        if (id == 0 && (allocate || !strictWalletIds)) {
            id = ++walletCount;
            walletIdOf_g3120[owner] = id;
            ownerOfId[id] = owner;
            slots[GameSlotKeys.walletElement(id)] = bytes32(uint256(uint160(owner)));
            // Mirror the Game's address-to-ID word, which the table reads through extsload.
            slots[GameSlotKeys.walletId(owner)] = bytes32(uint256(id));
        }
    }

    /// @dev Owner lane (acquired ID => lender ID; 0 for an ordinary account) and per-ID operator
    ///      approvals, mirroring the Game's account rule for `resolveAccount`.
    mapping(uint32 => uint32) public lenderOf;
    mapping(uint32 => mapping(address => bool)) public operatorApproved;

    error E();

    /// @dev Allocate the next ID as an account acquired by `lenderId`: the lender owns it and
    ///      the former key is dropped.
    function registerAcquired(uint32 lenderId) external returns (uint32 id) {
        id = ++walletCount;
        lenderOf[id] = lenderId;
        slots[GameSlotKeys.walletElement(id)] = bytes32(uint256(lenderId) << 160);
    }

    function setOperatorApproval(uint32 id, address operator, bool approved) external {
        operatorApproved[id][operator] = approved;
    }

    /// @dev The Game's account resolution: key, payee (the lender's key for an acquired account) and whether
    ///      `caller` is the payee or an operator approved for `id`. Reverts `E` for 0 or unallocated.
    function resolveAccount_g7029(uint32 id, address caller)
        external
        view
        returns (address key, address payee, bool authorized)
    {
        if (id == 0 || id > walletCount) revert E();
        uint32 lender = lenderOf[id];
        key = lender == 0 ? ownerOfId[id] : address(0);
        payee = lender == 0 ? key : ownerOfId[lender];
        authorized = lender == 0 ? (payee == caller || operatorApproved[id][caller]) : payee == caller;
    }


    /// @dev Ordinary-operation table double: each advanced fixture reset represents one
    ///      served request. Production pause/delay behavior is exercised against the real Game.
    function extsload_g2807007(bytes32 slot) external view returns (bytes32) {
        uint256 value = uint256(slots[slot]);
        uint24 day = GameTimeLib.currentDayIndex();
        if (slot == bytes32(0)) value = (value & ~(uint256(0xffffff) << 24)) | (uint256(day) << 24);
        if (slot == bytes32(GameSlots.LAST_DAILY_REQUEST_WALL_DAY)) value = (value & ~(uint256(0xffffff) << 216)) | (uint256(day) << 216);
        return bytes32(value);
    }
    function currentDayView_g542950() external view returns (uint24) { return GameTimeLib.currentDayIndex(); }
    function dailyScheduleOpen_g214() external view returns (bool) {
        return uint256(slots[bytes32(0)]) & (uint256(1) << 253) == 0;
    }

    /// @dev Stands in for the ordinary RNG request mineFlip makes (daily or mid-day): it seals the
    ///      write buffer the shut windows bound to. Counted, and the packed index advances the way
    ///      the protocol's does — the request fulfils into the buffer it was sent at and new
    ///      commitments queue in the other — so a fixture that arms twice binds two tables. The
    ///      table itself never calls this; the word is still landed by hand.
    uint256 public rngRequests;

    function requestRng() external {
        uint256 state = uint256(slots[bytes32(0)]);
        uint256 read = ((state >> 252) & 1) ^ 1;
        if (uint256(slots[bytes32(GameSlots.LOOTBOX_RNG_PACKED)]) & (uint256(1) << (250 + read)) != 0) return;
        ++rngRequests;
        state ^= uint256(1) << 252;
        state &= ~(uint256(1) << 255);
        slots[bytes32(0)] = bytes32(state);
        slots[bytes32(uint256(3))] = bytes32(uint256(1));
    }
}

/// @dev Stands in for FLIP's two authorized sinks, recording what the table burns and mints.
contract MockFlip {
    mapping(address => uint256) public burned;
    mapping(address => uint256) public minted;
    uint256 public totalMinted;
    uint256 public totalBurned;
    /// @dev Standing in for a reserve that cannot cover a burn: the real `burnCoin` reverts when
    ///      the target's balance and coinflip backing together fall short.
    mapping(address => bool) public burnRefused;

    error MockBurnRefused();

    function setBurnRefused(address target, bool refused) external {
        burnRefused[target] = refused;
    }

    function burnCoin_g27673(address target, uint256 amount) external {
        if (burnRefused[target]) revert MockBurnRefused();
        burned[target] += amount;
        totalBurned += amount;
    }

    function mintForGame_g152734(address to, uint256 amount) external {
        minted[to] += amount;
        totalMinted += amount;
    }

    /// @dev The paid-craps lane. The price arrives with its action flags in the LOW BYTE, so the
    ///      untagged gross is what gets recorded — burn totals stay comparable with `burnCoin`.
    ///      Returns the boon mask a test armed, and clears it: the real lane spends the Game's
    ///      boon lane on the first burn, so a second burn in the same transaction comes back empty.
    uint8 public nextBoonMask;
    uint8 public lastCrapsFlags;
    uint256 public crapsBurns;

    function setNextBoonMask(uint8 mask) external {
        nextBoonMask = mask;
    }

    /// @dev The comp lane, mirrored: a comp-flagged burn charges the lane and touches no wallet;
    ///      the table's finalization feeds it. Lane and accrual count share one slot, and the pins
    ///      open the lane on a wei, so an accrual costs what it costs in real FLIP — a warm write
    ///      to a slot that is already nonzero — rather than two fresh slots.
    uint128 public compLane;
    uint128 public compAccruals;
    uint256 public compSpent;
    mapping(address => uint256) public compFor;

    error MockCompLaneShort();

    function creditCrapsComps_g37225(uint256 amount) external {
        compLane += uint128(amount);
        ++compAccruals;
    }

    function setCompLane(uint256 amount) external {
        compLane = uint128(amount);
    }

    /// @dev The wallet ID the table passed with the last paid burn.
    uint32 public lastCrapsId;

    function burnCoinForCraps_g292454(address target, uint32 id, uint256 grossAndFlags) external returns (uint8 mask) {
        if (burnRefused[target]) revert MockBurnRefused();
        uint256 gross = grossAndFlags >> 8;
        lastCrapsFlags = uint8(grossAndFlags);
        if (grossAndFlags & 0x10 != 0) {
            if (gross > compLane) revert MockCompLaneShort();
            compLane -= uint128(gross);
            compSpent += gross;
            compFor[target] += gross;
            ++crapsBurns;
            return 0;
        }
        burned[target] += gross;
        totalBurned += gross;
        ++crapsBurns;
        lastCrapsId = id;
        mask = nextBoonMask;
        nextBoonMask = 0;
        // The table does not write to the quest ledger itself: the burn lane reports the action,
        // so the mock forwards it the same way real FLIP does.
        if (lastCrapsFlags != 0) MockQuests(ContractAddresses.QUESTS).recordCrapsAction_g14623(id, lastCrapsFlags);
    }
}

/// @dev Records rakeback comps arriving through the flip-creditors lane. Credits arrive by wallet
///      ID, as on the real Coinflip; `staked` reads them back by the ID's account key (the mock
///      Game's wallet table), and `stakedById` by the ID itself.
contract MockCoinflip {
    mapping(address => uint256) public staked;
    mapping(uint32 => uint256) public stakedById;
    uint256 public credits;
    uint256 public totalCredited;

    function creditFlip_g317(uint32 id, uint256 amount) external {
        if (id != 0 && amount != 0) _credit(id, amount);
    }

    /// @dev The batched lane a settle walk pays through: one call for a whole field. Mirrors the
    ///      real Coinflip, ID 0 and zero-amount legs skipped.
    function creditFlipBatch(uint32[] calldata ids, uint256[] calldata amounts) external {
        for (uint256 i = 0; i < ids.length; ++i) {
            if (ids[i] != 0 && amounts[i] != 0) _credit(ids[i], amounts[i]);
        }
    }

    /// @dev THE BIGGEST DICE RUN's own door: counts every call, and ratchets the mark on a strict
    ///      improvement at or above the 100x floor. No record share is paid.
    uint256 public biggestDiceRunEver;
    uint256 public diceRunArms;

    function armDiceRunRecord(uint32, uint256 candidate) external returns (uint256) {
        ++diceRunArms;
        if (candidate >= 1_000_000 && candidate > biggestDiceRunEver) biggestDiceRunEver = candidate;
        return 0;
    }

    function _credit(uint32 id, uint256 amount) private {
        staked[MockGame(ContractAddresses.GAME).ownerOfId(id)] += amount;
        stakedById[id] += amount;
        totalCredited += amount;
        ++credits;
    }
}

/// @title CrapsPins
/// @notice Installs the three protocol doubles AT the addresses production actually reads.
///
/// @dev The craps contracts resolve `ContractAddresses.GAME` / `.COIN` / `.COINFLIP` as
///      compile-time constants and call them directly — there is no virtual seam to override,
///      because a seam that exists only so a test can subclass it is production bytecode paid for
///      by every player. So the doubles are moved TO the pins instead of the pins being pointed at
///      the doubles.
///
///      `vm.etch` copies runtime code only, never storage. That is exactly the shape we want: each
///      double starts with empty storage at the pinned address, and because every setter and getter
///      below is invoked THROUGH that address, its writes and reads land in that address's storage.
///      (Immutables would not survive the copy — none of these doubles has any.)
/// @dev The vault, reduced to the one thing craps asks of it: whether an account holds the
///      majority. That answer is the whole authority behind the battle-creator roll.
contract MockVault {
    mapping(address => bool) internal _owners;

    function setOwner(address account, bool ok) external {
        _owners[account] = ok;
    }

    function isVaultOwner(address account) external view returns (bool) {
        return _owners[account];
    }
}

/// @dev The quest ledger, reduced to the one thing craps writes into it: the whole-day ticket's
///      streak credit. Records the calls so a suite can prove the cadence rather than the amount.
contract MockQuests {
    mapping(address => uint256) public streakAwarded;
    mapping(address => uint256) public streakCalls;
    uint24 public lastDay;

    /// @dev The combined craps report FLIP now makes. Bit 2 is the normal day-kept credit and bit 3
    ///      the high one, carrying the same +1/+5 the real ledger applies, so a suite still proves
    ///      the streak cadence through the path the table actually drives.
    function recordCrapsAction_g14623(uint32 id, uint8 actionFlags) external {
        address player = MockGame(ContractAddresses.GAME).ownerOfId(id);
        if (actionFlags & 0xC != 0) {
            streakAwarded[player] += (actionFlags & 0x8) != 0 ? 5 : 1;
            ++streakCalls[player];
            // The real ledger reads the clock itself rather than being told the day, so the mock
            // does too — same library, same boundary.
            lastDay = GameTimeLib.currentDayIndex();
        }
    }
}

// Coinflip and Quests share the production host. Both interfaces
// must be installed together; etching the second mock over the first loses selectors.
contract MockCoinflipQuests is MockCoinflip, MockQuests {}

abstract contract CrapsPins is Test {
    function _startDailyBattle(CrapsViews table, uint24 requestDay, uint256 word, uint256 added) internal {
        JackpotBattle api = JackpotBattle(address(table));
        // Level 2 prices at 0.01 ETH, so a pool of `added * 1 ether / 500` locks exactly `added` (floor 50,000).
        vm.prank(ContractAddresses.GAME); api.lockJackpotBattle(requestDay, added * 1 ether / 500, 2);
        uint256[] memory empty = new uint256[](0);
        vm.startPrank(ContractAddresses.GAME);
        api.prepareJackpotBattle(7, word);
        api.appendJackpotBattle(empty, 0, true);
        vm.stopPrank();
    }

    /// @dev mineFlip's Craps read stage, isolated: the read-cohort worker, called as the Game (it is
    ///      Game-only), on the cohort `index`, with all the gas this frame has.
    function _readWork(CrapsViews c, uint48 index) internal returns (MineFlipGas.Result memory) {
        vm.prank(ContractAddresses.GAME);
        return JackpotBattle(address(c)).runCrapsReadWork(index, gasleft());
    }

    /// @dev mineFlip's Maintenance stage, isolated: the scheduled-cursor worker, called as the Game.
    function _maintain(CrapsViews c) internal returns (MineFlipGas.Result memory) {
        vm.prank(ContractAddresses.GAME);
        return JackpotBattle(address(c)).runCrapsMaintenance_g10712(gasleft());
    }

    /// @dev ONE CRAPS STEP, dispatched the way mineFlip selects it: while the read cohort is the
    ///      live RNG consumer (stage 6) its worker settles that cohort's next field; otherwise the
    ///      maintenance worker steps the scheduled cursor. Returns whether the worker moved and the
    ///      maintenance cursor after the step.
    function _crank(CrapsViews c) internal returns (bool progressed, uint64 cursor) {
        MineFlipGas.Result memory r = game.rngConsumerStage_g379() == 6
            ? _readWork(c, c.currentIndex() ^ 1)
            : _maintain(c);
        return (r.progressed, c.minerSlot());
    }

    MockGame internal game;
    MockFlip internal flip;
    MockCoinflip internal coinflip;
    MockVault internal vault;
    MockQuests internal quests;
    address internal vaultOwner = makeAddr("vaultOwner");
    uint256 private mockWalletIdRoot;

    /// @dev The Game-mock wallet ID of `who`, read straight from storage (`walletIdOf_g3120` is the
    ///      mapping root obtained from the mock compiler layout) so a pending `vm.prank` / `vm.expectRevert` still reaches the next
    ///      real call. An unregistered wallet is registered first, which does consume them: register
    ///      actors in `setUp` when the id is read between a prank and its call.
    function _idFor(address who) internal returns (uint32 id) {
        id = uint32(uint256(vm.load(address(game), keccak256(abi.encode(who, mockWalletIdRoot)))));
        if (id == 0) id = game.registerWallet_g9539(who, true);
    }

    uint256 internal constant WORD_SLOT = 3;
    uint256 internal constant DAY_WORD_SLOT = GameSlots.RNG_WORD_BY_DAY;

    function _installPins() internal {
        // The protocol pins occupy this test deployer's early CREATE addresses.
        // Reserve that prefix before creating mocks or standalone table subclasses.
        vm.setNonce(address(this), vm.getNonce(address(this)) + 1024);
        vm.etch(ContractAddresses.GAME, address(new MockGame()).code);
        vm.etch(ContractAddresses.COIN, address(new MockFlip()).code);
        MockFlip(ContractAddresses.COIN).setCompLane(1);
        vm.etch(ContractAddresses.COINFLIP, address(new MockCoinflipQuests()).code);
        vm.etch(ContractAddresses.VAULT, address(new MockVault()).code);
        if (ContractAddresses.QUESTS != ContractAddresses.COINFLIP) {
            vm.etch(ContractAddresses.QUESTS, address(new MockQuests()).code);
        }
        ProfileModules.installCraps(vm);
        vm.etch(ContractAddresses.CRAPS, type(CrapsBattle).runtimeCode);
        vm.etch(address(0xC6A6), type(CrapsEngine).runtimeCode);
        quests = MockQuests(ContractAddresses.QUESTS);
        game = MockGame(ContractAddresses.GAME);
        mockWalletIdRoot = game.walletIdRoot();
        // Protocol wallets hold IDs 1..3 from deployment, as in the Game.
        game.registerWallet_g9539(ContractAddresses.VAULT, true);
        game.registerWallet_g9539(ContractAddresses.SDGNRS, true);
        game.registerWallet_g9539(ContractAddresses.GNRUS, true);
        flip = MockFlip(ContractAddresses.COIN);
        coinflip = MockCoinflip(ContractAddresses.COINFLIP);
        vault = MockVault(ContractAddresses.VAULT);
        vault.setOwner(vaultOwner, true);
    }

    /// @dev Windows open on day DEGENESIS_START_DAY + 1 at the earliest. A table built on
    ///      DEGENESIS_START_DAY has its first window on genesis + 1, the timeline these suites
    ///      play.
    function _warpToTableGenesis() internal {
        _warpToDay(GameTimeLib.DEGENESIS_START_DAY);
    }

    /// @dev The step a fixture takes once its table is built. The deployment day is a Craps warm-up
    ///      day with no windows, so this moves to genesis + 1, points the write buffer at 0 and lands
    ///      `word` as that day's daily word.
    function _openFirstTableDay(CrapsViews table, uint256 word) internal {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _setIndex(0);
        _setDailyWord(table.currentDayIndex(), word);
    }

    /// @dev The scheduled slot for `period` on a named day.
    function _slotAt(CrapsViews table, uint24 day, uint256 period) internal view returns (uint64) {
        return uint64(uint256(day) * table.BONUS_SLOTS_PER_DAY() + period + 1);
    }

    /// @dev Today's scheduled slot for `period`.
    function _slotAt(CrapsViews table, uint256 period) internal view returns (uint64) {
        (uint24 day,,) = table.currentBonusSlot();
        return _slotAt(table, day, period);
    }

    /// @dev To the top of a protocol day, where period zero (the whole-day lane) is live.
    function _warpToDayStart() internal {
        uint256 elapsed = (vm.getBlockTimestamp() - 82_620) % 1 days;
        if (elapsed != 0) vm.warp(vm.getBlockTimestamp() + (1 days - elapsed));
    }

    /// @dev The instant the protocol day now running opened.
    function _dayStart() internal view returns (uint256) {
        return vm.getBlockTimestamp() - ((vm.getBlockTimestamp() - 82_620) % 1 days);
    }

    /// @dev When `period` stops taking bets, measured from the day's start. The routine ladder
    ///      carries the clock alignment; the EVENT is measured backwards from the turnover.
    function _closeOf(uint256 period) internal pure virtual returns (uint256) {
        if (period == 5) return 1 days;
        if (period == 4) return 1 days - 20 minutes;
        if (period == 0) return 20 minutes;
        return period * 6 hours + 3 minutes;
    }

    /// @dev Past `period`'s close, still inside the same day, so its terms are still today's.
    function _warpPastClose(uint256 period) internal {
        vm.warp(_dayStart() + _closeOf(period));
    }

    /// @dev Open today at high multiple `mult`, standing at the day's own start. The day word is
    ///      `highDrawWord`'s for `tag`.
    function _openDay(CrapsViews table, string memory tag, uint256 mult) internal returns (uint24 day) {
        _warpToDayStart();
        day = table.currentDayIndex();
        _setDailyWord(day, highDrawWord(table, tag, mult));
        vm.prank(ContractAddresses.GAME);
        table.openBonusDay();
    }

    /// @dev How many of a window's seats are its OWN: the field less the day tail behind it.
    function _ownSeatsOf(CrapsViews table, uint64 slot) internal view returns (uint64) {
        uint24 day = uint24(uint256(slot) / table.BONUS_SLOTS_PER_DAY());
        return uint64(table.battleOf(table.keyOfSlot(slot)).entrants) - uint32(table.dayTicketsOf(day));
    }

    /// @dev Jackpot battles carry awarded seats from window day MAIN_LAUNCH_DAY. A table built
    ///      the day before has its first window, and its first awarded field, on genesis + 1.
    function _warpToAwardGenesis() internal {
        _warpToDay(GameTimeLib.MAIN_LAUNCH_DAY - 1);
    }

    /// @dev Whole-day steps up to `day`, keeping the time of day.
    function _warpToDay(uint24 day) internal {
        while (GameTimeLib.currentDayIndexAt(vm.getBlockTimestamp()) < day) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
        }
    }

    /// @dev Points the write buffer at `buffer` (bit 252 of slot 0), leaving the rest of the word
    ///      as it is.
    function _setIndex(uint48 buffer) internal {
        require(buffer < 2, "physical buffer fixture");
        uint256 state = uint256(game.slots(bytes32(0)));
        game.set(bytes32(0), bytes32((state & ~(uint256(1) << 252)) | (uint256(buffer) << 252)));
    }

    function _setIndexNoisy(uint48 buffer, uint256 noiseAbove) internal {
        game.set(bytes32(0), bytes32(noiseAbove & ~((uint256(1) << 252) | (uint256(1) << 253) | (uint256(1) << 255))));
        _setIndex(buffer);
    }

    function _setWord(uint48 buffer, uint256 word) internal {
        _setIndex(buffer ^ 1);
        game.set(bytes32(WORD_SLOT), bytes32(word > 1 ? word : 1));
        uint256 state = uint256(game.slots(bytes32(0)));
        game.set(bytes32(0), bytes32(word > 1 ? state | (uint256(1) << 255) : state & ~(uint256(1) << 255)));
    }

    /// @dev `CrapsBattle.MAX_GOAL_MULT`, restated so the shared base needs no live table. A target
    ///      this far out is not reachable in practice, which is what a fixture with nothing to
    ///      prove about the goal wants: the run is decided by the dice, not by a take-profit.
    uint256 internal constant GOAL_FAR_MULT = 1000;

    /// @dev Open a battle on these terms as the authorized creator and hand back its slot.
    ///      `played` is the round in whole FLIP (ten chips), `bankMult` how many of those rounds
    ///      deep the bankroll runs, `goalMult` the target as a multiple of that bankroll.
    function _openBattle(CrapsViews c, uint32 played, uint8 bankMult, uint16 goalMult, uint24 su)
        internal
        returns (uint64 slot)
    {
        return _openHigh(c, played, bankMult, goalMult, su, 0);
    }

    /// @dev A battle carrying a HIGH-ROLLER lane at `h`. Everything else matches `_openBattle`,
    ///      so a suite can put the two side by side and attribute any difference to the lane.
    function _openHigh(CrapsViews c, uint32 played, uint8 bankMult, uint16 goalMult, uint24 su, uint16 h)
        internal
        returns (uint64 slot)
    {
        // The optimizer may cache the TIMESTAMP opcode across `vm.warp` calls in one test. The
        // cheatcode getter observes the actual warped clock for every loop iteration.
        uint40 closeTime = uint40(vm.getBlockTimestamp() + 1 hours);
        vm.prank(vaultOwner);
        // MULTI-ENTRY: the general fixture, so a suite can seat one address more than once when
        // it wants twin slips on one table. The single-entry default is exercised directly by
        // `test_aCustomBattleChoosesWhetherOneAddressMayTakeSeveralSeats`.
        slot = c.createBattle(played, bankMult, goalMult, su, closeTime, true, h);
    }

    /// @dev A battle whose target the dice will never reach — the goal-agnostic fixture, for
    ///      anything that wants the run decided by the shooter rather than by a take-profit.
    function _openFar(CrapsViews c, uint32 played, uint8 bankMult, uint24 su) internal returns (uint64 slot) {
        return _openBattle(c, played, bankMult, uint16(GOAL_FAR_MULT), su);
    }

    /// @dev Shut a battle onto `index` and land `word` on it. The index is chosen BY the close,
    ///      so it is pinned here first and handed back for the caller to assert against.
    function _closeOn(CrapsViews c, uint64 slot, uint48 index, uint256 word) internal returns (uint48) {
        // A close takes `currentIndex()`, so the live index is set TO the table the caller wants
        // it to land on; the close's own request then moves the cursor past it.
        _setIndex(index);
        // Warp to the slot's OWN close time rather than by a relative amount: a sweeping fixture
        // opens each battle at whatever `block.timestamp` its last iteration left behind, so a
        // fixed step drifts and eventually opens a battle that is already past its close.
        (,, uint256 terms) = c.customBattleOf(slot);
        uint256 closeAt = (terms >> 61) & 0xFFFFFFFFFF;
        if (block.timestamp < closeAt) vm.warp(closeAt);
        uint48 taken = c.closeBattle(slot);
        _setWord(taken, word);
        return taken;
    }

    /// @dev One table, one battle: open it, seat `who`, shut it onto `idx` and land `word`.
    function _run(CrapsViews c, address who, uint32 played, Craps.Bets memory chips, uint8 bankMult, uint16 goalMult,
        uint48 idx, uint256 word) internal returns (uint256 betId, uint64 slot)
    {
        slot = _openBattle(c, played, bankMult, goalMult, 0);
        vm.prank(who);
        betId = c.enterBattle(slot, chips, 1);
        _closeOn(c, slot, idx, word);
    }

    // ── What a settlement handed over ───────────────────────────────────────

    /// @dev One payment a settlement made.
    struct PaidOut {
        uint256 betId;
        address player;
        uint256 amount;
    }

    /// @dev Settle a field and report the POT it paid, separately from everything else that call
    ///      credited.
    ///
    ///      A battle pays the instant its last seat scores, inside the settling call, so a BALANCE
    ///      taken across that call holds the winner's own run credit and the pot added together.
    ///      Any fixture that subtracts one balance from another is therefore measuring the sum,
    ///      and a pot assertion written that way is asserting against the wrong number. The log is
    ///      where the two are still separate, so a pot is read through here.
    function _resolveForPots(CrapsViews c, uint64 slot) internal returns (PaidOut[] memory) {
        vm.recordLogs();
        c.settleSlot(slot);
        return _potsIn(vm.getRecordedLogs());
    }

    /// @dev Every pot payment in a log stream, in the order the fields finished.
    function _potsIn(Vm.Log[] memory logs) internal view returns (PaidOut[] memory out) {
        bytes32 sig = keccak256("CrapsBattlePaid(uint256,bytes32,uint32,uint256)");
        out = new PaidOut[](logs.length);
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length != 4 || logs[i].topics[0] != sig) continue;
            out[n++] = PaidOut(
                uint256(logs[i].topics[1]),
                game.ownerOfId(uint32(uint256(logs[i].topics[3]))),
                abi.decode(logs[i].data, (uint256))
            );
        }
        assembly {
            mstore(out, n)
        }
    }

    /// @dev Independent value census for the intended scheduled 90/10 split.
    ///      Price every deferred pass receipt as gross minus liquid and require
    ///      both named payouts. Run/side-lane/progressive logs cannot fill a shortfall.
    function _assertScheduledPotConserved(Vm.Log[] memory logs, uint256 grossPot) internal view {
        PaidOut[] memory main = _potsIn(logs);
        assertEq(main.length, 1, "exactly one main payout");
        uint256 hotLiquid;
        uint256 hotCount;
        uint256 mainDeferred;
        uint256 hotDeferred;
        bytes32 hotSig = keccak256("CrapsHottestShooterPaid(uint256,bytes32,uint32,uint16,uint256)");
        bytes32 splitSig = keccak256("CrapsProtocolAwardSplit(bytes32,uint32,uint8,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length != 4) continue;
            if (logs[i].topics[0] == hotSig) {
                (uint16 rolls, uint256 liquid) = abi.decode(logs[i].data, (uint16, uint256));
                assertGt(rolls, 0, "longest-hand recipient has an actual hand");
                assertTrue(uint256(logs[i].topics[3]) != 0, "no unassigned shooter");
                hotLiquid += liquid;
                ++hotCount;
            } else if (logs[i].topics[0] == splitSig) {
                uint256 source = uint256(logs[i].topics[3]);
                (uint256 gross, uint256 liquid) = abi.decode(logs[i].data, (uint256, uint256));
                assertLe(liquid, gross);
                if (source == 1) mainDeferred += gross - liquid;
                if (source == 5) hotDeferred += gross - liquid;
            }
        }
        assertEq(hotCount, 1, "exactly one longest-hand payout");
        assertEq(hotLiquid + hotDeferred, grossPot / 10, "full longest-hand tenth, including pass value");
        assertEq(main[0].amount + mainDeferred, grossPot - grossPot / 10, "winner gets remainder, including rounding dust");
        assertEq(main[0].amount + mainDeferred + hotLiquid + hotDeferred, grossPot, "main and longest-hand conserve entire pot");
    }

    /// @dev Every LANE payment in a stream, of one kind. `rider` picks a sole high roller's
    ///      return, which rides home on that seat's own run; clearing it picks the one payment a
    ///      CONTESTED lane makes to the best of its seats.
    function _lanePaymentsIn(Vm.Log[] memory logs, bool rider) internal view returns (PaidOut[] memory out) {
        bytes32 sig = keccak256("CrapsHighRollerPaid(uint256,bytes32,uint32,uint256,bool)");
        out = new PaidOut[](logs.length);
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length != 4 || logs[i].topics[0] != sig) continue;
            (uint256 amount, bool bankrollRider) = abi.decode(logs[i].data, (uint256, bool));
            if (bankrollRider != rider) continue;
            out[n++] = PaidOut(uint256(logs[i].topics[1]), game.ownerOfId(uint32(uint256(logs[i].topics[3]))), amount);
        }
        assembly {
            mstore(out, n)
        }
    }

    /// @dev Settle a field and report the ONE pot it paid. Fails the fixture where the settlement
    ///      paid none or more than one, so a test can never quietly assert against a payment that
    ///      did not happen.
    function _onlyPot(CrapsViews c, uint64 slot) internal returns (PaidOut memory) {
        PaidOut[] memory pots = _resolveForPots(c, slot);
        assertEq(pots.length, 1, "the settlement did not pay exactly one pot");
        return pots[0];
    }

    /// @dev Settle a field and report every LANE payment of one kind that it made.
    function _resolveForLane(CrapsViews c, uint64 slot, bool rider)
        internal
        returns (PaidOut[] memory)
    {
        vm.recordLogs();
        c.settleSlot(slot);
        return _lanePaymentsIn(vm.getRecordedLogs(), rider);
    }

    /// @dev Settle a field and report BOTH payments it can make: the main pot, and a contested
    ///      lane's. One call finishes the field and pays the two together, so they are separated
    ///      by which event carried them rather than by which transaction did.
    function _resolveForBoth(CrapsViews c, uint64 slot)
        internal
        returns (PaidOut[] memory pots, PaidOut[] memory lane)
    {
        vm.recordLogs();
        c.settleSlot(slot);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        pots = _potsIn(logs);
        lane = _lanePaymentsIn(logs, false);
    }

    /// @dev The protocol's DAILY word lane — a different mapping from the per-index lootbox words,
    ///      and the one the bonus battle paces itself on.
    function _setDailyWord(uint24 day, uint256 word) internal {
        uint256 shift = (day & 1) * 24;
        uint256 tags = uint256(game.slots(bytes32(GameSlots.RNG_DAY_TAGS)));
        game.set(bytes32(GameSlots.RNG_DAY_TAGS), bytes32((tags & ~(uint256(type(uint24).max) << shift)) | (uint256(day) << shift)));
        game.set(bytes32(DAY_WORD_SLOT + uint256(day & 1)), bytes32(word));
    }
}
