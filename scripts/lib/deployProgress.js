import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { toQuantity } from "ethers";
import { DEPLOY_ORDER } from "./predictAddresses.js";

// The progress file of scripts/deploy.js: what an unfinished launch needs to be finished at the
// addresses it was compiled for. The deployer's nonce and the code on chain decide what is done;
// the file supplies the settings, the starting nonce and the transaction hashes.

/** One file per chain and deployer, next to the deployment records. */
export function progressFile(deploymentsDir, chainId, deployer) {
  return resolve(deploymentsDir, `progress-${chainId}-${deployer.toLowerCase()}.json`);
}

/** Replace the file in one step, so a stop while writing leaves the last complete version. */
export function saveProgress(path, progress) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(`${path}.tmp`, JSON.stringify(progress, null, 2));
  renameSync(`${path}.tmp`, path);
}

/**
 * The progress to resume, or null for a new launch. A plain start with a file present, and a
 * resume without one, are refused.
 */
export function openProgress(path, resume) {
  if (!existsSync(path)) {
    if (resume) throw new Error(`RESUME=1, but this deployer has no unfinished launch on this chain (no ${path})`);
    return null;
  }
  const progress = JSON.parse(readFileSync(path, "utf8"));
  if (progress.finished) {
    throw new Error(`This deployer has finished a launch on this chain (${progress.finished}). To launch again, move ${path} away.`);
  }
  if (!resume) {
    throw new Error(`This deployer has an unfinished launch: run the same command with RESUME=1 to finish it, or move ${path} away to discard it.`);
  }
  return progress;
}

/**
 * How many creations have used their nonce. Each must have left code at its predicted address;
 * one that did not breaks every address after it.
 */
export async function countLanded(provider, predicted, startingNonce, nonce) {
  if (nonce < startingNonce) {
    throw new Error(`The deployer's nonce is ${nonce}, below the starting nonce ${startingNonce}: the RPC is behind, or this is another chain`);
  }
  const used = Math.min(nonce - startingNonce, DEPLOY_ORDER.length);
  for (let i = 0; i < used; i++) {
    const address = predicted.get(DEPLOY_ORDER[i]);
    if (await provider.getCode(address) === "0x") {
      throw new Error(
        `The address chain is broken at [${DEPLOY_ORDER[i]}]: nonce ${startingNonce + i} is used, but ${address} has no code. ` +
          "Another transaction took the nonce, or the creation reverted. If a block explorer shows a contract there, " +
          "the RPC is behind: try again. Otherwise this launch cannot be finished: discard it and start a new one."
      );
    }
  }
  return used;
}

/** The mined transaction `address` sent with `nonce`, found by its nonce in the blocks from `fromBlock`. */
export async function findSentTransaction(provider, address, nonce, fromBlock) {
  let low = fromBlock;
  let high = await provider.getBlockNumber();
  while (low < high) {
    const middle = Math.floor((low + high) / 2);
    if (await provider.getTransactionCount(address, middle) > nonce) high = middle;
    else low = middle + 1;
  }
  const block = await provider.send("eth_getBlockByNumber", [toQuantity(low), true]);
  const found = block?.transactions.find((tx) => tx.from.toLowerCase() === address.toLowerCase() && Number(tx.nonce) === nonce);
  if (!found) throw new Error(`No mined transaction of ${address} with nonce ${nonce} found from block ${fromBlock}`);
  return found;
}

/**
 * Check that the creation at `nonce` carried exactly `data` (creation code and constructor
 * arguments), which fixes the code at its address. `hash` may be missing or replaced.
 * @returns {Promise<string>} the hash of the mined transaction
 */
export async function assertCreated({ provider, address, nonce, hash, data, fromBlock, key }) {
  let tx = hash ? await provider.send("eth_getTransactionByHash", [hash]) : null;
  if (!tx?.blockNumber) tx = await findSentTransaction(provider, address, nonce, fromBlock);
  if (Number(tx.nonce) !== nonce || tx.from.toLowerCase() !== address.toLowerCase() || tx.to
      || tx.input.toLowerCase() !== data.toLowerCase()) {
    throw new Error(`[${key}] on chain was not created from this build and these settings (transaction ${tx.hash})`);
  }
  return tx.hash;
}
