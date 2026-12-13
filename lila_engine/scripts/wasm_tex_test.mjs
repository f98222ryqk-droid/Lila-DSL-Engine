// wasm_tex_test.mjs — the wasm tier's v37 atlas + instance-feed smoke test.
//
// Instantiates web/lila.wasm, loads a sprite-drawing cart (voidrunner, the
// v27 fixture's source), and proves the ADDRESS PATH of the new exports
// (the zig tests pin the impls natively; a wasm-linear i32 cannot carry a
// 64-bit test address, so the export decode is proven HERE, in a real
// instance):
//
//   1. texture surface: install -> rect readback through a REAL linear
//      address (the draw-list scratch doubles as the out buffer), count,
//      clear, the -1 + zeros contract for an unmapped sprite.
//   2. hash blindness: installs never move lila_state_hash (the
//      test_v29texmap red line, wasm surface, live instance).
//   3. sprite manifest: count > 0, vert_count in range, verts() reads the
//      14B rows (i16 coords) the loader placed in flat memory.
//   4. instance feed: dropped_frame == 0, count > 0 on sprite frames, the
//      20B records decode (spr < n_sprites), and expand() into the scratch
//      returns nv*14 bytes whose first vert is a sane screen coord.
//   5. negatives: expand(bad idx) = 0, expand(cap -1) = 0, rect(unmapped) -1.
//
// Run: node scripts/wasm_tex_test.mjs   (from the lila/ tree root)

import { execSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const LILAC = path.join(ROOT, "compiler/target/release/lilac");
const WASM = path.join(ROOT, "web/lila.wasm");
const CART = path.join(ROOT, "demo/voidrunner.lila");

let pass = 0, fail = 0;
function ok(cond, label, got) {
  if (cond) { pass++; }
  else { fail++; console.error(`FAIL: ${label}${got !== undefined ? `  (got ${got})` : ""}`); }
}
function eq(got, want, label) { ok(got === want, `${label}  [want ${want}]`, got); }

// ---- build the cart fresh (stale-binary discipline) ----
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "wasmtex-"));
const libyte = path.join(tmp, "vr.libyte");
execSync(`${JSON.stringify(LILAC)} build ${JSON.stringify(CART)} -o ${JSON.stringify(libyte)}`,
         { stdio: ["ignore", "ignore", "inherit"] });

// ---- instantiate ----
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;

const cartBytes = fs.readFileSync(libyte);
const blobPtr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, blobPtr, cartBytes.length).set(cartBytes);
eq(ex.lila_init(blobPtr, cartBytes.length), 0, "lila_init(rc)");

const memBuf = () => ex.memory.buffer;

// ---- 1. the texture surface (the scratch doubles as the out buffer) ----
const scratch = ex.lila_drawlist_scratch();
const cap = ex.lila_drawlist_scratch_size();
ok(scratch > 0, "scratch addr sane");
eq(cap, 128 * 14, "scratch size = MAX_SPR_VERTS*14");

eq(ex.lila_texture_count(), 0, "plane starts empty");
eq(ex.lila_texture_install(3, 10, 20, 30, 40), 0, "install(3)");
eq(ex.lila_texture_install(7, 1, 2, 3, 4), 0, "install(7)");
eq(ex.lila_texture_install(3, 11, 22, 33, 44), 0, "re-install(3) overwrites");
eq(ex.lila_texture_count(), 2, "count after installs");
eq(ex.lila_texture_rect(3, scratch), 0, "rect(3) rc");
{
  const dv = new DataView(memBuf(), scratch, 16);
  eq(dv.getUint32(0, true), 11, "rect(3).x"); eq(dv.getUint32(4, true), 22, "rect(3).y");
  eq(dv.getUint32(8, true), 33, "rect(3).w"); eq(dv.getUint32(12, true), 44, "rect(3).h");
}
eq(ex.lila_texture_rect(5, scratch), -1, "rect(unmapped) = -1");
{
  const dv = new DataView(memBuf(), scratch, 16);
  ok(dv.getUint32(0, true) === 0 && dv.getUint32(4, true) === 0 &&
     dv.getUint32(8, true) === 0 && dv.getUint32(12, true) === 0,
     "rect(unmapped) writes zeros", dv.getUint32(0, true));
}

// ---- 2. hash blindness (live instance) ----
const runFrames = (n) => { for (let f = 0; f < n; f++) { ex.lila_input_set(0); ex.lila_frame(); } };
const hashAfter = (n) => { runFrames(n); return ex.lila_state_hash(); };
eq(ex.lila_init(blobPtr, cartBytes.length), 0, "re-init for the baseline chain");
const base = [];
for (let f = 0; f < 12; f++) { ex.lila_input_set(0); ex.lila_frame(); base.push(ex.lila_state_hash()); }
ok(base[0] !== base[11], "the chain actually moved");
eq(ex.lila_init(blobPtr, cartBytes.length), 0, "re-init for the install chain");
const withRects = [];
for (let f = 0; f < 12; f++) {
  ex.lila_input_set(0); ex.lila_frame();
  if (f === 5) {
    eq(ex.lila_texture_install(0, 8, 8, 16, 16), 0, "mid-timeline install(0)");
    eq(ex.lila_texture_install(1, 0, 0, 8, 8), 0, "mid-timeline install(1)");
  }
  withRects.push(ex.lila_state_hash());
}
ok(base.every((h, i) => h === withRects[i]), "installs are hash-blind mid-timeline");
eq(ex.lila_texture_count(), 2, "plane carries the mid-timeline installs (the re-init wiped the earlier two)");
// init wipe (ids are cart-local)
eq(ex.lila_init(blobPtr, cartBytes.length), 0, "re-init wipes the plane");
eq(ex.lila_texture_count(), 0, "plane empty after a cart load");
ex.lila_texture_clear();
eq(ex.lila_texture_count(), 0, "clear() keeps it empty");

// ---- 3. the sprite manifest ----
const ns = ex.lila_sprite_count();
ok(ns > 0, "sprite_count > 0", ns);
let someNv = -1;
for (let s = 0; s < ns; s++) {
  const nv = ex.lila_sprite_vert_count(s);
  ok(nv >= 0, `vert_count(${s}) >= 0`, nv);
  if (nv > 0 && someNv < 0) {
    someNv = nv;
    const va = ex.lila_sprite_verts(s);
    ok(va > 0, "verts() addr sane");
    const dv = new DataView(memBuf(), va, nv * 14);
    const x0 = dv.getInt16(0, true), y0 = dv.getInt16(2, true);
    ok(Math.abs(x0) <= 4096 && Math.abs(y0) <= 4096, "local coords sane", `${x0},${y0}`);
  }
}
ok(someNv > 0, "some sprite has geometry");
eq(ex.lila_sprite_vert_count(ns + 3), -1, "vert_count(out of range) = -1");
eq(ex.lila_sprite_verts(ns + 3), -1, "verts(out of range) = -1");

// ---- 4. the instance feed ----
const instBase = ex.lila_drawlist_instances();
ok(instBase > 0, "instances addr sane");
let foundFrames = 0;
for (let f = 0; f < 12; f++) {
  ex.lila_input_set(0); ex.lila_frame();
  const dropped = ex.lila_drawlist_dropped_frame();
  eq(dropped, 0, `dropped_frame(${f}) == 0`);
  const dc = ex.lila_drawlist_count();
  if (dc === 0) continue;
  foundFrames++;
  const dvI = new DataView(memBuf(), instBase, dc * 20);
  for (let i = 0; i < dc; i++) {
    const spr = dvI.getUint16(i * 20 + 16, true);
    ok(spr < ns, `instance ${i} spr in range`, spr);
    const nb = ex.lila_drawlist_expand(i, scratch, cap);
    ok(nb > 0 && nb % 14 === 0, `expand(${i}) bytes`, nb);
    const dvE = new DataView(memBuf(), scratch, nb);
    const x = dvE.getInt16(0, true), y = dvE.getInt16(2, true);
    ok(Math.abs(x) <= 4096 && Math.abs(y) <= 4096, `expand(${i}) screen coord sane`, `${x},${y}`);
  }
}
ok(foundFrames > 0, "the cart draws sprites on some frames", foundFrames);

// ---- 5. negatives ----
eq(ex.lila_drawlist_expand(0xFFFF, scratch, cap), 0, "expand(bad idx) = 0");
eq(ex.lila_drawlist_expand(0, scratch, -1), 0, "expand(bad cap) = 0");

console.log(`wasm_tex_test: ${pass} pass, ${fail} fail`);
process.exit(fail === 0 ? 0 : 1);
