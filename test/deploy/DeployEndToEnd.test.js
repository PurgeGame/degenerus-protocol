import { expect } from "chai";
import hre from "hardhat";
import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { AbiCoder, Interface } from "ethers";
import { restoreAddresses } from "../helpers/deployFixture.js";
import { DEPLOY_ORDER, JACKPOT_RESET_TIME, computeDeployDayBoundary } from "../../scripts/lib/predictAddresses.js";
import { ETHEREUM_VRF_KEY } from "../../scripts/lib/vrfNativeConfig.js";
import { TX_GAS_CAP } from "../../scripts/lib/deployGuards.js";
import { progressFile } from "../../scripts/lib/deployProgress.js";
import { verifyDeployment } from "../../scripts/lib/verifyDeployment.js";
import { main as deploy } from "../../scripts/deploy.js";

// scripts/deploy.js end to end on the in-process network (chain 31337), then the verifier on
// exactly the record and archive it wrote. Slow: the script runs a forced full compile.
//
// Stubbed: the coordinator's lane table. MockVRFCoordinator has no s_provingKeys(bytes32), so
// eth_call of that selector to the mock answers (true, 200 gwei), the Ethereum lane. Everything
// else, the subscription, its native funding and the genesis call included, runs on the mock and
// the protocol contracts. The genesis estimate is passed through; when this network answers it,
// the answer is replaced by the per-transaction-cap error this network gives for the call, so the
// fallback of genesisGasLimit runs either way.

const root = new URL("../..", import.meta.url).pathname;
const addressesFile = join(root, "contracts/ContractAddresses.sol");
const startSource = readFileSync(addressesFile, "utf8");
function restoreAddressesFile() {
  if (readFileSync(addressesFile, "utf8") !== startSource) writeFileSync(addressesFile, startSource);
}
process.once("exit", restoreAddressesFile);

/**
 * Run the script with the stubs above. `onSend(forward, n)` handles the run's n-th transaction and
 * may throw instead of, or after, forwarding it; `mayFail` returns the script's error.
 */
async function runScript({ coordinator, seen, deploymentsDir, onSend = (forward) => forward(), mayFail = false }) {
  const lane = new Interface(["function s_provingKeys(bytes32) view returns (bool, uint64)"]);
  const genesis = new Interface(["function initProtocolDeity()"]);
  const laneSelector = lane.getFunction("s_provingKeys").selector;
  const genesisSelector = genesis.getFunction("initProtocolDeity").selector;
  const provider = hre.network.provider;
  const send = provider.send;
  let sent = 0;
  provider.send = async function (method, params) {
    const call = params?.[0];
    const data = call?.data ?? call?.input ?? "";
    if (method === "eth_call" && call?.to?.toLowerCase() === coordinator && data.startsWith(laneSelector)) {
      seen.lane++;
      return AbiCoder.defaultAbiCoder().encode(["bool", "uint64"], [true, 200_000_000_000n]);
    }
    if (method === "eth_estimateGas" && data === genesisSelector) {
      try {
        const estimate = await send.call(this, method, params);
        seen.estimate = `answered ${BigInt(estimate)}`;
      } catch (error) {
        seen.estimate = `threw: ${error.message.split("\n")[0]}`;
        throw error;
      }
      throw new Error("Transaction gas limit is greater than the cap (replaced by the test)");
    }
    if (method === "eth_sendTransaction") return onSend(() => send.call(this, method, params), ++sent);
    return send.call(this, method, params);
  };

  const lines = [];
  const log = console.log;
  const write = process.stdout.write;
  console.log = (...args) => lines.push(args.join(" "));
  process.stdout.write = (chunk, ...rest) => {
    lines.push(String(chunk));
    return typeof rest.at(-1) === "function" ? (rest.at(-1)(), true) : true;
  };
  let result;
  let patched;
  try {
    result = await deploy({ deploymentsDir }).catch((error) => {
      if (!mayFail) throw error;
      return { error };
    });
    patched = readFileSync(addressesFile, "utf8");
  } finally {
    console.log = log;
    process.stdout.write = write;
    provider.send = send;
    restoreAddressesFile();
    if (process.env.DEPLOY_E2E_VERBOSE) console.log(lines.join("\n"));
  }
  return { result, patched, genesisSelector, text: lines.join("\n") };
}

const ENV_KEYS = [
  "VRF_KEY_HASH", "STETH_TOKEN", "VRF_COORDINATOR", "ENS_REVERSE_REGISTRAR", "ICONS32_FINALIZE",
  "VRF_NATIVE_SEED", "AFFILIATE_BOOTSTRAP_JSON", "AFFILIATE_PREFERRALS_JSON", "ALLOW_DIRTY_DEPLOY",
  "DEPLOY_DAY_MARGIN_SECONDS", "RESUME", "CONFIRM_SETTINGS",
];

describe("scripts/deploy.js end to end", function () {
  this.timeout(0);
  let scratch;
  const savedEnv = {};

  before(function () {
    scratch = mkdtempSync(join(tmpdir(), "degenerus-deploy-e2e-"));
    for (const key of ENV_KEYS) savedEnv[key] = process.env[key];
    restoreAddresses(); // the fixture must patch and compile again after this file
  });
  after(function () {
    for (const key of ENV_KEYS) {
      if (savedEnv[key] === undefined) delete process.env[key];
      else process.env[key] = savedEnv[key];
    }
    rmSync(scratch, { recursive: true, force: true });
    restoreAddressesFile();
    restoreAddresses();
  });

  it("deploys, records and archives a deployment the verifier passes", async function () {
    const started = Date.now();
    const signers = await hre.ethers.getSigners();
    const deployer = signers[0];
    const mockOwner = signers[1];
    const mockVRF = await (await hre.ethers.getContractFactory("MockVRFCoordinator", mockOwner)).deploy();
    const mockStETH = await (await hre.ethers.getContractFactory("MockStETH", mockOwner)).deploy();
    await Promise.all([mockVRF.waitForDeployment(), mockStETH.waitForDeployment()]);
    const coordinator = (await mockVRF.getAddress()).toLowerCase();

    // One hour into a fresh day: the deployment cannot cross 22:57 UTC (a crossing is studied in
    // DeployDayCrossing.test.js).
    const latest = await hre.ethers.provider.getBlock("latest");
    const start = (BigInt(computeDeployDayBoundary(latest.timestamp)) + 1n) * 86400n + JACKPOT_RESET_TIME + 3600n;
    await hre.network.provider.send("evm_setNextBlockTimestamp", [Number(start)]);
    await hre.network.provider.send("evm_mine");

    for (const key of ENV_KEYS) delete process.env[key];
    process.env.VRF_KEY_HASH = ETHEREUM_VRF_KEY;
    process.env.STETH_TOKEN = await mockStETH.getAddress();
    process.env.VRF_COORDINATOR = await mockVRF.getAddress();

    const seen = { lane: 0, estimate: null };
    const { result, text, patched, genesisSelector } = await runScript({ coordinator, seen, deploymentsDir: scratch });
    const deploySeconds = Math.round((Date.now() - started) / 1000);

    // pre-flight on the local chain: no margin refusal, unpinned externals with code
    expect(text).to.contain("Network:  hardhat (chain 31337)");
    expect(text).to.not.contain("Day boundary margin");
    expect(text).to.contain("Chain 31337 has no pinned external addresses");
    expect(seen.lane).to.be.greaterThan(0);
    // genesis through the fallback, sent with the cap
    expect(seen.estimate, "the genesis estimate was requested").to.not.equal(null);
    expect(text).to.contain("WARNING: initProtocolDeity gas estimate failed");
    const { manifest, manifestPath, archiveDir } = result;
    const game = manifest.contracts.GAME;
    let genesisTx = null;
    for (let n = await hre.ethers.provider.getBlockNumber(); n >= 0 && genesisTx === null; n--) {
      for (const hash of (await hre.ethers.provider.getBlock(n)).transactions) {
        const tx = await hre.ethers.provider.getTransaction(hash);
        if (tx.to?.toLowerCase() === game.toLowerCase() && tx.data === genesisSelector) genesisTx = tx;
      }
    }
    expect(genesisTx.gasLimit).to.equal(TX_GAS_CAP);
    expect((await hre.ethers.provider.getTransactionReceipt(genesisTx.hash)).status).to.equal(1);
    expect(text).to.contain("Protocol deities initialized together");
    // every CREATE, the share tokens, the Icons32 wiring
    for (const key of DEPLOY_ORDER) expect(text, key).to.contain(`[${key}]`);
    expect(text).to.contain("All addresses match predictions.");
    expect(text).to.contain("[VAULT_ETH_SHARE]  DGVE");
    expect(text).to.contain("Icons32Data wired; bootstrap closed.");
    expect(text).to.not.contain("NOTE:");
    expect(text).to.not.contain("WARN: block of the");

    // the record and the archive
    expect(existsSync(manifestPath)).to.equal(true);
    const archived = readFileSync(join(archiveDir, "ContractAddresses.sol"), "utf8");
    expect(archived).to.equal(patched);
    expect(archived).to.not.equal(startSource);
    expect(manifest.build.contractAddressesSha256).to.equal(createHash("sha256").update(archived).digest("hex"));
    expect(JSON.parse(readFileSync(join(archiveDir, "manifest.json"), "utf8"))).to.deep.equal(JSON.parse(readFileSync(manifestPath, "utf8")));
    expect(readdirSync(archiveDir).filter((f) => f.endsWith(".json") && f !== "manifest.json").length).to.be.greaterThan(0);
    expect(readdirSync(join(archiveDir, "abis")).length).to.be.greaterThan(DEPLOY_ORDER.length / 2);
    expect(Object.keys(manifest.deploymentBlocks).sort()).to.deep.equal([...DEPLOY_ORDER].sort());
    for (const [key, entry] of Object.entries(manifest.deploymentBlocks)) {
      expect(entry.blockNumber, key).to.be.a("number");
      expect(computeDeployDayBoundary(entry.blockTimestamp), key).to.equal(manifest.deployDayBoundary);
    }
    expect(manifest).to.include({ chainId: "31337", deployer: deployer.address, icons32Finalize: false });
    expect(manifest.build.dirtyOverride).to.equal(false);

    // the verifier on what the script wrote
    const verifyLines = [];
    const verified = await verifyDeployment({
      provider: hre.ethers.provider,
      artifacts: hre.artifacts,
      config: hre.config,
      root,
      recordPath: archiveDir,
      expectedChainId: 31337,
      allowDirty: true, // the local deployment's tree state is not what is tested here
      allowMocks: true,
      checkedInSource: startSource,
      all: true,
      log: (line) => verifyLines.push(line),
    });
    const failed = verified.results.filter((r) => r.status === "FAIL");
    expect(failed.map((r) => `${r.id}: ${r.detail}`)).to.deep.equal([]);
    expect(verified.ok).to.equal(true);
    expect(verified.results.filter((r) => r.status === "SKIP").map((r) => r.id)).to.deep.equal(["0", "5.real"]);
    for (const id of ["3.diff", "3.lane", "4.count", "5.native", "6.pinned", "7.icons-option", "7.icons-data", "8.DGVE"]) {
      expect(verified.results.find((r) => r.id === id)?.status, id).to.equal("PASS");
    }
    expect(verified.results.filter((r) => r.id.startsWith("4c.") && r.status === "PASS")).to.have.length(DEPLOY_ORDER.length);
    console.log(`      deploy.js ${deploySeconds}s (forced compile included), verifier ` +
      `${Math.round((Date.now() - started) / 1000) - deploySeconds}s; genesis estimate ${seen.estimate}`);
  });

  it("finishes a launch that stopped four times, at the same addresses", async function () {
    const [deployer, mockOwner, promoter, player] = await hre.ethers.getSigners();
    const mockVRF = await (await hre.ethers.getContractFactory("MockVRFCoordinator", mockOwner)).deploy();
    const mockStETH = await (await hre.ethers.getContractFactory("MockStETH", mockOwner)).deploy();
    await Promise.all([mockVRF.waitForDeployment(), mockStETH.waitForDeployment()]);
    const coordinator = (await mockVRF.getAddress()).toLowerCase();
    const latest = await hre.ethers.provider.getBlock("latest");
    const start = (BigInt(computeDeployDayBoundary(latest.timestamp)) + 1n) * 86400n + JACKPOT_RESET_TIME + 3600n;
    await hre.network.provider.send("evm_setNextBlockTimestamp", [Number(start)]);
    await hre.network.provider.send("evm_mine");
    for (const key of ENV_KEYS) delete process.env[key];
    process.env.VRF_KEY_HASH = ETHEREUM_VRF_KEY;
    process.env.STETH_TOKEN = await mockStETH.getAddress();
    process.env.VRF_COORDINATOR = await mockVRF.getAddress();
    process.env.AFFILIATE_BOOTSTRAP_JSON = JSON.stringify([{ owner: promoter.address, code: "ALICE", kickbackPct: 10 }]);
    process.env.AFFILIATE_PREFERRALS_JSON = JSON.stringify([{ player: player.address, code: "ALICE" }]);

    const deploymentsDir = join(scratch, "resumed");
    const startingNonce = await deployer.getNonce();
    const progressPath = progressFile(deploymentsDir, 31337n, deployer.address);
    const recorded = () => JSON.parse(readFileSync(progressPath, "utf8"));
    const run = (onSend) => runScript({ coordinator, seen: { lane: 0 }, deploymentsDir, onSend, mayFail: true });
    const refuse = (at) => (forward, n) => {
      if (n === at) throw new Error("stopped by the test");
      return forward();
    };

    // the 22nd transaction is refused
    let step = await run(refuse(22));
    expect(step.result.error.message).to.contain("stopped by the test");
    expect(step.text).to.contain("RESUME=1");
    expect(Object.keys(recorded().contracts)).to.deep.equal(DEPLOY_ORDER.slice(0, 21));
    expect(readdirSync(deploymentsDir)).to.have.length(1);

    // neither a plain start nor other settings send anything
    step = await run();
    expect(step.result.error.message).to.contain("unfinished launch");
    process.env.RESUME = "1";
    process.env.ICONS32_FINALIZE = "1";
    step = await run();
    expect(step.result.error.message).to.contain("icons32Finalize: started with false, now true");
    delete process.env.ICONS32_FINALIZE;
    expect(await deployer.getNonce()).to.equal(startingNonce + 21);

    // the fourth transaction, the Vault's creation, is sent but answered with an error
    step = await run(async (forward, n) => {
      const hash = await forward();
      if (n === 4) throw new Error("request timed out");
      return hash;
    });
    expect(step.result.error.message).to.contain("request timed out");
    expect(DEPLOY_ORDER[24]).to.equal("VAULT");
    expect(recorded().contracts.VAULT).to.equal(undefined);
    expect(await deployer.getNonce()).to.equal(startingNonce + 25);

    // with the Game and the Vault but no sDGNRS on chain, a passed boundary ends the launch
    const provider = hre.network.provider;
    const snapshot = await provider.send("evm_snapshot");
    await provider.send("evm_increaseTime", [86400]);
    await provider.send("evm_mine");
    step = await run();
    expect(step.result.error.message).to.contain("The 22:57 UTC boundary passed between the Game and sDGNRS");
    await provider.send("evm_revert", [snapshot]);
    expect(await deployer.getNonce()).to.equal(startingNonce + 25);

    // 12 creations and the funding land, the genesis call is refused
    step = await run(refuse(14));
    expect(step.text).to.contain("25 of 37 contracts are on chain");
    expect(recorded().contracts.VAULT.txHash).to.match(/^0x[0-9a-f]{64}$/);
    expect(recorded().steps.funding).to.match(/^0x[0-9a-f]{64}$/);
    expect(recorded().steps.genesis).to.equal(undefined);

    // the genesis call and one icon upload land
    step = await run(refuse(3));
    expect(recorded().steps.genesis).to.match(/^0x[0-9a-f]{64}$/);
    expect(recorded().steps.icons).to.equal(undefined);

    step = await run();
    expect(step.result.error).to.equal(undefined);
    expect(step.text).to.contain("Protocol deities are initialized.");
    const { manifest, archiveDir } = step.result;
    expect(manifest.startingNonce).to.equal(startingNonce);
    expect(Object.keys(manifest.deploymentBlocks)).to.deep.equal(DEPLOY_ORDER);
    // 37 creations, one funding, one genesis call, 7 icon uploads: nothing was sent twice
    expect(await deployer.getNonce()).to.equal(startingNonce + 46);
    const affiliate = await hre.ethers.getContractAt("DegenerusAffiliate", manifest.contracts.AFFILIATE);
    expect(await affiliate.getReferrer(player.address)).to.equal(promoter.address);

    const verified = await verifyDeployment({
      provider: hre.ethers.provider, artifacts: hre.artifacts, config: hre.config, root, recordPath: archiveDir,
      expectedChainId: 31337, allowDirty: true, allowMocks: true, checkedInSource: startSource, all: true, log: () => {},
    });
    expect(verified.results.filter((r) => r.status === "FAIL").map((r) => `${r.id}: ${r.detail}`)).to.deep.equal([]);

    step = await run();
    expect(step.result.error.message).to.contain("has finished a launch");
    expect(await deployer.getNonce()).to.equal(startingNonce + 46);
  });
});
