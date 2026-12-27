import { createHash } from "node:crypto";
import { decodeBytes32String, formatEther, formatUnits } from "ethers";
import { JACKPOT_RESET_TIME } from "./predictAddresses.js";
import { TX_GAS_CAP } from "./deployGuards.js";

// The settings screen of scripts/deploy.js and the code that confirms it.

/** ICONS32_FINALIZE: unset or 0 leaves the icons open to governance, 1 locks them; anything else is refused. */
export function iconsFinalizeOption(value) {
  if (value === undefined || value === "" || value === "0") return false;
  if (value === "1") return true;
  throw new Error(`ICONS32_FINALIZE must be unset, 0 or 1, got ${JSON.stringify(value)}`);
}

/** Refuse a bootstrap entry with a field the script does not read, such as a misspelt one. */
export function assertKnownFields(entry, fields, label) {
  const unknown = Object.keys(entry).filter((field) => !fields.includes(field));
  if (unknown.length > 0) throw new Error(`${label} has unknown field(s) ${unknown.join(", ")}; known: ${fields.join(", ")}`);
}

const canonical = (value) => JSON.stringify(value).toLowerCase();

/** Eight hex digits over every setting, the starting nonce and the deployment day. */
export function settingsCode(settings, startingNonce, deployDayBoundary) {
  return createHash("sha256").update(canonical([settings, startingNonce, deployDayBoundary])).digest("hex").slice(0, 8);
}

/** A resumed launch must have the settings it started with. */
export function assertSameSettings(recorded, current) {
  const changed = Object.keys({ ...recorded, ...current }).filter((key) => canonical(recorded[key] ?? null) !== canonical(current[key] ?? null));
  if (changed.length > 0) {
    throw new Error(
      "The settings differ from the ones this launch started with:" +
        changed.map((key) => `\n  ${key}: started with ${JSON.stringify(recorded[key])}, now ${JSON.stringify(current[key])}`).join("")
    );
  }
}

/** Nothing is sent to a real network before CONFIRM_SETTINGS repeats the code of the screen. */
export function assertConfirmed(code, value) {
  if (value?.trim().toLowerCase() === code) return;
  throw new Error(
    (value ? `CONFIRM_SETTINGS is ${JSON.stringify(value)}, but the code of these settings is ${code}. ` : "") +
      `Nothing was sent. If every line above is right, run the same command with CONFIRM_SETTINGS=${code}`
  );
}

const codeText = (code) => {
  try {
    return decodeBytes32String(code);
  } catch {
    return code; // 32 characters fill the word and leave no terminator
  }
};

/**
 * Every setting on one screen.
 * @param {object} options settings, startingNonce, deployDayBoundary, dirty, secondsLeft,
 *   defaultDeposit, cost (launchCost), balance, resuming
 */
export function settingsScreen({ settings, startingNonce, deployDayBoundary, dirty, secondsLeft, defaultDeposit, cost, balance, resuming = false }) {
  const { external, affiliates, referrals } = settings;
  const deposit = BigInt(settings.nativeVrfSeed);
  const ens = external.ENS_REVERSE_REGISTRAR;
  const dayStart = new Date(Number(BigInt(deployDayBoundary) * 86400n + JACKPOT_RESET_TIME) * 1000).toISOString().slice(0, 16).replace("T", " ");
  const lines = [];
  const row = (name, text) => lines.push(`  ${name.padEnd(18)}${text}`);
  row("Network", `${settings.network} (chain ${settings.chainId})`);
  row("Deployer", `${settings.deployer}, starting nonce ${startingNonce}`);
  row("Profile", settings.profile);
  row("Commit", `${settings.commit ?? "unavailable"}${dirty ? " WITH UNCOMMITTED CHANGES" : ""}`);
  row("Day", `the day that began ${dayStart} UTC; ${Math.floor(secondsLeft / 3600)} h ${Math.floor((secondsLeft % 3600) / 60)} min to the next 22:57 UTC`);
  row("Lido stETH", external.STETH_TOKEN);
  row("Chainlink", `coordinator ${external.VRF_COORDINATOR}`);
  row("", `key hash ${settings.vrfKeyHash}`);
  row("Chainlink deposit", `${formatEther(deposit)} ETH (the default is ${formatEther(defaultDeposit)})`);
  row("Affiliate codes", affiliates.codes.length === 0 ? "none" : String(affiliates.codes.length));
  affiliates.codes.forEach((code, i) => row("", `${codeText(code)}: owner ${affiliates.owners[i]}, kickback ${affiliates.kickbacks[i]}%`));
  row("Referrals", referrals.players.length === 0 ? "none" : String(referrals.players.length));
  referrals.players.forEach((player, i) => row("", `${player} referred by ${codeText(referrals.codes[i])}`));
  row("Icons locked", settings.icons32Finalize ? "YES, for good, after the upload" : "no, governance can change or lock them later");
  row("ENS names", ens ? `yes, through ${ens} (compare it with the ENS documentation)` : "no");
  row("Gas", `about ${cost.gas / 1_000_000n} million${resuming ? " left" : ""}, ${cost.largeTransactions ? "some" : "no"} transactions above ${TX_GAS_CAP}`);
  row("ETH needed", `${formatEther(cost.needed)} = deposit ${formatEther(cost.deposit)} + twice the gas at ${formatUnits(cost.gasPrice, "gwei")} gwei`);
  row("ETH in the wallet", formatEther(balance));
  if (dirty) lines.push("  WARNING: the tree is not a clean commit.");
  if (settings.profile !== "glamsterdam") lines.push(`  WARNING: ${settings.profile} is not the audited profile, glamsterdam.`);
  if (deposit > 2n * defaultDeposit) lines.push(`  WARNING: the Chainlink deposit is ${formatEther(deposit)} ETH, more than twice the default.`);
  if (affiliates.codes.length === 0) lines.push("  WARNING: no affiliate list. Only the built-in codes VAULT, DGNRS and GNRUS are created.");
  if (!ens) lines.push("  WARNING: no ENS registrar. The contracts get no ENS name, and it can only be set at creation.");
  return `${resuming ? "UNFINISHED LAUNCH, RESUMING" : "LAUNCH SETTINGS"}\n${lines.join("\n")}\n`;
}
