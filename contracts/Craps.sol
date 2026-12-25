// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity 0.8.38;

import {EntropyLib} from "./libraries/EntropyLib.sol";
import {RngTags} from "./libraries/RngTags.sol";

/// @title Craps
/// @notice A self-contained, stateless resolver for one craps shooter's hand.
///
///         Every bet is placed once, before the come-out roll, and stays in action until the
///         shooter sevens out. There is no betting between rolls: no Come / Don't Come, no
///         take-downs, no press. The whole hand is a pure function of (bets, seed), which makes it
///         replayable off-chain, fuzzable, and free to call via `eth_call`.
///
///         `_settleSlip` extends the same idea across several hands: one bet set, paid for
///         upfront, played over N consecutive shooters off a single seed and settled once at the
///         end. Nothing is decided between hands any more than between rolls.
///
///         This contract holds no funds and has no state. A wrapper supplies a seed that was
///         unknown when the board was locked and pays the returned bankroll.
///
/// @dev THE BOUNDED-LOSS INVARIANT
///
///      Every bet in this resolver loses at most its own stake, and the sum of stakes is known at
///      bet time. That is not an accident of the payout tables — it is why this exact bet set was
///      chosen:
///
///        * The light side "pays and stays": a win credits winnings only, the stake remains at risk,
///          and the stake is lost when the bet dies. The pass line pays every natural and every
///          point made until its first loss — a come-out craps or the seven-out. Place bets pay
///          many times and die once, on the seven-out; a hardway pays many times and dies on its
///          matching easy total or the seven-out.
///        * Don't Pass is the one wager that does NOT stay: it is a single decision per shooter,
///          settled the first time the dice answer it, and it returns its own stake with the
///          winnings when it wins. A barred twelve is the only push, and it leaves the same wager
///          up for the come-out that follows. So it too loses at most its stake, exactly once.
///
///      So `_stakeFor(b)` is the player's exact maximum loss for one hand and no upfront liability
///      formula is needed. Winnings are unbounded above (a long hand can hit a place number many
///      times), which is the house's problem, not the escrow's.
///
///      What is missing and why:
///
///        * Come and Don't Come are structurally impossible here, not merely inconvenient. A Come
///          bet IS a bet made during a point phase; there is no such thing as placing one before
///          the come-out. Supporting them means accepting a pre-declared betting policy, which
///          turns this resolver into a strategy interpreter. Don't PASS is not in that family — it
///          is placed before the come-out like everything else here.
///        * Field and the one-roll propositions resolve on a single roll, so riding them to the end
///          of a hand means re-arming them every roll. That is what actually breaks bounded loss,
///          and it is why they are out.
///
/// @dev HOUSE RULES PINNED HERE (there is no canonical craps; these are the choices)
///
///        * The board is the basics and nothing else: the pass line, all six place
///          numbers, the two iconic hardways — the hard four and the hard eight — and one dark
///          lane, Don't Pass. There is no Big 6/8, no other hardway, no side lottery
///          (Fire, All/Tall/Small) and no pass odds. In this ride-to-the-seven-out model the
///          pass line runs 2.79% (still the textbook 1.41% per decision), place 4/10 and 5/9
///          pay TRUE ODDS and run exactly 0%, place 6/8 at 7:6 run 2.78%, and the indulgences
///          are the hardways (10% on the eight, 12.5% on the four) and the dark lane,
///          deliberately the dearest seat on the table: Don't Pass pays 3:4 and runs 13.73% per
///          decision.
///        * Stakes are WHOLE FLIP, uint24 per leg: the type itself is the table maximum of
///          16,777,215 FLIP a leg. All payout math retains 10^18 sub-units internally, so
///          fractions pay exactly. The ten legs pack into one 240-bit word.
///        * Place bets and the hardways are OFF on the come-out, the table default, and there is no
///          toggle. Working them changes no house edge — every roll is i.i.d.
///        * Only the final token payment is rounded to whole FLIP; internal fractions survive
///          every hand.
contract Craps {
    /// @dev Internal simulation precision: 10^18 sub-units per whole FLIP, independent of
    ///      the token's zero decimals. Never pass these units to a token or custody contract.
    uint256 internal constant FLIP = 1e18;

    // ---------------------------------------------------------------------------------------
    // Limits and tables
    // ---------------------------------------------------------------------------------------

    /// @notice Hard bound on the length of one hand.
    /// @dev A hand ends on a seven-out, which only a point phase can produce: the hand is a
    ///      four-state process (come-out, point 4/10, 5/9, 6/8) with a seven-out hazard of zero
    ///      on the come-out and 1/6 on a point, mean length ~8.53 rolls. The chance a hand is
    ///      still alive after 512 rolls is ~1.5e-33 — far below any threshold worth pricing. The
    ///      cap exists so the loop provably terminates.
    ///      A hand that hits it has every still-live stake refunded rather than being silently
    ///      confiscated.
    uint256 internal constant _MAX_ROLLS = 512;

    /// @notice Shared roll budget for every bet slip, judged between shooters.
    /// @dev This is what makes a slip settlement's gas a GUARANTEE instead of a probability. The
    ///      shooter cap alone leaves a bounded-but-huge worst case (cap x _MAX_ROLLS rolls); with
    ///      this budget the hard ceiling is `_SLIP_ROLL_BUDGET - 1 + _MAX_ROLLS` rolls however the
    ///      dice fall, since the last shooter admitted may still run a full hand.
    ///      Hitting it is an ordinary stop between shooters; every shooter still settles whole,
    ///      and the budget never cuts a hand mid-roll. A safety bound, not a rule of play: with
    ///      every shooter doubling from `_ESC_FAST_FROM`, none of 286 million simulated runs
    ///      across every strategy reached it (the longest ran 575 rolls and 37 shooters).
    uint256 internal constant _SLIP_ROLL_BUDGET = 600;

    /// @notice Shooter cap on a bet slip. A run does not stop when it wins — it latches the goal
    ///         and plays on — so it needs room past the escalator ceiling at shooter 52. Either
    ///         this cap or `_SLIP_ROLL_BUDGET` ends a run, whichever the dice reach first.
    uint256 internal constant _MAX_SLIP_HANDS = 512;

    /// @notice Shooters between each mandatory doubling of a slip's base wager.
    /// @dev The escalator: shooters 0-2 wager 1x the board, 3-5 wager 2x, 6-8 wager 4x, and so on
    ///      until `_ESC_FAST_FROM`, after which every shooter doubles, capped at `_ESC_CAP`. A
    ///      slip that cannot cover the doubled wager stops between shooters with its remainder
    ///      intact. Deterministic in the hand ordinal, so the whole run is still recomputable
    ///      from the base board and the seed alone.
    uint256 internal constant _ESC_HANDS = 3;

    /// @notice The shooter from which every shooter doubles the wager. Shooter 30 wagers 1,024x.
    ///         About one run in five hundred gets there in the Decimator's shared-dice simulation,
    ///         so it only ends the longest runs sooner.
    uint256 internal constant _ESC_FAST_FROM = 30;

    /// @notice The escalator ceiling, in base-board units. At `uint32.max` the escalator is the
    ///         binding term for as long as a slip can survive it — shooter 51 wagers
    ///         2,147,483,648x and 52 onward wagers the ceiling.
    uint256 internal constant _ESC_CAP = type(uint32).max;

    /// @dev The slip loop's own cursor, one stack word (see the note in `_settleSlip`):
    ///        bits  0..14  hands played
    ///        bit  15      GOAL QUALIFIED, latched
    ///        bits 16..47  this round's mandatory multiplier
    ///        bits 48..79  the roll-log cursor
    ///      The latch sits UNDER the log rather than over it so the log stays the top of the word
    ///      and every read of it is a bare shift. Fifteen bits is sixty-four times the widest
    ///      hand cap either product uses.
    uint256 private constant _CUR_HANDS_MASK = 0x7FFF;
    uint256 private constant _CUR_QUALIFIED = 1 << 15;
    uint256 private constant _CUR_MULT_SHIFT = 16;
    uint256 private constant _CUR_MULT_MASK = 0xFFFFFFFF;
    uint256 private constant _CUR_LOG_SHIFT = 48;
    /// @dev The two slices the next round inherits from this one: the latch and the multiplier.
    uint256 private constant _CUR_CARRY_MASK = (_CUR_MULT_MASK << _CUR_MULT_SHIFT) | _CUR_QUALIFIED;

    /// @dev Extra percentage points on HOT profit when this seat is the shooter. Both bonuses
    ///      apply only after the threshold, add before one floor, and never boost early profit.
    uint256 internal constant _ROTATION_UPLIFT = 30;
    /// @dev Where `boost` carries the rotation turn: `offset + 1` above the two schedule bytes,
    ///      zero for no turn within the run's bound.
    uint256 internal constant _BOOST_TURN_SHIFT = 16;

    /// @dev The six totals that can be a point.
    uint256 internal constant _POINT_TOTALS_MASK = (1 << 4) | (1 << 5) | (1 << 6) | (1 << 8) | (1 << 9) | (1 << 10);

    /// @dev ONE HAND'S DICE ON ONE WORD, the same for every board that sits on it. Every payout is
    ///      linear in the stakes, so a hand is fully described by how often each leg was paid. Ten
    ///      ten-bit lanes count that, low bits first (a hand has at most `_MAX_ROLLS` = 512 rolls,
    ///      so no lane can carry into the next):
    ///        lanes 0..2   place wins on 4, 5, 6        lane 3  pass-line wins
    ///        lanes 4..6   place wins on 8, 9, 10       lane 7  hard fours    lane 8  hard eights
    ///        lane  9      the don't-pass win, zero or one: it is one decision per shooter
    ///      Above them:
    ///        bits 100..199  the same ten lanes for the HOT part of the hand alone
    ///        bits 200..209  rolls thrown, never zero
    ///        bits 210..214  how it ended: seven-out, and what a hand cut short still had up
    uint256 private constant _HAND_LANES_MASK = (1 << 100) - 1;
    uint256 private constant _HAND_LANE_MASK = 0x3FF;
    uint256 private constant _HAND_HOT_SHIFT = 100;
    uint256 private constant _HAND_ROLLS_SHIFT = 200;
    uint256 private constant _HAND_SEVEN_OUT = 1 << 210;
    uint256 private constant _HAND_PASS_LIVE = 1 << 211;
    uint256 private constant _HAND_HARD4_LIVE = 1 << 212;
    uint256 private constant _HAND_HARD8_LIVE = 1 << 213;
    /// @dev Don't Pass is UNRESOLVED, not merely staked: it is cleared the moment the wager wins
    ///      or loses, which is what makes it at most one decision per shooter and what tells a
    ///      roll-cap truncation whether the stake is still owed back.
    uint256 private constant _HAND_DONT_LIVE = 1 << 214;
    uint256 private constant _LANE_PASS = 1 << 30;
    uint256 private constant _LANE_HARD4 = 1 << 70;
    uint256 private constant _LANE_HARD8 = 1 << 80;
    uint256 private constant _LANE_DONT_SHIFT = 90;

    /// @dev Hands a shared dice table remembers. Every seat of a field throws the same dice, so a
    ///      settle batch rolls each hand once. A longer run rolls its later hands for itself.
    uint256 internal constant _DICE_TABLE_HANDS = 32;

    /// @dev The slip loop's memory scratch: words 0..9 what one count in each lane pays, then
    uint256 private constant _U_DONT_STAKE = 10; // the don't-pass stake, principal inside its win
    uint256 private constant _U_BOOST = 11; // the packed schedule
    uint256 private constant _U_STAKE = 12; // the whole board's stake
    uint256 private constant _U_LIMITS = 13; // hand cap, roll budget and dice table (`_settleSlip`)
    uint256 internal constant _LIM_ROLLS_SHIFT = 64;
    uint256 internal constant _LIM_DICE_SHIFT = 128;

    // ---------------------------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------------------------

    /// @notice Everything the player puts down before the come-out roll. Any leg may be zero.
    ///         All stakes are WHOLE FLIP; the uint24 fields make 16,777,215 FLIP the table max per
    ///         leg, and the whole slip fits one storage slot.
    /// @param passLine   Pass Line: every natural and every point made pays 1:1 and the line stays
    ///                   up; dies on its first come-out craps or the seven-out.
    /// @param place4     Place 4: pays TRUE ODDS, 2:1 on every 4, and stays up; the stake is lost
    ///                   on the 7. A fair leg — the table takes nothing from it.
    /// @param place5     Place 5: 3:2, also true odds, same shape.
    /// @param place6     Place 6: 7:6, same shape. The one place leg that still carries an edge.
    /// @param place8     Place 8: 7:6, same shape.
    /// @param place9     Place 9: 3:2, same shape.
    /// @param place10    Place 10: 2:1, same shape.
    /// @param hard4      The hard four: 2-2 pays 7:1 and stays up; dies on an easy 4 or the 7.
    /// @param hard8      The hard eight: 4-4 pays 9:1 and stays up; dies on an easy 8 or the 7.
    /// @param dontPass   Don't Pass: ONE decision per shooter, and the only wager here that does
    ///                   not stay. It wins on a come-out 2 or 3 and on the seven-out, loses on a
    ///                   come-out 7 or 11 and on the point made, and pushes on a barred 12 — which
    ///                   leaves it up for the next come-out. A win returns the stake plus 3:4; a
    ///                   loss returns nothing. Deliberately the dearest leg on the table.
    struct Bets {
        uint24 passLine;
        uint24 place4;
        uint24 place5;
        uint24 place6;
        uint24 place8;
        uint24 place9;
        uint24 place10;
        uint24 hard4;
        uint24 hard8;
        uint24 dontPass;
    }

    /// @notice Why a bet slip stopped playing.
    enum SlipStop {
        Bust, // stopped before the goal: below half a round, a lost second-chance flip or a hard bound
        Goal // the bankroll reached the chosen target
    }

    /// @notice The full account of one bet-slip run: the same wager repeated shooter after shooter
    ///         out of a bankroll. Reaching the goal latches the win and the run plays on behind
    ///         the goal as a protected reserve; the run stops when it cannot post the next
    ///         shooter or hits a hard execution bound — a bust before the latch, a Goal after it.
    /// @param bankrollIn   What the slip started with.
    /// @param bankrollOut  What was left when it stopped — the settlement figure. Includes any
    ///                     sub-stake remainder; stopping never confiscates it.
    /// @param peakBankroll THE HIGH POINT: the largest bankroll the run ever held at a COMPLETED
    ///                     shooter boundary, starting at `bankrollIn`. Sampled once per shooter,
    ///                     after that shooter's return and boost have landed — never before a
    ///                     stake, never after one, never mid-hand. It is a RANKING figure and a
    ///                     record candidate; it is never what a slip is paid.
    /// @param handsPlayed  Shooters actually played.
    /// @param unitsPlayed  Base-board units wagered across the run — the sum of each round's
    ///                     escalating mandatory multiplier. Only equals `handsPlayed` before the
    ///                     escalator first doubles.
    /// @param totalRolls   Dice rolls across the run.
    /// @param stop         Why it ended.
    struct SlipResult {
        uint256 bankrollIn;
        uint256 bankrollOut;
        uint256 peakBankroll;
        uint256 handsPlayed;
        uint256 unitsPlayed;
        uint256 totalRolls;
        SlipStop stop;
        /// @dev Longest shared hand: rolls in bits 9..18, (511 - hand ordinal) below.
        ///      Larger wins; equal lengths favor the earlier hand. Zero means no hand played.
        uint256 hottestHand;
    }

    // ---------------------------------------------------------------------------------------
    // Entry points
    // ---------------------------------------------------------------------------------------

    /// @dev The slip engine: the same wager repeated shooter after shooter out of a bankroll. It
    ///      returns a scalar run receipt; per-leg books and per-hand ledgers are not retained.
    ///
    ///      Stop conditions are judged BETWEEN shooters, in this order: goal first (so a run that
    ///      is simultaneously at goal and out of the next stake counts as a win), then the hard
    ///      bounds, then affordability. A round short of even half its escalating wager busts
    ///      outright; one that can cover between half and all of it takes a single committed
    ///      double-or-nothing on the whole bankroll — surviving doubles it (enough to cover the
    ///      round) and plays on, losing ends the slip with nothing. Each played round escrows its wager — the base board times
    ///      the escalating mandatory multiplier (see `_ESC_HANDS`) — out of the bankroll, plays one
    ///      hand, and credits back whatever it returned; the bounded-loss invariant is exactly what
    ///      makes the escrow subtraction safe unchecked after the affordability check. A busted
    ///      bankroll keeps its remainder.
    ///
    ///      THE HIGH WATER. The goal is not a finish line: the first time the bankroll reaches it
    ///      between shooters, the win LATCHES and the run plays ON. Every slip this engine settles
    ///      works this way — a custom table and a protocol-scheduled Dice Run play by the same
    ///      rules, and differ only in what the WRAPPER does with the result:
    ///
    ///        * the goal becomes a PROTECTED RESERVE. A later shooter is posted only when
    ///          `bankroll - need >= goal`, equality included, so a losing shooter can lower the
    ///          payout and can never lower it through the goal;
    ///        * the survival coin is never taken again — the reserve rule, not a coin, decides
    ///          affordability from the latch on;
    ///        * a hard bound reached AFTER the latch stops as Goal, and one reached before it is
    ///          a bust;
    ///        * `bankrollOut` is the bankroll at the ACTUAL stop. The high point ranks the run and
    ///          feeds the records; it is never paid.
    ///
    ///      Because every payout is linear in the stakes, a q-unit round is EXACTLY q times the
    ///      base hand: the engine rolls the base board once and scales, which is what keeps the
    ///      dice log that of the base board however far the escalator has climbed.
    ///
    ///      Hot profit begins after the schedule's roll threshold, shared by the table.
    ///      Rotation adds 30 percentage points on the same hot profit. Both are floored together
    ///      in the base hand before escalation and the next affordability/goal check.
    ///
    ///      Loop state note: `cur` packs the hand counter, the round's mandatory multiplier, the
    ///      roll cursor and the goal latch into one stack slot (see `_CUR_HANDS_MASK`) — via-IR
    ///      runs out of stack here with them separate.
    /// @param b          The slip's chip stakes to play, shooter after shooter.
    /// @param seed       The window's shooter seed.
    /// @param bankroll   The bankroll the run starts on, in internal 10^18 sub-units.
    /// @param goal       The bankroll that latches a Goal, in internal 10^18 sub-units.
    /// @param cap        Shooter cap on the run.
    /// @param rollBudget Roll cap on the run, judged between shooters; a budget below `_MAX_ROLLS`
    ///                   is exact, cutting the last hand where it runs out.
    /// @param salt       The seat key, which seasons the survival coin: an owner's wallet ID,
    ///                   or a 160-bit hash of the word and bet id.
    /// @param boost Packed schedule: the hot roll threshold in bits 0..7, the percent
    ///              added to subsequent-roll profit in bits 8..15, and above them the
    ///              ONE-BASED hand ordinal of this seat's rotation turn, or zero for none. Zero
    ///              is no schedule.
    /// @return r The run: bankroll in and out, its peak, hands, units, rolls and the stop.
    function _settleSlip(
        Bets memory b,
        bytes32 seed,
        uint256 bankroll,
        uint256 goal,
        uint256 cap,
        uint256 rollBudget,
        uint256 salt,
        uint256 boost
    ) internal pure returns (SlipResult memory r) {
        // No run comes near 2^64 hands or rolls, so a wider bound is the same bound, and neither
        // can reach the field above it.
        if (cap > type(uint64).max) cap = type(uint64).max;
        if (rollBudget > type(uint64).max) rollBudget = type(uint64).max;
        return _settleSlip(b, seed, bankroll, goal, cap | (rollBudget << _LIM_ROLLS_SHIFT), salt, boost);
    }

    /// @dev The same run off a dice table shared by a field.
    /// @param limits Hand cap in bits 0..63, roll budget in bits 64..127 and above them the memory
    ///               address of the table, zero for none: `_DICE_TABLE_HANDS` words, zeroed before
    ///               the first use and used for one seed, one hot threshold and an uncut budget only.
    function _settleSlip(
        Bets memory b,
        bytes32 seed,
        uint256 bankroll,
        uint256 goal,
        uint256 limits,
        uint256 salt,
        uint256 boost
    ) internal pure returns (SlipResult memory r) {
        r.bankrollIn = bankroll;
        r.peakBankroll = bankroll;
        // What one count in each of a hand's ten lanes pays this board. A win on the light side pays
        // winnings only; the one winning Don't Pass returns its stake with them.
        uint256[14] memory u;
        unchecked {
            u[0] = uint256(b.place4) * (2 * FLIP);
            u[1] = (uint256(b.place5) * (3 * FLIP)) / 2;
            u[2] = (uint256(b.place6) * (7 * FLIP)) / 6;
            u[3] = uint256(b.passLine) * FLIP;
            u[4] = (uint256(b.place8) * (7 * FLIP)) / 6;
            u[5] = (uint256(b.place9) * (3 * FLIP)) / 2;
            u[6] = uint256(b.place10) * (2 * FLIP);
            u[7] = uint256(b.hard4) * (7 * FLIP);
            u[8] = uint256(b.hard8) * (9 * FLIP);
            u[9] = uint256(b.dontPass) * FLIP + (uint256(b.dontPass) * (3 * FLIP)) / 4;
            u[_U_DONT_STAKE] = uint256(b.dontPass) * FLIP;
        }
        // A zero hot threshold uses twelve rolls, including rotation-only schedules.
        u[_U_BOOST] = boost & 0xFF == 0 ? boost | 12 : boost;
        u[_U_STAKE] = _stakeFor(b);
        u[_U_LIMITS] = limits;

        unchecked {
            uint256 cur;
            while (true) {
                // THE GOAL, judged once. The slip does not stop on it — it LATCHES and plays
                // on, and the latch is what every branch below then reads.
                if (cur & _CUR_QUALIFIED == 0 && goal != 0 && bankroll >= goal) {
                    r.stop = SlipStop.Goal;
                    cur |= _CUR_QUALIFIED;
                }
                // A hard bound is an ordinary bust BEFORE the goal and an ordinary stop after it.
                // Bust is enum zero and a latched goal has already written its verdict, so a bare
                // break says both; the battle wrapper forfeits a busted run's remainder.
                if (
                    cur & _CUR_HANDS_MASK == uint64(limits)
                        || (cur >> _CUR_LOG_SHIFT) - (cur & _CUR_HANDS_MASK) >= uint64(limits >> _LIM_ROLLS_SHIFT)
                ) {
                    break;
                }

                {
                    uint256 q = _escOf(cur & _CUR_HANDS_MASK);
                    uint256 need = u[_U_STAKE] * q;
                    if (cur & _CUR_QUALIFIED != 0) {
                        // THE PROTECTED RESERVE. Past the goal the run wagers only what it holds
                        // ABOVE it, so the bounded-loss invariant makes the win unlosable: the
                        // worst this shooter can do is give back `need`, which lands exactly on
                        // the goal. Equality is playable; anything short of it retires the run.
                        if (bankroll - goal < need) break;
                    } else if (bankroll * 2 < need) {
                        // Short of even half the round: no second chance, the slip busts.
                        r.stop = SlipStop.Bust;
                        break;
                    } else if (bankroll < need) {
                        // Between half and a full round: the table's survival coin for this round —
                        // the same double-or-nothing that would decide a run of this length at the
                        // end — rides the whole bankroll. Surviving doubles it, enough to cover
                        // exactly this round, and play continues; losing ends the slip with nothing.
                        // It is a PRE-GOAL instrument only: past the latch the reserve decides.
                        if (_survived(seed, cur & _CUR_HANDS_MASK, salt)) {
                            bankroll += bankroll;
                        } else {
                            bankroll = 0;
                            r.stop = SlipStop.Bust;
                            break;
                        }
                    }
                    cur = (cur & ~(_CUR_MULT_MASK << _CUR_MULT_SHIFT)) | (q << _CUR_MULT_SHIFT);
                }

                bankroll -= ((cur >> _CUR_MULT_SHIFT) & _CUR_MULT_MASK) * u[_U_STAKE];

                uint256 hand = _handAt(seed, cur, u);
                // Keep hand telemetry off the resolver's live Solidity stack. The eighth
                // receipt word is hottestHand.
                assembly ("memory-safe") {
                    let heat := or(shl(9, and(shr(200, hand), 0x3ff)), sub(511, and(cur, 0x7fff)))
                    let target := add(r, 0xe0)
                    if gt(heat, mload(target)) { mstore(target, heat) }
                }
                // Both bonuses add before the one floor in `_payHand`.
                bankroll += ((cur >> _CUR_MULT_SHIFT) & _CUR_MULT_MASK) * _payHand(
                    b, hand, u, ((u[_U_BOOST] >> 8) & 0xFF)
                        + ((u[_U_BOOST] >> _BOOST_TURN_SHIFT) == (cur & _CUR_HANDS_MASK) + 1 ? _ROTATION_UPLIFT : 0)
                );
                // ACCUMULATED IN MEMORY, not on the stack. The loop's live set is what decides
                // whether via-IR can allocate this frame at all, and the running handle is the one
                // figure in it that nothing inside the loop reads back.
                r.unitsPlayed += (cur >> _CUR_MULT_SHIFT) & _CUR_MULT_MASK;
                // THE HIGH POINT, sampled here and nowhere else: one completed shooter, its return
                // and its boost already banked, before the next round's stake leaves again.
                if (bankroll > r.peakBankroll) r.peakBankroll = bankroll;
                cur = (((cur >> _CUR_LOG_SHIFT) + ((hand >> _HAND_ROLLS_SHIFT) & _HAND_LANE_MASK) + 1) << _CUR_LOG_SHIFT)
                    | (cur & _CUR_CARRY_MASK) | ((cur & _CUR_HANDS_MASK) + 1);
            }

            r.handsPlayed = cur & _CUR_HANDS_MASK;
            r.bankrollOut = bankroll;
            r.totalRolls = (cur >> _CUR_LOG_SHIFT) - (cur & _CUR_HANDS_MASK);
        }
    }

    /// @dev The next hand's dice: out of the shared table when there is one, rolled otherwise.
    ///
    ///      A roll budget shorter than one hand is EXACT: the hand is cut where the budget runs out —
    ///      at least one roll, since the slip loop stops once it is spent — and refunds whatever is
    ///      still live, the rule `_MAX_ROLLS` already applies. A budget of a hand or more keeps its
    ///      between-shooters meaning.
    function _handAt(bytes32 seed, uint256 cur, uint256[14] memory u)
        private pure returns (uint256 hand)
    {
        unchecked {
            uint256 ordinal = cur & _CUR_HANDS_MASK;
            uint256 spot = u[_U_LIMITS] >> _LIM_DICE_SHIFT;
            if (spot != 0) {
                if (ordinal < _DICE_TABLE_HANDS) {
                    spot += ordinal << 5;
                    assembly ("memory-safe") { hand := mload(spot) }
                    if (hand != 0) return hand;
                } else spot = 0;
            }
            hand = uint64(u[_U_LIMITS] >> _LIM_ROLLS_SHIFT);
            hand = _rollHand(
                handSeed(seed, ordinal),
                hand < _MAX_ROLLS ? hand + ordinal - (cur >> _CUR_LOG_SHIFT) : _MAX_ROLLS,
                u[_U_BOOST] & 0xFF
            );
            if (spot != 0) assembly ("memory-safe") { mstore(spot, hand) }
        }
    }

    /// @notice Total staked across every leg of `b` — one hand's charge.
    /// @dev What an escrow must collect up front, and the exact ceiling on what the player can
    ///      lose. A session sums it over its hands, each scaled by the escalator `_escOf(hand)`.
    function _stakeFor(Bets memory b) internal pure returns (uint256 total) {
        // Stakes are whole FLIP; the simulated charge uses 10^18 sub-units. Bounded far below 2^256: ten uint24 legs.
        unchecked {
            total =
                (uint256(b.passLine)
                        + uint256(b.place4)
                        + uint256(b.place5)
                        + uint256(b.place6)
                        + uint256(b.place8)
                        + uint256(b.place9)
                        + uint256(b.place10)
                        + uint256(b.hard4)
                        + uint256(b.hard8)
                        + uint256(b.dontPass)) * FLIP;
        }
    }

    /// @notice The seed for hand `i` of a run seeded by `seed`, so a single hand can be replayed
    ///         on its own.
    function handSeed(bytes32 seed, uint256 i) internal pure returns (bytes32 h) {
        return bytes32(EntropyLib.hash3(RngTags.CRAPS_HAND, uint256(seed), i));
    }

    // ---------------------------------------------------------------------------------------
    // Core
    // ---------------------------------------------------------------------------------------

    /// @dev One shooter's hand, dice only: it consumes the random stream, applies the state
    ///      transitions of the full rules and counts what they pay per unit of each leg
    ///      (`_HAND_LANES_MASK`). No board is read, so one roll of the dice serves a whole field.
    ///
    ///      `test/craps` grades hand and payment against an independent implementation of the same
    ///      rules off the identical seed.
    /// @param maxRolls The hand's roll bound, 1..512.
    /// @param hotFrom  Rolls thrown before profit turns hot.
    function _rollHand(bytes32 seed, uint256 maxRolls, uint256 hotFrom) private pure returns (uint256 hand) {
        unchecked {
            uint256 live = _HAND_PASS_LIVE | _HAND_HARD4_LIVE | _HAND_HARD8_LIVE | _HAND_DONT_LIVE;
            uint256 cold;
            uint256 point;
            uint256 i;
            for (; i < maxRolls; ++i) {
                if (i == hotFrom) cold = hand;
                uint256 w = EntropyLib.hash3(RngTags.CRAPS_ROLL, uint256(seed), i);
                uint256 d = uint256(uint32(w)) % 6;
                w = uint256(uint32(w >> 32)) % 6;
                uint256 t = d + w + 2;
                if (_POINT_TOTALS_MASK & (1 << t) != 0) {
                    if (point == 0) {
                        // The roll that sets the point pays nothing: place bets and hardways are
                        // off on the come-out.
                        point = t;
                        continue;
                    }
                    hand += 1 << ((t - 4) * 10);
                    if (t & 3 == 0) {
                        // A hard four or eight pays and stays up; the first easy one takes it down.
                        uint256 way = t == 4 ? _HAND_HARD4_LIVE : _HAND_HARD8_LIVE;
                        if (live & way != 0) {
                            if (d == w) hand += t == 4 ? _LANE_HARD4 : _LANE_HARD8;
                            else live ^= way;
                        }
                    }
                    if (t == point) {
                        if (live & _HAND_PASS_LIVE != 0) hand += _LANE_PASS;
                        live &= ~_HAND_DONT_LIVE;
                        point = 0;
                    }
                } else if (point != 0) {
                    if (t == 7) {
                        if (live & _HAND_DONT_LIVE != 0) hand += 1 << _LANE_DONT_SHIFT;
                        live |= _HAND_SEVEN_OUT;
                        break;
                    }
                } else if (t == 7 || t == 11) {
                    if (live & _HAND_PASS_LIVE != 0) hand += _LANE_PASS;
                    live &= ~_HAND_DONT_LIVE;
                } else {
                    // 2, 3 and 12: the line loses. A 12 is barred, so the dark wager neither wins
                    // nor loses on it: it stays live and rides into the next come-out.
                    live &= ~_HAND_PASS_LIVE;
                    if (t != 12 && live & _HAND_DONT_LIVE != 0) {
                        hand += 1 << _LANE_DONT_SHIFT;
                        live &= ~_HAND_DONT_LIVE;
                    }
                }
            }
            // The loop index on seven-out is zero-based; on a cap it is the count.
            // Requiring maxRolls > threshold excludes a cap exactly at the threshold.
            // No lane ever falls, so the subtraction cannot borrow between lanes.
            if (maxRolls > hotFrom && i >= hotFrom) hand |= (hand - cold) << _HAND_HOT_SHIFT;
            hand |= live | ((live & _HAND_SEVEN_OUT == 0 ? maxRolls : i + 1) << _HAND_ROLLS_SHIFT);
        }
    }

    /// @dev What one hand returns to one board: everything the dice paid, the bonus on the hot
    ///      part, and the refunds of a hand that was cut short.
    ///
    ///      512 rolls of the whole board at the uint24 leg maximum come to under 2^98. Even an
    ///      arbitrary uint8 hot percentage (at most 255) plus the fixed rotation 30 keeps the boosted
    ///      return below 2^100, the numerator below 2^107 and the uint32 escalation below 2^132.
    /// @param pct Percentage points on the hot profit.
    function _payHand(Bets memory b, uint256 hand, uint256[14] memory u, uint256 pct)
        private pure returns (uint256 returned)
    {
        unchecked {
            returned = _lanePay(hand, u);
            // ELIGIBLE PROFIT is winnings only: the light side's never include their own stake, and
            // a winning dark wager's stake is taken back out here. The roll-cap refunds below are
            // principal and are added after, so a truncated hand can never have its stake boosted.
            uint256 hot = (hand >> _HAND_HOT_SHIFT) & _HAND_LANES_MASK;
            if (hot != 0) returned += (_lanePay(hot, u) - (hot >> _LANE_DONT_SHIFT) * u[_U_DONT_STAKE]) * pct / 100;

            if (hand & _HAND_SEVEN_OUT == 0) {
                uint256 up = uint256(b.place4) + b.place5 + b.place6 + b.place8 + b.place9 + b.place10;
                if (hand & _HAND_PASS_LIVE != 0) up += b.passLine;
                if (hand & _HAND_HARD4_LIVE != 0) up += b.hard4;
                if (hand & _HAND_HARD8_LIVE != 0) up += b.hard8;
                // A hand cut off by the roll cap owes an UNDECIDED dark wager its stake back, and
                // owes a decided one nothing: the liveness bit is exactly that distinction.
                if (hand & _HAND_DONT_LIVE != 0) up += b.dontPass;
                returned += up * FLIP;
            }
        }
    }

    /// @dev Ten lane counts times what one count in each lane pays.
    function _lanePay(uint256 lanes, uint256[14] memory u) private pure returns (uint256 sum) {
        unchecked {
            sum = (lanes & _HAND_LANE_MASK) * u[0];
            sum += ((lanes >> 10) & _HAND_LANE_MASK) * u[1];
            sum += ((lanes >> 20) & _HAND_LANE_MASK) * u[2];
            sum += ((lanes >> 30) & _HAND_LANE_MASK) * u[3];
            sum += ((lanes >> 40) & _HAND_LANE_MASK) * u[4];
            sum += ((lanes >> 50) & _HAND_LANE_MASK) * u[5];
            sum += ((lanes >> 60) & _HAND_LANE_MASK) * u[6];
            sum += ((lanes >> 70) & _HAND_LANE_MASK) * u[7];
            sum += ((lanes >> 80) & _HAND_LANE_MASK) * u[8];
            sum += ((lanes >> 90) & _HAND_LANE_MASK) * u[9];
        }
    }

    /// @dev THE ESCALATOR: the mandatory wager for shooter `hand`, in base-board units — doubling
    ///      every `_ESC_HANDS` shooters, then every shooter from `_ESC_FAST_FROM`, capped at
    ///      `_ESC_CAP`. Surviving the table means outracing this: a slip cannot flat-grind
    ///      forever, because the floor under its wager keeps rising.
    ///
    ///      The shift is never taken past 31. The ceiling fits a uint32, so a 32nd doubling has
    ///      already passed it — which makes the branch exact rather than defensive, and keeps a
    ///      wide hand cap from shifting a literal off the end of the word.
    function _escOf(uint256 hand) internal pure returns (uint256 esc) {
        unchecked {
            uint256 shift = hand < _ESC_FAST_FROM
                ? hand / _ESC_HANDS
                : hand - _ESC_FAST_FROM + _ESC_FAST_FROM / _ESC_HANDS;
            esc = shift < 32 ? 1 << shift : _ESC_CAP;
        }
    }

    /// @dev The fair, committed second-chance coin for round `n`. Salting by the round keeps each
    ///      affordability decision on its own coin, and salting by the SEAT KEY keeps one seat's
    ///      coin off every other seat's: the shooter is the table's, but a bust is not, so two
    ///      seats reaching the same round do not live or die together. The key is the owner for a
    ///      paid seat in a day-derived window and a hash of the word and bet id otherwise. Apart
    ///      from the word, every input was fixed before the word existed, so settlement order
    ///      cannot change the result. It is the same key the board scatter uses, so a seat's whole
    ///      run is decorrelated from the field by one key.
    function _survived(bytes32 seed, uint256 n, uint256 salt) internal pure returns (bool) {
        return EntropyLib.hash4(RngTags.CRAPS_SURVIVAL, uint256(seed), n, salt) & 1 == 1;
    }

    /// @dev THE MERIT VERDICT as one lexicographic scalar, so the common fold is one comparison.
    ///      Built by `_rankOf`. One hundred and five
    ///      bits, most significant first:
    ///
    ///        bit  104     GOAL. Every goal beats every bust.
    ///        bits 60..103 THE PRIMARY, read one way for each stop:
    ///                       * a goal ranks on its HIGH POINT, in whole FLIP;
    ///                       * a bust ranks on shooters completed (bits 94..103), then on
    ///                         whether it kept anything (bit 93: a remainder of a whole FLIP or
    ///                         more beats a run the survival coin took to zero), then on its
    ///                         HIGH POINT (bits 60..92, whole FLIP, saturated).
    ///        bits 16..59  THE MONEY: the raw ENDING bankroll in whole FLIP — a goal's payout
    ///                     figure, a bust's surviving remainder — never the high point.
    ///        bits  0..15  reserved, always zero.
    ///
    ///      Exact equality is resolved separately by the table word's deterministic ordering of
    ///      bet ids, so settlement order cannot choose the winner.
    ///
    ///      BOTH MONEY FIELDS SATURATE rather than mask. A mask would wrap a seventeen-trillion-
    ///      FLIP figure to a small one and rank it WORSE; saturating can only ever fail to
    ///      separate two runs that are already past the horizon, and the comparison then falls
    ///      through to the next field. A custom bankroll is at most 25 x 16,777,215 FLIP, so
    ///      reaching the 44-bit ceiling takes a run of over 40,000x that bankroll. A bust's
    ///      33-bit high point saturates at 8,589,934,591 FLIP, about 20.5x that bankroll, so two
    ///      busts of a custom goal above it can tie on the high point and rank on the remainder.
    uint256 internal constant _SC_GOAL_BIT = 1 << 104;
    uint256 internal constant _SC_PRIMARY_SHIFT = 60;
    uint256 internal constant _SC_PRIMARY_MASK = 0xFFFFFFFFFFF;
    uint256 internal constant _SC_WON_SHIFT = 16;
    uint256 internal constant _SC_WON_MASK = 0xFFFFFFFFFFF;
    /// @dev A bust's primary, packed: shooters completed, then the kept-anything bit, then the
    ///      high point. `_MAX_SLIP_HANDS` (512) fits the ten hand bits.
    uint256 internal constant _SC_BUST_HANDS_SHIFT = 34;
    uint256 internal constant _SC_BUST_LEFT_BIT = 1 << 33;
    uint256 internal constant _SC_BUST_PEAK_MASK = (1 << 33) - 1;

    /// @dev THE COMPARATOR, as one lexicographic scalar (see `_SC_GOAL_BIT`) — everything but the
    ///      reserved low bits, which remain zero.
    ///
    ///      A GOAL BEATS EVERY BUST, and there is ONE comparator for both products:
    ///
    ///        * GOALS race on the HIGH POINT, then on the ending bankroll. A run latches its win
    ///          and plays on, so how fast it got there is no merit; how far it got is.
    ///        * BUSTS race on shooters completed, then on whether they kept anything, then on the
    ///          HIGH POINT, then on the remainder still held. A shared shooter ends many runs on
    ///          the same hand, so length alone ties often; the high point separates them before
    ///          the coin is needed.
    function _rankOf(SlipResult memory r) internal pure returns (uint256) {
        unchecked {
            uint256 primary;
            uint256 goalBit;
            uint256 won = _wonComponent(r.bankrollOut);
            if (r.stop == SlipStop.Goal) {
                goalBit = _SC_GOAL_BIT;
                primary = _wonComponent(r.peakBankroll);
            } else {
                uint256 peak = r.peakBankroll / FLIP;
                if (peak > _SC_BUST_PEAK_MASK) peak = _SC_BUST_PEAK_MASK;
                primary = (r.handsPlayed << _SC_BUST_HANDS_SHIFT) | (won != 0 ? _SC_BUST_LEFT_BIT : 0) | peak;
            }
            return goalBit | (primary << _SC_PRIMARY_SHIFT) | (won << _SC_WON_SHIFT);
        }
    }

    /// @dev The money component of a composite score: whole FLIP, SATURATED at the field rather
    ///      than masked into it. The mask would wrap a seventeen-trillion-FLIP return to a small
    ///      one and rank it WORSE; no constructible battle reaches a fortieth of that, but a
    ///      comparator's job is to be right past the horizon too.
    function _wonComponent(uint256 won) internal pure returns (uint256 f) {
        unchecked {
            f = won / FLIP;
            if (f > _SC_WON_MASK) f = _SC_WON_MASK;
        }
    }

    /// @dev Duration schedule by picked chips 0..7: after 12 rolls, add respectively
    ///      30/25/20/18/14/10/7/5 percent of subsequent eligible profit. The low byte
    ///      is the threshold; the next byte is the hot percentage. Custom battles use zero.
    function _shooterBoostTerms(uint256 placed) internal pure returns (uint256) {
        return (0x050c070c0a0c0e0c120c140c190c1e0c >> (placed << 4)) & 0xFFFF;
    }

    /// @dev Where the dark side sits in a packed board: ten three-bit legs, the don't-pass leg
    ///      last, so a whole legal board occupies thirty bits.
    uint256 internal constant _CHIP_DONT_SHIFT = 27;
    uint256 internal constant _CHIP_DONT_MASK = 7;

    /// @dev Packed counts back into the board they stand for, at this slot's chip.
    function _boardFrom(uint256 packed, uint256 chipFlip) internal pure returns (Bets memory b) {
        unchecked {
            b.passLine = uint24((packed & 7) * chipFlip);
            b.place4 = uint24(((packed >> 3) & 7) * chipFlip);
            b.place5 = uint24(((packed >> 6) & 7) * chipFlip);
            b.place6 = uint24(((packed >> 9) & 7) * chipFlip);
            b.place8 = uint24(((packed >> 12) & 7) * chipFlip);
            b.place9 = uint24(((packed >> 15) & 7) * chipFlip);
            b.place10 = uint24(((packed >> 18) & 7) * chipFlip);
            b.hard4 = uint24(((packed >> 21) & 7) * chipFlip);
            b.hard8 = uint24(((packed >> 24) & 7) * chipFlip);
            b.dontPass = uint24(((packed >> _CHIP_DONT_SHIFT) & _CHIP_DONT_MASK) * chipFlip);
        }
    }

    /// @dev Throwing `n` chips onto `b`: one at a time, at a leg drawn off `word`. Every leg
    ///      stays a whole number of chips by construction — the tournament's own rule, met
    ///      without a check.
    ///
    ///      Written through the memory struct because the engine immediately plays that same
    ///      board; rebinding a memory parameter would not update the caller's reference.
    ///
    ///      Random rather than optimised on purpose: the dice are the field's pace-setter, not
    ///      its sharpest opponent, and finding a better board than a random one is the game.
    function _scatterInto(Bets memory b, uint256 word, uint256 chipFlip, uint256 n) internal pure {
        unchecked {
            for (uint256 i = 0; i < n; ++i) {
                // Memory structs are one word per field, so leg `n` is at offset 32n — and the
                // ten bettable legs are exactly fields 0..9, the dark side last.
                uint256 draw = EntropyLib.hash3(RngTags.CRAPS_SCATTER_CHIP, word, i);
                assembly ("memory-safe") {
                    let p := add(b, mul(mod(draw, 10), 0x20))
                    mstore(p, add(mload(p), chipFlip))
                }
            }
        }
    }
}
