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
| deployed | `sstore` | 87 | 72 | 15 |
| deployed | `mstore` | 92 | 42 | 50 |
| deployed | `tstore` | 0 | 0 | 0 |
| creation | `sstore` | 49 | 41 | 8 |
| creation | `mstore` | 1 | 0 | 1 |

Removal list sha256 (last line of the tool's output):
`000332d8d05d7f76b38de50306fbe5c5735ad6775174596f845859feec108fa1`. The digest covers compiler-made
names: a second build of the same sources can give another digest for the same removals.

This build adds the last-day luckbox orders, the limits on GNRUS's FLIP buy and on the prize pool target,
and the split of commission without a referrer. Against the 231 removals of the review described next it
has two fewer and no new one. The two are the slot-0x27 writes in `_requestTerminalRng` (Endgame module)
and `_sealRngWriteBuffer` (Pass module): the box counter and the buffer swap they came from are written
differently now. A script compared every function that holds one of the other 229 removals with the second
build of that review, compiler-made names blanked: 182 are in functions whose code is the same. For the 47 in changed
functions a second script checked that the deployed build's stores are the second build's stores minus
writes that a later store to the same location replaces, with no read, call, branch or exit between. That
holds for 45. The other two were read in the Yul:

- `_handleGameOverAdvance` (Endgame module), slot 0: the code between the two writes reads slots 1, 4, 0x37
  and 0x38 only. Its one branch has an underflow check that reverts, which undoes the first write too.
- The Pass module's dispatcher, slot 4: the code between the two writes reads and writes slot 0 only.

The metadata renderers moved from OpenZeppelin's Base64 and Strings to `contracts/libraries/Text.sol`
after the previous review of 239 removals. Every other contract has the creation and runtime bytecode of
that review except the metadata hash, so the 180 removals in them are the ones checked there: the
storage removals by a script, function by function, with the write locations of the deployed code equal
to those of the second build, no load or call that could read the slot and no exit between; the slot-4
write in the Pass module against the same rule by hand; the memory removals by exact offsets or one by
one in the Yul. The one storage removal in a changed contract is the slot-5 write in
AFKingSubscriptionToken's `_mintDefaultSeat`, whose source did not change: the statement directly after
it writes slot 5 again.

The other 50 are all memory removals, in AFKingSubscriptionToken (19), DegenerusDeityPass (15) and
DegenerusRecordBounty (16). A script matched both builds: each removed write is `mstore(p, 0)` and the
statement directly after it is another `mstore` to the same `p`. None is in a loop of Text.sol. The tool
counts `mstore` only, and Text.sol writes its characters with `mstore8`, so the `mstore8`, `mcopy`,
`calldatacopy`, `codecopy` and `returndatacopy` statements of these contracts were counted too: both
builds have the same number of each in every function. None of the removed writes is needed.

- Storage writes: each is the first of a pair or chain of writes to one slot. 15 of the 49
  creation-code removals are the same three slot-0 writes in five module constructors.
- Memory writes: zero-initialisation of a fresh struct or scratch-word writes that are overwritten
  before the next read. 50 are the zero padding before a string literal in the three metadata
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
