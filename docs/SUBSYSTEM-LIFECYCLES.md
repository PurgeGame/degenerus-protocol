# Subsystem lifecycles and safety rationale

This is a lifecycle map of the current implementation: where each subsystem starts, what
commits its inputs, how it settles, where value goes, and when its state stops being usable. The
safety rationale identifies the mechanism preventing a particular failure and points to code and
regression coverage. It does not assume that an existing mechanism or test proves the entire system
correct.

It describes the source it is committed with; [source hashes](audit/source-sha256.txt) identify
those inputs. This is not an attestation to the audit tag, deployed bytecode, or a fresh full-suite
test result. Shared implementation files are the references below; the selected deployment wrappers
are in [Module map](MODULE-MAP.md).

The recurring design is **accept → commit → resolve → credit → retire**. The strongest protections
are the separation of new work from committed work, explicit funding of liabilities, persistent
settlement cursors, and tags that distinguish current records from recycled storage. Some systems
also have expiry or forfeiture rules. Those rules must be included when describing their safety.

| Start here | Sections |
| --- | --- |
| Shared state, randomness and money | [Engine](#1-the-engine-that-connects-the-subsystems), [RNG](#2-randomness-commitment-retries-and-recovery), [accounts](#3-accounts-operators-claimable-eth-and-withdrawals), [pools](#4-purchases-prize-pools-yield-and-century-transitions) |
| Tickets and major jackpots | [Tickets](#5-tickets-queued-promise-through-retirement), [daily jackpots](#6-daily-level-and-early-bird-jackpots), [BAF](#7-baf-accrual-armed-draw-reservation-awards-and-closure), [Decimator](#8-decimator-burn-seal-generated-field-rank-and-pay) |
| Player purchases and recurring play | [Coinflip](#9-flip-coinflip-auto-rebuy-and-carry), [boxes](#10-ordinary-lootboxes-and-nested-rewards), [Degenesis](#11-degenesis-launch-sale), [foil/Bingo](#12-foil-packs-golden-claims-and-bingo), [passes](#13-whale-lazy-and-deity-passes), [AFKing](#14-afking-subscriptions-seats-and-funding) |
| Progression and side games | [Quests](#15-quests-activity-streaks-and-shields), [affiliates](#16-affiliates-and-level-reward-claims), [boons](#17-boons-and-protocol-deity-draws), [Degenerette](#18-degenerette-bets), [Craps](#19-craps-seats-reservations-jackpot-battle-and-auxiliary-pools) |
| Reserve rights and other rewards | [Redemptions](#20-sdgnrs-dgnrs-and-redemption-batches), [loans](#21-account-loans-repayment-and-seizure), [growth markets](#22-parimutuel-growth-markets), [WWXRP](#23-wwxrp-daily-draws-boons-and-the-century-incinerator), [records](#24-records-and-trophies) |
| Authority and closure | [Vault/governance](#25-vault-shares-owner-governance-and-delegated-spending), [Admin](#26-admin-vrf-funding-and-steth-liquidity), [GNRUS](#27-gnrus-and-charity-rights), [ending](#28-ending-terminal-claims-and-final-retirement), [storage/deployment](#29-storage-reuse-deployment-composition-and-readers) |

## 1. The engine that connects the subsystems

The current permissionless engine entry is `mineRun(uint32)`. Its next action is derived from live
state by `_nextMinerAction`; there is no separate miner stage variable that can disagree with the
queues. Daily game time advances at an accepted daily request. A wall-clock gap does not create
missing logical days to backfill.

The daily path is below; terminal priority can preempt ordinary stages.

```mermaid
flowchart TD
    A[Previous read session complete] --> B[Prepare subscriptions and required maintenance]
    B --> C[Freeze inputs and request daily RNG]
    C --> D[Settle due loans and await callback]
    D --> E[Publish accepted word]
    E --> F[Materialize committed tickets and foil work]
    F --> G[Apply daily word and finish daily phase]
    G --> H[Unlock daily pools]
    H --> I[Redemptions, AFKing boxes, human boxes]
    I --> J[Degenerette, Decimator, read-bound Craps]
    J --> K[Certify read session complete]
    K --> A
    C -. Liveness deadline .-> T[Terminal lifecycle]
    G -. Liveness deadline .-> T
    J -. Liveness deadline .-> T
```

The midday route shares publication and read consumers but does not perform a daily application or
swap foil cohorts. Growth and Degenesis settlement sit behind a due daily request and ahead of an
optional midday request. Terminal work takes precedence once liveness triggers.

**Why this ordering matters.** `_rngConsumerStage` and `_rngConsumersComplete` name the outstanding
consumers explicitly. A delivered word alone cannot certify completion. A new daily or mid-day
request cannot reuse the read buffer while a redemption, box, bet, Decimator round, or committed
Craps cohort still needs its word. The terminal request does not wait for them: terminal entry ends
unfinished box, bet, Decimator and Craps consumers, and a settling redemption batch receives the
flat terminal roll. Due loans settle before consumers can award value to the accounts being seized.

Workers save progress at bounded checkpoints. The miner admits further work using gas bounds and
return reserves; the first unit can bypass an estimate but still needs sufficient execution gas.
Trusted dependency calls have minimum gas admission. A gas-starved attempt must revert or stop at a
checkpoint rather than turn insufficient gas into a different winner or economic fallback. These
are implementation obligations with regression coverage, not a guarantee that every future gas
schedule is supported.

**Boundary.** Someone must keep calling the engine with enough gas. Permissionless advancement does
not execute itself. The audit's normal-operation assumption is completion every game day; terminal
paths handle prolonged failures differently.

Sources: [GameMiner](../contracts/modules/GameMiner.sol),
[shared action and consumer selection](../contracts/storage/DegenerusGameStorage.sol),
[gas admission](../contracts/libraries/MineFlipGas.sol),
[bounded dependency calls](../contracts/libraries/BoundedCall.sol).
Coverage: [checkpoint and engine properties](PROPERTIES.md#mining-engine).

## 2. Randomness, commitment, retries and recovery

**Lifecycle.** A fresh daily request prepares the phase boundary, swaps ticket and foil buffers,
seals hero wagers, freezes prize pools, seals box/bet work, closes a redemption batch, and requests
VRF. A refused request rolls back those changes. Later purchases enter the new write cohort.
Midday requests seal their own consumer cohort and perform only the eligible ticket activation/swap.

The callback authenticates the stored coordinator and the request's low 64-bit ID, then stores the
raw word. Publication and expensive work happen in subsequent mining calls. Raw words 0 and 1 are
reserved and leave the session waiting. Numeric hash domains separate the uses of a shared word.
Daily FLIP nudges modify the Coinflip word only; other consumers use the raw word. The x0 BAF follows
the day's stored coinflip result, nudges included.

**Why it is protected.** Entrants cannot append to the already committed read cohort after seeing
its result. Settlement uses that cohort's word until completion. A retry replaces transport state
without swapping queues, changing the logical day, or restarting the original timeout. Coordinator
rotation preserves a delivered word and reissues only an unanswered request. The prior request ID
then loses callback authority.

**Boundary.** The callback has no local write-once guard for an accepted ID. It relies on the
supported coordinator fulfilling each request once and on the truncated ID not colliding with a
relevant request. An arbitrary authorized coordinator could overwrite the retained word. Retry
authority also is not a proof against a privileged party with advance knowledge of an undelivered
result. Those are explicit trust boundaries, not outsider capabilities demonstrated here.

Sources: [RNG module](../contracts/modules/DegenerusGameRngModule.sol),
[callback](../contracts/modules/GameFacade.sol),
[rotation](../contracts/modules/DegenerusGameGameOverModule.sol),
[RNG domains](audit/RNG-DOMAINS.md), [coordinator assumptions](../SECURITY.md#vrf-callback-trust-and-request-ids).
Coverage: [RNG properties](PROPERTIES.md#rng),
[rotation after fulfillment](../test/repro/VrfRotationMidDayReRoll.t.sol).

## 3. Accounts, operators, claimable ETH and withdrawals

**Lifecycle.** Registration allocates a wallet ID. Tickets, balances, referrals and many rewards
belong to that ID. Account resolution determines the current payee and whether the caller may
spend or withdraw. Operator permission is separate from permission to settle a reward. Loan seizure
changes the account's payee while retaining its ID and history.

Game balances pack claimable winnings and prepaid AFKing funding into separate halves. The
claimable half retains a 1-wei sentinel, which is not spendable winnings; only the final sweep takes
it, from the three protocol sinks. Prize settlement usually
credits the account; the account's authorized claimant later withdraws. Withdrawal debits the
account and aggregate liability before transferring assets. Mixed payouts transfer stETH before
the untrusted ETH receiver gets control. After game over a claim also pays the account's entire
prepaid AFKing half, whatever claimable amount it names.

**Why it is protected.** A permissionless caller can deliver a reward without gaining the right to
redirect it. Balance checks keep a debit from borrowing bits out of the other packed balance.
Consumed balances and claim markers prevent replay through recipient callbacks. Reverting
transfers roll back the debit. The shared claim helper does not itself fund every credit: its
caller must also supply or reclassify the corresponding liability.

**Boundary.** Approval grants real spending authority. Seizure invalidates the old account control;
an address is not a permanent synonym for the same gameplay account. Claims close at the final
sweep, including old nonzero words still physically present in storage.

Sources: [wallet table](../contracts/libraries/WalletTableLib.sol),
[shared ledgers and account resolution](../contracts/storage/DegenerusGameStorage.sol),
[withdrawals](../contracts/modules/GameActions.sol),
[payout ordering](../contracts/modules/DegenerusGamePayoutUtils.sol).
Coverage: [wallet identity invariants](../test/fuzz/invariant/WalletIdTruth.inv.t.sol),
[ledger helper evidence and limits](audit/ETH-EXIT-ASSURANCE.md).

## 4. Purchases, prize pools, yield and century transitions

**Lifecycle.** A purchase determines its recipient, routed level, price and funding source before
delivering entries and rewards. ETH ticket funding generally routes 90% next / 10% future; ordinary
box funding generally routes 10% next / 90% future; from the deadline day a direct box order's spend
within the level's remaining need, after the same purchase's ticket leg, routes 100% next
(`_boxDistressShares`). Spending
existing claimable or AFKing money reclassifies that value rather than counting another deposit.
During a daily freeze, new contributions enter pending next/future balances.

The level transition consolidates the appropriate pools, skims prescribed allocations and funds
jackpots. The daily request that enters x00 first moves 40% of accumulated insurance into the live
future pool, before the word is requested, so that transition's draws include it. BAF's cash reservation
and the Decimator seal precede the tagged future-pool keep roll. Pending contributions rejoin the
live pools through the designated completion path.

While live, the principal accounting identity is:

```text
counted obligations = current + next + future
                    + pendingNext + pendingFuture
                    + claimablePool + yieldAccumulator

untracked yield = max(ETH custody + supported stETH balance - counted obligations, 0)
```

`claimablePool` includes reserved liabilities as well as player balances. Counting only balances
would incorrectly label some reserved prize or redemption money as yield.

**Why it is protected.** Frozen and pending pools prevent post-request deposits from changing
locked prize sizing. Transfers between pool categories preserve the total obligation; withdrawals
reduce custody and liabilities together. Surplus allocation uses all counted buffers. The current
FLIP purchase gate admits current-level tickets once that level is funded, except at a century level
(x00), which takes no FLIP from the request that starts its jackpots; next-level FLIP tickets still
need the qualifying redemption window.

**Boundary.** Internal accounting cannot prevent stETH loss or establish market parity with ETH.
Foil and other explicitly live-priced rewards need their own funding analysis; not every reward
amount is frozen just because its randomness is fixed.

Sources: [purchases](../contracts/modules/GamePurchase.sol),
[consolidation](../contracts/modules/DegenerusGameAdvanceModule.sol),
[yield distribution](../contracts/modules/DegenerusGameJackpotModule.sol),
[phase-specific accounting](ACCOUNTING.md).
Coverage: [pool invariants](../test/fuzz/invariant/PoolConservation.inv.t.sol),
[current routing regression](../test/fuzz/PromotionIntervalRouting.t.sol).

## 5. Tickets: queued promise through retirement

**Lifecycle.** A paid purchase, pass, loan ticket component or reward queues owed entries for a
wallet ID and level. A whole ticket comprises four trait entries. Entries above `_mintCeiling`
stay in far-future queues without traits; levels within the ceiling use read/write buffers.
Ordinary top-ups update owed amounts without creating duplicate wallet lanes in the same cohort.

An eligible request freezes the relevant queue before obtaining its word. Early activation can
bring the next level's future queue under the ceiling. The ticket worker assigns traits and writes
bucket occurrences in bounded rounds, preserving both the queue cursor and partially seated work.
It finishes the frozen future pool before the affected last-purchase consolidation and early-bird
draw can use it. Entries bought after that seal wait on the write side.

Materialized tickets become source inventory for daily draws, BAF and Bingo. Near-level jackpot
awards can be delivered directly with fixed draw/shuffle groups; other awards queue for the
appropriate level. Source buckets remain frozen while these awards are selected.

Two parity banks hold the nearby levels. Reuse first checks that old queue and foil work can retire,
then changes the level tag and logical live ranges. Old storage payload need not be erased. A
reader must validate the requested level and live length; a retired level cannot authenticate an
old win merely because an owner word remains there.

**Why it is protected.** Three different things have different state: an unmaterialized promise,
a committed queue entry, and a live trait occurrence. The request boundary prevents known-word
admission into the committed drain. Cursors prevent minting the same owed entry twice. Stable
entropy inputs and fixed group sizes prevent the caller's gas or identity from selecting traits.
Level tags and guarded retirement prevent later levels from inheriting old owners.

Far-future sampling is sometimes **one lane per registered wallet**, rather than weighted by that
wallet's owed tickets. Under the daily lock, a new player lane is forbidden where it would change
such a draw; an allowed top-up does not create another lane. Protocol jackpot awards can add lanes
in a prescribed order. Two protocol steps write lanes without the lock test: the creator's one-time
level-0 `initProtocolDeity` bootstrap, which the deployment script runs at deployment, and the level
transition's perpetual deity tickets at `level + 100`, which run after that day's draws. This is why
“every ticket input is globally immutable” would be inaccurate.

**Thanos scaling.** The owner-governance route declares a target at least three levels ahead, with
a shift no greater than eight and a projected-entry floor based on settled history. Once the target's
materialization window opens, the pending declaration cannot be changed. Queue/drain helpers apply
the target's effective scaling; existing created inventory is not a free-form owner-editable ledger.
The declaration guard prevents changing the terms of a level already entering materialization.

**Ending and limits.** Terminal processing pins its eligible payout level. With usable randomness
it drains the required inventory; without it the deterministic path tallies and consumes eligible
ticket references. Tickets do not universally confer a refund of purchase price. Future balances
also have declared Thanos scaling and saturation rules; the accepted small-balance truncation is
documented in [Known issues](../KNOWN-ISSUES.md).

Sources: [ticket worker](../contracts/modules/DegenerusGameTicketModule.sol),
[queue codec, ceiling and retirement](../contracts/storage/DegenerusGameStorage.sol),
[ticket entropy](../contracts/libraries/TicketEntropy.sol).
Coverage: [routing](../test/fuzz/TicketRouting.t.sol),
[known-word admission](../test/repro/UnpushedTicketRngSafety.t.sol),
[retirement and reuse](../test/fuzz/TicketStorageRecycling.t.sol),
[direct awards](../test/repro/DirectJackpotTickets.t.sol),
[queue invariants](../test/fuzz/invariant/TicketQueue.inv.t.sol).

## 6. Daily, level and early-bird jackpots

**Lifecycle.** After committed ticket work, the daily phase fixes the draw board and the applicable
ETH/ticket budgets. Its work record retains kind, level, board, budget and payout cursors. The
worker selects recipients from the eligible trait buckets, including prescribed deity virtual
weight. Solo, ordinary ETH, ticket, early-bird and golden awards use their defined legs. Large
awards can convert value into deferred half whale passes.

Each completed group pays from the appropriate pool or reservation and advances its cursor. A
later call resumes the unpaid suffix. Final-day cleanup routes unused value according to the pool
rules, retires the work record and advances the phase. Ordinary x5 Decimator levels have the special
one-day conversion described below; turbo also changes the phase schedule.

**Why it is protected.** Stored boards and work terms prevent a resumed call from constructing a
new draw. Ticket awards do not silently mutate the source buckets being sampled. Cash, pass cost
and sub-pass remainder have distinct accounting, avoiding double credit or lost liability. Phase
completion follows completed work rather than just the first payout attempt.

**Ending.** Terminal entry retires unfinished normal jackpot work without repeating paid groups.
Its special BAF reservation release is described separately. The terminal draw samples real entries
only, without deity virtual weight. An unfilled bucket is not a promise to pay its allocation to an
arbitrary caller.

Sources: [jackpot work](../contracts/modules/DegenerusGameJackpotModule.sol),
[draw and award work](../contracts/modules/DegenerusGameJackpotDrawModule.sol).
Coverage: [stored board](../test/repro/JackpotStoredBoard.t.sol),
[checkpoints](../test/repro/JackpotCheckpoints.t.sol),
[ticket award chunks](../test/repro/JackpotTicketAwardChunks.t.sol).

## 7. BAF: accrual, armed draw, reservation, awards and closure

**Accrual.** Settled winning Coinflip amounts contribute BAF scores. `DegenerusJackpots` accepts
those records only from Coinflip. Each player has two records tagged by bracket and epoch, so the
closing and following brackets can coexist. Vault can score in ticket-sampled awards but is kept
off the top-four board; sDGNRS is excluded upstream from BAF scoring.

**Commitment.** The x0 last-purchase seal arms the next day's weighted depositor draw and settles
Vault's relevant flips. Only direct deposits after arming contribute raw principal to that draw;
bonuses and record credits do not buy weighted tickets. GNRUS settles at the phase-ending request
before the new level and word. Bracket routing keeps later winning-flip credits out of the closing
score book, and the resolution day, stamped by the same request, keeps wins of earlier days out of
the next one.

**Gate and funding.** At the ten-level consolidation, the armed day's coinflip result, reverse flips
included, chooses payout or skip: the BAF has no roll of its own. On payout, `runBafJackpot` creates
a schedule and reserves its **cash liability**, debiting future funds and increasing `claimablePool`
once. It does not transfer the entire nominal BAF pool into player cash. `jackpotWork.paid` then
means reserved cash still uncredited.

**Awards.** Scatter allocates 50% of the nominal pool to each round's best score and 30% to its
second, divided across the rounds. The remaining head awards are 10% top bettor, 5% weighted
depositor and 5% word-selected third/fourth place. Rounds start at 48 and scale to at most 1,536.
Four bands cover the current level, next level, +2..5 and +6..99; unminted bands sample wallet lanes.

The worker draws round pairs and pays the scatter awards in fixed groups of eight in index order,
then the three head awards as a final group. Scatter alternates
cash and ticket-conversion legs; large awards split between cash and tickets/passes, with sub-pass
cash remainders included in the reservation calculation. Empty candidates pay nothing.

**Closure.** Cash credits reduce `work.paid`. The final group returns the uncredited reservation to
pending future funds, clears the board's logical length, increments its epoch and retires the work.
A skipped bracket keeps the ETH in future prizes and permits a one-time WWXRP consolation against
its tagged score. That consolation expires when the score's parity home is reused.

**Why it is protected.** Funding is fixed before deferred payment. Every group's effects and cursor
advance commit together. The remaining reserve has an explicit owner and release path. Epoch checks
make old scores stale without clearing every player. A resumed call cannot reroll a paid award or
choose a smaller group to change sampling.

One subtlety matters: ticket awards from earlier groups can add far-future lanes sampled by later
pairs. The guarantee is a fixed **execution sequence** under the daily lock, not that every later
pair sees the initial queue. The same groups start from the same preceding effects regardless of
transaction partition.

**Ending.** If terminal entry interrupts BAF, it subtracts exactly the still-uncredited reservation
from `claimablePool`. That value joins the terminal distribution; already credited winners retain
their ordinary claims.

Sources: [score, draw and epoch rules](../contracts/DegenerusJackpots.sol),
[BAF award engine](../contracts/modules/DegenerusGameJackpotDrawModule.sol),
[consolidation funding](../contracts/modules/DegenerusGameAdvanceModule.sol).
Coverage: [staged resume and accounting](../test/fuzz/BafStagedResume.t.sol),
[interrupted payout](../test/fuzz/BafStagedGameOver.t.sol),
[draw arming](../test/repro/BafDrawArming.t.sol),
[reuse](../test/fuzz/BafStorageReuse.t.sol),
[consolation](../test/fuzz/BafConsolationClaim.t.sol).

## 8. Decimator: burn, seal, generated field, rank and pay

**Entry.** The burn window opens on promotion to x4, excluding x94, or x99, and closes on promotion
to x5 or x00 before that request's word exists. Each wallet has one original entry per round.
Qualifying FLIP burns, at least 2,000 each, add credited stack and can replace the chosen board.
Each addition receives its own activity/boon terms and logical-day discount. The opening day is
protocol-stamped; the first player cannot choose when the discount clock starts.

**Seal.** Only the Game's self-call can seal the round. It checks the closed window, active read
word, round phase, pool width and empty settlement queue. Rejected or repeated seals return funding
without creating another round. Accepted nonempty rounds fix original count, aggregate stack and
pool; the Advance caller moves that pool from future funds into `claimablePool` once. Ordinary x5
uses 10%; x00 uses 30% of the relevant pre-jackpot future snapshot.

**Generated entries.** Ordinary x5 can fund additional entries from its one-day jackpot. The plan
fixes generated count, funding, solo amount and cohort weights before running the entries. Added
funding moves current-pool value into the same reserved liability. Generated owners are selected
from non-solo ticket cohorts and use their saved boards while the daily lock freezes preferences.
x00 is original-only. Multiple entries belonging to one wallet remain distinct entries.

**Bounded competition.** For total field size T, exactly `min(1000, ceil(T/2))` slots survive.
Disjoint strata plus a common random rotation select distinct IDs. Only survivors run the engine;
the protocol does not simulate every burned entry in a huge field. Original and generated workers
walk the same field, skipping the other entry type. Each simulation is limited to 48 shooters and
511 rolls. Shared dice, tagged board randomness and tagged tie keys determine scores. A heap keeps
at most 200 candidates.

**Ranking and payout.** Prize places are
`min(200, floor(T/2), max(20, ceil(T/10)))`. One original-only entry therefore earns zero places,
even if sampled. Ranking identifies the champion once. The champion receives the 5% bonus plus its
base share and division dust; payout rules convert some awards into half whale passes. Pass funding
is released to future prizes once at ranking. Cash awards consume the already-funded reservation,
and the payment cursor advances once per entry. Zero-winner rounds return their pool. Completion
marks the round finished and clears its settlement queue before another can reuse the shared heap.

**Why it is protected.** The entry cannot be changed after its closing commitment. Checked packed
widths bound aggregate stack/count. No-overlap guards protect shared entry/heap storage. Survivor
selection depends on field size and word, not how much gas a miner provides. Phases separate running,
ranking and payment, preventing a resumed rank from releasing pass funds again or a paid winner from
claiming twice. Equal marginal sampling probability does not imply independent survival across IDs.

**Ending.** This differs from BAF: there is no Decimator-specific terminal refund or release of its
uncredited reservation. Normal Decimator settlement stops at terminal entry. Already credited cash
remains claimable; a sealed unpaid reservation stays in `claimablePool` and is released through the
final sweep. A burned entry is not guaranteed a result or refund if the game ends mid-round.

Sources: [Decimator worker](../contracts/modules/DegenerusGameDecimatorModule.sol),
[sampling](../contracts/libraries/DecimatorSamplingLib.sol),
[full pricing and payout rules](DECIMATOR-BATTLE.md).
Coverage: [round lifecycle](../test/fuzz/DecimatorBattle.t.sol),
[sampling vectors and bounds](../test/fuzz/DecimatorSampling.t.sol),
[jackpot integration](../test/fuzz/DecimatorJackpotIntegration.t.sol),
[terminal word isolation](../test/repro/UnpushedDecimatorRngSafety.t.sol),
[run gas](../test/gas/DecimatorBattleGas.t.sol).

## 9. FLIP, Coinflip, auto-rebuy and carry

**Lifecycle.** FLIP is the zero-decimal token. Deposits burn spendable FLIP into dated Coinflip
stakes; many protocol rewards instead credit a future stake directly. The Game mirrors the daily
request index into Coinflip before requesting randomness. Daily application records the resolved
result. A player's bounded claim walk consumes resolved days, banks winnings or rolls auto-rebuy
carry, and advances `lastClaim`. Withdrawal or gameplay burns then consume eligible backing.

**Why it is protected.** Wallet tokens, banked winnings, unresolved stakes and rolling carry are
different balances. Transfer APIs do not silently withdraw carry. An enabled auto-rebuy position
cannot be changed while its requested daily flip remains unapplied; carry withdrawal/spending uses
the corresponding freeze. Tagged stake pages and a tagged collision fallback preserve live stakes;
the claim cursor makes retained page contents non-replayable. Mint and burn authority is restricted
to the appropriate protocol routes.

**Cleanup and boundary.** Unsettled stakes and carry older than 90 resolved days forfeit; banked
winnings do not. Vault has periodic settlement and BAF-seal backstops. First-time auto-rebuy
enablement is distinct from editing an already committed position. Protocol-account backing and
virtual Vault allowance are not ordinary transferable wallet balances. FLIP bookkeeping does not
entitle a player to post-game ETH or force the terminal engine to finish every old flip.

Sources: [FLIP](../contracts/FLIP.sol), [Coinflip core](../contracts/modules/CoinflipCore.sol),
[retention rules](STORAGE-REUSE.md).
Coverage: [carry accounting](../test/fuzz/invariant/FlipCarryAccounting.inv.t.sol),
[carry widths](../test/fuzz/invariant/FlipCarryWidths.inv.t.sol),
[Vault BAF settlement](../test/repro/VaultBafSettlement.t.sol).

## 10. Ordinary lootboxes and nested rewards

**Lifecycle.** A purchase validates box size/count, funds it, snapshots activity and applicable
uplift, and queues an order on the write buffer. The request commits its count. After redemption
and AFKing work, the human-box worker stores the advanced cursor and then resolves each order from
the read word, in one transaction.
The lootbox module delivers tickets, token rewards, boons, passes or bounded generated spins.
Redemption and direct/recirculated boxes use dedicated paths rather than pretending to be ordinary
queued orders.

**Why it is protected.** The committed order contains recipient, amount and pricing-relevant
snapshots. Orders cannot be moved to a known word. Activity uplift above baseline consumes a bounded
per-level allowance, except for daily AFKing boxes, which the subscription's daily quantity bounds
instead. Queue counts hide old payload on reuse. Atomic order resolution and bounded nested
reward paths keep a partially processed order from duplicating rewards on retry. Direct/recirculated
paths terminate the relevant recursive ETH-spin opportunity with tickets.

**Boundary.** Token reward pools and prescribed live funding caps can affect realized reward size.
Queued orders use quantized amounts/activity and have documented rounding effects. Unresolved boxes
do not become an automatic ETH refund on terminal entry.

Sources: [lootbox resolution](../contracts/modules/DegenerusGameLootboxModule.sol),
[box workers](../contracts/modules/GameAfkingModule.sol),
[queue and allowance details](ARCHITECTURE-DETAILS.md#lootbox-activity-allowance-and-order-queue).
Coverage: [allowance taper](../test/fuzz/LootboxEvTaper.t.sol),
[nested reward ordering](../test/repro/LootboxNestedDgnrsOrdering.t.sol),
[maximum human order](../test/gas/HumanOrderNativeGas.t.sol).

## 11. Degenesis launch sale

**Lifecycle.** Qualifying pre-launch spend earns purchase permission in the form of Degenesis
credit. During logical days 2–8, buying a Degenesis box consumes both credit and actual funding.
The whole payment is reserved in `claimablePool`. The first applicable later daily request splits
the cohort into quarters: restricted Vault purchase budget, sDGNRS AFKing, future prizes and
insurance. Only the last two leave `claimablePool` at this split.

Cohorts price in order, bind a daily word, and keep that word beyond ordinary RNG-ring reuse.
Settlement walks the cohort's fixed orders and closes it once. The seventh closure returns sDGNRS
AFKing funding above 10 ETH to its claimable balance and burns leftover Degenesis inventory.
Main-game level advancement is held through the launch window.

**Why it is protected.** Eligibility credit cannot substitute for ETH. Split flags prevent duplicate
allocation. The cohort's inventory budget is capped so the maximum aggregate award fits available
inventory. Frozen cohort pricing and a retained word prevent later cohorts or RNG sessions from
changing earlier outcomes. The cursor advances before reward delivery, within the same transaction.

**Ending.** Terminal setup splits remaining paid cohorts idempotently, releases the unused Vault
budget and sDGNRS AFKing into final prizes, and destroys unresolved sale work/inventory. Unresolved
orders forfeit; the restricted Vault budget is not an ordinary withdrawable Vault claim.

Sources: [Degenesis module](../contracts/modules/DegenerusGameDegenesisModule.sol).
Coverage: [sale solvency](../test/fuzz/DegenesisSolvencyVectors.t.sol),
[inventory](../test/fuzz/DegenesisSettlementInventory.t.sol),
[terminal handling](../test/fuzz/DegenesisTerminal.t.sol).

## 12. Foil packs, golden claims and Bingo

**Foils.** Buying a pack freezes its activity basis and queues it for the next daily commitment.
Foil generation creates four lines and records their first eligible draw day and generation day. Midday RNG does not
generate the pack. Match claims compare those lines with retained daily boards. Match bitmaps and
gold-paid flags consume entitlements before delivery; a grand paid at generation cannot also be
claimed as the lower gold ladder. Four tagged pack records are reused only after pending generation
and all relevant claim windows no longer need the old record. A collision can reject a new purchase
without preventing existing work from advancing.

**Safety boundary.** Match claims are blocked under the daily RNG lock because they spend live
future-pool funds. Golden claims have their own readiness/consumption gate and no equivalent daily
lock. Match randomness is fixed, but ETH caps, recirculation and sDGNRS payout amounts can read live
state: an unclaimed foil match is not reserved ETH. Match claims accept the latest recorded draw
day and its predecessor; gold claims use the generation-day window. Both close when liveness fires.

**Bingo.** A claim supplies occurrence indexes proving the account owns all eight colors of one
symbol at the level. The contract bounds each index, checks the owner, and sets the account/level
claim flag before reward calls. Anyone can settle it, but the owner gets the reward. The sDGNRS leg
is bounded by the remaining Reward pool. Bingo closes when the ending starts (the terminal latch set
on its first step, before the final level's tickets are created and the Reward pool is burned) or when
a later same-parity level actually takes over the ticket bank. Virtual deity weight is not eight owned
ticket occurrences.

Sources: [foil lifecycle](../contracts/modules/DegenerusGameFoilCore.sol),
[Bingo](../contracts/modules/GameBingo.sol).
Coverage: [generation cohort](../test/fuzz/FoilGenerationCohort.t.sol),
[pack reuse](../test/economics/FoilRecordReuse.t.sol),
[batch claims](../test/economics/FoilClaimBatch.t.sol),
[gold claims](../test/fuzz/GoldenTicketFoilPack.t.sol),
[Bingo](../test/unit/DegenerusGameBingo.test.js),
[Bingo closes at ending start](../test/fuzz/PurchaseDeadline.t.sol).

## 13. Whale, lazy and deity passes

**Lifecycle.** The purchase validates phase, eligibility, quantity, discount and recipient, debits
funding, and delivers the appropriate ticket range and bundled rewards. A deity purchase registers
one of the bounded symbol owners and starts perpetual ticket rights. Transition work extends those
rights once per transition. Deferred jackpot half-passes accumulate on the account; `claimWhalePass`
consumes the available award and delivers its ticket grant.

**Why it is protected.** Purchased and claimed range grants use the same queue ownership and
commitment rules as tickets; the creator's level-0 bootstrap grant writes its lanes directly.
Delivery adds to existing owed balances without discarding an earlier purchase. The transition
latch prevents duplicate perpetual renewal. Deity registration is bounded by the symbol registry;
bootstrap protocol passes are creator-only, level-zero and one-time per reserved owner. Claimed
half-passes are consumed before repeated delivery could reuse them. Deferred pass claims start at
the level after the current one when claimed; their start is not permanently fixed at award time.

**Boundary.** A bundled pass purchase is not an ordinary daily/level quest purchase. Deity passes
are soulbound, but account seizure has an explicit pass-transfer path. New purchases close under
liveness. A normal ending has no general deity refund; the deterministic ending below level 10 has
a limited FIFO, budget-capped refund rule. Unclaimed half-pass awards also stop being claimable when
liveness triggers. A pass is not a guaranteed redemption of its face price.

Sources: [pass purchases and claims](../contracts/modules/DegenerusGameWhaleModule.sol),
[perpetual renewal](../contracts/modules/DegenerusGameFoilCore.sol),
[deity token](../contracts/DegenerusDeityPass.sol), [deity rules](DEITY-BOONS.md).
Coverage: [perpetual entries](../test/fuzz/DeityPerpetualTickets.t.sol),
[half-pass awards](../test/fuzz/QuadrantWhalePass.t.sol),
[refund eligibility](../test/fuzz/DeityRefundEligibility.t.sol).

## 14. AFKing subscriptions, seats and funding

**Lifecycle.** A new ordinary subscription consumes a seat NFT and records quantity/mode and its
run start. Its first paid day is the next logical day. A bounded subscriber pass runs before the
daily request, taking claimable money, prepaid funding and then an eligible stETH pull. It queues
tickets or a box with frozen activity. The daily word later opens the committed boxes.

Run rewards accrue through checkpoints rather than one storage record per day. Explicit settlement,
changes and cancellation settle earned rewards. The streak goes back to Quests only when the run
ends: on cancellation, seizure or unfunded expiry. Unfunded ordinary members expire, forfeiting what
they had not settled; protocol seats pause. A seized subscription stops and is removed by later
member processing. Seat/member caps bound admission; protocol seats have their documented
exemptions.

**Why it is protected.** Subscription edits are closed across preparation, the daily lock and the
unfinished daily session, so users cannot change committed purchases after seeing the result.
Received stETH is credited by the actual balance delta, and gas admission precedes the dependency
call. Reward endpoints and checkpoints stop duplicate day credit. A live run does not spend shields
for days already covered by AFKing. Permissionless claims pay the member and its referrers.

**Boundary.** Expiry/seizure can forfeit unsettled FLIP and affiliate bases even while the streak
handback counts those days. An unset referral may be assigned before settlement, affecting accrued
affiliate routing. Seats consumed to start a run are not reminted on cancellation. Terminal entry
stops normal subscription processing; player funding follows claim/sweep rules, with the special
sDGNRS AFKing release described above.

Sources: [subscription engine](../contracts/modules/GameAfkingModule.sol),
[run settlement](../contracts/modules/GameAfkingClaims.sol),
[seat token](../contracts/AFKingSubscriptionToken.sol).
Coverage: [pending membership](../test/repro/AfkingPendingMembership.t.sol),
[run sections](../test/repro/AfkingSections.t.sol),
[capacity and completion](../test/gas/AfkingFullCapacityDailyWork.t.sol),
[funding admission recovery](../test/gas/SubscriberAdmissionRecovery.t.sol).

## 15. Quests, activity, streaks and shields

**Lifecycle.** Daily quests roll at the fresh daily request from the last applied word; level quests
roll at promotion. Authorized gameplay contracts report progress. Daily and level completion flags
prevent duplicate rewards (the growth-bet quest relies on Parimutuel's one bet per wallet per
round), and primary/secondary pairing determines when a completed secondary can pay. The current
level quest uses the `level + 1` price even when the purchased ticket routes elsewhere. Activity
consumers use either canonical live state or an explicit purchase/bet snapshot.

**Why it is protected.** Full day/level versions invalidate stale completion data, including beyond
256 levels. Primary completion cannot be hidden by a secondary completing in the same purchase.
Logical-day synchronization charges genuine missed days once, consumes shields once, and separates
manual streak state from AFKing run state. Returning from AFKing preserves the delivered endpoint's
primary credit, preventing a second reward for the same covered day, and that day's secondary is not
held behind a primary already credited. A run that delivered nothing does not cover its start day.

**Boundary.** Quest menus based on a previously applied word are public in advance. A known quest
menu is part of the rules; it is not evidence that future payout randomness is known. Pass purchases
do not earn the same quest progress as ordinary tickets/boxes. Live activity changes must not be
retroactively substituted into an already frozen reward snapshot.

Sources: [Quests](../contracts/DegenerusQuests.sol),
[mint/activity synchronization](../contracts/modules/DegenerusGameMintStreakUtils.sol).
Coverage: [packing versions](../test/fuzz/QuestActivePacking.t.sol),
[request-time activation](../test/repro/QuestLiveAtRequest.t.sol),
[shield consumption](../test/repro/QuestShieldCrossDayDoubleConsume.t.sol),
[current level gate and returned streak](../test/fuzz/LevelQuestGateAndStreakReturn.t.sol).

## 16. Affiliates and level reward claims

**Lifecycle.** A valid code resolves to an account and establishes the supported referral chain.
Qualifying purchases route commissions/kickbacks and credit leaderboard scores. Ordinary purchases,
AFKing settlement and GNRUS donations have different documented commission routes. Scores accrue
toward `level + 1`. At transition a fixed affiliate sDGNRS allocation supports score-proportional
claims for the now-current level.

**Why it is protected.** The earnings representation keeps exact recent scores and separately
clipped activity history. Saturation adds only the accepted score increase to the denominator;
clipping does not cap the actual commission payment. Frozen level scores and a fixed allocation
prevent the proportional claim formula from shrinking simply because another affiliate claims
first. The account/level claim marker is written before reward interactions.

**Boundary.** Historical exact scores eventually leave retained storage. A seized account's code
continues to name that account, so subsequent earnings go to its lender/payee. An AFKing run with no
stored referral can acquire one before its accrued base settles. These are routing rules, not a
promise that referral ownership always follows the original address.

Sources: [Affiliate](../contracts/DegenerusAffiliate.sol),
[score arithmetic](../contracts/libraries/AffiliateEarningsLib.sol),
[reward claims](../contracts/modules/GameBingo.sol).
Coverage: [storage reuse](../test/fuzz/AffiliateStorageReuse.t.sol),
[sDGNRS claim](../test/fuzz/AffiliateDgnrsClaim.t.sol),
[cached activity](../test/fuzz/ActivityAffiliateCache.t.sol).

## 17. Boons and protocol deity draws

**Lifecycle.** Boxes and deity gifts issue typed boons. They expire, except that a box-drawn
Decimator boon has no expiry, and Activity, Quest shield and Whale pass awards apply at once. The
relevant purchase/bet path consumes its own eligible lane; unrelated currencies/categories remain
separate. Manual paid-deity gifts have daily slot and lifetime recipient limits. Ordinary ETH
Degenerette bets on the protocol deities' symbols build weighted cumulative intervals for next-day
automatic boon draws.

**Why it is protected.** Bet amount, recipient and activity weight are recorded before the future
award word. Each issuer's three-bit awarded mask is set before delivery. Binary search over checked
cumulative weights avoids a participant-wide draw loop. Two day-tagged banks prevent stale pools
from being drawn on another day's word. Weak/duplicate boon collisions do not cause a reroll or
extra recipient selection. Self-funded/operator and gifted bets apply distinct consumption rules.

**Boundary.** Automatic draws use replacement, so one player can win several slots. A stronger
day-only deity boon can replace a weaker box boon that had a longer expiry; gifts need not have
recipient consent. Expired automatic pools do not award later. Manual paid-deity gifting has no
general game-over check, but it is not an ETH withdrawal route.

Sources: [boon delivery and automatic draw](../contracts/modules/DegenerusGameBoonModule.sol),
[boon actions](../contracts/modules/GameBoonActions.sol), [complete boon rules](DEITY-BOONS.md).
Coverage: [protocol draw](../test/fuzz/ProtocolBoonDraw.t.sol),
[expired-lane gifts](../test/fuzz/DeityGiftExpiredLane.t.sol),
[maximum draw work](../test/gas/ProtocolBoonAdvanceGas.t.sol).

## 18. Degenerette bets

**Lifecycle.** Placement checks currency, symbol, spin count, stake units, funding and recipient
authority. It snapshots effective stake/activity into the current write queue. The request freezes
the count. After boxes, the worker resolves each read-side bet from its session word, applies the
currency-specific payout rules and advances the cursor. ETH payout uses the available future-pool
funding and prescribed overflow behavior.

**Why it is protected.** A bet cannot target an already revealed read word. Fixed lane contents
prevent changing stake or symbol after commitment. Spin limits bound one bet's work. The worker's
transient cursor blocks reentry and hides its in-flight settled prefix; a revert restores payouts
and progress together. Reused lanes are overwritten and old tails stay outside the read count.

**Boundary.** Caps and overflow rewards are part of the payout, so nominal spin value is not always
cash owed. ETH accidentally sent with a FLIP bet is handled as prepaid AFKing funding for the
funding account. Unresolved normal bets are not guaranteed a terminal refund.

Sources: [placement](../contracts/modules/GameDegeneretteBet.sol),
[resolution](../contracts/modules/DegenerusGameDegeneretteModule.sol),
[queue specification](DEGENERETTE-BET-QUEUE.md).
Coverage: [stray ETH](../test/repro/DegeneretteStrayEthToAfking.t.sol),
[read-side RNG safety](../test/repro/UnpushedSidegameRngSafety.t.sol),
[bounded sweep](../test/gas/DegeneretteSweepGas.t.sol).

## 19. Craps: seats, reservations, jackpot battle and auxiliary pools

**Scheduled/custom lifecycle.** An entry burns FLIP, spends a pass or uses an authorized comp; it
stores its board and seat terms before closing. The house (sDGNRS) day seat is the exception: when
it cannot be funded it is seated unfunded. Future reservations precede that day's price draw.
Closure binds the field to a later RNG cohort; a custom battle past its entry close is bound together
with the next scheduled window to close, on the same word. The table resolves seats in a persistent
order using the bounded pure engine, credits rewards, finalizes allocations and retires the work.
Saved preferences are defaults for future awards, not permission to rewrite an existing committed slip.
`LootboxCraps` supplies the Game day/RNG bridge used by the table.

**Jackpot battle lifecycle.** At the daily request, the field locks paid seats, fee, subsidy
baseline, high-reserve contribution and award target. The Game then appends awarded seats sampled
from the eligible far-future queues in chunks of up to 50 seats. The last draw seals the field
before any seat can settle. Settlement processes paid window seats, day seats and awarded seats in
order. Repeated awards to one wallet retain separate bet identities. The high-reserve draw has its
own bounded cursor and single final decision.

**Progressive/high/comp lifecycle.** Qualifying plays and finalizations feed their prescribed
budgets. A qualifying run can consume a progressive share; an eligible high field can win the
accumulated reserve. Comp accrual is booked once at the designated seal/finalization. Grants debit
the shared comp allowance and a delegate's allowance atomically. Donating comps to an open field
does not itself manufacture more comp allowance.

**Why it is protected.** Entry closure and request binding prevent board or field changes after the
settling word is known. Daily preference edits are locked while generated awards use them. The pure
engine has bounded roll/hand limits, and fixed settlement ordering preserves shared-pot effects
across chunks. A 64-day bank is read only with a matching day tag; stale payload is not a new seat.
Comps are a separately controlled allowance, not circulating FLIP or Vault share backing.

**Expiry and ending.** Scheduled day D can settle or receive the prescribed unopened-day refund (a
pass for a day ticket, the price back to the shared comp allowance for a prepaid window reservation)
through D+30; D+31 skips remaining work without refund. Custom battles do not use this
scheduled deadline. Midday request refusals can leave ordinary windows waiting toward it. A word
applied after the next wall reset leaves that day unopened. Terminal priority does not guarantee
completion of pending Craps FLIP payouts. This system is not an escrow guarantee to return every
entry's original FLIP.

Sources: [table](../contracts/modules/CrapsBattleCore.sol),
[jackpot lifecycle](../contracts/JackpotBattle.sol), [engine](../contracts/CrapsEngine.sol),
[progressive actions](../contracts/modules/CrapsProgressiveActions.sol),
[Craps lifecycle specification](CRAPS-PREFERENCES.md).
Coverage: [field awards](../test/craps/CrapsJackpotBattleAwards.t.sol),
[high reserve](../test/craps/CrapsHighReserve.t.sol),
[storage reuse](../test/craps/CrapsStorageReuse.t.sol),
[Craps RNG invariants](../test/fuzz/invariant/CrapsRngSeal.inv.t.sol),
[comp grants](../test/fuzz/VaultCrapsComps.t.sol).

## 20. sDGNRS, DGNRS and redemption batches

**Tokens and backing.** sDGNRS holds the reserve/reward machinery. DGNRS is its transferable
wrapper allocation with level vesting; it cannot be exchanged for sDGNRS. Wrapper operations burn
the corresponding units before release; they must not create a second claim on the same backing.
Century recycling replenishes designated reward inventories using a once-per-century marker and
closes permanently on terminal inventory destruction. It changes distribution/supply, not backing.

**Live redemption lifecycle.** A burn removes tokens from spendable supply but keeps them in the
open batch's escrowed holder base. It records beneficiary and first activity snapshot. The next
fresh request closes the batch, prices its share, removes the relevant FLIP backing and protects its
maximum payout, cash and box legs together, in the Game reserve. Consumer stage 1 fixes the batch
roll and settles each beneficiary. The cash leg credits Game claimable; the box leg uses that
session's word. The cursor consumes a claim before nested delivery. Completion releases rounding
leftovers and retires the batch's logical player count.

**Why it is protected.** Ordinary loans, AFKing and whale purchases cannot consume the protected
Game reserve. Open escrow prevents a burn from prematurely shrinking the pricing denominator.
The batch cannot be reassigned a later session's word because it blocks read completion. Beneficiary
IDs and tagged batch locators prevent stale claims after parity reuse. Direct/box/dust routing
reconciles with the reserve debit.

**Ending.** A closed unresolved batch receives the flat terminal roll of 100; one already resolved
live retains its roll. Open claims unwind at deterministic ending value. Terminal redemption claims
pay the authorized payee directly, avoiding the Game's shorter claim deadline. Ordinary post-game
token burns also use deterministic backing value. After the Game sweep, the sDGNRS year sweep opens
at terminal completion +365 days; its first execution closes native/wrapped burns and redemption
claims.

**Boundary.** Live burns are gambling redemptions, not instant fixed-price ETH exits. Pricing occurs
at close and rewards/caps can affect value. Century recycling dilutes according to the disclosed
rules. Staking-token health and payout liquidity remain external assumptions.

Sources: [sDGNRS](../contracts/sDGNRS.sol), [DGNRS](../contracts/DGNRS.sol),
[reserve accounting](ACCOUNTING.md).
Coverage: [protected reserve](../test/repro/RedemptionReserve.t.sol),
[automatic settlement](../test/fuzz/AutomaticRedemptionSettlement.t.sol),
[reentry](../test/repro/V62RedemptionReentrancy.t.sol),
[redemption invariants](../test/fuzz/invariant/RedemptionInvariants.inv.t.sol),
[century recycling](../test/economics/SdgnrsCenturyRecycle.t.sol).

## 21. Account loans, repayment and seizure

**Lifecycle.** Only the account's own wallet may borrow against eligible far-future ticket
collateral. A deterministic quote and selected due level bound principal. Funding debits sDGNRS or
the enabled Vault fallback and credits the borrower's AFKing balance, with the late-purchase ticket
component where applicable. No Game ETH leaves merely because a loan is originated.

Before the due level, manual repayment uses fresh ETH then account balances and credits the lender.
At promotion to the due level, bounded settlement runs before RNG consumers. Sufficient account
funds repay automatically; otherwise the lender acquires the account, old operator control lapses,
the subscription stops, and the explicit liquidation actions execute. An operator approval the
lender sets on an acquired account has no effect. Each settled loan retires once.

**Why it is protected.** Collateral selection excludes already-created tickets and restricts the
horizon. A protected redemption reserve is not lending liquidity. Account-wide seizure preserves
the tickets/history under one ID instead of copying collateral into two accounts. Cursor ordering
prevents a due account from receiving and withdrawing the new phase's payouts before settlement.
New loans close 48 hours after the last completed daily session, before the 14-day hard-stall ending.

**Boundary.** At the due level, a borrower may fund automatic repayment after seeing a delivered
word; that is permitted. Ticket face value is not guaranteed liquidation recovery. A purchase-timeout
ending settles loans first at the current repayment price; a hard stall leaves remaining loans as
they stand, permanently. Thus “every loan is eventually repaid or seized” is false.

Sources: [borrowing](../contracts/modules/GamePurchase.sol),
[due/terminal settlement](../contracts/modules/DegenerusGameAdvanceModule.sol),
[seizure](../contracts/modules/DegenerusGameGameOverModule.sol),
[loan rules](ACCOUNT-LOANS.md).
Coverage: [independent loan ledger](../test/fuzz/invariant/LoanAccounting.inv.t.sol),
[terminal conservation](../test/fuzz/TerminalLoanConservation.t.sol),
[mature composition](../test/repro/MatureComposition.t.sol).

## 22. Parimutuel growth markets

**Lifecycle.** An eligible account takes one over/under position per open round and burns the fixed
FLIP stake. The Game supplies the actual growth outcome through `recordGrowth`. Settlement walks
the winning side in bounded batches and credits Coinflip stakes, then advances to the next sealed
round. There is no player-chosen RNG word for this market.

**Why it is protected.** Account authorization, eligibility and the last-bet round prevent duplicate
positions. Only Game can seal outcomes or drive the payout worker. Packed side counts and a stored
round/position cursor separate accepted bets from paid winners. Empty winning sides can be skipped
without dividing by zero. The miner prioritizes a due daily request but places growth work ahead
of optional midday requests.

**Boundary.** It pays the coded growth result and distribution, not a guaranteed return of stake.
Terminal work preempts ordinary growth settlement; an outstanding FLIP market is not a reserved
terminal ETH claim.

Sources: [Parimutuel](../contracts/DegenerusParimutuel.sol).
Coverage: [placement](../test/fuzz/ParimutuelGrowthBet.t.sol),
[settlement](../test/fuzz/ParimutuelSettlement.t.sol),
[batch gas](../test/gas/ParimutuelSettlementGas.t.sol).

## 23. WWXRP daily draws, boons and the century incinerator

**Lifecycle.** Gameplay credits or authorized minting produce WWXRP. A player burns eligible value
into a daily draw, recording an activity/boon-weighted cumulative interval before the following
day's word. A permissionless claim checks the actual winning interval and credits its stored owner
through Coinflip. Typed WWXRP boons are consumed by their authorized application paths.

At x99, qualifying burns also enter the x00 incinerator. When the armed day's coinflip loses, the
century BAF skips and the Game-only resolver chooses a winner weighted by each entry's burn, activity
multiplier and boon. The award is 10% of the FLIP deposited directly for that lost day. This does not
consume the skipped BAF ETH pool.

**Why it is protected.** Entry intervals fix ownership/weight before the draw. Claimed markers
prevent repeats and pay the stored account rather than the caller. Absolute day/bracket tags reject
reused banks. The claim window closes before a new same-bank day can overwrite live entries.
Incinerator payment checks the recorded losing result instead of treating absent data as a loss.

**Boundary.** Daily claims have a short window tied to the retained result and requested logical day;
they are not permanent. Vault governance can mint WWXRP, change game award scale and authorize
minters. Scarcity and unprivileged control over supply therefore are not safety promises.
There is also a terminal exception to the ordinary commitment story: the daily draw can remain
enterable after the terminal word is recorded, but its prize is a FLIP stake on a day that will not
resolve after liveness. It is not another terminal ETH claim.

Sources: [WWXRP](../contracts/WWXRP.sol), [application rules](WWXRP-BOONS.md).
Coverage: [bank reuse](../test/repro/WwxrpBankReuseTail.t.sol),
[missing incinerator result](../test/repro/IncineratorStallAwardGuard.t.sol),
[mint scale](../test/fuzz/WwxrpGameMintScale.t.sol),
[claim-window properties](PROPERTIES.md#wwxrp-claim-window).

## 24. Records and trophies

**Lifecycle.** Authorized gameplay paths present record candidates to Coinflip. A strict improvement
updates the standing mark and soulbound trophy. For the four ordinary record types, the pool share
requires the initial record or at least a 20% improvement; the accrued share is capped. Dice Run
has its separate minimum/improvement rule. The awarded FLIP is deducted from the shared record
pool, and the supported sDGNRS leg is routed through Game.

**Why it is protected.** The same mark cannot pay twice. A small ratchet can update a trophy without
implicitly earning the larger cash-equivalent reward. Caller checks prevent outsiders from inventing
a qualifying mark. Trophy updates make no recipient callback and are not financial entitlement
inputs; renderer failures cannot change the record pool's accounting.

**Boundary.** Bounties depend on the remaining pool and record rules, not an uncapped promise.
Winning a trophy does not give control over protocol funds. A Biggest Degenerette record's FLIP waits
beside its bet and is staked on a FLIP spin chain when that bet resolves, so it can pay nothing. The
other record rewards are credited as Coinflip stakes when the record is set.

Sources: [record engine](../contracts/modules/CoinflipCore.sol),
[trophy](../contracts/DegenerusRecordBounty.sol).
Coverage: [record pool](../test/fuzz/BigRecordPool.t.sol),
[arming](../test/fuzz/BigRecordArming.t.sol),
[lifetime model](../test/fuzz/RecordLifetimeModel.t.sol).

## 25. Vault shares, owner governance and delegated spending

**Shares.** DGVE represents the Vault's supported ETH/stETH reserve and game balances; DGVF has its
separate FLIP reserve. A DGVE redemption calculates the proportional share, obtains supported
Game-side liquidity as needed, burns shares and pays assets. A DGVF redemption burns shares, then
claims Coinflip winnings up to its payout when any are claimable, and mints the FLIP. Mixed exits
send stETH before ETH callbacks. A full-supply burn uses the explicit refill rule rather than
leaving later accounting with zero supply. The two share classes do not grant interchangeable
reserve claims.

**Governance.** Owners escrow DGVE and can delegate voting control. A proposal binds target, value
and calldata hash. Execution requires more than 50.1% of live supply in eligible support, excluding
same-block additions, and an active, unexecuted proposal. It marks execution before making the
allowed call. Withdrawals/delegation changes clear support. Direct Vault gameplay has its own
sorted-owner, prior-block majority check and limited targets.

**Why it is protected.** Voting delegation does not grant escrow withdrawal rights. An approved
proposal cannot substitute different calldata. Target/selector allowlists constrain the executor.
Comp delegates spend within both their allowance and the shared budget; they do not gain the right
to refill it or appoint other delegates.

**Boundary.** An authorized majority can spend Vault assets and exercise the substantial powers
listed in Security. There is no mandatory review timelock, and excluding same-block borrowing does
not exclude borrowed voting weight across blocks. Shareholders are exposed to authorized Vault
spending. Fixed contracts have no proxy upgrade path, but supported configuration remains mutable.

Sources: [Vault](../contracts/DegenerusVault.sol),
[owner governance](../contracts/DegenerusOwnerGovernance.sol),
[owner action allowlist](../contracts/libraries/OwnerActions.sol),
[authority boundaries](../SECURITY.md).
Coverage: [share math](../test/fuzz/invariant/VaultShareMath.inv.t.sol),
[governance protocol tests](../test/governance/OwnerGovernanceProtocol.t.sol),
[governance invariants](../test/governance/OwnerGovernanceInvariant.t.sol).

## 26. Admin, VRF funding and stETH liquidity

**Lifecycle.** Native subscription funding comes from the permitted surplus/sDGNRS routes and
donations. `donateVrf` forwards the full payment to the subscription and only then credits the
donor's prescribed midday request budget. Normal request gates check funding/fee/work eligibility.
Governed retries and stall-recovery coordinator proposals use the rules in the RNG lifecycle.
Staking preserves required ETH reserves; an Admin swap exchanges supplied ETH for corresponding
Game stETH under its authorization.

**Why it is protected.** Donor request credit follows actual funding. A refused daily or mid-day
request rolls back its seal, so no sealed cohort survives without a request. A refused terminal
request keeps the ending's one-shot swap latch and timeout origin, and later calls retry it.
Dependency gas floors are checked before calling the coordinator or stETH, so deliberately starving
a call is not supposed to select the “dependency failed” branch. Recovery votes have their own
proposer, weight, threshold, expiry and recovery-cancellation checks.

**Boundary.** Governance can replace the external coordinator. The supported stETH assumptions
include share rounding; nominal transfer events may differ by a few wei from received value.
Some failed/malformed balance reads count as zero. At terminal setup or the one-shot Game sweep,
such a failure can exclude stETH that remains in custody. Transfer failure instead reverts the
relevant payout. Those behaviors do not guarantee recovery from an arbitrary failed asset.

Sources: [Admin](../contracts/DegenerusAdmin.sol),
[funding helpers](../contracts/storage/DegenerusGameStorage.sol),
[liquidity actions](../contracts/modules/GameActions.sol),
[dependency policy](../SECURITY.md#external-dependencies-and-settlement).
Coverage: [admin isolation](../test/repro/AdminIsolation.t.sol),
[bounded-call behavior](../test/repro/BoundedCall.t.sol),
[failed stETH sweep read](../test/repro/V08StethDeadSweep.t.sol).

## 27. GNRUS and charity rights

**Lifecycle.** GNRUS has protocol gameplay positions and charity allocation/voting rules. Donated
ETH tickets belong to its account; the donor receives the specified commission/reward, not
ownership of the donated tickets. Its phase-ending purchase first settles Coinflip backing before
the new commitment. At game over, unallocated inventory is burned. At the final sweep it receives
its sink allocation, stamps recovery time and attempts to cash out held sDGNRS/DGNRS.

Each charity level collects ballots against the current slate. Game-only `pickCharity` advances the
level marker first, awards the eligible winning slot 2% of remaining unallocated GNRUS, then applies
queued slate edits for the next level. A repeated call for the old level does nothing. Applying edits
after selection prevents a recipient replacement from redirecting votes already cast in that level.

Holders burn GNRUS against available backing. After the Game final sweep and sDGNRS's first year
sweep, the authorized Vault route can redeem a holder's full balance **to that holder**. Residual
recovery to Vault opens only three years after that first year sweep.

**Why it is protected.** Donation admission uses exact payment and cannot use GNRUS balances to
cover a donor shortfall. Holder redemption burns the entitlement before asset payout. The recovery
route does not let the executor choose a different recipient. The long residual delay follows the
last scheduled inflow rather than starting before it.

**Boundary.** Charity ballots use balance at casting under the contract's rules; burning afterwards
does not retract recorded weight. Holder exits receive backing available when they execute.
Automatic final cash-outs can fail and leave later recovery necessary.

Sources: [GNRUS](../contracts/GNRUS.sol),
[donation purchases](../contracts/modules/GamePurchase.sol),
[GNRUS settlement details](ARCHITECTURE-DETAILS.md#baf-scatter-and-staged-payout).
Coverage: [final sweep cash-out](../test/gas/GnrusFinalSweepGas.t.sol),
[funded ticket purchase](../test/gas/GnrusFlipTicketsGas.t.sol).

## 28. Ending, terminal claims and final retirement

**Trigger.** The purchase timeout is based on 30 logical purchase days, session completion and a
later wall reset with the goal still unmet. Hard-stall checks separately use 14 days without a
completed daily session, an active request not yet published within its original timeout, or an
expired refused terminal-request timer. Receipt of a callback alone does not complete a day. Funded
last-purchase/jackpot work has its own completion rules.

**Latch and loans.** The first terminal step pins the payout ticket level and latches terminal
entry. A hard stall latches the deterministic ending there; it can still take over a
purchase-timeout ending until terminal setup latches `gameOver`. It retires normal jackpot
continuations, releases unpaid BAF cash, and stops normal admissions. A purchase-timeout ending
settles outstanding loans before terminal randomness; a hard stall skips the remaining loan work.
Already settled loans stay settled.

**Distribution.** With usable VRF, the ending commits/drains its terminal cohort and pays its ticket
jackpot in checkpoints. The deterministic path tallies eligible weights and lets claims consume
their references against a fixed `deadPot`. Setup splits Degenesis, applies only the eligible
deterministic deity refunds, releases the Vault's Degenesis budget and all sDGNRS AFKing funding to
the final prizes, burns all undistributed sDGNRS pool inventory (an unclaimed affiliate allocation
included) and, below level 30, the DGNRS that never vested with the sDGNRS behind it, and zeroes
live prize pools. Existing claims and redemption reserves remain reserved.

**Why it is protected.** Terminal setup and payout use separate latches/cursors, so resuming cannot
reset the pot, refund twice or replace the eligible cohort. Consumed deterministic references cannot
claim again. The claim timer `GO_TIME` starts when terminal payout setup/work has completed as
required by that path, not at the first attempt to end the game. Cash already credited by normal
work is not clawed back merely because later work was interrupted.

**Final Game sweep.** At `GO_TIME + 30 days`, one sweep releases the Game redemption reserve to
sDGNRS, closes player claims and pays Vault, sDGNRS and GNRUS their recognized balances plus thirds
of the remainder. A custody shortfall uses the prescribed pro-rata sink split. It then calls GNRUS's
cash-out hook and attempts VRF subscription shutdown. A coordinator's cancellation refusal has a
recovery policy; it is not permission to repeat the asset sweep.

| Entitlement or work | Retirement boundary |
| --- | --- |
| Game player winnings, prepaid AFKing and dead-VRF claims | Forfeit/close at the Game final sweep, 30 days after terminal completion |
| Uncredited sealed Decimator reservation | Not resumed normally; released through the final sweep |
| Unresolved ordinary boxes, bets and Degenesis orders | No general refund or promise to finish after terminal entry |
| Deferred half whale passes and foil/golden claims | Claims close when liveness triggers; they do not turn into cash refunds |
| sDGNRS native/wrapped burns and terminal redemption claims | Close when the first eligible year sweep executes |
| GNRUS holder recovery | Forced holder payout opens after the final/year sweep gates; residual recovery has the further three-year delay |
| Retained storage words | Physical presence never overrides a consumed cursor, retired tag or swept flag |

Sources: [ending and sweep](../contracts/modules/DegenerusGameGameOverModule.sol),
[ending predicates](../contracts/storage/DegenerusGameStorage.sol),
[terminal accounting](ACCOUNTING.md#terminal-and-post-game-over).
Coverage: [terminal checkpoints](../test/repro/TerminalPayoutCheckpoints.t.sol),
[deterministic ending](../test/fuzz/DeadVrfEnding.t.sol),
[sweep legs](../test/fuzz/FinalSweepPayoutLegs.t.sol),
[deadline boundary](../test/repro/FinalSweepBoundary.t.sol).

## 29. Storage reuse, deployment composition and readers

The deployment wrappers compose fixed implementations; delegatecalls execute against their host's
storage. Layout and selector compatibility are therefore financial correctness requirements.
Compile-time addresses, selected profile and compiler settings are part of the deployment input.
An ABI existing somewhere in the repository does not prove the selector exists on the actual target.

Tickets, Coinflip pages, BAF scores, redemption batches, foil records, WWXRP and scheduled Craps
reuse storage with different tags and windows. Their common rule is **validate identity and live
range before interpreting retained payload**. Cursors mark consumed prefixes; tags distinguish
levels/days/brackets; counts hide old tails. O(1) retirement avoids a storage-clear loop whose gas
cost grows with all historical participants.

DegenerusGameLens, CrapsLens and DeityBoonViewer are read interfaces, not additional payout
authorities. Raw storage readers must use matching layouts and one block's state. Event history is
needed after retained banks roll over. Renderer/icon configuration has its own authorization and
finalization rules; cosmetic output is not proof of financial ownership or a committed result.

Sources: [module map](MODULE-MAP.md), [packing](STORAGE-PACKING.md),
[retention](STORAGE-REUSE.md), [display dependencies](DEITY-PASS-CUSTOMIZATION.md).
Coverage: [retired ticket readers](../test/repro/RetiredTicketReaders.t.sol),
[reuse regressions](../test/repro/StorageReuseRegression.t.sol),
[build/layout validation](TESTING.md#production-build-and-artifact-gates).

## What this review establishes

The code paths examined provide specific reasons for the lifecycle design: committed read/write
separation, funded reservations, bounded deterministic work, recipient-bound credits, consume-once
markers and guarded storage reuse. Existing tests target many of those exact failure modes. The
links above identify coverage to inspect or rerun; they are not fresh pass claims.

The following source checks were run successfully during this documentation review:

| Check | Result and meaning |
| --- | --- |
| `make check-delegatecall` | Passed: 74 directly aligned sites and 5 justified indirections among 79 discovered sites |
| `make check-raw-selectors` | Passed with 18 documented exceptions; no unjustified raw selector/encoder sites |
| `make check-array-delete` | Passed: ticket queue codec checks and no forbidden unbounded dynamic-array deletion |
| `make check-rng-window` | Passed: 142 live word-access sites registered and the freeze-set enumeration present |
| `make check-pool-writes` | Passed: 105 scoped obligation-mutation sites registered and classified |

These checks establish structural consistency, not correctness of every classification. No fresh
Foundry, Hardhat, fork or symbolic campaign was run for this documentation change. Prior evidence
has its own captured inputs and limits, described in [ETH exit assurance](audit/ETH-EXIT-ASSURANCE.md).

The remaining universal obligation is stronger than aggregate solvency: every reachable caller must
credit the right account, for the right amount, from the right source, at most once, while every
mandatory queue remains finishable under the supported execution conditions. A large reserve can
hide an incorrect entitlement from a simple `assets >= liabilities` assertion. A fixed RNG word
does not freeze every live payout input. A successful ordinary lifecycle does not establish the
interrupted terminal lifecycle. Those distinctions are the basis for using this map as a review
reference rather than treating it as a blanket safety certificate.
