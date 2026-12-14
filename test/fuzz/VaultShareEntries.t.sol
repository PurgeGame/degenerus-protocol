// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {BoxOrderLib} from "../helpers/BoxOrderLib.sol";
import {DegenerusVaultShare} from "../../contracts/DegenerusVault.sol";
import {MintPaymentKind} from "../../contracts/interfaces/IDegenerusGame.sol";

/// @title VaultShareEntriesTest -- Vault share transfers after a request leave the word's selections.
/// @notice The two share tokens the Vault constructor deploys (DGVF, then DGVE) move balances through
///         `transfer` and an approved `transferFrom`. Three accounts hold tickets and a box in the
///         cohort the daily word consumes. Each test takes a snapshot with the daily request out and
///         runs the day three times: a twin without transfers, a run where both share doors land
///         after the request, after the word and between every mining call of the session, and a
///         run with another word. Asserted:
///         - every door lands with its balance change, in every window (after the request, after the
///           word under the lock, between mining calls under the lock and after its release);
///         - every log of every emitter during the session's mining calls equals the twin's (only
///           the miner's measured gas and reward are zeroed), and the session logs its work;
///         - the run with another word logs a different session, so the comparison is live.
contract VaultShareEntriesTest is DeployProtocol {
    bytes32 private constant MINER_WORK_SIG = keccak256("MinerWork(address,uint8,uint256,uint256)");
    uint256 private constant WORD = 0x5EA7;
    uint256 private constant OTHER_WORD = 0x0DD5_EA7;

    address private a;
    address private b;

    struct Session {
        bytes32 digest;
        uint256 logs;
        uint256 doorsLocked;
        uint256 doorsUnlocked;
        bool finished;
    }

    function setUp() public {
        a = makeAddr("shareHolderA");
        b = makeAddr("shareHolderB");
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        mockVRF.fundSubscription(1, 1_000 ether);
        vm.deal(address(game), 1_000 ether);
        _complete();
        (,,,, uint256 priceWei) = game.purchaseInfo_g1027();
        for (uint256 i; i < 3; ++i) {
            address p = makeAddr(string(abi.encodePacked("player", i)));
            _giveWalletId(p);
            vm.deal(p, 100 ether);
            vm.prank(p);
            game.purchaseOrderFor{value: priceWei * 4}(0, 1600, 0, bytes32(0), MintPaymentKind.DirectEth, false);
            vm.prank(p);
            game.purchaseOrderFor{value: priceWei + 0.5 ether}(
                0, 400, BoxOrderLib.boCustomFloor(0.5 ether), bytes32(0), MintPaymentKind.DirectEth, false
            );
        }
    }

    function test_dgvfTransferAndTransferFromMoveBalances() public {
        DegenerusVaultShare dgvf = DegenerusVaultShare(vm.computeCreateAddress(address(vault), 1));
        assertEq(dgvf.symbol(), "DGVF");
        _witness(dgvf);
        // The direct calls once more, after the compared day: a transfer and an approved transferFrom.
        address c = makeAddr("shareHolderC");
        assertTrue(dgvf.transfer(c, 1));
        vm.prank(c);
        assertTrue(dgvf.approve(address(this), 1));
        assertTrue(dgvf.transferFrom(c, address(this), 1));
        assertEq(dgvf.balanceOf(c), 0);
    }

    function test_dgveTransferAndTransferFromMoveOwnerWeight() public {
        DegenerusVaultShare dgve = DegenerusVaultShare(vault.dgve());
        assertEq(dgve.symbol(), "DGVE");
        _witness(dgve);
        // The direct calls once more, after the compared day: a transfer and an approved transferFrom.
        address c = makeAddr("shareHolderC");
        assertTrue(dgve.transfer(c, 1));
        vm.prank(c);
        assertTrue(dgve.approve(address(this), 1));
        assertTrue(dgve.transferFrom(c, address(this), 1));
        assertEq(dgve.balanceOf(c), 0);
    }

    function _witness(DegenerusVaultShare share) private {
        assertGt(share.balanceOf(address(this)), 0, "the creator (this test) holds shares");
        uint256 req = _request();
        uint256 pre = vm.snapshotState();

        Session memory quiet = _session(share, req, WORD, false);
        assertTrue(vm.revertToState(pre));
        Session memory acted = _session(share, req, WORD, true);
        assertTrue(vm.revertToState(pre));
        Session memory other = _session(share, req, OTHER_WORD, false);

        emit log_named_uint("session logs", quiet.logs);
        emit log_named_uint("door windows under the lock", acted.doorsLocked);
        emit log_named_uint("door windows after the lock is released", acted.doorsUnlocked);
        assertTrue(quiet.finished && acted.finished && other.finished, "every run completed its session");
        assertGt(quiet.logs, 0, "the session logged its work");
        assertGe(acted.doorsLocked, 3, "the doors landed after the request, after the word and between calls");
        assertGt(acted.doorsUnlocked, 0, "the doors landed between calls after the lock is released");
        assertEq(acted.logs, quiet.logs, "same number of session logs");
        assertEq(acted.digest, quiet.digest, "the session's logs equal the twin's");
        assertTrue(other.digest != quiet.digest, "another word logs another session");
    }

    /// @dev Both share doors: a transfer to `a`, then `a` approves this contract and it moves the
    ///      amount on to `b`. Each balance change is asserted.
    function _doors(DegenerusVaultShare share) private {
        uint256 amount = share.balanceOf(address(this)) / 16;
        assertGt(amount, 0);
        uint256 a0 = share.balanceOf(a);
        uint256 b0 = share.balanceOf(b);
        assertTrue(share.transfer(a, amount));
        assertEq(share.balanceOf(a), a0 + amount, "transfer moved the balance");
        vm.prank(a);
        assertTrue(share.approve(address(this), amount));
        assertTrue(share.transferFrom(a, b, amount));
        assertEq(share.balanceOf(a), a0, "transferFrom took the balance");
        assertEq(share.balanceOf(b), b0 + amount, "transferFrom delivered the balance");
    }

    /// @dev The daily request of the next day, out and unanswered.
    function _request() private returns (uint256 req) {
        vm.warp(vm.getBlockTimestamp() + 1 days);
        for (uint256 i; i < 300 && !game.rngLocked(); ++i) {
            _answer(777);
            (bool ok,) = address(game).call(abi.encodeWithSignature("mineRun(uint32)", type(uint32).max));
            if (!ok) break;
        }
        assertTrue(game.rngLocked(), "the daily request is out");
        req = mockVRF.lastRequestId();
        (,, bool fulfilled) = mockVRF.pendingRequests(req);
        assertFalse(fulfilled, "the request is unanswered");
    }

    /// @dev Answer `req` with `word` and mine the session to idle in small allowances, so it takes
    ///      many calls. With `doors`, the doors land before the word, after it, and after every call.
    function _session(DegenerusVaultShare share, uint256 req, uint256 word, bool doors)
        private
        returns (Session memory s)
    {
        if (doors) {
            _doors(share);
            ++s.doorsLocked;
        }
        mockVRF.fulfillRandomWords(req, word);
        if (doors) {
            _doors(share);
            ++s.doorsLocked;
        }
        for (uint256 i; i < 900; ++i) {
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) {
                s.finished = true;
                break;
            }
            _answer(uint256(keccak256(abi.encode(mockVRF.lastRequestId(), "later"))) | 2);
            (bool ok, bytes32 digest, uint256 n) = _mineOnce(s.digest);
            s.digest = digest;
            s.logs += n;
            if (!ok) break;
            if (doors) {
                bool locked = game.rngLocked();
                _doors(share);
                if (locked) ++s.doorsLocked;
                else if (!game.rngComplete()) ++s.doorsUnlocked;
            }
        }
    }

    /// @dev One mining call; its logs (this contract's own excluded) are folded into `digest`.
    function _mineOnce(bytes32 digest) private returns (bool ok, bytes32 out, uint256 n) {
        vm.recordLogs();
        ok = _step();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        out = digest;
        for (uint256 j; j < logs.length; ++j) {
            if (logs[j].emitter == address(this)) continue;
            out = keccak256(abi.encode(out, _logHash(logs[j])));
            ++n;
        }
    }

    /// @dev A log's emitter, topics and data, with the miner's measured gas and reward zeroed.
    function _logHash(Vm.Log memory l) private pure returns (bytes32) {
        bytes memory shown = bytes.concat(l.data);
        if (l.topics.length != 0 && l.topics[0] == MINER_WORK_SIG && shown.length >= 96) {
            assembly ("memory-safe") {
                mstore(add(shown, 64), 0)
                mstore(add(shown, 96), 0)
            }
        }
        return keccak256(abi.encode(l.emitter, l.topics, shown));
    }

    function _step() private returns (bool ok) {
        uint256[5] memory ladder = [uint256(2_000_000), 3_500_000, 6_000_000, 10_000_000, 16_700_000];
        for (uint256 r; r < ladder.length; ++r) {
            (ok,) = address(game).call{gas: ladder[r]}(abi.encodeWithSignature("mineRun(uint32)", uint32(0)));
            if (ok) return true;
        }
    }

    function _answer(uint256 word) private {
        uint256 id = mockVRF.lastRequestId();
        if (id == 0) return;
        (,, bool fulfilled) = mockVRF.pendingRequests(id);
        if (!fulfilled && !game.rngLocked()) mockVRF.fulfillRandomWords(id, word);
    }

    function _complete() private {
        for (uint256 i; i < 500; ++i) {
            uint256 id = mockVRF.lastRequestId();
            if (id != 0) {
                (,, bool fulfilled) = mockVRF.pendingRequests(id);
                if (!fulfilled) mockVRF.fulfillRandomWords(id, 0xC0FFEE);
            }
            if (game.rngComplete() && !game.advanceDue() && !game.rngLocked()) return;
            game.mineRun{gas: 15_000_000}(0);
        }
        revert("fixture: engine did not reach idle");
    }
}
