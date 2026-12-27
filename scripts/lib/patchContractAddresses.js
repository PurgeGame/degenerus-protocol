import { vrfNativeConfig } from "./vrfNativeConfig.js";
import { readFileSync, writeFileSync } from "node:fs";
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

  let src = readFileSync(CONTRACT_FILE, "utf8");

  for (const [key, addr] of addressMap) {
    src = replaceAddressConstant(src, key, addr);
  }

  // Optional integrations belong to this build, never to a previous patch.
  const externalAddresses = { ...external };
  externalAddresses.ENS_REVERSE_REGISTRAR ||= "0x0000000000000000000000000000000000000000";
  for (const [key, addr] of Object.entries(externalAddresses)) {
    src = replaceAddressConstant(src, key, addr);
  }

  src = patchScalar(src, "DEPLOY_DAY_BOUNDARY", `${deployDayBoundary}`);

  src = patchScalar(src, "VRF_KEY_HASH", vrfKeyHash);
  const native = vrfNativeConfig(vrfKeyHash);
  src = patchScalar(src, "VRF_LANE_MAX_GAS_PRICE", String(native.laneMaxGasPrice));
  src = patchScalar(src, "VRF_NATIVE_PREMIUM", String(native.premium));
  writeFileSync(CONTRACT_FILE, src, "utf8");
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

// Matches `address(0)` or `address(0x...)`. The exactly-one-match rule also keeps a contract
// from being built against a stale peer address.
function replaceAddressConstant(src, constantName, address) {
  return replaceScalarConstant(src, "address", constantName, "address\\(0x?[0-9a-fA-F]*\\)", `address(${address})`);
}
