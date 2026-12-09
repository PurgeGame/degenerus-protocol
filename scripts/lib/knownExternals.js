import { getAddress } from "ethers";
import { ETHEREUM_VRF_KEY } from "./vrfNativeConfig.js";

// Pinned external dependencies per chain id. The values are the ones test/fork/ForkPins.sol reads
// from Ethereum mainnet (test/deploy/KnownExternals.test.js compares them with that file).
// A chain without an entry has no pinned external addresses.
export const KNOWN_EXTERNALS = {
  1: {
    name: "Ethereum mainnet",
    STETH_TOKEN: getAddress("0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84"),
    VRF_COORDINATOR: getAddress("0xD7f86b4b8Cae7D942340FF628F82735b7a20893a"),
    VRF_KEY_HASHES: [ETHEREUM_VRF_KEY],
  },
};

/** Pinned entry for a chain id, or undefined. */
export function knownExternals(chainId) {
  return KNOWN_EXTERNALS[String(chainId)];
}

/**
 * Compare external addresses with the pinned entry of a chain.
 * @param {bigint|number} chainId
 * @param {{STETH_TOKEN: string, VRF_COORDINATOR: string, VRF_KEY_HASH?: string}} actual
 * @returns {{known: boolean, name?: string, problems: string[]}} known=false: nothing is pinned
 */
export function comparePinnedExternals(chainId, actual) {
  const pinned = knownExternals(chainId);
  if (!pinned) return { known: false, problems: [] };
  const problems = [];
  for (const key of ["STETH_TOKEN", "VRF_COORDINATOR"]) {
    if (!actual[key] || actual[key].toLowerCase() !== pinned[key].toLowerCase()) {
      problems.push(`${key} ${actual[key]} differs from the pinned ${pinned.name} address ${pinned[key]}`);
    }
  }
  if (actual.VRF_KEY_HASH !== undefined && !pinned.VRF_KEY_HASHES.includes(actual.VRF_KEY_HASH.toLowerCase())) {
    problems.push(`VRF_KEY_HASH ${actual.VRF_KEY_HASH} is not a pinned ${pinned.name} lane`);
  }
  return { known: true, name: pinned.name, problems };
}
