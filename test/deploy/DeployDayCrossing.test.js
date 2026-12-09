import { expect } from "chai";
import hre from "hardhat";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { deployFullProtocol, restoreAddresses } from "../helpers/deployFixture.js";
import { driveDailyCycle } from "../helpers/dailyCycle.js";
import {
  DEPLOY_ORDER,
  JACKPOT_RESET_TIME,
  KEY_TO_CONTRACT,
  computeDeployDayBoundary,
} from "../../scripts/lib/predictAddresses.js";

// A deployment that crosses one 22:57 UTC boundary partway through, against one that does not,
// for every placement of the crossing: before each of the CREATEs in DEPLOY_ORDER. The fixture
// takes DEPLOY_DAY_BOUNDARY one hour into a fresh day; the crossing moves the block time past the
// next boundary just before one contract is created. Every scenario starts from the same chain
// snapshot, so all of them deploy the same build at the same addresses.
//
// Result: once the Game exists, a daily request is due from the boundary on
// (DegenerusGameStorage._dailyRequestDue), and the Vault and sDGNRS constructors subscribe to
// AFKing, which reverts RngLocked while one is due (GameAfkingModule.subscribe). A crossing after
// the Game is created and before sDGNRS is created therefore ends the deployment at the Vault or
// sDGNRS. Every other placement completes, and then plays exactly like the reference: eight daily
// cycles with the same words, a ticket and a Degenesis box on the first sale day, a box on the
// last sale day, the refusal of a box and an ordinary purchase on the main launch day, with
// everything the game exposes and every event equal; only the calendar moves, by one day when
// the Game itself is created after the boundary.

const RNG_LOCKED = "0xe5477470"; // RngLocked()

const root = new URL("../..", import.meta.url).pathname;
const addressesFile = join(root, "contracts/ContractAddresses.sol");
const startSource = readFileSync(addressesFile, "utf8");
function restoreAddressesFile() {
  if (readFileSync(addressesFile, "utf8") !== startSource) writeFileSync(addressesFile, startSource);
}
process.once("exit", restoreAddressesFile);

const DAY = 86400n;
const DirectEth = 0;
const send = (method, params = []) => hre.network.provider.send(method, params);
const eth = (n) => hre.ethers.parseEther(String(n));

async function latest() {
  return hre.ethers.provider.getBlock("latest");
}
async function wallDayOf(timestamp, boundary) {
  return computeDeployDayBoundary(timestamp) - boundary + 1;
}
/** Next block one minute after the next 22:57 UTC boundary. */
async function crossNextBoundary() {
  const { timestamp } = await latest();
  const next = (BigInt(computeDeployDayBoundary(timestamp)) + 1n) * DAY + JACKPOT_RESET_TIME + 60n;
  await send("evm_setNextBlockTimestamp", [Number(next)]);
}

/**
 * Next block `seconds` after the start (22:57 UTC) of the current wall day. Requests and purchases
 * run at the same time of day in every scenario, since the Degenesis buy reads the seconds into
 * the day.
 */
async function atSecondsIntoDay(seconds) {
  const { timestamp } = await latest();
  const target = BigInt(computeDeployDayBoundary(timestamp)) * DAY + JACKPOT_RESET_TIME + BigInt(seconds);
  if (target <= BigInt(timestamp)) throw new Error(`already ${BigInt(timestamp) - target + BigInt(seconds)}s into the day`);
  await send("evm_setNextBlockTimestamp", [Number(target)]);
  await send("evm_mine");
}

describe("Deployment crossing the 22:57 UTC boundary", function () {
  this.timeout(0);
  let base;
  let lastFactory = null;
  const runs = {};

  before(async function () {
    restoreAddresses();
    base = await send("evm_snapshot");
  });
  after(async function () {
    await send("evm_revert", [base]);
    restoreAddressesFile();
    restoreAddresses();
  });

  /** Deploy, crossing the boundary just before `crossBefore` is created (null: no crossing). */
  async function deploy(crossBefore) {
    await send("evm_revert", [base]);
    base = await send("evm_snapshot");
    const ethers = hre.ethers;
    const original = ethers.getContractFactory;
    let crossedAt = null;
    ethers.getContractFactory = async function (name, ...rest) {
      lastFactory = name;
      if (name === crossBefore && crossedAt === null) {
        await crossNextBoundary();
        crossedAt = name;
      }
      return original.call(this, name, ...rest);
    };
    const firstBlock = (await latest()).number + 1;
    let f;
    try {
      f = await deployFullProtocol({ degenesis: true });
    } finally {
      ethers.getContractFactory = original;
    }
    if (crossBefore !== null) expect(crossedAt, `crossing before ${crossBefore}`).to.equal(crossBefore);
    f.blocks = { first: firstBlock, last: (await latest()).number };
    return f;
  }

  async function dayOf(f, address) {
    // block of the transaction that created `address`
    for (let n = f.blocks.first; n <= f.blocks.last; n++) {
      const block = await hre.ethers.provider.getBlock(n);
      for (const hash of block.transactions) {
        const receipt = await hre.ethers.provider.getTransactionReceipt(hash);
        if (receipt.contractAddress?.toLowerCase() === address.toLowerCase()) return wallDayOf(block.timestamp, f.deployDayBoundary);
      }
    }
    throw new Error(`no creation of ${address}`);
  }

  /** What the game exposes, wall-clock fields apart, plus the events of the last step. */
  async function snapshotState(f, fromBlock) {
    const { game, coinflip } = f;
    const day = await game.currentDayView_g542950();
    const words = [];
    const flips = [];
    for (let d = 1n; d <= day; d++) {
      words.push(String(await game.rngWordForDay(d)));
      flips.push(String(await coinflip.getCoinflipDayResult(d)));
    }
    const logs = await hre.ethers.provider.getLogs({ fromBlock, toBlock: "latest" });
    const [done] = await game.dailySessionState();
    return {
      day: String(day),
      latestResult: String(await game.latestDailyResultDay()),
      done,
      level: String(await game.currentLvl()),
      price: String(await game.mintPrice()),
      jackpot: await game.jackpotPhase(),
      over: await game.gameOver(),
      claimablePool: String(await game.claimablePoolView()),
      balance: String(await hre.ethers.provider.getBalance(await game.getAddress())),
      seeds: [String(await coinflip.coinflipAmount(f.deployedAddrs.get("VAULT"))), String(await coinflip.coinflipAmount(f.deployedAddrs.get("SDGNRS")))],
      credit: String(await game.degenesisCreditOf(f.alice.address)),
      words,
      flips,
      events: logs.map((l) => `${l.address}:${l.topics[0]}`),
    };
  }

  async function degenesisBuy(f, tx) {
    const receipt = await tx.wait();
    const iface = new hre.ethers.Interface(["event DegenesisBuy(uint32 indexed buyer, uint8 degenesisDay, uint32 orderIndex, uint256 amount, uint256 secondsIntoDay)"]);
    const topic = iface.getEvent("DegenesisBuy").topicHash;
    const log = receipt.logs.find((l) => l.topics[0] === topic);
    expect(log, "DegenesisBuy").to.not.equal(undefined);
    return iface.parseLog(log).args.degenesisDay;
  }

  /** The common script. Returns the state after each step and the wall day of each request. */
  async function play(f) {
    const { game, mockVRF, advanceModule, deployer, alice } = f;
    const steps = [];
    const requests = [];
    let from = (await latest()).number + 1;
    const record = async (label) => {
      steps.push({ label, ...(await snapshotState(f, from)) });
      from = (await latest()).number + 1;
    };
    await record("deployed");
    for (let cycle = 1; cycle <= 8; cycle++) {
      const [, lastRequestWallDay] = await game.dailySessionState();
      if ((await game.currentWallDayView()) <= lastRequestWallDay) {
        await crossNextBoundary();
        await send("evm_mine");
      }
      await atSecondsIntoDay(600);
      requests.push(Number(await game.currentWallDayView()));
      await driveDailyCycle(game, deployer, mockVRF, advanceModule, 1000n + BigInt(cycle));
      const [done] = await game.dailySessionState();
      expect(done, `cycle ${cycle} completes`).to.equal(true);
      expect(await game.currentDayView_g542950(), `cycle ${cycle}`).to.equal(BigInt(cycle + 1));
      if (cycle === 1 || cycle >= 7) await atSecondsIntoDay(3600);
      if (cycle === 1) {
        // first Degenesis sale day: a ticket, then a box paid from the credit it earned
        await (await game.connect(alice).purchaseOrderFor(0, 9600, 0, hre.ethers.ZeroHash, DirectEth, false, { value: eth(0.24) })).wait();
        expect(await degenesisBuy(f, await game.connect(alice).purchaseDegenesisBox(0, eth(0.05), { value: eth(0.05) }))).to.equal(1n);
      }
      if (cycle === 7) {
        // the seventh and last sale day
        expect(await degenesisBuy(f, await game.connect(alice).purchaseDegenesisBox(0, eth(0.01), { value: eth(0.01) }))).to.equal(7n);
      }
      if (cycle === 8) {
        // main launch day: the sale is over and ordinary purchases run
        await expect(game.connect(alice).purchaseDegenesisBox(0, eth(0.01), { value: eth(0.01) })).to.be.reverted;
        await (await game.connect(alice).purchaseOrderFor(0, 400, 0, hre.ethers.ZeroHash, DirectEth, false, { value: eth(0.01) })).wait();
      }
      await record(`cycle ${cycle}`);
    }
    return { steps, requests };
  }

  async function scenario(name, crossBefore) {
    const f = await deploy(crossBefore);
    const { game } = f;
    const facts = {
      logicalAtDeploy: Number(await game.currentDayView_g542950()),
      wallAtEnd: Number(await game.currentWallDayView()),
      gameStoredWallDay: Number((await game.dailySessionState())[1]),
      gameCreatedOnWallDay: await dayOf(f, f.deployedAddrs.get("GAME")),
      firstCreatedOnWallDay: await dayOf(f, f.deployedAddrs.get("ICONS_32")),
      lastCreatedOnWallDay: await dayOf(f, f.deployedAddrs.get("OWNER_GOVERNANCE")),
      deploymentBlocks: f.blocks.last - f.blocks.first + 1,
    };
    const played = await play(f);
    runs[name] = { facts, ...played };
    if (process.env.CROSSING_VERBOSE) console.log(name, JSON.stringify(facts), "requests on wall days", played.requests.join(","));
    return runs[name];
  }

  it("a deployment that does not cross: the reference", async function () {
    const { facts, requests } = await scenario("none", null);
    expect(facts).to.include({ logicalAtDeploy: 1, wallAtEnd: 1, gameStoredWallDay: 1, gameCreatedOnWallDay: 1, lastCreatedOnWallDay: 1 });
    // the first request comes due at the first boundary after the deployment, then one per day
    expect(requests).to.deep.equal([2, 3, 4, 5, 6, 7, 8, 9]);
  });

  it("a crossing between the Game and sDGNRS ends the deployment; any other plays like the reference", async function () {
    expect(runs.none, "the reference ran first").to.not.equal(undefined);
    const game = DEPLOY_ORDER.indexOf("GAME");
    const subscribers = ["VAULT", "SDGNRS"].map((key) => DEPLOY_ORDER.indexOf(key));
    const table = [];
    for (let i = 0; i < DEPLOY_ORDER.length; i++) {
      const key = DEPLOY_ORDER[i];
      const dies = i > game && i <= Math.max(...subscribers);
      let outcome;
      try {
        const { facts, steps, requests } = await scenario(key, KEY_TO_CONTRACT[key]);
        expect(dies, `crossing before ${key} completed`).to.equal(false);
        expect(facts.logicalAtDeploy, key).to.equal(1);
        expect(facts.wallAtEnd, key).to.equal(2);
        const late = i <= game; // the Game itself is created after the boundary
        expect(facts.gameCreatedOnWallDay, key).to.equal(late ? 2 : 1);
        expect(facts.gameStoredWallDay, key).to.equal(late ? 2 : 1);
        expect(requests, key).to.deep.equal(late ? [3, 4, 5, 6, 7, 8, 9, 10] : [2, 3, 4, 5, 6, 7, 8, 9]);
        expect(steps.length, key).to.equal(runs.none.steps.length);
        for (let s = 0; s < steps.length; s++) expect(steps[s], `${key}: ${steps[s].label}`).to.deep.equal(runs.none.steps[s]);
        outcome = late ? "completes; plays like the reference one day later" : "completes; plays like the reference";
      } catch (error) {
        if (!dies) throw error;
        const failing = DEPLOY_ORDER[subscribers.filter((index) => index >= i).sort((a, b) => a - b)[0]];
        expect(lastFactory, `crossing before ${key}`).to.equal(KEY_TO_CONTRACT[failing]);
        expect(JSON.stringify(error.data ?? error.message) + error.message, `crossing before ${key}`).to.contain(RNG_LOCKED.slice(2));
        outcome = `reverts creating ${failing} (RngLocked)`;
      }
      table.push(`${String(i).padStart(2)} before ${key}: ${outcome}`);
    }
    if (process.env.CROSSING_VERBOSE) console.log(table.join("\n"));
  });

  it("reports the deployment length in blocks", function () {
    // one transaction per block on this network: CREATEs, quest-root registration and genesis
    expect(runs.none.facts.deploymentBlocks).to.be.greaterThan(37);
    if (process.env.CROSSING_VERBOSE) console.log(`deployment blocks: ${runs.none.facts.deploymentBlocks}`);
  });
});
