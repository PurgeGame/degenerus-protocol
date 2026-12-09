import { expect } from "chai";
import { keccak256 } from "ethers";
import {
  bytesToHex,
  compareRuntime,
  hexToBytes,
  immutableRanges,
  maskRanges,
  splitCreationInput,
  splitMetadata,
} from "../../scripts/lib/bytecodeCompare.js";

// Synthetic runtime: `body` followed by a CBOR-looking trailer and its 2-byte length.
const CBOR = [0xa2, 0x64, 0x69, 0x70, 0x66, 0x73, 0x58, 0x22, 0x01, 0x02, 0x03];
function runtime(body, cbor = CBOR) {
  return bytesToHex(Uint8Array.from([...body, ...cbor, cbor.length >> 8, cbor.length & 0xff]));
}
const body = Array.from({ length: 64 }, (_, i) => (i * 7 + 1) & 0xff);

describe("Runtime bytecode comparison helper", function () {
  it("splits the metadata trailer and keeps the code", function () {
    const { code, trailer } = splitMetadata(hexToBytes(runtime(body)));
    expect(Array.from(code)).to.deep.equal(body);
    expect(trailer.length).to.equal(CBOR.length + 2);
  });

  it("rejects trailers that do not parse", function () {
    expect(() => splitMetadata(hexToBytes("0x0000"))).to.throw("too short");
    expect(() => splitMetadata(hexToBytes("0x60600000"))).to.throw("does not fit");
    expect(() => splitMetadata(hexToBytes("0x60600fff"))).to.throw("does not fit");
    // length 3 points at 0x60, which is not a CBOR map
    expect(() => splitMetadata(hexToBytes("0x606060600003"))).to.throw("CBOR map");
  });

  it("accepts identical code", function () {
    const result = compareRuntime(runtime(body), runtime(body), {});
    expect(result.ok).to.equal(true);
    expect(result.trailerEqual).to.equal(true);
    expect(result.strippedSize).to.equal(64);
    expect(result.keccakStripped).to.equal(keccak256(Uint8Array.from(body)));
  });

  it("ignores a different metadata trailer but reports it", function () {
    const other = [...CBOR.slice(0, -1), 0x99];
    const result = compareRuntime(runtime(body, other), runtime(body), {});
    expect(result.ok).to.equal(true);
    expect(result.trailerEqual).to.equal(false);
  });

  it("fails a trailer of another length, which could hide appended bytes", function () {
    // the code part is identical; the on-chain trailer carries four extra bytes
    const longer = [...CBOR, 0xde, 0xad, 0xbe, 0xef];
    const result = compareRuntime(runtime(body, longer), runtime(body), {});
    expect(result.ok).to.equal(false);
    expect(result.reason).to.contain("metadata trailer length 17 differs from reference 13");
    // and a shorter one that moves bytes of the code into the trailer
    const shorter = compareRuntime(runtime(body.slice(0, -2), [...CBOR.slice(0, 1), ...body.slice(-2), ...CBOR.slice(1)]), runtime(body), {});
    expect(shorter.ok).to.equal(false);
  });

  it("masks immutable ranges on both sides and prints their values", function () {
    const refs = { 7: [{ start: 10, length: 4 }, { start: 40, length: 2 }] };
    const onchain = body.slice();
    onchain.splice(10, 4, 0xde, 0xad, 0xbe, 0xef);
    onchain.splice(40, 2, 0x12, 0x34);
    const result = compareRuntime(runtime(onchain), runtime(body), refs);
    expect(result.ok).to.equal(true);
    expect(result.immutables).to.deep.equal([
      { astId: "7", start: 10, length: 4, value: "0xdeadbeef" },
      { astId: "7", start: 40, length: 2, value: "0x1234" },
    ]);
    // the stripped keccak covers the code as deployed, immutables included
    expect(result.keccakStripped).to.equal(keccak256(Uint8Array.from(onchain)));
  });

  it("fails a byte changed outside the immutable ranges", function () {
    const refs = { 7: [{ start: 10, length: 4 }] };
    const onchain = body.slice();
    onchain[30] ^= 1;
    const result = compareRuntime(runtime(onchain), runtime(body), refs);
    expect(result.ok).to.equal(false);
    expect(result.reason).to.contain("first difference at offset 30");
  });

  it("fails a byte changed just outside an immutable range", function () {
    const refs = { 7: [{ start: 10, length: 4 }] };
    for (const offset of [9, 14]) {
      const onchain = body.slice();
      onchain[offset] ^= 1;
      expect(compareRuntime(runtime(onchain), runtime(body), refs).ok, `offset ${offset}`).to.equal(false);
    }
  });

  it("fails missing code, an extra byte and a missing byte", function () {
    expect(compareRuntime("0x", runtime(body), {}).reason).to.equal("no code at the address");
    const extra = compareRuntime(runtime([...body, 0x00]), runtime(body), {});
    expect(extra.ok).to.equal(false);
    expect(extra.reason).to.contain("extra 1 bytes");
    const missing = compareRuntime(runtime(body.slice(1)), runtime(body), {});
    expect(missing.ok).to.equal(false);
    expect(missing.reason).to.contain("missing 1 bytes");
    // a byte appended after the trailer destroys the trailer
    const appended = compareRuntime(`${runtime(body)}00`, runtime(body), {});
    expect(appended.ok).to.equal(false);
  });

  it("rejects invalid immutable ranges", function () {
    expect(() => immutableRanges({ 1: [{ start: 60, length: 8 }] }, 64)).to.throw("exceeds code length");
    expect(() => immutableRanges({ 1: [{ start: 4, length: 8 }], 2: [{ start: 8, length: 8 }] }, 64)).to.throw("overlap");
    expect(() => immutableRanges({ 1: [{ start: 4, length: 0 }] }, 64)).to.throw("invalid range");
  });

  it("splits a creation input into the exact creation code and the arguments", function () {
    const creation = runtime(body);
    expect(splitCreationInput(creation, creation)).to.deep.equal({ ok: true, args: "0x" });
    expect(splitCreationInput(`${creation}${"00".repeat(31)}01`, creation)).to.deep.equal({ ok: true, args: `0x${"00".repeat(31)}01` });
    // one byte of the creation code changed, including inside its metadata trailer
    for (const offset of [0, 30, 64 + 3]) {
      const bytes = hexToBytes(creation);
      bytes[offset] ^= 1;
      const result = splitCreationInput(`${bytesToHex(bytes)}01`, creation);
      expect(result.ok, `offset ${offset}`).to.equal(false);
      expect(result.reason).to.contain(`differs at offset ${offset}`);
    }
    expect(splitCreationInput(creation.slice(0, -2), creation).reason).to.contain("shorter");
    expect(() => splitCreationInput(creation, "0x")).to.throw("empty");
  });

  it("masks without touching the input", function () {
    const code = Uint8Array.from([1, 2, 3, 4]);
    const masked = maskRanges(code, [{ start: 1, length: 2 }]);
    expect(Array.from(masked)).to.deep.equal([1, 0, 0, 4]);
    expect(Array.from(code)).to.deep.equal([1, 2, 3, 4]);
  });
});
