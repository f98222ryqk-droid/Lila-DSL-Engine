// input_actions_replay.mjs — WASM tier replay of a Slice 2a LIR2 v4 movie.
//
// Reads the recorded movie (header + per-frame u32 input word, u64 hash, 23
// raw device words), writes each raw frame into the cart's hidden
// `__InputRaw` pool through the committed web/lila.wasm exports
// (`lila_pool_cell_write`), calls `lila_frame()`, and compares the ABI state
// hash chain against the native `--hashes-out` chain from a no-audio run of
// the same device stream.
//
// Usage:
//   node scripts/input_actions_replay.mjs <cart.libyte> <movie.lir> [abi_hashes.txt]

import fs from "node:fs";
import path from "node:path";
import { findRawPool, writeWordsToEngine, RAW_MAGIC_HI, RAW_MAGIC_LO, RAW_FIELDS } from "../web/input_actions.js";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = process.env.LILA_WASM || path.join(ROOT, "web/lila.wasm");

const argv = process.argv.slice(2);
if (argv.length < 2) {
  console.error("usage: node scripts/input_actions_replay.mjs <cart.libyte> <movie.lir> [abi_hashes.txt]");
  process.exit(2);
}
const [cart, moviePath, abiPath] = argv;

const movie = fs.readFileSync(moviePath);
if (movie.length < 12 || movie.toString("ascii", 0, 4) !== "LIR2") {
  console.error(`E_INPUT_MOVIE ${moviePath}: not a LIR2 movie`);
  process.exit(1);
}
const ver = movie.readUInt32LE(4);
const frames = movie.readUInt32LE(8);
if (ver !== 4) {
  console.error(`E_INPUT_MOVIE ${moviePath}: expected v4 (raw device stream), got v${ver}`);
  process.exit(1);
}
const STRIDE = 104;
if (movie.length < 12 + frames * STRIDE) {
  console.error(`E_INPUT_MOVIE ${moviePath}: truncated`);
  process.exit(1);
}

const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cart);
const ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
const rc = ex.lila_init(ptr, blob.length);
if (rc !== 0) {
  console.error(`E_WASM_INIT rc=${rc}`);
  process.exit(1);
}
const pool = findRawPool(ex);
if (pool < 0) {
  console.error("E_INPUT_POOL: cart has no hidden raw-device pool (magic " +
    RAW_MAGIC_HI.toString(16) + "/" + RAW_MAGIC_LO.toString(16) + ", " + RAW_FIELDS + " fields)");
  process.exit(1);
}

const abi = abiPath
  ? fs.readFileSync(abiPath, "utf8").split(/\r?\n/).filter((l) => l.trim().length > 0).map((l) => l.trim().toUpperCase().padStart(16, "0"))
  : null;
if (abi && abi.length !== frames) {
  console.error(`E_INPUT_HASHES: ${abiPath} has ${abi.length} lines, movie has ${frames} frames`);
  process.exit(1);
}

let mism = 0;
let firstBad = -1;
for (let f = 0; f < frames; f++) {
  const off = 12 + f * STRIDE;
  const inputWord = movie.readUInt32LE(off);
  const words = [];
  for (let k = 0; k < 23; k++) words.push(movie.readUInt32LE(off + 12 + k * 4));
  ex.lila_input_set(inputWord);
  if (!writeWordsToEngine(ex, pool, words)) {
    console.error(`E_INPUT_WRITE: raw pool write failed at frame ${f}`);
    process.exit(1);
  }
  ex.lila_frame();
  const got = BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
  if (abi && got !== abi[f]) {
    mism++;
    if (firstBad < 0) {
      firstBad = f;
      console.error(`  first WASM divergence @ frame ${f}: native ${abi[f]} wasm ${got}`);
    }
  }
}
const last = BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
if (abi) {
  if (mism === 0) {
    console.log(`WASM_INPUT chain ${frames}/${frames} MATCH pool=${pool} final=0x${last}`);
  } else {
    console.error(`E_INPUT_WASM_CHAIN ${mism}/${frames} frames diverged; WASM_INPUT FAIL final=0x${last}`);
    process.exit(1);
  }
} else {
  console.log(`WASM_INPUT chain ${frames} frames ran pool=${pool} final=0x${last}`);
}
