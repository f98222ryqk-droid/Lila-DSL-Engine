// web_turbo_frame.mjs — render one Turbo Rush S3 frame in web/lila.wasm.
//
// Uses the same browser-visible wasm exports the page uses:
//   lila_init -> lila_turbo_capture(1) -> lila_input_set/lila_frame -> lila_turbo_frame
//
// The input schedule is the native runner's --boot mosaic default for --seed N:
// autopilot(frame) plus the seed mix during the first 8 frames. No audio fill
// is pulled, matching the runner's --no-audio comparison.
//
// Usage:
//   node scripts/web_turbo_frame.mjs <cart.libyte> [frames=151]
//        [--wasm <path>] [--seed 7] [--out <ppm>]
//
// Prints:
//   WEBFRAME cart=<name> wasm=<name> frames=<n> rendered_frame=<n-1> seed=<s>
//            rows=<r> w=<w> h=<h> state=0x<16 hex> fnv=0x<16 hex>
// The FNV is over the RGB payload in row-major order (the P6 PPM bytes after
// its header), so it can be compared with the native runner's PPM.
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const argv = process.argv.slice(2);
let wasm = path.join(ROOT, "web/lila.wasm");
let seed = 7;
let out = null;
const positional = [];
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === "--wasm") wasm = argv[++i];
  else if (a === "--seed") seed = parseInt(argv[++i], 10) >>> 0;
  else if (a === "--out") out = argv[++i];
  else positional.push(a);
}
const [cart, framesArg] = positional;
if (!cart) {
  console.error("usage: node scripts/web_turbo_frame.mjs <cart.libyte> [frames] [--wasm path] [--seed N] [--out ppm]");
  process.exit(2);
}
const frames = parseInt(framesArg ?? "151", 10);
if (!(frames > 0)) {
  console.log(`E_WEB_FRAME bad frame count ${frames}`);
  process.exit(2);
}
const name = path.basename(cart, ".libyte");

const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasm), {});
const ex = instance.exports;
for (const need of [
  "memory", "lila_init", "lila_frame", "lila_input_set",
  "lila_blob_ptr", "lila_screen_w", "lila_screen_h",
  "lila_state_hash", "lila_turbo_capture", "lila_turbo_frame",
]) {
  if (!(need in ex)) {
    console.log(`E_WEB_ABI ${name}: wasm is missing export ${need}`);
    process.exit(3);
  }
}

const blob = fs.readFileSync(cart);
if (blob.length > 256 * 1024) {
  console.log(`E_WEB_CART ${name}: ${blob.length} bytes > 262144`);
  process.exit(3);
}
const blobPtr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, blobPtr, blob.length).set(blob);
const rc = ex.lila_init(blobPtr, blob.length);
if (rc !== 0) {
  console.log(`E_WASM_INIT ${name} rc=${rc}`);
  process.exit(4);
}

const w = ex.lila_screen_w();
const h = ex.lila_screen_h();
if (!(w > 0 && h > 0)) {
  console.log(`E_WEB_FRAME bad screen ${w}x${h}`);
  process.exit(4);
}
const oldPages = ex.memory.grow(Math.ceil((w * h * 4) / 65536));
const outPtr = oldPages * 65536;
ex.lila_turbo_capture(1);

const mix = Number((BigInt(seed) * 0x9E3779B97F4A7C15n) & 0xFFFFFFFFn) >>> 0;
function autopilot(frame) {
  let m = 0;
  const phase = frame % 600;
  if (phase < 240) m |= 1 << 2;
  if (Math.floor(frame / 45) % 2 === 0) m |= 1 << 0;
  if (Math.floor(frame / 67) % 3 === 0) m |= 1 << 1;
  if (phase > 60 && (frame % 9) < 5) m |= 1 << 3;
  return m >>> 0;
}

let rows = 0;
for (let f = 0; f < frames; f++) {
  let input = autopilot(f);
  if (seed !== 0 && f < 8) input = (input ^ mix) >>> 0;
  ex.lila_input_set(input);
  ex.lila_frame();
  if (f === frames - 1) rows = ex.lila_turbo_frame(outPtr, w, h);
}
if (rows < 0) {
  console.log(`E_WEB_FRAME ${name}: lila_turbo_frame rc=${rows}`);
  process.exit(5);
}

const rgba = new Uint8Array(ex.memory.buffer, outPtr, w * h * 4);
const rgb = Buffer.alloc(w * h * 3);
let hsh = 0xcbf29ce484222325n;
for (let i = 0; i < w * h; i++) {
  for (let c = 0; c < 3; c++) {
    const v = rgba[i * 4 + c];
    rgb[i * 3 + c] = v;
    hsh ^= BigInt(v);
    hsh = (hsh * 0x100000001b3n) & 0xffffffffffffffffn;
  }
}
if (out) {
  const header = Buffer.from(`P6\n${w} ${h}\n255\n`);
  fs.writeFileSync(out, Buffer.concat([header, rgb]));
}
const hex = (v) => BigInt.asUintN(64, BigInt(v)).toString(16).toUpperCase().padStart(16, "0");
const state = BigInt.asUintN(64, BigInt(ex.lila_state_hash()));
console.log(
  `WEBFRAME cart=${name} wasm=${path.basename(wasm)} frames=${frames} rendered_frame=${frames - 1} seed=${seed} ` +
  `rows=${rows} w=${w} h=${h} state=0x${hex(state)} fnv=0x${hex(hsh)}`,
);
