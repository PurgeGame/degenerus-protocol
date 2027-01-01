# External audit handoff

## Target and identity

**The audit target is the Glamsterdam build, and only that build.**

| Build | Deployment order and aliases | Runtime / initcode limit per deployment |
| --- | --- | --- |
| `glamsterdam` | [glamsterdam.json](../deployments/glamsterdam.json) | 65,536 / 131,072 bytes (needs the Glamsterdam upgrade) |

A finding counts only if it exists in this build. The repository also keeps an `eip170` build for an
emergency launch before the upgrade. It groups the same components into smaller deployments and is out of
scope.

The committed tree is generated for this build, and the build and test tools use it unless `PROFILE`
names the other one. Check the identity manifest first, with the commands at the end of this section;
this confirms that the generated files match the build:

```sh
node scripts/select-profile.js --check
```

**The tag `audit-2027-01-01` covers this build.** The earlier tag `audit-2026-12-17` covered only the
`eip170` build, and the [randomness analysis](audit/RNG-GATE-STATUS.md) still covers only that
build. That analysis and the [write-set table](audit/WRITESET.md) describe the tagged contracts; both
will be redone if the contracts change again. The [compiler-bug review](audit/COMPILER-BUGS.md) covers this
build.

Compiler settings are Solidity 0.8.38, via IR, optimizer runs 1,000 and EVM Osaka. Solidity lists
three bugs for 0.8.38, and `make check-compiler-bugs` pins and re-checks each. SOL-2026-8 (a
storage copy between overlapping recursive structs) needs a struct type that contains a dynamic
array of its own type; no contract here declares one. SOL-2026-9 needs ABI coder v1 in the legacy
pipeline; the build is via IR. SOL-2026-10 (the Yul optimizer's UnusedStoreEliminator can remove a
needed write) has no fixed release and no source precondition: every write the step removes from
this build's deploy set is reviewed against a build without the step, and none is needed
([compiler bugs](audit/COMPILER-BUGS.md)).

[scope.txt](../scope.txt) lists the import closure of this build plus optional lenses and readers. Its
final **display data: dependency review only** section separates artwork and renderer code;
financial dependencies and authorization remain relevant. Generated facades and the selected profile
import file are labeled with their generator.

The scope checker follows imports from this build's deployment roots and shells, so its result is the
same whichever build is selected; it does not infer use from module names. Exclusions are in
[out_of_scope.txt](../out_of_scope.txt).

There is one repository identity manifest: [source-sha256.txt](audit/source-sha256.txt). It hashes
scoped sources, retained compilation dependencies, build inputs, tests (including vectors, tables
and module helpers) and assurance tools.
Inclusion in the manifest does not expand audit scope or attest to test success. ETH-exit evidence
contains its own run-specific input hashes; those identify that bounded campaign, not a second audit
target.

Verify from the repository root before selecting a build or running a fixture that patches address
constants:

```sh
sha256sum -c docs/audit/source-sha256.txt
python3 scripts/audit-snapshot.py
```

After reviewed input changes, regenerate with `python3 scripts/audit-snapshot.py --write` and repeat
verification. Use the commit/tag above to identify the frozen checkout; the hash manifest contains
no competing commit claim. No external evidence archive is needed for the handoff.

## Assumptions and trust boundaries

The mining run (`mineRun` / internal `mineFlip` chain) is assumed to be **called to completion every
game day**. Findings that require callers to stop partway or leave the chain stalled are not valid
unless the chain itself cannot complete. A reachable revert, gas-limit failure, unbounded work or
inconsistent cursor that prevents completion remains in scope.

Reward sizes are not capped to a work budget. A very large lucky payout can queue millions of ticket
entries for one wallet: a single lootbox roll saturates at 4,294,967,295 scaled units, about 42.9
million whole tickets. Draining such a position takes thousands of mining transactions, each inside
its per-chunk gas bound, and daily work that depends on the queue waits until it is drained. That is
intended. It is finite work in bounded chunks, not the unbounded work named above.

Mining, box opening and the other in-order work are open to every caller. Which caller runs a step
first, or when, is not an outcome choice: a finding needs a party who can force or withhold a step
against every other caller.

Packed counters and amounts are sized for the reachable range. An overflow that only unrealistic sizes
reach is accepted as a loss of value to the account concerned. It is in scope when it can revert or
stall mining, a claim, a withdrawal or the ending, or change the money or entries of anyone else.

An overflow that needs an impossible amount of money is not a finding, whatever it would do. Impossible
means more ETH than exists (about 120 million) or, in the Degenesis launch week, tens of millions of ETH
in one day. Every packed ETH balance, pool, loan and Degenesis day volume has room for at least 28 billion
ETH. The box count, the Degenerette bet count and the AFKing seat serial stop at their limits. The fields
below have no check, because of what it takes to reach their limits:

| Field | What it takes | What an overflow would do |
| --- | --- | --- |
| Orders in one Degenesis sale day | 2^32 orders of at least 0.01 ETH: 42.9 million ETH reserved in one day of launch week | Leave that day's ETH unsplit and overwrite its first orders |
| Entries with one trait at one level | About 137 billion entries at that level: 343 million ETH at the lowest price, or 34 trillion FLIP | Overwrite that trait's first holders |
| Entries owed to one account in one queue of a level | 2^32 entries: 10.7 million ETH at the lowest price, or 1.07 trillion FLIP | Cost that account the entries |
| One ticket order | 107,374 ETH at the lowest price, or 10.7 billion FLIP | Charge the buyer in full for fewer entries |
| The ticket half of one loan | A loan of about 214,700 ETH at the lowest price | Cost the borrower entries |
| Whale half-passes in one claim | 2^32 half-passes: billions of ETH in prizes | Cost that account the passes |
| Boxes and bets waiting for one random word | 1.1 billion ETH, or 1.1 trillion FLIP of bets | Affect only whether a mid-day word may be requested |
| Custom Craps battles ever created | About 280 trillion, by the vault owner or its approved creators | Reuse an older battle's slot |

A cheaper way to reach one of these limits is in scope if the overflow would hurt anyone else.

[SECURITY.md](../SECURITY.md) defines owner powers, DGVE delegation, sDGNRS governance, supported
stETH behavior, coordinator authentication and the coordinator's one-fulfillment assumption.
[KNOWN-ISSUES.md](../KNOWN-ISSUES.md) lists the owner's accepted implementation limitations.
[ECONOMIC_DISCLOSURES.md](../ECONOMIC_DISCLOSURES.md) defines game rules and economic rights. Read
these boundaries together; neither a trusted-address label nor a healthy external asset excuses a
caller-induced accounting or authorization failure.

## Review priorities

1. Randomness commitment, publication, consumer binding and resistance to outcome selection.
2. Mining-chain completion through every resumable stage, nested call and terminal transition.
3. ETH/stETH backing, token units, entitlement, rounding and exactly-once distribution.

Gas admission uses `MineFlipGas` and `MineFlipGasBounds`. Zero calibration normalizes to 10,000
basis points. Optional continuations need their estimate and return tail to fit; the first work unit
bypasses the chunk estimate but still requires actual execution gas. Calibration scales the
protocol's own estimates and return tails. An external dependency call (`BoundedCall`) is reached
only with at least its declared minimum, in the first unit and in every continuation at any
calibration; calibration can raise that minimum but never lower it, and a short call refuses with
`InsufficientExecutionGas` before the dependency is reached. No dependency failure policy (a skipped
stake, an unfunded VRF top-up, a balance read as zero, a skipped cancellation, an unfunded AFKing
subscriber or a skipped GNRUS cash-out) is therefore a gas shortage the caller chose. For the
protocol's own subscription and holdings, each minimum is at least 20% above the gas the
dependency's cold call uses on the mainnet fork at Glamsterdam prices
(`test/fork/ForkGlamsterdamBudgets.t.sol`). A gas refusal inside a trusted protocol frame is
re-raised, never swallowed. Nested funding can refuse a caller's calibration. A failed attempt alone
is not a protocol stall if another caller can complete
the chain. Caller gas must not select a committed outcome or turn an out-of-gas failure into a
semantic fallback. Settlement that reads live state (pools, balances, scores, held positions) can
give different amounts depending on which other transactions land between two chunks; that is
accepted and is distinct from caller gas or the multiplier selecting an outcome of a committed word.
Terminal ETH distribution is reviewed independently of unfinished FLIP bookkeeping.

## Navigation and verification

Start with [Architecture](ARCHITECTURE.md), [Token units](TOKEN-UNITS.md) and
[Accounting](ACCOUNTING.md). [Module map](MODULE-MAP.md) follows facade and nested dispatch;
[Storage packing](STORAGE-PACKING.md) explains bit fields and compiler slots.
[Properties](PROPERTIES.md) maps review targets to assertions. [RNG domains](audit/RNG-DOMAINS.md)
identifies entropy sources and consumers. [ETH exit assurance](audit/ETH-EXIT-ASSURANCE.md)
describes the retained helper proof and its limits.

Seven internal low-level calls encode more words than their interface declares:
`stakeExcessEth`, `distributeYieldSurplus`, `requestDailyRng_g8190`, `requestMinerRng_g4954` (two
lengths), `pullAfkingSteth` and `DegenerusAdmin.shutdownVrf`. The last word is the caller's gas
budget, which the receiver reads with `MineFlipGas.fromCall(headSize)` only when the calldata length
is exactly `headSize + 32`. The longer `requestMinerRng_g4954` form also leads with a flag word
(subscription floor already checked); the receiver takes the 68-byte length as the flag, never reads
the word's value, and reads the meter after a 36-byte head. Each of these receivers accepts only
protocol callers, so no outside caller supplies those words. `retryRng` also reads its meter with
`MineFlipGas.fromCall(4)`; its only caller, Admin, appends no word, so it always runs with the
default meter.

[TESTING.md](TESTING.md) is the build/test companion to this handoff: dependency setup, a sliced
build smoke test, production size/layout checks, source gates, Foundry and Hardhat groups, mainnet
forks, deep invariants and symbolic checks. Run the source hash check above before and after
fixture-driven tests. [The index](README.md) links mechanism-specific references.

Verification evidence applies only to its captured inputs. Focused regressions do not certify the
complete Foundry/Hardhat battery or the deep invariant matrix on the final handoff.
Hosted CI and the final audit commit/tag require their own validation; see [Testing](TESTING.md).

## Project High-severity criteria

A High finding breaks a rule in one of these ways: it takes ETH, stETH, tokens or tickets that the actor
has no right to, leaves the protocol owing more than it holds, predicts or rigs a draw, creates tokens,
tickets or rewards that the rules do not give, freezes the game or anyone's winnings for good, or ends
the game early. There is no minimum amount. The only exception is wei-level stETH rounding, which later
interest covers.

One actor must be able to cause it unilaterally without vault-owner privileges (the executor authorized
by >50.1% of DGVE, initially held by CREATOR, and its comp delegates and battle creators), from a healthy
live-game state: the game has not ended, VRF is functional, and the mining chain is called to completion
every game day unless the chain itself cannot complete. The finding must not require an unrelated
service outage, prolonged miner inactivity or a pre-existing unhealthy state.

The completion assumption does not excuse an execution failure: an actor-induced gas/revert brick,
stall or premature game-over remains eligible when caused from those healthy conditions.
Theft, diversion or permanent lock of terminal distributions is also eligible, for any amount, even
after game-over or during VRF failure. Other findings outside these assumptions should state their
prerequisites and be assessed below High under this project's criteria.

## Vault-owner attacks — Medium

Attacks requiring vault-owner (DGVE-majority) privileges against a mature game with active
independent participants are classified as Medium, including terminal-distribution impacts.
Genesis-only self-disruption is excluded.

The owner may do anything with the Vault's own money, the restricted Degenesis budget, the Craps comp
allowance and WWXRP, including winning every FLIP prize WWXRP's draws pay. None of that is a finding.
A way for the owner to take, redirect or lock anyone else's money is one, apart from the stETH
housekeeping and post-game recovery named in [the rule](../SECURITY.md#vault-owner-powers).

## Exclusions

Governance working as documented, by sDGNRS vote or DGVE approval, is not a finding. Bypassing its
authorization, voting or execution rules remains in scope. Balances left unclaimed after game over are
forfeited by rule and are not a finding; a claim lost before its deadline is. The game is zero-sum and
player versus player: a legal move that is bad for another player is not a finding unless it breaks a
rule. That includes settling another account's rewards at a bad time for it, such as its AFKing FLIP or
affiliate rewards. A gain from choosing when to settle something anyone could have settled is not a
finding either, because any other player could have denied it. Findings about
WWXRP value, supply, balances or draw weighting are excluded, whatever the vault owner does with it.
A way for someone without the owner's authority to use those powers, and a path where WWXRP moves
ETH, stETH, sDGNRS or tickets, or pays FLIP beyond what its draws pay by rule, remain in scope. See
[the audit boundaries](../SECURITY.md#audit-boundaries). Findings that need a VRF outage approaching
the 30-day hard-stall window, such as a word delivered in the last moments before that deadline, are
excluded; shorter outages are assessed on their own facts. Style-only reports and gas
micro-optimizations are not audit priorities; see [out_of_scope.txt](../out_of_scope.txt).

## Accepted behavior

The owner has ruled that each rule below is intended, so a report that only restates one is not a finding.
Each entry covers what it says and no more: a consequence it does not name can still be a finding. The
rulings on randomness are listed with [the randomness
gate](audit/RNG-GATE-STATUS.md#owner-rulings-the-gate-cites).

Authority:

- **An approved operator is fully trusted.** It may do for the account everything the Game accepts from an
  operator, including spending. Acting without an approval, or for an account that gave none, is a finding.
- **A DGVE voting delegate is fully trusted.** A delegate with a majority can use every owner power, can act
  before a revocation lands, and keeps the vote of an owner who has lost their key.
- **The owner may do anything with the charity vote.** It can list any address it likes, its own included, and
  vote for it. The first three slots can never be changed once filled; they are meant for three reputable
  charities at the start. Not voting for a scam is up to the voters.
- **A vote is a vote, however its sDGNRS was earned.** That includes the normal sDGNRS reward on whale passes
  the owner buys with the Vault's Degenesis budget.
- **A retry or a coordinator swap gives an unanswered request a new random word.** Someone who learns the late
  answer first may prefer the new one. The new word is random, never chosen.

Draws:

- **ETH bets in Degenerette steer the daily jackpot.** They make their hero symbol likelier to come up in
  the next one ([hero weights](DEGENERETTE-SINGLE-SYMBOL-MATH.md#daily-jackpot-hero-weights)). The pool
  of bets is closed when the daily number is requested.
- **A reverse flip turns the day's coin flip around**, and with it an x0 level's BAF, which follows the same
  coin. Reverse flips close at the daily request, and no other draw sees them ([coin word and
  nudges](audit/RNG-DOMAINS.md#coin-word-and-nudges)).

Boons, passes and quests:

- **Only a stronger boon replaces a held one.** A deity's gift can therefore replace a weaker boon that had
  longer to run, or make a box's equal boon do nothing. A player may also spend a held boon after a word is
  public to make room for the one that word gives.
- **The boons in a protocol draw are public before entries close**, and one entrant can win all three
  ([deity boons](DEITY-BOONS.md)).
- **A running pass qualifies for the level quest by itself.** An expired one does not, although the mint streak
  it added remains.

Claims and levels:

- **Bingo can be claimed for a level the game has not reached**, as soon as its tickets have traits.
- **The minimum affiliate score for a level's sDGNRS claim only filters out dust.**
- **A box's ticket levels count from the level at which it is opened.** Anyone can open it, so its owner
  cannot hold it back.
- **A buyer can put off choosing a referrer.** A purchase with no valid code normally locks the buyer to none.
  One sent with the reserved code that marks a Vault gift (all bits set) locks nothing, but the buyer gets no
  kickback and the whole commission goes to the Vault, sDGNRS or GNRUS.
- **Auto-rebuy can be switched between a daily request and its result.** That moves only where the player's
  own win lands, not whether it wins or how much.

Amounts:

- **Whatever is unpopular pays better, and whatever is crowded pays worse.** Entries in a thin field can have a
  positive expected return, and a crowded field can burn more than its prize is worth.
- **Decimator fields of fewer than about 50 entrants are not balanced for.** Unfair odds that appear only there
  are not findings; wrong accounting or a stopped game is.
- **Degenerette ETH bets return more than 100% on average at high activity scores** ([the
  math](DEGENERETTE-SINGLE-SYMBOL-MATH.md)). Most of a large win is paid as boxes.
- **Limits that are a share of a pool read the pool when the reward settles.** The ticket part of a box above 10 ETH
  and the ETH a Degenerette round pays follow the future pool at that moment. Someone who already sees the random word
  can add ETH to the pool first, so that more of a big box rolls tickets instead of the second roll. The added ETH stays
  in the pool, and the box still rolls tickets for at most a tenth of it.
- **A foil pack bought with a low activity score or in a short level returns less than it costs on average.**
  Other ticket holders gain the difference.
- **A record pool can be taken in steps.** Every order at least 20% above the last mark takes its share, so a big
  purchase split into rising orders can take more than the same purchase in one.
- **Miner pay counts only gas taken from the call's own gas.** On Glamsterdam, a transaction above 2^24 gas can
  pay for new storage from a separate state-gas reserve. That part earns no bounty.
- **Awards are rounded down.** FLIP credits drop fractions of a FLIP, box awards of sDGNRS keep three
  significant figures, and what an equal split leaves over is not minted.

sDGNRS:

- **A redemption is priced when its batch closes, on what sDGNRS holds then.** Money it has lent out is not
  counted, so an open loan lowers the price even if it is repaid right after. sDGNRS is earned by playing and
  cannot be bought or moved; a gain that needs a large share of it or a large stock of far-future tickets
  is not a finding.
- **Claims that pay sDGNRS can slightly move the base of the refill at levels 100, 200 and so on** while its word
  is public.

Endings and stETH:

- **In a timeout ending, the share of a trait no ticket holds has no winner** and goes to the final sweep. With
  few tickets that share is large, which makes a terminal ticket worth far more than it costs, so players have
  every reason to buy until nearly every trait is held.
- **Game over drops all unfinished Craps work**, including the jackpot battle and refunds of unplayed seats.
- **A paused or failing Lido is out of scope, and so is any drop in the stETH balance** (a negative
  rebase, such as a validator slashing), with one exception: after game over, ETH must still be able to
  leave when stETH does not respond.
