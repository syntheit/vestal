// A TrueType font as WOFF2, with node's own Brotli: the same tables, none of them
// transformed (https://www.w3.org/TR/WOFF2/).

import { brotliCompress, constants } from "node:zlib";
import { promisify } from "node:util";
import { parseFont } from "./fontsubset.mjs";

const compress = promisify(brotliCompress);

// UIntBase128: seven bits a byte, the highest first; all but the last byte have the top bit set.
function base128(n) {
  const bytes = [n & 127];
  while ((n = Math.floor(n / 128))) bytes.unshift((n & 127) | 128);
  return Buffer.from(bytes);
}

export async function toWOFF2(ttf) {
  const tables = [...parseFont(ttf).tables];
  const directory = Buffer.concat(tables.flatMap(([tag, data]) =>
    // A table named by its tag (63); version 3 of glyf and loca is the untransformed one.
    [Buffer.from([63 | (tag === "glyf" || tag === "loca" ? 3 << 6 : 0)]), Buffer.from(tag, "latin1"), base128(data.length)]));
  const all = Buffer.concat(tables.map(([, data]) => data));
  const data = await compress(all, { params: {
    [constants.BROTLI_PARAM_MODE]: constants.BROTLI_MODE_FONT, [constants.BROTLI_PARAM_SIZE_HINT]: all.length,
  } });
  const out = Buffer.alloc((48 + directory.length + data.length + 3) & ~3);
  out.write("wOF2", 0, "latin1");
  out.writeUInt32BE(0x00010000, 4); // TrueType outlines
  out.writeUInt32BE(out.length, 8);
  out.writeUInt16BE(tables.length, 12);
  out.writeUInt32BE(tables.reduce((n, [, t]) => n + 16 + ((t.length + 3) & ~3), 12), 16); // as a TrueType file
  out.writeUInt32BE(data.length, 20);
  directory.copy(out, 48);
  data.copy(out, 48 + directory.length);
  return out;
}
