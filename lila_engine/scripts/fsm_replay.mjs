// fsm_replay.mjs — Slice 6a WASM SIMD replay of a recorded LIR2 v4 movie,
// reading FsmState fields the fixture saves into SRAM (state, clip raw, ...)
// and the Wasm ABI state hash at a chosen frame.
//
// Usage: node scripts/fsm_replay.mjs <cart.libyte> <movie.lir> <frameN>
import fs from "node:fs";
import path from "node:path";
import { findRawPool, writeWordsToEngine } from "../web/input_actions.js";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = process.env.LILA_WASM || path.join(ROOT, "web/lila.wasm");
const [cart, moviePath, atArg] = process.argv.slice(2);
if (!cart || !moviePath || atArg === undefined) {
  console.error("usage: node scripts/fsm_replay.mjs <cart> <movie> <frameN>");
  process.exit(2);
}
const at = parseInt(atArg, 10);
const movie = fs.readFileSync(moviePath);
if (movie.length < 12 || movie.toString("ascii", 0, 4) !== "LIR2") {
  console.error(`E_FSM_MOVIE ${moviePath}: not a LIR2 movie`);
  process.exit(1);
}
const ver = movie.readUInt32LE(4), frames = movie.readUInt32LE(8);
const STRIDE = 104;
if (ver !== 4 || movie.length < 12 + frames * STRIDE || at < 0 || at > frames) {
  console.error(`E_FSM_MOVIE ${moviePath}: bad version/frames/sample (${ver}, ${frames}, at=${at})`);
  process.exit(1);
}
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
if (ex.lila_init(ptr, blob.length) !== 0) {
  console.error("E_FSM_WASM_INIT");
  process.exit(1);
}
const pool = findRawPool(ex);
if (pool < 0) {
  console.error("E_FSM_POOL: no hidden raw-device pool");
  process.exit(1);
}
let state = null, clip = null, trig0 = null, trig1 = null, hash = null;
for (let f = 0; f < frames; f++) {
  if (at !== 0 && f > at) break;
  const off = 12 + f * STRIDE;
  ex.lila_input_set(movie.readUInt32LE(off));
  const words = [];
  for (let k = 0; k < 23; k++) words.push(movie.readUInt32LE(off + 12 + k * 4));
  if (!writeWordsToEngine(ex, pool, words)) {
    console.error(`E_FSM_WRITE: raw pool write failed at frame ${f}`);
    process.exit(1);
  }
  ex.lila_frame();
  if (f + 1 === at) {
    const sptr = ex.lila_sram_ptr();
    const dv = new DataView(ex.memory.buffer);
    state = dv.getInt32(sptr + 0, true);
    clip = dv.getInt32(sptr + 4, true);
    trig0 = dv.getInt32(sptr + 8, true);
    trig1 = dv.getInt32(sptr + 12, true);
    hash = BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
  }
}
if (at === 0) {
  const sptr = ex.lila_sram_ptr();
  const dv = new DataView(ex.memory.buffer);
  state = dv.getInt32(sptr + 0, true); clip = dv.getInt32(sptr + 4, true);
  trig0 = dv.getInt32(sptr + 8, true); trig1 = dv.getInt32(sptr + 12, true);
  hash = BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
}
console.log(`FSM_WASM at=${at} state=${state} clip_raw=${clip} trig0=${trig0} trig1=${trig1} hash=0x${hash}`);
