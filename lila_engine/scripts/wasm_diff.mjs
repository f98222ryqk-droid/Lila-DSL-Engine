// wasm_diff.mjs — the wasm tier's half of the differential gate.
//
// Runs ONE cart in the committed guest (web/lila.wasm) and prints the values the
// native runner can also print, so run_diff/new wasm gate can compare tiers:
//
//   END   <name> frames=<N> hash=0x<16 hex>     the ABI's lila_state_hash()
//   CHAIN <name> <frame> 0x<16 hex>             every --sample frames
//
// What the guest needs to match the native runner, and why:
//   * INPUT is a guest address (ADDR_INPUT at engine address 0). The runner's
//     --noauto writes 0 there every frame; this host writes nothing, so the
//     page stays zero. Any other input word would need the same writes on both
//     sides — that is what the teeth lever shows.
//   * AUDIO. audio.pull() advances the ADPCM decode state (A_DEC_LEN /
//     A_DEC_POS / A_HALF) which lives INSIDE c.mem and therefore inside the
//     hash image. The runner pulls one frame of sound per frame unless
//     --no-audio; a browser host pulls only when it asks
//     lila_audio_fill() — and that call writes the decoded samples into a
//     c.mem scratch window, which the native runner does not touch. So the
//     comparable pair is "neither side pulls" (runner --no-audio).
//
// --movie <path> replays a text input movie: one hex mask per frame, '#' and
// blank lines skipped — the same file runtime/runner --movie reads. The mask
// goes in through lila_input_set() (c.wr32, which marks the page), NOT a raw
// DataView store: a raw store leaves page_dirty untouched, and the Merkle
// chain is built from the marked pages.
//
// Usage: node scripts/wasm_diff.mjs <cart.libyte> [frames] [sample] [--teeth] [--movie <path>]
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const WASM = process.env.LILA_WASM || path.join(ROOT, "web/lila.wasm");

const argv = process.argv.slice(2);
const teeth = argv.includes("--teeth");
// flags that take a value, and the flags that take none
const VAL = new Set(["--movie", "--dump-mem", "--teeth-movie", "--hashes-out"]);
let moviePath = null, dumpMem = null, teethMovie = -1, hashesOut = null;
const positional = [];
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === "--movie") moviePath = argv[++i];
  else if (a === "--dump-mem") dumpMem = argv[++i];
  else if (a === "--teeth-movie") teethMovie = parseInt(argv[++i], 10);
  else if (a === "--hashes-out") hashesOut = argv[++i];
  else if (VAL.has(a)) i++;
  else if (a.startsWith("--")) { /* flag, no value */ }
  else positional.push(a);
}
const [cart, framesArg, sampleArg] = positional;
const frames = parseInt(framesArg ?? "300", 10);
const sample = parseInt(sampleArg ?? "10", 10);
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

const hex = () =>
  BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");

// lila_state_hash() is tt.stateHash(ADDR_FRAME) — the POST-frame counter — so the
// value after N frames answers the runner's --state-hash-abi, not --state-hash
// (that one passes the pre-increment loop index, frames-1).
const eng = ex.lila_mem_ptr();
const dv = new DataView(ex.memory.buffer);

// the movie: one hex mask per line
let masks = [];
if (moviePath) {
  masks = fs
    .readFileSync(moviePath, "utf8")
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => l.length > 0 && !l.startsWith("#"))
    .map((l) => parseInt(l, 16) >>> 0);
  console.log(`MOVIE ${name} masks=${masks.length} from=${moviePath}`);
}

const hashLines = [];
for (let f = 0; f < frames; f++) {
  if (masks.length > 0) {
    if (f === teethMovie && f < masks.length) {
      const before = masks[f];
      masks[f] = before ^ 0x1;
      console.log(
        `SABOTAGE movie frame ${f} 0x${before.toString(16).toUpperCase().padStart(8, "0")} -> 0x${masks[f].toString(16).toUpperCase().padStart(8, "0")}`,
      );
    }
    ex.lila_input_set(f < masks.length ? masks[f] : 0);
  }
  if (teeth && f === frames - 1) {
    // SABOTAGE: one input bit on the last frame only. The guest's own writes
    // then differ from the native run by exactly that word, and the hash must
    // move — the proof that the comparison reads guest state at all.
    dv.setUint32(eng + 0, 1, true);
    console.log(`SABOTAGE input=0x1 at frame ${f} (${name})`);
  }
  ex.lila_frame();
  if (hashesOut) hashLines.push(hex());
  if ((f + 1) % sample === 0) console.log(`CHAIN ${name} ${f + 1} 0x${hex()}`);
}
if (hashesOut) fs.writeFileSync(hashesOut, hashLines.join("\n") + "\n");
if (dumpMem) {
  fs.writeFileSync(dumpMem, Buffer.from(new Uint8Array(ex.memory.buffer, eng, ex.lila_mem_size())));
  console.log(`MEM ${name} ${dumpMem}`);
}
console.log(`END ${name} frames=${frames} hash=0x${hex()}`);
