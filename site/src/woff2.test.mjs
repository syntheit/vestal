import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { brotliDecompressSync } from "node:zlib";
import { parseFont } from "../fontsubset.mjs";
import { toWOFF2 } from "../woff2.mjs";

test("a WOFF2 file holds the tables of its TrueType file", async () => {
  const ttf = readFileSync(new URL("../../Resources/fonts/ibm-plex-mono/IBMPlexMono-Regular.ttf", import.meta.url));
  const out = await toWOFF2(ttf);
  assert.equal(out.toString("latin1", 0, 4), "wOF2");
  assert.equal(out.readUInt32BE(8), out.length);
  assert.equal(out.readUInt32BE(16), ttf.length);
  const tables = parseFont(ttf).tables;
  assert.equal(out.readUInt16BE(12), tables.size);
  let p = 48;
  const lengths = [];
  for (let i = 0; i < tables.size; i++) {
    const flags = out[p], tag = out.toString("latin1", p + 1, p + 5);
    assert.equal(flags, tag === "glyf" || tag === "loca" ? 0xff : 0x3f);
    p += 5;
    let n = 0;
    do n = n * 128 + (out[p] & 127); while (out[p++] & 128);
    lengths.push([tag, n]);
  }
  const data = brotliDecompressSync(out.subarray(p, p + out.readUInt32BE(20)));
  let at = 0;
  for (const [tag, n] of lengths) {
    assert.ok(data.subarray(at, at + n).equals(tables.get(tag)), tag);
    at += n;
  }
  assert.equal(at, data.length);
});
