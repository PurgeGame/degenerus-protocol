#!/usr/bin/env python3
"""Identity-input gate for the randomness property.

scripts/lib/rng_flow.py lists every decision a VRF word reaches (a branch, an index, a raw slot,
a call target, an argument to an outside contract, a stored word-derived value, and a branch
without a word that decides whether a word-derived step happens), the values in the decision's
backward slice (its identity inputs: storage, block and caller values, and the calldata of
player entries) and the entries that can write each input. Each (decision, input, player writer)
triple is a row. Every row must be settled; an UNSURE row fails the gate.

Manifest lines (scripts/rng-input-manifest.tsv):
  D  <decision>  <level>  <inputs>  <class or ->  <reason>  <reviewed>  <pin>
     one per live decision. <inputs> (space separated) pins the slice, with the side labels of
     each buffered input's reads in braces, and <level> the taint level.
     <reviewed> lists the inputs whose rows a review has settled (`=` all of <inputs>, `-` none);
     a class here covers the decision's rows of reviewed inputs. <pin> (pin:<12 hex>) digests the
     decision's windows and the inputs that choose its key as reviewed: when they change, the
     marks stop counting (I-07); --write writes `pin:unreviewed-<hex>` beside kept marks, and the
     gate fails (I-07) until `--pin` adopts it after review. Only AMOUNT-RULED, NO-INPUT,
     UNSURE and FINDING may be D-line classes.
  R  <CLASS>  <decision or *>  <input or *>  <writer or *>  <witness>  <reason>
     a reviewed pattern; the most specific matching pattern classifies a row
     (decision+input+writer > decision+input > decision > input+writer > input > writer).
     Every pattern, an exact one included, matches only rows of inputs the decision's D line
     marks reviewed, so drift that --write records (a new mixing mark, side or level) unsettles
     the row until it is re-reviewed.
     `fn:<Contract.function>` as decision (ANALYSIS-ARTIFACT only) matches the decisions of that
     function, after exact decisions and before `*`.
     A pattern with `*` as writer must pin its writers (`writers:<a>|<b>` in the witness) and matches only
     those.
  B  <variable>  <write sides>  <read sides>  <seals>  <fresh requests>  <exempt writers>  <reason>
     a double-buffered variable: the side labels its writes and its reads must carry, and the
     seal functions that must dominate the coordinator request in each named request function
     (`<function>@tx`: a reviewed exception, the seal runs later in the request transaction).
     Every player writer other than the crank must write only the write side, unless pinned as
     exempt (its rows are then never buffer-proved).
  T  @<key>  <text>
     the compact form's table: a reason or witness written once and referenced as `@<key>` (a
     key defined twice fails, I-14).
     In the compact form an R decision column may also be `d:<12 hex of sha256(id)>` or a `|`
     list of them (exact decisions, resolved through the D lines; an unknown or ambiguous
     reference fails, I-14), and an R writer column a `|` list of writers. Both forms classify
     every row alike (`--compact OUT`, `--expand OUT` convert; a self-test checks the round trip).
  N  <input>  <reason>
     an input no entry writes (constructor-only or unrooted): it yields no rows, so the line names
     why it cannot move a selection; a writerless input without one fails (I-15).
  Q  <request function>  fresh|reissue  <reason>
     every function that reaches the coordinator request; a new one is drift. A re-issue must
     be guarded to run only while a request session is open (SESSION_ON at the request).
  S / O / E / L   the analysis's entropy sources, other entropy-like values, word-holding storage
     and stored-selection storage; each list must match the live facts exactly.

Classes proved by the gate from the facts (no line needed; a line naming one is re-checked):
  RULED-OPEN-CRANK  the writer is the permissionless crank (owner ruling); a storage input only:
                    the crank's own calldata and gas are inputs that must not select (a line on them
                    is refused); and the reviewed write facts (write_leaves with key, value and
                    control leaves, followed to a fixpoint through storage the crank writes) show
                    the crank's writes of the input take neither its caller, gas, value nor crank
                    calldata, and copy no player-written variable the decision does not list
                    (crank_write_problem; absent or unreviewed facts prove nothing).
  FROZEN-LOCK       a word-level decision reading the session word (GAME.rngWordCurrent or the
                    fresh callback word), every window of which has the daily lock set (LOCK_ON),
                    and every write of the input by the writer is dominated by a guard that exits
                    whenever the lock is set (LOCK_OFF).
  POST-LATCH        the game-over latch is set-only, every window of the decision has it clear
                    (GO_OFF) and every write of the input by the writer is guarded to run only with
                    it set (GO_ON).
  BUFFER-SEPARATED  the input has a B line whose seals dominate the coordinator request in every
                    named fresh request function, every read in the decision's slice carries a
                    read side, and every write by the writer carries a write side.
  VIEW-ONLY         no state-changing entry's call closure runs the decision (it is reached only
                    from view or pure functions), so it cannot change any outcome.
  FIELD-SEPARATED   every write of the input by the writer changes only bits that no read of the
                    input in the decision's slice can deliver (bit 256 stands for an array's
                    length: an append, a delete, a whole non-value write or a raw write to a
                    variable's own slot changes it); an unknown read or write mask proves nothing.
Reviewed classes (lines only; a line whose reason starts with `auto:` never settles a row):
  AMOUNT-RULED      the input only sizes an amount (owner ruling: amounts follow live reads);
                    checked: the input does not choose the decision's index key, raw slot, call
                    target or store key (their data slice and the conditions that pick between two
                    or more definitions on the way; a guard on whether the access runs is the
                    guard's own decision, not key selection). On a word or stored-selection
                    branch, control or require (R lines too): the comparison facts (operands_cmp)
                    show both sides word_free (the comparison carries no word at all, so the
                    branch's word level comes only from what it controls; an input compared with
                    a word-carrying operand moves the outcome) and the input on a side that does
                    not mix it, and the branch's controls (positions or ids) are shown, non-empty,
                    and only amount-level decisions or stores whose key the input does not choose
                    and that the outcome_dependent fact shows outcome-independent under the
                    branch; controls_writes holds no OUTSIDE: entry, and every variable written
                    there is written by a listed controlled store that amount_sink shows is an
                    amount and chooses no key anywhere. On an index, slot or
                    target: not mixed with word data unless the reviewed key facts (key_inputs,
                    key_mixed) leave it out. On a word or stored-selection store or outside-call
                    argument the input reaches (value_inputs, else the data slice): amount_sink
                    (amount_arg) shows an amount and the stored variable chooses no key anywhere
                    (amount_value_problem). Facts count only when listed in
                    CREDIT_FIELDS (fields whose analysis passed review); otherwise such rows fail.
  KEY-SEPARATED    the writer writes another key than the decision reads during the window.
                    Witness: seal:<function>;requests:<fresh request>|.. or guard:<variable>, and
                    test:<path::fn>; the test is run by `make check-rng-witness-tests`. Checked
                    (seal_problem): the line names its input exactly; a seal is in sealed_by of
                    every named request (each a live Q fresh request), the named requests cover
                    every fresh request the decision can run under (reviewed window_requests, else
                    all of them), and every function of the seal's name is non-view and writes a
                    variable of the decision's key slice other than the input; a guard is read by
                    an early exit on every path to the writer's writes of the input
                    (writer_guard_reads) and is in the decision's key slice. The test's execution
                    evidence (scripts/run-rng-witness-tests.py --evidence-dir, read with
                    --witness-evidence)
                    must show it passing on this tree's sources with a non-reverted call to the
                    writer's selector at the writer's deployed address, from outside the protocol,
                    never mocked or etched, after a coordinator request and before a crank call
                    that applies that request's word (`window:pre-fulfil`: before its fulfilment;
                    `mode:refused;selector:<sel>`: the call reverts with that selector inside the
                    window); no evidence fails the row (witness_evidence_problem). The static
                    binding below stays as a pre-filter: the test is a test* or invariant*
                    function and calls the row's writer
                    within its closure (its helpers and typed receivers' functions of the call's
                    argument count; a local shadows a state variable), or calls it internally
                    inside a test harness that inherits the contract deployed at the writer's
                    address and resolves the call to the writer's signature (_calls_writer).
  SEALED-BEFORE     the input is copied at the request. Witness: test:<path::fn> (a test* or
                    invariant* function, run and checked as above, execution evidence included).
  REGISTRY-PERMANENT a named registry table (GAME.wallets, GAME.walletIds); the writer's writes of
                    the input are appends or bits the decision does not read (a write-once lane the
                    decision reads is refused: no fact shows its key predates the request), and
                    the decision does not read a length the writer appends to, except the wallet
                    table's length through _registerWallet, _requireAllocated or the Affiliate's
                    extsload code checks (the decision in DegenerusAffiliate, every extsload there
                    a `<=` comparison of the OWNERS_SLOT length), with a source check of those
                    readers (checked); review:
                    the decisions read only elements registered when their entries were placed.
  CALLER-IDENTITY   the caller reaches the decision as an access check, its own account key, or a
                    stored value or outside-call argument; checked: no hash or modulo takes
                    msg.sender or tx.origin, an index, slot or target decision has the caller only
                    in its key slice, and a store or outside-call decision does not mix it with
                    word data (mix_problem: never mixed with word data on a word or selection index,
                    slot, target or compared value (reviewed operand facts must place it on a
                    word-free side), nor into a store key or stored value unless reviewed key_mixed
                    and value_mixed facts leave it out), and a caller sizing a store outside its key passes only
                    with reviewed key_inputs and value_mixed facts; review: a stored caller lands
                    under its own key or record.
  ACCOUNT-KEY       an entry's account parameter, written by that entry: checked under every
                    deployment profile (internal calls and virtual overrides resolved in the deployed
                    contract): the home function at the entry's address authorizes it, or is one
                    whole-calldata forward with a checked flag (delegatecall(msg.data),
                    _delegateLifecycle(), _componentDelegate(K, msg.data)) to one module key K the
                    profile deploys as another contract whose function of the entry's signature
                    authorizes it; the named function is that module function, or the home or a
                    function on its path. Authorizing means: the first statement using it
                    authorizes it against msg.sender (the protocol's own resolvers by contract, a
                    Game resolver by receiver, an own-wallet branch,
                    `if (p != 0)`, if/else, a payee check, a nested resolver call; a forward,
                    including a module delegatecall by selector, authorizes on every path; a
                    callee's `flag ? p : R(p)` where the call site passes flag as the literal
                    false and the callee never writes it; never a call under &&, || or ?:
                    otherwise, a try, a receiver's function, an ALL_CAPS constant branch, or a flag
                    check that reverts only conditionally), an index, slot or target decision has it only in its key slice or
                    not in its data slice at all (a guard on whether the access runs), and a store
                    or outside-call decision does not mix it with word data, an index, slot, target
                    or branch never has it mixed with word data (the authorized id may
                    be the stored value; a store keyed by it may mix it into the key when the
                    stored value is a number or bool literal, checked at the source line).
  TIME-GATE         a block time value decides only when something may happen; checked: no block
                    value enters a hash or modulo outside the ruled affiliate roll, the value does
                    not reach an index, slot or target or choose a store key, and it is not mixed
                    with word data nor compared with a word-carrying value (mix_problem, the
                    stored value included).
  ANALYSIS-ARTIFACT (R lines only, an exact decision or `fn:<Contract.function>` in the decision
                    column, never `*`) a row the analysis's over-approximation creates. Witness
                    kind:<k>;fn:<Contract.function> plus param:, call: or struct:, checked per row
                    against the source (artifact_problem): param-union, storage-pointer-union,
                    literal-arg, context (the calldata does not reach the decision inside its own
                    entry's call closure), selector-binding, struct-whole, dead-branch (the
                    decision lies in a block the literal every call site passes makes dead).
  NO-INPUT          (D lines only) a word decision whose slice reads nothing a player can write.
  FORWARDED         the forwarder's payload (CALLDATA:<forwarder>#data): checked: every forwarded
                    entry's own calldata row on the decision passes on its own (a proof or its
                    line's class check).
  REFERRER-KEY      an affiliate code: checked: in fn:<Contract.function>;param:<name> the code is
                    only a route lookup, a nonzero test, a donor id cast, a returned route, or the
                    referrer binding inside an `if (<x> == 0)` block; review: the rows downstream
                    come from the referrer or route the code picks.
  AMOUNT-RULED witnesses that lift its key rule (R lines): const-arm:<Contract.fn>;var:<v> (the
                    key variable has one non-constant definition, in an `if` arm, every other a
                    literal) and append:<Contract.fn>;array:<a>;cursor:<e> (a memory array written
                    only at the cursor, never read by an index); both tied to the row: the decision
                    is in that function and v is its key operand (or its text writes a[e]); that
                    the input reaches the key only that way is review.
  RULED-<name>      an owner ruling from RULINGS (RULED-EXTERNAL-DEPENDENCY: an outside contract's
                    state; checked: the writer is ANY.outside-contract-state, the decision is no
                    index or raw slot, the state is no call target's data and chooses no store key,
                    and it is not mixed with word data (mix_problem). RULED-VRF-COORDINATOR-SWAP:
                    checked: the writer is ADMIN.propose or ADMIN.vote and the input is Admin governance state or the
                    swap entries' calldata on a decision of the swap path (propose, vote and what
                    they run), or VRF configuration with an early exit reading
                    GAME.lastVrfProcessedTimestamp on every path to each write and the stall guard
                    enforced in the source (swap_stall_problem: propose reverts below the stall
                    threshold on both paths, vote exits below it before executing); also the vote's re-issue state and retry bit, and sDGNRS
                    stake read by the swap governance functions. RULED-NON-VRF-HASH: checked: block
                    time on a decision inside the ruled affiliate roll, the only hash of an ambient
                    value.
                    RULED-PUBLIC-TERMS: checked: a window-terms decision, and the window pick of a
                    join, upgrade or comp path (enterBattle#slot, amendSlip#betId, throwCraps#period,
                    upgradeDayWindows#day|id|periodMask, crapsComp#codes) by that entry.
                    RULED-COSMETIC-SEAT: checked: a seat-token decision in approve, transferFrom,
                    setSeatTraits, ownerOf, vaultMintSeats, mintSeatFor or a _mintSeat store or
                    index (never consumeSeat), on seat serial, owner, approval or trait storage,
                    the calldata of approve, transferFrom, safeTransferFrom or setSeatTraits by that
                    entry on a decision of those functions (not _mintSeat), or the caller on the
                    _mintSeat trait store (never its owner or balance stores).
                    RULED-GIFT: checked: an exact decision; the input is the account (#id) or an
                    amount parameter of GAME.betDegenerette or COINFLIP.playCoinflip, written by
                    that entry, on a decision of that entry's path; the witness test exists, is a
                    test* or invariant* function and calls that entry (the twin gift test). Its
                    donate form (form:gnrus): the buyer id of GAME.purchaseOrderFor reaches
                    GamePurchase._purchase unchanged on every profile, whose `buyerId ==
                    GNRUS_WALLET_ID` arm keeps it and whose other arm authorizes it; the decision is
                    in _purchase or a function it runs and not on the foil arm; a witness test. Both
                    forms need execution evidence as for KEY-SEPARATED.
                    RULED-DEITY-MENU: checked: a deity menu decision, the writer giveBoon, its
                    calldata or storage. RULED-CHUNK-SPLIT (chunk_progress_problem): an input the
                    reviewed chunk_break_inputs of a crank decision (reviewed crank_reach) list,
                    every GameMiner._mineFlip swallow site break-only with bounty-only effects
                    (swallow_arm; a failure names the site GameMiner.sol:<line>) and the reviewed
                    swallow_sites covering every low-level call there, and the MineFlipDeterminism
                    witness with trace evidence of this tree: matched variants stopping at
                    different workers, for every chunk condition the decision crosses a stop there
                    with work left and a later run of the decision's function, and for every
                    chunk-local value reaching it the resumption of every worker holding it (or a
                    reviewed miner role). The crank's gas (SV:gasleft, gasMultiplierBps,
                    directAction's forwarded data) takes the same form, with every gas read pinned
                    by scripts/lib/check_gas_meter.py, gas never in a key slice nor mixed with word
                    data, and the meter never reaching the decision by data (meter_sinks). A ruling with no machine check
                    must name its input, its decisions (never `*`) and pin its writers, is never a
                    D-line class, and never settles an input that chooses the decision's key).
  UNSURE            not settled; fails (I-10) with its reason.
  FINDING           fails (I-04).

Analysis fields under review (controls, controls_writes, operands_cmp, key_inputs, key_mixed,
value_mixed, write_leaves, window_requests, amount_sink, amount_arg, outcome_dependent,
chunk_break_inputs, swallow_arm, swallow_sites, meter_sinks, chunk_miner_roles, crank_reach,
chunk_local_reach, chunk_head_workers, chunk_stop_workers, chunk_run_workers) are credited only
when listed in CREDIT_FIELDS; until their analysis
passes review the checks that need them (RULED-OPEN-CRANK, AMOUNT-RULED on word branches, the
caller-amount and keyed-store mixing forms, the crank-progress form of RULED-CHUNK-SPLIT) fail
closed, as they do when a field is absent or "unknown".

Failures: I-01 an unsettled row (no class), I-02 a stale line, I-03 an unknown class or ruling,
I-04 a FINDING, I-05 a failed witness or proof re-check, I-06 a live decision without a D line,
I-07 a D line whose inputs differ from the live slice, I-08 a D line whose level differs, I-09 an
automatic line offered as a settlement, I-10 an UNSURE row, I-11 a source, entropy or storage
list that differs from the facts, I-12 a buffer whose seal does not dominate a request or a
request function without a Q line, I-13 a word or stored-selection decision whose slice is empty
and does not reach the fresh word, without a NO-INPUT D line (a control decision too, unless its
condition is a parameter every call passes a literal for), I-14 a compact-form reference (`@key`
or `d:<hash>`) that is unknown or ambiguous, I-15 a decision input with no writer and no N line.

Usage:
  scripts/check-rng-inputs.py <forge-out> | --facts f.json   [--json-out f] [--unsure-out f]
                              [--witness-evidence DIR]
  scripts/check-rng-inputs.py --facts f.json --write    regenerate D, S, E, L lines (keeps reviews and O)
  scripts/check-rng-inputs.py --list-witness-tests      the test witnesses the manifest names
  scripts/check-rng-inputs.py --manifest m --compact OUT | --expand OUT   convert between the forms
  scripts/check-rng-inputs.py --self-test
  scripts/check-rng-inputs.py --mutants <workdir>       seeded-bug campaign (heavy: builds trees)
  scripts/check-rng-inputs.py --witness-campaign <workdir>   the campaign's witness leg: every seeded
                                                        bug (and WITNESS_MUTANTS) against the witness
                                                        tests; a separate, slower job (IR builds)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import tempfile
from collections import Counter, defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "lib"))
from rng_gates import GREEN, NC, RED, ROOT, load_facts, test_exists  # noqa: E402
import rng_gates  # noqa: E402

MANIFEST = ROOT / "scripts" / "rng-input-manifest.tsv"
CRANK = {"GAME.mineRun(uint32)", "GAME.minerAction()", "SDGNRS.gameAdvance(uint32)"}
PROOFS = {"FROZEN-LOCK", "POST-LATCH", "BUFFER-SEPARATED", "FIELD-SEPARATED", "VIEW-ONLY"}
REVIEWED = {"AMOUNT-RULED", "KEY-SEPARATED", "SEALED-BEFORE", "REGISTRY-PERMANENT", "CALLER-IDENTITY",
            "ACCOUNT-KEY", "TIME-GATE", "ANALYSIS-ARTIFACT", "NO-INPUT", "UNSURE", "FINDING",
            "FORWARDED", "REFERRER-KEY"}
ARTIFACT_KINDS = {"param-union", "storage-pointer-union", "selector-binding", "literal-arg", "context",
                  "struct-whole", "dead-branch"}
FORWARDER = "OWNER_GOVERNANCE.directAction(bytes,address[])"
CLASSES = PROOFS | REVIEWED
RULINGS = {
    "OPEN-CRANK": "permissionless in-order crank: its only inputs are gas settings; who calls first is no lever",
    "CHUNK-SPLIT": "results that differ only by where mining calls split work are not issues",
    "CLAIMANT-TIMING": "a claimant chooses when to claim (the property's own carve-out)",
    "FOIL-CLAIM-TIMING": "claimFoilMatch timing in its window, live level, EV cap, boon lanes",
    "FOIL-SHARED-SEED": "foil currency and spin seeds carry no wallet id",
    "POSTWORD-BOON": "spending a held boon after a word is public; a live input remapping a known word's boon, "
                     "such as a deity gift landing before a box's boon, is a non-issue "
                     "(rng-postword-rulings-2026-12-07.md item 5; boon-council-findings-dispositions-2026-08-02.md item 1)",
    "QUEST-AT-REQUEST": "quests roll at the request from the prior applied word",
    "LOAN-WORD-TIMING": "taking, repaying or seizing a loan after seeing the word is within the rules "
                        "(loan-word-timing-within-rules.md; borrowing added USER 2026-12-13)",
    "SMURF-ACCOUNTS": "extra IDs of one owner are one person",
    "VRF-STALL-14D": "findings that need a 14-day VRF stall are out of scope",
    "COINFLIP-RAW-WORD": "the coin win bit is the raw word plus nudges",
    "REWARDS-UNCAPPED": "rewards are never capped to a budget",
    "EXTERNAL-DEPENDENCY": "VRF, stETH and LINK are non-hostile dependencies; other outside state is bounded",
    "VRF-COORDINATOR-SWAP": "the governance coordinator swap may redraw an undelivered request after a stall "
                            "(vrf-coordinator-swap-scenarios-ruling-2026-12-12.md)",
    "NON-VRF-HASH": "the affiliate payout roll hashes public inputs and takes no VRF word (USER 2026-08-13)",
    "PUBLIC-TERMS": "choosing which published Craps window to enter, upgrade or comp after its word-derived "
                    "terms are public is fine; each window settles on a later word "
                    "(craps-public-window-terms-ruling-2026-12-13.md, USER 2026-12-13)",
    "COSMETIC-SEAT": "the seat token is required to start an AFKing subscription; everything else about it is "
                     "cosmetic (afking-seat-token-cosmetic-ruling-2026-12-13.md, USER 2026-12-13)",
    "GIFT": "gifts are fine: a Degenerette bet or a coinflip stake placed for another account after the word is "
            "public moves only that account's own entry (USER 12-14 \"gifts are fine\")",
    "DEITY-MENU": "deity menus are address-grindable and issuing from the public daily menu after the word is a "
                  "non-issue (boon-council-findings-dispositions-2026-08-02.md item 2)",
}
# the window-terms decisions (terms frozen at _openWindow / openBonusDay) and the join, upgrade and
# comp paths with the calldata that picks a window
PUBLIC_TERMS_FNS = {"CrapsBattleCore._windowTerms", "CrapsBattleCore._bonusPreset", "CrapsBattleCore._bonusRoll",
                    "CrapsBattleStorage._highMultOf", "CrapsPriceLib.tier", "CrapsPriceLib.jackpotPrice",
                    "CrapsPriceLib.highMultiple", "LootboxCraps._dailyWordAt", "LootboxCraps._extsload",
                    "GameFacade.extsload_g2807007"}
PUBLIC_TERMS_PICKS = {"CRAPS.amendSlip(uint32,uint256,uint32)": {"betId"},
                      "CRAPS.enterBattle(uint32,uint64,uint32,uint16)": {"slot"},
                      "CRAPS.throwCraps(uint32,uint256,uint32,uint16)": {"period"},
                      "CRAPS.upgradeDayWindows(uint32,uint24,uint8)": {"day", "id", "periodMask"},
                      "VAULT.crapsComp(uint256[])": {"codes"}}
# the seat token's cosmetic surface: serials, art and traits at mint, approvals, transfers and owner
# lookups; never the subscribe path (consumeSeat)
COSMETIC_SEAT_FNS = {"AFKingSubscriptionToken.approve", "AFKingSubscriptionToken.transferFrom",
                     "AFKingSubscriptionToken.setSeatTraits", "AFKingSubscriptionToken.ownerOf",
                     "AFKingSubscriptionToken.vaultMintSeats", "AFKingSubscriptionToken.mintSeatFor"}
COSMETIC_SEAT_MINT = "AFKingSubscriptionToken._mintSeat"
COSMETIC_SEAT_ENTRIES = {"AFKING_SUB_TOKEN.approve", "AFKING_SUB_TOKEN.transferFrom", "AFKING_SUB_TOKEN.safeTransferFrom",
                         "AFKING_SUB_TOKEN.setSeatTraits"}
COSMETIC_SEAT_INPUTS = {"AFKING_SUB_TOKEN.nextSerial", "AFKING_SUB_TOKEN._owners", "AFKING_SUB_TOKEN._operatorApprovals",
                        "AFKING_SUB_TOKEN._tokenApprovals", "AFKING_SUB_TOKEN._traitWords"}
# RULED-GIFT: the gift entries and the parameters a gift may carry (the account and its amounts)
GIFT_ENTRIES = {"GAME.betDegenerette(uint32,uint8,uint128,uint8,uint8)": {"id", "amountPerSpin", "spinCount"},
                "COINFLIP.playCoinflip(uint32,uint256)": {"id", "amount"}}
# RULED-GIFT's donate form (USER 12-14, coordinator 12-13): anyone may buy GNRUS tickets with fresh
# ETH; the buyer id of these entries reaches GamePurchase._purchase, whose `buyerId == GNRUS_WALLET_ID`
# arm keeps the GNRUS id (a gift) and whose other arm authorizes it
GNRUS_GIFT_FN = ("GamePurchase._purchase", "GNRUS_WALLET_ID")
GNRUS_GIFT_FOIL_ARM = "DegenerusGameFoilUserModule.purchaseWithFoil"
GNRUS_GIFT_ENTRIES = {"GAME.purchaseOrderFor(uint32,uint256,uint256,bytes32,MintPaymentKind,bool)": ("id", 0)}
DEITY_MENU_FNS = {"GameBoonActions._deityBoonForSlot", "GameBoonActions._issueDeityBoon"}
DEITY_MENU_WRITER = "GAME.giveBoon(uint32,uint32,uint8)"
SWAP_WRITERS = {"ADMIN.propose(address,bytes32,uint32)", "ADMIN.vote(uint256,bool)"}
VRF_CONFIG = {"GAME.vrfCoordinator", "GAME.vrfKeyHash", "GAME.vrfSubscriptionId", "GAME.vrfCallbackGasLimit"}
STALL_GUARD = "GAME.lastVrfProcessedTimestamp"
# the swap's re-issue state that the deciding vote writes, and the retry bit it spends
SWAP_REISSUE = {"GAME.vrfReissuedAt", "GAME.vrfRequestId"}
SWAP_FLAGS = ("GAME.rngFlagsAndNudges", 1 << 10)
# swap governance (vote weight, threshold, proposer stake) reads sDGNRS holdings of any holder
SWAP_GOVERNANCE_FNS = {"DegenerusAdmin.propose", "DegenerusAdmin.vote", "DegenerusAdmin._resolveThreshold",
                       "DegenerusAdmin._votingDenominator", "DegenerusAdmin._setVoterRecord",
                       "DegenerusAdmin._executeSwap"}
SWAP_STAKE = {"SDGNRS.balanceOf", "SDGNRS._totalSupply"}
NON_VRF_HASH_FNS = {"DegenerusAffiliate._purchaseWinner"}
# rulings with no machine check: a line must pin its input (never `*`) and its writers (exact or
# writers:), and they are never D-line classes, so a new writer or input cannot ride them
UNCHECKED_RULINGS = {f"RULED-{k}" for k in ("CLAIMANT-TIMING", "FOIL-CLAIM-TIMING", "FOIL-SHARED-SEED",
                                            "POSTWORD-BOON", "QUEST-AT-REQUEST", "LOAN-WORD-TIMING",
                                            "SMURF-ACCOUNTS", "VRF-STALL-14D", "COINFLIP-RAW-WORD",
                                            "REWARDS-UNCAPPED")}
# the word of the request whose daily lock is set (FROZEN-LOCK freezes only that request's window)
SESSION_WORD = {"GAME.rngWordCurrent"}
# the classes a D line may carry (their checks need only the row: the AMOUNT-RULED key and
# level rules, NO-INPUT's empty slice, UNSURE and FINDING); every other class needs an R line
D_CLASSES = {"AMOUNT-RULED", "NO-INPUT", "UNSURE", "FINDING"}
TIME_SV = {"SV:block.timestamp", "SV:block.number", "SV:block.basefee"}
LENB = 1 << 256
# the wallet table's length readers: _registerWallet turns it into the registering caller's own new
# id after the `id != 0` exit, _requireAllocated reverts on it, and the Affiliate's code checks
# read it through the Game's extsload (OWNERS_SLOT); none of them is a draw's index, modulus or range
REGISTRY_TABLE = "GAME.wallets"
# the registry tables REGISTRY-PERMANENT may name: the wallet table and its reverse index
REGISTRY_TABLES = {"GAME.wallets", "GAME.walletIds"}
REGISTRY_EXTSLOAD = "GameFacade.extsload_g2807007(bytes32)"
REGISTRY_LENGTH_READERS = {"DegenerusGameStorage._registerWallet(address,uint256)",
                           "DegenerusGameStorage._requireAllocated(uint32)",
                           "GameFacade.extsload_g2807007(bytes32)"}
HEADER = """# Identity-input manifest for the randomness completeness gate (scripts/check-rng-inputs.py).
# D lines come from scripts/lib/rng_flow.py; classes, R lines and the reviewed columns are review.
# Columns: D  decision  level  inputs  class  reason  reviewed
#          R  CLASS  decision|*  input|*  writer|*  witness  reason
#          B  variable  write-sides  read-sides  seals  fresh-requests  reason
#          Q  request-function  fresh|reissue  reason
#          S  entry  parameter | O  source  sink  file  function  mixed | E  variable | L  variable
# Compact form: T @key text (a reason or witness used by reference); an R decision column may be
# d:<12 hex of sha256(decision id)> or a | list of them, an R writer column a | list of writers.
"""


def live_rows(facts):
    """[(decision id, input, writer)] for player-writable inputs."""
    inputs = facts["inputs"]
    rows = []
    for d in facts["decisions"]:
        for v in d["inputs"]:
            for w in inputs.get(v, {}).get("player", []):
                rows.append((d["id"], v, w))
    return rows


def dref(did):
    """Short stable reference of a decision id (R lines of the compact form)."""
    return "d:" + hashlib.sha256(did.encode()).hexdigest()[:12]


def parse(path: Path):
    """Read a manifest in the expanded or the compact form. The compact form adds `T @key text`
    lines (a reason or witness written once and referenced as `@key`), R decision columns that
    are `d:<12 hex of sha256(id)>` references or `|` lists of them, and R writer columns that are
    `|` lists of writers; each R line expands to one pattern per (decision, writer) and keeps its
    line number. A reference that is unknown or ambiguous is recorded in m["errors"] (I-14)."""
    m = {"D": {}, "R": [], "B": {}, "Q": {}, "S": set(), "O": set(), "E": set(), "L": set(), "lines": {},
         "T": {}, "errors": [], "raw_R": [], "N": {}}
    text = path.read_text().splitlines()
    for n, line in enumerate(text, 1):
        if line.startswith("T\t"):
            c = line.split("\t", 2) + [""]
            if c[1] in m["T"]:
                m["errors"].append(f"line {n}: duplicate table key {c[1]}")
            m["T"][c[1]] = c[2]

    def txt(x, n):
        if x.startswith("@"):
            if x not in m["T"]:
                m["errors"].append(f"line {n}: unknown reference {x}")
                return ""
            return m["T"][x]
        return x
    rlines = []
    for n, line in enumerate(text, 1):
        if not line.strip() or line.startswith("#"):
            continue
        c = line.split("\t")
        k = c[0]
        if k == "D":
            c += [""] * (8 - len(c))
            m["D"][c[1]] = {"level": c[2], "inputs": c[3], "class": c[4], "reason": txt(c[5], n),
                            "reason_raw": c[5], "reviewed": c[6], "pin": c[7], "line": n}
        elif k == "R":
            c += [""] * (7 - len(c))
            rlines.append((n, c))
        elif k == "B":
            c += [""] * (8 - len(c))
            m["B"][c[1]] = {"write": set(c[2].split("|")) - {""}, "read": set(c[3].split("|")) - {""},
                            "seals": set(c[4].split("|")) - {""}, "requests": set(c[5].split("|")) - {""},
                            "exempt": set(c[6].split("|")) - {"", "-"}, "reason": txt(c[7], n), "line": n}
        elif k == "Q":
            c += [""] * (4 - len(c))
            m["Q"][c[1]] = {"kind": c[2], "reason": txt(c[3], n), "line": n}
        elif k == "S":
            m["S"].add("\t".join(c[1:3]))
        elif k == "O":
            m["O"].add("\t".join(c[1:6]))
        elif k in ("E", "L"):
            m[k].add(c[1])
        elif k == "N":
            c += [""] * (3 - len(c))
            m["N"][c[1]] = txt(c[2], n)
    refs = defaultdict(list)
    if any(c[2].startswith("d:") for _, c in rlines):
        for did in m["D"]:
            refs[dref(did)].append(did)
    for n, c in rlines:
        m["raw_R"].append((n, c))
        if c[2].startswith("d:"):
            ds = []
            for h in c[2].split("|"):
                got = refs.get(h, [])
                if len(got) != 1:
                    m["errors"].append(f"line {n}: decision reference {h} "
                                       + ("matches no D line" if not got else f"is ambiguous ({len(got)} ids)"))
                    continue
                ds.append(got[0])
        else:
            ds = [c[2]]
        ws = c[4].split("|") if c[4] != "*" else ["*"]
        wit, rea = txt(c[5], n), txt(c[6], n)
        for d in ds:
            for w in ws:
                m["R"].append({"class": c[1], "d": d, "v": c[3], "w": w, "witness": wit, "reason": rea, "line": n,
                               "pid": len(m["R"])})
    return m


def rendered_inputs(d):
    """A decision's inputs as the D line pins them: an input mixed into a word-derived value on
    the decision's data path carries `*` (so a new mixing of an input the decision already lists
    is drift), and a buffered input carries the side labels of its reads
    (`GAME.ticketQueue*{_tqReadKey}`), so a read moving to another key is drift."""
    sides = d.get("sides", {})
    mixed = set(d.get("mixed_inputs", []))
    out = []
    for v in sorted(d["inputs"]):
        t = v + ("*" if v in mixed else "")
        out.append(f"{t}{{{'|'.join(sides[v])}}}" if v in sides else t)
    return " ".join(out)


def _names(text):
    return {t.split("{")[0].rstrip("*") for t in text.split(" ")} - {""}


def pin_of(d):
    """The review pin of a live decision: a digest of its windows and of the inputs that choose its
    key (selector_inputs). A review mark holds only while the pin it was reviewed under holds."""
    key = json.dumps([sorted(d.get("windows", [])), sorted(set(d.get("selector_inputs", [])) & set(d["inputs"]))])
    return "pin:" + hashlib.sha256(key.encode()).hexdigest()[:12]


def pin_state(dl, d):
    """"ok" (the D line's pin is the live one), "unreviewed" (absent, or written by --write and not
    yet adopted by --pin after review: the gate fails, the marks still count) or "drift" (the
    windows or key roles changed since the pin: the marks no longer count)."""
    live = pin_of(d)
    got = (dl or {}).get("pin", "")
    if got == live:
        return "ok"
    if got in ("", "pin:unreviewed-" + live[4:]):
        return "unreviewed"
    return "drift"


def reviewed_set(dl):
    """Inputs of a D line whose rows a review settled."""
    if dl is None:
        return set()
    r = dl["reviewed"].strip()
    if r == "=":
        return _names(dl["inputs"])
    if r in ("", "-"):
        return set()
    return set(r.split(" ")) - {""}


def _parts(wit):
    return dict(p.split(":", 1) for p in wit.split(";") if ":" in p)


def _pinned(r):
    return set(_parts(r["witness"]).get("writers", "").split("|")) - {""}


# "f": a decision-function pattern (`fn:<Contract.function>` in the decision column), between an
# exact decision and a wildcard
SPEC = [("d", "v", "w"), ("d", "v"), ("d",), ("f", "v", "w"), ("f", "v"), ("f", "w"), ("f",),
        ("v", "w"), ("v",), ("w",)]


def _key(r):
    return tuple(("f" if k == "d" and r["d"].startswith("fn:") else k) for k in ("d", "v", "w") if r[k] != "*")


def _fn_of(d):
    """`fn:<Contract.function>` of a decision's function signature."""
    return "fn:" + d["function"].split("(")[0]


def fact_lists(facts):
    s = {f"{x['entry']}\t{x['param']}" for x in facts["sources"]}
    o = {"\t".join([x["source"], x["sink"], x["file"], x["function"], str(bool(x["mixed_with_word"]))])
         for x in facts["other_entropy"]}
    return {"S": s, "O": o, "E": set(facts["entropy_storage"]), "L": set(facts["selection_storage"])}


class Gate:
    def __init__(self, facts, m, root=ROOT):
        self.f = facts
        self.m = m
        self.root = root
        self.dec = {d["id"]: d for d in facts["decisions"]}
        self.entries = {e["entry"]: e for e in facts["entries"]}
        self.seal_problems = self._seal_check()

    # -- proofs -----------------------------------------------------------------------------
    def _seal_check(self):
        """{variable: [problem]} for B lines; plus request functions without a Q line."""
        out = defaultdict(list)
        reqs = self.f.get("requests", {})
        for var, b in self.m["B"].items():
            if not b["requests"]:
                out[var].append("names no fresh request function")
            for spec in sorted(b["requests"]):
                rq, _, mode = spec.partition("@")
                info = reqs.get(rq)
                if info is None:
                    out[var].append(f"request function {rq} is not live")
                    continue
                if mode != "tx" and "DRAINED_ON" not in info.get("facts", []):
                    out[var].append(f"{rq} does not require the previous read cohort's completion certificate")
                for seal in sorted(b["seals"]):
                    if mode == "tx":
                        if seal not in info.get("sealed_in_tx", []):
                            out[var].append(f"{seal} is not called in the request transaction of {rq}")
                    elif seal not in info["sealed_by"]:
                        out[var].append(f"{seal} does not dominate the coordinator request in {rq}")
        # every player writer other than the crank writes only the write side (exempt writers are
        # pinned on the B line; their rows are never buffer-proved)
        for var, b in self.m["B"].items():
            if "?" in b["write"] | b["read"]:
                out[var].append("lists the unknown side `?` as a write or read side")
            for w, sides in sorted(self.f.get("write_sides", {}).items()):
                labs = set(sides.get(var, []))
                if not labs or w in CRANK:
                    continue
                if not labs <= b["write"] and w not in b["exempt"]:
                    out[var].append(f"{w} writes {var} on {sorted(labs - b['write'])}, not only the write side")
            for w in sorted(b["exempt"]):
                if var not in self.f.get("write_sides", {}).get(w, {}):
                    out[var].append(f"exempt writer {w} no longer writes {var} (stale exemption)")
        for rq, q in self.m["Q"].items():
            info = reqs.get(rq)
            fx = set(info.get("facts", [])) if info is not None else set()
            if info is not None and q["kind"] == "reissue" and not fx & {"SESSION_ON", "IDLE_OFF"}:
                out["#requests"].append(f"{rq} is listed as a re-issue but is not guarded to run only "
                                        f"with a request open (facts {sorted(fx)})")
            if q["kind"] not in ("fresh", "reissue"):
                out["#requests"].append(f"{rq}: unknown request kind {q['kind']}")
        return out

    def proof(self, d, v, w):
        """Name of a class the facts prove for row (d, v, w), or None."""
        if self.dec[d].get("view_only"):
            return "VIEW-ONLY"        # no state-changing transaction runs the decision
        if w.startswith("ANY.") or v.startswith(("SV:", "CALLDATA:")):
            return None          # the crank's gas and calldata may only move chunk boundaries
        if w in CRANK:
            return "RULED-OPEN-CRANK" if crank_write_problem(self.f, w, v, self.dec[d], self.root) is None else None
        f = self.f
        if not f.get("writer_complete", {}).get(w, False):
            return None
        dd = self.dec[d]
        wf = set(f.get("writer_facts", {}).get(w, {}).get(v, []))
        wins = [set(x.split(",")) - {""} for x in dd["windows"]] or [set()]
        if "LOCK_OFF" in wf and all("LOCK_ON" in x for x in wins) and self.reads_session_word(dd):
            return "FROZEN-LOCK"
        if f.get("latches", {}).get("GAME.gameOver") and "GO_ON" in wf and all("GO_OFF" in x for x in wins):
            return "POST-LATCH"
        b = self.m["B"].get(v)
        if b is not None and not self.seal_problems.get(v):
            rs = set(dd.get("sides", {}).get(v, ["?"]))
            ws = set(f.get("write_sides", {}).get(w, {}).get(v, ["?"]))
            if rs and ws and rs <= b["read"] and ws <= b["write"] and not (b["read"] & b["write"]):
                return "BUFFER-SEPARATED"
        if self.field_problem(d, v, w) is None:
            return "FIELD-SEPARATED"
        return None

    @staticmethod
    def reads_session_word(dd):
        """A word-level decision that reads the word of the request that set the lock (the
        session word, or the fresh callback word): the lock freezes only that request's window,
        so a stored selection or a word recorded by an earlier request proves nothing."""
        return dd["level"] == "W" and (bool(dd.get("reads_word")) or bool(SESSION_WORD & set(dd["inputs"])))

    def masks(self, d, v, w):
        """(read mask of v in d or None, write kinds of v by w or None)."""
        rm = self.dec[d].get("read_masks", {}).get(v)
        k = self.f.get("write_kinds", {}).get(w, {}).get(v)
        return (None if rm in (None, "?") else int(rm, 16)), k

    def field_problem(self, d, v, w):
        """None when every write of v by w changes only bits that no read of v in d's slice can
        deliver (bit 256 stands for an array's length), else why not."""
        rm, k = self.masks(d, v, w)
        if rm is None:
            return f"the read mask of {v} in {d} is unknown"
        if k is None:
            return f"no write kinds of {v} by {w}"
        if k["unknown"]:
            return f"a write of {v} by {w} has no known bit mask"
        if k["append"] or k["once"] != "0":
            return f"{w} appends to {v} or writes an empty element"
        if int(k["mask"], 16) & rm:
            return f"{w} changes bits {int(k['mask'], 16) & rm:#x} of {v} that {d} reads"
        return None

    def registry_problem(self, d, v, w):
        """None when every write of v by w appends, writes an element whose guarded lane is zero
        on every path, or changes only bits the decision does not read; and the decision does not
        read the length an append grows."""
        if v not in REGISTRY_TABLES:
            return f"{v} is not a named registry table ({sorted(REGISTRY_TABLES)})"
        rm, k = self.masks(d, v, w)
        if rm is None:
            return f"the read mask of {v} in {d} is unknown"
        if k is None or k["unknown"]:
            return f"a write of {v} by {w} is neither an append, a write-once nor a known bit mask"
        # a write-once lane the decision reads changes what it sees unless the key was registered
        # before the request; no fact shows that, so such a read is refused
        if int(k["once"], 16) & rm:
            return f"{w} writes once bits {int(k['once'], 16) & rm:#x} of {v} that {d} reads (no fact shows the key predates the request)"
        if k["append"] and rm & LENB:
            readers = set(self.dec[d].get("length_readers", {}).get(v, ["?"]))
            if v != REGISTRY_TABLE or not readers <= REGISTRY_LENGTH_READERS or not registry_length_ok(self.root):
                return f"{d} reads the length of {v} ({sorted(readers)}), which {w} appends to"
            if REGISTRY_EXTSLOAD in readers and not registry_extsload_use_ok(self.root):
                return (f"{d} reads the length of {v} through {REGISTRY_EXTSLOAD}, but is not one of the Affiliate's "
                        f"code checks that compares the table length (pinned by use)")
        if int(k["mask"], 16) & rm:
            return f"{w} changes bits {int(k['mask'], 16) & rm:#x} of {v} that {d} reads"
        return None

    def proof_detail(self, cls, d, v, w):
        """Why a named proof class fails for a row (for I-05)."""
        f = self.f
        dd = self.dec[d]
        wf = sorted(f.get("writer_facts", {}).get(w, {}).get(v, []))
        if not f.get("writer_complete", {}).get(w, False):
            return f"writer closure of {w} not complete"
        if cls == "FROZEN-LOCK":
            if not self.reads_session_word(dd):
                return f"{d} is {dd['level']}-level and does not read the session word {sorted(SESSION_WORD)}"
            return f"writer facts {wf}, decision windows {dd['windows']}"
        if cls == "POST-LATCH":
            return f"writer facts {wf}, decision windows {dd['windows']}, latch {f.get('latches')}"
        if cls == "FIELD-SEPARATED":
            return self.field_problem(d, v, w) or "proved by another class first"
        if cls == "VIEW-ONLY":
            return f"{d} runs in a state-changing entry's call closure"
        if cls == "BUFFER-SEPARATED":
            b = self.m["B"].get(v)
            if b is None:
                return f"no B line for {v}"
            return (f"read sides {dd.get('sides', {}).get(v, ['?'])}, write sides "
                    f"{f.get('write_sides', {}).get(w, {}).get(v, ['?'])}, seal problems {self.seal_problems.get(v, [])}")
        return "unknown proof"

    # -- reviewed lines -----------------------------------------------------------------------
    def classify(self):
        """{row: (source, class, line or None)} for every live row."""
        index = defaultdict(list)
        for r in self.m["R"]:
            index[_key(r)].append(r)
        lookup = defaultdict(list)
        for spec, rs in index.items():
            for r in rs:
                lookup[(spec, tuple(r["d" if k == "f" else k] for k in spec))].append(r)
        out = {}
        self.matched = defaultdict(int)
        self.unreviewed = defaultdict(int)
        for row in live_rows(self.f):
            d, v, w = row
            pr = self.proof(d, v, w)
            dl = self.m["D"].get(d)
            rev = reviewed_set(dl) if dl is None or pin_state(dl, self.dec[d]) != "drift" else set()
            vals = {"d": d, "v": v, "w": w, "f": _fn_of(self.dec[d])}
            line = None
            for spec in SPEC:
                for r in lookup.get((spec, tuple(vals[k] for k in spec)), ()):
                    # every line, an exact decision's too, settles only an input the decision's
                    # D line marks reviewed: --write drops the mark when the input's mixing,
                    # sides or the decision's level change, so a drifted row is never laundered
                    if v not in rev:
                        self.unreviewed[r["pid"]] += 1
                        continue
                    if "w" not in spec and w not in _pinned(r):
                        continue
                    line = r
                    break
                if line is not None:
                    break
            if line is not None:
                self.matched[line["pid"]] += 1
            if pr is not None and (line is None or line["class"] != "FINDING"):
                out[row] = ("proof", pr, line)        # a proof settles the row; only a FINDING outranks it
                continue
            if dl and dl["class"] in D_CLASSES and v in rev and line is None:
                out[row] = ("D", dl["class"], dl)
                continue
            if line is not None:
                out[row] = ("R", line["class"], line)
                continue
            out[row] = (None, None, None)
        return out


def _class_ok(c):
    if c in CLASSES:
        return True
    return c.startswith("RULED-") and c[len("RULED-"):] in RULINGS


def check(facts, manifest: Path, root=ROOT, quiet=False):
    """(failures, summary) where failures are dicts {code, d, v, w, text}."""
    m = parse(manifest)
    g = Gate(facts, m, root)
    fails = []

    def fail(code, text, d="", v="", w=""):
        fails.append({"code": code, "d": d, "v": v, "w": w, "text": text})

    for e in m.get("errors", []):
        fail("I-14", f"manifest reference: {e}")
    live_d = g.dec
    for did, d in live_d.items():
        dl = m["D"].get(did)
        if dl is None:
            fail("I-06", f"decision without a D line: {did}", d=did)
            continue
        ins = rendered_inputs(d)
        if dl["inputs"] != ins:
            fail("I-07", f"inputs of {did} changed: manifest [{dl['inputs']}] live [{ins}]", d=did,
                 v=" ".join(sorted(set(ins.split(" ")) ^ set(dl["inputs"].split(" ")))))
        if dl["level"] != d["level"]:
            fail("I-08", f"level of {did} changed: manifest {dl['level']} live {d['level']}", d=did)
        ps = pin_state(dl, d)
        if ps == "drift":
            fail("I-07", f"windows or key-choosing inputs of {did} changed since its review pin: its reviewed marks no "
                         f"longer count (re-review, then --pin)", d=did)
        elif ps == "unreviewed" and reviewed_set(dl):
            fail("I-07", f"the D line of {did} carries reviewed marks under no adopted pin of its windows and key "
                         f"roles (review, then --pin)", d=did)
        if dl["class"] not in ("", "-"):
            if not _class_ok(dl["class"]):
                fail("I-03", f"unknown class {dl['class']} on D line {did}", d=did)
            if dl["reason"].startswith("auto:"):
                fail("I-09", f"automatic class {dl['class']} on D line {did}", d=did)
            if dl["class"] == "AMOUNT-RULED" and d["level"] != "Q":
                fail("I-05", f"AMOUNT-RULED D line on a {d['level']}-level decision {did}", d=did)
            if dl["class"] in UNCHECKED_RULINGS:
                fail("I-05", f"{dl['class']} has no machine check: it needs R lines that pin input and writers, "
                             f"not a D line ({did})", d=did)
            if dl["class"] == "ANALYSIS-ARTIFACT":
                fail("I-05", f"ANALYSIS-ARTIFACT needs an R line with a typed witness, not a D line: {did}", d=did)
            if dl["class"] not in D_CLASSES and dl["class"] not in UNCHECKED_RULINGS and dl["class"] != "ANALYSIS-ARTIFACT" \
                    and _class_ok(dl["class"]):
                # a D-line class skips every per-row witness and proof check: only classes whose
                # check needs nothing but the row are allowed there
                fail("I-05", f"{dl['class']} is not a D-line class (one of {sorted(D_CLASSES)}); use R lines, "
                             f"whose checks run per row: {did}", d=did)
            if dl["class"] == "NO-INPUT" and d["inputs"]:
                fail("I-05", f"NO-INPUT D line on a decision with inputs {did}", d=did)
            if dl["class"] == "FINDING":
                fail("I-04", f"FINDING (decision): {did}: {dl['reason']}", d=did)
        stray = reviewed_set(dl) - set(d["inputs"])
        if stray:
            fail("I-07", f"reviewed inputs of {did} not in the slice: {sorted(stray)}", d=did)
        # a word or stored-selection decision that reads nothing is a lost slice unless reviewed
        if d["level"] in ("W", "S") and not d["inputs"] and not d.get("reads_word") \
                and d.get("windows") != ["UNROOTED"] and dl["class"] != "NO-INPUT" \
                and not (d["kind"] == "control" and literal_bound(root, d)):
            fail("I-13", f"{d['level']}-level {d['kind']} decision with an empty slice: {did}", d=did)
    for did in sorted(set(m["D"]) - set(live_d)):
        fail("I-02", f"stale D line: {did}", d=did)
    # an input with no writer at all (a constructor-only or unrooted variable) yields no rows; it
    # needs an N line naming why
    used = {v for d in facts["decisions"] for v in d["inputs"]}
    writerless = {v for v in used if not facts["inputs"].get(v, {}).get("all") and not facts["inputs"].get(v, {}).get("player")}
    for v in sorted(writerless - set(m["N"])):
        fail("I-15", f"input with no writer and no N line naming why: {v}", v=v)
    for v, reason in sorted(m["N"].items()):
        if v not in writerless:
            fail("I-02", f"stale N line: {v} has writers or is no decision's input", v=v)
        elif not reason.strip() or reason.startswith("auto:"):
            fail("I-09", f"N line for {v} gives no reviewed reason", v=v)
    for r in m["R"]:
        if not _class_ok(r["class"]):
            fail("I-03", f"unknown class {r['class']} (line {r['line']})")
        if r["w"] == "*" and not _pinned(r):
            fail("I-05", f"line {r['line']}: a pattern with `*` writer pins no writers (writers:...)")
        if r["d"].startswith("fn:") and r["class"] != "ANALYSIS-ARTIFACT":
            fail("I-05", f"line {r['line']}: a decision-function pattern is only for ANALYSIS-ARTIFACT")
        if r["class"] in UNCHECKED_RULINGS and r["v"] == "*":
            fail("I-05", f"line {r['line']}: {r['class']} has no machine check; it must name its input")
        if r["class"] == "RULED-GIFT" and (r["d"] == "*" or r["d"].startswith("fn:")):
            fail("I-05", f"line {r['line']}: RULED-GIFT must name its decisions")
        if r["class"] in UNCHECKED_RULINGS and (r["d"] == "*" or r["d"].startswith("fn:")):
            fail("I-05", f"line {r['line']}: {r['class']} has no machine check; it must name its decisions")
        if r["class"] in ROW_FREE and r["v"] == "*":
            fail("I-05", f"line {r['line']}: {r['class']} must name its input exactly (no `*` input)")
        if r["class"] == "ANALYSIS-ARTIFACT" and r["d"] == "*":
            fail("I-05", f"line {r['line']}: ANALYSIS-ARTIFACT needs an exact decision or a fn: decision pattern")
    # buffers and request functions
    for var, probs in sorted(g.seal_problems.items()):
        for p in probs:
            fail("I-12", f"buffer {var}: {p}", v=var)
    for rq in sorted(set(facts.get("requests", {})) - set(m["Q"])):
        fail("I-12", f"request function without a Q line: {rq}", d=rq)
    for rq in sorted(set(m["Q"]) - set(facts.get("requests", {}))):
        fail("I-02", f"stale Q line: {rq}", d=rq)
    for var in sorted(set(m["B"]) - set(facts.get("side_tracked", []))):
        fail("I-12", f"B line for {var}, which the analysis does not see double-buffered", v=var)
    # sources and storage lists
    live_lists = fact_lists(facts)
    names = {"S": "entropy source", "O": "other entropy-like value", "E": "word-holding storage",
             "L": "stored-selection storage"}
    for k, live in live_lists.items():
        for x in sorted(live - m[k]):
            fail("I-11", f"{names[k]} not in the manifest: {x}", v=x.split("\t")[0])
        for x in sorted(m[k] - live):
            fail("I-11", f"{names[k]} in the manifest is not live: {x}", v=x.split("\t")[0])
    # rows
    got = g.classify()
    g._got = got
    cls = Counter()
    unsure = defaultdict(list)
    wit = {}
    for row, (src, c, line) in got.items():
        d, v, w = row
        if src is None:
            cls["UNSURE (no class)"] += 1
            unsure[(v, w)].append((d, "no class"))
            continue
        cls[c] += 1
        if src == "proof":
            dl_ = m["D"].get(d)
            if (line is not None and line["class"] == "UNSURE") or \
                    (line is None and dl_ and dl_["class"] == "UNSURE" and v in reviewed_set(dl_)):
                # a review left the row UNSURE: a proof does not settle it silently
                unsure[(v, w)].append((d, f"an UNSURE line conflicts with the proof {c}: resolve the review"))
                continue
            if line is not None and line["class"] not in PROOFS and line["class"] != "UNSURE":
                key = _wkey(line, row)
                if key not in wit:
                    wit[key] = _witness(facts, line, row, g)
                    if isinstance(wit[key], tuple):
                        wit[key] = wit[key][2]
                    if wit[key]:
                        fail("I-05", f"line {line['line']} {line['class']} {v} by {w} on {d}: {wit[key]}", d=d, v=v, w=w)
            continue
        if c == "AMOUNT-RULED":
            why = amount_problem(g, line, d, v)
            if why:
                fail("I-05", f"AMOUNT-RULED {v} by {w} on {d}: {why}", d=d, v=v, w=w)
        if src == "D":
            if c == "UNSURE":
                unsure[(v, w)].append((d, line["reason"]))
            continue
        if line["reason"].startswith("auto:"):
            k = ("auto", line["line"])
            if k not in wit:
                wit[k] = True
                fail("I-09", f"line {line['line']} {c} is automatic (auto:) and settles nothing", v=v, w=w)
            unsure[(v, w)].append((d, "automatic line"))
            continue
        if c in PROOFS:
            fail("I-05", f"line {line['line']} {c} {v} by {w} on {d}: {g.proof_detail(c, d, v, w)}", d=d, v=v, w=w)
            continue
        key = _wkey(line, row)
        if key not in wit:
            wit[key] = _witness(facts, line, row, g)
        if isinstance(wit[key], tuple):
            # a crank-progress row stopped only by a miner swallow site: name the site itself
            for tok in wit[key][1]:
                sk = ("site", tok)
                if sk not in wit:
                    wit[sk] = True
                    fail("I-05", f"RULED-CHUNK-SPLIT crank-progress rows rest on swallow site {tok}, which is not "
                                 f"break-only with bounty-only effects", d=tok, v=tok)
            fail("I-05", f"line {line['line']} {c} {v} by {w} on {d}: {wit[key][2]}", d=d, v=v, w=w)
        elif wit[key]:
            fail("I-05", f"line {line['line']} {c} {v} by {w} on {d}: {wit[key]}", d=d, v=v, w=w)
        if c == "FINDING":
            fail("I-04", f"FINDING: decision {d} | input {v} | writer {w}: {line['reason']}", d=d, v=v, w=w)
        if c == "UNSURE":
            unsure[(v, w)].append((d, line["reason"]))
    for r in m["R"]:
        # per expanded pattern: one (decision, writer) of a compact line that matches nothing is
        # stale even when the line's other patterns match
        if not g.matched.get(r["pid"]):
            why = ("matches only rows of inputs the D line does not mark reviewed: re-review them"
                   if g.unreviewed.get(r["pid"]) else "matches no live row")
            fail("I-02", f"stale pattern ({why}), line {r['line']}: {r['class']} {r['d']} | {r['v']} | {r['w']}")
    for (v, w), ds in sorted(unsure.items()):
        reasons = sorted({x[1] for x in ds})
        fail("I-10", f"UNSURE {v} by {w}: {len(ds)} rows over {len({x[0] for x in ds})} decisions "
                     f"({'; '.join(reasons)[:200]})", v=v, w=w)
    summary = {"classes": dict(cls), "unsure": {f"{v}\t{w}": sorted({x[0] for x in ds}) for (v, w), ds in unsure.items()}}
    if not quiet:
        lv = Counter(d["level"] for d in facts["decisions"])
        kinds = Counter(d["kind"] for d in facts["decisions"])
        print(f"decisions: {len(live_d)} (word {lv.get('W', 0)}, stored selection {lv.get('S', 0)}, "
              f"amount {lv.get('Q', 0)}; {dict(sorted(kinds.items()))}); inputs: {len(facts['inputs'])}; rows: {len(got)}")
        print("rows by class: " + ", ".join(f"{k}={v}" for k, v in sorted(cls.items())))
        print(f"UNSURE (input, writer) pairs: {len(unsure)}")
    return fails, summary


# classes that must name their input exactly (their witness is a test of one input's writers);
# only SEALED-BEFORE's check reads nothing but the line (KEY-SEPARATED reads the decision's key
# slice and windows)
ROW_FREE = {"KEY-SEPARATED", "SEALED-BEFORE"}
LINE_ONLY = {"SEALED-BEFORE"}


def _wkey(line, row):
    """Cache key of a line's check: per (class, witness, input, writer) for a check that reads only
    the line, else per row (every other check reads the decision)."""
    d, v, w = row
    who = (line["class"], line["witness"])     # by content, so the compact and expanded forms agree
    return who + (v, w) if line["class"] in LINE_ONLY else who + (d, v, w)


def _witness(facts, r, row, g):
    d, v, w = row
    c = r["class"]
    parts = _parts(r["witness"])
    if c in UNCHECKED_RULINGS:
        # a ruling without a check settles only rows it names exactly, and never a key choice
        if r["d"] == "*" or r["d"].startswith("fn:"):
            return f"{c} needs exact decisions"
        if v in g.dec[d].get("selector_inputs", [v]):
            return f"{v} chooses the key, slot or target of {d} (or no selector facts); {c} has no check that covers a key choice"
        return None
    if c in ("KEY-SEPARATED", "SEALED-BEFORE"):
        if "test" not in parts or not test_exists(g.root, parts["test"]):
            return f"witness test missing ({parts.get('test')})"
        if not _TEST_NAME.fullmatch(parts["test"].split("::", 1)[1]):
            return f"witness {parts['test']} is not a test* or invariant* function (a helper is never run as a test)"
    if c == "KEY-SEPARATED":
        why = seal_problem(facts, g, parts, d, v, w)
        if why:
            return why
        return _binding_problem(facts, g, parts["test"], d, v, w) or witness_evidence_problem(facts, g, parts, d, v, w)
    if c == "SEALED-BEFORE":
        why = _binding_problem(facts, g, parts["test"], d, v, w)
        if why:
            return why
        return witness_evidence_problem(facts, g, parts, d, v, w)
    if c == "RULED-OPEN-CRANK":
        if w not in CRANK:
            return f"{w} is not the permissionless crank"
        if v.startswith(("CALLDATA:", "SV:")):
            return f"{v} is the crank's own calldata, caller or gas, which must not select (not ruled by OPEN-CRANK)"
        if "test" in parts:
            return open_crank_exec_problem(facts, g, parts["test"], d, v, w)
        return crank_write_problem(facts, w, v, g.dec[d], g.root)
    if c == "RULED-VRF-COORDINATOR-SWAP":
        fn = g.dec[d]["function"].split("(")[0]
        if v in SWAP_STAKE and fn in SWAP_GOVERNANCE_FNS:
            return None          # vote weight, threshold and stake of any holder
        if w not in SWAP_WRITERS:
            return f"{w} is not on the Admin coordinator-swap path"
        if v.startswith("ADMIN.") or v.startswith(tuple(f"CALLDATA:{x}#" for x in SWAP_WRITERS)):
            # governance state and the swap entries' calldata, only on the swap path's decisions
            path = set().union(*(writer_closure(g.root, x) for x in sorted(SWAP_WRITERS)))
            if fn.split(".")[-1] not in path:
                return f"{d} is not on the coordinator-swap path (propose, vote and what they run)"
            return None
        why = swap_stall_problem(g.root)
        if why:
            return why
        if v in SWAP_REISSUE and w == "ADMIN.vote(uint256,bool)":
            return None
        if v == SWAP_FLAGS[0] and w == "ADMIN.vote(uint256,bool)":
            k = facts.get("write_kinds", {}).get(w, {}).get(v)
            if k and not (k["unknown"] or k["append"] or k["once"] != "0") and not int(k["mask"], 16) & ~SWAP_FLAGS[1]:
                return None
            return f"{w} writes bits of {v} other than the retry bit ({k})"
        if v not in VRF_CONFIG:
            return f"{v} is neither VRF configuration nor Admin governance state"
        if STALL_GUARD not in facts.get("writer_guard_reads", {}).get(w, {}).get(v, []):
            return f"an early exit reading {STALL_GUARD} is not on every path to a write of {v} by {w}"
        return None
    if c == "RULED-NON-VRF-HASH":
        if v != "SV:block.timestamp":
            return f"{v} is not the wall-clock day the affiliate roll hashes"
        fn = parts.get("fn")
        if fn not in NON_VRF_HASH_FNS:
            return f"fn:{fn} is not a ruled non-VRF hash"
        if g.dec[d]["function"].split("(")[0] != fn:
            return f"{d} is not in the ruled roll {fn}"
        stray = sorted({o["function"] for o in facts.get("other_entropy", [])
                        if o["function"].split("(")[0] not in NON_VRF_HASH_FNS})
        if stray:
            return f"other hashes or moduli of ambient values exist: {stray}"
        return None
    if c == "REGISTRY-PERMANENT":
        return g.registry_problem(d, v, w)
    if c == "ANALYSIS-ARTIFACT":
        return artifact_problem(g, r, d, v, w)
    if c == "CALLER-IDENTITY":
        if v != "SV:msg.sender":
            return f"{v} is not the caller"
        mixed = sorted({o["function"] for o in facts.get("other_entropy", []) if o["source"] in ("msg.sender", "tx.origin")})
        if mixed:
            return f"the caller enters a hash or modulo in {mixed}"
        dd = g.dec[d]
        sel_in = dd.get("selector_inputs")
        if not isinstance(sel_in, list):
            return f"no selector facts (selector_inputs) for {d} (fails closed)"
        # guard only: outside the data slice and the key choice; on a store also outside the
        # reviewed stored-value facts (the data slice omits a value picked through a merge)
        vi_ = trusted(dd, "value_inputs") if dd["kind"] == "store" else None
        guard_only = v not in dd.get("data_inputs", [v]) and v not in sel_in \
            and (dd["kind"] != "store" or (isinstance(vi_, list) and v not in vi_))
        if dd["kind"] in ("index", "slot", "target") and not guard_only and v not in sel_in:
            return f"the caller reaches {dd['kind']} decision {d} as data outside its key"
        if dd["kind"] in ("store", "outside-call-arg") and v in dd.get("mixed_inputs", [v]) \
                and not (dd["kind"] == "store" and v in sel_in):
            return f"the caller is mixed with word data in {dd['kind']} decision {d} outside a store keyed by the caller"
        why = mix_problem(dd, v)
        if why:
            return why
        if dd["kind"] == "store" and not guard_only and v not in sel_in:
            # the caller sizing an unkeyed store (a total): only reviewed key and value facts
            # show it reaches no key and no word data
            ki, vm = trusted(dd, "key_inputs"), trusted(dd, "value_mixed")
            if ki is None or vm is None or v in ki or v in vm:
                return f"the caller reaches store decision {d} outside its key, and no reviewed key/value facts show it only sizes the value"
        return None
    if c == "TIME-GATE":
        if v not in TIME_SV:
            return f"{v} is not a block time value"
        stray = sorted({o["function"] for o in facts.get("other_entropy", [])
                        if o["source"].startswith("block.") and o["function"].split("(")[0] not in NON_VRF_HASH_FNS})
        if stray:
            return f"a block value enters a hash or modulo in {stray}"
        dd = g.dec[d]
        if dd["kind"] in ("index", "slot", "target") and (v in dd.get("data_inputs", [v]) or v in dd.get("selector_inputs", [v])):
            return f"{v} reaches the key, slot or target of {d} as data or picks it through a merge"
        if dd["kind"] == "store" and v in dd.get("selector_inputs", [v]):
            return f"{v} chooses the store key of {d} (or no selector facts)"
        return mix_problem(dd, v)
    if c == "FORWARDED":
        # the forwarder's data passes when every forwarded entry's own row on the decision passes
        # the class of its own line (or a proof)
        if w != FORWARDER or v != f"CALLDATA:{FORWARDER}#data":
            return f"{v} by {w} is not the forwarder's payload"
        own = [v2 for v2 in g.dec[d]["inputs"] if v2.startswith("CALLDATA:") and "#" in v2
               and v2[len("CALLDATA:"):].split("#", 1)[0] != FORWARDER]
        if not own:
            return f"no forwarded entry's own row on {d}"
        for v2 in own:
            why = _row_passes(facts, g, (d, v2, v2[len("CALLDATA:"):].split("#", 1)[0]))
            if why:
                return f"the forwarded row {v2} on {d} does not pass: {why}"
        return None
    if c == "REFERRER-KEY":
        return referrer_problem(g, r, v)
    if c in ("RULED-PUBLIC-TERMS", "RULED-DEITY-MENU") and w == FORWARDER and v == f"CALLDATA:{FORWARDER}#data":
        # the forwarder's data passes when a forwarded entry's own row on this decision passes
        # (for PUBLIC-TERMS, every window-pick row and only those)
        dd = g.dec[d]
        own = [v2 for v2 in dd["inputs"] if v2.startswith("CALLDATA:") and "#" in v2
               and v2[len("CALLDATA:"):].split("#", 1)[0] != FORWARDER]
        if c == "RULED-PUBLIC-TERMS":
            own = [v2 for v2 in own if v2[len("CALLDATA:"):].split("#", 1)[1]
                   in PUBLIC_TERMS_PICKS.get(v2[len("CALLDATA:"):].split("#", 1)[0], ())]
        if not own:
            return f"no forwarded entry's own row on {d}"
        for v2 in own:
            w2 = v2[len("CALLDATA:"):].split("#", 1)[0]
            why = _witness(facts, r, (d, v2, w2), g)
            if why is not None:
                return f"the forwarded row {v2} on {d} does not pass {c}: {why}"
        return None
    if c == "RULED-PUBLIC-TERMS":
        if g.dec[d]["function"].split("(")[0] not in PUBLIC_TERMS_FNS:
            return f"{d} is not a published-window-terms decision"
        picks = PUBLIC_TERMS_PICKS.get(w)
        if picks is None or not any(v == f"CALLDATA:{w}#{p_}" for p_ in picks):
            return f"{v} by {w} is not the window pick of a join, upgrade or comp path"
        if len(call_sites(g.root, "CrapsBattleCore._joinableSlot") or []) < 2 or \
                resolve_fn(g.root, "CrapsBattleCore._openWindow") is None:
            return "the join paths no longer pass _joinableSlot, or _openWindow is gone"
        return None
    if c == "RULED-COSMETIC-SEAT":
        dd = g.dec[d]
        fn = dd["function"].split("(")[0]
        if not (fn in COSMETIC_SEAT_FNS or fn == COSMETIC_SEAT_MINT and dd["kind"] in ("store", "index")):
            return f"{d} is not a cosmetic seat-token decision (never consumeSeat or the subscribe path)"
        if v.startswith("CALLDATA:"):
            # the seat transfer, approval or trait entry's own calldata, on that entry's decisions
            entry = v[len("CALLDATA:"):].split("#", 1)[0]
            if fn in COSMETIC_SEAT_FNS and entry.split("(")[0] in COSMETIC_SEAT_ENTRIES and w == entry:
                return None
            return f"{v} by {w} is not a seat transfer, approval or trait entry's own calldata on its decision"
        if v == "SV:msg.sender":
            # the caller on a fresh seat's trait store (traits are cosmetic; the owner store is not)
            if fn == COSMETIC_SEAT_MINT and dd["kind"] == "store" and dd.get("text", "").startswith("_traitWords["):
                return None
            return f"the caller on {d} is not the minted seat's trait store"
        if v not in COSMETIC_SEAT_INPUTS:
            return f"{v} is not seat-token serial, owner, approval or trait storage"
        return None
    if c == "RULED-DEITY-MENU":
        if g.dec[d]["function"].split("(")[0] not in DEITY_MENU_FNS:
            return f"{d} is not a deity menu decision"
        if w != DEITY_MENU_WRITER:
            return f"{w} is not the deity's boon issue ({DEITY_MENU_WRITER})"
        if not (v.startswith(f"CALLDATA:{DEITY_MENU_WRITER}#") or not v.startswith(("CALLDATA:", "SV:"))):
            return f"{v} is neither the issue's calldata nor storage it writes"
        return None
    if c == "ACCOUNT-KEY":
        return account_key_problem(g, r, d, v, w)
    if c == "RULED-GIFT" and parts.get("form") == "gnrus":
        if r["d"] == "*" or r["d"].startswith("fn:"):
            return "RULED-GIFT needs exact decisions"
        return gnrus_gift_problem(facts, g, parts, d, v, w)
    if c == "RULED-GIFT":
        if r["d"] == "*" or r["d"].startswith("fn:"):
            return "RULED-GIFT needs exact decisions"
        if w not in GIFT_ENTRIES or not any(v == f"CALLDATA:{w}#{p_}" for p_ in sorted(GIFT_ENTRIES[w])):
            return f"{v} by {w} is not a gift entry's account or amount (by that entry)"
        if g.dec[d]["function"].split("(")[0].split(".")[-1] not in writer_closure(g.root, w):
            return f"{d} is not on the gift entry {w}'s path (writer_closure)"
        ref = parts.get("test")
        if not ref or not test_exists(g.root, ref):
            return f"witness test missing ({ref})"
        if not _TEST_NAME.fullmatch(ref.split("::", 1)[1]):
            return f"witness {ref} is not a test* or invariant* function"
        return _binding_problem(facts, g, ref, d, v, w) or witness_evidence_problem(facts, g, parts, d, v, w)
    if c == "RULED-CHUNK-SPLIT":
        dd = g.dec[d]
        gas = v == "SV:gasleft" or (v.endswith("#gasMultiplierBps") and w in CRANK) or \
            (v == f"CALLDATA:{FORWARDER}#data" and w == FORWARDER)
        if not gas:
            return chunk_progress_problem(facts, g, r, dd, v)
        # the crank's gas may only move where a chunk stops: the decision must be in the crank's
        # closure, gas must reach it only through break-only chunk conditions (never through the
        # meter's data or another branch), and the determinism witness must show stops there
        if trusted(dd, "crank_reach") is not True:
            return f"{d} is not in the crank's call closure (or no reviewed crank_reach facts): gas there is not chunk timing"
        if v in dd.get("selector_inputs", [v]):
            return f"gas ({v}) chooses the key, slot or target of {d} (or no selector facts)"
        why = mix_problem(dd, v)
        if why:
            return why
        if not gas_pins_ok(g.root):
            return "a gas read is not pinned by scripts/lib/check_gas_meter.py"
        return chunk_progress_problem(facts, g, r, dd, v, gas=True)
    if c == "RULED-EXTERNAL-DEPENDENCY":
        if w != "ANY.outside-contract-state":
            return f"{w} is not outside-contract state"
        dd = g.dec[d]
        if dd["kind"] in ("index", "slot"):
            return f"decision {d} is an index"
        if dd["kind"] == "target" and (v in dd.get("data_inputs", [v]) or v in dd.get("selector_inputs", [v])):
            return f"outside state reaches the call target of {d} as data or picks it through a merge"
        if dd["kind"] == "store" and v in dd.get("selector_inputs", [v]):
            return f"outside state chooses the store key of {d} (or no selector facts)"
        return mix_problem(dd, v)
    return None


CRANK_AMBIENT = ("SV:msg.sender", "SV:tx.origin", "SV:gasleft", "SV:msg.value")


# writes the crank makes on paths where its caller is a by-design leaf, split out of
# write_leaves by the analysis (same shape: {crank entry: {variable: {key, value, control,
# chunk}}}); the caller is accepted as a leaf only inside these entries
CALLER_SPLITS = {
    # RULED-MIDDAY-CREDIT (user ruling 12-14, "the whole credit for donation system"): a miner
    # holding donated midday credit opens the midday request when it chooses; the writes reachable
    # only from the RequestMidday target requestMinerRng_g4954 may take the caller. Required.
    "midday_writes": ("RULED-MIDDAY-CREDIT", True),
    # the miner's own bounty: writes whose caller leaf enters only through
    # `_walletIdOf(msg.sender)` -> the creditFlip_g317(minerId, reward) call in GameMiner._mineFlip
    # and what that credit writes. Optional (absent: the analysis has not split them, and they stay
    # in write_leaves where the caller fails); present but not credited fails closed.
    "bounty_writes": ("the miner's bounty account", False),
}


# USER 11-04: the crank's gas or multiplier "may only move chunk boundaries or make it revert,
# never make a failure policy commit". Leaves of conditions whose arm reverts the whole crank call
# (the analysis's `abort` leaf kind, isolated frames excluded) may therefore be the crank's gas or
# its gasMultiplierBps; credited only when ABORT_FIELD is in CREDIT_FIELDS
ABORT_FIELD = "abort_leaves"
ABORT_RULING = "USER 11-04 (gas may only move chunk boundaries or make the crank revert)"
# the reviewed per-write gas routes (rng_flow gas_routes: {"<view>:<crank entry>": {variable: [kinds]}},
# view main / midday / bounty): how the crank's gas or multiplier reaches each write. Policy
# (coordinator 12-15): meter and subwork (less of the same work) only on execution-form evidence;
# a bounded call or the midday read (admitted refusal / deferral) only once that route's gas-sweep
# proof has landed (GAS_ROUTE_PROOFS: on only for sweep-proved routes), or when a user ruling
# covers it (GAS_ROUTE_RULED, with its citation); none, an unnamed bounded route or any other kind:
# refused. A write whose gas route is missing fails closed.
GAS_ROUTES_FIELD = "gas_routes"
# USER policy switches: "bounty-route" credits the bounty route (the miner's consumed gas sizing its
# reward) where the facts route the bounty's gas; "midday-caller-hops" lets the caller of a midday entry
# (RequestMidday's own writes) reach other writes through hops (the downstream reads of the midday
# state); "purchase-timeout-guard" takes the purchase-timeout guard leaves (PURCHASE_TIMEOUT_LEAVES, the
# liveness guard's control on the in-window selector path) out of the copied-leaf question. A switch
# counts as on only when it is set AND carries the citation of the USER ruling that turned it on
# (POLICY_CITATIONS == POLICY_RULINGS); an empty or wrong citation refuses. The USER 11-04 gas rule
# still binds every other write.
BOUNTY_MIDDAY_RULING = "bounty-and-midday-caller-outcomes-ruling-2026-12-16"   # USER 12-16: "yes bounty and
#   mid day caller having different outcomes based on gas or whatever is fine"
PURCHASE_DEADLINE_RULING = "purchase-deadline-voiding-ruling-2026-12-16"   # USER 12-16: "ok yeah I don't
#   care about boxes or degenerette at the deadline stuff"
POLICY_RULINGS = {"bounty-route": BOUNTY_MIDDAY_RULING, "midday-caller-hops": BOUNTY_MIDDAY_RULING,
                  "purchase-timeout-guard": PURCHASE_DEADLINE_RULING}
POLICY_SWITCHES = {"bounty-route": True, "midday-caller-hops": True, "purchase-timeout-guard": True}
POLICY_CITATIONS = {"bounty-route": BOUNTY_MIDDAY_RULING, "midday-caller-hops": BOUNTY_MIDDAY_RULING,
                    "purchase-timeout-guard": PURCHASE_DEADLINE_RULING}


# the bounty credit's stake writes (GameMiner's bounty arm -> creditFlip_g317 -> _addFlipStake for the
# miner's own id): under bounty-route (USER 12-16, "the gas-sized miner bounty, including its stake and
# claim writes") the caller may key them, also where other writes read them downstream
BOUNTY_STAKE_VARS = ("COINFLIP.coinflipStakeRing", "COINFLIP.coinflipStakeOverflow")


def _bounty_stake_entry(facts, w, f_, x) -> bool:
    """x's entry in split field f_ of crank w is the bounty credit's stake write: x is a Coinflip stake
    variable, and the entry is a bounty_writes entry (the miner's own bounty account) or a midday_writes
    entry whose reviewed gas route is the bounty (the bounty paid inside a midday call); bounty-route on.
    Never a main-view (write_leaves) entry, never another variable."""
    if x not in BOUNTY_STAKE_VARS or not _policy_on("bounty-route"):
        return False
    if f_ == "bounty_writes":
        return True
    if f_ == "midday_writes":
        routes = trusted(facts, GAS_ROUTES_FIELD)
        kinds = (routes.get(f"midday:{w}") or {}).get(x) if isinstance(routes, dict) else None
        return isinstance(kinds, list) and "bounty" in kinds
    return False


def _policy_on(name) -> bool:
    """A policy switch that is set and, where a USER ruling is required, cites exactly that ruling."""
    if POLICY_SWITCHES.get(name) is not True:
        return False
    want = POLICY_RULINGS.get(name)
    if want is None:
        return False
    cite = POLICY_CITATIONS.get(name)
    return isinstance(cite, str) and cite.strip() == want
PURCHASE_TIMEOUT_LEAVES = ("GAME.prizePoolsPacked", "GAME.dailyComplete", "GAME.lastDailyCompletedAt")
# keyed by the facts' own route names: `midday`, `bounded:<name>` (vrf-topup, afking-pull,
# yield-steth-read, or Contract.function:line(helper) for a route the sweep agent proves per line;
# a name not listed here is off)
# ON: sweep-proved at sampled points (test/fuzz/GasRouteSweep*.t.sol; review 8c "Recheck": no admitted gas
# point commits a failure policy, positive controls fail; sampling: the grid step exceeds the dense window
# above about 2M gas, terminal above about 0.2M)
GAS_ROUTE_PROOFS = {
    "bounded:vrf-topup": True,
    "deferral:yield-steth-read": True,
    "bounded:afking-pull": True,
    "bounded:GNRUS._redeemTo:390": True,
    "bounded:GNRUS._redeemTo:400": True,
    "bounded:DegenerusGameGameOverModule._handleGameOverAdvance:413(_terminalDrainBatch)": True,
    "bounded:DegenerusGameGameOverModule._terminalDrainBatch:507": True,
    # OFF:
    # the sweep digest covers only the mid-day request's own writes, not the other writes the route reaches
    "midday": False,
    # the sweep cannot tell a refused terminal request from an accepted one (same tallies)
    "bounded:DegenerusGameGameOverModule._requestTerminalRng:441(_boundedVrfRequest)": False,
    # the pre-swap drain is never reached by the sweep fixture
    "bounded:DegenerusGameGameOverModule._handleGameOverAdvance:377(_terminalDrainBatch)": False,
    # the final sweep's stETH read: the drain-read ruling covers :560, not this one (a zero read here strands
    # the stETH); off until its own sweep proof
    "bounded:DegenerusGameGameOverModule._handleFinalSweep:761(_boundedStethBalance)": False,
    # not swept:
    "bounded:CrapsBattleCore._seatBody:1571": False,
    "bounded:DegenerusGameStorage._refillVrfNative:1198(_vrfNativeBalance)": False,
    "bounded:DegenerusGameStorage._refillVrfNative:1203(_vrfYieldSurplus)": False,
    "bounded:DegenerusGameStorage._topUpVrfNative:1236": False,
    "bounded:BoundedCall.callValueRemaining:44": False,
    "bounded:DegenerusGameRngModule.requestDailyRng_g8190:60(_requestVrfWord)": False,
    "bounded:DegenerusGameRngModule.retryRng:71(_requestVrfWord)": False,
    "bounded:sDGNRS._payGameOverValue:1141": False,
}
# kinds the policy takes as they are: a bounded call whose every failing path re-raises passes the
# gas through (the write keeps its module's own routes); chunk (a failed pass rolled back, the prefix
# kept) is less of the same work, like meter and subwork (execution form only); bounty (the miner's
# consumed gas behind unpaidAttemptGas) is judged by the bounty ruling, not here
GAS_ROUTE_PASS = ("bounded:reraise",)
GAS_ROUTE_EXEC = ("meter", "subwork", "chunk")
# ruled routes: accepted by a user ruling, each with its citation (the ruling's memory record and the
# tripwire test that would catch the assumption breaking); an empty or partial citation refuses
GAS_ROUTE_RULED = {
    "bounded:DegenerusGameGameOverModule._handleGameOverDrain:560(_boundedStethBalance)":
        ("steth-read-zero-fallback-ok-2026-12-15", "ForkDependencyEntryGas"),
}
_ROUTE_VIEW = {None: "main", "midday_writes": "midday", "bounty_writes": "bounty"}


def gas_route_problem(facts, w, f_, x, exec_form):
    """None when the crank's gas may reach x's write (in entry field f_ of crank w) by the reviewed
    gas_routes under the route policy above; else why not. Fails closed."""
    routes = trusted(facts, GAS_ROUTES_FIELD)
    if not isinstance(routes, dict):
        return "no reviewed gas_routes facts (fails closed)"
    kinds = (routes.get(f"{_ROUTE_VIEW.get(f_, '?')}:{w}") or {}).get(x)
    if not isinstance(kinds, list) or not kinds:
        return f"no gas route for {x} (fails closed)"
    for k in kinds:
        if k in GAS_ROUTE_PASS:
            continue
        if k == "bounty":
            if _policy_on("bounty-route"):
                continue
            return f"gas reaches {x} by the bounty route: judged by the bounty ruling (caller-keyed bounty entry only)"
        if k in GAS_ROUTE_EXEC:
            if not exec_form:
                return f"gas reaches {x} by the {k} route: creditable only by execution-form evidence"
        elif k in GAS_ROUTE_RULED:
            cite = GAS_ROUTE_RULED[k]
            if not (isinstance(cite, tuple) and len(cite) == 2 and all(isinstance(c_, str) and c_.strip() for c_ in cite)):
                return f"gas reaches {x} by the ruled {k} route, whose ruling citation is missing"
        elif k == "midday" or k.startswith(("bounded:", "deferral:")):
            if GAS_ROUTE_PROOFS.get(k) is not True:
                return f"gas reaches {x} by the {k} route, whose gas-sweep proof has not landed (GAS_ROUTE_PROOFS)"
        else:
            return f"gas reaches {x} by the {k} route (none, an unnamed bounded call or unknown): refused"
    return None
_PAYABLE: dict = {}


def crank_payable(root, w):
    """False when every contract a deployment profile deploys at the crank entry's key declares the
    entry without `payable` in its source signature (so its msg.value is always 0), True when one
    declares it payable, None when the entry cannot be resolved in some deployed contract."""
    k_ = (str(root), w)
    if k_ not in _PAYABLE:
        m_ = re.fullmatch(r"(\w+)\.(\w+)\((.*)\)", w)
        cs = sorted(_module_map(root).get(m_.group(1), ())) if m_ else []
        res = None
        if cs:
            fs = [resolve_fn(root, f"{c}.{m_.group(2)}({m_.group(3)})") for c in cs]
            if all(f is not None and f.vis in ("external", "public") for f in fs):
                res = any(re.search(r"\bpayable\b", f.head.split("returns")[0]) for f in fs)
        _PAYABLE[k_] = res
    return _PAYABLE[k_]


# the midday credit ledger: the one midday write whose key and value may take the caller
MIDDAY_CREDIT = "GAME.middayRngCredit"


# phase facts (rng_flow): a decision's action_phases (on the decision; or the top-level decision_phases
# {decision id: [...]}: the phases of the miner actions whose passes reach it),
# var_writer_phases {var: [phases of the crank actions that write it]} (or keyed per crank entry
# first); phases IN_WINDOW (between a request and _rngComplete), PRE_REQUEST, AT_REQUEST, TERMINAL
PHASE_FIELDS = ("action_phases", "decision_phases", "var_writer_phases")
FROZEN_PHASES = frozenset({"PRE_REQUEST", "AT_REQUEST"})
# in-session window facts: the lock, the session, the callback, and the consumer stages that run while a
# session's word is being consumed (STAGE_0 = blocked and STAGE_7 = complete are not in-session)
IN_SESSION_FACTS = frozenset({"LOCK_ON", "SESSION_ON", "CALLBACK"} | {f"STAGE_{i}" for i in range(1, 7)})


def _in_session_decision(dd):
    """The decision judges THIS session's word (8b G1): reached only from IN_WINDOW miner actions, a
    word-level decision whose KEY or VALUE inputs (the reviewed key_inputs / value_inputs) hold the
    session word GAME.rngWordCurrent (a decision picked by a stored word, with the session word only as
    a guard, does not qualify), and every one of whose windows carries an in-session fact. Missing or
    uncredited fields: False."""
    if not isinstance(dd, dict):
        return False
    ph = trusted(dd, "action_phases")
    if not isinstance(ph, list) or set(ph) != {"IN_WINDOW"} or dd.get("level") != "W":
        return False
    ki, vi = trusted(dd, "key_inputs"), trusted(dd, "value_inputs")
    if not isinstance(ki, list) or not isinstance(vi, list) or not SESSION_WORD & (set(ki) | set(vi)):
        return False
    wins = dd.get("windows")
    return isinstance(wins, list) and bool(wins) and all(set(str(x).split(",")) & IN_SESSION_FACTS for x in wins)


def _frozen_at_request(facts, w, dd):
    """The crank-written variables a decision reached only from IN_WINDOW miner actions may treat as
    frozen at its request: every crank writer of the variable runs PRE_REQUEST or AT_REQUEST and no
    player writes it outside the crank (player writes stay judged by their own freeze rows). Empty
    (the closure stays strict) for a decision reachable from any other phase (a PRE_REQUEST settle
    whose window spans out-of-window actions, TERMINAL) and when a phase fact is missing, not
    reviewed or unknown."""
    if not isinstance(dd, dict):
        return frozenset()
    vp = trusted(facts, "var_writer_phases")
    if not isinstance(vp, dict):
        return frozenset()
    # the decision must judge THIS session's word (8b G1, _in_session_decision): a stored selection judged
    # in a later window, or a function a player entry also runs outside any session, stays strict
    if not _in_session_decision(dd):
        return frozenset()
    per = vp.get(w) if isinstance(vp.get(w), dict) else vp
    noc, inp = facts.get("nocrank_writes", {}), facts.get("inputs", {})
    out = set()
    for x, phs in per.items():
        if not isinstance(phs, list) or not phs or not set(phs) <= FROZEN_PHASES:
            continue
        if any(x2 not in CRANK and x in noc.get(x2, [x]) for x2 in (inp.get(x, {}) or {}).get("player", [])):
            continue                  # player-writable: not frozen by the crank's phases
        out.add(x)
    return frozenset(out)


def crank_write_problem(facts, w, v, dd=None, root=ROOT, gas_ok=False):
    """None when the reviewed write facts (write_leaves[w][x] = {"key": [..], "value": [..],
    "control": [..], "chunk": [..]}) show the crank's writes of v take neither the crank's caller,
    its gas, its value nor any crank entry's calldata into their key, value or controlling
    conditions, followed to a fixpoint through every storage leaf the crank itself writes; a leaf a
    player writes outside the crank must be one of the decision's own inputs (its rows are then
    judged on their own). The ruling covers who calls first, not what the caller chooses, with two
    split-out exceptions (CALLER_SPLITS): the writes in the reviewed midday_writes
    (RULED-MIDDAY-CREDIT: the midday request a miner opens with donated credit) and in the
    reviewed bounty_writes (the miner's own bounty account) may take the caller, and only the
    caller, as a leaf: in a midday entry only as a control leaf (the request opening), plus key and
    value on the credit ledger MIDDAY_CREDIT; in a bounty entry as key, value or control (the
    miner's own stake writes come only through bounty_writes). Both hold only for the row's own
    write (v), never through a hop into another write: a write that reads a midday- or
    bounty-written variable whose entry carries the caller fails on the caller (6b item 5); the
    caller anywhere else still fails. Under USER 11-04 the crank's gas
    and gasMultiplierBps are accepted as `abort` leaves (conditions whose arm reverts the whole
    crank call), when the reviewed abort leaves are credited (ABORT_FIELD); every other abort leaf
    keeps the usual rules. SV:msg.value is dropped only for a crank entry whose source declares it
    without `payable` in every deployed contract (crank_payable; its value is then always 0, and a
    callee's msg.value is what the protocol sends, whose sources are leaves of their own); an
    entry that cannot be resolved keeps it. The bounty ruling (coordinator 12-15): inside a
    credited bounty_writes entry keyed by the caller (SV:msg.sender among its key leaves: the
    miner's own wallet id), the crank's gas and multiplier are accepted as key and value leaves,
    the miner's own bounty accounting (the reward follows the gas and picks the stake page or
    lane); never in a control leaf there, never in any other write. gas_ok (the execution form,
    open_crank_exec_problem) accepts the gas and multiplier anywhere, since the determinism
    witness then shows the write. A crank-written variable is followed through
    whichever of write_leaves and the splits holds it. Fails closed when a field is absent
    (midday_writes is required), unknown, not reviewed, or lacks the control leaves."""
    wl = facts.get("write_leaves") if "write_leaves" in CREDIT_FIELDS else None
    mine = wl.get(w) if isinstance(wl, dict) and isinstance(wl.get(w), dict) else None
    if mine is None:
        return f"no reviewed write facts (write_leaves) for {v} by the crank {w}"
    splits = {}
    for f_, (why_, required) in CALLER_SPLITS.items():
        if f_ not in facts and not required:
            continue
        sp = trusted(facts, f_)
        if not isinstance(sp, dict) or not isinstance(sp.get(w, {}), dict):
            return (f"no reviewed {f_} facts ({why_}): the crank's writes split out of write_leaves cannot be "
                    "followed (fails closed)")
        splits[f_] = sp.get(w, {})
    # leaves that reach a write only through a chunk condition (the miner's break-only failure
    # branches, the meter's admission checks) move only where a chunk stops: the crank's gas may
    # do that (owner ruling), so they are exempt from the ambient check while the miner's sites
    # are reviewed break-only with bounty-only effects; otherwise they count as control leaves
    chunk_ok = miner_sites_problem(facts, root) is None
    abort_ok = ABORT_FIELD in CREDIT_FIELDS
    gas_leaves = {"SV:gasleft"} | {f"CALLDATA:{c}#gasMultiplierBps" for c in CRANK}
    payable = crank_payable(root, w)
    seen, todo, leaves, chunk, caller_ok = set(), [(v, False)], set(), set(), {}
    # frozen at request (request phases): the closure still judges gas and the caller on every crank
    # write (USER 11-04 holds whenever it runs), but a leaf reached only through a variable frozen
    # at the decision's request is no copy into the decision (the copied-leaf question only)
    frozen = _frozen_at_request(facts, w, dd)
    copied, copied_kinds = set(), defaultdict(set)
    while todo:
        x, fz = todo.pop()
        fz = fz or x in frozen
        if (x, fz) in seen or (x, False) in seen:
            continue
        seen.add((x, fz))
        entries = [(e, None) for e in [mine.get(x)] if x in mine] + \
            [(sp[x], f_) for f_, sp in splits.items() if x in sp]
        if not entries:
            if x == v:
                return f"no reviewed write facts with key, value and control leaves for {x} by the crank {w}"
            continue                  # storage the crank does not write: a leaf, not a hop
        for e, f_ in entries:
            if not isinstance(e, dict) or not all(isinstance(e.get(k_), list) for k_ in ("key", "value", "control")):
                return f"no reviewed write facts with key, value and control leaves for {x} by the crank {w}"
            ch = e.get("chunk", [])
            ab = e.get("abort", [])
            if not isinstance(ch, list) or not isinstance(ab, list):
                return f"no reviewed chunk or abort leaves for {x} by the crank {w}"
            kvc = e["key"] + e["value"] + e["control"]
            for kind_, ys_ in (("key", e["key"]), ("value", e["value"]), ("control", e["control"]), ("chunk", ch),
                               ("abort", ab)):
                if not fz:
                    for y_ in ys_:
                        copied_kinds[y_].add(kind_)
            for y in kvc + ch + ab:
                # a leaf also listed as an abort leaf is judged as one unless it is the crank's gas
                # (the ruled abort leaves): chunk-only means in no other kind (7b-4)
                in_chunk = chunk_ok and y in ch and y not in kvc and (y not in ab or y in gas_leaves)
                in_abort = abort_ok and y in gas_leaves and y in ab and y not in kvc
                hop_ok = x == v or (f_ == "midday_writes" and _policy_on("midday-caller-hops"))
                if y == "SV:msg.sender" and f_ is not None and not in_chunk and hop_ok and (
                        f_ == "bounty_writes" or x == MIDDAY_CREDIT or (y in e["control"] and y not in e["key"] + e["value"])):
                    caller_ok.setdefault(y, set()).add(f_)       # the caller inside the row's own split entry
                elif y == "SV:msg.sender" and not in_chunk and _bounty_stake_entry(facts, w, f_, x):
                    caller_ok.setdefault(y, set()).add("bounty-stake")  # USER 12-16: the bounty credit's own stake
                elif y == "SV:msg.value" and payable is False:
                    pass                                         # a non-payable entry's value is 0
                elif in_abort and not in_chunk:
                    caller_ok.setdefault(y, set()).add("abort")  # gas that only reverts the call
                elif y in gas_leaves and gas_route_problem(facts, w, f_, x, gas_ok) is None:
                    caller_ok.setdefault(y, set()).add("route")  # a reviewed gas route the policy credits
                elif y in gas_leaves and f_ == "bounty_writes" and x == v and "SV:msg.sender" in e["key"] \
                        and y in e["key"] + e["value"] and y not in e["control"]:
                    caller_ok.setdefault(y, set()).add("bounty")  # the bounty ruling: the miner's own reward
                else:
                    (chunk if in_chunk else leaves).add(y)
                if not fz:
                    copied.add(y)
                if not y.startswith(("SV:", "CALLDATA:")):
                    todo.append((y, fz))
    bad = sorted({y for y in leaves if y in CRANK_AMBIENT or any(y.startswith(f"CALLDATA:{c}") for c in CRANK)})
    if bad:
        why_ = (" (the caller is accepted only on writes in " + " and ".join(
            f"{f_} ({CALLER_SPLITS[f_][0]})" for f_ in CALLER_SPLITS) + ")") if "SV:msg.sender" in bad else ""
        if gas_leaves & set(bad):
            why_ += f" (gas is accepted only as an abort leaf, {ABORT_RULING}{'' if abort_ok else '; abort leaves not credited'})"
        if "SV:msg.value" in bad:
            why_ += (" (msg.value is dropped only for a crank entry whose source is not payable: "
                     f"{'payable' if payable else 'not resolved'})")
        return (f"the crank's write of {v} takes {bad[:3]} into its key, value or condition (through the crank's own "
                f"writes){why_}")
    ins = set((dd or {}).get("inputs", []))
    excused = set()
    if _policy_on("purchase-timeout-guard"):
        # only as the liveness guard's control on an in-window decision's selector path (8b G7): the
        # reviewed in_window_guard_leaves list the leaf, the decision is reached only in-window, and the
        # leaf reaches the write only as a control leaf (never key, value or chunk)
        gl = trusted(facts, "in_window_guard_leaves")
        sel_ = trusted(facts, "selection_storage")
        if isinstance(gl, dict) and isinstance(sel_, (list, dict)) and _in_session_decision(dd):
            # the liveness guard's own control use on the selector path: a listed guard leaf the miner's
            # selection reads (selection_storage), reaching the write only as control (8b G7)
            excused = {y for y in PURCHASE_TIMEOUT_LEAVES if y in gl and y in sel_
                       and copied_kinds.get(y, set()) <= {"control"}}
    stray = sorted(y for y in copied - {v} - excused if not y.startswith(("SV:", "CALLDATA:"))
                   and any(x2 not in CRANK and y in facts.get("nocrank_writes", {}).get(x2, [y])
                           for x2 in facts.get("inputs", {}).get(y, {}).get("player", []))
                   and y not in ins)
    if stray:
        return f"the crank copies {stray[:3]}, which players write outside the crank, into {v}, and the decision does not list them"
    return None


# MineFlipDeterminism variant kinds whose crank calls vary gas, multiplier, miner, entry or order
# (min-gas 1, min-plus 2, random 3, miners 4; their terminal runs 101-104); never the reference
# (0), a control under other words (200 + kind) or another kind
GAS_VARIANTS = frozenset({1, 2, 3, 4, 101, 102, 103, 104})
_LAYOUTS: dict = {}


def _default_contracts(root, key):
    """The contracts the default deployment profile deploys at key (rng_gates.default_profile_text),
    else [key]."""
    text = rng_gates.default_profile_text(root)
    return sorted({m_.group(2) for m_ in re.finditer(r'"key":\s*"(\w+)",\s*"contract":\s*"(\w+)",\s*"aliases":\s*\[([^\]]*)\]', text)
                   if key == m_.group(1) or f'"{key}"' in m_.group(3)}) or [key]


def storage_vars(root, key, slot_hex, mask="-"):
    """The `KEY.variable`s a write marker's root slot shows written: storage_var's single variable,
    or, for a packed slot (several variables share it) with a recorded changed-byte mask (the
    corroborating SSTOREs' old ^ new), every variable of the slot whose bytes the mask touches
    (7b-7). Empty when neither attributes it."""
    one = storage_var(root, key, slot_hex)
    if one:
        return {one}
    try:
        s_, m_ = int(str(slot_hex), 16), int(str(mask), 16)
    except ValueError:
        return set()
    out = set()
    for c in _default_contracts(root, key) + [None]:
        rows = _layout_rows(root, c) if c else rng_gates.namespaced_rows(root, key)
        for r in rows or []:
            try:
                base, off, size = int(r["slot"]), int(r.get("offset", 0)), int(r.get("bytes", 32))
            except (KeyError, TypeError, ValueError):
                continue
            if r.get("encoding", "inplace") == "inplace" and base == s_ and size < 32 \
                    and m_ >> (8 * off) & ((1 << (8 * size)) - 1):
                out.add(f"{key}.{r['label']}")
    return out


def _layout_rows(root, c):
    """The golden layout rows of contract c, else its solc layout in scripts/layout/extra/ while the
    sources it pins are unchanged (rng_gates.extra_layout_rows), else None."""
    p = Path(root) / "scripts" / "layout" / "golden" / f"{c}.json"
    k_ = str(p)
    if k_ not in _LAYOUTS:
        try:
            _LAYOUTS[k_] = json.loads(p.read_text())
        except (OSError, ValueError):
            _LAYOUTS[k_] = rng_gates.extra_layout_rows(root, c)
    return _LAYOUTS[k_]


def storage_var(root, key, slot_hex):
    """`KEY.variable` of the root slot a write marker names, from the golden storage layout of the
    contract the default deployment profile deploys at key (scripts/layout/golden/<contract>.json):
    a plain variable whose slots hold it (structs and fixed arrays span theirs), a mapping's
    declared slot, a dynamic array's length slot or a data slot keccak(slot) + i (i < 2^32). None
    when no layout or no single variable holds it (an ERC-7201 namespaced root has no layout row:
    it fails closed; a packed slot: storage_vars)."""
    try:
        s_ = int(str(slot_hex), 16)
    except ValueError:
        return None
    names = set()
    for c in _default_contracts(root, key) + [None]:
        # the contract's golden layout, then the key's ERC-7201 namespace (solc's layout, bound to
        # the source's root constant and struct definitions)
        rows = _layout_rows(root, c) if c else rng_gates.namespaced_rows(root, key)
        if not isinstance(rows, list):
            continue
        for r in rows:
            try:
                base, size, enc = int(r["slot"]), int(r.get("bytes", 32)), r.get("encoding", "inplace")
            except (KeyError, TypeError, ValueError):
                continue
            span = max(1, -(-size // 32)) if enc == "inplace" else 1
            hit = base <= s_ < base + span
            if not hit and (enc == "dynamic_array" or "[]" in str(r.get("typeLabel", ""))):
                for b_ in range(base, base + span):
                    d0 = int.from_bytes(rng_gates.keccak(b_.to_bytes(32, "big")), "big")
                    hit = hit or 0 <= s_ - d0 < (1 << 32)
            if hit:
                names.add(f"{key}.{r['label']}")
    return names.pop() if len(names) == 1 else None


def open_crank_exec_problem(facts, g, ref, d, v, w):
    """RULED-OPEN-CRANK, execution form (`test:` a CHUNK_WITNESSES test): the crank's write of v
    passes when (1) its write facts (crank_write_problem with gas_ok) carry no problem leaf except
    the crank's gas or multiplier (any kind), the caller inside midday_writes or bounty_writes,
    msg.value on a non-payable entry, and player inputs the hop rules handle; and (2) the
    witness's evidence for this tree (chunk_evidence_for) has a matched variant of a gas-varying
    kind (GAS_VARIANTS: min-gas, min-plus, random, miners and their terminal runs; never the
    reference or a control) whose `rng-chunk-wrote` markers name a root slot that storage_var
    attributes to v, and the same for every crank-written variable v's write reaches whose own
    leaves carry gas (_gas_hops): the determinism assertion then covers those variables' final
    storage across gas, miners, entries and order. The markers count only when the trace
    corroborates them (chunk_variants: a traced SSTORE of that slot in a kept mined crank call of
    the variant, the mapping chain reaching it, after the variant's last crank call). Gas
    acceptance in any leaf kind here is the coordinator's decision (round 18b), on that
    corroborated, per-hop evidence. Fails closed."""
    why = crank_write_problem(facts, w, v, g.dec[d], g.root, gas_ok=True)
    if why:
        return why
    rel, _, fn = ref.partition("::")
    pairs = {c_ for f_, c_ in CHUNK_WITNESSES if f_ == rel}
    if not pairs or not test_exists(g.root, ref) or not _TEST_NAME.fullmatch(fn):
        return f"the line does not name a determinism witness test ({sorted(f_ for f_, _c in CHUNK_WITNESSES)})"
    home = [c for c, x in _test_model(g.root).items() if x[2] == rel and fn in x[1]]
    if not pairs & set(home):
        return f"{ref} is not a test of {sorted(pairs)}"
    ev = chunk_evidence_for(g, ref)
    written = set()
    # the kind is the test's own label: a gas-varying variant counts only when its crank calls'
    # choices (caller, gas limit, calldata, entry) differ from a matched reference run's (p03 d)
    refs = [var for var in (ev or {}).get("variants", [])
            if isinstance(var, dict) and var.get("matched") is True and var.get("variant") == 0
            and isinstance(var.get("choices"), list) and var["choices"]]
    for var in (ev or {}).get("variants", []):
        if not isinstance(var, dict) or var.get("matched") is not True or var.get("variant") not in GAS_VARIANTS:
            continue
        if not _varies_from_reference(var, refs):
            continue
        for wr in var.get("wrote") or []:
            keys, slot, mask = wr[0], wr[1], (wr[2] if len(wr) > 2 else "-")
            for k in keys or []:
                written |= storage_vars(g.root, k, slot, mask)
    hops = _gas_hops(facts, w, v)
    need = {v} | {x for x in hops if "#transient:" not in x}
    # transient storage ends with the call: its effect on final storage is only through the persistent
    # crank writes that list it, each of which needs its own marker (8b G6)
    for t_ in (x for x in hops if x != v and "#transient:" in x):
        for fl in [facts.get("write_leaves") or {}] + [facts.get(f_) or {} for f_ in CALLER_SPLITS]:
            for x, e in ((fl.get(w) or {}) if isinstance(fl, dict) else {}).items():
                if isinstance(e, dict) and "#transient:" not in x and any(
                        t_ in (e.get(k_) or []) for k_ in ("key", "value", "control", "chunk", "abort")):
                    need.add(x)
    for x in [v] + sorted(need - {v}):
        if x not in written:
            return (f"no matched gas-varying variant of {ref} (kinds {sorted(GAS_VARIANTS)}) shows a crank call writing "
                    f"{x}" + (f", a write {v} copies whose leaves carry gas" if x != v else "") + " (rng-chunk-wrote, "
                    f"corroborated by a traced SSTORE: only {rng_gates.CORROBORATION_PREFIX}* tests are traced at -vvvvv)")
    return None




def _mined_stops(var):
    """The stop of each mined crank call of a variant (a minerAction() view call is no stop)."""
    return [(c_.get("stop"), c_.get("broke"), c_.get("unfinished")) for c_ in var.get("calls") or []
            if isinstance(c_, dict) and c_.get("mined") is True]


def _varies_from_reference(var, refs):
    """A matched gas-varying variant really varies against a matched reference run of the same test
    (p03d, 8b G5): its crank calls' choices (caller, gas limit, calldata, entry) are recorded and differ,
    AND either a mined call inside the common prefix of mined calls stops differently from the
    reference's, or it has an unfinished stop the reference never had, or (the miners kinds 4 and 104)
    it runs with another set of callers. A gas limit alone proves nothing (it may bind nothing).
    A gas limit off by one, or an extra view call, is no variation."""
    ch_ = var.get("choices")
    if not isinstance(ch_, list) or not ch_ or not refs \
            or any(not isinstance(c_, list) or len(c_) < 4 or c_[1] is None for c_ in ch_):
        return False
    for ref in refs:
        rc = ref["choices"]
        if json.dumps(ch_) == json.dumps(rc) or any(not isinstance(c_, list) or c_[1] is None for c_ in rc):
            continue
        sv, sr = _mined_stops(var), _mined_stops(ref)
        n_ = min(len(sv), len(sr))
        if sv[:n_] != sr[:n_]:
            return True              # a different stop inside the common prefix of mined calls
        if any(u_ for _s, _b, u_ in sv) and not any(u_ for _s, _b, u_ in sr):
            return True              # an unfinished stop the reference never had
        if var.get("variant") in (4, 104) and {c_[0] for c_ in ch_} != {c_[0] for c_ in rc}:
            return True
    return False


def _gas_hops(facts, w, v):
    """The crank-written variables v's write reaches through its leaves (write_leaves and the
    caller splits), v included, whose entries carry the crank's gas or multiplier in any leaf
    kind: the execution form excuses gas only on writes its evidence shows."""
    gas = {"SV:gasleft"} | {f"CALLDATA:{c}#gasMultiplierBps" for c in CRANK}
    fields = [facts.get("write_leaves") or {}] + [facts.get(f_) or {} for f_ in CALLER_SPLITS]
    seen, todo, out = set(), [v], set()
    while todo:
        x = todo.pop()
        if x in seen:
            continue
        seen.add(x)
        for fl in fields:
            e = (fl.get(w) or {}).get(x) if isinstance(fl, dict) else None
            if not isinstance(e, dict):
                continue
            ls = [y for k_ in ("key", "value", "control", "chunk", "abort") for y in (e.get(k_) or [])]
            if gas & set(ls):
                out.add(x)
            todo += [y for y in ls if not y.startswith(("SV:", "CALLDATA:"))]
    return out


def mix_problem(dd, v):
    """None unless v may be mixed with word data where it can steer a selection or carry it: in the
    operands of a word or stored-selection index, slot or target; in the compared values of such a
    branch, control or require (the reviewed operand facts must show v only on sides that are
    word_free and do not mix it, with both sides word-free: an input compared with a side that
    carries the word is a threshold the word is measured against; without them, or for a condition
    that is no single comparison, it fails closed); in a store's key (mixed and key-choosing,
    unless reviewed key facts leave it out of the key's mixing); and in a stored value or an outside call's argument (mixed, unless
    reviewed value_mixed facts leave it out). Absent mixing facts count as mixed."""
    if dd["level"] not in ("W", "S"):
        return None
    mixed = v in dd.get("mixed_inputs", [v])
    k = dd["kind"]
    if k in ("index", "slot", "target") and mixed:
        return f"{v} is mixed with word data on the operands of {k} decision {dd['id']}"
    if k in ("branch", "control", "require"):
        if mixed:
            return f"{v} is mixed with word data in the values {k} decision {dd['id']} compares"
        ops = trusted(dd, "operands_cmp")
        if not isinstance(ops, dict) or not all(isinstance(ops.get(s_), dict) for s_ in ("left", "right")):
            return f"no reviewed operand facts show where {v} sits in the comparison of {dd['id']} (fails closed)"
        sides = [s_ for s_ in ("left", "right") if v in ops[s_].get("inputs", [])]
        if not sides:
            return f"{v} reaches {dd['id']} outside its comparison operands"
        for s_ in sides:
            x = ops[s_]
            if x.get("word_free") is not True or v in x.get("mixed", [v]):
                return f"{v} is on the {s_} side of the comparison in {dd['id']}, which is not word-free or mixes it"
        # the F1 rule: with the word on the other side (by data or by control), v is a threshold
        # the word is measured against, so moving it moves the outcome
        wordy = [s_ for s_ in ("left", "right") if ops[s_].get("word_free") is not True]
        if wordy:
            return (f"{v} is compared in {dd['id']} with the {wordy[0]} side, which is not word-free: "
                    f"the word is measured against {v}")
    if k == "store" and mixed and v in dd.get("selector_inputs", [v]):
        km = trusted(dd, "key_mixed")
        if km is None or v in km:
            return f"{v} is mixed with word data and chooses the store key of {dd['id']}"
    if k in ("store", "outside-call-arg") and mixed:
        vm = trusted(dd, "value_mixed")
        if vm is None or v in vm:
            return (f"{v} is mixed with word data into the {'stored value' if k == 'store' else 'argument'} of "
                    f"{dd['id']} (no reviewed value_mixed facts leave it out)")
    return None


# the crank's chunk-split worker dispatch and its differential determinism witness
MINEFLIP_FN = ("contracts/modules/GameMiner.sol", "GameMiner._mineFlip")
# the differential determinism witnesses: (file, contract) pairs, the same evidence rules for each
# (the Degenesis one runs the same variants on the Degenesis deploy)
CHUNK_WITNESSES = frozenset({("test/fuzz/MineFlipDeterminism.t.sol", "MineFlipDeterminism"),
                             ("test/fuzz/MineFlipDeterminismDegenesis.t.sol", "MineFlipDeterminismDegenesis")})
assert {f_ for f_, _c in CHUNK_WITNESSES} == set(rng_gates.CHUNK_WITNESS_FILES)
# the Coinflip credit the miner pays its bounty through: a "bounty" role holds only in the miner
# or in this entry's closure
BOUNTY_CREDIT = "COINFLIP.creditFlip_g317(uint32,uint256)"
assert BOUNTY_CREDIT.split(".", 1)[1] == rng_gates.BOUNTY_CREDIT_SIG
_BOUNTY_ARMS: dict = {}


def bounty_arm_lines(root=None):
    """[(first line, last line)] of the blocks of the miner's dispatch function (MINEFLIP_FN) that
    enclose its bounty payment (the `.creditFlip_g317(` call, comments and strings blanked), the
    function body itself left out: the arms that run only when the bounty is paid on the way. A
    decision on a line strictly inside one (after its `{` line, up to its `}` line) runs in a mining
    call only when that call reached the payment. None when the function or the payment is not
    found (callers fail closed)."""
    root = Path(root or ROOT)
    key = str(root.resolve())
    if key in _BOUNTY_ARMS:
        return _BOUNTY_ARMS[key]
    out = None
    p = root / MINEFLIP_FN[0]
    if p.is_file():
        text = rng_gates.strip_comments_strings(p.read_text())
        m = re.search(r"\bfunction\s+" + re.escape(MINEFLIP_FN[1].split(".")[-1]) + r"\s*\(", text)
        start = text.find("{", m.end()) if m else -1
        if start >= 0:
            depth, stack, pairs, end = 0, [], [], None
            for i in range(start, len(text)):
                if text[i] == "{":
                    stack.append(i)
                elif text[i] == "}":
                    o = stack.pop()
                    pairs.append((o, i))
                    if not stack:
                        end = i
                        break
            pay = [x.start() for x in re.finditer(r"\.\s*" + re.escape(BOUNTY_CREDIT.split(".", 1)[1].split("(")[0])
                                                    + r"\s*\(", text[start:end or len(text)])]
            if end is not None and len(pay) == 1:
                at = start + pay[0]
                line = lambda i: text.count("\n", 0, i) + 1  # noqa: E731
                out = sorted((line(o), line(c)) for o, c in pairs if o < at < c and o != start)
    _BOUNTY_ARMS[key] = out
    return out


def _star_route(dd, root=None):
    """How a `*` entry of a decision's chunk_run_workers (the miner's own frame runs it) may be met:
    "any" (a decision of the miner's dispatch function outside its bounty arms: any later mining
    call runs it), "bounty" (inside a bounty arm: only a later mining call whose miner frame paid
    the bounty, `bounty_paid`) or None (a decision of any other function, or the arms cannot be read:
    the `*` entry proves nothing and a stop needs a listed worker)."""
    fn = str(dd.get("function", "")).split("(")[0]
    if fn != MINEFLIP_FN[1] or str(dd.get("file", "")) != MINEFLIP_FN[0]:
        return None
    arms = bounty_arm_lines(root)
    try:
        ln = int(dd.get("line"))
    except (TypeError, ValueError):
        return None
    if arms is None:
        return None
    return "bounty" if any(a < ln <= b for a, b in arms) else "any"
# trace evidence per witness test (`path::test` -> {"variants": [..], "sources_sha256": ..}): the
# crank's stop points per marked variant (rng_gates.chunk_variants). Self-tests set it directly;
# otherwise it is read from WITNESS_EVIDENCE for the tree the gate checks (rng_gates.chunk_evidence,
# evidence of this tree's sources and pinned run environment only); empty, the form fails closed
CHUNK_EVIDENCE: dict = {}
_CHUNK_CACHE: dict = {}


def chunk_evidence_for(g, ref):
    """The chunk evidence of witness `ref` for the tree g.root, or None: CHUNK_EVIDENCE (self-tests)
    or the witness evidence, read for that tree (never for the tree the script was loaded from)."""
    ev = CHUNK_EVIDENCE.get(ref)
    if ev is None and WITNESS_EVIDENCE is not None and not isinstance(WITNESS_EVIDENCE, dict):
        key = (str(WITNESS_EVIDENCE), str(Path(g.root).resolve()))
        if key not in _CHUNK_CACHE:
            _CHUNK_CACHE[key] = rng_gates.chunk_evidence(rng_gates.load_evidence(Path(WITNESS_EVIDENCE)), g.root,
                                                         sorted(CRANK), _enum_names(g.root))
        ev = _CHUNK_CACHE[key].get(ref)
    if ev is None or ev.get("sources_sha256") != rng_gates.sources_digest(g.root):
        return None
    return ev


_LOWLEVEL = re.compile(r"\.\s*(?:call|delegatecall|staticcall)\s*[{(]|\btry\b")


def mineflip_call_sites(root):
    """The number of low-level calls and try statements in GameMiner._mineFlip's source (comments
    and strings blanked), or None when the function is not found."""
    body = rng_gates.file_functions(Path(root) / MINEFLIP_FN[0]).get(MINEFLIP_FN[1].split(".")[-1])
    if body is None:
        return None
    return len(_LOWLEVEL.findall(rng_gates.strip_comments_strings(body)))


def mineflip_sites(facts):
    """{site key: "GameMiner.sol:<line>"} of the swallow sites in the miner's dispatch function
    (identified from the reviewed swallow_sites keys by file and function, never by line)."""
    out = {}
    for k_ in trusted(facts, "swallow_sites") or {}:
        parts = k_.split(":", 3)
        if len(parts) >= 3 and parts[0] == MINEFLIP_FN[0] and parts[2].split("(")[0] == MINEFLIP_FN[1]:
            out[k_] = f"{Path(parts[0]).name}:{parts[1]}"
    return out


def miner_sites_problem(facts, root=ROOT):
    """None when the reviewed swallow_arm facts show every swallow site of GameMiner._mineFlip
    break-only with bounty-only effects, and the reviewed swallow_sites list one site per low-level
    call or try in that function's source (a site the analysis missed fails closed); else why not
    (or ("SITE", tokens, why))."""
    sw = trusted(facts, "swallow_arm")
    sites = mineflip_sites(facts)
    if not isinstance(sw, dict) or not sites:
        return "no reviewed swallow_arm and swallow_sites facts for the miner's dispatch sites (GameMiner._mineFlip)"
    n = mineflip_call_sites(root)
    if n is None or n != len(set(sites.values())):
        return (f"the reviewed swallow_sites list {len(set(sites.values()))} sites in {MINEFLIP_FN[1]}, and its source has "
                f"{n} low-level calls or try statements")
    bad = sorted(tok for k_, tok in sites.items() if not isinstance(sw.get(k_), dict) or sw[k_].get("arm") != "break-only"
                 or any(not str(e).startswith("bounty:") for e in sw[k_].get("effects", ["?"])))
    if bad:
        return ("SITE", bad, f"the miner's swallow sites {bad} are not break-only with bounty-only effects")
    return None


def chunk_progress_problem(facts, g, r, dd, v, gas=False):
    """RULED-CHUNK-SPLIT on a crank decision whose input matters only through where a chunk stops
    (any input; gas: the crank's gas, its multiplier or the forwarder's payload): settled only when
    (0) the reviewed crank_reach shows the decision in the crank's closure; (1) the reviewed
    chunk_break_inputs of the decision list v (every path from v to the decision runs through a
    break-only swallow site's failure edge); (2) every swallow site of GameMiner._mineFlip is
    "break-only" in the reviewed swallow_arm fact, its only effects are `bounty:` sinks, and the
    reviewed swallow_sites cover every low-level call there (miner_sites_problem); (2b) for the
    crank's gas, caller or calldata, the reviewed meter_sinks leave the decision out (the meter
    reaches it only through chunk conditions); (3) the line names the differential determinism
    witness (test:test/fuzz/MineFlipDeterminism.t.sol::<test*|invariant*> of MineFlipDeterminism)
    and it calls a crank entry; (4) that witness has trace evidence, for this tree, of matched
    variants whose crank calls stopped at different workers; (5) no chunk-local value reaches the
    decision by data (the reviewed chunk_local_reach), unless the value is the miner's own (an
    empty chunk_head_workers entry) with a reviewed role (miner_held_problem) or the evidence shows
    each of its workers resuming (chunk_resume_problem); (6) per row: for every chunk condition the
    decision's slice crosses, a matched variant stops there and a later call of it runs the
    decision's function (chunk_row_evidence_problem). Absent, unreviewed or "unknown" facts fail
    closed. Returns ("SITE", tokens, why) when only a swallow site that is not break-only stands in
    the way."""
    if trusted(dd, "crank_reach") is not True:
        return f"{dd['id']} is not in the crank's closure (or no reviewed crank_reach facts)"
    why = miner_sites_problem(facts, g.root)
    if why:
        return why
    cbi = trusted(dd, "chunk_break_inputs")
    if not isinstance(cbi, list) or v not in cbi:
        return f"{v} is not in the reviewed chunk_break_inputs of {dd['id']}"
    if gas or v in CRANK_AMBIENT or v.startswith(tuple(f"CALLDATA:{c}" for c in CRANK)) \
            or v == f"CALLDATA:{FORWARDER}#data":
        # the crank's gas and calldata reach the gas meter; the meter must reach this decision
        # only through chunk conditions (meter_sinks lists where else it reaches)
        ms = trusted(facts, "meter_sinks")
        pos = _position(g, dd)
        if not isinstance(ms, dict) or not isinstance(ms.get("decisions"), list) or pos is None \
                or pos in ms["decisions"] or str(pos) in ms["decisions"]:
            return f"the gas meter reaches {dd['id']} other than through a chunk condition (meter_sinks)"
    ref = _parts(r["witness"]).get("test")
    files = {f_ for f_, _c in CHUNK_WITNESSES}
    if not ref or ref.split("::", 1)[0] not in files or not test_exists(g.root, ref) \
            or not _TEST_NAME.fullmatch(ref.split("::", 1)[1]):
        return f"the line does not name a determinism witness ({' or '.join(sorted(files))}::test*)"
    home = [c for c, x in _test_model(g.root).items() if x[2] == ref.split("::", 1)[0] and ref.split("::", 1)[1] in x[1]]
    want_c = {c_ for f_, c_ in CHUNK_WITNESSES if f_ == ref.split("::", 1)[0]}
    if not want_c & set(home):
        return f"{ref} is not a test of {sorted(want_c)}"
    if not any(_calls_writer(g.root, ref, x, False) for x in sorted(CRANK)):
        return f"the determinism witness {ref} calls no crank entry"
    ev = chunk_evidence_for(g, ref)
    stops = {json.dumps(x.get("stopped_at"), sort_keys=True) for x in (ev or {}).get("variants", [])
             if isinstance(x, dict) and x.get("matched") is True}
    if len(stops - {"null"}) < 2:
        return f"no trace evidence, for this tree, that {ref}'s matched variants' crank calls stopped at different workers"
    # the stop point must not reach a selection by data: a chunk-local value (a fresh counter, a
    # literal start) that reaches this decision makes where the chunk stopped part of the selection
    cl = trusted(dd, "chunk_local_reach")
    if not isinstance(cl, list):
        return f"no reviewed chunk-local facts for {dd['id']} (fails closed)"
    if cl:
        # values the miner itself carries (an empty worker list: no worker resumes them) pass only
        # where the reviewed chunk_miner_roles show the bounty, the loop bound or stop control; a
        # value without an entry fails closed
        hw = trusted(facts, "chunk_head_workers")
        if not isinstance(hw, dict):
            return "no reviewed chunk_head_workers facts (fails closed)"
        missing = [x for x in cl if not isinstance(hw.get(x), list)]
        if missing:
            return f"no chunk_head_workers entry for the chunk-local value {missing[0]} reaching {dd['id']} (fails closed)"
        held = [x for x in cl if not hw[x]]
        if held:
            why = miner_held_problem(facts, g, dd, held)
            if why:
                return f"a chunk-local value ({held[0]}) reaches {dd['id']} by data, and {why}"
            cl = [x for x in cl if x not in held]
    if cl:
        why = chunk_resume_problem(facts, ev, dd, ref, cl)
        if why:
            return (f"a chunk-local value ({cl[0]}) reaches {dd['id']} by data: where the chunk stops reaches the "
                    f"selection, and {why}")
    return chunk_row_evidence_problem(ev, dd, ref)


MINER_ROLES = ("bounty", "loop-bound", "stop-control")


def held_amount_problem(g, dd, x):
    """None when a value the miner carries can reach decision dd only as an amount: on a store,
    the reviewed amount_sink of a variable that chooses no key anywhere; on an outside call's
    argument, the reviewed amount_arg; never a key, slot or target; on a word or stored-selection
    branch, control or require never (no operand facts place a chunk-local value on a word-free
    side, so it fails closed)."""
    k = dd["kind"]
    if k in ("index", "slot", "target"):
        return f"{x} reaches the {k} of {dd['id']}"
    if k in ("branch", "control", "require"):
        return None if dd["level"] not in ("W", "S") else \
            f"{x} reaches a {dd['level']}-level {k} ({dd['id']}), where it could move a threshold the word is measured against"
    if k == "store":
        if trusted(dd, "amount_sink") is not True:
            return f"no reviewed amount_sink fact shows {dd['id']} stores an amount"
        keyish = sorted(set(dd.get("containers") or ["?"]) & (_key_vars(g) | {"?"}))
        if keyish:
            return f"the store {dd['id']} writes {keyish}, which chooses a key elsewhere (or is unknown)"
        return None
    if k == "outside-call-arg":
        return None if trusted(dd, "amount_arg") is True else f"no reviewed amount_arg fact shows {dd['id']} passes an amount"
    return f"{x} reaches a {k} decision {dd['id']}"


def miner_held_problem(facts, g, dd, held):
    """None when every value the miner itself carries across its dispatch (held: chunk-local values
    no worker holds) has, on this decision, a role in the reviewed chunk_miner_roles fact that
    makes it chunk timing: "bounty" (every effect it reaches in the miner, by data or through the
    branches it decides, is the miner's credit or its events, by data only their amount; held only
    on a decision of GameMiner._mineFlip or of the Coinflip credit's closure (BOUNTY_CREDIT), and
    only as an amount there: held_amount_problem), "loop-bound" (the miner loop's counter
    against a constant at its head) or "stop-control" (a miner branch whose arms write, emit and
    call nothing but the meter, view functions and the bounty, ending in a break, return or revert
    or feeding chunk conditions; or a ternary choosing between a stored and a fresh evaluation of
    the same function on the same arguments and state). Missing or other roles fail closed."""
    roles = trusted(dd, "chunk_miner_roles")
    if not isinstance(roles, dict):
        return f"no reviewed chunk_miner_roles for {dd['id']} (fails closed)"
    fn = str(dd.get("function", "")).split("(")[0]
    for x in held:
        r = roles.get(x)
        if r not in MINER_ROLES:
            return f"{x} has role {r or 'none'} on {dd['id']}: not the bounty, the loop bound or stop control"
        if r == "bounty":
            if fn != MINEFLIP_FN[1] and fn not in writer_closure_q(g.root, BOUNTY_CREDIT):
                return f"{x} has the bounty role on {dd['id']}, outside the miner and the Coinflip credit ({BOUNTY_CREDIT})"
            why = held_amount_problem(g, dd, x)
            if why:
                return f"{x} has the bounty role on {dd['id']}, and {why}"
    return None


def _matched_calls(ev):
    for var in (ev or {}).get("variants", []):
        if isinstance(var, dict) and var.get("matched") is True and isinstance(var.get("calls"), list):
            yield var["calls"]


def chunk_resume_problem(facts, ev, dd, ref, cl):
    """None when, for every chunk-local value reaching the decision (cl) and EVERY worker the
    reviewed chunk_head_workers list for it (the worker entries whose closure holds the value's
    function: the analysis does not say which one holds it on this path), the witness evidence has
    a matched variant in which one crank call stopped inside that worker with its list unfinished
    and a later call of that variant resumed it (`resumed`: it progressed from where an earlier
    call left it unfinished) and ran the decision's function (the reviewed chunk_run_workers;
    `*`: a later mining call meeting it, _star_met), in the stop's quiet segment (_runs_after_stop). Every listed worker needs its own evidence, so a
    head list that over-approximates (the analysis is context-insensitive: a worker listed for a
    head may never hold it on this decision's path, 6a F9) can only fail closed, never pass on
    another worker's resumption. A value no worker holds (the miner's own) never passes. Fails
    closed."""
    hw = trusted(facts, "chunk_head_workers")
    rw = trusted(dd, "chunk_run_workers")
    star = _star_route(dd)
    if not isinstance(hw, dict):
        return "no reviewed chunk_head_workers facts (fails closed)"
    if not isinstance(rw, list) or not rw:
        return f"no reviewed chunk_run_workers for {dd['id']} (fails closed)"
    for lab in cl:
        ws = hw.get(lab)
        if not isinstance(ws, list) or not ws:
            return f"no worker holds {lab} (no resumption can show it)"
        for wk in sorted({_sel(x) for x in ws}):
            found = any(_sel(c.get("stop")) == wk and c.get("unfinished") is True and any(
                wk in {_sel(x) for x in (later.get("resumed") or [])} and _runs_after_stop(c, later, rw, wk, star)
                for later in calls[i + 1:]) for calls in _matched_calls(ev) for i, c in enumerate(calls))
            if not found:
                return (f"no matched variant of {ref} stops inside {lab}'s worker 0x{wk} with work left and resumes it "
                        f"in a later call that runs {dd['id']}'s function")
    return None


def _sel(x):
    return str(x or "").lower().removeprefix("0x")[:8]


def _quiet_pair(c, later):
    """The stop call c and the later call ran in one quiet segment of the variant (`seg`): no
    outside call into a deployed address and no clock move lies between them, so the later call
    continues the work the stop left, not work that arrived since. Absent `seg` fails."""
    return isinstance(c.get("seg"), int) and c.get("seg") == later.get("seg")


def _runs_after_stop(c, later, rw, stop=None, star=None):
    """A later call runs the decision after the stop call c, in c's quiet segment. For a stop at a
    worker s, the later call must have run s itself, and s must run the decision: listed in the
    reviewed chunk_run_workers, or `*` listed (the miner's own frame) and the later call meets the
    `*` entry (_star_met; star: _star_route of the decision). Another listed worker running proves
    nothing about the stopped one's path, and the run lists come from context-insensitive closures
    (6a F9): fails closed. A `*` stop (the miner's own) needs a later call that runs the decision
    (_runs_decision)."""
    if not _quiet_pair(c, later):
        return False
    if stop is not None and stop != "*":
        s_ = _sel(stop)
        if s_ not in {_sel(x) for x in (later.get("ran") or [])}:
            return False
        return s_ in {_sel(x) for x in rw if x != "*"} or ("*" in rw and _star_met(later, star))
    return _runs_decision(later, rw, star)


def _star_met(later, star):
    """A later crank call meets a `*` run entry: it ran the miner's loop (`mined`: a mineRun, never
    the minerAction() view) and, for a decision on the miner's bounty arm (star "bounty"), its miner
    frame paid the bounty (`bounty_paid`: the arm ran; a mining call that skipped it runs nothing
    there, 6b R6). star None (a decision outside the miner's dispatch function, or unreadable arms)
    is never met."""
    if star not in ("any", "bounty") or later.get("mined") is not True:
        return False
    return star == "any" or later.get("bounty_paid") is True


def _runs_decision(later, rw, star=None):
    """A later crank call of the variant runs the decision's function: it ran (a kept dispatch that
    did not return progressed false) a worker the reviewed chunk_run_workers list, or, when they
    list `*` (the miner's own frame runs the decision), it meets that entry (_star_met). The calls
    listed are the variant's kept crank calls."""
    want = {_sel(x) for x in rw if x != "*"}
    if want & {_sel(x) for x in (later.get("ran") or [])}:
        return True
    return "*" in rw and _star_met(later, star)


def chunk_row_evidence_problem(ev, dd, ref):
    """None when the witness evidence shows, for this decision and EVERY chunk condition its slice
    crosses (the reviewed chunk_stop_workers: a worker holding the condition, or `*` for one of the
    miner's own), a matched variant in which one crank call stopped there with work left and a
    later call of the same variant ran a worker whose closure runs the decision's function (the
    reviewed chunk_run_workers; `*` there: the miner's own frame runs it, so a later mining call
    does, on the bounty arm only one that paid, _star_met), with no outside call or clock move
    between the two (same `seg`), and,
    for a stop at a worker the run list also names, a later call that ran that worker itself
    (_runs_after_stop). A stop at a worker is a call whose last dispatch is that worker
    and left it unfinished (broke or returned done false); a stop at `*` is a call whose last
    dispatch finished, followed (no outside protocol call or clock move between) by a call that
    progressed (`left_work`). Every listed stop worker needs its own evidence, so an
    over-approximated list (6a F9) can only fail closed. A decision with no stop entries (an empty
    list), no run entries, or unreviewed facts fails closed: there is no crossing to show."""
    sw = trusted(dd, "chunk_stop_workers")
    rw = trusted(dd, "chunk_run_workers")
    star = _star_route(dd)
    if not isinstance(sw, list) or not isinstance(rw, list) or not sw or not rw:
        return f"no reviewed chunk crossing facts (chunk_stop_workers, chunk_run_workers) for {dd['id']} (fails closed)"
    def stops_at(c, s_):
        if s_ == "*":
            return c.get("left_work") is True and c.get("unfinished") is False and c.get("stop") not in (None, "-")
        return _sel(c.get("stop")) == _sel(s_) and c.get("unfinished") is True
    for s_ in sorted(set(sw)):
        if not any(stops_at(c, s_) and any(_runs_after_stop(c, later, rw, s_, star) for later in calls[i + 1:])
                   for calls in _matched_calls(ev) for i, c in enumerate(calls)):
            return (f"no matched variant of {ref} stops at {s_} (with work left) on {dd['id']}'s path and then runs its "
                    f"function (in {sorted(rw)[:3]}) in a later call")
    return None


# -- ANALYSIS-ARTIFACT: typed witnesses checked against the facts and the source ---------------
def artifact_problem(g, r, d, v, w):
    """None when the line's witness holds for row (d, v, w). Witness: kind:<k>;fn:<Contract.function>
    plus param:<name> (param-union, storage-pointer-union, literal-arg, context), call:<member>
    (selector-binding) or struct:<name> (struct-whole).
      param-union            fn is the decision's function, has the parameter, is called from at
                             least two sites, and is internal or private, or external or public
                             behind a top-level `if (msg.sender != <protocol> [&& ...]) revert`
                             (nothing else in the condition) or such a modifier. The claim
                             that the input does not reach the parameter at the call sites whose
                             context carries a word rests on the line's reason and its review.
      storage-pointer-union  as param-union, and the parameter is a storage pointer.
      literal-arg            fn is the decision's function, internal or private (or external behind a
                             top-level sender guard), never dispatched by selector, and every call of
                             fn passes a literal (a number, true, false, an ALL_CAPS or qualified
                             constant, an enum member, or a type cast of one; never a call) for the
                             parameter.
      context                the input is that parameter's calldata of the entry fn, and the facts
                             show it does not reach the decision inside the entry's call closure.
      dead-branch            fn is the decision's function (or a callee whose every call site lies
                             in the dead block), every call of fn (with `site:<Caller.fn>`, every
                             call from that caller; that the row's context comes through it is
                             review) passes `literal:` for the parameter, and the decision's line
                             lies in a block that `if (p)`, `if (!p)` or `if (p ==|!= X)` makes
                             dead at that literal (numbers compared by value; the parameter never
                             written in fn, no inline assembly; same site rules as literal-arg)
                             (or `if (v)` / `if (!v)` for a local
                             `bool v = p ==|!= <literal>` declared once, neither v nor p
                             assigned again).
      selector-binding       fn calls .<member>( on a receiver that is one of its own parameters
                             (an unknown receiver bound by selector), and the decision is in fn or
                             in a function fn runs (fn_closure).
      struct-whole           fn is the decision's function and declares the memory struct
                             variable or parameter.
    Only the named function and parameter are checked where the flow itself cannot be; the rest
    is review."""
    parts = _parts(r["witness"])
    kind, fn = parts.get("kind"), parts.get("fn", "")
    if r["d"] == "*":
        return "ANALYSIS-ARTIFACT needs an exact decision or a fn: decision pattern"
    if kind not in ARTIFACT_KINDS:
        return f"unknown artifact kind {kind} (one of {sorted(ARTIFACT_KINDS)})"
    if "." not in fn:
        return "the witness names no fn:<Contract.function>"
    fobj = resolve_fn(g.root, fn)
    if fobj is None:
        return f"function {fn} not found in contracts/, or overloaded without a signature"
    params, body, vis = fobj.params, fobj.body, fobj.vis
    fn = fobj.spec
    in_fn = resolve_fn(g.root, g.dec[d]["function"]) is fobj    # the decision is in fn itself
    pname = parts.get("param")
    if kind == "struct-whole" and not in_fn:
        # a chain of helpers, each with exactly one call site, ending inside the declaring function
        cur, ok = resolve_fn(g.root, g.dec[d]["function"]), False
        for _i in range(5):
            if cur is None or cur.vis not in ("internal", "private"):
                break
            sites = call_sites(g.root, cur.spec)
            if not sites or len(sites) != 1:
                break
            cur = _fn_at(g.root, sites[0][0])
            if cur is fobj:
                ok = True
                break
        if not ok:
            return f"{d} is not in {fn} nor in a chain of one-call-site helpers called from {fn}"
    elif kind in ("param-union", "storage-pointer-union", "literal-arg") and not in_fn:
        return f"{d} is not in {fn}"
    if kind in ("param-union", "storage-pointer-union", "literal-arg", "context"):
        decl = next((p_ for p_ in params if p_.split()[-1] == pname), None) if pname else None
        if decl is None:
            return f"{fn} has no parameter {pname}"
    if kind in ("param-union", "storage-pointer-union"):
        # an internal helper with one call site whose argument is the caller's parameter of the
        # same name unions over that caller's call sites (up to four helpers)
        for _i in range(4):
            # an external or public function joins the chain only behind a sender guard that
            # limits its callers to protocol contracts, whose call sites are all in contracts/
            if vis not in ("internal", "private") and not (system_guarded(body) or modifier_guard(g.root, fn)):
                break
            sites = call_sites(g.root, fn)
            if not sites or len(sites) != 1:
                break
            i = [p_.split()[-1] for p_ in params].index(pname)
            up = _fn_at(g.root, sites[0][0])
            if up is None or i >= len(sites[0][1]) or sites[0][1][i].strip() != pname \
                    or pname not in [p_.split()[-1] for p_ in up.params]:
                break
            fobj, params, body, vis, fn = up, up.params, up.body, up.vis, up.spec
            decl = next(p_ for p_ in params if p_.split()[-1] == pname)
        if vis in ("external", "public") and not (system_guarded(body) or modifier_guard(g.root, fn)
                                                   or is_view(g.root, fn)):
            return f"{fn} is {vis}, writes state, and no revert guard or modifier limits msg.sender to protocol contracts"
        sites = call_sites(g.root, fn)
        if sites is None or len(sites) < 2:
            return f"{fn} has fewer than two call sites (or a same-arity overload makes them ambiguous)"
        if kind == "storage-pointer-union" and " storage " not in f" {decl} ":
            return f"parameter {pname} of {fn} is not a storage pointer"
    if kind in ("literal-arg", "dead-branch"):
        why = _sites_complete(g.root, fobj)
        if why:
            return why
    if kind == "literal-arg":
        i = [p_.split()[-1] for p_ in params].index(pname)
        sites = call_sites(g.root, fn)
        if not sites:
            return f"{fn} has no call site, or a same-arity overload makes them ambiguous"
        for loc, args in sites:
            if i >= len(args) or not LITERAL.fullmatch(args[i].strip()):
                return f"call of {fn} at {loc} passes `{args[i].strip() if i < len(args) else ''}` for {pname}"
    if kind == "context":
        if not v.startswith("CALLDATA:") or not v.endswith(f"#{pname}") or \
                v[len("CALLDATA:"):].split("(")[0].split(".")[-1] != fobj.name:
            return f"{v} is not the calldata parameter {pname} of {fn}"
        if v in g.dec[d].get("calldata_reach", [v]):
            return f"{v} reaches {d} inside its own entry's call closure"
    if kind == "dead-branch":
        lit = parts.get("literal", "")
        decl = next((p_ for p_ in params if p_.split()[-1] == pname), None) if pname else None
        if decl is None or not lit:
            return f"{fn} has no parameter {pname}, or no literal: is named"
        lines = [g.dec[d]["line"]]
        if not in_fn:
            # a callee whose every call site lies inside the dead block
            sites = call_sites(g.root, g.dec[d]["function"])
            fl = _line_range(g.root, fobj)
            if not sites or any(s_[0].split(":")[0] != fl[0] for s_ in sites):
                return f"{d} is not in {fn}, nor in a callee called only from {fn}"
            lines = [int(s_[0].split(":")[1]) for s_ in sites]
        i = [p_.split()[-1] for p_ in params].index(pname)
        sites = call_sites(g.root, fn)
        if not sites:
            return f"{fn} has no call site, or a same-arity overload makes them ambiguous"
        if parts.get("site"):
            # one caller's calls pass the literal; that the row's context comes through it is review
            sf = resolve_fn(g.root, parts["site"])
            if sf is None:
                return f"site {parts['site']} not found, or overloaded without a signature"
            sr = _line_range(g.root, sf)
            sites = [s_ for s_ in sites if s_[0].split(":")[0] == sr[0] and sr[1] <= int(s_[0].split(":")[1]) <= sr[2]]
            if not sites:
                return f"{sf.spec} does not call {fn}"
        for loc, args in sites:
            if i >= len(args) or args[i].strip() != lit:
                return f"call of {fn} at {loc} passes `{args[i].strip() if i < len(args) else ''}`, not {lit}"
        for ln in lines:
            why = dead_block_problem(g.root, fobj, pname, lit, ln)
            if why:
                return why
    if kind == "selector-binding":
        # per row: the decision is in fn, or in a function fn's call closure runs
        if not in_fn and g.dec[d]["function"].split("(")[0].split(".")[-1] not in fn_closure(g.root, fn):
            return f"{d} is neither in {fn} nor in a function it runs"
        member = parts.get("call", "")
        names = {p_.split()[-1] for p_ in params}
        hits = [m_.group(1) for m_ in re.finditer(rf"\b(\w+)\s*\)?\s*\.\s*{re.escape(member)}\s*\(", body)] if member else []
        if not any(h in names for h in hits):
            return f"{fn} has no call .{member}( on a receiver that is one of its parameters"
    if kind == "struct-whole":
        sname = parts.get("struct", "")
        decls = list(params) + re.findall(r"\b\w+\s+memory\s+\w+", body)
        if not sname or not any(x.split()[-1] == sname and " memory " in f" {x} " for x in decls):
            return f"{fn} declares no memory struct {sname}"
    return None


_LIT = r"true|false|\d[\d_]*(?:\s*(?:ether|gwei|wei|days|hours|minutes))?|0x[0-9a-fA-F_]+"
_CONST = r"(?:[A-Z]\w*\.)*[A-Z][A-Z0-9_]*|[A-Z]\w*(?:\.[A-Z]\w*)+"
_TMODEL: dict = {}
_TCLOS: dict = {}
_TCALL: dict = {}
_TENV: dict = {}
_THARN: dict = {}
_ENUMS: dict = {}
_WRITERS: dict = {}


def _test_model(root):
    """Contracts of test/ (comments blanked, strings kept): name -> (bases, {fn: [bodies]}, file,
    text, {fn: [(parameter types, body, parameter list text)]}, text outside every function)."""
    key = str(root)
    if key not in _TMODEL:
        out = {}
        for pf in sorted((Path(root) / "test").rglob("*.sol")):
            text = re.sub(r"//[^\n]*|/\*[\s\S]*?\*/", lambda m_: " " * len(m_.group(0)), pf.read_text(errors="replace"))
            for m_ in re.finditer(r"\b(?:abstract\s+)?contract\s+(\w+)\s*(is\s+[^{]*)?\{", text):
                ob = m_.end() - 1
                cb = _balanced(text, ob, "{", "}")
                seg = text[ob:cb]
                bases = [b_.strip().split("(")[0].strip() for b_ in (m_.group(2) or "")[2:].split(",") if b_.strip()]
                fns, sigs, spans = defaultdict(list), defaultdict(list), []
                for fm in re.finditer(r"\b(?:function|modifier|constructor)\b\s*(\w*)\s*\(", seg):
                    hb, semi = seg.find("{", fm.end()), seg.find(";", fm.end())
                    ptxt = seg[fm.end():_balanced(seg, fm.end() - 1) - 1]
                    end = _balanced(seg, hb, "{", "}") if hb >= 0 and not (0 <= semi < hb) else semi + 1
                    spans.append((fm.start(), end))
                    if hb >= 0 and not (0 <= semi < hb) and fm.group(0).startswith("function"):
                        body = seg[hb:end]
                        fns[fm.group(1)].append(body)
                        sigs[fm.group(1)].append(([_ptype(x) for x in _split_args(ptxt) if x.strip()], body, ptxt))
                outer, last = [], 0
                for a_, b_ in spans:
                    if a_ >= last:
                        outer.append(seg[last:a_])
                        last = b_
                outer.append(seg[last:])
                out.setdefault(m_.group(1), (bases, fns, str(pf.relative_to(root)), seg, sigs, "".join(outer)))
        _TMODEL[key] = out
    return _TMODEL[key]


def _test_chain(root, c0):
    """c0 and its base contracts defined under test/, most derived first."""
    mdl = _test_model(root)
    chain, stack = [], [c0]
    while stack:
        c = stack.pop(0)
        if c in chain or c not in mdl:
            continue
        chain.append(c)
        stack.extend(mdl[c][0])
    return chain


def _decl_types(text):
    """name -> declared contract-like types (capitalised) in declarations of text."""
    types = defaultdict(set)
    for dm in re.finditer(r"\b([A-Z]\w*)\s+(?:(?:public|internal|private|immutable|memory|storage|calldata)\s+)*(\w+)\s*(?=[;=,)])", text):
        types[dm.group(2)].add(dm.group(1))
    return types


def _test_closure(root, ref):
    """Text of the test function and every helper it reaches by name and argument count among
    the functions of its contract and that contract's in-repo base contracts (test/), and, through
    a receiver whose declared type (state variable, local, parameter or `x = new T(..)`) is one
    contract defined under test/, that contract's same-named functions of the call's argument
    count, their helpers and bases. Untyped, cast-only or ambiguous receivers and interfaces are
    not walked. The (contract walked, body) pairs are kept for the harness rule (_calls_writer)."""
    key = (str(root), ref)
    if key not in _TCLOS:
        rel, fn = ref.split("::", 1)
        mdl = _test_model(root)
        home = [c for c, v_ in mdl.items() if v_[2] == rel and fn in v_[1]]

        def chain_of(c0):
            chain = _test_chain(root, c0)
            sigs = defaultdict(list)
            for c in chain:
                for n, bs in mdl[c][4].items():
                    sigs[n].extend(bs)
            # receivers typed by declaration: state variables (declared outside every function),
            # and `x = new T(` anywhere in the chain
            types = _decl_types("\n".join(mdl[c][5] for c in chain))
            for dm in re.finditer(r"(?<![\w.])(\w+)\s*=\s*new\s+([A-Z]\w*)\s*\(", "\n".join(mdl[c][3] for c in chain)):
                types[dm.group(1)].add(dm.group(2))
            return sigs, types

        def nargs(body, at):
            return len([a_ for a_ in _split_args(body[at + 1:_balanced(body, at) - 1]) if a_.strip()])

        seen, parts, pairs = set(), [], []
        todo = [(home[0], fn, None)] if home else []
        while todo:
            c0, n, arity = todo.pop()
            if (c0, n, arity) in seen:
                continue
            seen.add((c0, n, arity))
            sigs, types = chain_of(c0)
            for ptypes, body, ptxt in sigs.get(n, []):
                if arity is not None and len(ptypes) != arity:
                    continue
                parts.append(body)
                pairs.append((c0, body))
                # a parameter or local of this function shadows a state variable of the same name
                local = _decl_types(ptxt + "\n" + body)
                for dm in re.finditer(r"(?<![\w.])(\w+)\s*=\s*new\s+([A-Z]\w*)\s*\(", body):
                    if dm.group(1) in local:
                        local[dm.group(1)].add(dm.group(2))
                for cm in re.finditer(r"(?<![\w.])(\w+)\s*\(", body):
                    if cm.group(1) in sigs:
                        todo.append((c0, cm.group(1), nargs(body, cm.end() - 1)))
                for cm in re.finditer(r"(?<![\w.])(\w+)\s*\.\s*(\w+)\s*(?:\{[^}]*\}\s*)?\(", body):
                    ts = local[cm.group(1)] if cm.group(1) in local else types.get(cm.group(1), set())
                    if len(ts) == 1 and next(iter(ts)) in mdl:
                        todo.append((next(iter(ts)), cm.group(2), nargs(body, cm.end() - 1)))
        # declarations (state variables and parameters) of every contract walked, for argument types
        _TENV[key] = "\n".join(mdl[c][3] for c in {x[0] for x in seen} if c in mdl)
        _THARN[key] = pairs
        _TCLOS[key] = "\n".join(parts)
    return _TCLOS[key]


def _type_ok(arg, t, env):
    a = arg.strip()
    t = t.replace(" ", "")
    if re.fullmatch(r"\d[\d_]*|0x[0-9a-fA-F_]+", a):
        return re.match(r"u?int\d*$", t) is not None
    if a in ("true", "false"):
        return t == "bool"
    m_ = re.fullmatch(r"new\s+([\w.]+\[\d*\])\s*\(.*\)", a, flags=re.S)
    k = m_.group(1) if m_ else None
    if k is None:
        m_ = re.fullmatch(r"([\w.]+(?:\[\d*\])*)\s*\(.*\)", a, flags=re.S)
        k = m_.group(1) if m_ and re.match(r"(?:u?int\d*|bytes\d*|address|bool)\b", m_.group(1)) else env.get(a)
    return k is not None and k.split(".")[-1].replace(" ", "") == t.split(".")[-1]


def _calls_writer(root, ref, writer, overloaded):
    """The test's closure calls the writer: a typed call `.name(`, abi.encodeWithSelector with
    `.name.selector`, abi.encodeCall(I.name, (..)), abi.encodeWithSignature("name(types)"), or
    an internal call inside a test harness that inherits the writer's contract (_harness_calls).
    The receiver's contract type is not resolved: a call matches by name and argument count
    (encodeWithSignature by exact signature, an enum declared in contracts/ read as its ABI type
    uint8 on both sides); when the writer's name is overloaded, every argument's type must be
    known (a literal, a cast, `new T[]`, or a declared local) and match."""
    key = (str(root), ref, writer, overloaded)
    if key in _TCALL:
        return _TCALL[key]
    m_ = re.fullmatch(r"[\w.]+?\.(\w+)\((.*)\)", writer)
    if not m_:
        _TCALL[key] = False
        return False
    name, types = m_.group(1), [t_.strip() for t_ in _split_args(m_.group(2))] if m_.group(2).strip() else []
    text = _test_closure(root, ref)
    env = {}
    for dm in re.finditer(r"\b([\w.]+(?:\[\d*\])*)\s+(?:(?:memory|storage|calldata|internal|public|private|immutable|constant)\s+)*(\w+)\s*(?=[=;,)])",
                          text + "\n" + _TENV.get((str(root), ref), "")):
        env.setdefault(dm.group(2), dm.group(1))
    def fits(args):
        args = [a_ for a_ in args if a_.strip()]
        return len(args) == len(types) and (not overloaded or all(_type_ok(a_, t_, env) for a_, t_ in zip(args, types)))
    ok = False
    enums = _enum_names(root)
    for sm in re.finditer(r'abi\.encodeWithSignature\(\s*"(\w+)\(([^"]*)\)"', text):
        if sm.group(1) == name and [_abi_type(x, enums) for x in sm.group(2).split(",") if x.strip()] == \
                [_abi_type(t_, enums) for t_ in types]:
            ok = True
    # typed calls and selector or call encodings are read with string literal contents blanked
    # (a label naming a writer is no call); encodeWithSignature above reads the strings
    bare = re.sub(r'"(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)*\'',
                  lambda m_: m_.group(0)[0] + " " * (len(m_.group(0)) - 2) + m_.group(0)[0], text)
    for cm in re.finditer(rf"\.\s*{re.escape(name)}\s*(?:\{{[^}}]*\}}\s*)?\(", bare):
        if not ok and fits(_split_args(bare[cm.end():_balanced(bare, cm.end() - 1) - 1])):
            ok = True
    for em in re.finditer(r"abi\.encode(WithSelector|Call)\s*\(", bare):
        at = em.end() - 1
        args = _split_args(bare[at + 1:_balanced(bare, at) - 1])
        if not args:
            continue
        if em.group(1) == "WithSelector" and re.search(rf"\.\s*{re.escape(name)}\s*\.\s*selector\s*$", args[0].strip()):
            ok = ok or fits(args[1:])
        elif em.group(1) == "Call" and re.search(rf"\.\s*{re.escape(name)}\s*$", args[0].strip()) and len(args) > 1:
            tup = args[1].strip()
            inner = _split_args(tup[1:-1]) if tup.startswith("(") and tup.endswith(")") else [tup]
            ok = ok or fits(inner)
    if name == "receive" and not types:
        # a plain value transfer: `.call{value: ..}("")`, `.transfer(..)` or `.send(..)` (the
        # receiver is not resolved here; the execution evidence needs an empty-calldata call at
        # the writer's address)
        ok = ok or bool(re.search(r'\.\s*call\s*\{[^}]*\bvalue\s*:[^}]*\}\s*\(\s*""\s*\)|\.\s*(?:transfer|send)\s*\(', bare))
    ok = ok or _harness_calls(root, ref, writer, name, types)
    _TCALL[key] = ok
    return ok


def _enum_names(root):
    """Enum names declared anywhere in contracts/ (interfaces included) and declared as no other
    type (struct, contract, library, interface, user-defined value type)."""
    key = str(root)
    if key not in _ENUMS:
        enums, others = set(), set()
        for pf in sorted((Path(root) / "contracts").rglob("*.sol")):
            text = _strip_comments(pf.read_text(errors="replace"))
            enums |= set(re.findall(r"\benum\s+(\w+)\s*\{", text))
            others |= set(re.findall(r"\b(?:struct|contract|library|interface)\s+(\w+)", text))
            others |= set(re.findall(r"\btype\s+(\w+)\s+is\b", text))
        _ENUMS[key] = enums - others
    return _ENUMS[key]


def _abi_type(t, enums):
    """A signature type with an enum of contracts/ (possibly qualified, possibly an array) read as
    uint8, its ABI type; any other type unchanged."""
    t = t.strip().replace(" ", "")
    m_ = re.fullmatch(r"([\w.]+)((?:\[\d*\])*)", t)
    if m_ and m_.group(1).split(".")[-1] in enums:
        return "uint8" + m_.group(2)
    return t


def _harness_calls(root, ref, writer, name, wtypes):
    """A function body the test's closure walked through a test contract H (a typed receiver, or
    the test contract itself) makes a bare internal call `name(..)` where H inherits a contract a
    deployment profile deploys at the writer's address constant (scripts/lib/deploymentProfiles.js),
    and the call resolves by argument count to the writer's signature as that contract defines it:
    no test contract of H's chain defines `name` with that many parameters, no contract outside
    the deployed contract's chain does, and inside it every such function has the writer's types."""
    prods = _module_map(root).get(writer.split(".")[0], set())
    pfns = [(P, f) for P in sorted(prods) for f in [resolve_fn(root, f"{P}.{name}({','.join(wtypes)})")] if f is not None]
    if not pfns:
        return False
    mdl, M = _test_model(root), _model(root)
    for c0, body in _THARN.get((str(root), ref), []):
        body = re.sub(r'"(?:[^"\\\n]|\\.)*"', lambda m_: '"' + " " * (len(m_.group(0)) - 2) + '"', body)
        tchain = _test_chain(root, c0)
        cchain = []
        for b_ in [b_ for c in tchain for b_ in mdl[c][0] if b_ not in mdl]:
            cchain += [x for x in _chain(root, b_) if x not in cchain]
        for P, pf in pfns:
            if P not in cchain:
                continue
            pch = set(_chain(root, P))
            for cm in re.finditer(rf"(?<![\w.]){re.escape(name)}\s*\(", body):
                at = cm.end() - 1
                k = len([a_ for a_ in _split_args(body[at + 1:_balanced(body, at) - 1]) if a_.strip()])
                if k != len(pf.params):
                    continue
                tests = [x[0] for c in tchain for x in mdl[c][4].get(name, []) if len(x[0]) == k]
                outside = [f for c in cchain if c not in pch for f in M["fns"].get((c, name), []) if len(f.params) == k]
                inside = {tuple(f.types) for c in cchain if c in pch for f in M["fns"].get((c, name), []) if len(f.params) == k}
                if not tests and not outside and inside == {tuple(pf.types)}:
                    return True
    return False


def _binding_problem(facts, g, ref, d, v, w):
    """The witness test calls the row's writer. An ambient writer (ANY.*) needs a call to some
    non-ambient player writer of the row's input, or, when the input has none, of any input of
    the decision."""
    fk = id(facts)
    if fk not in _WRITERS:
        _WRITERS[fk] = {x for i in facts.get("inputs", {}).values() for x in i.get("player", [])}
    allw = _WRITERS[fk]
    def over(x):
        base = x.split("(")[0]
        return any(y != x and y.split("(")[0] == base for y in allw)
    if w.startswith("ANY."):
        cands = [x for x in facts["inputs"].get(v, {}).get("player", []) if not x.startswith("ANY.")]
        if not cands:
            cands = sorted({x for v2 in g.dec[d]["inputs"] for x in facts["inputs"].get(v2, {}).get("player", [])
                            if not x.startswith("ANY.")})
        if any(_calls_writer(g.root, ref, x, over(x)) for x in cands):
            return None
        return f"witness test {ref} calls no writer of {v} (row writer {w})"
    if _calls_writer(g.root, ref, w, over(w)):
        return None
    return f"witness test {ref} never calls the row's writer {w}"


# execution evidence of the witness tests: a directory or file written by
# scripts/run-rng-witness-tests.py --evidence-dir (main sets it from --witness-evidence); None
# fails every test-bound row
WITNESS_EVIDENCE = None
_EVIDENCE = {}


def facts_tree_problem(facts, root):
    """None when the facts describe the tree at root: their digest (scripts/lib/rng_flow.py
    source_digest: the contracts, golden layouts, deployments/eip170.json and rng_flow.py) is
    that tree's (rng_gates.facts_digest). Facts from --facts of another tree fail the gate."""
    try:
        want = rng_gates.facts_digest(root)
    except OSError as e:
        return f"cannot compute the facts digest of {root}: {e}"
    if facts.get("digest") != want:
        return (f"the facts carry digest {str(facts.get('digest'))[:16]}.., and this tree's sources give {want[:16]}..: "
                "they describe another tree (or another rng_flow.py)")
    return None


def witness_evidence_problem(facts, g, parts, d, v, w):
    """A test-bound row (KEY-SEPARATED, SEALED-BEFORE, RULED-GIFT) settles only on execution
    evidence: the bound test's trace from the runner (rng_gates.window_problem), for this tree's
    sources, shows it passing and a non-reverted call to the writer's selector at the writer's
    deployed address, from outside the protocol and never mocked or etched, after a coordinator
    request and before a crank call that applies that request's word (`window:pre-fulfil`: before
    its fulfilment). `mode:refused;selector:<4-byte hex or error signature>` instead needs the
    writer's call to revert with that selector inside the window. An ambient writer needs such a
    call to one of the player writers the static binding accepts. No evidence: the row fails."""
    ref = parts.get("test")
    src = WITNESS_EVIDENCE
    if src is None:
        return f"no execution evidence for {ref} (run scripts/run-rng-witness-tests.py --evidence-dir, pass --witness-evidence)"
    if not isinstance(src, dict):
        if str(src) not in _EVIDENCE:
            _EVIDENCE[str(src)] = rng_gates.load_evidence(Path(src))
        src = _EVIDENCE[str(src)]
    ev = src.get(ref)
    if ev is None:
        return f"no execution evidence for {ref}"
    why = rng_gates.evidence_problem(ev, g.root)
    if why:
        return f"the execution evidence for {ref}: {why}"
    mode = parts.get("mode", "call")
    if mode not in ("call", "refused"):
        return f"unknown witness mode {mode}"
    revert = parts.get("selector")
    if mode == "refused":
        if not revert:
            return "mode:refused needs selector:<4-byte hex or error signature>"
        if not re.fullmatch(r"0x[0-9a-fA-F]{8}", revert):
            revert = rng_gates.selector(revert)
    window = parts.get("window", "consume")
    if window not in ("consume", "pre-fulfil"):
        return f"unknown witness window {window}"
    cands = [w]
    if w.startswith("ANY."):
        cands = [x for x in facts["inputs"].get(v, {}).get("player", []) if not x.startswith("ANY.")] or \
            sorted({x for v2 in g.dec[d]["inputs"] for x in facts["inputs"].get(v2, {}).get("player", [])
                    if not x.startswith("ANY.")})
    enums = _enum_names(g.root)
    crank = [(ks[0], rng_gates.selector(ks[1])) for ks in (rng_gates.abi_signature(x, enums) for x in sorted(CRANK)) if ks]
    why = f"no player writer of {v} to look for"
    for x in cands:
        ks = rng_gates.abi_signature(x, enums)
        if ks is None:
            continue
        why = rng_gates.window_problem(ev, ks[0], rng_gates.writer_selector(ks[1]), crank, mode, revert, window, g.root)
        if why is None:
            return None
    return f"witness test {ref} (execution evidence): {why}"


def _row_passes(facts, g, row):
    """None when a row passes on its own: a proof, or a line whose class check passes."""
    d, v, w = row
    src, c, line = getattr(g, "_got", {}).get(row, (None, None, None))
    if src is None:
        return "no class"
    if src == "proof":
        return None
    if c in ("UNSURE", "FINDING", "FORWARDED") or c in PROOFS:
        return f"class {c}"
    if c == "AMOUNT-RULED":
        why = amount_problem(g, line, d, v)
        if why:
            return f"AMOUNT-RULED: {why}"
    if src == "D":
        return None
    if line["reason"].startswith("auto:"):
        return "automatic line"
    why = _witness(facts, line, row, g)
    return why[2] if isinstance(why, tuple) else why


# Analysis fields the gate may credit from. `controls`, `controls_writes`, `operands_cmp`,
# `key_inputs`/`value_inputs` (with `key_mixed`/`value_mixed`), `write_leaves` and the chunk facts
# (`crank_reach`, `chunk_break_inputs`, `swallow_arm`, `swallow_sites`, `meter_sinks`,
# `chunk_miner_roles`, `chunk_local_reach`, `chunk_head_workers`, `chunk_stop_workers`,
# `chunk_run_workers`) are used only once their analysis has passed review and the field is listed
# here; until then every check that needs one fails closed, as it does when the field is absent or
# "unknown". A decision without `selector_inputs` counts every input as choosing its key.
# Credited (reviewed: review rounds 5, 6, 7 and 8 with their rechecks, at analysis 4573b3607):
CREDIT_FIELDS: frozenset = frozenset({
    "key_inputs", "key_mixed", "value_inputs", "value_mixed", "window_requests", "outcome_dependent",
    "swallow_sites", "swallow_arm", "meter_sinks", "chunk_break_inputs", "chunk_miner_roles",
    "chunk_local_reach", "chunk_stop_workers", "chunk_head_workers", "midday_writes", "bounty_writes",
    "abort_leaves", "gas_routes", "action_phases", "decision_phases", "var_writer_phases"})
# Not credited:
#   write_leaves            reviewed, but every crank row then runs crank_write_problem uncached (~20 h per
#                           gate run) and credits no row without witness evidence; needs memoizing first
#   operands_cmp            not credited until its analysis changes are explained and re-reviewed
#   controls, controls_writes   failed review (stores lose the conditions that chose their value); fixed,
#                           not re-reviewed
#   amount_sink, amount_arg failed review (cursors and counters marked as amounts); fixed, not re-reviewed
#   in_window_guard_leaves, selection_storage   no review of the fields themselves
#   chunk_run_workers       no verdict on its current gate use
#   crank_reach             no verdict of its own


def trusted(obj, name):
    """A facts field the gate may credit from, or None (not yet reviewed, absent or unknown)."""
    if name not in CREDIT_FIELDS or not isinstance(obj, dict):
        return None
    x = obj.get(name)
    return None if x is None or x == "unknown" else x


def _key_vars(g):
    """Every input that chooses some decision's index key, raw slot, call target or store key."""
    if not hasattr(g, "_kv"):
        # a decision without selector facts counts every input as choosing its key
        g._kv = {x for dd in g.dec.values() for x in (dd["selector_inputs"] if isinstance(dd.get("selector_inputs"), list)
                                                      else dd.get("inputs", []))}
    return g._kv


def word_free_side(dd, v):
    """None when the decision is one comparison (operands_cmp), the reviewed facts mark BOTH sides
    word_free, and v reaches it only on sides that do not mix v; else why not. Rule: an input on a
    word-free side settles only when the branch's word dependence does not run through the
    comparison itself. With a word (data or control) on the other side, the input is a threshold
    the word is measured against (`roll < liveStake`): moving it moves the outcome, whatever side
    it sits on."""
    ops = trusted(dd, "operands_cmp")
    if not isinstance(ops, dict) or not all(isinstance(ops.get(s_), dict) for s_ in ("left", "right")):
        return "no operand facts for the comparison (a conjunction, a call result, a stored flag, or not reviewed)"
    sides = [s_ for s_ in ("left", "right") if v in ops[s_].get("inputs", [])]
    if not sides:
        return f"{v} reaches the decision outside its comparison operands"
    for s_ in sides:
        x = ops[s_]
        if x.get("word_free") is not True or v in x.get("mixed", [v]):
            return f"{v} reaches the {s_} side, which is not word-free (or mixes it)"
    wordy = [s_ for s_ in ("left", "right") if ops[s_].get("word_free") is not True]
    if wordy:
        return (f"{v} is compared with the {wordy[0]} side, which is not word-free: the word runs through this "
                f"comparison, so {v} moves the outcome")
    return None


def _controlled(g, c):
    """A controlled decision named by position in the facts' decisions list (the analysis's
    format) or by id; None when neither resolves."""
    if isinstance(c, int) or (isinstance(c, str) and c.isdigit()):
        i = int(c)
        ds = g.f.get("decisions", [])
        return ds[i] if 0 <= i < len(ds) else None
    return g.dec.get(c)


def _position(g, dd):
    if not hasattr(g, "_posmap"):
        g._posmap = {x["id"]: i for i, x in enumerate(g.f.get("decisions", []))}
    return g._posmap.get(dd["id"])


def amount_controls_problem(g, dd, v):
    """None when the branch's controlled region is shown (controls and controls_writes, non-empty)
    and only sizes amounts: every controlled decision is amount-level, or a store whose key v does
    not choose that the reviewed outcome_dependent fact shows is not outcome-dependent under this
    branch (an outcome-dependent store is refused even when it is an amount sink: `if (roll < thr)
    paid += prize` pays by the outcome); controls_writes holds no outside call or transfer
    (OUTSIDE:), and every variable written there is written by a listed controlled store that the
    reviewed amount_sink fact shows is an amount; no storage written there chooses a key anywhere."""
    ctl, cw = trusted(dd, "controls"), trusted(dd, "controls_writes")
    if not ctl or cw is None:
        return "what the branch controls is not shown (controls empty, unknown or not reviewed)"
    me = {dd["id"], _position(g, dd), str(_position(g, dd))}
    sinks = set()
    for c in ctl:
        cd = _controlled(g, c)
        if cd is None:
            return f"controlled decision {c} is not live"
        if cd["kind"] == "store" and trusted(cd, "amount_sink") is True and cd.get("containers"):
            sinks.update(cd["containers"])
        if cd["level"] == "Q":
            continue
        if cd["kind"] == "store" and v not in cd.get("selector_inputs", [v]):
            od = trusted(cd, "outcome_dependent")
            dep = next((od[k_] for k_ in od if k_ in me), None) if isinstance(od, dict) else None
            if dep is False:
                continue
            return (f"the branch controls store {cd['id']}, which no reviewed fact shows is outcome-independent "
                    f"(outcome_dependent {dep!r})")
        return f"the branch controls a {cd['level']}-level {cd['kind']} decision {cd['id']}"
    out = sorted(x for x in cw if str(x).startswith("OUTSIDE:"))
    if out:
        return f"the branch controls an outside call or transfer {out[0][:120]}"
    loose = sorted(x for x in cw if x not in sinks)
    if loose:
        return f"the branch controls writes of {loose[:3]}, which no listed amount-sink store writes"
    kv = _key_vars(g)
    bad = sorted(set(cw) & kv)
    if bad:
        return f"the branch controls writes of {bad[:3]}, which choose a key elsewhere"
    return None


def amount_problem(g, line, d, v):
    """None when an AMOUNT-RULED row holds. The input never chooses the decision's key, slot or
    target (unless a const-arm or append witness lifts that); on a word or stored-selection
    branch (the D-line level rule, applied to R lines) the comparison facts show it reaches only a
    word-free side and the branch controls only amounts; on an index, slot or target it is not
    mixed with word data."""
    dd = g.dec[d]
    if v.startswith("SV:") and v != "SV:msg.value":
        return f"it cannot settle {v} (an ambient value: CALLER-IDENTITY, TIME-GATE or the gas ruling)"
    exempt = _key_exempt(g, line, d)
    if v in dd.get("selector_inputs", [v]) and not exempt:
        return f"{v} selects the key, slot or target of {d} (or no selector facts)"
    if dd["level"] in ("W", "S"):
        if dd["kind"] in ("branch", "control", "require"):
            why = word_free_side(dd, v) or amount_controls_problem(g, dd, v)
            if why:
                return f"on a {dd['level']}-level {dd['kind']}: {why}"
        elif dd["kind"] in ("index", "slot", "target") and v in dd.get("mixed_inputs", [v]) and not exempt:
            ki = trusted(dd, "key_inputs")
            km = trusted(dd, "key_mixed")
            if ki is None or km is None or v in ki or v in km:
                return f"{v} is mixed with word data on the operands of {dd['kind']} decision {d}"
        elif dd["kind"] in ("store", "outside-call-arg"):
            why = amount_value_problem(g, dd, v)
            if why:
                return why
    return None


def amount_value_problem(g, dd, v):
    """AMOUNT-RULED on a word or stored-selection store or outside-call argument: when the input
    reaches the stored value or the argument (the reviewed value_inputs; without them a store
    counts every input as reaching, an argument its data slice and key choice), the reviewed facts
    must show an amount: amount_sink on a store
    (an accumulation or a product or quotient of live amounts, never an address, id, key, flag,
    owner, bool or enum) whose stored variable chooses no key anywhere, amount_arg on an argument.
    An input that only guards whether the write runs passes."""
    vi = trusted(dd, "value_inputs") if dd["kind"] == "store" else None
    # only reviewed value facts show an input stays out of the stored value: the data slice omits
    # inputs that pick the value through a merge (`x = c ? a : b`), so without them a store has no
    # guard-only exit (fail closed)
    if dd["kind"] == "store":
        reaches = (v in vi) if isinstance(vi, list) else True
    else:
        reaches = v in dd.get("data_inputs", [v]) or v in dd.get("selector_inputs", [v])
    if not reaches:
        return None
    field = "amount_sink" if dd["kind"] == "store" else "amount_arg"
    if trusted(dd, field) is not True:
        return (f"{v} reaches the {'stored value' if dd['kind'] == 'store' else 'argument'} of {dd['id']}, and no "
                f"reviewed {field} fact shows it is an amount (not a key, owner, flag or identity)")
    if dd["kind"] == "store":
        keyish = sorted(set(dd.get("containers", ["?"])) & (_key_vars(g) | {"?"}))
        if keyish or not dd.get("containers"):
            return f"the store {dd['id']} writes {keyish or 'an unknown variable'}, which chooses a key elsewhere"
    return None


def _block_headers(body, pos):
    """Headers (the text before `{`) of the blocks enclosing body offset pos, innermost first,
    with each block's (open, close) offsets."""
    stack = []
    for i, ch in enumerate(body[:pos]):
        if ch == "{":
            stack.append(i)
        elif ch == "}" and stack:
            stack.pop()
    out = []
    for b in reversed(stack):
        j = max(body.rfind(";", 0, b), body.rfind("{", 0, b), body.rfind("}", 0, b))
        out.append((body[j + 1:b].strip(), b, _balanced(body, b, "{", "}")))
    return out


def _stmt_at(body, pos):
    a = max(body.rfind(";", 0, pos), body.rfind("{", 0, pos), body.rfind("}", 0, pos)) + 1
    ends = [x for x in (body.find(";", pos), body.find("{", pos)) if x >= 0]
    return body[a:min(ends) if ends else len(body)].strip()


_LITERAL_RHS = re.compile(rf"(?:{_LIT}|{_CONST}|address\(0\)|bytes32\(0\))")


def const_arm_ok(root, fn, var):
    """In fn, `var` has one non-constant definition, inside an `if` block; every other
    definition (the default, an `else` arm, a statement outside any `if`) is a literal."""
    f = resolve_fn(root, fn)
    if f is None:
        return f"function {fn} not found, or overloaded without a signature"
    body = f.body
    arms = 0
    q = re.escape(var)
    if re.search(rf"(?<![\w.]){q}\s*:=", body):
        return f"{var} is assigned in inline assembly in {fn}"
    pat = (rf"(?<![\w.])(?:{q}\s*(<<=|>>=|[-+*/%|&^]?=)(?!=)\s*([^;]*)|\(([^()]*\b{q}\b[^()]*)\)\s*=(?!=)"
           rf"|(?:\+\+|--)\s*{q}\b|{q}\s*(?:\+\+|--)|delete\s+{q}\b)")
    for m_ in re.finditer(pat, body):
        rhs = (m_.group(2) or "").strip()
        literal = m_.group(1) == "=" and bool(_LITERAL_RHS.fullmatch(rhs))
        if literal:
            continue
        heads = _block_headers(body, m_.start())
        if not heads or not re.match(r"if\s*\(", heads[0][0]):
            return f"{var} has a non-constant definition outside an if arm in {fn}"
        arms += 1
    if arms != 1:
        return f"{var} has {arms} non-constant definitions in {fn} (one gated arm expected)"
    return None


def append_ok(root, fn, arr, cursor):
    """In fn, the memory array `arr` is declared there, written only at index `cursor`, and
    otherwise used whole (a call argument or an assembly length store): no read by any other
    index, so its positions are append order, never a selection."""
    f = resolve_fn(root, fn)
    if f is None:
        return f"function {fn} not found, or overloaded without a signature"
    body = f.body
    if not re.search(rf"\bmemory\s+{re.escape(arr)}\s*=\s*new\b", body):
        return f"{arr} is not a memory array declared with new in {fn}"
    norm = lambda x: re.sub(r"\s+", "", x)
    for m_ in re.finditer(rf"(?<![\w.]){re.escape(arr)}\b", body):
        nxt = body[m_.end():m_.end() + 1]
        if nxt == "[":
            at = m_.end()
            idx = body[at + 1:_balanced(body, at, "[", "]") - 1]
            if norm(idx) != norm(cursor):
                return f"{arr} is indexed by `{idx.strip()}` in {fn}, not only at the cursor {cursor}"
            if not re.match(r"\s*=(?!=)", body[_balanced(body, at, "[", "]"):]):
                return f"{arr}[{cursor}] is read in {fn}, not only written"
    return None


def _key_exempt(g, line, d):
    """An AMOUNT-RULED R line whose witness shows the input's key role is no selection:
    const-arm:<Contract.fn>;var:<name> or append:<Contract.fn>;array:<name>;cursor:<expr>, tied
    to the row: the decision is in that function, and the variable is the decision's key operand
    (inside the key brackets of an index or store, in the text of a slot or a condition), or the
    decision's text writes `<array>[<cursor>]`."""
    if not line or line.get("kind") == "D" or not line.get("witness"):
        return False
    parts = _parts(line["witness"])
    dd = g.dec[d]
    text = dd.get("text", "")
    norm = lambda x: re.sub(r"\s+", "", x)
    if "const-arm" in parts and "var" in parts:
        f = resolve_fn(g.root, parts["const-arm"])
        if f is None or resolve_fn(g.root, dd["function"]) is not f:
            return False
        q = re.escape(parts["var"])
        if dd["kind"] in ("index", "store"):
            if not re.search(rf"\[[^\[\]]*(?<![\w.]){q}\b[^\[\]]*\]", text):
                return False
        elif not re.search(rf"(?<![\w.]){q}\b", text):
            return False
        return const_arm_ok(g.root, parts["const-arm"], parts["var"]) is None
    if "append" in parts and "array" in parts and "cursor" in parts:
        f = resolve_fn(g.root, parts["append"])
        if f is None or resolve_fn(g.root, dd["function"]) is not f:
            return False
        if norm(f"{parts['array']}[{parts['cursor']}]") not in norm(text):
            return False
        return append_ok(g.root, parts["append"], parts["array"], parts["cursor"]) is None
    return False


def referrer_problem(g, r, v):
    """REFERRER-KEY: v is calldata, and in the named function (fn:<Contract.function>;param:<name>)
    the code is used only as a route lookup (`_referralTarget(code, ...)`), a nonzero test, a
    donor id cast, a returned route, or the referrer binding `_setReferral(...)`, which runs only
    inside an `if (<x> == 0)` block (the one-time binding); never an index, hash or other call."""
    if not v.startswith("CALLDATA:"):
        return f"{v} is not calldata"
    parts = _parts(r["witness"])
    f = resolve_fn(g.root, parts.get("fn", ""))
    pname = parts.get("param", "")
    if f is None or pname not in [x.split()[-1] for x in f.params if x.split()]:
        return f"{parts.get('fn')} not found (or overloaded without a signature), or has no parameter {pname}"
    body, q = f.body, re.escape(pname)
    allowed = [rf"if\s*\(\s*{q}\s*!=\s*bytes32\(\s*0\s*\)\s*\)",
               rf"(?:\([\w\s,]*\)|\w+)\s*=\s*_referralTarget\(\s*{q}\s*,[^;]*\)",
               rf"_setReferral\([^;]*\)", rf"return\b[^;]*",
               rf"uint32\s+\w+\s*=\s*uint32\(\s*uint256\(\s*{q}\s*\)\s*\)"]
    for m_ in re.finditer(rf"(?<![\w.]){q}\b", body):
        st = _stmt_at(body, m_.start())
        if st.split("(")[0].strip() == "function":
            continue
        if re.search(rf"\[[^\]]*\b{q}\b|keccak256|abi\.encode", st) or not any(re.fullmatch(a, st, flags=re.S) for a in allowed):
            return f"{pname} is used as `{st[:80]}` in {f.spec}"
        if st.startswith("_setReferral") and not any(re.fullmatch(r"if\s*\(\s*\w+\s*==\s*0\s*\)", h)
                                                     for h, _o, _c in _block_headers(body, m_.start())):
            return f"_setReferral binds {pname} outside an `if (<x> == 0)` block in {f.spec}"
    return None


def _fn_at(root, loc):
    """The resolved function whose body holds source location `file:line`, or None."""
    rel, line = loc.split(":")[0], int(loc.split(":")[1])
    for (_c, _n), xs in _model(root)["fns"].items():
        for x in xs:
            if x.rel == rel:
                r = _line_range(root, x)
                if r[1] <= line <= r[2]:
                    return x
    return None


def _line_range(root, f):
    """(file, first line, last line) of a resolved function's body."""
    text = _sources(root)[f.rel]
    return f.rel, text.count("\n", 0, f.start) + 1, text.count("\n", 0, f.start + len(f.body)) + 1


def dead_block_problem(root, f, pname, lit, line):
    """None when source line `line` lies in a block of f that `if (<pname>)`, `if (!<pname>)` or
    `if (<pname> ==|!= <literal>)` makes dead when the parameter is `lit`."""
    text = _sources(root)[f.rel]
    body, base = f.body, f.start
    # a local alias `bool v = p ==|!= <literal>;`, declared once, with neither v nor p assigned again
    alias = None
    decls = re.findall(rf"\bbool\s+(\w+)\s*=\s*{re.escape(pname)}\s*(==|!=)\s*([^;]+?)\s*;", body)
    if len(decls) == 1 and LITERAL.fullmatch(decls[0][2].strip()):
        v_, op_, x_ = decls[0]
        vv = _eval_cond(f"{pname}{op_}{x_.strip()}", pname, lit, root)
        # the declaration is v's one write; p is never written (_writes_of: plain, compound,
        # ++/--, delete, tuple)
        if _writes_of(body, v_) == 1 and _writes_of(body, pname) == 0 and vv is not None \
                and not re.search(r"\bassembly\b", body) and \
                not re.search(rf"\bbool\s+{re.escape(v_)}\b[^;]*;[\s\S]*\bbool\s+{re.escape(v_)}\b", body):
            alias = (v_, "true" if vv else "false")
    if _writes_of(body, pname) or re.search(r"\bassembly\b", body):
        return f"{pname} is written in {f.spec} (or the function has inline assembly): the literal may not hold at the branch"
    for m_ in re.finditer(r"\bif\s*\(", body):
        at = m_.end() - 1
        end = _balanced(body, at)
        cond = body[at + 1:end - 1].strip()
        val = _eval_cond(cond, pname, lit, root)
        if val is None and alias:
            val = _eval_cond(cond, alias[0], alias[1], root)
        if val is None:
            continue
        ob = body.find("{", end)
        if ob < 0 or body[end:ob].strip():
            continue
        cb = _balanced(body, ob, "{", "}")
        blocks = [(ob, cb, val is False)]
        rest = body[cb:].lstrip()
        if rest.startswith("else"):
            eb = body.find("{", cb)
            if eb >= 0 and not body[cb:eb].strip()[4:].strip():
                blocks.append((eb, _balanced(body, eb, "{", "}"), val is True))
        for b0, b1, dead in blocks:
            if not dead:
                continue
            # every character of code on the decision's line lies inside the dead block (a line
            # that also holds the condition, a `} else {` or a live arm is not dead)
            ls = 0
            for _i in range(int(line) - 1):
                ls = text.find("\n", ls) + 1
            le = text.find("\n", ls)
            le = len(text) if le < 0 else le
            seg = text[ls:le]
            lo, hi = ls + len(seg) - len(seg.lstrip()), ls + len(seg.rstrip())
            if seg.strip() and base + b0 < lo and hi <= base + b1 - 1:
                return None
    return f"line {line} is not in a block that {pname} = {lit} makes dead in {f.spec}"


_CONSTS: dict = {}


def _const_value(root, name):
    """The integer value of a constant `name` (a qualified name's last part) declared exactly once in
    contracts/ as `constant NAME = <number>;`, else None."""
    if root is None:
        return None
    key = str(root)
    if key not in _CONSTS:
        vals = defaultdict(set)
        for text in _sources(root).values():
            for m_ in re.finditer(r"\bconstant\s+([A-Za-z_]\w*)\s*=\s*(\d[\d_]*|0x[0-9a-fA-F_]+)\s*;", text):
                vals[m_.group(1)].add(int(m_.group(2).replace("_", ""), 0))
            for m_ in re.finditer(r"\bconstant\s+([A-Za-z_]\w*)\s*=", text):
                vals[m_.group(1)].add(None)
        _CONSTS[key] = vals
    got = _CONSTS[key].get(name.split(".")[-1], set()) - {None}
    decl = _CONSTS[key].get(name.split(".")[-1], set())
    return next(iter(got)) if len(got) == 1 and len(decl) == 2 else None


def _eval_cond(cond, pname, lit, root=None):
    """True/False when `cond` is decided by the parameter alone at `lit`, else None. Names are
    compared by their constant values (two names of one value are equal); a name whose value is
    not a single numeric constant decides nothing."""
    cond = cond.replace(" ", "")
    if cond == pname:
        return {"true": True, "false": False}.get(lit)
    if cond == "!" + pname:
        b = {"true": True, "false": False}.get(lit)
        return None if b is None else not b
    m_ = re.fullmatch(rf"{re.escape(pname)}(==|!=)(\w+(?:\.\w+)*)", cond)
    if m_:
        a, b = m_.group(2), lit.replace(" ", "")
        num = lambda x: int(x.replace("_", ""), 0) if re.fullmatch(r"\d[\d_]*|0x[0-9a-fA-F_]+", x) else _const_value(root, x)
        if num(a) is None or num(b) is None:
            if a != b:
                return None        # a name whose value is unknown: not decided by the text
            eq = True
        else:
            eq = num(a) == num(b)
        return eq if m_.group(1) == "==" else not eq
    return None


def _statements(body):
    """Top-level statements of a function body: (text, start offset); a statement that opens a
    block (if, for, while, unchecked) runs to the block's end, and an `else` joins its `if`."""
    out, i, n = [], 1, len(body) - 1
    cur = 1
    depth_p = 0
    while i < n:
        ch = body[i]
        if ch in "([":
            depth_p += 1
        elif ch in ")]":
            depth_p -= 1
        elif ch == "{" and depth_p == 0:
            j = _balanced(body, i, "{", "}")
            k = j
            while k < n and body[k] in " \t\n":
                k += 1
            if body.startswith("else", k):
                i = k + 4
                continue
            out.append((body[cur:j].strip(), cur))
            cur = i = j
            continue
        elif ch == ";" and depth_p == 0:
            out.append((body[cur:i + 1].strip(), cur))
            cur = i + 1
        i += 1
    if body[cur:n].strip():
        out.append((body[cur:n].strip(), cur))
    return [x for x in out if x[0]]


# the base resolvers: (function name, account argument position, caller argument position); they
# return (key, payee, authorized) with authorized true when the caller may act for the account
_BASE_RESOLVERS = {"resolveAccount_g7029": (0, 1), "_account": (0, 1)}
# resolvers that return (key, payee) without a flag: authorization is `if (payee != msg.sender) revert`
_PAYEE_RESOLVERS = {"_accountKeys": 0}
# a bare resolver call counts only when it resolves to the protocol's own resolver (never a
# same-named function of another contract); a receiver call only for the Game's external resolver
_RESOLVER_HOMES = {"_account": "DegenerusGameStorage._account(uint32,address)",
                   "resolveAccount_g7029": "GameFacade.resolveAccount_g7029(uint32,address)",
                   "_accountKeys": "DegenerusGameStorage._accountKeys(uint32)"}
_AUTH: dict = {}
# the deployment the authorization walk follows: a profile name and the contract deployed where
# the walked function runs (internal calls and virtual overrides resolve in that contract), and
# whether the pinned GNRUS donate branch counts (only for its RULED-GIFT form)
_AK = {"profile": None, "ctx": None, "gnrus": False}


def _rfn(root, f, name):
    """`name` resolved as an internal call of f: in the deployed contract the walk runs in when f
    belongs to its chain (so an override there wins), else in f's own chain."""
    c = _AK["ctx"] if _AK["ctx"] and f.contract in _chain(root, _AK["ctx"]) else f.contract
    return resolve_fn(root, f"{c}.{name}")


_PROFILES: dict = {}
# generated contracts whose base the profile selects (scripts/lib/selectProfile.js)
_PROFILE_BASES = {"DegenerusGame": "Game", "CrapsBattle": "Craps", "Coinflip": "Coinflip"}


def _profiles(root):
    """{profile: {address key or alias: deployed contract}} from scripts/lib/deploymentProfiles.js,
    with the generated contracts (DegenerusGame, CrapsBattle, Coinflip) read as the base the profile
    selects (Eip170Game, GlamsterdamGame, ...)."""
    key = str(root)
    if key not in _PROFILES:
        out = {}
        pf = Path(root) / "scripts/lib/deploymentProfiles.js"
        text = pf.read_text() if pf.is_file() else ""
        i = text.find("PROFILES = ")
        try:
            obj = json.JSONDecoder().raw_decode(text[i + len("PROFILES = "):])[0] if i >= 0 else {}
        except ValueError:
            obj = {}
        names = _model(root)["contracts"]
        for prof, rows in obj.items():
            prefix = "Eip170" if prof == "eip170" else prof[:1].upper() + prof[1:]
            amap = {}
            for row in rows:
                c = row.get("contract", "")
                gen = _PROFILE_BASES.get(c)
                if gen and f"{prefix}{gen}" in names:
                    c = f"{prefix}{gen}"
                for a_ in set(row.get("aliases", [])) | {row.get("key")}:
                    amap[a_] = c
            out[prof] = amap
        _PROFILES[key] = out
    return _PROFILES[key]


def _own_wallet_branch(stmt, pname):
    """`if (<p> == 0) ... msg.sender ... return ...;` acts for the caller's own wallet and returns."""
    m_ = re.match(rf"if\s*\(\s*{re.escape(pname)}\s*==\s*0\s*\)", stmt)
    return bool(m_) and "msg.sender" in stmt and re.search(r"\breturn\b", stmt) is not None


_GAME_RECV: dict = {}


def _game_receiver(root, f, recv):
    """True when a cross-contract call's receiver text is the Game: a constant of f's contract
    chain bound to ContractAddresses.GAME, or a cast of such a constant or of
    ContractAddresses.GAME itself. No receiver (an internal call) is accepted."""
    if recv is None:
        return True
    r = recv.strip()
    m_ = re.fullmatch(r"\w+\s*\(\s*([\w.]+)\s*\)", r)
    if m_:
        r = m_.group(1)
    if r == "ContractAddresses.GAME":
        return True
    if not re.fullmatch(r"\w+", r):
        return False
    key = (str(root), f.contract, r)
    if key not in _GAME_RECV:
        mdl, texts = _model(root), _sources(root)
        ok = False
        for c in _chain(root, f.contract):
            info = mdl["contracts"].get(c)
            if not info:
                continue
            seg = texts[info["rel"]][info["start"]:info["end"]]
            if re.search(rf"\bconstant\s+{re.escape(r)}\s*=\s*(?:\w+\s*\(\s*)?ContractAddresses\.GAME\s*\)?\s*;", seg):
                ok = True
                break
        _GAME_RECV[key] = ok
    return _GAME_RECV[key]


def _receiver(stmt, name):
    """The receiver text of `recv.name(` in a statement, or None for a bare call."""
    m_ = re.search(rf"((?:\w+\s*\([\w.\s]*\))|[\w.]+?)\s*\.\s*{re.escape(name)}\s*\(", stmt)
    return m_.group(1) if m_ else None


def _resolver_at(root, f, call, pname, recv=None):
    """True when `call` (name, args) resolves the account `pname` against msg.sender and returns
    the authorized flag third: a base resolver with (pname, msg.sender), or a function of f's
    contract chain whose every path returns a base resolver on its own parameter (after an
    optional own-wallet branch)."""
    name, args = call
    args = [a_.strip() for a_ in args]
    if name in _BASE_RESOLVERS:
        ia, ic = _BASE_RESOLVERS[name]
        if not (len(args) > max(ia, ic) and args[ia] == pname and args[ic] == "msg.sender"):
            return False
        if recv is None:
            h0 = _rfn(root, f, f"{name}({','.join(['uint32', 'address'])})")
            return h0 is not None and h0.spec == _RESOLVER_HOMES.get(name)
        return name == "resolveAccount_g7029" and _game_receiver(root, f, recv)
    if recv is not None:
        return False                 # another contract's (or this., an external self-call's) function
    h = _rfn(root, f, name)
    if h is None or pname not in args:
        return False
    j = args.index(pname)
    if j >= len(h.params):
        return False
    hp = h.params[j].split()[-1]
    rets = [st for st, _o in _statements(h.body)]
    rets = [st for st in rets if not _own_wallet_branch(st, hp)]
    if len(rets) != 1 or not rets[0].startswith("return "):
        return False
    mm = re.match(r"return\s+(?:[\w.()]+\.)?(\w+)\s*\(", rets[0])
    if not mm:
        return False
    at = rets[0].index("(", mm.start(1))
    inner = _split_args(rets[0][at + 1:_balanced(rets[0], at) - 1])
    return _resolver_at(root, h, (mm.group(1), inner), hp, _receiver(rets[0], mm.group(1)))


def _first_call(stmt):
    """(name, [argument text]) of the outermost call on a statement's right-hand side; a cast that
    only names a receiver (`IGame(x).f(..)`) is skipped."""
    rhs = stmt.split("=", 1)[1] if re.search(r"[^=!<>]=[^=]", stmt) else stmt
    for m_ in re.finditer(r"(\w+)\s*\(", rhs):
        at = rhs.index("(", m_.start(1))
        end = _balanced(rhs, at)
        if rhs[end:end + 1] == ".":
            continue
        return m_.group(1), _split_args(rhs[at + 1:end - 1])
    return None, None


def authorizes(root, f, pidx, depth=0, lits=frozenset()):
    """f reverts unless msg.sender may act for its parameter at pidx. After an optional own-wallet
    branch (`if (p == 0) ... msg.sender ... return`), the first statement that uses p either
    assigns `authorized` (third tuple position) from a resolver of p against msg.sender and the
    next statement is `if (!authorized) revert`, or calls a function of f's contract chain that
    authorizes p at the position p is forwarded to. `lits` holds (parameter, literal) pairs the
    call site being followed passes to f (`_literal_ternary`)."""
    key = (id(f), pidx, lits, _AK["profile"], _AK["ctx"], _AK["gnrus"])
    if key in _AUTH:
        return _AUTH[key]
    _AUTH[key] = False
    if pidx >= len(f.params) or depth > 4:
        return False
    p_ = f.params[pidx].split()[-1]
    ok = _authorizes_stmts(root, f, [st for st, _o in _statements(f.body)], p_, depth, lits)
    _AUTH[key] = ok
    return ok


def _site_lits(h, args):
    """(parameter, literal) pairs of a call of h whose argument is `true` or `false`."""
    return frozenset((h.params[i].split()[-1], a_.strip()) for i, a_ in enumerate(args)
                     if i < len(h.params) and a_.strip() in ("true", "false"))


def _writes_of(body, nm):
    """Writes of the name nm in a body: plain or compound assignment, ++/--, delete, or a tuple
    assignment naming it."""
    n = len(re.findall(rf"(?<![\w.]){re.escape(nm)}\s*(?:<<|>>|[-+*/%|&^])?=(?!=)|(?:\+\+|--|delete\s+){re.escape(nm)}\b"
                       rf"|\b{re.escape(nm)}\s*(?:\+\+|--)", body))
    return n + len(re.findall(rf"\(([^()]*\b{re.escape(nm)}\b[^()]*)\)\s*=(?!=)", body))


def _literal_ternary(root, f, st, p_, depth, lits):
    """`h(.., flag ? p : R(p), ..)` where p's only uses in the statement are the two in the ternary,
    flag is a parameter of f that the followed call site passes as the literal `false`, f writes
    flag nowhere and has no inline assembly, the ternary is a whole argument, and R is an internal
    call of f's contract chain that authorizes its single argument p: R(p) then runs on this path."""
    if len(re.findall(rf"(?<![\w.]){re.escape(p_)}\b", st)) != 2 or st.count("?") != 1 or re.search(r"&&|\|\|", st) \
            or f.vis not in ("internal", "private"):
        return False
    for m_ in re.finditer(rf"(?<![\w.!])(\w+)\s*\?\s*{re.escape(p_)}\s*:\s*(\w+)\s*\(", st):
        before = st[:m_.start()].rstrip()
        if not before or before[-1] not in "(,":
            continue
        at = st.index("(", m_.start(2))
        end = _balanced(st, at)
        rargs = [a_.strip() for a_ in _split_args(st[at + 1:end - 1])]
        after = st[end:].lstrip()
        if rargs != [p_] or not after or after[0] not in "),":
            continue
        flag = m_.group(1)
        if (flag, "false") not in lits or flag not in [x.split()[-1] for x in f.params if x.split()]:
            continue
        if _writes_of(f.body, flag) or re.search(r"\bassembly\b", f.body):
            continue
        r_ = _rfn(root, f, m_.group(2))
        if r_ is not None and r_.vis in ("internal", "private") and authorizes(root, r_, 0, depth + 1):
            return True
    return False


def _else_block(stmt):
    """(condition, then-block text, else-block text) of `if (c) {..} else {..}`, or None."""
    m_ = re.match(r"if\s*\(", stmt)
    if not m_:
        return None
    at = stmt.index("(")
    end = _balanced(stmt, at)
    cond = stmt[at + 1:end - 1].strip()
    ob = stmt.find("{", end)
    if ob < 0 or stmt[end:ob].strip():
        return None
    cb = _balanced(stmt, ob, "{", "}")
    rest = stmt[cb:].strip()
    if not rest.startswith("else"):
        return None
    eb = stmt.find("{", cb)
    if eb < 0 or stmt[cb:eb].strip() != "else":
        return None
    return cond, stmt[ob:cb], stmt[eb:_balanced(stmt, eb, "{", "}")]


def _authorizes_stmts(root, f, stmts, p_, depth, lits=frozenset()):
    k = 0
    while k < len(stmts) and not re.search(rf"\b{re.escape(p_)}\b", stmts[k]):
        k += 1
    eb = _else_block(stmts[k]) if k < len(stmts) else None
    if eb and re.fullmatch(rf"{re.escape(p_)}\s*==\s*0", eb[0]) and "msg.sender" in eb[1]:
        # if (p == 0) { own wallet } else { authorize p }
        return _authorizes_stmts(root, f, [st for st, _o in _statements(eb[2])], p_, depth + 1, lits)
    if eb and _AK["gnrus"] and _gnrus_branch(root, f, p_, eb):
        # RULED-GIFT's donate form only: if (buyerId == GNRUS_WALLET_ID) { buyerId stays } else
        # { authorize buyerId } in GamePurchase._purchase (an ALL_CAPS constant branch is never
        # an ACCOUNT-KEY authorization)
        return _authorizes_stmts(root, f, [st for st, _o in _statements(eb[2])], p_, depth + 1, lits)
    if eb and not re.search(rf"\b{re.escape(p_)}\b", eb[0]):
        # if (c) {forward p} else {forward p}: every arm authorizes p
        return all(_authorizes_stmts(root, f, [st for st, _o in _statements(arm)], p_, depth + 1, lits) for arm in eb[1:])
    if k < len(stmts) and _own_wallet_branch(stmts[k], p_):
        k += 1
        while k < len(stmts) and not re.search(rf"\b{re.escape(p_)}\b", stmts[k]):
            k += 1
    ok = False
    eb = _else_block(stmts[k]) if k < len(stmts) else None
    m_ = re.fullmatch(rf"if\s*\(\s*{re.escape(p_)}\s*!=\s*0\s*\)\s*(\{{.*\}})", stmts[k], flags=re.S) if k < len(stmts) else None
    if m_ and not eb:
        # if (p != 0) { authorize p }: p = 0 names no account
        return _authorizes_stmts(root, f, [st for st, _o in _statements(m_.group(1))], p_, depth + 1, lits)
    if k < len(stmts) and not re.match(r"(?:if|for|while|do|unchecked|else|try|assembly)\b|\{", stmts[k]):
        # a plain statement; a block statement authorizes only through the forms above
        st = stmts[k]
        if re.search(r"&&|\|\||\?", st):
            # a short-circuit or conditional may skip the call that authorizes p: only the
            # literal-flag ternary, whose resolver arm the followed call site selects, counts
            return _literal_ternary(root, f, st, p_, depth, lits)
        name, args = _first_call(st)
        lhs = st.split("=", 1)[0] if "=" in st else ""
        third = None
        if lhs.strip().startswith("("):
            parts = _split_args(lhs.strip()[1:lhs.strip().rfind(")")])
            third = parts[2].split()[-1] if len(parts) > 2 and parts[2].split() else None
        second = None
        if lhs.strip().startswith("("):
            parts2 = _split_args(lhs.strip()[1:lhs.strip().rfind(")")])
            second = parts2[1].split()[-1] if len(parts2) > 1 and parts2[1].split() else None
        if name and third == "authorized" and _resolver_at(root, f, (name, args), p_, _receiver(st, name)):
            nxt = stmts[k + 1] if k + 1 < len(stmts) else ""
            ok = bool(re.fullmatch(r"if\s*\(\s*!\s*authorized\s*\)\s*revert\b[^;]*;", nxt))
        elif name in _PAYEE_RESOLVERS and second and args is not None and _receiver(st, name) is None \
                and getattr(_rfn(root, f, f"{name}(uint32)"), "spec", None) == _RESOLVER_HOMES.get(name) \
                and [a_.strip() for a_ in args][_PAYEE_RESOLVERS[name]:_PAYEE_RESOLVERS[name] + 1] == [p_]:
            nxt = stmts[k + 1] if k + 1 < len(stmts) else ""
            ok = bool(re.fullmatch(rf"if\s*\(\s*{re.escape(second)}\s*!=\s*msg\.sender\s*\)\s*revert\b[^;]*;", nxt))
        elif name and args is not None and p_ in [a_.strip() for a_ in args] and _receiver(st, name) is None:
            h = _rfn(root, f, name)
            if h is not None:
                ok = authorizes(root, h, [a_.strip() for a_ in args].index(p_), depth + 1,
                                _site_lits(h, args) if h.vis in ("internal", "private") else frozenset())
        if not ok:
            nxt = stmts[k + 1] if k + 1 < len(stmts) else ""
            fw = _delegate_forward(root, f, st, p_, depth, nxt)
            ok = fw if fw is not None else _nested_resolver(root, f, st, p_, depth)
    return ok


_MODMAP: dict = {}


def _module_map(root):
    """ContractAddresses module constant -> every contract a deployment profile deploys there
    (scripts/lib/deploymentProfiles.js)."""
    key = str(root)
    if key not in _MODMAP:
        out = {}
        pf = Path(root) / "scripts/lib/deploymentProfiles.js"
        text = pf.read_text() if pf.is_file() else ""
        for m_ in re.finditer(r'"key":\s*"(\w+)",\s*"contract":\s*"(\w+)",\s*"aliases":\s*\[([^\]]*)\]', text):
            for a_ in re.findall(r'"(\w+)"', m_.group(3)) + [m_.group(1)]:
                out.setdefault(a_, set()).add(m_.group(2))
        _MODMAP[key] = out
    return _MODMAP[key]


_ASM_REVERT = re.compile(r'assembly\s*(?:\(\s*"[^"]*"\s*\)\s*)?\{(?:\s*let\s+\w+\s*:=[^{}]*?;?)*\s*revert\s*\([^{}]*\)\s*\}',
                         re.S)


def _reverts_block(text):
    """Every path of a block reverts unconditionally: its top-level statements are `if (..) revert
    ..;` lines then a final `revert ..;` or an assembly block that is a bare `revert(..)` (no
    if, switch or loop inside the assembly)."""
    inner = [x for x, _o in _statements(text)]
    if not inner:
        return False
    for x in inner[:-1]:
        if not re.fullmatch(r"if\s*\([^;{}]*\)\s*revert\b[^;{}]*;", x, re.S):
            return False
    return bool(re.fullmatch(r"revert\b[^;{}]*;", inner[-1], re.S) or _ASM_REVERT.fullmatch(inner[-1]))


def _always_reverts(root, f, text):
    """`revert ...;`, a block whose every path reverts unconditionally, or a bare internal call of
    f's chain whose body is such a block (a helper that reverts only on some condition, or reverts
    inside an assembly `if`, does not count)."""
    t = text.strip()
    if t.startswith("{"):
        return _reverts_block(t)
    if re.fullmatch(r"revert\b[^;{}]*;", t, re.S):
        return True
    m_ = re.fullmatch(r"(\w+)\s*\([^;]*\)\s*;", t, flags=re.S)
    h = _rfn(root, f, m_.group(1)) if m_ else None
    return h is not None and _reverts_block(h.body)


def _flag_checked(root, f, flag, after):
    """The text right after a delegatecall statement is `if (!flag) <always reverts>`."""
    m_ = re.match(rf"\s*if\s*\(\s*!\s*{re.escape(flag)}\s*\)", after)
    if not m_:
        return False
    rest = after[m_.end():]
    if rest.lstrip().startswith("{"):
        ob = rest.index("{")
        return _reverts_block(rest[ob:_balanced(rest, ob, "{", "}")])
    stmt = rest[:rest.find(";") + 1] if ";" in rest else rest
    return _always_reverts(root, f, stmt)


def _delegate_forward(root, f, st, p_, depth, nxt=""):
    """For a statement that delegatecalls a ContractAddresses module with
    abi.encodeWithSelector(I.sel.selector, ..p..): True when the module's `sel` (resolved through
    the deployment profile, same arity) authorizes the position p is passed at; False when the
    forward is malformed (p changed or repeated, unknown module, unresolved target); None when
    the statement is no such forward."""
    m_ = re.search(r"abi\s*\.\s*encodeWithSelector\s*\(", st)
    if not m_:
        return None
    at = st.index("(", m_.start())
    args = [a_.strip() for a_ in _split_args(st[at + 1:_balanced(st, at) - 1])]
    sel = re.search(r"(\w+)\s*\.\s*selector$", args[0]) if args else None
    fargs = args[1:]
    if sel is None or fargs.count(p_) != 1 or any(re.search(rf"\b{re.escape(p_)}\b", a_) for a_ in fargs if a_ != p_):
        return False
    consts = set(re.findall(r"ContractAddresses\s*\.\s*(\w+)", st))
    if len(consts) != 1:
        return False
    const = consts.pop()
    if re.search(rf"ContractAddresses\s*\.\s*{const}\s*\.\s*delegatecall\s*\(\s*abi\s*\.\s*encodeWithSelector", st):
        # a direct delegatecall: its success flag is checked next, by a revert on !flag
        fl = re.match(r"\s*\(\s*(?:bool\s+)?(\w+)\s*,", st)
        if not fl or not _flag_checked(root, f, fl.group(1), nxt):
            return False
    else:
        # a helper (module, data) whose body delegatecalls exactly that
        name, hargs = _first_call(st)
        h = _rfn(root, f, name) if name and _receiver(st, name) is None else None
        if h is None or len(h.params) != 2 or not hargs or re.sub(r"\s+", "", hargs[0]) != f"ContractAddresses.{const}":
            return False
        hp = [x.split()[-1] for x in h.params]
        dm = re.search(rf"\(\s*(?:bool\s+)?(\w+)\s*,[^()]*\)\s*=\s*{hp[0]}\s*\.\s*delegatecall\s*\(\s*{hp[1]}\s*\)\s*;", h.body)
        if not dm or not _flag_checked(root, h, dm.group(1), h.body[dm.end():]):
            return False
    if _AK["profile"]:
        # the contract this profile deploys at the constant; a constant the profile aliases to the
        # contract the walk runs in is a delegatecall into itself, never a module's authorization
        one = _profiles(root).get(_AK["profile"], {}).get(const)
        if not one or one == _AK["ctx"]:
            return False
        contracts = {one}
    else:
        contracts = _module_map(root).get(const)
    if not contracts:
        return False
    mdl, texts, reached = _model(root), _sources(root), 0
    for contract in sorted(contracts):
        # every contract a profile deploys at that constant must authorize, except one with no
        # function of that name and no fallback, where the delegatecall reverts
        target = resolve_fn(root, f"{contract}.{sel.group(1)}")
        if target is None:
            chain = _chain(root, contract)
            named = any((c, sel.group(1)) in mdl["fns"] for c in chain)
            # (receive() never runs for a call with a selector payload)
            fb = any(re.search(r"\bfallback\s*\(", texts[mdl["contracts"][c]["rel"]][
                mdl["contracts"][c]["start"]:mdl["contracts"][c]["end"]]) for c in chain if c in mdl["contracts"])
            if named or fb or contract not in mdl["contracts"]:
                return False
            continue
        saved = _AK["ctx"]
        _AK["ctx"] = contract if _AK["profile"] else None
        try:
            ok_t = len(target.params) == len(fargs) and authorizes(root, target, fargs.index(p_), depth + 1)
        finally:
            _AK["ctx"] = saved
        if not ok_t:
            return False
        reached += 1
    return reached > 0


def _nested_resolver(root, f, st, p_, depth):
    """`[p =] outer(..., inner(..p..), ...)` with p used exactly once, as a plain argument of a
    call of f's contract chain that authorizes it: the rest of the statement sees only the
    resolver's result."""
    reassign = re.match(rf"^\s*{re.escape(p_)}\s*=(?!=)", st) is not None
    rhs = re.sub(rf"^\s*{re.escape(p_)}\s*=(?!=)", "", st)
    if len(re.findall(rf"(?<![\w.]){re.escape(p_)}\b", rhs)) != 1:
        return False
    for m_ in re.finditer(r"(?<![\w.])(\w+)\s*\(", rhs):
        at = rhs.index("(", m_.start(1))
        args = [a_.strip() for a_ in _split_args(rhs[at + 1:_balanced(rhs, at) - 1])]
        if p_ in args:
            if re.search(r"\.\s*$", rhs[:m_.start(1)]):
                return False         # a member call: another contract's function
            h = _rfn(root, f, m_.group(1))
            if h is None or not authorizes(root, h, args.index(p_), depth + 1):
                return False
            if not reassign:
                return True
            # p takes the outer call's result: every return of the outer call is the argument the
            # resolver's result was passed at, or the caller's own id
            oname, oargs = _first_call(rhs)
            o = _rfn(root, f, oname) if oname else None
            j = next((i for i, a_ in enumerate(oargs or []) if re.search(rf"(?<![\w.]){re.escape(p_)}\b", a_)), None)
            return o is not None and j is not None and _returns_forwarded_or_caller(o, j)
    return False


def _returns_forwarded_or_caller(h, j):
    """Every return of h is its parameter j (assigned, if at all, only from a call whose first
    argument is msg.sender), or such a call, or a local assigned only from one."""
    if j >= len(h.params):
        return False
    pj = h.params[j].split()[-1]
    others = {x.split()[-1] for i, x in enumerate(h.params) if i != j and x.split()}
    caller = lambda e: re.match(r"\s*(?:[\w.]+\.)?\w+\s*\(\s*msg\.sender\b", e) is not None
    def assigned_from_caller(nm):
        hits = [m_.group(1) for m_ in re.finditer(rf"(?<![\w.]){re.escape(nm)}\s*(?:[-+*/|&^]?=)(?!=)\s*([^;]*)", h.body)]
        hits += [m_.group(2) for m_ in re.finditer(rf"\(([^()]*\b{re.escape(nm)}\b[^()]*)\)\s*=(?!=)\s*([^;]*)", h.body)]
        return all(caller(x) for x in hits), len(hits)
    rets = re.findall(r"\breturn\b([^;]*);", h.body)
    if not rets or re.search(r"\bassembly\b", h.body):
        return False
    for e in (x.strip() for x in rets):
        if caller(e):
            continue
        if not re.fullmatch(r"\w+", e) or e in others:
            return False
        ok, n = assigned_from_caller(e)
        if not ok or (e != pj and n == 0):
            return False
    return True


def _gnrus_branch(root, f, p_, eb):
    """The pinned donate branch: f is GNRUS_GIFT_FN, the condition is `p == GNRUS_GIFT_CONST` with
    that constant declared in f's contract chain, and the then-arm never writes p."""
    fn, const = GNRUS_GIFT_FN
    if f.spec.split("(")[0] != fn or not re.fullmatch(rf"{re.escape(p_)}\s*==\s*{const}", eb[0]):
        return False
    if _writes_of(eb[1], p_) or re.search(r"\bassembly\b", eb[1]):
        return False
    mdl, texts = _model(root), _sources(root)
    for c in _chain(root, f.contract):
        info = mdl["contracts"].get(c)
        if info and re.search(rf"\bconstant\s+{const}\s*=\s*\d+\s*;", texts[info["rel"]][info["start"]:info["end"]]):
            return True
    return False


_WHOLE_DELEGATE = re.compile(r"\(\s*bool\s+(\w+)\s*,\s*bytes\s+memory\s+\w+\s*\)\s*=\s*ContractAddresses\.(\w+)\s*\.\s*"
                             r"delegatecall\s*\(\s*msg\.data\s*\)\s*;")
_ASM_FORWARD = re.compile(r"\{\s*address\s+(\w+)\s*=\s*ContractAddresses\.(\w+)\s*;\s*assembly\s*(?:\(\s*\"[^\"]*\"\s*\)\s*)?\{"
                          r"\s*let\s+(\w+)\s*:=\s*mload\(\s*0x40\s*\)\s*calldatacopy\(\s*\3\s*,\s*0\s*,\s*calldatasize\(\)\s*\)"
                          r"\s*let\s+(\w+)\s*:=\s*delegatecall\(\s*gas\(\)\s*,\s*\1\s*,\s*\3\s*,\s*calldatasize\(\)\s*,\s*0\s*,\s*0\s*\)"
                          r"\s*returndatacopy\(\s*\3\s*,\s*0\s*,\s*returndatasize\(\)\s*\)"
                          r"\s*if\s+iszero\(\s*\4\s*\)\s*\{\s*revert\(\s*\3\s*,\s*returndatasize\(\)\s*\)\s*\}"
                          r"\s*return\(\s*\3\s*,\s*returndatasize\(\)\s*\)\s*\}\s*\}", re.S)


def whole_forward(root, h, depth=0):
    """The ContractAddresses key K when h's body is one whole-calldata forward with a checked flag:
    `(bool ok, bytes memory data) = ContractAddresses.K.delegatecall(msg.data); if (!ok) <reverts>`,
    a call of an internal helper (no arguments) whose body is the assembly calldatacopy /
    delegatecall / `if iszero(ok) { revert }` / return to ContractAddresses.K, or
    `_componentDelegate(ContractAddresses.K, msg.data)` whose helper reverts on a failed flag; also
    a single bare internal call (resolved in the deployed contract) whose body is one of these.
    Else None."""
    stmts = [st for st, _o in _statements(h.body)]
    if len(stmts) == 2:
        m_ = _WHOLE_DELEGATE.fullmatch(stmts[0])
        if m_ and _flag_checked(root, h, m_.group(1), stmts[1]):
            return m_.group(2)
        return None
    if len(stmts) != 1:
        return None
    st = stmts[0]
    m_ = re.fullmatch(r"(\w+)\s*\(\s*\)\s*;", st)
    if m_:
        hh = _rfn(root, h, m_.group(1))
        if hh is not None and hh.vis in ("internal", "private") and not hh.params:
            mm = _ASM_FORWARD.fullmatch(hh.body)
            if mm:
                return mm.group(2)
        return None
    m_ = re.fullmatch(r"(\w+)\s*\(\s*ContractAddresses\.(\w+)\s*,\s*msg\.data\s*\)\s*;", st)
    if m_:
        hh = _rfn(root, h, m_.group(1))
        if hh is None or len(hh.params) != 2:
            return None
        hp = [x.split()[-1] for x in hh.params]
        dm = re.search(rf"\(\s*(?:bool\s+)?(\w+)\s*,[^()]*\)\s*=\s*{hp[0]}\s*\.\s*delegatecall\s*\(\s*{hp[1]}\s*\)\s*;", hh.body)
        if dm and _flag_checked(root, hh, dm.group(1), hh.body[dm.end():]) and \
                not re.search(rf"\b(?:{hp[0]}|{hp[1]})\s*=(?!=)", hh.body[:dm.start()]):
            return m_.group(2)
        return None
    m_ = re.fullmatch(r"(\w+)\s*\(([^;]*)\)\s*;", st, re.S)
    if m_ and depth == 0:
        hh = _rfn(root, h, m_.group(1))
        if hh is not None and hh.vis in ("internal", "private"):
            return whole_forward(root, hh, 1)
    return None


def _account_path(root, g, entry, idx, prof, amap):
    """(function receiving the account on this profile's path, why not) for the entry
    `KEY.name(types)` and its account parameter position: the home function at KEY authorizes it,
    or the home is a whole-calldata forward to one key K (a different contract) whose function of
    the entry's signature authorizes it; resolution in the deployed contracts of the profile."""
    key, sig = entry.split(".", 1)
    home_c = amap.get(key)
    if not home_c:
        return None, f"no contract is deployed at {key} under profile {prof}"
    h = resolve_fn(root, f"{home_c}.{sig}")
    if h is None:
        return None, f"{home_c} (profile {prof}) has no single {sig}"
    _AK.update(profile=prof, ctx=home_c)
    try:
        if idx < len(h.params) and authorizes(root, h, idx):
            return h, None
        k_ = whole_forward(root, h)
        if k_ is None:
            return None, f"{h.spec} (home at {key}, profile {prof}) neither authorizes the account nor forwards the whole calldata to one module with a checked flag"
        tc = amap.get(k_)
        if not tc or tc == home_c:
            return None, f"{h.spec} forwards to {k_}, which profile {prof} deploys {'nowhere' if not tc else 'as the home contract itself'}"
        t = resolve_fn(root, f"{tc}.{sig}")
        if t is None:
            return None, f"{tc} (at {k_}, profile {prof}) has no single {sig}"
        _AK.update(ctx=tc)
        if idx < len(t.params) and authorizes(root, t, idx):
            return t, None
        return None, f"{t.spec} (at {k_}, profile {prof}) does not authorize the account against msg.sender"
    finally:
        _AK.update(profile=None, ctx=None)


def gnrus_gift_problem(facts, g, parts, d, v, w):
    """RULED-GIFT's donate form (form:gnrus): the input is the buyer id of a pinned purchase entry
    (GNRUS_GIFT_ENTRIES), written by that entry; under every profile the id reaches
    GamePurchase._purchase unchanged, whose first use of it is `if (buyerId == GNRUS_WALLET_ID)
    { the GNRUS id stays } else { authorize it }` (the walk accepts that one constant branch and
    no other); the decision lies in _purchase or a function it runs (the donate arm continues
    into them); and the line's witness test exists, calls the entry and has execution evidence
    (witness_evidence_problem)."""
    pin = GNRUS_GIFT_ENTRIES.get(w)
    if pin is None or v not in (f"CALLDATA:{w}#{pin[0]}", f"CALLDATA:{w}##p{pin[1]}"):
        return f"{v} by {w} is not the buyer id of a pinned GNRUS donate entry ({sorted(GNRUS_GIFT_ENTRIES)})"
    profs = _profiles(g.root)
    if not profs:
        return "no deployment profiles (scripts/lib/deploymentProfiles.js)"
    _AK["gnrus"] = True
    try:
        for prof, amap in sorted(profs.items()):
            _got, why = _account_path(g.root, g, w, pin[1], prof, amap)
            if why:
                return f"the buyer id does not reach the pinned donate branch unchanged: {why}"
    finally:
        _AK["gnrus"] = False
    fn = g.dec[d]["function"].split("(")[0]
    pf = [x for (c_, n_), xs in _model(g.root)["fns"].items() if c_ == GNRUS_GIFT_FN[0].split(".")[0]
          and n_ == GNRUS_GIFT_FN[0].split(".")[1] for x in xs]
    if len(pf) != 1:
        return f"{GNRUS_GIFT_FN[0]} is missing or overloaded"
    if fn != GNRUS_GIFT_FN[0] and fn.split(".")[-1] not in fn_closure(g.root, pf[0].spec):
        return f"{d} is neither in {GNRUS_GIFT_FN[0]} nor in a function it runs (not on the donate arm)"
    # the entry's foil arm never takes the donate branch: a decision it can run is no gift row
    ff = [x for (c_, n_), xs in _model(g.root)["fns"].items() if c_ == GNRUS_GIFT_FOIL_ARM.split(".")[0]
          and n_ == GNRUS_GIFT_FOIL_ARM.split(".")[1] for x in xs]
    if len(ff) != 1:
        return f"the foil arm {GNRUS_GIFT_FOIL_ARM} is missing or overloaded (the pin is stale)"
    if fn.split(".")[-1] in fn_closure(g.root, ff[0].spec):
        return f"{d} also lies on the entry's foil arm ({GNRUS_GIFT_FOIL_ARM}), which never takes the donate branch"
    ref = parts.get("test")
    if not ref or not test_exists(g.root, ref) or not _TEST_NAME.fullmatch(ref.split("::", 1)[1]):
        return f"witness test missing or not a test* or invariant* function ({ref})"
    return _binding_problem(facts, g, ref, d, v, w) or witness_evidence_problem(facts, g, parts, d, v, w)


def account_key_problem(g, r, d, v, w):
    """ACCOUNT-KEY: v is an entry's account parameter (`fn:<Contract.function>;param:<name>` names
    the function that receives it; an unnamed facade parameter `##pN` maps to position N). Under
    every deployment profile, the home function the entry's address runs (resolved in the deployed
    contract, virtual overrides included) authorizes it against msg.sender before any other use
    (`authorizes`), or is one whole-calldata forward with a checked flag to one module key whose
    deployed function of the entry's signature authorizes it; the named function is that home or
    that module function on every profile. In an index, slot, store, target or outside-call
    decision it is only in the key slice. That a hash or modulo never takes it rests on review
    (the analysis lists only ambient values there)."""
    parts = _parts(r["witness"])
    fn, pname = parts.get("fn", ""), parts.get("param", "")
    if not v.startswith("CALLDATA:") or "." not in fn or \
            v[len("CALLDATA:"):].split("(")[0].split(".")[-1] != fn.split(".")[1].split("(")[0]:
        return f"{v} is not a parameter of {fn}"
    f = resolve_fn(g.root, fn)
    if f is None:
        return f"function {fn} not found in contracts/, or overloaded without a signature"
    if w != v[len("CALLDATA:"):].split("#", 1)[0]:
        return f"{v} is the calldata of another entry than the writer {w}"
    names = [x.split()[-1] if len(x.split()) > 1 else "" for x in f.params]
    m_ = re.search(r"##p(\d+)$", v)
    if m_:
        idx = int(m_.group(1))
        if idx >= len(names) or names[idx] != pname:
            return f"parameter {idx} of {fn} is not {pname}"
    elif not v.endswith(f"#{pname}") or pname not in names:
        return f"{v} is not the parameter {pname} of {fn}"
    else:
        idx = names.index(pname)
    entry = v[len("CALLDATA:"):].split("#", 1)[0]
    profs = _profiles(g.root)
    if not profs:
        return "no deployment profiles (scripts/lib/deploymentProfiles.js)"
    for prof, amap in sorted(profs.items()):
        got, why = _account_path(g.root, g, entry, idx, prof, amap)
        if why:
            return why
        # the named function is the one that authorizes: the module target of a whole-calldata
        # forward, or the home or a function the home runs (an internal or selector forward)
        if got is not f and not (got.contract == amap.get(entry.split(".")[0]) or got.contract in
                                 _chain(g.root, amap.get(entry.split(".")[0], ""))) or \
                got is not f and f.name not in fn_closure(g.root, got.spec):
            return f"under profile {prof} the account reaches {got.spec}, and the named {f.spec} is not on its path"
    dd = g.dec[d]
    sel_in = dd.get("selector_inputs")
    if not isinstance(sel_in, list):
        return f"no selector facts (selector_inputs) for {d} (fails closed)"
    # a guard only (not in the decision's data or key-choice slice) decides whether the access runs
    if dd["kind"] in ("index", "slot", "target") and v in dd.get("data_inputs", [v]) \
            and v not in sel_in:
        return f"{v} reaches {dd['kind']} decision {d} outside its key"
    if dd["kind"] in ("store", "outside-call-arg") and v in dd.get("mixed_inputs", [v]):
        # a store keyed by the id whose stored value is a literal: the mixing is in the key alone
        if not (dd["kind"] == "store" and v in sel_in and _literal_store(g.root, dd) is None):
            return f"{v} is mixed with word data in {dd['kind']} decision {d}" + \
                (f" ({_literal_store(g.root, dd)})" if dd["kind"] == "store" and v in sel_in else "")
    if dd["kind"] not in ("store", "outside-call-arg"):
        return mix_problem(dd, v)
    return None


_STORE_LHS = r"[\w.()]+(?:\[[^\[\]]*\])+"


def _literal_store(root, dd):
    """None when a store decision's statement writes a number, true/false or a hex literal into a
    keyed element (`x[k] = 1`, `x[k] += 1`, `x[k]++`), checked at the decision's source line in
    its function: the stored value then carries only the element's own old value and a constant,
    so an input in the store's key slice reaches no stored value. The facts' data and mixing sets
    join the key and the value, so nothing broader is provable from them."""
    t = dd.get("text", "").strip()
    m_ = re.fullmatch(rf"(?:\+\+|--)\s*({_STORE_LHS})|({_STORE_LHS})\s*(?:\+\+|--|(?:<<|>>|[-+*/%|&^])?=(?!=)\s*([^=;]+))", t)
    if not m_ or (m_.group(3) is not None and not re.fullmatch(_LIT, m_.group(3).strip())):
        return f"the stored value of `{t}` is not a literal"
    f = resolve_fn(root, dd.get("function", ""))
    if f is None:
        return f"function {dd.get('function')} not found, or overloaded without a signature"
    rel, l0, l1 = _line_range(root, f)
    ln = int(dd.get("line", 0) or 0)
    lines = _sources(root)[rel].split("\n")
    norm = lambda x: re.sub(r"\s+", "", x)
    if not (l0 <= ln <= l1) or not re.search(rf"(?:^|[;{{}}]){re.escape(norm(t))};", norm(lines[ln - 1])):
        return f"`{t}` is not at line {ln} of {f.spec}"
    return None


LITERAL = re.compile(rf"{_LIT}|{_CONST}|(?:u?int\d*|bytes\d*|address|bool|[A-Z]\w*)\(\s*(?:{_LIT}|{_CONST})\s*\)")
# an external function whose callers are protocol contracts: a revert unless msg.sender is one
_SG_K = r"(?:ContractAddresses\.[A-Z_]+|address\(this\))"
_SG_COND = rf"\s*msg\.sender\s*!=\s*{_SG_K}\s*(?:&&\s*msg\.sender\s*!=\s*{_SG_K}\s*)*"
_SG_STMT = re.compile(rf"if\s*\({_SG_COND}\)\s*(?:revert\b[^;{{}}]*;|\{{\s*revert\b[^;{{}}]*;\s*\}})", re.S)


def system_guarded(body):
    """A top-level statement of the body (or modifier body) reverts unless msg.sender is a
    protocol contract: `if (msg.sender != A [&& msg.sender != B ...]) revert ...;`, nothing else in
    the condition (a guard nested in a branch, or weakened by another && or || term, counts not)."""
    return any(_SG_STMT.fullmatch(st) for st, _o in _statements(body))


SYSTEM_GUARD = re.compile(r"msg\.sender\s*!=\s*(?:ContractAddresses\.[A-Z_]+|address\(this\))[^;{]*\)\s*revert"
                          r"|if\s*\(\s*msg\.sender\s*!=\s*(?:ContractAddresses\.[A-Z_]+|address\(this\))")


# -- the source model: contracts, functions and modifiers of contracts/ (comments and string
# literals blanked), resolved by exact name, signature and inheritance ---------------------------
_KW = {"external", "public", "internal", "private", "view", "pure", "payable", "returns", "virtual",
       "override", "memory", "calldata", "storage", "constant", "immutable"}
_MODEL: dict = {}
_SRC: dict = {}


def _strip_comments(text):
    """Comments and the contents of string literals blanked (line breaks kept)."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join(ch if ch == "\n" else " " for ch in text[i:j]))
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and text[j] != c:
                j += 2 if text[j] == "\\" else 1
            out.append(c + " " * (min(j, n) - i - 1) + (c if j < n else ""))
            i = j + 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _sources(root):
    key = str(root)
    if key not in _SRC:
        out = {}
        for p_ in sorted((root / "contracts").rglob("*.sol")):
            rel = p_.relative_to(root / "contracts")
            if set(rel.parts) & {"interfaces", "mocks", "test"} or "Lens" in p_.name:
                continue
            out[str(rel)] = _strip_comments(p_.read_text())
        _SRC[key] = out
    return _SRC[key]


def _balanced(text, i, open_="(", close=")"):
    """Index just past the bracket that closes the one at text[i]."""
    depth = 0
    for j in range(i, len(text)):
        if text[j] == open_:
            depth += 1
        elif text[j] == close:
            depth -= 1
            if depth == 0:
                return j + 1
    return len(text)


def _split_args(text):
    out, depth, cur = [], 0, ""
    for ch in text:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur)
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur)
    return out


def _ptype(decl):
    """Type of a parameter declaration, without location or contract qualifier."""
    toks = [t for t in decl.split() if t not in ("memory", "calldata", "storage", "payable")]
    t = toks[0] if toks else ""
    return t.split(".")[-1]


class _Fn:
    def __init__(self, contract, name, params, head, body, start, rel):
        self.contract, self.name, self.params, self.head, self.body = contract, name, params, head, body
        self.start, self.rel = start, rel
        self.types = [_ptype(x) for x in params]
        self.vis = next((x for x in ("external", "public", "internal", "private") if re.search(rf"\b{x}\b", head)),
                        "internal")

    @property
    def spec(self):
        return f"{self.contract}.{self.name}({','.join(self.types)})"


def _model(root):
    key = str(root)
    if key in _MODEL:
        return _MODEL[key]
    contracts, fns, mods = {}, defaultdict(list), {}
    for rel, text in _sources(root).items():
        for m_ in re.finditer(r"\b(abstract\s+contract|contract|library|interface)\s+(\w+)\s*(is\s+[^{]*)?\{", text):
            ckind, name = m_.group(1).split()[-1], m_.group(2)
            ob = m_.end() - 1
            cb = _balanced(text, ob, "{", "}")
            bases = [b_.strip().split("(")[0].strip() for b_ in (m_.group(3) or "")[2:].split(",") if b_.strip()]
            contracts[name] = {"rel": rel, "start": ob, "end": cb, "bases": bases, "kind": ckind}
            depth, i = 0, ob
            while i < cb:
                ch = text[i]
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                elif depth == 1 and text.startswith(("function", "modifier"), i) and \
                        (i == 0 or not (text[i - 1].isalnum() or text[i - 1] == "_")):
                    mm = re.match(r"(function|modifier)\s+(\w+)\s*(\()?", text[i:])
                    if mm:
                        kind, fname = mm.group(1), mm.group(2)
                        at = i + mm.end() - 1 if mm.group(3) else None
                        end = _balanced(text, at) if at is not None else i + mm.end()
                        params = [x.strip() for x in _split_args(text[at + 1:end - 1])] if at is not None else []
                        hb = text.find("{", end)
                        semi = text.find(";", end)
                        if hb >= 0 and not (0 <= semi < hb):
                            bend = _balanced(text, hb, "{", "}")
                            if kind == "function":
                                fns[(name, fname)].append(_Fn(name, fname, params, text[end:hb], text[hb:bend], hb, rel))
                            else:
                                mods[(name, fname)] = text[hb:bend]
                            i = bend
                            continue
                i += 1
    _MODEL[key] = {"contracts": contracts, "fns": fns, "mods": mods}
    return _MODEL[key]


_CHAIN: dict = {}
_KIDS: dict = {}
_SITES: dict = {}


def _chain(root, cname):
    """cname and its bases, most derived first."""
    key = (str(root), cname)
    if key not in _CHAIN:
        seen = []
        stack = [cname]
        while stack:
            c = stack.pop(0)
            if c in seen:
                continue
            seen.append(c)
            stack.extend(_model(root)["contracts"].get(c, {}).get("bases", []))
        _CHAIN[key] = seen
    return _CHAIN[key]


def _children(root, cname):
    key = (str(root), cname)
    if key not in _KIDS:
        _KIDS[key] = {c for c in _model(root)["contracts"] if cname in _chain(root, c)}
    return _KIDS[key]


def _arg_type(arg):
    """A coarse type of an argument expression, or None when it cannot be told from the text."""
    a = arg.strip()
    if a in ("true", "false") or a.startswith("!"):
        return "bool"
    if a == "msg.sender" or a.startswith("address("):
        return "address"
    if re.fullmatch(r"\d[\d_]*|0x[0-9a-fA-F_]{1,64}", a):
        return "int"
    m_ = re.fullmatch(r"(u?int\d*|bytes\d*|bool|address)\s*\(.*\)", a, flags=re.S)
    return {"bool": "bool", "address": "address"}.get(m_.group(1), "int") if m_ else None


def _cat(t):
    """Overload category of a type: bool, address, int, or the type itself."""
    if t == "bool":
        return "bool"
    if t.startswith("address"):
        return "address"
    if re.match(r"(u?int|bytes\d)", t):
        return "int"
    return t


def _fits(args, f, env=None):
    """No argument whose type the text shows (a literal, a cast, or a parameter or local of the
    calling function) contradicts f's parameter type."""
    for a_, t in zip(args, f.types):
        a = a_.strip()
        k = _arg_type(a)
        if k is None and env and a in env:
            k = _cat(env[a])
        if k is None:
            continue
        ct = _cat(t)
        if k == "int" and ct == "int" or k == "bool" and ct == "bool" or k == "address" and (ct == "address" or t[:1].isupper()):
            continue
        if k == ct:
            continue
        return False
    return True


def _env_of(root, cname, pos):
    """Declared types of the parameters and locals of the function around source offset pos."""
    for g in (x for (c, _n), xs in _model(root)["fns"].items() if c == cname for x in xs):
        if g.start <= pos < g.start + len(g.body):
            env = {}
            for decl in g.params:
                if len(decl.split()) >= 2:
                    env[decl.split()[-1]] = _ptype(decl)
            for m_ in re.finditer(r"\b([A-Za-z_][\w.]*(?:\[\d*\])*)\s+(?:memory\s+|storage\s+|calldata\s+)?"
                                  r"([A-Za-z_]\w*)\s*(?=[=;,)])", g.body):
                if m_.group(1) not in ("return", "returns", "emit", "revert", "delete", "new", "else"):
                    env.setdefault(m_.group(2), m_.group(1).split(".")[-1])
            return env
    return {}


def resolve_fn(root, spec):
    """The function `Contract.name` or `Contract.name(type,...)` (declared there or inherited), or
    None when it is missing or the name is overloaded and no signature says which."""
    m_ = re.fullmatch(r"(\w+)\.(\w+)(?:\((.*)\))?", spec)
    if not m_:
        return None
    cname, fname, types = m_.group(1), m_.group(2), m_.group(3)
    cands = []
    for c in _chain(root, cname):
        cands = _model(root)["fns"].get((c, fname), [])
        if cands:
            break
    if types is not None:
        want = [t.split(".")[-1].replace(" ", "") for t in _split_args(types)] if types.strip() else []
        cands = [f for f in cands if f.types == want]
    return cands[0] if len(cands) == 1 else None


def source_function(root, fn):
    """(parameter declarations, body, visibility) of a resolved function, or None."""
    f = resolve_fn(root, fn)
    return (f.params, f.body, f.vis) if f else None


def call_sites(root, fn):
    """[(file:line, [argument text])] for every call of the resolved function (same arity, in the
    contracts that can call it: its contract's descendants, any contract for an external or public
    function, `Library.name(` and `x.name(` (using-for) for a library), or None when the function
    is missing or a call could also be a same-arity overload whose parameter types it fits."""
    f = resolve_fn(root, fn)
    if f is None:
        return None
    key = (str(root), id(f))
    if key not in _SITES:
        _SITES[key] = _call_sites_of(root, f)
    return _SITES[key]


def _call_sites_of(root, f):
    mdl = _model(root)
    scope = _children(root, f.contract)
    lib = mdl["contracts"].get(f.contract, {}).get("kind") == "library"
    others = [g for (c, nme), gs in mdl["fns"].items() for g in gs if nme == f.name and g is not f]
    out = []
    texts = _sources(root)
    for cname, info in mdl["contracts"].items():
        internal_ok = cname in scope
        if not internal_ok and f.vis not in ("external", "public") and not lib:
            continue
        text = texts[info["rel"]]
        seg = text[info["start"]:info["end"]]
        for m_ in re.finditer(rf"(?<![\w]){re.escape(f.name)}\s*\(", seg):
            pos = info["start"] + m_.start()
            before = text[max(0, pos - 12):pos]
            if re.search(r"\b(?:function|modifier)\s*$", before):
                continue
            member = text[pos - 1] == "." if pos else False
            recv = re.search(r"(\w+)\s*\.$", text[max(0, pos - 64):pos]) if member else None
            at = info["start"] + m_.end() - 1
            args = _split_args(text[at + 1:_balanced(text, at) - 1])
            if lib and member and recv and recv.group(1) == f.contract:
                pass                                   # Library.name(args)
            elif lib and member and len(args) == len(f.params) - 1:
                args = [recv.group(1) if recv else "?"] + args   # x.name(args) through using-for
            elif member and f.vis not in ("external", "public"):
                continue
            elif not member and not internal_ok:
                continue
            env = _env_of(root, cname, pos) if others else None
            if len(args) != len(f.params) or not _fits(args, f, env):
                continue
            if any(len(g.params) == len(args) and _fits(args, g, env)
                   and (g.contract in _chain(root, cname) or f.vis in ("external", "public") and member) for g in others):
                return None
            out.append((f"{info['rel']}:{text.count(chr(10), 0, pos) + 1}", args))
    return out


def literal_bound(root, dd):
    """A control decision whose condition is a bare parameter (or its negation) of its function
    and every call passes a literal for it (call sites complete: _sites_complete)."""
    t = re.sub(r"^!\s*", "", dd.get("text", "").strip())
    f = resolve_fn(root, dd.get("function", ""))
    if not re.fullmatch(r"\w+", t) or f is None:
        return False
    names = [x.split()[-1] if x.split() else "" for x in f.params]
    if t not in names or _sites_complete(root, f):
        return False
    sites = call_sites(root, f.spec)
    i = names.index(t)
    return bool(sites) and all(i < len(a) and LITERAL.fullmatch(a[i].strip()) for _l, a in sites)


def _sites_complete(root, f):
    """None when call_sites can be the whole set of f's calls: f is internal or private (or external
    behind a revert unless msg.sender is a protocol contract), and no
    source dispatches its name by selector (`.f.selector`, encodeCall(X.f, encodeWithSignature("f(")."""
    if f.vis not in ("internal", "private") and not (system_guarded(f.body) or modifier_guard(root, f.spec)):
        return f"{f.spec} is {f.vis} with no sender guard: outside callers pass any value"
    for text in _sources(root).values():
        if re.search(rf"\.\s*{re.escape(f.name)}\s*\.\s*selector\b|encodeCall\s*\(\s*[\w.]*\.{re.escape(f.name)}\s*,", text):
            return f"{f.name} is dispatched by selector somewhere: its call sites are not all visible"
    # a signature string (blanked in the source model) also dispatches it
    for p_ in sorted((Path(root) / "contracts").rglob("*.sol")):
        raw = p_.read_text(errors="replace")
        if re.search(rf"(?:encodeWithSignature|keccak256|bytes4)\s*\(\s*(?:bytes\s*\(\s*)?\"{re.escape(f.name)}\(", raw):
            return f"{f.name} is dispatched by a signature string somewhere: its call sites are not all visible"
    return None


def is_view(root, fn):
    f = resolve_fn(root, fn)
    return bool(f) and bool(re.search(r"\b(?:view|pure)\b", f.head))


def modifier_guard(root, fn):
    """A modifier in fn's header (resolved in its contract's inheritance chain) whose body reverts
    unless msg.sender is a protocol contract."""
    f = resolve_fn(root, fn)
    if f is None:
        return False
    mods = _model(root)["mods"]
    for name in re.findall(r"\b([A-Za-z_]\w*)\b", re.sub(r"returns\s*\([^)]*\)", "", f.head)):
        if name in _KW:
            continue
        body = next((mods[(c, name)] for c in _chain(root, f.contract) if (c, name) in mods), None)
        if body and (system_guarded(body) or any(re.fullmatch(
                r"require\s*\(\s*msg\.sender\s*==\s*(?:ContractAddresses\.[A-Z_]+|address\(this\))\s*(?:,[^;]*)?\)\s*;", st)
                for st, _o in _statements(body))):
            return True
    return False


_REGLEN: dict = {}


def registry_length_ok(root):
    """The wallet table's length is read in contracts/ (Lens aside) only as `position =
    wallets.length` in _registerWallet and in _requireAllocated's revert, and its slot reaches
    extsload only from the Affiliate's code checks."""
    key = str(root)
    if key not in _REGLEN:
        ok = True
        hits = []
        for rel, text in _sources(root).items():
            for m_ in re.finditer(r"\bwallets\.length\b", text):
                hits.append((rel, text[max(0, text.rfind("\n", 0, m_.start())):text.find("\n", m_.end())].strip()))
            if "OWNERS_SLOT" in text and not rel.endswith(("DegenerusAffiliate.sol", "WalletTableLib.sol")):
                ok = False
        allowed = {"uint256 position = wallets.length;", "if (id == 0 || id >= wallets.length) revert E();"}
        ok = ok and bool(hits) and all(h[1] in allowed for h in hits)
        _REGLEN[key] = ok
    return _REGLEN[key]


_REGEXT: dict = {}


def registry_extsload_use_ok(root, dd=None):
    """The wallet table's length reaches the Game's extsload only as the Affiliate's code checks:
    every extsload_g2807007 call in contracts/ whose slot names WalletTableLib.OWNERS_SLOT is in
    DegenerusAffiliate, reads exactly `bytes32(WalletTableLib.OWNERS_SLOT)`, and is compared with
    `<=` against the id it bounds (an exit when the id is not yet allocated); at least one exists.
    (Element reads at OWNERS_BASE + id are no length read.)"""
    key = str(root)
    if key not in _REGEXT:
        uses = []
        for p_ in sorted((Path(root) / "contracts").rglob("*.sol")):
            raw = _strip_comments(p_.read_text(errors="replace"))
            for m_ in re.finditer(r"extsload_g2807007\s*\(", raw):
                at = m_.end() - 1
                end = _balanced(raw, at)
                arg = raw[at + 1:end - 1]
                if "OWNERS_SLOT" not in arg:
                    continue
                op = re.match(r"[\s)]*(<=|<|>=|>|==|!=)?", raw[end:]).group(1)
                cm = [c for c, i in _model(root)["contracts"].items()
                      if i["rel"] == str(p_.relative_to(Path(root) / "contracts")) and i["start"] <= at < i["end"]]
                uses.append((cm[0] if cm else "?", arg, op))
        _REGEXT[key] = bool(uses) and all(c == "DegenerusAffiliate" and op == "<=" and
                                          re.fullmatch(r"\s*bytes32\s*\(\s*WalletTableLib\.OWNERS_SLOT\s*\)\s*", a_)
                                          for c, a_, op in uses)
    return _REGEXT[key]


def _raw_body(root, f):
    """f's body as written (string literals kept, comments blanked by position)."""
    raw = (Path(root) / "contracts" / f.rel).read_text()
    return raw[f.start:f.start + len(f.body)]


_GAS: dict = {}


def gas_pins_ok(root):
    """scripts/lib/check_gas_meter.py passes on the tree: every gas read is a reviewed statement
    (chunk admission or miner accounting) and the ticket drains read no ambient value."""
    key = str(root)
    if key not in _GAS:
        import contextlib
        import io
        import os
        import check_gas_meter
        cwd = os.getcwd()
        try:
            os.chdir(root)
            with contextlib.redirect_stdout(io.StringIO()):
                _GAS[key] = check_gas_meter.main() == 0
        except Exception:
            _GAS[key] = False
        finally:
            os.chdir(cwd)
    return _GAS[key]


_SEALS: dict = {}
_STALL: dict = {}


def swap_stall_problem(root):
    """None when the coordinator swap is enforced behind the VRF stall, from the source: the
    Game's getter returns lastVrfProcessedTimestamp; DegenerusAdmin.propose takes
    `stall = block.timestamp - uint256(lastVrf)` from it and reverts NotStalled when stall is below
    ADMIN_STALL_THRESHOLD (owner path) or COMMUNITY_STALL_THRESHOLD (community path), both before
    the proposal is created; DegenerusAdmin.vote exits (kills the proposal and returns) when
    `block.timestamp - uint256(lastVrf) < ADMIN_STALL_THRESHOLD` before any _executeSwap; and both
    thresholds are constants of at least one hour."""
    key = str(root)
    if key in _STALL:
        return _STALL[key]
    why = None
    getter = resolve_fn(root, "GameFacade.lastVrfProcessed")
    prop, vote = resolve_fn(root, "DegenerusAdmin.propose"), resolve_fn(root, "DegenerusAdmin.vote")
    adm = _model(root)["contracts"].get("DegenerusAdmin")
    text = _sources(root)[adm["rel"]][adm["start"]:adm["end"]] if adm else ""
    nrm = lambda x: re.sub(r"\s+", " ", x)
    if getter is None or not re.fullmatch(r"\{\s*return\s+lastVrfProcessedTimestamp\s*;\s*\}", getter.body):
        why = "GameFacade.lastVrfProcessed does not return lastVrfProcessedTimestamp"
    elif prop is None or vote is None:
        why = "DegenerusAdmin.propose or vote not found"
    else:
        for c, unit_ok in (("ADMIN_STALL_THRESHOLD", True), ("COMMUNITY_STALL_THRESHOLD", True)):
            m_ = re.search(rf"\bconstant\s+{c}\s*=\s*(\d+)\s*(hours|days)\s*;", text)
            if not m_ or int(m_.group(1)) < 1:
                why = f"{c} is not a constant of at least one hour"
        pb = nrm(prop.body)
        created = pb.find("++proposalCount")
        lv = pb.find("lastVrf = gameAdmin.lastVrfProcessed();")
        st = pb.find("stall = block.timestamp - uint256(lastVrf);")
        guards = [m_.start() for m_ in re.finditer(r"if \( ?stall < (?:ADMIN|COMMUNITY)_STALL_THRESHOLD ?\) revert NotStalled\(\);", pb)]
        arms = re.search(r"if \( ?ownerPath ?\) \{ if \( ?stall < ADMIN_STALL_THRESHOLD ?\) revert NotStalled\(\);[^{}]*\} else \{ "
                         r"if \( ?stall < COMMUNITY_STALL_THRESHOLD ?\) revert NotStalled\(\);", pb)
        if why is None and not (0 <= lv < st and len(guards) == 2 and arms and all(st < x < created for x in guards)):
            why = "propose does not revert below the stall threshold on both paths before creating the proposal"
        vb = nrm(vote.body)
        lv = vb.find("lastVrf = gameAdmin.lastVrfProcessed();")
        km = re.search(r"if \( ?block\.timestamp - uint256\(lastVrf\) < ADMIN_STALL_THRESHOLD \|\|[^{]*\) \{([^{}]*)\}", vb)
        ex = vb.find("_executeSwap(")
        if why is None and not (0 <= lv and km and lv < km.start() and re.search(r"\breturn ?;", km.group(1))
                                and "_executeSwap" not in km.group(1) and km.end() < ex):
            why = "vote does not exit below the stall threshold before executing the swap"
        if why is None:
            why = _stall_structure_problem(prop, vote)
    _STALL[key] = why
    return why


def _stall_structure_problem(prop, vote):
    """The stall guards stand at the top level of propose and vote (never nested under another
    condition), in order, and stall, lastVrf and ownerPath are written only by their declarations
    (no reassignment, no inline assembly)."""
    nrm = lambda x: re.sub(r"\s+", " ", x).strip()
    for f, names in ((prop, ("stall", "lastVrf", "ownerPath")), (vote, ("lastVrf",))):
        if re.search(r"\bassembly\b", f.body):
            return f"{f.name} has inline assembly"
        for nm in names:
            if _writes_of(f.body, nm) != 1:
                return f"{nm} is written {_writes_of(f.body, nm)} times in {f.name} (only its declaration may write it)"
    tops = [nrm(st) for st, _o in _statements(prop.body)]
    idx = lambda pred: next((i for i, t in enumerate(tops) if pred(t)), -1)
    i1 = idx(lambda t: t == "uint48 lastVrf = gameAdmin.lastVrfProcessed();")
    i2 = idx(lambda t: t == "uint256 stall = block.timestamp - uint256(lastVrf);")
    i3 = idx(lambda t: t.startswith("if (ownerPath)"))
    i4 = idx(lambda t: "++proposalCount" in t)
    if not (0 <= i1 < i2 < i3 < i4):
        return "propose: the stall read, the stall, the ownerPath guards and the proposal are not top-level statements in that order"
    raw3 = next(st for st, _o in _statements(prop.body) if nrm(st).startswith("if (ownerPath)"))
    eb = _else_block(raw3)
    if not eb:
        return "propose: the ownerPath guard has no else arm"
    for arm, c in ((eb[1], "ADMIN_STALL_THRESHOLD"), (eb[2], "COMMUNITY_STALL_THRESHOLD")):
        first = [nrm(x) for x, _o in _statements(arm)][:1]
        if first != [f"if (stall < {c}) revert NotStalled();"]:
            return f"propose: the {c} guard is not the first statement of its arm"
    tops = [nrm(st) for st, _o in _statements(vote.body)]
    j1 = idx(lambda t: t == "uint48 lastVrf = gameAdmin.lastVrfProcessed();")
    j2 = idx(lambda t: re.match(r"if \( ?block\.timestamp - uint256\(lastVrf\) < ADMIN_STALL_THRESHOLD \|\|", t) is not None)
    jx = idx(lambda t: "_executeSwap(" in t)
    if not (0 <= j1 < j2 < jx):
        return "vote: the stall read, the stall exit and the swap are not top-level statements in that order"
    raw2 = next(st for st, _o in _statements(vote.body) if re.match(r"if \( ?block\.timestamp - uint256\(lastVrf\)", nrm(st)))
    ob = raw2.find("{")
    inner = [nrm(x) for x, _o in _statements(raw2[ob:_balanced(raw2, ob, "{", "}")])] if ob >= 0 else []
    if not inner or inner[-1] != "return;" or raw2[_balanced(raw2, ob, "{", "}"):].strip():
        return "vote: the stall exit does not end in an unconditional return"
    return None


def _seal_ok(root, name):
    """A function of that name is defined in contracts/ (comments and strings do not count)."""
    return bool(_fns_named(root, name))


_WCLOS: dict = {}
_TEST_NAME = re.compile(r"(?:test|invariant)\w*")


def _receiver_consts(root, c):
    """name -> ContractAddresses key for constants and immutables of c's chain bound to a
    protocol address (`I private constant x = I(ContractAddresses.K)`)."""
    mdl, texts, out = _model(root), _sources(root), {}
    for cc in _chain(root, c):
        info = mdl["contracts"].get(cc)
        if not info:
            continue
        seg = texts[info["rel"]][info["start"]:info["end"]]
        for m_ in re.finditer(r"\b(\w+)\s*=\s*\w+\(\s*(?:payable\(\s*)?ContractAddresses\.(\w+)\s*\)", seg):
            out.setdefault(m_.group(1), m_.group(2))
    return out


def writer_closure(root, w):
    """Names of the functions the writer entry `KEY.name(types)` can run, from the source: the
    entry in every contract a deployment profile deploys at KEY, then bare internal calls
    (every overload of that name in the caller's chain), library calls, `this.` calls, and calls
    or selector dispatch on a receiver bound to ContractAddresses.K (`I(ContractAddresses.K).f(`,
    a constant or immutable bound so, `abi.encodeWithSelector(I.f.selector` in a statement naming
    ContractAddresses.K), resolved in the contracts deployed at K, and a forward of the whole
    calldata to one such address (the entry's own function there). Unbound receivers are not
    followed, so the closure under-approximates (a seal it misses fails closed)."""
    key = (str(root), w)
    if key in _WCLOS:
        return _WCLOS[key]
    mdl = _model(root)
    m_ = re.fullmatch(r"(\w+)\.(\w+)\((.*)\)", w)
    todo = []
    mods = _module_map(root)
    if m_:
        # a deployment key, or (for a request function) the contract itself
        for c in sorted(mods.get(m_.group(1), ())) or ([m_.group(1)] if m_.group(1) in mdl["contracts"] else []):
            f = resolve_fn(root, f"{c}.{m_.group(2)}({m_.group(3)})")
            if f is not None:
                todo.append(f)
    _WCLOS[key] = _closure(root, todo, m_)
    return _WCLOS[key]


def fn_closure(root, spec):
    """Names of the functions the resolved function `spec` can run (see writer_closure)."""
    key = (str(root), "fn:" + spec)
    if key not in _WCLOS:
        f = resolve_fn(root, spec)
        _WCLOS[key] = _closure(root, [f] if f is not None else [], None)
    return _WCLOS[key]


def writer_closure_q(root, w):
    """writer_closure as `Contract.function` names (the contract that defines each function)."""
    key = (str(root), "q:" + w)
    if key not in _WCLOS:
        mdl, mods = _model(root), _module_map(root)
        m_ = re.fullmatch(r"(\w+)\.(\w+)\((.*)\)", w)
        todo = []
        if m_:
            for c in sorted(mods.get(m_.group(1), ())) or ([m_.group(1)] if m_.group(1) in mdl["contracts"] else []):
                f = resolve_fn(root, f"{c}.{m_.group(2)}({m_.group(3)})")
                if f is not None:
                    todo.append(f)
        q = set()
        _closure(root, todo, m_, q)
        _WCLOS[key] = q
    return _WCLOS[key]


def _closure(root, todo, m_, qual=None):
    mdl, mods = _model(root), _module_map(root)
    names, seen = set(), set()
    libs = {c for c, i in mdl["contracts"].items() if i["kind"] == "library"}

    def named(cs, n):
        out = []
        for c in cs:
            for cc in _chain(root, c):
                fs = mdl["fns"].get((cc, n), [])
                if fs:
                    out += fs
                    break
        return out
    while todo:
        f = todo.pop()
        if id(f) in seen:
            continue
        seen.add(id(f))
        names.add(f.name)
        if qual is not None:
            qual.add(f"{f.contract}.{f.name}")
        body, consts = f.body, _receiver_consts(root, f.contract)
        for cm in re.finditer(r"(?<![\w.])(\w+)\s*\(", body):
            todo += named([f.contract], cm.group(1))
        for cm in re.finditer(r"(?<![\w.])(\w+)\s*\.\s*(\w+)\s*(?:\{[^}]*\}\s*)?\(", body):
            r_, n = cm.group(1), cm.group(2)
            if r_ in libs:
                todo += named([r_], n)
            elif r_ == "this":
                todo += named([f.contract], n)
            elif r_ in consts:
                todo += named(sorted(mods.get(consts[r_], ())), n)
        for cm in re.finditer(r"ContractAddresses\.(\w+)\s*\)\s*\.\s*(\w+)\s*(?:\{[^}]*\}\s*)?\(", body):
            todo += named(sorted(mods.get(cm.group(1), ())), cm.group(2))
        for st in re.split(r";", body):
            ks = set(re.findall(r"ContractAddresses\.(\w+)", st)) | {consts[x] for x in re.findall(r"\b(\w+)\b", st) if x in consts}
            for sm in re.finditer(r"\b\w+\s*\.\s*(\w+)\s*\.\s*selector\b", st):
                for k_ in ks:
                    todo += named(sorted(mods.get(k_, ())), sm.group(1))
        # a forward of the whole calldata (`delegatecall(msg.data)`, or assembly calldatacopy and
        # delegatecall) to one protocol address runs the entry's own function there
        if m_ and re.search(r"\bdelegatecall\b", body) and (re.search(r"\bcalldatacopy\b", body) or "msg.data" in body):
            ks = set(re.findall(r"ContractAddresses\.(\w+)", body)) | {consts[x] for x in re.findall(r"\b(\w+)\b", body) if x in consts}
            if len(ks) == 1:
                for c in sorted(mods.get(ks.pop(), ())):
                    f2 = resolve_fn(root, f"{c}.{m_.group(2)}({m_.group(3)})")
                    if f2 is not None:
                        todo.append(f2)
        # using-for library calls `x.f(` on any receiver
        for cm in re.finditer(r"\.\s*(\w+)\s*\(", body):
            todo += [g_ for lb in libs for g_ in mdl["fns"].get((lb, cm.group(1)), [])]
    return names


def _writes_var(body, short):
    """body writes the state variable named short: a plain, compound, indexed or member assignment,
    ++/--, delete, a tuple assignment, or an assembly sstore at its .slot."""
    q = re.escape(short)
    if _writes_of(body, short):
        return True
    if re.search(rf"(?<![\w.]){q}\s*(?:\[[^\]]*\]|\.\w+)+\s*(?:<<|>>|[-+*/%|&^])?=(?!=)", body):
        return True
    if re.search(rf"(?:\+\+|--|delete\s+){q}\s*(?:\[|\.)|(?<![\w.]){q}\s*(?:\[[^\]]*\]|\.\w+)+\s*(?:\+\+|--)", body):
        return True
    return bool(re.search(rf"\bsstore\s*\([^;]*\b{q}\.slot\b", body))


_SEALW: dict = {}
_FNS_BY_NAME: dict = {}


def _fns_named(root, name):
    key = str(root)
    if key not in _FNS_BY_NAME:
        idx = defaultdict(list)
        for (_c, n_), xs in _model(root)["fns"].items():
            idx[n_] += xs
        _FNS_BY_NAME[key] = idx
    return _FNS_BY_NAME[key].get(name, [])


def _seal_writes(root, seal, keys):
    """The key variables (of `keys`) every function named `seal` writes, in its own body or a bare
    internal call of its own contract chain (three levels); a seal with no definition writes none."""
    ck = (str(root), seal, frozenset(keys))
    if ck not in _SEALW:
        _SEALW[ck] = _seal_writes_uncached(root, seal, keys)
    return _SEALW[ck]


def _seal_writes_uncached(root, seal, keys):
    mdl = _model(root)
    fns = _fns_named(root, seal)
    out = None
    for f in fns:
        bodies, todo, seen = [], [(f, 0)], set()
        while todo:
            h, dep = todo.pop()
            if id(h) in seen:
                continue
            seen.add(id(h))
            bodies.append(h.body)
            if dep < 3:
                for cm in re.finditer(r"(?<![\w.])(\w+)\s*\(", h.body):
                    for c_ in _chain(root, h.contract):
                        hs = mdl["fns"].get((c_, cm.group(1)), [])
                        if hs:
                            todo += [(x, dep + 1) for x in hs]
                            break
        text = "\n".join(bodies)
        got = {k for k in keys if _writes_var(text, k.split(".")[-1])}
        out = got if out is None else out & got
    return out or set()


def seal_problem(facts, g, parts, d, v, w):
    """None when a KEY-SEPARATED line ties its key separation to the row. Two forms:
      seal:<fn>;requests:<rq>|..   the line names its fresh requests (Q fresh, live); they cover
                                   every fresh request the decision can run under (the reviewed
                                   window_requests fact, else every fresh request); the seal is in
                                   sealed_by of each (it dominates that coordinator request, not a
                                   transaction or source closure); every function of that name is
                                   non-view and writes a variable of the decision's key slice
                                   (selector_inputs) other than the row's input.
      guard:<variable>             the writer's writes of the input run only behind an early exit
                                   reading the variable (writer_guard_reads[w][v]), and the
                                   variable is in the decision's key slice."""
    seal, guard = parts.get("seal"), parts.get("guard")
    if bool(seal) == bool(guard):
        return "KEY-SEPARATED names exactly one of seal:<function> (with requests:) or guard:<variable>"
    dd = g.dec[d]
    keys = set(dd.get("selector_inputs", [])) - {v}
    if guard:
        if w.startswith("ANY."):
            return f"guard {guard}: an ambient writer {w} runs no guard"
        if guard not in facts.get("writer_guard_reads", {}).get(w, {}).get(v, []):
            return f"guard {guard} is not read by an early exit on every path to {w}'s writes of {v} (writer_guard_reads)"
        if guard not in keys:
            return f"guard {guard} is not in the key slice of {d} (selector_inputs other than {v})"
        return None
    if not _seal_ok(g.root, seal):
        return f"seal function missing ({seal})"
    # the seal's own properties first, then its tie to each request, then the line's naming (a
    # line that names nothing still reports a seal that no longer dominates a request)
    fns = _fns_named(g.root, seal)
    if any(re.search(r"\b(?:view|pure)\b", x.head) for x in fns):
        return f"seal {seal} is a view or pure function: it writes nothing"
    if not keys:
        return f"{d} has no key slice other than {v} (selector_inputs): nothing for a seal to separate"
    if not _seal_writes(g.root, seal, keys):
        return f"seal {seal} writes no variable of the key slice of {d} ({sorted(keys)[:3]})"
    reqs = facts.get("requests", {})
    named = set(parts.get("requests", "").split("|")) - {""}
    fresh = {rq for rq, q in g.m["Q"].items() if q.get("kind") == "fresh" and rq in reqs}
    wr = trusted(dd, "window_requests")
    need = (set(wr) & fresh) if isinstance(wr, list) else fresh
    for rq in sorted(need | (named & fresh)):
        if seal not in reqs[rq].get("sealed_by", []):
            return f"seal {seal} does not dominate the coordinator request in {rq} (sealed_by)"
    if not named:
        return "the line names no fresh request (requests:<request function>|..)"
    bad = sorted(named - fresh)
    if bad:
        return f"{bad[:2]} is not a live fresh request (a Q line of kind fresh)"
    miss = sorted(need - named)
    if miss:
        return (f"{d} can run under {miss[:2]}, which the line does not name"
                + ("" if isinstance(wr, list) else " (no reviewed window_requests: every fresh request must be named)"))
    return None


def witness_tests(manifest: Path):
    """Sorted `path::test` witnesses named by the manifest's lines."""
    m = parse(manifest)
    out = set()
    for r in m["R"]:
        t = _parts(r["witness"]).get("test")
        if t:
            out.add(t)
    for b in m["B"].values():
        for t in re.findall(r"test:(\S+)", b["reason"]):
            out.add(t)
    return sorted(out)


def write(facts, manifest: Path):
    """Regenerate D lines (reviewed class, reason and reviewed inputs kept, the reviewed inputs
    cut to the live slice) and the S, E, L lists; R, B, Q and O lines are review and kept."""
    old = parse(manifest) if manifest.is_file() else parse_empty()
    keep, table = [], []
    if manifest.is_file():
        for line in manifest.read_text().splitlines():
            if line.startswith(("R\t", "B\t", "Q\t", "N\t")):
                keep.append(line)
            elif line.startswith("T\t"):
                table.append(line)
    lines = [HEADER.rstrip("\n")] + table
    for d in sorted(facts["decisions"], key=lambda d: d["id"]):
        ins = rendered_inputs(d)
        od = old["D"].get(d["id"])
        cls = od["class"] if od else "-"
        reason = od.get("reason_raw", od["reason"]) if od else ""
        # a review covers an input only as it was reviewed: a changed side or level drops it
        old_tok = {t.split("{")[0].rstrip("*"): t for t in od["inputs"].split(" ")} if od else {}
        new_tok = {t.split("{")[0].rstrip("*"): t for t in ins.split(" ")}
        rev = {v for v in reviewed_set(od) & set(d["inputs"]) if old_tok.get(v) == new_tok.get(v)}
        if od and od["level"] != d["level"]:
            rev = set()
        ps = pin_state(od, d) if od else "drift"
        if ps == "drift":
            rev = set()
        live = pin_of(d)
        pin = live if ps == "ok" or not rev else "pin:unreviewed-" + live[4:]
        revs = "=" if rev and rev == set(d["inputs"]) else (" ".join(sorted(rev)) if rev else "-")
        lines.append("\t".join(["D", d["id"], d["level"], ins, cls, reason, revs, pin]))
    lines += keep
    lists = fact_lists(facts)
    # the other entropy-like values (an ambient value in a hash or modulo) are review: a new one
    # is drift even when the decision already lists the value, so they are kept, not regenerated
    lists["O"] = old["O"]
    for k in ("S", "O", "E", "L"):
        for x in sorted(lists[k]):
            lines.append(f"{k}\t{x}")
    manifest.write_text("\n".join(lines) + "\n")


def adopt_pins(facts, manifest: Path):
    """Write each live decision's pin into its D line where the line has none or an unreviewed one
    (an explicit review act: run it only after reviewing the marked rows); a drifted pin is left
    for re-review."""
    dec = {d["id"]: d for d in facts["decisions"]}
    out, n = [], 0
    for line in manifest.read_text().splitlines():
        c = line.split("\t")
        if c[0] == "D" and len(c) > 1 and c[1] in dec:
            c += [""] * (8 - len(c))
            d = dec[c[1]]
            if pin_state({"pin": c[7]}, d) == "unreviewed":
                c[7] = pin_of(d)
                n += 1
            line = "\t".join(c[:8])
        out.append(line)
    manifest.write_text("\n".join(out) + "\n")
    return n


def parse_empty():
    return {"D": {}, "R": [], "B": {}, "Q": {}, "S": set(), "O": set(), "E": set(), "L": set(), "lines": {},
            "T": {}, "errors": [], "raw_R": [], "N": {}}


def convert(src: Path, dst: Path, compact: bool):
    """Write `src` in the compact form (`compact`) or the expanded form. Compact: R lines that differ
    only by decision (exact ids) or only by writer merge into one line with `|` lists, exact
    decisions become `d:` references, and every reason or witness used twice or more moves to a
    `T @key` table. Both forms classify every row identically (self-test)."""
    m = parse(src)
    if m["errors"]:
        raise SystemExit("cannot convert a manifest with reference errors: " + "; ".join(m["errors"][:5]))
    other = [ln for ln in src.read_text().splitlines() if ln.startswith(("B\t", "Q\t", "S\t", "O\t", "E\t", "L\t", "N\t"))]
    rows = [(r["class"], r["d"], r["v"], r["w"], r["witness"], r["reason"]) for r in m["R"]]
    out = [HEADER.rstrip("\n")]
    if not compact:
        for did in sorted(m["D"]):
            dl = m["D"][did]
            out.append("\t".join(["D", did, dl["level"], dl["inputs"], dl["class"], dl["reason"], dl["reviewed"]]
                                  + ([dl["pin"]] if dl.get("pin") else [])))
        seen = set()
        for r in rows:
            if r not in seen:
                seen.add(r)
                out.append("\t".join(("R",) + r))
        for ln in other:
            c = ln.split("\t")
            if c[0] == "B":
                c[7:8] = [m["B"][c[1]]["reason"]]
            elif c[0] == "Q":
                c[3:4] = [m["Q"][c[1]]["reason"]]
            out.append("\t".join(c))
        dst.write_text("\n".join(out) + "\n")
        return
    # merge decisions (exact ids only), then writers
    by_d = defaultdict(set)
    rest = []
    for cls, d, v, w, wit, rea in dict.fromkeys(rows):
        if d == "*" or d.startswith("fn:"):
            rest.append((cls, d, v, w, wit, rea))
        else:
            by_d[(cls, v, w, wit, rea)].add(d)
    by_w = defaultdict(set)
    for (cls, v, w, wit, rea), ds in by_d.items():
        if w == "*":
            rest.append((cls, "|".join(sorted(dref(x) for x in ds)), v, w, wit, rea))
        else:
            by_w[(cls, v, wit, rea, frozenset(ds))].add(w)
    lines = list(rest)
    for (cls, v, wit, rea, ds), ws in by_w.items():
        lines.append((cls, "|".join(sorted(dref(x) for x in ds)), v, "|".join(sorted(ws)), wit, rea))
    texts = Counter()
    for ln in lines:
        texts[ln[4]] += 1
        texts[ln[5]] += 1
    for dl in m["D"].values():
        texts[dl["reason"]] += 1
    for b in m["B"].values():
        texts[b["reason"]] += 1
    for q in m["Q"].values():
        texts[q["reason"]] += 1
    keys = {}
    for i, (t, c) in enumerate(texts.most_common()):
        if c >= 2 and len(t) >= 24:
            keys[t] = f"@{i:x}"
    ref = lambda t: keys.get(t, t)
    out += [f"T\t{k}\t{t}" for t, k in sorted(keys.items(), key=lambda kv: int(kv[1][1:], 16))]
    for did in sorted(m["D"]):
        dl = m["D"][did]
        out.append("\t".join(["D", did, dl["level"], dl["inputs"], dl["class"], ref(dl["reason"]), dl["reviewed"]]
                              + ([dl["pin"]] if dl.get("pin") else [])))
    for cls, d, v, w, wit, rea in sorted(lines):
        out.append("\t".join(["R", cls, d, v, w, ref(wit), ref(rea)]))
    for ln in other:
        c = ln.split("\t")
        if c[0] == "B":
            c[7:8] = [ref(m["B"][c[1]]["reason"])]
        elif c[0] == "Q":
            c[3:4] = [ref(m["Q"][c[1]]["reason"])]
        out.append("\t".join(c))
    dst.write_text("\n".join(out) + "\n")


def unsure_summary(facts, summary, path: Path):
    """The UNSURE set by (input, writer) pair, with the decisions each pair touches."""
    dec = {d["id"]: d for d in facts["decisions"]}
    rows = []
    for k, ds in sorted(summary["unsure"].items(), key=lambda kv: (-len(kv[1]), kv[0])):
        v, w = k.split("\t")
        wins = Counter(x for d in ds for x in dec[d]["windows"])
        kinds = Counter(dec[d]["kind"] for d in ds)
        fns = sorted({dec[d]["function"] for d in ds})
        rows.append("\t".join([v, w, str(len(ds)), ",".join(f"{a}={b}" for a, b in sorted(kinds.items())),
                               ";".join(f"{a or 'OPEN'}={b}" for a, b in wins.most_common(6)),
                               "|".join(fns[:40]) + ("|..." if len(fns) > 40 else ""), "|".join(ds)]))
    path.write_text("# input\twriter\tdecisions\tkinds\twindows\tfunctions\tdecision ids\n" + "\n".join(rows) + "\n")


def _ci_pin(root: Path):
    """A CI toolchain pin in a self-test tree (rng_gates.toolchain_pin), so synthetic evidence
    carries a run environment the gate credits."""
    (root / ".github" / "workflows").mkdir(parents=True, exist_ok=True)
    (root / ".github" / "workflows" / "ci.yml").write_text(
        "env:\n  AUDIT_FOUNDRY_VERSION: nightly-c07d504b4ae67754584f4e05ff0c547a43c50f7b\n")
    rng_gates._FORGE_CONFIG[str(Path(root).resolve())] = "c" * 64     # the tree's forge config (no forge run)


def self_test():
    global CREDIT_FIELDS, WITNESS_EVIDENCE
    saved0, saved_ev = CREDIT_FIELDS, WITNESS_EVIDENCE
    # the fixture's crank writes carry reviewed write facts; cases that test unreviewed facts
    # set CREDIT_FIELDS themselves
    CREDIT_FIELDS = frozenset({"write_leaves", "value_inputs", "midday_writes"})
    ok = True
    facts = {
        "decisions": [
            {"id": "a.sol::F.pick()::index::q[i]", "level": "W", "kind": "index", "function": "F.pick()",
             "inputs": ["G.queue", "G.cursor"], "sides": {"G.queue": ["_readKey"]}, "windows": [""], "mixed_inputs": [],
             "selector_inputs": []},
            {"id": "a.sol::F.pay()::branch::win", "level": "W", "kind": "branch", "function": "F.pay()",
             "inputs": ["G.stake"], "sides": {}, "windows": ["LOCK_ON"], "reads_word": True, "mixed_inputs": [],
             "selector_inputs": ["G.slot"]},
            {"id": "a.sol::F.amt()::branch::x > cap", "level": "Q", "kind": "branch", "function": "F.amt()",
             "inputs": ["G.cap"], "sides": {}, "windows": [""], "mixed_inputs": [], "selector_inputs": []},
            {"id": "a.sol::F.flag()::branch::f & 1", "level": "W", "kind": "branch", "function": "F.flag()",
             "inputs": ["G.flags"], "sides": {}, "windows": [""], "read_masks": {"G.flags": "ff"}, "mixed_inputs": [],
             "selector_inputs": []},
            {"id": "a.sol::F.reg()::index::w[id]", "level": "S", "kind": "index", "function": "F.reg()",
             "inputs": ["GAME.walletIds"], "sides": {}, "windows": [""], "read_masks": {"GAME.walletIds": "ffffffff"},
             "selector_inputs": [], "mixed_inputs": []},
        ],
        "inputs": {
            "G.queue": {"player": ["GAME.buy(uint32)", "GAME.mineRun(uint32)"]},
            "G.cursor": {"player": ["GAME.mineRun(uint32)"]},
            "G.stake": {"player": ["COINFLIP.deposit(uint256)"]},
            "G.cap": {"player": ["GAME.setCap(uint256)"]},
            "G.flags": {"player": ["GAME.setFlag(uint8)"]},
            "GAME.walletIds": {"player": ["GAME.register()"]},
        },
        "write_kinds": {"GAME.setFlag(uint8)": {"G.flags": {"append": False, "once": "0", "mask": "ff00", "unknown": False}},
                        "GAME.register()": {"GAME.walletIds": {"append": True, "once": "0", "mask": "0", "unknown": False}}},
        "writer_facts": {"GAME.buy(uint32)": {"G.queue": []}, "COINFLIP.deposit(uint256)": {"G.stake": ["LOCK_OFF"]},
                         "GAME.setCap(uint256)": {"G.cap": []}},
        "nocrank_writes": {"GAME.buy(uint32)": ["G.queue"], "COINFLIP.deposit(uint256)": ["G.stake"],
                           "GAME.setCap(uint256)": ["G.cap"], "GAME.setFlag(uint8)": ["G.flags"],
                           "GAME.register()": ["GAME.walletIds"]},
        "write_sides": {"GAME.buy(uint32)": {"G.queue": ["_writeKey"]}},
        "writer_complete": {"GAME.buy(uint32)": True, "COINFLIP.deposit(uint256)": True, "GAME.setCap(uint256)": True,
                            "GAME.setFlag(uint8)": True, "GAME.register()": True},
        "requests": {"R.request()": {"sealed_by": ["_swap"], "sealed_in_tx": ["_swap"], "facts": ["DRAINED_ON"]}},
        "side_tracked": ["G.queue"], "latches": {"GAME.gameOver": True},
        "sources": [{"entry": "GAME.cb(uint256)", "param": "w"}], "other_entropy": [],
        "entropy_storage": ["GAME.word"], "selection_storage": [],
        "entries": [{"entry": "GAME.buy(uint32)", "signature": "buy(uint32)", "contract": "GAME"}],
        "write_leaves": {"GAME.mineRun(uint32)": {"G.queue": {"key": ["G.cursor"], "value": [], "control": []},
                                                  "G.cursor": {"key": [], "value": ["G.cursor"], "control": []}}},
        "midday_writes": {"GAME.mineRun(uint32)": {}},
    }
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        (root / "contracts").mkdir()
        _ci_pin(root)
        (root / "contracts/C.sol").write_text(
            "contract C is E {\n    function _swap() internal { slot ^= 1; }\n"
            "    function _helper(uint256 a, bool isTerminal) internal { if (isTerminal) a = 1; }\n"
            "    function f1() external { _helper(1, true); }\n"
            "    function f2(uint256 x) external { this.g(); _helper(x, true); }\n"
            "    function g() external {}\n"
            "    function credit(uint256 amt, uint8 pool) external {\n"
            "        if (msg.sender != ContractAddresses.GAME) revert E();\n    }\n"
            "    function open(uint256 amt) external {}\n"
            "    function u1(uint256 y) external { this.credit(y, IsDGNRS.Pool.Reward); this.open(y); }\n"
            "    function u2() external { this.credit(2, IsDGNRS.Pool.Lootbox); this.open(3); }\n"
            "    function _deep(uint256 a, bool terminal) internal {\n"
            "        if (!terminal) {\n"
            "            a = 2;\n"
            "        }\n"
            "        a = 3;\n"
            "    }\n"
            "    function d1() external { _deep(1, true); }\n"
            "    function d2() external { _deep(5, true); }\n"
            "    function act(uint32 id, uint256 amt) external { id = _resolveAccountId(id); amt = amt + id; }\n"
            "    function bad(uint32 id) external { uint256 x = id; x = _resolveAccountId(id); }\n"
            "    modifier onlyGame() {\n        if (msg.sender != ContractAddresses.GAME) revert E();\n        _;\n    }\n"
            "    function credit3(uint256 amt) external onlyGame { amt = 1; }\n"
            "    function peek(uint256 amt) external view returns (uint256) { return amt; }\n"
            "    function u3() external { this.credit3(1); this.peek(2); }\n"
            "    function u4() external { this.credit3(3); this.peek(4); }\n"
            "    function decl() external {\n        Box memory c;\n        _h(c.a);\n    }\n"
            "    function _h(uint256 x) internal { x = 1; }\n"
            "    function _acct(uint32 id) private view returns (address key, address payee) {\n"
            "        bool authorized;\n        (key, payee, authorized) = game.resolveAccount_g7029(id, msg.sender);\n"
            "        if (!authorized) revert NotApproved();\n    }\n"
            "    function _peekAcct(uint32 id) private view returns (address key, address payee, bool authorized) {\n"
            "        return game.resolveAccount_g7029(id, msg.sender);\n    }\n"
            "    function tup(uint32 id) external {\n        (address key, address payee) = _acct(id);\n    }\n"
            "    function tup2(uint32 id) external {\n        (address key, address payee, bool ok) = _peekAcct(id);\n    }\n"
            "    function _resolveAccountId(uint32 id) internal view returns (uint32) {\n"
            "        if (id == 0) return _walletIdOf(msg.sender);\n"
            "        (, , bool authorized) = _account(id, msg.sender);\n"
            "        if (!authorized) revert NotApproved();\n        return id;\n    }\n"
            "    function spoof(uint32 id) external {\n        bool authorized = _free();\n"
            "        (address a, address b, bool unused) = game.resolveAccount_g7029(id, msg.sender);\n"
            "        if (!authorized) revert NotApproved();\n    }\n"
            "    function _dup(uint256 a) internal { if (a == 1) a = 2; }\n"
            "    function _dup(uint256 a, bool b) internal { a = 3; }\n"
            "    function d3() external { _dup(1); /* _dup(y) in a comment */ string memory t = \"_dup(z)\"; }\n"
            "    function d4() external { _dup(2); _dup(5, true); }\n"
            "    function ifel(uint32 id) external {\n        if (id == 0) {\n            id = _walletIdOf(msg.sender);\n"
            "        } else {\n            (address key, address payee) = _accountKeys(id);\n"
            "            if (payee != msg.sender) revert NotApproved();\n        }\n        id = id;\n    }\n"
            "    function payee2(uint32 id) external {\n        (address key, address payee) = _accountKeys(id);\n"
            "        if (key != msg.sender) revert NotApproved();\n    }\n"
            "    function sitecall() external { _deep(7, true); }\n"
            "    function rogue(uint32 id, address r) external {\n"
            "        (, , bool authorized) = IGame(r).resolveAccount_g7029(id, msg.sender);\n"
            "        if (!authorized) revert NotApproved();\n    }\n"
            "    function nz(uint32 id) external {\n        address payee = msg.sender;\n        if (id != 0) {\n"
            "            bool authorized;\n            (, payee, authorized) = IGame(ContractAddresses.GAME).resolveAccount_g7029(id, msg.sender);\n"
            "            if (!authorized) revert NotApproved();\n        }\n    }\n"
            "    function nz2(uint32 id) external {\n        if (id != 0) {\n"
            "            (, , bool authorized) = game.resolveAccount_g7029(id, msg.sender);\n        }\n    }\n"
            "    function _leaf(uint32 id) internal { id = id; }\n"
            "    function _mid(uint32 id) internal { _leaf(id); }\n"
            "    function c1() external { _mid(1); }\n    function c2(uint32 x) external { _mid(x); }\n"
            "    function _leaf2(uint32 id) internal { id = id; }\n"
            "    function _mid2(uint32 id) internal { _leaf2(id + 1); }\n"
            "    function c3() external { _mid2(1); }\n    function c4(uint32 x) external { _mid2(x); }\n"
            "    function sdecl() external {\n        Box memory c;\n        _s1(c);\n    }\n"
            "    function _s1(Box memory c) internal { _s2(c); }\n"
            "    function _s2(Box memory c) internal { c.a = 1; }\n"
            "    function _s3(Box memory c) internal { c.a = 2; }\n"
            "    function sdecl2() external {\n        Box memory c;\n        _s3(c);\n        _s3(c);\n    }\n"
            "    function gn(uint32 id) external {\n        if (id == GNRUS_ID) {\n            uint256 x = msg.value;\n"
            "        } else {\n            id = _resolveAccountId(id);\n        }\n    }\n"
            "    function gn2(uint32 id) external {\n        if (id == GNRUS_ID) {\n            id = 7;\n"
            "        } else {\n            id = _resolveAccountId(id);\n        }\n    }\n"
            "    function _ref(bytes32 code, uint32 senderId) private returns (uint256 ref, bytes32 route) {\n"
            "        uint256 stored = refs[senderId];\n        if (stored == 0) {\n            if (code != bytes32(0)) {\n"
            "                bytes32 word;\n                (ref, word) = _referralTarget(code, senderId);\n"
            "                if (ref != 0) {\n                    _setReferral(senderId, word, code, uint32(ref));\n"
            "                    return (ref, code);\n                }\n            }\n        }\n    }\n"
            "    function _ref2(bytes32 code, uint32 senderId) private returns (uint256 ref, bytes32 route) {\n"
            "        routes[code] = 1;\n        (ref, route) = _referralTarget(code, senderId);\n    }\n"
            "    function _ref3(bytes32 code, uint32 senderId) private returns (uint256 ref, bytes32 route) {\n"
            "        _setReferral(senderId, route, code, 1);\n    }\n"
            "    function _gate(uint256 shareBase) private returns (uint32 winnerId, uint256 x) {\n"
            "        if (shareBase != 0) {\n            (winnerId, x) = _pick(shareBase);\n        }\n    }\n"
            "    function _gate2(uint256 shareBase) private returns (uint32 winnerId) {\n"
            "        if (shareBase != 0) {\n            winnerId = _pick1(shareBase);\n        } else {\n"
            "            winnerId = _pick2(shareBase);\n        }\n    }\n"
            "    function _batch(uint256 n, uint256 word) private {\n        uint32[] memory ids = new uint32[](n);\n"
            "        uint256 count;\n        for (uint256 i; i < n; ++i) {\n            ids[count] = uint32(i);\n"
            "            ++count;\n        }\n        assembly { mstore(ids, count) }\n        sink(ids);\n    }\n"
            "    function _batch2(uint256 n, uint256 word) private {\n        uint32[] memory ids = new uint32[](n);\n"
            "        uint256 count;\n        for (uint256 i; i < n; ++i) {\n            ids[count] = uint32(i);\n"
            "            ++count;\n        }\n        uint32 w = ids[word % count];\n        sink(ids);\n    }\n"
            "    function ext1(uint32 id) external onlyGame { id = id; }\n"
            "    function _mid3(uint32 id) internal { this.ext1(id); }\n"
            "    function c5() external { _mid3(1); }\n    function c6(uint32 x) external { _mid3(x); }\n"
            "    function ext2(uint32 id) external { id = id; }\n"
            "    function _mid4(uint32 id) internal { this.ext2(id); }\n"
            "    function c7() external { _mid4(1); }\n    function c8(uint32 x) external { _mid4(x); }\n"
            "    function _quote(uint32 id, uint256 q, bool gift) private view returns (uint256 s) {\n"
            "        if (q == 0) revert E();\n        s = _boonState(gift ? id : _resolveAccountId(id));\n    }\n"
            "    function wh(uint32 id, uint256 q) external { uint256 s = _quote(id, q, false); id = id; }\n"
            "    function whv(uint32 id, uint256 q, bool g) external { uint256 s = _quote(id, q, g); }\n"
            "    function wht(uint32 id, uint256 q) external { uint256 s = _quote(id, q, true); }\n"
            "    function _quote2(uint32 id, uint256 q, bool gift) private view returns (uint256 s) {\n"
            "        gift = q > 5;\n        s = _boonState(gift ? id : _resolveAccountId(id));\n    }\n"
            "    function whr(uint32 id, uint256 q) external { uint256 s = _quote2(id, q, false); }\n"
            "    function _quote3(uint32 id, uint256 q, bool gift) private view returns (uint256 s) {\n"
            "        s = q > 5 && _boonState(gift ? id : _resolveAccountId(id)) > 0 ? 1 : 0;\n    }\n"
            "    function whs(uint32 id, uint256 q) external { uint256 s = _quote3(id, q, false); }\n"
            "    function sc(uint32 id, bool c) external { bool x = c && _resolveAccountId(id) != 0; id = id; }\n"
            "    function _st(uint32 id, uint256 w) internal {\n        bal[id] += 1;\n    }\n"
            "    function _st2(uint32 id, uint256 w) internal {\n        bal[id] = id + w;\n    }\n"
            "    function _st3(uint32 id, uint256 w) internal {\n        bal[id] = 1 + id;\n    }\n"
            "    function _bind(IToken t, uint256 a) internal { t.balanceOf(a); _near(a); }\n"
            "    function _near(uint256 a) internal { a = 1; }\n    function _far(uint256 a) internal { a = 2; }\n"
            "    function _lit(uint256 a) internal { a = 1; }\n"
            "    function lc1() external { _lit(_mk(5)); }\n    function lc2() external { _lit(uint256(7)); }\n"
            "    function _hx(uint256 a, uint256 k) internal {\n        if (k == 0x1) {\n            a = 22;\n        }\n    }\n"
            "    function hx1() external { _hx(1, 1); }\n    function hx2() external { _hx(2, 1); }\n"
            "    function _rw(uint256 a, bool t) internal {\n        t = false;\n        if (!t) {\n            a = 23;\n        }\n    }\n"
            "    function rw1() external { _rw(1, true); }\n    function rw2() external { _rw(2, true); }\n"
            "    function pub(uint256 a, bool fl) external { a = 1; }\n"
            "    function pb1() external { this.pub(1, true); }\n    function pb2() external { this.pub(2, true); }\n"
            "    function _sel(uint256 a, bool fl) internal { a = 1; }\n"
            "    function sl1() external { _sel(1, true); bytes4 x = IX._sel.selector; }\n    function sl2() external { _sel(2, true); }\n"
            "    function ext3(uint32 id) external {\n        if (id > 9) {\n            if (msg.sender != ContractAddresses.GAME) revert E();\n        }\n        id = id;\n    }\n"
            "    function _mid5(uint32 id) internal { this.ext3(id); }\n"
            "    function c9() external { _mid5(1); }\n    function c10(uint32 x) external { _mid5(x); }\n"
            "    function ext4(uint32 id) external {\n        if (msg.sender != ContractAddresses.GAME && id > 5) revert E();\n        id = id;\n    }\n"
            "    function _mid6(uint32 id) internal { this.ext4(id); }\n"
            "    function c11() external { _mid6(1); }\n    function c12(uint32 x) external { _mid6(x); }\n"
            "    IGame private constant game = IGame(ContractAddresses.GAME);\n"
            "    function _peekSwap() internal view returns (uint256) { return slot; }\n"
            "    function _swapOther() internal { other = 1; }\n"
            "    function betDegenerette(uint32 id, uint8 currency, uint128 amountPerSpin, uint8 spinCount, uint8 symbol)"
            " external { flag(); }\n    function flag() internal { }\n}\n")
        cl_ = (root / "contracts/C.sol").read_text().splitlines()
        cline = lambda txt: next(i + 1 for i, x in enumerate(cl_) if txt in x)

        def akrow(fn, v, w, kind="branch", **kw):
            """An ACCOUNT-KEY line on one synthetic decision of the given kind."""
            did = f"a.sol::C._helper(uint256,bool)::{kind}::isTerminal"
            star = "*" if v in kw.get("mixed_inputs", []) else ""
            return (lambda t: t + hline.replace("\tW\t", f"\t{kw.get('level', 'W')}\t").replace("\tG.stake\t", f"\t{v}{star}\t").replace("::branch::", f"::{kind}::") +
                    f"R\tACCOUNT-KEY\t{did}\t{v}\t{w}\t{fn}\tx\n",
                    lambda f: (f["decisions"].append(dict(helper, id=did, kind=kind, inputs=[v], **kw)),
                               f["inputs"].update({v: {"player": [w]}})))
        (root / "contracts/D.sol").write_text('contract D {\n    function _al(uint256 payerId, uint256 a) internal {\n        bool payInCoin = payerId == 0;\n        if (!payInCoin) {\n            a = 1;\n        }\n        a = 2;\n    }\n    function al1() external { _al(0, 5); }\n    function _al2(uint256 payerId, uint256 a) internal {\n        bool payInCoin = payerId == 0;\n        payInCoin = true;\n        if (!payInCoin) {\n            a = 1;\n        }\n    }\n    function al2() external { _al2(0, 5); }\n    function _al3(uint256 payerId, uint256 a, uint256 k) internal {\n        bool payInCoin = payerId == k;\n        if (!payInCoin) {\n            a = 1;\n        }\n    }\n    function al3() external { _al3(0, 5, 0); }\n    function _al4(uint256 payerId, uint256 a) internal {\n        bool payInCoin = payerId == 0;\n        payerId = 7;\n        if (!payInCoin) {\n            a = 1;\n        }\n    }\n    function al4() external { _al4(0, 5); }\n    function _al5(uint256 payerId, uint256 a) internal {\n        bool payInCoin = payerId == 0;\n        uint256 x;\n        (payInCoin, x) = _pair();\n        if (!payInCoin) {\n            a = 1;\n        }\n    }\n    function al5() external { _al5(0, 5); }\n    function _al6(uint256 payerId, uint256 a) internal {\n        bool payInCoin = payerId == 0;\n        assembly { a := 7 }\n        if (!payInCoin) {\n            a = 1;\n        }\n    }\n    function al6() external { _al6(0, 5); }\n}\ncontract Other2 {\n    function act(uint32 id, uint256 amt) external { id = _resolveAccountId(id); amt = amt + id; }\n    function _resolveAccountId(uint32 id) internal view returns (uint32) {\n        if (id == 0) return _walletIdOf(msg.sender);\n        (, , bool authorized) = _account(id, msg.sender);\n        if (!authorized) revert NotApproved();\n        return id;\n    }\n}\n')
        (root / "contracts/S.sol").write_text(
            "contract DegenerusGameStorage {\n"
            "    function _account(uint32 id, address caller) internal view returns (address k, address p, bool a) { }\n"
            "    function _accountKeys(uint32 id) internal view returns (address k, address p) { }\n}\n")
        (root / "contracts/E.sol").write_text('contract ModX is DegenerusGameStorage {\n    function buy(uint32 id, uint256 q) external { _buyCore(id, q); }\n    function _buyCore(uint32 id, uint256 q) internal { id = _reg(_resolveAccountId(id), q); }\n    function _reg(uint32 id, uint256 q) internal returns (uint32) {\n        if (id != 0) return id;\n        (id, ) = _registerWallet(msg.sender, q);\n        return id;\n    }\n    function _resolveAccountId(uint32 id) internal view returns (uint32) {\n        if (id == 0) return _walletIdOf(msg.sender);\n        (, , bool authorized) = _account(id, msg.sender);\n        if (!authorized) revert NotApproved();\n        return id;\n    }\n    function free(uint32 id, uint256 q) external { q = id; }\n}\ncontract E is DegenerusGameStorage {\n    function fwd(uint32 id, uint256 q, bool f) external {\n        if (f) {\n            (bool ok, bytes memory data) = ContractAddresses.GAME_X_MODULE.delegatecall(abi.encodeWithSelector(IX.buy.selector, id, q));\n            if (!ok) revert Err();\n        } else {\n            _local(id, q);\n        }\n    }\n    function _local(uint32 id, uint256 q) internal { _componentDelegate(ContractAddresses.GAME_X_MODULE, abi.encodeWithSelector(IX.buy.selector, id, q)); }\n    function _componentDelegate(address module, bytes memory data) private { (bool ok, ) = module.delegatecall(data); if (!ok) revert Err(); }\n    function skip(uint32 id, uint256 q, bool f) external {\n        if (f) {\n            (bool ok, bytes memory data) = ContractAddresses.GAME_X_MODULE.delegatecall(abi.encodeWithSelector(IX.buy.selector, id, q));\n        } else {\n            (bool ok, bytes memory data) = ContractAddresses.GAME_X_MODULE.delegatecall(abi.encodeWithSelector(IX.free.selector, id, q));\n        }\n    }\n    function unchk(uint32 id, uint256 q) external {\n        (bool ok, bytes memory data) = ContractAddresses.GAME_X_MODULE.delegatecall(abi.encodeWithSelector(IX.buy.selector, id, q));\n        id = id;\n    }\n    function _resolveAccountId(uint32 id) internal view returns (uint32) {\n        if (id == 0) return _walletIdOf(msg.sender);\n        (, , bool authorized) = _account(id, msg.sender);\n        if (!authorized) revert NotApproved();\n        return id;\n    }\n    function _regBad(uint32 id, uint256 q) internal returns (uint32) { return id + 1; }\n    function nestbad(uint32 id, uint256 q) external { id = _regBad(_resolveAccountId(id), q); }\n    function chg(uint32 id, uint256 q) external {\n        (bool ok, bytes memory data) = ContractAddresses.GAME_X_MODULE.delegatecall(abi.encodeWithSelector(IX.buy.selector, id + 1, q));\n    }\n}\n')
        (root / "scripts/lib").mkdir(parents=True)
        (root / "scripts/lib/deploymentProfiles.js").write_text('export const PROFILES = {"p1": [{"key": "GAME_X_MODULE", "contract": "ModX", "aliases": ["GAME_X_MODULE"]}, {"key": "PROD", "contract": "Prod", "aliases": ["PROD"]}, {"key": "ADMIN", "contract": "DegenerusAdmin", "aliases": ["ADMIN"]}, {"key": "GAME", "contract": "C", "aliases": ["GAME"]}], "p2": [{"key": "GAME_X_MODULE", "contract": "ModX", "aliases": ["GAME_X_MODULE"]}, {"key": "PROD", "contract": "Prod", "aliases": ["PROD"]}, {"key": "ADMIN", "contract": "DegenerusAdmin", "aliases": ["ADMIN"]}, {"key": "GAME", "contract": "C", "aliases": ["GAME"]}]};\n')
        admin_src = (
            "contract DegenerusAdmin {\n"
            "    IDegenerusGameAdmin internal constant gameAdmin =\n        IDegenerusGameAdmin(ContractAddresses.GAME);\n"
            "    uint256 private constant ADMIN_STALL_THRESHOLD = 44 hours;\n"
            "    uint256 private constant COMMUNITY_STALL_THRESHOLD = 7 days;\n"
            "    function propose(address c, bytes32 k, uint32 s) external returns (uint256 proposalId) {\n"
            "        bool ownerPath = vault.isVaultOwner(msg.sender);\n"
            "        uint48 lastVrf = gameAdmin.lastVrfProcessed();\n"
            "        uint256 stall = block.timestamp - uint256(lastVrf);\n"
            "        if (ownerPath) {\n            if (stall < ADMIN_STALL_THRESHOLD) revert NotStalled();\n"
            "        } else {\n            if (stall < COMMUNITY_STALL_THRESHOLD) revert NotStalled();\n        }\n"
            "        proposalId = ++proposalCount;\n    }\n"
            "    function vote(uint256 proposalId, bool approve) external {\n"
            "        uint48 lastVrf = gameAdmin.lastVrfProcessed();\n"
            "        if (block.timestamp - uint256(lastVrf) < ADMIN_STALL_THRESHOLD || uint256(lastVrf) >= 1) {\n"
            "            killed = true;\n            return;\n        }\n"
            "        _tally(proposalId);\n        _executeSwap(proposalId);\n    }\n"
            "    function _tally(uint256 p) internal {}\n    function _other(uint256 p) internal {}\n"
            "    function _executeSwap(uint256 p) internal { killed = false; }\n}\n"
            "contract GameFacade {\n    function lastVrfProcessed() external view returns (uint48) {\n"
            "        return lastVrfProcessedTimestamp;\n    }\n}\n")
        (root / "contracts/Admin.sol").write_text(admin_src)
        (root / "contracts/Prod.sol").write_text(
            "contract ProdCore {\n    function play(uint32 id, uint32 chips, uint16 m) public virtual returns (uint256) { _guardKey(id); return 1; }\n"
            "    function _guardKey(uint32 id) internal pure {}\n    function _idle(uint32 id) internal pure {}\n"
            "    function sealPeer() external {}\n    function farPeer() external {}\n}\n"
            "contract R {\n    function request() external { IProd(ContractAddresses.PROD).sealPeer(); }\n}\n"
            "contract Prod is ProdCore {}\n")
        (root / "contracts/interfaces").mkdir()
        (root / "contracts/interfaces/I.sol").write_text("enum Kind {\n    A,\n    B\n}\nstruct Thing {\n    uint8 x;\n}\n"
                                                         "// enum Fake { C }\n")
        (root / "test").mkdir()
        (root / "test/fuzz").mkdir()
        # the miner's dispatch: two low-level calls (an outside worker and a module), as in
        # GameMiner._mineFlip (the swallow-site count the facts must match)
        (root / "contracts/modules").mkdir(parents=True, exist_ok=True)
        (root / "contracts/modules/GameMiner.sol").write_text(
            "contract GameMiner {\n    function _mineFlip(uint32 g) internal {\n        bool ok;\n        bytes memory r;\n"
            "        // a commented target.call(d) does not count\n"
            "        if (ext) (ok, r) = target.call{gas: g}(d);\n        else (ok, r) = target.delegatecall{gas: g}(d);\n"
            "    }\n}\n")
        (root / "test/fuzz/MineFlipDeterminism.t.sol").write_text(
            "contract MineFlipDeterminism {\n    function test_det() public { game.mineRun(1); }\n"
            "    function test_nocrank() public { game.setCap(1); }\n}\n")
        # the Degenesis determinism witness (its own file and contract), and two that do not pair
        (root / "test/fuzz/MineFlipDeterminismDegenesis.t.sol").write_text(
            "contract MineFlipDeterminismDegenesis {\n    function test_degen() public { game.mineRun(1); }\n}\n"
            "contract NotTheWitness {\n    function test_other() public { game.mineRun(1); }\n}\n")
        (root / "test/fuzz/MineFlipOther.t.sol").write_text(
            "contract MineFlipDeterminismDegenesis {\n    function test_elsewhere() public { game.mineRun(1); }\n}\n")
        (root / "test/t.t.sol").write_text(
            "contract Base {\n    function _dep() internal { coinflip.deposit(1); }\n}\n"
            "contract T is Base {\n    function test_sep() public { _dep(); }\n"
            "    function helperSep() public { _dep(); }\n    function invariant_sep() public { _dep(); }\n"
            "    function test_chunks() public { game.mineRun(1); }\n    function test_nocrank() public { game.setCap(1); }\n"
            "    function test_gift() public { game.betDegenerette(7, 0, 1, 1, 3); }\n"
            "    function test_other() public { game.borrow(1, 2, 3, 4); }\n"
            "    function test_ov() public {\n        uint32[] memory ids = new uint32[](1);\n"
            "        game.claimAffiliateDgnrs(ids);\n    }\n"
            "    function test_ov1() public { game.claimAffiliateDgnrs(uint32(7)); }\n"
            "    Handler h;\n"
            "    function test_h() public { h = new Handler(); h.doCap(); }\n"
            "    function test_hnoop() public { h.act(); }\n"
            "    function test_untyped() public { hx.doCap(); }\n"
            "    function test_label() public { string memory t = \"coinflip.deposit(1)\"; t; }\n"
            "    function test_sqlabel() public { string memory t = 'coinflip.deposit(1)'; t; }\n"
            "    function test_recv() public { (bool ok, ) = payable(address(game)).call{value: 1}(\"\"); ok; }\n}\n"
            "contract Handler {\n    function doCap() external { game.setCap(1); }\n    function act() external { }\n}\n"
            "contract Other {\n    function act() external { game.setCap(2); }\n}\n"
            "contract Harness is Prod {\n"
            "    function play(uint32 chips, uint16 m) external returns (uint256) { return play(0, chips, m); }\n"
            "    function noop(uint32 chips, uint16 m) external returns (uint256) { return 0; }\n"
            "    function sx() external { string memory t = \"play(0, 1, 2)\"; }\n}\n"
            "contract Fake {\n"
            "    function play(uint32 chips, uint16 m) external returns (uint256) { return play(0, chips, m); }\n"
            "    function play(uint32 a, uint32 b, uint16 c) public returns (uint256) { return 0; }\n}\n"
            "contract Harness2 is Prod {\n    function go(uint32 c) external { play(0, c, 1); }\n"
            "    function go(uint32 c, uint16 m) external { }\n}\n"
            "contract Harness3 is Prod {\n"
            "    function play(uint32 a, uint32 b, uint16 c) public override returns (uint256) { return 0; }\n"
            "    function go(uint32 c) external { play(0, c, 1); }\n}\n"
            "contract Plain {\n    function doCap() external { }\n}\n"
            "contract HB {\n    function _use(Other hy) internal { }\n}\n"
            "contract HT2 is HB {\n    Handler hy;\n    Handler hz;\n"
            "    function test_scoped() public { hy.doCap(); }\n"
            "    function test_shadow() public {\n        Plain hz = Plain(address(1));\n        hz.doCap();\n    }\n}\n"
            "contract HT {\n    Harness hh;\n    Fake ff;\n    Harness2 h2;\n    Harness3 h3;\n"
            "    function test_harness() public { hh.play(1, 2); }\n"
            "    function test_hnoop2() public { hh.noop(1, 2); }\n"
            "    function test_hstr() public { hh.sx(); }\n"
            "    function test_fake() public { ff.play(1, 2); }\n"
            "    function test_h2() public { h2.go(1, 2); }\n"
            "    function test_h3() public { h3.go(1); }\n"
            "    function test_enum() public {\n"
            "        x.call(abi.encodeWithSignature(\"buyk(uint32,uint8)\", 1, 0));\n"
            "        x.call(abi.encodeWithSignature(\"buyu(uint32,Kind)\", 1, 0));\n"
            "        x.call(abi.encodeWithSignature(\"buys(uint32,uint8)\", 1, 0));\n"
            "        x.call(abi.encodeWithSignature(\"buyf(uint32,uint8)\", 1, 0));\n    }\n}\n")
        base = HEADER + "\n".join([
            "D\ta.sol::F.pick()::index::q[i]\tW\tG.cursor G.queue{_readKey}\t-\t\t=",
            "D\ta.sol::F.pay()::branch::win\tW\tG.stake\t-\t\t=",
            "D\ta.sol::F.amt()::branch::x > cap\tQ\tG.cap\tAMOUNT-RULED\tquantity\t=",
            "D\ta.sol::F.flag()::branch::f & 1\tW\tG.flags\t-\t\t=",
            "D\ta.sol::F.reg()::index::w[id]\tS\tGAME.walletIds\t-\t\t=",
            "R\tREGISTRY-PERMANENT\t*\tGAME.walletIds\tGAME.register()\t\tappend-only",
            "B\tG.queue\t_writeKey\t_readKey\t_swap\tR.request()\t-\tbuffered",
            "Q\tR.request()\tfresh\tthe request",
            "S\tGAME.cb(uint256)\tw", "E\tGAME.word"]) + "\n"
        GB = "GAME.betDegenerette(uint32,uint8,uint128,uint8,uint8)"

        def gift(p_, entry=GB, test="test_gift", dcol=None):
            v_ = f"CALLDATA:{entry}#{p_}"
            dc = dcol or "a.sol::F.flag()::branch::f & 1"
            return lambda t: t.replace("\tW\tG.flags\t-", f"\tW\t{v_} G.flags\t-") + \
                f"R\tRULED-GIFT\t{dc}\t{v_}\t{entry}\ttest:test/t.t.sol::{test}\tgift\n"

        def giftf(p_, entry=GB):
            v_ = f"CALLDATA:{entry}#{p_}"
            return lambda f: (f["decisions"][3].update(inputs=["G.flags", v_]), f["inputs"].update({v_: {"player": [entry]}}))
        cases = [
            ("matching manifest passes", lambda t: t, None),
            ("new decision caught", lambda t: t.replace("D\ta.sol::F.pay()::branch::win\tW\tG.stake\t-\t\t=\n", ""), "I-06"),
            ("changed decision slice caught", lambda t: t.replace("G.cursor G.queue", "G.queue"), "I-07"),
            ("changed read side caught", lambda t: t.replace("G.queue{_readKey}", "G.queue{_writeKey}"), "I-07"),
            ("changed level caught", lambda t: t.replace("D\ta.sol::F.pay()::branch::win\tW", "D\ta.sol::F.pay()::branch::win\tS"), "I-08"),
            ("stale decision caught", lambda t: t + "D\tgone\tW\t\t-\t\t-\n", "I-02"),
            ("AMOUNT-RULED on a word-level decision caught",
             lambda t: t.replace("G.stake\t-\t\t=", "G.stake\tAMOUNT-RULED\tx\t="), "I-05"),
            ("automatic D class caught", lambda t: t.replace("AMOUNT-RULED\tquantity", "AMOUNT-RULED\tauto: q"), "I-09"),
            ("unknown class caught", lambda t: t + "R\tBOGUS\t*\tG.cap\tGAME.setCap(uint256)\t\tx\n", "I-03"),
            ("finding fails", lambda t: t.replace("G.cap\tAMOUNT-RULED", "G.cap\tFINDING"), "I-04"),
            ("UNSURE fails", lambda t: t.replace("G.cap\tAMOUNT-RULED", "G.cap\tUNSURE"), "I-10"),
            ("unpinned wildcard writer caught", lambda t: t + "R\tAMOUNT-RULED\t*\tG.cap\t*\t\tx\n", "I-05"),
            ("pinned wildcard skips other writers",
             lambda t: t.replace("G.cap\tAMOUNT-RULED\tquantity\t=", "G.cap\t-\t\t=") +
             "R\tAMOUNT-RULED\t*\tG.cap\t*\twriters:GAME.other()\tx\n", "I-10"),
            ("wildcard decision skips unreviewed inputs",
             lambda t: t.replace("G.cap\tAMOUNT-RULED\tquantity\t=", "G.cap\t-\t\t-") +
             "R\tAMOUNT-RULED\t*\tG.cap\tGAME.setCap(uint256)\t\tx\n", "I-10"),
            ("lock proof without a locked window fails",
             lambda t: t + "R\tFROZEN-LOCK\ta.sol::F.amt()::branch::x > cap\tG.cap\tGAME.setCap(uint256)\t\tx\n", "I-05"),
            ("writer on the read side caught",
             lambda t: t.replace("\t_writeKey\t_readKey\t", "\t_otherKey\t_readKey\t"), "I-12"),
            ("buffer proof needs read-side reads",
             lambda t: t.replace("\t_writeKey\t_readKey\t", "\t_writeKey\t_otherKey\t"), "I-10"),
            ("seal that does not dominate caught", lambda t: t.replace("\t_swap\tR.request()", "\t_other\tR.request()"), "I-12"),
            ("request function without a Q line caught", lambda t: t.replace("Q\tR.request()\tfresh\tthe request\n", ""), "I-12"),
            ("entropy source drift caught", lambda t: t.replace("S\tGAME.cb(uint256)\tw\n", ""), "I-11"),
            ("missing witness test caught",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t"
                           "seal:_swap;requests:R.request();test:test/t.t.sol::test_gone\tx\n", "I-05"),
            ("lock proof on a stored-selection decision is refused", lambda t: t.replace(
                "D\ta.sol::F.pay()::branch::win\tW", "D\ta.sol::F.pay()::branch::win\tS"), "I-10",
             lambda f: f["decisions"][1].update(level="S")),
            ("lock proof on a word decision that does not read the session word is refused", lambda t: t, "I-10",
             lambda f: f["decisions"][1].update(reads_word=False)),
            ("lock proof on a word decision reading the session word passes",
             lambda t: t.replace("\tW\tG.stake\t-", "\tW\tG.stake GAME.rngWordCurrent\t-"), None,
             lambda f: (f["decisions"][1].update(reads_word=False, inputs=["G.stake", "GAME.rngWordCurrent"]),
                        f["inputs"].update({"GAME.rngWordCurrent": {"all": ["GAME.cb(uint256)"], "player": []}}))),
            ("the non-VRF hash ruling on a decision in the ruled roll passes",
             lambda t: t + "D\ta.sol::DegenerusAffiliate._purchaseWinner(bytes32)::branch::r\tW\tSV:block.timestamp\t-\t\t=\n"
             "R\tRULED-NON-VRF-HASH\ta.sol::DegenerusAffiliate._purchaseWinner(bytes32)::branch::r\tSV:block.timestamp\t"
             "ANY.block-producer\tfn:DegenerusAffiliate._purchaseWinner\troll\n", None,
             lambda f: (f["decisions"].append({"id": "a.sol::DegenerusAffiliate._purchaseWinner(bytes32)::branch::r", "level": "W",
                                               "kind": "branch", "function": "DegenerusAffiliate._purchaseWinner(bytes32)",
                                               "inputs": ["SV:block.timestamp"], "sides": {}, "windows": [""]}),
                        f["inputs"].update({"SV:block.timestamp": {"player": ["ANY.block-producer"]}}))),
            ("the non-VRF hash ruling on a decision outside the ruled roll fails",
             lambda t: t + "D\ta.sol::DegenerusAffiliate._referrerOf(uint32)::index::w\tW\tSV:block.timestamp\t-\t\t=\n"
             "R\tRULED-NON-VRF-HASH\ta.sol::DegenerusAffiliate._referrerOf(uint32)::index::w\tSV:block.timestamp\t"
             "ANY.block-producer\tfn:DegenerusAffiliate._purchaseWinner\troll\n", "I-05",
             lambda f: (f["decisions"].append({"id": "a.sol::DegenerusAffiliate._referrerOf(uint32)::index::w", "level": "W",
                                               "kind": "index", "function": "DegenerusAffiliate._referrerOf(uint32)",
                                               "inputs": ["SV:block.timestamp"], "sides": {}, "windows": [""]}),
                        f["inputs"].update({"SV:block.timestamp": {"player": ["ANY.block-producer"]}}))),
            ("an unchecked ruling on an exact decision passes",
             lambda t: t + "R\tRULED-CLAIMANT-TIMING\ta.sol::F.amt()::branch::x > cap\tG.cap\tGAME.setCap(uint256)\t\tx\n", None),
            ("an unchecked ruling on a decision without selector facts fails closed (absent selector_inputs counts the "
             "input as choosing the key)",
             lambda t: t + "R\tRULED-CLAIMANT-TIMING\ta.sol::F.amt()::branch::x > cap\tG.cap\tGAME.setCap(uint256)\t\tx\n", "I-05",
             lambda f: f["decisions"][2].pop("selector_inputs")),
            ("an unchecked ruling on every decision (`*`) fails",
             lambda t: t + "R\tRULED-CLAIMANT-TIMING\t*\tG.cap\tGAME.setCap(uint256)\t\tx\n", "I-05"),
            ("an unchecked ruling on an input that chooses the decision's key fails",
             lambda t: t + "R\tRULED-CLAIMANT-TIMING\ta.sol::F.amt()::branch::x > cap\tG.cap\tGAME.setCap(uint256)\t\tx\n", "I-05",
             lambda f: f["decisions"][2].update(selector_inputs=["G.cap"])),
            ("caller mixed with the word into an index key fails",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender*\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(inputs=["GAME.walletIds", "SV:msg.sender"], selector_inputs=["SV:msg.sender"],
                                                 mixed_inputs=["SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("caller keying an index unmixed passes",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", None,
             lambda f: (f["decisions"][4].update(inputs=["GAME.walletIds", "SV:msg.sender"], selector_inputs=["SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("the caller on an index without selector facts fails closed",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(inputs=["GAME.walletIds", "SV:msg.sender"]), f["decisions"][4].pop("selector_inputs"),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("block time mixed with the word in a branch (`(word ^ block.timestamp) & 1`) fails",
             lambda t: t.replace("\tW\tG.flags\t-\t\t=", "\tW\tG.flags SV:block.timestamp*\t-\t\t=") +
             "R\tTIME-GATE\t*\tSV:block.timestamp\tANY.block-producer\t\ttime\n", "I-05",
             lambda f: (f["decisions"][3].update(inputs=["G.flags", "SV:block.timestamp"], mixed_inputs=["SV:block.timestamp"]),
                        f["inputs"].update({"SV:block.timestamp": {"player": ["ANY.block-producer"]}}))),
            ("block time deciding a word branch unmixed fails while no reviewed operand facts place it",
             lambda t: t.replace("\tW\tG.flags\t-\t\t=", "\tW\tG.flags SV:block.timestamp\t-\t\t=") +
             "R\tTIME-GATE\t*\tSV:block.timestamp\tANY.block-producer\t\ttime\n", "I-05",
             lambda f: (f["decisions"][3].update(inputs=["G.flags", "SV:block.timestamp"]),
                        f["inputs"].update({"SV:block.timestamp": {"player": ["ANY.block-producer"]}}))),
            ("block time choosing a store key fails",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:block.timestamp\t-\t\t=") +
             "R\tTIME-GATE\t*\tSV:block.timestamp\tANY.block-producer\t\ttime\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:block.timestamp"],
                                                 selector_inputs=["SV:block.timestamp"]),
                        f["inputs"].update({"SV:block.timestamp": {"player": ["ANY.block-producer"]}}))),
            ("outside state choosing a call target fails",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tEXT.price GAME.walletIds\t-\t\t=") +
             "R\tRULED-EXTERNAL-DEPENDENCY\t*\tEXT.price\tANY.outside-contract-state\t\tdep\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="target", inputs=["GAME.walletIds", "EXT.price"]),
                        f["inputs"].update({"EXT.price": {"player": ["ANY.outside-contract-state"]}}))),
            ("outside state guarding a call target only passes",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tEXT.price GAME.walletIds\t-\t\t=") +
             "R\tRULED-EXTERNAL-DEPENDENCY\t*\tEXT.price\tANY.outside-contract-state\t\tdep\n", None,
             lambda f: (f["decisions"][4].update(kind="target", inputs=["GAME.walletIds", "EXT.price"], data_inputs=["GAME.walletIds"]),
                        f["inputs"].update({"EXT.price": {"player": ["ANY.outside-contract-state"]}}))),
            ("outside state on a call target without selector facts fails closed",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tEXT.price GAME.walletIds\t-\t\t=") +
             "R\tRULED-EXTERNAL-DEPENDENCY\t*\tEXT.price\tANY.outside-contract-state\t\tdep\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="target", inputs=["GAME.walletIds", "EXT.price"], data_inputs=["GAME.walletIds"]),
                        f["decisions"][4].pop("selector_inputs"),
                        f["inputs"].update({"EXT.price": {"player": ["ANY.outside-contract-state"]}}))),
            ("gas in a key slice fails the chunk-split ruling",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:gasleft\t-\t\t=") +
             "R\tRULED-CHUNK-SPLIT\t*\tSV:gasleft\tANY.caller-gas\t\tchunks\n", "I-05",
             lambda f: (f["decisions"][4].update(inputs=["GAME.walletIds", "SV:gasleft"], selector_inputs=["SV:gasleft"]),
                        f["inputs"].update({"SV:gasleft": {"player": ["ANY.caller-gas"]}}))),
            ("chunk-split on a crank-progress branch fails while control facts are not reviewed",
             lambda t: t.replace("\tW\tG.flags\t-\t\t=", "\tW\tG.flags\t-\t\t=") +
             "R\tRULED-CHUNK-SPLIT\ta.sol::F.flag()::branch::f & 1\tG.flags\tGAME.setFlag(uint8)\t"
             "test:test/t.t.sol::test_chunks\tprogress\n", "I-05",
             lambda f: (f["decisions"][3].update(crank_reach=True, controls=[], controls_writes=["G.cursor"]),
                        f["write_kinds"]["GAME.setFlag(uint8)"]["G.flags"].update(mask="1ff"))),
            ("the open-crank proof without write facts is withheld", lambda t: t, "I-10",
             lambda f: f["write_leaves"].pop("GAME.mineRun(uint32)")),
            ("the open-crank proof on a write that stores the crank's caller is withheld", lambda t: t, "I-10",
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(value=["G.cursor", "SV:msg.sender"])),
            ("the open-crank proof on a write keyed by the crank's gas multiplier is withheld", lambda t: t, "I-10",
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"]["G.queue"].update(
                 key=["CALLDATA:GAME.mineRun(uint32)#gasMultiplierBps"])),
            ("the open-crank proof through a crank-written hop that stores the caller is withheld (fixpoint)", lambda t: t, "I-10",
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"].update({
                 "G.cursor": {"key": [], "value": ["G.tmp"], "control": []},
                 "G.tmp": {"key": [], "value": ["SV:msg.sender"], "control": []}})),
            ("the open-crank proof on a write whose condition reads the crank's caller is withheld", lambda t: t, "I-10",
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(control=["SV:msg.sender"])),
            ("the open-crank proof on a write taking the crank's msg.value is withheld", lambda t: t, "I-10",
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(value=["SV:msg.value"])),
            ("the open-crank proof without control leaves is withheld", lambda t: t, "I-10",
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].pop("control")),
            ("the open-crank proof on a write copying a player-written variable the decision does not list is withheld",
             lambda t: t, "I-10",
             lambda f: (f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(value=["G.cap"]),
                        f["decisions"][0].update(inputs=["G.queue", "G.cursor"]))),
            ("the open-crank proof on a write copying a player-written variable the decision lists passes",
             lambda t: t, None,
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(value=["G.queue"])),
            ("the open-crank proof with unknown write facts is withheld", lambda t: t, "I-10",
             lambda f: f["write_leaves"]["GAME.mineRun(uint32)"].update({"G.cursor": "unknown"})),
            ("an open-crank line on the crank's own calldata is refused",
             lambda t: t.replace("\tW\tG.cursor G.queue{_readKey}\t", "\tW\tCALLDATA:GAME.mineRun(uint32)#gasMultiplierBps G.cursor G.queue{_readKey}\t")
             + "R\tRULED-OPEN-CRANK\ta.sol::F.pick()::index::q[i]\tCALLDATA:GAME.mineRun(uint32)#gasMultiplierBps\tGAME.mineRun(uint32)\t\tx\n",
             "I-05", lambda f: (f["decisions"][0].update(inputs=["G.queue", "G.cursor", "CALLDATA:GAME.mineRun(uint32)#gasMultiplierBps"]),
                                f["inputs"].update({"CALLDATA:GAME.mineRun(uint32)#gasMultiplierBps": {"player": ["GAME.mineRun(uint32)"]}}))),
            ("a checked class on a D line is refused (its checks run only on R lines)",
             lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\tG.stake\tKEY-SEPARATED\tsep\t="), "I-05"),
            ("a proof class on a D line is refused",
             lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\tG.stake\tFROZEN-LOCK\tlock\t="), "I-05"),
            ("a compact line one of whose decisions matches nothing is stale for that decision",
             lambda t: t + "R\tAMOUNT-RULED\t" + dref("a.sol::F.amt()::branch::x > cap") + "|" + dref("a.sol::F.pay()::branch::win")
             + "\tG.cap\tGAME.setCap(uint256)\t\tx\n", "I-02"),
            ("a duplicate table key fails", lambda t: t.replace("D\ta.sol::F.pick()", "T\t@1\tone\nT\t@1\ttwo\nD\ta.sol::F.pick()", 1), "I-14"),
            ("a B line listing the unknown side fails",
             lambda t: t.replace("\t_writeKey\t_readKey\t", "\t_writeKey\t_readKey|?\t"), "I-12"),
            ("AMOUNT-RULED on the gas left fails",
             lambda t: t.replace("\tQ\tG.cap\tAMOUNT-RULED\tquantity\t=", "\tQ\tG.cap SV:gasleft\tAMOUNT-RULED\tquantity\t="),
             "I-05", lambda f: (f["decisions"][2].update(inputs=["G.cap", "SV:gasleft"]),
                                f["inputs"].update({"SV:gasleft": {"player": ["ANY.caller-gas"]}}))),
            ("AMOUNT-RULED on tx.origin fails",
             lambda t: t.replace("\tQ\tG.cap\tAMOUNT-RULED\tquantity\t=", "\tQ\tG.cap SV:tx.origin\tAMOUNT-RULED\tquantity\t="),
             "I-05", lambda f: (f["decisions"][2].update(inputs=["G.cap", "SV:tx.origin"]),
                                f["inputs"].update({"SV:tx.origin": {"player": ["ANY.caller"]}}))),
            ("an input no entry writes fails without an N line", lambda t: t.replace("\tW\tG.flags\t-", "\tW\tG.ctor G.flags\t-"),
             "I-15", lambda f: (f["decisions"][3].update(inputs=["G.flags", "G.ctor"]), f["inputs"].update({"G.ctor": {"all": [], "player": []}}))),
            ("an input no entry writes passes with an N line naming why",
             lambda t: t.replace("\tW\tG.flags\t-", "\tW\tG.ctor G.flags\t-") + "N\tG.ctor\tset once in the constructor\n",
             None, lambda f: (f["decisions"][3].update(inputs=["G.flags", "G.ctor"]), f["inputs"].update({"G.ctor": {"all": [], "player": []}}))),
            ("an N line for an input that has a writer is stale", lambda t: t + "N\tG.flags\tconstructor\n", "I-02"),
            ("a control decision with an empty slice fails without NO-INPUT",
             lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\t\t-\t\t="), "I-13",
             lambda f: f["decisions"][1].update(inputs=[], reads_word=False, kind="control", text="ok")),
            ("a control decision on a parameter every call passes a literal for passes",
             lambda t: t + "D\ta.sol::C._helper(uint256,bool)::control::isTerminal\tW\t\t-\t\t=\n", None,
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._helper(uint256,bool)::control::isTerminal",
                                                  kind="control", inputs=[], text="isTerminal"))),
            ("a control decision on a parameter some call passes a variable for fails",
             lambda t: t + "D\ta.sol::C._helper(uint256,bool)::control::a\tW\t\t-\t\t=\n", "I-13",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._helper(uint256,bool)::control::a",
                                                  kind="control", inputs=[], text="!a"))),
            ("a gift of the bet's account passes", gift("id"), None, giftf("id")),
            ("a gift of the bet's amount per spin passes", gift("amountPerSpin"), None, giftf("amountPerSpin")),
            ("a gift ruling on the bet's symbol fails", gift("symbol"), "I-05", giftf("symbol")),
            ("a gift ruling on another entry's calldata fails", gift("id", entry="GAME.other(uint32)"), "I-05",
             giftf("id", entry="GAME.other(uint32)")),
            ("a gift ruling whose witness never places the bet fails", gift("id", test="test_nocrank"), "I-05", giftf("id")),
            ("a gift ruling on every decision (`*`) fails", gift("id", dcol="*"), "I-05", giftf("id")),
            ("a gift ruling on a decision off the gift entry's path fails",
             lambda t: t.replace("\tW\tG.cursor G.queue{_readKey}\t", "\tW\tCALLDATA:" + GB + "#id G.cursor G.queue{_readKey}\t") +
             f"R\tRULED-GIFT\ta.sol::F.pick()::index::q[i]\tCALLDATA:{GB}#id\t{GB}\ttest:test/t.t.sol::test_gift\tgift\n",
             "I-05", lambda f: (f["decisions"][0].update(inputs=["G.queue", "G.cursor", f"CALLDATA:{GB}#id"]),
                                f["inputs"].update({f"CALLDATA:{GB}#id": {"player": [GB]}}))),
            ("an UNSURE line on a row a proof settles is reported, never silently overridden",
             lambda t: t + "R\tUNSURE\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t\tunclear\n", "I-10"),
            ("an UNSURE D line on a decision a proof settles is reported",
             lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\tG.stake\tUNSURE\tunclear\t="), "I-10"),
            ("crank-only proof by the absence of a write is refused", lambda t: t, "I-10",
             lambda f: (f["nocrank_writes"].update({"GAME.setFlag(uint8)": []}),
                        f["write_kinds"].pop("GAME.setFlag(uint8)"))),
            ("a recorded crank-only write of a player entry proves nothing", lambda t: t, "I-10",
             lambda f: (f["nocrank_writes"].update({"GAME.setFlag(uint8)": []}),
                        f["write_kinds"]["GAME.setFlag(uint8)"]["G.flags"].update(mask="1ff"))),
            ("a line naming CRANK-ONLY-WRITE fails as an unknown class",
             lambda t: t + "R\tCRANK-ONLY-WRITE\ta.sol::F.flag()::branch::f & 1\tG.flags\tGAME.setFlag(uint8)\t\tx\n", "I-03",
             lambda f: (f["nocrank_writes"].update({"GAME.setFlag(uint8)": []}),
                        f["write_kinds"].pop("GAME.setFlag(uint8)"))),
            ("overlapping field write is not separated", lambda t: t, "I-10",
             lambda f: f["write_kinds"]["GAME.setFlag(uint8)"]["G.flags"].update(mask="1ff")),
            ("unknown field read mask proves nothing", lambda t: t, "I-10",
             lambda f: f["decisions"][3].update(read_masks={"G.flags": "?"})),
            ("registry append under a length read caught", lambda t: t, "I-05",
             lambda f: f["decisions"][4].update(read_masks={"GAME.walletIds": "1" + "0" * 64})),
            ("registry length read by an unlisted reader caught", lambda t: t, "I-05",
             lambda f: f["decisions"][4].update(read_masks={"GAME.walletIds": "1" + "0" * 64},
                                                length_readers={"GAME.walletIds": ["C.draw()"]})),
            ("registry class on a table that is not a named registry fails",
             lambda t: t + "R\tREGISTRY-PERMANENT\ta.sol::F.flag()::branch::f & 1\tG.flags\tGAME.setFlag(uint8)\t\tregistry\n", "I-05",
             lambda f: f["write_kinds"]["GAME.setFlag(uint8)"]["G.flags"].update(mask="1ff")),
            ("registry write-once lane the decision reads fails", lambda t: t, "I-05",
             lambda f: f["write_kinds"]["GAME.register()"]["GAME.walletIds"].update(append=False, once="ff")),
            ("registry write-once lane the decision does not read passes", lambda t: t, None,
             lambda f: f["write_kinds"]["GAME.register()"]["GAME.walletIds"].update(append=False, once="ff00000000")),
            ("registry write of unknown shape caught", lambda t: t, "I-05",
             lambda f: f["write_kinds"]["GAME.register()"]["GAME.walletIds"].update(unknown=True)),
            ("AMOUNT-RULED on a key input caught", lambda t: t, "I-05",
             lambda f: f["decisions"][2].update(selector_inputs=["G.cap"])),
            ("empty word-level slice caught", lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\t\t-\t\t="), "I-13",
             lambda f: f["decisions"][1].update(inputs=[], reads_word=False)),
            ("reviewed empty slice passes", lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\t\tNO-INPUT\treads nothing\t-"),
             None, lambda f: f["decisions"][1].update(inputs=[])),
            ("caller stored outside its key caught",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(inputs=["GAME.walletIds", "SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("each row of a line is checked (first passes, second fails)",
             lambda t: t.replace("\tW\tG.flags\t-\t\t=", "\tW\tG.flags SV:msg.sender\t-\t\tSV:msg.sender")
             .replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][3].update(inputs=["G.flags", "SV:msg.sender"]),
                        f["decisions"][4].update(inputs=["GAME.walletIds", "SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("a line whose every row passes is accepted",
             lambda t: t.replace("\tW\tG.flags\t-\t\t=", "\tQ\tG.flags SV:msg.sender\t-\t\tSV:msg.sender")
             .replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", None,
             lambda f: (f["decisions"][3].update(level="Q", inputs=["G.flags", "SV:msg.sender"]),
                        f["decisions"][4].update(inputs=["GAME.walletIds", "SV:msg.sender"], selector_inputs=["SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
        ]
        helper = {"id": "a.sol::C._helper(uint256,bool)::branch::isTerminal", "level": "W", "kind": "branch",
                  "function": "C._helper(uint256,bool)", "inputs": ["G.stake"], "sides": {}, "windows": [""],
                  "mixed_inputs": [], "selector_inputs": []}
        hline = "D\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tW\tG.stake\t-\t\t=\n"

        def art(witness, dcol="fn:C._helper", cls="ANALYSIS-ARTIFACT"):
            return lambda t: t + hline + f"R\t{cls}\t{dcol}\tG.stake\tCOINFLIP.deposit(uint256)\t{witness}\tartifact\n"
        add_helper = lambda f: f["decisions"].append(dict(helper))
        def ext(fn):
            return lambda f: f["decisions"].append(dict(helper, id=f"a.sol::C.{fn}::branch::x", function=f"C.{fn}"))

        def seatcase(label, code, fn, kind, text, v, w):
            """A case: a RULED-COSMETIC-SEAT line on one seat-token decision."""
            did = f"a.sol::AFKingSubscriptionToken.{fn}::{kind}::{text}"
            mut = lambda t: t + f"D\t{did}\tW\t{v}\t-\t\t=\nR\tRULED-COSMETIC-SEAT\t{did}\t{v}\t{w}\t\tx\n"
            fx_ = lambda f: (f["decisions"].append({"id": did, "level": "W", "kind": kind, "text": text,
                                                    "function": f"AFKingSubscriptionToken.{fn}", "inputs": [v],
                                                    "sides": {}, "windows": [""]}),
                             f["inputs"].update({v: {"player": [w]}}))
            return label, mut, code, fx_

        def extline(fn, witness):
            return lambda t: (t + f"D\ta.sol::C.{fn}::branch::x\tW\tG.stake\t-\t\t=\n"
                              f"R\tANALYSIS-ARTIFACT\tfn:C.{fn.split('(')[0]}\tG.stake\tCOINFLIP.deposit(uint256)\t"
                              f"{witness}\tartifact\n")
        cases += [
            ("artifact: param union of a guarded external function passes",
             extline("credit(uint256,uint8)", "kind:param-union;fn:C.credit;param:amt"), None, ext("credit(uint256,uint8)")),
            ("artifact: param union of an unguarded external function fails",
             extline("open(uint256)", "kind:param-union;fn:C.open;param:amt"), "I-05", ext("open(uint256)")),
            ("artifact: an enum member at every call is a literal",
             extline("credit(uint256,uint8)", "kind:literal-arg;fn:C.credit;param:pool"), None, ext("credit(uint256,uint8)")),
            ("artifact: param union behind a sender modifier passes",
             extline("credit3(uint256)", "kind:param-union;fn:C.credit3;param:amt"), None, ext("credit3(uint256)")),
            ("artifact: param union of an external view passes",
             extline("peek(uint256)", "kind:param-union;fn:C.peek;param:amt"), None, ext("peek(uint256)")),
            ("artifact: param union through a one-call-site helper chain passes",
             extline("_leaf(uint32)", "kind:param-union;fn:C._leaf;param:id"), None, ext("_leaf(uint32)")),
            ("artifact: param union through a game-guarded external one-site callee passes",
             extline("ext1(uint32)", "kind:param-union;fn:C.ext1;param:id"), None, ext("ext1(uint32)")),
            ("artifact: param union through an unguarded external one-site callee fails",
             extline("ext2(uint32)", "kind:param-union;fn:C.ext2;param:id"), "I-05", ext("ext2(uint32)")),
            ("artifact: param union through a helper that changes the argument fails",
             extline("_leaf2(uint32)", "kind:param-union;fn:C._leaf2;param:id"), "I-05", ext("_leaf2(uint32)")),
            ("artifact: struct-whole through a chain of one-call-site helpers passes",
             (lambda t: t + "D\ta.sol::C._s2(Box)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::C._s2(Box)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:struct-whole;fn:C.sdecl;struct:c\tx\n"), None, ext("_s2(Box)")),
            ("artifact: struct-whole through a helper with two call sites fails",
             (lambda t: t + "D\ta.sol::C._s3(Box)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::C._s3(Box)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:struct-whole;fn:C.sdecl2;struct:c\tx\n"), "I-05", ext("_s3(Box)")),
            ("artifact: struct-whole in the declaring caller's one-site helper passes",
             (lambda t: t + "D\ta.sol::C._h(uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::C._h(uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:struct-whole;fn:C.decl;struct:c\tx\n"), None, ext("_h(uint256)")),
            ("caller reaching a keyed decision only through a guard passes",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", None,
             lambda f: (f["decisions"][4].update(inputs=["GAME.walletIds", "SV:msg.sender"], data_inputs=["GAME.walletIds"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("AMOUNT-RULED on the caller fails",
             lambda t: t.replace("\tQ\tG.cap\tAMOUNT-RULED\tquantity\t=", "\tQ\tG.cap SV:msg.sender\tAMOUNT-RULED\tquantity\t="),
             "I-05", lambda f: (f["decisions"][2].update(inputs=["G.cap", "SV:msg.sender"]),
                                f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("chunk-split ruling on a non-gas input fails",
             lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\tG.stake\t-\t\tG.stake") +
             "R\tRULED-CHUNK-SPLIT\t*\tG.stake\tCOINFLIP.deposit(uint256)\t\tchunks\n", "I-05"),
            ("an unchecked ruling with a `*` input fails",
             lambda t: t + "R\tRULED-CLAIMANT-TIMING\ta.sol::F.pay()::branch::win\t*\tCOINFLIP.deposit(uint256)\t\tx\n",
             "I-05"),
            ("an unchecked ruling as a D-line class fails",
             lambda t: t.replace("\tW\tG.stake\t-\t\t=", "\tW\tG.stake\tRULED-CLAIMANT-TIMING\tclaim\t="), "I-05"),
            ("artifact: dead branch below a literal passes", extline("_deep(uint256,bool)",
             "kind:dead-branch;fn:C._deep;param:terminal;literal:true"), None,
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._deep(uint256,bool)::branch::x",
                                                  function="C._deep(uint256,bool)", line=15))),
            ("artifact: dead branch at one named call site passes", extline("_deep(uint256,bool)",
             "kind:dead-branch;fn:C._deep;param:terminal;literal:true;site:C.sitecall()"), None,
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._deep(uint256,bool)::branch::x",
                                                  function="C._deep(uint256,bool)", line=15))),
            ("artifact: a named call site that does not call the function fails", extline("_deep(uint256,bool)",
             "kind:dead-branch;fn:C._deep;param:terminal;literal:true;site:C.d3()"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._deep(uint256,bool)::branch::x",
                                                  function="C._deep(uint256,bool)", line=15))),
            ("artifact: a live line mislabeled as a dead branch fails", extline("_deep(uint256,bool)",
             "kind:dead-branch;fn:C._deep;param:terminal;literal:true"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._deep(uint256,bool)::branch::x",
                                                  function="C._deep(uint256,bool)", line=17))),
            ("artifact: calldata that does not reach the decision in its entry passes",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.act(uint32,uint256)#amt\t") +
             "R\tANALYSIS-ARTIFACT\tfn:C._helper\tCALLDATA:GAME.act(uint32,uint256)#amt\tGAME.act(uint32,uint256)\t"
             "kind:context;fn:C.act;param:amt\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.act(uint32,uint256)#amt"],
                                                   calldata_reach=[])),
                        f["inputs"].update({"CALLDATA:GAME.act(uint32,uint256)#amt": {"player": ["GAME.act(uint32,uint256)"]}}))),
            ("artifact: calldata that reaches the decision mislabeled as context fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.act(uint32,uint256)#amt\t") +
             "R\tANALYSIS-ARTIFACT\tfn:C._helper\tCALLDATA:GAME.act(uint32,uint256)#amt\tGAME.act(uint32,uint256)\t"
             "kind:context;fn:C.act;param:amt\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.act(uint32,uint256)#amt"],
                                                   calldata_reach=["CALLDATA:GAME.act(uint32,uint256)#amt"])),
                        f["inputs"].update({"CALLDATA:GAME.act(uint32,uint256)#amt": {"player": ["GAME.act(uint32,uint256)"]}}))),
            ("account key authorized first passes",
             lambda t: t + hline.replace("\tW\t", "\tQ\t").replace("\tG.stake\t", "\tCALLDATA:GAME.act(uint32,uint256)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.act(uint32,uint256)#id\t"
             "GAME.act(uint32,uint256)\tfn:C.act;param:id\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, level="Q", inputs=["CALLDATA:GAME.act(uint32,uint256)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.act(uint32,uint256)#id": {"player": ["GAME.act(uint32,uint256)"]}}))),
            ("account key authorized in a tuple-form statement passes",
             lambda t: t + hline.replace("\tW\t", "\tQ\t").replace("\tG.stake\t", "\tCALLDATA:GAME.tup(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.tup(uint32)#id\t"
             "GAME.tup(uint32)\tfn:C.tup;param:id\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, level="Q", inputs=["CALLDATA:GAME.tup(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.tup(uint32)#id": {"player": ["GAME.tup(uint32)"]}}))),
            ("account key with a helper that does not authorize fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.tup2(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.tup2(uint32)#id\t"
             "GAME.tup2(uint32)\tfn:C.tup2;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.tup2(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.tup2(uint32)#id": {"player": ["GAME.tup2(uint32)"]}}))),
            ("account key with an authorized flag from another source fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.spoof(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.spoof(uint32)#id\t"
             "GAME.spoof(uint32)\tfn:C.spoof;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.spoof(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.spoof(uint32)#id": {"player": ["GAME.spoof(uint32)"]}}))),
            ("account key in the if/else own-wallet form passes",
             lambda t: t + hline.replace("\tW\t", "\tQ\t").replace("\tG.stake\t", "\tCALLDATA:GAME.ifel(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.ifel(uint32)#id\t"
             "GAME.ifel(uint32)\tfn:C.ifel;param:id\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, level="Q", inputs=["CALLDATA:GAME.ifel(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.ifel(uint32)#id": {"player": ["GAME.ifel(uint32)"]}}))),
            ("account key with a payee guard on the wrong variable fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.payee2(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.payee2(uint32)#id\t"
             "GAME.payee2(uint32)\tfn:C.payee2;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.payee2(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.payee2(uint32)#id": {"player": ["GAME.payee2(uint32)"]}}))),
            ("account key through a resolver on an untrusted receiver fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.rogue(uint32,address)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.rogue(uint32,address)#id\t"
             "GAME.rogue(uint32,address)\tfn:C.rogue;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.rogue(uint32,address)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.rogue(uint32,address)#id": {"player": ["GAME.rogue(uint32,address)"]}}))),
            ("account key in the `if (id != 0)` resolver form passes",
             lambda t: t + hline.replace("\tW\t", "\tQ\t").replace("\tG.stake\t", "\tCALLDATA:GAME.nz(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.nz(uint32)#id\t"
             "GAME.nz(uint32)\tfn:C.nz;param:id\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, level="Q", inputs=["CALLDATA:GAME.nz(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.nz(uint32)#id": {"player": ["GAME.nz(uint32)"]}}))),
            ("account key in an `if (id != 0)` block without the revert fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.nz2(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.nz2(uint32)#id\t"
             "GAME.nz2(uint32)\tfn:C.nz2;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.nz2(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.nz2(uint32)#id": {"player": ["GAME.nz2(uint32)"]}}))),
            ("authorized account id stored as a value passes",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.nz(uint32)#id\t").replace("::branch::", "::store::") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::store::isTerminal\tCALLDATA:GAME.nz(uint32)#id\t"
             "GAME.nz(uint32)\tfn:C.nz;param:id\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, id="a.sol::C._helper(uint256,bool)::store::isTerminal", kind="store",
                                                   inputs=["CALLDATA:GAME.nz(uint32)#id"], selector_inputs=[])),
                        f["inputs"].update({"CALLDATA:GAME.nz(uint32)#id": {"player": ["GAME.nz(uint32)"]}}))),
            ("authorized account id mixed with word data in a store fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.nz(uint32)#id\t").replace("::branch::", "::store::") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::store::isTerminal\tCALLDATA:GAME.nz(uint32)#id\t"
             "GAME.nz(uint32)\tfn:C.nz;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, id="a.sol::C._helper(uint256,bool)::store::isTerminal", kind="store",
                                                   inputs=["CALLDATA:GAME.nz(uint32)#id"], selector_inputs=[],
                                                   mixed_inputs=["CALLDATA:GAME.nz(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.nz(uint32)#id": {"player": ["GAME.nz(uint32)"]}}))),
            ("caller sizing an unkeyed store fails without reviewed key and value facts",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("caller mixed with word data in a store fails",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"],
                                                 mixed_inputs=["SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("account key behind an ALL_CAPS constant branch fails (only RULED-GIFT's pinned GNRUS form takes one)",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.gn(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.gn(uint32)#id\t"
             "GAME.gn(uint32)\tfn:C.gn;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.gn(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.gn(uint32)#id": {"player": ["GAME.gn(uint32)"]}}))),
            ("account key whose constant branch reassigns the id fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.gn2(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.gn2(uint32)#id\t"
             "GAME.gn2(uint32)\tfn:C.gn2;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.gn2(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.gn2(uint32)#id": {"player": ["GAME.gn2(uint32)"]}}))),
            ("referrer code used only for the route and the one-time binding passes",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.buy(bytes32)#code\t") +
             "R\tREFERRER-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.buy(bytes32)#code\t"
             "GAME.buy(bytes32)\tfn:C._ref;param:code\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.buy(bytes32)#code"])),
                        f["inputs"].update({"CALLDATA:GAME.buy(bytes32)#code": {"player": ["GAME.buy(bytes32)"]}}))),
            ("referrer code used as an index fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.buy(bytes32)#code\t") +
             "R\tREFERRER-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.buy(bytes32)#code\t"
             "GAME.buy(bytes32)\tfn:C._ref2;param:code\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.buy(bytes32)#code"])),
                        f["inputs"].update({"CALLDATA:GAME.buy(bytes32)#code": {"player": ["GAME.buy(bytes32)"]}}))),
            ("referrer binding outside a first-time block fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.buy(bytes32)#code\t") +
             "R\tREFERRER-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.buy(bytes32)#code\t"
             "GAME.buy(bytes32)\tfn:C._ref3;param:code\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.buy(bytes32)#code"])),
                        f["inputs"].update({"CALLDATA:GAME.buy(bytes32)#code": {"player": ["GAME.buy(bytes32)"]}}))),
            ("amount whose key role is a constant-arm branch fails while no reviewed value facts leave it out of the stored value",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tconst-arm:C._gate;var:winnerId\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"], kind="store",
                                                  function="C._gate(uint256)", text="w[winnerId] = 1"))),
            ("a constant-arm witness on a decision outside its function fails",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tconst-arm:C._gate;var:winnerId\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"], kind="store",
                                                  text="w[winnerId] = 1"))),
            ("a constant-arm witness whose variable is not the decision's key fails",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tconst-arm:C._gate;var:winnerId\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"], kind="store",
                                                  function="C._gate(uint256)", text="w[x] = winnerId"))),
            ("amount choosing between two non-constant arms fails",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tconst-arm:C._gate2;var:winnerId\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"]))),
            ("amount whose key role is an append cursor fails while no reviewed value facts leave it out of the stored value",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tappend:C._batch;array:ids;cursor:count\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"], kind="store",
                                                  function="C._batch(uint256,uint256)", text="ids[count] = uint32(i)"))),
            ("an append witness on a decision that does not write at the cursor fails",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tappend:C._batch;array:ids;cursor:count\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"], kind="store",
                                                  function="C._batch(uint256,uint256)", text="ids[i] = 1"))),
            ("appended list later indexed by word % count stays key-selecting",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tappend:C._batch2;array:ids;cursor:count\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"]))),
            ("caller mixed into a store keyed by the caller fails without reviewed key mixing facts",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender*\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"],
                                                 mixed_inputs=["SV:msg.sender"], selector_inputs=["SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("account key forwarded on every path to an authorizing module passes",
             lambda t: t + hline.replace("\tW\t", "\tQ\t").replace("\tG.stake\t", "\tCALLDATA:GAME.fwd(uint32,uint256,bool)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.fwd(uint32,uint256,bool)#id\t"
             "GAME.fwd(uint32,uint256,bool)\tfn:E.fwd;param:id\tx\n", None,
             lambda f: (f["decisions"].append(dict(helper, level="Q", inputs=["CALLDATA:GAME.fwd(uint32,uint256,bool)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.fwd(uint32,uint256,bool)#id": {"player": ["GAME.fwd(uint32,uint256,bool)"]}}))),
            ("account key with a forward path that skips authorization fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.skip(uint32,uint256,bool)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.skip(uint32,uint256,bool)#id\t"
             "GAME.skip(uint32,uint256,bool)\tfn:E.skip;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.skip(uint32,uint256,bool)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.skip(uint32,uint256,bool)#id": {"player": ["GAME.skip(uint32,uint256,bool)"]}}))),
            ("account key forwarded with a changed argument fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.chg(uint32,uint256)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.chg(uint32,uint256)#id\t"
             "GAME.chg(uint32,uint256)\tfn:E.chg;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.chg(uint32,uint256)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.chg(uint32,uint256)#id": {"player": ["GAME.chg(uint32,uint256)"]}}))),
            ("account key through an unchecked delegatecall flag fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.unchk(uint32,uint256)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.unchk(uint32,uint256)#id\t"
             "GAME.unchk(uint32,uint256)\tfn:E.unchk;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.unchk(uint32,uint256)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.unchk(uint32,uint256)#id": {"player": ["GAME.unchk(uint32,uint256)"]}}))),
            ("account key reassigned from an outer call returning another id fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.nestbad(uint32,uint256)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.nestbad(uint32,uint256)#id\t"
             "GAME.nestbad(uint32,uint256)\tfn:E.nestbad;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.nestbad(uint32,uint256)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.nestbad(uint32,uint256)#id": {"player": ["GAME.nestbad(uint32,uint256)"]}}))),
            ("dead branch through an alias written by a tuple fails",
             (lambda t: t + "D\ta.sol::D._al5(uint256,uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::D._al5(uint256,uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:dead-branch;fn:D._al5;param:payerId;literal:0\tx\n"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::D._al5(uint256,uint256)::branch::x", function="D._al5(uint256,uint256)", line=38))),
            ("dead branch in a function with inline assembly fails",
             (lambda t: t + "D\ta.sol::D._al6(uint256,uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::D._al6(uint256,uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:dead-branch;fn:D._al6;param:payerId;literal:0\tx\n"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::D._al6(uint256,uint256)::branch::x", function="D._al6(uint256,uint256)", line=46))),
            ("witness test calling the writer through a base helper passes",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_sep\tx\n", None,
             lambda f: f["inputs"]["G.stake"].update(player=['COINFLIP.deposit(uint256)'])),
            ("witness test that never calls the writer fails",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.setCap(uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_sep\tx\n", "I-05",
             lambda f: f["inputs"]["G.stake"].update(player=['GAME.setCap(uint256)'])),
            ("witness call only in an unrelated test of the same file fails",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.borrow(uint32,uint24,uint256,uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_sep\tx\n", "I-05",
             lambda f: f["inputs"]["G.stake"].update(player=['GAME.borrow(uint32,uint24,uint256,uint256)'])),
            ("witness test calling the writer directly passes",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.borrow(uint32,uint24,uint256,uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_other\tx\n", None,
             lambda f: f["inputs"]["G.stake"].update(player=['GAME.borrow(uint32,uint24,uint256,uint256)'])),
            ("witness call to the other overload fails",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.claimAffiliateDgnrs(uint32)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_ov\tx\n", "I-05",
             lambda f: f["inputs"]["G.stake"].update(player=['GAME.claimAffiliateDgnrs(uint32)', 'GAME.claimAffiliateDgnrs(uint32[])'])),
            ("witness calls to each overload by argument type pass",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.claimAffiliateDgnrs(uint32[])\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_ov\tx\n"
             "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.claimAffiliateDgnrs(uint32)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_ov1\tx\n", None,
             lambda f: f["inputs"]["G.stake"].update(player=['GAME.claimAffiliateDgnrs(uint32[])', 'GAME.claimAffiliateDgnrs(uint32)'])),
            ("witness through a typed handler that calls the writer passes",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.setCap(uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_h\tx\n", None,
             lambda f: f["inputs"]["G.stake"].update(player=["GAME.setCap(uint256)"])),
            ("witness through a handler function that does not call the writer fails (a same-named function elsewhere does)",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.setCap(uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_hnoop\tx\n", "I-05",
             lambda f: f["inputs"]["G.stake"].update(player=["GAME.setCap(uint256)"])),
            ("witness through an untyped receiver fails",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tGAME.setCap(uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_untyped\tx\n", "I-05",
             lambda f: f["inputs"]["G.stake"].update(player=["GAME.setCap(uint256)"])),
            ("dead branch through a literal alias of the parameter passes",
             (lambda t: t + "D\ta.sol::D._al(uint256,uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::D._al(uint256,uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:dead-branch;fn:D._al;param:payerId;literal:0\tx\n"), None,
             lambda f: f["decisions"].append(dict(helper, id="a.sol::D._al(uint256,uint256)::branch::x", function="D._al(uint256,uint256)", line=5))),
            ("dead branch through a reassigned alias fails",
             (lambda t: t + "D\ta.sol::D._al2(uint256,uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::D._al2(uint256,uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:dead-branch;fn:D._al2;param:payerId;literal:0\tx\n"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::D._al2(uint256,uint256)::branch::x", function="D._al2(uint256,uint256)", line=14))),
            ("dead branch through an alias of a non-literal fails",
             (lambda t: t + "D\ta.sol::D._al3(uint256,uint256,uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::D._al3(uint256,uint256,uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:dead-branch;fn:D._al3;param:payerId;literal:0\tx\n"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::D._al3(uint256,uint256,uint256)::branch::x", function="D._al3(uint256,uint256,uint256)", line=21))),
            ("dead branch through an alias whose parameter is written fails",
             (lambda t: t + "D\ta.sol::D._al4(uint256,uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::D._al4(uint256,uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:dead-branch;fn:D._al4;param:payerId;literal:0\tx\n"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::D._al4(uint256,uint256)::branch::x", function="D._al4(uint256,uint256)", line=29))),
            ("account key used before its authorization fails",
             lambda t: t + hline.replace("\tG.stake\t", "\tCALLDATA:GAME.bad(uint32)#id\t") +
             "R\tACCOUNT-KEY\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tCALLDATA:GAME.bad(uint32)#id\t"
             "GAME.bad(uint32)\tfn:C.bad;param:id\tx\n", "I-05",
             lambda f: (f["decisions"].append(dict(helper, inputs=["CALLDATA:GAME.bad(uint32)#id"])),
                        f["inputs"].update({"CALLDATA:GAME.bad(uint32)#id": {"player": ["GAME.bad(uint32)"]}}))),
            ("public-terms ruling outside the window-terms decisions fails",
             lambda t: t + "R\tRULED-PUBLIC-TERMS\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t\tx\n",
             "I-05"),
            ("artifact: an overloaded function named without a signature fails",
             lambda t: t + "D\ta.sol::C._dup(uint256)::branch::a == 1\tW\tG.stake\t-\t\t=\n"
             "R\tANALYSIS-ARTIFACT\ta.sol::C._dup(uint256)::branch::a == 1\tG.stake\tCOINFLIP.deposit(uint256)\t"
             "kind:literal-arg;fn:C._dup;param:a\tx\n", "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._dup(uint256)::branch::a == 1", function="C._dup(uint256)"))),
            ("artifact: a signature picks the overload and comments and strings are not call sites",
             lambda t: t + "D\ta.sol::C._dup(uint256)::branch::a == 1\tW\tG.stake\t-\t\t=\n"
             "R\tANALYSIS-ARTIFACT\ta.sol::C._dup(uint256)::branch::a == 1\tG.stake\tCOINFLIP.deposit(uint256)\t"
             "kind:literal-arg;fn:C._dup(uint256);param:a\tx\n", None,
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._dup(uint256)::branch::a == 1", function="C._dup(uint256)"))),
            ("forwarder data passes only when every forwarded entry passes",
             lambda t: t + "D\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\tW\t"
             "CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot CALLDATA:GAME.other(uint32)#x "
             "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data\t-\t\t=\n"
             "R\tRULED-DEITY-MENU\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data\tOWNER_GOVERNANCE.directAction(bytes,address[])\t\tx\n"
             "R\tRULED-DEITY-MENU\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot\tGAME.giveBoon(uint32,uint32,uint8)\t\tx\n"
             "R\tAMOUNT-RULED\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:GAME.other(uint32)#x\tGAME.other(uint32)\t\tx\n", "I-05",
             lambda f: (f["decisions"].append({"id": "a.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s",
                                               "level": "W", "kind": "branch", "function": "GameBoonActions._deityBoonForSlot(uint32)",
                                               "inputs": ["CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot",
                                                          "CALLDATA:GAME.other(uint32)#x",
                                                          "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data"],
                                               "sides": {}, "windows": [""]}),
                        f["inputs"].update({"CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot": {"player": ["GAME.giveBoon(uint32,uint32,uint8)"]},
                                            "CALLDATA:GAME.other(uint32)#x": {"player": ["GAME.other(uint32)"]},
                                            "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data":
                                                {"player": ["OWNER_GOVERNANCE.directAction(bytes,address[])"]}}))),
            ("generic forwarder passes when every forwarded row passes on its own line",
             lambda t: t + "D\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\tW\t"
             "CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot CALLDATA:GAME.other(uint32)#x "
             "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data\t-\t\t=\n"
             "R\tFORWARDED\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data\tOWNER_GOVERNANCE.directAction(bytes,address[])\t\tx\n"
             "R\tRULED-DEITY-MENU\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot\tGAME.giveBoon(uint32,uint32,uint8)\t\tx\n"
             "R\tAMOUNT-RULED\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:GAME.other(uint32)#x\tGAME.other(uint32)\t\tx\n", None,
             lambda f: (f["decisions"].append({"id": "a.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s",
                                               "level": "W", "kind": "store", "function": "GameBoonActions._deityBoonForSlot(uint32)",
                                               "inputs": ["CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot",
                                                          "CALLDATA:GAME.other(uint32)#x",
                                                          "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data"],
                                               "data_inputs": ["CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot"],
                                               "value_inputs": ["CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot"],
                                               "sides": {}, "windows": [""], "selector_inputs": []}),
                        f["inputs"].update({"CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot": {"player": ["GAME.giveBoon(uint32,uint32,uint8)"]},
                                            "CALLDATA:GAME.other(uint32)#x": {"player": ["GAME.other(uint32)"]},
                                            "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data":
                                                {"player": ["OWNER_GOVERNANCE.directAction(bytes,address[])"]}}))),
            ("generic forwarder with a forwarded row on the key fails",
             lambda t: t + "D\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\tW\t"
             "CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot CALLDATA:GAME.other(uint32)#x "
             "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data\t-\t\t=\n"
             "R\tFORWARDED\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data\tOWNER_GOVERNANCE.directAction(bytes,address[])\t\tx\n"
             "R\tRULED-DEITY-MENU\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot\tGAME.giveBoon(uint32,uint32,uint8)\t\tx\n"
             "R\tAMOUNT-RULED\ta.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s\t"
             "CALLDATA:GAME.other(uint32)#x\tGAME.other(uint32)\t\tx\n", "I-05",
             lambda f: (f["decisions"].append({"id": "a.sol::GameBoonActions._deityBoonForSlot(uint32)::branch::s",
                                               "level": "W", "kind": "branch", "function": "GameBoonActions._deityBoonForSlot(uint32)",
                                               "inputs": ["CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot",
                                                          "CALLDATA:GAME.other(uint32)#x",
                                                          "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data"],
                                               "sides": {}, "windows": [""], "selector_inputs": ["CALLDATA:GAME.other(uint32)#x"]}),
                        f["inputs"].update({"CALLDATA:GAME.giveBoon(uint32,uint32,uint8)#slot": {"player": ["GAME.giveBoon(uint32,uint32,uint8)"]},
                                            "CALLDATA:GAME.other(uint32)#x": {"player": ["GAME.other(uint32)"]},
                                            "CALLDATA:OWNER_GOVERNANCE.directAction(bytes,address[])#data":
                                                {"player": ["OWNER_GOVERNANCE.directAction(bytes,address[])"]}}))),
            ("cosmetic-seat ruling on the subscribe path fails",
             lambda t: t + "D\ta.sol::AFKingSubscriptionToken.consumeSeat(address,uint256)::branch::x\tW\t"
             "AFKING_SUB_TOKEN._owners\t-\t\t=\n"
             "R\tRULED-COSMETIC-SEAT\ta.sol::AFKingSubscriptionToken.consumeSeat(address,uint256)::branch::x\t"
             "AFKING_SUB_TOKEN._owners\tGAME.subscribe(uint32)\t\tx\n", "I-05",
             lambda f: (f["decisions"].append({"id": "a.sol::AFKingSubscriptionToken.consumeSeat(address,uint256)::branch::x",
                                               "level": "W", "kind": "branch",
                                               "function": "AFKingSubscriptionToken.consumeSeat(address,uint256)",
                                               "inputs": ["AFKING_SUB_TOKEN._owners"], "sides": {}, "windows": [""]}),
                        f["inputs"].update({"AFKING_SUB_TOKEN._owners": {"player": ["GAME.subscribe(uint32)"]}}))),
            ("cosmetic-seat ruling on a transfer's owner lookup passes",
             lambda t: t + "D\ta.sol::AFKingSubscriptionToken.transferFrom(address,address,uint256)::branch::x\tW\t"
             "AFKING_SUB_TOKEN._owners\t-\t\t=\n"
             "R\tRULED-COSMETIC-SEAT\ta.sol::AFKingSubscriptionToken.transferFrom(address,address,uint256)::branch::x\t"
             "AFKING_SUB_TOKEN._owners\tGAME.subscribe(uint32)\t\tx\n", None,
             lambda f: (f["decisions"].append({"id": "a.sol::AFKingSubscriptionToken.transferFrom(address,address,uint256)::branch::x",
                                               "level": "W", "kind": "branch",
                                               "function": "AFKingSubscriptionToken.transferFrom(address,address,uint256)",
                                               "inputs": ["AFKING_SUB_TOKEN._owners"], "sides": {}, "windows": [""]}),
                        f["inputs"].update({"AFKING_SUB_TOKEN._owners": {"player": ["GAME.subscribe(uint32)"]}}))),
            seatcase("cosmetic-seat ruling on a transfer's own calldata passes", None,
                     "transferFrom(address,address,uint256)", "store", "_balances[to] += 1",
                       "CALLDATA:AFKING_SUB_TOKEN.safeTransferFrom(address,address,uint256)#to",
                       "AFKING_SUB_TOKEN.safeTransferFrom(address,address,uint256)"),
            seatcase("cosmetic-seat ruling on another entry's calldata fails", "I-05",
                     "transferFrom(address,address,uint256)", "store", "_balances[to] += 1",
                       "CALLDATA:GAME.subscribe(uint32)#id", "GAME.subscribe(uint32)"),
            seatcase("cosmetic-seat ruling on a transfer's calldata in consumeSeat fails", "I-05",
                     "consumeSeat(address,uint256)", "branch", "x",
                       "CALLDATA:AFKING_SUB_TOKEN.transferFrom(address,address,uint256)#tokenId",
                       "AFKING_SUB_TOKEN.transferFrom(address,address,uint256)"),
            seatcase("cosmetic-seat ruling on the caller at a minted seat's trait store passes", None,
                     "_mintSeat(address,uint8,uint24,uint24)", "store", "_traitWords[tokenId >> 2] |= t",
                       "SV:msg.sender", "ANY.caller"),
            seatcase("cosmetic-seat ruling on the caller at a minted seat's owner store fails", "I-05",
                     "_mintSeat(address,uint8,uint24,uint24)", "store", "_owners[tokenId] = to",
                       "SV:msg.sender", "ANY.caller"),
            ("deity menu ruling outside the menu decisions fails",
             lambda t: t + "R\tRULED-DEITY-MENU\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t\tx\n",
             "I-05"),
            ("a new mixing of an input the decision already lists is drift", lambda t: t, "I-07",
             lambda f: f["decisions"][1].update(mixed_inputs=["G.stake"])),
            ("a decision no state-changing entry runs is proved VIEW-ONLY", lambda t: t, None,
             lambda f: (f["write_kinds"]["GAME.setFlag(uint8)"]["G.flags"].update(mask="1ff"),
                        f["decisions"][3].update(view_only=True))),
            ("artifact: literal argument at every call passes", art("kind:literal-arg;fn:C._helper;param:isTerminal"),
             None, add_helper),
            ("artifact: selector binding on a decision in the bound function passes",
             extline("_bind(IToken,uint256)", "kind:selector-binding;fn:C._bind;call:balanceOf"), None, ext("_bind(IToken,uint256)")),
            ("artifact: selector binding on a decision in a function the bound one runs passes",
             (lambda t: t + "D\ta.sol::C._near(uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::C._near(uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:selector-binding;fn:C._bind;call:balanceOf\tartifact\n"), None, ext("_near(uint256)")),
            ("artifact: selector binding on a decision the bound function never runs fails",
             (lambda t: t + "D\ta.sol::C._far(uint256)::branch::x\tW\tG.stake\t-\t\t=\n"
              "R\tANALYSIS-ARTIFACT\ta.sol::C._far(uint256)::branch::x\tG.stake\tCOINFLIP.deposit(uint256)\t"
              "kind:selector-binding;fn:C._bind;call:balanceOf\tartifact\n"), "I-05", ext("_far(uint256)")),
            ("artifact: a call passed as an argument is not a literal",
             extline("_lit(uint256)", "kind:literal-arg;fn:C._lit;param:a"), "I-05", ext("_lit(uint256)")),
            ("artifact: a number compared by value, not by text (`k == 0x1` at literal 1 is live)",
             extline("_hx(uint256,uint256)", "kind:dead-branch;fn:C._hx;param:k;literal:1"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._hx(uint256,uint256)::branch::x",
                                                  function="C._hx(uint256,uint256)", line=cline("a = 22;")))),
            ("artifact: a dead branch whose parameter is reassigned first fails",
             extline("_rw(uint256,bool)", "kind:dead-branch;fn:C._rw;param:t;literal:true"), "I-05",
             lambda f: f["decisions"].append(dict(helper, id="a.sol::C._rw(uint256,bool)::branch::x",
                                                  function="C._rw(uint256,bool)", line=cline("a = 23;")))),
            ("artifact: a literal argument of an unguarded external function fails",
             extline("pub(uint256,bool)", "kind:literal-arg;fn:C.pub;param:fl"), "I-05", ext("pub(uint256,bool)")),
            ("artifact: a literal argument of a function dispatched by selector fails",
             extline("_sel(uint256,bool)", "kind:literal-arg;fn:C._sel;param:fl"), "I-05", ext("_sel(uint256,bool)")),
            ("artifact: param union behind a sender guard nested in a branch fails",
             extline("ext3(uint32)", "kind:param-union;fn:C.ext3;param:id"), "I-05", ext("ext3(uint32)")),
            ("artifact: param union behind a sender guard weakened by && fails",
             extline("ext4(uint32)", "kind:param-union;fn:C.ext4;param:id"), "I-05", ext("ext4(uint32)")),
            ("artifact: a live input mislabeled as a literal argument fails",
             art("kind:literal-arg;fn:C._helper;param:a"), "I-05", add_helper),
            ("artifact: parameter union of an internal helper passes",
             art("kind:param-union;fn:C._helper;param:a"), None, add_helper),
            ("artifact: unknown kind fails", art("kind:guess;fn:C._helper;param:a"), "I-05", add_helper),
            ("artifact: a missing parameter fails", art("kind:param-union;fn:C._helper;param:zz"), "I-05", add_helper),
            ("artifact: a `*` decision is refused", art("kind:param-union;fn:C._helper;param:a", dcol="*"),
             "I-05", add_helper),
            ("artifact: a function pattern on another class is refused",
             art("kind:param-union;fn:C._helper;param:a", cls="AMOUNT-RULED"), "I-05", add_helper),
        ]
        for label, test, writer, code in [
            ("witness through an internal call of a harness inheriting the writer's contract passes",
             "test_harness", "PROD.play(uint32,uint32,uint16)", None),
            ("witness through a harness function that never calls the writer fails",
             "test_hnoop2", "PROD.play(uint32,uint32,uint16)", "I-05"),
            ("witness through a harness call written only inside a string fails",
             "test_hstr", "PROD.play(uint32,uint32,uint16)", "I-05"),
            ("witness through a harness that does not inherit the writer's contract fails",
             "test_fake", "PROD.play(uint32,uint32,uint16)", "I-05"),
            ("witness through a harness overload of another argument count fails",
             "test_h2", "PROD.play(uint32,uint32,uint16)", "I-05"),
            ("witness through a harness that overrides the writer fails",
             "test_h3", "PROD.play(uint32,uint32,uint16)", "I-05"),
            ("witness through a state receiver another function's parameter shares a name with passes",
             "test_scoped", "GAME.setCap(uint256)", None),
            ("witness through a local that shadows a state receiver of the writer's handler fails",
             "test_shadow", "GAME.setCap(uint256)", "I-05"),
            ("witness signature with uint8 for an enum of contracts/ passes", "test_enum", "PROD.buyk(uint32,Kind)", None),
            ("witness signature with an enum name for a uint8 parameter passes", "test_enum", "PROD.buyu(uint32,uint8)", None),
            ("witness signature with uint8 for a struct fails", "test_enum", "PROD.buys(uint32,Thing)", "I-05"),
            ("witness signature with uint8 for a name declared enum only in a comment fails", "test_enum",
             "PROD.buyf(uint32,Fake)", "I-05"),
            ("witness naming the writer's call only inside a string label fails", "test_label",
             "COINFLIP.deposit(uint256)", "I-05"),
            ("witness naming the writer's call only inside a single-quoted string fails", "test_sqlabel",
             "COINFLIP.deposit(uint256)", "I-05"),
            ("witness of receive() through a plain value call passes", "test_recv", "GAME.receive()", None),
            ("witness of receive() that sends no value fails", "test_nocrank", "GAME.receive()", "I-05"),
        ]:
            cases.append((label, lambda t, test=test, writer=writer: t + f"R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\t"
                          f"{writer}\tseal:_swap;requests:R.request();test:test/t.t.sol::{test}\tx\n", code,
                          lambda f, writer=writer: f["inputs"]["G.stake"].update(player=[writer])))
        ks = lambda wit, w="COINFLIP.deposit(uint256)": (lambda t: t + f"R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\t"
                                                              f"{w}\t{wit}\tx\n")
        kw_ = lambda w: (lambda f: f["inputs"]["G.stake"].update(player=[w]))
        cases += [
            ("key separation with a seal on the request path passes", ks("seal:_swap;requests:R.request();test:test/t.t.sol::test_sep"), None),
            ("key separation with a seal neither on the request path nor run by the writer fails",
             ks("seal:_helper;test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation with a seal only the writer runs fails (a writer guard is guard:, tied to its facts)",
             ks("seal:_guardKey;requests:R.request();test:test/t.t.sol::test_harness",
                "PROD.play(uint32,uint32,uint16)"), "I-05", kw_("PROD.play(uint32,uint32,uint16)")),
            ("key separation with a seal the writer never runs fails",
             ks("seal:_idle;test:test/t.t.sol::test_harness", "PROD.play(uint32,uint32,uint16)"), "I-05",
             kw_("PROD.play(uint32,uint32,uint16)")),
            ("key separation whose seal is the writer itself fails",
             ks("seal:play;test:test/t.t.sol::test_harness", "PROD.play(uint32,uint32,uint16)"), "I-05",
             kw_("PROD.play(uint32,uint32,uint16)")),
            ("key separation without a seal fails", ks("test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation with a seal the request function runs only through its closure fails (sealed_by only)",
             ks("seal:sealPeer;requests:R.request();test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation with a seal of that contract the request never runs fails",
             ks("seal:farPeer;test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation naming no fresh request fails", ks("seal:_swap;test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation naming a request that is not a live fresh one fails",
             ks("seal:_swap;requests:R.other();test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation omitting a fresh request the decision may run under fails",
             lambda t: ks("seal:_swap;requests:R.request();test:test/t.t.sol::test_sep")(t) + "Q\tR.mid()\tfresh\tmid\n",
             "I-05", lambda f: f["requests"].update({"R.mid()": {"sealed_by": ["_swap"], "sealed_in_tx": [], "facts": []}})),
            ("key separation naming every fresh request whose sealed_by holds the seal passes",
             lambda t: ks("seal:_swap;requests:R.mid()|R.request();test:test/t.t.sol::test_sep")(t) + "Q\tR.mid()\tfresh\tmid\n",
             None, lambda f: f["requests"].update({"R.mid()": {"sealed_by": ["_swap"], "sealed_in_tx": [], "facts": []}})),
            ("key separation whose seal only runs later in one request's transaction fails",
             lambda t: ks("seal:_swap;requests:R.mid()|R.request();test:test/t.t.sol::test_sep")(t) + "Q\tR.mid()\tfresh\tmid\n",
             "I-05", lambda f: f["requests"].update({"R.mid()": {"sealed_by": [], "sealed_in_tx": ["_swap"], "facts": []}})),
            ("key separation with a view seal fails",
             ks("seal:_peekSwap;requests:R.request();test:test/t.t.sol::test_sep"), "I-05",
             lambda f: f["requests"]["R.request()"]["sealed_by"].append("_peekSwap")),
            ("key separation whose seal writes nothing in the decision's key slice fails",
             ks("seal:_swapOther;requests:R.request();test:test/t.t.sol::test_sep"), "I-05",
             lambda f: f["requests"]["R.request()"]["sealed_by"].append("_swapOther")),
            ("key separation whose seal writes only the row's own input fails",
             ks("seal:_swap;requests:R.request();test:test/t.t.sol::test_sep"), "I-05",
             lambda f: f["decisions"][1].update(selector_inputs=["G.stake"])),
            ("key separation by a writer guard read on every write path and keying the decision passes",
             ks("guard:G.slot;test:test/t.t.sol::test_sep"), None,
             lambda f: f.setdefault("writer_guard_reads", {}).update({"COINFLIP.deposit(uint256)": {"G.stake": ["G.slot"]}})),
            ("key separation by a guard the writer's facts do not show fails",
             ks("guard:G.slot;test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation by a guard outside the decision's key slice fails",
             ks("guard:G.other;test:test/t.t.sol::test_sep"), "I-05",
             lambda f: f.setdefault("writer_guard_reads", {}).update({"COINFLIP.deposit(uint256)": {"G.stake": ["G.other"]}})),
            ("key separation naming both a seal and a guard fails",
             ks("seal:_swap;requests:R.request();guard:G.slot;test:test/t.t.sol::test_sep"), "I-05"),
            ("key separation on every input (`*`) fails",
             lambda t: t + "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\t*\tCOINFLIP.deposit(uint256)\t"
                           "seal:_swap;requests:R.request();test:test/t.t.sol::test_sep\tx\n", "I-05"),
            ("sealed-before on every input (`*`) fails",
             lambda t: t + "R\tSEALED-BEFORE\ta.sol::F.pay()::branch::win\t*\tCOINFLIP.deposit(uint256)\t"
                           "test:test/t.t.sol::test_sep\tx\n", "I-05"),
            ("a witness that is not a test or invariant function fails", ks("seal:_swap;requests:R.request();test:test/t.t.sol::helperSep"), "I-05"),
            ("an invariant witness passes", ks("seal:_swap;requests:R.request();test:test/t.t.sol::invariant_sep"), None),
            ("a sealed-before witness that is not a test function fails",
             lambda t: t + "R\tSEALED-BEFORE\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t"
                           "test:test/t.t.sol::helperSep\tx\n", "I-05"),
        ]
        wh = lambda e: (f"fn:C.{e};param:id", f"CALLDATA:GAME.{e}(uint32,uint256)#id", f"GAME.{e}(uint32,uint256)")
        ak = "CALLDATA:GAME.act(uint32,uint256)#id", "GAME.act(uint32,uint256)"
        st_ = lambda fn, txt: dict(function=f"C.{fn}(uint32,uint256)", text=txt, line=cline(txt + ";"),
                                   selector_inputs=[ak[0]], mixed_inputs=[ak[0]], data_inputs=[ak[0]])
        for label, (mut, fx_), code in [
            ("account key through a literal-false flag ternary resolver passes", akrow(*wh("wh"), level="Q"), None),
            ("account key through a flag ternary with a non-literal flag fails",
             akrow("fn:C.whv;param:id", "CALLDATA:GAME.whv(uint32,uint256,bool)#id", "GAME.whv(uint32,uint256,bool)"), "I-05"),
            ("account key through a flag ternary with a literal true flag fails", akrow(*wh("wht")), "I-05"),
            ("account key through a flag ternary whose flag the callee reassigns fails", akrow(*wh("whr")), "I-05"),
            ("account key through a flag ternary under a short-circuit fails", akrow(*wh("whs")), "I-05"),
            ("account key resolved under a short-circuit fails",
             akrow("fn:C.sc;param:id", "CALLDATA:GAME.sc(uint32,bool)#id", "GAME.sc(uint32,bool)"), "I-05"),
            ("account key that only guards an index passes",
             akrow("fn:C.act;param:id", *ak, kind="index", data_inputs=[], selector_inputs=[]), None),
            ("account key mixed with the word on an index's key fails",
             akrow("fn:C.act;param:id", *ak, kind="index", data_inputs=[ak[0]], selector_inputs=[ak[0]],
                   mixed_inputs=[ak[0]]), "I-05"),
            ("account key on an index's key unmixed passes",
             akrow("fn:C.act;param:id", *ak, kind="index", data_inputs=[ak[0]], selector_inputs=[ak[0]],
                   mixed_inputs=[]), None),
            ("account key named on a same-named function of a contract not at the entry's address fails",
             akrow("fn:Other2.act;param:id", *ak), "I-05"),
            ("account key in an index's data slice outside its key fails",
             akrow("fn:C.act;param:id", *ak, kind="index", data_inputs=[ak[0]], selector_inputs=[]), "I-05"),
            ("account key with no data slice in the facts fails closed on an index",
             akrow("fn:C.act;param:id", *ak, kind="index", selector_inputs=[]), "I-05"),
            ("account key keying a store of a literal passes",
             akrow("fn:C.act;param:id", *ak, kind="store", **st_("_st", "bal[id] += 1")), None),
            ("account key reaching the stored value fails",
             akrow("fn:C.act;param:id", *ak, kind="store", **st_("_st2", "bal[id] = id + w")), "I-05"),
            ("a store text that does not match its source line fails",
             akrow("fn:C.act;param:id", *ak, kind="store", **dict(st_("_st3", "bal[id] = 1 + id"), text="bal[id] = 1")), "I-05"),
        ]:
            cases.append((label, mut, code, fx_))
        for mask, code in (("400", None), ("c00", "I-05")):
            cases.append((f"swap vote writing flag bits {mask}",
                          lambda t: t.replace("\tW\tG.flags\t-\t\t=", "\tW\tG.flags GAME.rngFlagsAndNudges\t-\t\t=") +
                          "R\tRULED-VRF-COORDINATOR-SWAP\t*\tGAME.rngFlagsAndNudges\tADMIN.vote(uint256,bool)\t\tswap\n",
                          code,
                          lambda f, mask=mask: (
                              f["decisions"][3].update(inputs=["G.flags", "GAME.rngFlagsAndNudges"]),
                              f["inputs"].update({"GAME.rngFlagsAndNudges": {"player": ["ADMIN.vote(uint256,bool)"]}}),
                              f["write_kinds"].update({"ADMIN.vote(uint256,bool)": {"GAME.rngFlagsAndNudges": {
                                  "append": False, "once": "0", "mask": mask, "unknown": False}}}))))
        for fn_, code in (("_tally(uint256)", None), ("_other(uint256)", "I-05")):
            did = f"a.sol::DegenerusAdmin.{fn_}::branch::x"
            cases.append((f"swap governance state on {'a decision of the swap path passes' if code is None else 'a decision off the swap path fails'}",
                          lambda t, did=did: t + f"D\t{did}\tW\tADMIN.proposals\t-\t\t=\n"
                          f"R\tRULED-VRF-COORDINATOR-SWAP\t{did}\tADMIN.proposals\tADMIN.vote(uint256,bool)\t\tswap\n",
                          code,
                          lambda f, did=did, fn_=fn_: (f["decisions"].append({"id": did, "level": "W", "kind": "branch",
                                                                              "function": f"DegenerusAdmin.{fn_}",
                                                                              "inputs": ["ADMIN.proposals"], "sides": {},
                                                                              "windows": [""]}),
                                                       f["inputs"].update({"ADMIN.proposals": {"player": ["ADMIN.vote(uint256,bool)"]}}))))
        import copy
        # every fixture test runs every writer the cases name (synthetic execution evidence): these
        # cases check the static binding; the evidence rules have their own cases below and in
        # scripts/run-rng-witness-tests.py --self-test
        WITNESS_EVIDENCE = rng_gates.synthetic_evidence(
            root, [f"test/t.t.sol::{n}" for n in rng_gates.file_functions(root / "test/t.t.sol")],
            {x for case in cases for x in re.findall(r"\t([A-Z][A-Z0-9_]*\.\w+\([^)\t]*\))(?=\t)", case[1](base))},
            _enum_names(root))
        for case in cases:
            label, mutate, code = case[:3]
            fx = copy.deepcopy(facts)
            if len(case) > 3:
                case[3](fx)
            mf = root / "m.tsv"
            mf.write_text(mutate(base))
            adopt_pins(fx, mf)               # a reviewed fixture: its D lines carry adopted pins
            fails, _ = check(fx, mf, root, quiet=True)
            hit = (not fails) if code is None else any(f["code"] == code for f in fails)
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", [f["code"] + " " + f["text"][:120] for f in fails[:4]])
            ok = ok and hit
        # the compact and expanded forms classify every row identically
        rich = base + "".join(f"R\tAMOUNT-RULED\t{d}\tG.cap\tGAME.setCap(uint256)\t\tthe same long shared reason text\n"
                              for d in ("a.sol::F.amt()::branch::x > cap",)) + \
            "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t" \
            "seal:_swap;requests:R.request();test:test/t.t.sol::test_sep\tthe same long shared reason text\n" + \
            "R\tUNSURE\ta.sol::F.flag()::branch::f & 1\tG.flags\tGAME.setFlag(uint8)\t\tthe same long shared reason text\n" + \
            "R\tUNSURE\ta.sol::F.reg()::index::w[id]\tGAME.walletIds\tGAME.setFlag(uint8)\t\tthe same long shared reason text\n"
        full, comp, back = root / "full.tsv", root / "comp.tsv", root / "back.tsv"
        full.write_text(rich)
        adopt_pins(facts, full)
        convert(full, comp, True)
        convert(comp, back, False)

        def verdicts(path):
            g_ = Gate(facts, parse(path), root)
            got_ = {row: (src_, c_) for row, (src_, c_, _l) in g_.classify().items()}
            fails_, _ = check(facts, path, root, quiet=True)
            return got_, sorted((f_["code"], f_["d"], f_["v"], f_["w"]) for f_ in fails_)
        a_, b_, c_ = verdicts(full), verdicts(comp), verdicts(back)
        hit = a_ == b_ == c_ and "@" in comp.read_text() and "d:" in comp.read_text()
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: compact and expanded forms classify alike")
        ok = ok and hit
        bad = comp.read_text().replace("\tR\t", "\tR\t")
        bad = "\n".join(ln.replace("d:", "d:0", 1) if ln.startswith("R\t") and "d:" in ln else ln
                        for ln in bad.splitlines()) + "\n"
        comp.write_text(bad)
        fails, _ = check(facts, comp, root, quiet=True)
        hit = any(f["code"] == "I-14" for f in fails)
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: an unknown decision reference fails")
        ok = ok and hit
        # --write never launders drift through an exact-decision line: a Q branch that becomes a
        # word-level mixing branch, and a word branch whose input becomes mixed, both unsettle
        for label, fxm, extra in [
            ("an exact AMOUNT-RULED line does not settle a row --write moved to a mixing word branch",
             lambda f: f["decisions"][2].update(level="W", mixed_inputs=["G.cap"]),
             "R\tAMOUNT-RULED\ta.sol::F.amt()::branch::x > cap\tG.cap\tGAME.setCap(uint256)\t\tsizes\n"),
            ("an exact KEY-SEPARATED line does not settle a row whose input --write marks newly mixed",
             lambda f: f["decisions"][1].update(mixed_inputs=["G.stake"]),
             "R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t"
             "seal:_swap;requests:R.request();test:test/t.t.sol::test_sep\tx\n")]:
            fx = copy.deepcopy(facts)
            if "KEY" in label:
                fx["writer_facts"]["COINFLIP.deposit(uint256)"]["G.stake"] = []     # no lock proof
            mf = root / "m.tsv"
            mf.write_text(base + extra)
            adopt_pins(fx, mf)
            f0, _ = check(fx, mf, root, quiet=True)
            fxm(fx)
            write(fx, mf)
            fails, _ = check(fx, mf, root, quiet=True)
            v_ = "G.cap" if "AMOUNT" in label else "G.stake"
            hit = not f0 and any(f["code"] in ("I-10", "I-05") and f["v"] == v_ for f in fails)
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", [f["code"] + " " + f["text"][:120] for f in (f0 or fails)[:4]])
            ok = ok and hit
        # AMOUNT-RULED on a word branch: credited only from reviewed comparison and control facts
        saved = CREDIT_FIELDS
        rid, sid, xid = "a.sol::F.roll()::branch::r < s", "a.sol::F.roll()::store::pay = x", "a.sol::F.roll()::index::q[k]"
        word_side = {"const": False, "inputs": [], "mixed": [], "level": "W", "word_data": True, "word_free": False}
        free_side = {"const": False, "inputs": ["G.stake"], "mixed": [], "level": None, "word_data": False, "word_free": True}
        free_const = {"const": True, "inputs": [], "mixed": [], "level": None, "word_data": False, "word_free": True}
        # the comparison carries no word (`stake > cap` under a word branch): the default
        free_ops = {"op": "<", "negated": False, "left": free_const, "right": free_side}
        # the reviewer's construct: a player-moved threshold the word is measured against
        thr_ops = {"op": "<", "negated": False, "left": word_side, "right": free_side}
        amt_text = (base + f"D\t{rid}\tW\tG.stake\t-\t\t=\nD\t{sid}\tW\t\t-\t\t-\nD\t{xid}\tW\tG.stake*\t-\t\t=\n"
                    f"R\tAMOUNT-RULED\t{rid}\tG.stake\tCOINFLIP.deposit(uint256)\t\tsizes the payout\n"
                    f"R\tAMOUNT-RULED\t{xid}\tG.stake\tCOINFLIP.deposit(uint256)\t\tsizes\n")

        def amt_facts(ops=None, ctl=None, cw=None, xkey=None, extra=None):
            f = copy.deepcopy(facts)
            f["writer_facts"]["COINFLIP.deposit(uint256)"]["G.stake"] = []
            f["decisions"] += [
                {"id": rid, "level": "W", "kind": "branch", "function": "F.roll()", "inputs": ["G.stake"], "sides": {},
                 "windows": [""], "selector_inputs": [], "operands_cmp": ops if ops is not None else free_ops,
                 "controls": ctl if ctl is not None else [sid], "controls_writes": cw if cw is not None else ["G.pay"]},
                {"id": sid, "level": "W", "kind": "store", "function": "F.roll()", "inputs": [], "sides": {}, "windows": [""],
                 "reads_word": True, "selector_inputs": [], "outcome_dependent": {rid: False}, "amount_sink": True,
                 "containers": ["G.pay"]},
                dict({"id": xid, "level": "W", "kind": "index", "function": "F.roll()", "inputs": ["G.stake"], "sides": {},
                      "windows": [""], "mixed_inputs": ["G.stake"], "selector_inputs": []}, **(xkey or {}))]
            if extra:
                extra(f)
            return f
        allf = frozenset({"controls", "controls_writes", "operands_cmp", "key_inputs", "key_mixed", "write_leaves",
                          "outcome_dependent", "amount_sink", "midday_writes", "bounty_writes"})
        amt_cases = [
            ("amount on a word branch fails while the comparison facts are not reviewed", frozenset(), amt_facts(), rid),
            ("amount in a word-free comparison of a word branch controlling only an outcome-independent amount sink passes",
             allf, amt_facts(), None),
            ("amount as the threshold a word is compared with (`roll < liveStake`, the stake side word-free) fails", allf,
             amt_facts(ops=thr_ops), rid),
            ("amount as the threshold of a word comparison gating an amount sink and a transfer fails", allf,
             amt_facts(ops=thr_ops, cw=["G.pay", "OUTSIDE:a.sol:3:p.transfer(prize)"],
                       extra=lambda f: f["decisions"][6].update(outcome_dependent={rid: True})), rid),
            ("amount compared with a side that carries the word only through a condition fails", allf,
             amt_facts(ops=dict(free_ops, left=dict(free_const, const=False, level="S", word_free=False))), rid),
            ("amount mixed with the word on one side (`(word ^ stake) & 1`) fails", allf,
             amt_facts(ops={"op": "!=", "negated": False, "left": dict(word_side, inputs=["G.stake"], mixed=["G.stake"]),
                            "right": {"const": True, "inputs": [], "mixed": [], "level": None, "word_data": False}}), rid),
            ("amount on a side the facts do not mark word-free fails", allf,
             amt_facts(ops=dict(free_ops, right=dict(free_side, word_free=False))), rid),
            ("amount on a branch gating a win flag (`roll < odds` controls `won[p] = true`) fails", allf,
             amt_facts(extra=lambda f: f["decisions"][6].update(outcome_dependent={rid: True}, amount_sink=False)), rid),
            ("amount on a branch gating an outcome-dependent amount sink fails (`if (c) paid += prize` pays by outcome)",
             allf, amt_facts(extra=lambda f: f["decisions"][6].update(outcome_dependent={rid: True}, amount_sink=True)), rid),
            ("amount on a branch controlling an outside call or transfer fails", allf,
             amt_facts(cw=["G.pay", "OUTSIDE:a.sol:3:p.transfer(prize)"]), rid),
            ("amount on a branch controlling a write no listed amount-sink store makes fails", allf,
             amt_facts(cw=["G.pay", "G.other"]), rid),
            ("amount on a branch whose controlled store is no amount sink fails", allf,
             amt_facts(extra=lambda f: f["decisions"][6].update(amount_sink=False)), rid),
            ("amount on a branch whose controlled store's amount-sink fact is not reviewed fails",
             allf - {"amount_sink"}, amt_facts(), rid),
            ("amount on a branch gating a store with no outcome facts fails (no store exemption)", allf,
             amt_facts(extra=lambda f: f["decisions"][6].pop("outcome_dependent")), rid),
            ("amount on a branch with unknown outcome facts fails", allf,
             amt_facts(extra=lambda f: f["decisions"][6].update(outcome_dependent="unknown")), rid),
            ("amount on a branch whose controls are positions in the decisions list passes", allf,
             amt_facts(ctl=[6], extra=lambda f: f["decisions"][6].update(outcome_dependent={"5": False})), None),
            ("amount on a branch that is no single comparison fails", allf, amt_facts(ops="unknown"), rid),
            ("amount on a branch whose controls are empty fails", allf, amt_facts(ctl=[]), rid),
            ("amount on a branch controlling a word index fails", allf, amt_facts(ctl=[sid, xid]), rid),
            ("amount on a branch controlling a write of a key input fails", allf, amt_facts(
                extra=lambda f: f["decisions"][4].update(selector_inputs=["G.pay"])), rid),
            ("amount mixed into an index's operands fails without key facts", allf, amt_facts(), xid),
            ("amount mixed into an index's operands outside its reviewed key facts passes", allf,
             amt_facts(xkey={"key_inputs": [], "key_mixed": []}), None),
        ]
        for label, cf, fx, bad in amt_cases:
            CREDIT_FIELDS = cf
            mf = root / "m.tsv"
            mf.write_text(amt_text)
            adopt_pins(fx, mf)
            fails, _ = check(fx, mf, root, quiet=True)
            CREDIT_FIELDS = saved
            if bad is None and "index" not in label:
                hit = not any(f["d"] == rid for f in fails)
            elif bad is None:
                hit = not any(f["d"] == xid for f in fails)
            else:
                hit = any(f["code"] == "I-05" and f["d"] == bad for f in fails)
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", [f["code"] + " " + f["text"][:140] for f in fails[:4]])
            ok = ok and hit
        # checks that credit reviewed key, value and control facts (item 8)
        allf8 = allf | {"value_mixed", "key_inputs", "window_requests", "value_inputs", "amount_sink", "amount_arg",
                        "swallow_arm", "chunk_break_inputs", "meter_sinks", "chunk_miner_roles", "crank_reach",
                        "swallow_sites", "chunk_local_reach", "chunk_head_workers", "chunk_stop_workers",
                        "chunk_run_workers"}
        cflag = lambda ctl, cw: (lambda f: (f["decisions"][3].update(crank_reach=True, controls=ctl, controls_writes=cw),
                                            f["write_kinds"]["GAME.setFlag(uint8)"]["G.flags"].update(mask="1ff")))
        chunk = lambda test: (lambda t: t + "R\tRULED-CHUNK-SPLIT\ta.sol::F.flag()::branch::f & 1\tG.flags\tGAME.setFlag(uint8)\t"
                              f"test:test/t.t.sol::{test}\tprogress\n")
        chunk2 = lambda test: (lambda t: t + "R\tRULED-CHUNK-SPLIT\ta.sol::F.flag()::branch::f & 1\tG.flags\tGAME.setFlag(uint8)\t"
                               f"test:test/fuzz/MineFlipDeterminism.t.sol::{test}\tprogress\n")
        site = lambda n: f"contracts/modules/GameMiner.sol:{n}:GameMiner._mineFlip(uint32):(ok,result) = target.call(callData)"
        chunkw = lambda ref: (lambda t: t + "R\tRULED-CHUNK-SPLIT\ta.sol::F.flag()::branch::f & 1\tG.flags\tGAME.setFlag(uint8)\t"  # noqa: E731
                              f"test:{ref}\tprogress\n")

        full_calls = [{"stop": "0xaaaaaaaa", "unfinished": True, "ran": ["0xaaaaaaaa"]},
                      {"stop": "-", "ran": ["0xaaaaaaaa", "0xbbbbbbbb"]}]

        def cfx(cbi=None, arm214="break-only", eff213=None, evidence=True, stops=("0x1", "0x2"), crank=True,
                local=(), calls=None, head_workers=None, roles=None, ref="test/fuzz/MineFlipDeterminism.t.sol::test_det"):
            local = list(local)
            calls = full_calls if calls is None else calls
            def fx_(f):
                if head_workers is not None:
                    f["chunk_head_workers"] = head_workers
                f["swallow_sites"] = {site(213): {}, site(214): {}, "contracts/X.sol:9:X.f():y.call()": {}}
                f["swallow_arm"] = {site(213): {"arm": "break-only", "effects": eff213 or ["bounty:a.sol:1"]},
                                    site(214): {"arm": arm214, "effects": ["bounty:a.sol:2"]}}
                if roles is not None:
                    f["decisions"][3]["chunk_miner_roles"] = roles
                f["decisions"][3].update(crank_reach=crank, chunk_break_inputs=["G.flags"] if cbi is None else cbi,
                                         chunk_local_reach=local, chunk_stop_workers=["0xaaaaaaaa"],
                                         chunk_run_workers=["0xaaaaaaaa", "0xbbbbbbbb"])
                f["write_kinds"]["GAME.setFlag(uint8)"]["G.flags"].update(mask="1ff")
                CHUNK_EVIDENCE.clear()
                if evidence:
                    CHUNK_EVIDENCE[ref] = {
                        "sources_sha256": rng_gates.sources_digest(root),
                        "variants": [{"stopped_at": x, "calls": [dict({"seg": 0}, **c_) for c_ in calls], "matched": True}
                                     for x in stops]}
            return fx_
        gasrow = lambda t: (chunk2("test_det")(t).replace("\tW\tG.flags\t-\t\t=", "\tW\tG.flags SV:gasleft\t-\t\t=") +
                            "R\tRULED-CHUNK-SPLIT\ta.sol::F.flag()::branch::f & 1\tSV:gasleft\tANY.caller-gas\t"
                            "test:test/fuzz/MineFlipDeterminism.t.sol::test_det\tprogress\n")

        def gasfx(ms):
            def fx_(f):
                cfx(cbi=["G.flags", "SV:gasleft"])(f)
                free_ = {"const": False, "mixed": [], "level": None, "word_data": False, "word_free": True}
                f["decisions"][3].update(inputs=["G.flags", "SV:gasleft"], operands_cmp={
                    "op": "<", "negated": False, "left": dict(free_, inputs=["G.flags"]),
                    "right": dict(free_, inputs=["SV:gasleft"])})
                f["inputs"].update({"SV:gasleft": {"all": ["ANY.caller-gas"], "player": ["ANY.caller-gas"]}})
                if ms is not None:
                    f["meter_sinks"] = ms
            return fx_

        def arms(a214="break-only"):
            def fx_(f):
                f["swallow_sites"] = {site(213): {}, site(214): {}}
                f["swallow_arm"] = {site(213): {"arm": "break-only", "effects": ["bounty:a.sol:1"]},
                                    site(214): {"arm": a214, "effects": ["bounty:a.sol:2"]}}
            return fx_
        sid8 = "a.sol::F.flag()::store::cur = 1"
        addq = lambda f: f["decisions"].append({"id": sid8, "level": "Q", "kind": "store", "function": "F.flag()",
                                                 "inputs": [], "sides": {}, "windows": [""], "mixed_inputs": []})
        trusted_cases = [
            ("caller sizing an unkeyed store passes with reviewed key and value facts",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", None,
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"],
                                                 key_inputs=["GAME.walletIds"], value_mixed=[]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("caller sizing an unkeyed store with the caller in the reviewed key fails",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"],
                                                 key_inputs=["SV:msg.sender"], value_mixed=[]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("caller mixed into the value of a store keyed by the caller fails without value facts leaving it out (no ruling names it)",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender*\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"],
                                                 mixed_inputs=["SV:msg.sender"], selector_inputs=["SV:msg.sender"],
                                                 key_mixed=[]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("caller mixed into the key of a store keyed by the caller fails",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender*\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", "I-05",
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"],
                                                 mixed_inputs=["SV:msg.sender"], selector_inputs=["SV:msg.sender"],
                                                 key_mixed=["SV:msg.sender"]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("chunk-split progress form with break-only sites, the input in chunk_break_inputs, the witness and its evidence passes",
             chunk2("test_det"), None, cfx()),
            ("chunk-split progress form with an input outside chunk_break_inputs fails", chunk2("test_det"), "I-05",
             cfx(cbi=[])),
            ("chunk-split progress form with unknown chunk_break_inputs fails", chunk2("test_det"), "I-05", cfx(cbi="unknown")),
            ("chunk-split progress form with a miner swallow site that is not break-only fails, naming the site",
             chunk2("test_det"), "SITE:GameMiner.sol:214", cfx(arm214="unknown")),
            ("chunk-split progress form with a non-bounty effect at a swallow site fails", chunk2("test_det"),
             "SITE:GameMiner.sol:213", cfx(eff213=["store:GAME.x"])),
            ("chunk-split progress form naming another witness fails", chunk("test_chunks"), "I-05", cfx()),
            ("chunk-split progress form whose witness never runs the crank fails", chunk2("test_nocrank"), "I-05", cfx()),
            ("chunk-split progress form without trace evidence fails", chunk2("test_det"), "I-05", cfx(evidence=False)),
            ("chunk-split progress form whose variants all stopped at one worker fails", chunk2("test_det"), "I-05",
             cfx(stops=["0x1", "0x1"])),
            ("chunk-split progress form outside the crank fails", chunk2("test_det"), "I-05", cfx(crank=False)),
            ("chunk-split progress form whose evidence never stops on the row's path fails", chunk2("test_det"), "I-05",
             cfx(calls=[{"stop": "0xcccccccc", "unfinished": True, "ran": ["0xcccccccc"]}, {"stop": "-", "ran": ["0xbbbbbbbb"]}])),
            ("chunk-split progress form whose decision never runs after a stop on its path fails", chunk2("test_det"),
             "I-05", cfx(calls=[{"stop": "-", "ran": ["0xbbbbbbbb"]},
                               {"stop": "0xaaaaaaaa", "unfinished": True, "ran": ["0xaaaaaaaa"]}])),
            ("chunk-split progress form on a decision a chunk-local value reaches by data fails", chunk2("test_det"),
             "I-05", cfx(local=["W._work:processed"])),
            ("chunk-split progress form on a decision a chunk-local value reaches passes with its worker's resumption",
             chunk2("test_det"), None, cfx(local=["W._work:i"], head_workers={"W._work:i": ["0xaaaaaaaa"]},
                                           calls=[{"stop": "0xaaaaaaaa", "unfinished": True, "ran": ["0xaaaaaaaa"]},
                                                  {"stop": "-", "ran": ["0xaaaaaaaa", "0xbbbbbbbb"],
                                                   "resumed": ["0xaaaaaaaa"]}])),
            ("chunk-split progress form on a decision a chunk-local value reaches fails when its worker stops but "
             "never resumes", chunk2("test_det"), "I-05",
             cfx(local=["W._work:i"], head_workers={"W._work:i": ["0xaaaaaaaa"]})),
            ("chunk-split progress form on a decision outside the miner and the Coinflip credit that the miner's "
             "bounty value reaches fails even with the bounty role (6b #5)",
             chunk2("test_det"), "I-05", cfx(local=["GameMiner._mineFlip:unpaidAttemptGas"],
                                           head_workers={"GameMiner._mineFlip:unpaidAttemptGas": []},
                                           roles={"GameMiner._mineFlip:unpaidAttemptGas": "bounty"})),
            ("chunk-split progress form on a decision the miner's loop counter bounds passes with the reviewed role",
             chunk2("test_det"), None, cfx(local=["GameMiner._mineFlip:transitions"],
                                           head_workers={"GameMiner._mineFlip:transitions": []},
                                           roles={"GameMiner._mineFlip:transitions": "loop-bound"})),
            ("chunk-split progress form on the miner's first-or-fresh selection (`transitions == 0 ? first : "
             "_nextMinerAction(..)`) passes when the facts credit it stop-control (same selection, same state)",
             chunk2("test_det"), None, cfx(local=["GameMiner._mineFlip:transitions"],
                                           head_workers={"GameMiner._mineFlip:transitions": []},
                                           roles={"GameMiner._mineFlip:transitions": "stop-control"})),
            ("chunk-split progress form on the first-or-fresh selection with a storage write between the calls "
             "(role other) fails", chunk2("test_det"), "I-05",
             cfx(local=["GameMiner._mineFlip:transitions"], head_workers={"GameMiner._mineFlip:transitions": []},
                 roles={"GameMiner._mineFlip:transitions": "other"})),
            ("chunk-split progress form on the first-or-fresh selection with a meter write between the calls "
             "(role other) fails", chunk2("test_det"), "I-05",
             cfx(local=["GameMiner._mineFlip:transitions", "GameMiner._mineFlip:moved"],
                 head_workers={"GameMiner._mineFlip:transitions": [], "GameMiner._mineFlip:moved": []},
                 roles={"GameMiner._mineFlip:transitions": "other", "GameMiner._mineFlip:moved": "stop-control"})),
            ("chunk-split progress form on a decision a miner value picks (role other) fails", chunk2("test_det"), "I-05",
             cfx(local=["GameMiner._mineFlip:transitions"], head_workers={"GameMiner._mineFlip:transitions": []},
                 roles={"GameMiner._mineFlip:transitions": "other"})),
            ("chunk-split progress form on a miner-held value without role facts fails closed", chunk2("test_det"), "I-05",
             cfx(local=["GameMiner._mineFlip:moved"], head_workers={"GameMiner._mineFlip:moved": []})),
            ("chunk-split progress form on a miner-held value whose roles are not credited fails closed",
             chunk2("test_det"), "I-05:nominer",
             cfx(local=["GameMiner._mineFlip:unpaidAttemptGas"], head_workers={"GameMiner._mineFlip:unpaidAttemptGas": []},
                 roles={"GameMiner._mineFlip:unpaidAttemptGas": "bounty"})),
            ("chunk-split progress form with a miner role and a worker head still needs the worker's resumption",
             chunk2("test_det"), "I-05",
             cfx(local=["GameMiner._mineFlip:moved", "W._work:i"],
                 head_workers={"GameMiner._mineFlip:moved": [], "W._work:i": ["0xaaaaaaaa"]},
                 roles={"GameMiner._mineFlip:moved": "stop-control"})),
            ("the open-crank proof with the crank's gas only among chunk-only leaves passes under break-only miner sites",
             lambda t: t, None,
             lambda f: (arms()(f), f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(
                 chunk=["SV:gasleft", "CALLDATA:GAME.mineRun(uint32)#gasMultiplierBps"]))),
            ("the open-crank proof with chunk-only gas leaves is withheld when a miner site is not break-only",
             lambda t: t, "I-10",
             lambda f: (arms("unknown")(f), f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(
                 chunk=["SV:gasleft"]))),
            ("the open-crank proof with the crank's caller both a chunk and a value leaf is withheld",
             lambda t: t, "I-10",
             lambda f: (arms()(f), f["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"].update(
                 value=["SV:msg.sender"], chunk=["SV:msg.sender"]))),
        ]
        dg = "test/fuzz/MineFlipDeterminismDegenesis.t.sol::test_degen"
        trusted_cases += [
            ("chunk-split progress form on the Degenesis determinism witness (its own file and contract) passes",
             chunkw(dg), None, cfx(ref=dg)),
            ("chunk-split progress form on another contract in the Degenesis witness's file fails",
             chunkw("test/fuzz/MineFlipDeterminismDegenesis.t.sol::test_other"), "I-05",
             cfx(ref="test/fuzz/MineFlipDeterminismDegenesis.t.sol::test_other")),
            ("chunk-split progress form on the Degenesis witness contract in a file not paired with it fails",
             chunkw("test/fuzz/MineFlipOther.t.sol::test_elsewhere"), "I-05",
             cfx(ref="test/fuzz/MineFlipOther.t.sol::test_elsewhere")),
            ("chunk-split progress form on the Degenesis witness with the other witness's evidence only fails",
             chunkw(dg), "I-05", cfx()),
        ]
        # 6b #1: the crank's gas form is the chunk-split ruling on gas: the decision in the crank's
        # closure, gas only through break-only chunk conditions (never the meter's data), and the
        # determinism witness's evidence (the gas branch used to pass on selector and mix facts alone)
        ms_ok = {"decisions": [], "storage": []}
        gas_wild = lambda t: (chunk2("test_det")(t).replace("\tW\tG.flags\t-\t\t=", "\tW\tG.flags SV:gasleft\t-\t\t=")  # noqa: E731
                              + "R\tRULED-CHUNK-SPLIT\t*\tSV:gasleft\tANY.caller-gas\t\tgas\n")
        _GAS[str(root)] = True          # the fixture tree has no gas meter to pin
        trusted_cases += [
            ("the crank's gas as chunk timing, the meter only through chunk conditions and the witness's evidence, passes",
             gasrow, None, gasfx(ms_ok)),
            ("the crank's gas on a decision the gas meter reaches by data fails (6b #1)", gasrow, "I-05",
             gasfx({"decisions": [3], "storage": []})),
            ("the crank's gas on a decision outside the crank's closure fails (6b #1)", gasrow, "I-05",
             lambda f: (gasfx(ms_ok)(f), f["decisions"][3].update(crank_reach=False))),
            ("the crank's gas reaching a word pick other than through a break-only failure edge (the seeded canRun "
             "arm writing mutantPick[word % 8]: gas not in chunk_break_inputs) fails (6b #1)", gasrow, "I-05",
             lambda f: (gasfx(ms_ok)(f), f["decisions"][3].update(chunk_break_inputs=["G.flags"]))),
            ("the crank's gas where a miner swallow site is not break-only (the seeded arm writes) fails (6b #1)",
             gasrow, "SITE:GameMiner.sol:214", lambda f: (gasfx(ms_ok)(f), arms("unknown")(f))),
            ("a wildcard gas line naming no determinism witness fails (`R RULED-CHUNK-SPLIT * SV:gasleft "
             "ANY.caller-gas`, 6b #1)", gas_wild, "I-05", gasfx(ms_ok)),
            ("the crank's gas without trace evidence fails", gasrow, "I-05",
             lambda f: (gasfx(ms_ok)(f), CHUNK_EVIDENCE.clear())),
            ("chunk evidence of other sources (another tree's digest) is not credited", gasrow, "I-05",
             lambda f: (gasfx(ms_ok)(f), CHUNK_EVIDENCE["test/fuzz/MineFlipDeterminism.t.sol::test_det"].update(
                 sources_sha256="0" * 64))),
            ("the miner's swallow sites must cover every low-level call in _mineFlip (facts listing one of two fail)",
             gasrow, "I-05", lambda f: (gasfx(ms_ok)(f), f["swallow_sites"].pop(site(213)))),
            ("a decision without reviewed chunk_local_reach facts fails closed", chunk2("test_det"), "I-05",
             lambda f: (cfx()(f), f["decisions"][3].pop("chunk_local_reach"))),
            ("a chunk-local value with no chunk_head_workers entry fails closed (it is not the miner's own)",
             chunk2("test_det"), "I-05", cfx(local=["GameMiner._mineFlip:moved"], head_workers={},
                                             roles={"GameMiner._mineFlip:moved": "stop-control"})),
        ]
        ksm = lambda wit: (lambda t: t + "Q\tR.mid()\tfresh\tmid\nR\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\t"
                           f"COINFLIP.deposit(uint256)\t{wit}\tx\n")
        midreq = lambda f: f["requests"].update({"R.mid()": {"sealed_by": [], "sealed_in_tx": [], "facts": []}})
        tg = lambda sv, w_, cls: (lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", f"\tS\tGAME.walletIds {sv}*\t-\t\t=") +
                                  f"R\t{cls}\t*\t{sv}\t{w_}\t\tx\n")
        tgf = lambda sv, w_, kind="store", **kw: (lambda f: (f["decisions"][4].update(kind=kind, inputs=["GAME.walletIds", sv],
                                                                                      mixed_inputs=[sv], **kw),
                                                           f["inputs"].update({sv: {"player": [w_]}})))
        cmpw = lambda sv, **side: (lambda t: t.replace("\tW\tG.flags\t-\t\t=", f"\tW\tG.flags {sv}\t-\t\t=") +
                                   f"R\tTIME-GATE\t*\t{sv}\tANY.block-producer\t\ttime\n")
        cmpf = lambda sv, left, right: (lambda f: (f["decisions"][3].update(inputs=["G.flags", sv], operands_cmp={
            "op": "<", "negated": False, "left": left, "right": right}), f["inputs"].update({sv: {"player": ["ANY.block-producer"]}})))
        wside = {"const": False, "inputs": ["G.flags"], "mixed": [], "level": "W", "word_data": True, "word_free": False}
        trusted_cases += [
            ("block time mixed into a stored value (`stored = word ^ block.timestamp`) fails",
             tg("SV:block.timestamp", "ANY.block-producer", "TIME-GATE"), "I-05",
             tgf("SV:block.timestamp", "ANY.block-producer")),
            ("block time in a store whose reviewed value facts leave it unmixed passes",
             tg("SV:block.timestamp", "ANY.block-producer", "TIME-GATE"), None,
             tgf("SV:block.timestamp", "ANY.block-producer", value_mixed=[], key_mixed=[])),
            ("block time in a store without selector facts fails closed",
             tg("SV:block.timestamp", "ANY.block-producer", "TIME-GATE"), "I-05",
             lambda f: (tgf("SV:block.timestamp", "ANY.block-producer", value_mixed=[], key_mixed=[])(f),
                        f["decisions"][4].pop("selector_inputs"))),
            ("outside state mixed into a stored value fails",
             tg("EXT.price", "ANY.outside-contract-state", "RULED-EXTERNAL-DEPENDENCY"), "I-05",
             tgf("EXT.price", "ANY.outside-contract-state")),
            ("outside state mixed into an outside call's argument fails",
             tg("EXT.price", "ANY.outside-contract-state", "RULED-EXTERNAL-DEPENDENCY"), "I-05",
             tgf("EXT.price", "ANY.outside-contract-state", kind="outside-call-arg")),
            ("gas mixed into a stored value fails the chunk-split ruling",
             tg("SV:gasleft", "ANY.caller-gas", "RULED-CHUNK-SPLIT"), "I-05", tgf("SV:gasleft", "ANY.caller-gas")),
            ("block time in a reviewed comparison carrying no word passes (`block.timestamp >= deadline` under a word branch)",
             cmpw("SV:block.timestamp"), None,
             cmpf("SV:block.timestamp", dict(wside, level=None, word_data=False, word_free=True),
                  {"const": False, "inputs": ["SV:block.timestamp"], "mixed": [], "level": None,
                   "word_data": False, "word_free": True})),
            ("block time as the threshold a word-derived time is compared with fails (`wordTime < block.timestamp`)",
             cmpw("SV:block.timestamp"), "I-05",
             cmpf("SV:block.timestamp", wside, {"const": False, "inputs": ["SV:block.timestamp"], "mixed": [], "level": None,
                                                "word_data": False, "word_free": True})),
            ("block time compared with a side that carries the word only through a condition fails",
             cmpw("SV:block.timestamp"), "I-05",
             cmpf("SV:block.timestamp", dict(wside, level="S", word_data=False, word_free=False),
                  {"const": False, "inputs": ["SV:block.timestamp"], "mixed": [], "level": None,
                   "word_data": False, "word_free": True})),
            ("block time on a comparison side that carries word data fails",
             cmpw("SV:block.timestamp"), "I-05",
             cmpf("SV:block.timestamp", dict(wside, inputs=["G.flags", "SV:block.timestamp"]),
                  {"const": True, "inputs": [], "mixed": [], "level": None, "word_data": False, "word_free": True})),
            ("block time on a side marked word-free but mixing it fails",
             cmpw("SV:block.timestamp"), "I-05",
             cmpf("SV:block.timestamp", wside, {"const": False, "inputs": ["SV:block.timestamp"], "mixed": ["SV:block.timestamp"],
                                                "level": None, "word_data": False, "word_free": True})),
            ("block time outside a reviewed comparison's operands fails",
             cmpw("SV:block.timestamp"), "I-05",
             cmpf("SV:block.timestamp", wside, {"const": True, "inputs": [], "mixed": [], "level": None, "word_data": False,
                                                "word_free": True})),
            ("caller mixed into a store keyed by the caller passes only with reviewed key and value facts leaving it out",
             lambda t: t.replace("\tS\tGAME.walletIds\t-\t\t=", "\tS\tGAME.walletIds SV:msg.sender*\t-\t\t=") +
             "R\tCALLER-IDENTITY\t*\tSV:msg.sender\tANY.caller\t\tcaller\n", None,
             lambda f: (f["decisions"][4].update(kind="store", inputs=["GAME.walletIds", "SV:msg.sender"],
                                                 mixed_inputs=["SV:msg.sender"], selector_inputs=["SV:msg.sender"],
                                                 key_mixed=[], value_mixed=[]),
                        f["inputs"].update({"SV:msg.sender": {"player": ["ANY.caller"]}}))),
            ("key separation naming only the requests the reviewed window facts show passes",
             ksm("seal:_swap;requests:R.request();test:test/t.t.sol::test_sep"), None,
             lambda f: (midreq(f), f["decisions"][1].update(window_requests=["R.request()"]))),
            ("key separation with unknown window facts must name every fresh request",
             ksm("seal:_swap;requests:R.request();test:test/t.t.sol::test_sep"), "I-05",
             lambda f: (midreq(f), f["decisions"][1].update(window_requests="unknown"))),
            ("key separation omitting a request the reviewed window facts list fails",
             ksm("seal:_swap;requests:R.request();test:test/t.t.sol::test_sep"), "I-05",
             lambda f: (midreq(f), f["decisions"][1].update(window_requests=["R.request()", "R.mid()"]))),
        ]
        amr = lambda kind="store": (lambda t: t + hline.replace("::branch::", f"::{kind}::") +
                                    f"R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::{kind}::isTerminal\tG.stake\t"
                                    "COINFLIP.deposit(uint256)\t\tsizes\n")
        amf = lambda kind="store", **kw: (lambda f: f["decisions"].append(
            dict(helper, id=f"a.sol::C._helper(uint256,bool)::{kind}::isTerminal", kind=kind, **kw)))
        trusted_cases += [
            ("amount reaching a stored amount sink of a variable keying nothing passes", amr(), None,
             amf(data_inputs=["G.stake"], amount_sink=True, containers=["G.pay"])),
            ("amount on a store without selector facts fails closed", amr(), "I-05",
             lambda f: (amf(data_inputs=["G.stake"], amount_sink=True, containers=["G.pay"])(f),
                        f["decisions"][-1].pop("selector_inputs"))),
            ("amount reaching a stored value with no amount-sink fact fails (a flag, owner or id)", amr(), "I-05",
             amf(data_inputs=["G.stake"], containers=["G.pay"])),
            ("amount reaching a stored value whose amount-sink fact is false fails", amr(), "I-05",
             amf(data_inputs=["G.stake"], amount_sink=False, containers=["G.pay"])),
            ("amount reaching a stored value whose amount-sink fact is unknown fails", amr(), "I-05",
             amf(data_inputs=["G.stake"], amount_sink="unknown", containers=["G.pay"])),
            ("amount stored into a variable that chooses a key elsewhere fails", amr(), "I-05",
             amf(data_inputs=["G.stake"], amount_sink=True, containers=["G.slot"])),
            ("amount only guarding whether a store runs passes with reviewed value facts leaving it out", amr(), None,
             amf(data_inputs=["G.other"], value_inputs=["G.other"], amount_sink=False, containers=["G.won"])),
            ("amount outside a store's data slice fails without reviewed value facts (it may pick the value through a merge)",
             amr(), "I-05", amf(data_inputs=["G.other"], amount_sink=False, containers=["G.won"])),
            ("amount kept out of the stored value by reviewed value facts passes", amr(), None,
             amf(data_inputs=["G.stake"], value_inputs=[], containers=["G.won"])),
            ("amount as an outside call's argument without an amount-argument fact fails", amr("outside-call-arg"), "I-05",
             amf("outside-call-arg", data_inputs=["G.stake"])),
            ("amount as an outside call's amount argument passes", amr("outside-call-arg"), None,
             amf("outside-call-arg", data_inputs=["G.stake"], amount_arg=True)),
            ("amount whose key role is a constant-arm branch passes with value facts leaving it out of the value",
             lambda t: t + hline + "R\tAMOUNT-RULED\ta.sol::C._helper(uint256,bool)::branch::isTerminal\tG.stake\t"
             "COINFLIP.deposit(uint256)\tconst-arm:C._gate;var:winnerId\tx\n", None,
             lambda f: f["decisions"].append(dict(helper, selector_inputs=["G.stake"], kind="store", value_inputs=[],
                                                  key_inputs=["G.stake"], key_mixed=[],
                                                  function="C._gate(uint256)", text="w[winnerId] = 1"))),
        ]
        # value_inputs listing the input while untrusted: the merge case the data slice misses
        trusted_cases.append(("amount in value_inputs but not data_inputs fails while value_inputs is untrusted",
                              amr(), "I-05:novi", amf(data_inputs=["G.other"], value_inputs=["G.stake", "G.other"],
                                                       amount_sink=False, containers=["G.won"])))
        for f6 in ("crank_reach", "swallow_sites", "chunk_local_reach", "chunk_stop_workers", "chunk_run_workers"):
            trusted_cases.append((f"the chunk-split progress form fails while {f6} is not credited (6b: read without "
                                  "trusted())", chunk2("test_det"), f"I-05:-{f6}", cfx()))
        trusted_cases.append(("the chunk-split progress form with a worker head fails while chunk_head_workers is not "
                              "credited", chunk2("test_det"), "I-05:-chunk_head_workers",
                              cfx(local=["W._work:i"], head_workers={"W._work:i": ["0xaaaaaaaa"]},
                                  calls=[{"stop": "0xaaaaaaaa", "unfinished": True, "ran": ["0xaaaaaaaa"]},
                                         {"stop": "-", "ran": ["0xaaaaaaaa", "0xbbbbbbbb"], "resumed": ["0xaaaaaaaa"]}])))
        for label, mutate, code, fxm in trusted_cases:
            CREDIT_FIELDS = allf8 - {"value_inputs"} if code == "I-05:novi" else \
                allf8 - {"chunk_miner_roles"} if code == "I-05:nominer" else \
                allf8 - {code[6:]} if code and code.startswith("I-05:-") else allf8
            code = "I-05" if code in ("I-05:novi", "I-05:nominer") or (code or "").startswith("I-05:-") else code
            fx = copy.deepcopy(facts)
            fxm(fx)
            mf = root / "m.tsv"
            mf.write_text(mutate(base))
            adopt_pins(fx, mf)
            fails, _ = check(fx, mf, root, quiet=True)
            CREDIT_FIELDS = saved
            CHUNK_EVIDENCE.clear()
            if code and code.startswith("SITE:"):
                hit = any(f["code"] == "I-05" and code[5:] in f["d"] and code[5:] in f["v"] for f in fails)
            else:
                hit = (not fails) if code is None else any(f["code"] == code for f in fails)
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", [f["code"] + " " + f["text"][:140] for f in fails[:4]])
            ok = ok and hit
        _GAS.pop(str(root), None)
        # the crank's gas as chunk timing needs the meter to reach the decision only through chunk
        # conditions (meter_sinks); checked on chunk_progress_problem directly (the gas pin is apart)
        for label, ms, want in [
            ("the crank's gas as chunk timing is not refused for the meter when meter_sinks leaves the decision out",
             {"decisions": [], "storage": []}, False),
            ("the crank's gas as chunk timing is refused when the meter reaches the decision (meter_sinks)",
             {"decisions": [3], "storage": []}, True),
            ("the crank's gas as chunk timing is refused without meter_sinks facts", None, True)]:
            CREDIT_FIELDS = allf8
            fx = copy.deepcopy(facts)
            gasfx(ms)(fx)
            mf = root / "m.tsv"
            mf.write_text(gasrow(base))
            g_ = Gate(fx, parse(mf), root)
            why = chunk_progress_problem(fx, g_, {"witness": "test:test/fuzz/MineFlipDeterminism.t.sol::test_det"},
                                         fx["decisions"][3], "SV:gasleft")
            CREDIT_FIELDS = saved
            CHUNK_EVIDENCE.clear()
            hit = ("meter_sinks" in str(why)) == want
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", why)
            ok = ok and hit
        ok = _chunk_evidence_self_test() and ok
        ok = _namespace_self_test() and ok
        ok = _open_crank_exec_self_test(root, facts, base) and ok
        ok = _tree_binding_self_test() and ok
        ok = _caller_split_self_test() and ok
        # the coordinator swap's stall guard, enforced in the source (variants of the Admin)
        for label, old_, new_, want in [
            ("swap stall guard enforced on both proposal paths and before the swap passes", "", "", True),
            ("swap without the community path's stall revert fails",
             "if (stall < COMMUNITY_STALL_THRESHOLD) revert NotStalled();", "stall = stall;", False),
            ("swap whose proposal is created before the stall revert fails",
             "        proposalId = ++proposalCount;\n", "", False),
            ("swap whose vote executes before its stall exit fails",
             "        _tally(proposalId);\n        _executeSwap(proposalId);\n", "", False),
            ("swap whose stall exit does not return fails", "            return;\n", "", False),
            ("swap whose getter returns another value fails", "return lastVrfProcessedTimestamp;", "return 0;", False)]:
            r2 = root / f"sw{abs(hash(label)) % 10 ** 8}"
            (r2 / "contracts").mkdir(parents=True)
            src_ = admin_src.replace(old_, new_) if old_ else admin_src
            if label.startswith("swap whose proposal"):
                src_ = src_.replace("        bool ownerPath", "        proposalId = ++proposalCount;\n        bool ownerPath")
            if label.startswith("swap whose vote executes"):
                src_ = src_.replace("        uint48 lastVrf = gameAdmin.lastVrfProcessed();\n        if (block",
                                    "        _executeSwap(proposalId);\n        uint48 lastVrf = gameAdmin.lastVrfProcessed();\n        if (block")
            (r2 / "contracts/Admin.sol").write_text(src_)
            hit = (swap_stall_problem(r2) is None) == want
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", swap_stall_problem(r2))
            ok = ok and hit
        # regeneration keeps the O lines: a new ambient value in a hash or modulo stays drift
        import copy as _copy
        fx = _copy.deepcopy(facts)
        fx["other_entropy"] = [{"source": "gasleft", "sink": "modulo", "file": "a.sol", "function": "F.pick()",
                                "mixed_with_word": True}]
        mf = root / "m.tsv"
        mf.write_text(base)
        write(fx, mf)
        fails, _ = check(fx, mf, root, quiet=True)
        hit = any(f["code"] == "I-11" and "gasleft" in f["text"] for f in fails)
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: regeneration keeps the O lines")
        ok = ok and hit
        # execution evidence: a statically bound KEY-SEPARATED row fails without it, on evidence of
        # other sources, and on evidence whose writer call reverts; passes on a kept in-window call
        ksl = ("R\tKEY-SEPARATED\ta.sol::F.pay()::branch::win\tG.stake\tCOINFLIP.deposit(uint256)\t"
               "seal:_swap;requests:R.request();test:test/t.t.sol::test_sep\tx\n")
        good = rng_gates.synthetic_evidence(root, ["test/t.t.sol::test_sep"], ["COINFLIP.deposit(uint256)"])
        stale = {k: dict(v_, sources_sha256="0" * 64) for k, v_ in good.items()}
        ad = good["test/t.t.sol::test_sep"]["addresses"]
        tr = rng_gates.synth_traces(ad, rng_gates.synth_window([{"to": "COINFLIP", "ok": False, "out": "0x08c379a0",
                                                                 "data": rng_gates.calldata("deposit(uint256)", 1)}]))
        swallowed = {"test/t.t.sol::test_sep": dict(good["test/t.t.sol::test_sep"], **rng_gates.extract_evidence(tr, ad))}
        for label, evd, code in [("a key separation without execution evidence fails", None, "I-05"),
                                 ("a key separation with execution evidence of other sources fails", stale, "I-05"),
                                 ("a key separation whose witness call to the writer reverts (swallowed) fails",
                                  swallowed, "I-05"),
                                 ("a key separation with a kept writer call inside a request window passes", good, None)]:
            WITNESS_EVIDENCE = evd
            fx = copy.deepcopy(facts)
            fx["inputs"]["G.stake"].update(player=["COINFLIP.deposit(uint256)"])
            mf.write_text(base + ksl)
            adopt_pins(fx, mf)               # a reviewed fixture: its D lines carry adopted pins
            fails, _ = check(fx, mf, root, quiet=True)
            hit = (not fails) if code is None else any(f["code"] == code and "execution evidence" in f["text"] for f in fails)
            print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
            if not hit:
                print("   ", [f["code"] + " " + f["text"][:160] for f in fails[:4]])
            ok = ok and hit
    ok = _witness_leg_self_test() and ok
    ok = _account_key_self_test() and ok
    ok = _source_checks_self_test(admin_src) and ok
    CREDIT_FIELDS, WITNESS_EVIDENCE = saved0, saved_ev
    return ok


def _open_crank_exec_self_test(root, facts, base):
    """RULED-OPEN-CRANK execution form: the write facts pass with gas excused, and a matched
    gas-varying variant of the determinism witness wrote the variable (rng-chunk-wrote)."""
    global CREDIT_FIELDS
    import copy
    saved = CREDIT_FIELDS
    CREDIT_FIELDS = frozenset({"write_leaves", "midday_writes", GAS_ROUTES_FIELD})
    (root / "scripts/layout/golden").mkdir(parents=True, exist_ok=True)
    (root / "scripts/layout/golden/G.json").write_text(json.dumps([
        {"label": "cursor", "slot": 5, "offset": 0, "bytes": "32", "encoding": "inplace", "typeLabel": "uint256"},
        {"label": "hop", "slot": 6, "offset": 0, "bytes": "32", "encoding": "inplace", "typeLabel": "uint256"},
        {"label": "queue", "slot": 8, "offset": 0, "bytes": "32", "encoding": "dynamic_array", "typeLabel": "uint256[]"},
        {"label": "stake", "slot": 9, "offset": 0, "bytes": "32", "encoding": "mapping",
         "typeLabel": "mapping(uint256 => struct G.Stake)"},
        {"label": "lo", "slot": 10, "offset": 0, "bytes": "8", "encoding": "inplace", "typeLabel": "uint64"},
        {"label": "hi", "slot": 10, "offset": 8, "bytes": "8", "encoding": "inplace", "typeLabel": "uint64"},
        {"label": "t2", "slot": 11, "offset": 0, "bytes": "32", "encoding": "inplace", "typeLabel": "uint256"},
        {"label": "t3", "slot": 13, "offset": 0, "bytes": "32", "encoding": "inplace", "typeLabel": "uint256"},
        {"label": "owed", "slot": 12, "offset": 0, "bytes": "32", "encoding": "mapping",
         "typeLabel": "mapping(uint32 => uint256[13])"}]))
    ref = "test/fuzz/MineFlipDeterminism.t.sol::test_det"
    fx = copy.deepcopy(facts)
    fx["write_leaves"]["GAME.mineRun(uint32)"]["G.hop"] = {"key": [], "value": ["G.cursor", "G.queue"], "control": []}
    fx["write_leaves"]["GAME.mineRun(uint32)"]["G.queue"] = {"key": [], "value": ["SV:gasleft"], "control": []}
    fx["write_leaves"]["GAME.mineRun(uint32)"]["G.cursor"] = {"key": [], "value": ["G.cursor", "SV:gasleft"],
                                                              "control": ["CALLDATA:GAME.mineRun(uint32)#gasMultiplierBps"]}
    for x_ in ("G.lo", "G.hi"):
        fx["write_leaves"]["GAME.mineRun(uint32)"][x_] = {"key": [], "value": ["SV:gasleft"], "control": []}
    fx["write_leaves"]["GAME.mineRun(uint32)"]["G.t2"] = {"key": [], "value": ["GAME.#transient:CUR"], "control": []}
    fx["write_leaves"]["GAME.mineRun(uint32)"]["G.t3"] = {"key": [], "value": ["GAME.#transient:CUR"], "control": []}
    fx["write_leaves"]["GAME.mineRun(uint32)"]["GAME.#transient:CUR"] = {"key": [], "value": ["SV:gasleft"],
                                                                        "control": []}
    fx[GAS_ROUTES_FIELD] = {"main:GAME.mineRun(uint32)": {x_: ["meter", "subwork"]
                                                          for x_ in fx["write_leaves"]["GAME.mineRun(uint32)"]}}
    mf = root / "m.tsv"
    mf.write_text(base)
    g_ = Gate(fx, parse(mf), root)
    d = fx["decisions"][0]["id"]
    qdata = int.from_bytes(rng_gates.keccak((8).to_bytes(32, "big")), "big") + 3

    MSEL = rng_gates.selector("mineRun(uint32)")
    REFC = [["0xaa", 100_000_000, "c0", "0xgame", MSEL]]
    # the reference's one mined call finishes its worker; a gas-varying run's stops inside it
    REF_CALLS = [{"stop": "aaaaaaaa", "broke": False, "unfinished": False, "mined": True}]
    GAS_CALLS = [{"stop": "aaaaaaaa", "broke": False, "unfinished": True, "mined": True}]

    def ev(*variants, ref_=True):
        # each variant (kind, matched, written slots[, its crank calls' choices]); a matched
        # reference run (kind 0) with other choices is added unless ref_ is False
        vs = [{"variant": v_[0], "matched": v_[1], "wrote": [[["G"], hex(sl[0]), sl[1]] if isinstance(sl, tuple)
                                                             else [["G"], hex(sl)] for sl in v_[2]],
               "calls": v_[4] if len(v_) > 4 else REF_CALLS if v_[0] == 0 else GAS_CALLS,
               "choices": v_[3] if len(v_) > 3 else REFC if v_[0] == 0 else [["0xaa", 1_000_000 + v_[0], "c0", "0xgame",
                                                                               MSEL]]}
              for v_ in variants]
        if ref_ and not any(v_["variant"] == 0 for v_ in vs):
            vs.append({"variant": 0, "matched": True, "wrote": [], "calls": REF_CALLS, "choices": REFC})
        return {"sources_sha256": rng_gates.sources_digest(root), "variants": vs}
    cases = [
        ("open crank, execution form: a matched min-gas variant wrote the variable (gas in its leaves excused): passes",
         ev((1, True, [5])), "G.cursor", True),
        ("open crank, execution form: written only in the reference run fails", ev((0, True, [5])), "G.cursor", False),
        ("open crank, execution form: written only in a control run under other words fails",
         ev((201, True, [5])), "G.cursor", False),
        ("open crank, execution form: a matched gas variant that never wrote the variable fails",
         ev((1, True, [])), "G.cursor", False),
        ("open crank, execution form: written in an unmatched gas variant fails", ev((1, False, [5])), "G.cursor", False),
        ("open crank, execution form: the written slot belongs to another variable (queue's data) fails",
         ev((1, True, [qdata])), "G.cursor", False),
        ("open crank, execution form: an array data slot attributes to its array (queue) and passes",
         ev((3, True, [qdata])), "G.queue", True),
        ("open crank, execution form: without evidence fails", None, "G.cursor", False),
        ("open crank, execution form: a hop whose leaves carry gas needs its own write marker (only the target written: "
         "fails)", ev((1, True, [6, 5])), "G.hop", False),
        ("open crank, execution form: the target and its gas-carrying hop both written passes", ev((1, True, [6, 5, qdata])),
         "G.hop", True),
        # 7b-7: a packed slot is attributed by the bytes its corroborating SSTOREs changed
        ("7b-7 a packed slot whose changed bytes are the low variable's attributes it (G.lo passes)",
         ev((1, True, [(10, "0xff")])), "G.lo", True),
        ("7b-7 the same change does not attribute the slot's other variable (G.hi fails)",
         ev((1, True, [(10, "0xff")])), "G.hi", False),
        ("7b-7 a packed slot without a recorded change attributes nothing (G.lo fails)",
         ev((1, True, [(10, "-")])), "G.lo", False),
        ("7b-7 a transient hop needs no marker of its own (only the persistent writes it feeds)",
         ev((1, True, [11, 13])), "G.t2", True),
        ("8b G6 a transient hop that also feeds another persistent write needs that write marked too (only G.t2: "
         "fails)", ev((1, True, [11])), "G.t3", False),
        ("8b G6 control: both persistent writes the transient feeds marked passes", ev((1, True, [11, 13])), "G.t3", True),
        # p03 d: the kind is the test's label; a gas-varying variant must differ from the reference run
        ("p03d a variant labelled min-gas whose crank calls' choices equal the reference's fails",
         ev((1, True, [5], REFC, REF_CALLS)), "G.cursor", False),
        ("p03d a gas-varying variant without a matched reference run to compare fails", ev((1, True, [5]), ref_=False),
         "G.cursor", False),
        ("p03d a variant whose crank calls carry no recorded gas limit fails closed",
         ev((1, True, [5], [["0xaa", None, "c1", "0xgame", MSEL]])), "G.cursor", False),
        ("p03d control: another miner (caller) with the same gas passes (the miners kind)",
         ev((4, True, [5], [["0xbb", 100_000_000, "c0", "0xgame", MSEL]], REF_CALLS)), "G.cursor", True),
        ("8b G5 a min-gas variant whose gas limit is off by one from the reference (same stops) fails",
         ev((1, True, [5], [["0xaa", 100_000_001, "c0", "0xgame", MSEL]], REF_CALLS)), "G.cursor", False),
        ("8b G5 a variant that only adds a minerAction() view call with little gas (same mining gas, same stops) fails",
         ev((1, True, [5], REFC + [["0xaa", 30_000, "c9", "0xgame", rng_gates.selector("minerAction()")]], REF_CALLS)), "G.cursor", False),
        ("8b G5 recheck: a much lower gas limit (90% rule alone) with the reference's stops fails",
         ev((1, True, [5], [["0xaa", 2_700_000, "c0", "0xgame", MSEL]], REF_CALLS)), "G.cursor", False),
        ("8b G5 recheck: one more mined call with the reference's stops on the common prefix fails",
         ev((1, True, [5], [["0xaa", 100_000_000, "c0", "0xgame", MSEL]] * 2, REF_CALLS * 2)), "G.cursor", False),
        ("8b G5 control: a different stop inside the common prefix passes",
         ev((1, True, [5], [["0xaa", 50_000_000, "c0", "0xgame", MSEL]],
             [{"stop": "bbbbbbbb", "broke": False, "unfinished": False, "mined": True}])), "G.cursor", True),
        ("8b G5 a random-kind variant with another caller but the same gas and stops fails (only the miners kind may)",
         ev((3, True, [5], [["0xbb", 100_000_000, "c0", "0xgame", MSEL]], REF_CALLS)), "G.cursor", False),
    ]
    # the gas-route policy (coordinator 12-15): meter/subwork only on execution-form evidence; a bounded
    # call or the midday read only once its route's sweep proof has landed; none refused
    W_ = "GAME.mineRun(uint32)"
    route_cases = []
    for label, kinds, proofs, exec_form, want in [
            ("gas route meter+subwork: passes the execution form", ["meter", "subwork"], {}, True, True),
            ("gas route meter: refused by the static form (execution evidence only)", ["meter"], {}, False, False),
            ("gas route none: refused", ["meter", "none"], {}, True, False),
            ("gas route bounded:vrf-topup with its proof switch off: refused", ["meter", "bounded:vrf-topup"],
             {"bounded:vrf-topup": False}, True, False),
            ("gas route bounded:vrf-topup with its proof switch on: passes", ["meter", "bounded:vrf-topup"],
             {"bounded:vrf-topup": True}, True, True),
            ("gas route bounded at a named line with no proof listed: refused",
             ["meter", "bounded:GameMiner._mineFlip:213"], {}, True, False),
            ("gas route bounded at a named line with its per-line proof on: passes",
             ["meter", "bounded:GameMiner._mineFlip:213"], {"bounded:GameMiner._mineFlip:213": True}, True, True),
            ("gas route: the ruled terminal stETH read (_handleGameOverDrain:560) passes with its citation",
             ["meter", "bounded:DegenerusGameGameOverModule._handleGameOverDrain:560(_boundedStethBalance)"], {}, True,
             True),
            ("gas route bounded (no route name): refused even with every switch on", ["meter", "bounded"],
             {k_: True for k_ in GAS_ROUTE_PROOFS}, True, False),
            ("gas route midday with its switch off: refused", ["midday"], {}, True, False),
            ("gas route bounded:reraise passes through (no switch)", ["meter", "bounded:reraise"], {}, True, True),
            ("gas route chunk: execution form only (passes there)", ["chunk"], {}, True, True),
            ("gas route chunk: refused by the static form", ["chunk"], {}, False, False),
            ("gas route bounty with the bounty-route switch off: refused (only the bounty ruling's own entry)",
             ["meter", "bounty"], {"_off": ["bounty-route"]}, True, False),
            ("gas route bounty with the bounty-route switch on (USER 12-16, default): passes",
             ["meter", "bounty"], {}, True, True),
            ("gas route deferral:yield-steth-read with its switch off: refused", ["deferral:yield-steth-read"],
             {"deferral:yield-steth-read": False}, True, False),
            ("gas route deferral:yield-steth-read with its switch on: passes", ["deferral:yield-steth-read"],
             {"deferral:yield-steth-read": True}, True, True),
            ("gas route of an unknown kind: refused", ["meter", "admission"], {}, True, False),
            ("gas route midday with its switch on: passes (static form too)", ["midday"], {"midday": True}, False,
             True),
            ("gas route missing for the write: refused (fails closed)", None, {}, True, False)]:
        fr = copy.deepcopy(fx)
        if kinds is None:
            fr[GAS_ROUTES_FIELD][f"main:{W_}"].pop("G.queue")
        else:
            fr[GAS_ROUTES_FIELD][f"main:{W_}"]["G.queue"] = kinds
        saved_p, saved_s = dict(GAS_ROUTE_PROOFS), dict(POLICY_SWITCHES)
        proofs = dict(proofs)
        for sw_ in proofs.pop("_off", []):
            POLICY_SWITCHES[sw_] = False
        GAS_ROUTE_PROOFS.update(proofs)
        try:
            why = crank_write_problem(fr, W_, "G.queue", None, root, gas_ok=exec_form)
        finally:
            GAS_ROUTE_PROOFS.clear()
            GAS_ROUTE_PROOFS.update(saved_p)
            POLICY_SWITCHES.clear()
            POLICY_SWITCHES.update(saved_s)
        route_cases.append((label, why, want))
    # a ruled route without its citation refuses
    k_r = "bounded:DegenerusGameGameOverModule._handleGameOverDrain:560(_boundedStethBalance)"
    fr = copy.deepcopy(fx)
    fr[GAS_ROUTES_FIELD][f"main:{W_}"]["G.queue"] = ["meter", k_r]
    saved_r = GAS_ROUTE_RULED[k_r]
    GAS_ROUTE_RULED[k_r] = ("", "ForkDependencyEntryGas")
    try:
        route_cases.append(("gas route: the ruled drain stETH read without its ruling citation refuses",
                            crank_write_problem(fr, W_, "G.queue", None, root, gas_ok=True), False))
    finally:
        GAS_ROUTE_RULED[k_r] = saved_r
    route_cases.append(("gas route: the ruled drain stETH read with its citation passes",
                        crank_write_problem(fr, W_, "G.queue", None, root, gas_ok=True), True))
    fr2 = copy.deepcopy(fx)
    fr2[GAS_ROUTES_FIELD][f"main:{W_}"]["G.queue"] = [
        "meter", "bounded:DegenerusGameGameOverModule._handleFinalSweep:761(_boundedStethBalance)"]
    route_cases.append(("8b G2 gas route: the final sweep's stETH read is no ruled route (proof switch, off): refuses",
                        crank_write_problem(fr2, W_, "G.queue", None, root, gas_ok=True), False))
    saved_cf = CREDIT_FIELDS
    CREDIT_FIELDS = saved_cf - {GAS_ROUTES_FIELD}
    route_cases.append(("gas routes not credited: refused (fails closed)",
                        crank_write_problem(fx, W_, "G.queue", None, root, gas_ok=True), False))
    CREDIT_FIELDS = saved_cf
    ok = True
    for label, why, want in route_cases:
        hit = (why is None) == want
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        if not hit:
            print("   ", why)
        ok = ok and hit
    for label, e_, v, want in cases:
        CHUNK_EVIDENCE.clear()
        if e_ is not None:
            CHUNK_EVIDENCE[ref] = e_
        why = open_crank_exec_problem(fx, g_, ref, d, v, "GAME.mineRun(uint32)")
        hit = (why is None) == want
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        if not hit:
            print("   ", why)
        ok = ok and hit
    CHUNK_EVIDENCE[ref] = ev((1, True, [5]))
    for label, ref_, want in [("open crank, execution form: a test outside the determinism witnesses fails",
                               "test/t.t.sol::test_sep", False)]:
        hit = (open_crank_exec_problem(fx, g_, ref_, d, "G.cursor", "GAME.mineRun(uint32)") is None) == want
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        ok = ok and hit
    hit = open_crank_exec_problem(fx, g_, ref, d, "G.cursor", "GAME.mineRun(uint32)") is None and \
        crank_write_problem(fx, "GAME.mineRun(uint32)", "G.cursor", None, root) is not None
    print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: open crank: the same gas leaves fail the static "
          "form and pass only with the execution evidence")
    ok = ok and hit
    # the runner's reader: write markers count only when a traced SSTORE of a kept mined crank call
    # of the variant corroborates them, after its last crank call, with a chain reaching the slot
    rg = rng_gates
    ad = {k: rg.synth_address(k) for k in ("GAME", "G", "GAME_MINER_MODULE")}
    k7 = f"{7:064x}"
    mslot = rg.chain_slot(9, [(k7, 1)])                     # G.stake[7], second word of its struct
    sst = lambda *sl: [{"storage_change": {"key": hex(x), "value": "0x1", "reason": "SSTORE"}} for x in sl]  # noqa: E731
    crank_ = [("GAME", rg.selector("mineRun(uint32)")), ("GAME", rg.selector("minerAction()"))]

    def wrote_of(frames):
        x_ = rg.extract_evidence(rg.synth_traces(ad, frames), ad)
        return [v_["wrote"] for v_ in rg.chunk_variants({"passed": True, "addresses": ad, **x_}, crank_, root)]
    mine_w = lambda *sl: {"to": "GAME", "data": rg.calldata("mineRun(uint32)", 0), "sub": [  # noqa: E731
        {"to": "G", "data": rg.calldata("0x2"), "steps": sst(*sl)}]}
    W5, W9 = rg.wrote_frame(ad["G"], 5), rg.wrote_frame(ad["G"], mslot, [(k7, 1)], 9)
    rcases = [
        ("write markers: a marker corroborated by a traced SSTORE in a kept mined crank call is read with its keys",
         wrote_of([rg.marker_frame(1), mine_w(5), W5, rg.matched_frame(1)]), [[[["G"], hex(5), "-"]]]),
        ("write markers: a mapping entry's marker carries its chain; the gate recomputes the slot and keeps the root",
         wrote_of([rg.marker_frame(1), mine_w(mslot), W9, rg.matched_frame(1)]), [[[["G"], hex(9), "-"]]]),
        ("7b-7 a plain slot's marker carries the bytes the corroborating SSTOREs changed (old ^ new)",
         wrote_of([rg.marker_frame(1), {"to": "GAME", "data": rg.calldata("mineRun(uint32)", 0), "sub": [
             {"to": "G", "data": rg.calldata("0x2"), "steps": [{"storage_change": {
                 "key": hex(10), "had_value": "0x1100", "value": "0x1101", "reason": "SSTORE"}}]}]},
                   rg.wrote_frame(ad["G"], 10), rg.matched_frame(1)]), [[[["G"], hex(10), "0x1"]]]),
        ("a mapping to uint256[13]: a chain to its last word (offset 12) is read (the limit is the array's length)",
         wrote_of([rg.marker_frame(1), mine_w(rg.chain_slot(12, [(k7, 12)])),
                   rg.wrote_frame(ad["G"], rg.chain_slot(12, [(k7, 12)]), [(k7, 12)], 12), rg.matched_frame(1)]),
         [[[["G"], hex(12), "-"]]]),
        ("a mapping to uint256[13]: an offset past its last word (13) is refused",
         wrote_of([rg.marker_frame(1), mine_w(rg.chain_slot(12, [(k7, 13)])),
                   rg.wrote_frame(ad["G"], rg.chain_slot(12, [(k7, 13)]), [(k7, 13)], 12), rg.matched_frame(1)]), [[]]),
        ("7b-2 a matched marker before the crank call that wrote the slot does not cover it (the write marker after "
         "it is not counted)",
         wrote_of([rg.marker_frame(1), mine_w(6), rg.matched_frame(1), mine_w(5), W5]), [[]]),
        ("7b-2 a matched marker before every crank call: no write marker counts",
         wrote_of([rg.marker_frame(1), rg.matched_frame(1), mine_w(5), W5]), [[]]),
        ("7b-5 an SSTORE made under a non-protocol frame inside the crank call (a hook re-entering) does not corroborate",
         wrote_of([rg.marker_frame(1), {"to": "GAME", "data": rg.calldata("mineRun(uint32)", 0), "sub": [
             {"to": rg.TEST_CONTRACT, "data": rg.calldata("0x3"), "sub": [
                 {"to": "G", "data": rg.calldata("0x2"), "steps": sst(5)}]}]}, W5, rg.matched_frame(1)]), [[]]),
        ("write markers: a chain from a root that is no mapping's declared slot is refused (the cursor at 5)",
         wrote_of([rg.marker_frame(1), mine_w(rg.chain_slot(5, [(k7, 0)])),
                   rg.wrote_frame(ad["G"], rg.chain_slot(5, [(k7, 0)]), [(k7, 0)], 5), rg.matched_frame(1)]), [[]]),
        ("write markers: a wrong root made to reach a real written slot with a big offset is refused",
         wrote_of([rg.marker_frame(1), mine_w(mslot),
                   rg.wrote_frame(ad["G"], mslot, [(f"{8:064x}", (mslot - rg.chain_slot(9, [(f"{8:064x}", 0)])) % (1 << 256))], 9),
                   rg.matched_frame(1)]), [[]]),
        ("write markers: a chain longer than the mapping's nesting is refused",
         wrote_of([rg.marker_frame(1), mine_w(rg.chain_slot(9, [(k7, 0), (k7, 0)])),
                   rg.wrote_frame(ad["G"], rg.chain_slot(9, [(k7, 0), (k7, 0)]), [(k7, 0), (k7, 0)], 9),
                   rg.matched_frame(1)]), [[]]),
        ("write markers: a chain that does not reach the written slot is refused",
         wrote_of([rg.marker_frame(1), mine_w(mslot), rg.wrote_frame(ad["G"], mslot, [(k7, 2)], 9), rg.matched_frame(1)]),
         [[]]),
        ("W1 write markers in a variant with no crank call are refused (self-reported)",
         wrote_of([rg.marker_frame(1), rg.wrote_frame(ad["GAME"], 3), rg.matched_frame(1)]), [[]]),
        ("write markers without a traced SSTORE of that slot are refused", wrote_of([rg.marker_frame(1), mine_w(6), W5]), [[]]),
        ("write markers before the variant's last crank call are refused",
         wrote_of([rg.marker_frame(1), mine_w(5), W5, mine_w(6)]), [[]]),
        ("write markers corroborated only by a minerAction() call (no mining) are refused",
         wrote_of([rg.marker_frame(1), {"to": "GAME", "data": rg.calldata("minerAction()"), "sub": [
             {"to": "G", "data": rg.calldata("0x2"), "steps": sst(5)}]}, W5]), [[]]),
        ("write markers corroborated only by a frame that reverted are refused",
         wrote_of([rg.marker_frame(1), {"to": "GAME", "data": rg.calldata("mineRun(uint32)", 0), "sub": [
             {"to": "G", "data": rg.calldata("0x2"), "ok": False, "steps": sst(5)}]}, W5]), [[]]),
    ]
    # p03 d: the reader records each crank call's caller, gas limit and calldata per variant
    x_c = rg.extract_evidence(rg.synth_traces(ad, [rg.marker_frame(0), dict(mine_w(5), gas=900), rg.matched_frame(0),
                                                  rg.marker_frame(1), dict(mine_w(5), gas=500), rg.matched_frame(1)]), ad)
    ch_c = [v_["choices"] for v_ in rg.chunk_variants({"passed": True, "addresses": ad, **x_c}, crank_, root)]
    rcases.append(("p03d the reader records the crank calls' gas limits per variant (900 then 500)",
                   [[c_[1] for c_ in v_] for v_ in ch_c], [[900], [500]]))
    x_g = rg.extract_evidence(rg.synth_traces(ad, [rg.marker_frame(1), {"to": rg.CHEATCODE,
                                                                         "data": rg.calldata("pauseGasMetering()")},
                                                   mine_w(5), W5, rg.matched_frame(1)]), ad)
    x_p = rg.extract_evidence(rg.synth_traces(ad, [rg.marker_frame(1), {"to": "G", "frm": "GAME", "data": rg.calldata("0x7")},
                                                   mine_w(5), W5, rg.matched_frame(1)]), ad)
    rcases.append(("8b G3 a determinism variant with a call pranked as a protocol address is not matched",
                   [v_["matched"] for v_ in rg.chunk_variants({"passed": True, "addresses": ad, **x_p}, crank_, root)],
                   [False]))
    rcases.append(("8b G5 a determinism variant run under pauseGasMetering is not matched",
                   [v_["matched"] for v_ in rg.chunk_variants({"passed": True, "addresses": ad, **x_g}, crank_, root)],
                   [False]))
    # 7b-9: a bytes log with another key is rejected before its payload's length words are trusted
    import time as _t
    kb = b"calldata"
    huge = f"{1 << 255:064x}"
    body = f"{0:064x}" * 3 + huge + huge
    data7 = ("0x" + f"{64:064x}" + f"{128:064x}" + f"{len(kb):064x}" + kb.hex() + "00" * (32 - len(kb))
             + f"{len(body) // 2:064x}" + body)
    t0 = _t.time()
    got7 = rg._wrote_marker(data7)
    rcases.append(("7b-9 a log_named_bytes with another key and huge length words is rejected at once",
                   [got7 is None and _t.time() - t0 < 0.5], [True]))
    w7 = rg.wrote_frame(ad["G"], 5)["logs"][0][1]
    bad7 = w7[:2 + 64 * 4] + f"{1 << 200:064x}" + w7[2 + 64 * 5:]   # the value's length word made huge
    rcases.append(("7b-9 an rng-chunk-wrote payload whose length exceeds the data is rejected",
                   [rg._wrote_marker(bad7) is None and rg._wrote_marker(w7) is not None], [True]))
    for label, got, want in rcases:
        hit = got == want
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        if not hit:
            print("   ", got)
        ok = ok and hit
    CHUNK_EVIDENCE.clear()
    CREDIT_FIELDS = saved
    return ok


def _caller_split_self_test():
    """RULED-OPEN-CRANK with the caller split out (CALLER_SPLITS): the caller is a leaf only in the
    reviewed midday_writes (RULED-MIDDAY-CREDIT) and bounty_writes entries."""
    global CREDIT_FIELDS
    saved = CREDIT_FIELDS
    W = "GAME.mineRun(uint32)"
    e = lambda key=(), value=(), control=(): {"key": list(key), "value": list(value), "control": list(control),  # noqa: E731
                                               "chunk": []}

    def fx(main, midday=None, bounty=None, drop_midday=False):
        f = {"write_leaves": {W: main}, "inputs": {}, "nocrank_writes": {}}
        if not drop_midday:
            f["midday_writes"] = {W: midday or {}}
        if bounty is not None:
            f["bounty_writes"] = {W: bounty}
        return f
    allc = frozenset({"write_leaves", "midday_writes", "bounty_writes"})
    ab = lambda abort, **kw: dict(e(**kw), abort=list(abort))  # noqa: E731
    m_caller = {MIDDAY_CREDIT: e(key=["SV:msg.sender"])}
    cases = [
        ("open crank: the caller keying the midday credit ledger in midday_writes passes (RULED-MIDDAY-CREDIT)",
         allc, fx({"G.x": e()}, m_caller), MIDDAY_CREDIT, True),
        ("open crank: the caller controlling another midday write passes (the request opening)",
         allc, fx({"G.x": e()}, {"G.req": e(control=["SV:msg.sender"])}), "G.req", True),
        ("open crank: the caller keying another midday write fails (key and value only on the credit ledger)",
         allc, fx({"G.x": e()}, {"G.req": e(key=["SV:msg.sender"])}), "G.req", False),
        ("open crank: a write reading the midday credit ledger (keyed by the caller) passes through that hop with "
         "midday-caller-hops on (USER 12-16, the midday branch's own writes)", allc,
         fx({"G.x": e(value=[MIDDAY_CREDIT])}, m_caller), "G.x", True),
        ("open crank: a write reading a bounty write fails when the caller reaches it through that hop",
         allc, fx({"G.x": e(value=["COINFLIP.stake"])}, {}, {"COINFLIP.stake": e(key=["SV:msg.sender"])}), "G.x", False),
        ("open crank: the caller in a write_leaves entry fails, naming RULED-MIDDAY-CREDIT",
         allc, fx({"G.x": e(control=["SV:msg.sender"])}, m_caller), "G.x", "RULED-MIDDAY-CREDIT"),
        ("open crank: gas in a midday entry still fails (only the caller is ruled)",
         allc, fx({"G.x": e()}, {"G.middayCredit": e(key=["SV:msg.sender"], control=["SV:gasleft"])}),
         "G.middayCredit", False),
        ("open crank: a midday entry hopping to a write_leaves entry with the caller fails",
         allc, fx({"G.x": e(control=["SV:msg.sender"])}, {"G.middayCredit": e(value=["G.x"])}), "G.middayCredit", False),
        ("open crank: no midday_writes facts fail closed", allc, fx({"G.x": e()}, drop_midday=True), "G.x", False),
        ("open crank: midday_writes not credited fails closed", allc - {"midday_writes"}, fx({"G.x": e()}, m_caller),
         "G.x", False),
        ("open crank: the caller in a bounty_writes entry passes (the miner's own bounty account)",
         allc, fx({"G.x": e()}, {}, {"COINFLIP.stake": e(key=["SV:msg.sender"])}), "COINFLIP.stake", True),
        ("open crank: bounty_writes present but not credited fails closed",
         allc - {"bounty_writes"}, fx({"G.x": e()}, {}, {"COINFLIP.stake": e(key=["SV:msg.sender"])}), "G.x", False),
        ("open crank: without bounty_writes, a bounty write with the caller in write_leaves still fails",
         allc, fx({"COINFLIP.stake": e(key=["SV:msg.sender"])}, {}), "COINFLIP.stake", False),
        ("open crank: gas as the value of a bounty write keyed by the caller passes (the bounty ruling)",
         allc, fx({}, {}, {"COINFLIP.stake": e(key=["SV:msg.sender", f"CALLDATA:{W}#gasMultiplierBps"],
                                               value=["SV:gasleft"])}), "COINFLIP.stake", True),
        ("open crank: gas in a bounty write not keyed by the caller fails",
         allc, fx({}, {}, {"COINFLIP.stake": e(value=["SV:gasleft"])}), "COINFLIP.stake", False),
        ("open crank: gas in a control leaf of a bounty write fails (only key and value are ruled)",
         allc, fx({}, {}, {"COINFLIP.stake": e(key=["SV:msg.sender"], control=["SV:gasleft"])}), "COINFLIP.stake", False),
        ("open crank: gas in the key or value of a non-bounty write still fails",
         allc, fx({"G.x": e(key=["SV:msg.sender"], value=["SV:gasleft"])}, {"G.x": e()}), "G.x", False),
        # USER 11-04: gas only as an abort leaf
        ("open crank: gas and the multiplier as abort leaves pass with abort leaves credited (USER 11-04)",
         allc | {ABORT_FIELD}, fx({"G.x": ab(["SV:gasleft", f"CALLDATA:{W}#gasMultiplierBps"])}), "G.x", True),
        ("open crank: gas as an abort leaf fails while abort leaves are not credited",
         allc, fx({"G.x": ab(["SV:gasleft"])}), "G.x", "USER 11-04"),
        ("open crank: gas both an abort and a control leaf fails",
         allc | {ABORT_FIELD}, fx({"G.x": ab(["SV:gasleft"], control=["SV:gasleft"])}), "G.x", False),
        ("open crank: the caller as an abort leaf still fails (only gas and the multiplier are ruled)",
         allc | {ABORT_FIELD}, fx({"G.x": ab(["SV:msg.sender"])}), "G.x", False),
        ("open crank: a storage abort leaf is followed (its own caller leaf fails)",
         allc | {ABORT_FIELD}, fx({"G.x": ab(["G.y"]), "G.y": e(control=["SV:msg.sender"])}), "G.x", False),
        ("open crank: an entry with malformed abort leaves fails closed",
         allc | {ABORT_FIELD}, fx({"G.x": dict(e(), abort="unknown")}), "G.x", False),
        # msg.value: dropped only for an entry whose source is not payable
        ("open crank: msg.value on the non-payable GAME.mineRun (this tree's source) is dropped",
         allc, fx({"G.x": e(control=["SV:msg.value"])}), "G.x", True),
    ]
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        r_ = Path(d)
        (r_ / "scripts/lib").mkdir(parents=True)
        (r_ / "contracts").mkdir()
        (r_ / "scripts/lib/deploymentProfiles.js").write_text(
            '[{"key": "GAME", "contract": "G", "aliases": []}, {"key": "SDGNRS", "contract": "S", "aliases": []}]\n')
        (r_ / "contracts/G.sol").write_text("contract G {\n    function mineRun(uint32 g) external payable { }\n}\n")
        (r_ / "contracts/S.sol").write_text("contract S {\n    function other() external { }\n}\n")
        for label, w_, want in [
                ("open crank: a payable crank entry keeps msg.value as a leaf (fails)", W, False),
                ("open crank: a crank entry its deployed contract does not declare keeps msg.value (fails closed)",
                 "SDGNRS.gameAdvance(uint32)", False)]:
            CREDIT_FIELDS = allc
            f_ = {"write_leaves": {w_: {"G.x": e(control=["SV:msg.value"])}}, "inputs": {}, "nocrank_writes": {},
                  "midday_writes": {w_: {}}}
            why = crank_write_problem(f_, w_, "G.x", None, r_)
            cases.append((label, None, None, None, (why is None) == want))
    # request phases: a decision reached only in its window stops its closure at crank variables
    # written only before or at the request (frozen there), unless players write them
    def phase_fx(vwp=None, dph=None, hop_player=False):
        f = {"write_leaves": {W: {"G.v": e(control=["G.h"]), "G.h": e(value=["P.x"])}}, "midday_writes": {W: {}},
             "inputs": {"P.x": {"player": ["P.buy()"]}}, "nocrank_writes": {}}
        if hop_player:
            f["inputs"]["G.h"] = {"player": ["P.poke()"]}
        if vwp is not None:
            f["var_writer_phases"] = vwp
        if dph is not None:
            f["decision_phases"] = dph
        return f
    pc = allc | set(PHASE_FIELDS) | {"key_inputs", "value_inputs"}
    dd_ = {"id": "d", "inputs": [], "level": "W", "reads_word": True, "windows": ["LOCK_ON"],
           "key_inputs": ["GAME.rngWordCurrent"], "value_inputs": []}
    for label, cf, f_ph, want in [
            ("phases: without phase facts the copied player leaf through the hop refuses (strict)", pc, phase_fx(), False),
            ("phases: a hop written only PRE_REQUEST stops the closure for an IN_WINDOW decision (passes)", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), True),
            ("phases: an AT_REQUEST-only writer stops it too", pc, phase_fx({"G.h": ["AT_REQUEST"]}, {"d": ["IN_WINDOW"]}),
             True),
            ("phases: an IN_WINDOW writer of the same variable does not stop it", pc,
             phase_fx({"G.h": ["PRE_REQUEST", "IN_WINDOW"]}, {"d": ["IN_WINDOW"]}), False),
            ("phases: a variable players can write does not stop it", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}, hop_player=True), False),
            ("phases: a decision also reachable from a PRE_REQUEST action stays strict", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW", "PRE_REQUEST"]}), False),
            ("phases: a TERMINAL-reached decision stays strict", pc, phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["TERMINAL"]}),
             False),
            ("phases: a decision missing from decision_phases stays strict", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"other": ["IN_WINDOW"]}), False),
            ("phases: an unknown phase on the writer does not stop it", pc,
             phase_fx({"G.h": ["PRE_REQUEST", "SOMETIME"]}, {"d": ["IN_WINDOW"]}), False),
            ("phases: phase facts not credited refuse (fail closed)", allc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), False),
            ("phases: a decision's own action_phases field is read (IN_WINDOW: passes)", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {}), "own"),
            ("8b G1 phases: a stored-selection decision (level S) stays strict", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "S"),
            ("8b G1 phases: a decision with a window carrying no in-session fact (GO_ON) stays strict", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "GO_ON"),
            ("8b G1 phases: a decision not reading the session word stays strict", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "noword"),
            ("8b G1 control: a STAGE_1 window is in-session (relaxed: passes)", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "STAGE"),
            ("8b G1 recheck: a STAGE_0 window (blocked) is not in-session (strict)", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "STAGE0"),
            ("8b G1 recheck: a STAGE_7 window (complete) is not in-session (strict)", pc,
             phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "STAGE7"),
            ("8b G1 recheck: a decision keyed by a stored word, the session word only among its inputs, stays strict",
             pc, phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "guardonly"),
            ("8b G1 recheck: without credited key_inputs/value_inputs the decision stays strict",
             allc | set(PHASE_FIELDS), phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}), "STAGE"),
            ("phases: writer phases keyed per crank entry are read", pc,
             phase_fx({W: {"G.h": ["PRE_REQUEST"]}}, {"d": ["IN_WINDOW"]}), True),
            ("phases: a PRE_REQUEST-only writer carrying an unrouted gas leaf still refuses (USER 11-04)", pc,
             dict(phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}),
                  write_leaves={W: {"G.v": e(control=["G.h"]), "G.h": e(value=["P.x", "SV:gasleft"])}}), False),
            ("phases: a PRE_REQUEST-only writer carrying the caller outside the midday branch still refuses", pc,
             dict(phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}),
                  write_leaves={W: {"G.v": e(control=["G.h"]), "G.h": e(control=["P.x", "SV:msg.sender"])}}), False),
            ("phases: a player leaf reached both through a frozen hop and directly is still copied", pc,
             dict(phase_fx({"G.h": ["PRE_REQUEST"]}, {"d": ["IN_WINDOW"]}),
                  write_leaves={W: {"G.v": e(control=["G.h", "P.x"]), "G.h": e(value=["P.x"])}}), False)]:
        CREDIT_FIELDS = cf
        ph_ = (f_ph.get("decision_phases") or {}).get("d")
        base_ = dict(dd_, action_phases=ph_) if ph_ is not None else dd_
        dd2 = {"own": dict(dd_, action_phases=["IN_WINDOW"]), "S": dict(base_, level="S"),
               "GO_ON": dict(base_, windows=["LOCK_ON", "GO_ON"]), "noword": dict(base_, key_inputs=[]),
               "STAGE": dict(base_, windows=["GO_OFF,LOCK_OFF,SESSION_OFF,STAGE_1"]),
               "STAGE0": dict(base_, windows=["STAGE_0"]), "STAGE7": dict(base_, windows=["GO_OFF,STAGE_7"]),
               "guardonly": dict(base_, key_inputs=["GAME.rngWordByDay"], inputs=["GAME.rngWordCurrent"])}.get(want, base_)
        why = crank_write_problem(f_ph, W, "G.v", dd2, ROOT)
        relax_ok = want in (True, "own") or (want == "STAGE" and "key_inputs" in cf)
        cases.append((label, None, None, None, (why is None) == relax_ok))
    # USER-pending policy switches: each refuses while off and credits only its own case when on
    def sw_case(label, switch, f_sw, v_sw, dd_sw, cf):
        global CREDIT_FIELDS
        CREDIT_FIELDS = cf
        saved_sw, saved_c = POLICY_SWITCHES[switch], POLICY_CITATIONS.get(switch)
        try:
            POLICY_SWITCHES[switch] = False
            off = crank_write_problem(f_sw, W, v_sw, dd_sw, ROOT, gas_ok=True)
            POLICY_SWITCHES[switch] = True
            on = crank_write_problem(f_sw, W, v_sw, dd_sw, ROOT, gas_ok=True)
            bad = []
            if switch in POLICY_RULINGS:
                for c_ in ("", "some-other-ruling-2026-12-16"):
                    POLICY_CITATIONS[switch] = c_
                    bad.append(crank_write_problem(f_sw, W, v_sw, dd_sw, ROOT, gas_ok=True))
        finally:
            POLICY_SWITCHES[switch] = saved_sw
            if saved_c is None:
                POLICY_CITATIONS.pop(switch, None)
            else:
                POLICY_CITATIONS[switch] = saved_c
        cases.append((label, None, None, None, off is not None and on is None and all(b_ is not None for b_ in bad)))
    f_b = {"write_leaves": {W: {"G.x": e(value=["SV:gasleft"])}}, "midday_writes": {W: {}}, "inputs": {},
           "nocrank_writes": {}, GAS_ROUTES_FIELD: {f"main:{W}": {"G.x": ["meter", "bounty"]}}}
    sw_case("switch bounty-route (USER 12-16, on by default): the bounty gas route refuses while off, passes when on "
            "with the ruling's citation, and refuses with an empty or wrong citation", "bounty-route",
            f_b, "G.x", None, allc | {GAS_ROUTES_FIELD})
    f_m = {"write_leaves": {W: {"G.x": e(control=["G.r"])}}, "midday_writes": {W: {"G.r": e(control=["SV:msg.sender"])}},
           "inputs": {}, "nocrank_writes": {}}
    sw_case("switch midday-caller-hops (USER 12-16, on by default): a write reading a midday entry's caller refuses "
            "while off, passes when on with the ruling's citation, refuses with an empty or wrong citation",
            "midday-caller-hops", f_m, "G.x", None, allc)
    f_t = {"write_leaves": {W: {"G.x": e(control=["GAME.prizePoolsPacked"])}}, "midday_writes": {W: {}},
           "inputs": {"GAME.prizePoolsPacked": {"player": ["GAME.purchase()"]}}, "nocrank_writes": {},
           "in_window_guard_leaves": {"GAME.prizePoolsPacked": True}, "selection_storage": ["GAME.prizePoolsPacked"]}
    dd_in = {"id": "d", "inputs": [], "action_phases": ["IN_WINDOW"], "level": "W", "windows": ["LOCK_ON"],
             "key_inputs": ["GAME.rngWordCurrent"], "value_inputs": []}
    cf_t = allc | {"in_window_guard_leaves", "action_phases", "selection_storage", "key_inputs", "value_inputs"}
    sw_case("switch purchase-timeout-guard (USER 12-16, on by default): the guard leaf copied into a write refuses "
            "while off, passes when on with the ruling's citation, refuses with an empty or wrong citation",
            "purchase-timeout-guard", f_t, "G.x", dd_in, cf_t)
    POLICY_SWITCHES["purchase-timeout-guard"] = True
    try:
        CREDIT_FIELDS = cf_t
        f_tv = dict(f_t, write_leaves={W: {"G.x": e(value=["GAME.prizePoolsPacked"])}})
        cases.append(("8b G7 switch on: the guard leaf as a VALUE leaf still refuses (only the guard's control is excused)",
                      None, None, None, crank_write_problem(f_tv, W, "G.x", dd_in, ROOT) is not None))
        cases.append(("8b G7 switch on: a decision not reached only in-window still refuses", None, None, None,
                      crank_write_problem(f_t, W, "G.x", dict(dd_in, action_phases=["IN_WINDOW", "PRE_REQUEST"]),
                                          ROOT) is not None))
        cases.append(("8b G7 switch on: a leaf the guard facts do not list still refuses", None, None, None,
                      crank_write_problem(dict(f_t, in_window_guard_leaves={}), W, "G.x", dd_in, ROOT) is not None))
        cases.append(("8b G7 recheck: a guard leaf the miner's selection does not read (not the liveness guard's "
                      "selector path) still refuses", None, None, None,
                      crank_write_problem(dict(f_t, selection_storage=[]), W, "G.x", dd_in, ROOT) is not None))
        cases.append(("8b G7 recheck: a stored-selection decision (not this session's word) still refuses", None, None,
                      None, crank_write_problem(f_t, W, "G.x", dict(dd_in, key_inputs=["GAME.rngWordByDay"]), ROOT)
                      is not None))
    finally:
        POLICY_SWITCHES["purchase-timeout-guard"] = True
    f_t2 = {"write_leaves": {W: {"G.x": e(control=["GAME.otherPlayerVar"])}}, "midday_writes": {W: {}},
            "inputs": {"GAME.otherPlayerVar": {"player": ["GAME.purchase()"]}}, "nocrank_writes": {}}
    POLICY_SWITCHES["purchase-timeout-guard"] = True
    try:
        CREDIT_FIELDS = allc
        cases.append(("switch purchase-timeout-guard on: another copied player leaf still refuses", None, None, None,
                      crank_write_problem(f_t2, W, "G.x", {"id": "d", "inputs": []}, ROOT) is not None))
    finally:
        POLICY_SWITCHES["purchase-timeout-guard"] = True
    CREDIT_FIELDS = allc
    cases.append(("switch midday-caller-hops on (default): the caller in a main-view write still refuses", None, None,
                  None, crank_write_problem({"write_leaves": {W: {"G.x": e(control=["SV:msg.sender"])}},
                                             "midday_writes": {W: {}}, "inputs": {}, "nocrank_writes": {}},
                                            W, "G.x", None, ROOT) is not None))
    cases.append(("switch midday-caller-hops on (default): the caller as a midday entry's KEY reached through a hop "
                  "still refuses (only control: the request's own opening)", None, None, None,
                  crank_write_problem({"write_leaves": {W: {"G.x": e(control=["G.r"])}},
                                       "midday_writes": {W: {"G.r": e(key=["SV:msg.sender"])}}, "inputs": {},
                                       "nocrank_writes": {}}, W, "G.x", None, ROOT) is not None))
    # bounty-route extension (USER 12-16): the caller keying the bounty credit's stake writes, read downstream
    def bfx(view, x, routes=None, main=None):
        f = {"write_leaves": {W: main or {"G.x": e(control=[x])}}, "midday_writes": {W: {}}, "bounty_writes": {W: {}},
             "inputs": {}, "nocrank_writes": {}}
        f[view][W][x] = e(key=["SV:msg.sender"], value=["SV:msg.sender"])
        if routes is not None:
            f[GAS_ROUTES_FIELD] = routes
        return f
    cbx = allc | {"bounty_writes", GAS_ROUTES_FIELD}
    CREDIT_FIELDS = cbx
    stake = "COINFLIP.coinflipStakeRing"
    for lbl_, f_b2, want_b in [
            ("bounty-route: a write reading the bounty credit's stake (bounty view, caller as key/value) passes",
             bfx("bounty_writes", stake), True),
            ("bounty-route: a write reading a midday-view stake write whose gas route is the bounty passes",
             bfx("midday_writes", stake, {f"midday:{W}": {stake: ["meter", "bounty"]}}), True),
            ("bounty-route: the caller as key on another COINFLIP variable (bounty view) read downstream refuses",
             bfx("bounty_writes", "COINFLIP.playerState"), False),
            ("bounty-route: a midday-view stake write NOT from the bounty credit (no bounty route) refuses",
             bfx("midday_writes", stake, {f"midday:{W}": {stake: ["meter", "midday"]}}), False),
            ("bounty-route: the caller keying a main-view stake write (outside the bounty arm) refuses",
             {"write_leaves": {W: {"G.x": e(control=[stake]), stake: e(key=["SV:msg.sender"])}},
              "midday_writes": {W: {}}, "bounty_writes": {W: {}}, "inputs": {}, "nocrank_writes": {}}, False)]:
        cases.append((lbl_, None, None, None, (crank_write_problem(f_b2, W, "G.x", None, ROOT) is None) == want_b))
    saved_b = POLICY_CITATIONS["bounty-route"]
    POLICY_CITATIONS["bounty-route"] = "wrong-ruling"
    try:
        cases.append(("bounty-route with a wrong citation: the bounty stake read downstream refuses", None, None, None,
                      crank_write_problem(bfx("bounty_writes", stake), W, "G.x", None, ROOT) is not None))
    finally:
        POLICY_CITATIONS["bounty-route"] = saved_b
    CREDIT_FIELDS = allc
    cases.append(("USER 11-04 still binds with both ruled switches on: unrouted gas in a write refuses", None, None,
                  None, crank_write_problem({"write_leaves": {W: {"G.x": e(value=["SV:gasleft"])}},
                                             "midday_writes": {W: {}}, "inputs": {}, "nocrank_writes": {},
                                             GAS_ROUTES_FIELD: {f"main:{W}": {"G.x": ["none"]}}},
                                            W, "G.x", None, ROOT) is not None))
    # 7b-4: with the miner's sites reviewed (chunk leaves exempt), a leaf listed as both chunk and
    # abort is no chunk-only leaf unless it is the crank's gas
    global miner_sites_problem
    real_msp = miner_sites_problem
    miner_sites_problem = lambda facts, root=ROOT: None  # noqa: E731
    try:
        CREDIT_FIELDS = allc | {ABORT_FIELD}
        for label, ent, want in [
                ("7b-4 the caller as both a chunk and an abort leaf fails (not chunk-only)",
                 dict(e(), chunk=["SV:msg.sender"], abort=["SV:msg.sender"]), False),
                ("7b-4 tx.origin as both a chunk and an abort leaf fails",
                 dict(e(), chunk=["SV:tx.origin"], abort=["SV:tx.origin"]), False),
                ("7b-4 control: the caller as a chunk-only leaf passes (the miner's sites reviewed)",
                 dict(e(), chunk=["SV:msg.sender"]), True),
                ("7b-4 control: gas as both a chunk and an abort leaf passes", dict(e(), chunk=["SV:gasleft"],
                                                                                  abort=["SV:gasleft"]), True)]:
            why = crank_write_problem(fx({"G.x": ent}), W, "G.x", None, ROOT)
            cases.append((label, None, None, None, (why is None) == want))
    finally:
        miner_sites_problem = real_msp
    ok = True
    for label, cf, facts_, v, want in cases:
        if cf is None:                      # judged above, in its own tree
            print(f"{GREEN + 'PASS' if want else RED + 'FAIL'}{NC} self-test: {label}")
            ok = ok and want
            continue
        CREDIT_FIELDS = cf
        why = crank_write_problem(facts_, W, v, None, ROOT)
        hit = (why is None) if want is True else (why is not None and (want is False or want in why))
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        if not hit:
            print("   ", why)
        ok = ok and hit
    CREDIT_FIELDS = saved
    return ok


def _tree_binding_self_test():
    """Facts bind to the tree they describe (facts_tree_problem; the digest rng_flow.py stamps)."""
    import hashlib as _h
    ok = True
    cases = []
    # rng_gates.facts_digest is rng_flow.source_digest: run that function's own text on this tree
    src = (ROOT / "scripts" / "lib" / "rng_flow.py")
    if src.is_file():
        m = re.search(r"^def source_digest\(.*?(?=^\S)", src.read_text(), re.S | re.M)
        ns = {"Path": Path, "hashlib": _h, "__file__": str(src)}
        exec(m.group(0), ns) if m else None
        cases.append(("the gate's facts digest is rng_flow.py's source_digest on this tree",
                      bool(m) and ns["source_digest"](ROOT) == rng_gates.facts_digest(ROOT)))
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        for rel, txt in (("contracts/A.sol", "contract A {}"), ("scripts/lib/rng_flow.py", "# analysis"),
                         ("deployments/eip170.json", "{}"), ("scripts/layout/golden/A.json", "{}")):
            (root / rel).parent.mkdir(parents=True, exist_ok=True)
            (root / rel).write_text(txt)
        good = {"digest": rng_gates.facts_digest(root)}
        cases += [("facts carrying this tree's digest are bound to it", facts_tree_problem(good, root) is None),
                  ("facts without a digest fail", facts_tree_problem({}, root) is not None)]
        (root / "contracts/A.sol").write_text("contract A { uint x; }")
        cases += [("facts of other contract sources fail (--facts from another tree)", facts_tree_problem(good, root) is not None)]
    for label, hit in cases:
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        ok = ok and hit
    return ok


def _namespace_self_test():
    """ERC-7201 namespaces: rows come from solc's layout file (scripts/layout/namespaced/<KEY>.json)
    only while the source declares the recorded root constant and struct definitions."""
    import tempfile
    import copy
    rg = rng_gates
    src = ("contract N {\n    struct S { uint256 a; mapping(uint32 => uint256) m;"
           " mapping(uint32 => mapping(uint32 => uint256)) nest; }\n"
           "    bytes32 private constant N_ROOT = 0x%064x;\n}\n")
    base = 0x1234 << 200
    ok = True
    with tempfile.TemporaryDirectory() as d:
        r_ = Path(d)
        (r_ / "contracts").mkdir()
        (r_ / "scripts/layout/namespaced").mkdir(parents=True)
        (r_ / "contracts/N.sol").write_text(src % base)
        _b, sha = rg.namespace_binding(r_, "contracts/N.sol", "N_ROOT")
        rows = [{"label": "N_ROOT.a", "slot": str(base), "offset": 0, "bytes": "32", "encoding": "inplace",
                 "typeLabel": "uint256"},
                {"label": "N_ROOT.m", "slot": str(base + 1), "offset": 0, "bytes": "32", "encoding": "mapping",
                 "typeLabel": "mapping(uint32 => uint256)"},
                {"label": "N_ROOT.nest", "slot": str(base + 2), "offset": 0, "bytes": "32", "encoding": "mapping",
                 "typeLabel": "mapping(uint32 => mapping(uint32 => uint256))"},
                {"label": "N_ROOT.seated", "slot": str(base + 10), "offset": 0, "bytes": "512", "encoding": "inplace",
                 "typeLabel": "mapping(uint32 => uint256)[16]"},
                {"label": "N_ROOT.queue", "slot": str(base + 30), "offset": 0, "bytes": "32", "encoding": "mapping",
                 "typeLabel": "mapping(uint24 => uint256[])"}]
        doc = {"key": "NS", "source": "contracts/N.sol", "constant": "N_ROOT", "root": hex(base),
               "structs_sha256": sha, "rows": rows, "rows_sha256": rg.layout_rows_sha(rows)}
        (r_ / "scripts/layout/namespaced/NS.json").write_text(json.dumps(doc))
        k7, k9 = f"{7:064x}", f"{9:064x}"
        cases = [
            ("namespace: a member slot attributes to KEY.ROOT.member", storage_var(r_, "NS", hex(base)), "NS.N_ROOT.a"),
            ("namespace: a mapping member's declared slot attributes to it", storage_var(r_, "NS", hex(base + 1)),
             "NS.N_ROOT.m"),
            ("namespace: a slot past the struct (root + 3) attributes to nothing", storage_var(r_, "NS", hex(base + 3)),
             None),
            ("namespace: a nested mapping's two-key chain from its member slot round-trips",
             rg.chain_ok(r_, ["NS"], hex(base + 2), [(k7, 0), (k9, 0)])
             and rg.chain_slot(base + 2, [(k7, 0), (k9, 0)]) == rg.chain_slot(rg.chain_slot(base + 2, [(k7, 0)]), [(k9, 0)]),
             True),
            ("namespace: a one-key chain on the nested mapping is refused (wrong depth)",
             rg.chain_ok(r_, ["NS"], hex(base + 2), [(k7, 0)]), False),
            ("a fixed array of mappings (mapping(uint32 => uint256)[16]): a chain from element 5's slot is read",
         rg.chain_ok(r_, ["NS"], hex(base + 10 + 5), [(k7, 0)]), True),
        ("a fixed array of mappings: a root past its last element (index 16) is refused",
         rg.chain_ok(r_, ["NS"], hex(base + 10 + 16), [(k7, 0)]), False),
        ("a mapping to a dynamic array: mapping step then array data step (element 3) round-trips",
         rg.chain_ok(r_, ["NS"], hex(base + 30), [(k7, 0), ("0" * 64, rg.ARRAY_STEP | 3)])
         and rg.chain_slot(base + 30, [(k7, 0), ("0" * 64, rg.ARRAY_STEP | 3)])
         == int.from_bytes(rg.keccak(rg.chain_slot(base + 30, [(k7, 0)]).to_bytes(32, "big")), "big") + 3, True),
        ("a mapping to a dynamic array: the data step without its flag is refused",
         rg.chain_ok(r_, ["NS"], hex(base + 30), [(k7, 0), ("0" * 64, 3)]), False),
        ("a mapping to a dynamic array: a data step with a nonzero key is refused",
         rg.chain_ok(r_, ["NS"], hex(base + 30), [(k7, 0), (k7, rg.ARRAY_STEP | 3)]), False),
        ("a mapping to a dynamic array: an element index at 2^32 is refused (the length is not in the evidence)",
         rg.chain_ok(r_, ["NS"], hex(base + 30), [(k7, 0), ("0" * 64, rg.ARRAY_STEP | (1 << 32))]), False),
        ("a mapping to a dynamic array: the mapping step alone reaches the array's length slot (read)",
         rg.chain_ok(r_, ["NS"], hex(base + 30), [(k7, 0)]), True),
        ("a mapping to a dynamic array: the length slot with a nonzero offset is refused",
         rg.chain_ok(r_, ["NS"], hex(base + 30), [(k7, 1)]), False),
        ("a mapping to an elementary value: a flagged step is refused",
         rg.chain_ok(r_, ["NS"], hex(base + 1), [("0" * 64, rg.ARRAY_STEP | 1)]), False),
        ("namespace: a chain offset past an elementary value is refused",
             rg.chain_ok(r_, ["NS"], hex(base + 1), [(k7, 1)]), False)]
        # 8b G4: rows edited with the binding fields intact (two member slots swapped) no longer bind
        swapped = copy.deepcopy(doc)
        swapped["rows"][1]["slot"], swapped["rows"][2]["slot"] = swapped["rows"][2]["slot"], swapped["rows"][1]["slot"]
        (r_ / "scripts/layout/namespaced/NS.json").write_text(json.dumps(swapped))
        rg._NS.clear()
        rg._GOLDEN.clear()
        _LAYOUTS.clear()
        cases += [("8b G4 namespace: rows edited behind an intact binding (member slots swapped) attribute nothing",
                   storage_var(r_, "NS", hex(base + 1)), None)]
        (r_ / "scripts/layout/namespaced/NS.json").write_text(json.dumps(doc))
        rg._NS.clear()
        rg._GOLDEN.clear()
        _LAYOUTS.clear()
        # a wrong namespace constant in the source: the recorded layout no longer binds
        (r_ / "contracts/N.sol").write_text(src % (base + 0x100))
        rg._NS.clear()
        rg._GOLDEN.clear()
        _LAYOUTS.clear()
        cases += [("namespace: a source whose root constant differs from the recorded one attributes nothing",
                   (storage_var(r_, "NS", hex(base)), rg.chain_ok(r_, ["NS"], hex(base + 1), [(k7, 0)])), (None, False))]
        (r_ / "contracts/N.sol").write_text((src % base).replace("uint256 a;", "uint128 a;"))
        rg._NS.clear()
        rg._GOLDEN.clear()
        cases += [("namespace: a changed struct definition (layout not regenerated) attributes nothing",
                   storage_var(r_, "NS", hex(base)), None)]
        rg._NS.clear()
        rg._GOLDEN.clear()
    # a contract with no golden layout: solc's layout in scripts/layout/extra/, pinned by source sha
    import hashlib as _hl
    with tempfile.TemporaryDirectory() as d:
        r_ = Path(d)
        (r_ / "contracts").mkdir()
        (r_ / "scripts/layout/extra").mkdir(parents=True)
        (r_ / "contracts/X.sol").write_text("contract X { mapping(uint256 => address) _owners; uint32 nextSerial; }\n")
        doc = {"key": "X", "contract": "X", "source": "contracts/X.sol",
               "sources_sha256": {"contracts/X.sol": _hl.sha256((r_ / "contracts/X.sol").read_bytes()).hexdigest()},
               "rows": [{"label": "_owners", "slot": "0", "offset": 0, "bytes": "32", "encoding": "mapping",
                         "typeLabel": "mapping(uint256 => address)"},
                        {"label": "nextSerial", "slot": "1", "offset": 0, "bytes": "4", "encoding": "inplace",
                         "typeLabel": "uint32"}]}
        doc["rows_sha256"] = rg.layout_rows_sha(doc["rows"])
        for lbl_, bad_ in (("8b G4 extra layout: relabelled rows (rows hash mismatch) attribute nothing",
                            dict(doc, rows=[dict(doc["rows"][0]), dict(doc["rows"][1], label="other")])),
                           ("8b G4 extra layout: a pin list without the contract's own source attributes nothing",
                            dict(doc, sources_sha256={"contracts/Y.sol": "0" * 64}))):
            (r_ / "scripts/layout/extra/X.json").write_text(json.dumps(bad_))
            rg._EXTRA.clear()
            rg._GOLDEN.clear()
            _LAYOUTS.clear()
            cases.append((lbl_, storage_var(r_, "X", "0x1"), None))
        (r_ / "scripts/layout/extra/X.json").write_text(json.dumps(doc))
        rg._EXTRA.clear()
        rg._GOLDEN.clear()
        _LAYOUTS.clear()
        got1 = (storage_var(r_, "X", "0x1"), rg.chain_ok(r_, ["X"], "0x0", [(f"{7:064x}", 0)]))
        (r_ / "contracts/X.sol").write_text("contract X { uint256 pad; mapping(uint256 => address) _owners; uint32 nextSerial; }\n")
        rg._EXTRA.clear()
        rg._GOLDEN.clear()
        _LAYOUTS.clear()
        got2 = (storage_var(r_, "X", "0x1"), rg.chain_ok(r_, ["X"], "0x0", [(f"{7:064x}", 0)]))
        rg._EXTRA.clear()
        rg._GOLDEN.clear()
        _LAYOUTS.clear()
    cases += [("extra layout: a contract without a golden layout is attributed from solc's pinned layout",
               got1, ("X.nextSerial", True)),
              ("extra layout: a changed pinned source (stale sha) attributes nothing", got2, (None, False))]
    for label, got, want in cases:
        hit = got == want
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        if not hit:
            print("   ", got)
        ok = ok and hit
    return ok


def _chunk_evidence_self_test():
    """Chunk evidence read from Foundry-shaped traces (rng_gates.extract_evidence and
    chunk_variants, the runner's reader) and judged by the gate (chunk_row_evidence_problem,
    chunk_resume_problem, miner_held_problem). The real nesting: GAME.mineRun delegatecalls the
    miner module, which dispatches each worker. Cases P1-P11 are reviewer 6b's probes."""
    global CREDIT_FIELDS
    saved = CREDIT_FIELDS
    CREDIT_FIELDS = frozenset({"crank_reach", "swallow_sites", "swallow_arm", "chunk_local_reach", "chunk_head_workers",
                               "chunk_stop_workers", "chunk_run_workers", "chunk_miner_roles", "amount_sink",
                               "amount_arg"})
    g = rng_gates
    S = g.selector
    MINE, ACT, ADV = S("mineRun(uint32)"), S("minerAction()"), S("gameAdvance(uint32)")
    TICK, DEG = S("runTicketWork_g1150(uint24,uint256)"), S("runDegeneretteWork_g670(uint256)")
    INNER = S("innerTicketBatch(uint256)")
    keys = ["GAME", "GAME_MINER_MODULE", "GAME_TICKET_MODULE", "GAME_DEGENERETTE_MODULE", "GAME_BOON_MODULE",
            "VRF_COORDINATOR", "COINFLIP", "SDGNRS"]
    ad = {k: g.synth_address(k) for k in keys}
    crank = [("GAME", MINE), ("GAME", ACT), ("SDGNRS", ADV)]
    helper = "0x" + "ab" * 20

    def res(progressed, done):
        return "0x" + f"{int(progressed):064x}{int(done):064x}{0:064x}"

    def wk(mod, sel, progressed=True, done=True, ok=True, sub=(), allow=1):
        return {"to": mod, "kind": "DELEGATECALL", "data": g.calldata(sel, allow), "ok": ok,
                "out": res(progressed, done) if ok else "0x" + S("WorkGasBound()")[2:], "sub": list(sub)}

    def mine(workers, ok=True, sig=MINE):
        return {"to": "GAME", "data": g.calldata(sig, 0), "ok": ok, "sub": [
            {"to": "GAME_MINER_MODULE", "kind": "DELEGATECALL", "data": g.calldata(sig, 0), "out": "0x",
             "sub": list(workers)}]}

    def chunks(frames):
        x = g.extract_evidence(g.synth_traces(ad, frames), ad)
        return {"variants": g.chunk_variants({"passed": True, "addresses": ad, **x}, crank, ROOT)}, x
    M, OK = g.marker_frame, g.matched_frame
    snap = {"to": g.CHEATCODE, "data": g.calldata("snapshotState()"), "out": f"0x{7:064x}"}
    roll = {"to": g.CHEATCODE, "data": g.calldata("revertToState(uint256)", 7), "out": f"0x{1:064x}"}
    # decisions of the miner's dispatch function: line 59 runs in every mining call; the bounty arm's
    # lines (bounty_arm_lines) only in a call that pays the bounty
    MF = {"function": MINEFLIP_FN[1] + "(uint32)", "file": MINEFLIP_FN[0], "line": 59}
    arm = bounty_arm_lines(ROOT)
    ARM = dict(MF, line=arm[-1][0] + 1) if arm else dict(MF, line=-1)
    row = lambda sw, rw, at=MF: {"id": "d", "chunk_stop_workers": sw, "chunk_run_workers": rw, **at}  # noqa: E731
    hw1 = {"chunk_head_workers": {"F.w:i": [TICK]}}
    rres = lambda rw=(TICK,), at=MF: {"id": "d", "chunk_stop_workers": [TICK], "chunk_run_workers": list(rw),  # noqa: E731
                                      "chunk_local_reach": ["F.w:i"], **at}
    CREDIT = S(rng_gates.BOUNTY_CREDIT_SIG)
    pay = {"to": "COINFLIP", "data": g.calldata(CREDIT, 1, 5)}
    rowp = lambda ev, dd: chunk_row_evidence_problem(ev, dd, "t") is None  # noqa: E731
    resp = lambda ev, dd, f=hw1: chunk_resume_problem(f, ev, dd, "t", dd["chunk_local_reach"]) is None  # noqa: E731
    two = [M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]), mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)]
    cases = [
        ("chunk evidence: a stop inside a worker with its list unfinished, then a later call running the decision's "
         "worker, in a matched variant passes", rowp(chunks(two)[0], row([TICK], [TICK, DEG])), True),
        ("chunk evidence: a variant without the matched marker (no equality assertion after it) fails (6b #6)",
         rowp(chunks(two[:-1])[0], row([TICK], [TICK, DEG])), False),
        ("chunk evidence: a matched marker for another variant does not match this one (6b #6)",
         rowp(chunks(two[:-1] + [OK(2)])[0], row([TICK], [TICK, DEG])), False),
        ("chunk evidence: the decision's worker running only before the stop fails",
         rowp(chunks(two)[0], row([DEG], [TICK])), False),
        ("chunk evidence: without crossing facts fails closed", rowp(chunks(two)[0], {"id": "d"}), False),
        ("chunk evidence: every listed stop worker needs its own stop (a second worker never stopped at fails; 6a F1)",
         rowp(chunks(two)[0], row([TICK, DEG], [DEG])), False),
        # P1: real nesting, the resumed worker is a dispatch of the miner frame
        ("P1 resumption through the miner module frame registers (a worker left unfinished, resumed and running the "
         "decision's function, passes)",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres()), True),
        ("run workers `*` (the miner's own frame runs the decision): a stop in a worker, then a later mining "
         "call, passes", rowp(chunks(two)[0], row([TICK], ["*"])), True),
        ("run workers `*`: a later call of the minerAction() view only (no mining loop) is no run",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]), mine([], sig=ACT), OK(1)])[0],
              row([TICK], ["*"])), False),
        ("run workers `*`: no later crank call in the variant is no run",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]), OK(1)])[0], row([TICK], ["*"])), False),
        ("run workers `*`: a later mining call in an unmatched variant is no evidence",
         rowp(chunks(two[:-1])[0], row([TICK], ["*"])), False),
        ("run workers `*`: a later mining call rolled back by a probe is no run",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]), snap,
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), roll, OK(1)])[0], row([TICK], ["*"])), False),
        ("run workers `*`: evidence without the `mined` flag (an older reader) fails closed",
         rowp({"variants": [dict(v, calls=[{k: x for k, x in c.items() if k != "mined"} for c in v["calls"]])
                            for v in chunks(two)[0]["variants"]]}, row([TICK], ["*"])), False),
        ("an empty stop-worker list (no chunk condition on the decision's path) fails closed",
         rowp(chunks(two)[0], row([], [DEG])), False),
        ("stop workers `*` only, run workers `*`: a miner's own stop then a later mining call passes",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]),
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row(["*"], ["*"])), True),
        ("resumption with run workers `*`: the resuming mining call runs the decision (passes)",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres(("*",))), True),
        ("resumption with run workers `*`: no resumption of the head's worker still fails",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, True)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres(("*",))), False),
        ("P1 control: a worker that finished is never resumed (fails)",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, True)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres()), False),
        # P2: minerAction() dispatches nothing: it is no stop
        ("P2 minerAction() (no dispatch) is no stop for `*`",
         rowp(chunks([M(1), mine([], sig=ACT), mine([wk("GAME_TICKET_MODULE", TICK)]), OK(1)])[0], row(["*"], [TICK])),
         False),
        # P2b: two calls that each finished their worker: the second running the same worker again
        # shows no work the first left
        ("P2b two complete calls of one worker are no `*` stop",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), mine([wk("GAME_TICKET_MODULE", TICK)]), OK(1)])[0],
              row(["*"], [TICK])), False),
        ("`*`: a finished dispatch, then (no player call or clock move between) a call progressing in another worker, "
         "is the miner's own stop",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]),
                      OK(1)])[0], row(["*"], [DEG])), True),
        ("`*`: a player call between the two calls (new work) is no evidence of work left",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), {"to": "COINFLIP", "data": g.calldata("deposit(uint256)", 1)},
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row(["*"], [DEG])), False),
        ("`*`: a clock move between the two calls (new work falls due) is no evidence of work left",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), {"to": g.CHEATCODE, "data": g.calldata("warp(uint256)", 9)},
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row(["*"], [DEG])), False),
        # P3: a dispatch whose worker reverted: the frame it called is rolled back, and it is no dispatch
        ("P3 a frame inside a reverted worker never counts as run",
         rowp(chunks([M(1), mine([wk("GAME_DEGENERETTE_MODULE", DEG, ok=False)]),
                      mine([wk("GAME_DEGENERETTE_MODULE", DEG, ok=False, sub=[wk("GAME_TICKET_MODULE", INNER)])]),
                      OK(1)])[0], row([DEG], [INNER])), False),
        # P4: a rollback to a snapshot taken before the marker ends the variant
        ("P4 a call after a rollback to before the variant's marker is not in the variant",
         rowp(chunks([snap, M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]), roll,
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])), False),
        ("P4 control: a probe rolled back to a snapshot inside the variant is dropped, the variant goes on",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]), snap,
                      mine([wk("GAME_BOON_MODULE", INNER)]), roll, mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]),
                      OK(1)])[0], row([TICK], [TICK, DEG])), True),
        ("P4 a probe rolled back inside the variant cannot serve as the later run",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]), snap,
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), roll, OK(1)])[0], row([TICK], [TICK, DEG])), False),
        # P5: a nested failure a worker swallows is not the call's stop
        ("P5 a failure a worker swallows is no stop (the stop is the miner's last dispatch)",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, sub=[wk("GAME_BOON_MODULE", INNER, ok=False)]),
                                  wk("GAME_DEGENERETTE_MODULE", DEG)]),
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([INNER], [DEG])), False),
        # P9: a crank call inside a player call that reverts is rolled back with it
        ("P9 a crank call inside a later-reverted outside frame is no stop",
         rowp(chunks([M(1), {"to": helper, "data": g.calldata("0x22222222"), "ok": False,
                             "sub": [mine([wk("GAME_TICKET_MODULE", TICK, True, False)])]},
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])), False),
        # P10: markers only from the test contract's own frames
        ("P10 a marker emitted inside a protocol frame (an outside hook the crank calls) is ignored",
         (lambda x: [m_["variant"] for m_ in x["markers"]] == [1, 1])(chunks(
             [M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False, sub=[dict(M(2), kind="CALL")])]),
              mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[1]), True),
        ("P10 a marker from another contract outside the protocol (a test helper) is ignored",
         chunks([M(1, to=helper), mine([wk("GAME_TICKET_MODULE", TICK)])])[1]["markers"] == [], True),
        # P11: stops compare by worker, not by the calldata's gas allowance
        ("P11 two variants stopping at the same worker with different allowances are one stop point",
         len({v["stopped_at"] for v in chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, allow=1_000_000)]), OK(1),
                                                 M(2), mine([wk("GAME_TICKET_MODULE", TICK, allow=2_000_000)]),
                                                 OK(2)])[0]["variants"]}), 1),
        ("chunk evidence: a variant during which a protocol address's storage is edited (vm.store) is not matched",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      {"to": g.CHEATCODE, "data": g.calldata("store(address,bytes32,bytes32)", int(ad["GAME"], 16), 1, 2)},
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])), False),
        ("chunk evidence: sDGNRS.gameAdvance counts once, its inner mineRun's dispatches are its stops",
         rowp(chunks([M(1), {"to": "SDGNRS", "data": g.calldata("gameAdvance(uint32)", 0),
                             "sub": [mine([wk("GAME_TICKET_MODULE", TICK, True, False)])]},
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])), True),
        ("chunk evidence: the miner inlined in the Game (no module frame): the Game frame's dispatches are the stops",
         rowp(chunks([M(1), {"to": "GAME", "data": g.calldata(MINE, 0), "sub": [wk("GAME_TICKET_MODULE", TICK, True, False)]},
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])), True),
        # 6a F9: every worker a head lists must show its own resumption
        ("resumption: every worker the head lists needs its own stop and resumption (6a F9)",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres(),
              {"chunk_head_workers": {"F.w:i": [TICK, DEG]}}), False),
        ("resumption: a head without a chunk_head_workers entry fails closed",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres(), {"chunk_head_workers": {}}),
         False),
        ("resumption: a later call that progresses in no listed run worker fails",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres((DEG,))), False),
        ("resumption: a resuming call that makes no progress fails",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, False, True)]), OK(1)])[0], rres()), False),
        ("resumption: worker frames without a decodable Result (progressed, done) never resume",
         resp(chunks([M(1), mine([dict(wk("GAME_TICKET_MODULE", TICK, True, False), out="0x")]),
                      mine([dict(wk("GAME_TICKET_MODULE", TICK, True, True), out="0x")]), OK(1)])[0], rres()), False),
    ]

    # round 16 (reviewer 6b re-check R1-R5, 6a F9)
    def store_(key, slot=5, val=1):
        return {"to": g.CHEATCODE, "data": g.calldata("store(address,bytes32,bytes32)", int(ad[key], 16), slot, val)}

    def etch_(key):
        return {"to": g.CHEATCODE, "data": g.calldata("etch(address,bytes)", int(ad[key], 16), 64, 1) + "00" * 32}
    warp = {"to": g.CHEATCODE, "data": g.calldata("warp(uint256)", 999)}
    player = {"to": "COINFLIP", "data": g.calldata("deposit(uint256)", 1)}
    fx_end = g.fixture_end_frame()

    def chunks_setup(frames, setup):
        x = g.extract_evidence(g.synth_traces(ad, frames, setup=setup), ad)
        return {"variants": g.chunk_variants({"passed": True, "addresses": ad, **x}, crank, ROOT)}
    ev_r5, x_r5 = chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), player,
                          mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])
    for c_ in x_r5["calls"]:
        if c_["sel"] == S("deposit(uint256)"):
            c_["from"], c_["from_keys"] = ad["GAME"], ["GAME"]       # vm.prank(address(game))
    ev_r5p = {"variants": g.chunk_variants({"passed": True, "addresses": ad, **x_r5}, crank, ROOT)}
    stopT = mine([wk("GAME_TICKET_MODULE", TICK, True, False)])
    cases += [
        ("R1a a test-body vm.store on a protocol address before the variant's marker unmatches it",
         rowp(chunks([store_("GAME")] + two)[0], row([TICK], [TICK, DEG])), False),
        ("R1b an etch of a protocol module in Setup unmatches the variants (they ran stub code)",
         rowp(chunks_setup(two, [etch_("GAME_TICKET_MODULE")]), row([TICK], [TICK, DEG])), False),
        ("R1c a test-body etch of a protocol module before the marker unmatches the variant",
         rowp(chunks([etch_("GAME_TICKET_MODULE")] + two)[0], row([TICK], [TICK, DEG])), False),
        ("R1 control: a test-body vm.store rolled back (to a snapshot taken before it) before the marker does not",
         rowp(chunks([snap, store_("GAME"), roll] + two)[0], row([TICK], [TICK, DEG])), True),
        ("R1 control: the deploy fixture's Setup store before its rng-fixture-end marker does not",
         rowp(chunks_setup(two, [store_("GAME"), fx_end]), row([TICK], [TICK, DEG])), True),
        ("setUp seeding of a non-RNG Game slot after the fixture-end marker leaves the variant matched",
         rowp(chunks_setup(two, [fx_end, store_("GAME")]), row([TICK], [TICK, DEG])), True),
        ("setUp seeding of lootboxRngPacked (slot 24) refuses the variants (RNG machinery)",
         rowp(chunks_setup(two, [fx_end, store_("GAME", 24)]), row([TICK], [TICK, DEG])), False),
        ("setUp seeding of the RNG request day with no fixture-end marker refuses the variants",
         rowp(chunks_setup(two, [store_("GAME", 4)]), row([TICK], [TICK, DEG])), False),
        ("a mock of a protocol address in setUp (cleared) unmatches the variants",
         rowp(chunks_setup(two, [{"to": g.CHEATCODE, "data": g.calldata("mockCall(address,bytes4,bytes)", int(ad["COINFLIP"], 16),
                                                                       0, 96, 0)},
                                 {"to": g.CHEATCODE, "data": g.calldata("clearMockedCalls()")}]), row([TICK], [TICK, DEG])), False),
        ("a test-body deal of a protocol balance before the marker unmatches the variant",
         rowp(chunks([{"to": g.CHEATCODE, "data": g.calldata("deal(address,uint256)", int(ad["GAME"], 16), 5)}] + two)[0],
              row([TICK], [TICK, DEG])), False),
        ("R4 a worker stop and the later run separated by a clock move and a player call fail (another day's work)",
         rowp(chunks([M(1), stopT, warp, player, mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0],
              row([TICK], [TICK, DEG])), False),
        ("R4 a clock move alone between the worker stop and the run fails",
         rowp(chunks([M(1), stopT, warp, mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])),
         False),
        ("R4 a player call alone between the worker stop and the run fails",
         rowp(chunks([M(1), stopT, player, mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])),
         False),
        ("R4 a resumption across a clock move fails (the stop and the resumption are in different segments)",
         resp(chunks([M(1), stopT, warp, mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres()), False),
        ("R4 a `*` stop's run after an input that follows the next call fails",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), mine([wk("GAME_BOON_MODULE", INNER)]), player,
                      mine([wk("GAME_TICKET_MODULE", TICK), wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row(["*"], [DEG])), False),
        ("R5 control: an outside player call between the calls is no `*` stop",
         rowp(ev_r5, row(["*"], [DEG])), False),
        ("R5 the same call pranked as a protocol address (from GAME) is still an input: no `*` stop",
         rowp(ev_r5p, row(["*"], [DEG])), False),
        ("6a F9: a stop at a worker the run list names needs a later call that ran that worker, not another listed one",
         rowp(chunks([M(1), stopT, mine([wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])),
         False),
        ("6a F9 control: the stopped worker running again in a later call passes",
         rowp(chunks([M(1), stopT, mine([wk("GAME_TICKET_MODULE", TICK)]), OK(1)])[0], row([TICK], [TICK, DEG])), True),
        ("6a F9: a stop at a worker the run list does not name fails, whatever listed worker runs later",
         rowp(chunks(two)[0], row([TICK], [DEG, INNER])), False),
        ("6a F9: a stop at a listed worker followed only by other listed workers fails (the stopped worker must run)",
         rowp(chunks([M(1), stopT, mine([wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row([TICK], [TICK, DEG])),
         False),
        ("evidence without the quiet segment (`seg`) fails closed",
         rowp({"variants": [dict(v, calls=[{k: x for k, x in c.items() if k != "seg"} for c in v["calls"]])
                            for v in chunks(two)[0]["variants"]]}, row([TICK], [TICK, DEG])), False),
        # 6b R6 (third check item 6): a `*` run on the miner's bounty arm is met only by a call that paid
        ("the miner's bounty arm is read from the source (blocks around the Coinflip credit, the function body left out)",
         bool(arm) and all(a < b for a, b in arm) and _star_route(ARM) == "bounty" and _star_route(MF) == "any", True),
        ("6b R6: a `*` run on a bounty-arm decision, a stop in a worker, then a later mining call that paid no bounty "
         "fails", rowp(chunks(two)[0], row([TICK], ["*"], ARM)), False),
        ("6b R6 control: the same with the later mining call's miner frame paying the bounty passes",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK), pay]), OK(1)])[0], row([TICK], ["*"], ARM)), True),
        ("6b R6: a payment made by a worker frame (not the miner frame itself) is no bounty paid",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, sub=[pay])]), OK(1)])[0], row([TICK], ["*"], ARM)), False),
        ("6b R6: a failed payment call is no bounty paid",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK), dict(pay, ok=False)]), OK(1)])[0], row([TICK], ["*"], ARM)),
         False),
        ("6b R6: a miner's own (`*`) stop on a bounty-arm decision followed by a mining call that paid nothing fails",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), mine([wk("GAME_TICKET_MODULE", TICK),
                      wk("GAME_DEGENERETTE_MODULE", DEG)]), OK(1)])[0], row(["*"], ["*"], ARM)), False),
        ("6b R6 control: the miner's own stop followed by a mining call that paid passes",
         rowp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK)]), mine([wk("GAME_TICKET_MODULE", TICK),
                      wk("GAME_DEGENERETTE_MODULE", DEG), pay]), OK(1)])[0], row(["*"], ["*"], ARM)), True),
        ("6b R6: a resumption on a bounty-arm decision with run `*` and no payment fails",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True)]), OK(1)])[0], rres(("*",), ARM)), False),
        ("6b R6 control: the resumption with the resuming call paying passes",
         resp(chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                      mine([wk("GAME_TICKET_MODULE", TICK, True, True), pay]), OK(1)])[0], rres(("*",), ARM)), True),
        ("evidence without the `bounty_paid` flag (an older reader) fails closed on a bounty-arm decision",
         rowp({"variants": [dict(v, calls=[{k: x for k, x in c.items() if k != "bounty_paid"} for c in v["calls"]])
                            for v in chunks([M(1), mine([wk("GAME_TICKET_MODULE", TICK, True, False)]),
                                             mine([wk("GAME_TICKET_MODULE", TICK), pay]), OK(1)])[0]["variants"]]},
              row([TICK], ["*"], ARM)), False),
        # 6a third check: a stop at a worker the run list does not name passes only through a `*` entry the
        # miner's own frame meets
        ("6a: a stop at an unlisted worker with run `*` on a decision outside the miner's dispatch function fails "
         "(the `*` entry proves nothing there)",
         rowp(chunks(two)[0], row([TICK], ["*", DEG], {"function": "GameMiner._minerRewardTerms(uint256)",
                                                       "file": MINEFLIP_FN[0], "line": 59})), False),
        ("6a: a `*` run list on a decision with no function or line fails closed",
         rowp(chunks(two)[0], {"id": "d", "chunk_stop_workers": [TICK], "chunk_run_workers": ["*"]}), False),
        ("6a: a `*` run on a decision of the miner's file but another function's line fails",
         rowp(chunks(two)[0], row([TICK], ["*"], dict(MF, function="GameMiner._minerActivity(address)"))), False),
    ]

    # 6b #5: the bounty role holds only in the miner or the Coinflip credit's closure, as an amount
    class _G:
        root, dec, f = ROOT, {}, {"decisions": []}
    gq = _G()
    lab = "GameMiner._mineFlip:unpaidAttemptGas"
    roles = {lab: "bounty"}
    store = {"id": "s", "kind": "store", "level": "W", "chunk_miner_roles": roles, "amount_sink": True,
             "containers": ["COINFLIP.flipStake"]}
    cf = "CoinflipCore._addFlipStake(uint32,uint256,uint256,bool)"
    in_credit = cf.split("(")[0] in writer_closure_q(ROOT, BOUNTY_CREDIT) if (ROOT / "contracts").is_dir() else False
    cases += [
        ("bounty role on an amount store in the miner passes",
         miner_held_problem({}, gq, dict(store, function="GameMiner._mineFlip(uint32)"), [lab]) is None, True),
        ("bounty role on an amount store in the Coinflip credit's closure passes (CoinflipCore._addFlipStake is in it)",
         in_credit and miner_held_problem({}, gq, dict(store, function=cf), [lab]) is None, True),
        ("bounty role on a decision outside the miner and the credit fails (6b #5)",
         miner_held_problem({}, gq, dict(store, function="F.flag()"), [lab]) is None, False),
        ("bounty role on a W branch in the credit's closure fails (a threshold the word is measured against)",
         miner_held_problem({}, gq, dict(store, function=cf, kind="branch"), [lab]) is None, False),
        ("bounty role on an index (a key) in the miner fails",
         miner_held_problem({}, gq, dict(store, function="GameMiner._mineFlip(uint32)", kind="index"), [lab]) is None, False),
        ("bounty role on a store without a reviewed amount_sink fails",
         miner_held_problem({}, gq, dict(store, function="GameMiner._mineFlip(uint32)", amount_sink="unknown"), [lab]) is None,
         False),
        ("loop-bound role needs no amount (the loop counter against a constant)",
         miner_held_problem({}, gq, dict(store, function="F.flag()", kind="branch",
                                         chunk_miner_roles={lab: "loop-bound"}), [lab]) is None, True),
    ]
    ok = True
    for label, got, want in cases:
        hit = got == want
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        ok = ok and hit
    CREDIT_FIELDS = saved
    return ok


def _account_key_self_test():
    """ACCOUNT-KEY on the home function per profile, whole-calldata forwards, and the shapes that
    must not authorize; RULED-GIFT's pinned GNRUS donate form."""
    global WITNESS_EVIDENCE
    from types import SimpleNamespace
    ok = True
    saved_ev = WITNESS_EVIDENCE
    rid = ("    function _rid(uint32 id) internal view returns (uint32) {\n        if (id == 0) return _walletIdOf(msg.sender);\n"
           "        (, , bool authorized) = _account(id, msg.sender);\n        if (!authorized) revert NotApproved();\n        return id;\n    }\n")
    fwd = lambda nm, tail="if (!ok) _bubble(data);", k="MOD": (
        f"    function {nm}(uint32, uint256) external payable {{\n"
        f"        (bool ok, bytes memory data) = ContractAddresses.{k}.delegatecall(msg.data);\n        {tail}\n    }}\n")
    src = {
        "S.sol": "contract DegenerusGameStorage {\n"
                 "    function _account(uint32 id, address caller) internal view returns (address k, address p, bool a) { }\n"
                 "    function _accountKeys(uint32 id) internal view returns (address k, address p) { }\n}\n",
        "M.sol": "contract Mod is DegenerusGameStorage {\n" + "".join(
            f"    function {n}(uint32 id, uint256 q) external {{ id = _rid(id); }}\n"
            for n in ("buy", "nochk", "asmc", "condh", "lc", "cd", "selfy")) +
            "    function nobuy(uint32 id, uint256 q) external { q = id; }\n" + rid + "}\n",
        "H.sol": "contract HomeBase is DegenerusGameStorage {\n"
                 "    function _hook(uint32 id) internal virtual { id = _rid(id); }\n"
                 "    function _hook2(uint32 id) internal virtual { id = id; }\n" + rid + "}\n"
                 "contract Peer {\n    function rid2(uint32 id) external returns (uint32) { return id; }\n}\n"
                 "contract Home is HomeBase {\n" + fwd("buy") + fwd("nobuy") + fwd("nochk", "ok = ok;") +
                 fwd("asmc", "if (!ok) { assembly { if returndatasize() { revert(0, 0) } } }") +
                 fwd("condh", "if (!ok) _maybe(data);") + fwd("selfy", k="MODS") +
                 "    function lc(uint32, uint256) external { _delegateLifecycle(); }\n"
                 "    function cd(uint32, uint256) external { _componentDelegate(ContractAddresses.MOD, msg.data); }\n"
                 "    function tryck(uint32 id) external {\n        try this.check(id) {} catch {}\n    }\n"
                 "    function check(uint32 id) external view { id = _rid(id); }\n"
                 "    function oth(uint32 id) external {\n        id = peer.rid2(id);\n    }\n"
                 "    function rid2(uint32 id) internal view returns (uint32) { return _rid(id); }\n"
                 "    function direct(uint32 id) external {\n        id = _rid(id);\n    }\n"
                 "    function ovr(uint32 id) external {\n        _hook(id);\n    }\n"
                 "    function ovr2(uint32 id) external {\n        _hook2(id);\n    }\n"
                 "    function _hook(uint32 id) internal override { id = id; }\n"
                 "    function _hook2(uint32 id) internal override { id = _rid(id); }\n"
                 "    function _bubble(bytes memory data) private pure {\n        if (data.length == 0) revert EmptyRevert();\n"
                 "        assembly (\"memory-safe\") { revert(add(data, 32), mload(data)) }\n    }\n"
                 "    function _maybe(bytes memory data) private pure {\n        if (data.length > 0) revert E();\n    }\n"
                 "    function _componentDelegate(address target, bytes memory payload) internal returns (bytes memory data) {\n"
                 "        bool ok;\n        (ok, data) = target.delegatecall(payload);\n        if (!ok) {\n"
                 "            if (data.length == 0) revert EmptyRevert();\n"
                 "            assembly (\"memory-safe\") { revert(add(data, 32), mload(data)) }\n        }\n    }\n"
                 "    function _delegateLifecycle() internal {\n        address target = ContractAddresses.MOD;\n"
                 "        assembly (\"memory-safe\") {\n            let data := mload(0x40)\n            calldatacopy(data, 0, calldatasize())\n"
                 "            let ok := delegatecall(gas(), target, data, calldatasize(), 0, 0)\n"
                 "            returndatacopy(data, 0, returndatasize())\n            if iszero(ok) { revert(data, returndatasize()) }\n"
                 "            return(data, returndatasize())\n        }\n    }\n"
                 "    Peer private constant peer = Peer(ContractAddresses.PEER);\n}\n"
                 "contract Fake {\n    function _account(uint32 id, address caller) internal view returns (address k, address p, bool a) { a = true; }\n}\n"
                 "contract Home2 is Fake {\n    function fk(uint32 id) external {\n        (, , bool authorized) = _account(id, msg.sender);\n"
                 "        if (!authorized) revert NotApproved();\n    }\n}\n",
        "P.sol": "contract GamePurchase is DegenerusGameStorage {\n    uint32 private constant GNRUS_WALLET_ID = 3;\n"
                 "    uint32 private constant OTHER_ID = 4;\n"
                 "    function purchaseOrderFor(uint32 id, uint256 a, uint256 b, bytes32 c, MintPaymentKind k, bool f) external {\n"
                 "        _purchase(id, a);\n    }\n"
                 "    function _purchase(uint32 buyerId, uint256 q) internal {\n        if (buyerId == GNRUS_WALLET_ID) {\n"
                 "            q = 1;\n        } else {\n            buyerId = _rid(buyerId);\n        }\n        _purchaseForAccount(buyerId, q);\n"
                 "        _onlyPurchase(buyerId);\n    }\n"
                 "    function _onlyPurchase(uint32 buyerId) internal { buyerId = 2; }\n"
                 "    function _purchaseForAccount(uint32 buyerId, uint256 q) internal { q = buyerId; }\n"
                 "    function _other(uint32 buyerId) internal { buyerId = 1; }\n" + rid + "}\n"
                 "contract DegenerusGameFoilUserModule is GamePurchase {\n"
                 "    function purchaseWithFoil(uint32 id, uint256 q) external { _purchaseForAccount(_rid(id), q); }\n}\n",
    }
    rows = lambda extra: json.dumps([{"key": "HOME", "contract": "Home", "aliases": ["HOME"]},
                                     {"key": "HOME2", "contract": "Home2", "aliases": ["HOME2"]},
                                     {"key": "GAME", "contract": "GamePurchase", "aliases": ["GAME"]}] + extra)
    profs = ("export const PROFILES = {\"eip170\": " + rows([{"key": "MOD", "contract": "Mod", "aliases": ["MOD", "MODS"]}])
             + ", \"glamsterdam\": " + rows([{"key": "MOD", "contract": "Mod", "aliases": ["MOD"]},
                                             {"key": "HOME", "contract": "Home", "aliases": ["MODS"]}]) + "};\n")
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        _ci_pin(root)
        (root / "contracts").mkdir()
        (root / "scripts/lib").mkdir(parents=True)
        (root / "scripts/lib/deploymentProfiles.js").write_text(profs)
        for n_, t_ in src.items():
            (root / "contracts" / n_).write_text(t_)
        (root / "test").mkdir()
        (root / "test/g.t.sol").write_text("contract G {\n    function test_gnrus() public {\n"
                                           "        game.purchaseOrderFor(3, 1, 0, bytes32(0), MintPaymentKind.DirectEth, false);\n    }\n"
                                           "    function test_none() public { }\n}\n")
        did = "a.sol::GamePurchase._onlyPurchase(uint32)::branch::q"
        shared = "a.sol::GamePurchase._purchaseForAccount(uint32,uint256)::branch::q"
        g = SimpleNamespace(root=root, dec={"d": {"id": "d", "kind": "branch", "level": "Q", "selector_inputs": []},
                                            did: {"id": did, "kind": "branch", "level": "Q",
                                                  "function": "GamePurchase._onlyPurchase(uint32)"},
                                            shared: {"id": shared, "kind": "branch", "level": "Q",
                                                     "function": "GamePurchase._purchaseForAccount(uint32,uint256)"},
                                            "o": {"id": "o", "kind": "branch", "level": "Q",
                                                  "function": "GamePurchase._other(uint32)"}})
        facts = {"inputs": {}}

        def ak(entry, fn, v=None, w=None):
            v = v or f"CALLDATA:{entry}##p0"
            return account_key_problem(g, {"witness": f"fn:{fn};param:id"}, "d", v, w or entry)
        PO = "GAME.purchaseOrderFor(uint32,uint256,uint256,bytes32,MintPaymentKind,bool)"

        def gift(dd=did, test="test/g.t.sol::test_gnrus", v=f"CALLDATA:{PO}#id"):
            return gnrus_gift_problem(facts, g, {"form": "gnrus", "test": test}, dd, v, PO)
        gnrus_refs = ["test/g.t.sol::test_gnrus", "test/g.t.sol::test_none"]
        WITNESS_EVIDENCE = rng_gates.synthetic_evidence(root, gnrus_refs, [PO], _enum_names(root))
        ev_ok = WITNESS_EVIDENCE
        WITNESS_EVIDENCE = None
        no_ev = gift()
        WITNESS_EVIDENCE = ev_ok
        cases = [
            ("account key: a whole-calldata forward with a checked flag to an authorizing module passes",
             ak("HOME.buy(uint32,uint256)", "Mod.buy") is None),
            ("account key: a whole-calldata forward to a module that does not authorize fails",
             ak("HOME.nobuy(uint32,uint256)", "Mod.nobuy") is not None),
            ("account key: a whole-calldata forward whose flag is never checked fails",
             ak("HOME.nochk(uint32,uint256)", "Mod.nochk") is not None),
            ("account key: a flag check that reverts only inside an assembly `if` fails",
             ak("HOME.asmc(uint32,uint256)", "Mod.asmc") is not None),
            ("account key: a flag check through a conditionally reverting helper fails",
             ak("HOME.condh(uint32,uint256)", "Mod.condh") is not None),
            ("account key: the assembly lifecycle forward (calldatacopy, delegatecall, revert on failure) passes",
             ak("HOME.lc(uint32,uint256)", "Mod.lc") is None),
            ("account key: _componentDelegate(K, msg.data) with a reverting flag check passes",
             ak("HOME.cd(uint32,uint256)", "Mod.cd") is None),
            ("account key: a forward to a key one profile aliases to the home contract itself fails",
             ak("HOME.selfy(uint32,uint256)", "Mod.selfy") is not None),
            ("account key: naming the home when every profile forwards to the module fails",
             ak("HOME.buy(uint32,uint256)", "Home.buy") is not None),
            ("account key: the home function authorizing directly passes",
             ak("HOME.direct(uint32)", "Home.direct", v="CALLDATA:HOME.direct(uint32)#id") is None),
            ("account key: `try this.check(id) {} catch {}` does not authorize",
             ak("HOME.tryck(uint32)", "Home.tryck", v="CALLDATA:HOME.tryck(uint32)#id") is not None),
            ("account key: a resolver called on another contract's receiver does not resolve in the caller's chain",
             ak("HOME.oth(uint32)", "Home.oth", v="CALLDATA:HOME.oth(uint32)#id") is not None),
            ("account key: a virtual hook the deployed contract overrides without authorizing fails",
             ak("HOME.ovr(uint32)", "Home.ovr", v="CALLDATA:HOME.ovr(uint32)#id") is not None),
            ("account key: a virtual hook the deployed contract overrides with an authorization passes",
             ak("HOME.ovr2(uint32)", "Home.ovr2", v="CALLDATA:HOME.ovr2(uint32)#id") is None),
            ("account key: a same-named base resolver of another contract does not authorize",
             ak("HOME2.fk(uint32)", "Home2.fk", v="CALLDATA:HOME2.fk(uint32)#id") is not None),
            ("account key: another entry's calldata on this writer fails",
             ak("HOME.direct(uint32)", "Home.direct", v="CALLDATA:HOME.direct(uint32)#id", w="HOME.buy(uint32,uint256)") is not None),
            ("account key: the GNRUS donate branch is no ACCOUNT-KEY authorization",
             account_key_problem(g, {"witness": "fn:GamePurchase.purchaseOrderFor;param:id"}, "d",
                                 f"CALLDATA:{PO}#id", PO) is not None),
            ("gift (GNRUS donate form): the pinned buyer id on a decision past the donate branch passes", gift() is None),
            ("gift (GNRUS donate form): a decision outside _purchase's closure fails", gift(dd="o") is not None),
            ("gift (GNRUS donate form): a decision the entry's foil arm also runs fails", gift(dd=shared) is not None),
            ("gift (GNRUS donate form): a witness that never buys fails", gift(test="test/g.t.sol::test_none") is not None),
            ("gift (GNRUS donate form): another parameter of the entry fails", gift(v=f"CALLDATA:{PO}#a") is not None),
            ("gift (GNRUS donate form): a witness without execution evidence fails",
             no_ev is not None and "execution evidence" in no_ev),
        ]
        (root / "contracts/P.sol").write_text(src["P.sol"].replace("buyerId == GNRUS_WALLET_ID", "buyerId == OTHER_ID"))
        # fresh evidence for the edited sources, so the case below fails on the branch alone
        WITNESS_EVIDENCE = rng_gates.synthetic_evidence(root, gnrus_refs, [PO], _enum_names(root))
        for k_ in [k_ for k_ in list(_SRC) if k_ == str(root)]:
            _SRC.pop(k_)
        for cache in (_MODEL, _CHAIN, _KIDS, _AUTH, _WCLOS):
            for k_ in [k_ for k_ in list(cache) if str(root) in str(k_)]:
                cache.pop(k_)
        _AUTH.clear()
        cases.append(("gift (GNRUS donate form): a branch on another constant fails", gift() is not None))
    WITNESS_EVIDENCE = saved_ev
    for label, hit in cases:
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        ok = ok and hit
    return ok


def _source_checks_self_test(admin_src):
    """Dead-branch line containment and constants by value, const-arm writes, the wallet table's
    extsload reader by use, the stall guard's nesting and reassignment, signature-string dispatch,
    and the review pins of windows and key roles."""
    from types import SimpleNamespace
    ok = True
    cases = []
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        (root / "contracts/libraries").mkdir(parents=True)
        (root / "contracts/K.sol").write_text(
            "contract K {\n    uint8 private constant MODE_A = 1;\n    uint8 private constant MODE_B = 1;\n"
            "    uint8 private constant MODE_C = 2;\n"
            "    function _one(uint256 a, bool p) internal {\n        if (p) { a = 1; } else { a = 2; }\n        a = 3;\n    }\n"
            "    function one() external { _one(1, false); }\n"
            "    function _md(uint256 a, uint8 m) internal {\n        if (m == MODE_B) {\n            a = 5;\n        }\n    }\n"
            "    function md() external { _md(1, MODE_A); }\n"
            "    function _mc(uint256 a, uint8 m) internal {\n        if (m == MODE_C) {\n            a = 6;\n        }\n    }\n"
            "    function mc() external { _mc(1, MODE_A); }\n"
            "    function _ca(uint256 s) private returns (uint32 w) {\n        if (s != 0) {\n            w = _pick(s);\n        }\n"
            "        w %= 3;\n    }\n"
            "    function _cb(uint256 s) private returns (uint32 w) {\n        if (s != 0) {\n            w = _pick(s);\n        }\n"
            "        assembly { w := s }\n    }\n"
            "    function _cc(uint256 s) private returns (uint32 w) {\n        if (s != 0) {\n            w = _pick(s);\n        }\n"
            "        w++;\n    }\n"
            "    function _cd(uint256 s) private returns (uint32 w) {\n        if (s != 0) {\n            w = _pick(s);\n        }\n"
            "        w = 0;\n    }\n"
            "    function _lit(uint256 a) internal { a = 1; }\n    function l1() external { _lit(1); }\n"
            "    function _lit2(uint256 a) internal { a = 1; }\n    function l2() external { _lit2(1); }\n"
            "    function l3() external { (bool ok, ) = address(this).call(abi.encodeWithSignature(\"_lit2(uint256)\", 7)); }\n}\n")
        (root / "contracts/A.sol").write_text(
            "contract DegenerusAffiliate {\n    function code(bytes32 c) external view returns (uint256) {\n"
            "        if (uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) <= uint256(c)) return 0;\n        return 1;\n    }\n"
            "    function other(bytes32 c) external view returns (uint256) {\n"
            "        return uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) % uint256(c);\n    }\n}\n"
            "contract Elsewhere {\n    function code(bytes32 c) external view returns (uint256) {\n"
            "        if (uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) <= uint256(c)) return 0;\n    }\n}\n")
        k_ = (root / "contracts/K.sol").read_text().split("\n")
        ln = lambda t: next(i + 1 for i, x in enumerate(k_) if t in x)
        f1, fm, fc = resolve_fn(root, "K._one"), resolve_fn(root, "K._md"), resolve_fn(root, "K._mc")
        cases += [
            ("dead branch: a live arm on the same line as the dead arm is not dead",
             dead_block_problem(root, f1, "p", "false", ln("if (p) { a = 1; }")) is not None),
            ("dead branch: two constant names of one value compare equal (the block is live)",
             dead_block_problem(root, fm, "m", "MODE_A", ln("a = 5;")) is not None),
            ("dead branch: constants of different values make the block dead",
             dead_block_problem(root, fc, "m", "MODE_A", ln("a = 6;")) is None),
            ("dead branch: a name whose value is unknown decides nothing",
             _eval_cond("m==MODE_X", "m", "MODE_Y", root) is None),
            ("const-arm: a compound `%=` definition outside the arm fails", const_arm_ok(root, "K._ca", "w") is not None),
            ("const-arm: an assembly `:=` definition fails", const_arm_ok(root, "K._cb", "w") is not None),
            ("const-arm: an increment outside the arm fails", const_arm_ok(root, "K._cc", "w") is not None),
            ("const-arm: one gated arm and a literal default passes", const_arm_ok(root, "K._cd", "w") is None),
            ("literal-arg: a function never named in a signature string has complete call sites",
             _sites_complete(root, resolve_fn(root, "K._lit")) is None),
            ("literal-arg: a call by a signature string makes the call sites incomplete",
             _sites_complete(root, resolve_fn(root, "K._lit2")) is not None),
        ]
        ext = lambda body: (lambda r_: ((r_ / "contracts").mkdir(parents=True), (r_ / "contracts/A.sol").write_text(body),
                                        registry_extsload_use_ok(r_))[2])(root / f"ex{abs(hash(body)) % 10 ** 8}")
        good = ("contract DegenerusAffiliate {\n    function code(bytes32 c) external view returns (uint256) {\n"
                "        if (uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) <= uint256(c)) return 0;\n"
                "        return 1;\n    }\n}\n")
        cases += [
            ("registry: the Affiliate's `<=` code checks are the only extsload of the table length: passes", ext(good)),
            ("registry: an Affiliate use of the extsload'd length other than `<=` fails",
             not ext(good.replace("<= uint256(c)) return 0;", "<= uint256(c)) return 0;\n"
                                  "        uint256 m = uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) % 7;"))),
            ("registry: the length read through extsload in another contract fails",
             not ext(good + "contract Elsewhere {\n    function f(bytes32 c) external view returns (uint256) {\n"
                     "        if (uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) <= uint256(c)) return 0;\n    }\n}\n")),
            ("registry: the Affiliate comparing the length with `<` fails", not ext(good.replace(") <= uint256(c)", ") < uint256(c)"))),
        ]
        for label, old_, new_, want in [
                ("stall guard: the guards at the top level of propose and vote pass", "", "", True),
                ("stall guard: the propose guards nested under another condition fail",
                 "        if (ownerPath) {", "        if (k != 0) {\n        if (ownerPath) {", False),
                ("stall guard: the stall reassigned after the guards fail",
                 "        proposalId = ++proposalCount;", "        stall = 0;\n        proposalId = ++proposalCount;", False),
                ("stall guard: lastVrf reassigned in vote fails",
                 "        _tally(proposalId);", "        lastVrf = 0;\n        _tally(proposalId);", False)]:
            r2 = root / f"st{abs(hash(label)) % 10 ** 8}"
            (r2 / "contracts").mkdir(parents=True)
            src_ = admin_src.replace(old_, new_) if old_ else admin_src
            if "nested" in label:
                src_ = src_.replace("        proposalId = ++proposalCount;", "        }\n        proposalId = ++proposalCount;")
            (r2 / "contracts/Admin.sol").write_text(src_)
            cases.append((label, (swap_stall_problem(r2) is None) == want))
    # review pins: windows and key roles
    dd = {"id": "x", "level": "W", "kind": "index", "function": "F.x()", "inputs": ["G.a", "G.k"], "windows": ["LOCK_ON"],
          "selector_inputs": ["G.k"], "mixed_inputs": []}
    pinned = {"pin": pin_of(dd), "reviewed": "="}
    cases += [
        ("review pin: an unchanged decision keeps its marks", pin_state(pinned, dd) == "ok"),
        ("review pin: a new window drifts the pin", pin_state(pinned, dict(dd, windows=["LOCK_ON", "LOCK_OFF"])) == "drift"),
        ("review pin: an input that starts choosing the key drifts the pin",
         pin_state(pinned, dict(dd, selector_inputs=["G.k", "G.a"])) == "drift"),
        ("review pin: a pin --write left unreviewed is not adopted", pin_state({"pin": "pin:unreviewed-" + pin_of(dd)[4:]}, dd)
         == "unreviewed"),
    ]
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        facts = {"decisions": [dd], "inputs": {"G.a": {"player": ["GAME.w()"]}, "G.k": {"player": ["GAME.w()"]}},
                 "sources": [], "other_entropy": [], "entropy_storage": [], "selection_storage": [], "entries": [],
                 "writer_complete": {}, "requests": {}}
        mf = root / "m.tsv"
        mf.write_text(HEADER + f"D\tx\tW\tG.a G.k\t-\t\t=\t{pin_of(dd)}\nR\tUNSURE\tx\tG.a\tGAME.w()\t\tx\n")
        f2 = dict(facts, decisions=[dict(dd, windows=["LOCK_OFF"])])
        fails, _ = check(f2, mf, root, quiet=True)
        cases.append(("review pin: a decision whose windows changed fails I-07 and its marks stop counting",
                      any(f_["code"] == "I-07" and "windows" in f_["text"] for f_ in fails)
                      and any(f_["code"] == "I-10" and "no class" in f_["text"] for f_ in fails)))
        write(f2, mf)
        got = parse(mf)["D"]["x"]
        cases.append(("review pin: --write drops the marks of a drifted decision", got["reviewed"] == "-"))
        mf.write_text(HEADER + "D\tx\tW\tG.a G.k\t-\t\t=\nR\tUNSURE\tx\tG.a\tGAME.w()\t\tx\n")
        fails, _ = check(facts, mf, root, quiet=True)
        cases.append(("review pin: marks without an adopted pin fail the gate (I-07)",
                      any(f_["code"] == "I-07" and "no adopted pin" in f_["text"] for f_ in fails)))
        write(facts, mf)
        cases.append(("review pin: --write keeps the marks of an unpinned line under an unreviewed pin",
                      parse(mf)["D"]["x"]["reviewed"] == "=" and parse(mf)["D"]["x"]["pin"].startswith("pin:unreviewed-")))
        n_ = adopt_pins(facts, mf)
        fails, _ = check(facts, mf, root, quiet=True)
        cases.append(("review pin: --pin adopts the live pin after review",
                      n_ == 1 and not any(f_["code"] == "I-07" for f_ in fails)))
    for label, hit in cases:
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        ok = ok and hit
    return ok


def _witness_leg_self_test():
    """The witness leg's verdict: a compile failure or an unfinished batch is an ERROR, a broken
    base-passing witness is RED, slot-hardcoded witnesses do not count under a layout shift."""
    ok = True
    totals = "Ran 3 test suites in 1.2s (3.0s CPU time): 5 tests passed, 0 failed, 0 skipped (5 total tests)"
    base = {"test/a.t.sol::test_x": True, "test/b.t.sol::test_y": True, "test/c.t.sol::test_z": False}
    with tempfile.TemporaryDirectory() as d:
        root = Path(d)
        (root / "test/utils").mkdir(parents=True)
        (root / "test/utils/Slots.sol").write_text("library Slots { function f() internal { vm.load(a, b); } }\n")
        (root / "test/a.t.sol").write_text('import {Slots} from "./utils/Slots.sol";\ncontract A { }\n')
        (root / "test/b.t.sol").write_text('import "./utils/None.sol";\ncontract B { // vm.store(x, y)\n }\n')
        cases = [
            ("witness leg: a broken base-passing witness is RED",
             witness_verdict(base, {"test/a.t.sol::test_x": False, "test/b.t.sol::test_y": True}, None)[0] == "RED"),
            ("witness leg: a witness that did not run is RED",
             witness_verdict(base, {"test/b.t.sol::test_y": True}, None)[0] == "RED"),
            ("witness leg: a witness failing on the base too does not make a bug red",
             witness_verdict(base, {"test/a.t.sol::test_x": True, "test/b.t.sol::test_y": True}, None)[0] == "NOT RED"),
            ("witness leg: a tree that fails to compile is an ERROR, not RED",
             witness_verdict(base, {}, witness_run_error([("runner", ""), ("b1.log", "Compiler run failed:\nError (7576): x")]))[0]
             == "ERROR"),
            ("witness leg: a batch without Forge totals is an ERROR",
             witness_run_error([("runner", ""), ("b1.log", totals), ("b2.log", "solc exited with signal 9")]) is not None),
            ("witness leg: a run with no batch log is an ERROR", witness_run_error([("runner", "running")]) is not None),
            ("witness leg: a clean run is judged", witness_run_error([("runner", ""), ("b1.log", totals)]) is None),
            ("witness leg: a failing test's logged `Error:` line is no compile failure",
             witness_run_error([("runner", ""), ("b1.log", "[FAIL] test_x()\n  Error: a == b not satisfied\n" + totals)]) is None),
            ("witness leg: a witness importing a slot reader hard-codes slots", slot_hardcoded(root, "test/a.t.sol")),
            ("witness leg: a slot call inside a comment does not count", not slot_hardcoded(root, "test/b.t.sol")),
            ("witness leg: an added state variable shifts the layout",
             shifts_layout([("x.sol", "    }\n", "    }\n    uint32 internal mutantA; uint32 internal mutantB;\n")])),
            ("witness leg: an added constant or function does not shift the layout",
             not shifts_layout([("x.sol", "    }\n", "    }\n    uint256 internal constant K = 1;\n"
                                 "    function f() external { uint256 internal_x; }\n")])),
            ("witness leg: under a layout shift a slot-hardcoded break is excluded (not RED alone)",
             witness_verdict(base, {"test/a.t.sol::test_x": False, "test/b.t.sol::test_y": True}, None,
                             ["test/a.t.sol::test_x"])[:2] == ("NOT RED", [])),
            ("witness leg: W1 is a witness bug the leg must turn red", any(m_ == "W1" for m_, *_ in WITNESS_MUTANTS)),
        ]
        import rng_mutants as rm_
        (root / "M1").mkdir()
        try:
            rm_.gates(root / "M1" / "facts.json", root / "M1", "pass1", False)
            refused = False
        except SystemExit:
            refused = True
        cases.append(("gate leg: a mutant without its own tree's gate scripts is refused (never this checkout's)", refused))
        cases.append(("gate leg: the mutant tree carries scripts/ and test/",
                      "scripts" in rm_.COPY and "test" in rm_.COPY + rm_.LINK and "scripts/layout/golden" not in rm_.COPY))
    for label, hit in cases:
        print(f"{GREEN + 'PASS' if hit else RED + 'FAIL'}{NC} self-test: {label}")
        ok = ok and hit
    return ok


# seeded bugs that only a witness test can catch (the facts do not change): the witness campaign
# runs them with every seeded bug of scripts/lib/rng_mutants.py
WITNESS_MUTANTS = [
    ("W1", "the flip stake target day is the day being drawn (stakes after the request land on its key)",
     [("contracts/modules/CoinflipCore.sol", "        return requestedDailyIdx + 1;\n", "        return requestedDailyIdx;\n")],
     ["coinflipStakeRing"]),
]


_STATE_DECL = re.compile(r"\b(?:internal|private|public)\s+(?!(?:constant|immutable|override|view|pure|returns|virtual|"
                         r"payable|external)\b)\w+\s*[;=]")


def shifts_layout(edits):
    """A seeded bug that adds or removes a state variable declaration (a visibility keyword and a
    name, never a constant or immutable): storage slots after it move."""
    return any(len(_STATE_DECL.findall(_strip_comments(new))) != len(_STATE_DECL.findall(_strip_comments(old)))
               for _rel, old, new in edits)


def slot_hardcoded(root: Path, rel: str, _seen=None):
    """The witness source, or a test/ source it imports (transitively), reads or writes raw storage
    slots (vm.load / vm.store): a storage layout shift can break it without any selection changing."""
    seen = _seen if _seen is not None else set()
    p = (Path(root) / rel).resolve()
    if p in seen or not p.is_file():
        return False
    seen.add(p)
    text = _strip_comments(p.read_text(errors="replace"))
    if re.search(r"\bvm\s*\.\s*(?:load|store)\s*\(", text):
        return True
    raw = p.read_text(errors="replace")
    for m_ in re.finditer(r'\bimport\s+(?:[^"\';]*?\bfrom\s+)?["\']([^"\']+)["\']', raw):
        imp = m_.group(1)
        cand = (p.parent / imp) if imp.startswith(".") else (Path(root) / imp)
        try:
            r2 = cand.resolve().relative_to(Path(root).resolve())
        except ValueError:
            continue
        if r2.parts and r2.parts[0] == "test" and slot_hardcoded(root, str(r2), seen):
            return True
    return False


_FORGE_TOTALS = re.compile(r"Ran \d+ test suites? in .*?: \d+ tests? passed, \d+ failed, \d+ skipped")


def witness_run_error(log_texts):
    """Why a witness run cannot be judged, or None: a compile failure, or a batch that ended without
    Forge's final totals (killed, out of memory). Such a run is an ERROR, never a RED."""
    batches = [(name, t) for name, t in log_texts if name != "runner"]
    for name, t in log_texts:
        if re.search(r"Compiler run failed|^Error \(\d+\):", t, re.M):
            return f"compile failure ({name})"
    if not batches:
        return "no Forge batch log (the runner did not run the witnesses)"
    for name, t in batches:
        if not _FORGE_TOTALS.search(t):
            return f"batch {name} ended without Forge totals"
    return None


def witness_verdict(base, got, err, excluded=()):
    """(status, broken witnesses, excluded ones): ERROR when the run cannot be judged, RED when a
    witness that passes on the unmodified tree fails or does not run (`excluded` witnesses, which
    hard-code slots under a layout-shifting bug, do not count), else NOT RED."""
    if err:
        return "ERROR", [], []
    broke = sorted(k for k, x in base.items() if x and not got.get(k, False))
    kept = [k for k in broke if k not in set(excluded)]
    return ("RED" if kept else "NOT RED"), kept, sorted(set(broke) - set(kept))


def _tree_digest(root: Path, manifest: Path):
    """Digest of what a witness run depends on: contracts/, test/, scripts/, the build settings and
    the manifest naming the witnesses (BASE is reused only while this is unchanged)."""
    h = hashlib.sha256()
    files = []
    for d in ("contracts", "test", "scripts"):
        files += [p for p in sorted((root / d).rglob("*")) if p.is_file()
                  and not set(p.relative_to(root).parts) & {"__pycache__", ".audit-test-logs"}]
    files += [root / x for x in ("foundry.toml", "remappings.txt", "package.json", "Makefile") if (root / x).is_file()]
    for p in files + [manifest]:
        h.update(str(p.relative_to(root) if p.is_relative_to(root) else p).encode() + b"\0")
        h.update(hashlib.sha256(p.read_bytes()).digest())
    return h.hexdigest()


def witness_campaign(work: Path, only=None):
    """The witness leg of the seeded-bug campaign (slow: every tree compiles every witness source
    via IR). For the unmodified tree and each seeded bug, run scripts/run-rng-witness-tests.py on
    the tree with the checked-in manifest's witnesses. A bug is RED when a witness that passes on
    the unmodified tree fails or does not run; a tree that fails to compile, or a batch without
    Forge's totals, is an ERROR (never RED). Under a bug that shifts the storage layout, witnesses
    that hard-code slots (vm.load / vm.store, in their source or a test/ source it imports) are
    excluded from its verdict, with that reason. BASE is reused from an earlier run only while the
    digest of contracts/, test/, scripts/ and the manifest is unchanged. Exit 1 unless every
    WITNESS_MUTANTS bug run is RED, BASE ran cleanly and no tree is an ERROR. Trees build under the
    heavy lock (RNG_HEAVY_LOCK) in their own systemd scopes. Writes <work>/witness-summary.json."""
    import os
    import shutil
    import subprocess
    import rng_mutants as rm
    work = Path(work).resolve()
    work.mkdir(parents=True, exist_ok=True)
    sfile = work / "witness-summary.json"
    summary = json.loads(sfile.read_text()) if sfile.is_file() else {}
    manifest = ROOT / "scripts" / "rng-input-manifest.tsv"
    digest = _tree_digest(ROOT, manifest)

    def run(mid, edits):
        tree = rm.prepare(work, mid, edits)
        if (tree / "test").is_symlink():
            (tree / "test").unlink()
        shutil.copytree(ROOT / "test", tree / "test", symlinks=True)
        for rel in ("package.json", "Makefile"):
            if (ROOT / rel).is_file():
                shutil.copy2(ROOT / rel, tree / rel)
        out = work / mid / "witness.json"
        if out.exists():
            out.unlink()
        cmd = ["systemd-run", "--user", "--scope", "-q", f"--unit=rngwit-{mid.lower()}-{os.getpid()}", "-p", "MemoryMax=14G",
               sys.executable, str(tree / "scripts" / "run-rng-witness-tests.py"), "--root", str(tree),
               "--manifest", str(manifest), "--json-out", str(out)]
        wlog = work / mid / "witness.log"
        with wlog.open("w") as fh:
            rm.heavy(cmd, cwd=tree, stdout=fh, stderr=subprocess.STDOUT)
        logs = [("runner", wlog.read_text(errors="replace"))]
        logs += [(str(p_.relative_to(tree)), p_.read_text(errors="replace"))
                 for p_ in sorted((tree / ".audit-test-logs" / "rng-witness").rglob("*.log"))
                 if p_.name != "address-patch.log"]
        got = json.loads(out.read_text()) if out.is_file() else None
        err = witness_run_error(logs) if got is not None else "the runner wrote no results"
        hard = sorted(k for k in (got or {}) if slot_hardcoded(tree, k.split("::", 1)[0]))
        shutil.rmtree(tree, ignore_errors=True)
        return got or {}, err, hard
    prev = summary.get("BASE", {})
    if prev.get("digest") == digest and prev.get("results") and not prev.get("error"):
        base, berr, bhard = prev["results"], None, prev.get("slot_hardcoded", [])
    else:
        base, berr, bhard = run("BASE", [])
    summary["BASE"] = {"digest": digest, "results": base, "error": berr, "slot_hardcoded": bhard,
                       "failing": sorted(k for k, x in base.items() if not x)}
    sfile.write_text(json.dumps(summary, indent=1))
    if berr:
        print(f"BASE ERROR (witness leg): {berr}", flush=True)
        return 1
    rc = 0
    wids = {m for m, *_ in WITNESS_MUTANTS}
    for mid, label, edits, _tokens in rm.MUTANTS + WITNESS_MUTANTS:
        if only and mid not in only:
            continue
        got, err, hard = run(mid, edits)
        shift = shifts_layout(edits)
        status, broke, excl = witness_verdict(base, got, err, hard if shift else ())
        summary[mid] = {"label": label, "status": status, "red": status == "RED", "error": err,
                        "broken_witnesses": broke, "layout_shift": shift,
                        "excluded": {k: "hard-codes storage slots under a layout-shifting bug" for k in excl}}
        sfile.write_text(json.dumps(summary, indent=1))
        print(f"{mid} {status} (witness leg): {label}; {err or broke[:3]}"
              + (f"; excluded {len(excl)} slot-hardcoded" if excl else ""), flush=True)
        if status == "ERROR" or (mid in wids and status != "RED"):
            rc = 1
    return rc


def main():
    global WITNESS_EVIDENCE
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("out", nargs="?", help="Foundry build directory with build-info")
    ap.add_argument("--facts")
    ap.add_argument("--manifest", default=str(MANIFEST))
    ap.add_argument("--write", action="store_true")
    ap.add_argument("--pin", action="store_true", help="adopt the live review pins of D lines (after review)")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--mutants", metavar="WORKDIR")
    ap.add_argument("--only", help="mutant ids, comma separated")
    ap.add_argument("--witness-campaign", metavar="WORKDIR", help="seeded bugs against the witness tests (slow)")
    ap.add_argument("--json-out", help="write the failures as JSON here")
    ap.add_argument("--unsure-out", help="write the UNSURE set by (input, writer) pair here")
    ap.add_argument("--list-witness-tests", action="store_true")
    ap.add_argument("--witness-evidence", metavar="PATH",
                    help="execution evidence of the witness tests (scripts/run-rng-witness-tests.py --evidence-dir)")
    ap.add_argument("--compact", metavar="OUT", help="write --manifest in the compact form to OUT")
    ap.add_argument("--expand", metavar="OUT", help="write --manifest in the expanded form to OUT")
    args = ap.parse_args()
    if args.self_test:
        sys.exit(0 if self_test() else 1)
    if args.compact or args.expand:
        convert(Path(args.manifest), Path(args.compact or args.expand), bool(args.compact))
        return
    if args.list_witness_tests:
        print("\n".join(witness_tests(Path(args.manifest))))
        return
    if args.witness_campaign:
        sys.exit(witness_campaign(Path(args.witness_campaign), set(args.only.split(",")) if args.only else None))
    if args.mutants:
        import rng_mutants  # noqa: E402
        only = set(args.only.split(",")) if args.only else None
        sys.exit(rng_mutants.run(Path(args.mutants).resolve(), only))
    facts = load_facts(args)
    if facts.get("errors") or facts.get("unresolved"):
        for e in facts.get("errors", []):
            print(f"{RED}FAIL{NC} analysis error: {e}")
        for u in facts.get("unresolved", []):
            print(f"{RED}FAIL{NC} UNRESOLVED {u['kind']} {u['file']} {u['function']}: {u['why']}")
        if args.json_out:
            Path(args.json_out).write_text(json.dumps({"failures": [
                {"code": "UNRESOLVED", "d": u.get("function", ""), "v": "", "w": "", "text": json.dumps(u)}
                for u in facts.get("unresolved", [])] + [{"code": "ERROR", "d": "", "v": "", "w": "", "text": e}
                                                         for e in facts.get("errors", [])]}))
        sys.exit(1)
    if args.write:
        write(facts, Path(args.manifest))
    if args.pin:
        print(f"adopted {adopt_pins(facts, Path(args.manifest))} review pins")
    WITNESS_EVIDENCE = args.witness_evidence
    fails, summary = check(facts, Path(args.manifest))
    why = facts_tree_problem(facts, ROOT)
    if why:
        fails.insert(0, {"code": "FACTS", "d": "", "v": "", "w": "", "text": why})
    if args.json_out:
        Path(args.json_out).write_text(json.dumps({"failures": fails, "summary": summary}))
    if args.unsure_out:
        unsure_summary(facts, summary, Path(args.unsure_out))
    shown = Counter()
    for f in fails:
        shown[f["code"]] += 1
        if shown[f["code"]] <= 300:
            print(f"{RED}FAIL{NC} {f['code']} {f['text']}")
    for code, n in sorted(shown.items()):
        if n > 300:
            print(f"{RED}FAIL{NC} {code} ... {n - 300} more")
    if fails:
        print(f"{RED}FAIL{NC} identity-input gate ({len(fails)} failures: "
              + ", ".join(f"{k}={v}" for k, v in sorted(shown.items())) + ")")
        sys.exit(1)
    print(f"{GREEN}PASS{NC} every (decision, input, player writer) row is settled")


if __name__ == "__main__":
    main()
