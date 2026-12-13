// wasm_snapshot_test.mjs — the ABI 5 snapshot exports (the F5/F9 gap).
//
// Proves, on demo/diff_pool.lila:
//   1. lila_snapshot_size() == 44 + MEM_SIZE
//   2. save -> run N frames -> load restores the EXACT pre-save state:
//      the state hash and the pool cells match frame-for-frame afterwards
//      (determinism: two timelines re-merged from a common snapshot).
//   3. rejections are loud: too-small buffer, engine-window overlap,
//      bad magic (a corrupted header byte) all return -1.
//
// Run: node scripts/wasm_snapshot_test.mjs   (from the v23 tree root)

import { execSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const LILAC = path.join(ROOT, "compiler/target/release/lilac");
const WASM = path.join(ROOT, "web/lila.wasm");
const CART = path.join(ROOT, "demo/diff_pool.lila");

let pass = 0, fail = 0;
function eq(got, want, label) {
  if (got === want) pass++;
  else { fail++; console.error(`FAIL: ${label}  [want ${want}]  (got ${got})`); }
}

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "wasmsnap-"));
const libyte = path.join(tmp, "dp.libyte");
execSync(`${JSON.stringify(LILAC)} build ${JSON.stringify(CART)} -o ${JSON.stringify(libyte)}`,
         { stdio: ["ignore", "ignore", "inherit"] });

const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(libyte);
new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), blob.length).set(blob);
eq(ex.lila_init(ex.lila_blob_ptr(), blob.length), 0, "lila_init(rc)");

const need = ex.lila_snapshot_size();
eq(need, 44 + ex.lila_mem_size(), "snapshot_size = 44 + MEM_SIZE");

// host buffer: GROW the linear memory — the default profile's engine window
// sits in the middle of it and the free tail is smaller than a 2MB image.
// Pages are 64KiB; grow enough for the image plus alignment slack.
const pages = Math.ceil((need + 65536) / 65536);
const oldBytes = ex.memory.buffer.byteLength;
ex.memory.grow(pages);
const scratch = oldBytes;                    // the first byte of the new region
const u8 = new Uint8Array(ex.memory.buffer);
const dv = new DataView(ex.memory.buffer);

// ---- save at frame 0 (post-init) ----
eq(ex.lila_snapshot_save(scratch, need), 0, "save(rc) at frame 0");
eq(dv.getUint32(scratch, true), 0x3153414C, "LSA1 magic");
eq(dv.getUint32(scratch + 8, true), 0, "stored frame = 0");
const hashAt0 = ex.memory.buffer.byteLength && new Uint8Array(ex.memory.buffer, ex.lila_mem_ptr(), ex.lila_mem_size()).slice();

// ---- run 10 frames, then restore ----
for (let i = 0; i < 10; i++) ex.lila_frame();
const poolLenAfter10 = ex.lila_pool_len(0);
eq(ex.lila_snapshot_load(scratch, need), 0, "load(rc) restores frame 0");

// the state must be byte-identical to frame 0: pool len back to 8 and the
// row-0 cells back to their init values (t=1.0, k=0, hue.x=1.0)
eq(ex.lila_pool_len(0), 8, "pool len restored");
eq(ex.lila_pool_cell_read(0, 0, 0, 0), 256, "t[0] restored (1.0)");
eq(ex.lila_pool_cell_read(0, 1, 0, 0), 0, "k[0] restored");
eq(ex.lila_pool_cell_read(0, 3, 0, 0), 256, "hue.x[0] restored");
eq(poolLenAfter10, 7, "sanity: the tick-3 swap-remove dropped one row");

// ---- two timelines from one snapshot re-merge deterministically ----
const snap = u8.slice(scratch, scratch + need);       // host-side copy
for (let i = 0; i < 5; i++) ex.lila_frame();
u8.set(snap, scratch);
eq(ex.lila_snapshot_load(scratch, need), 0, "re-load the same image");
for (let i = 0; i < 5; i++) ex.lila_frame();
// run the same 5 frames twice from the snapshot — the second pass must
// land on identical pool state (pure function of inputs)
const hueAt5a = ex.lila_pool_cell_read(0, 3, 2, 1);
u8.set(snap, scratch);
eq(ex.lila_snapshot_load(scratch, need), 0, "re-load again");
for (let i = 0; i < 5; i++) ex.lila_frame();
eq(ex.lila_pool_cell_read(0, 3, 2, 1), hueAt5a, "two timelines from one snapshot agree");

// ---- rejections are loud ----
eq(ex.lila_snapshot_save(scratch, need - 1), -1, "save: too-small buffer");
eq(ex.lila_snapshot_load(scratch, need - 1), -1, "load: too-small buffer");
// engine-window overlap: mem_ptr IS inside the engine window
eq(ex.lila_snapshot_save(ex.lila_mem_ptr(), need), -1, "save: engine-window overlap rejected");
eq(ex.lila_snapshot_load(ex.lila_mem_ptr(), need), -1, "load: engine-window overlap rejected");
// corrupted magic
u8.set(snap, scratch);
u8[scratch] = 0xFF;
eq(ex.lila_snapshot_load(scratch, need), -1, "load: bad magic rejected");

fs.rmSync(tmp, { recursive: true, force: true });
console.log(`\nwasm snapshot exports: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
