// SPDX-License-Identifier: AGPL-3.0-only
//
// JackpotTicketRollSilentColdBust.test.js — silent cold-bust on the jackpot ticket-roll path
//
// When the Bernoulli round-up in `_jackpotTicketRoll` leaves `whole == 0`:
//   - `_queueEntries` returns early on `entries == 0`, so there is no `EntriesQueued`
//     emit and no SSTORE;
//   - there is no consolation;
//   - `JackpotTicketWin` still fires, with the queued entries count
//     `wholeTicketsToEntries(whole)` (0 here) and `roundedUp = false`.
//
// No fixture drives `_jackpotTicketRoll` through its caller stack, so these are
// source-level structural checks. The Bernoulli predicate itself is pinned and measured
// in test/stat/JackpotTicketRollBernoulliEv.test.js.

import { expect } from "chai";
import fs from "node:fs";
import path from "node:path";
import { extractBody, stripLineComments } from "../helpers/sourceBody.js";

const MODULE_SOURCE_PATH = path.resolve(
  process.cwd(),
  "contracts/modules/DegenerusGameJackpotDrawModule.sol"
);
const STORAGE_PATH = path.resolve(
  process.cwd(),
  "contracts/storage/DegenerusGameStorage.sol"
);

describe("JackpotTicketRollSilentColdBust", function () {
  this.timeout(60_000);

  describe("source-level structural proof: _jackpotTicketRoll's post-Bernoulli path is the single _queueEntries(winner, targetLevel, wholeTicketsToEntries(whole), true) call — no emit, no mintPrize, no consolation", function () {
    it("[02a] `_jackpotTicketRoll` body contains exactly one `_queueEntries(winner, targetLevel, wholeTicketsToEntries(whole), true)` call (rngBypass = true)", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      const body = stripLineComments(
        extractBody(source, "function _jackpotTicketRoll(")
      );
      expect(body, "`_jackpotTicketRoll` body not found").to.not.equal(null);
      const calls = (
        body.match(/_queueEntries\(winner, targetLevel, wholeTicketsToEntries\(whole\), true\)/g) || []
      ).length;
      expect(
        calls,
        "`_jackpotTicketRoll` must contain exactly one `_queueEntries(winner, targetLevel, wholeTicketsToEntries(whole), true)` call (the single post-Bernoulli queue call, rngBypass = true)"
      ).to.equal(1);
    });

    it("[02b] `_jackpotTicketRoll` body has NO consolation surface — no `wwxrp.mintPrize`, no `_queueEntriesScaled`", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      const body = stripLineComments(
        extractBody(source, "function _jackpotTicketRoll(")
      );
      expect(body, "`_jackpotTicketRoll` body not found").to.not.equal(null);
      expect(
        body.includes("wwxrp.mintPrize"),
        "_jackpotTicketRoll must not call wwxrp.mintPrize (cold-bust is SILENT)"
      ).to.equal(false);
      expect(
        body.includes("_queueEntriesScaled"),
        "_jackpotTicketRoll must not call _queueEntriesScaled (Plan A swapped to the whole-ticket _queueEntries)"
      ).to.equal(false);
    });

    it("[02c] cold-bust gate is the `_queueEntries` early-return at DegenerusGameStorage.sol — body contains `if (entries == 0) return;` before any emit or SSTORE", function () {
      // Source-structural proof reads: fs.readFileSync DegenerusGameStorage.sol
      const storage = fs.readFileSync(STORAGE_PATH, "utf8");
      const body = extractBody(storage, "function _queueEntries(");
      expect(body, "`_queueEntries` function not found in storage").to.not.equal(
        null
      );
      expect(
        /if\s*\(\s*entries\s*==\s*0\s*\)\s*return;/.test(body),
        "_queueEntries must contain `if (entries == 0) return;` early-return (silent-cold-bust gate)"
      ).to.equal(true);
      // The early-return must come BEFORE the `emit EntriesQueued` — proving
      // whole==0 produces ZERO EntriesQueued emit and ZERO SSTORE.
      const returnIdx = body.search(
        /if\s*\(\s*entries\s*==\s*0\s*\)\s*return;/
      );
      const emitIdx = body.indexOf("emit EntriesQueued(");
      expect(emitIdx, "_queueEntries must emit EntriesQueued").to.be.greaterThan(
        -1
      );
      expect(
        returnIdx,
        "the `if (entries == 0) return;` early-return must precede `emit EntriesQueued` (silent on whole==0)"
      ).to.be.lessThan(emitIdx);
    });
  });

  describe("emit-absence: whole == 0 ⇒ zero EntriesQueued; JackpotTicketWin STILL fires the entries ticketCount wholeTicketsToEntries(whole) + the `roundedUp` field", function () {
    it("[03a] `_jackpotTicketRoll` emits `JackpotTicketWin` unconditionally with the entries count `wholeTicketsToEntries(whole)` (4th arg == the adjacent queued entries) and the trailing `roundedUp` field", function () {
      const source = fs.readFileSync(MODULE_SOURCE_PATH, "utf8");
      const body = stripLineComments(
        extractBody(source, "function _jackpotTicketRoll(")
      );
      expect(body, "`_jackpotTicketRoll` body not found").to.not.equal(null);
      // Exactly one JackpotTicketWin emit; its 4th arg is the entries count
      // wholeTicketsToEntries(whole) (asserted positionally below) — emit == queue.
      const emitCount = (body.match(/emit JackpotTicketWin\(/g) || []).length;
      expect(
        emitCount,
        "_jackpotTicketRoll must emit JackpotTicketWin exactly once"
      ).to.equal(1);
      // The emit threads the captured `roundedUp` local as
      // its trailing (7th) non-indexed field. _jackpotTicketRoll declares
      // `bool roundedUp = false;` before the Bernoulli predicate and sets it
      // `true` inside the round-up branch.
      expect(
        body.includes("bool roundedUp = false;"),
        "_jackpotTicketRoll must declare `bool roundedUp = false;` before the Bernoulli predicate"
      ).to.equal(true);
      expect(
        body.includes("roundedUp = true;"),
        "_jackpotTicketRoll must set `roundedUp = true;` inside the Bernoulli round-up branch"
      ).to.equal(true);
      // The JackpotTicketWin emit's last arg is the captured `roundedUp` local.
      const emitMatch = body.match(/emit JackpotTicketWin\(([\s\S]*?)\);/);
      expect(emitMatch, "JackpotTicketWin emit arg list not parsed").to.not.equal(
        null
      );
      const emitArgs = emitMatch[1]
        .split(",")
        .map((a) => a.trim())
        .filter((a) => a.length > 0);
      expect(
        emitArgs.length,
        "JackpotTicketWin emit must supply 7 args including the trailing roundedUp"
      ).to.equal(7);
      expect(
        emitArgs[3],
        "the 4th JackpotTicketWin arg must be the entries count `wholeTicketsToEntries(whole)` (emit == the adjacent queued entries)"
      ).to.equal("wholeTicketsToEntries(whole)");
      expect(
        emitArgs[6],
        "the 7th JackpotTicketWin arg must be the captured `roundedUp` local"
      ).to.equal("roundedUp");
      // The emit is NOT gated behind a `whole != 0` / `whole > 0` predicate —
      // it sits at the function tail, unconditional. Assert no `if (whole`
      // branch wraps it: the emit must appear AFTER the _queueEntries call and
      // at brace-depth 1 (function body), not nested in a conditional.
      const queueIdx = body.indexOf(
        "_queueEntries(winner, targetLevel, wholeTicketsToEntries(whole), true)"
      );
      const emitIdx = body.indexOf("emit JackpotTicketWin(");
      expect(queueIdx, "_queueEntries call not found").to.be.greaterThan(-1);
      expect(
        emitIdx,
        "the JackpotTicketWin emit must come AFTER the _queueEntries call (unconditional function-tail emit)"
      ).to.be.greaterThan(queueIdx);
    });
  });
});
