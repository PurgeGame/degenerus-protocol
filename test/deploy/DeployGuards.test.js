import { expect } from "chai";
import hre from "hardhat";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PROFILE, PROFILES } from "../../scripts/lib/deploymentProfiles.js";
import { DEPLOY_ORDER, predictAddresses, computeDeployDayBoundary, JACKPOT_RESET_TIME } from "../../scripts/lib/predictAddresses.js";
import { patchContractAddresses } from "../../scripts/lib/patchContractAddresses.js";
import { ETHEREUM_VRF_KEY } from "../../scripts/lib/vrfNativeConfig.js";
import { diffContractAddresses, patchableConstants } from "../../scripts/lib/contractAddressesDiff.js";
import { KNOWN_EXTERNALS, comparePinnedExternals } from "../../scripts/lib/knownExternals.js";
import { dirtyEntries, gitState, parsePorcelain, PATCHED_FILE } from "../../scripts/lib/buildProvenance.js";
import {
  acceptsLargeTransactions,
  assertBoundaryMargin,
  assertDeployTree,
  assertExternals,
  assertLaunchBalance,
  assertResumeDay,
  boundaryMarginSeconds,
  deployDayOffset,
  GENESIS_FALLBACK_GAS,
  genesisGasLimit,
  LAUNCH_GAS,
  launchCost,
  secondsToNextBoundary,
  TX_GAS_CAP,
} from "../../scripts/lib/deployGuards.js";
import {
  assertConfirmed,
  assertSameSettings,
  iconsFinalizeOption,
  settingsCode,
  settingsScreen,
} from "../../scripts/lib/deploySettings.js";
import { assertCreated, countLanded, findSentTransaction, openProgress, progressFile, saveProgress } from "../../scripts/lib/deployProgress.js";
import { settledNonce, waitMined } from "../../scripts/lib/deployHelpers.js";
import { parseAffiliateBootstrap, parseAffiliatePreReferrals } from "../../scripts/deploy.js";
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
      error = await assertExternals({ provider, chainId: 1n, external: { ...KNOWN_EXTERNALS[1], ENS_REVERSE_REGISTRAR: addr(9) }, vrfKeyHash: ETHEREUM_VRF_KEY }).catch((e) => e);
      expect(error.message).to.match(/ENS_REVERSE_REGISTRAR .* has no code/);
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

    it("resumes a launch without a Game on its day, or the next once a contract exists", function () {
      const ts = 20000 * 86400 + Number(JACKPOT_RESET_TIME) + 5;
      assertResumeDay(20000, ts, 0);
      assertResumeDay(20000, ts + 86400, 1);
      expect(() => assertResumeDay(20000, ts + 86400, 0)).to.throw("start a new one");
      expect(() => assertResumeDay(20000, ts + 2 * 86400, 18)).to.throw("start a new one");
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
      expect(await genesisGasLimit(failing, { log: (line) => lines.push(line), delayMs: 0 })).to.equal(TX_GAS_CAP);
      expect(lines).to.have.length(1);
      expect(lines[0]).to.contain("WARNING");
      expect(lines[0]).to.not.contain("secret");
    });

    it("falls back to the cap on an estimate error from the in-process network", async function () {
      const failing = game(() => hre.ethers.provider.estimateGas({ data: "0xfe" })); // INVALID opcode
      const lines = [];
      expect(await genesisGasLimit(failing, { log: (line) => lines.push(line), delayMs: 0 })).to.equal(TX_GAS_CAP);
      expect(lines[0]).to.contain("WARNING: initProtocolDeity gas estimate failed");
    });

    it("tries a failed estimate again, and falls back above the cap only where that is accepted", async function () {
      let calls = 0;
      const flaky = game(async () => {
        if (++calls < 3) throw new Error("busy");
        return 26_800_000n;
      });
      expect(await genesisGasLimit(flaky, { delayMs: 0, largeTransactions: true })).to.equal(32_160_000n);
      expect(calls).to.equal(3);
      const failing = game(async () => {
        throw new Error("busy");
      });
      const lines = [];
      const log = (line) => lines.push(line);
      expect(await genesisGasLimit(failing, { log, delayMs: 0, largeTransactions: true })).to.equal(GENESIS_FALLBACK_GAS);
      expect(lines[0]).to.contain("32000000");
      expect(GENESIS_FALLBACK_GAS).to.equal(32_000_000n);
    });

    it("tells the two rule sets apart by the price of an empty contract", async function () {
      expect(await acceptsLargeTransactions({ estimateGas: async () => 53_006n }, addr(1))).to.equal(false);
      expect(await acceptsLargeTransactions({ estimateGas: async () => 184_494n }, addr(1))).to.equal(true);
      const [signer] = await hre.ethers.getSigners();
      expect(await acceptsLargeTransactions(hre.ethers.provider, signer.address)).to.equal(false);
    });
  });

  describe("launch cost", function () {
    const gwei = 10n ** 9n;
    const deposit = 493_520_000_000_000_000n;

    it("is the deposit plus twice the gas of the rule set at the current fee", function () {
      expect(launchCost({ largeTransactions: true, gasPrice: gwei, deposit }).needed).to.equal(deposit + 2n * LAUNCH_GAS.large * gwei);
      expect(launchCost({ largeTransactions: false, gasPrice: gwei, deposit }).needed).to.equal(deposit + 2n * LAUNCH_GAS.capped * gwei);
      expect(launchCost({ largeTransactions: false, gasPrice: gwei, deposit: 0n, left: 1, total: 38 }).gas).to.equal(LAUNCH_GAS.capped / 38n);
    });

    it("refuses a wallet that covers only the deposit, with the numbers", function () {
      const cost = launchCost({ largeTransactions: true, gasPrice: gwei, deposit });
      assertLaunchBalance(cost.needed, cost);
      expect(() => assertLaunchBalance(cost.needed - 1n, cost)).to.throw("Send it 0.000000000000000001 ETH more");
      expect(() => assertLaunchBalance(deposit, cost)).to.throw(/holds 0\.49352 ETH and needs \d+\.\d+: the VRF deposit 0\.49352 plus twice \d+ gas at 1\.0 gwei/);
    });
  });

  describe("settings screen", function () {
    const settings = () => ({
      network: "mainnet", chainId: "1", deployer: addr(0xabc), profile: "glamsterdam", commit: "c".repeat(40),
      external: { STETH_TOKEN: addr(0x111), VRF_COORDINATOR: addr(0x222), CREATOR: addr(0xabc), ENS_REVERSE_REGISTRAR: addr(0x333) },
      vrfKeyHash: ETHEREUM_VRF_KEY,
      nativeVrfSeed: "493520000000000000",
      affiliates: { owners: [addr(0xa1)], codes: [hre.ethers.encodeBytes32String("ALICE")], kickbacks: [10] },
      referrals: { players: [addr(0xb1)], codes: [hre.ethers.encodeBytes32String("ALICE")] },
      icons32Finalize: false,
    });
    const screen = (changes = {}, extra = {}) => settingsScreen({
      settings: { ...settings(), ...changes }, startingNonce: 7, deployDayBoundary: 20810, dirty: false, secondsLeft: 85_501,
      defaultDeposit: 493_520_000_000_000_000n, balance: 10n ** 18n,
      cost: launchCost({ largeTransactions: true, gasPrice: 10n ** 8n, deposit: 493_520_000_000_000_000n }), ...extra,
    });

    it("shows every setting, without a warning when nothing is missing", function () {
      const text = screen();
      for (const part of [
        "mainnet (chain 1)", addr(0xabc), "starting nonce 7", "glamsterdam", "c".repeat(40), "began 2026-12-23 22:57 UTC", "23 h 45 min",
        addr(0x111), addr(0x222), ETHEREUM_VRF_KEY, "0.49352 ETH", `ALICE: owner ${addr(0xa1)}, kickback 10%`,
        `${addr(0xb1)} referred by ALICE`, "Icons locked      no", addr(0x333), "ETH needed", "about 1053 million",
      ]) expect(text, part).to.contain(part);
      expect(text).to.not.contain("WARNING");
    });

    it("warns of a missing list or registrar, a large deposit and an uncommitted tree", function () {
      const { ENS_REVERSE_REGISTRAR: _, ...external } = settings().external;
      expect(screen({ external })).to.contain("WARNING: no ENS registrar");
      expect(screen({ affiliates: { owners: [], codes: [], kickbacks: [] } })).to.contain("WARNING: no affiliate list");
      expect(screen({ nativeVrfSeed: "987040000000000000" })).to.not.contain("WARNING");
      expect(screen({ nativeVrfSeed: "4935200000000000000" })).to.contain("WARNING: the Chainlink deposit is 4.9352 ETH, more than twice the default");
      expect(screen({ profile: "eip170" })).to.contain("WARNING: eip170 is not the audited profile");
      expect(screen({ profile: "glamsterdam" })).to.not.contain("WARNING");
      expect(screen({}, { dirty: true })).to.contain("WARNING: the tree is not a clean commit");
      expect(screen({ icons32Finalize: true })).to.contain("Icons locked      YES, for good");
    });

    it("gives every setting a part in the code, and accepts only that code", function () {
      const code = settingsCode(settings(), 7, 20810);
      expect(code).to.match(/^[0-9a-f]{8}$/);
      const codes = new Set([code, settingsCode(settings(), 8, 20810), settingsCode(settings(), 7, 20811)]);
      const changes = {
        network: "sepolia", chainId: "2", deployer: addr(1), profile: "other", commit: "d".repeat(40), vrfKeyHash: "0x12",
        external: { ...settings().external, STETH_TOKEN: addr(1) }, nativeVrfSeed: "1", icons32Finalize: true,
        affiliates: { ...settings().affiliates, kickbacks: [11] }, referrals: { players: [], codes: [] },
      };
      expect(Object.keys(changes).sort()).to.deep.equal(Object.keys(settings()).sort());
      for (const [key, value] of Object.entries(changes)) codes.add(settingsCode({ ...settings(), [key]: value }, 7, 20810));
      expect(codes.size).to.equal(3 + Object.keys(changes).length);
      assertConfirmed(code, ` ${code.toUpperCase()} `);
      expect(() => assertConfirmed(code, undefined)).to.throw(`CONFIRM_SETTINGS=${code}`);
      expect(() => assertConfirmed(code, "1")).to.throw("Nothing was sent");
    });

    it("names the settings that differ on a resume", function () {
      assertSameSettings(JSON.parse(JSON.stringify(settings())), settings());
      expect(() => assertSameSettings(settings(), { ...settings(), commit: "d".repeat(40) })).to.throw("commit: started with");
    });

    it("reads ICONS32_FINALIZE as unset, 0 or 1 only", function () {
      expect([undefined, "", "0", "1"].map(iconsFinalizeOption)).to.deep.equal([false, false, false, true]);
      for (const value of ["true", "yes", "01", " 1"]) expect(() => iconsFinalizeOption(value), value).to.throw("must be unset, 0 or 1");
    });

    it("refuses an unknown field in the affiliate and referral lists", function () {
      const { AFFILIATE_BOOTSTRAP_JSON, AFFILIATE_PREFERRALS_JSON } = process.env;
      try {
        process.env.AFFILIATE_BOOTSTRAP_JSON = JSON.stringify([{ owner: addr(1), code: "ALICE", kickback: 25 }]);
        expect(() => parseAffiliateBootstrap()).to.throw("Affiliate bootstrap entry 0 has unknown field(s) kickback");
        process.env.AFFILIATE_BOOTSTRAP_JSON = JSON.stringify([{ owner: addr(1), code: "ALICE", kickbackPct: 25 }]);
        expect(parseAffiliateBootstrap().kickbacks).to.deep.equal([25]);
        process.env.AFFILIATE_PREFERRALS_JSON = JSON.stringify([{ player: addr(1), code: "ALICE", owner: addr(2) }]);
        expect(() => parseAffiliatePreReferrals()).to.throw("Affiliate pre-referral entry 0 has unknown field(s) owner");
      } finally {
        for (const [key, value] of Object.entries({ AFFILIATE_BOOTSTRAP_JSON, AFFILIATE_PREFERRALS_JSON })) {
          if (value === undefined) delete process.env[key];
          else process.env[key] = value;
        }
      }
    });
  });

  describe("progress of an unfinished launch", function () {
    it("refuses a plain start over a file, a resume without one, and a finished launch", function () {
      const path = progressFile(scratch, 1n, addr(0xABC));
      expect(openProgress(path, false)).to.equal(null);
      expect(() => openProgress(path, true)).to.throw("no unfinished launch");
      saveProgress(path, { startingNonce: 3 });
      expect(() => openProgress(path, false)).to.throw(/RESUME=1 to finish it, or move .* away to discard it/);
      expect(openProgress(path, true)).to.deep.equal({ startingNonce: 3 });
      saveProgress(path, { startingNonce: 3, finished: "deployments/mainnet-1" });
      for (const resume of [false, true]) expect(() => openProgress(path, resume)).to.throw("has finished a launch");
      expect(progressFile(scratch, 2n, addr(0xABC))).to.not.equal(path);
      expect(progressFile(scratch, 1n, addr(1))).to.not.equal(path);
    });

    it("counts creations by nonce and stops at a broken address chain", async function () {
      const predicted = predictAddresses(addr(0xabc), 5);
      const missing = new Set();
      const provider = { getCode: async (address) => (missing.has(address) ? "0x" : "0x60") };
      expect(await countLanded(provider, predicted, 5, 5)).to.equal(0);
      expect(await countLanded(provider, predicted, 5, 26)).to.equal(21);
      expect(await countLanded(provider, predicted, 5, 60)).to.equal(DEPLOY_ORDER.length);
      missing.add(predicted.get("GAME"));
      expect(await countLanded(provider, predicted, 5, 5 + DEPLOY_ORDER.indexOf("GAME"))).to.equal(DEPLOY_ORDER.indexOf("GAME"));
      await expect(countLanded(provider, predicted, 5, 60)).to.be.rejectedWith("The address chain is broken at [GAME]");
      await expect(countLanded(provider, predicted, 5, 4)).to.be.rejectedWith("below the starting nonce");
    });

    it("finds an unrecorded creation by its nonce and checks what it created", async function () {
      const provider = hre.ethers.provider;
      const [signer] = await hre.ethers.getSigners();
      const fromBlock = await provider.getBlockNumber();
      const nonce = await signer.getNonce();
      const hashes = [];
      for (const data of ["0x6001600c60003960016000f300", "0x6002600c60003960026000f30000"]) hashes.push((await signer.sendTransaction({ data })).hash);
      await signer.sendTransaction({ to: signer.address });
      expect((await findSentTransaction(provider, signer.address, nonce + 1, fromBlock)).hash).to.equal(hashes[1]);
      const creation = { provider, address: signer.address, nonce, data: "0x6001600c60003960016000f300", fromBlock, key: "ICONS_32" };
      expect(await assertCreated(creation)).to.equal(hashes[0]);
      expect(await assertCreated({ ...creation, hash: `0x${"12".repeat(32)}` })).to.equal(hashes[0]);
      await expect(assertCreated({ ...creation, data: "0x00" })).to.be.rejectedWith("[ICONS_32] on chain was not created from this build");
      await expect(assertCreated({ ...creation, hash: hashes[1] })).to.be.rejectedWith("was not created");
      await expect(findSentTransaction(provider, signer.address, nonce + 9, fromBlock)).to.be.rejectedWith("No mined transaction");
    });
  });

  describe("waiting for a transaction", function () {
    const sent = { from: addr(1), nonce: 4, hash: "0xfeed", label: "[GAME]", pollMs: 1 };

    it("prints the hash and what to do while it is not mined, and outlasts a failed look", async function () {
      const lines = [];
      let looks = 0;
      const provider = {
        getTransactionReceipt: async () => {
          if (++looks === 2) throw new Error("bad gateway at https://rpc.example/v3/secret");
          return looks > 4 ? { status: 1 } : null;
        },
        getTransactionCount: async () => 4,
      };
      expect(await waitMined({ ...sent, provider, noteMs: 0, log: (line) => lines.push(line) })).to.deep.equal({ status: 1 });
      expect(lines).to.have.length(4);
      expect(lines[0]).to.contain("transaction 0xfeed, nonce 4").and.to.contain("RESUME=1");
      expect(lines[1]).to.contain("bad gateway").and.to.not.contain("secret");
    });

    it("stops when the transaction reverted or another one took its nonce", async function () {
      const provider = { getTransactionReceipt: async () => ({ status: 0 }), getTransactionCount: async () => 5 };
      await expect(waitMined({ ...sent, provider })).to.be.rejectedWith("mined but reverted");
      provider.getTransactionReceipt = async () => null;
      await expect(waitMined({ ...sent, provider })).to.be.rejectedWith("nonce 4 was used by another transaction than 0xfeed");
    });

    it("waits on a resume until nothing sent is left unmined", async function () {
      let looks = 0;
      const provider = {
        getTransactionCount: async (_from, tag) => (tag === "pending" || ++looks > 3 ? 5 : 4),
        send: async () => null,
      };
      expect(await settledNonce({ provider, from: addr(1), pollMs: 1 })).to.equal(5);
      expect(looks).to.equal(4);
      // a node whose pending count ignores the recorded transaction still knows it
      let known = 3;
      provider.getTransactionCount = async () => 4;
      provider.send = async () => (known-- > 0 ? { hash: "0xfeed" } : null);
      expect(await settledNonce({ provider, from: addr(1), waiting: { nonce: 4, txHash: "0xfeed" }, pollMs: 1 })).to.equal(4);
      expect(known).to.equal(-1);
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
