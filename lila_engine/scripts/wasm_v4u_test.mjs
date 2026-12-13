// wasm_v4u_test.mjs — semantic pin for demo/diff_v4u.lila (the vec4u8
// POOL-field gate lift, v23.7 part 5).
//
// The diff gate proves interp == C == LLVM; THIS script proves the wasm
// tier's pool planes hold the values the CART SAYS they should, for the
// tag-6 (packed u8x4 = ONE cell) schema the lift introduced. Every
// expectation is hand-derived from the per-lane mod-256 wrap contract:
//
//   init: 3 all-listed pushes + 2 partial (px defaults 0, hue defaults
//     the PACKED cell 0x04030201 = lanes (1,2,3,4))
//   frame 1 (ticks=1): row-1 wrap probe px += (10,100,250,100) — lanes
//     0 and 3 WRAP (250+10=260->4, 200+100=300->44) — then every row
//     px += (1,0,2,0), hue += (0,1,0,3), t += 1
//   frame 2 (ticks=2): stable psort by k asc [0,2,4,1,3] -> row order
//     [r0,r3,r1,r4,r2] — the partial rows land BETWEEN pushed rows and
//     must carry their packed cells — then the same arithmetic
//   frame 3 (ticks=3): swap-remove the k==4 row (position 5, the last),
//     len 5 -> 4, then the arithmetic over the four survivors
//
// Run: node scripts/wasm_v4u_test.mjs   (from the v23 tree root)

import { execSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const LILAC = path.join(ROOT, "compiler/target/release/lilac");
const WASM = path.join(ROOT, "web/lila.wasm");
const CART = path.join(ROOT, "demo/diff_v4u.lila");

let pass = 0, fail = 0;
function eq(got, want, label) {
  if (got === want) pass++;
  else { fail++; console.error(`FAIL: ${label}  [want ${want}]  (got ${got})`); }
}

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "v4upin-"));
const libyte = path.join(tmp, "v4u.libyte");
execSync(`${JSON.stringify(LILAC)} build ${JSON.stringify(CART)} -o ${JSON.stringify(libyte)}`,
         { stdio: ["ignore", "ignore", "inherit"] });

const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(libyte);
new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), blob.length).set(blob);
eq(ex.lila_init(ex.lila_blob_ptr(), blob.length), 0, "lila_init(rc)");

const R = (f, r, l) => ex.lila_pool_cell_read(0, f, r, l);
const W = (f, r, l, v, tag) => eq(R(f, r, l), v, `cell(f${f},r${r},l${l}) ${tag}`);
const T = 0, K = 1, PX = 2, HUE = 3; // field ids (declared order)

// ---- schema: tag 6 = vec4u8 = ONE cell, width derived from the tag ----
eq(ex.lila_pool_count(), 1, "pool_count");
eq(ex.lila_pool_cap(0), 8, "cap=8");
eq(ex.lila_pool_fields(0), 4, "fields=4");
eq(ex.lila_pool_fwidth(0, T), 1, "fwidth(t)");
eq(ex.lila_pool_fwidth(0, K), 1, "fwidth(k)");
eq(ex.lila_pool_fwidth(0, PX), 1, "fwidth(px)=1 — the PACKED u8x4 is one cell");
eq(ex.lila_pool_fwidth(0, HUE), 1, "fwidth(hue)=1 — packed default rides one cell");
eq(ex.lila_pool_fvt(0, T), 0, "fvt(t)=fixed");
eq(ex.lila_pool_fvt(0, K), 1, "fvt(k)=u8");
eq(ex.lila_pool_fvt(0, PX), 6, "fvt(px)=vec4u8 (tag 6)");
eq(ex.lila_pool_fvt(0, HUE), 6, "fvt(hue)=vec4u8 (tag 6)");
eq(ex.lila_pool_fcol(0, T), 0, "fcol(t)=0");
eq(ex.lila_pool_fcol(0, K), 1, "fcol(k)=1");
eq(ex.lila_pool_fcol(0, PX), 2, "fcol(px)=2 — packed cells are single columns");
eq(ex.lila_pool_fcol(0, HUE), 3, "fcol(hue)=3");
eq(ex.lila_pool_len(0), 5, "len=5 after init");

// ---- init cells: pushes + the defaults walk incl. the PACKED default ----
W(T, 0, 0, 256, "r0.t=1.0 (Q24.8)");   eq(R(K, 0, 0), 0, "r0.k");
W(PX, 0, 0, 250 | (100 << 8) | (5 << 16) | (200 << 24), "r0.px packed");
W(HUE, 0, 0, 10 | (20 << 8) | (30 << 16) | (40 << 24), "r0.hue packed");
W(T, 1, 0, 512, "r1.t=2.0");           eq(R(K, 1, 0), 2, "r1.k");
eq(R(PX, 1, 0), 1 | (2 << 8) | (3 << 16) | (4 << 24), "r1.px packed");
eq(R(HUE, 1, 0), 0 | (255 << 8) | (128 << 16) | (1 << 24), "r1.hue packed");
W(T, 2, 0, 768, "r2.t=3.0");           eq(R(K, 2, 0), 4, "r2.k");
eq(R(PX, 2, 0), 255 | (255 << 8) | (255 << 16) | (255 << 24), "r2.px all-255");
W(T, 3, 0, 1024, "r3.t=4.0");          eq(R(K, 3, 0), 1, "r3.k (partial push)");
eq(R(PX, 3, 0), 0, "r3.px = all-zero lanes (the defaults walk)");
eq(R(HUE, 3, 0), 0x04030201, "r3.hue = the PACKED int default (1,2,3,4)");
W(T, 4, 0, 1280, "r4.t=5.0");          eq(R(K, 4, 0), 3, "r4.k (partial push)");
eq(R(PX, 4, 0), 0, "r4.px default");
eq(R(HUE, 4, 0), 0x04030201, "r4.hue packed default");

// lane access beyond width 1 must soft-land (width-1 field, lane 1+)
eq(R(PX, 0, 1), 0, "px lane 1 soft-lands (width-1 field)");

// ---- frame 1: the lane-wrap probe + the every-frame arithmetic ----
ex.lila_frame();
// r0.px after probe (250+10->4, 200, 5+250->255, 200+100->44) then += (1,0,2,0):
//   (5, 200, (255+2)&255=1, 44) — BOTH wrap lanes and the 255+2 wrap pinned
W(PX, 0, 0, 5 | (200 << 8) | (1 << 16) | (44 << 24), "f1 r0.px wraps");
eq(R(HUE, 0, 0), 10 | (21 << 8) | (30 << 16) | (43 << 24), "f1 r0.hue");
eq(R(T, 0, 0), 2 << 8, "f1 r0.t=2.0");
// r2 (all-255 px): (255+1)&255=0, 255, (255+2)&255=1, 255
eq(R(PX, 2, 0), 0 | (255 << 8) | (1 << 16) | (255 << 24), "f1 r2.px 255 wraps");
// r3 (partial): px (1,0,2,0), hue (1,3,3,7)
eq(R(PX, 3, 0), 1 | (0 << 8) | (2 << 16) | (0 << 24), "f1 r3.px");
eq(R(HUE, 3, 0), 1 | (3 << 8) | (3 << 16) | (7 << 24), "f1 r3.hue");
eq(ex.lila_pool_len(0), 5, "len still 5");

// ---- frame 2: the psort moves rows WHOLE (packed cells ride) ----
ex.lila_frame();
// sorted order [r0,r3,r1,r4,r2] — row 1 = r0 (px (6,200,3,44)),
// row 2 = the MOVED-IN partial r3 (px (2,0,4,0), hue (1,4,3,10)),
// row 5 = r2 (px (1,255,3,255))
W(PX, 0, 0, 6 | (200 << 8) | (3 << 16) | (44 << 24), "f2 pos1 = r0");
eq(R(K, 0, 0), 0, "f2 pos1 k=0");
W(PX, 1, 0, 2 | (0 << 8) | (4 << 16) | (0 << 24), "f2 pos2 = r3 (MOVED-IN)");
eq(R(K, 1, 0), 1, "f2 pos2 k=1 — the partial row rode with its packed cell");
eq(R(HUE, 1, 0), 1 | (4 << 8) | (3 << 16) | (10 << 24), "f2 pos2 hue rode too");
eq(R(PX, 2, 0), 3 | (2 << 8) | (7 << 16) | (4 << 24), "f2 pos3 = r1");
eq(R(PX, 3, 0), 2 | (0 << 8) | (4 << 16) | (0 << 24), "f2 pos4 = r4");
eq(R(PX, 4, 0), 1 | (255 << 8) | (3 << 16) | (255 << 24), "f2 pos5 = r2");
eq(R(T, 4, 0), 5 << 8, "f2 pos5 t=5.0 — the scalar rode as well");

// ---- frame 3: swap-remove (k==4 row sits at position 5) + arithmetic ----
ex.lila_frame();
eq(ex.lila_pool_len(0), 4, "len=4 after the swap-remove");
// survivors [r0,r3,r1,r4] after one more px += (1,0,2,0) / hue += (0,1,0,3) / t += 1
W(PX, 0, 0, 7 | (200 << 8) | (5 << 16) | (44 << 24), "f3 r0.px");
eq(R(T, 0, 0), 4 << 8, "f3 r0.t=4.0");
eq(R(PX, 1, 0), 3 | (0 << 8) | (6 << 16) | (0 << 24), "f3 r3.px");
eq(R(HUE, 1, 0), 1 | (5 << 8) | (3 << 16) | (13 << 24), "f3 r3.hue");
eq(R(PX, 2, 0), 4 | (2 << 8) | (9 << 16) | (4 << 24), "f3 r1.px");
eq(R(T, 2, 0), 5 << 8, "f3 r1.t=5.0");
eq(R(PX, 3, 0), 3 | (0 << 8) | (6 << 16) | (0 << 24), "f3 r4.px");
eq(R(K, 3, 0), 3, "f3 r4.k — no k=4 row survives");

console.log(`\nwasm vec4u8 pool pin: ${pass} passed / ${fail} failed`);
process.exit(fail > 0 ? 1 : 0);
