import assert from "node:assert/strict";
import { test } from "node:test";
import { parseArtifact } from "../src/artifact.ts";
import { mask, metadataLength, withoutMetadata } from "../src/bytecode.ts";
import { compareCode, compareWithArtifact } from "../src/compare.ts";

// {"ipfs": h'1220' + 32 bytes, "solc": h'00081c'}, the shape solc 0.8 writes, followed by its length.
const metadata = (fill: string) => `a2646970667358221220${fill.repeat(32)}64736f6c634300081c0033`;
const body = "6080604052348015600e575f5ffd5b50";

test("metadata is recognised and removed", () => {
  assert.equal(metadataLength(body + metadata("11")), 0x33 + 2);
  assert.equal(withoutMetadata("0x" + body + metadata("11")), body);
});

test("code that only looks like it ends in metadata is left alone", () => {
  for (const code of ["", "00", "deadbeef0000", body, "a1ffffff0004", "ffff"]) {
    assert.equal(withoutMetadata(code), code);
  }
});

test("two builds that differ in metadata match, but not exactly", () => {
  const r = compareCode(body + metadata("11"), body + metadata("22"));
  assert.deepEqual([r.match, r.exact, r.firstDifference], [true, false, null]);
  assert.equal(compareCode(body, "0x" + body.toUpperCase()).exact, true);
});

test("a changed byte is found and located", () => {
  const changed = body.slice(0, 10) + "ff" + body.slice(12);
  const r = compareCode(body, changed);
  assert.deepEqual([r.match, r.firstDifference], [false, 5]);
  assert.equal(compareCode(body, body + "00").firstDifference, body.length / 2);
});

test("immutables are ignored and reported, everything else still counts", () => {
  const artifact = parseArtifact({
    deployedBytecode: {
      object: "0x6080" + "00".repeat(32) + "5b50",
      immutableReferences: { "42": [{ start: 2, length: 32 }] },
      linkReferences: {},
    },
  });
  const value = "00".repeat(12) + "ab".repeat(20);
  const good = compareWithArtifact("0x6080" + value + "5b50", artifact);
  assert.equal(good.match, true);
  assert.deepEqual(good.immutables, [{ at: 2, value: "0x" + value }]);

  assert.equal(compareWithArtifact("0x6080" + value + "5b51", artifact).match, false);
  assert.equal(compareWithArtifact("0x6080", artifact).match, false);
  assert.deepEqual(compareWithArtifact("0x6080", artifact).immutables, []);
});

test("unlinked libraries are ignored and reported", () => {
  const artifact = parseArtifact({
    deployedBytecode: "0x73" + "__$" + "a".repeat(34) + "$__" + "50",
    deployedLinkReferences: { "src/L.sol": { L: [{ start: 1, length: 20 }] } },
  });
  const r = compareWithArtifact("0x73" + "cd".repeat(20) + "50", artifact);
  assert.equal(r.match, true);
  assert.deepEqual(r.libraries, [{ at: 1, value: "0x" + "cd".repeat(20) }]);
});

test("unusable artifacts are refused", () => {
  assert.throws(() => parseArtifact({ deployedBytecode: { object: "0x" } }), /interface or an abstract/);
  assert.throws(() => parseArtifact({}), /no deployed bytecode/);
  assert.throws(() => mask("0x00", [{ start: 0, length: 2 }]), RangeError);
});
