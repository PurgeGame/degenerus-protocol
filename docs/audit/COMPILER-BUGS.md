# Compiler bugs published for the pinned release

The build uses Solidity 0.8.38 with via IR, 1,000 optimizer runs and EVM Osaka, in both
`foundry.toml` and `hardhat.config.js`. Solidity's `bugs_by_version.json` lists four entries for
0.8.38. `scripts/check-compiler-bugs.py` (`make check-compiler-bugs`) pins that list and re-checks
each entry; with `--online` it also compares the pinned list with the published one.

| Entry | Severity | Why it does not affect this build | Check |
| --- | --- | --- | --- |
| `OverlappingRecursiveStorageStructCopyCorruption` and its via-IR twin (SOL-2026-8) | medium | Needs a struct type that contains a dynamic array of its own type, directly or through other structs. No struct here does. | `recursive_struct_arrays` scans every struct in `contracts/` |
| `ABIDecodeStaticArrayMemoryAliasing` (SOL-2026-9) | very low | ABI coder v1 in the legacy pipeline only. Both build configurations compile via IR, which uses ABI coder v2. | `abi_coder_v2_via_ir` |
| `UnusedStoreEliminatorStaleOverlap` (SOL-2026-10) | low | No source precondition rules it out. Every write the optimizer step removes from the deploy set is reviewed below; none is needed. | `store_eliminator_review` pins the reviewed contract sources |

## SOL-2026-10: UnusedStoreEliminator

The Yul optimizer step UnusedStoreEliminator removes storage and memory writes that are overwritten
before anything reads them. The bug: when a write's location depends on a variable that is
reassigned, or on a variable declared inside a loop, the step can misjudge whether two locations
overlap and remove a write that is needed. Solidity rates it low and names inline assembly as the
likelier trigger. No released compiler fixes it.

### Method

The production contracts are built twice from the same sources, both with optimized IR emitted:

- X, the default Yul step sequence. Its runtime bytecode is the deployed build.
- Y, the same sequence with the step (`S`) removed: profile `no_store_eliminator` in `foundry.toml`.
  The default sequence is the one in solc 0.8.38's `OptimiserSettings.h`.

```bash
forge build contracts --skip test --extra-output irOptimized --out "$X_OUT" --cache-path "$X_CACHE"
FOUNDRY_PROFILE=no_store_eliminator forge build contracts --skip test \
  --extra-output irOptimized --out "$Y_OUT" --cache-path "$Y_CACHE"
python3 scripts/store-eliminator-diff.py "$X_OUT" "$Y_OUT" --verbose
```

Both builds use the committed tree, which is generated for the Glamsterdam profile, the launch build
and the only one in audit scope.

Every `sstore`, `tstore` or `mstore` statement that Y has and X lacks was removed by the step.
`scripts/store-eliminator-diff.py` compares, for each contract of `deployments/glamsterdam.json`, the
ordered store statements of every Yul function in the deployed code and in the creation code. A
function counts as unchanged only when both builds have the same sequence of stores, by kind and
literal location. The tool marks a removal `superseded` when a store to the same location text sits
next to it with only arithmetic between them, and `read` otherwise. Its positions come from
aligning two sequences, so the store it names can be the surviving neighbour of the removed one.

### Result for the reviewed build

| Code | Statement | Removed | Marked `superseded` | Marked `read` |
| --- | --- | --- | --- | --- |
| deployed | `sstore` | 89 | 74 | 15 |
| deployed | `mstore` | 100 | 47 | 53 |
| deployed | `tstore` | 0 | 0 | 0 |
| creation | `sstore` | 49 | 41 | 8 |
| creation | `mstore` | 1 | 0 | 1 |

Removal list sha256 (last line of the tool's output):
`175ed4e845c91188ad60ff7284d055cd0f7484e9d0e5d9142354ac3860cc3248`. The digest covers compiler-made
names: a second build of the previously reviewed sources gave another digest for the same 239 removals.

All 239 removals were checked in the Yul of both builds, including the ones the tool marks
`superseded`. A script settled 137 of the 138 storage removals: function by function, the write
locations of the deployed code are those of Y, in order, without writes that a later write to the
same slot replaces in the same block, with no load that could reach the slot, no call that could read
it and no exit between them. The other one, a slot-4 write in the Pass module, was read against the
same rule. The script settled 29 of the 101 memory removals the same way, with exact offsets; the
other 72 are in functions whose Yul, in both builds, equals that of the previously reviewed sources
up to compiler-made names, where they were read one by one. None of the removed writes is needed.

- Storage writes: each is the first of a pair or chain of writes to one slot. 15 of the 49
  creation-code removals are the same three slot-0 writes in five module constructors.
- Memory writes: zero-initialisation of a fresh struct or scratch-word writes that are overwritten
  before the next read. 58 are the zero padding before a string literal in the three metadata
  renderers.
- The check does not look for the bug's trigger. It compares every removed write with the code that
  follows it, so a wrongly removed write would show whatever caused it.

### Limits

- The review reads compiler output; nothing is executed. It shows that the step removes no needed
  write from these sources, not that the compiler has no other defect.
- A removal hidden by an added store of the same kind at the same position of one function would
  not appear. No such case was seen.
- The deployed build patches the address and day constants of `contracts/ContractAddresses.sol`.
  The review uses the checked-in constants.
- The `eip170` fallback build is outside this review.
- The review holds for the contract sources pinned in `scripts/check-compiler-bugs.py`
  (`STORE_ELIMINATOR_REVIEWED`). After any change under `contracts/`, the gate fails until the two
  builds are compared again, the removals are read, and the pin and the table above are updated.
