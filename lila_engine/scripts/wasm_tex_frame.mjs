// wasm_tex_frame.mjs — render the captured B2 texture frame in web/lila.wasm.
//
// Usage: node scripts/wasm_tex_frame.mjs <cart.libyte> <frames>
// Prints: TEXWASM checksum=0x... fnv=0x... bytes=<n> samples=<n>
// The gate compares checksum/fnv against the native pinned framebuffer.
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = path.join(ROOT, "web/lila.wasm");
const [cart, framesArg] = process.argv.slice(2);
const frames = parseInt(framesArg ?? "20", 10);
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
ex.lila_tex_capture(1);
for (let f = 0; f < frames; f++) ex.lila_frame();
ex.lila_tex_render();

const checksum = BigInt.asUintN(64, BigInt(ex.lila_tex_checksum()));
const fbPtr = ex.lila_tex_fb_ptr();
const fbLen = ex.lila_tex_fb_len();
const mem = new Uint8Array(ex.memory.buffer);
const bytes = mem.subarray(fbPtr, fbPtr + fbLen);
let h = 0xcbf29ce484222325n;
for (let i = 0; i < bytes.length; i++) {
  h ^= BigInt(bytes[i]);
  h = (h * 0x100000001b3n) & 0xffffffffffffffffn;
}
const hex = (v) => BigInt.asUintN(64, v).toString(16).toUpperCase().padStart(16, "0");
console.log(`TEXWASM checksum=0x${hex(checksum)} fnv=0x${hex(h)} bytes=${fbLen} frames=${frames}`);
