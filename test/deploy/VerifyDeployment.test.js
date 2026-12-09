import { expect } from "chai";
import hre from "hardhat";
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Interface } from "ethers";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import { deployFullProtocol, restoreAddresses } from "../helpers/deployFixture.js";
import { wireIcons32 } from "../../scripts/lib/deployHelpers.js";
import { PROFILE } from "../../scripts/lib/deploymentProfiles.js";
import { DEPLOY_ORDER } from "../../scripts/lib/predictAddresses.js";
import { patchContractAddresses } from "../../scripts/lib/patchContractAddresses.js";
import { TEST_VRF_KEY } from "../../scripts/lib/vrfNativeConfig.js";
import { verifyDeployment } from "../../scripts/lib/verifyDeployment.js";

const root = new URL("../..", import.meta.url).pathname;
const { getCreateAddress } = hre.ethers;

// The fixture patches contracts/ContractAddresses.sol. Mocha loads every test file before running
// any, so this is the copy the run started with; it serves as the checked-in copy and is put back
// when the file's tests end, pass or fail, and when the process exits.
const addressesFile = join(root, "contracts/ContractAddresses.sol");
const checkedInSource = readFileSync(addressesFile, "utf8");
function restoreAddressesFile() {
  if (readFileSync(addressesFile, "utf8") !== checkedInSource) writeFileSync(addressesFile, checkedInSource);
}
process.once("exit", restoreAddressesFile);

// A fresh deployment as scripts/deploy.js leaves it: Degenesis timing (the Game is deployed on the
// day DEPLOY_DAY_BOUNDARY names), Icons32Data wired and its bootstrap closed.
async function deployWired() {
  const f = await deployFullProtocol({ degenesis: true });
  const icons = JSON.parse(readFileSync(join(root, "scripts/data/icons32Data.symbolOrder.json"), "utf8"));
  await wireIcons32(f.icons32, icons, { finalize: false });
  return f;
}

describe("Deployment verifier", function () {
  this.timeout(0);
  let scratch;
  let archivedSource;

  before(function () {
    scratch = mkdtempSync(join(tmpdir(), "degenerus-verify-"));
  });
  after(function () {
    rmSync(scratch, { recursive: true, force: true });
    restoreAddresses();
    restoreAddressesFile();
  });

  function makeRecord(f) {
    const contracts = Object.fromEntries(f.deployedAddrs);
    contracts.VAULT_FLIP_SHARE = getCreateAddress({ from: contracts.VAULT, nonce: 1 });
    contracts.VAULT_ETH_SHARE = getCreateAddress({ from: contracts.VAULT, nonce: 2 });
    return {
      network: "hardhat",
      chainId: "31337",
      profile: PROFILE,
      deployer: f.deployer.address,
      startingNonce: f.startingNonce,
      nativeVrfSeed: "0",
      deployDayBoundary: f.deployDayBoundary,
      icons32Finalize: false,
      deploymentBlocks: structuredClone(f.deploymentBlocks),
      contracts,
    };
  }

  // The archive deploy.js writes: manifest.json and the patched ContractAddresses.sol.
  let counter = 0;
  function writeArchive(record, source = archivedSource) {
    const dir = join(scratch, `record-${counter++}`);
    mkdirSync(dir);
    writeFileSync(join(dir, "manifest.json"), JSON.stringify(record, null, 2));
    writeFileSync(join(dir, "ContractAddresses.sol"), source);
    return dir;
  }

  // The transaction and block of each deployment, as deploy.js records them. The fixture's
  // deployments are its most recent blocks, so the search walks back from the latest block.
  const blocksByGame = new Map();
  async function deploymentBlocks(contracts) {
    const wanted = new Map(DEPLOY_ORDER.map((key) => [contracts[key].toLowerCase(), key]));
    const found = {};
    for (let n = await hre.ethers.provider.getBlockNumber(); n >= 0 && Object.keys(found).length < wanted.size; n--) {
      const block = await hre.ethers.provider.getBlock(n);
      for (const hash of block.transactions) {
        const receipt = await hre.ethers.provider.getTransactionReceipt(hash);
        const key = receipt.contractAddress && wanted.get(receipt.contractAddress.toLowerCase());
        if (key) found[key] = { txHash: hash, blockNumber: n, blockTimestamp: block.timestamp };
      }
    }
    expect(Object.keys(found).sort()).to.deep.equal([...DEPLOY_ORDER].sort());
    return found;
  }

  async function verify(f, overrides = {}, { record = makeRecord(f), source } = {}) {
    const lines = [];
    const result = await verifyDeployment({
      provider: hre.ethers.provider,
      artifacts: hre.artifacts,
      config: hre.config,
      root,
      recordPath: writeArchive(record, source),
      expectedChainId: 31337,
      allowDirty: true,
      allowMocks: true,
      checkedInSource,
      log: (line) => lines.push(line),
      ...overrides,
    });
    return { ...result, lines, failed: result.results.filter((r) => r.status === "FAIL").map((r) => r.id) };
  }

  async function fresh() {
    const f = await loadFixture(deployWired);
    archivedSource = readFileSync(addressesFile, "utf8");
    const game = f.deployedAddrs.get("GAME");
    if (!blocksByGame.has(game)) blocksByGame.set(game, await deploymentBlocks(Object.fromEntries(f.deployedAddrs)));
    f.deploymentBlocks = blocksByGame.get(game);
    return f;
  }

  it("passes every check on a fresh deployment", async function () {
    const f = await fresh();
    const { ok, results, lines, failed } = await verify(f, { all: true });
    expect(failed, lines.filter((l) => l.startsWith("FAIL")).join("\n")).to.deep.equal([]);
    expect(ok).to.equal(true);
    const passed = new Set(results.filter((r) => r.status === "PASS").map((r) => r.id));
    for (const id of ["1", "2.GAME", "2.JACKPOT_BATTLE", "2.VAULT_ETH_SHARE", "3.diff", "3.GAME", "4.count", "4.GAME", "4.COIN",
      "4.VAULT_FLIP_SHARE", "4.build", ...DEPLOY_ORDER.map((key) => `4c.${key}`),
      "5.admin", "5.game", "5.owner", "5.consumers", "6.STETH_TOKEN", "7.level", "7.icons-data", "7.deity-0", "7.boundary-GAME", "8.isVaultOwner", "8.DGVE", "8.DGVF", "8.subscription"]) {
      expect(passed, id).to.include(id);
    }
    // the mock coordinator has no lane table or config; the real-coordinator checks are skipped explicitly
    expect(results.filter((r) => r.status === "SKIP").map((r) => r.id)).to.deep.equal(["0", "5.real"]);
    if (process.env.VERIFY_TEST_VERBOSE) console.log(lines.join("\n"));
    // every distinct deployed address is compared, and the immutable values are printed
    expect(lines.some((l) => /immutables [1-9]\d* \d+\+\d+=0x/.test(l))).to.equal(true);
    expect(lines.filter((l) => l.startsWith("INFO") && l.includes(" | 0x")).length).to.be.greaterThan(30);
    expect(lines.join("\n")).to.not.match(/https?:\/\//);
  });

  it("accepts an archived file that differs from the checked-in copy in patched values only", async function () {
    const f = await fresh();
    // A checked-in copy as it sits in the repository: the same layout with other patched values.
    const target = join(scratch, "checked-in.sol");
    writeFileSync(target, archivedSource);
    const other = Object.fromEntries(["STETH_TOKEN", "VRF_COORDINATOR", "CREATOR"].map((k, i) => [k, `0x${(i + 1).toString(16).padStart(40, "0")}`]));
    patchContractAddresses(new Map([...f.predicted].map(([k]) => [k, f.alice.address])), other, 7, TEST_VRF_KEY, target);
    const checkedInSource = readFileSync(target, "utf8");
    expect(checkedInSource).to.not.equal(archivedSource);
    const run = await verify(f, { all: true, checkedInSource });
    expect(run.failed).to.deep.equal([]);
    expect(run.results.find((r) => r.id === "3.diff").detail).to.match(/^[1-9]\d* constants carry deployment values/);
  });

  it("passes in fail-closed mode using the recorded deployment transactions", async function () {
    const f = await fresh();
    const record = makeRecord(f);
    const { ok, results, lines } = await verify(f, {}, { record });
    expect(ok, lines.filter((l) => l.startsWith("FAIL")).join("\n")).to.equal(true);
    expect(results.filter((r) => r.id.startsWith("7.tx-") && r.status === "PASS")).to.have.length(3);
    expect(results.filter((r) => r.id.startsWith("4c.") && r.status === "PASS")).to.have.length(DEPLOY_ORDER.length);
  });

  it("fails when a recorded deployment transaction did not create the contract with its creation code", async function () {
    const f = await fresh();
    // the Game's entry names the transaction that created the Coin
    let record = makeRecord(f);
    record.deploymentBlocks.GAME = { ...record.deploymentBlocks.COIN };
    let run = await verify(f, { all: true }, { record });
    expect(run.failed).to.include.members(["4c.GAME", "7.tx-GAME"]);
    const detail = run.results.find((r) => r.id === "4c.GAME").detail;
    expect(detail).to.contain("created");
    expect(detail).to.match(/creation code differs|shorter than the creation code/);
    // a record without the transactions cannot pass: the creation code is unchecked otherwise
    record = makeRecord(f);
    delete record.deploymentBlocks;
    run = await verify(f, { all: true }, { record });
    expect(run.failed).to.deep.equal(["4c"]);
    expect(run.results.find((r) => r.id === "7.boundary-GAME").status).to.equal("PASS"); // found by bisection
    record = makeRecord(f);
    delete record.deploymentBlocks.WWXRP;
    run = await verify(f, {}, { record });
    expect(run.ok).to.equal(false);
    expect(run.results.at(-1)).to.include({ status: "FAIL", id: "4c" });
  });

  it("fails a creation transaction from another sender or with extra constructor bytes", async function () {
    const f = await fresh();
    // An Icons32Data created by another account from the reference creation code with one byte
    // appended after its argument (the constructor accepts it): only the record says it is ours.
    const { bytecode } = await hre.artifacts.readArtifact("Icons32Data");
    const sent = await f.alice.sendTransaction({ data: `${bytecode}${"0".repeat(64)}00` });
    const receipt = await sent.wait();
    expect(receipt.status).to.equal(1);
    const record = makeRecord(f);
    record.deploymentBlocks.ICONS_32 = { txHash: sent.hash };
    const run = await verify(f, { all: true }, { record });
    expect(run.failed).to.include("4c.ICONS_32");
    const detail = run.results.find((r) => r.id === "4c.ICONS_32").detail;
    for (const part of ["sent from", "nonce", "created", "not canonically encoded"]) expect(detail).to.contain(part);
    expect(detail).to.not.contain("creation code differs");
  });

  it("fails an alias that the record maps away from its deployment", async function () {
    const f = await fresh();
    const record = makeRecord(f);
    record.contracts.JACKPOT_BATTLE = record.contracts.GAME;
    const { ok, results } = await verify(f, {}, { record });
    expect(ok).to.equal(false);
    expect(results.at(-1)).to.include({ status: "FAIL", id: "2.JACKPOT_BATTLE" });
  });

  it("skips, and never passes, the archived-file comparison without a checked-in copy", async function () {
    const f = await fresh();
    // VERIFY_ALLOW_DIRTY outside a git repository: the working-tree copy is the archived file
    // itself after the reference build, so it is not compared with
    const run = await verify(f, { all: true, root: scratch, checkedInSource: undefined });
    expect(run.results.find((r) => r.id === "3.diff").status).to.equal("SKIP");
    expect(run.results.find((r) => r.id === "3.GAME").status).to.equal("PASS");
  });

  it("stops at the first failure and fails when an address in the record is changed", async function () {
    const f = await fresh();
    const record = makeRecord(f);
    record.contracts.GAME_MINT_MODULE = f.alice.address;
    const { ok, results } = await verify(f, {}, { record });
    expect(ok).to.equal(false);
    expect(results.at(-1)).to.include({ status: "FAIL", id: "2.GAME_MINT_MODULE" });
    expect(results.some((r) => r.id.startsWith("3") || r.id.startsWith("4"))).to.equal(false);
    const all = await verify(f, { all: true }, { record });
    expect(all.failed).to.include("2.GAME_MINT_MODULE");
    expect(all.failed).to.include("4.GAME_MINT_MODULE");
  });

  it("fails when one byte of a contract's runtime code is changed", async function () {
    const f = await fresh();
    const address = f.deployedAddrs.get("GAME_BOON_MODULE");
    const code = await hre.ethers.provider.getCode(address);
    const flipped = (offset) => `0x${code.slice(2, 2 + 2 * offset)}${(parseInt(code.slice(2 + 2 * offset, 4 + 2 * offset), 16) ^ 1).toString(16).padStart(2, "0")}${code.slice(4 + 2 * offset)}`;

    await hre.network.provider.send("hardhat_setCode", [address, flipped(0)]);
    let run = await verify(f, { all: true });
    expect(run.failed).to.deep.equal(["4.GAME_BOON_MODULE"]);
    expect(run.results.find((r) => r.status === "FAIL").detail).to.contain("first difference at offset 0");

    // a byte of the middle of the code, and an extra byte at the end
    await hre.network.provider.send("hardhat_setCode", [address, flipped(code.length / 2 - 60)]);
    run = await verify(f, { all: true });
    expect(run.failed).to.deep.equal(["4.GAME_BOON_MODULE"]);
    await hre.network.provider.send("hardhat_setCode", [address, `${code}00`]);
    run = await verify(f, { all: true });
    expect(run.failed).to.deep.equal(["4.GAME_BOON_MODULE"]);

    // no code at all
    await hre.network.provider.send("hardhat_setCode", [address, "0x"]);
    run = await verify(f, { all: true });
    expect(run.failed).to.deep.equal(["4.GAME_BOON_MODULE"]);
    expect(run.results.find((r) => r.status === "FAIL").detail).to.contain("no code");

    // a different metadata hash alone is not a difference in code
    await hre.network.provider.send("hardhat_setCode", [address, flipped(code.length / 2 - 8)]);
    run = await verify(f, { all: true });
    expect(run.failed).to.deep.equal([]);
    expect(run.results.find((r) => r.id === "4.GAME_BOON_MODULE").detail).to.contain("differs (stripped)");

    // bytes hidden inside a longer trailer that still parses: the code part is unchanged
    const length = parseInt(code.slice(-4), 16);
    const longer = `${code.slice(0, -4)}deadbeef${(length + 4).toString(16).padStart(4, "0")}`;
    await hre.network.provider.send("hardhat_setCode", [address, longer]);
    run = await verify(f, { all: true });
    expect(run.failed).to.deep.equal(["4.GAME_BOON_MODULE"]);
    expect(run.results.find((r) => r.status === "FAIL").detail).to.contain("metadata trailer length");
  });

  it("fails when the archived ContractAddresses.sol differs in a constant that is not patched", async function () {
    const f = await fresh();
    const tampered = archivedSource.replace("library ContractAddresses {\n",
      "library ContractAddresses {\n    address internal constant EXTRA = address(0x1234);\n");
    expect(tampered).to.not.equal(archivedSource);
    const { ok, results } = await verify(f, {}, { source: tampered });
    expect(ok).to.equal(false);
    expect(results.at(-1)).to.include({ status: "FAIL", id: "3.diff" });
    expect(results.at(-1).detail).to.contain("EXTRA");
    const all = await verify(f, { all: true }, { source: tampered });
    expect(all.failed).to.include("3.diff");
    expect(all.failed).to.include("4.GAME"); // the reference build was not made from this file
  });

  it("ties DEPLOY_DAY_BOUNDARY, the archived file and the reference build together", async function () {
    const f = await fresh();
    const boundary = async (shift) => {
      const record = makeRecord(f);
      record.deployDayBoundary += shift;
      const source = archivedSource.replace(/(DEPLOY_DAY_BOUNDARY =\s*)\d+;/, `$1${record.deployDayBoundary};`);
      const run = await verify(f, { all: true }, { record, source });
      expect(run.failed, `shift ${shift}`).to.include("4.GAME"); // the reference build holds another value
      expect(run.failed, `shift ${shift}`).to.not.include.members(["3.diff", "3.DEPLOY_DAY_BOUNDARY"]);
      return run.results.filter((r) => r.id.startsWith("7.boundary-"));
    };
    // a boundary after the deployment day fails
    expect((await boundary(1)).map((r) => r.status)).to.deep.equal(["FAIL", "FAIL", "FAIL"]);
    // one boundary crossed during the deployment is accepted and named
    const crossed = await boundary(-1);
    expect(crossed.map((r) => r.status)).to.deep.equal(["PASS", "PASS", "PASS"]);
    expect(crossed[0].detail).to.contain("one 22:57 UTC boundary later");
    // two are not
    expect((await boundary(-2)).map((r) => r.status)).to.deep.equal(["FAIL", "FAIL", "FAIL"]);
  });

  it("fails when the archived VRF coordinator is not the one the contracts hold", async function () {
    const f = await fresh();
    const source = archivedSource.replace(/(address internal constant VRF_COORDINATOR =\s*)address\(0x[0-9a-fA-F]+\);/,
      `$1address(${f.alice.address});`);
    const run = await verify(f, { all: true }, { source });
    expect(run.failed).to.include.members(["5.admin", "5.game", "4.GAME"]);
  });

  // A provider that answers the real coordinator's configuration getters, which the mock lacks, and
  // forwards everything else to the Hardhat network.
  function withRealCoordinator(f, overrides = {}) {
    const abi = new Interface([
      "function s_config() view returns (uint16, uint32, bool, uint32, uint32, uint32, uint32, uint8, uint8)",
      "function s_provingKeys(bytes32) view returns (bool, uint64)",
      "function pendingRequestExists(uint256) view returns (bool)",
      "function MAX_NUM_WORDS() view returns (uint32)",
      "function MAX_REQUEST_CONFIRMATIONS() view returns (uint16)",
    ]);
    const values = {
      s_config: [3, 2_500_000, false, 0, 0, 0, 0, 24, 0],
      s_provingKeys: [true, 200_000_000_000n],
      pendingRequestExists: [false],
      MAX_NUM_WORDS: [500],
      MAX_REQUEST_CONFIRMATIONS: [200],
      ...overrides,
    };
    const coordinator = f.mockVRF.target.toLowerCase();
    return new hre.ethers.BrowserProvider({
      request: async ({ method, params }) => {
        if (method === "eth_call" && params[0].to?.toLowerCase() === coordinator) {
          const data = params[0].data ?? params[0].input;
          for (const [name, value] of Object.entries(values)) {
            if (data.startsWith(abi.getFunction(name).selector)) return abi.encodeFunctionResult(name, value);
          }
        }
        return hre.network.provider.send(method, params ?? []);
      },
    });
  }

  it("checks the real coordinator's lane and configuration when it answers", async function () {
    const f = await fresh();
    let run = await verify(f, { all: true, provider: withRealCoordinator(f) });
    expect(run.failed).to.deep.equal([]);
    for (const id of ["5.pending", "5.lane", "5.confirmations", "5.max-confirmations", "5.max-gas", "5.words", "5.premium"]) {
      expect(run.results.find((r) => r.id === id)?.status, id).to.equal("PASS");
    }
    expect(run.results.some((r) => r.id === "5.real")).to.equal(false);
    run = await verify(f, { all: true, provider: withRealCoordinator(f, { s_provingKeys: [true, 500_000_000_000n], pendingRequestExists: [true],
      s_config: [5, 100_000, false, 0, 0, 0, 0, 25, 0], MAX_REQUEST_CONFIRMATIONS: [5] }) });
    expect(run.failed).to.deep.equal(["5.pending", "5.lane", "5.confirmations", "5.max-confirmations", "5.max-gas", "5.premium"]);
    // without --allow-mocks a coordinator that lacks s_config() is a failure, not a skip
    run = await verify(f, { all: true, allowMocks: false, allowUnpinned: true });
    expect(run.failed).to.include("5");
  });

  it("fails when the expected chain id is wrong", async function () {
    const f = await fresh();
    const { ok, results } = await verify(f, { expectedChainId: 1, allowMocks: false });
    expect(ok).to.equal(false);
    expect(results.at(-1)).to.include({ status: "FAIL", id: "1" });
    const all = await verify(f, { expectedChainId: 1, allowMocks: false, all: true });
    expect(all.failed).to.include.members(["1", "1.record", "6.pinned"]); // mock addresses are not mainnet's
    // mocks are a local-chain allowance only
    await verify(f, { expectedChainId: 1 }).then(
      () => expect.fail("mocks must be refused off the local chain"),
      (error) => expect(error.message).to.contain("only for chain id 31337")
    );
    await verify(f, { expectedChainId: "" }).then(
      () => expect.fail("an expected chain id is required"),
      (error) => expect(error.message).to.contain("expected chain id")
    );
  });

  it("requires explicit permission for mocks and unpinned externals", async function () {
    const f = await fresh();
    let run = await verify(f, { all: true, allowMocks: false });
    expect(run.failed).to.include.members(["3.lane", "6.pinned"]);
    run = await verify(f, { all: true, allowMocks: false, allowUnpinned: true });
    expect(run.failed).to.not.include("6.pinned");
    expect(run.failed).to.include("3.lane"); // the test key hash is not a production lane
  });

  it("fails when the holder of a Vault owner token differs from the expectation", async function () {
    const f = await fresh();
    const dgve = await hre.ethers.getContractAt("DegenerusVaultShare", await f.vault.dgve(), f.deployer);
    await dgve.transfer(f.alice.address, 1n);
    let run = await verify(f, { all: true });
    expect(run.failed).to.deep.equal(["8.DGVE"]);
    // expecting a different holder fails both tokens
    run = await verify(f, { all: true, vaultOwner: f.bob.address });
    expect(run.failed).to.deep.equal(["8.DGVF", "8.DGVE"]);
    run = await verify(f, { vaultOwner: f.bob.address });
    expect(run.ok).to.equal(false);
    expect(run.results.at(-1).id).to.equal("8.DGVF");
  });

  it("fails when the expected deployer differs", async function () {
    const f = await fresh();
    const { ok, results } = await verify(f, { expectedDeployer: f.alice.address });
    expect(ok).to.equal(false);
    expect(results.at(-1)).to.include({ status: "FAIL", id: "2.deployer" });
  });

  it("refuses a tree that is not a clean commit before touching the chain", async function () {
    const f = await fresh();
    const repo = mkdtempSync(join(tmpdir(), "degenerus-dirty-"));
    try {
      const env = { ...process.env, GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@t", GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@t" };
      const git = (...args) => execFileSync("git", args, { cwd: repo, env, stdio: "pipe" });
      git("init", "-q");
      writeFileSync(join(repo, "a.sol"), "a\n");
      git("add", "-A");
      git("commit", "-q", "-m", "init");
      writeFileSync(join(repo, "a.sol"), "b\n");
      const provider = { send: () => { throw new Error("the chain must not be queried"); } };
      const { ok, results } = await verify(f, { allowDirty: false, root: repo, provider });
      expect(ok).to.equal(false);
      expect(results.map((r) => `${r.status} ${r.id}`)).to.deep.equal(["PASS 0.git", "FAIL 0.clean"]);
      // not a repository at all
      const bare = await verify(f, { allowDirty: false, root: scratch, provider });
      expect(bare.results.map((r) => `${r.status} ${r.id}`)).to.deep.equal(["FAIL 0.git"]);
    } finally {
      rmSync(repo, { recursive: true, force: true });
    }
  });

  it("checks the working tree against the audit hash manifest", async function () {
    const f = await fresh();
    const repo = mkdtempSync(join(tmpdir(), "degenerus-manifest-"));
    try {
      const env = { ...process.env, GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@t", GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@t" };
      const git = (...args) => execFileSync("git", args, { cwd: repo, env, stdio: "pipe" });
      mkdirSync(join(repo, "contracts"));
      mkdirSync(join(repo, "docs/audit"), { recursive: true });
      writeFileSync(join(repo, "contracts/A.sol"), "a\n");
      copyFileSync(join(root, "contracts/ContractAddresses.sol"), join(repo, "contracts/ContractAddresses.sol"));
      const sha = (path) => execFileSync("sha256sum", [path], { cwd: repo }).toString().split(" ")[0];
      writeFileSync(join(repo, "docs/audit/source-sha256.txt"),
        `${sha("contracts/A.sol")}  contracts/A.sol\n${sha("contracts/ContractAddresses.sol")}  contracts/ContractAddresses.sol\n`);
      git("init", "-q");
      git("add", "-A");
      git("commit", "-q", "-m", "init");
      const record = makeRecord(f);
      record.build = { gitCommit: git("rev-parse", "HEAD").toString().trim(), gitDirty: false };
      // Strict mode runs on after a clean tree; the sources of this stand-in repository then fail
      // check 4, which is not what is asserted here.
      const status = async (extra, id) => (await verify(f, { allowDirty: false, root: repo, ...extra }, { record })).results.find((r) => r.id === id)?.status;
      const clean = await verify(f, { allowDirty: false, root: repo, expectedRef: "HEAD" }, { record });
      for (const id of ["0.git", "0.clean", "0.ref", "0.record-commit", "0.record-clean", "0.manifest"]) {
        expect(clean.results.find((r) => r.id === id)?.status, id).to.equal("PASS");
      }
      // the patched ContractAddresses.sol may be modified; any other modified file fails
      writeFileSync(join(repo, "contracts/ContractAddresses.sol"), "patched\n");
      expect(await status({}, "0.clean")).to.equal("PASS");
      expect(await status({}, "0.manifest")).to.equal("PASS");
      writeFileSync(join(repo, "contracts/A.sol"), "changed\n");
      expect(await status({}, "0.clean")).to.equal("FAIL");
      git("commit", "-qam", "change");
      record.build.gitCommit = git("rev-parse", "HEAD").toString().trim();
      expect(await status({}, "0.clean")).to.equal("PASS");
      expect(await status({}, "0.manifest")).to.equal("FAIL"); // committed, but not what the manifest names
      // a record from another commit, and a ref that is not HEAD
      record.build.gitCommit = "0".repeat(40);
      expect(await status({}, "0.record-commit")).to.equal("FAIL");
      record.build.gitCommit = git("rev-parse", "HEAD").toString().trim();
      expect(await status({ expectedRef: "HEAD~1" }, "0.ref")).to.equal("FAIL");
    } finally {
      rmSync(repo, { recursive: true, force: true });
    }
  });
});
