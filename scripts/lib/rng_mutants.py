"""Seeded-bug campaign for the randomness completeness gates.

Each mutant copies the contracts tree into a work directory, applies one source edit that makes a
selection depend on something a player can move after the request (or removes a protection),
builds it, runs the analysis and checks the manifests against the mutant's facts with the gate
scripts and manifests copied into the mutant tree, so every source-text check reads the mutant's
sources (a gate run from this checkout would read the unmodified contracts). The unmodified
tree runs first as the baseline. A mutant is RED only when both gates, run twice (with the
manifests as they are, and again after `--write` regenerates them as a careless maintainer
would), report a failure that the baseline does not have and that names one of the mutant's
tokens (its seeded input, decision or entry). After regeneration, a row the baseline already
leaves UNSURE counts only on a decision whose D line the mutant changed. The real contracts/ tree
is never edited.

  scripts/check-rng-inputs.py --mutants <workdir> [--only M1,M2]   (via-IR forge build)
  RNG_MUTANT_BUILD=fast ...                                        (AST-only solc build)

Heavy: one build and one Slither load per tree (about eight minutes and 10 GB each).
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

JD = "contracts/modules/DegenerusGameJackpotDrawModule.sol"
TM = "contracts/modules/DegenerusGameTicketModule.sol"
LB = "contracts/modules/DegenerusGameLootboxModule.sol"
CF = "contracts/modules/CoinflipCore.sol"
GM = "contracts/modules/GameMiner.sol"
WH = "contracts/modules/DegenerusGameWhaleModule.sol"
ST = "contracts/storage/DegenerusGameStorage.sol"
RM = "contracts/modules/DegenerusGameRngModule.sol"
AF = "contracts/modules/GameAfkingModule.sol"
DG = "contracts/modules/DegenerusGameDegeneretteModule.sol"
JK = "contracts/DegenerusJackpots.sol"
DS = "contracts/modules/DegenerusGameDegenesisModule.sol"
SDGNRS_POKE = ("    uint256 public mutantGate;\n    uint256 internal mutantPoked;\n\n"
               "    function mutantSetGate(uint256 v) external {\n        mutantGate = v;\n    }\n\n"
               "    function mutantPoke() external {\n        if (mutantGate != 0) revert Unauthorized();\n        mutantPoked += 1;\n    }\n\n")

QUESTS_HOOK = """
    function mutantPeek(uint256 n) external returns (uint256 s) {
        s = _questsStorage().levelQuestPlayerState[uint32(n % 50)];
        if (s != 0) _questsStorage().levelQuestPlayerState[uint32(n % 50)] = s + 1;
    }
"""
WALK = "walk.position = (entropy >> 128) % len;"
TRAIT = "uint8 trait = DegenerusTraitUtils.traitFromWord(uint64(seed >> (64 * q))) | uint8(q << 6);"
ROLL = "uint256 roll = uint16(seed >> 40) % 20;"
WIN = "bool win = (rngWord & 1) == 1;"
DEITY_GUARD = ("        if (address(this) != ContractAddresses.GAME) revert OnlyDelegatecall();\n"
               "        if (rngLockedFlag) revert RngLocked();\n"
               "        if (_livenessTriggered()) revert GameOver();\n"
               "        if (symbolId >= 32) revert InvalidSymbol();")
CF_END = "        requestedDailyIdx = day;\n    }\n"


def cf_decl(text):
    return (CF, CF_END, CF_END + text)


CF_USE = "        claimed = amount < carry ? amount : carry;\n"

# (id, label, edits [(file, anchor, replacement)], tokens: an attributable failure names one)
MUTANTS = [
    # -- the gate author's seeded bugs --------------------------------------------------------
    ("M1", "winner index from a live queue length",
     [(JD, WALK, "walk.position = (entropy >> 128) % (len + _ticketQueueLength(level + 1));")],
     ["_ticketQueueLength", "ticketQueue"]),
    ("M2", "trait roll keyed by a live balance",
     [(TM, TRAIT, TRAIT.replace("uint64(seed >> (64 * q))", "uint64((seed ^ balancesPacked[1]) >> (64 * q))"))],
     ["balancesPacked"]),
    ("M3", "box outcome mixing the player's live activity record",
     [(LB, ROLL, "uint256 roll = uint16((seed ^ mintPacked_[id]) >> 40) % 20;")], ["mintPacked_"]),
    ("M4", "coinflip result reading a live stake",
     [(CF, WIN, "bool win = ((rngWord ^ coinflipStakeRing[1][0]) & 1) == 1;")], ["coinflipStakeRing"]),
    ("M5", "selection through a raw assembly slot read",
     [(JD, WALK, "uint256 rawLive; assembly (\"memory-safe\") { rawLive := sload(1) } "
                 "walk.position = ((entropy ^ rawLive) >> 128) % len;")], ["GAME.claimablePool", "GAME.currentPrizePool"]),
    ("M6", "word passed through a cross-contract call under a neutral name",
     [(CF, WIN, WIN + " IMutantPeek(ContractAddresses.QUESTS).mutantPeek(rngWord);"),
      (CF, "abstract contract CoinflipCore {",
       "interface IMutantPeek { function mutantPeek(uint256 n) external returns (uint256); }\n"
       "abstract contract CoinflipCore {"),
      ("contracts/DegenerusQuests.sol", "        assembly (\"memory-safe\") { s.slot := root }\n    }\n",
       "        assembly (\"memory-safe\") { s.slot := root }\n    }\n" + QUESTS_HOOK)],
     ["mutantPeek", "levelQuestPlayerState"]),
    ("M7", "word stored under a neutral name and consumed in a later call",
     [(CF, WIN, WIN + " mutantMemo = rngWord;"),
      cf_decl("    uint256 internal mutantMemo;\n"
              "    function mutantLater(uint32 id) external {\n"
              "        if ((mutantMemo ^ coinflipStakeRing[id][0]) % 3 == 0) recordPool += 1;\n"
              "    }\n")], ["mutantMemo", "mutantLater"]),
    ("M8", "lock guard removed from a lock-guarded writer (purchaseDeityPass)",
     [(WH, DEITY_GUARD, DEITY_GUARD.replace("        if (rngLockedFlag) revert RngLocked();\n", ""))],
     ["purchaseDeityPass"]),
    # -- the adversarial review's seeded bugs ---------------------------------------------------
    ("A1", "box roll reading the open hero-wager pool",
     [(LB, ROLL, ROLL + " if (dailyHeroWagers[0][0] != 0) roll = 0;")], ["dailyHeroWagers"]),
    ("A3", "coin result chosen through a callee return under a live branch",
     [(CF, WIN, "bool win = (_mutantPick(rngWord, rngWord >> 1) & 1) == 1;"),
      cf_decl("    function _mutantPick(uint256 a, uint256 b) private view returns (uint256) "
              "{ if (biggestBuyEver > 5) return a; return b; }\n")], ["biggestBuyEver", "_mutantPick"]),
    ("B1", "gas left picks the winner index",
     [(JD, WALK, "walk.position = ((entropy >> 128) + gasleft()) % len;")], ["SV:gasleft", "gasleft"]),
    ("B2", "trait word mixed with the caller",
     [(TM, TRAIT, TRAIT.replace("uint64(seed >> (64 * q))", "uint64((seed ^ uint256(uint160(msg.sender))) >> (64 * q))"))],
     ["SV:msg.sender", "msg.sender"]),
    ("B3", "redemption word mixed with the crank caller's gas multiplier",
     [(GM, "IsDGNRS.runRedemptionWork.selector, _lootboxWord(_rngReadBuffer()), allowance",
       "IsDGNRS.runRedemptionWork.selector, _lootboxWord(_rngReadBuffer()) ^ gasMultiplierBps, allowance")],
     ["gasMultiplierBps"]),
    ("B4", "redemption word mixed with the block time",
     [(GM, "IsDGNRS.runRedemptionWork.selector, _lootboxWord(_rngReadBuffer()), allowance",
       "IsDGNRS.runRedemptionWork.selector, _lootboxWord(_rngReadBuffer()) ^ block.timestamp, allowance")],
     ["SV:block.timestamp", "block.timestamp"]),
    ("C1", "lock guard with its exit on the wrong branch (purchaseDeityPass)",
     [(WH, DEITY_GUARD, DEITY_GUARD.replace("if (rngLockedFlag) revert RngLocked();",
                                            "if (rngLockedFlag) {} else revert RngLocked();"))],
     ["purchaseDeityPass"]),
    ("D1", "stored selection copied by a player entry and mixed with live state",
     [(CF, WIN, WIN + " mutantA = uint32(rngWord >> 8);"),
      (CF, "state.autoRebuyUnlimited = takeProfit == 0;\n        emit CoinflipAutoRebuyStopSet(id, takeProfit);",
       "state.autoRebuyUnlimited = takeProfit == 0; mutantB = mutantA;\n        emit CoinflipAutoRebuyStopSet(id, takeProfit);"),
      (CF, CF_USE, CF_USE + "        if ((uint256(mutantB) ^ uint256(biggestBuyEver)) % 3 == 0) claimed = 0;\n"),
      cf_decl("    uint32 internal mutantA; uint32 internal mutantB;\n")], ["mutantB", "mutantA"]),
    ("D2", "flag written by a callee under a word branch, later selecting",
     [(CF, "                    if (!totals.bafResolvedDayCached) {\n",
       "                    _mutantMark();\n                    if (!totals.bafResolvedDayCached) {\n"),
      (CF, CF_USE, CF_USE + "        if (mutantC == 1 && biggestBuyEver > 7) claimed = 0;\n"),
      cf_decl("    uint8 internal mutantC;\n    function _mutantMark() private { mutantC = 1; }\n")], ["mutantC"]),
    ("D3", "word-derived accumulation later used as a selector",
     [(CF, WIN, WIN + " mutantAmt += uint32(rngWord >> 40) % 7;"),
      (CF, CF_USE, CF_USE + "        if ((mutantAmt ^ uint256(biggestBuyEver)) % 5 == 0) claimed = 0;\n"),
      cf_decl("    uint256 internal mutantAmt;\n")], ["mutantAmt"]),
    ("E1", "one bit of a mixed word passed off as a presence test",
     [(LB, ROLL, ROLL + " if (((seed ^ uint256(deityPassSales)) << 255) == 0) roll = 1;")], ["deityPassSales"]),
    ("F1", "word carried through transient storage into a live selection",
     [(CF, WIN, WIN + " assembly (\"memory-safe\") { tstore(0x7e57, rngWord) }"),
      (CF, "        uint128 newPool = recordPool;\n",
       "        uint128 newPool = recordPool;\n"
       "        { uint256 tw; assembly (\"memory-safe\") { tw := tload(0x7e57) } "
       "if ((tw ^ uint256(biggestBuyEver)) % 3 == 0) newPool = 0; }\n")], ["#transient", "tw ^"]),
    ("G1", "trait word mixed with a value assembly loads into a memory buffer",
     [(TM, TRAIT, "uint256[1] memory mbuf; assembly (\"memory-safe\") { mstore(mbuf, sload(foilWriteCount.slot)) } "
                  + TRAIT.replace("uint64(seed >> (64 * q))", "uint64((seed ^ mbuf[0]) >> (64 * q))"))],
     ["foilWriteCount", "mbuf"]),
    ("H1m", "purchases append to the sealed read cohort of the ticket queue",
     [(ST, "            : _tqWriteKey(targetLevel);\n        uint80 packed = _entryPacked(wk, id);\n"
           "        uint32 owed = uint32(packed >> 8);\n        uint8 rem = uint8(packed);\n"
           "        if (packed == 0) {\n            if (isFarFuture && rngLockedFlag && !rngLockExempt) revert RngLocked();",
       "            : _tqReadKey(targetLevel);\n        uint80 packed = _entryPacked(wk, id);\n"
           "        uint32 owed = uint32(packed >> 8);\n        uint8 rem = uint8(packed);\n"
           "        if (packed == 0) {\n            if (isFarFuture && rngLockedFlag && !rngLockExempt) revert RngLocked();")],
     ["ticketQueue"]),
    ("H2m", "the daily request no longer swaps the ticket slot",
     [(RM, "        _swapTicketSlot();\n        _swapFoilSlot();\n", "        _swapFoilSlot();\n")],
     ["_swapTicketSlot"]),
    ("J1", "live state folded into the stored coin result byte",
     [(CF, "w = (w & ~(uint256(0xFF) << shift)) | (b << shift);",
       "w = (w & ~(uint256(0xFF) << shift)) | ((b ^ (uint256(biggestBuyEver) & 1)) << shift);")],
     ["biggestBuyEver"]),
    # -- seeded bugs aimed at the hardened checks ---------------------------------------------
    ("N1", "a read worker drains the write side of the box queue",
     [(AF, "        if (_rngConsumerStage() != 3) return result;\n        uint48 idx = _rngReadBuffer();",
       "        if (_rngConsumerStage() != 3) return result;\n        uint48 idx = _rngWriteBuffer();")],
     ["boxQueue"]),
    ("N2", "the mid-day request seals the box and bet buffers after the coordinator call",
     [(RM, "        // A failed request rolls back this swap, queue resets and any credit charge.\n"
           "        _sealRngWriteBuffer();\n",
       "        // A failed request rolls back this swap, queue resets and any credit charge.\n"),
      (RM, "        _setRngRequest(_requestVrfWord(VRF_MIDDAY_CONFIRMATIONS, meter));\n",
       "        _setRngRequest(_requestVrfWord(VRF_MIDDAY_CONFIRMATIONS, meter));\n        _sealRngWriteBuffer();\n")],
     ["_swapRngBuffers", "_sealRngWriteBuffer"]),
    ("N3", "a read worker mixes a lock-guarded input that no buffer protects",
     [(DG, "c.rngWord = _lootboxWord(c.index);", "c.rngWord = _lootboxWord(c.index) ^ uint256(deityPassSales);")],
     ["deityPassSales"]),
    ("N4", "a trait roll selecting through a view helper's return",
     [(TM, TRAIT, TRAIT.replace("uint64(seed >> (64 * q))", "uint64(seed >> (64 * q)) ^ _mutantLive()")),
      (TM, "contract DegenerusGameTicketModule is GameJackpotEvents, DegenerusGameJackpotDrawUtils {\n",
       "contract DegenerusGameTicketModule is GameJackpotEvents, DegenerusGameJackpotDrawUtils {\n"
       "    function _mutantLive() private view returns (uint64) { return uint64(balancesPacked[7]); }\n")],
     ["balancesPacked"]),
    ("N5", "hero wagers written into the sealed side's packed presence bits",
     [(ST, "            uint256 key = (meta >> HERO_WRITE_SHIFT) & 1;\n            uint256 bit = uint256(1) << (24 + key * 3 + quadrant);",
       "            uint256 key = ((meta >> HERO_WRITE_SHIFT) & 1) ^ 1;\n            uint256 bit = uint256(1) << (24 + key * 3 + quadrant);")],
     ["dailyHeroWagers"]),
    ("N6", "a new player entry writes the current flip day's stakes",
     [cf_decl("    function mutantStake(uint32 id) external { coinflipStakeRing[id][0] += 1; }\n")],
     ["mutantStake"]),
    ("N7", "lock guard weakened to a conjunction (purchaseDeityPass)",
     [(WH, DEITY_GUARD, DEITY_GUARD.replace("if (rngLockedFlag) revert RngLocked();",
                                            "if (rngLockedFlag && symbolId != 7) revert RngLocked();"))],
     ["purchaseDeityPass"]),
    # -- seeded bugs for the second hardening round ---------------------------------------------
    ("P1", "coin result mixing a memory struct field filled from a tuple return",
     [(CF, WIN, "MutantPair memory mp; (mp.a, mp.b) = _mutantTuple(); bool win = ((rngWord ^ mp.a) & 1) == 1;"),
      cf_decl("    struct MutantPair { uint256 a; uint256 b; }\n"
              "    function _mutantTuple() private view returns (uint256, uint256) "
              "{ return (uint256(coinflipStakeRing[1][0]), 0); }\n")], ["coinflipStakeRing"]),
    ("P2", "a live input mixed into a callee return that only the winners store consumes",
     [(JK, "            unchecked {\n                ++i;\n            }\n        }\n    }\n\n    /// @notice Mark a BAF bracket",
       "            unchecked {\n                ++i;\n            }\n        }\n"
       "        second = uint32(uint256(second) ^ uint256(bafPlayer[best][0].total & 1));\n    }\n\n"
       "    /// @notice Mark a BAF bracket")], ["bafPlayer"]),
    ("P3", "coin result mixing a constant a live branch chooses",
     [(CF, WIN, "bool win = ((rngWord + (coinflipStakeRing[1][0] > 5 ? 2 : 1)) & 1) == 1;")], ["coinflipStakeRing"]),
    ("P4", "a seat pause also sets the protocol-bought bit the box opening reads",
     [(AF, "        _afkingProtocolFlags |= reason;\n", "        _afkingProtocolFlags |= reason | 1;\n")],
     ["_afkingProtocolFlags"]),
    ("P5", "a credit's key picked through the credited balance (AMOUNT-RULED row now selects)",
     [(ST, "        if (id == 0) revert E();\n        balancesPacked[id] += weiAmount;\n    }\n\n"
           "    /// @dev Credit claimable at a site that has no event",
       "        if (id == 0) revert E();\n        id = uint32(uint256(id) ^ (balancesPacked[0] & 1));\n"
       "        balancesPacked[id] += weiAmount;\n    }\n\n"
       "    /// @dev Credit claimable at a site that has no event")], ["balancesPacked"]),
    ("Q1", "a live input reaches the BAF winners store only through the ranking callee's return",
     [(JK, "            uint256 score = _bafScore(cand, lvl, currentEpoch);\n            if (score > bestScore) {",
       "            uint256 score = _bafScore(cand, lvl, currentEpoch);\n"
       "            if (score + (block.number & 1) > bestScore) {")],
     ["winners[2 * j_scope_0]"]),
    ("Q2", "the redemption claim no longer waits for game over (its writes lose the latch proof)",
     [("contracts/sDGNRS.sol", "        if (!game.gameOver()) revert NotGameOver();\n        if (yearSweptAt != 0) revert Swept();",
       "        if (yearSweptAt != 0) revert Swept();")],
     ["SDGNRS.claimRedemption"]),
    ("Q4", "a struct's key field set from a live input in the caller and read as a key in a callee",
     [("contracts/modules/GameDegeneretteBet.sol", "        c.playerId = id;\n",
       "        c.playerId = id ^ uint32(claimablePool & 1);\n")], ["GAME.claimablePool", "claimablePool & 1"]),
    ("Q3", "a draw's range reads the wallet table's length",
     [(JD, WALK, "walk.position = (entropy >> 128) % (len + wallets.length);")], ["GAME.wallets"]),
    # -- seeded bugs for the analysis completeness fixes (one per mechanism) -------------------
    ("T1", "coin result mixing a live value that reaches it only through abi.decode into a tuple",
     [(CF, WIN, "(uint256 mutantDec, ) = abi.decode(abi.encode(mutantDecSrc, uint256(0)), (uint256, uint256)); "
                "bool win = ((rngWord ^ mutantDec) & 1) == 1;"),
      cf_decl("    uint256 internal mutantDecSrc;\n"
              "    function mutantSetDec(uint256 v) external { mutantDecSrc = v; }\n")], ["mutantDecSrc"]),
    ("T2", "coin result reading a self-call whose stub returns through a helper's assembly return",
     [(CF, WIN, "bool win = ((rngWord ^ IMutantAsm(address(this)).mutantAsmPeek()) & 1) == 1;"),
      (CF, "abstract contract CoinflipCore {",
       "interface IMutantAsm { function mutantAsmPeek() external view returns (uint256); }\n"
       "abstract contract CoinflipCore {"),
      cf_decl("    uint256 internal mutantAsmSrc;\n"
              "    function mutantSetAsm(uint256 v) external { mutantAsmSrc = v; }\n"
              "    function mutantAsmPeek() external view returns (uint256 r) { _mutantAsmRet(); }\n"
              "    function _mutantAsmRet() private view {\n"
              "        uint256 v = mutantAsmSrc;\n"
              "        assembly (\"memory-safe\") { mstore(0, v) return(0, 32) }\n"
              "    }\n")], ["mutantAsmSrc"]),
    ("T3", "a try's success flag chooses between two coin results",
     [(CF, WIN, "bool mutantOk; try IMutantTry(address(this)).mutantTryPeek() { mutantOk = true; } catch {} "
                "bool win = (rngWord & 1) == 1; if (mutantOk) win = ((rngWord >> 1) & 1) == 1;"),
      (CF, "abstract contract CoinflipCore {",
       "interface IMutantTry { function mutantTryPeek() external view; }\nabstract contract CoinflipCore {"),
      cf_decl("    uint256 internal mutantTrySrc;\n"
              "    function mutantSetTry(uint256 v) external { mutantTrySrc = v; }\n"
              "    function mutantTryPeek() external view { if (mutantTrySrc > 5) revert(); }\n")], ["mutantTrySrc"]),
    ("T5", "a try with a ternary argument (Slither splits it) whose success chooses the coin result",
     [(CF, WIN, "bool mutantOk2; try IMutantTry2(address(this)).mutantTryPeek2(msg.sender == address(0) ? 1 : 2) { mutantOk2 = true; } "
                "catch {} bool win = (rngWord & 1) == 1; if (mutantOk2) win = ((rngWord >> 1) & 1) == 1;"),
      (CF, "abstract contract CoinflipCore {",
       "interface IMutantTry2 { function mutantTryPeek2(uint256 k) external view; }\nabstract contract CoinflipCore {"),
      cf_decl("    uint256 internal mutantTry2Src;\n"
              "    function mutantSetTry2(uint256 v) external { mutantTry2Src = v; }\n"
              "    function mutantTryPeek2(uint256 k) external view { if (mutantTry2Src > k) revert(); }\n")],
     ["mutantTry2Src"]),
    ("T6", "a crank worker's catch swallows an empty revert (no gas re-raise) and makes a word-derived store",
     [(CF, WIN, WIN + " try IMutantGas(address(this)).mutantGasPeek() {} catch { mutantSwallowed = rngWord; }"),
      (CF, "abstract contract CoinflipCore {",
       "interface IMutantGas { function mutantGasPeek() external view; }\nabstract contract CoinflipCore {"),
      cf_decl("    uint256 internal mutantGasSrc;\n    uint256 internal mutantSwallowed;\n"
              "    function mutantSetGas(uint256 v) external { mutantGasSrc = v; }\n"
              "    function mutantGasPeek() external view {\n"
              "        uint256 acc;\n"
              "        unchecked { for (uint256 i; i < mutantGasSrc; ++i) acc += i; }\n"
              "    }\n")], ["mutantGasSrc"]),
    ("T7", "the miner's out-of-gas failure arm stores word data before it breaks: the swallow site is not break-only",
     [(GM, "            if (!ok) {\n                unpaidAttemptGas = MineFlipGas.consumed(beforeCall, gasleft());\n",
       "            if (!ok) {\n                unpaidAttemptGas = MineFlipGas.consumed(beforeCall, gasleft());\n"
       "                mutantChunkMemo = uint256(_lootboxWord(_rngReadBuffer()));\n"),
      (GM, "        assembly (\"memory-safe\") { revert(add(data, 32), mload(data)) }\n    }\n}",
       "        assembly (\"memory-safe\") { revert(add(data, 32), mload(data)) }\n    }\n\n"
       "    uint256 internal mutantChunkMemo;\n}")], ["GameMiner.sol:213", "GameMiner.sol:214"]),
    ("T4", "a comparison of two word-free values guards a word-derived store",
     [(CF, WIN, WIN + " if (mutantCmpSrc == 3) mutantCmpDst = rngWord;"),
      cf_decl("    uint256 internal mutantCmpSrc;\n    uint256 internal mutantCmpDst;\n"
              "    function mutantSetCmp(uint256 v) external { mutantCmpSrc = v; }\n")], ["mutantCmpSrc"]),
    # -- seeded bugs for the fourth hardening round (gate checks) -------------------------------
    ("U1", "an input AMOUNT-RULED downstream (the lender debit) mixed with the word upstream; --write must not launder it",
     [("contracts/modules/GamePurchase.sol", "        uint256 fromClaim = amount < usable ? amount : usable;\n",
       "        amount += rngWordCurrent & 1;\n        uint256 fromClaim = amount < usable ? amount : usable;\n")],
     ["_debitLender"]),
    ("U2", "the crank stores its caller where a draw reads its winner position",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantCrankPos;\n"),
      (GM, "        uint256 rewardStart = gasleft();\n",
       "        uint256 rewardStart = gasleft();\n        mutantCrankPos = uint160(msg.sender);\n"),
      (JD, WALK, "walk.position = ((entropy >> 128) + mutantCrankPos) % len;")], ["mutantCrankPos"]),
    ("U3", "a payable entry whose ETH lands in the balance a word decision reads (no recorded write: crank-only by absence)",
     [("contracts/modules/GameFacade.sol",
       "    function lastVrfProcessed() external view returns (uint48) {\n        return lastVrfProcessedTimestamp;\n    }\n",
       "    function lastVrfProcessed() external view returns (uint48) {\n        return lastVrfProcessedTimestamp;\n    }\n\n"
       "    function mutantPay() external payable {}\n")], ["mutantPay"]),
    ("U4", "the community path proposes a coordinator swap without waiting for the stall",
     [("contracts/DegenerusAdmin.sol", "            if (stall < COMMUNITY_STALL_THRESHOLD) revert NotStalled();\n", "")],
     ["stall threshold"]),
    # -- seeded bugs for the fifth hardening round (gate checks on the mutant tree's sources) --------
    ("U5", "the hero-wager seal no longer flips the side bit (it computes the next side and drops it)",
     [(ST, "        lootboxRngPacked = meta | day;\n    }\n", "        meta = meta | day;\n    }\n")],
     ["_sealHeroWagers"]),
    ("U6", "the proposal's stall guards nested under another condition (no longer a top-level exit)",
     [("contracts/DegenerusAdmin.sol", "        if (ownerPath) {\n            if (stall < ADMIN_STALL_THRESHOLD) revert NotStalled();",
       "        if (newCallbackGasLimit != type(uint32).max) if (ownerPath) {\n            if (stall < ADMIN_STALL_THRESHOLD) revert NotStalled();")],
     ["ownerPath guards"]),
    ("U7", "the facade's delegate revert helper returns on a short revert reason (its flag checks no longer always revert)",
     [("contracts/modules/GameFacade.sol",
       "        assembly (\"memory-safe\") { revert(add(reason, 32), mload(reason)) }\n    }\n}\n",
       "        assembly (\"memory-safe\") { if gt(mload(reason), 4) { revert(add(reason, 32), mload(reason)) } }\n    }\n}\n")],
     ["purchaseLazyPass", "purchaseDeityPass"]),
    ("U8", "the affiliate winner gets a compound definition outside its constant arm (`<<=`)",
     [("contracts/DegenerusAffiliate.sol",
       "            (winnerId, earningsWord) = _purchaseWinner(routeCode, ownerId, senderId, noReferrer, earningsWord);\n        }\n",
       "            (winnerId, earningsWord) = _purchaseWinner(routeCode, ownerId, senderId, noReferrer, earningsWord);\n        }\n"
       "        winnerId <<= 0;\n")],
     ["_settleShare"]),
    ("U9", "the referral target's wallet-table length check compares with `<` (the length read is no longer the pinned use)",
     [("contracts/DegenerusAffiliate.sol",
       "uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) <= accountId) return (0, 0);",
       "uint256(game.extsload_g2807007(bytes32(WalletTableLib.OWNERS_SLOT))) < accountId) return (0, 0);")],
     ["pinned by use"]),
    # red only through execution evidence: the witness test's low-level calls swallow the revert,
    # so the static binding still holds; the gate leg must collect --witness-evidence on the tree
    ("V1", "reverseFlip refuses while a request session is open, so its witness test's in-window nudges revert unseen",
     [("contracts/modules/GameActions.sol", "        if (rngLockedFlag) revert RngLocked();\n        // A nudge adds one",
       "        if (rngLockedFlag) revert RngLocked();\n        if (_rngRequestActive()) revert RngLocked();\n"
       "        // A nudge adds one")],
     ["reverseFlip"]),
    # -- seeded bugs for the fifth analysis round (review5 fail-opens) ----------------------------
    # W1: an AMOUNT-RULED line on this row must not settle it (red at the gate with the comparison
    # and control facts credited; the row is new, so the campaign also sees it unsettled)
    ("W1", "a player-moved win threshold the word is measured against (`roll < thr`, thr a local copy of live storage)",
     [(CF, WIN, WIN + " { uint256 thr = mutantThr; if (uint16(rngWord >> 16) < thr) mutantPaid += 1; }"),
      cf_decl("    uint256 internal mutantThr;\n    uint256 internal mutantPaid;\n"
              "    function mutantSetThr(uint256 v) external { mutantThr = v; }\n")], ["mutantThr"]),
    ("W2", "a crank loop of low-level calls outside the miner breaks on failure and the break picks a word store's index",
     [(CF, WIN, WIN + " { uint256 mi; for (; mi < 4; ++mi) { (bool mok, ) = address(this).call("
                      "abi.encodeWithSignature(\"mutantLoopPeek(uint256)\", mi)); if (!mok) break; } "
                      "mutantSlots[mi] = rngWord; }"),
      cf_decl("    uint256 internal mutantLoopSrc;\n    uint256[5] internal mutantSlots;\n"
              "    function mutantSetLoop(uint256 v) external { mutantLoopSrc = v; }\n"
              "    function mutantLoopPeek(uint256 i) external view { if (i >= mutantLoopSrc) revert(); }\n")],
     ["mutantLoopSrc"]),
    ("W3", "a named local the miner's failure arm tests (`if (late) break;`) also mixes the block time into the redemption word",
     [(GM, "        uint256 rewardStart = gasleft();\n",
       "        uint256 rewardStart = gasleft();\n        bool mutantLate = block.timestamp > gasMultiplierBps;\n"),
      (GM, "            if (!ok) {\n                unpaidAttemptGas = MineFlipGas.consumed(beforeCall, gasleft());\n",
       "            if (!ok) {\n                unpaidAttemptGas = MineFlipGas.consumed(beforeCall, gasleft());\n"
       "                if (mutantLate) break;\n"),
      (GM, "IsDGNRS.runRedemptionWork.selector, _lootboxWord(_rngReadBuffer()), allowance",
       "IsDGNRS.runRedemptionWork.selector, _lootboxWord(_rngReadBuffer()) ^ uint256(keccak256(abi.encode(mutantLate))), "
       "allowance")], ["SV:block.timestamp", "block.timestamp"]),
    ("W4", "a try whose catch returns decides whether the coin result is stored (the store runs only on the try's success)",
     [(CF, WIN, WIN + " try IMutantRet(address(this)).mutantRetPeek() {} catch { return; }"),
      (CF, "abstract contract CoinflipCore {",
       "interface IMutantRet { function mutantRetPeek() external view; }\nabstract contract CoinflipCore {"),
      cf_decl("    uint256 internal mutantRetSrc;\n"
              "    function mutantSetRet(uint256 v) external { mutantRetSrc = v; }\n"
              "    function mutantRetPeek() external view { if (mutantRetSrc > 5) revert(); }\n")], ["mutantRetSrc"]),
    ("W5", "the crank stores its caller in one variable and copies it into another a draw reads (U2 with two hops)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantHop1;\n    uint256 internal mutantHop2;\n"),
      (GM, "        uint256 rewardStart = gasleft();\n",
       "        uint256 rewardStart = gasleft();\n        mutantHop1 = uint160(msg.sender);\n        mutantHop2 = mutantHop1 + 1;\n"),
      (JD, WALK, "walk.position = ((entropy >> 128) + mutantHop2) % len;")], ["mutantHop2", "mutantHop1"]),
    ("W6", "a cursor (`++pos`, stored) that a word branch compares with, passed off as an amount sink",
     [(CF, WIN, WIN + " { uint256 mpos = mutantCursor; if (win) { unchecked { ++mpos; } } mutantCursor = uint32(mpos); "
                      "if (uint16(rngWord >> 24) == mutantCursor) mutantHit = rngWord; }"),
      cf_decl("    uint32 internal mutantCursor;\n    uint256 internal mutantHit;\n")], ["mutantCursor"]),
    ("W7", "a word-chosen constant stored through a local (`x = c ? 1 : 2; S = x;`) and read by a later branch",
     [(CF, WIN, WIN + " { uint256 mx = (rngWord >> 40) & 1 == 1 ? 1 : 2; mutantPick = mx; }"),
      cf_decl("    uint256 internal mutantPick;\n    mapping(uint256 => uint256) internal mutantOut;\n"
              "    function mutantUsePick(uint256 a) external { if (mutantPick == 1) mutantOut[a] = 1; }\n")],
     ["mutantPick"]),
    ("W9", "a word-derived time compared with the block time (`uint48(word >> 64) < block.timestamp`): a threshold the word is measured against",
     [(CF, WIN, WIN + " if (uint48(rngWord >> 64) < block.timestamp) mutantTimeHit = 1;"),
      cf_decl("    uint256 internal mutantTimeHit;\n")], ["mutantTimeHit", "uint48(rngWord >> 64) < block.timestamp"]),
    # -- seeded bugs for the sixth analysis round (meter values beyond chunk stops) --------------
    ("Ma", "a worker's meter (its gas floor) is mixed into a stored word-derived value",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantMeterPick;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol",
       "        g.word = degenesisWord;\n        uint256 active = degenesisActive;\n",
       "        g.word = degenesisWord;\n        mutantMeterPick = uint256(keccak256(abi.encode(g.word, meter.floor)));\n"
       "        uint256 active = degenesisActive;\n")], ["mutantMeterPick"]),
    ("Mb", "a worker's admission failure arm stores word data before it stops the chunk",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantStopWord;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol",
       "GasBounds.DEGENESIS_TAIL_GAS + credits * GasBounds.DEGENESIS_FLUSH_PER_CREDIT\n            )) break;\n",
       "GasBounds.DEGENESIS_TAIL_GAS + credits * GasBounds.DEGENESIS_FLUSH_PER_CREDIT\n"
       "            )) { mutantStopWord = g.word; break; }\n")], ["mutantStopWord"]),
    ("Mc", "the miner's success-path break records which worker stopped first and a draw reads it",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFirstStop;\n"),
      (GM, "                if (!done) break;\n",
       "                if (!done) { if (mutantFirstStop == 0) mutantFirstStop = uint256(action) + 1; break; }\n"),
      (JD, WALK, "walk.position = ((entropy >> 128) + mutantFirstStop) % len;")], ["mutantFirstStop"]),
    ("Md", "the miner's next-action selector lets the gas meter guard the redemption return",
     [(ST, "            if (consumer == 1) return MinerAction.Redemption;\n",
       "            if (consumer == 1 && meter.floor != 1) return MinerAction.Redemption;\n")],
     ["_nextMinerAction", "MinerAction.Redemption"]),
    ("Me", "a sweep's stop arm flushes the index where it stopped instead of the consumed-entry sum",
     [("contracts/JackpotBattle.sol",
       "                    _setBonusCursor(slot, done);\n                    if (comps != 0) _creditComps(comps);\n",
       "                    _setBonusCursor(slot, done);\n                    if (comps != 0) _creditComps(uint256(done));\n")],
     ["_sweepLapsedDay", "_creditComps"]),
    ("Mf", "a worker folds the gas left into its reward basis and the miner keys a word store by that basis",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256[3] internal mutantWordByBasis;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "            ++result.rewardBasis;\n", "            result.rewardBasis += gasleft();\n"),
      (GM, "                (bool progressed, bool done,) = abi.decode(result, (bool, bool, uint256));\n",
       "                (bool progressed, bool done, uint256 mutantBasis) = abi.decode(result, (bool, bool, uint256));\n"
       "                mutantWordByBasis[mutantBasis % 3] = _lootboxWord(_rngReadBuffer());\n")],
     ["mutantWordByBasis", "SV:gasleft"]),
    ("Mg", "a worker compares the word with its gas meter's floor outside the meter library",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFloorHit;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        g.word = degenesisWord;\n        uint256 active = degenesisActive;\n",
       "        g.word = degenesisWord;\n        if (meter.floor > uint256(g.word)) mutantFloorHit = 1;\n"
       "        uint256 active = degenesisActive;\n")], ["mutantFloorHit", "meter.floor"]),
    ("Mh", "a worker reports done from the gas left and the miner records which worker finished first for a draw",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFirstDone;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (!_degenesisSettlePending()) {\n            result.done = true;\n            return result;\n        }\n",
       "        if (!_degenesisSettlePending()) {\n            result.done = gasleft() > 500000;\n            return result;\n        }\n"),
      (GM, "                (bool progressed, bool done,) = abi.decode(result, (bool, bool, uint256));\n",
       "                (bool progressed, bool done,) = abi.decode(result, (bool, bool, uint256));\n"
       "                if (done && mutantFirstDone == 0) mutantFirstDone = uint256(action) + 1;\n"),
      (JD, WALK, "walk.position = ((entropy >> 128) + mutantFirstDone) % len;")], ["mutantFirstDone"]),
    ("Mi", "a worker picks a word winner by how many entries this call processed (`ids[word % processed]`)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint32 internal mutantPicked;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        uint256 queued;\n        uint256 orders;\n",
       "        uint256 queued;\n        uint256 orders;\n        uint256 mutantProcessed;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "            active += uint256(1) << GA_CURSOR_SHIFT;\n",
       "            ++mutantProcessed;\n            active += uint256(1) << GA_CURSOR_SHIFT;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        if (mutantProcessed != 0) mutantPicked = ids[uint256(g.word) % mutantProcessed];\n        if (queued != 0) {\n")],
     ["mutantPicked", "mutantProcessed"]),
    ("Mn", "control: inside the loop, a word pick keyed by the resume cursor loaded from storage and stored back (stays green)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked2;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "            uint256 paid = _resolveDegenesisOrder(g, o, cursor);\n",
       "            mutantPicked2 = degenesisOrders[(g.day << 32) | (uint256(keccak256(abi.encode(g.word, cursor))) % 3)];\n"
       "            uint256 paid = _resolveDegenesisOrder(g, o, cursor);\n")],
     ["mutantPicked2"]),
    ("Mo", "a stage set on a worker's admission refusal arm keys a word pick after the loop",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked4;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        uint256 queued;\n        uint256 orders;\n",
       "        uint256 queued;\n        uint256 orders;\n        uint256 mutantStage = 1;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "GasBounds.DEGENESIS_TAIL_GAS + credits * GasBounds.DEGENESIS_FLUSH_PER_CREDIT\n            )) break;\n",
       "GasBounds.DEGENESIS_TAIL_GAS + credits * GasBounds.DEGENESIS_FLUSH_PER_CREDIT\n            )) { mutantStage = 2; break; }\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        mutantPicked4 = degenesisOrders[(g.day << 32) | ((uint256(g.word) + mutantStage) % 3)];\n        if (queued != 0) {\n")],
     ["mutantPicked4", "mutantStage"]),
    ("Mp", "after the loop, a word pick keyed by the cursor's value where the chunk stopped",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked3;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        mutantPicked3 = degenesisOrders[(g.day << 32) | (uint256(keccak256(abi.encode(g.word, cursor))) % 3)];\n"
       "        if (queued != 0) {\n")],
     ["mutantPicked3"]),
    ("Mq", "a resume cursor written back only when its list finishes (not on the stop arm) keys a word value stored in the loop",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked6;\n"),
      ("contracts/modules/DegenerusGameDegeneretteModule.sol", "            ++c.pos;\n",
       "            ++c.pos;\n            mutantPicked6 = uint256(keccak256(abi.encode(c.rngWord, c.pos)));\n"),
      ("contracts/modules/DegenerusGameDegeneretteModule.sol", "        if (result.progressed) degeneretteCursor = uint48(c.pos);\n",
       "        if (result.progressed && c.pos == c.qlen) degeneretteCursor = uint48(c.pos);\n")],
     ["mutantPicked6"]),
    ("Mr", "control: the same in-loop word value keyed by a cursor written back at every exit (stays green)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked6;\n"),
      ("contracts/modules/DegenerusGameDegeneretteModule.sol", "            ++c.pos;\n",
       "            ++c.pos;\n            mutantPicked6 = uint256(keccak256(abi.encode(c.rngWord, c.pos)));\n")],
     ["mutantPicked6"]),
    ("Ms", "a word value keyed by how far this call has come from its start (`pos - startPos`, a struct field copy of the start)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked7;\n"),
      ("contracts/modules/DegenerusGameDegeneretteModule.sol", "            ++c.pos;\n",
       "            ++c.pos;\n            mutantPicked7 = uint256(keccak256(abi.encode(c.rngWord, c.pos - c.startPos)));\n")],
     ["mutantPicked7"]),
    ("Mt", "the miner keys a stored word value by its own per-call progress flag (`moved`)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked8;\n"),
      (GM, "        // The only remaining zero-progress exit is a failed engine admission check.\n",
       "        mutantPicked8 = uint256(keccak256(abi.encode(_lootboxWord(_rngReadBuffer()), moved)));\n"
       "        // The only remaining zero-progress exit is a failed engine admission check.\n")],
     ["mutantPicked8"]),
    ("Mu", "a storage write between the miner's first selection and its loop (the stored `first` no longer equals a fresh selection)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantBump;\n"),
      (GM, "        if (first == MinerAction.Idle) revert NoWork();\n",
       "        ++mutantBump;\n        if (first == MinerAction.Idle) revert NoWork();\n")],
     ["mutantBump"]),
    ("Mv", "the miner marks progress on its meter between its first selection and its loop (the meter the selection read changed)",
     [(GM, "        // There are fewer than 32 category transitions. Workers own all unbounded queues.\n",
       "        MineFlipGas.markProgress(meter);\n"
       "        // There are fewer than 32 category transitions. Workers own all unbounded queues.\n")],
     ["GameMiner.sol:70"]),
    ("Rw", "a word value inside the Decimator worker's loop flips on whether this call has rewarded anything yet (`bonus = rewardBasis == 0 ? 1 : 0`, word ^ bonus)",
     [("contracts/modules/DegenerusGameDecimatorModule.sol", "                    if (original) winners = _run(lvl, id, word, seed, capacity, winners);\n",
       "                    uint256 mutantBonus = result.rewardBasis == 0 ? 1 : 0;\n"
       "                    if (original) winners = _run(lvl, id, word ^ mutantBonus, seed, capacity, winners);\n")],
     ["mutantBonus"]),
    ("Rx", "the dead-VRF tally's stage-0 stop arm stores stage 2 (the next call skips stage 1)",
     [("contracts/modules/DegenerusGameGameOverModule.sol", "                        deadTallyFoilDay = dd;\n",
       "                        deadTallyFoilDay = dd;\n                        deadTallyStage = 2;\n")],
     ["deadTallyStage"]),
    ("Ry", "the redemption worker's stop arm rewinds the stored cursor to where the call started",
     [("contracts/sDGNRS.sol", "                if (!MineFlipGas.canRun(meter, GasBounds.REDEMPTION_SKIP_GAS, REDEMPTION_TAIL_GAS)) break;\n",
       "                if (!MineFlipGas.canRun(meter, GasBounds.REDEMPTION_SKIP_GAS, REDEMPTION_TAIL_GAS)) {\n"
       "                    _redemptionCursor = uint32(initialCursor);\n                    break;\n                }\n")],
     ["initialCursor"]),
    ("Rz", "the ticket drain stores a zero cursor where it should write back the position the round phase handed back",
     [("contracts/modules/DegenerusGameTicketModule.sol", "                ticketCursor = uint32(c.idx);\n                return (progressed, false, emitted);\n",
       "                ticketCursor = 0;\n                return (progressed, false, emitted);\n")],
     ["ticketCursor = 0"]),
    ("R5", "a word index picked modulo a counter that only an eligibility test advances (`uint k; if (c) ++k;`)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    mapping(uint256 => uint256) internal mutantMap9;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        uint256 mutantEligible;\n        if (degenesisOrders[(g.day << 32)] != 0) ++mutantEligible;\n"
       "        mutantMap9[uint256(g.word) % (mutantEligible + 1)] = 1;\n        if (queued != 0) {\n")],
     ["mutantMap9", "mutantEligible"]),
    ("R6", "a branch on a bool set only under a word bit (`bool c; if (word & 1 == 1) c = queued > 3; if (c)`)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPicked10;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        bool mutantC;\n        if (uint256(g.word) & 1 == 1) mutantC = queued > 3;\n"
       "        if (mutantC) mutantPicked10 = 1;\n        if (queued != 0) {\n")],
     ["mutantC"]),
    ("R7", "the lapsed-day sweep's flush callee also stores a value keyed off the flushed amount",
     [("contracts/storage/CrapsBattleStorage.sol", "    uint64 internal _minerSlot;\n", "    uint64 internal _minerSlot;\n    uint256 internal mutantCompKey;\n"),
      ("contracts/JackpotBattle.sol", "    function _creditComps(uint256 amount) private {\n",
       "    function _creditComps(uint256 amount) private {\n        mutantCompKey = amount & 7;\n")],
     ["mutantCompKey"]),
    ("R8", "the miner reuses its first selection while `transitions == 0 || moved` (after a worker has run)",
     [(GM, "            MinerAction action = transitions == 0 ? first : _nextMinerAction(msg.sender, meter);\n",
       "            MinerAction action = (transitions == 0 || moved) ? first : _nextMinerAction(msg.sender, meter);\n")],
     ["transitions == 0 || moved"]),
    ("R1", "a Decimator payment stop arm writes a word-indexed slot before it breaks",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    mapping(uint256 => uint256) internal mutantPickArr;\n"),
      ("contracts/modules/DegenerusGameDecimatorModule.sol", "                if (!MineFlipGas.canRun(meter, PAYMENT_GAS_MAX, WORK_TAIL_GAS)) break;\n",
       "                if (!MineFlipGas.canRun(meter, PAYMENT_GAS_MAX, WORK_TAIL_GAS)) {\n"
       "                    mutantPickArr[word % 8] = mutantPickArr[0] + 1;\n                    break;\n                }\n")],
     ["mutantPickArr"]),
    ("R9", "the redemption worker's unfinished-batch exit parks through a callee that also rewinds the stored cursor to the call's start",
     [("contracts/sDGNRS.sol", "            _settlingReserveLeft = uint96(reserveLeft);\n",
       "            _mutantPark(reserveLeft, initialCursor);\n"),
      ("contracts/sDGNRS.sol", "    /// @dev Release the batch's rounding dust",
       "    function _mutantPark(uint256 left, uint256 start) private {\n"
       "        _settlingReserveLeft = uint96(left);\n        _redemptionCursor = uint32(start);\n    }\n\n"
       "    /// @dev Release the batch's rounding dust")],
     ["_mutantPark"]),
    ("RA", "the ETH award resume zeroes its stored winner position through a storage-pointer alias after writing it back",
     [("contracts/modules/DegenerusGameJackpotModule.sol", "        if (d.pos != work.winner) work.winner = uint16(d.pos);\n",
       "        if (d.pos != work.winner) work.winner = uint16(d.pos);\n"
       "        JackpotWork storage mutantW = work;\n        mutantW.winner = 0;\n")],
     ["mutantW"]),
    ("RB", "the growth settlement writes back a copy of its position taken before the position advances in the pass",
     [("contracts/DegenerusParimutuel.sol", "        uint256 n;\n        while (true) {\n            uint8 outcome = _readOutcome(round);\n",
       "        uint256 n;\n        uint256 mutantLag;\n        while (true) {\n            mutantLag = pos;\n"
       "            uint8 outcome = _readOutcome(round);\n"),
      ("contracts/DegenerusParimutuel.sol", "        growthSettlement = uint256(round) | (pos << 24);\n",
       "        growthSettlement = uint256(round) | (mutantLag << 24);\n")],
     ["mutantLag"]),
    ("RC", "the growth settlement writes back its position less one (`pos - 1`)",
     [("contracts/DegenerusParimutuel.sol", "        growthSettlement = uint256(round) | (pos << 24);\n",
       "        growthSettlement = uint256(round) | ((pos - 1) << 24);\n")],
     ["pos - 1"]),
    ("R2", "a word bit sets a memory struct field only on one arm; the field then keys a stored value (`Result memory r; if (w & 1) r.rewardBasis = 1; m[r.rewardBasis]`)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    mapping(uint256 => uint256) internal mutantMap11;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        MineFlipGas.Result memory mutantR;\n        if (uint256(g.word) & 1 == 1) mutantR.rewardBasis = 1;\n"
       "        mutantMap11[mutantR.rewardBasis] = 1;\n        if (queued != 0) {\n")],
     ["mutantMap11"]),
    ("R3", "a word bit sets a memory array element only on one arm; the element then keys a stored value",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    mapping(uint256 => uint256) internal mutantMap12;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        uint256[] memory mutantA = new uint256[](1);\n        if (uint256(g.word) & 1 == 1) mutantA[0] = 1;\n"
       "        mutantMap12[mutantA[0]] = 1;\n        if (queued != 0) {\n")],
     ["mutantMap12"]),
    ("R4", "a dead-VRF tally stop arm calls its save setter with the foil index and the uncreated weight swapped",
     [("contracts/modules/DegenerusGameGameOverModule.sol", "                            _saveDeadTally(1, dd, idx, uncreated);\n",
       "                            _saveDeadTally(1, dd, uncreated, idx);\n")],
     ["_saveDeadTally(1, dd, uncreated, idx)"]),
    ("RD", "a dead-VRF tally stop arm also calls a no-argument setter that bumps the stored foil index",
     [("contracts/modules/DegenerusGameGameOverModule.sol", "                            _saveDeadTally(1, dd, idx, uncreated);\n",
       "                            _saveDeadTally(1, dd, idx, uncreated);\n                            _mutantBumpIdx();\n"),
      ("contracts/modules/DegenerusGameGameOverModule.sol", "    /// @dev Persist a paused (or finished) tally.\n",
       "    function _mutantBumpIdx() private {\n        deadTallyFoilIdx = deadTallyFoilIdx + 1;\n    }\n\n"
       "    /// @dev Persist a paused (or finished) tally.\n")],
     ["_mutantBumpIdx"]),
    ("RE", "the dead-VRF tally moves its stage local on after the `stage == 1` test, and the stage-1 stop arms still save stage 1",
     [("contracts/modules/DegenerusGameGameOverModule.sol", "        if (stage == 1) {\n            while (dd != 0 && dd <= 2) {\n",
       "        if (stage == 1) {\n            if (uncreated == 0) stage = 2;\n            while (dd != 0 && dd <= 2) {\n")],
     ["_saveDeadTally(1"]),
    ("RF", "a function named `_mineFlip` outside the miner swallows a failed call; its failure arm's value reaches a MinerBounty event after the loop",
     [("contracts/DegenerusParimutuel.sol", "    function runGrowthWork(uint256 budget) external returns (MineFlipGas.Result memory result) {\n",
       "    event MinerBounty(uint8 kind, address miner, uint256 amount);\n\n"
       "    function _mineFlip(uint256 rounds) external {\n"
       "        uint256 unpaid;\n"
       "        for (uint256 i; i < rounds; ++i) {\n"
       "            (bool ok, ) = ContractAddresses.GAME.call(\"\");\n"
       "            if (!ok) {\n                unpaid = gasleft();\n                break;\n            }\n"
       "        }\n        emit MinerBounty(0, msg.sender, unpaid);\n    }\n\n"
       "    function runGrowthWork(uint256 budget) external returns (MineFlipGas.Result memory result) {\n")],
     ["DegenerusParimutuel"]),
    ("RG", "the miner keys a stored value by its caller's wallet ID outside the bounty path",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    mapping(uint32 => uint256) internal mutantCallerMark;\n"),
      (GM, "        bool rewardEligible = first != MinerAction.Terminal;\n",
       "        bool rewardEligible = first != MinerAction.Terminal;\n        mutantCallerMark[_walletIdOf(msg.sender)] = 1;\n")],
     ["mutantCallerMark"]),
    ("RH", "the miner's selector lets the caller's address pick a ticket pass (`caller == 0xdead` returns Tickets)",
     [(ST, "        return _minerMiddayEligible(caller, meter) ? MinerAction.RequestMidday : MinerAction.Idle;\n",
       "        if (caller == address(0xdead)) return MinerAction.Tickets;\n"
       "        return _minerMiddayEligible(caller, meter) ? MinerAction.RequestMidday : MinerAction.Idle;\n")],
     ["ticketsFullyProcessed"]),
    ("RI", "the miner reverts the whole call when its gas is below a stored floor",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFloor;\n"),
      (GM, "        bool lockedAtStart = rngLockedFlag;\n",
       "        bool lockedAtStart = rngLockedFlag;\n        if (gasleft() < mutantFloor) revert E();\n")],
     ["mutantFloor"]),
    ("RJ", "the miner swallows a gas-limited call and marks storage when it fails",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFailMark;\n"),
      (GM, "        bool lockedAtStart = rngLockedFlag;\n",
       "        bool lockedAtStart = rngLockedFlag;\n"
       "        (bool mutantOk, ) = address(this).call{gas: gasleft() / 64}(\"\");\n"
       "        if (!mutantOk) mutantFailMark = 1;\n")],
     ["mutantFailMark"]),
    ("RK", "the daily request drains a stored queue under its own meter, stopping where the meter runs out",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantQueueLen;\n    uint256 internal mutantPos;\n"),
      (RM, "        _rngPrepareRequestBoundary(day);\n",
       "        _mutantDrain(meter);\n        _rngPrepareRequestBoundary(day);\n"),
      (RM, "    /// @notice Admin transport-only retry",
       "    function _mutantDrain(MineFlipGas.Meter memory meter) private {\n"
       "        uint256 pos = mutantPos;\n        while (pos < mutantQueueLen) {\n"
       "            if (!MineFlipGas.canRun(meter, 10_000, 0)) break;\n            ++pos;\n        }\n"
       "        mutantPos = pos;\n    }\n\n    /// @notice Admin transport-only retry")],
     ["_mutantDrain"]),
    ("RL", "the ticket worker reverts on a stored gate only it reads; the gate must still decide its own pass's writes",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantTicketGate;\n"),
      (TM, "    function runTicketWork_g1150(uint24 anchor, uint256 allowance) external returns (MineFlipGas.Result memory) {\n",
       "    function runTicketWork_g1150(uint24 anchor, uint256 allowance) external returns (MineFlipGas.Result memory) {\n"
       "        if (mutantTicketGate != 0) revert E();\n")],
     ["mutantTicketGate"]),
    ("RM", "a Degenesis pass keys a word value by the caller's wallet ID read through an outside call to the Game",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    mapping(uint256 => uint256) internal mutantMap13;\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "import {MintPaymentKind} from \"../interfaces/IDegenerusGame.sol\";\n",
       "import {MintPaymentKind, IDegenerusGame} from \"../interfaces/IDegenerusGame.sol\";\n"),
      ("contracts/modules/DegenerusGameDegenesisModule.sol", "        if (queued != 0) {\n",
       "        mutantMap13[IDegenerusGame(address(this)).walletIdOf_g3120(msg.sender)] = uint256(g.word);\n"
       "        if (queued != 0) {\n")],
     ["mutantMap13"]),
    ("RO", "the miner returns early on a stored floor test that also guards a later revert; the early arm writes",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFloor2;\n    uint256 internal mutantSkip;\n"),
      (GM, "        bool lockedAtStart = rngLockedFlag;\n",
       "        bool lockedAtStart = rngLockedFlag;\n        bool mutantLow = mutantFloor2 > block.number;\n"
       "        if (mutantLow) {\n            mutantSkip = 1;\n            return;\n        }\n"
       "        if (mutantLow) revert E();\n")],
     ["mutantSkip"]),
    ("RP", "the redemption worker caps each call at four claims and, on reaching the cap, rewinds the cursor through a callee",
     [("contracts/sDGNRS.sol", "        while (cursor < total) {\n",
       "        uint256 mutantEnd = initialCursor + 4;\n        while (cursor < total && cursor < mutantEnd) {\n"),
      ("contracts/sDGNRS.sol", "        if (result.done) {\n",
       "        if (cursor == mutantEnd) _mutantPark2(initialCursor);\n        if (result.done) {\n"),
      ("contracts/sDGNRS.sol", "    /// @dev Release the batch's rounding dust",
       "    function _mutantPark2(uint256 start) private {\n        _redemptionCursor = uint32(start);\n"
       "        _settlingReserveLeft = 0;\n    }\n\n    /// @dev Release the batch's rounding dust")],
     ["_mutantPark2"]),
    ("RQ", "sDGNRS keys a stored value by the ETH the Game sends it (msg.value of the receiving frame)",
     [("contracts/sDGNRS.sol", "    receive() external payable {\n",
       "    mapping(uint256 => uint256) internal mutantValueMap;\n\n    receive() external payable {\n"
       "        mutantValueMap[msg.value & 7] = 1;\n")],
     ["mutantValueMap"]),
    ("SA", "the subscriber worker probes the Admin through BoundedCall.callRemaining and records whether the probe (which reverts on the subscription ID) failed",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantAdminMark;\n"),
      (AF, "import {IStETH} from \"../interfaces/IStETH.sol\";\n",
       "import {IStETH} from \"../interfaces/IStETH.sol\";\n\ninterface IMutantAdminProbe {\n    function mutantProbe() external view;\n}\n"),
      (AF, "    {\n        return _runSubscriberWork(processDay, gasAllowance);\n",
       "    {\n        (bool mutantOk,) = BoundedCall.callRemaining(MineFlipGas.start(gasAllowance), ContractAddresses.ADMIN, 30_000, 0,\n"
       "            abi.encodeWithSelector(IMutantAdminProbe.mutantProbe.selector), 0);\n"
       "        mutantAdminMark = mutantOk ? 1 : 2;\n        return _runSubscriberWork(processDay, gasAllowance);\n"),
      ("contracts/DegenerusAdmin.sol", "    function shutdownVrf() external {\n",
       "    function mutantProbe() external view {\n        if (subscriptionId == 0) revert NotAuthorized();\n    }\n\n"
       "    function shutdownVrf() external {\n")],
     ["mutantAdminMark"]),
    ("SB", "the Degenesis worker sends a stored amount of ETH into an sDGNRS function that keys a stored value by its msg.value",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSend;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantDeposit {\n    function mutantDeposit() external payable;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        if (mutantSend != 0) IMutantDeposit(ContractAddresses.SDGNRS).mutantDeposit{value: mutantSend}();\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n",
       "    mapping(uint256 => uint256) internal mutantValueMap2;\n\n"
       "    function mutantDeposit() external payable {\n        mutantValueMap2[msg.value & 7] = 1;\n    }\n\n"
       "    receive() external payable {\n")],
     ["mutantValueMap2"]),
    ("SC", "the Degenesis worker swallows a failed sDGNRS poke unless a stored strict flag is set (`if (!ok && strict) revert`): not a rethrow",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantStrict;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantPoke {\n    function mutantPoke() external;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        (bool mutantOk,) = ContractAddresses.SDGNRS.call(abi.encodeWithSelector(IMutantPoke.mutantPoke.selector));\n"
       "        if (!mutantOk && mutantStrict != 0) revert E();\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n", SDGNRS_POKE + "    receive() external payable {\n")],
     ["mutantPoked"]),
    ("SH", "the Degenesis worker rethrows a failed sDGNRS poke only under a stored strict flag (`if (strict) { if (!ok) revert; }`): not every flag-false path aborts",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantStrict;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantPoke {\n    function mutantPoke() external;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        (bool mutantOk,) = ContractAddresses.SDGNRS.call(abi.encodeWithSelector(IMutantPoke.mutantPoke.selector));\n"
       "        if (mutantStrict != 0) {\n            if (!mutantOk) revert E();\n        }\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n", SDGNRS_POKE + "    receive() external payable {\n")],
     ["mutantPoked"]),
    ("SD", "the Degenesis worker sends a stored amount of ETH with an assembly call into an sDGNRS function keyed by its msg.value",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSend;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantDeposit {\n    function mutantDeposit() external payable;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        {\n            bytes memory mutantD = abi.encodeWithSelector(IMutantDeposit.mutantDeposit.selector);\n"
       "            address mutantT = ContractAddresses.SDGNRS;\n            uint256 mutantAmt = mutantSend;\n"
       "            bool mutantOk;\n            assembly {\n"
       "                mutantOk := call(gas(), mutantT, mutantAmt, add(mutantD, 32), mload(mutantD), 0, 0)\n"
       "            }\n            if (!mutantOk) revert E();\n        }\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n",
       "    mapping(uint256 => uint256) internal mutantValueMap2;\n\n"
       "    function mutantDeposit() external payable {\n        mutantValueMap2[msg.value & 7] = 1;\n    }\n\n"
       "    receive() external payable {\n")],
     ["mutantValueMap2"]),
    ("SE", "the Degenesis worker sends a stored amount of ETH into an sDGNRS function that keys a stored value by msg.value three internal calls down",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSend;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantDeposit {\n    function mutantDeposit() external payable;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        if (mutantSend != 0) IMutantDeposit(ContractAddresses.SDGNRS).mutantDeposit{value: mutantSend}();\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n",
       "    mapping(uint256 => uint256) internal mutantValueMap2;\n\n"
       "    function mutantDeposit() external payable {\n        _mutantH1();\n    }\n\n"
       "    function _mutantH1() private {\n        _mutantH2();\n    }\n\n"
       "    function _mutantH2() private {\n        _mutantH3();\n    }\n\n"
       "    function _mutantH3() private {\n        mutantValueMap2[msg.value & 7] = 1;\n    }\n\n"
       "    receive() external payable {\n")],
     ["mutantValueMap2"]),
    ("SF", "the Degenesis worker tests a stored floor once to record a flag and again to revert: the floor decides whether its later write persists",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFloor3;\n    uint256 internal mutantSeen3;\n"
       "    uint256 internal mutantMark3;\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        bool mutantC = mutantFloor3 > block.number;\n        if (mutantC) mutantSeen3 = 1;\n"
       "        if (mutantC) revert E();\n        mutantMark3 = 1;\n")],
     ["mutantMark3"]),
    ("SI", "the redemption worker caps each call at four claims computed in two steps from the start and, on reaching the cap, rewinds the cursor through a callee",
     [("contracts/sDGNRS.sol", "        while (cursor < total) {\n",
       "        uint256 mutantBase = initialCursor + 1;\n        uint256 mutantEnd = mutantBase + 3;\n"
       "        while (cursor < total && cursor < mutantEnd) {\n"),
      ("contracts/sDGNRS.sol", "        if (result.done) {\n",
       "        if (cursor == mutantEnd) _mutantPark2(initialCursor);\n        if (result.done) {\n"),
      ("contracts/sDGNRS.sol", "    /// @dev Release the batch's rounding dust",
       "    function _mutantPark2(uint256 start) private {\n        _redemptionCursor = uint32(start);\n"
       "        _settlingReserveLeft = 0;\n    }\n\n    /// @dev Release the batch's rounding dust")],
     ["_mutantPark2"]),
    ("SJ", "the miner carries a pass's returned reward basis into the next Degenerette dispatch's budget word, and the Degenerette worker branches on it: one worker's stop reaches another worker's decision through the miner",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPickD;\n"),
      (GM, "        uint256 unpaidAttemptGas;\n", "        uint256 unpaidAttemptGas;\n        uint256 mutantCarry;\n"),
      (GM, "                (bool progressed, bool done,) = abi.decode(result, (bool, bool, uint256));\n",
       "                (bool progressed, bool done, uint256 mutantBasis) = abi.decode(result, (bool, bool, uint256));\n"
       "                mutantCarry = mutantBasis;\n"),
      (GM, "runDegeneretteWork_g670.selector, allowance);\n", "runDegeneretteWork_g670.selector, allowance ^ (mutantCarry & 1));\n"),
      (DG, "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n",
       "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n"
       "        if (gasAllowance & 1 == 1) mutantPickD = 1;\n")],
     ["mutantPickD"]),
    ("SK", "the miner marks progress on its gas meter from a pass's returned reward basis, and the Degenerette worker branches on its meter's first-unit flag: a worker's stop reaches the next worker only through the meter (a meter sink)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantPickK;\n"),
      (GM, "                (bool progressed, bool done,) = abi.decode(result, (bool, bool, uint256));\n",
       "                (bool progressed, bool done, uint256 mutantBasis) = abi.decode(result, (bool, bool, uint256));\n"
       "                if (mutantBasis & 1 != 0) MineFlipGas.markProgress(meter);\n"),
      (DG, "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n",
       "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n"
       "        MineFlipGas.Meter memory mutantM = MineFlipGas.start(gasAllowance);\n"
       "        if (mutantM.mustProgress) mutantPickK = 1;\n")],
     ["mutantPickK"]),
    ("SL", "the miner carries a pass's returned reward basis into the next ticket dispatch's level: a pass outcome changes what a later pass does, not only whether it runs in this call",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantBasisSrc;\n"),
      (GM, "        uint256 unpaidAttemptGas;\n", "        uint256 unpaidAttemptGas;\n        uint256 mutantCarry;\n"),
      (GM, "                (bool progressed, bool done,) = abi.decode(result, (bool, bool, uint256));\n",
       "                (bool progressed, bool done, uint256 mutantBasis) = abi.decode(result, (bool, bool, uint256));\n"
       "                mutantCarry = mutantBasis;\n"),
      (GM, "runTicketWork_g1150.selector, anchor, allowance);\n",
       "runTicketWork_g1150.selector, anchor + uint24(mutantCarry & 1), allowance);\n"),
      (DG, "        if (c.pos == c.qlen) { result.done = true; return result; }\n",
       "        if (c.pos == c.qlen) { result.done = true; result.rewardBasis = mutantBasisSrc; return result; }\n")],
     ["mutantBasisSrc"]),
    ("SM", "the miner reverts the whole call when the gas left is below a stored floor: a gas test that only reverts (abort, not control)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantGasFloor;\n"),
      (GM, "        bool lockedAtStart = rngLockedFlag;\n",
       "        bool lockedAtStart = rngLockedFlag;\n        if (gasleft() < mutantGasFloor) revert E();\n")],
     ["mutantGasFloor"]),
    ("SN", "the miner records a mark when the gas left is below a stored floor and then reverts on the same test: a gas test that also picks a branch that writes (control)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantGasFloor2;\n    uint256 internal mutantMarkG;\n"),
      (GM, "        bool lockedAtStart = rngLockedFlag;\n",
       "        bool lockedAtStart = rngLockedFlag;\n        bool mutantLow = gasleft() < mutantGasFloor2;\n"
       "        if (mutantLow) mutantMarkG = 1;\n        if (mutantLow) revert E();\n")],
     ["mutantMarkG"]),
    ("SO", "a shared helper writes its memory meter argument through an assembly pointer derived from it (a local copy plus an offset), and the Degenesis worker branches on the written field: an assembly write through the parameter is a real write back to each caller",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantStampSrc;\n    uint256 internal mutantStampMark;\n\n"
       "    function _mutantAsmStamp(MineFlipGas.Meter memory m, uint256 v) internal pure {\n"
       "        assembly (\"memory-safe\") {\n            let q := m\n            mstore(add(q, 0x20), v)\n        }\n    }\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        _mutantAsmStamp(meter, mutantStampSrc);\n        if (meter.multiplierBps == 7) mutantStampMark = 1;\n")],
     ["mutantStampMark"]),
    ("SP", "the Degenesis worker swallows a failed sDGNRS poke without rethrowGasFailure and records a mark: a swallowed failure that gas can cause decides a write (control)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSwallowMark;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantPoke {\n    function mutantPoke() external;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        (bool mutantOk2,) = ContractAddresses.SDGNRS.call(abi.encodeWithSelector(IMutantPoke.mutantPoke.selector));\n"
       "        if (!mutantOk2) mutantSwallowMark = 1;\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n", SDGNRS_POKE + "    receive() external payable {\n")],
     ["mutantSwallowMark"]),
    ("SQ", "the same swallow after MineFlipGas.rethrowGasFailure on the revert data: gas failures are re-raised, so the swallowed arm (and its mark) is decided by the explicit revert only (precision check: gas is not control of the mark)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSwallowMark2;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantPoke {\n    function mutantPoke() external;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        (bool mutantOk3, bytes memory mutantData3) = ContractAddresses.SDGNRS.call(abi.encodeWithSelector(IMutantPoke.mutantPoke.selector));\n"
       "        if (!mutantOk3) {\n            MineFlipGas.rethrowGasFailure(mutantData3);\n            mutantSwallowMark2 = 1;\n        }\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n", SDGNRS_POKE + "    receive() external payable {\n")],
     ["mutantSwallowMark2"]),
    ("SR", "a mid-day request pass no longer ends the miner's loop: the caller's RequestMidday-or-Idle selection carries into the later passes, which reselect after the request's writes",
     [(GM, "            if (action == MinerAction.Terminal || request) break;\n",
       "            if (action == MinerAction.Terminal || action == MinerAction.RequestDaily) break;\n")],
     ["_mineFlip"]),
    ("SS", "the Degenerette worker doubles a stored value and the human box worker adds one to it: the two selectable actions do not commute, so the selection's guards decide the value written (control, not admission)",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantOrd;\n"),
      (DG, "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n",
       "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n"
       "        mutantOrd = mutantOrd * 2;\n"),
      (AF, "    function runHumanBoxWork_g315(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n",
       "    function runHumanBoxWork_g315(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n"
       "        mutantOrd = mutantOrd + 1;\n")],
     ["mutantOrd"]),
    ("SU", "a re-raising delegate helper (like GameComponentCall._componentDelegate) is called from the Degenesis worker into a boon-module function that reverts on a stored gate, then a mark is written: per-context binding of the helper's flag must keep that context's own revert input",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantGateB;\n    uint256 internal mutantMarkB;\n\n"
       "    function _mutantDelegate(address target, bytes memory payload) internal returns (bytes memory data) {\n"
       "        bool ok;\n        (ok, data) = target.delegatecall(payload);\n"
       "        if (!ok) {\n            if (data.length == 0) revert();\n"
       "            assembly (\"memory-safe\") { revert(add(data, 32), mload(data)) }\n        }\n    }\n"),
      ("contracts/modules/DegenerusGameBoonModule.sol", "    /// @notice Clear all expired boons for a player and report if any remain active.\n",
       "    function mutantBoonGate() external view {\n        require(mutantGateB == 0);\n    }\n\n    /// @notice Clear all expired boons for a player and report if any remain active.\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantBoonGate {\n    function mutantBoonGate() external view;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        _mutantDelegate(ContractAddresses.GAME_BOON_MODULE, abi.encodeWithSelector(IMutantBoonGate.mutantBoonGate.selector));\n"
       "        mutantMarkB = 1;\n")],
     ["mutantMarkB"]),
    ("SV", "a helper writes one field of the worker's gas meter from a stored value and the Degenesis worker branches on that field: a field a callee writes still flows back to its caller",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantFloorSrc;\n    uint256 internal mutantMarkF;\n\n"
       "    function _mutantBump(MineFlipGas.Meter memory m, uint256 v) internal pure {\n        m.floor = v;\n    }\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        _mutantBump(meter, mutantFloorSrc);\n        if (meter.floor == 5) mutantMarkF = 1;\n")],
     ["mutantMarkF"]),
    ("PA", "the Degenerette worker (an in-window action) stores the player-bought deity pass count: an IN_WINDOW writer of a value taken from a player-written leaf",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantWin;\n"),
      (DG, "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n",
       "    function runDegeneretteWork_g670(uint256 gasAllowance) external returns (MineFlipGas.Result memory) {\n"
       "        mutantWin = deityPassSales;\n")],
     ["mutantWin"]),
    ("PB", "the Degenesis settlement test moves above the rng check: a PRE_REQUEST action becomes selectable while a word is pending (its writes become IN_WINDOW)",
     [(ST, "        if (_degenesisSettlePending()) return MinerAction.DegenesisSettle;\n", ""),
      (ST, "        if (!_rngComplete()) {\n",
       "        if (_degenesisSettlePending()) return MinerAction.DegenesisSettle;\n        if (!_rngComplete()) {\n")],
     ["DegenesisSettle"]),
    ("PC", "an in-window selection test reads the player-bought deity pass count: an in-window guard leaf a player writes",
     [(ST, "            if (!ticketsFullyProcessed) return MinerAction.Tickets;\n",
       "            if (deityPassSales == 7) return MinerAction.Wait;\n            if (!ticketsFullyProcessed) return MinerAction.Tickets;\n")],
     ["deityPassSales"]),
    ("PD", "the Craps slot registration passes a computed (not literal) pending flag to the Game: both arms of setCrapsRngPending stay reachable from closeBattle, so the completion arm's writes (dailyComplete) keep closeBattle as a writer",
     [("contracts/JackpotBattle.sol", "            IGameCrapsPending(ContractAddresses.GAME).setCrapsRngPending_g1406(index, true);\n",
       "            IGameCrapsPending(ContractAddresses.GAME).setCrapsRngPending_g1406(index, slot != 0);\n")],
     ["setCrapsRngPending_g1406"]),
    ("PE", "a player entry runs a storage helper the crank otherwise runs only in-window (review 8a F1): its decisions must carry a PLAYER phase, not exactly IN_WINDOW",
     [("contracts/modules/GameFacade.sol", "    /// @notice Pinned table mirrors the authoritative zero/nonzero pending transition.\n",
       "    function mutantRatchetPoke(uint24 lvl) external {\n        if (_growthRatchet(lvl) == 0) revert E();\n    }\n\n"
       "    /// @notice Pinned table mirrors the authoritative zero/nonzero pending transition.\n")],
     ["mutantRatchetPoke"]),
    ("PF", "the selector's completion test is written `_rngComplete() == false` (review 8a F3): a shape the labeller cannot prove leaves both arms every phase, so the consumers keep IN_WINDOW",
     [(ST, "        if (!_rngComplete()) {\n", "        if (_rngComplete() == false) {\n")],
     ["_rngComplete() == false"]),
    ("PG", "a crank worker sizes a self-call by the gas left and re-raises a zero result before storing it (review 8a F2): a high-level call's returned amount is data, not a success flag, so the route is not a bare bounded:reraise",
     [("contracts/storage/CrapsBattleStorage.sol", "    uint64 internal _activeJackpotSlot;\n",
       "    uint64 internal _activeJackpotSlot;\n    uint256 internal mutantCursorG;\n"),
      ("contracts/CrapsInterfaces.sol", "    function finalizeBattle_g3665(",
       "    function mutantProcess_g77(uint256 budget) external returns (uint256);\n\n    function finalizeBattle_g3665("),
      ("contracts/modules/CrapsBattleCore.sol", "    function resolveRngSlot_g1079(uint64 slot, uint256 allowance) external returns (MineFlipGas.Result memory) {\n",
       "    function mutantProcess_g77(uint256 budget) external returns (uint256) {\n        if (msg.sender != address(this)) revert OnlyGame();\n        return budget / 1000;\n    }\n\n"
       "    function resolveRngSlot_g1079(uint64 slot, uint256 allowance) external returns (MineFlipGas.Result memory) {\n"),
      ("contracts/JackpotBattle.sol", "        uint64 slot = _activeJackpotSlot;\n        if (_scheduledExpired(slot)) { result.done = true; return result; }\n",
       "        uint64 slot = _activeJackpotSlot;\n        if (_scheduledExpired(slot)) { result.done = true; return result; }\n"
       "        uint256 mutantN = IReadCohortLifecycle(address(this)).mutantProcess_g77(gasleft() - 50_000);\n"
       "        if (mutantN == 0) revert MineFlipGas.InsufficientExecutionGas();\n        mutantCursorG += mutantN;\n")],
     ["mutantCursorG"]),
    ("PH", "the swallowed sDGNRS poke has a gas-gated arm that also requires a stored flag before raising InsufficientExecutionGas (review 8a F4): the arm can raise an explicit revert, so its gas condition stays in the explicit summary and the mark (after rethrowGasFailure) keeps gas in control",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSwallowMark5;\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantPoke {\n    function mutantPoke() external;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        (bool mutantOk5, bytes memory mutantData5) = ContractAddresses.SDGNRS.call(abi.encodeWithSelector(IMutantPoke.mutantPoke.selector));\n"
       "        if (!mutantOk5) {\n            MineFlipGas.rethrowGasFailure(mutantData5);\n            mutantSwallowMark5 = 1;\n        }\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n",
       "    uint256 public mutantGate;\n    uint256 internal mutantGate2;\n    uint256 internal mutantPoked;\n\n"
       "    function mutantPoke() external {\n        if (mutantGate != 0) revert Unauthorized();\n"
       "        if (gasleft() < 100_000) {\n            require(mutantGate2 == 0, \"e\");\n            revert MineFlipGas.InsufficientExecutionGas();\n        }\n"
       "        mutantPoked += 1;\n    }\n\n    receive() external payable {\n")],
     ["mutantSwallowMark5"]),
    ("PI", "a helper writes the meter's first field through a staticcall output pointer to a stored target (review 8a F5): a call opcode's output is a memory write, so the meter field after the call carries the target, and the Degenesis mark decided by it keeps the stored target",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantStampSrc6;\n    uint256 internal mutantStampMark6;\n\n"
       "    function _mutantAsmCall(MineFlipGas.Meter memory m, address t) internal view {\n"
       "        assembly (\"memory-safe\") {\n            pop(staticcall(gas(), t, 0, 0, m, 32))\n        }\n    }\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        _mutantAsmCall(meter, address(uint160(mutantStampSrc6)));\n        if (meter.floor == 7) mutantStampMark6 = 1;\n")],
     ["mutantStampMark6"]),
    ("PJ", "a helper returns a low-level call's success through a memory struct argument and the Degenesis worker decides a mark on it (review 8a F6): the target's revert inputs (its stored gate) reach the mark",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSwallowMark7;\n\n"
       "    struct MutantRes {\n        bool ok;\n    }\n\n"
       "    function _mutantCall(MutantRes memory r, address t, bytes memory d) internal {\n"
       "        (bool ok,) = t.call(d);\n        r.ok = ok;\n    }\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantPoke {\n    function mutantPoke() external;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        MutantRes memory mutantR7;\n"
       "        _mutantCall(mutantR7, ContractAddresses.SDGNRS, abi.encodeWithSelector(IMutantPoke.mutantPoke.selector));\n"
       "        if (!mutantR7.ok) mutantSwallowMark7 = 1;\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n", SDGNRS_POKE + "    receive() external payable {\n")],
     ["mutantSwallowMark7"]),
    ("PK", "the helper hands a low-level call's success back through an assembly store into a memory struct argument (review 8a F6 recheck): the outcome reaches the caller through memory, so the target's revert inputs reach the mark",
     [(ST, "    uint256[][2] internal degeneretteQueue;\n",
       "    uint256[][2] internal degeneretteQueue;\n    uint256 internal mutantSwallowMark8;\n\n"
       "    struct MutantRes8 {\n        bool ok;\n    }\n\n"
       "    function _mutantCall8(MutantRes8 memory r, address t, bytes memory d) internal {\n"
       "        (bool ok,) = t.call(d);\n        assembly (\"memory-safe\") {\n            mstore(r, ok)\n        }\n    }\n"),
      (DS, "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n",
       "import {IsDGNRS} from \"../interfaces/IsDGNRS.sol\";\n\ninterface IMutantPoke {\n    function mutantPoke() external;\n}\n"),
      (DS, "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n",
       "        MineFlipGas.Meter memory meter = MineFlipGas.start(gasAllowance);\n"
       "        MutantRes8 memory mutantR8;\n"
       "        _mutantCall8(mutantR8, ContractAddresses.SDGNRS, abi.encodeWithSelector(IMutantPoke.mutantPoke.selector));\n"
       "        if (!mutantR8.ok) mutantSwallowMark8 = 1;\n"),
      ("contracts/sDGNRS.sol", "    receive() external payable {\n", SDGNRS_POKE + "    receive() external payable {\n")],
     ["mutantSwallowMark8"]),
    ("PM", "an early selector return under `_rngRequestActive() && _rngComplete()` (review 8a F3 recheck): the arm proves predicates of different phases, so it is unlabelled and the action it returns gets every phase",
     [(ST, "        if (!_rngComplete()) {\n",
       "        if (_rngRequestActive() && _rngComplete()) return MinerAction.Craps;\n        if (!_rngComplete()) {\n")],
     ["_rngRequestActive() && _rngComplete()"]),
    ("W8", "the miner's failure arm folds word data into the unpaid gas the bounty is sized from",
     [(GM, "            if (!ok) {\n                unpaidAttemptGas = MineFlipGas.consumed(beforeCall, gasleft());\n",
       "            if (!ok) {\n                unpaidAttemptGas = MineFlipGas.consumed(beforeCall, gasleft()) "
       "^ (_lootboxWord(_rngReadBuffer()) & 1);\n")], ["GameMiner.sol:213", "GameMiner.sol:214"]),
]

# the gates run from the tree's own scripts/ (manifests, gate scripts, deployment profiles, gas pins)
# and read its contracts/ and test/ (witness bindings); test/ is never edited by a seeded bug
COPY = ["contracts", "deployments", "foundry.toml", "remappings.txt", "scope.txt", "scripts"]
LINK = ["lib", "node_modules", "test"]


def heavy(cmd, **kw):
    """Run a heavy job after free memory allows it, under the shared lock when RNG_HEAVY_LOCK
    names one (a directory created while the job runs)."""
    import time
    lock = os.environ.get("RNG_HEAVY_LOCK")
    while True:
        avail = 0
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemAvailable:"):
                avail = int(line.split()[1]) // 1024
        if avail > 16000:
            if not lock:
                break
            try:
                os.mkdir(lock)
                break
            except FileExistsError:
                pass
        time.sleep(20)
    try:
        return subprocess.run(cmd, **kw)
    finally:
        if lock:
            os.rmdir(lock)


def prepare(work: Path, mid: str, edits):
    tree = work / mid / "tree"
    if tree.exists():
        shutil.rmtree(tree)
    tree.mkdir(parents=True)
    for rel in COPY:
        src = ROOT / rel
        dst = tree / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst, ignore=shutil.ignore_patterns("__pycache__", ".audit-test-logs"))
        else:
            shutil.copy2(src, dst)
    for rel in LINK:
        os.symlink(ROOT / rel, tree / rel)
    for rel, old, new in edits:
        p = tree / rel
        text = p.read_text()
        if text.count(old) != 1:
            raise SystemExit(f"{mid}: anchor found {text.count(old)} times in {rel}: {old[:60]!r}")
        p.write_text(text.replace(old, new))
    return tree


def fast_build(tree: Path, out: Path):
    """AST-only standard-JSON build-info (the analysis reads only the AST and the ABI)."""
    solc = os.environ.get("RNG_SOLC", os.path.expanduser("~/.svm/0.8.38/solc-0.8.38"))
    settings = {"remappings": ["@openzeppelin/=node_modules/@openzeppelin/", "forge-std/=lib/forge-std/src/"],
                "optimizer": {"enabled": True, "runs": 1000}, "evmVersion": "osaka",
                "outputSelection": {"*": {"": ["ast"], "*": ["abi"]}}}
    sources = {str(p.relative_to(tree)): {"content": p.read_text()} for p in sorted((tree / "contracts").rglob("*.sol"))}
    inp = {"language": "Solidity", "sources": sources, "settings": settings}
    allow = ",".join([str(tree), str((tree / "lib").resolve()), str((tree / "node_modules").resolve())])
    r = subprocess.run([solc, "--standard-json", "--base-path", str(tree), "--allow-paths", allow],
                       input=json.dumps(inp), capture_output=True, text=True, cwd=tree)
    o = json.loads(r.stdout) if r.stdout else {}
    errs = [e for e in o.get("errors", []) if e.get("severity") == "error"]
    if r.returncode != 0 or errs or not o:
        raise SystemExit("fast build failed: " + (r.stderr or json.dumps(errs[:3]))[:2000])
    stub = {"object": "", "sourceMap": "", "linkReferences": {}}
    for cs in o.get("contracts", {}).values():
        for info in cs.values():
            info["evm"] = {"bytecode": dict(stub), "deployedBytecode": dict(stub), "methodIdentifiers": {}}
    bi = {"id": "fast", "_format": "ethers-rs-sol-build-info-1", "solcVersion": "0.8.38", "solcLongVersion": "0.8.38",
          "language": "Solidity", "source_id_to_path": {str(v["id"]): k for k, v in o["sources"].items()},
          "input": inp, "output": o}
    (out / "build-info").mkdir(parents=True, exist_ok=True)
    (out / "build-info" / "fast.json").write_text(json.dumps(bi))


def build(tree: Path, mid: str) -> Path:
    out = tree.parent / "out"
    if out.exists():
        shutil.rmtree(out)
    if os.environ.get("RNG_MUTANT_BUILD") == "fast":
        fast_build(tree, out)
        return out
    env = dict(os.environ, FOUNDRY_PROFILE="default")
    cmd = ["systemd-run", "--user", "--scope", "-q", f"--unit=rngflow-mut-{mid.lower()}-build", "-p", "MemoryMax=14G",
           "forge", "build", "--skip", "test", "--build-info", "--force", "--out", str(out),
           "--cache-path", str(tree.parent / "cache")]
    log = tree.parent / "build.log"
    for attempt in range(3):
        with log.open("w") as fh:
            r = heavy(cmd, cwd=tree, env=env, stdout=fh, stderr=subprocess.STDOUT)
        if r.returncode == 0:
            return out
        if "signal: 9" not in log.read_text():
            break
    raise SystemExit(f"{mid}: build failed (see {log})")


def analyse(tree: Path, out: Path, mid: str) -> Path:
    facts = tree.parent / "facts.json"
    if facts.exists():
        facts.unlink()
    code = ("import sys; sys.path.insert(0, %r); import rng_flow; from pathlib import Path; "
            "rng_flow.compute_facts(Path(%r), Path(%r), cache=Path(%r))"
            % (str(tree / "scripts" / "lib"), str(out), str(tree), str(facts)))
    cmd = ["systemd-run", "--user", "--scope", "-q", f"--unit=rngflow-mut-{mid.lower()}-slither", "-p", "MemoryMax=14G",
           sys.executable, "-c", code]
    log = tree.parent / "analysis.log"
    with log.open("w") as fh:
        r = heavy(cmd, cwd=tree, stdout=fh, stderr=subprocess.STDOUT)
    if r.returncode != 0 or not facts.is_file():
        raise SystemExit(f"{mid}: analysis failed (see {log})")
    return facts


def gates(facts: Path, work: Path, tag: str, regenerate: bool, tree: Path | None = None):
    """Failure records of both gates; with `regenerate`, on manifests rewritten by --write. The
    gates are the tree's own copies (default: the `tree` beside the facts), run from the tree, so
    their source checks read the mutant's contracts; a tree without them is an error, never a
    silent fall-back to this checkout."""
    tree = Path(tree) if tree is not None else Path(facts).parent / "tree"
    for rel in ("check-rng-entries.py", "check-rng-inputs.py", "rng-entry-manifest.tsv", "rng-input-manifest.tsv"):
        if not (tree / "scripts" / rel).is_file():
            raise SystemExit(f"gates: {tree / 'scripts' / rel} is missing (the gate must run on the mutant tree)")
    entries = tree / "scripts" / "rng-entry-manifest.tsv"
    inputs = tree / "scripts" / "rng-input-manifest.tsv"
    if regenerate:
        e2, i2 = work / f"{tag}-entries.tsv", work / f"{tag}-inputs.tsv"
        shutil.copy2(entries, e2)
        shutil.copy2(inputs, i2)
        entries, inputs = e2, i2
    recs = set()
    exits = {}
    unsure_rows = set()
    dlines = set()
    for gate, man in (("check-rng-entries.py", entries), ("check-rng-inputs.py", inputs)):
        out = work / f"{tag}-{gate}.json"
        cmd = [sys.executable, str(tree / "scripts" / gate), "--facts", str(facts), "--manifest", str(man),
               "--json-out", str(out)]
        if regenerate:
            cmd.append("--write")
        r = subprocess.run(cmd, cwd=tree, capture_output=True, text=True)
        exits[gate] = r.returncode
        if out.is_file():
            data = json.loads(out.read_text())
            for f in data.get("failures", []):
                if f["code"] == "I-10":
                    continue          # compared row by row below
                recs.add((gate, f["code"], f.get("d", ""), f.get("v", ""), f.get("w", ""), f["text"]))
            for pair, ds in data.get("summary", {}).get("unsure", {}).items():
                v, w = pair.split("\t")
                for d in ds:
                    unsure_rows.add((d, v, w))
    for line in Path(inputs).read_text().splitlines():
        if line.startswith("D\t"):
            dlines.add("\t".join(line.split("\t")[1:4]))
    return exits, recs, unsure_rows, dlines


def verdict(base, mut, tokens):
    """(red, evidence): a failure or UNSURE row the baseline lacks that names a token, or an
    UNSURE row naming a token on a decision whose D line (inputs, sides, level) the mutant
    changed: after regeneration a row the baseline already left unsettled still fails there."""
    _, brecs, brows, bdl = base
    exits, recs, rows, mdl = mut
    changed = {x.split("\t")[0] for x in mdl - bdl}
    ev = []
    for r in sorted(recs - brecs):
        # the record's decision, input and writer name the seeded bug; a buffer, request, list or
        # entry failure names it in its text
        where = " ".join(r[2:5]) + (" " + r[5] if r[1].startswith(("E-", "I-11", "I-12", "I-05")) else "")
        if any(t in where for t in tokens):
            ev.append(f"{r[0]} {r[1]} {r[5][:200]}")
    for d, v, w in sorted(rows - brows):
        if any(t in f"{d} {v} {w}" for t in tokens):
            ev.append(f"check-rng-inputs.py I-10 UNSURE row: {d[:140]} | {v} | {w}")
    if not ev and any(e != 0 for e in exits.values()):
        for d, v, w in sorted(rows & brows):
            if d in changed and any(t in f"{d} {v} {w}" for t in tokens):
                ev.append(f"check-rng-inputs.py I-10 UNSURE row on a changed decision: {d[:140]} | {v} | {w}")
                break
    return bool(ev), ev


def run(work: Path, only=None):
    work = Path(work).resolve()
    work.mkdir(parents=True, exist_ok=True)
    only = set(os.environ.get("RNG_MUTANTS", "").split(",")) - {""} or only
    summary = {}
    sfile = work / "summary.json"
    if sfile.is_file():
        summary = json.loads(sfile.read_text())
    base_tree = prepare(work, "BASE", [])
    base_out = build(base_tree, "BASE")
    base_facts = analyse(base_tree, base_out, "BASE")
    base = {False: gates(base_facts, work / "BASE", "pass1", False),
            True: gates(base_facts, work / "BASE", "pass2", True)}
    summary["BASE"] = {"exits": base[False][0], "failures": len(base[False][1]), "unsure_rows": len(base[False][2])}
    sfile.write_text(json.dumps(summary, indent=1))
    print(f"BASE exits {base[False][0]}; failures other than UNSURE: {len(base[False][1])}; "
          f"UNSURE rows: {len(base[False][2])}", flush=True)
    for mid, label, edits, tokens in MUTANTS:
        if only and mid not in only:
            continue
        tree = prepare(work, mid, edits)
        out = build(tree, mid)
        facts = analyse(tree, out, mid)
        res = {}
        red = True
        for regen in (False, True):
            m = gates(facts, work / mid, "pass2" if regen else "pass1", regen)
            ok, ev = verdict(base[regen], m, tokens)
            res["regenerated" if regen else "as-is"] = {"red": ok, "exits": m[0], "evidence": ev[:8]}
            red = red and ok
        summary[mid] = {"label": label, "red": red, **res}
        sfile.write_text(json.dumps(summary, indent=1))
        print(f"{mid} {'RED' if red else 'NOT ATTRIBUTABLY RED'}: {label}", flush=True)
        for k, v in res.items():
            for ln in v["evidence"][:3]:
                print(f"   {k}: {ln}", flush=True)
        shutil.rmtree(tree / "contracts", ignore_errors=True)
        shutil.rmtree(out, ignore_errors=True)
    mids = [m for m, *_ in MUTANTS if not only or m in only]
    return 0 if mids and all(summary.get(m, {}).get("red") for m in mids) else 1
