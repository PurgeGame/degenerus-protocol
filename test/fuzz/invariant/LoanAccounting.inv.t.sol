// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {ChainCallTally, ChainStallProbe} from "../helpers/ChainCallJudge.sol";
import {console} from "forge-std/console.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {DeployProtocol} from "../helpers/DeployProtocol.sol";
import {LoanAccountingHandler} from "../handlers/LoanAccountingHandler.sol";
import {RunFloors, EnvCounters} from "../helpers/RunFloors.sol";

/// @title LoanAccounting -- account loans against an independent spec ledger (docs/ACCOUNT-LOANS.md)
/// @notice After every step:
///         1. every closed loan paid its lender exactly the spec amount (early: P(100+T+4c)/100,
///            at the due level: P(1+5%T)) or the lender owns the account; nothing else happens;
///         2. each lender's claimable + AFKing moved by exactly receipts - principals + sweeps;
///         3. a borrow credits principal - ticket part to AFKing without moving custody, the ticket part (half, whole tickets,
///            past day 20 of the purchase phase, never in the jackpot phase) as entries at the
///            active level, pooled 90/10;
///         4. canonical solvency holds, and no loan, funding, sweep or claim step moves
///            backing - obligations;
///         5. owners, open loans and due lists match the model (a seizure takes exactly the
///            defaulted account and revokes its seller, only acquired accounts are swept, one open
///            loan per account, swap-and-pop lists).
///         `afterInvariant` sets progress floors for borrows (on day 20 and after it), repayment,
///         auto-repayment and seizure (`RunFloors`: once 16 runs have completed, at least half of
///         them must have met each); the handler's fixed opening forces all of them.
/// @dev Campaign size: the repo `[invariant]` default (256 runs x 128 depth).
contract LoanAccountingInvariant is DeployProtocol, EnvCounters {
    LoanAccountingHandler public handler;

    function setUp() public {
        _deployProtocol();
        vm.warp(block.timestamp + 1 days);
        handler = new LoanAccountingHandler(game, sdgnrs, vault);
        handler.init();
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = handler.step.selector;
        targetSelector(StdInvariant.FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function _noViolations(uint256 inv) internal view {
        (uint256 n, string memory first) = handler.violations(inv);
        assertEq(n, 0, first);
    }

    function invariant_closedLoansPaidSpecOrSeized() public view {
        handler.judgeCheck("LoanAccounting");
        _noViolations(1);
    }

    function invariant_lenderLedger() public view {
        _noViolations(2);
        handler.checkLedger();
    }

    function invariant_borrowCredit() public view {
        _noViolations(3);
    }

    function invariant_solvency() public view {
        _noViolations(4);
        handler.checkSolvency();
    }

    function invariant_ownershipAndDueLists() public view {
        _noViolations(5);
        handler.checkOwnership();
    }

    /// @notice Progress floors judged over the campaign (`RunFloors`), plus a coverage report accumulated
    ///         across runs.
    function afterInvariant() public {
        ChainCallTally.tally("LoanAccounting", handler);
        ChainStallProbe.check("LoanAccounting", address(game), mockVRF);
        assertEq(
            handler.ghost_fallbackAtAdequateGas(),
            0,
            "the seeder had to finish a SeizeLoans worker that was given at least the admission minimum gas"
        );
        RunFloors.check("borrows", handler.ghost_borrows() > 0, "no borrow");
        RunFloors.check("ticketBorrows", handler.ghost_ticketBorrows() > 0, "no late-window borrow");
        RunFloors.check("day20Borrows", handler.ghost_day20Borrows() > 0, "no borrow on the day-20 boundary");
        RunFloors.check("repays", handler.ghost_repays() > 0, "no repayment");
        RunFloors.check("autoRepays", handler.ghost_autoRepays() > 0, "no auto-repayment");
        RunFloors.check("seizures", handler.ghost_seizures() > 0, "no seizure");

        _tally("LA_RUNS", 1);
        _tally("LA_CALLS", handler.calls());
        _tally("LA_BORROWS", handler.ghost_borrows());
        _tally("LA_TICKET_BORROWS", handler.ghost_ticketBorrows());
        _tally("LA_DAY20_BORROWS", handler.ghost_day20Borrows());
        _tally("LA_JACKPOT_BORROWS", handler.ghost_jackpotBorrows());
        _tally("LA_VAULT_LOANS", handler.ghost_vaultLoans());
        _tally("LA_REPAYS", handler.ghost_repays());
        _tally("LA_REPAYS_CLAIMABLE", handler.ghost_repaysFromClaimable());
        _tally("LA_REPAYS_AFKING", handler.ghost_repaysFromAfking());
        _tally("LA_AUTO_REPAYS", handler.ghost_autoRepays());
        _tally("LA_SEIZURES", handler.ghost_seizures());
        _tally("LA_ORDINARY_SWEEP_REJECTS", handler.ghost_ordinarySweepRejects());
        _tally("LA_CHUNKED", handler.ghost_chunkedSettles());
        _tally("LA_WORKER_ADEQUATE_GAS", handler.ghost_adequateGasRuns());
        _tally("LA_WORKER_STARVED", handler.ghost_starvedRuns());
        _tally("LA_WORKER_CHUNK_CAP_HIT", handler.ghost_workerChunkCapHit());
        _tally("LA_SWEEPS", handler.ghost_sweeps());
        _tally("LA_CLAIMS", handler.ghost_claims());
        _tally("LA_GATE_REJECTS", handler.ghost_gateRejects());
        _tally("LA_CLOSED", handler.ghost_closed());
    }

    /// @dev Adds to a campaign counter and reports its running total.
    function _tally(string memory key, uint256 by) internal {
        console.log(string.concat("LA_REPORT ", key, "=", vm.toString(_bump(key, by))));
    }
}
