// wasm_audio_mix.mjs — run the Slice D1 audio mixer cart in web/lila.wasm.
//
// Usage: node scripts/wasm_audio_mix.mjs <cart.libyte> <frames> <out.wav>
// No audio device is involved: the cart's AUDIO_MIX calls fill the engine's
// deterministic stereo capture buffer, which this script reads through the
// exported pointers and writes as a 44.1 kHz 16-bit stereo WAV. The gate
// compares these bytes with the interpreter/AOT C/LLVM WAVs.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = path.join(ROOT, "web/lila.wasm");
const [cart, framesArg, outPath] = process.argv.slice(2);
const frames = parseInt(framesArg ?? "60", 10);
if (!cart || !outPath) {
  console.error("usage: wasm_audio_mix.mjs <cart.libyte> <frames> <out.wav>");
  process.exit(2);
}

const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const blobPtr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, blobPtr, blob.length).set(blob);
const rc = ex.lila_init(blobPtr, blob.length);
if (rc !== 0) {
  console.error(`E_WASM_INIT rc=${rc}`);
  process.exit(3);
}
for (let f = 0; f < frames; f++) ex.lila_frame();

const nf = ex.lila_audio_out_frames();
const lp = ex.lila_audio_out_l_ptr();
const rp = ex.lila_audio_out_r_ptr();
const buf = Buffer.alloc(44 + nf * 4);
buf.write("RIFF", 0, "ascii");
buf.writeUInt32LE(36 + nf * 4, 4);
buf.write("WAVEfmt ", 8, "ascii");
buf.writeUInt32LE(16, 16);
buf.writeUInt16LE(1, 20);
buf.writeUInt16LE(2, 22);
buf.writeUInt32LE(44100, 24);
buf.writeUInt32LE(44100 * 4, 28);
buf.writeUInt16LE(4, 32);
buf.writeUInt16LE(16, 34);
buf.write("data", 36, "ascii");
buf.writeUInt32LE(nf * 4, 40);
const dv = new DataView(ex.memory.buffer);
for (let i = 0; i < nf; i++) {
  buf.writeInt16LE(dv.getInt16(lp + i * 2, true), 44 + i * 4);
  buf.writeInt16LE(dv.getInt16(rp + i * 2, true), 46 + i * 4);
}
fs.writeFileSync(outPath, buf);
const sha = crypto.createHash("sha256").update(buf).digest("hex");
console.log(`AUDIOWASM frames=${nf} bytes=${buf.length} sha256=${sha} loop_frames=${frames}`);
