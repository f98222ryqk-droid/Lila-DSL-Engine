// wasm_softshadow_frame.mjs — render the Slice E1 present-tail frame in web/lila.wasm.
//
// Usage: node scripts/wasm_softshadow_frame.mjs <cart.libyte> <frames>
// Runs the cart for <frames>, then calls lila_present_frame() (the same
// present.frameBinned law the native runner's --ppm writes) into linear memory
// here. Prints:
//   SOFTWASM fnv=0x... w=<w> h=<h> bytes=<n> state=0x... frames=<n>
// The FNV is over the RGB payload in row-major order (the exact bytes the P6
// PPM carries after its header), so it can be compared with the native PPM.
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = path.join(ROOT, "web/lila.wasm");
const [cart, framesArg] = process.argv.slice(2);
const frames = parseInt(framesArg ?? "60", 10);
const name = path.basename(cart, ".libyte");

const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
const rc = ex.lila_init(ptr, blob.length);
if (rc !== 0) {
  console.log(`E_WASM_INIT ${name} rc=${rc}`);
  process.exit(3);
}
for (let f = 0; f < frames; f++) ex.lila_frame();

const w = ex.lila_screen_w();
const h = ex.lila_screen_h();
if (!(w > 0 && h > 0)) {
  console.log(`E_WASM_FRAME bad screen ${w}x${h}`);
  process.exit(4);
}
const hitsBytes = w * h * 40;
const outBytes = w * h * 4;
const need = hitsBytes + outBytes;
const oldPages = ex.memory.grow(Math.ceil(need / 65536));
const base = oldPages * 65536;
const hitsPtr = base;
const outPtr = base + hitsBytes;
const frc = ex.lila_present_frame(hitsPtr, outPtr, w, h);
if (frc !== 0) {
  console.log(`E_WASM_FRAME rc=${frc} ${name}`);
  process.exit(5);
}
const rgba = new Uint8Array(ex.memory.buffer, outPtr, outBytes);
let hsh = 0xcbf29ce484222325n;
for (let i = 0; i < w * h; i++) {
  for (let c = 0; c < 3; c++) {
    hsh ^= BigInt(rgba[i * 4 + c]);
    hsh = (hsh * 0x100000001b3n) & 0xffffffffffffffffn;
  }
}
const hex = (v) => BigInt.asUintN(64, BigInt(v)).toString(16).toUpperCase().padStart(16, "0");
const state = BigInt.asUintN(64, BigInt(ex.lila_state_hash()));
console.log(`SOFTWASM fnv=0x${hex(hsh)} w=${w} h=${h} bytes=${outBytes} state=0x${hex(state)} frames=${frames}`);
