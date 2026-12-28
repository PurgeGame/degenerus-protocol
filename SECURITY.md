# Security and authority

Report an affected function, preconditions, reproducible sequence, broken invariant and impact to
**burnie@degener.us** or a repository issue. The audit subject is the [audit
handoff](docs/AUDIT.md), not a live deployment claim.

## Roles

| Role | Authority and limits |
| --- | --- |
| Vault owner | Fixed DGVE governance executor. Admin actions require proposal approval assigned before the execution block exceeding **50.1% of live DGVE supply**. Direct Vault gameplay requires that majority under one caller’s control in deposits from earlier blocks; exactly 50.1% fails. No wallet has direct owner access. |
| Voting delegate | May assign or clear an owner's escrowed DGVE votes; a majority under one caller's control also permits direct Vault gameplay and restricted-budget purchases. Cannot withdraw, redeem or transfer that owner's tokens, change their delegate, or use their player account. |
| Comp delegate | Owner-set FLIP-value spending limit. May grant any supported comp to any recipient and donate to a battle pool still taking entries (`crapsCompDonate`). Cannot set prices, refill the shared budget or authorize delegates. Setting an allowance replaces it; zero revokes it. |
| Battle creator | Owner-authorized custom-battle creation within contract bounds. No comp-budget authority. |
| sDGNRS governance | Emergency VRF coordinator-swap proposals and votes under stall, threshold and recovery-cancellation rules; balance-weighted charity voting through `GNRUS.castBallot`, once per slot per level, with multiple slots allowed; a ballot counts the sDGNRS balance its voter holds when it is cast and keeps that weight if the voter burns afterwards. |
| Player-approved operator | Only the authority granted through the Game's operator mechanism; permissionless settlement alone grants no spending or withdrawal rights. |
| CREATOR | Initial allocations; at deployment only, the affiliate codes and player referrals listed in the affiliate contract's constructor, which are permanent like any other referral; the one-time registration of the Vault and sDGNRS genesis deity passes (`initProtocolDeity`, level 0 only); one-time installation of each icon path/name quadrant. This bootstrap closes on completion or the first successful governance icon write/finalization. Later icon changes require governance and remain possible only before finalization. |

Each owner can withdraw their escrow at any time or revoke delegation while clearing support. Voting
delegation grants full voting trust over that position. Same-block exclusion prevents atomic
borrowing from supplying votes; it provides no review delay and does not exclude borrowing across
blocks. Proposals expire after seven days. See [DGVE owner approval](docs/OWNER_GOVERNANCE.md).

## Vault-owner powers

**The rule.** The vault owner may do anything with the Vault's own money, its two budgets (the
restricted Degenesis purchase budget and the Craps comp allowance) and WWXRP, including spending them
for any account it chooses. DGVE and DGVF holders share in the Vault's money and can redeem their
shares, but the owner decides how it is spent. The owner may move other money only for stETH
housekeeping: staking spare Game ETH, and exchanging ETH for the same amount of Game stETH. After the
game has ended it may also pay a GNRUS holder that holder's own share, and collect what GNRUS still
holds three years after the first year sweep. **Any other way for the owner to take, redirect or lock
money that belongs to players, the prize pools, sDGNRS or GNRUS is a bug and in scope.**

The powers in full:

- Spend/manage vault positions through its game, coinflip, subscription and redemption interfaces,
  including deposits and gifts that credit any account; set operator approvals and the
  account-loan fallback lending (on/off and its ETH floor).
- Grant comps, donate comp budget to open battle pools and set delegate limits. Create custom
  battles, authorize creators, choose the vault's default craps board and amend its open slips.
- Mint WWXRP for free to any nonzero recipient up to the uint256 supply ceiling; set the
  whole-number multiplier on WWXRP the game contracts award (`setGameMintScale`: default 1x, 0 stops
  game awards, no upper bound); register or revoke trusted WWXRP minters, each of which may mint or
  credit amounts within the uint256 ceilings, burn any holder's WWXRP and consume any player's WWXRP
  boon ([WWXRP boons](docs/WWXRP-BOONS.md#future-ecosystem-applications)). Distribute AFKing seats
  within the token's free-tranche and seat-cap rules; manage eligible vault seats and recover foreign
  tokens/NFTs. The token sweep excludes only stETH backing, so the Vault's DGNRS allocation can
  leave through it. Share redemption still burns the
  relevant shares.
- Set lootbox RNG threshold and midday basefee ceiling. Declare Thanos scaling at least three levels
  ahead, with shift <=8, the projected-entry floor and pending-declaration locks.
- Stake surplus Game ETH into stETH, keeping the player-claim ETH reserve and the VRF funding target
  in ETH; exchange supplied ETH for an equal amount of Game stETH through Admin, paying the
  explicitly approved recipient.
- Retry an unanswered live RNG request once through Admin, 20 hours after the later of the
  request and its coordinator-swap re-issue. This replaces the transport request ID while
  preserving its logical day, kind, committed cohort and original timeout. It cannot replace a
  word already accepted by the Game, and it is unavailable once the ending has triggered, so only a
  coordinator swap can re-issue a terminal request. An owner who learned an undelivered result in
  advance could therefore prefer the replacement. That is accepted: the replacement is a new random
  word, never a chosen one. A coordinator swap that re-issues a request gives it one fresh retry, usable 20 hours
  after the swap, so a request the new coordinator answers within that time cannot be replaced; the
  swap does not move the 14-day VRF-dead deadline. Once that deadline has passed, or the
  final draw's word has arrived, no swap can execute.
- Propose a VRF coordinator swap after 44 hours of stall. The community proposal path opens only
  after a seven-day stall and requires the proposer to hold at least 0.5% of sDGNRS voting supply;
  there is no post-proposal delay. Execution still needs the decaying vote threshold; recovery
  cancels applicable proposals. A vote counts the sDGNRS weight its voter held when it was cast and
  keeps that weight if the voter burns afterwards. A proposal's denominator is the voting supply at
  its creation plus all sDGNRS that has left the reward pools since (paid out, or burned from them
  by a self-win, the last Degenesis leftover or the game-over burn), whoever received it and
  whether or not it was burned afterwards, so sDGNRS that reaches a holder after creation (pool
  rewards such as whale-pass purchases) votes against a denominator that includes it; a burn never
  lowers the denominator. Pool sDGNRS paid to an address that does not vote, the Vault included,
  raises it too, so such payouts after creation can leave a proposal unable to reach either
  threshold until it expires or a recovery cancels it. DGNRS, the Vault's included, carries no vote
  and cannot be exchanged for sDGNRS. The threshold is 50% of the denominator for the first 48
  hours, then 40%, 30%, 20%, 10% and 5% after each further 24 hours; approvals execute once they
  reach it and exceed rejections, and rejections kill the proposal once they reach the same
  threshold and exceed approvals. Retry retired-subscription cancellation with prescribed recovery
  destinations.
- Manage permitted charity slots; after the final sweep and the sDGNRS year sweep, redeem any GNRUS
  holder's full balance to that holder at what its own burn would pay (`vaultRedeemFor`); burn
  the Vault's DGNRS under its restrictions (the level-vested release is permissionless and
  always pays the Vault); set supported NFT renderers/colors; and edit or finalize the icon data
  until it is finalized. Charity slots 0..2 lock once filled and are meant for three reputable
  charities at the start. The owner may put any address in the other slots, its own included.
  Choosing between them is up to the voters, and GNRUS won by the vote belongs to the winner, so none
  of this breaks the money rule above. Residual charity recovery has its own long post-game delay.

There is no owner setter for the craps engine, comp rate or shared comp balance. Contracts have no
proxy upgrade path. This does not make every configuration immutable: governance can replace the
external VRF coordinator endpoint and the owner can change the controls listed above.

## External dependencies and settlement

Chainlink VRF v2.5 supplies randomness. Requests are paid in native ETH from the subscription, which
yield surplus, sDGNRS balances and `donateVrf` donations fund; there is no LINK token or price feed.
Healthy Lido stETH behavior is assumed for external asset accounting. stETH moves whole shares: a
transfer or a stake can deliver up to 2 wei less than its nominal amount, and a balance can keep a
few wei that no transfer moves. Sweeps and payouts accept that residue, and their events report
nominal amounts.

A failed stETH balance read can be treated as zero. The Game's bounded read (`_boundedStethBalance`)
returns zero for a failed or malformed response, so the one-shot final sweep can close while stETH
remains at the Game, even if the read later recovers; the sweep reverts instead if the read starts
short of gas. The game-over setup reads the balance the same way, so a failed read there fixes the
terminal pot without the Game's stETH.
`test/repro/V08StethDeadSweep.t.sol::test_revertingSteth_sweepCompletesAndLeavesStethInPlace`
asserts this with a mocked reverting `balanceOf`. This presupposes a failed external asset, which
the dependency assumption above excludes; the boundary says nothing about the market value of a
failed token. A way for an ordinary caller to induce this outcome with healthy supported stETH,
including through gas selection, remains in scope. Distinguish this from a transfer failure, which
reverts the sweep.

### VRF callback trust and request IDs

Callback authority is the coordinator address plus the low 64 bits of the request ID
(`vrfRequestId`, packed beside `vrfCoordinator`). All request paths, including retries and
coordinator-swap re-issues, refuse an ID whose low 64 bits are zero. A consumed session retains its
answered ID. The callback relies on Chainlink VRF v2.5 deleting the request commitment before
calling back, so each request can be fulfilled only once.

A coordinator that delivered the same request twice could overwrite `rngWordCurrent` while boxes,
bets, Craps or Decimator consumers, or the remaining quadrants of an unfinished terminal jackpot,
remain unresolved; later reads of the shared session word would use the second word. The accepted
trust assumption is the coordinator's one-fulfillment guarantee.
Separately, a superseded or dropped request could match a later retained ID through a low-64-bit
collision. Assuming independent, uniformly distributed IDs, the chance of that match is 2^-64 per
late delivery against a retained nonzero ID. Coordinator authentication still applies; truncation
does not let an arbitrary caller submit a word.

### VRF funding configuration

Funding estimates use the constants compiled into `ContractAddresses`: `VRF_LANE_MAX_GAS_PRICE` is
200 gwei and `VRF_NATIVE_PREMIUM` is 24% for the configured Ethereum mainnet lane. The minimum
fulfillment balance includes the configured callback gas limit; low-water and target balances scale
up when that limit exceeds 150,000. A mid-day lootbox request requires 1.5x the minimum fulfillment
balance. Daily, retry, Craps and terminal requests are not balance-gated.

Rotating to a lane with a higher maximum gas price or premium does not update the compiled
constants. The subscription must have enough ETH for the selected coordinator's actual billing.
Underfunding can leave requests unanswered until `donateVrf` or a direct top-up funds them; retry,
rotation and the 14-day ending retain their existing rules. Credit pricing and refill sources are
described in [Native randomness funding](ECONOMIC_DISCLOSURES.md#native-randomness-funding).

## Audit boundaries

Governance working as described on this page is not a finding. That covers the coordinator vote and its
threshold falling to 5%, charity ballots, and DGVE approval of owner actions. Bypasses of authorization,
voting or execution rules remain in scope. Genesis-only self-disruption is excluded under the [audit
criteria](docs/AUDIT.md).

**The vault owner can do anything with WWXRP.** The owner may mint it without limit, stop or multiply
its awards, let any address mint it or burn anyone's, and win every FLIP prize its draws pay (the
daily draw and the century incinerator). WWXRP holders have no protection from any of this, and none
of it is a finding at any severity. Findings about WWXRP's value, supply, balances or draw weighting
are excluded; [Economic Disclosures](ECONOMIC_DISCLOSURES.md#creator-and-vault-interests) describes
the rules. Two things remain in scope: a way for someone without the owner's authority to use these
powers, and a path where WWXRP moves ETH, stETH, sDGNRS or tickets, or pays FLIP beyond what those
draws pay by rule.

The ending rules do not exclude an actor-induced stall, brick or premature ending. Earned claims and
the terminal level's paid ticket obligations must retain their specified protections; losing those
claims or tickets remains in scope.

**Balances left unclaimed after game over are forfeited by rule, and that is not a finding.** The final
sweep takes them 30 days after the terminal payout completes, and the year sweep ends every sDGNRS
claim ([Game-over treatment](ECONOMIC_DISCLOSURES.md#game-over-treatment)). A claim that is lost before
its deadline, or that its owner cannot make in the time allowed, remains in scope.

Treat external failures, compromised owners and permissionless callers according to the explicit
boundaries above. Trusted governance decisions within those powers and the accepted cases in [Known
Issues](KNOWN-ISSUES.md) are distinguished from authority bypasses.

**This is a zero-sum, player-versus-player game. A legal move that is bad for another player is not a
finding.** A finding needs a broken rule: a player's balance taken, spent without approval or locked, a
reward paid to the wrong account or in the wrong amount, or a player getting more than the rules give.

**Anyone may settle almost anything for another account, at any time the rules allow.** The exceptions
are actions that move coins into a player's real wallet, which generally need that player or an
approved operator. No account has a right to hold a pending reward back for a better moment, so
settling it at a bad time for its owner is a legal move. Examples: AFKing FLIP settled by someone else
becomes the owner's stake in the next coinflip, affiliate rewards settled by someone else count at the
level current then, and a half pass claimed while a whale pass is running adds less status. The
settlement must still credit the rightful owner with what the rules give at that moment.

Coinflip wins show where the line is. Anyone may settle another account's flips, which adds the wins to the
FLIP it is owed and to its BAF score. Only the account or its operator may mint that owed FLIP into the
wallet, because owed FLIP earns the recycling bonus when it is bet again and minting it early would take
that chance away. ETH works the same way: credit held in the Game can still be played, so only the account
or its operator may withdraw it as real ETH. sDGNRS awards have no such second use, so anyone may claim them
for their owner, straight to the owner's wallet.

Open settlement also works the other way. **A player who gains by choosing when to settle something anyone could have
settled is not exploiting a bug.** Any other player willing to pay the gas could have settled it first and
denied the gain. If nobody does, the gain is part of the game. A timing gain on a claim that only the
player or its operator can make has no such check and remains in scope.

Permissionless processing must credit the rightful owner. Spending/cashout requires the appropriate
owner/operator authorization; caller-funded gifts spend the funder's resources. Review post-game
push-payment exceptions separately. Do not infer safety from a `view`, `pure`, or trusted-address
label alone; gas and failure behavior still matter.
