import { aliasOwners } from "./deploymentManifest.js";
import { PATCHED_EXTERNAL_ADDRESSES, PATCHED_SCALARS } from "./patchContractAddresses.js";

// Compare a deployment's archived ContractAddresses.sol with the checked-in one.
//
// The deploy pipeline may change exactly the values of the constants enumerated in
// patchContractAddresses.js. Both files are normalised by replacing each such value with a
// placeholder; the remaining text must be byte-identical. Any other differing line is a failure.

/** Constants the deploy pipeline may patch for a deployment profile: [{name, kind, pattern}]. */
export function patchableConstants(rows) {
  const addressNames = [...aliasOwners(rows).keys(), ...PATCHED_EXTERNAL_ADDRESSES];
  if (new Set(addressNames).size !== addressNames.length) throw new Error("Duplicate patchable address constant");
  return [
    ...addressNames.map((name) => ({ name, kind: "address", type: "address", pattern: "address\\(0x?[0-9a-fA-F]*\\)" })),
    ...PATCHED_SCALARS.map(({ type, name, pattern }) => ({ name, kind: "scalar", type, pattern })),
  ];
}

function constantRegex({ name, type, pattern }) {
  return new RegExp(`(${type} internal constant ${name} =\\s*)(${pattern});`, "g");
}

/**
 * Replace every patchable value by a placeholder.
 * @returns {{text: string, values: Map<string, string>}} values keep the literal as written
 */
export function normalizeContractAddresses(src, rows) {
  const values = new Map();
  let text = src;
  for (const constant of patchableConstants(rows)) {
    const regex = constantRegex(constant);
    const matches = [...text.matchAll(regex)];
    if (matches.length !== 1) {
      throw new Error(`expected exactly one '${constant.name}' constant, found ${matches.length}`);
    }
    let literal = matches[0][2];
    if (constant.kind === "address") literal = literal.replace(/^address\(/, "").replace(/\)$/, "");
    values.set(constant.name, literal);
    text = text.replace(regex, `$1<PATCHED:${constant.name}>;`);
  }
  return { text, values };
}

/**
 * @param {string} archived ContractAddresses.sol saved with the deployment
 * @param {string} checkedIn the repository's copy
 * @returns {{ok: boolean, problems: string[], archivedValues: Map<string, string>,
 *   changed: string[]}} changed lists the patchable constants whose values differ
 */
export function diffContractAddresses(archived, checkedIn, rows) {
  const problems = [];
  let a, b;
  try {
    a = normalizeContractAddresses(archived, rows);
  } catch (error) {
    return { ok: false, problems: [`archived file: ${error.message}`], archivedValues: new Map(), changed: [] };
  }
  try {
    b = normalizeContractAddresses(checkedIn, rows);
  } catch (error) {
    return { ok: false, problems: [`checked-in file: ${error.message}`], archivedValues: a.values, changed: [] };
  }
  if (a.text !== b.text) {
    const left = a.text.split("\n");
    const right = b.text.split("\n");
    const count = Math.max(left.length, right.length);
    for (let i = 0; i < count && problems.length < 10; i++) {
      if (left[i] !== right[i]) {
        problems.push(`line ${i + 1}: archived ${JSON.stringify(left[i])} vs checked-in ${JSON.stringify(right[i])}`);
      }
    }
  }
  const changed = [...a.values.keys()].filter((name) => a.values.get(name).toLowerCase() !== b.values.get(name).toLowerCase());
  return { ok: problems.length === 0, problems, archivedValues: a.values, changed };
}
