AUDIT_LOG_DIR ?= .audit-test-logs/foundry

.PHONY: test test-foundry test-fork test-hardhat check-audit-snapshot test-assurance-tools check-interfaces check-delegatecall check-raw-selectors check-rng-window check-pool-writes check-array-delete

# Source/input identity only; this target does not run tests.
check-audit-snapshot:
	@python3 scripts/audit-snapshot.py

# Use fresh production artifacts emitted with --build-info; rejects partial analysis.
.PHONY: check-slither
check-slither:
	@python3 scripts/check-slither.py $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither)

test-assurance-tools:
	@python3 -m unittest discover -s test/unit -p 'test_*.py'
	@python3 scripts/test-deep-invariant-matrix.py
	@python3 scripts/test-gas-meter.py
	@python3 scripts/test-rng-window-extract.py
	@python3 scripts/check-rng-entries.py --self-test
	@python3 scripts/check-rng-inputs.py --self-test
	@python3 scripts/check-rng-baseline.py --self-test
	@python3 scripts/run-rng-witness-tests.py --self-test
	@python3 scripts/audit/mutate-storage-reuse.py --check-anchors

# Randomness completeness gates: SlithIR analysis of a fresh --build-info build (cached in it).
.PHONY: check-rng-entries check-rng-inputs check-rng-baseline check-rng-witness-tests
check-rng-entries:
	@python3 scripts/check-rng-entries.py $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither)

check-rng-inputs:
	@python3 scripts/layout/gen-namespaced-layouts.py --check
	@python3 scripts/layout/gen-extra-layouts.py --check
	@python3 scripts/check-rng-inputs.py $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither)

# CI form: the gate's failures against the recorded baseline (fails only on rows the baseline lacks).
check-rng-baseline:
	@rm -f $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither)/rng-inputs.json
	@python3 scripts/check-rng-inputs.py $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither) \
	  --json-out $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither)/rng-inputs.json > /dev/null || true
	@python3 scripts/check-rng-baseline.py --gate-json $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither)/rng-inputs.json \
	  --facts $(if $(CHECK_ARTIFACTS),$(CHECK_ARTIFACTS),forge-out-slither)

# Runs exactly the test witnesses scripts/rng-input-manifest.tsv names (compiles only their sources).
check-rng-witness-tests:
	@python3 scripts/run-rng-witness-tests.py

# Source-pinned finite bound for immediate loans against new whale-pass tickets.
.PHONY: check-eth-loan-bootstrap
check-eth-loan-bootstrap:
	@mkdir -p $(AUDIT_LOG_DIR)
	@python3 scripts/check-eth-loan-bootstrap.py --json-output $(AUDIT_LOG_DIR)/eth-loan-bootstrap.json

# ── Interface coverage gate ─────────────────────────────────────────────
# Verifies every function declared in contracts/interfaces/ has a matching
# implementation (by 4-byte selector) on the target contract. Catches the
# class of bug where an interface function is declared but never implemented,
# causing silent staticcall reverts at the call site. Builds contracts first so
# forge inspect has fresh ABI data.
# CHECK_ARTIFACTS may name a fresh standard-JSON artifact set from a separately gated build.
check-interfaces:
	@if [ -z "$(CHECK_ARTIFACTS)" ]; then FOUNDRY_DISABLE_NIGHTLY_WARNING=1 forge build contracts --skip test >/dev/null; fi
	@CHECK_ARTIFACTS="$(CHECK_ARTIFACTS)" scripts/check-interface-coverage.sh
	@python3 scripts/check-profile-routes.py

# ── Delegatecall alignment gate ─────────────────────────────────────────
# Verifies every interface-bound abi.encodeWithSelector(IFACE.fn.selector, ...)
# delegatecall site in contracts/ targets the address constant that matches
# the interface name. Catches the class of bug
# where a call compiles (selector exists on SOME module) but targets the
# wrong module's address, reverting at runtime on selector mismatch.
# Operates on source text — no forge build prerequisite.
check-delegatecall:
	@scripts/check-delegatecall-alignment.sh

# ── Raw selector & hand-rolled calldata gate ────────────────────────────
# Forbids raw selector literals (`bytes4(0x...)`, `bytes4(keccak256("..."))`)
# and hand-rolled calldata encoders (`abi.encodeWithSignature`, `abi.encodeCall`,
# or `abi.encode*` feeding `.call` / `.delegatecall` / `.staticcall` /
# `transferAndCall`) in production contracts/. Mocks under contracts/mocks/
# are path-excluded — they mimic external Chainlink wire format and are
# intentionally raw. Operates on source text — no forge build prerequisite.
check-raw-selectors:
	@scripts/check-raw-selectors.sh

# ── RNG-window consumer drift gate ──────────────────────────────────────
# Mechanizes the RNG-window freeze rule: every read/write of a VRF-word storage
# variable (rngWordCurrent / rngWordByDay / lootboxRngWord / the
# lootboxRngPacked cursor) must be registered + classified in
# scripts/rng-window-manifest.tsv, and the runtime freeze net
# (RngWindowFreezeHandler) must enumerate the manifest's FROZEN_SET. A new/moved
# consumer that is not classified fails the build, forcing the backward-trace
# review the hand-enumerated runtime net would otherwise silently miss. Operates
# on source text — no forge build prerequisite.
check-rng-window:
	@scripts/check-rng-window.sh

# ── Unbounded-storage-clear gate ────────────────────────────────────────
# Forbids `delete` on dynamic storage arrays (directly, mapping-indexed, or
# via a `T[] storage` pointer) in production contracts/. The compiler expands
# such a delete into a loop zeroing every element slot — unbounded gas that
# the explicit write-budgeted batch loops never see (measured 15.16M gas at
# 3,000 elements, an out-of-gas liveness brick past ~3,300). Release arrays
# in O(1) instead: zero the length slot (DegenerusGameStorage's
# _releaseTicketQueue) or advance a cursor past the data. Operates on source
# text — no forge build prerequisite.
check-array-delete:
	@scripts/check-array-delete.sh

# ── SOLV pool-write drift gate ──────────────────────────────────────────
# Every mutation of a counted ETH-obligation term (and every canonical
# mutator call) must be classified in scripts/pool-write-manifest.tsv.
# Holds the ETH sub-pool provenance classification against source drift.
check-pool-writes:
	@scripts/check-pool-writes.sh

# ── Advance-chain call manifest gate ────────────────────────────────────
# Every external call reachable from the advance chain must be classified in
# scripts/advance-call-manifest.tsv. Operates on source text — no forge build
# prerequisite.
check-advance-calls:
	@bash scripts/check-advance-calls.sh

check-rng-taint:
	@bash scripts/check-rng-taint.sh

.PHONY: check-rng-shape
check-rng-shape:
	@python3 scripts/check-rng-shape.py

check-unchecked:
	@bash scripts/check-unchecked.sh

check-write-owners:
	@bash scripts/check-write-owners.sh

# Determinism: every gas read is pinned; gas never enters outcomes (crank work is a pure function of state)
check-gasleft:
	@bash scripts/check-gasleft.sh

.PHONY: check-compiler-bugs
check-compiler-bugs:
	@python3 scripts/check-compiler-bugs.py

.PHONY: check-memory-guard
check-memory-guard:
	@if [ -z "$(CHECK_ARTIFACTS)" ]; then FOUNDRY_DISABLE_NIGHTLY_WARNING=1 forge build contracts --skip test >/dev/null; fi
	@python3 scripts/check-memory-guard.py $(CHECK_ARTIFACTS)

# Compiler-AST source gate: every external, value, hook and assembly call is reviewed.
.PHONY: check-recipient-calls
check-recipient-calls:
	@python3 scripts/check-recipient-calls.py

# ── Unified test targets ────────────────────────────────────────────────
# Patches ContractAddresses.sol with Foundry-predicted addresses before
# compilation, then restores the user's version after tests complete.
# User's local ContractAddresses.sol is never lost.

# Run all Foundry fuzz tests (patch → test → restore)
# forge test handles its own compilation with the patched addresses in place.
test-foundry: check-interfaces check-delegatecall check-raw-selectors check-rng-window check-pool-writes check-array-delete check-advance-calls check-rng-taint check-rng-shape check-unchecked check-write-owners check-gasleft check-recipient-calls
	@python3 scripts/test-foundry-groups.py $(ARGS)

# Run the mainnet-fork suite (test/fork) against the REAL Lido stETH and Chainlink VRF v2.5
# coordinator at the block pinned in test/fork/ForkPins.sol. The runner patches
# ContractAddresses.sol with scripts/lib/patchForFork.js (same protocol addresses, real
# dependencies) and restores it afterwards. Needs archive state at the pinned block: set
# MAINNET_RPC_URL, or the keyless public endpoint below is used. Fork state is cached by Foundry
# under ~/.foundry/cache/rpc/mainnet/<block>, so reruns make almost no RPC calls.
MAINNET_RPC_URL ?= https://eth.drpc.org
test-fork:
	@MAINNET_RPC_URL="$(MAINNET_RPC_URL)" python3 scripts/test-foundry-groups.py --group fork $(ARGS)

# Run Hardhat in fresh file batches, record actual compiler inputs, and restore
# the exact original address pins on completion, failure or handled interruption.
test-hardhat: check-interfaces check-delegatecall check-raw-selectors check-rng-window check-pool-writes check-array-delete check-advance-calls check-rng-taint check-rng-shape check-unchecked check-write-owners check-gasleft check-recipient-calls
	@python3 scripts/test-hardhat-groups.py $(ARGS)

# Run both suites
test: test-foundry test-hardhat


.PHONY: check-docs
check-docs:
	@python3 scripts/check-docs.py
