# Gas x multiplier sweeps (branch rng-gasroute-tests-1215, base a36a59737, contracts untouched)

Run `full2` (mock dependencies, `--profile default`). Points = probes at distinct (gas, multiplier, mode, allowance gap, scenario).
REVERT = call reverted (all with InsufficientExecutionGas; none empty/OOG), SUCCESS = state digest equals the ample-gas outcome,
DEFERRAL = call returned with state digest equal to the untouched state (permitted only where noted), FAILURE = any other returned state.

Multipliers: 0.25x, 1x, 1.5x, 2x, 4x, 10x, 100x, u32 max. Both modes (first-unit permission, continuation). Allowance gap 0 and 500k (VRF, AFK).

| route / dependency cost | mode | configs | points | revert | success | deferral | FAILURE | edge 0.25x | edge 1x |
|---|---|---|---|---|---|---|---|---|---|
| MIDDAY CONTROL need=1.3*min | first-unit | 16 | 4136 | 784 | 3352 | 0 | 0 | 1157877 | 1157760 |
| MIDDAY CONTROL need=1.3*min | continuation | 16 | 3104 | 18 | 2290 | 796 | 0 | 1039176 | 2752974 |
| MIDDAY free | first-unit | 16 | 4176 | 768 | 3408 | 0 | 0 | 1096702 | 1096585 |
| MIDDAY free | continuation | 16 | 3139 | 18 | 2325 | 796 | 0 | 842550 | 2697857 |
| MIDDAY need=min | first-unit | 16 | 4128 | 768 | 3360 | 0 | 0 | 1142688 | 1142571 |
| MIDDAY need=min | continuation | 16 | 3130 | 18 | 2316 | 796 | 0 | 882392 | 2737699 |
| MIDDAY need=min/1.2 | first-unit | 16 | 4144 | 768 | 3376 | 0 | 0 | 1133984 | 1133867 |
| MIDDAY need=min/1.2 | continuation | 16 | 3132 | 18 | 2318 | 796 | 0 | 873773 | 2729080 |
| VRF CONTROL need=1.3*min | first-unit | 32 | 8192 | 1072 | 6704 | 0 | 416 | 477125 | 477125 |
| VRF CONTROL need=1.3*min | continuation | 32 | 6383 | 1339 | 4795 | 0 | 249 | 722180 | 1505402 |
| VRF free | first-unit | 32 | 7552 | 1440 | 6112 | 0 | 0 | 317731 | 317731 |
| VRF free | continuation | 32 | 6398 | 1586 | 4812 | 0 | 0 | 535616 | 1318838 |
| VRF need=min | first-unit | 32 | 7904 | 1472 | 6432 | 0 | 0 | 406259 | 406259 |
| VRF need=min | continuation | 32 | 6388 | 1586 | 4802 | 0 | 0 | 623785 | 1407007 |
| VRF need=min/1.2 | first-unit | 32 | 7808 | 1472 | 6336 | 0 | 0 | 388968 | 388968 |
| VRF need=min/1.2 | continuation | 32 | 6390 | 1586 | 4804 | 0 | 0 | 606853 | 1390075 |
| AFK CONTROL need=1.3*min | first-unit | 32 | 6272 | 865 | 4669 | 738 | 0 | 1124769 | 1360606 |
| AFK CONTROL need=1.3*min | continuation | 32 | 6202 | 139 | 4588 | 1475 | 0 | 1125318 | 1994264 |
| AFK free | first-unit | 32 | 6272 | 865 | 4669 | 738 | 0 | 1124769 | 1360606 |
| AFK free | continuation | 32 | 6202 | 139 | 4588 | 1475 | 0 | 1125318 | 1994264 |
| AFK need=min | first-unit | 32 | 6272 | 865 | 4669 | 738 | 0 | 1124769 | 1360606 |
| AFK need=min | continuation | 32 | 6202 | 139 | 4588 | 1475 | 0 | 1125318 | 1994264 |
| AFK need=min/1.2 | first-unit | 32 | 6272 | 865 | 4669 | 738 | 0 | 1124769 | 1360606 |
| AFK need=min/1.2 | continuation | 32 | 6202 | 139 | 4588 | 1475 | 0 | 1125318 | 1994264 |

Dependency cost models: free; need = declared minimum / 1.2 (83%); need = the declared minimum (100%); controls above.
A mock dependency spends its need in TOTAL (its own state writes included) and fails ("starved") when entered with less gas than it needs.
The edge is the lowest gas whose outcome equals the ample-gas outcome (admission is by fixed minimum, so it does not move with the cost model).

Controls (the sweep must see a failure when the premise breaks):
- vrf-topup: dependencies at 130% of their minimum: FAILURE>0 (416 first-unit, 249 continuation points).
- afking-pull: 130% stays inside the 1M outer admission headroom (0 failures); the control is 10x cost (see full3).
- yield-steth-read: a read at 10x its minimum is a full skip (noop), never a partial distribution (full3).
- midday read: a failed selection read is a permitted deferral, so the control is that 10x cost raises the deferral count (full3).

Reach proofs: `test_Reach_*` run each route at ample gas under `vm.expectCall` for every dependency call the sweep stresses and
measure that each cost-bearing mock really spends its need when called directly.

Not covered here: a mainnet fork (no RPC in this environment; see rng-mine-gasmin-1214 ForkDependencyEntryGas / ForkDependencyGasBoundary for vrf-topup, yield-steth-read, afking-pull).
