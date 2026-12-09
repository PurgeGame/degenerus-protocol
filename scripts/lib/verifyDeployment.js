import { existsSync, readFileSync, statSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { AbiCoder, Contract, Interface, getAddress, getCreateAddress, keccak256, parseEther } from "ethers";
import { PROFILE, PROFILES } from "./deploymentProfiles.js";
import { KEY_TO_CONTRACT, DEPLOY_ORDER, predictAddresses, computeDeployDayBoundary } from "./predictAddresses.js";
import { compareRuntime, splitCreationInput } from "./bytecodeCompare.js";
import { diffContractAddresses, normalizeContractAddresses, patchableConstants } from "./contractAddressesDiff.js";
import { comparePinnedExternals } from "./knownExternals.js";
import { vrfNativeConfig } from "./vrfNativeConfig.js";
import {
  PATCHED_FILE,
  describeBuild,
  gitState,
  headBlob,
  loadBuild,
  resolveRef,
  sanitize,
  sha256File,
  sha256Hex,
} from "./buildProvenance.js";

// Checks of a finished deployment against its deployment record (see scripts/verify-deployment.js
// for what the whole tool proves and what the working tree must be).

const ZERO = "0x0000000000000000000000000000000000000000";
const VAULT_SHARES = [
  ["VAULT_FLIP_SHARE", 1, "DGVF"],
  ["VAULT_ETH_SHARE", 2, "DGVE"],
];
const GAME_CALLBACK_GAS = 150_000n;
const VAULT_SHARE_SUPPLY = 1_000_000_000_000n * 10n ** 18n;
const SDGNRS_WRAPPER_BPS = 2000n;
const DGNRS_VAULT_INITIAL = 50_000_000_000n * 10n ** 12n;
const COINFLIP_SEED = 200000n;
const ICONS_COMPLETE_MASK = (1n << 36n) - 1n;
const LOCAL_CHAIN_ID = 31337n;

class CheckFailed extends Error {}

export { sanitize };

// Case-insensitive equality of two hex strings (addresses, hashes). Anything that is not a hex
// string is an error, so a missing value can never compare equal to another missing value.
const same = (a, b) => {
  for (const value of [a, b]) {
    if (typeof value !== "string" || !/^0x[0-9a-fA-F]+$/.test(value)) {
      throw new Error(`expected a hex string, got ${JSON.stringify(value)}`);
    }
  }
  return a.toLowerCase() === b.toLowerCase();
};

/** Read a deployment record: a record directory, its manifest.json, or deployments/<name>.json. */
export function loadRecord(path) {
  const target = resolve(path);
  if (!existsSync(target)) throw new Error(`Deployment record not found: ${basename(target)}`);
  let dir, manifest;
  if (statSync(target).isDirectory()) {
    dir = target;
    manifest = join(dir, "manifest.json");
  } else {
    manifest = target;
    dir = basename(target) === "manifest.json" ? dirname(target) : target.replace(/\.json$/, "");
  }
  const archivedPath = join(dir, "ContractAddresses.sol");
  for (const file of [manifest, archivedPath]) {
    if (!existsSync(file)) throw new Error(`Deployment record is incomplete, missing ${basename(file)} in ${dir}`);
  }
  const record = JSON.parse(readFileSync(manifest, "utf8"));
  for (const field of ["deployer", "startingNonce", "deployDayBoundary", "contracts"]) {
    if (record[field] === undefined) throw new Error(`Deployment record has no '${field}'`);
  }
  return { record, archived: readFileSync(archivedPath, "utf8"), dir };
}

/** Parse docs/audit/source-sha256.txt lines ("<sha256>  <path>"). */
export function parseHashManifest(text) {
  const entries = new Map();
  for (const line of text.split("\n")) {
    if (line === "") continue;
    const match = /^([0-9a-f]{64}) {2}(\S.*)$/.exec(line);
    if (!match) throw new Error(`Malformed hash manifest line: ${JSON.stringify(line)}`);
    entries.set(match[2], match[1]);
  }
  return entries;
}

/**
 * Run the checks.
 * @param {object} options
 *   provider, artifacts, config (hre.config), root, recordPath,
 *   expectedChainId (required), expectedDeployer, vaultOwner, expectedRef,
 *   all (run every check), allowDirty, allowMocks, allowUnpinned, log (default console.log),
 *   checkedInSource (tests only: the checked-in ContractAddresses.sol text instead of git HEAD)
 * @returns {Promise<{ok: boolean, results: object[]}>}
 */
export async function verifyDeployment(options) {
  const { provider, artifacts, root = process.cwd(), all = false, log = console.log } = options;
  if (options.expectedChainId === undefined || options.expectedChainId === "") {
    throw new Error("An expected chain id is required");
  }
  const expectedChainId = BigInt(options.expectedChainId);
  const localChain = expectedChainId === LOCAL_CHAIN_ID;
  if (options.allowMocks && !localChain) {
    throw new Error(`Mock dependencies (VERIFY_ALLOW_MOCKS) are accepted only for chain id ${LOCAL_CHAIN_ID}`);
  }
  const { record, archived } = loadRecord(options.recordPath);
  const results = [];
  const buildCache = new Map();

  const emit = (status, id, label, detail) => {
    results.push({ status, id, label, detail });
    log(`${status.padEnd(4)}  [${id}] ${label}${detail ? `: ${detail}` : ""}`);
  };
  const info = (id, text) => log(`INFO  [${id}] ${text}`);
  const skip = (id, label, why) => emit("SKIP", id, label, why);
  const check = (id, label, ok, detail = "") => {
    if (typeof ok !== "boolean") throw new Error(`check ${id} computed ${typeof ok}, not a boolean`);
    emit(ok ? "PASS" : "FAIL", id, label, detail);
    if (!ok && !all) throw new CheckFailed(`${id} ${label}`);
  };
  const group = async (id, title, body) => {
    info(id, `--- ${title}`);
    try {
      await body();
    } catch (error) {
      if (error instanceof CheckFailed) {
        if (!all) throw error;
      } else {
        emit("FAIL", id, `${title}`, `error: ${sanitize(error.shortMessage ?? error.message)}`);
        if (!all) throw new CheckFailed(`${id} ${title}`);
      }
    }
  };

  const rows = PROFILES[PROFILE];
  const deployer = record.deployer;
  const startingNonce = Number(record.startingNonce);
  let predicted;
  let archivedValues = new Map();
  const constant = (name) => {
    const value = archivedValues.get(name);
    if (value === undefined) throw new Error(`archived ContractAddresses.sol constant ${name} unavailable`);
    return value;
  };
  const addr = (key) => {
    if (record.contracts[key] === undefined) throw new Error(`record has no ${key}`);
    return getAddress(record.contracts[key]);
  };
  const contractAt = async (key, name = KEY_TO_CONTRACT[key]) =>
    new Contract(addr(key), (await artifacts.readArtifact(name)).abi, provider);

  const run = async () => {
    // ---------------------------------------------------------------- 0 working tree
    await group("0", "working tree is the audited source", async () => {
      const sourceManifest = join(root, "docs/audit/source-sha256.txt");
      if (options.allowDirty) {
        skip("0", "git cleanliness, commit and source hash manifest", "skipped by --allow-dirty");
        return;
      }
      const git = gitState(root);
      check("0.git", "git state is available", git.available, git.reason ?? git.commit);
      if (!git.available) return;
      check("0.clean", `no changes besides ${PATCHED_FILE}`, git.dirty.length === 0,
        git.dirty.length === 0 ? `HEAD ${git.commit}` : git.dirty.slice(0, 10).map((e) => `${e.status.trim()} ${e.path}`).join(", "));
      if (options.expectedRef) {
        const expected = resolveRef(root, options.expectedRef);
        check("0.ref", `HEAD is ${options.expectedRef}`, git.commit === expected, `HEAD ${git.commit}, ref ${expected}`);
      } else {
        info("0.ref", "no expected tag or commit given (VERIFY_EXPECTED_REF); HEAD is not compared with the audited tag");
      }
      if (record.build?.gitCommit !== undefined) {
        check("0.record-commit", "deployment record commit equals HEAD", record.build.gitCommit === git.commit,
          `record ${record.build.gitCommit}, HEAD ${git.commit}`);
        check("0.record-clean", "deployment record states a clean build tree", record.build.gitDirty === false,
          `gitDirty=${record.build.gitDirty} dirtyOverride=${record.build.dirtyOverride}`);
      } else {
        check("0.record-commit", "deployment record carries the build commit", false, "record has no build.gitCommit");
      }
      const manifest = parseHashManifest(readFileSync(sourceManifest, "utf8"));
      const bad = [];
      for (const [path, hash] of manifest) {
        const file = join(root, path);
        if (path === PATCHED_FILE) {
          if (sha256Hex(headBlob(root, path)) !== hash) bad.push(`${path} (HEAD blob)`);
        } else if (!existsSync(file) || sha256File(file) !== hash) {
          bad.push(path);
        }
      }
      check("0.manifest", `${manifest.size} files match docs/audit/source-sha256.txt (${PATCHED_FILE} by its HEAD blob)`,
        bad.length === 0, bad.slice(0, 10).join(", "));
    });

    // ---------------------------------------------------------------- 1 chain id
    await group("1", "chain id", async () => {
      const chainId = BigInt(await provider.send("eth_chainId", []));
      check("1", "chain id equals the expected one", chainId === expectedChainId, `chain ${chainId}, expected ${expectedChainId}`);
      if (record.chainId !== undefined) {
        check("1.record", "record chain id equals the expected one", BigInt(record.chainId) === expectedChainId, `record ${record.chainId}`);
      }
    });

    // ---------------------------------------------------------------- 2 CREATE addresses
    await group("2", "deployed addresses are the CREATE predictions", async () => {
      predicted = predictAddresses(deployer, startingNonce);
      check("2.profile", "record profile equals the loaded profile", record.profile === PROFILE,
        `record ${record.profile}, loaded ${PROFILE} (set PROFILE to the record's)`);
      if (options.expectedDeployer) {
        check("2.deployer", "record deployer equals the expected deployer", same(deployer, options.expectedDeployer), deployer);
      } else {
        info("2.deployer", `deployer ${deployer} comes from the record; no expected deployer given (VERIFY_DEPLOYER)`);
      }
      const expectedKeys = [...predicted.keys(), ...VAULT_SHARES.map(([key]) => key)].sort();
      const recordKeys = Object.keys(record.contracts).sort();
      check("2.keys", "record lists exactly the profile's contracts", JSON.stringify(expectedKeys) === JSON.stringify(recordKeys),
        `missing [${expectedKeys.filter((k) => !recordKeys.includes(k))}] extra [${recordKeys.filter((k) => !expectedKeys.includes(k))}]`);
      DEPLOY_ORDER.forEach((key, index) => {
        const row = rows.find((r) => r.key === key);
        const nonce = startingNonce + (row.nonceOffset ?? index);
        check(`2.${key}`, `${key} = CREATE(deployer, nonce ${nonce})`, same(addr(key), predicted.get(key)), addr(key));
        for (const alias of row.aliases.filter((name) => name !== key)) {
          check(`2.${alias}`, `${alias} (alias of ${key}) = the ${key} prediction`, same(addr(alias), predicted.get(alias)), addr(alias));
        }
      });
      for (const [key, nonce] of VAULT_SHARES) {
        const want = getCreateAddress({ from: addr("VAULT"), nonce });
        check(`2.${key}`, `${key} = CREATE(VAULT, nonce ${nonce})`, same(addr(key), want), addr(key));
      }
    });

    // ---------------------------------------------------------------- 3 archived ContractAddresses.sol
    await group("3", "archived ContractAddresses.sol differs from the checked-in copy only in patched constants", async () => {
      // The working-tree copy is not a reference: the reference build needs the archived file
      // copied over it. Without git HEAD (VERIFY_ALLOW_DIRTY outside a repository) the comparison
      // is skipped, never made against the archived file itself.
      let checkedIn;
      if (options.checkedInSource !== undefined) {
        checkedIn = options.checkedInSource;
        info("3", "checked-in copy supplied by the caller");
      } else if (options.allowDirty) {
        try {
          checkedIn = headBlob(root, PATCHED_FILE).toString("utf8");
        } catch {
          checkedIn = undefined;
        }
      } else {
        checkedIn = headBlob(root, PATCHED_FILE).toString("utf8");
      }
      if (checkedIn === undefined) {
        archivedValues = normalizeContractAddresses(archived, rows).values;
        skip("3.diff", "archived file against the checked-in copy", `no git HEAD copy of ${PATCHED_FILE} (--allow-dirty)`);
      } else {
        const diff = diffContractAddresses(archived, checkedIn, rows);
        archivedValues = diff.archivedValues;
        check("3.diff", `only the ${patchableConstants(rows).length} patchable constants differ`, diff.ok,
          diff.ok ? `${diff.changed.length} constants carry deployment values` : diff.problems.join(" | "));
      }
      for (const [key, want] of predicted) {
        check(`3.${key}`, `archived ${key} equals the prediction`, same(constant(key), want), constant(key));
      }
      check("3.CREATOR", "archived CREATOR equals the deployer", same(constant("CREATOR"), deployer), constant("CREATOR"));
      check("3.DEPLOY_DAY_BOUNDARY", "archived DEPLOY_DAY_BOUNDARY equals the record",
        BigInt(constant("DEPLOY_DAY_BOUNDARY")) === BigInt(record.deployDayBoundary), `${constant("DEPLOY_DAY_BOUNDARY")}`);
      const keyHash = constant("VRF_KEY_HASH");
      let lane = null;
      let laneError = "";
      try {
        lane = vrfNativeConfig(keyHash, !options.allowMocks);
      } catch (error) {
        laneError = error.message;
      }
      check("3.lane", "VRF lane gas price and premium match the key hash",
        lane !== null && BigInt(constant("VRF_LANE_MAX_GAS_PRICE")) === lane.laneMaxGasPrice && BigInt(constant("VRF_NATIVE_PREMIUM")) === lane.premium,
        laneError || `${constant("VRF_LANE_MAX_GAS_PRICE")} wei, ${constant("VRF_NATIVE_PREMIUM")}%`);
    });

    // ---------------------------------------------------------------- 4 runtime bytecode
    await group("4", "on-chain runtime bytecode equals the local build of the patched source", async () => {
      const distinct = new Map(); // address -> {keys, contract}
      const protocolKeys = Object.keys(record.contracts).filter((key) => !VAULT_SHARES.some(([share]) => share === key));
      const unknown = protocolKeys.filter((key) => KEY_TO_CONTRACT[key] === undefined);
      if (unknown.length > 0) throw new Error(`record lists contracts outside the profile: ${unknown.join(", ")}`);
      const targets = [
        ...protocolKeys.map((key) => [key, KEY_TO_CONTRACT[key]]),
        ...VAULT_SHARES.map(([key]) => [key, "DegenerusVaultShare"]),
      ];
      for (const [key, contract] of targets) {
        const entry = distinct.get(addr(key).toLowerCase()) ?? { address: addr(key), keys: [], contract };
        if (entry.contract !== contract) throw new Error(`${key} and ${entry.keys[0]} share an address but name different contracts`);
        entry.keys.push(key);
        distinct.set(addr(key).toLowerCase(), entry);
      }
      check("4.count", `${rows.length} profile deployments and ${VAULT_SHARES.length} Vault share tokens are compared`,
        distinct.size === rows.length + VAULT_SHARES.length, `${targets.length} record entries, ${distinct.size} distinct addresses`);

      // Compiler settings of each build-info used: hardhat.config.js and the record must agree.
      const checkedBuilds = new Set();
      const checkBuild = (buildPath, build) => {
        if (checkedBuilds.has(buildPath)) return;
        checkedBuilds.add(buildPath);
        const bad = [];
        const settings = describeBuild(build);
        const configured = options.config?.solidity?.compilers?.find((c) => c.version === build.solcVersion)?.settings;
        if (!configured) bad.push(`hardhat config has no compiler ${build.solcVersion}`);
        else if (settings.viaIR !== (configured.viaIR === true) || settings.evmVersion !== (configured.evmVersion ?? null) ||
          settings.optimizer.enabled !== (configured.optimizer?.enabled === true) || settings.optimizer.runs !== (configured.optimizer?.runs ?? null)) {
          bad.push("build settings differ from hardhat.config.js");
        }
        if (record.build?.solcLongVersion !== undefined) {
          const mismatched = ["solcVersion", "solcLongVersion", "viaIR", "evmVersion"].filter((k) => record.build[k] !== settings[k]);
          if (JSON.stringify(record.build.optimizer) !== JSON.stringify(settings.optimizer)) mismatched.push("optimizer");
          if (mismatched.length > 0) bad.push(`build differs from the record in ${mismatched.join(", ")}`);
        }
        check("4.build", `reference build ${basename(buildPath)} uses the configured compiler and settings`, bad.length === 0,
          bad.length === 0
            ? `solc ${build.solcLongVersion}, viaIR ${settings.viaIR}, optimizer ${JSON.stringify(settings.optimizer)}, evm ${settings.evmVersion}`
            : bad.join(" | "));
      };

      // The sources solc compiled one contract from (its metadata lists them with their keccak256)
      // must be the working-tree files, and ContractAddresses.sol the archived copy.
      const sourceHashes = new Map();
      const hashOf = (source) => {
        if (!sourceHashes.has(source)) {
          const file = source.startsWith("contracts/") ? join(root, source) : join(root, "node_modules", source);
          const bytes = source === PATCHED_FILE ? Buffer.from(archived, "utf8") : existsSync(file) ? readFileSync(file) : null;
          sourceHashes.set(source, bytes === null ? null : keccak256(bytes));
        }
        return sourceHashes.get(source);
      };
      const sourceProblems = (metadataText) => {
        const { sources } = JSON.parse(metadataText);
        const bad = [];
        for (const [source, { keccak256: expected }] of Object.entries(sources)) {
          const actual = hashOf(source);
          if (actual === null) bad.push(`${source} is missing from the working tree`);
          else if (actual !== expected) bad.push(source === PATCHED_FILE ? `${source} differs from the archived copy` : `${source} differs from the working tree`);
        }
        return { bad, count: Object.keys(sources).length };
      };

      const table = [];
      for (const { address, keys, contract } of distinct.values()) {
        const { artifact, build, buildPath } = await loadBuild(artifacts, contract, buildCache);
        checkBuild(buildPath, build);
        const built = build.output.contracts[artifact.sourceName]?.[artifact.contractName];
        const out = built?.evm?.deployedBytecode;
        if (!out) throw new Error(`${contract}: build-info holds no deployed bytecode`);
        if (Object.keys(out.linkReferences ?? {}).length > 0) throw new Error(`${contract}: runtime has unresolved library links`);
        if (`0x${out.object}` !== artifact.deployedBytecode) throw new Error(`${contract}: artifact differs from its build-info`);
        const { bad, count } = sourceProblems(built.metadata);
        const code = await provider.getCode(address);
        const result = compareRuntime(code, artifact.deployedBytecode, out.immutableReferences);
        const immutables = result.immutables.map((i) => `${i.start}+${i.length}=${i.value}`).join(" ");
        const hint = bad.some((b) => b.startsWith(PATCHED_FILE))
          ? ` | build the reference: copy the archived ContractAddresses.sol over ${PATCHED_FILE}, run 'npx hardhat compile --force', then restore the file with git checkout`
          : "";
        check(`4.${keys[0]}`, `${contract} at ${address} [${keys.join(",")}]`, result.ok && bad.length === 0,
          result.ok && bad.length === 0
            ? `size ${result.onchainSize}, stripped ${result.strippedSize}, keccak ${result.keccakStripped}, ` +
              `metadata ${result.trailerEqual ? "identical" : "differs (stripped)"}, ${count} sources match, ` +
              `immutables ${result.immutables.length}${immutables ? ` ${immutables}` : ""}`
            : [...(result.ok ? [] : [result.reason]), ...bad.slice(0, 5)].join(" | ") + hint);
        table.push({ contract, address, size: result.onchainSize, keccak: result.keccakStripped });
      }
      info("4", "contract | address | code size | keccak256 of stripped code");
      for (const row of table) info("4", `${row.contract} | ${row.address} | ${row.size} | ${row.keccak}`);
    });

    // ---------------------------------------------------------------- 4c creation transactions
    // The runtime comparison masks immutables and cannot see what a constructor wrote to storage,
    // so each deployment transaction must carry the reference creation code (metadata included)
    // followed by canonically encoded constructor arguments. The Vault creates its two share
    // tokens with creation code embedded in its own.
    await group("4c", "every deployment transaction carries the reference creation code", async () => {
      const recorded = record.deploymentBlocks;
      if (recorded === undefined || recorded === null) {
        throw new Error("record has no deploymentBlocks; the creation transactions cannot be checked");
      }
      const coder = AbiCoder.defaultAbiCoder();
      for (const [index, key] of DEPLOY_ORDER.entries()) {
        const row = rows.find((r) => r.key === key);
        const entry = recorded[key];
        if (typeof entry?.txHash !== "string") throw new Error(`record deploymentBlocks has no transaction for ${key}`);
        const contract = KEY_TO_CONTRACT[key];
        const { artifact, build } = await loadBuild(artifacts, contract, buildCache);
        const out = build.output.contracts[artifact.sourceName]?.[artifact.contractName]?.evm?.bytecode;
        if (!out) throw new Error(`${contract}: build-info holds no creation bytecode`);
        if (Object.keys(out.linkReferences ?? {}).length > 0) throw new Error(`${contract}: creation code has unresolved library links`);
        if (`0x${out.object}` !== artifact.bytecode) throw new Error(`${contract}: artifact creation code differs from its build-info`);
        const nonce = startingNonce + (row.nonceOffset ?? index);
        const tx = await provider.getTransaction(entry.txHash);
        const receipt = await provider.getTransactionReceipt(entry.txHash);
        const problems = [];
        let args = "";
        if (tx === null || receipt === null) {
          problems.push("transaction not found");
        } else {
          if (tx.to !== null) problems.push(`sent to ${tx.to}, not a contract creation`);
          if (!same(tx.from, deployer)) problems.push(`sent from ${tx.from}`);
          if (tx.nonce !== nonce) problems.push(`nonce ${tx.nonce}`);
          if (receipt.status !== 1) problems.push(`status ${receipt.status}`);
          if (!same(receipt.contractAddress ?? ZERO, addr(key))) problems.push(`created ${receipt.contractAddress}`);
          if (entry.blockNumber !== undefined && receipt.blockNumber !== entry.blockNumber) {
            problems.push(`mined in block ${receipt.blockNumber}, record says ${entry.blockNumber}`);
          }
          const split = splitCreationInput(tx.data, artifact.bytecode);
          const inputs = new Interface(artifact.abi).deploy.inputs;
          if (!split.ok) {
            problems.push(split.reason);
          } else if (inputs.length === 0) {
            if (split.args !== "0x") problems.push(`${(split.args.length - 2) / 2} bytes follow the creation code; the constructor takes none`);
          } else {
            let values = null;
            try {
              values = coder.decode(inputs, split.args);
            } catch (error) {
              problems.push(`constructor arguments do not decode: ${error.shortMessage ?? error.message}`);
            }
            if (values !== null) {
              if (coder.encode(inputs, values).toLowerCase() !== split.args.toLowerCase()) {
                problems.push("constructor arguments are not canonically encoded");
              }
              args = `, arguments ${inputs.map((p, i) => `${p.name}=${Array.isArray(values[i]) ? `[${values[i].length} items]` : values[i]}`).join(" ")}`;
            }
          }
        }
        check(`4c.${key}`, `${key} was created by ${entry.txHash} with the ${contract} creation code`, problems.length === 0,
          problems.length === 0 ? `nonce ${nonce}${args}` : problems.join(" | "));
      }
    });

    // ---------------------------------------------------------------- 5 VRF configuration
    await group("5", "VRF configuration read from the chain", async () => {
      const coordinatorAddress = constant("VRF_COORDINATOR");
      const keyHash = constant("VRF_KEY_HASH");
      const admin = await contractAt("ADMIN");
      const subId = await admin.subscriptionId();
      check("5.admin", "Admin coordinator and key hash equal the patched constants",
        same(await admin.coordinator(), coordinatorAddress) && same(await admin.vrfKeyHash(), keyHash),
        `${await admin.coordinator()} ${await admin.vrfKeyHash()}`);
      check("5.sub", "Admin subscription id is nonzero", subId > 0n, `${subId}`);

      const { build, artifact } = await loadBuild(artifacts, KEY_TO_CONTRACT.GAME, buildCache);
      const { storage, types } = build.output.contracts[artifact.sourceName][artifact.contractName].storageLayout;
      const field = async (label) => {
        const found = storage.filter((entry) => entry.label === label);
        if (found.length !== 1) throw new Error(`Game storage layout has ${found.length} entries named ${label}`);
        const [entry] = found;
        const width = BigInt(types[entry.type].numberOfBytes);
        const word = BigInt(await provider.getStorage(addr("GAME"), BigInt(entry.slot)));
        return (word >> BigInt(entry.offset * 8)) & ((1n << (width * 8n)) - 1n);
      };
      const gameCoordinator = `0x${(await field("vrfCoordinator")).toString(16).padStart(40, "0")}`;
      const gameKeyHash = `0x${(await field("vrfKeyHash")).toString(16).padStart(64, "0")}`;
      check("5.game", "Game coordinator, key hash and subscription id equal the constants and the Admin",
        same(gameCoordinator, coordinatorAddress) && same(gameKeyHash, keyHash) && (await field("vrfSubscriptionId")) === subId,
        `${gameCoordinator} ${gameKeyHash} ${await field("vrfSubscriptionId")}`);
      check("5.callback", "Game callback gas limit is 150000", (await field("vrfCallbackGasLimit")) === GAME_CALLBACK_GAS,
        `${await field("vrfCallbackGasLimit")}`);

      const coordinator = new Contract(coordinatorAddress, [
        "function getSubscription(uint256) view returns (uint96 balance, uint96 nativeBalance, uint64 reqCount, address subOwner, address[] consumers)",
        "function pendingRequestExists(uint256) view returns (bool)",
        "function s_provingKeys(bytes32) view returns (bool exists, uint64 maxGas)",
        "function s_config() view returns (uint16 minimumRequestConfirmations, uint32 maxGasLimit, bool reentrancyLock, uint32 stalenessSeconds, uint32 gasAfterPaymentCalculation, uint32 fulfillmentFlatFeeNativePPM, uint32 fulfillmentFlatFeeLinkDiscountPPM, uint8 nativePremiumPercentage, uint8 linkPremiumPercentage)",
        "function MAX_NUM_WORDS() view returns (uint32)",
        "function MAX_REQUEST_CONFIRMATIONS() view returns (uint16)",
      ], provider);
      const sub = await coordinator.getSubscription(subId);
      check("5.owner", "subscription owner is the Admin", same(sub.subOwner, addr("ADMIN")), sub.subOwner);
      check("5.consumers", "the Game is the subscription's only consumer",
        sub.consumers.length === 1 && same(sub.consumers[0], addr("GAME")), `[${sub.consumers}]`);
      check("5.fresh", "no LINK balance and no request served yet", sub.balance === 0n && sub.reqCount === 0n,
        `LINK ${sub.balance}, requests ${sub.reqCount}`);
      const seed = record.nativeVrfSeed === undefined ? undefined : BigInt(record.nativeVrfSeed);
      if (seed === undefined) info("5.native", "record has no nativeVrfSeed; native balance not compared");
      else check("5.native", "subscription native balance is at least the recorded seed", sub.nativeBalance >= seed,
        `${sub.nativeBalance} wei, seed ${seed}`);

      let real = true;
      try {
        await coordinator.s_config();
      } catch (error) {
        const absent = error.code === "CALL_EXCEPTION" || /function selector was not recognized|missing revert data/.test(error.message);
        if (!options.allowMocks || !absent) throw error;
        real = false;
      }
      if (!real) {
        skip("5.real", "real coordinator configuration (lane, config, limits)", "coordinator has no s_config(); --allow-mocks");
        return;
      }
      check("5.pending", "no request is pending", !(await coordinator.pendingRequestExists(subId)), "");
      const lane = await coordinator.s_provingKeys(keyHash);
      check("5.lane", "key hash is registered with the patched lane gas price",
        lane.exists && lane.maxGas === BigInt(constant("VRF_LANE_MAX_GAS_PRICE")), `exists ${lane.exists}, maxGas ${lane.maxGas}`);
      const config = await coordinator.s_config();
      check("5.confirmations", "mid-day confirmations (4) are at or above the coordinator minimum", config.minimumRequestConfirmations <= 4n,
        `minimum ${config.minimumRequestConfirmations}`);
      check("5.max-confirmations", "daily confirmations (6) are within the coordinator maximum", (await coordinator.MAX_REQUEST_CONFIRMATIONS()) >= 6n, "");
      check("5.max-gas", "the 150000 callback fits the coordinator ceiling", config.maxGasLimit >= GAME_CALLBACK_GAS, `${config.maxGasLimit}`);
      check("5.words", "the coordinator admits at least one word", (await coordinator.MAX_NUM_WORDS()) >= 1n, "");
      check("5.premium", "coordinator native premium equals the patched premium", BigInt(config.nativePremiumPercentage) === BigInt(constant("VRF_NATIVE_PREMIUM")),
        `${config.nativePremiumPercentage}%`);
    });

    // ---------------------------------------------------------------- 6 external addresses
    await group("6", "external addresses", async () => {
      const external = { STETH_TOKEN: constant("STETH_TOKEN"), VRF_COORDINATOR: constant("VRF_COORDINATOR") };
      for (const [key, value] of Object.entries(external)) {
        const code = await provider.getCode(value);
        check(`6.${key}`, `${key} has code`, code !== "0x", `${value}, ${(code.length - 2) / 2} bytes`);
      }
      const pinned = comparePinnedExternals(expectedChainId, { ...external, VRF_KEY_HASH: constant("VRF_KEY_HASH") });
      if (pinned.known) {
        check("6.pinned", `equal the pinned ${pinned.name} set (STETH_TOKEN, VRF_COORDINATOR, lane key hash)`, pinned.problems.length === 0, pinned.problems.join(" | "));
      } else {
        check("6.pinned", `chain ${expectedChainId} has pinned addresses, or unpinned ones are explicitly allowed`,
          options.allowUnpinned === true || options.allowMocks === true,
          `no pinned addresses for chain ${expectedChainId}; pass --allow-unpinned-externals (real chain) or --allow-mocks (local)`);
        if (options.allowUnpinned || options.allowMocks) info("6.pinned", `unpinned chain ${expectedChainId}: STETH_TOKEN and VRF_COORDINATOR hold code but are not compared with a list`);
      }
      const ens = constant("ENS_REVERSE_REGISTRAR");
      if (same(ens, ZERO)) info("6.ENS", "ENS_REVERSE_REGISTRAR is zero (self-naming disabled)");
      else {
        check("6.ENS", "ENS_REVERSE_REGISTRAR has code", (await provider.getCode(ens)) !== "0x", ens);
        info("6.ENS", "ENS_REVERSE_REGISTRAR is not in any pinned list; confirm it by hand");
      }
    });

    // ---------------------------------------------------------------- 7 initial state
    await group("7", "initial state of a fresh deployment", async () => {
      const game = await contractAt("GAME");
      check("7.level", "level 0", (await game.currentLvl()) === 0n, "");
      check("7.price", "mint price 0.01 ETH", (await game.mintPrice()) === parseEther("0.01"), `${await game.mintPrice()}`);
      check("7.jackpot", "not in jackpot phase", (await game.jackpotPhase()) === false, "");
      check("7.gameover", "not game over", (await game.gameOver()) === false, "");
      check("7.day", "logical day 1", (await game.currentDayView_g542950()) === 1n, `${await game.currentDayView_g542950()}`);

      const coin = await contractAt("COIN");
      check("7.flip-supply", "FLIP total supply 0", (await coin.totalSupply()) === 0n, "");
      check("7.flip-vault", "FLIP vault mint allowance 0", (await coin.vaultMintAllowance()) === 0n, "");
      const coinflip = await contractAt("COINFLIP");
      for (const key of ["VAULT", "SDGNRS"]) {
        check(`7.seed-${key}`, `Coinflip seed window stakes 200000 for ${key}`, (await coinflip.coinflipAmount(addr(key))) === COINFLIP_SEED,
          `${await coinflip.coinflipAmount(addr(key))}`);
      }
      const sdgnrs = await contractAt("SDGNRS");
      const wrapperBalance = await sdgnrs.balanceOf(addr("DGNRS"));
      const supply = await sdgnrs.totalSupply();
      check("7.sdgnrs-wrapper", "DGNRS wrapper holds 20% of sDGNRS", wrapperBalance === (supply * SDGNRS_WRAPPER_BPS) / 10000n, `${wrapperBalance} of ${supply}`);
      const dgnrs = await contractAt("DGNRS");
      check("7.dgnrs-vault", "the Vault holds the initial 50B DGNRS", (await dgnrs.balanceOf(addr("VAULT"))) === DGNRS_VAULT_INITIAL, `${await dgnrs.balanceOf(addr("VAULT"))}`);
      check("7.dgnrs-deployer", "the deployer holds no DGNRS", (await dgnrs.balanceOf(deployer)) === 0n, "");

      const pass = await contractAt("DEITY_PASS");
      check("7.deity-0", "deity pass 0 is held by the Vault (initProtocolDeity done)", same(await pass.ownerOf(0), addr("VAULT")), await pass.ownerOf(0));
      check("7.deity-6", "deity pass 6 is held by sDGNRS (initProtocolDeity done)", same(await pass.ownerOf(6), addr("SDGNRS")), await pass.ownerOf(6));

      const icons = await contractAt("ICONS_32");
      const finalizeOnBootstrap = await icons.finalizeOnBootstrap();
      if (record.icons32Finalize === undefined) info("7.icons-option", "record has no icons32Finalize; the option is read from the chain only");
      else check("7.icons-option", "Icons32Data finalize option equals the record", finalizeOnBootstrap === record.icons32Finalize, `${finalizeOnBootstrap}`);
      check("7.icons-state", "Icons32Data fully initialised, bootstrap closed, finalized as configured",
        (await icons.initializedMask()) === ICONS_COMPLETE_MASK && (await icons.bootstrapClosed()) === true && (await icons.finalized()) === finalizeOnBootstrap,
        `mask ${await icons.initializedMask()}, closed ${await icons.bootstrapClosed()}, finalized ${await icons.finalized()}`);
      const dataset = JSON.parse(readFileSync(join(root, "scripts/data/icons32Data.symbolOrder.json"), "utf8"));
      let mismatches = 0;
      for (let i = 0; i < 33; i++) if ((await icons.data(i)) !== dataset.paths[i]) mismatches++;
      for (let q = 0; q < 3; q++) for (let i = 0; i < 8; i++) if ((await icons.symbol(q, i)) !== dataset[`symQ${q + 1}`][i]) mismatches++;
      check("7.icons-data", "Icons32Data holds the symbol-ordered dataset (33 paths, 24 names)", mismatches === 0, `${mismatches} mismatches`);

      for (const [key, , symbol] of VAULT_SHARES) {
        const share = await contractAt(key, "DegenerusVaultShare");
        check(`7.${symbol}`, `${symbol} identity and supply`, (await share.symbol()) === symbol && (await share.totalSupply()) === VAULT_SHARE_SUPPLY,
          `${await share.symbol()} ${await share.totalSupply()}`);
      }
      const vault = await contractAt("VAULT");
      check("7.vault-dgve", "Vault dgve() is the recorded DGVE", same(await vault.dgve(), addr("VAULT_ETH_SHARE")), await vault.dgve());

      // DEPLOY_DAY_BOUNDARY against the blocks of the first, the Game's and the last deployment.
      // deploy.js takes it from the latest block before it compiles. A crossing of one 22:57 UTC
      // boundary between the Game's and sDGNRS's creation makes the Vault or sDGNRS constructor
      // revert, so such a deployment has no code there and fails check 4. A crossing anywhere
      // else completes and plays exactly like a deployment that did not cross
      // (test/deploy/DeployDayCrossing.test.js), one calendar day later when the Game itself was
      // created after the boundary. One crossing is accepted and named; an earlier day or a second
      // crossing fails.
      const constantBoundary = Number(constant("DEPLOY_DAY_BOUNDARY"));
      const blocks = [];
      const recorded = record.deploymentBlocks;
      if (recorded?.GAME) {
        const picks = [...new Set([DEPLOY_ORDER[0], "GAME", DEPLOY_ORDER[DEPLOY_ORDER.length - 1]])];
        for (const key of picks) {
          const entry = recorded[key];
          if (!entry) throw new Error(`record deploymentBlocks has no ${key}`);
          const receipt = await provider.getTransactionReceipt(entry.txHash);
          const ok = receipt !== null && receipt.status === 1 && same(receipt.contractAddress ?? ZERO, addr(key)) && same(receipt.from, deployer) &&
            (entry.blockNumber === undefined || receipt.blockNumber === entry.blockNumber);
          check(`7.tx-${key}`, `${key} deployment transaction ${entry.txHash} created it, from the deployer`, ok, `block ${receipt?.blockNumber}`);
          const block = await provider.getBlock(receipt.blockNumber);
          blocks.push({ key, number: block.number, timestamp: block.timestamp });
        }
      } else {
        info("7.day", "record has no deploymentBlocks; the Game's deployment block is found by bisecting eth_getCode (needs historical state)");
        let low = 0;
        let high = await provider.getBlockNumber();
        if ((await provider.getCode(addr("GAME"), high)) === "0x") throw new Error("no code at the Game address");
        while (low < high) {
          const mid = Math.floor((low + high) / 2);
          if ((await provider.getCode(addr("GAME"), mid)) === "0x") low = mid + 1;
          else high = mid;
        }
        const block = await provider.getBlock(low);
        blocks.push({ key: "GAME", number: block.number, timestamp: block.timestamp });
      }
      for (const { key, number, timestamp } of blocks) {
        const derived = computeDeployDayBoundary(timestamp);
        const crossed = derived === constantBoundary + 1 ? " (one 22:57 UTC boundary later: accepted)" : "";
        check(`7.boundary-${key}`,
          `the ${key} deployment block lies on day DEPLOY_DAY_BOUNDARY or the next (day = floor((timestamp - 82620) / 86400))`,
          derived === constantBoundary || derived === constantBoundary + 1,
          `block ${number}, timestamp ${timestamp}, day ${derived}, constant ${constantBoundary}${crossed}`);
      }
    });

    // ---------------------------------------------------------------- 8 ownership
    await group("8", "ownership", async () => {
      const vault = await contractAt("VAULT");
      const governance = await contractAt("OWNER_GOVERNANCE");
      check("8.isVaultOwner", "isVaultOwner is true for the OwnerGovernance contract and false for the deployer",
        (await vault.isVaultOwner(addr("OWNER_GOVERNANCE"))) === true && (await vault.isVaultOwner(deployer)) === false, "");
      check("8.governance-dgve", "OwnerGovernance counts the Vault's DGVE", same(await governance.dgve(), addr("VAULT_ETH_SHARE")), await governance.dgve());
      const holder = options.vaultOwner ?? deployer;
      if (!options.vaultOwner) info("8", `no expected vault owner given (VERIFY_VAULT_OWNER); using the deployer ${deployer}`);
      for (const [key, , symbol] of VAULT_SHARES) {
        const share = await contractAt(key, "DegenerusVaultShare");
        const supply = await share.totalSupply();
        const balance = await share.balanceOf(holder);
        check(`8.${symbol}`, `${holder} holds the entire ${symbol} supply`, balance === supply, `${balance} of ${supply}`);
      }
      const admin = await contractAt("ADMIN");
      const coordinator = new Contract(constant("VRF_COORDINATOR"), [
        "function getSubscription(uint256) view returns (uint96, uint96, uint64, address, address[])",
      ], provider);
      const owner = (await coordinator.getSubscription(await admin.subscriptionId()))[3];
      check("8.subscription", "the VRF subscription is owned by the Admin contract", same(owner, addr("ADMIN")), owner);
    });
  };

  try {
    await run();
  } catch (error) {
    if (!(error instanceof CheckFailed)) throw error;
  }
  const { ok, summary } = verdict(results, expectedChainId);
  const stopped = !all && results.some((r) => r.status === "FAIL");
  log(`${summary}${stopped ? "; stopped at the first failure" : ""}`);
  return { ok, results };
}

/**
 * The overall result. A FAIL fails it; a SKIP proves nothing, so off the local chain (where only
 * the explicit overrides produce one) it makes the result INCOMPLETE, which is not a pass.
 * @returns {{ok: boolean, summary: string}}
 */
export function verdict(results, chainId) {
  const count = (status) => results.filter((r) => r.status === status).length;
  const [failed, passed, skipped] = [count("FAIL"), count("PASS"), count("SKIP")];
  if (failed > 0) return { ok: false, summary: `RESULT: FAIL (${failed} failed, ${passed} passed, ${skipped} skipped)` };
  if (passed === 0) return { ok: false, summary: "RESULT: FAIL (no check ran)" };
  if (skipped > 0 && BigInt(chainId) !== LOCAL_CHAIN_ID) {
    return { ok: false, summary: `RESULT: INCOMPLETE (${passed} passed, ${skipped} skipped; a skip passes only on chain ${LOCAL_CHAIN_ID})` };
  }
  return { ok: true, summary: `RESULT: PASS (${passed} checks passed, ${skipped} skipped)` };
}
