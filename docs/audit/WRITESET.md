# Per-entry storage write sets (and read sets)

`scripts/rng-writeset.py` computes, for every externally callable function of every deployed contract
in both deployment profiles, a sound over-approximation of the storage the call can write (and read)
in its own transaction. The table answers one question: which entries can write a given storage
location.

It is used to show that player-callable entries cannot write the keys a pending randomness draw reads.
The draws are the decisions a VRF word reaches, and the storage they read is what
[`RNG-GATE-STATUS.md`](RNG-GATE-STATUS.md) calls their identity inputs. For such a variable the table
lists every entry that can write it. An entry that does not list it needs no further argument for it;
every other writer needs a guard (a lock flag, the read/write buffer side, a later key, a separate bit
lane) shown to keep its write away from the keys the draw reads. The table does not model those guards;
it says where they are needed.

It is independent of `scripts/lib/rng_flow.py`: it reads solc's own AST and storage layout, not
SlithIR, and shares no code with the gate.

The table describes the contracts with the last-day luckbox orders (`saveLevelWithSteth` in
`contracts/DegenerusGame.sol`), and will be rebuilt if they change again. It is
evidence for the contracts whose hashes `docs/audit/source-sha256.txt` lists at the build:
`docs/audit/writeset/SOURCE-DIGEST` records the digest of those lines, and
`test/unit/test_writeset.py` fails, asking for a regenerated table, when the manifest's contract lines
no longer hash to it (same digest as `STORE_ELIMINATOR_REVIEWED` in `scripts/check-compiler-bugs.py`).

## Files

| file | content |
|---|---|
| `docs/audit/writeset/writers.tsv` | inverted index: `profile, container, root, label, n_entries, entries`. One row per location; `*TOP*` rows name the entries with an unresolved write in that container. |
| `docs/audit/writeset/writes.tsv.gz` | one row per (profile, entry, location): class, mutability, container, root variable, label, `sol` / `raw` access, number of sites, first sites |
| `docs/audit/writeset/writeset-*.json.gz` (one per profile) | the full table: per entry its writes and reads by container and label with every site (up to 8), TOP rows, outside calls, transient accesses; `writers`, `top_writers`; `write_site_text` (the source line of each write site, for the key shape) |
| `docs/audit/writeset/profile-diff.tsv` | every write one profile has and the other lacks |
| `docs/audit/writeset/facts-diff.tsv` | both directions against rng_flow's writer facts |
| `docs/audit/writeset/known-misses.tsv`, `known-misses-check.tsv` | 38 items found missing from rng_flow's writer facts, and where the table's read sets have them. `known-misses.tsv` columns: `n`, `group`, `draw` (the decision the read belongs to), `frozen_variable`, `read_site` (cited source lines); the check adds the verdict and detail |
| `docs/audit/writeset/dyn-containment.json`, `dyn-sample.tsv` | the dynamic containment run and the tests it ran |
| `docs/audit/writeset/facts-gap-chains.json` | the call chain of each write the facts miss (the 26 traced chains) |
| `docs/audit/writeset/closure-sdgnrs-runRedemptionWork-*.json` (one per profile) | outgoing-call closure of the redemption worker |
| `docs/audit/writeset/freeze-domains.tsv` | input of the `domains` query: the storage variables that randomness-dependent decisions read, with a domain code and a key class (columns below) |
| `docs/audit/writeset/domain-writers.tsv`, `crank-only-writers.tsv` | output of the `domains` query on `freeze-domains.tsv`: per variable, the entries other than the crank and the forwarders that can write it (`crank-only-writers.tsv`: the rows whose key class is `crank-only`) |
| `docs/audit/writeset/SOURCE-DIGEST` | `contracts-sha256`: sha256 over the sorted `contracts/` lines of `docs/audit/source-sha256.txt` when the table was built, and the number of those lines |

Labels: the container's state variable, `[]` for a mapping value or array element, `.field` for a struct
member (`playerState[].streak`); a dynamic array's own slot (its length) is the bare name; an ERC-7201
namespace is `ns(<Struct>)`; `x~h` is a region the protocol hashes from the slot of `x` itself (the trait
buckets' data words). The `how` column says whether the access was a Solidity access of exactly that
object (`sol`) or a 32-byte raw slot access (`raw`), which covers every field stored in the slot.

Queries:

    python3 scripts/rng-writeset.py writers GAME.lootboxRngPacked          # both profiles
    python3 scripts/rng-writeset.py writers 'GAME.playerState[].streak' --profile eip170
    zcat docs/audit/writeset/writes.tsv.gz | awk -F'\t' '$2=="GAME.purchase(...)"'
    # the call chain
    python3 scripts/rng-writeset.py why 'CRAPS.runCrapsMaintenance_g10712(uint256)=GAME.dailyComplete'
    python3 scripts/rng-writeset.py closure sDGNRS.runRedemptionWork --callers-of GAME,COINFLIP
    python3 scripts/rng-writeset.py domains docs/audit/writeset/freeze-domains.tsv --key-class crank-only

`why` prints the shortest call chain (function by function, with the storage container each runs on)
from an entry to a write of a location; `closure` lists every protocol frame a function's calls can
enter (instance, function, call kind, site) and everything they write, and with `--callers-of` checks
each direct call into the named instances for state-changing callbacks into the caller's contract.
Each entry's `frames` field in the JSON lists the frames it can enter.

The `class` column is rng_flow's caller class (PLAYER, CONTRACT:<caller>, ROLE:<check>), copied from the
facts JSON given to `build --facts`; this tool does not model access control.

`freeze-domains.tsv` has one row per distinct (variable, domain, key class), tab separated, with a header:

| column | content |
|---|---|
| `variable` | the storage variable as `CONTAINER.name` (`GAME.rngWordByDay`). The cell is free text: it may name several variables or describe an input that is not storage (`calldata ...`, `(constant) ...`); the query takes every `CONTAINER.name` in it, for the containers GAME, COINFLIP, JACKPOTS, CRAPS, SDGNRS, QUESTS, AFFILIATE, WWXRP, ADMIN |
| `domain` | a short code grouping variables a decision reads under the same protection (`WORD`, `PHASE`, `TRAIT`, `RBUF`, `LOCK`, ...); carried to the output, not interpreted |
| `key_class` | `crank-only`: no player entry is claimed to write it; `player-written`: some player entry writes it and a guard separates the write from the read; `ruled`: an accepted design decision; `n/a`: not a storage variable |

The list and the key classes are a reviewed input (161 rows: 91 `crank-only`, 58 `player-written`, 11
`n/a`, 1 `ruled`), not derived by the tool. The `domains` query tests the `crank-only` claim: it lists
every entry that can write the variable apart from the crank, the forwarders that reach it and module
self-calls.

Regenerate. The build compiles the committed state (`HEAD`), refuses to run unless every `contracts/` file
committed there has the hash `docs/audit/source-sha256.txt` lists, and writes `SOURCE-DIGEST`. It takes about
30 s and 0.6 GB (no via-IR build); its scratch trees and compiler output go to `$RNG_WRITESET_WORK`
(default `~/.cache/rng-writeset`). The tool runs itself under `PYTHONHASHSEED=0`, so a rebuild of the same
commit reproduces every output byte for byte. The facts file is the `rng-flow-facts.json` the randomness gate writes
next to its Slither build (`forge-out-slither/`, see `.github/workflows/ci.yml`):

```sh
python3 scripts/rng-writeset.py build --facts <forge-out-slither>/rng-flow-facts.json
python3 scripts/rng-writeset.py diff-facts <forge-out-slither>/rng-flow-facts.json --out docs/audit/writeset/facts-diff.tsv
python3 scripts/rng-writeset.py misses --out docs/audit/writeset/known-misses-check.tsv
python3 scripts/rng-writeset.py domains docs/audit/writeset/freeze-domains.tsv --key-class "" --out docs/audit/writeset/domain-writers.tsv > /dev/null
python3 scripts/rng-writeset.py domains docs/audit/writeset/freeze-domains.tsv --out docs/audit/writeset/crank-only-writers.tsv > /dev/null
python3 scripts/rng-writeset.py --self-test
```

(`--key-class ""` keeps every key class; the default is `crank-only`.) `facts-gap-chains.json`, the
`closure-*` files and `dyn-containment.json` are written by the `why`, `closure` and `dyn` commands
(below and in Validation).

## Method

1. **Compile.** For each profile, a scratch copy of the committed tree (git archive) is switched with the
   repo's own generator (`scripts/select-profile.js --no-pins`) and compiled with the pinned solc 0.8.38
   for AST, ABI, method identifiers and storage layouts only. One generated contract declares a state
   variable of every struct type, so solc also lays out structs reached only through raw slots (the
   ERC-7201 namespaces). The working tree is never edited.
2. **Deployment.** Instances come from `deployments/<profile>.json`: each row's contract at its key, every
   alias of the row resolving to that instance (glamsterdam folds the Game modules into fewer contracts
   and QUESTS/AFFILIATE into COINFLIP). Contracts a constructor creates into an immutable are instances
   too (`VAULT.ethShare`, `VAULT.flipShare`, rng_flow's DGVE/DGVF). Entries are every external or public
   function and getter of each instance's linearization, plus fallback and receive; that includes calls
   made directly to a module contract, which run on the module's own (otherwise unused) storage.
3. **Abstract interpretation, per calling context.** Each function is evaluated in the context of its
   code contract (virtual and `super` calls resolved in the deployed contract's linearization), the
   storage container it runs on, the frame's own selector (for `msg.data` forwarding) and the abstract
   values of its arguments. Values are sets of atoms: constants, bounded numbers, storage slots
   (`slot(path) + [lo, hi]`), addresses (deployment keys), selectors, calldata payloads, word lists for
   keccak. Locals are flow-insensitive per function (a fixpoint over every assignment, widened after
   three rounds). Internal, library, modifier, external and low-level calls are evaluated in the callee's
   own context with the argument values; delegatecalls keep the caller's container. Storage pointers
   (locals, parameters, returns, `x.slot := v` in assembly) carry slot values, so a write through a
   pointer lands on the variable the pointer was taken from.
4. **Assembly.** Yul is evaluated with the same values: `sstore`/`sload` record raw accesses;
   `mstore`/`keccak256` over constant scratch offsets follow Solidity's rules (keccak over
   `[key, slot]` is a mapping value of that slot, over `[slot]` a dynamic array's data, of constants
   computed); `calldatacopy` of the whole calldata and `calldataload` of calldata array parameters keep
   their values; call/delegatecall/staticcall read their payload from memory.
5. **Resolution.** Each slot value is placed in the container's storage layout (by AST id, or by slot
   when code written for another layout runs on the container): Solidity accesses name exactly the
   object accessed (a whole struct names all its fields); raw accesses name every field stored in the
   32-byte slot (`cover_static`, `cover_rel`); an element of a mapping or dynamic array with a raw offset
   names the fields at that relative slot, or every field of the element when the offset is unknown.
6. **Closure.** An entry's set is the union over every context it reaches.

## Soundness argument

Claim: for every execution of an entry of a deployed protocol contract (any calldata, any prior state),
every SSTORE that the entry's own code (and the protocol code it calls) performs writes a location in
the entry's write set for that container, or the set has a TOP row for that container. Reads likewise.

Why each step over-approximates:

- **Every write form is an access.** Solidity writes are assignments, compound assignments, `++`/`--`,
  `delete`, `push`/`pop`; each records the location its left-hand side denotes. Yul writes are `sstore`.
  Any statement, expression or builtin the evaluator does not model is recorded as TOP (none occur in the
  production sources today). Transient storage (`transient` variables, tstore) is listed separately and is
  not persistent storage.
- **Every call is followed.** Internal calls resolve to the implementation that runs in the deployed
  contract (C3 linearization, `baseFunctions`); modifiers too. External calls bind their target value:
  a deployment key binds to that instance; an address the analysis cannot pin (a parameter, a stored
  address, `msg.sender`) binds to every deployed instance that would accept the selector (or has a
  fallback), plus the outside world. Low-level calls with an unknown payload reach every function of
  the target. A delegatecall to an outside address is a TOP write of the caller's container. A call to an
  outside contract is listed under `outside`: code outside the protocol is not followed, and anything it
  calls back into is another entry with its own row (see Limits).
- **Values over-approximate.** Joins are set unions; widening only moves bounds outward; a value that no
  assignment reaches is treated as "any number" at a slot or call sink (never as "no slot"); keccak
  of anything that does not match the mapping/array shapes is plain data, so a slot computed from it is
  TOP. Calling-context keys only lose precision (data bounds rounded up).
- **Slot placement follows solc's layout.** Static slots come from `storageLayout`. Keccak-derived slots
  are placed under Solidity's own assumption that regions derived from distinct keccak preimages do not
  overlap one another or the static area; a raw offset from an element base that leaves the element, or
  goes below it, either covers the whole element (arrays, mappings) or is TOP.
- **The EVM bounds what cannot write.** A STATICCALL frame (a view/pure interface call) cannot SSTORE; a
  `transfer`/`send` (2,300 gas) cannot SSTORE (EIP-2200), so a protocol receiver reached that way writes
  nothing.

Precision refinements (each keeps soundness; each has a self-test):

- **Definite assignment.** A local declared without an initialiser, or a named return, gets its zero
  default only when some read can see it unassigned (Java-style definite assignment over the structured
  AST, Solidity and assembly). A bool flag set to a true-able value only after another local was assigned
  (`loaded = true` after `cachedSlot = slot`) makes that local count as assigned inside `if (flag)` and on
  the right of `flag &&` / `!flag ||`, when the local is declared in a block enclosing the flag's.
  Without this, `uint256 cachedSlot;` guarded by `loaded` made every ticket purchase a raw writer of GAME
  slot 0 (DegenerusGameStorage.sol:1562/1608).
- **Loop counters.** `for (uint i = c; i < n; ...)` whose counter is declared in the header and only
  stepped by `++`/`+= 1` stays in `[c, n]`, and below `n` inside the body before its final step.
- **Correlated dispatch.** For a low-level call whose target and payload are locals, a path-sensitive
  pass (`Paths`) follows the address, bytes and bool locals through the function's branches, so the
  miner's `target`/`callData`/`externalWorker` triples stay together: no external worker is ever
  delegatecalled onto the Game's storage, and no module is ever called on its own storage.
- **Forwarder allowlists.** A top-level `if (...) revert` guard of the shapes `bytes4(data) != A &&
  bytes4(data) != B` or `!F(target, bytes4(data[:4]))` (F a pure predicate of `if (target == K) return
  sel == ...;` form) restricts the guarded call to the allowed (target, selector) pairs
  (`VAULT.playerAction` via `VaultPlayerActions.isAllowed`, `OWNER_GOVERNANCE.directAction`).
- **Field-sensitive memory structs**, with what a callee writes into a memory argument flowing back to
  the caller.

## Limits (what this does not establish)

- The compiler: the AST and layout are solc's; via-IR code generation is trusted to implement them.
- Re-entry: an entry that calls outside (`outside` column: ETH payouts to arbitrary recipients, stETH,
  the VRF coordinator, ENS) can, inside the same transaction, have that outside code call any entry. Those
  calls are rows of their own (with the outside contract as caller); a transaction-level write set is the
  entry's row plus the rows of everything re-entered. rng_flow instead folds some of these in (see the
  facts diff).
- Reverts and access control are not modelled: a write behind `onlyOwner`, or on a path that always
  reverts, is in the set. Direct calls to module contracts are listed although many revert at an
  `address(this) != GAME` guard; their writes land in the module's own storage (`*_MODULE`,
  `CRAPS_ENGINE` containers), which nothing reads. The `class` column (rng_flow's) says who may call.
- `OWNER_GOVERNANCE.execute` calls a stored proposal's target with stored calldata; the table does not use
  the invariant that `propose` checked them against `OwnerActions.isAllowed`, so execute reaches every
  entry.
- Constructors and deployment-time state are not entries.
- Granularity is the declared field. Bit lanes inside one uint256 (lootboxRngPacked, rngFlagsAndNudges,
  `_passCreditsById`) and key-level separation (which day, which buffer) need a separate argument per
  guard; the `write_site_text` column gives the key shape at each site.
- Reads are over-approximated more loosely than writes; 10 entries per profile keep a read-side TOP row
  (the CRAPS `extsload` view entries read any slot by design; WWXRP views whose bucket argument is
  unchecked before the slot arithmetic; the forwarders that reach them).
- Calling contexts built while a caller's fixpoint was still moving stay in the analysis memo but are not
  in any entry's call graph; every query (`closure`, `why`, the table) walks only the final call graph.

## Results (contracts digest `fef51564073c...`, as `SOURCE-DIGEST` records)

| | eip170 | glamsterdam |
|---|---|---|
| instances (deployment keys, plus the Vault's two share tokens) | 39 | 24 |
| entries (external/public functions, getters, receive/fallback) | 732 (169 direct module calls, 341 view/pure) | 662 (94, 318) |
| (entry, location) write rows | 8,704 | 7,499 |
| entries with a TOP write | **0** | **0** |
| entries with a TOP read | 10 | 10 |
| calling contexts analysed | 24,901 | 19,971 |

TOP reads: the CRAPS `extsload` / `extsload_g2807007` view entries (any slot, by design), five WWXRP views
whose `bucket` argument reaches the header slot arithmetic unchecked (`_drawHeaderSlot`, WWXRP.sol:1285;
the read at index >= 10 is unreachable through `_enterDraw`), and the forwarders that can reach them.

**Profiles.** Entries are matched by logical contract (alias keys) and selector. For every entry present in
both profiles the writes to real containers are identical. All 138 rows of `profile-diff.tsv` are writes
to a module contract's own storage, reached only by calling a module directly; 70 eip170 module entries
have no glamsterdam counterpart (glamsterdam folds those modules into the Game).

**Cross-contract raw reads resolve to variables.** CRAPS (LootboxCraps `_extsload`) reads GAME slot 0 (all
its fields: `rngLockedFlag`, `ticketWriteSlot`, `prizePoolFrozen`, `rngFlagsAndNudges`, ...), slot 3
(`rngWordCurrent`), slot 4 (`rngRequestDay`, `ticketBufferLevels`, `traitBucketStale`, ...),
`rngWordByDay[]`, `rngDayTags`, `walletIds[]`; WWXRP reads GAME slot 0 and `boonPacked[].slot1`; the
Decimator's and JackpotBattleFieldLib's reads of CRAPS land on `_passCreditsById[]` (through
`extsload_g2807007` and the array `extsload`).

**Forwarders.** `VAULT.playerAction` reaches exactly the `VaultPlayerActions.isAllowed` (target, selector)
pairs (including `GAME.mineRun`, so it writes everything the crank writes); `OWNER_GOVERNANCE.directAction`
reaches `VAULT.playerAction` and `VAULT.spendDegenesis`; `OWNER_GOVERNANCE.execute` is unconstrained (see
Limits).

## Validation

**Self-tests** (`--self-test`, also `test/unit/test_writeset.py`): 36 cases on a compiled fixture, each a
soundness requirement or a refinement's boundary: packed slots through `x.slot` and literal slots cover
every field, a Solidity write is exact; storage pointers through parameters and returns; ERC-7201
namespaces; mapping elements and member offsets by assembly keccak; dynamic array length and data;
`extsload` (single and calldata array) resolved in the target's layout; delegatecall writes the caller,
call writes only the callee's variables that the called function writes; unknown targets bind by
selector and reach outside; virtual dispatch; a readable zero default keeps slot 0, a flag-guarded one
does not, a parameter flag guards nothing; bounded and unbounded loop offsets; dispatcher
correlation; `msg.data` forwarding; slots in memory struct fields and in memory arguments the
callee fills; a raw offset inside a static struct array element; allowlist and selector guards;
recursion; foreign-layout delegatecalls landing by slot; an unresolved slot is TOP.

**The 38 items found missing from rng_flow's writer facts** (`known-misses-check.tsv`): every one of the 33
storage items is in the read sets. 17 are read at the cited line. The other 16 are read elsewhere in the
same code, because lines have moved since the list was made (`dailyIdx`, twice; `traitBucketStale`, four
times; `rngDayTags`; `dailyHeroWagers`) or because the cited line calls a helper: `_topEntry` (`bafTop`,
twice), `_recordedDailyWord` (`rngWordByDay`), `_lrRead` (`lootboxRngPacked`, twice), the CRAPS
`extsload_g2807007` body reached from the Decimator (`_passCreditsById`), and the ticket-queue and
trait-bucket helpers (`ticketQueue`, `lvlTraitEntry`). The other 5 are not storage (calldata, a constant, an
amount, a pure function of the seed, the WWXRP entrant hash).

**rng_flow writer facts** (`facts-diff.tsv`, over the 538 facts input variables, entry by entry): 2,409
(entry, variable) pairs agree. Facts only (48), four classes:
- 21: `CRAPS._boostBudget` / `_dayStaked` for donate, enterBattle, throwCraps, ...: rng_flow merges the
  storage-pointer argument of `_storeDayWord(book, ...)` across callers; those entries only pass
  `_battleDays`.
- 16: the Vault share tokens: rng_flow merges both instances into one domain.
- 9: `ADMIN.subscriptionId`, `GAME.balancesPacked`, `GAME.claimablePool` for retryRng, retryGameRng,
  shutdownVrf, pullAfkingSteth: writes of the entries re-entered from their outside coordinator / refund
  calls (GAME.receive and ADMIN's own entries), which this table keeps as those entries' rows.
- 2: `ADMIN.refundSource` is a `transient` variable, not storage.
Table only (2,018):
- 1,171: direct calls to module contracts (rng_flow has no such entries).
- 821: the forwarders (allowlisted Vault actions reaching the crank; governance execute).
- 26: cross-contract chains the facts do not follow, all traced: CRAPS.registerRngSlot_g709 /
  runCrapsMaintenance_g10712 -> GAME.setCrapsRngPending_g1406 -> `_tryCompleteRng`
  -> `_certifyRngComplete` writes `GAME.dailyComplete` and `lastDailyCompletedAt`;
  SDGNRS.claimRedemption -> GAME.resolveRedemptionLootbox -> lootbox module -> CRAPS.deliverPasses and
  the Game's box, ticket, boon and subscriber writers; CRAPS.upgradeDayWindows -> COIN.burnCoinForCraps
  -> QUESTS.recordCrapsAction -> GAME.recordAfkingSecondary_g3316 (`_subscribers`, `boonPacked`, quests).

**Dynamic containment** (`dyn-containment.json`, `dyn-sample.tsv`), run on the table of `41594f13c` or an earlier
one and not repeated since: 35 suites spanning fuzz (coinflip, craps,
degenerette, boxes, affiliate, loans, AFKing, Decimator, dead-VRF ending, Vault actions, WWXRP, quests, passes,
parimutuel, record bounty, GNRUS, tickets, foil, mid-day credit, sDGNRS redemption, jackpot battle, VRF),
invariant (RngWindowFreeze, Composition, VRFPathInvariants), governance, craps, economics and differential, run
with `forge test --json -vvvvv` (fuzz runs 4, invariant runs 1 x depth 16), one test per forge process under a
12 GB cap; 662 runs, 49 of them killed at the cap (most of TicketLifecycle and MiddaySwapJackpotCohort, all
three SdgnrsClaimRedemptionScope tests), 636 test results traced. Every SSTORE in a frame running protocol
code is attributed to the entry whose outside call caused it and decoded against the container's layout
(static slots directly; mapping and array slots by recomputing keccak bases from 483,174 candidate keys
harvested from the traces).

| | |
|---|---|
| SSTOREs in protocol frames | 367,287 |
| decoded to a field | 366,699 |
| inside the entry's static write set, byte by byte | **366,699 (100%)** |
| outside it | **0** |
| not decodable (keys composed in-contract: PARIMUTUEL.placeBet 453, CRAPS.appendJackpotBattle 90, WWXRP.enterDraw 32, CRAPS.enterBattle/openBonusDay 12, governance execute 1) | 588 |
| protocol-to-protocol call frames | 87,077, all in the entry's static frame list |
| entries observed | 122 |

Excluded, and why: 301 tests replace protocol code with `vm.etch` (CrapsPins' mocks for GAME, COIN, COINFLIP,
VAULT, QUESTS; FoilGenerationCohort's Game harness; AccountLoans' seeder; ...): in those tests the etched
accounts count as outside the protocol (their calls into the protocol become entries). 649 SSTOREs carry a
selector the account's protocol code does not have: OwnerGovernance.t.sol deploys its own contracts
(`OwnerCallbackBatch.run(address,bytes[])`, its collateral and stubs) at nonces that coincide with predicted
module addresses, so this is test code at those addresses. The fixture's CRAPS is the `CrapsViews` harness
(CrapsBattle plus view functions and test-only overloads); its protocol selectors run the shipped code.
`--code-identity` instead treats an address as protocol code only while its runtime equals the Foundry
artifact (immutables masked); that excludes CrapsViews too.

Not established dynamically: the 49 killed tests; entries the sample never calls (614 of 736); the glamsterdam
profile (the sample runs the eip170 fixture).

Reproduce the dynamic run: in a scratch copy of the tree (node_modules and lib/forge-std linked,
`node scripts/lib/patchForFoundry.js`), `forge build`, then per test
`forge test --match-path F --match-test '^T\(' --json -vvvvv` piped through the SSTORE-only reducer of
`scripts/run-rng-witness-tests.py` (`reduced_lines`), then
`python3 scripts/rng-writeset.py dyn <log dirs> --tree <scratch tree> --out dyn-containment.json`.

## What the table says about the variables decisions read

- **Crank-only keys** (`crank-only-writers.tsv`, the 91 `crank-only` rows of `freeze-domains.tsv`, 66
  distinct variables): 38 variables have no writer but the crank (the advance entries `GAME.mineRun`
  and `SDGNRS.gameAdvance`), the
  forwarders that reach it (`VAULT.playerAction` allowlists `GAME.mineRun`; `OWNER_GOVERNANCE.directAction`
  reaches `VAULT.playerAction`; `OWNER_GOVERNANCE.execute`) and module self-calls. GAME slot 0's lock fields
  (`rngLockedFlag`, `ticketWriteSlot`, `prizePoolFrozen`, `gameOver`) have no other writer in either
  profile. The others have
  contract-only (CONTRACT:/ROLE:) writers, and a few have PLAYER writers that need a key or bit-lane argument:
  `lootboxRngPacked` (purchases, saveLevelWithSteth, betDegenerette), `rngFlagsAndNudges` (redeemFlip, reverseFlip,
  ADMIN.vote), `ticketQueue` (purchases, saveLevelWithSteth, claims, borrow, redemption claims),
  `decBattleRounds`/`decBattleEntries` (COIN.decimatorBurn), `dailyHeroWagers` (betDegenerette).
- **Writes the facts miss** (`facts-gap-chains.json`): 26 (entry, variable) pairs, each with its call chain (the
  pairs are this build's; the line numbers are those of the build the chains were traced in);
  among them the CRAPS entries that write `GAME.dailyComplete` and `lastDailyCompletedAt`
  (registerRngSlot_g709 and runCrapsMaintenance_g10712 -> GAME.setCrapsRngPending_g1406 ->
  `_certifyRngComplete`), which any writer list for the daily-completion state must include.
- **Calls back into sDGNRS from the redemption worker** (`closure-sdgnrs-runRedemptionWork-*.json`,
  both profiles alike): of the redemption worker's
  calls into the Game and Coinflip, `GAME.resolveRedemptionLootbox` can call back
  `sDGNRS.transferFromPool_g106128` (writes sDGNRS `poolBalances[]`, `balanceOf[]`, `_totalSupply`) and
  `GAME.claimClaimable` can reach `sDGNRS.depositSteth` / `sDGNRS.receive` (no sDGNRS storage writes); the
  others reach no sDGNRS entry. The worker's own code reads none of the fields the callback writes.
