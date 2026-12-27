import { expect } from "chai";
import { loadFixture } from "@nomicfoundation/hardhat-toolbox/network-helpers.js";
import {
  deployFullProtocol,
  restoreAddresses,
} from "../helpers/deployFixture.js";
import { ZERO_BYTES32 } from "../helpers/testUtils.js";

/**
 * AccessControl tests – unauthorized caller checks.
 *
 * Calls restricted functions from `alice` (an unaffiliated signer) and verifies
 * that a revert occurs. Where the error name is known and stable it is checked
 * with revertedWithCustomError; otherwise the generic .to.be.reverted is used.
 *
 * Error name mapping (from source files):
 *  DegenerusGame    : OnlyAdmin (admin-gated)
 */
describe("AccessControl", function () {
  after(function () {
    restoreAddresses();
  });

  // ---------------------------------------------------------------------------
  // DegenerusGame
  // ---------------------------------------------------------------------------

  describe("DegenerusGame", function () {
    it("recordMint: entry point removed (mint payment is module-internal)", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      // The former value-bearing self-call entry no longer exists on the Game.
      // selector of recordMint(address,uint256,uint8) — unmatched, no fallback → revert.
      await expect(
        alice.sendTransaction({
          to: await game.getAddress(),
          data: "0x505164fb",
        })
      ).to.be.reverted;
    });
  });

  // ---------------------------------------------------------------------------
  // Cross-contract access checks
  // ---------------------------------------------------------------------------

  describe("cross-contract unauthorized access", function () {
    it("alice cannot call game.updateVrfCoordinatorAndSub (only ADMIN)", async function () {
      const { game, alice } = await loadFixture(deployFullProtocol);

      await expect(
        game.connect(alice).updateVrfCoordinatorAndSub(
          alice.address,
          1n,
          ZERO_BYTES32, 300000
        )
      ).to.be.revertedWithCustomError(game, "OnlyAdmin");
    });
  });
});
