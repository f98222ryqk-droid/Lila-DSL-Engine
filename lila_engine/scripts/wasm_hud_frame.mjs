// wasm_hud_frame.mjs — run the Slice C1 HUD cart in web/lila.wasm.
//
// Usage: node scripts/wasm_hud_frame.mjs <cart.libyte> <frames>
// Prints: HUDWASM checksum=0x... ink=<n> state=0x... frames=<n>
// The gate compares checksum/ink/state against the native runner's
// HUDPIN line and state-hash-abi output (all outside c.mem, so the state
// hash alone cannot pin the label glyph plane).
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = path.join(ROOT, "web/lila.wasm");
const [cart, framesArg] = process.argv.slice(2);
const frames = parseInt(framesArg ?? "10", 10);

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
const hex = (v) => BigInt.asUintN(64, BigInt(v)).toString(16).toUpperCase().padStart(16, "0");
const checksum = BigInt.asUintN(64, BigInt(ex.lila_hud_checksum()));
const ink = Number(ex.lila_hud_ink());
const state = BigInt.asUintN(64, BigInt(ex.lila_state_hash()));
console.log(`HUDWASM checksum=0x${hex(checksum)} ink=${ink} state=0x${hex(state)} frames=${frames}`);
