// F5b Wasm kernel-surface runner. Records <IIQQ (kind, op, a, b):
// kind 0 = q32.zig Q32.32, kind 1 = core.zig i64, kind 2 = legacy Q24.8.
// Writes <Q result bits. Node returns i64 as signed BigInt; asUintN recovers bits.
import fs from "fs";
const [wasmPath, vecPath, outPath] = process.argv.slice(2);
const bytes = fs.readFileSync(wasmPath);
const { instance } = await WebAssembly.instantiate(bytes, {});
const ex = instance.exports;
const vec = fs.readFileSync(vecPath);
const n = Math.floor(vec.length / 24);
const out = Buffer.alloc(n * 8);
for (let i = 0; i < n; i++) {
  const off = i * 24;
  const kind = vec.readUInt32LE(off);
  const op = vec.readUInt32LE(off + 4);
  const a = vec.readBigUInt64LE(off + 8);
  const b = vec.readBigUInt64LE(off + 16);
  let r;
  if (kind === 0) r = BigInt.asUintN(64, ex.f5b_q32_wasm(op, BigInt.asIntN(64, a), BigInt.asIntN(64, b)));
  else if (kind === 1) r = BigInt.asUintN(64, ex.f5b_i64_wasm(op, a, b));
  else r = BigInt(ex.f5b_legacy_wasm(op, Number(BigInt.asIntN(32, a)), Number(BigInt.asIntN(32, b))) >>> 0);
  out.writeBigUInt64LE(r, i * 8);
}
fs.writeFileSync(outPath, out);
