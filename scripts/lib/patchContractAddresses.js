import { vrfNativeConfig } from "./vrfNativeConfig.js";
import { readFileSync, writeFileSync, existsSync, unlinkSync } from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { selectProfile } from "./selectProfile.js";

const __dirname = dirname(fileURLToPath(import.meta.url));

// Everything a deployment may change in ContractAddresses.sol: the protocol address constants
// (every alias of the selected profile), the external addresses below and these scalars.
// scripts/lib/contractAddressesDiff.js compares an archived file with the checked-in one modulo
// exactly this set.
export const PATCHED_EXTERNAL_ADDRESSES = ["STETH_TOKEN", "VRF_COORDINATOR", "CREATOR", "ENS_REVERSE_REGISTRAR"];
export const PATCHED_SCALARS = [
  { type: "uint48", name: "DEPLOY_DAY_BOUNDARY", pattern: "\\d+" },
  { type: "bytes32", name: "VRF_KEY_HASH", pattern: "0x[0-9a-fA-F]+" },
  { type: "uint256", name: "VRF_LANE_MAX_GAS_PRICE", pattern: "\\d+" },
  { type: "uint256", name: "VRF_NATIVE_PREMIUM", pattern: "\\d+" },
];
const scalarSpec = (name) => PATCHED_SCALARS.find((scalar) => scalar.name === name);

const DEFAULT_CONTRACT_FILE = resolve(
  __dirname,
  "../../contracts/ContractAddresses.sol"
);

/**
 * Patch ContractAddresses.sol with concrete addresses before compilation.
 *
 * @param {Map<string, string>} addressMap - Predicted protocol addresses (key → address)
 * @param {object} external - External/config addresses:
 *   { STETH_TOKEN, VRF_COORDINATOR, CREATOR,
 *     ENS_REVERSE_REGISTRAR? }
 *   Omitted optional addresses reset to zero on every build.
 * @param {number} deployDayBoundary - Computed DEPLOY_DAY_BOUNDARY value
 * @param {string} vrfKeyHash - 32-byte VRF key hash (hex string with 0x prefix)
 * @param {string} [contractFilePath] - Optional path to ContractAddresses.sol (for testnet builds)
 */
export function patchContractAddresses(
  addressMap,
  external,
  deployDayBoundary,
  vrfKeyHash,
  contractFilePath
) {
  selectProfile();
  const CONTRACT_FILE = contractFilePath || DEFAULT_CONTRACT_FILE;

  // ContractAddresses.sol is regenerated on demand — predicted addresses are
  // patched in before every build/deploy — so there is no canonical state to
  // snapshot. We deliberately do NOT back it up: a leftover .bak could only
  // resurrect a stale/removed constant on restore.
  let src = readFileSync(CONTRACT_FILE, "utf8");

  // Patch address constants from predicted map
  for (const [key, addr] of addressMap) {
    src = replaceAddressConstant(src, key, addr);
  }

  // Optional integrations belong to this build, never to a previous patch.
  const externalAddresses = { ...external };
  for (const key of ["ENS_REVERSE_REGISTRAR"]) { // the optional member of PATCHED_EXTERNAL_ADDRESSES
    externalAddresses[key] ||= "0x0000000000000000000000000000000000000000";
  }
  for (const [key, addr] of Object.entries(externalAddresses)) {
    if (key === "VRF_KEY_HASH") continue; // handled separately
    if (addr) {
      src = replaceAddressConstant(src, key, addr);
    }
  }

  // Patch DEPLOY_DAY_BOUNDARY
  src = patchScalar(src, "DEPLOY_DAY_BOUNDARY", `${deployDayBoundary}`);

  // Patch VRF_KEY_HASH
  if (vrfKeyHash) {
    src = patchScalar(src, "VRF_KEY_HASH", vrfKeyHash);
  }

  const effectiveKeyHash = vrfKeyHash || src.match(/bytes32 internal constant VRF_KEY_HASH =\s*(0x[0-9a-fA-F]+);/)[1];
  const native = vrfNativeConfig(effectiveKeyHash);
  src = patchScalar(src, "VRF_LANE_MAX_GAS_PRICE", String(native.laneMaxGasPrice));
  src = patchScalar(src, "VRF_NATIVE_PREMIUM", String(native.premium));
  writeFileSync(CONTRACT_FILE, src, "utf8");
}

/**
 * Purge any stale ContractAddresses.sol.bak left by older tooling. Backups are
 * no longer created; this only deletes a leftover so it can't resurrect a
 * removed constant. Safe to call when no .bak exists.
 * @param {string} [contractFilePath] - Optional path (must match the one used in patch)
 */
export function cleanupBackup(contractFilePath) {
  const CONTRACT_FILE = contractFilePath || DEFAULT_CONTRACT_FILE;
  const BACKUP_FILE = CONTRACT_FILE + ".bak";
  if (existsSync(BACKUP_FILE)) {
    unlinkSync(BACKUP_FILE);
  }
}

// --- Internal ---

function patchScalar(src, name, value) {
  const { type, pattern } = scalarSpec(name);
  return replaceScalarConstant(src, type, name, pattern, value);
}

function replaceScalarConstant(src, typeName, constantName, valuePattern, value) {
  // The `=` may be followed by whitespace including a newline/indent when the
  // declaration wraps (prettier splits `bytes32 ... VRF_KEY_HASH =` across two
  // lines), so match any whitespace between `=` and the value literal.
  const regex = new RegExp(
    `(${typeName} internal constant ${constantName} =\\s*)${valuePattern};`,
    "g"
  );
  // Assert exactly one match: a renamed/removed constant or a format change would
  // otherwise silently no-op and deploy the checked-in placeholder value.
  const matches = src.match(regex);
  if (!matches || matches.length !== 1) {
    throw new Error(
      `patchContractAddresses: expected exactly one '${constantName}' constant, ` +
        `found ${matches ? matches.length : 0} — refusing to patch (renamed/removed constant ` +
        `or format drift in ContractAddresses.sol).`
    );
  }
  return src.replace(regex, `$1${value};`);
}

function replaceAddressConstant(src, constantName, address) {
  // Match: address internal constant NAME = address(0);
  //   or:  address internal constant NAME = address(0x...);
  //   or:  address internal constant NAME =\n        address(0x...);
  //
  // The `=` may be followed by whitespace including newlines/indent when the
  // declaration spans two lines. Match any whitespace between `=` and the
  // `address(...)` literal so both single-line and multi-line formats work.
  const regex = new RegExp(
    `(address internal constant ${constantName} =\\s*)address\\(0x?[0-9a-fA-F]*\\);`,
    "g"
  );
  // Assert exactly one match: a renamed/removed constant or a format change would
  // otherwise silently no-op, deploying a contract wired to a stale peer address.
  const matches = src.match(regex);
  if (!matches || matches.length !== 1) {
    throw new Error(
      `patchContractAddresses: expected exactly one '${constantName}' address constant, ` +
        `found ${matches ? matches.length : 0} — refusing to patch (renamed/removed constant ` +
        `or format drift in ContractAddresses.sol).`
    );
  }
  return src.replace(regex, `$1address(${address});`);
}
