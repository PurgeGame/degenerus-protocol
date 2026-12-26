#!/usr/bin/env python3
"""Run Foundry tests in small compile batches, record evidence, and restore pins."""

import argparse
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
import uuid


ROOT = Path(__file__).resolve().parents[1]


def wait_for_process_group_exit(group):
    """On Linux, wait for killed compiler descendants before restoring their inputs."""
    proc = Path('/proc')
    if not proc.is_dir():
        return  # Other Unix platforms still receive the process-group SIGKILL.
    while True:
        live = False
        for entry in proc.iterdir():
            if not entry.name.isdigit():
                continue
            try:
                fields = (entry / 'stat').read_text().rsplit(')', 1)[1].split()
            except (FileNotFoundError, ProcessLookupError, PermissionError):
                continue
            if int(fields[2]) == group and fields[0] not in ('Z', 'X'):
                live = True
                break
        if not live:
            return
        time.sleep(0.02)


# Count selected source roots, not transitive imports. Imported helpers remain available.
# Twenty roots leaves headroom below the former 89-source integration/gas compilation.
DEFAULT_BATCH_SOURCES = 20
TOTALS = re.compile(
    r"Ran (\d+) test suites? in .*?: (\d+) tests? passed, (\d+) failed, (\d+) skipped"
)
ENV_KEYS = (
    "PROFILE",
    "FOUNDRY_PROFILE", "FOUNDRY_ISOLATE", "FOUNDRY_FUZZ_RUNS", "FOUNDRY_FUZZ_SEED",
    "FOUNDRY_INVARIANT_RUNS", "FOUNDRY_INVARIANT_DEPTH", "FOUNDRY_INVARIANT_FAIL_ON_REVERT",
    "FOUNDRY_SOLC", "FOUNDRY_SOLC_VERSION", "FOUNDRY_VIA_IR", "FOUNDRY_OPTIMIZER",
    "FOUNDRY_OPTIMIZER_RUNS", "FOUNDRY_EVM_VERSION", "FOUNDRY_CACHE_PATH", "FOUNDRY_OUT",
    "FOUNDRY_GAS_LIMIT", "FOUNDRY_BLOCK_GAS_LIMIT",
    "NATIVE_PAID_MULTIPLIER",
)


# The mainnet-fork suite runs against real Lido / Chainlink contracts. It needs an RPC endpoint
# and a differently patched ContractAddresses.sol, so it is never part of a full-tree run: only
# an explicit `--group fork` (or `--file test/fork/...`) selects it, and then alone.
FORK_GROUP = "fork"
INVARIANT_SHARDS = 6
# CI shards of integration-gas: each bounded batch spends minutes compiling, so two hosted jobs
# split its roots; a default full-tree run uses the whole group.
INTEGRATION_SHARDS = 2
# Relative cost of the heaviest invariant roots (minutes of suite time, one thread, default
# profile). CI shards are filled heaviest-first onto the lightest shard so each job fits the
# hosted time limit; unlisted roots count as one minute. Only the relative sizes matter.
INVARIANT_COST_MINUTES = {
    "test/fuzz/invariant/RngFreezeDegenesisTimeline.inv.t.sol": 41,
    "test/fuzz/invariant/AdvanceLiveness.inv.t.sol": 38,
    "test/fuzz/invariant/CrapsRngSeal.inv.t.sol": 37,
    "test/fuzz/invariant/AnyInputSafetyDegenesis.inv.t.sol": 35,
    "test/fuzz/invariant/CompositionDegenesis.inv.t.sol": 21,
    "test/fuzz/invariant/CrapsRealWiringConservation.inv.t.sol": 20,
    "test/fuzz/invariant/DegenesisTimelineVariants.inv.t.sol": 17,
    "test/fuzz/invariant/LoanAccounting.inv.t.sol": 14,
    "test/fuzz/invariant/PoolConservation.inv.t.sol": 14,
    "test/fuzz/invariant/PoolConservationDegenesis.inv.t.sol": 11,
    "test/fuzz/invariant/GameFSMDegenesis.inv.t.sol": 10,
    "test/fuzz/invariant/DegenesisSolvency.inv.t.sol": 8,
    "test/fuzz/invariant/FlipCarryDegenesis.inv.t.sol": 8,
    "test/fuzz/invariant/FlipCarryWidths.inv.t.sol": 7,
    "test/fuzz/invariant/FlipCarryAccounting.inv.t.sol": 6,
    "test/fuzz/invariant/RngTwinWorld.inv.t.sol": 6,
    "test/fuzz/invariant/RngTwinWorldLevels.inv.t.sol": 6,
    "test/fuzz/invariant/AnyInputSafety.inv.t.sol": 5,
    "test/fuzz/invariant/AnyInputSurplus.inv.t.sol": 5,
    "test/fuzz/invariant/WalletIdTruth.inv.t.sol": 5,
    "test/fuzz/invariant/Composition.inv.t.sol": 4,
    "test/fuzz/invariant/SeatCapDegenesis.inv.t.sol": 4,
    "test/fuzz/invariant/WalletIdTruthDegenesis.inv.t.sol": 4,
    "test/fuzz/invariant/RngTwinWorldDegenesis.inv.t.sol": 3,
}
# Sources that only build against one profile's packaging. The Craps outcome-injection mocks
# override the external dice engine hook, which glamsterdam compiles inline; they and the
# suites that import them are skipped (never compiled) under that profile.
PROFILE_EXCLUDED = {
    "glamsterdam": {
        "test/craps/CrapsHighReserve.t.sol",
        "test/craps/MockableCrapsViews.sol",
        "test/craps/MockableJackpotTableHarness.sol",
        "test/craps/RngCohortRecycling.t.sol",
        "test/gas/CrapsReserveNativeGas.t.sol",
        "test/repro/UnpushedSidegameRngSafety.t.sol",
    },
}
FORK_ROOT = "test/fork/"
FOUNDRY_PATCH = ["node", "scripts/lib/patchForFoundry.js"]
FORK_PATCH = ["node", "scripts/lib/patchForFork.js"]
COLD_FORK_SOURCES = {
    "test/fork/ForkGlamsterdamBudgets.t.sol",
    "test/fork/SubscriberAdmissionRecoveryFork.t.sol",
    "test/fork/ForkDependencyEntryGas.t.sol",
    "test/fork/ForkDependencyGasBoundary.t.sol",
}
ISOLATED_DIRECTORIES = {"craps", "differential", "economics", "gas", "mutation", "invariant", "governance"}


def is_fork_source(path):
    return str(path).startswith(FORK_ROOT)


def redact_rpc_url(text, url):
    """Remove an RPC URL from evidence text: the whole URL, and any key-like part of it (a long
    path segment or query value) in case it is echoed in another form."""
    if not url:
        return text
    text = text.replace(url, "<MAINNET_RPC_URL>")
    for part in re.split(r"[/?&=:@#]", url):
        if len(part) >= 16:
            text = text.replace(part, "<MAINNET_RPC_KEY>")
    return text


def groups():
    files = sorted(Path("test").rglob("*.sol"))
    # Every non-test source stays compiled: a skipped helper still compiles as an import, but
    # its artifact is not emitted, so forge cannot identify the contract an invariant targets.
    # Fork helpers are the exception: they compile only with the fork group (and its patch).
    support = {p for p in files if not is_fork_source(p) and (
               not p.name.endswith(".t.sol") or any(str(p).startswith(prefix)
               for prefix in ("test/fuzz/helpers/", "test/fuzz/handlers/", "test/helpers/")))}
    fuzz = sorted(Path("test/fuzz").glob("*.t.sol"))
    result = {
        "integration-gas": {p for p in files if p.parts[1] in {
            "craps", "differential", "economics", "gas", "mutation", "invariant", "governance"}},
        "repro-symbolic": {p for p in files if p.parts[1] in {"repro", "halmos"}
                           or (p.parts[1] == "unit" and p.name.endswith(".t.sol"))},
        "census": {p for p in files if p.parts[1] == "census" and p.name.endswith(".t.sol")},
    }
    chunk = max(1, (len(fuzz) + 3) // 4)
    for i in range(4):
        result[f"fuzz-{i + 1}"] = set(fuzz[i * chunk:(i + 1) * chunk])
    result["invariants"] = set(Path("test/fuzz/invariant").rglob("*.sol"))
    # CI shards of the invariants group (each fits a hosted job's time limit); a default
    # full-tree run uses the whole group instead.
    invariant_roots = sorted(p for p in result["invariants"] if p.name.endswith(".t.sol"))
    cost = lambda p: INVARIANT_COST_MINUTES.get(str(p), 1)
    shards = [set() for _ in range(INVARIANT_SHARDS)]
    loads = [0] * INVARIANT_SHARDS
    for root in sorted(invariant_roots, key=lambda p: (-cost(p), str(p))):
        i = loads.index(min(loads))
        shards[i].add(root)
        loads[i] += cost(root)
    for i, roots in enumerate(shards):
        result[f"invariants-{i + 1}"] = roots
    integration_roots = sorted(p for p in result["integration-gas"] if p.name.endswith(".t.sol"))
    size = -(-len(integration_roots) // INTEGRATION_SHARDS)
    for i in range(INTEGRATION_SHARDS):
        result[f"integration-gas-{i + 1}"] = set(integration_roots[i * size:(i + 1) * size])
    result[FORK_GROUP] = {p for p in files if is_fork_source(p)}
    missing = set(files) - support - set().union(*result.values())
    if missing:
        raise ValueError("Unassigned Solidity test sources: " + ", ".join(map(str, sorted(missing))))
    return files, support, result


def source_isolation(path):
    """Match the CI execution mode, including focused sources and the cold fork suites."""
    return path.parts[1] in ISOLATED_DIRECTORIES or str(path) in COLD_FORK_SOURCES


def split_batches(selected, maximum, automatic_isolation=False):
    for group, sources in selected.items():
        partitions = [sources]
        if automatic_isolation:
            partitions = [set(p for p in sources if source_isolation(p) == mode) for mode in (False, True)]
        # Only integration-gas has demonstrated compiler memory exhaustion. Keep the
        # other established groups intact unless the caller explicitly asks for a cap.
        cap = maximum if maximum is not None else (
            DEFAULT_BATCH_SOURCES if group.startswith("integration-gas") else len(sources))
        number = 0
        for partition in partitions:
            ordered = sorted(partition)
            for offset in range(0, len(ordered), cap):
                number += 1
                yield group, f"{group}-{number:02d}", set(ordered[offset:offset + cap])


def write_json(path, value):
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2) + "\n")
    temporary.replace(path)


def requires_debug_trace(sources):
    """Only trace batches whose selected fixtures actually use the debug tracer."""
    pending = list(sources)
    seen = set()
    while pending:
        path = pending.pop().resolve()
        if path in seen or not path.is_file():
            continue
        seen.add(path)
        source = path.read_text()
        if re.search(r"\.startDebugTraceRecording\s*\(", source):
            return True
        for imported in re.findall(r'import\s+(?:[^;]*?from\s+)?[\"\']([^\"\']+)[\"\']\s*;', source):
            if imported.startswith("."):
                pending.append(path.parent / imported)
    return False


def captured_files(folder):
    """Follow dependency-directory links, retaining aliases and stopping cycles."""
    pending = [(Path(folder), frozenset())]
    while pending:
        path, ancestors = pending.pop()
        if path.is_dir():
            target = path.resolve()
            if target not in ancestors:
                parents = ancestors | {target}
                pending.extend((child, parents) for child in path.iterdir())
        elif path.is_file():
            yield path


def source_identity():
    # Include the complete source tree, imported Solidity libraries, and build/pin inputs.
    # The manifest is captured AFTER patchForFoundry, so its addresses match compilation.
    paths = set()
    for directory in ("contracts", "test", "lib", "node_modules", "scripts/audit/fixtures"):
        paths.update(p for p in captured_files(directory) if p.suffix == ".sol")
    # Gas/reference tests deploy checked-in bytecode read through vm.readFile.
    # These blobs affect execution even though solc never imports them.
    for directory in ("contracts", "test"):
        paths.update(p for p in captured_files(directory) if p.suffix == ".hex")
    paths.update(p for p in Path("scripts/lib").glob("*.js") if p.is_file())
    paths.add(Path("scripts/test-foundry-groups.py"))
    for name in ("foundry.toml", "remappings.txt", "package.json", "package-lock.json", "yarn.lock"):
        if Path(name).is_file():
            paths.add(Path(name))
    return {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(paths)}


def command_output(command):
    try:
        result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        return result.stdout.strip() if result.returncode == 0 else None
    except OSError:
        return None


def validate_source_layout(arguments):
    """The batching/discovery contract owns this checkout's captured source roots."""
    redirects = {"--root", "--contracts", "--lib-paths", "--remappings",
                 "--remappings-env", "--config-path"}
    for argument in arguments:
        if argument.split("=", 1)[0] in redirects or argument.startswith(("-C", "-R")):
            raise ValueError("Source/config relocation is not supported; run the driver in its isolated checkout")
    if any(os.environ.get(key) for key in ("FOUNDRY_ROOT", "DAPP_ROOT", "FOUNDRY_CONFIG", "DAPP_CONFIG")):
        raise ValueError("Source/config relocation environment is not supported")
    # Check effective configuration, so profile and legacy environment overrides
    # cannot silently move inputs outside the trees source_identity captures.
    result = subprocess.run(["forge", "config", "--json"], capture_output=True, text=True)
    if result.returncode:
        raise ValueError("Unable to validate effective Forge source configuration")
    config = json.loads(result.stdout)
    paths = {key: config.get(key, [] if key not in {"src", "test"} else None)
             for key in ("src", "test", "libs", "remappings", "include_paths", "allow_paths")}
    def local(path):
        # Keep lexical paths: snapshot dependency roots may intentionally be symlinks.
        return Path(os.path.abspath(path))
    if local(paths["src"]) != ROOT / "contracts" or local(paths["test"]) != ROOT / "test":
        raise ValueError("Effective Forge src/test must use captured contracts/ and test/ roots")
    allowed = [ROOT / name for name in ("contracts", "test", "lib", "node_modules")]
    targets = [*paths["libs"], *paths["include_paths"], *paths["allow_paths"]]
    for mapping in paths["remappings"]:
        if "=" not in mapping:
            raise ValueError("Malformed effective Forge remapping")
        targets.append(mapping.split("=", 1)[1])
    if any(not any(local(target).is_relative_to(root) for root in allowed) for target in targets):
        raise ValueError("Effective Forge dependency path is outside captured source roots")
    return paths


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--group", action="append", help="Run this logical group, in bounded batches (repeatable)")
    parser.add_argument("--file", action="append", help="Run only these test sources (repeatable)")
    parser.add_argument("--max-sources-per-batch", "--max-files", type=int,
                        help="Cap roots in every selected group; default splits only integration-gas and its shards at 20")
    parser.add_argument("--log-dir", default=".audit-test-logs/foundry")
    parser.add_argument("--list", action="store_true", help="List groups/batches without building or patching")
    args, forge_args = parser.parse_known_args()
    if args.max_sources_per_batch is not None and args.max_sources_per_batch < 1:
        parser.error("--max-sources-per-batch must be positive")
    os.chdir(ROOT)
    try:
        source_layout = validate_source_layout(forge_args)
        files, support, selected = groups()
    except (ValueError, OSError, TypeError) as error:
        parser.error(str(error))
    excluded = {Path(p) for p in PROFILE_EXCLUDED.get(os.environ.get("PROFILE", "eip170"), ())}
    if excluded:
        support = support - excluded
        selected = {name: keep - excluded for name, keep in selected.items()}
    if args.file:
        keep = {Path(p) for p in args.file}
        if not keep <= set(files):
            parser.error("Unknown test source")
        selected = {"focused": keep}
    if args.group:
        unknown = set(args.group) - selected.keys()
        if unknown:
            parser.error("Unknown groups: " + ", ".join(sorted(unknown)))
        selected = {name: keep for name, keep in selected.items() if name in args.group}
    elif not args.file:
        # A full-tree run never reaches mainnet: the fork group is explicit opt-in only.
        selected.pop(FORK_GROUP, None)
        for i in range(INVARIANT_SHARDS):
            selected.pop(f"invariants-{i + 1}", None)
        for i in range(INTEGRATION_SHARDS):
            selected.pop(f"integration-gas-{i + 1}", None)
    chosen = set().union(*selected.values()) if selected else set()
    fork_run = any(is_fork_source(p) for p in chosen)
    if fork_run and not all(is_fork_source(p) for p in chosen):
        parser.error("Fork sources need the fork address patch; run them alone (--group fork)")
    if fork_run:
        # Helper directories also hold mock-pinned suites (e.g. NonceCheck.t.sol). They stay
        # importable but must not execute against the fork patch.
        support = {p for p in support if not p.name.endswith(".t.sol")}
    # Empty groups can occur in small fixtures or after sources are moved. An explicitly
    # requested empty selection is an error; a full-tree run ignores unused group names.
    if args.group and any(not keep for keep in selected.values()):
        parser.error("Selected group contains no Solidity test sources")
    selected = {name: keep for name, keep in selected.items() if keep}
    if not selected:
        parser.error("No Solidity test sources selected")
    # Explicit caller overrides retain their meaning. Otherwise each physical batch gets
    # its suite's mode, so make test-foundry/test-fork also reproduce CI's isolation split.
    automatic_isolation = "FOUNDRY_ISOLATE" not in os.environ and not any(
        argument == "--isolate" or argument.startswith("--isolate=") for argument in forge_args
    )
    batches = list(split_batches(selected, args.max_sources_per_batch, automatic_isolation))
    if args.list:
        for name, keep in selected.items():
            count = sum(group == name for group, _, _ in batches)
            label = "batch" if count == 1 else "batches"
            print(f"{name}: {len(keep)} source files, {count} {label}")
        print(f"Total: {len(batches)} physical batches")
        return 0

    log_dir = Path(args.log_dir).resolve()
    log_dir.mkdir(parents=True, exist_ok=True)
    summary_path = log_dir / "summary.json"
    try:
        history = json.loads(summary_path.read_text()) if summary_path.exists() else []
        if not isinstance(history, list):
            raise ValueError("summary must be a JSON array")
    except (OSError, ValueError) as error:
        parser.error(f"Cannot preserve existing summary: {error}")
    run_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ") + "-" + uuid.uuid4().hex[:8]
    run_dir = log_dir / run_id
    run_dir.mkdir()
    env = dict(os.environ)
    env.setdefault("FOUNDRY_CACHE_PATH", str(ROOT / ".foundry-cache"))
    env.setdefault("FOUNDRY_DISABLE_NIGHTLY_WARNING", "1")
    pins = ROOT / "contracts/ContractAddresses.sol"
    original_pins = pins.read_bytes()
    profile_files = json.loads(subprocess.check_output(["node", "--input-type=module", "-e",
        "import {PROFILE_FILES} from './scripts/lib/selectProfile.js'; console.log(JSON.stringify(PROFILE_FILES));"], text=True))
    profile_originals = {ROOT / file: (ROOT / file).read_bytes() for file in profile_files}
    current = []
    metadata = {
        "run_id": run_id, "cwd": str(ROOT), "base_commit": command_output(["git", "rev-parse", "HEAD"]),
        "forge_version": command_output(["forge", "--version"]),
        "runner_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        "effective_source_layout": source_layout,
        "environment": {key: env[key] for key in ENV_KEYS if key in env},
        "forge_arguments": forge_args, "max_sources_per_batch": args.max_sources_per_batch,
        "default_group_caps": {name: DEFAULT_BATCH_SOURCES for name in
                               ["integration-gas"] + [f"integration-gas-{i + 1}" for i in range(INTEGRATION_SHARDS)]},
        "physical_batches": len(batches),
        "isolation_policy": "per-source CI mode" if automatic_isolation else "explicit caller override",
        "test_count_semantics": "execution counts; imported helper suites may repeat between batches",
        "selected_sources": {name: list(map(str, sorted(keep))) for name, keep in selected.items()},
        "original_pins_sha256": hashlib.sha256(original_pins).hexdigest(),
        "patch_command": FORK_PATCH if fork_run else FOUNDRY_PATCH,
    }
    write_json(run_dir / "run.json", metadata)

    def record(row):
        row["run_id"] = run_id
        current.append(row)
        # Different isolated checkouts may share a log directory. Serialize the
        # read/append/replace so one writer cannot discard another run's evidence.
        with (log_dir / "summary.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            rows = json.loads(summary_path.read_text()) if summary_path.exists() else []
            if not isinstance(rows, list):
                raise ValueError("summary must be a JSON array")
            write_json(summary_path, [*rows, row])
        write_json(run_dir / "summary.json", current)
        print(json.dumps({key: value for key, value in row.items() if key in {
            "run_id", "group", "batch", "exit_code", "source_files", "suites", "passed",
            "failed", "skipped", "errors", "log"}}), flush=True)

    class RunnerInterrupted(Exception):
        pass

    def terminate(signum, _frame):
        # Do not reenter Popen.wait/poll from a signal handler: its wait lock may
        # already be held. run_child unwinds that wait before stopping the group.
        raise RunnerInterrupted(f"received {signal.Signals(signum).name}")

    def run_child(command, **kwargs):
        child = subprocess.Popen(command, start_new_session=True, **kwargs)
        try:
            code = child.wait()
            # Even a successful wrapper may leave a compiler reading patched inputs.
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            wait_for_process_group_exit(child.pid)
            return code
        except BaseException:
            # Stop Forge and solc before restoring their compile inputs. Ignore
            # repeated interrupts while completing cleanup.
            handlers = {sig: signal.signal(sig, signal.SIG_IGN)
                        for sig in (signal.SIGTERM, signal.SIGINT)}
            try:
                try:
                    os.killpg(child.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()
                # A wrapper can exit while solc ignores SIGTERM. Parent exit
                # alone does not establish that all compile-input readers stopped.
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                wait_for_process_group_exit(child.pid)
            finally:
                for sig, handler in handlers.items():
                    signal.signal(sig, handler)
            raise

    pending_row = None
    previous_handlers = {sig: signal.signal(sig, terminate) for sig in (signal.SIGTERM, signal.SIGINT)}
    try:
        with (run_dir / "address-patch.log").open("w") as log:
            patch_code = run_child(metadata["patch_command"], stdout=log, stderr=subprocess.STDOUT)
        if patch_code:
            raise subprocess.CalledProcessError(patch_code, metadata["patch_command"])
        for group, name, keep in batches:
            batch_env = dict(env)
            if automatic_isolation:
                batch_env["FOUNDRY_ISOLATE"] = str(source_isolation(next(iter(keep)))).lower()
            (run_dir / f"{name}-files.txt").write_text("".join(f"{p}\n" for p in sorted(keep)))
            skip = [arg for p in files if p not in keep | support for arg in ("--skip", str(p))]
            # Changing the selected roots can rebuild a shared handler while reusing
            # a test whose constructor embeds its previous runtime. Forge then cannot
            # associate that deployed handler with an artifact for invariant targeting.
            # Compile one coherent artifact set for every physical batch.
            fresh = [] if "--force" in forge_args else ["--force"]
            # Forge adds repeated verbosity flags. Appending -vvv to a default
            # -vv enables level-five tracing and can exhaust the hosted runner.
            # Level three is required by gas fixtures using startDebugTraceRecording;
            # tracing long simulations otherwise adds substantial execution overhead.
            verbosity = [] if os.environ.get("FOUNDRY_VERBOSITY") or any(
                arg == "--verbosity" or re.fullmatch(r"-v+", arg) for arg in forge_args
            ) else ["-vvv" if requires_debug_trace(keep) else "-vv"]
            command = ["forge", "test", *verbosity, *skip, *fresh, *forge_args]
            identity = source_identity()
            input_path = run_dir / f"{name}-inputs.json"
            write_json(input_path, identity)
            log_path = run_dir / f"{name}.log"
            evidence = {"command": command, "cwd": str(ROOT),
                        "environment": {key: batch_env[key] for key in ENV_KEYS if key in batch_env},
                        "selected_sources": list(map(str, sorted(keep))),
                        "input_manifest": str(input_path.relative_to(log_dir)),
                        "input_manifest_sha256": hashlib.sha256(input_path.read_bytes()).hexdigest()}
            write_json(run_dir / f"{name}-command.json", evidence)
            print(f"Running {name} ({group}); log: {log_path}", flush=True)
            row = {"group": group, "batch": name, "source_files": len(keep),
                   "log": str(log_path.relative_to(log_dir)), **evidence}
            pending_row = row
            with log_path.open("w") as log:
                forge_code = run_child(command, env=batch_env, stdout=log, stderr=subprocess.STDOUT)
            output = log_path.read_text(errors="replace")
            # A keyed RPC URL must not reach the evidence artifacts (forge echoes it on fork
            # errors). Hosted CI masks secrets in its console, not in uploaded files.
            redacted = redact_rpc_url(output, env.get("MAINNET_RPC_URL", ""))
            if redacted != output:
                output = redacted
                log_path.write_text(output)
            totals = TOTALS.findall(output)
            errors = []
            row["forge_exit_code"] = forge_code
            if forge_code:
                errors.append(f"forge exited {forge_code}")
            if not totals:
                errors.append("missing final Forge test totals")
            else:
                suites, passed, failed, skipped = map(int, totals[-1])
                row.update(suites=suites, passed=passed, failed=failed, skipped=skipped)
                # Skipped cases are evidence of omission, not executed tests.
                if suites == 0 or passed + failed == 0:
                    errors.append("zero test suites or tests executed")
                if failed:
                    errors.append(f"Forge reported {failed} failed tests")
            if source_identity() != identity:
                errors.append("source/build inputs changed during this batch")
            row["exit_code"] = 1 if errors else 0
            if errors:
                row["errors"] = errors
            record(row)
            pending_row = None
            if errors:
                print("\n".join(output.splitlines()[-60:]), flush=True)
    except (OSError, subprocess.CalledProcessError, KeyboardInterrupt, RunnerInterrupted) as error:
        failure = pending_row if pending_row is not None else {"group": "runner", "batch": "runner"}
        failure.update(exit_code=1, errors=[f"{type(error).__name__}: {error}"])
        record(failure)
    finally:
        pins.write_bytes(original_pins)
        for file, original in profile_originals.items():
            file.write_bytes(original)
        for sig, handler in previous_handlers.items():
            signal.signal(sig, handler)
    return int(not current or any(row["exit_code"] for row in current))


if __name__ == "__main__":
    sys.exit(main())
