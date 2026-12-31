// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {RecyclingState} from "../helpers/RecyclingState.sol";

import {Vm} from "forge-std/Vm.sol";
import {CompleteDayFixture} from "./helpers/CompleteDayFixtures.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title The lootbox's craps day-pass lane, end to end
/// @notice Drives the REAL production path: a box is set up in Game storage, `mineFlip` resolves it
///         through the shipped module, and everything asserted here is read back out of the live
///         craps table. Nothing about the conversion is mirrored or restated — a mirror could agree
///         with itself while the shipped arithmetic drifted underneath it.
contract LootboxCrapsPasses is CompleteDayFixture {
    bytes32 constant PASS_EVENT = keccak256("LootBoxCrapsPasses(uint32,uint32,uint32,uint24)");
    bytes32 constant SPIN_EVENT = keccak256("BoxSpin(uint32,uint64,uint256,uint256,uint256)");
    uint64 constant WWXRP_SPIN = 0;
    uint64 constant ETH_SPIN = 2;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
    }

    /// @dev mineFlip's human-box stage only ever finds a box by walking `boxQueue[read]`, so this
    ///      forged setup makes `player`'s one box the only entry of buffer `index` and seals
    ///      it with the delivered word -- every call is self-contained (the write buffer, the entry
    ///      count and the cursors are unconditionally overwritten each time), so the many
    ///      non-monotonic index sequences the callers below use are each independently reachable
    ///      regardless of call order.
    function _setupLootbox(address player, uint48 index, uint256 ethAmount, uint256 vrfWord) internal {
        uint256 word = BoxOrderLib.boEntry(game.walletIdOf_g3120(player), ethAmount / BoxOrderLib.SCALE, 1, 0, 1, false);
        RecyclingState.seedWriteBuffer(address(game), index);
        bytes32 data = keccak256(abi.encode(bytes32(GameSlots.BOX_QUEUE + uint256(index))));
        vm.store(address(game), data, bytes32(word));
        uint256 lr = uint256(vm.load(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED)));
        lr = (lr & ~(uint256(0xFFFFFFFF) << 120)) | (uint256(1) << 120);
        vm.store(address(game), bytes32(GameSlots.LOOTBOX_RNG_PACKED), bytes32(lr));
        RecyclingState.seedWord(address(game), index, bytes32(vrfWord));
    }

    /// @dev Open a box on a chosen word and report what, if anything, it announced. Deliberately
    ///      OBSERVES rather than predicts: restating the module's seed derivation here would give a
    ///      fixture that agrees with a copy of the code instead of with the code.
    function _open(address player, uint48 index, uint256 word, uint256 size)
        internal
        returns (bool found, uint32 normal, uint32 high, uint24 day)
    {
        return _passEventIn(_openLogs(player, index, word, size));
    }

    /// @dev `_open`, returning every log of the box call.
    function _openLogs(address player, uint48 index, uint256 word, uint256 size)
        internal
        returns (Vm.Log[] memory)
    {
        _setupLootbox(player, index, size, word);
        vm.recordLogs();
        vm.prank(player);
        game.mineRun(0);
        return vm.getRecordedLogs();
    }

    /// @dev Box spins of one type credited to `id`: BoxSpin's betId carries the type in bits 60..62.
    function _spinsIn(Vm.Log[] memory logs, uint32 id, uint64 spinType) internal view returns (uint256 spins) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(game) || logs[i].topics.length != 2) continue;
            if (logs[i].topics[0] != SPIN_EVENT || uint32(uint256(logs[i].topics[1])) != id) continue;
            (uint64 betId,,,) = abi.decode(logs[i].data, (uint64, uint256, uint256, uint256));
            if ((betId >> 60) & 7 == spinType) ++spins;
        }
    }

    /// @dev Walk fresh words until one lands in the pass lane, and report the word and buffer that did it.
    ///      About one box in ten qualifies, so this finds one quickly; a sweep that never does is
    ///      itself the failure.
    function _findPassWord(address player, uint48 base, uint256 size)
        internal
        returns (uint256 word, uint48 index, uint32 normal, uint32 high)
    {
        for (uint256 i = 1; i < 60; ++i) {
            uint256 w = uint256(keccak256(abi.encode("pass", base, i)));
            (bool found, uint32 n, uint32 h,) = _open(player, uint48(i & 1), w, size);
            if (found) return (w, uint48(i & 1), n, h);
        }
        revert("no box in this sweep reached the pass lane");
    }

    function _passEventIn(Vm.Log[] memory logs)
        internal
        pure
        returns (bool found, uint32 normal, uint32 high, uint24 day)
    {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length != 0 && logs[i].topics[0] == PASS_EVENT) {
                (normal, high, day) = abi.decode(logs[i].data, (uint32, uint32, uint24));
                found = true;
            }
        }
    }

    function _ready() internal returns (address player) {
        _completeDay(0xBEEF0001);
        vm.warp(block.timestamp + 1 days);
        _completeDay(0xBEEF0002);
        player = makeAddr("boxer");
        // Box buyers are registered at the purchase door; the seeded order skips that door.
        _giveWalletId(player);
        vm.deal(player, 1000 ether);
    }

    // ────────────────────────────────────────────────────────────────────────

    /// @dev THE LANE REACHES THE TABLE. Whatever a pass box announces, the craps table is holding
    ///      exactly that much a moment later — one pass seated where a day was free, the rest
    ///      banked, and the two adding up to the award.
    function test_aPassBoxDeliversToTheCrapsTable() public {
        address player = _ready();
        (,, uint32 normal, uint32 high) = _findPassWord(player, 4000, 10 ether);
        assertGt(uint256(normal) + high, 0, "the award was empty, so nothing was measured");

        (uint256 bankedN, uint256 bankedH) = crapsBattle.passCreditsOf(player);
        uint24 tomorrow = crapsBattle.currentDayIndex() + 1;
        uint256 seated = crapsBattle.dayStateOf(tomorrow, player) == 0 ? 0 : 1;

        assertEq(
            bankedN + bankedH + seated,
            uint256(normal) + high,
            "the table holds a different award than the box announced"
        );
    }

    /// @dev ONE DENOMINATION PER BOX, never a mixture. A box whose budget is past twenty-two normal
    ///      passes' worth pays high-roller ones INSTEAD — it does not pay normal ones and then top up.
    function test_aBoxPaysOneDenominationNotAMixture() public {
        address player = _ready();
        uint256 seen;
        uint256 mixed;
        for (uint48 i = 1; i < 45; ++i) {
            (bool found, uint32 n, uint32 h,) =
                _open(player, uint48(i & 1), uint256(keccak256(abi.encode("mix", i))), (uint256(i) % 9 + 1) * 30 ether);
            if (!found) continue;
            ++seen;
            if (n != 0 && h != 0) ++mixed;
        }
        // Without this the loop could find nothing and the assertion below would be vacuous.
        assertGt(seen, 2, "no box in this sweep reached the pass lane, so nothing was measured");
        assertEq(mixed, 0, "a single box paid both denominations");
    }

    /// @dev THE AWARD IS A FUNCTION OF THE COMMITTED WORD ALONE. Replaying the same box from the
    ///      same state, at a different time and block, draws the identical count — so no
    ///      timestamp, caller, block or evolving salt reaches the outcome.
    function test_theAwardIsAFunctionOfTheCommittedWordAlone() public {
        address player = _ready();
        uint256 snap = vm.snapshotState();
        (uint256 word, uint48 index, uint32 n1, uint32 h1) = _findPassWord(player, 6000, 40 ether);

        vm.revertToState(snap);
        vm.warp(block.timestamp + 7 days);
        vm.roll(block.number + 5000);
        (bool f2, uint32 n2, uint32 h2,) = _open(player, index, word, 40 ether);

        assertTrue(f2, "the replay reached no pass lane at all");
        assertEq(n1, n2, "the replay drew a different normal count");
        assertEq(h1, h2, "the replay drew a different high count");
    }

    /// @dev TWO BUCKETS OF TWENTY, and the zero-pass fallback is real.
    ///
    ///      A box big enough that its budget clears a whole pass announces one whenever it reaches
    ///      the lane, so its announce rate IS the lane's share of the table: ten percent. A SMALL box
    ///      opened on the same word reaches the lane exactly when the large one does, but its budget
    ///      can round to zero passes, and then it takes the WWXRP consolation spin instead of
    ///      announcing. Words that draw an ETH spin are left out of that pairing:
    ///      the spin can recirculate into a child box whose size depends on the parent's.
    function test_thePassLaneIsTwoBucketsAndSmallBoxesFallBack() public {
        address player = _ready();
        uint32 id = game.walletIdOf_g3120(player);
        uint256 n = 200;
        uint256 big;
        uint256 fellBack;
        for (uint48 i = 1; i <= n; ++i) {
            uint256 word = uint256(keccak256(abi.encode("big-c", i)));
            // 5 ETH rounds to passes, but reaches neither the ticket limit (its second roll can
            // land on passes) nor the FLIP limit (which pays passes).
            Vm.Log[] memory logs = _openLogs(player, uint48(i & 1), word, 5 ether);
            (bool f1,,,) = _passEventIn(logs);
            if (f1) ++big;
            if (_spinsIn(logs, id, ETH_SPIN) != 0) continue;
            logs = _openLogs(player, uint48(i & 1), word, 0.1 ether);
            (bool f2,,,) = _passEventIn(logs);
            if (f2) {
                assertTrue(f1, "the small box reached the pass lane on a word the large box did not");
            } else if (f1) {
                assertEq(_spinsIn(logs, id, WWXRP_SPIN), 1, "a zero-pass box takes one WWXRP spin");
                ++fellBack;
            }
        }
        emit log_named_uint("announced, large boxes", big);
        emit log_named_uint("zero-pass fallbacks, small boxes", fellBack);

        // A MIX CHECK, NOT A CHI-SQUARED. Two buckets of twenty put the mean at 20 of these 200
        // with a standard deviation near 4.2, so the band is set to separate bucket COUNTS —
        // one bucket lands on 10 and three on 30, and neither fits inside ±8 of 20 — rather than
        // to chase sampling noise. The words are fixed, so the figure is stable run to run.
        assertApproxEqAbs(big, n / 10, 8, "the pass lane is not two buckets of twenty");
        assertLt(big, n, "every box reached the pass lane, so the other lanes are gone");
        assertGt(fellBack, 0, "no small box rounded to zero passes: the fallback was not measured");
    }

    /// @dev A PASS IS NEVER LOST. When the table is unreachable the delivery falls back to its
    ///      credit-only door, and when even THAT is unreachable the box entry REVERTS and stays
    ///      retryable: a box that cannot record its award is not consumed while the logs claim it
    ///      paid. The sweep resumes the moment the table answers again.
    function test_anUnreachableTableRevertsTheBoxRetryably() public {
        address player = _ready();
        uint256 snap = vm.snapshotState();
        (uint256 word, uint48 index,,) = _findPassWord(player, 8000, 10 ether);

        // Back to before any of it happened, then break the table.
        vm.revertToState(snap);
        bytes memory live = address(crapsBattle).code;
        vm.etch(address(crapsBattle), hex"60006000fd");

        vm.expectRevert(bytes4(keccak256("InsufficientExecutionGas()")));
        this.openExternal(player, index, word, 10 ether);

        // The table comes back; the SAME box settles and the award lands whole.
        vm.etch(address(crapsBattle), live);
        (bool found,,,) = _open(player, index, word, 10 ether);
        assertTrue(found, "the retried box went unannounced once the table answered");
    }

    /// @dev `_open` behind an external boundary, so `expectRevert` can grade the whole box call.
    function openExternal(address player, uint48 index, uint256 word, uint256 paid) external {
        _open(player, index, word, paid);
    }
}
