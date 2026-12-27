// SPDX-License-Identifier: AGPL-3.0-only
//
// Source guard: `DegenerusGameJackpotDrawModule._jackpotTicketRoll` evolves each roll's entropy word
// as `EntropyLib.hash2(RngTags.JACKPOT_TICKET_ROLL, entropy)` before any path, level or round-up read.

import { expect } from "chai";
import fs from "node:fs";
import path from "node:path";

const MODULE_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameJackpotDrawModule.sol"
);

describe("Ent05KeccakRefactorInvariant — jackpot ticket-roll entropy source guard", function () {
  describe("Drift gate — production `_jackpotTicketRoll` evolves entropy via `EntropyLib.hash2(RngTags.JACKPOT_TICKET_ROLL, entropy)`", function () {
    it("[00a] production source contains the canonical keccak self-mix evolution `entropy = EntropyLib.hash2(RngTags.JACKPOT_TICKET_ROLL, entropy);`", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      expect(
        /entropy\s*=\s*EntropyLib\.hash2\(\s*RngTags\.JACKPOT_TICKET_ROLL\s*,\s*entropy\s*\)\s*;/.test(
          source
        ),
        "production _jackpotTicketRoll must evolve `entropy = EntropyLib.hash2(RngTags.JACKPOT_TICKET_ROLL, entropy);`"
      ).to.equal(true);
    });
  });
});
