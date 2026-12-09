import { keccak256 } from "ethers";

// Runtime bytecode comparison for deployment verification.
//
// A Solidity runtime ends with a CBOR metadata trailer followed by its 2-byte big-endian length.
// Immutable values are written into the runtime at construction, so an on-chain runtime differs
// from the compiler's runtime exactly at the ranges listed in `immutableReferences`.
// The comparison strips the trailer from both sides, requires both trailers to have the same
// length, zeroes the immutable ranges on both sides and requires the rest to be byte-identical.
// Whether the trailers are equal and the immutable values are returned, never ignored silently.

export function hexToBytes(hex, what = "bytecode") {
  if (typeof hex !== "string") throw new Error(`${what}: not a hex string`);
  const body = hex.startsWith("0x") || hex.startsWith("0X") ? hex.slice(2) : hex;
  if (body.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(body)) throw new Error(`${what}: malformed hex`);
  return Uint8Array.from(Buffer.from(body, "hex"));
}

export function bytesToHex(bytes) {
  return `0x${Buffer.from(bytes).toString("hex")}`;
}

/**
 * Split a runtime into code and metadata trailer. The trailer is the CBOR map plus the 2-byte
 * length that closes every Solidity runtime; anything that does not parse as one is an error.
 * @returns {{code: Uint8Array, trailer: Uint8Array}}
 */
export function splitMetadata(bytes, what = "bytecode") {
  if (bytes.length < 3) throw new Error(`${what}: too short for a metadata trailer`);
  const cborLength = (bytes[bytes.length - 2] << 8) | bytes[bytes.length - 1];
  const trailerLength = cborLength + 2;
  if (cborLength === 0 || trailerLength > bytes.length) {
    throw new Error(`${what}: metadata trailer length ${cborLength} does not fit the code`);
  }
  const start = bytes.length - trailerLength;
  // solc emits a CBOR map (major type 5, additional info 1..23) first.
  if ((bytes[start] & 0xe0) !== 0xa0 || (bytes[start] & 0x1f) === 0) {
    throw new Error(`${what}: metadata trailer does not start with a CBOR map`);
  }
  return { code: bytes.slice(0, start), trailer: bytes.slice(start) };
}

/**
 * Flatten solc's immutableReferences ({astId: [{start, length}]}) into sorted, validated ranges.
 * Every range must lie inside `codeLength` and no two ranges may overlap.
 */
export function immutableRanges(immutableReferences, codeLength) {
  const ranges = [];
  for (const [astId, list] of Object.entries(immutableReferences ?? {})) {
    for (const { start, length } of list) {
      if (!Number.isInteger(start) || !Number.isInteger(length) || start < 0 || length <= 0) {
        throw new Error(`immutable ${astId}: invalid range ${start}+${length}`);
      }
      if (start + length > codeLength) {
        throw new Error(`immutable ${astId}: range ${start}+${length} exceeds code length ${codeLength}`);
      }
      ranges.push({ astId, start, length });
    }
  }
  ranges.sort((a, b) => a.start - b.start || a.length - b.length);
  for (let i = 1; i < ranges.length; i++) {
    if (ranges[i].start < ranges[i - 1].start + ranges[i - 1].length) {
      throw new Error(`immutable ranges overlap at offset ${ranges[i].start}`);
    }
  }
  return ranges;
}

/** Copy of `code` with every range zeroed. */
export function maskRanges(code, ranges) {
  const masked = code.slice();
  for (const { start, length } of ranges) masked.fill(0, start, start + length);
  return masked;
}

function firstDifference(a, b) {
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) if (a[i] !== b[i]) return i;
  return -1;
}

/**
 * Split the input of a contract-creation transaction into the reference creation code and the
 * ABI-encoded constructor arguments. The input must start with the whole reference creation code
 * (metadata trailer included) byte for byte; the remainder is returned for the caller to decode.
 * @returns {{ok: boolean, reason?: string, args: string}}
 */
export function splitCreationInput(inputHex, creationHex) {
  const input = hexToBytes(inputHex, "creation input");
  const creation = hexToBytes(creationHex, "reference creation code");
  if (creation.length === 0) throw new Error("reference creation code is empty");
  if (input.length < creation.length) {
    return { ok: false, reason: `input of ${input.length} bytes is shorter than the creation code (${creation.length})`, args: "0x" };
  }
  const offset = firstDifference(input.subarray(0, creation.length), creation);
  if (offset >= 0) {
    return { ok: false, reason: `creation code differs at offset ${offset} of ${creation.length}`, args: "0x" };
  }
  return { ok: true, args: bytesToHex(input.subarray(creation.length)) };
}

/**
 * Compare an on-chain runtime with the reference runtime from the compiler.
 *
 * @param {string} onchainHex eth_getCode result
 * @param {string} referenceHex compiler deployedBytecode (no link references)
 * @param {object} immutableReferences solc immutableReferences for that contract
 * @returns {{ok: boolean, reason?: string, onchainSize: number, strippedSize: number,
 *   keccakStripped: string, trailerEqual: boolean, immutables: object[]}}
 */
export function compareRuntime(onchainHex, referenceHex, immutableReferences) {
  const onchain = hexToBytes(onchainHex, "on-chain code");
  const base = { onchainSize: onchain.length, strippedSize: 0, keccakStripped: "", trailerEqual: false, immutables: [] };
  if (onchain.length === 0) return { ...base, ok: false, reason: "no code at the address" };
  const reference = hexToBytes(referenceHex, "reference code");
  if (reference.length === 0) throw new Error("reference code is empty");

  let chain;
  try {
    chain = splitMetadata(onchain, "on-chain code");
  } catch (error) {
    return { ...base, ok: false, reason: error.message };
  }
  const ref = splitMetadata(reference, "reference code");
  const result = {
    ...base,
    strippedSize: chain.code.length,
    keccakStripped: keccak256(chain.code),
    trailerEqual: Buffer.compare(Buffer.from(chain.trailer), Buffer.from(ref.trailer)) === 0,
  };
  // The same compiler and settings emit a trailer of one fixed length; only its hashes may differ.
  if (chain.trailer.length !== ref.trailer.length) {
    return {
      ...result,
      ok: false,
      reason: `metadata trailer length ${chain.trailer.length} differs from reference ${ref.trailer.length}`,
    };
  }
  if (chain.code.length !== ref.code.length) {
    return {
      ...result,
      ok: false,
      reason: `code length ${chain.code.length} differs from reference ${ref.code.length} ` +
        `(${chain.code.length > ref.code.length ? "extra" : "missing"} ` +
        `${Math.abs(chain.code.length - ref.code.length)} bytes)`,
    };
  }
  const ranges = immutableRanges(immutableReferences, ref.code.length);
  result.immutables = ranges.map(({ astId, start, length }) => ({
    astId,
    start,
    length,
    value: bytesToHex(chain.code.slice(start, start + length)),
  }));
  const offset = firstDifference(maskRanges(chain.code, ranges), maskRanges(ref.code, ranges));
  if (offset >= 0) {
    return {
      ...result,
      ok: false,
      reason: `first difference at offset ${offset}: on-chain 0x${chain.code[offset].toString(16).padStart(2, "0")}, ` +
        `reference 0x${ref.code[offset].toString(16).padStart(2, "0")}`,
    };
  }
  return { ...result, ok: true };
}
