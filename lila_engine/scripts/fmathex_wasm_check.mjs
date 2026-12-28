// scripts/fmathex_wasm_check.mjs — run the F2 kernel evaluation surface in
// the Wasm build and write result bits for every input record.
// Usage: node fmathex_wasm_check.mjs <fmathex_eval.wasm> <vec.bin> <out.bin>
// vec.bin records: <u32 op><u64 a><u64 b> (little-endian, 20 bytes each)
// out.bin records: <u64 result> (8 bytes each)
import fs from "fs";

const [wasmPath, vecPath, outPath] = process.argv.slice(2);
const bytes = fs.readFileSync(wasmPath);
const { instance } = await WebAssembly.instantiate(bytes, {});
const f = instance.exports.f2_eval;
const vec = fs.readFileSync(vecPath);
const n = Math.floor(vec.length / 20);
const out = Buffer.allocUnsafe(n * 8);
const dvIn = new DataView(vec.buffer, vec.byteOffset, vec.byteLength);
const dvOut = new DataView(out.buffer, out.byteOffset, out.byteLength);
for (let i = 0; i < n; i++) {
  const off = i * 20;
  const op = dvIn.getUint32(off, true);
  const a = dvIn.getBigUint64(off + 4, true);
  const b = dvIn.getBigUint64(off + 12, true);
  const r = f(op, a, b);
  dvOut.setBigUint64(i * 8, BigInt.asUintN(64, r), true);
}
fs.writeFileSync(outPath, out);
console.log(`wasm_eval_calls=${n}`);
