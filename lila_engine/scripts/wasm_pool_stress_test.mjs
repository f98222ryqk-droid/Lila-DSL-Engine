// wasm_pool_stress_test.mjs — semantic pin for demo/diff_pool.lila.
//
// The diff gate proves interp == C == LLVM; THIS script proves the pool
// planes hold the values the CART SAYS they should — the check that was
// missing when the Gate-1 lane/push bugs shipped bit-identical garbage in
// all three tiers. Every expectation below is hand-derived from the
// Q24.8/divF/softfloat contracts (see the comments for the arithmetic).
//
//   init: 5 all-listed pushes (fused fast path) + 3 partial (defaults walk)
//   frame 1 (ticks=1): row-7 diamond store v4f(9,9,9,9), then per-row
//     hue += (15,0,-8,3) / hue /= (512,1024,0,2048) [0-lane soft-land],
//     w = w*0.99+0.01 then the f64 SEL_W diamond, t += 1
//   frame 2 (ticks=2): stable psort by k asc [0,2,4,6,8,3,3,3] ->
//     row order [r0,r1,r5,r6,r7,r2,r3,r4], then the same arithmetic
//
// Run: node scripts/wasm_pool_stress_test.mjs   (from the v23 tree root)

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

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "poolstress-"));
const libyte = path.join(tmp, "dp.libyte");
execSync(`${JSON.stringify(LILAC)} build ${JSON.stringify(CART)} -o ${JSON.stringify(libyte)}`,
         { stdio: ["ignore", "ignore", "inherit"] });

const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(libyte);
new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), blob.length).set(blob);
eq(ex.lila_init(ex.lila_blob_ptr(), blob.length), 0, "lila_init(rc)");

const R = (f, r, l) => ex.lila_pool_cell_read(0, f, r, l);
const W = (f, r, l, v) => eq(R(f, r, l), v, `cell(f${f},r${r},l${l})`);
const T = 0, K = 1, WF = 2, HUE = 3; // field ids (declared order)

// ---- schema ----
eq(ex.lila_pool_count(), 1, "pool_count");
eq(ex.lila_pool_cap(0), 8, "cap=8 — flush against the column end");
eq(ex.lila_pool_fields(0), 4, "fields=4");
eq(ex.lila_pool_fwidth(0, T), 1, "fwidth(t)");
eq(ex.lila_pool_fwidth(0, K), 1, "fwidth(k)");
eq(ex.lila_pool_fwidth(0, WF), 2, "fwidth(w)=2 — f64 (lo,hi) columns");
eq(ex.lila_pool_fwidth(0, HUE), 4, "fwidth(hue)=4 — vec4fixed columns");
eq(ex.lila_pool_fvt(0, WF), 5, "fvt(w)=f64");
eq(ex.lila_pool_fvt(0, HUE), 7, "fvt(hue)=vec4fixed");
eq(ex.lila_pool_fcol(0, WF), 2, "fcol(w)=2");
eq(ex.lila_pool_fcol(0, HUE), 4, "fcol(hue)=4 — hue owns columns 4..7");
eq(ex.lila_pool_len(0), 8, "len=8 after init");

// ---- init state: every cell the two push paths wrote ----
const tInit  = [256, 512, 768, 1024, 1280, 1536, 1792, 2048];      // fixed 1..8
const kInit  = [0, 2, 4, 6, 8, 3, 3, 3];                            // u8 (last 3 default)
const wInit  = [0, 384, 768, 1152, 1536, 0, 0, 0];                  // 0,1.5,3,4.5,6 Q24.8... no: f64 raw cells
// f64 1.5/3.0/4.5/6.0 ride the (lo,hi) u32 pair — check via the bit pattern
const dv = new DataView(ex.memory.buffer);
const f64cell = (r) => {
  const lo = ex.lila_pool_cell_read(0, WF, r, 0) >>> 0;
  const hi = ex.lila_pool_cell_read(0, WF, r, 1) >>> 0;
  dv.setUint32(0, lo, true); dv.setUint32(4, hi, true);
  return dv.getFloat64(0, true);
};
const wF64 = [0.0, 1.5, 3.0, 4.5, 6.0, 0.0, 0.0, 0.0];
const hueInit = [
  [256, 512, 768, 1024], [512, 768, 1024, 1280], [768, 1024, 1280, 1536],
  [1024, 1280, 1536, 1792], [1280, 1536, 1792, 2048],
  [0, 0, 0, 0], [0, 0, 0, 0], [0, 0, 0, 0], // partial pushes: zero-lane defaults
];
for (let r = 0; r < 8; r++) {
  eq(R(T, r, 0), tInit[r], `t[${r}] init`);
  eq(R(K, r, 0), kInit[r], `k[${r}] init`);
  ok2(Math.abs(f64cell(r) - wF64[r]) < 1e-12, `w[${r}] init = ${wF64[r]}`);
  for (let l = 0; l < 4; l++) W(HUE, r, l, hueInit[r][l]);
}
function ok2(c, label) { if (c) pass++; else { fail++; console.error(`FAIL: ${label}`); } }

// ---- frame 1: the row-7 store, then the per-row arithmetic ----
// hue' = divF(hue + (15,0,-8,3), (512,1024,0,2048)); row 7 stores (9,9,9,9)
// first. divF(a,b) = trunc((a<<8)/b); the z divisor lane is 0 -> soft-land 0.
const hue1 = hueInit.map(([x, y, z, w], i) => {
  const b = i === 7 ? [2304, 2304, 2304, 2304] : [x, y, z, w];
  const d = (a, m) => Math.trunc(((a + m) << 8) / (1 << 8) === 0 ? 0 : 0); // placeholder
  const div = (a, bq) => bq === 0 ? 0 : Math.trunc((a << 8) / bq);
  return [
    div(b[0] + 15, 512), div(b[1] + 0, 1024), 0, div(b[3] + 3, 2048),
  ];
});
const t1 = tInit.map(v => v + 256);
ex.lila_frame();
for (let r = 0; r < 8; r++) {
  eq(R(T, r, 0), t1[r], `t[${r}] frame1`);
  for (let l = 0; l < 4; l++) W(HUE, r, l, hue1[r][l]);
}
// the f64 path: w' = (w*0.99 + 0.01) then the SEL_W diamond (>3 ? *0.5 : +0.01)
const w1 = wF64.map(v => { const a = v * 0.99 + 0.01; return a > 3.0 ? a * 0.5 : a + 0.01; });
for (let r = 0; r < 8; r++) ok2(Math.abs(f64cell(r) - w1[r]) < 1e-12, `w[${r}] frame1 = ${w1[r]}`);
eq(ex.lila_pool_len(0), 8, "len still 8");

// ---- frame 2: stable psort by k asc, then the arithmetic again ----
// keys [0,2,4,6,8,3,3,3] -> order [r0,r1,r5,r6,r7,r2,r3,r4]
ex.lila_frame();
const order = [0, 1, 5, 6, 7, 2, 3, 4];
const hue2From = (r) => {
  const b = hue1[r];
  const div = (a, bq) => bq === 0 ? 0 : Math.trunc((a << 8) / bq);
  return [div(b[0] + 15, 512), div(b[1], 1024), 0, div(b[3] + 3, 2048)];
};
for (let pos = 0; pos < 8; pos++) {
  const src = order[pos];
  eq(R(T, pos, 0), t1[src] + 256, `t[pos${pos}]=r${src} frame2 — row moved WHOLE`);
  const h2 = hue2From(src);
  for (let l = 0; l < 4; l++) W(HUE, pos, l, h2[l]);
}
const w2 = w1.map(v => { const a = v * 0.99 + 0.01; return a > 3.0 ? a * 0.5 : a + 0.01; });
for (let pos = 0; pos < 8; pos++) ok2(Math.abs(f64cell(pos) - w2[order[pos]]) < 1e-12,
  `w[pos${pos}] frame2 = ${w2[order[pos]]}`);

// ---- frame 3: swap-remove of the k==6 row (old r3, sorted position 6).
// The LAST row (old r4 at position 7) moves into the hole WITH its whole
// vec4; len drops to 7; row 7 becomes a dead cell (reads soft-land 0).
ex.lila_frame();
eq(ex.lila_pool_len(0), 7, "len=7 after the swap-remove");
// position 6 now holds old r4's data, moved whole, then this frame's
// arithmetic: hue (331,96,0,32) -> (173,24,0,4); t 1537 -> 1793;
// w 2.2325->... chain continues on the moved row.
const h3moved = [
  Math.trunc(((331 + 15) << 8) / 512), Math.trunc((96 << 8) / 1024), 0,
  Math.trunc(((32 + 3) << 8) / 2048),
];
for (let l = 0; l < 4; l++) W(HUE, 6, l, h3moved[l]);
eq(R(T, 6, 0), 1792 + 256, "moved row's t at position 6");
// dead row 7 (past the live count): the ABI soft-lands, never leaks bytes
eq(ex.lila_pool_cell_read(0, HUE, 7, 0), 0, "dead row reads 0");
eq(ex.lila_pool_cell_write(0, T, 7, 0, 5), -1, "dead row write reports -1");

fs.rmSync(tmp, { recursive: true, force: true });
console.log(`\npool stress semantic pin: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
