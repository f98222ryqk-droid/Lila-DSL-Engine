// Slice 5 helper: run a cart in web/lila.wasm with an input movie and print
// the hidden __dom_aux summary in the same field shape as the Zig runner's
// `domaux:` probe and lila_aot_diff.c's `DOM_AUDIO` line.
// Usage: node scripts/wasm_dom_aux.mjs <cart.libyte> <frames> <movie>
import fs from "node:fs";
import path from "node:path";
const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = path.join(ROOT, "web/lila.wasm");
const [cart, framesArg, moviePath] = process.argv.slice(2);
const frames = parseInt(framesArg ?? "360", 10);
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
const rc = ex.lila_init(ptr, blob.length);
if (rc !== 0) { console.log(`E_WASM_INIT rc=${rc}`); process.exit(3); }
let masks = [];
if (moviePath) {
  masks = fs.readFileSync(moviePath, "utf8").split(/\r?\n/).map((l) => l.trim())
    .filter((l) => l.length > 0 && !l.startsWith("#")).map((l) => parseInt(l, 16) >>> 0);
}
for (let f = 0; f < frames; f++) {
  ex.lila_input_set(f < masks.length ? masks[f] : 0);
  ex.lila_frame();
}
const eng = ex.lila_mem_ptr();
const dv = new DataView(ex.memory.buffer);
const n = ex.lila_mem_size() >>> 2;
let base = -1;
for (let i = 0; i + 32 < n; i++) {
  if (dv.getFloat32(eng + i * 4, true) === 209.0 &&
      dv.getFloat32(eng + (i + 1) * 4, true) === 152.0 &&
      dv.getFloat32(eng + (i + 2) * 4, true) === 1.0) { base = i; break; }
}
const hash = BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
if (base < 0) { console.log(`WASM_AUX found=0 hash=${hash}`); process.exit(1); }
const u = (i) => dv.getUint32(eng + (base + i) * 4, true) >>> 0;
const f = (i) => dv.getFloat32(eng + (base + i) * 4, true);
const h = ((BigInt(u(25)) << 32n) | BigInt(u(24))).toString(16).toUpperCase().padStart(16, "0");
console.log(`WASM_AUX found=1 hash=${hash} audio_hash=${h} canvas_frame=${Math.round(f(3))} quads=${Math.round(f(30))} grads=${Math.round(f(31))} polls=${Math.round(f(12))} touch_starts=${Math.round(f(13))} touch_moves=${Math.round(f(14))} touch_ends=${Math.round(f(15))} key_down=${u(7).toString(16).toUpperCase().padStart(8, "0")} key_press=${u(8).toString(16).toUpperCase().padStart(8, "0")} touch_phase=${Math.round(f(9))} audio_samples=${Math.round(f(26))} audio_peak=${f(28).toFixed(4)}`);
