// scripts/wasm_oriented_box.mjs — run a cart on the WAsm SIMD module
// (runtime/wasm.wasm) and print the packed tile-hit hash and state hash.
//
//   node scripts/wasm_oriented_box.mjs <wasm> <cart.libyte> [frames]
//
// The hit hash is FNV-1a 64 over each tile's packed Hit rows (40 B per lane),
// ty outer / tx inner — the same bytes `--hit-hash` hashes in the native
// runner, so the two numbers compare directly.
import fs from "node:fs";

const wasmPath = process.argv[2];
const cartPath = process.argv[3];
const frames = parseInt(process.argv[4] ?? "4", 10);
if (!wasmPath || !cartPath) {
  console.error("usage: node scripts/wasm_oriented_box.mjs <wasm> <cart.libyte> [frames]");
  process.exit(2);
}
const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), {});
const ex = instance.exports;
const blob = fs.readFileSync(cartPath);
const bp = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, bp, blob.length).set(blob);
if (ex.lila_init(bp, blob.length) !== 0) {
  console.error("wasm init failed");
  process.exit(2);
}
for (let f = 0; f < frames; f++) ex.lila_frame();

const scratch = ex.memory.buffer.byteLength;
ex.memory.grow(8);
const buf = () => ex.memory.buffer;
const tileOut = scratch + 256;
ex.lila_mosaic_tiles(scratch);
const dv = new DataView(buf());
const ntx = dv.getUint32(scratch, true);
const nty = dv.getUint32(scratch + 4, true);
let h = 0xcbf29ce484222325n;
let bytes = 0n;
for (let ty = 0; ty < nty; ty++) {
  for (let tx = 0; tx < ntx; tx++) {
    const rows = ex.lila_mosaic_render_tile(tx, ty, tileOut, 1024, 0);
    if (rows <= 0) {
      console.error("wasm tile render failed", tx, ty, rows);
      process.exit(3);
    }
    const u8 = new Uint8Array(buf(), tileOut, rows * 40);
    for (let i = 0; i < u8.length; i++) {
      h ^= BigInt(u8[i]);
      h = (h * 0x100000001b3n) & 0xffffffffffffffffn;
    }
    bytes += BigInt(u8.length);
  }
}
const state = BigInt.asUintN(64, BigInt(ex.lila_state_hash()));
const hex = (v) => "0x" + v.toString(16).toUpperCase().padStart(16, "0");
console.log(
  `wasm: tiles=${ntx}x${nty} bytes=${bytes} hits=${hex(h)} state=${hex(state)}`
);
