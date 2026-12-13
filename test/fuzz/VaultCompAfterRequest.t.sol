// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {LogicalDaysFixture} from "./helpers/LogicalDaysFixture.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {CrapsBattleStorage} from "../../contracts/storage/CrapsBattleStorage.sol";

/// @title VaultCompAfterRequest -- the vault's comp doors after a daily request.
/// @notice On the real wiring, with a daily request out and its word delivered but not applied, the
///         Vault owner and a comp delegate try every placement kind of `VAULT.crapsComp` on the
///         sealed targets: a window, a day seat, future days up to the requested day, an upgrade, and a
///         window ahead on a worded day. Each is refused; the comp allowance and the recipient's passes
///         are unchanged, and the day settles exactly as in a twin without the calls.
contract VaultCompAfterRequest is LogicalDaysFixture {
    uint256 internal constant KIND_WINDOW = 0;
    uint256 internal constant KIND_DAY = 1;
    uint256 internal constant KIND_FUTURE_DAYS = 2;
    uint256 internal constant KIND_UPGRADE = 3;
    uint256 internal constant KIND_WINDOW_AHEAD = 5;
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");

    address internal delegate = address(0xDE1E6A7E);
    address internal player = address(0xA11CE);

    function _code(uint256 kind, uint32 to, bool high, uint256 arg, uint256 count) internal pure returns (uint256) {
        return uint256(to) | (kind << 160) | (high ? (uint256(1) << 168) : 0) | (arg << 176) | (count << 200);
    }

    function _tryComp(address caller, uint256 code) internal returns (bool ok, bytes4 sel) {
        uint256[] memory codes = new uint256[](1);
        codes[0] = code;
        vm.prank(caller);
        bytes memory err;
        (ok, err) = address(vault).call(abi.encodeWithSignature("crapsComp(uint256[])", codes));
        sel = err.length >= 4 ? bytes4(err) : bytes4(0);
    }

    function _sealedCalls(uint24 day, uint32 playerId) internal returns (uint256 refused) {
        uint256[6] memory codes = [
            _code(KIND_WINDOW, playerId, false, 0, 1),
            _code(KIND_DAY, playerId, false, 0, 1),
            _code(KIND_FUTURE_DAYS, playerId, false, day, 1),
            _code(KIND_UPGRADE, playerId, false, day, 1),
            _code(KIND_WINDOW_AHEAD, playerId, false, day, 1) | (uint256(2) << 208),
            _code(KIND_FUTURE_DAYS, playerId, true, day, 1)
        ];
        address[2] memory callers = [ContractAddresses.OWNER_GOVERNANCE, delegate];
        for (uint256 c; c < 2; ++c) {
            for (uint256 i; i < codes.length; ++i) {
                (bool ok, bytes4 sel) = _tryComp(callers[c], codes[i]);
                assertFalse(ok, "a sealed target accepted a comp");
                assertTrue(
                    sel == CrapsBattleStorage.BonusPeriodSpent.selector || sel == CrapsBattleStorage.DayNotReservable.selector
                        || sel == CrapsBattleStorage.BetLocked.selector || sel == CrapsBattleStorage.AlreadyInBonus.selector
                        || sel == bytes4(keccak256("RngNotReady()")),
                    "the refusal names the table's own gate"
                );
                ++refused;
            }
        }
    }

    function _digest() internal returns (bytes32 digest, uint256 count) {
        for (uint256 i; i < 500; ++i) {
            (bool complete,,) = game.dailySessionState();
            if (complete) break;
            vm.recordLogs();
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 j; j < logs.length; ++j) {
                if (logs[j].topics.length == 0 || logs[j].topics[0] == MINER_WORK_SIG) continue;
                if (logs[j].emitter != address(game) && logs[j].emitter != address(crapsBattle)) continue;
                digest = keccak256(abi.encode(digest, logs[j].topics, logs[j].data));
                ++count;
            }
            if (!ok) break;
        }
    }

    function test_vaultCompAfterTheRequestLeavesSealedTargetsUnchanged() public {
        _nextLogical(777);
        _nextLogical(779);
        uint32 playerId = _giveWalletId(player);
        crapsBattle.setPassCredits(player, 22, 0);
        vm.prank(ContractAddresses.OWNER_GOVERNANCE);
        vault.setCrapsCompAllowance(delegate, 5_000_000);

        // The player already holds a seat on tomorrow's day, so an upgrade has something to act on.
        uint24 tomorrow = crapsBattle.currentDayIndex() + 1;
        vm.prank(player);
        crapsBattle.applyCrapsPasses(0, tomorrow, 1, false, 0);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 request = _requestLogical();
        mockVRF.fulfillRandomWords(request, uint256(keccak256("vault-comp-day")));
        uint24 day = crapsBattle.currentDayIndex();
        assertEq(uint256(day), uint256(tomorrow), "fixture: the requested day is the one the player reserved");
        assertTrue(game.rngLocked(), "fixture: daily lock held");
        assertEq(crapsBattle.dailyWordAt(day), 0, "fixture: word not applied");
        uint256 allowance = vault.crapsCompAllowanceOf(delegate);
        (uint256 n0, uint256 h0) = crapsBattle.passCreditsOf(player);
        uint256 snap = vm.snapshotState();

        (bytes32 quiet, uint256 quietLogs) = _digest();
        assertGt(quietLogs, 0, "the day settled and logged");

        assertTrue(vm.revertToState(snap));
        uint256 refused = _sealedCalls(day, playerId);
        assertEq(refused, 12, "every comp kind was refused for the owner and for the delegate");
        assertEq(vault.crapsCompAllowanceOf(delegate), allowance, "the delegate allowance is unchanged");
        (uint256 n1, uint256 h1) = crapsBattle.passCreditsOf(player);
        assertEq(n1, n0, "the recipient's normal passes are unchanged");
        assertEq(h1, h0, "the recipient's high passes are unchanged");
        (bytes32 acted, uint256 actedLogs) = _digest();
        assertEq(actedLogs, quietLogs, "the same events settle the day");
        assertEq(acted, quiet, "the day's Craps and Game logs equal the twin's");
    }
}
