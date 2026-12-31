// Test-side encoders for the box purchase input that purchase()'s third parameter carries:
// [quantity:7][kind:2][customUnits:21][quantityHigh:3], quantity 1..1,000; kind 0 small, 1 medium,
// 2 large, 3 custom; custom units in 0.001 ETH (10..2,000,000). Decoders read the stored 85-bit
// queue entry (LB_* layout in DegenerusGameStorage), three entries per storage word: logical
// position p sits in word p / 3 at bit (p % 3) * 85. One box type per purchase; each purchase
// appends one entry per 50 boxes.
"use strict";

const SCALE = 10n ** 15n; // LB_VALUE_UNIT (0.001 ETH)
const UNITS_MIN = 10n;
const UNITS_MAX = 2_000_000n;
const KIND = { small: 0n, custom: 3n };
const ENTRY_BITS = 85n;
const ENTRY_MASK = (1n << 85n) - 1n;
const SCORE_CODE_EXACT = 2042n;
const SCORE_CODE_STEP = 14n;

function boInput(kind, qty, units = 0n) {
  const q = BigInt(qty);
  return (q & 0x7fn) | (BigInt(kind) << 7n) | (BigInt(units) << 9n) | ((q >> 7n) << 30n);
}

function _count(n, label) {
  const c = BigInt(n);
  if (c === 0n || c > 1000n) throw new Error(`${label}: count ${c}`);
  return c;
}

function boCustoms(n, wei) {
  const w = BigInt(wei);
  if (w % SCALE !== 0n || w / SCALE < UNITS_MIN || w / SCALE > UNITS_MAX) {
    throw new Error(`boCustoms: size ${w} is not a whole 0.001 ETH in 0.01..2,000 ETH`);
  }
  return boInput(KIND.custom, _count(n, "boCustoms"), w / SCALE);
}

function boCustom(wei) {
  return boCustoms(1n, wei);
}

// Floors to 0.001 ETH; 0 (no box) below one unit. The contract rejects customs below 10 units.
function boCustomFloor(wei) {
  const units = BigInt(wei) / SCALE;
  return units === 0n ? 0n : boInput(KIND.custom, 1n, units);
}

function boSmalls(n) {
  return boInput(KIND.small, _count(n, "boSmalls"));
}

function scoreFromCode(code) {
  const c = BigInt(code);
  return c <= SCORE_CODE_EXACT ? c : SCORE_CODE_EXACT + (c - SCORE_CODE_EXACT) * SCORE_CODE_STEP;
}

// ---- stored entry decoders (LB_* layout in DegenerusGameStorage) ----

function boDecode(entry) {
  const x = BigInt(entry);
  const units = (x >> 32n) & 0x1fffffn;
  const code = (x >> 53n) & 0xfffn;
  return {
    walletId: x & 0xffffffffn,
    units,
    sizeWei: units * SCALE,
    scoreCode: code,
    score: scoreFromCode(code),
    boostBps: (x >> 65n) & 0xfffn,
    count: (x >> 77n) & 0x7fn,
    distress: ((x >> 84n) & 1n) === 1n,
    highBits: x >> 85n, // always zero in a decoded entry
  };
}

function boCount(entry) {
  return boDecode(entry).count;
}

// Nominal wei a stored entry represents (quantity x per-box value).
function boNominal(entry) {
  const d = boDecode(entry);
  return d.count * d.sizeWei;
}

// ---- queue addressing ----

function boLane(physicalWord, position) {
  return (BigInt(physicalWord) >> ((BigInt(position) % 3n) * ENTRY_BITS)) & ENTRY_MASK;
}

export {
  boCustom,
  boCustomFloor,
  boSmalls,
  boCount,
  boLane,
  boNominal,
  boDecode,
};
