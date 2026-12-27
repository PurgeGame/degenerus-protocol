// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DegenerusGameJackpotModule} from "../../contracts/modules/DegenerusGameJackpotModule.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {MineFlipGas} from "../../contracts/libraries/MineFlipGas.sol";
import {BucketSeed} from "../helpers/BucketSeed.sol";

/// @dev Runs the production terminal and purchase-day draws in its own storage.
contract TerminalDrawHarness is DegenerusGameJackpotModule, BucketSeed {
    /// @dev Registers one wallet per symbol; `held` makes each of them that symbol's deity.
    function seedDeities(uint160 base, bool held) external {
        for (uint256 i; i < 32; ++i) {
            uint32 id = _seedWallet(address(base + uint160(i)));
            if (held) deityBySymbol[i] = id;
        }
    }

    /// @dev `count` real entries of one trait, split between two holders.
    function seedEntries(uint24 lvl, uint8 trait, uint256 count, uint160 base) external {
        _setTicketBufferLevel(lvl);
        if (count != 0) _seedBucket(lvl, trait, address(base + 1), count - count / 2);
        if (count > 1) _seedBucket(lvl, trait, address(base + 2), count / 2);
    }

    function fundFuture(uint128 amount) external { _setPrizePools(0, amount); }

    function board() external view returns (uint32) { return jackpotWork.traits; }

    function liabilities() external view returns (uint256) { return claimablePool; }

    /// @dev Credit above the registration sentinel (1 wei).
    function credited(address owner) external view returns (uint256) {
        uint256 balance = _claimableOf(_walletIdOf(owner));
        return balance > 1 ? balance - 1 : 0;
    }
}

/// @title The terminal draw pays real entries only
/// @notice A deity holds virtual entries in every daily draw. The terminal draw has none: it pays
///         exactly the same with all 32 passes held as with no pass at all.
contract TerminalDrawRealEntriesTest is Test {
    uint24 private constant LVL = 110;
    uint160 private constant DEITIES = 0xDE170000;
    uint160 private constant HOLDERS = 0x10000000;
    bytes32 private constant WIN = keccak256("JackpotEthWin(uint32,uint24,uint16,uint256,uint256)");

    /// @dev Runs the terminal draw to its end in calls of `allowance` gas each.
    function _terminal(TerminalDrawHarness h, uint256 pot, uint256 word, uint256 allowance)
        private returns (uint256 paid)
    {
        for (uint256 i; i < 400; ++i) {
            vm.prank(ContractAddresses.GAME);
            (MineFlipGas.Result memory r, uint256 delta) = h.runTerminalJackpotWork(pot, LVL, word, allowance);
            paid += delta;
            if (r.done) return paid;
            assertTrue(r.progressed, "every call makes progress");
        }
        fail("the draw never finished");
    }

    /// @dev The board a word rolls, read from a draw that has nobody to pay.
    function _board(uint256 word) private returns (uint32) {
        TerminalDrawHarness probe = new TerminalDrawHarness();
        assertEq(_terminal(probe, 1 ether, word, gasleft()), 0, "nobody holds an entry");
        return probe.board();
    }

    function _seeded(uint32 board, uint256[4] memory entries, bool held) private returns (TerminalDrawHarness h) {
        h = new TerminalDrawHarness();
        h.seedDeities(DEITIES, held);
        for (uint256 q; q < 4; ++q) {
            h.seedEntries(LVL, uint8(board >> (8 * q)), entries[q], HOLDERS + uint160(q << 16));
        }
    }

    function testFuzz_DeityPassesChangeNothingInTheTerminalDraw(
        uint256 word, uint256[4] memory entries, uint256 pot, uint256 allowance
    ) public {
        for (uint256 q; q < 4; ++q) {
            // One bucket in five is empty; the others reach sizes where 2% exceeds two entries.
            entries[q] = entries[q] % 5 == 0 ? 0 : bound(entries[q], 1, 400);
        }
        pot = bound(pot, 1 ether, 100_000 ether);
        allowance = bound(allowance, 2_000_000, 12_000_000);
        uint32 board = _board(word);

        TerminalDrawHarness held = _seeded(board, entries, true);
        vm.recordLogs();
        uint256 paid = _terminal(held, pot, word, allowance);
        Vm.Log[] memory withPasses = vm.getRecordedLogs();

        TerminalDrawHarness unsold = _seeded(board, entries, false);
        vm.recordLogs();
        assertEq(_terminal(unsold, pot, word, allowance), paid, "same total");
        Vm.Log[] memory without = vm.getRecordedLogs();

        assertEq(withPasses.length, without.length, "same number of awards");
        uint256 awarded;
        for (uint256 i; i < without.length; ++i) {
            assertEq(abi.encode(withPasses[i].topics), abi.encode(without[i].topics), "same winner");
            assertEq(withPasses[i].data, without[i].data, "same award");
            if (withPasses[i].topics[0] != WIN) continue;
            (uint256 amount, uint256 index) = abi.decode(withPasses[i].data, (uint256, uint256));
            assertLt(index, entries[uint256(withPasses[i].topics[3]) >> 6], "a real entry won");
            awarded += amount;
        }
        assertEq(awarded, paid, "every wei paid is an award");
        if (entries[0] | entries[1] | entries[2] | entries[3] != 0) assertGt(paid, 0, "a held symbol is paid");
        assertEq(held.liabilities(), paid, "liability equals the awards");
        for (uint160 i; i < 32; ++i) assertEq(held.credited(address(DEITIES + i)), 0, "no deity without a ticket wins");
    }

    /// @dev Symbols nobody holds a ticket for pay nobody, although every one of them has a deity.
    ///      The purchase-day draw in the same storage shows the passes are live there.
    function test_EmptyTerminalBucketsPayNoDeity() public {
        uint256 word = 0xAC4DE45EDBEEF;
        uint256[4] memory none;
        TerminalDrawHarness h = _seeded(_board(word), none, true);
        assertEq(_terminal(h, 1000 ether, word, 12_000_000), 0, "nobody is paid");
        assertEq(h.liabilities(), 0);

        h.fundFuture(500 ether);
        h.runDailyJackpot(false, LVL, word, gasleft());
        uint256 total;
        for (uint160 i; i < 32; ++i) total += h.credited(address(DEITIES + i));
        assertGt(total, 0, "the daily draw keeps its virtual entries");
        assertEq(total, h.liabilities());
    }
}
