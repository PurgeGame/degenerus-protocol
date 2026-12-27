// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {World} from "../World.sol";
import {SeatIds} from "./SeatIds.sol";
import {Vm} from "forge-std/Vm.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @notice Fifty addresses the game has never seen get an ID, a comped Main Event seat during Degenesis, and play it.
contract SeatIdsTest is World {
    uint256 private constant N = 50;
    uint256 private constant MAIN_EVENT = 5;
    uint24 private constant SEAT_DAY = 5; // Degenesis is days 2 to 8

    function setUp() public { _open(vm.envOr("SEAT_SEED", uint256(1))); }

    function test_FiftyNewAddressesPlayADegenesisMainEvent() public {
        for (uint256 i; i < 10 && game.currentDayView_g542950() < 3; ++i) { _nextDay(); _finishDay(); }
        assertEq(game.currentDayView_g542950(), 3, "second day of Degenesis");

        address[] memory who = new address[](N);
        for (uint256 i; i < N; ++i) {
            who[i] = makeAddr(string.concat("hunter ", vm.toString(i)));
            assertEq(game.walletIdOf_g3120(who[i]), 0, "never seen before");
        }
        SeatIds helper = new SeatIds();
        uint256 gas = gasleft();
        helper.make(address(affiliate), who);
        emit log_named_uint("gas, 50 IDs", gas - gasleft());

        uint256[] memory codes = new uint256[](N);
        for (uint256 i; i < N; ++i) {
            uint256 id = game.walletIdOf_g3120(who[i]);
            assertGt(id, 0, "has an ID");
            codes[i] = id | (uint256(5) << 160) | (uint256(SEAT_DAY) << 176) | (uint256(1) << 200) | (MAIN_EVENT << 208);
        }
        uint256 comps = coin.crapsCompAllowance();
        gas = gasleft();
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        vault.crapsComp(codes);
        emit log_named_uint("gas, 50 seats", gas - gasleft());
        emit log_named_uint("comps before", comps);
        assertEq(comps - coin.crapsCompAllowance(), 8_000 * N, "8,000 FLIP a seat");

        vm.recordLogs();
        // Craps pays into the next day's coin flip, which is the same for everyone, so count the stakes before it is thrown.
        uint256 best;
        for (uint256 i; i < 4; ++i) {
            _nextDay();
            _finishDay();
            uint256 staked;
            for (uint256 k; k < N; ++k) staked += coinflip.coinflipAmount(who[k]);
            emit log_named_uint("their FLIP in the next flip", staked);
            if (staked > best) best = staked;
        }
        assertGt(best, 0, "the seats won something");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 slot = uint256(SEAT_DAY) * 8 + MAIN_EVENT + 1;
        uint256 seats;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 1 && logs[i].topics[0] == keccak256("JackpotBattleLocked(uint64,uint24,uint256,uint256)")
                && uint256(logs[i].topics[1]) == slot) {
                uint256 added;
                (, added, seats) = abi.decode(logs[i].data, (uint24, uint256, uint256));
                emit log_named_uint("added", added);
            }
            if (logs[i].topics.length > 3 && logs[i].topics[0] == keccak256("CrapsBattlePaid(uint256,bytes32,uint32,uint256)")) {
                uint256 winner = uint256(logs[i].topics[3]);
                bool hunter;
                for (uint256 k; k < N; ++k) if (game.walletIdOf_g3120(who[k]) == winner) hunter = true;
                emit log_named_uint(hunter ? "pot won by a hunter" : "pot won by someone else", abi.decode(logs[i].data, (uint256)));
            }
        }
        // The Vault and the reserve sit their own days too, so there can be more than fifty.
        emit log_named_uint("seats in the battle", seats);
        assertGe(seats, N, "all fifty are in");
        uint256 paid;
        uint256 won;
        for (uint256 i; i < N; ++i) {
            uint256 got = coin.balanceOfWithClaimable(who[i]) + coinflip.coinflipAmount(who[i]);
            if (got != 0) ++won;
            paid += got;
        }
        emit log_named_uint("hunters with FLIP at the end", won);
        emit log_named_uint("their FLIP", paid);
    }
}
