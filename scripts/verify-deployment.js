// Verify a finished deployment against its deployment record.
//
//   VERIFY_RECORD=deployments/<network>-<stamp> VERIFY_CHAIN_ID=1 \
//     [VERIFY_DEPLOYER=0x..] [VERIFY_VAULT_OWNER=0x..] [VERIFY_EXPECTED_REF=<tag or commit>] \
//     [VERIFY_ALL=1] [VERIFY_ALLOW_DIRTY=1] [VERIFY_ALLOW_MOCKS=1] [VERIFY_ALLOW_UNPINNED=1] \
//     PROFILE=<profile of the record> npx hardhat run scripts/verify-deployment.js --network <network>
//
// What it proves, for the chain the network points at:
//   1. the chain id is the expected one;
//   2. every recorded address (aliases included) is the CREATE address of (deployer, starting
//      nonce + index), and the two Vault-created share tokens sit at the Vault's nonces 1 and 2;
//   3. the archived ContractAddresses.sol differs from the checked-in copy (git HEAD) only in the
//      constants the deploy pipeline patches (scripts/lib/patchContractAddresses.js), and the
//      patched values agree with the record;
//   4. every deployed runtime equals the local Hardhat build of that patched source, with the CBOR
//      metadata trailer stripped (its length must match) and immutable ranges masked (and
//      printed); and (4c) every deployment transaction was sent by the deployer at its nonce and
//      carries the reference creation code, metadata included, followed by canonically encoded
//      constructor arguments, which fixes the constructor and so the immutables;
//   5. the VRF coordinator, subscription id and key hash stored in the Game and the Admin equal the
//      patched constants, the Admin owns the subscription and the Game is its only consumer;
//   6. STETH_TOKEN and VRF_COORDINATOR hold code and, on a chain with a pinned set
//      (scripts/lib/knownExternals.js), equal it;
//   7. the state of a fresh deployment (level, price, supplies, coinflip seeds, deity passes,
//      Icons32Data contents, share tokens) and DEPLOY_DAY_BOUNDARY against the blocks of the
//      first, the Game's and the last deployment (that day or, after one 22:57 UTC crossing,
//      the next);
//   8. ownership: Vault share holder, isVaultOwner, subscription owner.
//
// Reference build. Check 4 compares with Hardhat's artifacts, so for the result to mean "equals the
// audited tag" ALL of this must hold, and the script checks each point itself:
//   - the working tree is a clean checkout of the audited commit: `git status` shows no change
//     besides contracts/ContractAddresses.sol, and `sha256sum -c docs/audit/source-sha256.txt`
//     (equivalently `make check-audit-snapshot`) passes for every file but that one, which is
//     compared by its git HEAD blob. The script refuses to run otherwise, unless
//     VERIFY_ALLOW_DIRTY=1, which skips these tree checks (check 3 still compares with the git
//     HEAD copy and is skipped without one);
//   - the artifacts were built from that tree with the archived ContractAddresses.sol in place of
//     the checked-in one: copy <record>/ContractAddresses.sol over contracts/ContractAddresses.sol,
//     run `PROFILE=<profile> npx hardhat compile --force`, run this script, then restore the file
//     with `git checkout contracts/ContractAddresses.sol`. The script compares every source in the
//     build-info with the working tree (and ContractAddresses.sol with the archived copy) and the
//     compiler settings with hardhat.config.js and the record, and fails on a stale build.
//
// Exit status 0 only when no check failed and, on any chain but 31337, none was skipped.
// VERIFY_ALLOW_MOCKS is accepted only for chain id 31337.
// The state checks of 5 and 7 describe a deployment that no player has touched; run the script
// right after deployment, before the game opens. It never prints an RPC URL or a key.
import hre from "hardhat";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { getAddress } from "ethers";
import { verifyDeployment, sanitize } from "./lib/verifyDeployment.js";

const env = process.env;
const flag = (name) => env[name] === "1";

async function main() {
  if (!env.VERIFY_RECORD) throw new Error("VERIFY_RECORD (record directory or manifest) is not set");
  if (!env.VERIFY_CHAIN_ID) throw new Error("VERIFY_CHAIN_ID (the expected chain id) is not set");
  const options = {
    provider: hre.ethers.provider,
    artifacts: hre.artifacts,
    config: hre.config,
    root: resolve(dirname(fileURLToPath(import.meta.url)), ".."),
    recordPath: env.VERIFY_RECORD,
    expectedChainId: env.VERIFY_CHAIN_ID,
    expectedDeployer: env.VERIFY_DEPLOYER ? getAddress(env.VERIFY_DEPLOYER) : undefined,
    vaultOwner: env.VERIFY_VAULT_OWNER ? getAddress(env.VERIFY_VAULT_OWNER) : undefined,
    expectedRef: env.VERIFY_EXPECTED_REF || undefined,
    all: flag("VERIFY_ALL"),
    allowDirty: flag("VERIFY_ALLOW_DIRTY"),
    allowMocks: flag("VERIFY_ALLOW_MOCKS"),
    allowUnpinned: flag("VERIFY_ALLOW_UNPINNED"),
  };
  console.log(`Verifying ${options.recordPath} on network ${hre.network.name}`);
  const { ok } = await verifyDeployment(options);
  process.exitCode = ok ? 0 : 1;
}

main().catch((error) => {
  console.error(`ERROR: ${sanitize(error.shortMessage ?? error.message)}`);
  process.exitCode = 1;
});
