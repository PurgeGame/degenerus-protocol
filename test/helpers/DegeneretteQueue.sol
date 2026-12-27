// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {GameSlots} from "./GameSlots.sol";

/// @title DegeneretteQueue -- test-side readers for queued Degenerette bets.
/// @notice A bet is a 128-bit lane at keccak256(degeneretteQueue[index & 1].slot) + position / 2; its id is
///         the position + 1, so the buffer's bet count is the newest bet's id. The write buffer's
///         count lives in lootboxRngPacked bits 152..183, the sealed read buffer's in
///         degeneretteReadCount. The word packs owner wallet ID [0..31] | symbol [32..36] |
///         spins [37..41] | currency [42] |
///         record flag [43] | activity [44..59] | stake units [60..123] (ETH gwei, FLIP
///         whole). DegeneretteResolved carries five bytes per spin: player traits (big-endian)
///         then score | house wilds << 4.
library DegeneretteQueue {
    bytes32 internal constant RESOLVED_SIG =
        keccak256("DegeneretteResolved(uint32,uint32,uint64,uint256,uint32,bytes)");

    /// @dev Makes every account a bet resolution touches cold.
    function coolResolveAccounts(Vm vm) internal {
        vm.cool(ContractAddresses.GAME);
        vm.cool(ContractAddresses.COIN);
        vm.cool(ContractAddresses.COINFLIP);
        vm.cool(ContractAddresses.SDGNRS);
        vm.cool(ContractAddresses.WWXRP);
        vm.cool(ContractAddresses.GAME_MINER_MODULE);
        vm.cool(ContractAddresses.GAME_AFKING_MODULE);
        vm.cool(ContractAddresses.GAME_TICKET_MODULE);
        vm.cool(ContractAddresses.GAME_DEGENERETTE_MODULE);
        vm.cool(ContractAddresses.GAME_LOOTBOX_MODULE);
        vm.cool(ContractAddresses.GAME_BOON_MODULE);
    }

    /// @dev The newest bet id at `index` (the buffer's bet count).
    function lastBetId(Vm vm, address game, uint48 index) internal view returns (uint64) {
        uint256 writeBuffer = (uint256(vm.load(game, bytes32(GameSlots.RNG_FLAGS_AND_NUDGES))) >> 252) & 1;
        if ((index & 1) == writeBuffer) {
            return uint64((uint256(vm.load(game, bytes32(GameSlots.LOOTBOX_RNG_PACKED))) >> 152) & 0xFFFFFFFF);
        }
        return uint64(
            (uint256(vm.load(game, bytes32(GameSlots.DEGENERETTE_READ_COUNT)))
                >> (GameSlots.DEGENERETTE_READ_COUNT_OFFSET * 8)) & 0xFFFFFFFF
        );
    }

    /// @dev The smallest mineRun allowance, sent by `caller`, that resolves a bet, by bisection over
    ///      snapshots of the same state: the engine admits a bet only while the remaining allowance
    ///      covers its declared bound.
    function oneBetAllowance(Vm vm, address game, address caller) internal returns (uint256) {
        uint256 lo = 300_000;
        uint256 hi = 30_000_000;
        while (hi - lo > 1_000) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            vm.prank(caller);
            (bool ok,) = game.call{gas: mid}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            bool resolved;
            if (ok) {
                Vm.Log[] memory logs = vm.getRecordedLogs();
                for (uint256 i; i < logs.length; ++i) {
                    if (logs[i].topics.length != 0 && logs[i].topics[0] == RESOLVED_SIG) resolved = true;
                }
            }
            vm.revertToStateAndDelete(snap);
            if (resolved) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    function spinCount(uint256 bet) internal pure returns (uint8) {
        return uint8((bet >> 37) & 0x1F);
    }

    function currency(uint256 bet) internal pure returns (uint8) {
        return uint8((bet >> 42) & 1);
    }

    function activity(uint256 bet) internal pure returns (uint16) {
        return uint16(bet >> 44);
    }

    /// @dev Per-spin stake in wei.
    function stake(uint256 bet) internal pure returns (uint128) {
        uint256 unit = currency(bet) == 0 ? 1 gwei : 1;
        return uint128(((bet >> 60) & type(uint64).max) * unit);
    }

    /// @dev Spin `i` of a DegeneretteResolved `spins` payload.
    function spinAt(bytes memory spins, uint256 i)
        internal
        pure
        returns (uint32 playerTraits, uint8 score, uint8 wilds)
    {
        uint256 o = i * 5;
        playerTraits = (uint32(uint8(spins[o])) << 24) | (uint32(uint8(spins[o + 1])) << 16)
            | (uint32(uint8(spins[o + 2])) << 8) | uint32(uint8(spins[o + 3]));
        uint8 tail = uint8(spins[o + 4]);
        score = tail & 0x0F;
        wilds = tail >> 4;
    }
}
