# Randomness identity-input gate: status

This page states what `scripts/check-rng-inputs.py` established for the `eip170` build of the contracts with
the last-day luckbox orders (contracts digest `fef51564073c…`, as `docs/audit/writeset/SOURCE-DIGEST`
records), what rests on test evidence or an owner ruling, and what is not proven. If the contracts change
again, the analysis will be redone on the final ones. How the gate works is in `docs/TESTING.md`
("Randomness completeness gates"); the property is in `docs/PROPERTIES.md`.

## What the gate checks

The analysis (`scripts/lib/rng_flow.py`, SlithIR of the contracts-only build) lists every decision a
VRF word reaches (a branch, index, raw slot, call target, outside-call argument or store), the windows
it runs in, and its identity inputs: the storage, block, caller, gas and calldata leaves of its
backward slice. A row is one (decision, input, player writer). The gate requires every decision in
`scripts/rng-input-manifest.tsv` with its live inputs and level, and every row settled by one of:

- a check from the facts (machine-checked against the analysis facts, so only as sound as the facts; see
  "Limits of the facts");
- a reviewed line whose check names a test witness or a source check (evidence);
- an owner ruling, cited by the line or by a policy switch (ruled).

A row left UNSURE, a stale or drifted line, or a failed proof or witness check is a failure.

## Counts (facts digest d095408a…7e5a7)

| | |
|---|---|
| decisions | 5,322 (word 3,829, stored selection 1,471, amount 22) |
| identity inputs | 538 |
| rows | 4,020,879 |
| rows UNSURE (no reviewed line, or a line that leaves them UNSURE) | 3,827,541 over 1,763 (input, writer) pairs |
| gate failures | 58,014 (I-02 2,534, I-05 49,195, I-06 295, I-07 4,200, I-08 17, I-10 1,763, I-11 3, I-13 7) |

The manifest's lines are those of `41594f13c`, apart from the buffer line of `GAME.boxQueue` (see the
last-day orders below). The contract changes since then leave 295 new decisions without a line (I-06), 2,534
stale lines (I-02; 405 before) and 4,200 lines whose inputs or pins differ (I-07; 1,198 before). The
baseline holds them; none is settled by it. They were reviewed by comparing the facts of the commits. From
`41594f13c` to `357293cd5`:

- Three (input, player writer) pairs are new: `GAME.degeneretteRoundLeft` by `mineRun` and by `gameAdvance`
  (the round cap of placed Degenerette bets, written only by the crank), and `ADMIN._poolAtCreation` by
  `propose`, which replaces `_issuanceAt`. Eight are gone, seven of them with `CRAPS.closeBattle`.
- `GAME.prizePoolPendingPacked` now reaches 839 more decisions as data, because the purchase-timeout check
  counts a frozen pool's pending credit. A buyer averting that ending is by design (see the policy switches).
- The new decisions are rewritten code (Craps settlement, ticket rounds and queues, boons, loan lists), the
  round cap, and funded custom battles joining a scheduled window's write-side cohort before its request.
- Foil currency and spin seeds now take the pack's wallet ID, so the claimed ID is a mixed input of 62 kept
  decisions.
- 16 decisions moved from stored selection to word level: shared boon tier helpers and packed reads.

From `357293cd5` to `26046c199` (box ticket limit, FLIP win limit, box orders in entries, 30-day dead VRF):

- No (input, player writer) pair, input, request or entropy source is new or gone, and no kept decision
  gained an input. No I-05 row is new; 336 are gone.
- 47 decisions are new and 27 are gone, all in rewritten functions (`_appendBoxEntries`, `_rollOther`,
  `_ticketPart`, `_rollRest`, `_flushBoxAcc`, `_addBoxTickets`, `_flipWin` and their callers). None reads an
  input that the replaced decisions (for the new helpers, the old box decisions) did not read.
- `_ticketPart` compares a box with a tenth of the live future prize pool after the word is known. The
  owner ruled that reading a share of a live pool there is accepted.
- `CRAPS.creditPasses` now also runs in the daily request's windows, for golden tickets and foil grands
  above the FLIP limit. It only adds to the winner's own passes, saturates and never reverts for the Game,
  so a player's own pass balance, now a mixed input of two `! ok` branches, cannot make them fail.
- One decision (`_purchaseForWith`, `boxWord != 0`) moved from word level to stored selection (I-08).

The metadata text (numbers and Base64 in `tokenURI` and the Deity Pass renderer) then moved from OpenZeppelin
to `contracts/libraries/Text.sol`:

- Nine decisions are new, all loops and branches of `Text.sol`, and 18 are gone with the code it replaces.
  No other decision, input or UNSURE set is new. Every new one is view-only, reads no word, and has no input
  that the replaced code did not have.
- 23 more lines are stale: those of the 18 decisions, and five patterns on the seat traits and the custom
  renderers, whose reviewed rows were all in them.

Commission without a referrer then went to the Vault, sDGNRS and GNRUS in equal parts (`DegenerusAffiliate`,
commit `5ad9457c6`):

- Three decisions are new (`_purchaseWinner`: `pick == 0`, `pick == 1`; `_claimRun`: `third != 0`) and one is
  gone (`_purchaseWinner`: `entropy % 2 == 0`). The two picks read exactly the inputs of the two-way pick, and
  `third != 0` those of `baseSum == 0` beside it. No input, (input, player writer) pair, request or entropy
  source is new or gone: the roll without a word takes the same hash of public values modulo 3. No kept
  decision's inputs, windows or level changed, only which decisions it names as controlling it or controlled
  by it.
- `_claimRun` also runs on the mining path: pausing an unfunded sDGNRS seat settles it through `claim`, and
  that seat, referred by the Vault, now also credits GNRUS's coinflip stake from the subscriber stage. The
  stake is in `COINFLIP.coinflipStakeRing` / `coinflipStakeOverflow`, which the crank already wrote.
- The three new decisions have no manifest line: the baseline holds their rows, and they are not settled.

Then the last-day luckbox orders, and limits on the prize pool target and on GNRUS's FLIP buy. On a level's last
day an order waits in its write buffer until the level has its ETH; if the game ends first, every unopened box
becomes tickets for what was paid (`_swapRngBuffers`, `_boxWriteBuffer`, `_sdgnrsBuysLastDay`, `_boxesToTickets`,
`_saveLevelWithSteth`):

- 37 decisions are new and 21 are gone. The only new inputs are the three arguments of the new entry
  `GAME.saveLevelWithSteth`, and the entry is the only new writer: it writes nothing that `purchaseOrderFor`
  does not write, and wherever its arguments reach a decision, so do those of `purchaseOrderFor`, except in
  its own three checks and where it credits the stETH part to the buyer's AFKing balance. Apart from them,
  no new decision reads an input that no decision read before.
- Whether a request opens the waiting orders is decided in `_swapRngBuffers`, in the request's own transaction
  and before its word exists (`_distressNeed() != 0`). Buyers move that result by buying, which is the purpose.
- `GAME.boxQueue` is keyed by the shared write buffer XOR bit 249 of `lootboxRngPacked`. The analysis had no
  name for such a side, so `rng_flow.py` now labels the XOR of two values that are not constants `(a^b)`,
  and the buffer line of `GAME.boxQueue` names it. Every player write of the queue is on that side, the
  worker that opens boxes reads the other one, and the buffer check passes for every fresh request.
  `_boxesToTickets` also reads the write side: it runs only while the game is ending, before the final word
  is requested, and turns each order into tickets without any word. On these contracts the tool gives the
  same facts before and after that change, except the side labels of `GAME.boxQueue`. Two bugs were planted.
  Orders appended without the offset (N1b) fail the buffer check (I-12). Boxes opened from the write side
  (N1) change no row: the ending reads both sides, so every decision behind the queue already carries both
  labels, the limit named under Detection below. `test/fuzz/LastDayBoxes.t.sol` catches both: four of its
  tests fail with N1 and two with N1b.
- 607 kept decisions of buying gained the order's own `foil` argument. 313 gained a window, 212 of them
  `GO_OFF`, in which the new entry runs. Six in `_addPrizeContribution` gained `GAME.balancesPacked`, which
  sets how much sDGNRS buys in the request that opens the last day, before that request's word exists. One
  moved from amount to stored selection (`refuseWhenFull` in `_appendBoxEntries`).
- The index decision of `_boxEntryAt` lists 3 inputs, 261 before: the data inputs are the same plus
  `lootboxRngPacked`, and only inputs that reached it through conditions left the list. Why they did was not
  traced; the slot read in the next line of the function, which runs whenever the index does, still lists
  all 261.
- No I-05 row is new and 3,256 are gone, none of them settled: 269 went with their decisions, and the other
  2,987 are now UNSURE, because their lines do not cover the new windows. The UNSURE rows grew by 120,995
  from `5ad9457c6`: 125,933 of the new entry's writes on kept decisions, 16,359 on new decisions and 4,345
  from the new windows and the `foil` argument, less 25,642 that are gone.

Machine-checked from the facts (pass without evidence):

| class | rows | what is checked |
|---|---|---|
| FROZEN-LOCK | 40,806 | every window of the decision has the daily lock set, and the writer exits whenever the lock is set |
| POST-LATCH | 5,924 | the decision runs only before the game-over latch, the write only after |
| BUFFER-SEPARATED | 8 | reads on the read side, writes on the write side, seals dominate the request |
| FIELD-SEPARATED | 83,081 | the writer changes only bits no read in the slice delivers |
| VIEW-ONLY | 13,597 | no state-changing transaction runs the decision |

Evidence and rulings (rows each class claims): AMOUNT-RULED 31,726, KEY-SEPARATED 17,538, SEALED-BEFORE 217 and
the ruled classes (RULED-POSTWORD-BOON 1,251, RULED-QUEST-AT-REQUEST 616, RULED-LOAN-WORD-TIMING 437,
RULED-VRF-COORDINATOR-SWAP 86, RULED-VRF-STALL-14D 73, RULED-FOIL-CLAIM-TIMING 33, RULED-CLAIMANT-TIMING 22).
A ruled line names the exact decisions its ruling's words cover; rows outside them sit on exact UNSURE lines.
49,195 rows fail I-05 and are held in the baseline (lines of class AMOUNT-RULED 31,121, KEY-SEPARATED 17,853,
SEALED-BEFORE 217, RULED-VRF-COORDINATOR-SWAP 4). Every one was already in the baseline of `41594f13c`, for which
their reasons were re-read against the code and hold (a review, not a machine check); the gate cannot check them:
- KEY-SEPARATED needs the decision's key-choosing inputs, which the analysis records only for index, slot,
  target and store decisions (a branch or require decision has none), and a seal in `sealed_by` of every
  fresh request. No seal qualifies when it sits in another contract (`onDailyRequest`,
  `prepareRequestBoundary`), runs later in the request transaction (the terminal buffer swap), or is a
  writer-side guard.
- AMOUNT-RULED on a word or stored-selection branch needs the `operands_cmp` and `controls` facts, which are
  not credited (see "Credited fields").
- SEALED-BEFORE rows need a witness test that calls each writer between a request and its fulfilment.
Execution evidence settles none of these rows: the full witness run (29 named witness tests then, all passing)
changes no I-05 row.
`make check-rng-witness-tests` runs the named witness tests in the CI job as tests; CI does not pass their
evidence to the gate (`--witness-evidence`), so CI's gate run credits no row by witness evidence.

Open crank (the writer is `mineRun` or `gameAdvance`): 577,666 candidate rows per crank. This
count and the open-crank counts under "Not proven" were measured on facts digest 3b87edab…e541951.
Measured with write_leaves credited (not the landed configuration), under the default ruled policy,
1,413 rows per crank (all in-window) pass the write-facts and copied-leaf rules; none is credited,
because crediting needs execution evidence that marks every gas-carrying hop of the write's closure,
and no corroboration test covers one (see "Not proven"). In the landed configuration write_leaves is not
credited, so every open-crank row fails with no reviewed write facts and is held in the baseline.

Execution evidence outside the per-row credit:

- `test/fuzz/MineFlipDeterminism.t.sol` and `test/fuzz/MineFlipDeterminismDegenesis.t.sol` run the
  crank at random gas, multipliers and miners against a matched reference run and require identical
  outcomes. Their write markers are attested by the test harness, not by forge's own trace, so the
  gate does not credit them per row.
- `test/fuzz/GasRouteSweep*.t.sol` sweep the crank's gas and multiplier across each bounded-call,
  mid-day-read, payout, foil and terminal route and require that no admitted point commits a failure
  policy.
- `test/fork/ForkDependencyEntryGas.t.sol` and `test/fork/ForkDependencyGasBoundary.t.sol` measure the
  live dependencies' entry gas against the admitted minimums on a mainnet fork.

## Credited analysis fields

The gate credits a facts field only when its analysis passed review (`CREDIT_FIELDS`): key_inputs,
key_mixed, value_inputs, value_mixed, window_requests, outcome_dependent, swallow_sites, swallow_arm,
meter_sinks, chunk_break_inputs, chunk_miner_roles, chunk_local_reach, chunk_stop_workers,
chunk_head_workers, midday_writes, bounty_writes, abort_leaves, gas_routes, action_phases,
decision_phases, var_writer_phases. Every check that needs another field fails closed. Not credited:

- write_leaves: reviewed, but every crank row then runs the uncached closure check (about 20 hours per
  gate run) and no row is credited without witness evidence.
- operands_cmp: its analysis changes are not re-reviewed.
- controls, controls_writes: a review found stores losing the conditions that chose their value; fixed,
  not re-reviewed.
- amount_sink, amount_arg: a review found cursors and counters marked as amounts; fixed, not re-reviewed.
- in_window_guard_leaves, selection_storage: the fields themselves are not reviewed.
- chunk_run_workers: no verdict on its current use by the gate.
- crank_reach: no verdict of its own.

## Limits of the facts

Every machine-checked class above rests on the facts of `scripts/lib/rng_flow.py`. Known ways the facts
under-approximate dependence or over-state a guard:

- Packed neighbours read through another variable's slot. An assembly read `sload(x.slot)` records `x`
  only, not the other variables packed into that slot, and an `.offset` term is ignored. Example:
  `_bucketLengthUnchecked` reads `traitBucketStale` through `ticketBufferLevels.slot`; `CoinflipCore`
  reads the clocks packed with `requestedDailyIdx` through `requestedDailyIdx.slot`. A decision that reads
  this way lacks those inputs, so no row for their writers exists.
- Lock facts are not cleared where the code clears the lock. Guard facts flow down the call graph and are
  not removed when a function sets `rngLockedFlag = false`, so a decision that runs after `_unlockRng` in
  the same transaction (the subscriber draw, `runSubDraw_g1232`) counts as running under the lock. No other
  transaction can run in between; only calls made between the clear and the decision could, and the one
  there today is the stETH balance read (a non-hostile dependency by ruling).
- A seal later in the request transaction counts when the request dominates its call, including a call
  that runs on only some paths after the request (dominance, not post-dominance).
- One deployment profile. The analysis builds the `eip170` profile; the `glamsterdam` profile, the launch
  build and the only one in audit scope, is built and tested in CI but not analysed.

## Owner rulings the gate cites

Ruled classes (each needs a line that names its input and pins its writers, or a machine check):

- The open crank is permissionless and in-order; who calls first is no lever. Results that differ only
  by where mining calls split work are not issues.
- The crank's gas or multiplier may only move chunk boundaries or make the call revert, never make a
  failure policy commit.
- A claimant chooses when to claim; foil match claims may be timed within their window (live level, EV
  cap, boon lanes).
- Spending a held boon after a word is public, or a live input remapping a known word's boon, is not an
  issue. Deity menus are address-grindable; issuing from the public daily menu after the word is fine.
- Quests roll at the request from the prior applied word.
- Taking, repaying or seizing a loan after seeing the word is within the rules.
- The gate treats several accounts of one owner as one actor. Playing through several accounts is allowed.
- Findings that need a 30-day VRF stall are out of scope; the governance coordinator swap may redraw an
  undelivered request after a stall.
- The coin win bit is the raw word plus nudges; rewards are never capped to a budget.
- VRF, stETH and LINK are non-hostile dependencies; other outside state is bounded.
- The affiliate payout roll hashes public inputs and takes no VRF word.
- Choosing which published Craps window to enter, upgrade or comp after its terms are public is fine.
- The AFKing seat token is required to start a subscription; everything else about it is cosmetic.
- A Degenerette bet or coinflip stake placed for another account after the word is public moves only
  that account's own entry.

Policy switches (on, each with its citation checked by the gate):

- A miner holding donated mid-day credit opens the mid-day request when it chooses.
- The mining bounty and the mid-day caller may see different outcomes by gas or caller (the bounty's
  own stake and claim writes, and the downstream reads of the mid-day request's state).
- The purchase-timeout ending firing inside a window (voiding that word's unpaid boxes and Degenerette
  bets), and a buyer averting it, are by design.

Ruled gas route: the gate accepts the game-over drain's stETH read falling back to zero on gas starvation,
because the gas that read is given exceeds what healthy stETH uses, so no caller can cause it today;
`ForkDependencyEntryGas` fails if the dependency's gas grows toward the bound. A way for a caller to cause it
with healthy stETH would be a finding ([SECURITY.md](../../SECURITY.md)).

## Crank gas routes

A crank write the crank's gas or multiplier reaches is creditable only through a named route
(`gas_routes`): meter, subwork and chunk only by execution evidence; a bounded call or deferral only
when its proof switch (`GAS_ROUTE_PROOFS`) is on; anything else is refused. The switches are read only
inside the open-crank write check, which needs `write_leaves` credited, so today they change no gate
row; they take effect when that field is credited.

On, each sweep-tested by `test/fuzz/GasRouteSweep*.t.sol` at sampled points, a test over a sampled grid and not
a proof (no admitted gas point commits a failure policy; with a costlier dependency the control fails for the
VRF top-up, the yield read, the AFKing pull and the GNRUS redemption, and shows more deferrals or a moved
success edge for the mid-day read, payouts and foil claims). The switch constant is named
`GAS_ROUTE_PROOFS` in the gate:

- `bounded:vrf-topup`, `deferral:yield-steth-read` (the yield distribution's VRF top-up and stETH read);
- `bounded:afking-pull` (the AFKing stETH pull: deferrals only below the admission edge, no expiry);
- `bounded:GNRUS._redeemTo:390` and `:400` (GNRUS redemption);
- `bounded:DegenerusGameGameOverModule._handleGameOverAdvance:413(_terminalDrainBatch)` and
  `bounded:DegenerusGameGameOverModule._terminalDrainBatch:507` (the post-word terminal drain).

Off:

- `midday`: the sweep's digest covers only the mid-day request's own writes, not the other writes the
  route reaches.
- `_requestTerminalRng:441`: the sweep cannot tell a refused terminal request from an accepted one.
- `_handleGameOverAdvance:377`: the pre-swap drain is never reached by the sweep fixture.
- `_handleFinalSweep:761`: the drain-read ruling does not cover the final sweep's read.
- Not swept: `_seatBody:1571`, `_refillVrfNative:1198` and `:1203`, `_topUpVrfNative:1236`,
  `BoundedCall.callValueRemaining:44`, `requestDailyRng:60`, `retryRng:71`, `_payGameOverValue:1141`.

Sampling limit: the sweeps use a 2% geometric grid with every class change bisected and scanned
densely around it. Above about 2M gas (about 0.2M for the terminal stages) the grid step exceeds the
dense window, so a failure window isolated inside one grid step there can be missed.

## Not proven (residual classes)

| residual | cause |
|---|---|
| selection conflicts | the miner's action selection reads phase and ledger state every action rewrites (level, balances, daily completion, prize pools, RNG flags, wallets); 0 of 149 action pairs commute, so selection guards stay control leaves of every crank write |
| copied selection leaves | those guard leaves are copied onto the control of every crank write; 11,541 in-window and 564,712 other open-crank rows per crank fail on a copied player-written leaf the decision does not list |
| ADMIN five-write merge | five crank writes outside the terminal phase (coinflip player state, BAF tables) carry the governance caller through a context-insensitive merge of one helper's id parameter |
| unmarked gas hops | the corroboration tests mark 86 of the 225 variables the crank writes; a write is credited only when every gas-carrying hop of its closure is marked, so no open-crank row is credited |
| gas routes without a proof | the routes listed as off under "Crank gas routes" stay refused; a write reached by one is not credited |
| UNSURE rows | 3,827,541 rows over 1,763 (input, writer) pairs: the analysis over-approximates (merged crank steps, whole-struct memory, variable-level storage, and every input that controls reaching a decision: a decision's slice has a median of 91 inputs against 12 data inputs) and no reviewed line settles them |
| packed-slot inputs | decisions that read packed variables through another variable's slot lack those inputs (see "Limits of the facts") |
| profile | the `glamsterdam` deployment profile (the launch build) is not analysed |
| dropped dependence | the analysis no longer ties the Decimator's generated-run placement (`_insert` / `_less`, which decide the champion) to the owner's saved Craps board, read through extsload in `_runGenerated`; the board's only writer `_rememberBoard` refuses while the RNG lock is set, and the lock spans the request to the end of the run (reviewed, not machine-checked) |

These rows are recorded in the baseline below; they are unsettled, not cleared.

## Detection (planted bugs)

`python3 scripts/check-rng-inputs.py --mutants <dir>` plants one selection or protection bug at a time in
a scratch copy of the tree. The campaign on this tree judged each mutant by the CI verdict (entry gate,
identity-input gate, baseline check) with the committed baseline.

- The unmutated tree passes the CI verdict.
- All 17 planted bugs fail it; 6 (the mutants that add a new entry) also fail the entry gate.
- 16 of 17 are caught at their own site: 15 by a record naming the planted decision or token, and the
  bounty-sizing mutant (the miner's failure arm folding word data into the unpaid gas) by its planted
  variable, through the rule that a changed D line on a decision with unsettled rows fails.
- One is caught only incidentally: a winner index computed from a live queue length, where the queue is
  already an input of the draw. A new flow from a variable that is already an input changes no decision
  row, a limit of input-set checks; only two rows elsewhere (a store in the battle-round append) change.

The campaign measures input-set checks. A bug that changes only how an existing input is used (an
off-by-one key, the other buffer when both buffers are inputs) changes no row and is caught only if it
also changes a row elsewhere, as the incidental case above did.

| planted bug | caught by |
|---|---|
| winner index from a live queue length | incidental (2 rows on another decision) |
| trait roll keyed by a live balance | changed inputs at the trait-roll decisions |
| box outcome mixing the player's live activity record | new decision at the box roll |
| coinflip result reading a live stake | changed inputs at the coin result branch |
| selection through a raw assembly slot read | changed inputs at the jackpot chunk draw |
| word passed through a cross-contract call under a neutral name | new decisions and entry; entry gate |
| word stored under a neutral name and consumed later | new decisions and entry; entry gate |
| lock guard removed from a lock-guarded writer | stale D line of the guard; new UNSURE writer |
| player-moved win threshold the word is measured against | new decision; entry gate |
| crank loop break choosing a word store's index | new decision; entry gate |
| failure-arm local mixing the block time into a word | new decision in the miner |
| catch that decides whether the coin result is stored | new control decision; entry gate |
| caller copied through two crank variables into a draw | new decision in the miner |
| stored cursor compared with the word as an amount | new decision at the coin payout |
| word-chosen constant stored through a local | new decisions; entry gate |
| word data folded into the bounty's unpaid gas | changed D lines (word newly mixed) at the bounty decisions |
| word-derived time compared with the block time | new decision at the coin payout |

## CI and the baseline

The CI Slither job runs the gate with `--json-out` and then `scripts/check-rng-baseline.py` against
`docs/audit/rng-gate-baseline.json.gz` (hashes only). The job fails when the gate reports a failure key
the baseline lacks, a decision the baseline lacks, a decision whose UNSURE (input, writer) set changed,
or a decision whose D line (level, inputs, sides, mixing marks) changed while it still has an UNSURE row
or a failure. Removed failures and decisions are reported and pass. This is a regression check: it does
not settle the recorded rows.

Re-baseline after reviewing the new or changed rows:

```sh
forge build contracts --skip test --build-info --force --out forge-out-slither --cache-path .foundry-cache-slither
python3 scripts/check-rng-entries.py forge-out-slither
python3 scripts/check-rng-inputs.py forge-out-slither --json-out forge-out-slither/rng-inputs.json
python3 scripts/check-rng-baseline.py --gate-json forge-out-slither/rng-inputs.json --facts forge-out-slither --write
```

Commit the new `docs/audit/rng-gate-baseline.json.gz`. Do not use the gate's `--write` (it regenerates
D lines) or `--pin` (it adopts review pins) for this; those are review acts on the manifest.
