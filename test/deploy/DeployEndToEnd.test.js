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

const ENV_KEYS = [
  "VRF_KEY_HASH", "STETH_TOKEN", "VRF_COORDINATOR", "ENS_REVERSE_REGISTRAR", "ICONS32_FINALIZE",
  "VRF_NATIVE_SEED", "AFFILIATE_BOOTSTRAP_JSON", "AFFILIATE_PREFERRALS_JSON", "ALLOW_DIRTY_DEPLOY",
  "DEPLOY_DAY_MARGIN_SECONDS",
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

    const lane = new Interface(["function s_provingKeys(bytes32) view returns (bool, uint64)"]);
    const genesis = new Interface(["function initProtocolDeity()"]);
    const laneSelector = lane.getFunction("s_provingKeys").selector;
    const genesisSelector = genesis.getFunction("initProtocolDeity").selector;
    const seen = { lane: 0, estimate: null };
    const provider = hre.network.provider;
    const send = provider.send;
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
      result = await deploy({ deploymentsDir: scratch });
      patched = readFileSync(addressesFile, "utf8");
    } finally {
      console.log = log;
      process.stdout.write = write;
      provider.send = send;
      restoreAddressesFile();
      if (process.env.DEPLOY_E2E_VERBOSE) console.log(lines.join("\n"));
    }
    const deploySeconds = Math.round((Date.now() - started) / 1000);
    const text = lines.join("\n");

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
});
