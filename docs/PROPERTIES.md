# Critical properties and evidence

Each row gives a property, the implementation symbols that enforce it, and test assertions that
check it (`file::function`, with the assertion message where one exists). A cited test is a starting
point for review, not proof that the property holds in every state.
[Source hashes](audit/source-sha256.txt) identify inputs, not test outcomes. Run instructions are in
[Testing](TESTING.md).

Paths: contracts under `contracts/`, tests under `test/`. `Storage` is
`contracts/storage/DegenerusGameStorage.sol`.

## RNG

### Commitment before request

The request seals its input cohorts before asking for their word; later purchases join the next
cohort. The WWXRP daily draw is the exception during the terminal sequence: it stays enterable
after the terminal word is recorded, and its prize is a FLIP stake on a day that never resolves after
liveness. Some payouts still read live pool balances and prices at settlement.

- **Implementation.** `DegenerusGameRngModule.requestDailyRng_g8190`: `_rngPrepareRequestBoundary`,
  `_swapTicketSlot`, `_swapFoilSlot`, `_sealHeroWagers`, `_freezePool`, `_sealRngWriteBuffer`
  (`Storage._swapRngBuffers`, `_closeRedemptionBatch`), then `_setRngRequest(_requestVrfWord(…))`.
  Mid-day: `_requestLootboxRng` swaps the ticket slot (nonempty write side, processed queue) unless
  the request activates the next level's future-ticket pool with tickets queued in it or the next
  daily request is the level's last swap, in which case the cohort stays on the write side; it
  calls `_sealRngWriteBuffer` before the coordinator call. A refused request reverts its worker call;
  the miner preserves any earlier progress.
- **Tests.**
  - `test/repro/MiddaySwapJackpotCohort.t.sol::testBuyAfterMiddayRequestIsFrozenOutOfThatWord` ("the
    mid-day drain must never consume the write side: the post-request buy is frozen out of the
    word")
  - `test/fuzz/RngIndexDrainBinding.t.sol::testBindingConsistencyMidDayCrossDay` ("box B leaked onto
    the in-flight index N")
  - `test/fuzz/RngFreezeAndRemovalProofs.t.sol::testPlacementNeverBindsToAWordedIndex` ("the bet
    binds to the unworded write buffer"; harness seal, not the request path)
  - `test/fuzz/HeroWagerCommitmentIntegration.t.sol::test_LateWagersAcrossSeveralDaysAllEnterNextCommitment`
    ("all four late bets enter next frozen draw")
  - `test/fuzz/FoilGenerationCohort.t.sol::test_NewBuyAfterCommitWaitsForFreshCohort` ("later buy
    cannot use public word"; harness commit, not the full request path)
  - `test/fuzz/invariant/RngWindowFreeze.inv.t.sol::invariant_inWindowSloadsFrozen` ("RNG-FREEZE: a
    player action inside the VRF window mutated an enumerated consumed slot"; the enumerated set is
    the RNG header, word, nudge and foil-draw slots, not queue membership)
  - WWXRP daily draw on the real request path:
    `test/fuzz/WWXRPDrawCommitmentFreeze.t.sol::test_EntryAfterTheRequestBelongsToTheNextDay`
    ("in-window entries left day d untouched", "entries after delivery recorded under day d + 1"),
    `::testFuzz_InWindowActionsLeaveTheDrawUnchanged` ("in-window actions moved the draw": the
    same word with and without late entries, repeat entries, transfers and ticket purchases inside
    the window gives the same buckets, winner and credited prize),
    `::test_EveryPerturbationKindLandsInTheWindow` (each of the four action kinds lands)
  - Degenesis: `test/fuzz/DegenesisWordBinding.t.sol`

### Actions after a request leave the word's selections unchanged

Nothing a player does after a VRF request changes what that request's word selects: a winner or
recipient, a trait, a bucket, an entry, a roll, a tier or a win flag. This holds whether the action
lands before the fulfilment, between the fulfilment and the first mining call, or between the
mining calls that consume the word. Some amounts still follow live reads at settlement (pool
balances and prices, among them the cap on a Degenerette spin's ETH share and the part of a large
box that may roll tickets), and a claimant chooses when to claim.

- **Implementation.** The request's seals (above); consumer stages read the sealed cohorts, the
  frozen pools and the recorded word.
- **Tests.**
  - `test/fuzz/invariant/RngTwinWorld.inv.t.sol::invariant_anyInputSafety` property (t) ("(t) TWIN
    IDENTITY: a selection (winner, trait, bucket, entry, roll, tier, win flag) differs with player
    doors after the request"): from one snapshot, a world without player actions and a world with
    them, each under the delivered word and a second word, on one seeded clock and gas schedule.
    The word's effect must be the same with and without the actions. Also run from a Degenesis
    week (`RngTwinWorldDegenesis.inv.t.sol`) and from the ending, a BAF level and a Decimator level
    (`RngTwinWorldLevels.inv.t.sol`). Four record kinds are left out of the comparison, each with
    its reason in `RngTwinHandler._idExcluded`: a WWXRP draw claim of a day the window's word does
    not settle, quest rolls when the actions moved the next request's state (quests roll at the
    request), pack claims when a world never reached a point with the daily lock released, and what
    the second roll of a box above the ticket limit paid. That limit is a tenth of the live
    futurepool, so for such a box the owner, the level and the second roll are compared, and the
    ticket count and its rounding are not
    (`::test_TwinWindowBoxTicketLimitKeepsIdentity`).
  - Golden ticket, `test/fuzz/GoldenTicketCommitmentFreeze.t.sol`:
    `::test_ArmDayDoorsLeaveTheArmedTicketUnchanged` ("doors after the request moved the arm draw"),
    `::test_ResolveDayDoorsLeaveTheGoldenRungUnchanged` ("doors after the request moved the resolve
    draw"), `::test_HeroWagersBetweenTheDrawsCannotMoveTheGrand` ("a hero wager on the armed
    quadrant moved the grand")
  - Foil claims, same file, `GoldenTicketFoilClaimFreezeTest`:
    `::test_InWindowActionsLeaveFoilGoldClaimsUnchanged` ("in-window actions moved a pack or its gold
    claim"), `::test_PostRequestActionsLeaveFoilMatchClaimsUnchanged` ("a FLIP balance move changed
    a match claim's tier, currency or spin")
  - Century refill, `test/fuzz/CenturyRefillCommitmentFreeze.t.sol`:
    `::test_InWindowActionsLeaveTheCenturyRefillUnchanged` ("in-window actions moved the refill
    roll")
  - Century incinerator, `test/fuzz/WWXRPIncineratorCommitmentFreeze.t.sol`:
    `::test_EntryAfterTheRequestCannotJoinTheBracket` ("in-window entries left the bracket
    untouched"), `::test_InWindowActionsLeaveTheIncineratorDrawUnchanged` ("in-window actions moved
    the incinerator winner")
  - Door sweeps over the real deployment, one per window kind: `test/fuzz/RngSweepTwinDailyLevel0.t.sol`,
    `RngSweepTwinJackpotDay.t.sol`, `RngSweepTwinLevelTransition.t.sol`, `RngSweepTwinBafLevel.t.sol`,
    `RngSweepTwinDecimatorClose.t.sol`, `RngSweepTwinMiddayBox.t.sol` and `RngSweepTwinTerminal.t.sol`
    (e.g. `RngSweepTwinJackpotDay.t.sol::test_jackpotDayWordSelectsTheSameWithTheSweep`): the window's
    word is consumed with no player doors and with every door after the request, after the word and
    between crank calls; every record the crank emits while consuming the word must match, with only
    the amount words `test/helpers/RngSweepTwin.sol` names masked
  - Record claim share, computed inside the claiming call rather than by a mining call:
    `test/fuzz/RecordShareLiveReads.t.sol::test_ClaimShareIgnoresBalancesAWalletCanMove` ("the claim
    share read a balance a wallet can move")
  - Whole-source gates over the SlithIR of the `eip170` build: `scripts/check-rng-entries.py` (every
    state-changing entry, including the Vault's share tokens, with its derived caller class; each
    player entry that writes an identity input names its twin-world doors or a test) and
    `scripts/check-rng-inputs.py` (every decision the word reaches, including stores and the
    branches that decide whether a word-derived step runs, with the windows it runs in, its
    identity inputs from a backward slice over the forward edges, and each player writer; the
    crank, crank-only writes, the daily lock, the game-over latch, the double buffers,
    view-only decisions and separated bit fields are checked from the facts, which are only as
    sound as the analysis (`docs/audit/RNG-GATE-STATUS.md` lists its known limits); other rows rest
    on a review with a run witness test, a machine check or an owner ruling).
    `make check-rng-witness-tests` runs the named witness tests. `--mutants` plants the seeded bugs
    of `scripts/lib/rng_mutants.py` one at a time and requires each to fail at least one of the two
    gates attributably, both with the manifests as they stand and after they are regenerated; the
    campaign reported in `docs/audit/RNG-GATE-STATUS.md` is judged by the CI verdict. An UNSURE row,
    or a word decision whose slice reads nothing and no fresh word, fails the gate. CI compares the
    gate's failures with a recorded baseline and fails only on new ones; the recorded rows are
    unsettled.

### Callback authority

`rawFulfillRandomWords` accepts a word only from the stored coordinator and only for the retained
nonzero low-64-bit request ID; there is no active-flag check.

- **Implementation.** `GameFacade.rawFulfillRandomWords` (`OnlyCoordinator` revert; silent return on
  ID 0 or mismatch; raw words 0 and 1 ignored). `Storage._setRngRequest`, `_endRngSession` (keeps
  the answered ID), `_clearRngRequest` (sets ID 0); `_boundedVrfRequest` refuses a zero low-64 ID.
  Duplicate-delivery trust: [Security](../SECURITY.md#vrf-callback-trust-and-request-ids).
- **Tests.**
  - `test/fuzz/VRFCore.t.sol::test_callbackReverts_unauthorizedSender` (`expectRevert
    OnlyCoordinator()`)
  - `test/fuzz/VRFCore.t.sol::test_callbackNeverReverts_staleId` ("Stale ID should not change
    state")
  - `test/fuzz/VRFCore.t.sol::test_lateSupersededFulfillmentIgnored` ("superseded answer ignored
    while the retry waits", "superseded answer never fills a later request")
  - `test/fuzz/RngTransportCommitmentModel.t.sol::test_InactiveRetainedIdentityCannotAcceptCallback`
    ("retained id alone grants no callback authority"; ID 0 after `_clearRngRequest`, against the
    Game's deployed callback over seeded harness storage)
  - `test/fuzz/VRFCore.t.sol::test_coordinatorAnswersEachRequestOnce` ("the delivered word stands";
    the mock coordinator refuses a second delivery)
  - `test/fuzz/VRFCore.t.sol::test_secondAnswerToConsumedRequestOverwritesOnlyTheSessionWord`
    ("recorded day word unchanged"): documents that the Game itself would accept a second answer to
    a consumed ID, overwriting only the session word
  - `test/fuzz/VrfSwapReissueZeroId.t.sol::test_zeroLow64Id_refusesTheSwap_thenRetrySucceeds` (the
    swap's own request)
  - `test/fuzz/VrfNativeFunding.t.sol::testRequestIdWithZeroLowWordIsRefused` (`_boundedVrfRequest`
    on a storage harness)

### Word-to-consumer binding

A daily word is applied once, to the day it was requested for; mid-day words are never recorded as
daily words.

- **Implementation.** `DegenerusGameAdvanceModule.applyDailyWord_g1652` (reverts when
  `_recordedDailyWord(rngRequestDay) != 0`); `DegenerusGameRngUtils._applyDailyRng`;
  `Storage._recordDailyRng` (two-slot ring tagged by `rngDayTags`; copies `degenesisWord` for the
  bound cohort); `GameFacade.rngWordForDay`; mid-day words go only to the session buffer
  (`_finalizeLootboxRng`).
- **Tests.**
  - `test/repro/StaleBufferedDailyWordClamp.t.sol::test_bufferedDailyWord_resolvesRequestDayOnly`
    ("request day resolved with its own raw word", "buffered word NOT reused for day D+1")
  - `test/fuzz/StallDaysNeverHappened.t.sol::test_LateEntropyCannotRescueExpiredProgressDeadline`
    ("expired normal result is never applied")
  - `test/fuzz/DegenesisWordBinding.t.sol` ("word copied at recording")
  - `test/repro/DailyWordAppliedOnce.t.sol::test_SecondApplicationOfARecordedWordReverts` (second
    apply through the Game's own delegatecall reverts `E()`; "recorded word unchanged", "coinflip
    result unchanged"), `::test_RecordedWordStateIsTheApplyFrontier` ("the miner selects DailyPhase,
    never DailyApply, once the word is recorded"), `::test_NoExternalDoorReachesTheApply`,
    `::test_EngineAppliesEachDailyWordOnce` ("day D applied once", "day D coinflip resolved once")

### Nudges affect only the coinflip word

- **Implementation.** `_applyDailyRng` returns `coinWord = word + nudges` for
  `Coinflip.processCoinflipPayouts` and records the raw word; `_clearAppliedNudges`; `RNG_NUDGE_CAP
  = 255`; `reverseFlip` reverts while `rngLockedFlag` is set. The mid-day path applies no nudge. The
  x0 consolidation reads `Coinflip.getCoinflipDayResult(day)` to pay or skip the BAF, so the BAF and
  that day's coinflip are one coin.
- **Tests.**
  - `test/fuzz/RngCurrentSentinel.t.sol::testFuzz_FinalWordPreservesEntropyOrRemainsPending` ("coin
    word adds the nudges", "recorded day word stays raw")
  - `test/fuzz/RngCurrentSentinel.t.sol::testFuzz_OnePaidReverseAlwaysFlipsTheDailyCoin` ("every
    other consumer reads the raw word", "one paid reverse always toggles the day's result")
  - `test/fuzz/MiddayRngCredit.t.sol::test_MiddayCallbackStoresSharedWordWithoutApplyingDailyNudges`
    ("midday word is unchanged", "daily nudge remains pending"; after the callback, before
    publication)
  - `test/fuzz/RngNudgePacking.t.sol::test_255thNudgeAcceptedAnd256thRejectedBeforeBurn`
    (`NudgeCapReached` at 255)
  - `test/edge/RngStall.test.js` ("reverseFlip reverts with RngLocked while VRF is pending")

### Retry and re-issue keep the cohort

- **Implementation.** `DegenerusGameRngModule.retryRng` (Admin only; `_rngRetryDue`: active,
  waiting, unspent, `RNG_RETRY_TIMEOUT = 20 hours` from the later of `rngRequestTime` and
  `vrfReissuedAt`): `_spendRngRetry` and `_setRngRequest` only; no swap or seal; `rngRequestTime`
  unchanged.
  `DegenerusGameGameOverModule.updateVrfCoordinatorAndSub`: re-issues only an undelivered request
  (`rngWordCurrent == RNG_WORD_WAITING`); a re-issue of either kind re-arms the retry and stamps
  `vrfReissuedAt`; it leaves `rngRequestTime` and nudges; once the
  terminal word is delivered, the 30-day VRF-dead deadline has passed or the game is over it
  reverts, so no swap executes and the subscription stays where it is.
- **Tests.**
  - `test/fuzz/RngTransportCommitmentModel.t.sol::testFuzz_RetryPreservesCommitmentAndRejectsStaleResponse`
    ("same original timeout origin", "same day/kind/nudges/cohort"; the module's `retryRng` on
    seeded harness state)
  - `test/fuzz/VRFStallEdgeCases.t.sol::test_CoordinatorSwapPreservesDayCohortAndProgressOrigin`
    (real swap)
  - `test/fuzz/VRFStallEdgeCases.t.sol::testFuzz_CoordinatorSwapPreservesNudges`
  - `test/fuzz/VRFStallEdgeCases.t.sol::test_RetryKeepsCommitmentAndCannotRefreshHardDeadline`
  - `test/fuzz/HeroWagerCommitmentIntegration.t.sol::test_MiddayRequestRetryAndCallbackDoNotRotateHeroPools`
    ("midday retry leaves hero pools intact")
  - `test/fuzz/VRFCore.t.sol::test_sameCoordinatorReissueIgnoresSupersededRequest`
  - `test/repro/DailyRngStallRecovery.t.sol::testAdminRetryOwnsAuthorityAndPreservesTheFrozenSession`
    (`OnlyAdmin` for any other caller), `::testAdminRetryRejectsDeliveredUnpublishedEntropy`
    ("delivered entropy cannot be replaced"), `::testDailyRetryIsSingleShot`
  - `test/fuzz/VRFCore.t.sol::test_coordinatorSwapRestartsTheDailyRetryClock` ("Swap leaves the
    retry unspent"); `::test_coordinatorSwapRetryKeepsTheVrfDeadDeadline` ("VRF dead 30 days
    after the first request, not the swap");
    `test/fuzz/VrfRotationLiveness.t.sol::test_midDaySwapRestartsTheRetryClock`,
    `::test_midDayReissueAnsweredInTimeNeedsNoRetry` ("no replacement for a delivered word");
    `test/fuzz/LootboxRngLifecycle.t.sol`
    `::test_reservedWordAfterCoordinatorSwapIsRetriedAfterTheSwapClock`;
    `test/fuzz/VrfRotationLiveness.t.sol::test_dailyAlreadyDelivered_shortCircuit` ("no re-issue when
    rngWordCurrent!=0 (short-circuit)");
    `test/fuzz/VrfRotationLiveness.t.sol::test_C1_rotationAfterMidDayWordLands_doesNotReRoll`
  - `test/fuzz/VrfRotationLiveness.t.sol::test_retryRescuesStalledReissueAfterRotation` ("the retry
    issued a replacement request on the new coordinator", after a mid-day re-issue)
  - `test/governance/OwnerGovernanceProtocol.t.sol::test_SwapVotesCloseAtTheVrfDeadDeadline` (a vote
    that passes one second before the deadline reverts from the deadline on);
    `test/fuzz/PurchaseDeadline.t.sol::test_swapRescuesTheTerminalWordAndClosesOnDelivery`,
    `::test_swapRescuesAnEndingWhoseRequestWasRefused`

## Mining engine

### Chunking and gas preserve committed draw outcomes

Caller gas and multiplier select how much work a call admits; committed draw outcomes remain the
same. Mining rewards depend on gas spent per call.

- **Implementation.** `GameMiner` (`mineRun`), `MineFlipGas` (`canRun`, `child`, `markProgress`),
  persistent cursors (`boxCursor`, `degeneretteCursor`, `foilCursor`, `jackpotWork`, Degenesis and
  Decimator cursors). Per-consumer seeds use positions, never gas or call counts ([RNG
  domains](audit/RNG-DOMAINS.md)).
- **Tests.**
  - `test/fuzz/DegenesisSettlement.t.sol::test_PartitionInvariance` ("same count"),
    `::test_InterleavedActivityDoesNotChangeRewards`
  - `test/fuzz/JackpotBattleDraw.t.sol::testFuzz_CircularVisitsMatchOracleAcrossChunkSizes`
  - `test/repro/MineFlipWorkerBudget.t.sol::test_ZeroAndExplicitBaselineProduceSameBoxOutcome` (the
    buyer's claimable ETH and the box cursor across four multipliers)
  - `test/fuzz/MinerNoProgress.t.sol::test_LapsedRefundsMatchAcrossGasLimitsIncluding167M`
  - `test/fuzz/BafStagedResume.t.sol::test_MidwayResumeWithAnyAllowancePaysTheSameAwards`,
    `::testFuzz_AllowanceLadderMatchesOneCall`;
    `test/fuzz/BafStagedTranscript.t.sol::test_OneGroupPerCallMatchesOneCall`
  - `test/fuzz/MintModuleDivergenceAcrossSplit.t.sol::testMintDivCrossPathEquality_OwedSplitsAcrossSlices`
  - Cursors: `test/repro/ChainPinWorkers.t.sol::test_DegeneretteQueueResolvesToIdenticalStateInOneCallAndInMany`;
    `test/fuzz/GoldenTicketFoilPack.t.sol::test_gas_FoilChunk_LowGasCheckpointsPreserveOrderedEntries`
    ("checkpoint partitions preserve exact ordered entries"; foil module harness);
    `test/fuzz/DecimatorBattle.t.sol::test_SuppliedGasPartitionsPreserveRealDiceTranscriptAndPayouts`
    (harness); `test/fuzz/CrapsKeeperBudgetGas.t.sol::test_ColdRemainderPartitionsPreserveFieldAndEveryPlayerPayment`
  - Crank determinism against a matched reference run:
    `test/fuzz/MineFlipDeterminism.t.sol::testFuzz_MinimumGasCallsMatchTheReference`,
    `::testFuzz_RandomGasAndMultiplierMatchTheReference`, `::testFuzz_MinimumPlusOffsetsAndAdmissionEdges`,
    `::testFuzz_GrowthSettlementDayMatchesTheReference`;
    `test/fuzz/MineFlipDeterminismDegenesis.t.sol::testFuzz_DegenesisSettlementRandomGasMatchesTheReference`,
    `::testFuzz_DegenesisSettlementMinersMatchTheReference` (random gas, multipliers and miners;
    outcomes must equal the reference run's)
  - Gas routes swept at sampled points: `test/fuzz/GasRouteSweepVrf.t.sol`, `GasRouteSweepAfking.t.sol`,
    `GasRouteSweepMidday.t.sol`, `GasRouteSweepPayout.t.sol`, `GasRouteSweepFoil.t.sol` and
    `GasRouteSweepTerminal.t.sol` (e.g. `GasRouteSweepAfking.t.sol::testFuzz_afking_pull_any_gas_any_multiplier`):
    no admitted gas point commits a failure policy. With a costlier dependency the control fails for
    the VRF top-up, the yield read, the AFKing pull and the GNRUS redemption; it raises the permitted
    deferrals for the mid-day read and moves the success edge for payouts and foil claims; for the
    terminal stages it still commits no failure. The grid is sampled (see "Crank gas routes" in
    `docs/audit/RNG-GATE-STATUS.md`)
  - Mining reward: `test/fuzz/MinerRewardMinimum.t.sol::testFuzz_RewardIsTheNormalizedRawPay`
    ("reward == normalize(raw)")
  - Whole days:
    `test/repro/WholeDayChunkingIndependence.t.sol::testFuzz_OneDayChunkedEqualsLargeCalls`,
    `::testFuzz_ThreeDaysChunkedEqualLargeCalls` ("the chunked run diverged from the large-call
    run"): from one snapshot of a mature game, with each day's ticket and box purchase, three large
    boxes, an sDGNRS burn and an AFKing deposit staged identically, an unpaid miner's one-unit
    minimum-gas calls and 1e9-gas minimum-calibration calls end with every written storage slot and
    touched ETH balance equal,
    except sDGNRS `_settlingReserveLeft`, a between-calls scratch field that is dead once its batch
    completes

### Every mining checkpoint is bounded

- **Implementation.** `contracts/libraries/MineFlipGasBounds.sol` (declared cold-path bounds);
  `MineFlipGas.canRun` admission against remaining allowance and available gas, with the checkpoint
  and return tail.
- **Tests.**
  - `test/gas/RoundDrainChunkGas.t.sol::test_Round_AllRareQuadrantsColdWorst` ("cold worst round
    exceeds ROUND_MAX"), `::test_Solo_EntryAndBaseCoverColdWorst` ("per-entry cold worst exceeds
    ENTRY_MAX"), `::test_Chunk_AllRounds_Cold` (helper `_measure`: at its smallest admitting
    allowance a chunk stays within that allowance plus 50,000 of unmetered call overhead, "chunk
    overran its declared reservation", and under the 10M target)
  - `test/gas/TicketDrainWorstCaseBound.t.sol::test_CanonicalTicketStepsFitSizingTargetIncludingCheckpoint`
    (arithmetic on the declared constants: each ticket step plus its tail fits the 10M target)
  - `test/gas/AdvanceGasCeilingFuzz.t.sol::testFuzz_advanceGame_everyTxUnderCap`
  - `test/gas/DeadVrfEndingGas.t.sol::test_ColdDeadVrfBatchFits10M` (every call at 10M gas)
  - `test/repro/MineFlipGasAdmission.t.sol::test_ChunkCannotConsumeTheCheckpointTail`,
    `::test_ActualSpendingStopsTheNextChunkAtItsCheckpoint` (`MineFlipGas` admission on a synthetic
    worker)
  - Jackpot battle construction against `JACKPOT_BATTLE_DRAW`:
    `test/gas/JackpotBattleConstructionGas.t.sol::test_Cold50UniqueCollisionBoardsInitializeAppendSealWithinBound`
    (helper `_worker`: "full worker must fit atomic admission bound"),
    `test/gas/JackpotBattleConstructionMaximumGas.t.sol::test_MaxSearchDistinctPrefixesAndQueueWidths`
    (helper `_observe`: "cold construction exceeds configured bound"),
    `::test_MaxResumedAndFinal50EntryChunks`
  - Bounds hold from every storage start value: the gas suites assert each unit's pessimal Osaka
    and Glamsterdam figures ("pessimal Osaka figure exceeds the bound", "steady pessimal
    Glamsterdam figure exceeds the bound", "first-write pessimal Glamsterdam figure exceeds the
    bound"; `test/helpers/GasDeclarations.sol::_assertPessimal`,
    `test/helpers/PessimalRaise.sol::check`,
    `test/gas/DecimatorPricing.t.sol::test_SingleItemGlamsterdamMaximaAgainstDeclaredBounds`).
    Method, declarations and limits:
    [Testing](TESTING.md#gas-bounds-and-storage-start-values)
  - The day seal against `DAILY_PHASE_TAIL`, `DAILY_UNLOCK_AFTER_READ` and `DEGENESIS_DAY_CLOSE`:
    `test/gas/PurchaseSealTailGas.t.sol::test_PurchaseSealX5`, `::test_PurchaseSealX0`,
    `::test_JackpotDaySealUnlock`, `::test_JackpotDaySealEndPhaseCentury`,
    `::test_DegenesisDayCloseUnit`, `::test_DegenesisDayCloseInsideItsAdmission` ("segments add up
    to the tail", "a leg spending its whole budget leaves the read admitted");
    `TICKET_CALL_OVERHEAD`:
    `test/gas/TicketCallOverheadGas.t.sol::test_FoilChildCallOverheadFitsCallOverhead`
  - Gas-admission evidence and its limits: [Testing](TESTING.md#test-selection)

### Mining admission and worker failures

`mineRun` rejects invalid gas multipliers, initial idle/wait states and insufficient initial
execution gas. Request refusals return without reverting earlier work; recognized checkpoint
refusals preserve a completed prefix. Other worker failures propagate. Workers report progress
through `MineFlipGas.Result`.

A dependency call is reached only with at least its declared minimum, in the first unit and in
continuation mode at any calibration; calibration can raise the minimum but never lower it.
Otherwise the call refuses before reaching the dependency, so no failure policy (the stake fallback,
the VRF reads and top-up, the AFKing stETH pull, the VRF cancellation, the terminal and sweep
balance reads, or GNRUS's final cash-outs, which admit their own budget and re-raise the protocol's
gas refusals) is ever a gas shortage the caller chose. A dead stETH leg in a cash-out (a revert or a
short return) skips that cash-out, never the sweep. The selection guard between
workers keeps the coordinator read's minimum unscaled, so a selection never refuses after a
committed prefix.

- **Implementation.** `GameMiner` (dispatch, `MineFlipGas.Result`, `_selectionAdmission`),
  `BoundedCall._remaining` (both modes), `BoundedCall.admitFirst`, `GNRUS.onFinalSweep`
  (`_admitCashout`, `MineFlipGas.rethrowGasRefusal`).
- **Tests.**
  - `test/repro/MineFlipWorkerBudget.t.sol::test_InvalidMultiplierCannotMutatePendingBox`;
    `test/fuzz/MinerNoProgress.t.sol::test_IdleAndWaitRevertBeforeDispatchAtLowAndHighGas`,
    `::test_ExhaustedWorkerGasRevertsWithoutWorkAndKeepsAUsefulPrefix`,
    `::test_InvariantFailureStillRollsBackEarlierWork` (the production miner on seeded state with
    mocked workers); `test/fuzz/GameExternalIsolation.t.sol::test_UnderfundedFirstRequestRevertsAndNeverReturnsWithoutWork`
    ("a short first unit is refused for gas"), `::test_RequestRefusalRetainsPrefixAndRollsBackOwnPreparation`
  - `test/fuzz/DependencyAdmissionGuarantee.t.sol::testFuzz_ValueCallReachesItsDependencyOnlyWithItsMinimum`,
    `::testFuzz_ReadReachesItsDependencyOnlyWithItsMinimum`,
    `::test_FirstUnitRefusesBelowTheDependencyMinimum` (gas, calibration 0.25x–10x, first unit or
    continuation, ancestor floor, minimum, reserve and value)
  - `test/fuzz/DependencyMinimumCalibration.t.sol::test_CalibrationNeverLowersTheDependencyMinimum`,
    `::test_LowCalibrationCannotUnderfundTheStake`;
    `test/fuzz/AfkingStethFunding.t.sol::test_LowCalibrationCannotShrinkThePullMinimum`
  - `test/gas/GnrusFinalSweepGas.t.sol::test_sweepAtAnyGasCompletesWholeOrRevertsWhole` (the sweep
    cancels the subscription and cashes out both tokens, or reverts with both intact),
    `::test_cashoutIsNeverSkippedForShortGas`, `::test_GasCashoutBurnsFitTheirAdmission`,
    `::test_deadStethLegSkipsTheCashoutsNotTheSweep`
  - `test/fork/ForkGlamsterdamBudgets.t.sol` (every enforced dependency minimum, as typed into the
    test, is at least 1.2x the gas its cold mainnet-fork call uses at Glamsterdam prices), including
    `::test_a01_stethBalanceOfGame` (the cold stETH read against `EXTERNAL_READ_GAS`, 50,000),
    `::test_c01_vrfFundNativeHeldBalance`, `::test_c02_vrfFundNativeZeroBalance` and
    `::test_a09_stethTransferIntoEmptyBalance`
  - The dependency mocks count state-changing calls (VRF request, native funding and cancellation;
    stETH `submit` and `transferSharesFrom`) that arrive below the protocol's admission
    (`MockVRFCoordinator.starvedCalls`, `MockStETH.starvedCalls`); reads are views and are not counted.
    `ChainCallJudge.judgeCheck` fails any judged suite that records one.
  - `test/repro/MineFlipGasSweep.t.sol::test_SweepFromPublish`, `::test_SweepFromDailyPhase`,
    `::test_SweepFromSealingDailyPhase` (helpers `_sweep`: "never WorkGasBound"; `_fullSweep`: "near
    the cap every call succeeds")
  - `test/fuzz/invariant/CrapsRngSeal.inv.t.sol::invariant_keeperNeverReverts` ("CRAPS-KEEPER: a
    mineFlip Craps worker reverted"; the two Craps workers called directly as the Game with the
    frame's gas, not through `mineRun`)
  - `test/fuzz/LootboxBudgetResume.t.sol::test_smallBudgetOpensOneEntryPerCallAndDrainsTheIndex`,
    `::test_budgetThatFitsOneEntryRefusesTheSecond`
  - `test/fuzz/invariant/AnyInputSafety.inv.t.sol::invariant_anyInputSafety` (liveness clause under
    a 16.7M per-call cap)
  - Terminal-loan no-revert obligations: [Account loans](ACCOUNT-LOANS.md#settlement-at-game-over)
  - `test/fuzz/BoxOpeningNeverReverts.t.sol::testFuzz_BoxOrdersOpenWithoutRevertAtLaunch`,
    `BoxOpeningNeverRevertsMatureTest::testFuzz_BoxOrdersOpenWithoutRevertAtAMatureLevel` ("box
    opening reverted on its inputs", "every bought box was opened"): one to three real purchases of any
    accepted kind and quantity (1 to 1,000) and of custom sizes up to 200,000 ETH in all, with
    fuzzed score code, boost and bit 84 inside the writers' domains and a fuzzed word, opened
    by 16,777,216-gas mineRun calls at level 0 and at a mature level

## Ending

### Terminal ordering and deadlines

- **Implementation.** `Storage._endingReason`, `_livenessTriggered`, `_vrfDeadmanFired`
  (`lastDailyCompletedAt + _VRF_DEAD_TIMEOUT`), `_vrfDead` (unpublished request, `rngRequestTime +
  _VRF_DEAD_TIMEOUT`), `_PURCHASE_TIMEOUT_DAYS = 30`, `_VRF_DEAD_TIMEOUT = 30 days`,
  `_nextMinerAction` (sweep at `GO_TIME + 30 days`). `DegenerusGameGameOverModule`: terminal entry
  (latch, loan step), `_handleGameOverDrain`, `_finishTerminalPayout` (stamps `GO_TIME`),
  `_handleFinalSweep` (`goTime + 30 days`, once). The final-sweep delay is the literal `30 days` in
  both places, not a named constant.
- **Tests: 30-day hard stall.**
  - `test/repro/ChainPinTerminal.t.sol::test_FT4_WordDeliveredAfterTheWindowIsDiscarded` (the
    GameOver module over seeded storage: `_vrfDead` false at `sent + 30 days − 1`, true at
    `sent + 30 days`)
  - `test/fuzz/DeadVrfEnding.t.sol::test_stallAcrossDeadlineWaitsForTheVrfDeadWindow` ("30 days
    unanswered"; storage harness; at `sent + 30 days − 1` the earlier completion deadline has
    already fired, so it orders the two clocks)
  - `test/fuzz/DeadVrfEnding.t.sol::test_retryBitKeepsTheWindowAndTheDay`,
    `::test_middayRequestUnansweredThirtyDaysIsDeadAndStaysLatched` (storage harness)
  - `test/fuzz/DeadVrfEnding.t.sol::test_unansweredMiddayRequestAtDeadlineEndsDeterministically`
    (real engine: a mid-day request unanswered for 30 days ends with the deterministic payout)
  - `test/fuzz/StallDaysNeverHappened.t.sol::test_LateEntropyCannotRescueExpiredProgressDeadline`
  - `test/fuzz/PurchaseDeadline.t.sol::test_FundedPhasesOnlyFaceThirtyDayHardDeadline`
- **Tests: 30-day purchase timeout.**
  - `test/fuzz/PurchaseDeadline.t.sol::test_BothLevelZeroAndLaterLevelsUseThirtyCompletedDays`
    ("completion window stays open for rescue")
  - `test/fuzz/PurchaseDeadline.t.sol::test_day31BlocksPurchaseAndSettlesGameOver` ("unfunded level
    ends after the 30-day deadline")
  - `test/repro/PurchaseTimeoutLateCompletion.t.sol::test_endsWithNextRequestUnanswered`
  - `test/fuzz/PurchaseDeadline.t.sol::test_TimeoutCountsThePendingCreditOfAFrozenPool`,
    `::test_levelPaidWhileFrozenSurvivesTheNextReset` (a level paid over its target while a late day
    is in flight goes on)
  - `test/fuzz/EndingWitnessTarget.t.sol::testFuzz_purchaseTimeoutMatchesTheEngine` (the test suite's
    ending judge agrees with the engine)
- **Tests: loan settlement before the terminal request.**
  - `test/fuzz/TerminalLoanSettlement.t.sol::test_ChunkedSettlementResumesAroundManualRepayment`,
    `::test_DeadVrfAtTheDecisionLeavesLoansUntouched`,
    `::test_HardDeadlineInterruptsTerminalLoanBookWithoutReversingPaidPrefix`
- **Tests: `GO_TIME` and the final sweep.**
  - `test/repro/TerminalPayoutCheckpoints.t.sol::test_SetupRunsOncePotIsPinnedAndTimerWaitsForFinalQuadrant`
    (`GO_TIME` zero after setup, set at payout completion)
  - `test/edge/GameOver.test.js` ("mineFlip before 30 days reports NoWork and preserves the
    unexpired claim window")
  - `test/fuzz/DeadVrfEnding.t.sol::test_claimsCloseAtTheFinalSweep`
  - `test/repro/FinalSweepBoundary.t.sol::test_OneSecondBeforeTheBoundaryNothingIsSwept` (GO_TIME
    stamped by a real hard-stall ending; at `+ 30 days − 1` the miner is Idle, the terminal phase
    itself does not sweep, a balance is still withdrawable), `::test_AtTheBoundaryTheSweepRunsOnce`,
    `::test_AtTheBoundaryTheTerminalPhaseSweeps`

## Accounting

The equations and per-phase transitions are in [Accounting](ACCOUNTING.md).

### Solvency: custody covers obligations

- **Implementation.** `Storage._untrackedYield` (obligation sum); `GameFacade.yieldPoolView`;
  post-game-over `claimablePool` only.
- **Tolerance.** Lido moves whole shares, so each stETH submission or `saveLevelWithSteth` transfer
  can leave custody up to 2 wei below its nominal amount. Against real Lido the check allows exactly that
  (`test/fork/ForkSteth.t.sol::_assertSolvent`, 2 wei per submission and per stETH order;
  `test_lastDayOrdersPayInRealStethAndSaveTheLevel` places three such orders). The solvency suites
  below never rebase the mock token, so it stays at a 1:1 share rate and they check strict cover.
- **Tests.** `test/fuzz/invariant/EthSolvency.inv.t.sol::invariant_ethSolvency`;
  `test/fuzz/invariant/AnyInputSafety.inv.t.sol::invariant_anyInputSafety`;
  `test/fuzz/invariant/DegenesisSolvency.inv.t.sol::invariant_backingCoversObligations`,
  `::invariant_claimablePoolIdentity`;
  `test/fuzz/invariant/MultiLevel.inv.t.sol::invariant_solvencyAcrossLevels`;
  `test/fuzz/invariant/WhaleSybil.inv.t.sol::invariant_solvencyUnderPressure`. Full list in
  [Accounting](ACCOUNTING.md#obligation-equation). The conservation oracles beside them fail on one
  missing wei (`EthSolvency.inv.t.sol::test_reconciliationDetectsMissingWei`,
  `AnyInputSafety.inv.t.sol::test_conservationDetectsMissingWei`).
- **Tests: the surplus ledger.** Before an ending, custody minus the obligation sum changes over
  every handler action by exactly the amounts the two yield sinks log (`VrfFunded.fromYield` and
  four times `YieldSurplusDistributed`), so a credit or payment with no matching debit fails even
  when spare backing exists:
  `test/fuzz/invariant/AnyInputSafety.inv.t.sol::invariant_anyInputSafety` property (h) ("(h)
  SURPLUS LEDGER"), also run by `AnyInputSafetyDegenesis.inv.t.sol`;
  `test/fuzz/invariant/AnyInputSurplus.inv.t.sol` runs the same campaign on a Game that holds a
  yield surplus, so the yield split spends through the ledger;
  `AnyInputSafety.inv.t.sol::test_SurplusLedgerDetectsOneWeiEitherWay` shows the oracle sees one
  wei on either side. The check stops at an ending, where the terminal pot replaces the pools.
- **Tests: the full `claimablePool` identity.** Balance words above their sentinels plus unsplit
  Degenesis volume, Vault budget, redemption reserve, staged BAF reservation and sealed Decimator
  rounds (`test/fuzz/helpers/ClaimablePoolIdentity.sol`):
  `test/repro/ClaimablePoolIdentityComposed.t.sol::test_IdentityHoldsThroughEveryReservation`
  ("claimablePool != balance words + every reservation", at action checkpoints and after every
  successful mining call of a game from the Degenesis deploy day through level 10 that observes
  every reservation live),
  `::test_IdentityIsFalsifiable`;
  `test/fuzz/invariant/AnyInputSafety.inv.t.sol::invariant_anyInputSafety` property (e) ("(e)
  CLAIMABLE IDENTITY"), also run by `AnyInputSafetyDegenesis.inv.t.sol`; AnyInputSafety's measured
  default-profile runs (`_assertCoverage`) reach at most level 2 with no Decimator burn, so the
  staged BAF and sealed Decimator terms are live only in the composed test.

### Exactly-once reserve transfers

| Transfer | Implementation | Tests |
| --- | --- | --- |
| Degenesis cohort split | `DegenerusGameDegenesisModule._splitDegenesisCohorts` (`GD_SPLIT` flag), from `prepareDegenesis_g47` and `splitDegenesis` | `test/fuzz/DegenesisAccounting.t.sol::test_MissedCohorts_FrozenSplit_EmptyAndRepeatedProcessing` ("repeated processing adds nothing"); `test/fuzz/DegenesisBusyWeekIntegration.t.sol::testFuzz_BusyWeekExactlyOnceAndSolvent` (`_onSplit`: "each cohort splits once") |
| Vault budget and sDGNRS AFKing release | `DegenerusGameGameOverModule._handleGameOverDrain` (before `gameOver`; returns early once set) | `test/fuzz/DegenesisTerminal.t.sol::test_HardDeadline_AfterSale_ReleasesOnceIntoFinalPrizes` ("no second release"), `::test_DeadVrfEnding_DuringSale_SplitsThenReleasesOnce` |
| Vault budget spend | `spendDegenesis` (net move equals cost; `DegenesisMaxCostExceeded`) | `test/fuzz/DegenesisVaultSpend.t.sol::testFuzz_SpendLeavesNoCashout`; `test/fuzz/invariant/DegenesisSolvency.inv.t.sol::invariant_degenesisEthConservation` |
| BAF reservation | `runBafJackpot`, `runBafAwards`, `_releaseBafReserve`; game-over latch (`jackpotWork.kind == 7`) | `test/fuzz/BafStagedResume.t.sol::test_EmptyBracketReturnsTheWholeReservation` (`_checkResidue`: "claimablePool releases exactly the residue"); `test/fuzz/BafStagedGameOver.t.sol::test_LatchReleasesTheUncreditedReservationAndTheEndingDistributesIt` ("claimablePool releases exactly work.paid"); `test/fuzz/BafStagedSkip.t.sol::test_X0LosingFlipSkipsWithoutAStage` |
| Sealed Decimator reservation | A sealed round's pool stays in `claimablePool` at an ending, is unpayable once the terminal bit or liveness holds (`_rngConsumerStage` returns 0), and is released with `claimablePool = 0` at `DegenerusGameGameOverModule._handleFinalSweep`, which splits it with the remainder across the Vault, sDGNRS and GNRUS | `test/repro/ClaimablePoolIdentityComposed.t.sol::test_IdentityHoldsThroughEveryReservation` (the identity counts sealed Decimator rounds while the game is live); `test/fuzz/ReviewFixes0924.t.sol::test_legIdlesDuringLiveness` ("no credit once liveness triggers", "the reservation stays reserved for the sweep"), `::test_legIdlesAfterGameOver` ("no credit after game over"), `::test_SweepDoesNotWaitForPendingBattle` ("sweep ran with a battle queued", "the unsettled battle credits nothing") |
| Redemption reserve | `_closeRedemptionBatch`, `_releaseRedemptionReserve` | `test/repro/RedemptionReserve.t.sol::testSettlingReserveCountsOnceInBackingPreview` ("preview counts the reserve exactly once"), `::testLeftoverReturnsAndNextClosePricesIt` ("next close includes released leftovers in price"; Game claimable plus reserve conserved across the release and the next close); `test/invariant/RedemptionAccounting.t.sol::invariant_INV_02_EthConservationExact` (sDGNRS side) |

### Settled loans retire exactly once

A hard-stall ending leaves unsettled loans open; it does not reverse completed settlements or
settle the remaining loans later.

- **Implementation.** `GamePurchase._borrow`, `_repay` (`LOAN_RETAINED`, swap-pop of the due list);
  `DegenerusGameAdvanceModule._settleLoans`, `_autoRepayLoan`, `_settleTerminalLoans`;
  `DegenerusGameGameOverModule.seizeLoan`. Repayment and borrowing revert after game over.
- **Tests.**
  - `test/fuzz/TerminalLoanConservation.t.sol::testFuzz_SettlementMovesNoEth` ("each loan settles
    exactly once")
  - `test/fuzz/LoanSeizure.t.sol::test_ManyLoansSeizeAcrossBoundedChunks` ("each loan seized exactly
    once")
  - `test/fuzz/TerminalLoanSettlement.t.sol::test_ChunkedSettlementResumesAroundManualRepayment`
    ("manual repayment closes the loan once", "each remaining loan seized exactly once"),
    `::testFuzz_RandomBookSettlesOnceAtTheRepaymentPrice`
  - `test/fuzz/AccountLoans.t.sol::test_RepaidLoanIsNeverSeized`,
    `::test_GameOverClosesRepaymentOfALoanTheEndingLeftOpen`, `::test_GameOverBlocksBorrow`,
    `::test_BorrowStaysClosedThroughHardStall`, `::testFuzz_DueListSwapAndPop`
  - `test/fuzz/invariant/LoanAccounting.inv.t.sol::invariant_closedLoansPaidSpecOrSeized`,
    `::invariant_ownershipAndDueLists`

## Player state

### AFKing days are never billed as missed

- **Implementation.** `DegenerusQuests._questSyncState` and `_effectiveBaseStreak` bill misses only
  when `state.afkingSince == 0`; `beginAfking` syncs (billing the pre-run gap) before setting
  `afkingSince`; `finalizeAfking(id, earnedStreak, afkingCoveredDay)` is idempotent, anchors
  `lastActiveDay` at a delivered reward endpoint and stamps that day as credited
  (`lastCompletedDay`), leaves the anchor of a run that ends on its start day (anchoring an
  account with no anchor that hands back a streak the day before), and clears `afkingSince`;
  `GameAfkingModule._finalizeAfking` passes `_afkingEndpoint()`.
- **Tests.**
  - `test/repro/AfkingMidRunShieldBurn.t.sol::test_MidRunManualActionBurnsNoShield` ("a mid-run
    manual action bills no run-covered day")
  - `test/repro/AfkingMidRunShieldBurn.t.sol::test_MidRunManualActionKeepsHighWaterAndGrantsNoCentury`
    ("mid-run high-water untouched by the manual action", "no re-granted century shields")
  - `test/repro/QuestStreakStallForgiveness.t.sol::test_FinalizeDeliveredAheadRetainsPreRequestCoverage`
    ("finalize is idempotent")
  - Same-day neighbour (a manual completion during a run leaves the streak unchanged):
    `test/fuzz/V56QuestNonPerturb.t.sol::testStreakNeutralDuringAfkingSlot0`,
    `::testStreakNeutralIsGatedByAfkingActiveOnly`
  - End-day neighbour (after a run is cancelled on a day it delivered, a manual primary that day
    is streak-neutral and unpaid; a run cancelled on its start day leaves the day open):
    `test/fuzz/AfkingSubscribeDayCredit.t.sol::test_CancelAfterThePassThenBuyCreditsTheEndDayOnce`
    ("no second streak point for the day"),
    `::test_CancelOnTheStartDayThenBuyStillCreditsTheDay`,
    `::test_CancelAfterThePassThenResubscribeCannotDoubleCredit`
  - Complement (outside a run, misses consume shields once and beyond shields decay against the Game
    day):
    `test/repro/QuestStreakStallForgiveness.t.sol::test_MissedLogicalDaysConsumeShieldsExactlyOnce`

### The routed ticket level never steps back; FLIP buys only full pools

- **Implementation.** `Storage._activeTicketLevel` (from the request that ends a purchase phase,
  `lastPurchaseDay && rngLockedFlag` with no jackpot flag, buys route to the promoted `level`
  unless that request is its final jackpot request) and `DegenerusGameLens._activeTicketLevelMirror`;
  `GamePurchase._redeemFlipFor` (a FLIP buy routed to `level + 1` needs the purchase window; one
  routed to a century `level` reverts, so `prepareRequestBoundary` forces no FLIP ticket quest there);
  `GamePurchase.borrow` and `DegenerusGameLens.previewBorrow` (no ticket half from that request).
- **Tests.**
  - `test/fuzz/PromotionIntervalRouting.t.sol::test_RoutedLevelNeverStepsBackAcrossTheLevel`,
    `::test_IntervalRoutesBuysToThePromotedLevel`,
    `::test_TurboPromotingRequestRoutesBuysToTheNextLevel`
  - FLIP: `::test_FlipRedeemInTheIntervalQueuesAtThePromotedLevel`,
    `::test_FlipRedeemOnJackpotDaysNeedsNoWindow`,
    `::test_FlipRedeemAfterTheFinalJackpotRequestWaitsForTheNextTarget`,
    `::test_FlipRedeemBeforeThePurchaseTargetReverts`,
    `::test_CenturyFlipRedeemClosesWhenItsJackpotsBegin`,
    `::test_CenturyTurboFlipRedeemClosesAtTheSameRequest`,
    `::test_ForcedFlipMintQuestCompletesInTheInterval`,
    `::test_ForcedFlipMintQuestCompletesAfterConsolidation`; the purchase-phase window gate:
    `test/fuzz/FlipRedeemWindow.t.sol`
  - Records: `::test_LevelCountCreditsTwoLevelsAcrossTheClosingLevel`,
    `::test_IntervalPrimaryQuestContinuesTheMintStreak`,
    `::test_IntervalLazyPassContinuesTheMintStreak`
  - Loans: `::test_IntervalLoanPaysNoTicketHalf`, `::test_TurboPromotionLoanPaysNoTicketHalf`,
    `::test_LatePurchasePhaseLoanPaysTheTicketHalf` (each compares `previewBorrow` with `borrow`)
  - Interval tickets and requests: `::test_IntervalTicketsAreDrawnBeforeTheLastDrawAndNotStranded`,
    `::test_RetriedIntervalRequestKeepsTheIntervalRules`,
    `::test_IntervalFoilPackJoinsThePromotedLevelAtItsPrice`,
    `::test_FoilPackIsOnePerLevelAndTheNextLevelOpensAtTheFinalRequest`
  - Lens: `test/fuzz/LensParity.t.sol::testFuzz_activeTicketLevel_parity`,
    `::test_activeTicketLevel_promotionInterval`;
    `PromotionIntervalRouting.t.sol::test_PreviewBorrowTicketHalfMatchesBorrowAcrossPhaseFlags`
  - Level quest: `test/fuzz/LevelQuestGateAndStreakReturn.t.sol` (lapsed and live streak gates,
    the level-quest price of interval purchases and foil packs, and the purchase handler's
    post-action streak)

### WWXRP claim window

Day `d`'s draw opens when word `d+1` is recorded and closes at the day-`(d+3)` daily request,
before a day-`(d+3)` entry can reuse day `d`'s storage bank.

- **Implementation.** `WWXRP._drawClaimOpen` (Game slot 0 bits 24..47 `dailyIdx <= d + 2`), with
  each caller's `rngWordForDay(d + 1) != 0`; callers `findWinningEntry`, `previewOutcome`, `claim`
  (reverts `WordUnavailable`).
- **Tests.**
  - `test/repro/WwxrpBankReuseTail.t.sol::test_ClaimWindowClosesAtDayPlus3RequestBeforeBankReuse`
    ("control claim paid on day d+2", "finder closed at the d+3 request", "preview closed at the d+3
    request")
  - `test/fuzz/WWXRPRecycling.t.sol::test_VrfStallCannotPayExpiredDrawOrNewDrawWithOldWord` (WWXRP
    against a Game mock)

## Build profiles

### Storage layout identity across profiles

- **Implementation.** Both Game shells (`contracts/profiles/eip170/Eip170Game.sol`,
  `contracts/profiles/glamsterdam/GlamsterdamGame.sol`) inherit `DegenerusGameStorage`.
  `scripts/layout/storage_layout_oracle.sh` compares the Game, standalone state contracts and
  modules with `scripts/layout/golden/`; `scripts/layout/check_recursive_layout.py` compares every
  delegatecall module of the selected profile (from its deployment manifest) and the
  CrapsBattle/JackpotBattle pair with the shared layout, including nested members.
- **Tests.**
  - `test/unit/test_recursive_layout.py` (`test_expected_modules_come_from_deployment_registry` pins
    the Glamsterdam module set and the size and three members of the EIP-170 set; checker self-tests
    for packed and nested member changes)
  - `test/fuzz/StorageSlotPins.t.sol::test_ProductionGameSlotConstants`;
    `test/fuzz/StorageFoundation.t.sol::testSlot0FieldOffsets`
  - Hosted CI, `.github/workflows/ci.yml` job `foundry-build`, step "EIP-170 profile sizes and layout
    identity": selects the `eip170` profile, builds `contracts/`, checks the EIP-170 size
    limits, runs both layout gates on that build, and runs
    `check_recursive_layout.py --baseline forge-out-production`, which fails on any layout
    difference between the two profiles' builds for every contract they share
    (DegenerusGame, every Game and Craps delegate, Coinflip, the standalone state contracts)
