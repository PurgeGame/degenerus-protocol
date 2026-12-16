// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ForkDeployProtocol} from "./ForkDeployProtocol.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";
import {DegenerusGameLens} from "../../contracts/DegenerusGameLens.sol";
import {Vm} from "forge-std/Vm.sol";
import {GameSlots} from "../helpers/GameSlots.sol";

/// @title ForkDependencyGasBoundary -- the crank at the exact gas where a dependency call is first
///        admitted, against the pinned mainnet stETH and VRF coordinator.
/// @notice A BoundedCall site whose failure substitutes a value (a balance of zero, a skipped
///         top-up, an expired subscriber) is safe from the caller only if the callee always
///         finishes when admitted. The least gas a callee is ever handed is at the transaction gas
///         where its site is first admitted. Each scenario finds, from a fixed pre-site state, the
///         smallest mineRun gas at which the site is reached (binary search, every probe an
///         isolated cold transaction, no state-diff recording), then runs every gas value in a
///         dense window above it at 1-gas steps and a sparse sweep across the whole range. At every
///         gas the outcome must be either "site not reached" (the chunk stopped earlier or the call
///         refused) or the outcome of the same call with ample gas; a third outcome is the fallback
///         reached through a caller-chosen gas, a candidate finding.
abstract contract ForkDependencyGasBoundaryBase is ForkDeployProtocol {
    enum Out { NotReached, Correct, Fallback }

    address internal constant MINER = address(0xB0B5);
    uint256 internal constant AMPLE = 40_000_000;
    uint256 internal constant DENSE = 1_500;
    uint256 internal constant SPARSE_STEP = 49_999;

    uint256 internal fallbacks;

    function crankAt(uint32 multiplier, uint256 gasLimit) external returns (bool ok) {
        require(msg.sender == address(this), "probe self-call");
        vm.prank(MINER, MINER);
        (ok,) = address(game).call{gas: gasLimit}(abi.encodeCall(game.mineRun, (multiplier)));
    }

    /// @dev Whether the site ran in the call that produced `logs` (state may also be read).
    function _reached(Vm.Log[] memory logs) internal view virtual returns (bool);

    /// @dev Called once on the ample-gas call that first reaches the site, before its state is
    ///      rolled back: fixture checks on that state.
    function _checkReference(Vm.Log[] memory logs) internal view virtual {}

    /// @dev Called after that call is rolled back: record its outcome.
    function _setReference(Vm.Log[] memory logs) internal virtual;

    /// @dev For a call that reached the site: does its outcome equal the ample-gas reference?
    function _matches(Vm.Log[] memory logs) internal view virtual returns (bool);

    function _run(uint32 multiplier, uint256 gasLimit) internal returns (Out out) {
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        bool ok = this.crankAt(multiplier, gasLimit);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (ok && _reached(logs)) out = _matches(logs) ? Out.Correct : Out.Fallback;
        vm.revertToState(snap);
    }

    /// @dev Crank with ample gas, answering requests, until the call that reaches the site; leave the
    ///      state just before that call and record its outcome as the reference.
    function _seek(uint256 maxCalls) internal {
        for (uint256 i; i < maxCalls; ++i) {
            _fulfillPending(uint256(keccak256(abi.encode("gasmin-word", i))) | 2);
            uint256 snap = vm.snapshotState();
            vm.recordLogs();
            bool ok = this.crankAt(0, AMPLE);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            emit log_named_uint(ok ? "seek call ok, logs" : "seek call refused, logs", logs.length);
            if (ok && _reached(logs)) {
                // Reverting the probe also reverts this contract's storage: check the reference
                // against the post-call state, then store it after the revert.
                _checkReference(logs);
                vm.revertToState(snap);
                _setReference(logs);
                return;
            }
            if (!ok && _pendingRequest() == 0 && i > 4) {
                // Nothing to answer and nothing to do: let the clock move on.
                vm.warp(vm.getBlockTimestamp() + 1 hours);
            }
        }
        revert("boundary: site never reached with ample gas");
    }

    /// @dev Smallest gas in (lo, hi] whose call reaches the site.
    function _firstReach(uint32 multiplier, uint256 lo, uint256 hi) internal returns (uint256) {
        require(_run(multiplier, hi) != Out.NotReached, "boundary: not reached at the ceiling");
        require(_run(multiplier, lo) == Out.NotReached, "boundary: reached at the floor");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (_run(multiplier, mid) == Out.NotReached) lo = mid;
            else hi = mid;
        }
        return hi;
    }

    function _scan(string memory name, uint32 multiplier) internal {
        uint256 first = _firstReach(multiplier, 60_000, AMPLE);
        uint256 correct;
        uint256 notReached;
        for (uint256 g = first - 20; g < first + DENSE; ++g) {
            Out o = _run(multiplier, g);
            if (o == Out.Correct) ++correct;
            else if (o == Out.NotReached) ++notReached;
            else {
                ++fallbacks;
                emit log_named_uint("FALLBACK at gas", g);
            }
        }
        uint256 sparse;
        for (uint256 g = 100_000; g < 12_000_000; g += SPARSE_STEP) {
            Out o = _run(multiplier, g);
            ++sparse;
            if (o == Out.Fallback) {
                ++fallbacks;
                emit log_named_uint("FALLBACK at gas", g);
            }
        }
        emit log_string(string.concat("BOUNDARY | ", name));
        emit log_named_uint("  multiplier bps (0 = default)", multiplier);
        emit log_named_uint("  least gas reaching the site", first);
        emit log_named_uint("  dense window points correct", correct);
        emit log_named_uint("  dense window points not reached", notReached);
        emit log_named_uint("  sparse points", sparse);
        assertEq(fallbacks, 0, string.concat(name, ": a caller-chosen gas reached the fallback"));
        assertEq(_run(multiplier, first - 1) == Out.NotReached, true, "one gas below the boundary still reaches");
        assertTrue(_run(multiplier, first) == Out.Correct, "boundary outcome differs from the ample-gas reference");
    }

    function _has(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic) return true;
        }
        return false;
    }

    function _dataOf(Vm.Log[] memory logs, address emitter, bytes32 topic) internal pure returns (bytes memory) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic) {
                return logs[i].data;
            }
        }
        return "";
    }
}

bytes32 constant SNAPSHOT_TOPIC = keccak256("PrizePoolDailySnapshot(uint256,uint256,uint256,uint256,uint256,uint256,uint24)");
bytes32 constant VRF_FUNDED_TOPIC = keccak256("VrfFunded(uint24,uint256,uint256)");
bytes32 constant STAKE_FAILED_TOPIC = keccak256("StEthStakeFailed(uint256)");

/// @dev Daily request: the refill reads the subscription's native balance (getSubscription), reads
///      Game's stETH for the yield surplus and funds the coordinator, all before the request.
///      A read that fell back would skip the top-up and still issue the request.
contract ForkDependencyGasBoundaryRequestTest is ForkDependencyGasBoundaryBase {
    bytes internal refFunded;

    function setUp() public {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "boundary needs isolated cold calls");
        _forkAndDeploy();
        // Untracked stETH in Game: the refill's yield read sees a surplus to pay from, and ETH in
        // hand to send (a Game with no ETH skips the refill before any read).
        vm.deal(address(game), address(game).balance + 60 ether);
        vm.prank(address(game));
        lido.submit{value: 50 ether}(address(0));
        // The highest callback limit the coordinator takes raises the native low-water mark, so the
        // day's request must top the subscription up (the fork fulfilment reads the stored limit).
        bytes32 word = vm.load(address(game), bytes32(GameSlots.VRF_COORDINATOR));
        vm.store(address(game), bytes32(GameSlots.VRF_COORDINATOR),
            bytes32((uint256(word) & ~(uint256(type(uint32).max) << 160)) | (uint256(2_500_000) << 160)));
        (, uint96 nativeBalance,,,) = coordinator.getSubscription(admin.subscriptionId());
        emit log_named_uint("subscription native balance", nativeBalance);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _seek(60);
        emit log_named_bytes("reference VrfFunded data", refFunded);
        require(refFunded.length != 0, "fixture: the ample-gas request does not top up the subscription");
    }

    function _reached(Vm.Log[] memory logs) internal pure override returns (bool) {
        return _requestsIn(logs) != 0;
    }

    function _setReference(Vm.Log[] memory logs) internal override {
        refFunded = _dataOf(logs, address(game), VRF_FUNDED_TOPIC);
    }

    function _matches(Vm.Log[] memory logs) internal view override returns (bool) {
        return keccak256(_dataOf(logs, address(game), VRF_FUNDED_TOPIC)) == keccak256(refFunded);
    }

    function test_requestRefillDefault() public { _scan("daily request refill (getSubscription, stETH, fund)", 0); }
    function test_requestRefillLowCalibration() public { _scan("daily request refill (getSubscription, stETH, fund)", 2_500); }
    function test_requestRefillHighCalibration() public { _scan("daily request refill (getSubscription, stETH, fund)", 40_000); }
}

/// @dev Day seal: _unlockRng's snapshot event reads Game's stETH balance; a read that fell back
///      would report ETH only.
contract ForkDependencyGasBoundaryUnlockTest is ForkDependencyGasBoundaryBase {
    bytes internal refSnapshot;

    function setUp() public {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "boundary needs isolated cold calls");
        _forkAndDeploy();
        vm.deal(address(game), address(game).balance + 50 ether);
        vm.prank(address(game));
        lido.submit{value: 50 ether}(address(0));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _seek(80);
        emit log_named_bytes("reference snapshot", refSnapshot);
        (,,,, uint256 total,,) = abi.decode(refSnapshot, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        assertGe(total, lido.balanceOf(address(game)), "fixture: the reference snapshot counts Game's stETH");
    }

    function _reached(Vm.Log[] memory logs) internal pure override returns (bool) {
        return _has(logs, ContractAddresses.GAME, SNAPSHOT_TOPIC);
    }

    function _setReference(Vm.Log[] memory logs) internal override {
        refSnapshot = _dataOf(logs, ContractAddresses.GAME, SNAPSHOT_TOPIC);
    }

    function _matches(Vm.Log[] memory logs) internal view override returns (bool) {
        return keccak256(_dataOf(logs, ContractAddresses.GAME, SNAPSHOT_TOPIC)) == keccak256(refSnapshot);
    }

    function test_unlockSnapshotDefault() public { _scan("day-seal snapshot stETH read", 0); }
    function test_unlockSnapshotLowCalibration() public { _scan("day-seal snapshot stETH read", 2_500); }
    function test_unlockSnapshotHighCalibration() public { _scan("day-seal snapshot stETH read", 40_000); }
}

/// @dev AFKing: a funded-by-allowance subscriber whose prepaid balance is short; the pull runs a
///      chain of stETH reads and a transferSharesFrom inside a 1M frame. Any failure inside the frame
///      expires the subscriber (removed from the set, no buy).
contract ForkDependencyGasBoundaryAfkingTest is ForkDependencyGasBoundaryBase {
    address private constant PLAYER = address(0x51B5D);
    DegenerusGameLens private lens;
    uint32 private playerId;
    uint256 private sharesBefore;

    function setUp() public {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "boundary needs isolated cold calls");
        _forkAndDeploy();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _crank(200);
        lens = new DegenerusGameLens();
        uint256 seat = _grantSeat(PLAYER);
        _realSteth(PLAYER, 2 ether);
        vm.startPrank(PLAYER);
        lido.approve(address(game), 1 ether);
        game.subscribe(0, false, 1, seat);
        vm.stopPrank();
        playerId = game.walletIdOf_g3120(PLAYER);
        sharesBefore = lido.sharesOf(PLAYER);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _seek(60);
    }

    function _reached(Vm.Log[] memory) internal view override returns (bool) {
        return lido.sharesOf(PLAYER) < sharesBefore || !lens.subInfoFullById(address(game), playerId).active;
    }

    function _checkReference(Vm.Log[] memory) internal view override {
        require(lido.sharesOf(PLAYER) < sharesBefore, "fixture: the ample-gas pull does not fund");
        require(lens.subInfoFullById(address(game), playerId).active, "fixture: the ample-gas pull expires");
    }

    function _setReference(Vm.Log[] memory) internal override {}

    function _matches(Vm.Log[] memory) internal view override returns (bool) {
        return lido.sharesOf(PLAYER) < sharesBefore && lens.subInfoFullById(address(game), playerId).active;
    }

    function test_afkingPullDefault() public { _scan("AFKing stETH pull frame", 0); }
    function test_afkingPullLowCalibration() public { _scan("AFKing stETH pull frame", 2_500); }
    function test_afkingPullHighCalibration() public { _scan("AFKing stETH pull frame", 40_000); }
}

/// @dev Game over: the drain's first unit reads Game's stETH into the terminal funds, which fix the
///      pot (and, with no word, choose the deterministic ending). A read that fell back would count
///      ETH only.
contract ForkDependencyGasBoundaryGameOverTest is ForkDependencyGasBoundaryBase {
    bytes internal refSnapshot;

    function setUp() public {
        require(vm.envOr("FOUNDRY_ISOLATE", false), "boundary needs isolated cold calls");
        _forkAndDeploy();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _crank(200);
        vm.deal(address(game), address(game).balance + 50 ether);
        vm.prank(address(game));
        lido.submit{value: 50 ether}(address(0));
        vm.warp(vm.getBlockTimestamp() + 370 days);
        _seek(600);
        emit log_named_bytes("reference snapshot", refSnapshot);
        (,,,, uint256 total,,) = abi.decode(refSnapshot, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        assertGe(total, lido.balanceOf(address(game)), "fixture: the reference terminal funds count Game's stETH");
    }

    function _reached(Vm.Log[] memory logs) internal view override returns (bool) {
        return game.gameOver() && _has(logs, ContractAddresses.GAME, SNAPSHOT_TOPIC);
    }

    function _setReference(Vm.Log[] memory logs) internal override {
        refSnapshot = _dataOf(logs, ContractAddresses.GAME, SNAPSHOT_TOPIC);
    }

    function _matches(Vm.Log[] memory logs) internal view override returns (bool) {
        return keccak256(_dataOf(logs, ContractAddresses.GAME, SNAPSHOT_TOPIC)) == keccak256(refSnapshot);
    }

    function test_gameOverDrainRead() public { _scan("game-over drain stETH read", 0); }
    function test_gameOverDrainReadHighCalibration() public { _scan("game-over drain stETH read", 40_000); }
}
