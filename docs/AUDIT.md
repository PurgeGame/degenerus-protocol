# External audit handoff

## Target and identity

**Audit tag: `audit-2026-12-12`** (the commit this tag points to). The target is the **EIP-170
profile**, selected by `PROFILE=eip170`, with deployment order and aliases in
[deployments/eip170.json](../deployments/eip170.json). Runtime and initcode ceilings are 24,576 and
49,152 bytes per deployment. Compiler settings are Solidity 0.8.38, via IR, optimizer runs 1,000 and
EVM Osaka. Solidity lists three bugs for 0.8.38, and `make check-compiler-bugs` pins and re-checks
each. SOL-2026-8 (a storage copy between overlapping recursive structs) needs a struct type that
contains a dynamic array of its own type; no contract here declares one. SOL-2026-9 needs ABI coder
v1 in the legacy pipeline; the build is via IR. SOL-2026-10 (the Yul optimizer's
UnusedStoreEliminator can remove a needed write) has no fixed release and no source precondition:
every write the step removes from the deploy set is reviewed against a build without the step, and
none is needed ([compiler bugs](audit/COMPILER-BUGS.md)).

[scope.txt](../scope.txt) lists the deployment import closure plus optional lenses and readers. Its
final **display data: dependency review only** section separates artwork and renderer code;
financial dependencies and authorization remain relevant. Generated facades and the selected profile
import file are labeled with their generator.

**The Glamsterdam profile is out of scope.** Its shells, deployment manifest and compatibility
compositions remain in the repository for build and fixture compatibility. The scope checker follows
imports from the EIP-170 deployment roots; it does not infer use from module names. The four
compatibility bundles import Glamsterdam shells, while the foil compatibility bundle combines user
and worker code outside the EIP-170 deployment closure. See [out_of_scope.txt](../out_of_scope.txt)
for their exact paths.

There is one repository identity manifest: [source-sha256.txt](audit/source-sha256.txt). It hashes
scoped sources, retained compilation dependencies, build inputs, tests (including vectors, tables
and module helpers) and assurance tools.
Inclusion in the manifest does not expand audit scope or attest to test success. ETH-exit evidence
contains its own run-specific input hashes; those identify that bounded campaign, not a second audit
target.

Verify from the repository root before running a fixture that patches address constants:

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

Packed counters and amounts are sized for the reachable range. A width that only unrealistic sizes
exceed is accepted as a loss of value to the account concerned. It is in scope when the truncation
or wrap can revert or stall mining, a claim, a withdrawal or the ending.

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
complete Foundry/Hardhat battery or the 116-partition deep invariant matrix on the final handoff.
Hosted CI and the final audit commit/tag require their own validation; see [Testing](TESTING.md).

## Project High-severity criteria

A High finding must demonstrate substantial impact that one actor can cause unilaterally without
vault-owner privileges (the executor authorized by >50.1% of DGVE, initially held by CREATOR, and
its comp delegates and battle creators), from a healthy live-game state: the game has not ended, VRF
is functional, and the mining chain is called to completion every game day unless the chain itself
cannot complete. The finding must not require an unrelated service outage, prolonged miner
inactivity or a pre-existing unhealthy state.

The completion assumption does not excuse an execution failure: an actor-induced gas/revert brick,
stall or premature game-over remains eligible when caused from those healthy conditions.
Catastrophic loss, diversion or permanent lock of terminal distributions is also eligible, even
after game-over or during VRF failure. Other findings outside these assumptions should state their
prerequisites and be assessed below High under this project's criteria.

## Vault-owner attacks — Medium

Attacks requiring vault-owner (DGVE-majority) privileges against a mature game with active
independent participants are classified as Medium, including terminal-distribution impacts.
Genesis-only self-disruption is excluded.

## Exclusions

Outcomes requiring valid sDGNRS governance approval are the governance mechanism, not audit
findings. Bypassing its authorization, voting or execution rules remains in scope. Findings about
WWXRP value, supply or draw weighting are excluded; a path where WWXRP moves ETH, stETH, sDGNRS or
tickets, or pays FLIP beyond what its draws pay by rule, remains in scope. See [the audit
boundaries](../SECURITY.md#audit-boundaries). Findings that need a VRF outage approaching the 14-day
hard-stall window, such as a word delivered in the last moments before that deadline, are excluded;
shorter outages are assessed on their own facts. Style-only reports and gas micro-optimizations are
not audit priorities; see [out_of_scope.txt](../out_of_scope.txt).
