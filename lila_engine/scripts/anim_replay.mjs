// scripts/anim_replay.mjs — run an animation fixture cart in Wasm SIMD for N
// frames and print the AnimState tick/h/y saved into SRAM plus state hash.
// Usage: node scripts/anim_replay.mjs <cart> <frames>
import fs from "node:fs";
import path from "node:path";
const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = process.env.LILA_WASM || path.join(ROOT, "web/lila.wasm");
const [cart, framesArg] = process.argv.slice(2);
const frames = parseInt(framesArg, 10);
if (!cart || !Number.isFinite(frames) || frames < 0) {
  console.error("usage: node scripts/anim_replay.mjs <cart> <frames>");
  process.exit(2);
}
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
if (ex.lila_init(ptr, blob.length) !== 0) {
  console.error("E_ANIM_WASM_INIT");
  process.exit(1);
}
for (let f = 0; f < frames; f++) ex.lila_frame();
const sptr = ex.lila_sram_ptr();
const dv = new DataView(ex.memory.buffer);
const tick = dv.getInt32(sptr + 0, true);
const h = dv.getInt32(sptr + 4, true);
const y = dv.getInt32(sptr + 8, true);
const hash = BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
console.log(`ANIM_WASM frames=${frames} tick=${tick} h_raw=${h} y_raw=${y} hash=0x${hash}`);
