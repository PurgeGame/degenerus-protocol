// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {DeployProtocol} from "./helpers/DeployProtocol.sol";
import {DegenesisWeekOpening} from "./helpers/DegenesisWeekOpening.sol";
import {MineFlipHarness, MineFlipHostile} from "./helpers/MineFlipHarness.sol";

/// @title MineFlipDeterminismDegenesis -- the crank is a pure function of state and the VRF words,
///        on the days that settle the Degenesis backlog
/// @notice Deployed on the Degenesis day and played through a real Degenesis week
///         (DegenesisWeekOpening), handed off with its settlement backlog open: cohort 6 still
///         settling, cohort 7 split but unpriced. From there the same two days run under the
///         same VRF words as a large-call reference (1e9 gas, 1x, a walletless keeper) and as a
///         variant (MineFlipHarness): minimum gas, random gas and multiplier, or random miners,
///         entries and order. Every protocol event, in order, every storage slot either run
///         writes and every touched account's ETH balance must end equal, with the allowlist of
///         MineFlipDeterminism. No player acts on the compared days. Each run starts with
///         `log_named_uint("rng-chunk-variant", k)` (0 for a reference); after the assertion
///         that variant k equals the reference, the test emits
///         `log_named_uint("rng-chunk-matched", k)`.
contract MineFlipDeterminismDegenesis is MineFlipHarness, DegenesisWeekOpening {
    function _deployTimestamp() internal pure override(DeployProtocol, DegenesisWeekOpening) returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }

    function _dgwBacklog() internal pure override returns (bool) {
        return true;
    }

    function setUp() public {
        _deployProtocol();
        _degenesisWeek(true);
        assertLt(_dgwClosed(), 7, "fixture: the Degenesis settlement backlog is open");
        stageNone = true;
        harness[address(this)] = true;
        harness[KEEPER] = true;
        harness[PAID] = true;
        harness[CALLER] = true;
        harness[address(vm)] = true;
        for (uint256 i; i < 3; ++i) {
            hostile[i] = new MineFlipHostile(uint8(i), address(game), address(sdgnrs));
            harness[address(hostile[i])] = true;
        }
    }

    /// The Degenesis settlement days at minimum gas: the Degenesis work resumes inside its list
    /// in later calls.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_DegenesisSettlementMinimumGasMatchesTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MIN_GAS, entropy, 2);
        assertEq(diffs, 0, "minimum-gas calls settling the Degenesis backlog diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_MIN_GAS);
        _assertChunkedElsewhere(v, r);
        assertGt(v.resumes[20], 0, "the Degenesis work resumed in a later call");
    }

    /// The Degenesis settlement days at random gas and multiplier.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_DegenesisSettlementRandomGasMatchesTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, entropy, 2);
        assertEq(diffs, 0, "random-gas calls settling the Degenesis backlog diverged from the reference");
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        _assertChunkedElsewhere(v, r);
    }

    /// The Degenesis settlement days with random miners, entries and order.
    /// forge-config: default.fuzz.runs = 1
    function testFuzz_DegenesisSettlementMinersMatchTheReference(uint256 entropy) public {
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MINERS, entropy, 2);
        assertEq(diffs, 0, "miners settling the Degenesis backlog changed an outcome");
        emit log_named_uint("rng-chunk-matched", K_MINERS);
        _assertChunkedElsewhere(v, r);
    }
}

/// @title MineFlipCorroborationDegenesis -- the small Degenesis backlog the gate traces at -vvvvv
/// @notice The same Degenesis week with two buyers per cohort, handed off with its settlement
///         backlog open, run as the large-call reference and as two gas-varying variants (random
///         gas and multiplier; random miners). Each variant is `variant k`, its crank calls, its
///         `rng-chunk-wrote` markers, the equality assertion, `matched k`, and the rollback that
///         ends it.
contract MineFlipCorroborationDegenesis is MineFlipHarness, DegenesisWeekOpening {
    function _deployTimestamp() internal pure override(DeployProtocol, DegenesisWeekOpening) returns (uint256) {
        return DEPLOY_TS_DEGENESIS;
    }

    function _dgwBacklog() internal pure override returns (bool) {
        return true;
    }

    function _dgwBuyers(uint256) internal pure override returns (uint256) {
        return 2;
    }

    function setUp() public {
        _deployProtocol();
        _degenesisWeek(false);
        stageNone = true;
        harness[address(this)] = true;
        harness[KEEPER] = true;
        harness[PAID] = true;
        harness[CALLER] = true;
        harness[address(vm)] = true;
        for (uint256 i; i < 3; ++i) {
            hostile[i] = new MineFlipHostile(uint8(i), address(game), address(sdgnrs));
            harness[address(hostile[i])] = true;
        }
    }

    function test_corroborateDegenesisSettlementWrites() public {
        capacity = 2_048;
        maxRecords = 2_048;
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_RANDOM, 0x5eed, 1);
        assertEq(diffs, 0, "random-gas calls settling the Degenesis backlog diverged from the reference");
        // The reference run (variant 0) is the baseline both runs are compared to.
        emit log_named_uint("rng-chunk-matched", K_REFERENCE);
        emit log_named_uint("rng-chunk-matched", K_RANDOM);
        emit log_named_uint("corroborate: crank calls (random gas)", v.calls);
        emit log_named_uint("corroborate: reference calls", r.calls);
    }

    function test_corroborateDegenesisSettlementMiners() public {
        capacity = 2_048;
        maxRecords = 2_048;
        (Outcome memory v, Outcome memory r, uint256 diffs) = _differentialAt(K_MINERS, 0x5eed, 1);
        assertEq(diffs, 0, "miners settling the Degenesis backlog changed an outcome");
        // The reference run (variant 0) is the baseline both runs are compared to.
        emit log_named_uint("rng-chunk-matched", K_REFERENCE);
        emit log_named_uint("rng-chunk-matched", K_MINERS);
        emit log_named_uint("corroborate: crank calls (miners)", v.calls);
        emit log_named_uint("corroborate: reference calls", r.calls);
    }
}
