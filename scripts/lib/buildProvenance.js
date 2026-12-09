import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync, realpathSync } from "node:fs";
import { dirname, resolve } from "node:path";

// Which source a deployment was built from: git state, compiler settings and file hashes.
// Used by scripts/deploy.js (to record it) and scripts/verify-deployment.js (to check it).

/** The one tracked file a deployment is allowed to leave modified. */
export const PATCHED_FILE = "contracts/ContractAddresses.sol";

export function sha256Hex(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

export function sha256File(path) {
  return sha256Hex(readFileSync(path));
}

function git(root, args) {
  return execFileSync("git", args, { cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
}

/**
 * Parse `git status --porcelain=v1 -z --untracked-files=all`. Renames carry a second path.
 * @returns {{status: string, path: string}[]}
 */
export function parsePorcelain(output) {
  const parts = output.split("\0");
  const entries = [];
  for (let i = 0; i < parts.length; i++) {
    const field = parts[i];
    if (field === "") continue;
    if (field.length < 4 || field[2] !== " ") throw new Error(`Unrecognised git status entry: ${JSON.stringify(field)}`);
    const status = field.slice(0, 2);
    entries.push({ status, path: field.slice(3) });
    if (status[0] === "R" || status[0] === "C") i++; // original path of a rename or copy
  }
  return entries;
}

/** Entries that make the tree differ from HEAD other than the patched ContractAddresses.sol. */
export function dirtyEntries(entries) {
  return entries.filter((entry) => !(entry.path === PATCHED_FILE && entry.status.trim() === "M"));
}

/**
 * @returns {{available: boolean, commit?: string, entries?: object[], dirty?: object[], reason?: string}}
 */
export function gitState(root) {
  try {
    const top = git(root, ["rev-parse", "--show-toplevel"]).trim();
    if (realpathSync(top) !== realpathSync(root)) throw new Error("the project root is not a git repository root");
    const commit = git(root, ["rev-parse", "HEAD"]).trim();
    const entries = parsePorcelain(git(root, ["status", "--porcelain=v1", "-z", "--untracked-files=all"]));
    return { available: true, top, commit, entries, dirty: dirtyEntries(entries) };
  } catch (error) {
    return { available: false, reason: String(error.stderr || error.message).trim().split("\n")[0] };
  }
}

/** Commit a ref (tag, branch or hash) resolves to, or throws. */
export function resolveRef(root, ref) {
  return git(root, ["rev-parse", "--verify", `${ref}^{commit}`]).trim();
}

/** Content of a tracked file at HEAD. */
export function headBlob(root, path) {
  return execFileSync("git", ["show", `HEAD:${path}`], { cwd: root, stdio: ["ignore", "pipe", "pipe"], maxBuffer: 64 << 20 });
}

/** Text with every URL replaced, so an RPC URL that carries a key is never printed. */
export function sanitize(text) {
  return String(text).replace(/[a-z][a-z0-9+.-]*:\/\/\S+/gi, "<url>");
}

/**
 * A local development chain is chain id 31337 (Hardhat, Anvil). The network name is not used: a
 * network called "localhost" may be a node of a real chain.
 */
export function isLocalNetwork(chainId) {
  return BigInt(chainId) === 31337n;
}

/**
 * The artifact of a contract together with the solc build-info it came from. Build-info files
 * are large; pass one `cache` Map across calls so each is parsed once.
 */
export async function loadBuild(artifacts, contractName, cache = new Map()) {
  const artifact = await artifacts.readArtifact(contractName);
  const fqn = `${artifact.sourceName}:${artifact.contractName}`;
  const dbgPath = artifacts.formArtifactPathFromFullyQualifiedName(fqn).replace(/\.json$/, ".dbg.json");
  const dbg = JSON.parse(readFileSync(dbgPath, "utf8"));
  const buildPath = resolve(dirname(dbgPath), dbg.buildInfo);
  let build = cache.get(buildPath);
  if (!build) {
    build = JSON.parse(readFileSync(buildPath, "utf8"));
    cache.set(buildPath, build);
  }
  return { artifact, build, buildPath };
}

/** Compiler version and settings of one solc build. */
export function describeBuild(build) {
  const settings = build.input.settings;
  return {
    solcVersion: build.solcVersion,
    solcLongVersion: build.solcLongVersion,
    viaIR: settings.viaIR === true,
    evmVersion: settings.evmVersion ?? null,
    optimizer: { enabled: settings.optimizer?.enabled === true, runs: settings.optimizer?.runs ?? null },
  };
}
