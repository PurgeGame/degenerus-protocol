# Build, tests and gates

Run commands from the repository root. [AUDIT.md](AUDIT.md) defines the build in scope;
[source-sha256.txt](audit/source-sha256.txt) authenticates inputs, not test outcomes.

## Setup and sliced build

CI uses Node.js 20 and Python 3.12 and pins Foundry
`nightly-c07d504b4ae67754584f4e05ff0c547a43c50f7b`; the compiler is Solidity 0.8.38 with via IR,
1,000 optimizer runs and Osaka. The lockfile selects Hardhat 2.29.1, Handlebars 4.7.10 and
OpenZeppelin 5.4.0. Install `safe-pysha3` for the independent wild-color vectors.

```sh
npm ci
git submodule update --init --recursive
python3 -m pip install safe-pysha3==1.0.5
export AUDIT_SCRATCH="${TMPDIR:-/tmp}/degenerus-audit-build"
mkdir -p "$AUDIT_SCRATCH"
export FOUNDRY_CACHE_PATH="$AUDIT_SCRATCH/cache"
export FOUNDRY_OUT="$AUDIT_SCRATCH/out"
export AUDIT_LOG_DIR="$AUDIT_SCRATCH/logs"
export PROFILE=glamsterdam
node scripts/select-profile.js --no-pins
node scripts/select-profile.js --check
python3 scripts/test-foundry-groups.py --file test/unit/EthLedgerProductionReplay.t.sol \
  --log-dir "$AUDIT_SCRATCH/logs/smoke" --threads 1
```

The Foundry runner compiles slices to bound memory. Both runners reject empty selections and restore
original address pins and generated profile sources on completion, failure or handled interruption.
Use one compiler at a time in a checkout. Raw Forge/Hardhat commands do not provide the runner's
address-patching lifecycle. `--no-pins` selects the profile without changing deployment addresses.
Keep `PROFILE` exported: both runners test the build it names, and `eip170` when it is unset. On
Glamsterdam the Foundry runner skips the files in its `PROFILE_EXCLUDED` list, which replace the
separate craps engine of the EIP-170 build.

## Production build and artifact gates

Use the sliced test above for an initial smoke check.
Artifact gates require a complete production build, with a separate output/cache pair from fixture
builds. Choose an empty pair if these paths contain unrelated artifacts. Exported `FOUNDRY_OUT` and
`FOUNDRY_CACHE_PATH` take precedence over `--out` and `--cache-path`, so the production build and
the peripheral check's probe build below unset them.

```sh
env -u FOUNDRY_OUT -u FOUNDRY_CACHE_PATH forge build --skip test --threads 1 \
  --out "$AUDIT_SCRATCH/production-out" --cache-path "$AUDIT_SCRATCH/production-cache"
node scripts/check-deployment-sizes.js "$AUDIT_SCRATCH/production-out"
CHECK_ARTIFACTS="$AUDIT_SCRATCH/production-out" bash scripts/layout/storage_layout_oracle.sh
python3 scripts/layout/check_recursive_layout.py --out "$AUDIT_SCRATCH/production-out" \
  --report "$AUDIT_SCRATCH/recursive-layout.json"
XA_PROBE_OUT="$AUDIT_SCRATCH/xa-probe-out" env -u FOUNDRY_OUT -u FOUNDRY_CACHE_PATH \
  python3 scripts/layout/check_peripheral_layouts.py "$AUDIT_SCRATCH/production-out"
node scripts/check-owner-actions.js "$AUDIT_SCRATCH/production-out"
node scripts/check-owner-governance-layout.js "$AUDIT_SCRATCH/production-out"
node scripts/check-vault-player-actions.js "$AUDIT_SCRATCH/production-out"
make CHECK_ARTIFACTS="$AUDIT_SCRATCH/production-out" check-interfaces check-memory-guard
```

The size gate checks selected deployment hosts, share tokens and lenses, rejects stale/unlinked
artifacts and invokes the memory-guard gate. Storage checks compare top-level slots and recursively
compare Game delegates and Craps lifecycle delegates with their respective storage hosts. Repeat
deployment checks with the intended production addresses; fixture pins are not deployment addresses.

As written, these commands check the `eip170` build: select it first with `export PROFILE=eip170` and
`node scripts/select-profile.js --no-pins`. For the audit target, the CI step "Glamsterdam profile
layout identity" in [ci.yml](../.github/workflows/ci.yml) selects `PROFILE=glamsterdam`, builds into its
own output and runs the size and layout gates on it. CI runs the other gates and all tests on `eip170`
only.

## Deployment verification

The contracts are not upgradeable and auditors review source at a tag, so the deployment itself is
checked after the fact. `scripts/deploy.js` records the deployer, starting nonce, every address, the
git commit, the compiler settings and the transaction and block of each deployment in
`deployments/<network>-<stamp>/manifest.json`, next to the patched `ContractAddresses.sol` it
compiled. `scripts/verify-deployment.js` reads that record and the chain and checks:

1. the chain id equals the expected one;
2. every address, aliases included, is the CREATE address of the deployer at its nonce, and the
   two Vault-created share tokens are at the Vault's nonces 1 and 2;
3. the archived `ContractAddresses.sol` differs from the checked-in copy at git HEAD only in the
   constants `scripts/lib/patchContractAddresses.js` patches, and those values agree with the
   record;
4. every deployed runtime equals the local Hardhat build of that patched source, with the CBOR
   metadata trailer stripped (its length must match) and immutable ranges masked; the table of
   size and keccak256 of the stripped code and the immutable values are printed; and every
   deployment transaction comes from the deployer at its nonce and carries the reference creation
   code, metadata included, followed by canonically encoded constructor arguments, which fixes
   each constructor and so each immutable value (the Vault's creation code embeds the share
   tokens');
5. the Game and the Admin hold the patched VRF coordinator, subscription id and key hash, the Admin
   owns the subscription, the Game is its only consumer, and the coordinator accepts the lane;
6. `STETH_TOKEN` and `VRF_COORDINATOR` hold code and, on a chain listed in
   `scripts/lib/knownExternals.js`, equal the pinned addresses of `test/fork/ForkPins.sol`;
7. the state of a deployment no player has touched (level, price, supplies, deity passes,
   Icons32Data contents, share tokens), and that the first, the Game's and the last deployment
   lie on the day `DEPLOY_DAY_BOUNDARY` names or, after one 22:57 UTC crossing, the next;
8. who holds the Vault owner tokens, that `isVaultOwner` names the OwnerGovernance contract, and who
   owns the VRF subscription.

Check 4 means "equals the audited tag" only for a clean checkout of that tag. The script itself
requires `git status` to show no change besides `contracts/ContractAddresses.sol`, every file of
`docs/audit/source-sha256.txt` to match (`contracts/ContractAddresses.sol` by its HEAD blob; the
same comparison as `sha256sum -c` or `make check-audit-snapshot`), and the Hardhat build-info to
hold the working-tree sources and the archived `ContractAddresses.sol` with the settings of
`hardhat.config.js` and of the record. `VERIFY_EXPECTED_REF` additionally pins HEAD to a tag or
commit. `VERIFY_ALLOW_DIRTY=1` skips the git and manifest checks and is for local rehearsal only;
check 3 still compares with the git HEAD copy and is skipped when there is none.

```sh
git checkout audit-2026-12-17
npm ci
RECORD=<the record directory scripts/deploy.js wrote>
cp "$RECORD/ContractAddresses.sol" contracts/ContractAddresses.sol
PROFILE=eip170 npx hardhat compile --force
VERIFY_RECORD="$RECORD" VERIFY_CHAIN_ID=1 VERIFY_DEPLOYER=0x... \
  VERIFY_VAULT_OWNER=0x... VERIFY_EXPECTED_REF=audit-2026-12-17 \
  PROFILE=eip170 npx hardhat run scripts/verify-deployment.js --network mainnet
git checkout contracts/ContractAddresses.sol
```

The example is for that tag, which is generated for `eip170`. A Glamsterdam deployment needs
`PROFILE=glamsterdam` and a commit whose generated files are already the Glamsterdam ones: the deploy
script and check 0 refuse a tree that `select-profile.js` has changed.

The script stops at the first failed check and exits non-zero. `VERIFY_ALL=1` runs every check and
prints a PASS, FAIL or SKIP line for each; the exit status is the same either way. A skipped check
passes only on chain id 31337; on any other chain a skip makes the result INCOMPLETE and the exit
status non-zero. `VERIFY_ALLOW_MOCKS=1` accepts mock dependencies and is refused for any chain id
but 31337. `VERIFY_ALLOW_UNPINNED=1` accepts external addresses on a chain without a pinned set and
does not relax a chain that has one. Run the script directly after deployment: the state checks of
5 and 7 describe a protocol before its first request and before any share transfer.

The verifier does not cover contracts deployed outside the record (the lenses and the boon viewer),
the ENS registrar address, the transactions the deployer sends after the last deployment beyond
the state checks above, the behaviour of Chainlink and Lido, or the correctness of the compiler and
of Hardhat's artifacts.

`scripts/deploy.js` makes all of its checks before its first transaction. On any chain id but
31337 it refuses a tree that is not a clean commit (`ALLOW_DIRTY_DEPLOY=1` overrides and is
recorded), and it refuses to start within `DEPLOY_DAY_MARGIN_SECONDS` (default 1800) of the 22:57
UTC boundary, checked before patching and again after compiling. It requires `STETH_TOKEN` and
`VRF_COORDINATOR` to hold code and to match the pinned set on known chains, and every build-info to
hold the patched `ContractAddresses.sol` it archives. When the `initProtocolDeity` gas estimate
keeps failing, the genesis call is sent with a warning and 32,000,000 gas where the network prices
state creation by EIP-8037 and so accepts a transaction above the 16,777,216 cap, and with the cap
where it does not. The call uses about 26.8M gas under the first rules and about 5.8M under the second.

The first run on such a chain prints every setting, the expected gas and the ETH needed on one
screen, sends nothing and ends with a code made from the settings, the starting nonce and the day.
The same command with `CONFIRM_SETTINGS=<code>` launches. The deployer must hold the VRF deposit plus
twice the expected gas at the current fee. Unknown fields in the affiliate and referral lists and an
`ICONS32_FINALIZE` other than unset, `0` or `1` are refused; a missing affiliate list or ENS
registrar and a VRF deposit above twice the default are warnings on the screen.

Before the first transaction the script writes `progress-<chain id>-<deployer>.json` next to the
records and updates it after every confirmed step. While that file exists a plain start is refused. `RESUME=1`
with the same command and settings waits for a transaction still unmined, takes the next step from
the deployer's nonce, checks that every contract already created carries this build's creation code
and arguments, and finishes the remaining steps. It stops when a nonce of the launch was used by
anything else, since no later address can then match. Moving the file away discards the launch. It
stays after a finished launch, so the same deployer does not launch twice by accident.

The margin protects the span from the Game's creation to sDGNRS's. Once the Game exists, a daily
request is due from the next boundary on (`_dailyRequestDue` in
`contracts/storage/DegenerusGameStorage.sol`), and the Vault and sDGNRS constructors subscribe to
AFKing, which reverts `RngLocked` while one is due (`subscribe` in
`contracts/modules/GameAfkingModule.sol`). A crossing after the Game is created and before sDGNRS
is created therefore ends the deployment at the Vault or sDGNRS, and the contracts already created
are lost. `test/deploy/DeployDayCrossing.test.js` places a crossing before each CREATE: every
other placement completes and then plays exactly like a deployment that did not cross through
eight daily cycles, Degenesis purchases on the first and last sale days and the main launch day,
with equal state and events. When the Game itself is created after the boundary, every daily
request, and with it the Degenesis sale and the main launch, comes one calendar day later.
`scripts/deploy.js` reports a crossing in a completed deployment, and the verifier accepts and
names one crossing.

The tests are `test/deploy/VerifyDeployment.test.js`, `test/deploy/BytecodeCompare.test.js`,
`test/deploy/DeployGuards.test.js`, `test/deploy/DeployDayCrossing.test.js` and
`test/deploy/DeployEndToEnd.test.js`. The last runs `scripts/deploy.js` itself on the in-process
network, with the coordinator's lane table answered by the test (the mock coordinator has none),
and then the verifier on the record and archive the script wrote. It takes about two and a half
minutes, nearly all of it the script's forced compile, and runs on its own with
`npx hardhat test test/deploy/DeployEndToEnd.test.js`. The test files that deploy put back the
`contracts/ContractAddresses.sol` they started with when their tests end or the process exits.

## Source and tooling gates

```sh
python3 scripts/check-docs.py
make check-audit-snapshot
make check-delegatecall check-raw-selectors check-rng-window check-pool-writes \
  check-array-delete check-advance-calls check-rng-taint check-rng-shape \
  check-unchecked check-write-owners check-gasleft check-recipient-calls check-compiler-bugs
make check-rng-entries check-rng-inputs CHECK_ARTIFACTS="$AUDIT_SCRATCH/slither-out"
make check-rng-witness-tests
make test-assurance-tools
python3 scripts/check-eth-loan-bootstrap.py --json-output "$AUDIT_SCRATCH/loan-bootstrap.json"
```

`check-compiler-bugs` pins the compiler release and the bugs Solidity has published for it
(SOL-2026-8, listed for both pipelines, SOL-2026-9 and SOL-2026-10) and re-checks each: that no
struct type reaches itself through a dynamic array, directly or through other structs; that both
build configurations compile via IR and no source selects ABI coder v1; and that the contract
sources are the ones whose optimizer-removed writes were reviewed
([compiler bugs](audit/COMPILER-BUGS.md)), so a contract change fails the gate until
`scripts/store-eliminator-diff.py` is rerun and its report reviewed.
`python3 scripts/check-compiler-bugs.py --online` also compares the pinned list with Solidity's
current one. Compiler-AST gates need the pinned compiler
installed. Manifests detect unclassified or changed sites; passing a classification gate does not
prove its annotations correct. Documentation references can be regenerated and checked with
`scripts/generate-audit-references.py` as described in [Module map](MODULE-MAP.md) and [Storage
packing](STORAGE-PACKING.md).

## Test selection

```sh
python3 scripts/test-foundry-groups.py --list
python3 scripts/test-hardhat-groups.py --list
python3 scripts/test-foundry-groups.py --max-files 5 --threads 1 \
  --log-dir "$AUDIT_SCRATCH/logs/foundry"
python3 scripts/test-hardhat-groups.py --log-dir "$AUDIT_SCRATCH/logs/hardhat"
```

Foundry's default groups are `integration-gas`, `repro-symbolic`, `census`, `fuzz-1` through
`fuzz-4`, and `invariants`; CI runs `invariants` as `invariants-1` through `invariants-6` and
`integration-gas` as `integration-gas-1` and `integration-gas-2`. Forks are opt-in. The runner
selects CI's isolation mode per source, including the two cold fork suites, and splits mixed
selections into separate batches. `FOUNDRY_ISOLATE` or Forge's `--isolate` explicitly overrides that
choice; run metadata records the effective settings. `--file` selects a source and is repeatable.
Hardhat defaults to one file per process; its runner includes statistical suites and rejects
unassigned test files. Run artifact/source gates as well; `make test-foundry` and `make
test-hardhat` include the structural prerequisites.

| Review area | Focused input |
| --- | --- |
| Ledger helpers | `test/unit/EthLedgerProductionReplay.t.sol` |
| Immediate pass-backed loan bound | `test/unit/EthLoanBootstrap.t.sol` |
| Full-width quest version and 256-level stale-state regressions | `test/fuzz/QuestActivePacking.t.sol`, `test/fuzz/QuestsWalletIds.t.sol` |
| Mature loans, redemption and terminal composition | `test/repro/MatureComposition.t.sol` |
| Terminal checkpoints | `test/repro/TerminalPayoutCheckpoints.t.sol` |
| Paid mining through level 31 | `test/gas/NativePaidLifecycle.t.sol` |
| Subscriber gas/refusal recovery | `test/gas/SubscriberAdmissionRecovery.t.sol` |
| Solvency, RNG freeze and liveness | `test/fuzz/invariant/` |
| Coinflip bank, carry and ride-bonus ledger | `test/fuzz/invariant/FlipCarryAccounting.inv.t.sol`, `test/fuzz/invariant/FlipCarryDegenesis.inv.t.sol`, `test/fuzz/invariant/FlipCarryWidths.inv.t.sol` |
| Mining-call judge and first-unit admission gas | `test/fuzz/helpers/ChainCallJudge.sol`, `test/fuzz/ChainCallJudge.t.sol` |
| Unjustified endings | `test/fuzz/helpers/EndingWitness.sol`, `test/fuzz/EndingWitnessTarget.t.sol`, `test/fuzz/invariant/AdvanceLiveness.inv.t.sol`, `test/fuzz/invariant/AnyInputSafety.inv.t.sol` |
| 100-box human order inside one transaction | `test/gas/HumanOrderNativeGas.t.sol` |
| DGVE governance | `test/governance/` |

A bounded test run does not establish a universal proof. Imported helper suites may execute in
multiple batches, so execution totals are not distinct-property counts. Arithmetic models, source
guards and printed gas measurements need corresponding production-path assertions. Ordinary Forge
execution does not prove Halmos `check_*` properties.

Quest packing tests inspect the 24-bit version in bits 136–159 of `activeQuestsPacked` and
bits 0–23 of the player word. Player progress occupies bits 24–151; completion and growth flags
occupy bits 152 and 153. Actual level rolls check that 256 transitions neither revive old completion
nor prevent a fresh growth reward. See [Storage packing](STORAGE-PACKING.md).

The four Degenerette math suites use `test/helpers/degeneretteMathFixture.js` to install the compiled
pure-math wrapper runtime at a synthetic address. The wrapper inherits a complete production module.
These tests exercise its pure functions without constructor state; they do not test wrapper
deployability. Production size gates still apply. Both the source manifest and Hardhat runner
authenticate test vectors, tables and module helpers; the runner rejects their creation, removal or
modification during a run.

### Gas bounds and storage start values

What an `SSTORE` costs depends on the value the slot holds when the transaction starts, so a gas
figure measured from one fixture state can miss a costlier state. The gas suites therefore hold each
unit to its bound in `contracts/libraries/MineFlipGasBounds.sol` on figures that do not depend on
those values. `test/helpers/GlamsterdamReprice.sol` builds them from Foundry's record of the call's
storage and account accesses:

- the measured Osaka figure and its repricing under the Glamsterdam schedule (EIP-8037 and
  EIP-8038: execution gas plus the peak state gas held during the call);
- `osakaPessimal`: every written slot is charged the most its recorded writes cost over every
  start value (empty, or any nonzero value), and a value sent to an existing account without code
  is charged as a new account;
- `glamsterdamPessimal`: the same at Glamsterdam prices, where a slot set from empty also holds
  97,920 state gas and a new account 183,600. A slot the run found empty and left set already holds
  its state gas in the measured figure; when the call also releases state gas, the part of that
  holding the release could cover is added back (`releasedCredit`), so a peak reached before the
  slot is set stays in the figure.

The suites built on the shared probes (`test/helpers/BoundedGasProbe.sol`, `MinerloopGasProbe.sol`,
`GlamsterdamFrameProbe.sol`) assert through `test/helpers/GasDeclarations.sol::_assertPessimal`;
the suites that reprice their own recordings assert through `test/helpers/PessimalRaise.sol`
(`check`). Both fail with "pessimal Osaka figure exceeds the bound", "steady pessimal Glamsterdam
figure exceeds the bound" or "first-write pessimal Glamsterdam figure exceeds the bound".
`test/gas/DecimatorPricing.t.sol` holds each kind of unit (run, ranking, payment, finalization) to
its bound with the largest figures over every call of its fixtures, under the same messages. It
skips repricing a call only when the call's records bound every pessimal figure at or below the
kind's current maximum (`test/helpers/GlamsterdamMeterReplay.sol`). Its class B declarations are
the round record, the heap positions below the round's winner count
(`PessimalRaise.declareRange`), a ranking's claimable pool word and a payment's recipient wallet.

A slot the protocol never leaves empty is not charged from empty. Each such claim is a declaration,
in `test/helpers/GasDeclarations.sol` or beside the unit's test, with the code path that supports
it:

- Class A: nonzero once deployment and wiring are complete, and no code path stores a zero word.
  `test/gas/GasDeclarationsGenesis.t.sol` checks the deployment half for every class A slot.
- Class B: possibly empty in general, but the unit cannot reach its write while the slot is empty.
  Declared only by the unit families whose guard holds.
- Class F: empty only until its first write of the game. Two figures are asserted: the steady
  figure treats the slot as never empty and the first-write figure charges it from empty. Both are
  held to the unit's bound, with one exception: purchase-day jackpot setup that resolves a golden
  grand in the same call as the game's first write of the daily ticket budget word and of a foil
  draw word holds its first-write figure to `JACKPOT_SETUP_GAS + JACKPOT_TAIL_GAS`
  (`test/gas/JackpotEthNativeUnits.t.sol::test_GlamsterdamPurchaseSetupGrandResolve`).
- A registered wallet (`PessimalRaise.declareWallet`): its balance word keeps the 1-wei sentinel
  written at registration and its wallets element keeps its address.

A declared slot that the recorded run finds empty is charged as found: the strict form
(`_neverEmpty`) fails the test ("reprice: a never-empty slot was empty") and a class declaration is
skipped and counted in the log. Declared slot numbers are the constants of
`test/helpers/GameSlots.sol` and `test/helpers/PeripheralSlots.sol`, pinned to the compiler's layout
by `test/fuzz/StorageSlotPins.t.sol` and `scripts/layout/check_peripheral_layouts.py`.

A VRF funding call forwards all gas above the tail its caller keeps back, so what the coordinator
spends comes out of gas the unit does not need. The tail assertions of the daily refill
(`test/gas/GnrusFlipTicketsGas.t.sol`) and of the level-entry top-up
(`test/gas/PoolConsolidationGas.t.sol`) use the funded figures, in which the coordinator's own
slots written inside that call are charged as found. Every other slot, and any slot the coordinator
writes in a later call, keeps its pessimal charge.

`test/gas/PurchaseSealTailGas.t.sol` measures the day seal in three segments at production code,
from the finished leg's return to the stETH balance read, the read, and the work after it, for the
purchase seal on an x5 and an x0 level, the jackpot-day unlock and end of phase, and the Degenesis
day close as a unit. It asserts the admission form the code enforces (what must remain above the
meter floor when the read is admitted, and `DAILY_UNLOCK_AFTER_READ` for the work after it) and the
spend against `DAILY_PHASE_TAIL` and `DEGENESIS_DAY_CLOSE`, with the read at its admitted minimum,
a seat draw crediting a spilled stake and the pending pools folded into an empty pool word.
`test/gas/TicketCallOverheadGas.t.sol` bounds `TICKET_CALL_OVERHEAD` from above through the base
module's delegatecall path; both deployed profiles run the foil work as an internal call.

`test/gas/GlamsterdamRepriceModel.t.sol` pins each repricing rule on calls with known accesses,
where possible against the measured gas of a run from the costlier start.

Limits:

- The pessimal figures bound the recorded execution path over storage contents. A different path
  (another branch, a longer loop) is a different unit and needs its own fixture.
- Suites without a protocol bound keep their own assertions: `test/gas/BoundedMappingGas.t.sol` and
  `test/gas/TraitLayoutComparison.t.sol` (comparisons), `test/gas/StorageReuseCreditGas.t.sol`
  (slot and write counts), `test/gas/LootboxEvLifecycleGas.t.sol` (a recorded baseline) and
  `test/fork/ForkGlamsterdamBudgets.t.sol` (dependency budgets on a fork).
- No Glamsterdam EVM exists to measure against, so the Glamsterdam figures follow the schedule the
  library states, and checks that need the call to run inside its real gas reserve are Osaka only.
- Dependency storage is the mock's, except in the fork suites; the stETH balance read enters the
  seal measurement at its admitted minimum, not at Lido's measured cost.

## Mainnet forks and deep invariants

Set `MAINNET_RPC_URL` to an archive endpoint with state at the block in `test/fork/ForkPins.sol`.
Keep credentials out of shared logs.

```sh
python3 scripts/test-foundry-groups.py --group fork --threads 1 \
  --log-dir "$AUDIT_SCRATCH/logs/fork"
FOUNDRY_PROFILE=deep python3 scripts/test-foundry-groups.py --group invariants \
  --max-files 5 --threads 1 --log-dir "$AUDIT_SCRATCH/logs/deep"
```

The fork runner applies real dependency addresses and selects isolation by suite.
`test/fork/ForkStethRedemptions.t.sol` covers full and partial Vault exits, native sDGNRS exits,
both wrapped exit entry points, open/closed redemption claims and GNRUS exits against Lido share
rounding. It bounds rounding loss using real Lido shares with seeded protocol boundary state.
GNRUS coverage does not establish that GNRUS shares the Vault/sDGNRS failure mode. These fixtures
do not prove a complete lifecycle or resilience to arbitrary external asset failure. The fork's
stand-in VRF delivery calls back with exactly the request's own callback gas limit, recovered from
the real coordinator's commitment for that request.

Defaults are 1,000 fuzz cases and 256 invariant runs at depth 128. `deep` defaults to 1,000
invariant runs at depth 256; explicit per-test overrides apply. CI partitions expensive suites with
`scripts/deep-invariant-matrix.py`, including twenty independently seeded AdvanceLiveness partitions
of 50 runs each.
Coverage guards and actual run/call counts matter as well as pass counts.
Push, pull-request and manual runs use the pinned seed `0xdeadbeef` in the standard groups; the
weekly scheduled run fuzzes from a fresh seed, and the deep matrix derives its seeds from the run.
A seed does not replay an invariant campaign exactly: two AnyInputSafety runs from one seed and
tree called each handler the same number of times with different arguments (23 of 118 handlers
succeeded a different number of times). A failing campaign's output is its record.
A coverage guard that depends on the random calls is judged over the campaign, never on one run: a
per-run progress floor goes through `test/fuzz/helpers/RunFloors.sol` (met in at least half of the
runs once 16 have completed), and rarer events accumulate across runs behind a minimum run count. A
suite's campaigns run in parallel and share one tally, so that count is sized to how often a working
campaign reaches the event: FlipCarry's rarest required path appears in about one run in thirteen,
and its gate waits for 256 runs. An idle random run therefore cannot fail a suite whose properties
all held.

Except in AnyInputSafety (with its Degenesis variant), AdvanceLiveness and DegenesisLiveness,
stateful handlers route every `mineRun` they would otherwise swallow through `ChainCallJudge`, and
those suites assert `judgeCheck` and run `ChainStallProbe`. AnyInputSafety does not judge mining
reverts; it judges terminal latches (below). AdvanceLiveness applies its own liveness and quiescence
checks, and DegenesisLiveness judges each mining call inline against the selected action and its
`MineFlipAdmission.minGas`. Where a site does not cap gas itself, `ChainCallJudge` reads
`minerAction()` as the same caller and calls with gas drawn from that action's
`MineFlipAdmission.minGas` up to 2^24 − 21,000 (a quarter at the minimum, a quarter within 300,000
above it, the rest up to the cap). Idle must answer `NoWork` and Wait `RngNotReady`; any other
selected action must make progress, so a gas refusal at or above the minimum is a violation. Every
successful judged or capped call (at most a transaction's gas) is recorded with Foundry's state-diff
recording and must commit work: some storage slot must end the call with a value different from the
one it started with, outside the caller's FLIP reward credit. The one success that may commit
nothing is a refused request or terminal attempt (the selected action is a request or Terminal, and
an inner call reverted). An action whose declared minimum exceeds the cap, the 100-box human order,
is drawn at the cap; `HumanOrderNativeGas` separately completes a maximum order cold inside one
transaction. Half the judged calls draw a calibration (0.25x, below 1x, above 1x or 4x): below 1x a
gas refusal is accepted, since a continuation admitted on a scaled estimate may overrun and roll
back its worker, and at 1x and above the rule is unchanged. `judgeCheck` also fails when a
dependency mock records a call that arrived below the protocol's admission. While work remains, an
ample call of 2^32 gas follows, so handlers keep their pace; that pacing call is counted and must
not revert, but is not checked for committed work. Once a run records a call, Foundry records every
storage access until the run ends, so the judge switches off the mapping-slot recording that
state-diff recording also starts and drops each call's record after it. At the end of every run
`ChainStallProbe` drives the engine to quiescence on a snapshot in transaction-sized calls,
delivering outstanding VRF words; every success must commit work, a ticket call that strictly lowers
the active read queue's owed total is ranked, and any other call spends a 1,000-call budget, so work
that changes state without finishing is flagged. The drain is one transaction, whose writes Foundry
holds until it ends, so a ranked drain stops, accepted, once it has spent 100 billion gas or the
test's gas runs short; AdvanceLiveness's deep replays drain the largest known backlog in full.
`EndingWitness` re-derives the 14-day deadman, the 14-day unpublished request and the 30-day
purchase timeout, including the next-pool target, its century floor and the pending credit of a
frozen pool, from raw storage:
AdvanceLiveness and AnyInputSafety fail when terminal state latches with no ending due, and
AdvanceLiveness also requires an idle, sealed day to have requested its wall day and stamped its
completion. AnyInputSafety's guided claim doors steer claims that random input does not reach to
acceptance and check each accepted claim's effect. The FlipCarry suites hold an independent model of
each tracked player's wallet, bank, carry, cursor and auto-rebuy settings; after every action raw
storage must equal the model and the tracked ledger must balance.

The RngTwinWorld suites (`RngTwinWorld.inv.t.sol`, `RngTwinWorldDegenesis.inv.t.sol` and
`RngTwinWorldLevels.inv.t.sol` with ending, BAF-level and Decimator-level starts) run the
AnyInputSafety campaign and twin its VRF requests. From one snapshot, a world without player actions
and a world with them each run under the delivered word and a second word, on one seeded clock and
gas schedule; actions land before the fulfilment, between the fulfilment and the first mining call,
and between the gas-bounded mining calls that consume the word. The word's effect must be the same
in both worlds. The next pool decides at a level's purchase deadline whether the level goes on, so a
window in which only the actions' purchases met the target is compared up to that reset and counted.
The identity tier (a winner, trait, bucket, entry, roll, tier or win flag lost or gained), the
integrity checks (a window rolled back, a window at the 400-call mining cap, an unfulfilled request)
and the non-vacuity floors fail. The amount tier, which compares the remaining events after
projecting the fields that follow live reads, is counted and listed; it fails only under
`RNGTWIN_STRICT=true`. Payouts that read live balances at settlement, and requests whose timing
moves with the crank's work, are part of the game, and a campaign can meet such an amount that no
projection names yet. A failure prints, for each world, the clock, the miner's action before every
mining call, the call that sent the next request and the state at the closing check. A large campaign
runs the three files with `FOUNDRY_INVARIANT_SHRINK_RUN_LIMIT=0` under `FOUNDRY_PROFILE=deep`.

AdvanceLiveness allows 500 mining calls per cycle; a cycle restarts when the logical day advances.
Past that budget, with an active ticket queue of 1–4,096 holders, it requires a ranking function
instead of a count: for 100 calls the queue's owed total must fall on every ticket call and rise on
none (at most four other calls), and only then is each holder cut to 1,024 entries inside the check's
snapshot, verified through `entriesOwedView`, and a new cycle granted so the rest of the judgment
runs. Two typed replays of persisted deep
failures pin this: a Degenerette-jackpot backlog that is compressed, and a far-future backlog that
drains inside the window. The cut leaves the campaign a smaller tail than the one it ranked, so the
deep profile also replays the jackpot backlog without it: about 25,900 calls drain the real queue
with every ticket call ranked, and a self-check that stalls only after 23,000 honest calls (about
90% of the drain) must be flagged; the cut drain never reaches that stall. Non-vacuity floors that
a single run can legitimately miss (for example a run that reaches the dead-VRF ending before any
Degenesis cohort is priced) accumulate across runs.

The Degenesis completion driver drains at the same timestamp when a 300-call chunk fills with work
still ready. Its healthy completion path is bounded by 40 chunks / 12,000 calls, with independent
deadline and terminal-retirement assertions. `test/helpers/DegenesisCompletionReplay.sol` supplies a
preserved 121-call trace to `test/fuzz/invariant/DegenesisLiveness.inv.t.sol`; the regression checks
that draining ready work does not manufacture a deadline by advancing the clock. Ordinary unit-test
call boundaries do not reproduce every invariant-executor warmth property. Fixed-time draining models
cooperating callers, not transaction throughput.

Results apply to their captured inputs and configured limits. The complete 120-partition deep
invariant matrix and hosted CI must be assessed on the final handoff inputs; a focused pass or a
collection of per-file passes on different revisions is not a full-matrix result. Local toolchain
versions that differ from CI also require separate validation. Parser/IR integrity checks do not
establish that detector findings have been rerun or triaged.

## Symbolic and arithmetic checks

```sh
python3 -m pip install halmos==0.3.3
HALMOS_ALLOW_DOWNLOAD=1 python3 scripts/install-halmos-solvers.py
python3 scripts/test-halmos-xsolver.py
python3 scripts/prove-eth-ledgers.py --output "$AUDIT_SCRATCH/eth-ledger-proof"
python3 scripts/test-split-arithmetic.py
python3 scripts/check-split-arithmetic.py --json-output "$AUDIT_SCRATCH/split-arithmetic.json"
```

Halmos runs in this repository use `scripts/halmos-xsolver.sh`: the root `halmos.toml` selects it
(`solver-command`, a path relative to the repository root, so run Halmos from the root), and
`prove-eth-ledgers.py` passes it explicitly. Halmos's default solver, the yices that pip installs with
it (2.6.4 and 2.6.5), is not used: those builds mis-solve some 64-bit bit-vector arithmetic (yices2
issues 656 and 760, fixed in Yices 2.8.0), answering unsat on some satisfiable queries and sat on some
unsatisfiable ones, so a pass can be false and a counterexample spurious. The wrapper asks solvers one
after another, in the order Yices 2.8.0, bitwuzla, cvc5, cvc5 with Halmos's integer encoding of
bit-vectors (`cvc5-int`), and stops at two equal answers. cvc5 and `cvc5-int` count as one voter, so a
verdict never rests on a single code base. Opposite answers (CONTRADICTION) or fewer than two answers
(NO-QUORUM) make the query unknown, which Halmos reports as a timeout, never a pass; both are logged to
`XSOLVER_LOG` with the query kept (CONTRADICTION: query copied), and CI fails on a CONTRADICTION line.
Voters run one at a time so a Halmos solver thread holds one solver's memory, `XSOLVER_MEM_MB` caps each
solver's address space, and `XSOLVER_BUDGET` (290 s in CI, under the 300 s assertion timeout; 55 s in
`prove-eth-ledgers.py`) is shared among the voters still to run in proportion 2:2:1:1, so the two
voters whose answers are needed get most of it and a later voter gets what is left. Yices goes first
because it is the fastest on typical queries, and bitwuzla, whose slowest queries (the deity-tier
monotonicity check) take over a minute, then has the larger share. cvc5 is third because it decides
those slow queries when bitwuzla does not finish; `cvc5-int` is last because it is the only other
solver that decides the ETH-ledger yield property. A Yices binary that fails a built-in 64-bit
regression query, or any missing solver, stops the run with an error instead of an answer. The
installer fetches Halmos's pinned, checksum-verified bitwuzla and cvc5 builds and the official Yices
2.8.0 release (pinned to its sha256) into `~/.halmos/solvers`. `scripts/test-halmos-xsolver.py` runs
the wrapper on the queries in [test/solver-queries](../test/solver-queries/README.md), including one
that the pip yices answers wrongly in each direction, and fails if a solver is missing.

Nine functions are annotated `@custom:halmos --solver cvc5-int` and run on `cvc5-int` alone, not
through the voting wrapper (a function annotation outranks `halmos.toml`): `check_bps_split_bounded`,
`check_bps_two_split`, `check_cost_bounded`, `check_cost_no_overflow`, `check_autorebuy_ethspent_bounded`
and `check_takeprofit_multiple` in `test/halmos/Arithmetic.t.sol`; `check_bps_split_exact` and
`check_affiliate_reward_bounded` in `test/halmos/NewProperties.t.sol`; and `check_stakeFor_isChipTotal`
in `test/halmos/CrapsArithmetic.t.sol`. Without the annotation each has queries (256-bit multiplication
and division) on which no second solver answers within the 290 s voter budget, so the wrapper reports
NO-QUORUM and the function ends in a timeout instead of a pass. Their results rest on one solver. The other
annotated functions, `check_boonBonus_capAndTiers` and `check_ticket_cost_nonzero`, pass through the wrapper
with two agreeing solvers and carry no annotation.

The helper-proof output directory must not already exist. The script retains a separate project with
copied production sources, concrete harnesses, symbolic results and the solver disagreement log.
[ETH exit assurance](audit/ETH-EXIT-ASSURANCE.md) states the exact proof domain and limits. Split
arithmetic is a source-pinned mathematical model, not bytecode equivalence of every caller. A
timeout or unresolved query proves nothing. Halmos's unconstrained GAS model does not establish
liveness of the gas-metered state machine. The complete symbolic campaign and its flags are in
[CI](../.github/workflows/ci.yml).

## Static analysis

```sh
python3 -m pip install slither-analyzer==0.11.5
env -u FOUNDRY_OUT -u FOUNDRY_CACHE_PATH forge build --skip test --build-info --force --threads 1 \
  --out "$AUDIT_SCRATCH/slither-out" --cache-path "$AUDIT_SCRATCH/slither-cache"
python3 scripts/check-slither.py "$AUDIT_SCRATCH/slither-out"
slither . --compile-force-framework foundry --ignore-compile \
  --foundry-out-directory "$AUDIT_SCRATCH/slither-out" --fail-none \
  --exclude-informational --exclude-optimization --json "$AUDIT_SCRATCH/slither.json"
```

The integrity check rejects stale compiler inputs, missing scoped ASTs and partial IR construction.
Detector output requires review; a clean parser exit is not a clean security report. CI also runs
Aderyn as a non-blocking report.

### Randomness completeness gates

```sh
make check-rng-entries check-rng-inputs CHECK_ARTIFACTS="$AUDIT_SCRATCH/slither-out"
make check-rng-witness-tests
python3 scripts/check-rng-inputs.py --mutants "$AUDIT_SCRATCH/rng-mutants"
```

Both gates read the same Slither build. `scripts/lib/rng_flow.py` loads it once (about six minutes
and 10 GB) and caches its facts in the build directory by source digest. It finds the coordinator
callback from its sender check and follows the word through internal, library, cross-contract and
delegate calls, inline assembly (raw slots resolved through the layout goldens, transient slots by
constant), memory that assembly fills, and branch conditions, including the storage a callee writes
under a word branch. Taint has three levels: the word, a stored selection and a quantity (a product
or quotient of live values). Each level crosses storage; nothing is cut except a comparison of a
value computed from one recorded word, a seed or a hash alone against 0, 1 or 2, which only tests
that a word exists. A decision is a branch, an index, a raw slot, a call target, an argument to an
outside contract or a store that the word reaches, or a branch without a word that controls a
word-derived definition, store, return or call. Its identity inputs are the leaves of its backward
slice over the same edges: storage (with the buffer side of each read, the bits each read can
deliver, and a mark when the value is mixed into a word-derived value on the decision's data path,
so a new mixing of a listed input is drift), block and caller values, gas, and the calldata of
player entries (an entry's calldata only for decisions in its own call closure). The slice takes
every condition of a value that carries no word, and every condition of a value the word reaches
only through conditions (a branch-chosen constant, or a parameter of a call made under a word
branch); a condition that carries the word is a decision of its own, except inside a callee, whose
returned values carry every condition that chose them (a tuple destructured by the caller, and a
memory struct or array the callee fills through a reference, included). Each decision carries its
windows: the guard facts that hold on every path to it (the daily lock set or clear, the game-over
latch, the read-consumer stage, the request transaction).

`check-rng-entries` requires every externally callable state-changing function of the deployed
profile, including the share tokens the Vault constructor deploys, in
`scripts/rng-entry-manifest.tsv`, with the caller class derived from the sender checks that
dominate its effects. A player entry that writes an identity input names the twin-world handler
doors that send it, or a test that calls it.

`check-rng-inputs` requires every decision in `scripts/rng-input-manifest.tsv` with its current
inputs and level, the entropy sources, other entropy-like values, word-holding and stored-selection
storage as listed, every function that reaches the coordinator request, and every (decision, input,
player writer) row settled. The gate proves seven classes from the facts: the crank (the writer is
`mineRun`, `minerAction` or `gameAdvance`), a write reachable only through the crank, a lock (every
window of the decision has the daily lock set, and a guard that exits whenever the lock is set
dominates every write; the guard's condition is evaluated three-valued with the lock assumed,
through view helpers and packed fields, so a conjunction, an inverted exit or an unrelated
condition proves nothing), the game-over latch (set-only; the decision runs only before it, the
write only after), and a buffer (a B line names the side helpers; every read in the slice carries
the read side, every write the write side, and the seals dominate the coordinator request in each
fresh request function), a decision only view or pure entries reach, and separated bit fields
(every write of the input by the writer changes only bits that no read of it in the slice delivers;
a read mask follows shifts, masks and casts to the first other use, a write mask comes from a
three-valued bit domain over the old value, an append or a raw base slot counts as changing an
array's length, and an unknown mask proves nothing). Reviewed lines settle the other rows: an
amount (never for an input that chooses an index key, raw slot, call target or store key: its data
slice and the conditions that pick between definitions; a guard on whether the access runs is the
guard's own decision), a key separation or a seal at the request (each naming a test witness), a
registry write (an append, a write to an element whose lane a dominating exit requires to be zero,
or bits the decision does not read; the gate checks the writes, review that decisions read only
registered elements), the caller's own identity (never in a hash or modulo, never stored outside a
key), a block-time gate (no block value in a hash or modulo outside the ruled affiliate roll, never
a key, slot or target), or an analysis artifact (a typed witness naming the helper and parameter,
pointer, call or memory struct the over-approximation rests on, checked against the source per row:
a literal argument at every call site, a parameter union of an internal helper with two or more
callers, a storage pointer parameter, an unknown receiver among the function's parameters, a memory
struct, or the entry's own calldata parameter), or an owner ruling, several with checks (the
coordinator swap: Admin governance state, the swap's re-issue state and retry bit, VRF
configuration behind the stall guard, and sDGNRS stake in the governance functions; chunk splits
only on gas rows, every gas read pinned by `check-gasleft`; a ruling without a check must name its
input and pin its writers, never as a D-line class). A word or stored-selection decision with an
empty slice that does not read the fresh word fails unless a NO-INPUT D line reviews it. A wildcard
decision or input matches only inputs the D line marks reviewed, and a wildcard writer only the
writers the line pins, so a new decision, input or writer is unsettled until reviewed. A line whose
reason starts with `auto:` settles nothing. An UNSURE row, a FINDING, an unsettled row, a stale
line, a failed proof or witness, or any list drift fails the gate; `--unsure-out` writes the UNSURE
set by (input, writer) pair. The manifest may use a compact form (a reason table, short `d:`
references to decisions, and lists of decisions or writers on one line); `--compact` and `--expand`
convert, and both forms classify every row alike. Source checks read contracts/ with comments and
string literals blanked, resolve a function by its contract, inheritance chain and signature (an
overloaded name without a signature fails), count only call sites that can reach that function, and
resolve modifiers from the function's header through its inheritance chain. The slice tracks memory struct
fields one by one: a parameter used only through member reads and plain internal forwarding, at
call sites that pass a local, takes each field from the caller's field and the caller's starting
value, and a field the callee writes flows back to that field; any other struct stays whole. A
memory reference copied out of a struct field or an array element, or passed into a call, aliases
it, so writes through the copy reach every read of the field.

CI runs the identity-input gate against a recorded baseline: `make check-rng-baseline` (CI: the
Slither job) runs the gate with `--json-out` and `scripts/check-rng-baseline.py`, which fails only on
a failure, decision, UNSURE set or unsettled D-line change that `docs/audit/rng-gate-baseline.json.gz`
does not hold. The baseline holds hashes, not texts; `--write` records it. What the recorded rows are
and how to re-baseline is in `docs/audit/RNG-GATE-STATUS.md`.

`make check-rng-witness-tests` compiles only the witness sources the manifest names and requires
each named test to pass. Each gate has `--self-test`. `--mutants` builds the contracts with one
seeded bug at a time in a scratch tree (never the working tree), runs the unmodified tree as the
baseline, and requires every mutant to fail both as the manifests stand and after `--write`
regenerates them (D, S, E and L lines; review lines and the O list are kept), with a failure the
baseline lacks that names the seeded input, decision or entry. It takes about eight minutes per
mutant.

The analysis over-approximates. Locals are flow-insensitive, parameters take the union of their
callers, storage is variable-level (the buffer side and bit mask of a read are the exceptions), a
raw slot access covers every variable in its slot, and a call whose receiver is not a fixed address
binds to the deployed contracts of its declared type, else to every deployed function with its
selector plus outside state; a forwarded payload binds only the selectors a dominating revert
guard admits. An unresolved raw slot, transient slot or call target fails both gates. A lock
proof assumes a decision in the locked window consumes the word of the request that set the lock.
A buffer proof assumes each read cohort drains before the next seal; the request functions
require the previous cohort's completion, which the gate does not prove.
