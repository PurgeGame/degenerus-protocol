import { readFileSync, writeFileSync } from "node:fs";

// contracts/ContractAddresses.sol as it was when this module loaded. The deploy fixtures patch the
// file, and Mocha loads every test file before running any, so this is the copy the run started
// with. It is put back when the process exits, and whenever a test file asks.
export const addressesFile = new URL("../../contracts/ContractAddresses.sol", import.meta.url).pathname;
export const startSource = readFileSync(addressesFile, "utf8");

export function restoreAddressesFile() {
  if (readFileSync(addressesFile, "utf8") !== startSource) writeFileSync(addressesFile, startSource);
}

process.once("exit", restoreAddressesFile);
