// SPDX-License-Identifier: AGPL-3.0-only
// Shared reference math for the statistical specs.

import { keccak256 } from "ethers";

// Deterministic keccak256(seed || counter) stream of uint256 words. The seed (number, bigint or
// 0x-hex string) is widened to 32 bytes.
export function makeRng(seed) {
  const seedHex = "0x" + BigInt.asUintN(256, BigInt(seed)).toString(16).padStart(64, "0");
  let counter = 0n;
  return function next256() {
    const counterHex = counter.toString(16).padStart(64, "0");
    counter++;
    return BigInt(keccak256(seedHex + counterHex));
  };
}

// Wilson-Hilferty normal approximation of a chi-squared statistic with `df` degrees of freedom.
export function wilsonHilfertyZ(chi2, df) {
  const term = Math.cbrt(chi2 / df) - (1 - 2 / (9 * df));
  return term / Math.sqrt(2 / (9 * df));
}
