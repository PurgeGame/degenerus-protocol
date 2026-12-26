# Degenerus Protocol

Ethereum gambling contracts for ticket jackpots, lootboxes, passes, coinflip, craps, Degenerette and
prize-pool growth bets. ETH/stETH obligations and token credits are separate ledgers. The launch
build is the **Glamsterdam profile**, the only build in audit scope. An EIP-170 profile is kept for an
emergency launch before the Glamsterdam upgrade.

## ETH and stETH custody

| Contract | Assets and obligations |
| --- | --- |
| `DegenerusGame` | Holds ETH/stETH backing prize pools, claimable balances, prepaid AFKing, redemption reserves and Degenesis liabilities. |
| `DegenerusVault` | Holds its own ETH/stETH and tokens; also owns Game balances and Coinflip credits. DGVE and DGVF represent its separate backing pools. |
| `sDGNRS` | Holds ETH/stETH reserves and Game claims, with FLIP redemption backing in Coinflip; processes native and wrapped holder redemptions. |
| `GNRUS` | Holds its own ETH/stETH for charity allocation and token exits. Its launch affiliate code gives players 10% of the affiliate reward; its own FLIP winnings auto-rebuy in Coinflip and fund tickets at the request ending each purchase phase. It accepts fully funded ETH ticket gifts and wallet FLIP donations. |
| `DegenerusAdmin` | Receives subscription refunds and forwards native funding to the VRF coordinator. The external coordinator holds the subscription ETH. |
| `DGNRS` | Holds locked sDGNRS backing its transferable wrapper; forwards redemption proceeds. |
| Game modules | Execute against Game storage and custody through `delegatecall`; they are not separate prize-pool custodians. |
| Coinflip, CrapsBattle, Parimutuel, Quests, Affiliate, Jackpots, RecordBounty and token/NFT contracts | Track token balances, credits, eligibility or positions. Their internal credits are not separately held ETH/stETH. |

[Accounting](docs/ACCOUNTING.md) defines the backing equations and terminal allocations.

## Daily lifecycle

The public engine entry is `DegenerusGame.mineRun(uint32)`. It dispatches to `GameMiner._mineFlip`;
`mineFlip` names the internal mining chain, not another public entry. `nextMinerAction()` exposes
the next category selected from storage.

1. Daily preparation and advance select `requestDailyRng_g8190` on the RNG module. Its preparation
   increments the level when `lastPurchaseDay` is set outside the jackpot phase.
2. Chainlink calls `rawFulfillRandomWords` on the Game; the callback stores an accepted raw word.
   Mining settles due-level loans before it publishes the word; the word may already be on chain.
3. Mining calls `publishRng_g4514`, drains tickets, then applies the daily word. The callback does
   not run this work.
4. `runDailyPhase_g2582` advances the daily stages. Once the daily lock clears, mining drains
   redemption, AFKing, box, bet, Decimator and Craps work in resumable chunks.
5. Timeout conditions select `runTerminalPhase`. The ending uses either a terminal jackpot or
   deterministic dead-VRF ticket claims.
6. The terminal path invokes `_handleFinalSweep` after the 30-day window measured from terminal payout
   completion. It distributes the remaining Game custody and expires other unclaimed balances.

[Architecture](docs/ARCHITECTURE.md) describes action priority, commitment boundaries and ending
rules.

## Deployed layout

`DegenerusGame` inherits `GlamsterdamGame`, built on the `GameFacade` router. It hosts the action,
purchase, miner, bingo and bet code and delegates to five workers at fixed addresses: Endgame, Daily,
Pass, Box and Decimator. `Game*Internals` contain forwarding helpers; the `Glamsterdam*` shells compose
the deployed implementations. Nested delegatecalls retain the Game's storage and current `msg.sender`.
Craps has its own storage context; its lifecycle module and stateless engine are part of the table. The
`Eip170*` shells and `Game*Entries` split the same code into smaller deployments for the EIP-170 build.

The `_g<digits>` suffix is part of a Solidity function name and therefore its four-byte ABI
selector. The suffix encodes no authorization: check each implementation's guards. Interfaces and
callers must use the full name. [Module map](docs/MODULE-MAP.md) maps entry points to their
implementations; [storage packing](docs/STORAGE-PACKING.md) maps slots and bit ranges.

Profile selection happens at build time, and the committed tree is generated for EIP-170. Select the
Glamsterdam build before reading `DegenerusGame.sol`, `Coinflip.sol`, `CrapsBattle.sol` or
`profiles/Selected.sol`, as the quickstart below does.

## Audit reading

| Reference | Purpose |
| --- | --- |
| [Scope](scope.txt) / [out of scope](out_of_scope.txt) | Sources of the Glamsterdam build and review boundaries |
| [Audit handoff](docs/AUDIT.md) | Target, assumptions, severity and verification |
| [Security](SECURITY.md) | Authorities and external trust boundaries |
| [Known issues](KNOWN-ISSUES.md) | Owner-accepted implementation limitations |
| [Economic disclosures](ECONOMIC_DISCLOSURES.md) | Game rules and economic rights |
| [Token units](docs/TOKEN-UNITS.md) | Token scales and rounding |
| [Accounting](docs/ACCOUNTING.md) | Custody, obligations and reserves |
| [Architecture](docs/ARCHITECTURE.md) | Contract boundaries and lifecycle |
| [Documentation index](docs/README.md) | Mechanism references |

## Build and test quickstart

CI uses Node.js 20, Python 3.12 and Foundry with Solidity 0.8.38. Run from the repository root;
install dependencies in your own checkout. The compiler settings are via IR, 1,000 optimizer runs
and Osaka.

```sh
npm ci
git submodule update --init --recursive
export AUDIT_SCRATCH="${TMPDIR:-/tmp}/degenerus-audit-build"
mkdir -p "$AUDIT_SCRATCH"
export FOUNDRY_CACHE_PATH="$AUDIT_SCRATCH/cache"
export FOUNDRY_OUT="$AUDIT_SCRATCH/out"
sha256sum -c docs/audit/source-sha256.txt
export PROFILE=glamsterdam
node scripts/select-profile.js --no-pins
node scripts/select-profile.js --check
python3 scripts/test-foundry-groups.py --file test/unit/EthLedgerProductionReplay.t.sol \
  --log-dir "$AUDIT_SCRATCH/logs/smoke" --threads 1
python3 scripts/check-docs.py
```

The sliced runner restores address pins and profile sources.
[Testing](docs/TESTING.md) covers production builds, all test groups and structural gates.

License: [AGPL-3.0-only](LICENSE). [Terms](TERMS.md). Security contact: **burnie@degener.us**.
