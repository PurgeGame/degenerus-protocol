import { expect } from "chai";
import hre from "hardhat";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PROFILE, PROFILES } from "../../scripts/lib/deploymentProfiles.js";
import { predictAddresses, computeDeployDayBoundary, JACKPOT_RESET_TIME } from "../../scripts/lib/predictAddresses.js";
import { patchContractAddresses } from "../../scripts/lib/patchContractAddresses.js";
import { ETHEREUM_VRF_KEY } from "../../scripts/lib/vrfNativeConfig.js";
import { diffContractAddresses, patchableConstants } from "../../scripts/lib/contractAddressesDiff.js";
import { KNOWN_EXTERNALS, comparePinnedExternals } from "../../scripts/lib/knownExternals.js";
import { dirtyEntries, gitState, parsePorcelain, PATCHED_FILE } from "../../scripts/lib/buildProvenance.js";
import {
  assertBoundaryMargin,
  assertDeployTree,
  assertExternals,
  boundaryMarginSeconds,
  deployDayOffset,
  genesisGasLimit,
  secondsToNextBoundary,
  TX_GAS_CAP,
} from "../../scripts/lib/deployGuards.js";
import { parseHashManifest, verdict } from "../../scripts/lib/verifyDeployment.js";

const rows = PROFILES[PROFILE];
const repoSource = readFileSync(new URL("../../contracts/ContractAddresses.sol", import.meta.url), "utf8");
const addr = (n) => `0x${n.toString(16).padStart(40, "0")}`;

describe("Deployment guards and verifier helpers", function () {
  let scratch;
  beforeEach(function () {
    scratch = mkdtempSync(join(tmpdir(), "degenerus-guards-"));
  });
  afterEach(function () {
    rmSync(scratch, { recursive: true, force: true });
  });

  describe("ContractAddresses.sol comparison", function () {
    function patched() {
      const target = join(scratch, "ContractAddresses.sol");
      writeFileSync(target, repoSource);
      patchContractAddresses(
        predictAddresses(addr(0xabc), 5),
        { STETH_TOKEN: addr(0x111), VRF_COORDINATOR: addr(0x222), CREATOR: addr(0xabc), ENS_REVERSE_REGISTRAR: addr(0x333) },
        20123,
        ETHEREUM_VRF_KEY,
        target
      );
      return readFileSync(target, "utf8");
    }

    it("accepts exactly what the patcher changes", function () {
      const diff = diffContractAddresses(patched(), repoSource, rows);
      expect(diff.problems).to.deep.equal([]);
      expect(diff.ok).to.equal(true);
      for (const name of ["GAME", "VAULT", "STETH_TOKEN", "VRF_COORDINATOR", "CREATOR", "DEPLOY_DAY_BOUNDARY", "ENS_REVERSE_REGISTRAR"]) {
        expect(diff.changed, name).to.include(name);
      }
      expect(diff.archivedValues.get("DEPLOY_DAY_BOUNDARY")).to.equal("20123");
    });

    it("leaves no constant of the file outside the patchable set", function () {
      const patchable = new Set(patchableConstants(rows).map((c) => c.name));
      const declared = [...repoSource.matchAll(/constant (\w+) =/g)].map((m) => m[1]);
      expect(declared.filter((name) => !patchable.has(name))).to.deep.equal([]);
    });

    it("fails an added constant", function () {
      const archived = patched().replace("library ContractAddresses {\n",
        `library ContractAddresses {\n    address internal constant EXTRA = address(0x1234);\n`);
      const diff = diffContractAddresses(archived, repoSource, rows);
      expect(diff.ok).to.equal(false);
      expect(diff.problems.join()).to.contain("EXTRA");
    });

    it("fails a changed line that is not a patched value", function () {
      for (const [from, to] of [
        ["pragma solidity 0.8.38;", "pragma solidity 0.8.37;"],
        ["Ethereum 200 gwei / 24%", "Ethereum 100 gwei / 24%"],
      ]) {
        const diff = diffContractAddresses(patched().replace(from, to), repoSource, rows);
        expect(diff.ok, from).to.equal(false);
      }
    });

    it("fails a removed line, a renamed or retyped constant and a duplicated constant", function () {
      const source = patched();
      const cases = {
        "removed comment line": source.replace(/ *\/\/ Patched with the deployment's key hash[^\n]*\n/, ""),
        "removed blank line": source.replace("\n\n", "\n"),
        "renamed address constant": source.replace("address internal constant ICONS_32 =", "address internal constant ICONS_33 ="),
        "renamed scalar constant": source.replace("uint48 internal constant DEPLOY_DAY_BOUNDARY", "uint48 internal constant DEPLOY_DAY_ORIGIN"),
        "retyped scalar constant": source.replace("uint48 internal constant DEPLOY_DAY_BOUNDARY", "uint64 internal constant DEPLOY_DAY_BOUNDARY"),
        "renamed library": source.replace("library ContractAddresses {", "library ContractAddresses2 {"),
        "duplicated constant": source.replace(/( *address internal constant OWNER_GOVERNANCE = [^\n]*\n)/, "$1$1"),
        "CRLF line ends": source.replace(/\n/g, "\r\n"),
        "trailing line": `${source}\n`,
      };
      for (const [name, archived] of Object.entries(cases)) {
        expect(archived, name).to.not.equal(source);
        expect(diffContractAddresses(archived, repoSource, rows).ok, name).to.equal(false);
      }
    });

    it("fails a changed declaration layout and a removed patchable constant", function () {
      const wrapped = patched().replace("uint256 internal constant VRF_NATIVE_PREMIUM = ", "uint256 internal constant VRF_NATIVE_PREMIUM =\n        ");
      expect(diffContractAddresses(wrapped, repoSource, rows).ok).to.equal(false);
      const removed = patched().replace(/ *uint256 internal constant VRF_NATIVE_PREMIUM = \d+;\n/, "");
      const diff = diffContractAddresses(removed, repoSource, rows);
      expect(diff.ok).to.equal(false);
      expect(diff.problems.join()).to.contain("VRF_NATIVE_PREMIUM");
    });
  });

  describe("pinned external addresses", function () {
    it("equal the values test/fork/ForkPins.sol pins", function () {
      const pins = readFileSync(new URL("../fork/ForkPins.sol", import.meta.url), "utf8");
      const read = (name, type) => new RegExp(`${type} internal constant ${name} = (0x[0-9a-fA-F]+);`).exec(pins)[1];
      const mainnet = KNOWN_EXTERNALS[1];
      expect(mainnet.STETH_TOKEN.toLowerCase()).to.equal(read("STETH", "address").toLowerCase());
      expect(mainnet.VRF_COORDINATOR.toLowerCase()).to.equal(read("VRF_COORDINATOR", "address").toLowerCase());
      expect(mainnet.VRF_KEY_HASHES).to.deep.equal([read("VRF_KEY_HASH", "bytes32").toLowerCase()]);
    });

    it("compares per chain", function () {
      const good = { ...KNOWN_EXTERNALS[1], VRF_KEY_HASH: ETHEREUM_VRF_KEY };
      expect(comparePinnedExternals(1n, good)).to.include({ known: true });
      expect(comparePinnedExternals(1n, good).problems).to.deep.equal([]);
      expect(comparePinnedExternals(1n, { ...good, STETH_TOKEN: addr(1) }).problems).to.have.length(1);
      expect(comparePinnedExternals(1, { ...good, VRF_KEY_HASH: `0x${"12".repeat(32)}` }).problems).to.have.length(1);
      expect(comparePinnedExternals(31337n, good)).to.deep.equal({ known: false, problems: [] });
    });

    it("deploy requires code and, on a known chain, the pinned addresses", async function () {
      const withCode = new Set([addr(1), addr(2), ...[KNOWN_EXTERNALS[1].STETH_TOKEN, KNOWN_EXTERNALS[1].VRF_COORDINATOR]]);
      const provider = { getCode: async (a) => (withCode.has(a) ? "0x6000" : "0x") };
      const log = console.log;
      console.log = () => {};
      try {
        await assertExternals({ provider, chainId: 31337n, external: { STETH_TOKEN: addr(1), VRF_COORDINATOR: addr(2) }, vrfKeyHash: ETHEREUM_VRF_KEY });
        await assertExternals({ provider, chainId: 1n, external: { ...KNOWN_EXTERNALS[1] }, vrfKeyHash: ETHEREUM_VRF_KEY });
      } finally {
        console.log = log;
      }
      let error = await assertExternals({ provider, chainId: 31337n, external: { STETH_TOKEN: addr(1), VRF_COORDINATOR: addr(9) }, vrfKeyHash: ETHEREUM_VRF_KEY }).catch((e) => e);
      expect(error.message).to.match(/VRF_COORDINATOR .* has no code/);
      error = await assertExternals({ provider, chainId: 1n, external: { STETH_TOKEN: addr(1), VRF_COORDINATOR: addr(2) }, vrfKeyHash: ETHEREUM_VRF_KEY }).catch((e) => e);
      expect(error.message).to.contain("pinned Ethereum mainnet");
    });
  });

  describe("day boundary guards", function () {
    it("measures the time to the next 22:57 UTC boundary", function () {
      const boundaryStart = 20000n * 86400n + JACKPOT_RESET_TIME;
      expect(secondsToNextBoundary(Number(boundaryStart))).to.equal(86400);
      expect(secondsToNextBoundary(Number(boundaryStart) + 86399)).to.equal(1);
      expect(() => assertBoundaryMargin(Number(boundaryStart) + 86400 - 600, 1200)).to.throw("under the 1200s margin");
      expect(assertBoundaryMargin(Number(boundaryStart) + 3600, 1200)).to.equal(86400 - 3600);
    });

    it("reads the margin strictly", function () {
      expect(boundaryMarginSeconds(undefined)).to.equal(1800);
      expect(boundaryMarginSeconds("")).to.equal(1800);
      expect(boundaryMarginSeconds("0")).to.equal(0);
      expect(boundaryMarginSeconds("3600")).to.equal(3600);
      for (const bad of ["abc", "20m", "-5", "1.5", " 60"]) {
        expect(() => boundaryMarginSeconds(bad), bad).to.throw("whole number of seconds");
      }
    });

    it("measures how many boundaries a deployment block lies past DEPLOY_DAY_BOUNDARY", function () {
      const ts = 20000 * 86400 + Number(JACKPOT_RESET_TIME) + 5;
      const day = computeDeployDayBoundary(ts);
      expect(day).to.equal(20000);
      expect(deployDayOffset(day, ts)).to.equal(0);
      expect(deployDayOffset(day, ts + 86400 - 6)).to.equal(0);
      expect(deployDayOffset(day, ts + 86400 - 5)).to.equal(1);
      expect(deployDayOffset(day, ts - 10)).to.equal(-1);
    });
  });

  describe("git tree policy", function () {
    function repo() {
      const env = { ...process.env, GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@t", GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@t" };
      const git = (...args) => execFileSync("git", args, { cwd: scratch, env, stdio: "pipe" });
      git("init", "-q");
      mkdirSync(join(scratch, "contracts"));
      writeFileSync(join(scratch, PATCHED_FILE), "a\n");
      writeFileSync(join(scratch, "contracts/Other.sol"), "b\n");
      git("add", "-A");
      git("commit", "-q", "-m", "init");
      return git;
    }

    it("parses porcelain output", function () {
      const entries = parsePorcelain(" M contracts/ContractAddresses.sol\0?? new file.js\0R  b.js\0a.js\0");
      expect(entries).to.deep.equal([
        { status: " M", path: "contracts/ContractAddresses.sol" },
        { status: "??", path: "new file.js" },
        { status: "R ", path: "b.js" },
      ]);
      expect(dirtyEntries(entries).map((e) => e.path)).to.deep.equal(["new file.js", "b.js"]);
    });

    it("treats only a modified ContractAddresses.sol as clean", function () {
      repo();
      expect(gitState(scratch).dirty).to.deep.equal([]);
      writeFileSync(join(scratch, PATCHED_FILE), "patched\n");
      expect(gitState(scratch).dirty).to.deep.equal([]);
      writeFileSync(join(scratch, "contracts/Other.sol"), "changed\n");
      expect(gitState(scratch).dirty.map((e) => e.path)).to.deep.equal(["contracts/Other.sol"]);
      writeFileSync(join(scratch, "contracts/Other.sol"), "b\n");
      writeFileSync(join(scratch, "stray.js"), "x\n");
      expect(gitState(scratch).dirty.map((e) => e.path)).to.deep.equal(["stray.js"]);
    });

    it("refuses a dirty or unversioned tree on a real network unless overridden", function () {
      repo();
      const call = (extra = {}) => assertDeployTree({ root: scratch, networkName: "mainnet", chainId: 1n, env: extra });
      expect(call().overridden).to.equal(false);
      writeFileSync(join(scratch, "contracts/Other.sol"), "changed\n");
      expect(() => call()).to.throw(/Refusing to deploy to mainnet.*contracts\/Other\.sol/);
      const log = console.log;
      console.log = () => {};
      try {
        expect(call({ ALLOW_DIRTY_DEPLOY: "1" }).overridden).to.equal(true);
      } finally {
        console.log = log;
      }
      // the local chain id is exempt; a network named localhost on another chain id is not
      expect(assertDeployTree({ root: scratch, networkName: "hardhat", chainId: 31337n, env: {} }).local).to.equal(true);
      expect(() => assertDeployTree({ root: scratch, networkName: "localhost", chainId: 1n, env: {} })).to.throw("Refusing to deploy");
      // no repository at all
      const bare = mkdtempSync(join(tmpdir(), "degenerus-bare-"));
      try {
        expect(() => assertDeployTree({ root: bare, networkName: "sepolia", chainId: 11155111n, env: {} })).to.throw("git state unavailable");
      } finally {
        rmSync(bare, { recursive: true, force: true });
      }
    });
  });

  describe("genesis gas limit", function () {
    const game = (estimate) => ({ initProtocolDeity: { estimateGas: estimate } });

    it("adds 20% to the estimate and keeps a fitting estimate under the cap", async function () {
      expect(await genesisGasLimit(game(async () => 5_000_000n))).to.equal(6_000_000n);
      expect(await genesisGasLimit(game(async () => 15_000_000n))).to.equal(TX_GAS_CAP);
      expect(await genesisGasLimit(game(async () => TX_GAS_CAP + 1n))).to.equal(((TX_GAS_CAP + 1n) * 12n) / 10n);
    });

    it("falls back to the cap when the estimate fails, and says so without any URL", async function () {
      const lines = [];
      const failing = game(async () => {
        throw new Error("gas limit 17,302,455 is greater than the cap 16,777,216 (https://rpc.example/v3/secret)");
      });
      expect(await genesisGasLimit(failing, (line) => lines.push(line))).to.equal(TX_GAS_CAP);
      expect(lines).to.have.length(1);
      expect(lines[0]).to.contain("WARNING");
      expect(lines[0]).to.not.contain("secret");
    });

    it("falls back to the cap on an estimate error from the in-process network", async function () {
      const failing = game(() => hre.ethers.provider.estimateGas({ data: "0xfe" })); // INVALID opcode
      const lines = [];
      expect(await genesisGasLimit(failing, (line) => lines.push(line))).to.equal(TX_GAS_CAP);
      expect(lines[0]).to.contain("WARNING: initProtocolDeity gas estimate failed");
    });
  });

  it("passes only when nothing failed, and off the local chain only when nothing was skipped", function () {
    const pass = { status: "PASS" };
    const skip = { status: "SKIP" };
    const fail = { status: "FAIL" };
    expect(verdict([pass, pass], 1n).ok).to.equal(true);
    expect(verdict([pass, skip], 31337n).ok).to.equal(true);
    expect(verdict([pass, skip], 1n)).to.deep.equal({ ok: false, summary: "RESULT: INCOMPLETE (1 passed, 1 skipped; a skip passes only on chain 31337)" });
    expect(verdict([pass, fail], 31337n).ok).to.equal(false);
    expect(verdict([], 31337n).ok).to.equal(false);
    expect(verdict([skip], 31337n).ok).to.equal(false);
  });

  it("parses the source hash manifest strictly", function () {
    const hash = "a".repeat(64);
    expect(parseHashManifest(`${hash}  contracts/A.sol\n`).get("contracts/A.sol")).to.equal(hash);
    expect(() => parseHashManifest(`${hash} contracts/A.sol\n`)).to.throw("Malformed");
  });
});
