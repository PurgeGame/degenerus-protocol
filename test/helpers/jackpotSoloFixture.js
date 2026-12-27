import hre from "hardhat";

// Trait byte: [QQ][CCC][SSS] (quadrant 2 bits, color 3 bits, symbol 3 bits).
function trait(quadrant, color, symbol) {
  return (BigInt(quadrant & 3) << 6n) | (BigInt(color & 7) << 3n) | BigInt(symbol & 7);
}

// One trait per quadrant with the given color tiers and symbol 0.
export function traitsByColors(colors) {
  return [trait(0, colors[0], 0), trait(1, colors[1], 0), trait(2, colors[2], 0), trait(3, colors[3], 0)];
}

// This harness inherits the full production module and adds a pure test entry point.
// Its wrapper can cross EIP-170 even while the production module fits. Install only
// the test runtime at a synthetic address; retain the network's deployment-size
// enforcement for every production contract. The picker needs no constructor state.
export async function jackpotSoloFixture() {
  const address = hre.ethers.toBeHex(0x2610001n, 20);
  const { deployedBytecode } = await hre.artifacts.readArtifact("JackpotSoloTester");
  await hre.network.provider.send("hardhat_setCode", [address, deployedBytecode]);
  return { tester: await hre.ethers.getContractAt("JackpotSoloTester", address) };
}
