// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {console2} from "forge-std/console2.sol";
import {GasRouteSweep} from "./helpers/GasRouteSweep.sol";
import {FoilCohortHarness, FoilCohortCreditStub} from "./FoilGenerationCohort.t.sol";
import {ContractAddresses} from "../../contracts/ContractAddresses.sol";

/// @dev Stands in for the Degenerette box-spin resolvers: spends `need` gas in total, fails ("starved") when
///      entered with less, and pays nothing.
contract GasRouteSpinStub {
    uint256 immutable need;
    constructor(uint256 need_) { need = need_; }
    fallback() external {
        uint256 n = need;
        if (n != 0) {
            uint256 s = gasleft();
            require(s + 3_000 >= n, "starved");
            while (s - gasleft() < n - 3_000) {}
        }
        // Counted in the delegating game's storage, where the resolver would write its effects.
        bytes32 slot = keccak256("gasroute.spin.count");
        assembly ("memory-safe") { sstore(slot, add(sload(slot), 1)) mstore(0, 0) return(0, 32) }
    }
}

/// @notice bounded:DegenerusGameFoilCore._foilSpin:827 -- the delegatecall into the box-spin resolver. A failure
///         there reverts the claim (EmptyRevert); nothing is swallowed, so a caller's gas can only make a foil
///         claim revert, never pay it differently or mark it claimed without its award.
contract GasRouteSweepFoilTest is GasRouteSweep {
    FoilCohortHarness internal h;
    FoilCohortCreditStub internal credit;
    address internal player;
    uint32 internal playerId;
    uint24 internal claimDay;
    uint256 internal constant SPIN = 1_500_000;

    function setUp() public {
        vm.warp(86400);
        vm.etch(ContractAddresses.GAME, type(FoilCohortHarness).runtimeCode);
        vm.etch(ContractAddresses.COINFLIP, type(FoilCohortCreditStub).runtimeCode);
        h = FoilCohortHarness(ContractAddresses.GAME);
        h.live();
    }

    function _digest() internal view returns (uint256) {
        return uint256(keccak256(abi.encode(
            h.record(player), FoilCohortCreditStub(ContractAddresses.COINFLIP).credited(playerId),
            vm.load(ContractAddresses.GAME, keccak256("gasroute.spin.count")))));
    }

    function _preDigest() internal override returns (uint256) { return _digest(); }

    /// @dev A failed resolver call reverts the claim (EmptyRevert, or the resolver's own data).
    function _acceptRevert(bytes4) internal view override returns (bool) { return true; }

    function _probe(uint256 gasAmount) internal override returns (ProbeResult memory r) {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory out) = address(h).call{gas: gasAmount}(
            abi.encodeWithSignature("claimFoilMatch(uint32,uint256,uint256)", playerId, uint256(claimDay), uint256(0)));
        _setOutcome(r, ok, out);
        r.digest = _digest();
        r.canonical = true;
        vm.revertToStateAndDelete(snap);
    }

    function _run(uint256 pct, string memory label) internal returns (uint256 failures, uint256 noops, uint256 edges, uint256 bad) {
        for (uint256 word; word < 8; ++word) {
            uint256 base = vm.snapshotState();
            player = address(uint160(0x1000 + word));
            (claimDay, playerId) = h.seedMatch(player, word);
            vm.etch(ContractAddresses.GAME_DEGENERETTE_MODULE, address(new GasRouteSpinStub(SPIN * pct / 100)).code);
            Tally memory t = _sweep();
            console2.log(_tag(label, string.concat("word", vm.toString(word)), 0, 0, true), _fmt(t));
            failures += t.failure; noops += t.noop; edges += t.edge; bad += _violations(t, 10_000);
            vm.revertToStateAndDelete(base);
        }
    }

    function _clean(uint256 pct, string memory label) internal {
        (, uint256 n,, uint256 bad) = _run(pct, label);
        assertEq(bad, 0, "a foil claim pays as with ample gas, or reverts; no vacuous configuration");
        assertEq(n, 0, "a foil claim never returns having paid nothing");
    }

    function test_Sweep_foil_spin_free() public { _clean(0, "foil-spin free"); }
    function test_Sweep_foil_spin_need_min_over_1p2() public { _clean(83, "foil-spin need=min/1.2"); }
    function test_Sweep_foil_spin_need_min() public { _clean(100, "foil-spin need=min"); }

    /// @notice Positive control: a resolver costing ten times more raises the success edge; still never partial.
    function test_Control_foil_spin_cost_moves_the_edge() public {
        (uint256 f0,, uint256 e0,) = _run(0, "foil-spin free (control base)");
        (uint256 f1,, uint256 e1,) = _run(1000, "foil-spin CONTROL need=10*min");
        assertEq(f0 + f1, 0, "no partial claim at any cost");
        assertGt(e1, e0, "the sweep sees the dependency cost");
    }
}
