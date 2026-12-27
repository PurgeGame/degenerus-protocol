import hre from "hardhat";
import { writeFileSync, mkdirSync, readFileSync } from "node:fs";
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
import { patchContractAddresses } from "./lib/patchContractAddresses.js";
import {
  deployContract,
  verifyAddresses,
  wireIcons32,
} from "./lib/deployHelpers.js";
import { genesisGasLimit } from "./lib/deployGuards.js";
import {
  getConstructorArgs,
  parseAffiliateBootstrap,
  parseAffiliatePreReferrals,
} from "./deploy.js";

const __dirname = dirname(fileURLToPath(import.meta.url));
const ZERO_BYTES32 =
  "0x0000000000000000000000000000000000000000000000000000000000000000";

async function main() {
  const [deployer, alice, bob] = await hre.ethers.getSigners();
  const network = hre.network.name;

  console.log("=".repeat(70));
  console.log("  Degenerus Protocol — Local Deployment");
  console.log("=".repeat(70));
  console.log(`  Deployer: ${deployer.address}`);
  console.log(`  Network:  ${network}`);
  console.log("");

  console.log("Phase 1: Deploying mock contracts...");

  const mockVRF = await deployContract(hre, "MockVRFCoordinator");
  const mockStETH = await deployContract(hre, "MockStETH");

  const mocks = {
    VRF_COORDINATOR: await mockVRF.getAddress(),
    STETH_TOKEN: await mockStETH.getAddress(),
  };

  console.log(`  MockVRFCoordinator: ${mocks.VRF_COORDINATOR}`);
  console.log(`  MockStETH:          ${mocks.STETH_TOKEN}`);
  console.log("");

  console.log("Phase 2: Predicting protocol addresses...");

  const startingNonce = await deployer.getNonce();
  const block = await hre.ethers.provider.getBlock("latest");
  const deployDayBoundary = computeDeployDayBoundary(block.timestamp);
  const predicted = predictAddresses(deployer.address, startingNonce);

  const vrfKeyHash =
    "0xabababababababababababababababababababababababababababababababab";
  const external = {
    STETH_TOKEN: mocks.STETH_TOKEN,
    VRF_COORDINATOR: mocks.VRF_COORDINATOR,
    CREATOR: deployer.address,
  };

  console.log(`  Starting nonce: ${startingNonce}`);
  console.log(`  Deploy day boundary: ${deployDayBoundary}`);
  console.log("");

  console.log("Phase 3: Patching ContractAddresses.sol + recompiling...");

  patchContractAddresses(predicted, external, deployDayBoundary, vrfKeyHash);

  await hre.run("compile", { force: true, quiet: true });
  console.log("  Compilation successful.");
  console.log("");

  console.log(`Phase 4: Deploying ${DEPLOY_ORDER.length} protocol contracts...`);

  const contracts = {};
  const deployedAddrs = new Map();
  const affiliateBootstrap = parseAffiliateBootstrap();
  const affiliatePreReferrals = parseAffiliatePreReferrals();
  if (affiliateBootstrap.owners.length != 0) {
    console.log(
      `  Bootstrapping ${affiliateBootstrap.owners.length} affiliate code(s) from AFFILIATE_BOOTSTRAP_JSON...`
    );
  }
  if (affiliatePreReferrals.players.length != 0) {
    console.log(
      `  Pre-seeding ${affiliatePreReferrals.players.length} referral(s) from AFFILIATE_PREFERRALS_JSON...`
    );
  }

  // Finalization is an immutable opt-in chosen before deployment through
  // ICONS32_FINALIZE=1; completion then finalizes automatically.
  const finalizeIcons = process.env.ICONS32_FINALIZE === "1";

  for (const key of DEPLOY_ORDER) {
    await reserveDeploymentNonces(deployer,key,startingNonce);
    const contractName = KEY_TO_CONTRACT[key];
    const args = getConstructorArgs(
      key,
      affiliateBootstrap,
      affiliatePreReferrals,
      finalizeIcons
    );
    process.stdout.write(`  [${key}] ${contractName}...`);
    const contract = await deployContract(hre, contractName, args);
    const addr = await contract.getAddress();
    contracts[key] = contract;
    deployedAddrs.set(key, addr);
    console.log(` ${addr}`);
  }

  for (const [alias, address] of expandAliases(deployedAddrs)) deployedAddrs.set(alias, address);

  // Verify addresses match predictions
  verifyAddresses(predicted, deployedAddrs);
  console.log("  All addresses verified.");

  // One batch after all CREATEs; never consume a predicted deployment nonce.
  await (await contracts.GAME.initProtocolDeity({ gasLimit: await genesisGasLimit(contracts.GAME) })).wait();

  // Wire Icons32Data with the symbol-ordered dataset (see wireIcons32).
  console.log(
    `  Wiring Icons32Data (33 paths, 3 name quadrants, finalize=${finalizeIcons})...`
  );
  const iconsData = JSON.parse(
    readFileSync(resolve(__dirname, "data/icons32Data.symbolOrder.json"), "utf8")
  );
  await wireIcons32(contracts.ICONS_32.connect(deployer), iconsData, {
    finalize: finalizeIcons,
  });
  console.log(`  Icons32Data wired${finalizeIcons ? " and FINALIZED" : ""}.`);
  console.log("");

  console.log("Phase 5: Seeding initial game state...");

  const game = contracts.GAME;

  // Purchase tickets for deployer (0.01 ETH = 1 full ticket at level 0)
  const price = await game.mintPrice();
  console.log(`  Mint price: ${hre.ethers.formatEther(price)} ETH`);

  // The purchase is 6-arg: (buyer, ticketQuantity, lootBoxAmount,
  // affiliateCode, payKind, bool foil). DirectEth requires msg.value == cost,
  // where cost = price * ticketQuantity / (4 * TICKET_SCALE=100) = price*qty/400.
  const costFor = (qty) => (price * BigInt(qty)) / 400n;

  await game.connect(deployer).purchaseOrderFor(
    deployer.address,
    400, // one full ticket-price (qty at TICKET_SCALE=100; 400 == 1 price unit)
    0,
    ZERO_BYTES32,
    0, // MintPaymentKind.DirectEth
    false, // foil
    { value: costFor(400) }
  );
  console.log("  Deployer purchased tickets.");

  // Purchase tickets for alice and bob so there are multiple players
  if (alice) {
    await game.connect(alice).purchaseOrderFor(
      alice.address,
      200,
      0,
      ZERO_BYTES32,
      0,
      false,
      { value: costFor(200) }
    );
    console.log(`  Alice (${alice.address}) purchased tickets.`);
  }

  if (bob) {
    await game.connect(bob).purchaseOrderFor(
      bob.address,
      100,
      0,
      ZERO_BYTES32,
      0,
      false,
      { value: costFor(100) }
    );
    console.log(`  Bob (${bob.address}) purchased tickets.`);
  }

  // Advance one game-day. daily preparation is eligible once the wall
  // clock crosses the JACKPOT_RESET_TIME day boundary, so warp +1 day first
  // (one on-chain game-day is hard-coded to 86400s). The whole advance/VRF
  // dance is best-effort: a hiccup here must NOT block the artifact export,
  // since the agent only needs the deployed addresses + ABIs and its own
  // dev-driver drives day progression. Failures are warned, not fatal.
  try {
    await hre.network.provider.send("evm_increaseTime", [86400]);
    await hre.network.provider.send("evm_mine", []);

    await game.connect(deployer).mineRun(0, { gasLimit: 12_000_000 });
    console.log("  VRF request issued (mineRun).");

    // Fulfill VRF with the mock (honest seed word).
    const requestId = await mockVRF.lastRequestId();
    await mockVRF.fulfillRandomWords(requestId, 98765432101234567890n);
    console.log(`  VRF fulfilled (requestId=${requestId}).`);

    // Drain tickets until RNG unlocks.
    let drainCount = 0;
    for (let i = 0; i < 30; i++) {
      if (!(await game.rngLocked())) break;
      await game.connect(deployer).mineRun(0, { gasLimit: 12_000_000 });
      drainCount++;
    }
    console.log(`  Ticket processing drained (${drainCount} advance calls).`);

    const currentLevel = await game.currentLvl();
    console.log(`  Current game level: ${currentLevel}`);
  } catch (seedErr) {
    console.log(
      `  WARN: seeding advance/VRF step skipped (${seedErr.shortMessage || seedErr.message}); ` +
        `exporting artifacts anyway — the dev-driver will drive day progression.`
    );
  }
  console.log("");

  console.log("Phase 6: Writing deployment manifest + ABIs...");

  const deploymentsDir = resolve(__dirname, "../deployments");
  mkdirSync(deploymentsDir, { recursive: true });

  // Write addresses manifest
  const manifest = {
    network: "localhost",
    chainId: 31337,
    deployer: deployer.address,
    timestamp: block.timestamp,
    deployDayBoundary,
    signers: {
      deployer: deployer.address,
      alice: alice?.address,
      bob: bob?.address,
    },
    contracts: Object.fromEntries(deployedAddrs),
    mocks,
  };

  const manifestPath = resolve(deploymentsDir, "localhost.json");
  writeFileSync(manifestPath, JSON.stringify(manifest, null, 2));
  console.log(`  Manifest: ${manifestPath}`);

  // Write ABI files
  const abisDir = resolve(deploymentsDir, "localhost-abis");
  mkdirSync(abisDir, { recursive: true });

  // Protocol contract ABIs
  const allContracts = new Set(["DegenerusQuests", "DegenerusAffiliate"]);
  for (const name of Object.values(KEY_TO_CONTRACT)) {
    allContracts.add(name);
  }
  // Mock contract ABIs
  for (const name of [
    "MockVRFCoordinator",
    "MockStETH",
  ]) {
    allContracts.add(name);
  }

  for (const name of allContracts) {
    const artifact = await hre.artifacts.readArtifact(name);
    const abiPath = resolve(abisDir, `${name}.json`);
    writeFileSync(abiPath, JSON.stringify(artifact.abi, null, 2));
  }
  console.log(`  ABIs: ${abisDir}/ (${allContracts.size} files)`);
  console.log("");

  console.log("=".repeat(70));
  console.log("  Deployment complete!");
  console.log("");
  console.log("  Key addresses:");
  console.log(`    Game:     ${deployedAddrs.get("GAME")}`);
  console.log(`    Coin:     ${deployedAddrs.get("COIN")}`);
  console.log(`    Coinflip: ${deployedAddrs.get("COINFLIP")}`);
  console.log(`    Vault:    ${deployedAddrs.get("VAULT")}`);
  console.log(`    SDGNRS:   ${deployedAddrs.get("SDGNRS")}`);
  console.log(`    DGNRS:    ${deployedAddrs.get("DGNRS")}`);
  console.log(`    Admin:    ${deployedAddrs.get("ADMIN")}`);
  console.log(`    MockVRF:  ${mocks.VRF_COORDINATOR}`);
  console.log("");
  console.log("  Frontend: point at http://127.0.0.1:8545 (chainId 31337)");
  console.log(`  Addresses: ${manifestPath}`);
  console.log(`  ABIs:      ${abisDir}/`);
  console.log("=".repeat(70));
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
