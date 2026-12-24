import { usesAffiliateBootstrap } from "./lib/deploymentManifest.js";
import { vrfNativeConfig, nativeSeed } from "./lib/vrfNativeConfig.js";
import hre from "hardhat";
import {
  readFileSync,
  writeFileSync,
  mkdirSync,
  existsSync,
  copyFileSync,
  readdirSync,
  realpathSync,
} from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import {
  predictAddresses,
  reserveDeploymentNonces,
  computeDeployDayBoundary,
  DEPLOY_ORDER,
  expandAliases,
  KEY_TO_CONTRACT,
} from "./lib/predictAddresses.js";
import {
  patchContractAddresses,
  cleanupBackup,
} from "./lib/patchContractAddresses.js";
import {
  settledNonce,
  verifyAddresses,
  waitMined,
  wireIcons32,
} from "./lib/deployHelpers.js";
import { PROFILE } from "./lib/deploymentProfiles.js";
import {
  acceptsLargeTransactions,
  assertDeployTree,
  assertExternals,
  assertBoundaryMargin,
  assertLaunchBalance,
  assertResumeDay,
  boundaryMarginSeconds,
  deployDayOffset,
  GAME_MARGIN_SECONDS,
  genesisGasLimit,
  launchCost,
  secondsToNextBoundary,
} from "./lib/deployGuards.js";
import {
  assertConfirmed,
  assertKnownFields,
  assertSameSettings,
  iconsFinalizeOption,
  settingsCode,
  settingsScreen,
} from "./lib/deploySettings.js";
import { assertCreated, countLanded, openProgress, progressFile, saveProgress } from "./lib/deployProgress.js";
import { sha256Hex, describeBuild, loadBuild, PATCHED_FILE } from "./lib/buildProvenance.js";

const __dirname = dirname(fileURLToPath(import.meta.url));

/**
 * The whole deployment. `npx hardhat run scripts/deploy.js` runs it with the default directory;
 * test/deploy/DeployEndToEnd.test.js imports it and passes a temporary one.
 *
 * On a real network a first run prints the settings and stops; CONFIRM_SETTINGS=<their code> sends.
 * From then on a progress file in the same directory describes the launch, and RESUME=1 finishes
 * one that stopped anywhere.
 * @param {{deploymentsDir?: string}} [options] where the record and its archive are written
 * @returns {Promise<{manifestPath: string, archiveDir: string, manifest: object}>}
 */
export async function main({ deploymentsDir = resolve(__dirname, "../deployments") } = {}) {
  const [deployer] = await hre.ethers.getSigners();
  const provider = hre.ethers.provider;
  const network = hre.network.name;

  const chainId = (await provider.getNetwork()).chainId;
  const tree = assertDeployTree({ root: resolve(__dirname, ".."), networkName: network, chainId, env: process.env });

  const progressPath = progressFile(deploymentsDir, chainId, deployer.address);
  const saved = openProgress(progressPath, process.env.RESUME === "1");
  const startingNonce = saved ? saved.startingNonce : await deployer.getNonce();
  if (!saved && await deployer.getNonce("pending") !== startingNonce) {
    throw new Error("The deployer has a transaction that is not mined yet; nothing was sent. Start when it is mined.");
  }

  console.log(`Deployer: ${deployer.address}`);
  console.log(`Network:  ${network} (chain ${chainId})`);
  console.log(`Profile:  ${PROFILE}`);
  console.log(`Commit:   ${tree.git.available ? tree.git.commit : "unavailable"}${tree.git.available && tree.git.dirty.length ? " (dirty)" : ""}`);
  console.log(`Nonce:    ${startingNonce}`);
  console.log(`Deploying ${DEPLOY_ORDER.length} contracts (including DGNRS liquid wrapper)...\n`);

  // 1. Predict all addresses
  const predicted = predictAddresses(deployer.address, startingNonce);

  // 2. Compute deploy day boundary
  const block = await provider.getBlock("latest");
  const deployDayBoundary = saved ? saved.deployDayBoundary : computeDeployDayBoundary(block.timestamp);
  const margin = boundaryMarginSeconds(process.env.DEPLOY_DAY_MARGIN_SECONDS);
  if (!tree.local && !saved) {
    console.log(`Day boundary margin: ${assertBoundaryMargin(block.timestamp, margin)}s to the next 22:57 UTC.`);
  }

  // 3. External addresses from environment
  const vrfKeyHash = process.env.VRF_KEY_HASH;
  if (!vrfKeyHash) throw new Error("VRF_KEY_HASH not set in .env");

  const external = {
    STETH_TOKEN: process.env.STETH_TOKEN,
    VRF_COORDINATOR: process.env.VRF_COORDINATOR,
    CREATOR: deployer.address,
  };

  // Validate all external addresses are set
  for (const [key, val] of Object.entries(external)) {
    if (!val) throw new Error(`${key} not set in .env`);
  }

  // Optional: ENS reverse registrar for contract self-naming. If unset, the
  // constant stays address(0) and every constructor's setName call is skipped.
  if (process.env.ENS_REVERSE_REGISTRAR) {
    external.ENS_REVERSE_REGISTRAR = process.env.ENS_REVERSE_REGISTRAR;
  }

  await assertExternals({ provider, chainId, external, vrfKeyHash });

  const vrfConfig = vrfNativeConfig(vrfKeyHash, true);
  const nativeVrfSeed = nativeSeed(vrfConfig, process.env.VRF_NATIVE_SEED);
  const coordinator = new hre.ethers.Contract(external.VRF_COORDINATOR, [
    "function s_provingKeys(bytes32) view returns (bool exists,uint64 maxGas)",
    "function fundSubscriptionWithNative(uint256) payable",
    "function getSubscription(uint256) view returns (uint96,uint96,uint64,address,address[])"
  ], deployer);
  const lane = await coordinator.s_provingKeys(vrfKeyHash);
  if (!lane.exists || lane.maxGas !== vrfConfig.laneMaxGasPrice) throw new Error("VRF key hash / lane mismatch");

  const affiliateBootstrap = parseAffiliateBootstrap();
  const affiliatePreReferrals = parseAffiliatePreReferrals();
  checkAffiliateBootstrap(affiliateBootstrap, affiliatePreReferrals, predicted);
  const finalizeIcons = iconsFinalizeOption(process.env.ICONS32_FINALIZE);
  const settings = {
    network,
    chainId: chainId.toString(),
    deployer: deployer.address,
    profile: PROFILE,
    commit: tree.git.available ? tree.git.commit : null,
    external,
    vrfKeyHash,
    nativeVrfSeed: nativeVrfSeed.toString(),
    affiliates: affiliateBootstrap,
    referrals: affiliatePreReferrals,
    icons32Finalize: finalizeIcons,
  };

  // Where an unfinished launch stands: the deployer's nonce counts its creations.
  let landed = 0;
  if (saved) {
    assertSameSettings(saved.settings, settings);
    const nonce = await settledNonce({ provider, from: deployer.address, waiting: saved.waiting });
    landed = await countLanded(provider, predicted, startingNonce, nonce);
    console.log(`${landed} of ${DEPLOY_ORDER.length} contracts are on chain; next nonce ${nonce}.`);
  }
  const gameLanded = landed > DEPLOY_ORDER.indexOf("GAME");
  if (saved && !gameLanded) {
    const now = (await provider.getBlock("latest")).timestamp;
    assertResumeDay(deployDayBoundary, now, landed);
    if (!tree.local) assertBoundaryMargin(now, margin);
  }

  // The settings on one screen, with what the launch costs at the current fee
  const { gasPrice } = await provider.getFeeData();
  const largeTransactions = await acceptsLargeTransactions(provider, deployer.address);
  const cost = launchCost({
    largeTransactions,
    gasPrice,
    deposit: saved?.steps.funding ? 0n : nativeVrfSeed,
    // The steps after the creations take about as much gas as 8 of them, or less.
    left: DEPLOY_ORDER.length + 8 - landed,
    total: DEPLOY_ORDER.length + 8,
  });
  const balance = await provider.getBalance(deployer.address);
  console.log(`\n${settingsScreen({
    settings,
    startingNonce,
    deployDayBoundary,
    dirty: !tree.local && (!tree.git.available || tree.git.dirty.length > 0),
    secondsLeft: secondsToNextBoundary(block.timestamp),
    defaultDeposit: nativeSeed(vrfConfig),
    cost,
    balance,
    resuming: saved !== null,
  })}`);
  assertLaunchBalance(balance, cost);
  if (!tree.local && !saved) assertConfirmed(settingsCode(settings, startingNonce, deployDayBoundary), process.env.CONFIRM_SETTINGS);

  // 4. Patch ContractAddresses.sol
  console.log("Patching ContractAddresses.sol...");
  patchContractAddresses(predicted, saved ? saved.settings.external : external, deployDayBoundary, saved ? saved.settings.vrfKeyHash : vrfKeyHash);

  // 5. Recompile. A resumed launch keeps the build that is still there.
  console.log("Recompiling...");
  await hre.run("compile", { force: !saved, quiet: true });
  // Every build-info of a deployed contract must hold the patched ContractAddresses.sol as it is
  // on disk now; that copy, the one solc compiled, is what gets archived.
  const contractAddressesSource = readFileSync(resolve(__dirname, "../contracts/ContractAddresses.sol"), "utf8");
  const buildCache = new Map();
  const compilers = new Map();
  for (const name of new Set(Object.values(KEY_TO_CONTRACT))) {
    const { build } = await loadBuild(hre.artifacts, name, buildCache);
    if (build.input.sources[PATCHED_FILE]?.content !== contractAddressesSource) {
      throw new Error(`The build of ${name} did not compile the patched ContractAddresses.sol`);
    }
    const info = describeBuild(build);
    compilers.set(JSON.stringify(info), info);
  }
  if (compilers.size !== 1) throw new Error("The deployed contracts were not built with one compiler configuration");
  const contractAddressesSha256 = sha256Hex(contractAddressesSource);
  if (saved && saved.contractAddressesSha256 !== contractAddressesSha256) {
    throw new Error("The patched ContractAddresses.sol differs from the one this launch was compiled from");
  }
  const compiler = [...compilers.values()][0];
  console.log(`Compiler: solc ${compiler.solcLongVersion}, viaIR ${compiler.viaIR}, optimizer ${JSON.stringify(compiler.optimizer)}, evm ${compiler.evmVersion}`);

  // Again after compiling, before the first transaction: a crossing between the Game's and
  // sDGNRS's creation ends the deployment (see deployDayOffset in scripts/lib/deployGuards.js).
  if (!tree.local && !saved) {
    const now = await provider.getBlock("latest");
    if (computeDeployDayBoundary(now.timestamp) !== deployDayBoundary) {
      throw new Error("The 22:57 UTC boundary passed while compiling; nothing was sent. Run the deployment again.");
    }
    console.log(`Day boundary margin after compiling: ${assertBoundaryMargin(now.timestamp, margin)}s.`);
  }

  // From here on the launch can be resumed.
  const progress = saved ?? {
    settings,
    startingNonce,
    deployDayBoundary,
    timestamp: block.timestamp,
    startBlock: block.number,
    contractAddressesSha256,
    contracts: {},
    steps: {},
    waiting: null,
  };
  const save = () => saveProgress(progressPath, progress);
  save();

  /** Send one transaction, record its hash at once, and wait until it is mined. */
  const sendStep = async (label, { to, data, value = 0n, gasLimit }, nonce) => {
    nonce ??= await deployer.getNonce("pending");
    gasLimit ??= await provider.estimateGas({ from: deployer.address, to, data, value });
    process.stdout.write(`  ${label}...`);
    const hash = await provider.send("eth_sendTransaction", [{
      from: deployer.address, to, data,
      value: hre.ethers.toQuantity(value), gas: hre.ethers.toQuantity(gasLimit), nonce: hre.ethers.toQuantity(nonce),
    }]);
    progress.waiting = { step: label, nonce, txHash: hash };
    save();
    process.stdout.write(` sent ${hash}...`);
    return waitMined({ provider, from: deployer.address, nonce, hash, label });
  };

  // 6. Deploy in order
  const deployed = new Map();
  const deploymentBlocks = {};
  if (affiliateBootstrap.owners.length != 0) {
    console.log(
      `Bootstrapping ${affiliateBootstrap.owners.length} affiliate code(s) from AFFILIATE_BOOTSTRAP_JSON...`
    );
  }
  if (affiliatePreReferrals.players.length != 0) {
    console.log(
      `Pre-seeding ${affiliatePreReferrals.players.length} referral(s) from AFFILIATE_PREFERRALS_JSON...`
    );
  }
  try {
    for (const [index, key] of DEPLOY_ORDER.entries()) {
      const contractName = KEY_TO_CONTRACT[key];
      const args = getConstructorArgs(
        key,
        predicted,
        affiliateBootstrap,
        affiliatePreReferrals,
        finalizeIcons
      );
      const { data } = await (await hre.ethers.getContractFactory(contractName)).getDeployTransaction(...args);
      const nonce = startingNonce + index;

      let txHash, addr;
      if (index < landed) {
        const hash = progress.contracts[key]?.txHash ?? (progress.waiting?.nonce === nonce ? progress.waiting.txHash : null);
        txHash = await assertCreated({ provider, address: deployer.address, nonce, hash, data, fromBlock: progress.startBlock, key });
        addr = predicted.get(key);
        console.log(`  [${key}] ${contractName}... on chain ${addr}`);
      } else {
        if (index === landed && gameLanded) await assertNoDailyRequestDue(deployer, predicted, key);
        if (key === "GAME" && !tree.local) {
          assertBoundaryMargin((await provider.getBlock("latest")).timestamp, Math.min(margin, GAME_MARGIN_SECONDS));
        }
        await reserveDeploymentNonces(deployer, key, startingNonce);
        const receipt = await sendStep(`[${key}] ${contractName}`, { data }, nonce);
        ({ hash: txHash, contractAddress: addr } = receipt);
        console.log(` ${addr}`);
      }
      deployed.set(key, addr);
      // The block of the transaction is looked up after the last CREATE.
      deploymentBlocks[key] = { txHash };
      progress.contracts[key] = { txHash };
      save();

      // Fail at the FIRST divergence, not after the full deployment. Every address is baked
      // into ContractAddresses.sol as a compile-time constant, so once one lands
      // off-prediction the whole deployment is unusable — there is nothing to
      // salvage by continuing, and each further deploy is wasted gas.
      const want = predicted.get(key);
      if (addr.toLowerCase() !== want.toLowerCase()) {
        throw new Error(
          `Address divergence at [${key}] (${deployed.size}/${DEPLOY_ORDER.length}):\n` +
            `  expected ${want}\n  got      ${addr}\n` +
            `The deployer nonce moved unexpectedly — something else spent a nonce ` +
            `from ${deployer.address} mid-deploy. STOP: every already-deployed ` +
            `contract is unusable. Re-run from a clean nonce on a quiet key.`
        );
      }
    }

    // 7. Verify addresses
    console.log("\nVerifying address predictions...");
    for (const [alias, addr] of expandAliases(deployed)) deployed.set(alias, addr);
    verifyAddresses(predicted, deployed);
    console.log("All addresses match predictions.\n");

    // Record each deployment's block. Informational: a failed lookup or a crossed 22:57 UTC
    // boundary is reported and never stops a deployment whose contracts are already on chain.
    const crossed = [];
    for (const [key, entry] of Object.entries(deploymentBlocks)) {
      try {
        const receipt = await hre.ethers.provider.getTransactionReceipt(entry.txHash);
        const deployBlock = await hre.ethers.provider.getBlock(receipt.blockNumber);
        entry.blockNumber = receipt.blockNumber;
        entry.blockTimestamp = deployBlock.timestamp;
        if (deployDayOffset(deployDayBoundary, deployBlock.timestamp) !== 0) crossed.push(key);
      } catch {
        console.log(`  WARN: block of the ${key} deployment not found; the record keeps its transaction hash only`);
      }
    }
    if (crossed.length > 0) {
      console.log(
        `  NOTE: ${crossed.join(", ")} landed after the 22:57 UTC boundary following DEPLOY_DAY_BOUNDARY ` +
          `${deployDayBoundary}. The deployment completed, so the crossing came before the Game or ` +
          `after sDGNRS; it plays like one that did not cross${crossed.includes("GAME") ? ", starting on the calendar day the Game was created" : ""}.\n`
      );
    }

    // Seed directly: deployment funding earns no donor credit. Keep every CREATE nonce fixed.
    const admin = await hre.ethers.getContractAt("DegenerusAdmin", deployed.get("ADMIN"), deployer);
    const subscriptionId = await admin.subscriptionId();
    if (!progress.steps.funding) {
      // Short of the seed by all of it, except after a transaction this file does not record.
      const due = nativeVrfSeed - (await coordinator.getSubscription(subscriptionId))[1];
      if (due > 0n) {
        await sendStep("VRF subscription funding", {
          to: external.VRF_COORDINATOR,
          data: coordinator.interface.encodeFunctionData("fundSubscriptionWithNative", [subscriptionId]),
          value: due,
        });
        console.log(` ${hre.ethers.formatEther(due)} ETH`);
      }
      if ((await coordinator.getSubscription(subscriptionId))[1] < nativeVrfSeed) {
        throw new Error("Native VRF seed verification failed");
      }
      progress.steps.funding = due > 0n ? progress.waiting.txHash : "found funded";
      save();
    }

    // Keep this transaction after all CREATEs so predicted addresses do not shift.
    const game = await hre.ethers.getContractAt("DegenerusGame", deployed.get("GAME"), deployer);
    const deityPass = await hre.ethers.getContractAt("DegenerusDeityPass", deployed.get("DEITY_PASS"), deployer);
    if (await deityPass.balanceOf(deployed.get("VAULT")) === 0n) {
      const genesisReceipt = await sendStep("initProtocolDeity", {
        to: deployed.get("GAME"),
        data: game.interface.encodeFunctionData("initProtocolDeity"),
        gasLimit: await genesisGasLimit(game, { largeTransactions }),
      });
      console.log(`\nProtocol deities initialized together (${genesisReceipt.gasUsed} gas).\n`);
      progress.steps.genesis = genesisReceipt.hash;
      save();
    } else {
      console.log("Protocol deities are initialized.\n");
    }

    // 7b. Record the vault's constructor-deployed share tokens (DGVF/DGVE) so
    // downstream tooling (ens-register.js forward records) can reach them.
    // The share references are private immutables. The vault constructor
    // creates DGVF first and DGVE second, so derive their CREATE identities
    // and verify the deployed contracts before recording them.
    for (const [key, nonce, symbol] of [
      ["VAULT_FLIP_SHARE", 1, "DGVF"],
      ["VAULT_ETH_SHARE", 2, "DGVE"],
    ]) {
      const address = hre.ethers.getCreateAddress({ from: deployed.get("VAULT"), nonce });
      if (await hre.ethers.provider.getCode(address) === "0x") {
        throw new Error(`Missing constructor-deployed ${symbol} at ${address}`);
      }
      const share = await hre.ethers.getContractAt("DegenerusVaultShare", address, deployer);
      const supply = await share.totalSupply();
      if (await share.symbol() !== symbol || supply === 0n
          || await share.balanceOf(deployer.address) !== supply) {
        throw new Error(`Unexpected constructor-deployed ${symbol} identity or initial supply`);
      }
      deployed.set(key, address);
    }
    console.log(`  [VAULT_FLIP_SHARE] DGVF ${deployed.get("VAULT_FLIP_SHARE")}`);
    console.log(`  [VAULT_ETH_SHARE]  DGVE ${deployed.get("VAULT_ETH_SHARE")}\n`);

    // 8. Wire Icons32Data (33 paths + 3 name quadrants). MUST use the
    //    symbol-ordered dataset — the legacy icons32Data.json is badge-FILE
    //    ordered and mismaps the whole cards quadrant. finalize() is an
    //    IRREVERSIBLE lock, selected before deployment by ICONS32_FINALIZE=1.
    //    The final initial upload then finalizes atomically.
    console.log(
      `Wiring Icons32Data (33 paths, 3 name quadrants, finalize=${finalizeIcons})...`
    );
    const iconsData = JSON.parse(
      readFileSync(resolve(__dirname, "data/icons32Data.symbolOrder.json"), "utf8")
    );
    const icons32 = await hre.ethers.getContractAt(
      "Icons32Data",
      deployed.get("ICONS_32"),
      deployer
    );
    await wireIcons32(icons32, iconsData, {
      finalize: finalizeIcons,
      send: async (label, tx) => {
        await sendStep(label, tx);
        console.log(" done");
      },
    });
    progress.steps.icons = "wired";
    progress.waiting = null;
    save();
    console.log(
      finalizeIcons
        ? "Icons32Data wired and FINALIZED (permanently immutable).\n"
        : "Icons32Data wired; bootstrap closed. Later finalization requires governance.\n"
    );

    // 9. Save deployment manifest
    const manifest = {
      network,
      chainId: chainId.toString(),
      profile: PROFILE,
      deployer: deployer.address,
      startingNonce,
      nativeVrfSeed: nativeVrfSeed.toString(),
      deployDayBoundary,
      timestamp: progress.timestamp,
      icons32Finalize: finalizeIcons,
      build: {
        gitCommit: tree.git.available ? tree.git.commit : null,
        gitDirty: !tree.git.available || tree.git.dirty.length > 0,
        dirtyOverride: tree.overridden,
        contractAddressesSha256,
        ...compiler,
      },
      deploymentBlocks,
      contracts: Object.fromEntries(deployed),
    };

    if (!existsSync(deploymentsDir)) {
      mkdirSync(deploymentsDir, { recursive: true });
    }
    const stamp = Date.now();
    const manifestPath = resolve(deploymentsDir, `${network}-${stamp}.json`);
    writeFileSync(manifestPath, JSON.stringify(manifest, null, 2));
    console.log(`Manifest saved: ${manifestPath}`);

    // 10. Archive everything Etherscan verification needs, RIGHT NOW.
    //
    //     ContractAddresses.sol is generated: this run patched it with the real
    //     predicted addresses, and it is the only source that compiles to the
    //     deployed bytecode. It is also destroyed by the next `make test-foundry`
    //     (that target ends with `git checkout -- contracts/ContractAddresses.sol`)
    //     and re-patched by any hardhat run. Copy it, plus the solc build-info
    //     (full standard-json input + output), before anything can touch them.
    const archiveDir = resolve(deploymentsDir, `${network}-${stamp}`);
    mkdirSync(archiveDir, { recursive: true });
    writeFileSync(
      resolve(archiveDir, "manifest.json"),
      JSON.stringify(manifest, null, 2)
    );
    writeFileSync(resolve(archiveDir, "ContractAddresses.sol"), contractAddressesSource, "utf8");

    const buildInfoDir = resolve(__dirname, "../artifacts/build-info");
    let buildInfoCount = 0;
    if (existsSync(buildInfoDir)) {
      for (const f of readdirSync(buildInfoDir).filter((n) => n.endsWith(".json"))) {
        copyFileSync(resolve(buildInfoDir, f), resolve(archiveDir, f));
        buildInfoCount++;
      }
    }

    // ABIs for the indexer / frontend (deploy-local.js exports these; production
    // did not, so every mainnet consumer was left to dig them out of artifacts/).
    const abisDir = resolve(archiveDir, "abis");
    mkdirSync(abisDir, { recursive: true });
    const abiNames = new Set([
      ...Object.values(KEY_TO_CONTRACT),
      "DegenerusQuests", // hosted at Coinflip; retain semantic ABI files for clients
      "DegenerusAffiliate",
      "DegenerusVaultShare", // DGVF/DGVE, deployed from the vault constructor
      "DegenerusGameLens", // deployment-decoupled periphery, deployed separately
      "CrapsLens", // craps view periphery, deployed separately
      "DeityBoonViewer",
    ]);
    let abiCount = 0;
    for (const name of abiNames) {
      try {
        const artifact = await hre.artifacts.readArtifact(name);
        writeFileSync(
          resolve(abisDir, `${name}.json`),
          JSON.stringify(artifact.abi, null, 2)
        );
        abiCount++;
      } catch {
        console.log(`  WARN: no artifact for ${name}, ABI skipped`);
      }
    }

    console.log(`Archive saved: ${archiveDir}`);
    console.log(
      `  ContractAddresses.sol + ${buildInfoCount} build-info + ${abiCount} ABIs`
    );
    if (buildInfoCount === 0) {
      console.log(
        "  WARN: no build-info found — Etherscan verification will need a rebuild " +
          "from the archived ContractAddresses.sol."
      );
    }
    progress.finished = archiveDir;
    save();
    return { manifestPath, archiveDir, manifest };
  } catch (error) {
    console.log(
      `\nStopped. ${Object.keys(progress.contracts).length} of ${DEPLOY_ORDER.length} contracts are recorded in ${progressPath}. ` +
        "Run the same command with RESUME=1: it checks the chain and finishes the launch, or says why it cannot."
    );
    throw error;
  } finally {
    // ContractAddresses.sol is generated on demand — leave it as-patched and
    // just purge any stale backup so it can't resurrect a removed constant.
    cleanupBackup();
  }
}

/**
 * Between the Game's creation and sDGNRS's a due daily request makes the Vault and sDGNRS
 * constructors revert (see deployDayOffset in scripts/lib/deployGuards.js), and nothing can serve
 * it before the Admin exists.
 */
async function assertNoDailyRequestDue(deployer, predicted, key) {
  if (DEPLOY_ORDER.indexOf(key) > DEPLOY_ORDER.indexOf("SDGNRS")) return;
  const game = await hre.ethers.getContractAt("DegenerusGame", predicted.get("GAME"), deployer);
  if (await game.currentWallDayView() > (await game.dailySessionState())[1]) {
    throw new Error("The 22:57 UTC boundary passed between the Game and sDGNRS. This launch cannot be finished: discard it and start a new one.");
  }
}

/**
 * Return constructor arguments for contracts that need them.
 * DegenerusAffiliate takes constructor args.
 */
function getConstructorArgs(
  key,
  predicted,
  affiliateBootstrap,
  affiliatePreReferrals,
  finalizeIcons
) {
  if (key === "ICONS_32") return [finalizeIcons];
  if (usesAffiliateBootstrap(key)) {
    return [
      affiliateBootstrap.owners,
      affiliateBootstrap.codes,
      affiliateBootstrap.kickbacks,
      affiliatePreReferrals.players,
      affiliatePreReferrals.codes,
    ];
  }
  return [];
}

/**
 * Parse optional affiliate bootstrap config from env:
 * AFFILIATE_BOOTSTRAP_JSON='[{"owner":"0x...","code":"ALICE","kickbackPct":10}]'
 * `code` may be either a 0x-prefixed bytes32 hex or a short ASCII label.
 */
export function parseAffiliateBootstrap() {
  const raw = process.env.AFFILIATE_BOOTSTRAP_JSON;
  if (!raw || raw.trim() === "") {
    return { owners: [], codes: [], kickbacks: [] };
  }

  let entries;
  try {
    entries = JSON.parse(raw);
  } catch {
    throw new Error("AFFILIATE_BOOTSTRAP_JSON must be valid JSON");
  }
  if (!Array.isArray(entries)) {
    throw new Error("AFFILIATE_BOOTSTRAP_JSON must be a JSON array");
  }

  const owners = [];
  const codes = [];
  const kickbacks = [];

  for (let i = 0; i < entries.length; i++) {
    const entry = entries[i];
    if (!entry || typeof entry !== "object") {
      throw new Error(`Affiliate bootstrap entry ${i} must be an object`);
    }

    assertKnownFields(entry, ["owner", "code", "kickbackPct"], `Affiliate bootstrap entry ${i}`);
    const owner = entry.owner;
    if (!hre.ethers.isAddress(owner)) {
      throw new Error(`Affiliate bootstrap entry ${i} has invalid owner`);
    }

    const kickbackRaw = entry.kickbackPct ?? 0;
    if (
      !Number.isInteger(kickbackRaw) ||
      kickbackRaw < 0 ||
      kickbackRaw > 25
    ) {
      throw new Error(
        `Affiliate bootstrap entry ${i} has invalid kickbackPct (0-25)`
      );
    }

    const codeInput = entry.code;
    if (typeof codeInput !== "string" || codeInput.length === 0) {
      throw new Error(`Affiliate bootstrap entry ${i} has invalid code`);
    }

    let code;
    if (/^0x[0-9a-fA-F]{64}$/.test(codeInput)) {
      code = codeInput;
    } else {
      try {
        code = hre.ethers.encodeBytes32String(codeInput);
      } catch {
        throw new Error(
          `Affiliate bootstrap entry ${i} code must fit bytes32 (<=31 chars)`
        );
      }
    }

    owners.push(owner);
    codes.push(code);
    kickbacks.push(kickbackRaw);
  }

  return { owners, codes, kickbacks };
}

/**
 * Parse optional pre-referral config from env:
 * AFFILIATE_PREFERRALS_JSON='[{"player":"0x...","code":"ALICE"}]'
 * `code` may be either a 0x-prefixed bytes32 hex or a short ASCII label.
 */
export function parseAffiliatePreReferrals() {
  const raw = process.env.AFFILIATE_PREFERRALS_JSON;
  if (!raw || raw.trim() === "") {
    return { players: [], codes: [] };
  }

  let entries;
  try {
    entries = JSON.parse(raw);
  } catch {
    throw new Error("AFFILIATE_PREFERRALS_JSON must be valid JSON");
  }
  if (!Array.isArray(entries)) {
    throw new Error("AFFILIATE_PREFERRALS_JSON must be a JSON array");
  }

  const players = [];
  const codes = [];

  for (let i = 0; i < entries.length; i++) {
    const entry = entries[i];
    if (!entry || typeof entry !== "object") {
      throw new Error(`Affiliate pre-referral entry ${i} must be an object`);
    }

    assertKnownFields(entry, ["player", "code"], `Affiliate pre-referral entry ${i}`);
    const player = entry.player;
    if (!hre.ethers.isAddress(player)) {
      throw new Error(`Affiliate pre-referral entry ${i} has invalid player`);
    }

    const codeInput = entry.code;
    if (typeof codeInput !== "string" || codeInput.length === 0) {
      throw new Error(`Affiliate pre-referral entry ${i} has invalid code`);
    }

    let code;
    if (/^0x[0-9a-fA-F]{64}$/.test(codeInput)) {
      code = codeInput;
    } else {
      try {
        code = hre.ethers.encodeBytes32String(codeInput);
      } catch {
        throw new Error(
          `Affiliate pre-referral entry ${i} code must fit bytes32 (<=31 chars)`
        );
      }
    }

    players.push(player);
    codes.push(code);
  }

  return { players, codes };
}

/**
 * Refuse, before any transaction, every bootstrap input the DegenerusAffiliate
 * constructor would revert on (`_createAffiliateCode`, `_bootstrapReferral`).
 */
function checkAffiliateBootstrap(bootstrap, preReferrals, predicted) {
  const lower = (a) => hre.ethers.getAddress(a).toLowerCase();
  const zero = hre.ethers.ZeroAddress.toLowerCase();
  // Constructor-created codes and their owners.
  const owners = new Map([
    [hre.ethers.encodeBytes32String("VAULT"), lower(predicted.get("VAULT"))],
    [hre.ethers.encodeBytes32String("DGNRS"), lower(predicted.get("SDGNRS"))],
    [hre.ethers.encodeBytes32String("GNRUS"), lower(predicted.get("GNRUS"))],
  ]);

  for (let i = 0; i < bootstrap.codes.length; i++) {
    const owner = lower(bootstrap.owners[i]);
    if (owner === zero) {
      throw new Error(`Affiliate bootstrap entry ${i} has a zero owner`);
    }
    // 1-32 bytes of A-Z / 0-9, at least one letter, left-aligned, zero-padded.
    const code = bootstrap.codes[i].toLowerCase();
    const text = Buffer.from(code.slice(2), "hex").toString("latin1").replace(/\0+$/, "");
    if (!/^[A-Z0-9]*[A-Z][A-Z0-9]*$/.test(text)) {
      throw new Error(
        `Affiliate bootstrap entry ${i} code must be A-Z / 0-9 with at least one letter`
      );
    }
    if (owners.has(code)) {
      throw new Error(`Affiliate bootstrap entry ${i} code is already taken`);
    }
    owners.set(code, owner);
  }

  const referred = new Set([
    lower(predicted.get("VAULT")),
    lower(predicted.get("SDGNRS")),
  ]);
  const gnrus = lower(predicted.get("GNRUS"));
  for (let i = 0; i < preReferrals.players.length; i++) {
    const player = lower(preReferrals.players[i]);
    const code = preReferrals.codes[i].toLowerCase();
    if (player === zero || player === gnrus) {
      throw new Error(`Affiliate pre-referral entry ${i} has a zero or GNRUS player`);
    }
    if (!owners.has(code)) {
      throw new Error(`Affiliate pre-referral entry ${i} names an unknown code`);
    }
    if (owners.get(code) === player) {
      throw new Error(`Affiliate pre-referral entry ${i} refers a player to its own code`);
    }
    if (referred.has(player)) {
      throw new Error(`Affiliate pre-referral entry ${i} player is already referred`);
    }
    referred.add(player);
  }
}

// Run only when executed as the script (`hardhat run` forks node on this file); an import runs nothing.
const invokedAsScript =
  process.argv[1] !== undefined &&
  realpathSync(resolve(process.argv[1])) === realpathSync(fileURLToPath(import.meta.url));
if (invokedAsScript) {
  main().catch((err) => {
    console.error(err);
    try {
      cleanupBackup();
    } catch {}
    process.exit(1);
  });
}
