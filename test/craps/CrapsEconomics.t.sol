// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {CrapsViews} from "./CrapsViews.sol";
import {Craps} from "../../contracts/Craps.sol";
import {CrapsPins} from "./CrapsPins.sol";

/// @title Craps economic invariant — can this table print FLIP?
///
/// @notice FLIP has no reserve behind it: a losing wager BURNS and a winning one MINTS. So the
///         question is not whether a house bankroll survives, it is whether the expected mint
///         comes to less than the burn at every round, depth and target a battle may be opened on.
///
/// @dev THE ARGUMENT HOLDS ON EVERY BOARD, a fair one included. Place 4/10 pay 2:1 and place 5/9
///      pay 3:2, the exact true odds of those bets in this ride-to-the-seven-out model, so those
///      four legs carry NO edge. A ticket may name every chip it picks on them, and the dice may
///      scatter the rest there too, so a legal board can be a fair game end to end and the per-leg
///      edge is no floor under anything.
///
///        burn        = bankroll                        (taken at placement, in full)
///        E[won]      <= bankroll                       fair legs are a martingale; the rest bleed
///        E[paid]     = E[won x 1{goal}] < E[won]       A BUST PAYS NOTHING AND IS DELETED
///        =>  E[mint] < burn
///
///      The deletion is what does the work. A run that goes broke chasing its target hands back
///      nothing — not to the player, not to the winner, not to any pot — so whatever it was still
///      holding is simply never re-minted. That is a strictly positive take on every board the
///      table can be dealt, fair legs and all.
///
///      The per-leg edges are pinned by `test_houseEdgeConverges` over 200k hands at 4 sigma in
///      `Craps.t.sol`, the four zeroes included. What is checked HERE is the composition — that a
///      real run, settled by the shipped path with its rounding and its deletion, still comes home
///      short of what it burned.
///
///      Deliberately NOT asserted: a tight match between realised loss and any closed form. Per
///      unit, realised loss has a standard deviation on the order of the stake itself against a
///      mean of a few percent of it, so at any sample size this suite can afford, such an
///      assertion would be measuring noise.
contract CrapsEconomicsTest is CrapsPins {
    CrapsViews internal craps;

    address internal player = makeAddr("player");

    function setUp() public {
        _installPins();
        craps = new CrapsViews();
        // Genesis is a Craps warm-up day; every fixture plays from genesis + 1.
        vm.warp(block.timestamp + 1 days);
    }

    /// @dev The round every fixture here plays, in whole FLIP: ten chips of a hundred.
    uint32 internal constant PLAYED = 1000;

    /// @dev Boards are chip COUNTS: seven of the round's ten, wherever they go.
    function _board(uint256 which) internal pure returns (Craps.Bets memory b) {
        if (which == 0) {
            b.passLine = 3;
            b.place6 = 3;
            b.place8 = 1;
        } else if (which == 1) {
            b.passLine = 2;
            b.place6 = 2;
            b.place8 = 3;
        } else if (which == 2) {
            // THE FAIR BOARD: true odds end to end, expected loss exactly zero on every leg.
            b.place4 = 3;
            b.place5 = 1;
            b.place10 = 3;
        } else if (which == 3) {
            b.place4 = 1;
            b.hard4 = 3;
            b.hard8 = 3;
        } else {
            // As many legs as seven chips can light, with the pass line carrying two.
            b.passLine = 2;
            b.place4 = 1;
            b.place5 = 1;
            b.place6 = 1;
            b.place8 = 1;
            b.place9 = 1;
        }
    }

    /// @notice Over many independent goal runs the REALISED credit — every rounding roll
    ///         included — must land on their summed pre-rounding `won`. Bust remainders are
    ///         intentionally forfeited and therefore excluded from this rounding check.
    function test_theRoundingIsEvNeutralInAggregate() public {
        Craps.Bets memory b = _board(5);
        uint8 bankMult = 4;
        // A take-profit goal (the battle floor) bounds each run's final figure. Without one, the
        // mid-run second chance's repeated double-or-nothing gives `won` a St. Petersburg tail —
        // each survived double halves the odds — whose mean is dominated by rare deep doublings:
        // EV-neutral (proven exactly by the Wald argument) but far too heavy-tailed for a
        // realised-vs-expected mean to converge at any affordable sample size. Capping the run
        // makes this rounding check measurable, and the doubling coin is still exercised hard —
        // a survive is the usual way a run reaches the stop.
        uint16 goalMult = uint16(craps.MIN_BATTLE_GOAL_MULT());

        uint256 expectedWon;
        uint256 expectedCredit;
        uint256 n = 400;

        for (uint256 i = 0; i < n; ++i) {
            (uint256 betId, uint64 slot) =
                _run(craps, player, PLAYED, b, bankMult, goalMult, uint48(i & 1), uint256(keccak256(abi.encode("flipev", i))));
            (uint256 won, uint256 paid) = craps.previewSettlement(betId);
            if (paid != 0) expectedWon += won;
            expectedCredit += paid;
            craps.settleSlot(slot);
        }

        emit log_named_uint("goal returns    ", expectedWon);
        emit log_named_uint("expected credit ", expectedCredit);
        emit log_named_uint("realised credit ", coinflip.totalCredited());

        // Centred, not shaded upward: the rounding granule is tiny against 400 runs, so the two
        // totals sit almost exactly on each other.
        assertGt(expectedWon, 0, "no goal run came home");
        assertEq(coinflip.totalCredited(), expectedCredit, "previewed credit != realised credit");
        assertApproxEqRel(coinflip.totalCredited(), expectedWon, 0.02e18, "rounding drifted from goal returns");
        // A run's winnings are CREDIT, never a mint: only an uncontested bounty refund mints.
        assertEq(flip.totalMinted(), 0, "a run's winnings minted liquid FLIP");
    }

    /// @notice The whole loop, end to end, on an EDGE-BEARING board: burn at placement, run the
    ///         shipped engine, credit the award. What is ASSERTED is the well-powered half — that
    ///         what actually mints falls short of what was burned. The size of the residual is
    ///         REPORTED rather than asserted, because a sample this size can land either way
    ///         without saying anything about the expectation.
    function test_theTableIsANetBurn() public {
        Craps.Bets memory b = _board(4);
        uint8 bankMult = 4;
        uint256 bankroll = uint256(PLAYED) * bankMult;
        // A REACHABLE target, so runs actually come home and the mint is a real number rather
        // than the trivial zero an unreachable goal produces.
        uint16 goalMult = uint16(craps.MIN_BATTLE_GOAL_MULT());

        uint256 burned;
        uint256 rawWon;
        uint256 creditedBefore = coinflip.totalCredited();

        for (uint256 i = 0; i < 600; ++i) {
            uint48 idx = uint48(i & 1);
            (uint256 betId, uint64 slot) =
                _run(craps, player, PLAYED, b, bankMult, goalMult, idx, uint256(keccak256(abi.encode("netburn", i))));

            (uint256 won,) = craps.previewSettlement(betId);
            craps.settleSlot(slot);

            burned += bankroll;
            rawWon += won;
        }
        uint256 minted = coinflip.totalCredited() - creditedBefore;

        emit log_named_uint("burned          ", burned);
        emit log_named_uint("raw won         ", rawWon);
        emit log_named_uint("actually minted ", minted);

        // ASSERTED: what the table gives back is less than what it took. `minted` is the real
        // figure — every busted run contributed exactly zero to it.
        assertLt(minted, burned, "the mint exceeded the burn");
        // And a run's winnings are CREDIT, never a mint: only an uncontested bounty refund mints.
        assertEq(flip.totalMinted(), 0, "a run's winnings minted liquid FLIP");

        // REPORTED: the residual, signed, because a sample this size can land either way without
        // saying anything about the expectation.
        emit log_named_int("net burn (signed)", int256(burned) - int256(minted));
    }

    /// @notice A ticket whose picked chips all sit on the true-odds legs is still a net burn once it
    ///         is a RUN, by two independent margins: the three chips the dice throw onto it carry
    ///         an edge that the escalator's forced action multiplies into a large slice of the
    ///         bankroll, and a bust pays nothing, so what it was holding is deleted.
    function test_aFairBoardRunIsStillANetBurn() public {
        Craps.Bets memory b = _board(2);
        uint8 bankMult = 4;
        uint256 bankroll = uint256(PLAYED) * bankMult;
        uint16 goalMult = uint16(craps.MIN_BATTLE_GOAL_MULT());

        uint256 burned;
        uint256 rawWon;
        uint256 busted;
        uint256 creditedBefore = coinflip.totalCredited();

        for (uint256 i = 0; i < 400; ++i) {
            (uint256 betId, uint64 slot) = _run(
                craps, player, PLAYED, b, bankMult, goalMult, uint48(i & 1), uint256(keccak256(abi.encode("fairburn", i)))
            );
            (uint256 won, uint256 paid) = craps.previewSettlement(betId);
            craps.settleSlot(slot);
            burned += bankroll;
            rawWon += won;
            if (paid == 0) busted += won;
        }
        uint256 minted = coinflip.totalCredited() - creditedBefore;

        emit log_named_uint("fair: burned    ", burned);
        emit log_named_uint("fair: raw won   ", rawWon);
        emit log_named_uint("fair: deleted   ", busted);
        emit log_named_uint("fair: minted    ", minted);

        // The deletion is measurable on its own: what busted runs were still holding accounts for
        // the gap between the raw result and what was minted, to within the award rounding — which
        // is EV-neutral and pinned by `test_theRoundingIsEvNeutralInAggregate`.
        assertGt(busted, 0, "no run busted holding anything: the test proves nothing");
        assertApproxEqRel(rawWon - busted, minted, 0.005e18, "the deleted remainders did not account for the gap");
        // Add every deleted remainder back and the board is STILL a net burn. The seven picked
        // chips carry no edge, so that retention is the three thrown chips, multiplied by how much
        // action the run puts through: a wager that doubles every few shooters forces a run to move
        // many times its own bankroll across the table. Deterministic seeds, so this is a fact
        // about a fixed sample rather than a probabilistic claim.
        assertLt(minted + busted, burned, "the raw result cleared the burn before any deletion");
        emit log_named_int("fair: raw residual", int256(burned) - int256(rawWon));
    }
}
