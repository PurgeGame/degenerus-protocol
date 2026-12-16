# Gas x multiplier sweeps (branch rng-gasroute-tests-1215, contracts untouched)

Base a36a59737. Every table below is aggregated from the forge logs named in the text (the logs are
kept outside the repository, under the coordinator's gasroute log directory). One row is one
route, dependency cost model and meter mode, summed over its configurations (scenarios, allowance
gaps, multipliers). A configuration is one full sweep.

## Method

- A probe runs the route once at a chosen gas under a state snapshot and restores it. Its outcome
  is classified: REVERT (the call reverted; counted by kind below), SUCCESS (state digest equal to the
  ample-gas reference and the intended outcome), DEFERRAL (returned with the digest of the untouched
  state), FAILURE (any other returned state, including a state equal to the reference that is not the
  intended outcome).
- Schedule per configuration: a 1.5x grid to find the first state change, the ample reference (raised
  until the intended outcome appears), a bisection for the edge, a 2% geometric schedule from 20k gas
  to three times the edge (or the route's ample region), and, for every adjacent pair of probes of a
  different class (revert classes carry their selector), a bisection to the exact transition and a
  dense scan (1k gas steps, half width 20k) around it, plus a dense window around the edge. Every
  probe, including those of the bisections, is classified and counted. The terminal stages use
  a coarser schedule (8% ratio, 2k steps, half width 8k) because each probe runs a completion drive.
- Multipliers 0.25x, 1x, 1.5x, 2x, 4x, 10x, 100x and the u32 maximum, in both meter modes where the
  route has them, with allowance gaps 0 and 500k for the vrf and AFKing routes.
- Dependency cost models (the mock dependency spends its need in total, state writes included, and
  fails with "starved" when entered with less): free, need = minimum / 1.2, need = the declared
  minimum. Controls raise the cost until a failure appears.
- Guards for a clean configuration: no FAILURE, no revert whose selector is neither the protocol's
  own gas refusal nor empty data (a route whose dependency failure propagates accepts any revert),
  and a nonzero edge (only the u32-maximum multiplier in continuation mode may have none, because
  scaling saturates and every point reverts or defers).
- An empty-data revert is an out-of-gas inside the call. It is counted as a REVERT (nothing commits)
  and not as the protocol's own refusal; the selector guard allows exactly that case. Its highest gas
  is reported in the table (max OOG-revert gas).

## Results

### vrf-topup (coordinator read and native funding in the level-entry distribution)

Log: rerun.log. The 1.3x control finds failure points (the top-up skipped, the surplus split).

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| vrf-topup CONTROL need=1.3*min | first-unit | 32 | 25096 | 12192/2840/0/0 | 7224 | 416 | 2424 | 288 | 525699 | 477129 | 477129 |
| vrf-topup CONTROL need=1.3*min | continuation | 32 | 17436 | 10413/0/0/0 | 6055 | 174 | 794 | 60 | 0 | 722184 | 1505406 |
| vrf-topup free | first-unit | 32 | 13088 | 6272/0/0/0 | 6816 | 0 | 0 | 32 | 0 | 317775 | 317775 |
| vrf-topup free | continuation | 32 | 15956 | 9825/0/0/0 | 6131 | 0 | 0 | 28 | 0 | 535660 | 1318882 |
| vrf-topup need=min | first-unit | 32 | 14400 | 6456/864/0/0 | 7080 | 0 | 0 | 48 | 420639 | 406303 | 406303 |
| vrf-topup need=min | continuation | 32 | 15958 | 9865/0/0/0 | 6093 | 0 | 0 | 28 | 0 | 623829 | 1407051 |
| vrf-topup need=min/1.2 | first-unit | 32 | 13664 | 6728/0/0/0 | 6936 | 0 | 0 | 32 | 0 | 389012 | 389012 |
| vrf-topup need=min/1.2 | continuation | 32 | 15958 | 9868/0/0/0 | 6090 | 0 | 0 | 28 | 0 | 606897 | 1390119 |

### yield-steth-read (the stETH balance read that opens the distribution)

Log: rerun.log. The yield-steth-read control (stETH read at 10x cost, probed on a geometric
ladder) passes: it finds full skips (no ledger change) and no partial distribution.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| yield-steth-read free | first-unit | 32 | 13088 | 6272/0/0/0 | 6816 | 0 | 0 | 32 | 0 | 317775 | 317775 |
| yield-steth-read free | continuation | 32 | 15956 | 9825/0/0/0 | 6131 | 0 | 0 | 28 | 0 | 535660 | 1318882 |
| yield-steth-read need=min | first-unit | 32 | 13656 | 6512/0/0/0 | 7144 | 0 | 0 | 32 | 0 | 359346 | 359346 |
| yield-steth-read need=min | continuation | 32 | 15952 | 9832/0/0/0 | 6120 | 0 | 0 | 28 | 0 | 577231 | 1360453 |
| yield-steth-read need=min/1.2 | first-unit | 32 | 13664 | 6464/0/0/0 | 7200 | 0 | 0 | 32 | 0 | 350862 | 350862 |
| yield-steth-read need=min/1.2 | continuation | 32 | 15956 | 9835/0/0/0 | 6121 | 0 | 0 | 28 | 0 | 568747 | 1351969 |

### afking-pull (the stETH pull whose failure expires an ordinary member)

Log: afk2.log. Both scenarios (box member and ticket member). The 10x control finds expiries.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| AFK CONTROL need=10*min | first-unit | 2 | 1140 | 492/0/0/0 | 318 | 0 | 330 | 4 | 0 | 0 | 7142071 |
| AFK free | first-unit | 33 | 16899 | 5472/0/0/0 | 6332 | 5095 | 0 | 31 | 0 | 1124769 | 1360606 |
| AFK need=min | first-unit | 33 | 16899 | 5472/0/0/0 | 6332 | 5095 | 0 | 31 | 0 | 1124769 | 1360606 |
| AFK need=min/1.2 | first-unit | 33 | 16899 | 5472/0/0/0 | 6332 | 5095 | 0 | 31 | 0 | 1124769 | 1360606 |
| AFK CONTROL need=10*min | continuation | 1 | 573 | 0/0/0/0 | 166 | 268 | 139 | 2 | 0 | 0 | 7142502 |
| AFK free | continuation | 32 | 16772 | 435/0/0/0 | 6130 | 10207 | 0 | 32 | 0 | 1125318 | 1994264 |
| AFK need=min | continuation | 32 | 16772 | 435/0/0/0 | 6130 | 10207 | 0 | 32 | 0 | 1125318 | 1994264 |
| AFK need=min/1.2 | continuation | 32 | 16772 | 435/0/0/0 | 6130 | 10207 | 0 | 32 | 0 | 1125318 | 1994264 |

### midday selection read (the coordinator subscription read before a mid-day request)

Log: rerun.log. A failed read is a permitted deferral, so the control (10x cost) raises the
deferral count.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| midday-selection-read free (control base) | first-unit | 16 | 7568 | 4219/0/0/0 | 3349 | 0 | 0 | 16 | 0 | 1096702 | 1096585 |
| midday-selection-read free (control base) | continuation | 16 | 9025 | 320/72/0/0 | 3122 | 5511 | 0 | 28 | 7528 | 842550 | 2697857 |
| midday-selection-read CONTROL need=10*min | first-unit | 16 | 11857 | 3560/0/0/2640 | 3310 | 2347 | 0 | 80 | 0 | 5810856 | 5810739 |
| midday-selection-read CONTROL need=10*min | continuation | 16 | 9439 | 320/72/0/0 | 3111 | 5936 | 0 | 28 | 7528 | 5900104 | 6601621 |
| MIDDAY free | first-unit | 16 | 7568 | 4219/0/0/0 | 3349 | 0 | 0 | 16 | 0 | 1096702 | 1096585 |
| MIDDAY free | continuation | 16 | 9025 | 320/72/0/0 | 3122 | 5511 | 0 | 28 | 7528 | 842550 | 2697857 |
| MIDDAY need=min | first-unit | 16 | 7568 | 4283/0/0/0 | 3285 | 0 | 0 | 16 | 0 | 1142688 | 1142571 |
| MIDDAY need=min | continuation | 16 | 9027 | 320/72/0/0 | 3121 | 5514 | 0 | 28 | 7528 | 882392 | 2737699 |
| MIDDAY need=min/1.2 | first-unit | 16 | 7568 | 4246/0/0/0 | 3322 | 0 | 0 | 16 | 0 | 1133984 | 1133867 |
| MIDDAY need=min/1.2 | continuation | 16 | 9027 | 320/72/0/0 | 3106 | 5529 | 0 | 28 | 7528 | 873773 | 2729080 |

### miner dispatch (growth settlement pass, then the mid-day request pass)

Log: rerun.log. See the limits below: this sweep shows end-state convergence after a follow-up
call, not a dispatched worker failing.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| miner-dispatch free | continuation | 16 | 8794 | 712/164/0/0 | 7918 | 0 | 0 | 16 | 7528 | 22845 | 22469 |
| miner-dispatch need=min | continuation | 16 | 8794 | 712/164/0/0 | 7918 | 0 | 0 | 16 | 7528 | 22845 | 22469 |
| miner-dispatch need=min/1.2 | continuation | 16 | 8794 | 712/164/0/0 | 7918 | 0 | 0 | 16 | 7528 | 22845 | 22469 |

### payout fallbacks (stETH read, transfer, approve, depositSteth, ETH call; failure reverts the claim)

Log: rerun.log. The 10x control moves the success edge (3.6M to 6.7M gas), so the dependencies are
reached.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| payout free (control base) | first-unit | 4 | 1547 | 456/0/0/0 | 1091 | 0 | 0 | 4 | 0 | 0 | 0 |
| payout CONTROL need=10*min | first-unit | 4 | 2305 | 50/0/1399/0 | 856 | 0 | 0 | 5 | 0 | 0 | 0 |
| payout free | first-unit | 4 | 1547 | 456/0/0/0 | 1091 | 0 | 0 | 4 | 0 | 0 | 0 |
| payout need=min | first-unit | 4 | 1933 | 202/0/859/0 | 872 | 0 | 0 | 8 | 0 | 0 | 0 |
| payout need=min/1.2 | first-unit | 4 | 2121 | 224/0/1009/0 | 888 | 0 | 0 | 13 | 0 | 0 | 0 |

### foil spin (delegatecall into the box-spin resolver; failure reverts the claim)

Log: rerun.log. The resolver stub counts its calls in the game storage, inside the digest.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| foil-spin free (control base) | first-unit | 8 | 3407 | 520/590/0/0 | 2297 | 0 | 0 | 16 | 57411 | 0 | 0 |
| foil-spin CONTROL need=10*min | first-unit | 8 | 5384 | 3161/440/0/0 | 1783 | 0 | 0 | 16 | 37713 | 0 | 0 |
| foil-spin free | first-unit | 8 | 3407 | 520/590/0/0 | 2297 | 0 | 0 | 16 | 57411 | 0 | 0 |
| foil-spin need=min | first-unit | 8 | 4292 | 2130/440/0/0 | 1722 | 0 | 0 | 16 | 37713 | 0 | 0 |
| foil-spin need=min/1.2 | first-unit | 8 | 4296 | 2109/440/0/0 | 1747 | 0 | 0 | 16 | 37713 | 0 | 0 |

### GNRUS redeem (stETH balance read before the claim, :390, and after it, :400)

Log: gasroute-gnrus.log. Scenario pulls-claimable-in-steth settles the payout from the read after
the claim, so the 10x control there isolates :400.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| gnrus-redeem CONTROL need=10*min | first-unit | 3 | 1709 | 426/10/350/0 | 533 | 0 | 390 | 9 | 9055061 | 0 | 0 |
| gnrus-redeem free | first-unit | 3 | 1185 | 447/0/0/0 | 738 | 0 | 0 | 3 | 0 | 0 | 0 |
| gnrus-redeem need=min | first-unit | 3 | 1533 | 580/19/217/0 | 717 | 0 | 0 | 9 | 912000 | 0 | 0 |
| gnrus-redeem need=min/1.2 | first-unit | 3 | 1378 | 488/2/201/0 | 687 | 0 | 0 | 6 | 758311 | 0 | 0 |

### terminal stages (request, application, drain batches, payout)

The ending has six stages with work (stages 0 to 5; stage 6 onwards has none, so the test
functions for later stages sweep nothing). Per stage, each probe is followed by a completion drive
and judged on the whole world; the oracle answers a request with a word that depends only on the
request id. The free-cost rows leave out the stage 6 to 9 lines of an earlier run of the same test
that had no work to sweep.

| route / dependency cost | mode | configs | points | revert (protocol/empty-OOG/other/unexpected) | success | deferral | FAILURE | transitions refined | max OOG-revert gas | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|---|---|
| terminal free | first-unit | 48 | 8245 | 1763/0/0/0 | 6482 | 0 | 0 | 66 | 0 | 16810 | 16604 |
| terminal need=min/1.2 | first-unit | 48 | 8253 | 1768/0/0/0 | 6485 | 0 | 0 | 66 | 0 | 16810 | 16604 |
| terminal need=min | first-unit | 48 | 8253 | 1776/0/0/0 | 6477 | 0 | 0 | 66 | 0 | 16810 | 16604 |
| terminal CONTROL need=10*min | first-unit | 6 | 877 | 124/0/0/0 | 753 | 0 | 0 | 6 | 0 | 16810 | 16604 |

## Reach proofs

- `test_Reach_afking_pull()` (afk2.log): pass
- `test_Reach_payout_fallbacks()` (rerun.log): pass
- `test_Reach_vrf_topup_and_yield_steth_read()` (rerun.log): pass
- `test_Reach_midday_selection_read()` (rerun.log): pass
- `test_Reach_gnrus_redeem_second_read()` (reach.log): pass
- `test_Reach_terminal_request_and_drain()` (reach2.log): pass

Terminal reach: the request reaches the coordinator through the cost-bearing mock, the game-over
module runs, and the ticket drain delegatecall runs (state-diff recording, reach2.log). GNRUS
reach: two stETH balance reads of GNRUS in the pulls-claimable-in-steth scenario (:390 and :400),
counted by expectCall. The vrf, afking, midday and payout reaches use expectCall on each
dependency plus a gas measurement of the mock.

## Limits and what is not claimed


- Miner dispatch (GameMiner._mineFlip:213/214): no test shows a later worker being dispatched,
  failing and rolling back. The sweep shows that a mineRun whose first pass is the growth settlement
  converges to the same end state after one more ample-gas call at every probed gas; its deferrals
  can all be breaks taken before the dispatch. The claim is dropped, and :213 is only ever reached as
  the first pass.
- _resumeDecimatorEth:432: revert-only (re-raise); covered by the worker-dispatch sweep. No dedicated
  sweep.
- Midday: the digest covers the request writes (credit, request id, lootbox packing, coordinator) and
  not the other writes the facts attach to the midday route.
- sDGNRS._payGameOverValue:1141/1145 and CrapsBattleCore._seatBody:1571: not swept.
- _refillVrfNative and the library-line key BoundedCall.callValueRemaining:44: not swept; the vrf-topup
  sweep does not cover the daily refill.
- Mock dependencies only. There is no mainnet fork RPC in this environment. Fork coverage of vrf-topup,
  yield-steth-read and afking-pull exists on the branch rng-mine-gasmin-1214 (ForkDependencyEntryGas
  and ForkDependencyGasBoundary).
- Mock leniency: the mocks admit an entry with 3,000 gas less than the need and the accounts in the
  probe state are warm, so need = minimum tests about the minimum less 5.5k gas; the contracts' own
  margin (minimum/63 plus 10k) exceeds that.
- Out-of-gas window: with a dependency that spends its whole minimum, a first-unit call just below the
  edge reverts with empty data (out of gas after the dependency returns) instead of the protocol's
  refusal; the highest such gas is in the tables. It is a revert: nothing commits.

## Controls

A sweep that never finds a failure proves nothing unless it can. Controls: vrf-topup at 130
percent of the minimum, afking-pull at 10x, gnrus-redeem at 10x (including the read after the
claim), yield-steth-read at 10x (full skips only), midday at 10x (more deferrals), payout and foil
at 10x (the success edge moves up). The terminal control only checks that a coordinator costing
ten times the request minimum still never changes the end state.

## Test results

Final status of each test function; a later log supersedes an earlier one (the first terminal
reach run and the first AFKing run failed on fixture and digest problems that were fixed; the
first free-cost terminal run sat at the per-test gas limit and was split into stage ranges).

- `test_Control_afking_pull_cost_above_minimum()` (afk2.log): pass
- `test_Reach_afking_pull()` (afk2.log): pass
- `test_Sweep_afking_pull_free()` (afk2.log): pass
- `test_Sweep_afking_pull_need_min()` (afk2.log): pass
- `test_Sweep_afking_pull_need_min_over_1p2()` (afk2.log): pass
- `test_Control_payout_fallbacks_cost_moves_the_edge()` (rerun.log): pass
- `test_Reach_payout_fallbacks()` (rerun.log): pass
- `test_Sweep_payout_fallbacks_free()` (rerun.log): pass
- `test_Sweep_payout_fallbacks_need_min()` (rerun.log): pass
- `test_Sweep_payout_fallbacks_need_min_over_1p2()` (rerun.log): pass
- `test_Control_foil_spin_cost_moves_the_edge()` (rerun.log): pass
- `test_Sweep_foil_spin_free()` (rerun.log): pass
- `test_Sweep_foil_spin_need_min()` (rerun.log): pass
- `test_Sweep_foil_spin_need_min_over_1p2()` (rerun.log): pass
- `testFuzz_vrf_topup_any_gas_any_multiplier(uint32,uint256,bool,bool,uint256)` (rerun.log): pass
- `test_Control_vrf_topup_cost_above_minimum()` (rerun.log): pass
- `test_Control_yield_steth_read_cost_above_minimum()` (rerun.log): pass
- `test_Reach_vrf_topup_and_yield_steth_read()` (rerun.log): pass
- `test_Sweep_vrf_topup_free()` (rerun.log): pass
- `test_Sweep_vrf_topup_need_min()` (rerun.log): pass
- `test_Sweep_vrf_topup_need_min_over_1p2()` (rerun.log): pass
- `test_Sweep_yield_steth_read_free()` (rerun.log): pass
- `test_Sweep_yield_steth_read_need_min()` (rerun.log): pass
- `test_Sweep_yield_steth_read_need_min_over_1p2()` (rerun.log): pass
- `test_Control_midday_selection_read_cost_above_minimum()` (rerun.log): pass
- `test_Reach_midday_selection_read()` (rerun.log): pass
- `test_Sweep_midday_selection_read_free()` (rerun.log): pass
- `test_Sweep_midday_selection_read_need_min()` (rerun.log): pass
- `test_Sweep_midday_selection_read_need_min_over_1p2()` (rerun.log): pass
- `test_Sweep_miner_dispatch_worker_free()` (rerun.log): pass
- `test_Sweep_miner_dispatch_worker_need_min()` (rerun.log): pass
- `test_Sweep_miner_dispatch_worker_need_min_over_1p2()` (rerun.log): pass
- `testFuzz_afking_pull_any_gas_any_multiplier(uint32,uint256,bool,bool,uint256,uint8)` (afk2.log): pass
- `test_Control_gnrus_redeem_read_cost_above_minimum()` (gasroute-gnrus.log): pass
- `test_Sweep_gnrus_redeem_read_free()` (gasroute-gnrus.log): pass
- `test_Sweep_gnrus_redeem_read_need_min()` (gasroute-gnrus.log): pass
- `test_Sweep_gnrus_redeem_read_need_min_over_1p2()` (gasroute-gnrus.log): pass
- `test_Reach_gnrus_redeem_second_read()` (reach.log): pass
- `test_Reach_terminal_request_and_drain()` (reach2.log): pass
- `test_Sweep_terminal_stages_free_a()` (gasroute-t-free.log): pass
- `test_Sweep_terminal_stages_free_b()` (gasroute-t-free.log): pass
- `test_Sweep_terminal_stages_free_c()` (gasroute-t-freec.log): pass
- `test_Sweep_terminal_stages_need_min_over_1p2_a()` (gasroute-t-min12.log): pass
- `test_Sweep_terminal_stages_need_min_over_1p2_b()` (gasroute-t-min12.log): pass
- `test_Sweep_terminal_stages_need_min_over_1p2_c()` (gasroute-t-min12.log): pass
- `test_Sweep_terminal_stages_need_min_a()` (gasroute-t-min.log): pass
- `test_Sweep_terminal_stages_need_min_b()` (gasroute-t-min.log): pass
- `test_Sweep_terminal_stages_need_min_c()` (gasroute-t-min.log): pass
- `test_Control_terminal_stages_cost_above_minimum()` (gasroute-t-ctl.log): pass
