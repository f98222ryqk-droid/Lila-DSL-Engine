// F3 Wasm kernel-surface runner. Reads records <IQQQQ (op, ah, al, bh, bl)
// and writes <QQ (hi, lo) results. Node returns i64 exports as signed BigInt;
// BigInt.asUintN(64, ...) recovers the raw bits.
import fs from "fs";
const [wasmPath, vecPath, outPath] = process.argv.slice(2);
const bytes = fs.readFileSync(wasmPath);
const { instance } = await WebAssembly.instantiate(bytes, {});
const ex = instance.exports;
const vec = fs.readFileSync(vecPath);
const n = Math.floor(vec.length / 36);
const out = Buffer.alloc(n * 16);
for (let i = 0; i < n; i++) {
  const off = i * 36;
  const op = vec.readUInt32LE(off);
  const ah = vec.readBigUInt64LE(off + 4);
  const al = vec.readBigUInt64LE(off + 12);
  const bh = vec.readBigUInt64LE(off + 20);
  const bl = vec.readBigUInt64LE(off + 28);
  const hi = BigInt.asUintN(64, ex.f3_eval_wasm(op, ah, al, bh, bl));
  const lo = BigInt.asUintN(64, ex.f3_eval_lo());
  out.writeBigUInt64LE(hi, i * 16);
  out.writeBigUInt64LE(lo, i * 16 + 8);
}
fs.writeFileSync(outPath, out);
