// phys_joints_wasm.mjs — run a cart in web/lila.wasm and dump SRAM + state hash.
// Usage: node scripts/phys_joints_wasm.mjs <cart.libyte> <frames> <sram-out>
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = process.env.LILA_WASM || path.join(ROOT, "web/lila.wasm");
const [cart, framesArg, sramOut] = process.argv.slice(2);
if (!cart || !framesArg || !sramOut) {
  console.error("usage: phys_joints_wasm.mjs <cart.libyte> <frames> <sram-out>");
  process.exit(2);
}
const frames = parseInt(framesArg, 10);
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
const rc = ex.lila_init(ptr, blob.length);
if (rc !== 0) {
  console.log(`E_WASM_INIT rc=${rc}`);
  process.exit(3);
}
for (let f = 0; f < frames; f++) ex.lila_frame();
const hash = BigInt.asUintN(64, BigInt(ex.lila_state_hash()))
  .toString(16).toUpperCase().padStart(16, "0");
const sram = new Uint8Array(ex.memory.buffer, ex.lila_sram_ptr(), 256);
fs.writeFileSync(sramOut, Buffer.from(sram));
console.log(`END frames=${frames} hash=0x${hash} sram=${sramOut} bytes=${sram.length}`);
