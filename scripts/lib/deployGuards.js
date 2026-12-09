import { computeDeployDayBoundary, JACKPOT_RESET_TIME } from "./predictAddresses.js";
import { gitState, isLocalNetwork, sanitize } from "./buildProvenance.js";
import { comparePinnedExternals } from "./knownExternals.js";

// Pre-flight guards and helpers of scripts/deploy.js. Every guard that throws runs before the
// first transaction, with a message that names the problem and the way out; none changes what a
// correct deployment produces.

/**
 * A deployment to a non-local chain (any chain id but 31337) must come from a clean checkout of a
 * commit. ALLOW_DIRTY_DEPLOY=1 overrides; the override is printed and recorded.
 * @returns {{local: boolean, git: object, overridden: boolean}}
 */
export function assertDeployTree({ root, networkName, chainId, env }) {
  const local = isLocalNetwork(chainId);
  const git = gitState(root);
  if (local) return { local, git, overridden: false };
  const clean = git.available && git.dirty.length === 0;
  if (clean) return { local, git, overridden: false };
  if (env.ALLOW_DIRTY_DEPLOY === "1") {
    console.log("WARNING: ALLOW_DIRTY_DEPLOY=1, deploying from a tree that is not a clean commit.");
    return { local, git, overridden: true };
  }
  const why = !git.available
    ? `git state unavailable (${git.reason})`
    : `uncommitted changes: ${git.dirty.slice(0, 10).map((e) => `${e.status.trim() || "?"} ${e.path}`).join(", ")}` +
      (git.dirty.length > 10 ? `, and ${git.dirty.length - 10} more` : "");
  throw new Error(
    `Refusing to deploy to ${networkName} (chain ${chainId}) from a tree that is not a clean commit: ${why}. ` +
      `Commit or stash, check out the audited tag, or set ALLOW_DIRTY_DEPLOY=1 to override.`
  );
}

/**
 * STETH_TOKEN and VRF_COORDINATOR must hold code; on a chain with pinned addresses they must
 * equal them (and the key hash must be a pinned lane). Unknown chains are reported, not blocked.
 */
export async function assertExternals({ provider, chainId, external, vrfKeyHash }) {
  for (const key of ["STETH_TOKEN", "VRF_COORDINATOR"]) {
    const code = await provider.getCode(external[key]);
    if (code === "0x") throw new Error(`${key} ${external[key]} has no code on chain ${chainId}`);
  }
  const pinned = comparePinnedExternals(chainId, { ...external, VRF_KEY_HASH: vrfKeyHash });
  if (pinned.problems.length > 0) {
    throw new Error(`External addresses differ from the pinned ${pinned.name} set:\n  ${pinned.problems.join("\n  ")}`);
  }
  console.log(
    pinned.known
      ? `External addresses match the pinned ${pinned.name} set.`
      : `Chain ${chainId} has no pinned external addresses; STETH_TOKEN and VRF_COORDINATOR hold code but are not checked against a list.`
  );
}

/** Seconds from `timestamp` to the next 22:57 UTC day boundary. */
export function secondsToNextBoundary(timestamp) {
  const next = (BigInt(computeDeployDayBoundary(timestamp)) + 1n) * 86400n + JACKPOT_RESET_TIME;
  return Number(next - BigInt(timestamp));
}

/**
 * Default margin before the next 22:57 UTC boundary. From the moment the Game is created until
 * sDGNRS is, a crossing makes the Vault or sDGNRS constructor revert and ends the deployment
 * (see deployDayOffset). In the eip170 profile that span is 8 CREATEs (Game through sDGNRS)
 * after 18 others; the whole deployment is about 50 transactions (37 CREATEs, the subscription funding,
 * the genesis call and the Icons32Data uploads), each sent after the previous one is mined. 1800 s
 * is 150 slots of 12 s: three blocks for each transaction, with room to spare.
 */
export const DEFAULT_BOUNDARY_MARGIN_SECONDS = 1800;

/** DEPLOY_DAY_MARGIN_SECONDS: unset means the default; anything but whole seconds is refused. */
export function boundaryMarginSeconds(value) {
  if (value === undefined || value === "") return DEFAULT_BOUNDARY_MARGIN_SECONDS;
  if (!/^\d+$/.test(value)) throw new Error(`DEPLOY_DAY_MARGIN_SECONDS must be a whole number of seconds, got ${JSON.stringify(value)}`);
  return Number(value);
}

/**
 * Pre-flight only (deploy.js checks before patching and again after compiling, both before its
 * first transaction): do not start within `marginSeconds` of the next boundary.
 */
export function assertBoundaryMargin(timestamp, marginSeconds) {
  const left = secondsToNextBoundary(timestamp);
  if (left < marginSeconds) {
    throw new Error(
      `The next day boundary (22:57 UTC) is ${left}s away, under the ${marginSeconds}s margin. ` +
        `Start after the boundary, or set DEPLOY_DAY_MARGIN_SECONDS.`
    );
  }
  return left;
}

/**
 * Days between DEPLOY_DAY_BOUNDARY and the day of a deployment block: 0 normally, 1 when the
 * deployment crossed one 22:57 UTC boundary.
 *
 * test/deploy/DeployDayCrossing.test.js places the crossing before each CREATE. Once the Game
 * exists, a daily request is due from the boundary on (DegenerusGameStorage._dailyRequestDue), and
 * the Vault and sDGNRS constructors subscribe to AFKing, which reverts RngLocked while one is due
 * (GameAfkingModule.subscribe): a crossing after the Game is created and before sDGNRS is created
 * ends the deployment there. A deployment that completes after a crossing anywhere else plays
 * exactly like one that did not cross, one calendar day later when the Game itself was created
 * after the boundary; deploy.js reports such a crossing.
 */
export function deployDayOffset(constant, blockTimestamp) {
  return computeDeployDayBoundary(blockTimestamp) - constant;
}

/** EIP-7825 per-transaction gas cap. */
export const TX_GAS_CAP = 16_777_216n;

/**
 * Gas limit of the genesis initProtocolDeity call: the estimate plus 20%, kept at or below the
 * EIP-7825 per-transaction cap (2^24) when the estimate fits under it, above it only where the
 * network returns a larger estimate (Glamsterdam's state-gas reservoir). An estimate that fails
 * (an estimator that probes above the cap rejects itself) falls back to the cap with a warning:
 * the call uses about 5.8M gas (test/gas/DeityGenesisBatchGas.t.sol), the test fixture sends it
 * with the cap, and unused gas is refunded.
 */
export async function genesisGasLimit(game, log = console.log) {
  let estimate;
  try {
    estimate = await game.initProtocolDeity.estimateGas();
  } catch (error) {
    log(`WARNING: initProtocolDeity gas estimate failed (${sanitize(error.shortMessage ?? error.message)}); ` +
      `sending it with the per-transaction cap ${TX_GAS_CAP}.`);
    return TX_GAS_CAP;
  }
  const limit = (estimate * 12n) / 10n;
  return estimate <= TX_GAS_CAP && limit > TX_GAS_CAP ? TX_GAS_CAP : limit;
}
