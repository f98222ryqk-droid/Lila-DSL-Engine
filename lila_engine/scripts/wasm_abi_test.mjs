// wasm_abi_test.mjs — the wasm tier's ABI 5 pool-addressing smoke test.
//
// Instantiates web/lila.wasm, loads demo/diff_vec4.lila (wire v10, pool
// `Grain (8) { t: fixed, k: u8, m: fixed, hue: vec4fixed }`, three ALL-LISTED
// pushes in init), and proves the pool surface end to end:
//
//   1. schema addressing: count/cap/len/fields/fwidth/fvt/fcol — including
//      the vec4fixed field's width 4 and its column prefix-sum.
//   2. exact cell values the CART wrote (t/k/m anchors + the rounded Q24.8
//      hue lanes) — a wrong cell address fails these immediately.
//   3. one frame: the game's own update mutates m (+62/+155/+341, the exact
//      Q24.8 mulF of k * 0.12→31) and hue (+= then the 0-lane soft-land
//      divide) — the host reads must track the GAME's addressing exactly.
//   4. host write → game memory: cell_write into `t` (a field the game
//      never touches) survives a frame, and m keeps its exact per-frame
//      delta — the write landed in the live flat image, not a copy.
//   5. the raw path: lila_pool_cell_addr + a DataView over memory.buffer
//      must agree with the checked reads/writes byte for byte.
//   6. negatives: every metadata export -1 outside the schema; cell reads
//      soft-land 0 past the live count / past the field width; writes
//      report -1 there.
//
// Run: node scripts/wasm_abi_test.mjs   (from the v23 tree root)

import { execSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { createHash } from "node:crypto";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const LILAC = path.join(ROOT, "compiler/target/release/lilac");
const WASM = path.join(ROOT, "web/lila.wasm");
const CART = path.join(ROOT, "demo/diff_vec4.lila");

let pass = 0, fail = 0;
function ok(cond, label, got) {
  if (cond) { pass++; }
  else { fail++; console.error(`FAIL: ${label}${got !== undefined ? `  (got ${got})` : ""}`); }
}
function eq(got, want, label) { ok(got === want, `${label}  [want ${want}]`, got); }

// ---- build the cart fresh (stale-binary discipline) ----
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "wasmabi-"));
const libyte = path.join(tmp, "dv4.libyte");
execSync(`${JSON.stringify(LILAC)} build ${JSON.stringify(CART)} -o ${JSON.stringify(libyte)}`,
         { stdio: ["ignore", "ignore", "inherit"] });

// ---- instantiate ----
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
let dv = new DataView(ex.memory.buffer);

const rc = ex.lila_init(ex.lila_blob_ptr(),
  // copy the cart into the staging buffer first: lila_init reads ptr/len
  (() => { const b = fs.readFileSync(libyte);
           const p = ex.lila_blob_ptr();
           new Uint8Array(ex.memory.buffer, p, b.length).set(b);
           return b.length; })());
eq(rc, 0, "lila_init(rc)");
// lila_init can grow linear memory (detaching the old buffer); re-view it.
dv = new DataView(ex.memory.buffer);

// ---- the Grain schema, exactly as demo/diff_vec4.lila declares it ----
const T = 0, K = 1, M = 2, HUE = 3;          // field ids (declared order)
eq(ex.lila_pool_count(), 1, "pool_count");
eq(ex.lila_pool_cap(0), 8, "pool_cap(0)");
eq(ex.lila_pool_fields(0), 4, "pool_fields(0)");
eq(ex.lila_pool_len(0), 3, "pool_len(0) — three pushes in init()");
eq(ex.lila_pool_fwidth(0, T), 1, "fwidth(t)=1");
eq(ex.lila_pool_fwidth(0, K), 1, "fwidth(k)=1");
eq(ex.lila_pool_fwidth(0, M), 1, "fwidth(m)=1");
eq(ex.lila_pool_fwidth(0, HUE), 4, "fwidth(hue)=4 — vec4fixed lanes");
eq(ex.lila_pool_fvt(0, T), 0, "fvt(t)=fixed");
eq(ex.lila_pool_fvt(0, K), 1, "fvt(k)=int(u8)");
eq(ex.lila_pool_fvt(0, M), 0, "fvt(m)=fixed");
eq(ex.lila_pool_fvt(0, HUE), 7, "fvt(hue)=vec4fixed");
eq(ex.lila_pool_fcol(0, T), 0, "fcol(t)=0");
eq(ex.lila_pool_fcol(0, K), 1, "fcol(k)=1");
eq(ex.lila_pool_fcol(0, M), 2, "fcol(m)=2");
eq(ex.lila_pool_fcol(0, HUE), 3, "fcol(hue)=3 — width-aware prefix sum");

// ---- init-time cell anchors (the cart pushed these exact Q24.8 cells) ----
eq(ex.lila_pool_cell_read(0, T, 0, 0), 256, "t[0]=1.0");
eq(ex.lila_pool_cell_read(0, T, 1, 0), 512, "t[1]=2.0");
eq(ex.lila_pool_cell_read(0, T, 2, 0), 768, "t[2]=3.0");
eq(ex.lila_pool_cell_read(0, K, 0, 0), 2,  "k[0]");
eq(ex.lila_pool_cell_read(0, K, 1, 0), 5,  "k[1]");
eq(ex.lila_pool_cell_read(0, K, 2, 0), 11, "k[2]");
eq(ex.lila_pool_cell_read(0, M, 0, 0), 768,  "m[0]=3.0");
eq(ex.lila_pool_cell_read(0, M, 1, 0), 1792, "m[1]=7.0");
eq(ex.lila_pool_cell_read(0, M, 2, 0), 3328, "m[2]=13.0");
// fixed literals ROUND at the lexer: (f*256).round() — 0.12 → 31.
const hueInit = [
  [256, 128, 64, 31],   // (1.0, 0.5, 0.25, 0.12)
  [31, 64, 128, 256],   // (0.12, 0.25, 0.5, 1.0)
  [128, 128, 128, 128], // (0.5, 0.5, 0.5, 0.5)
];
for (let r = 0; r < 3; r++)
  for (let l = 0; l < 4; l++)
    eq(ex.lila_pool_cell_read(0, HUE, r, l), hueInit[r][l], `hue[${r}].${"xyzw"[l]} init`);

// ---- frame 1: the game's own update must be visible cell-exact ----
// g.m += fixed(k) * 0.12  →  mulF(k<<8, 31) = k*31: 62 / 155 / 341.
const mDelta = [62, 155, 341];
// g.hue += (15, 0, -8, 3) then /= (512, 1024, 0, 2048) — divF is
// trunc((a<<8)/b), and the z divisor lane is 0 → soft-land 0.
const hueAfter = hueInit.map(([x, y, z, w]) => [
  Math.trunc(((x + 15) << 8) / 512),
  Math.trunc(((y + 0) << 8) / 1024),
  0,
  Math.trunc(((w + 3) << 8) / 2048),
]);
ex.lila_frame();
for (let r = 0; r < 3; r++)
  eq(ex.lila_pool_cell_read(0, M, r, 0), hueInit[r] && [768, 1792, 3328][r] + mDelta[r], `m[${r}] after frame 1`);
for (let r = 0; r < 3; r++)
  for (let l = 0; l < 4; l++)
    eq(ex.lila_pool_cell_read(0, HUE, r, l), hueAfter[r][l], `hue[${r}].${"xyzw"[l]} after frame 1`);
eq(ex.lila_pool_len(0), 3, "len unchanged after frame");

// ---- host write → game memory (t is a field the game never touches) ----
eq(ex.lila_pool_cell_write(0, T, 0, 0, 4242), 0, "cell_write(t[0]) lands");
ex.lila_frame();
eq(ex.lila_pool_cell_read(0, T, 0, 0), 4242, "host write survived a frame");
eq(ex.lila_pool_cell_read(0, M, 0, 0), [768, 1792, 3328][0] + 2 * mDelta[0], "m[0] delta still exact — game intact");
eq(ex.lila_pool_cell_write(0, T, 0, 0, 256), 0, "restore t[0]");
eq(ex.lila_pool_cell_read(0, T, 0, 0), 256, "t[0] restored");

// ---- raw addressing: cell_addr + DataView must match the checked path ----
// cell_addr returns a LINEAR wasm address (mem base included) — DataView
// indexes linear memory directly, no base subtraction.
const addr = ex.lila_pool_cell_addr(0, M, 1, 0);
ok(addr > 0, "cell_addr(m[1]) linear");
eq(dv.getInt32(addr, true), ex.lila_pool_cell_read(0, M, 1, 0),
   "DataView@addr == checked read");
dv.setInt32(addr, 12345, true);
eq(ex.lila_pool_cell_read(0, M, 1, 0), 12345, "DataView write visible to checked read");
eq(ex.lila_pool_cell_write(0, M, 1, 0, 1792 + 2 * mDelta[1]), 0, "restore m[1]");
// vec4 lane plan: lane l of a row lives in the field's lane-l COLUMN
// (SoA — the loader's prefix sum allocates hue FOUR columns), so
// consecutive lanes sit cap*4 = 32 bytes apart, and every lane plane
// holds cap row cells — never overflows into a neighbor.
eq(ex.lila_pool_cell_addr(0, HUE, 2, 1) - ex.lila_pool_cell_addr(0, HUE, 2, 0), 32,
   "vec4 lanes ride their own columns (cap*4 stride)");

// ---- negatives: schema bounds are loud, reads soft-land, writes report ----
eq(ex.lila_pool_cap(1), -1, "cap(pool 1) = -1");
eq(ex.lila_pool_cap(-1), -1, "cap(-1) = -1");
eq(ex.lila_pool_len(1), -1, "len(pool 1) = -1");
eq(ex.lila_pool_fields(1), -1, "fields(pool 1) = -1");
eq(ex.lila_pool_fwidth(0, 4), -1, "fwidth(field 4) = -1");
eq(ex.lila_pool_fwidth(1, 0), -1, "fwidth(pool 1) = -1");
eq(ex.lila_pool_fvt(0, -1), -1, "fvt(field -1) = -1");
eq(ex.lila_pool_fcol(0, 99), -1, "fcol(field 99) = -1");
eq(ex.lila_pool_cell_read(0, T, 3, 0), 0, "read row 3 (past live count) soft-lands 0");
eq(ex.lila_pool_cell_read(0, T, 0, 1), 0, "read lane 1 of width-1 soft-lands 0");
eq(ex.lila_pool_cell_read(0, HUE, 2, 4), 0, "read lane 4 of width-4 soft-lands 0");
eq(ex.lila_pool_cell_read(1, T, 0, 0), 0, "read pool 1 soft-lands 0");
eq(ex.lila_pool_cell_write(0, T, 3, 0, 7), -1, "write past live count reports -1");
eq(ex.lila_pool_cell_write(0, T, 0, 1, 7), -1, "write lane 1 of width-1 reports -1");
eq(ex.lila_pool_cell_write(1, T, 0, 0, 7), -1, "write pool 1 reports -1");
eq(ex.lila_pool_cell_addr(0, HUE, 3, 0), -1, "addr row 3 = -1");
eq(ex.lila_pool_cell_addr(0, T, 0, 3), -1, "addr lane 3 of width-1 = -1");

// ---- determinism sanity: one more frame keeps every formula exact ----
ex.lila_frame();
for (let r = 0; r < 3; r++)
  eq(ex.lila_pool_cell_read(0, M, r, 0), [768, 1792, 3328][r] + 3 * mDelta[r], `m[${r}] after frame 3`);

// ---- v23.13: memory-map introspection exports (the editor inspector) ----
// The values are the default profile's comptime constants; the CONTRACT is
// that they match core.zig (pinned here so a profile change fails loudly
// instead of silently misrendering the editor's entity table).
eq(ex.lila_addr_globals(), 0x80, "addr_globals = 0x80");
eq(ex.lila_addr_meta(), 0x100, "addr_meta = 0x100");
ok(ex.lila_meta_stride() === (ex.lila_cap_ent() * 2 + Math.ceil(ex.lila_cap_ent() / 64) * 8),
   "meta_stride == gens + bitmap for cap_ent", ex.lila_meta_stride());
ok(ex.lila_addr_dense() >= 0x100 + ex.lila_cap_types() * ex.lila_meta_stride(),
   "dense plane past the meta planes", ex.lila_addr_dense());
ok(ex.lila_addr_dense() % 64 === 0, "dense plane 64B-aligned");
eq(ex.lila_dense_stride(), ex.lila_cap_ent() * 64, "dense_stride = cap_ent * 64");
eq(ex.lila_addr_cold(), ex.lila_addr_dense() + ex.lila_cap_types() * ex.lila_dense_stride(),
   "cold plane directly after the dense planes");
eq(ex.lila_cold_stride(), ex.lila_cap_ent() * 16, "cold_stride = cap_ent * 16");

// ---- v49 / wasm ABI 6: THE PACK TWINS (P26.1, the browser tier's door) ----
// The address twins' decode, proven LIVE on the committed module: the same
// committed .lilapak the C tier's probe loads (demo/forge_pak), written
// into linear memory at a 16-ALIGNED page (memory pages are 64KiB — the
// aligned-cast contract), loaded through lila_pak_load, and every view
// read back through the DataView the same way an editor host would.
{
  eq(ex.lila_version(), 7, "wasm abi version = 7 (v74: the mosaic feed; 6 was the pack surface)");

  // grow FOUR fresh pages; note the OLD DataView dies with the grow
  // (WebAssembly detaches the buffer) — a fresh one reads the pak plane
  const page = ex.memory.grow(4);
  const base = page * 65536;                 // 16-aligned by construction
  const pakAddr = base;                      // the good copy
  const badAddr = base + 65536;              // the tampered copy (own page)
  const rrow    = base + 131072;             // 12B region-row scratch
  const bAddr   = base + 131136;             // 24B bbox scratch
  const nameAddr = base + 131200;            // error-name scratch

  const pak = fs.readFileSync(path.join(ROOT, "demo/forge_pak/game.lilapak"));
  new Uint8Array(ex.memory.buffer, pakAddr, pak.length).set(pak);
  const dv2 = new DataView(ex.memory.buffer);

  eq(ex.lila_pak_load(pakAddr, pak.length), 10, "lila_pak_load -> 10 regions");
  eq(ex.lila_pak_region_count(), 10, "region count twin");

  // region 0 = LMAN: the 12-byte manifest row (tag, index, len)
  eq(ex.lila_pak_region(0, rrow), 0, "lila_pak_region(0) ok");
  const tag = String.fromCharCode(dv2.getUint8(rrow), dv2.getUint8(rrow + 1),
                                  dv2.getUint8(rrow + 2), dv2.getUint8(rrow + 3));
  ok(tag === "LMAN", "region 0 tag LMAN", tag);
  eq(dv2.getUint32(rrow + 4, true), 0, "region 0 index 0");
  eq(dv2.getUint32(rrow + 8, true), 1516, "region 0 len 1516 (the manifest)");

  // THE ADDRESS TWIN: region 0's bytes ARE the committed manifest file
  const lmanAddr = ex.lila_pak_region_ptr(0);
  const lmanBytes = new Uint8Array(ex.memory.buffer, lmanAddr, 1516);
  const manFile = fs.readFileSync(path.join(ROOT, "demo/forge_pak/game.lilamanifest"));
  ok(lmanAddr > 0 && Buffer.compare(Buffer.from(lmanBytes), manFile) === 0,
     "region 0 bytes == the committed game.lilamanifest");

  // the meshes: counts + one exact address-twin read (the beads origin
  // vert's q cells are EXACTLY zero — the dequant anchor)
  eq(ex.lila_pak_mesh_count(), 2, "mesh count 2");
  eq(ex.lila_pak_mesh_vert_count(0), 353, "lattice verts 353");
  eq(ex.lila_pak_mesh_tri_count(0), 512, "lattice tris 512");
  eq(ex.lila_pak_mesh_meshlet_count(0), 8, "lattice meshlets 8");
  eq(ex.lila_pak_mesh_lod_count(0), 0, "lattice LODs 0");
  eq(ex.lila_pak_mesh_vert_count(1), 88, "beads verts 88");
  eq(ex.lila_pak_mesh_tri_count(1), 128, "beads tris 128");
  eq(ex.lila_pak_mesh_meshlet_count(1), 2, "beads meshlets 2");
  eq(ex.lila_pak_mesh_lod_count(1), 1, "beads LODs 1");
  const vxAddr = ex.lila_pak_mesh_verts(1);
  ok(vxAddr > 0 && dv2.getUint16(vxAddr, true) === 0 &&
     dv2.getUint16(vxAddr + 2, true) === 0 && dv2.getUint16(vxAddr + 4, true) === 0,
     "beads origin vert q cells == (0,0,0)");

  // the bbox twin: 24 bytes out — the dyadic dequant box, bit-exact
  eq(ex.lila_pak_mesh_bbox(1, bAddr), 0, "lila_pak_mesh_bbox(1) ok");
  eq(dv2.getFloat32(bAddr, true), 0, "beads bb_min.x = 0");
  eq(dv2.getFloat32(bAddr + 12, true), 0.0625, "beads bb_extent.x = 8/128");
  eq(dv2.getFloat32(bAddr + 20, true), 0.0234375, "beads bb_extent.z = 6/256");

  // the loud contract, through the twin: a tampered byte fires -8 BY
  // NAME and installs NOTHING; the clear twin drops a good load
  new Uint8Array(ex.memory.buffer, badAddr, pak.length).set(pak);
  new Uint8Array(ex.memory.buffer, badAddr + 2048, 1)[0] ^= 0xFF; // inside PALT
  eq(ex.lila_pak_load(badAddr, pak.length), -8, "tampered payload fires -8");
  eq(ex.lila_pak_region_count(), -1, "failed load installs nothing");
  const nlen = ex.lila_pak_error_name(-8, nameAddr, 128);
  let fire = "";
  for (let i = 0; i < nlen; i++) fire += String.fromCharCode(dv2.getUint8(nameAddr + i));
  ok(fire === "pak: region digest mismatch (tampered payload)",
     "error name twin renders the contract text", fire);
  eq(ex.lila_pak_load(pakAddr, pak.length), 10, "the good pak reloads");
  ex.lila_pak_clear();
  eq(ex.lila_pak_region_count(), -1, "lila_pak_clear drops the load");
}

// ---- v52 / wasm ABI 6: THE QUILT TWINS (P26.3, the editor viewport's door)
// The v51 fixture's exact views — the ones the EDITOR'S PAK TAB consumes
// (demo/forge_quilt, the textured + LOD ladder pak). The ladder rides the
// 28B LodView rows + the flat lod_ids arena; the atlas rides region bytes
// (8B w/h header + packed RGBA); the LMAN pins the mesh->tex binding.
{
  const qpak = fs.readFileSync(path.join(ROOT, "demo/forge_quilt/game.lilapak"));
  const qpage = ex.memory.grow(2);
  const qAddr = qpage * 65536;                // 16-aligned by construction
  const qbad = qAddr + 65536;                 // the tampered copy (own page)
  const qrow = qAddr + 65536 - 4096;         // scratch (page 1's tail, 16-aligned)
  const qname = qAddr + 65536 - 3968;        // error-name scratch (128B)
  new Uint8Array(ex.memory.buffer, qAddr, qpak.length).set(qpak);
  const dv3 = new DataView(ex.memory.buffer);

  eq(ex.lila_pak_load(qAddr, qpak.length), 9, "quilt lila_pak_load -> 9 regions");
  // the region table: tags + lens (the quilt's exact shape)
  const wantRegions = [
    ["LMAN", 0, 1215], ["PALT", 0, 24], ["BANK", 0, 20], ["TSDF", 0, 72],
    ["TNRM", 0, 200], ["ATL1", 4294967295, 40968], ["ATLS", 4294967295, 14],
    ["PGXS", 4294967295, 2], ["MESH", 0, 10680],
  ];
  let regionsOk = true;
  for (let i = 0; i < 9; i++) {
    ex.lila_pak_region(i, qrow);
    const tag = String.fromCharCode(dv3.getUint8(qrow), dv3.getUint8(qrow + 1),
                                     dv3.getUint8(qrow + 2), dv3.getUint8(qrow + 3));
    const idx = dv3.getUint32(qrow + 4, true), len = dv3.getUint32(qrow + 8, true);
    if (tag !== wantRegions[i][0] || idx !== wantRegions[i][1] || len !== wantRegions[i][2])
      regionsOk = false;
  }
  ok(regionsOk, "quilt region table (9 tags/idx/lens)", "see fails");

  // the mesh feed + the LADDER twin (the 28B LodView rows + the ids arena)
  eq(ex.lila_pak_mesh_count(), 1, "quilt mesh count 1");
  eq(ex.lila_pak_mesh_vert_count(0), 343, "quilt verts 343");
  eq(ex.lila_pak_mesh_tri_count(0), 512, "quilt tris 512");
  eq(ex.lila_pak_mesh_meshlet_count(0), 6, "quilt meshlets 6");
  eq(ex.lila_pak_mesh_lod_count(0), 5, "quilt LODs 5");
  const lodAddr = ex.lila_pak_mesh_lods(0);
  const idsAddr = ex.lila_pak_mesh_lod_ids(0);
  const wantLadder = [
    { ids: [1, 2], maxError: 0.008359476923942566 },
    { ids: [4, 5], maxError: 0.009083367884159088 },
    { ids: [0, 3], maxError: 0.015516769140958786 },
    { ids: [1, 2, 0, 3], maxError: 0.008195385336875916 },
    { ids: [4, 5, 1, 2, 0, 3], maxError: 0.006497807800769806 },
  ];
  let ladderOk = true, idsTotal = 0;
  for (let k = 0; k < 5; k++) {
    const o = lodAddr + k * 28;
    const first = dv3.getUint32(o, true), n = dv3.getUint32(o + 4, true);
    const me = dv3.getFloat32(o + 8, true);
    const ids = [];
    for (let i = 0; i < n; i++) ids.push(dv3.getUint32(idsAddr + (first + i) * 4, true));
    if (me !== wantLadder[k].maxError || JSON.stringify(ids) !== JSON.stringify(wantLadder[k].ids))
      ladderOk = false;
    idsTotal += n;
  }
  ok(ladderOk, "quilt ladder twin (5 levels: ids + bit-exact max_error)", "see fails");
  eq(idsTotal, 16, "quilt lod_ids arena carries 16 ids (2+2+2+4+6)");

  // the atlas twin: ATL1's 8B header + the rect's corner texels, and the
  // ATLS row the manifest's tex binding names
  let atl1Ptr = 0, atlsPtr = 0;
  for (let i = 0; i < 9; i++) {
    ex.lila_pak_region(i, qrow);
    const tag = String.fromCharCode(dv3.getUint8(qrow), dv3.getUint8(qrow + 1),
                                     dv3.getUint8(qrow + 2), dv3.getUint8(qrow + 3));
    if (tag === "ATL1") atl1Ptr = ex.lila_pak_region_ptr(i);
    if (tag === "ATLS") atlsPtr = ex.lila_pak_region_ptr(i);
  }
  eq(dv3.getUint32(atl1Ptr, true), 1024, "quilt atlas page 1024 wide");
  eq(dv3.getUint32(atl1Ptr + 4, true), 10, "quilt atlas page 10 tall");
  // rect (1,1 8x8): the four quadrant corner texels — the ground truth
  // the viewport's NEAREST sampler reads (offset by the 8B page header)
  const qtexel = (x, y) => {
    const o = atl1Ptr + 8 + (y * 1024 + x) * 4;
    return [dv3.getUint8(o), dv3.getUint8(o + 1), dv3.getUint8(o + 2)];
  };
  ok(JSON.stringify(qtexel(1, 1)) === "[255,0,0]", "quilt rect TL texel red", qtexel(1, 1));
  ok(JSON.stringify(qtexel(8, 1)) === "[0,255,0]", "quilt rect TR texel green", qtexel(8, 1));
  ok(JSON.stringify(qtexel(1, 8)) === "[0,0,255]", "quilt rect BL texel blue", qtexel(1, 8));
  ok(JSON.stringify(qtexel(8, 8)) === "[255,255,255]", "quilt rect BR texel white", qtexel(8, 8));
  // the ATLS row: sprite 0, tex 0, rect (1,1 8x8)
  const cnt = dv3.getUint16(atlsPtr, true);
  ok(cnt === 1 && dv3.getUint16(atlsPtr + 2, true) === 0 && dv3.getUint16(atlsPtr + 4, true) === 0 &&
     dv3.getUint16(atlsPtr + 6, true) === 1 && dv3.getUint16(atlsPtr + 8, true) === 1 &&
     dv3.getUint16(atlsPtr + 10, true) === 8 && dv3.getUint16(atlsPtr + 12, true) === 8,
     "quilt ATLS row (sprite 0, tex 0, rect 1,1 8x8)", cnt);

  // the LMAN twin: the manifest text carries the mesh->tex binding needle
  const lmanAddr = ex.lila_pak_region_ptr(0);
  let lmanTxt = "";
  for (let i = 0; i < 1215; i++) lmanTxt += String.fromCharCode(dv3.getUint8(lmanAddr + i));
  ok(lmanTxt.indexOf('"render": {"kind":"mesh","tex":0}') >= 0,
     "quilt manifest carries the render/tex binding needle");

  // the UV twins: the forge clusters rows BY MESHLET (not OBJ order) —
  // row 0 is the (0,0,0)/(0,0) origin vert, row 341 the far corner with
  // uv raw (65535,65535) (grid 16,16 — round-half-up of 16*65535/16)
  const qv = ex.lila_pak_mesh_verts(0);
  ok(dv3.getUint16(qv + 8, true) === 0 && dv3.getUint16(qv + 10, true) === 0 &&
     dv3.getInt16(qv, true) === 0 && dv3.getInt16(qv + 2, true) === 0 && dv3.getInt16(qv + 4, true) === 0,
     "quilt vert 0 = the origin (q 0,0,0 / uv 0,0)");
  ok(dv3.getUint16(qv + 341 * 12 + 8, true) === 65535 &&
     dv3.getUint16(qv + 341 * 12 + 10, true) === 65535,
     "quilt vert 341 uv raw == (65535,65535) (the far corner)");

  // the loud contract, quilt edition: tamper the ATL1 padding row -> -8 BY
  // NAME, nothing installed; the good pak reloads; clear drops it
  new Uint8Array(ex.memory.buffer, qbad, qpak.length).set(qpak);
  new Uint8Array(ex.memory.buffer, qbad + (atl1Ptr - qAddr) + 40960, 1)[0] ^= 0xFF; // ATL1's last row
  eq(ex.lila_pak_load(qbad, qpak.length), -8, "quilt tampered ATL1 fires -8");
  eq(ex.lila_pak_region_count(), -1, "quilt failed load installs nothing");
  const qnlen = ex.lila_pak_error_name(-8, qname, 128);
  let qfire = "";
  for (let i = 0; i < qnlen; i++) qfire += String.fromCharCode(dv3.getUint8(qname + i));
  ok(qfire === "pak: region digest mismatch (tampered payload)",
     "quilt error name twin renders the contract text", qfire);
  eq(ex.lila_pak_load(qAddr, qpak.length), 9, "the good quilt pak reloads");
  ex.lila_pak_clear();
  eq(ex.lila_pak_region_count(), -1, "quilt clear drops the load");
}

// ---- v59 / wasm ABI 6: THE CRATE TWINS (the multi-mesh pak's door) ----
// The v59 fixture's exact views — the editor's ML/MB pak legs consume
// these through the SAME wasm engine surface (demo/forge_multipak: ONE
// glTF file with THREE meshes -> TWO #mesh-name-selected MESH regions in
// ONE sealed pak). The pins: the 10-region table, mesh_count == 2 (the
// file's third mesh — the unnamed fin — filtered by the selector), BOTH
// meshes' feeds + their meshlet rows (the two feeds are genuinely
// different data), the LMAN's entity names + the render/tex needle both
// meshes carry, the ATLS row + the ATL1 corner texels, the per-mesh uv
// anchors (the lid's origin row uv (0,0); the box's bbox-min corner row
// uv raw (8192,8192) = 1/8 — the [1/8,5/8] sampling range), and the loud
// contract (a tampered MESH payload fires -8 BY NAME, nothing installed,
// the good pak reloads, clear drops it).
{
  const cpak = fs.readFileSync(path.join(ROOT, "demo/forge_multipak/game.lilapak"));
  const cpage = ex.memory.grow(2);
  const cAddr = cpage * 65536;                // 16-aligned by construction
  const cbad = cAddr + 65536;                 // the tampered copy (own page)
  const crow = cAddr + 65536 - 4096;          // scratch (page 1's tail, 16-aligned)
  const cname = cAddr + 65536 - 3968;         // error-name scratch (128B)
  new Uint8Array(ex.memory.buffer, cAddr, cpak.length).set(cpak);
  const dv4 = new DataView(ex.memory.buffer);

  eq(ex.lila_pak_load(cAddr, cpak.length), 10, "crate lila_pak_load -> 10 regions");
  // the region table: the multi-mesh pak's exact shape (MESH x2)
  const wantCrate = [
    ["LMAN", 0, 1502], ["PALT", 0, 24], ["BANK", 0, 20], ["TSDF", 0, 72],
    ["TNRM", 0, 200], ["ATL1", 4294967295, 40968], ["ATLS", 4294967295, 14],
    ["PGXS", 4294967295, 2], ["MESH", 0, 2700], ["MESH", 1, 760],
  ];
  let crateRegionsOk = true;
  for (let i = 0; i < 10; i++) {
    ex.lila_pak_region(i, crow);
    const tag = String.fromCharCode(dv4.getUint8(crow), dv4.getUint8(crow + 1),
                                     dv4.getUint8(crow + 2), dv4.getUint8(crow + 3));
    const idx = dv4.getUint32(crow + 4, true), len = dv4.getUint32(crow + 8, true);
    if (tag !== wantCrate[i][0] || idx !== wantCrate[i][1] || len !== wantCrate[i][2])
      crateRegionsOk = false;
  }
  ok(crateRegionsOk, "crate region table (10 tags/idx/lens, MESH x2)", "see fails");

  // BOTH meshes' feeds (the file carries THREE meshes — the selector
  // filtered: the pak's mesh_count is the non-vacuity pin)
  eq(ex.lila_pak_mesh_count(), 2, "crate mesh count 2 (the file carries 3 — the selector filtered)");
  eq(ex.lila_pak_mesh_vert_count(0), 88, "lid verts 88");
  eq(ex.lila_pak_mesh_tri_count(0), 128, "lid tris 128");
  eq(ex.lila_pak_mesh_meshlet_count(0), 2, "lid meshlets 2");
  eq(ex.lila_pak_mesh_lod_count(0), 0, "lid LODs 0");
  eq(ex.lila_pak_mesh_vert_count(1), 25, "box verts 25");
  eq(ex.lila_pak_mesh_tri_count(1), 32, "box tris 32");
  eq(ex.lila_pak_mesh_meshlet_count(1), 1, "box meshlets 1");
  eq(ex.lila_pak_mesh_lod_count(1), 0, "box LODs 0");
  // the meshlet rows, EXACTLY (the two feeds are genuinely different data)
  const ml0 = ex.lila_pak_mesh_meshlets(0);
  ok(dv4.getUint32(ml0, true) === 0 && dv4.getUint32(ml0 + 4, true) === 99 &&
     dv4.getUint32(ml0 + 32, true) === 99 && dv4.getUint32(ml0 + 36, true) === 29,
     "lid meshlet rows [(0,99),(99,29)]");
  const ml1 = ex.lila_pak_mesh_meshlets(1);
  ok(dv4.getUint32(ml1, true) === 0 && dv4.getUint32(ml1 + 4, true) === 32,
     "box meshlet row [(0,32)]");

  // the LMAN twin: BOTH entity names + the render/tex needle both meshes
  // carry (the v52 needle, twice in the multi pak)
  const lmanAddr2 = ex.lila_pak_region_ptr(0);
  let lmanTxt2 = "";
  for (let i = 0; i < 1502; i++) lmanTxt2 += String.fromCharCode(dv4.getUint8(lmanAddr2 + i));
  ok(lmanTxt2.indexOf('"entity": "Lid"') >= 0 && lmanTxt2.indexOf('"entity": "Box"') >= 0,
     "crate manifest names both entities");
  const needleCount = lmanTxt2.split('"render": {"kind":"mesh","tex":0}').length - 1;
  ok(needleCount === 2, "crate manifest carries the tex binding needle TWICE", needleCount);

  // the ATLS row (sprite 0, tex 0, rect 1,1 8x8 — the same standing art)
  let atlsPtr2 = 0;
  for (let i = 0; i < 10; i++) {
    ex.lila_pak_region(i, crow);
    const tag = String.fromCharCode(dv4.getUint8(crow), dv4.getUint8(crow + 1),
                                     dv4.getUint8(crow + 2), dv4.getUint8(crow + 3));
    if (tag === "ATLS") atlsPtr2 = ex.lila_pak_region_ptr(i);
  }
  ok(dv4.getUint16(atlsPtr2, true) === 1 && dv4.getUint16(atlsPtr2 + 2, true) === 0 &&
     dv4.getUint16(atlsPtr2 + 4, true) === 0 && dv4.getUint16(atlsPtr2 + 6, true) === 1 &&
     dv4.getUint16(atlsPtr2 + 8, true) === 1 && dv4.getUint16(atlsPtr2 + 10, true) === 8 &&
     dv4.getUint16(atlsPtr2 + 12, true) === 8,
     "crate ATLS row (sprite 0, tex 0, rect 1,1 8x8)");

  // the per-mesh uv anchors: the lid's vert row 0 IS the origin (q 0,0,0 /
  // uv raw (0,0) — the quilt's anchor holds for the lid); the box's rows
  // are meshlet-reordered, so its bbox-min corner row is FOUND by scan:
  // uv raw (8192, 8192) = 1/8 — the [1/8, 5/8] sampling range's floor
  const lv = ex.lila_pak_mesh_verts(0);
  ok(dv4.getUint16(lv + 8, true) === 0 && dv4.getUint16(lv + 10, true) === 0 &&
     dv4.getInt16(lv, true) === 0 && dv4.getInt16(lv + 2, true) === 0 && dv4.getInt16(lv + 4, true) === 0,
     "crate lid vert 0 = the origin (q 0,0,0 / uv 0,0)");
  const bv = ex.lila_pak_mesh_verts(1);
  let boxAnchor = false;
  for (let i = 0; i < 25; i++) {
    if (dv4.getUint16(bv + i * 12 + 8, true) === 8192 && dv4.getUint16(bv + i * 12 + 10, true) === 8192 &&
        dv4.getInt16(bv + i * 12, true) === 0 && dv4.getInt16(bv + i * 12 + 2, true) === 0 &&
        dv4.getInt16(bv + i * 12 + 4, true) === 0) { boxAnchor = true; break; }
  }
  ok(boxAnchor, "crate box carries its bbox-min corner row (uv raw (8192,8192) = 1/8)");

  // the loud contract, crate edition: tamper mesh 1's MESH payload -> -8
  // BY NAME, nothing installed; the good pak reloads; clear drops it
  let mesh1Off = 0;
  for (let i = 0; i < 10; i++) {
    ex.lila_pak_region(i, crow);
    const tag = String.fromCharCode(dv4.getUint8(crow), dv4.getUint8(crow + 1),
                                     dv4.getUint8(crow + 2), dv4.getUint8(crow + 3));
    const idx = dv4.getUint32(crow + 4, true);
    if (tag === "MESH" && idx === 1) mesh1Off = dv4.getUint32(crow + 8, true);
  }
  new Uint8Array(ex.memory.buffer, cbad, cpak.length).set(cpak);
  new Uint8Array(ex.memory.buffer, cbad + mesh1Off + 200, 1)[0] ^= 0xFF; // box MESH payload
  eq(ex.lila_pak_load(cbad, cpak.length), -8, "crate tampered MESH fires -8");
  eq(ex.lila_pak_region_count(), -1, "crate failed load installs nothing");
  const cnlen = ex.lila_pak_error_name(-8, cname, 128);
  let cfire = "";
  for (let i = 0; i < cnlen; i++) cfire += String.fromCharCode(dv4.getUint8(cname + i));
  ok(cfire === "pak: region digest mismatch (tampered payload)",
     "crate error name twin renders the contract text", cfire);
  eq(ex.lila_pak_load(cAddr, cpak.length), 10, "the good crate pak reloads");
  ex.lila_pak_clear();
  eq(ex.lila_pak_region_count(), -1, "crate clear drops the load");
}

// ---- v61 / wasm ABI 6: THE SKINRIG TWIN (the skinned FGM1 door) ----
// The v61 fixture's exact views through the SAME wasm engine surface
// (demo/forge_skinrig: ONE skinned glTF -> MESH#0 + RIG1#0 in ONE sealed
// pak — the forge door opened to skins). The pins: the 3-region table
// (RIG1 rides the mesh's own ordinal — the pairing law), mesh_count == 1
// (the runtime skips non-MESH regions — zero engine bytes), the MESH
// counts, and the RIG1 region's OWN BYTES through lila_pak_region_ptr:
// the header (3 joints, 8 verts — the CROSS-SECTION LAW vs the MESH's own
// count), the parents-first chain, the column-major IBM translations
// (cells 12/13/14), one full influence row (4 u8 joints + 4 u16
// Q0.8-of-256 cells — the rigid bind lands cell 256, the u16-width
// reason), every row's sum == 256 EXACT, and the loud contract (a
// tampered RIG1 payload fires -8 BY NAME, nothing installed, the good
// pak reloads, clear drops it).
{
  const spak = fs.readFileSync(path.join(ROOT, "demo/forge_skinrig/game.lilapak"));
  const spage = ex.memory.grow(2);
  const sAddr = spage * 65536;
  const sbad = sAddr + 65536;
  const srow = sAddr + 65536 - 4096;
  const sname = sAddr + 65536 - 3968;
  new Uint8Array(ex.memory.buffer, sAddr, spak.length).set(spak);
  const dvs = new DataView(ex.memory.buffer);

  eq(ex.lila_pak_load(sAddr, spak.length), 3, "skinrig lila_pak_load -> 3 regions");
  const wantSkinrig = [["LMAN", 0, 621], ["MESH", 0, 244], ["RIG1", 0, 396]];
  let skinrigRegionsOk = true;
  for (let i = 0; i < 3; i++) {
    ex.lila_pak_region(i, srow);
    const tag = String.fromCharCode(dvs.getUint8(srow), dvs.getUint8(srow + 1),
                                     dvs.getUint8(srow + 2), dvs.getUint8(srow + 3));
    const idx = dvs.getUint32(srow + 4, true), len = dvs.getUint32(srow + 8, true);
    if (tag !== wantSkinrig[i][0] || idx !== wantSkinrig[i][1] || len !== wantSkinrig[i][2])
      skinrigRegionsOk = false;
  }
  ok(skinrigRegionsOk, "skinrig region table (LMAN + MESH#0 + RIG1#0 — the pairing law)", "see fails");

  eq(ex.lila_pak_mesh_count(), 1, "skinrig mesh count 1 (RIG1 is not a MESH region)");
  eq(ex.lila_pak_mesh_vert_count(0), 8, "skinrig verts 8 (nothing welds)");
  eq(ex.lila_pak_mesh_tri_count(0), 6, "skinrig tris 6");

  // the RIG1 region's own bytes (the raw region API — the host surface)
  const rigPtr = ex.lila_pak_region_ptr(2);
  ok(String.fromCharCode(dvs.getUint8(rigPtr), dvs.getUint8(rigPtr + 1),
                          dvs.getUint8(rigPtr + 2), dvs.getUint8(rigPtr + 3)) === "RIG1",
     "skinrig RIG1 magic");
  eq(dvs.getUint32(rigPtr + 4, true), 3, "skinrig RIG1 joint count 3");
  eq(dvs.getUint32(rigPtr + 8, true), 8,
     "skinrig RIG1 vert count 8 == the MESH's own count (the cross-section law)");
  ok(dvs.getInt32(rigPtr + 12, true) === -1 && dvs.getInt32(rigPtr + 16, true) === 0 &&
     dvs.getInt32(rigPtr + 20, true) === 1,
     "skinrig parents == [-1, 0, 1] (the parents-first chain)");
  const ibmBase = rigPtr + 24;
  ok(dvs.getFloat32(ibmBase + 48, true) === 0 && dvs.getFloat32(ibmBase + 52, true) === 0 &&
     dvs.getFloat32(ibmBase + 56, true) === 0,
     "skinrig IBM slot0 (node0 root) translation (0,0,0) in cells 12/13/14");
  ok(dvs.getFloat32(ibmBase + 64 + 48, true) === -2 && dvs.getFloat32(ibmBase + 64 + 52, true) === 0,
     "skinrig IBM slot1 (node1) translation (-2,0,0)");
  ok(dvs.getFloat32(ibmBase + 128 + 48, true) === -2 &&
     dvs.getFloat32(ibmBase + 128 + 52, true) === -2,
     "skinrig IBM slot2 (node2) translation (-2,-2,0)");
  // one full influence row (row 0 = src v0, the rigid bind): joints
  // [0,2,2,2] + weights [256,0,0,0] — 256 as u16 LE is (0x00, 0x01)
  const jwBase = rigPtr + 12 + 12 + 192 + 36 + 48;
  ok(dvs.getUint8(jwBase) === 0 && dvs.getUint8(jwBase + 1) === 2 &&
     dvs.getUint8(jwBase + 2) === 2 && dvs.getUint8(jwBase + 3) === 2,
     "skinrig row 0 joints [0,2,2,2] (the pads ride the remap, inert at weight 0)");
  ok(dvs.getUint16(jwBase + 4, true) === 256 && dvs.getUint16(jwBase + 6, true) === 0 &&
     dvs.getUint16(jwBase + 8, true) === 0 && dvs.getUint16(jwBase + 10, true) === 0,
     "skinrig row 0 weights [256,0,0,0] — the rigid bind lands cell 256 (u16 width)");
  let sumsOk = true;
  for (let v = 0; v < 8; v++) {
    let s = 0;
    for (let k = 0; k < 4; k++) s += dvs.getUint16(jwBase + v * 12 + 4 + 2 * k, true);
    if (s !== 256) sumsOk = false;
  }
  ok(sumsOk, "skinrig every RIG1 row sums to 256 EXACT (the shared Q0.8 law)");

  // the loud contract, skinrig edition: tamper the RIG1 payload -> -8 BY
  // NAME, nothing installed; the good pak reloads; clear drops it.
  // v62 FIND: this loop used to read the API row's +8 field — which is
  // the region LENGTH, not its file offset — so the tamper actually
  // landed in the LMAN region (still -8, the seal held, the test passed
  // by accident). The offset lives in the FILE's own TOC: row i at
  // 48 + i*48, offset field at +8 — read it there.
  let rigOff = 0;
  for (let i = 0; i < 3; i++) {
    ex.lila_pak_region(i, srow);
    const tag = String.fromCharCode(dvs.getUint8(srow), dvs.getUint8(srow + 1),
                                     dvs.getUint8(srow + 2), dvs.getUint8(srow + 3));
    if (tag === "RIG1") rigOff = dvs.getUint32(sAddr + 48 + i * 48 + 8, true);
  }
  new Uint8Array(ex.memory.buffer, sbad, spak.length).set(spak);
  new Uint8Array(ex.memory.buffer, sbad + rigOff + 300, 1)[0] ^= 0xFF; // a jw byte
  eq(ex.lila_pak_load(sbad, spak.length), -8, "skinrig tampered RIG1 fires -8");
  eq(ex.lila_pak_region_count(), -1, "skinrig failed load installs nothing");
  const snlen = ex.lila_pak_error_name(-8, sname, 128);
  let sfire = "";
  for (let i = 0; i < snlen; i++) sfire += String.fromCharCode(dvs.getUint8(sname + i));
  ok(sfire === "pak: region digest mismatch (tampered payload)",
     "skinrig error name twin renders the contract text", sfire);
  eq(ex.lila_pak_load(sAddr, spak.length), 3, "the good skinrig pak reloads");
  ex.lila_pak_clear();
  eq(ex.lila_pak_region_count(), -1, "skinrig clear drops the load");
}

// ---- v62 / wasm ABI 7: THE MULTIRIG TWIN (multi-mesh SKINNED selection) ----
// The v62 fixture's exact views through the SAME wasm engine surface
// (demo/forge_multirig: ONE multi-skin glTF -> TWO #mesh-name-selected
// rigs in ONE sealed pak — the per-mesh skin law). The pins: the
// 5-region table (MESH#0 + RIG1#0 + MESH#1 + RIG1#1 — the pairing law
// at BOTH ordinals), mesh_count == 2 (the runtime skips the rigs — zero
// engine bytes), BOTH MESH counts, BOTH rigs' own headers through
// lila_pak_region_ptr (the arm: 3 joints / 8 verts — the cross-section
// law vs MESH#0's own count; the leg: 1 joint / 6 verts — the
// cross-section law vs MESH#1's own count; two genuinely different
// rigs), the leg's DISTINCT translation IBM (0,0,-4) in cells 12/13/14
// (the content pin for WHICH skin resolved), the leg's rigid influence
// rows (cell 256), and the loud contract (a tampered RIG1#1 payload
// fires -8 BY NAME, nothing installed, the good pak reloads, clear
// drops it).
{
  const mpak = fs.readFileSync(path.join(ROOT, "demo/forge_multirig/game.lilapak"));
  const mpage = ex.memory.grow(2);
  const mAddr = mpage * 65536;
  const mbad = mAddr + 65536;
  const mrow = mAddr + 65536 - 4096;
  const mname = mAddr + 65536 - 3968;
  new Uint8Array(ex.memory.buffer, mAddr, mpak.length).set(mpak);
  const mvs = new DataView(ex.memory.buffer);

  eq(ex.lila_pak_load(mAddr, mpak.length), 5, "multirig lila_pak_load -> 5 regions");
  const wantMultirig = [["LMAN", 0, 899], ["MESH", 0, 244], ["RIG1", 0, 396],
                        ["MESH", 1, 196], ["RIG1", 1, 180]];
  let multirigRegionsOk = true;
  for (let i = 0; i < 5; i++) {
    ex.lila_pak_region(i, mrow);
    const tag = String.fromCharCode(mvs.getUint8(mrow), mvs.getUint8(mrow + 1),
                                     mvs.getUint8(mrow + 2), mvs.getUint8(mrow + 3));
    const idx = mvs.getUint32(mrow + 4, true), len = mvs.getUint32(mrow + 8, true);
    if (tag !== wantMultirig[i][0] || idx !== wantMultirig[i][1] || len !== wantMultirig[i][2])
      multirigRegionsOk = false;
  }
  ok(multirigRegionsOk, "multirig region table (LMAN + MESH#0 + RIG1#0 + MESH#1 + RIG1#1 — the pairing law at BOTH ordinals)", "see fails");

  eq(ex.lila_pak_mesh_count(), 2, "multirig mesh count 2 (both MESH regions parse; the RIG1s are skipped)");
  eq(ex.lila_pak_mesh_vert_count(0), 8, "multirig arm verts 8");
  eq(ex.lila_pak_mesh_tri_count(0), 6, "multirig arm tris 6");
  eq(ex.lila_pak_mesh_vert_count(1), 6, "multirig leg verts 6");
  eq(ex.lila_pak_mesh_tri_count(1), 4, "multirig leg tris 4");

  // the ARM rig's own bytes (region 2): the v61 table verbatim — 'arm'
  // rigs skin 1 (si != 0) and the skin INDEX rides nothing
  const armPtr = ex.lila_pak_region_ptr(2);
  ok(String.fromCharCode(mvs.getUint8(armPtr), mvs.getUint8(armPtr + 1),
                          mvs.getUint8(armPtr + 2), mvs.getUint8(armPtr + 3)) === "RIG1",
     "multirig arm RIG1 magic");
  eq(mvs.getUint32(armPtr + 4, true), 3, "multirig arm joint count 3 (skin 1's chain)");
  eq(mvs.getUint32(armPtr + 8, true), 8,
     "multirig arm vert count 8 == MESH#0's own count (the cross-section law at ordinal 0)");
  ok(mvs.getInt32(armPtr + 12, true) === -1 && mvs.getInt32(armPtr + 16, true) === 0 &&
     mvs.getInt32(armPtr + 20, true) === 1,
     "multirig arm parents == [-1, 0, 1]");

  // the LEG rig's own bytes (region 4): 1 joint — a genuinely different rig
  const legPtr = ex.lila_pak_region_ptr(4);
  ok(String.fromCharCode(mvs.getUint8(legPtr), mvs.getUint8(legPtr + 1),
                          mvs.getUint8(legPtr + 2), mvs.getUint8(legPtr + 3)) === "RIG1",
     "multirig leg RIG1 magic");
  eq(mvs.getUint32(legPtr + 4, true), 1, "multirig leg joint count 1 (skin 0's foot)");
  eq(mvs.getUint32(legPtr + 8, true), 6,
     "multirig leg vert count 6 == MESH#1's own count (the cross-section law at ordinal 1)");
  ok(mvs.getInt32(legPtr + 12, true) === -1, "multirig leg parent == [-1] (the foot is a root)");
  // leg chassis: 1 parent row (4B) + 64B IBM + 12B rest TR + 16B rest RQ
  const legIbm = legPtr + 12 + 4;
  ok(mvs.getFloat32(legIbm + 48, true) === 0 && mvs.getFloat32(legIbm + 52, true) === 0 &&
     mvs.getFloat32(legIbm + 56, true) === -4,
     "multirig leg IBM translation (0,0,-4) in cells 12/13/14 — skin 0's DISTINCT bind (the content pin for WHICH skin resolved)");
  const legTr = legIbm + 64;
  ok(mvs.getFloat32(legTr, true) === 0 && mvs.getFloat32(legTr + 4, true) === 0 &&
     mvs.getFloat32(legTr + 8, true) === 4,
     "multirig leg rest TR (0,0,4) — the foot's own rest translation");
  const legJw = legTr + 12 + 16;
  let legRowsOk = true;
  for (let v = 0; v < 6; v++) {
    let s = 0;
    for (let k = 0; k < 4; k++) s += mvs.getUint16(legJw + v * 12 + 4 + 2 * k, true);
    if (s !== 256) legRowsOk = false;
    if (mvs.getUint8(legJw + v * 12) !== 0 || mvs.getUint16(legJw + v * 12 + 4, true) !== 256)
      legRowsOk = false;
  }
  ok(legRowsOk, "multirig leg rows rigid on slot 0, weight cell 256, every row sums to 256 EXACT");

  // the loud contract, multirig edition: tamper the SECOND rig's payload
  // -> -8 BY NAME, nothing installed; the good pak reloads; clear drops
  // it. The region OFFSET comes from the FILE's own TOC (row i at
  // 48 + i*48, offset field at +8 — the v62 find: the API row's +8 field
  // is the LENGTH, not the offset)
  let legOff = 0;
  for (let i = 0; i < 5; i++) {
    ex.lila_pak_region(i, mrow);
    const tag = String.fromCharCode(mvs.getUint8(mrow), mvs.getUint8(mrow + 1),
                                     mvs.getUint8(mrow + 2), mvs.getUint8(mrow + 3));
    const idx = mvs.getUint32(mrow + 4, true);
    if (tag === "RIG1" && idx === 1) legOff = mvs.getUint32(mAddr + 48 + i * 48 + 8, true);
  }
  new Uint8Array(ex.memory.buffer, mbad, mpak.length).set(mpak);
  new Uint8Array(ex.memory.buffer, mbad + legOff + 100, 1)[0] ^= 0xFF; // a chassis byte
  eq(ex.lila_pak_load(mbad, mpak.length), -8, "multirig tampered RIG1#1 fires -8");
  eq(ex.lila_pak_region_count(), -1, "multirig failed load installs nothing");
  const mlen = ex.lila_pak_error_name(-8, mname, 128);
  let mfire = "";
  for (let i = 0; i < mlen; i++) mfire += String.fromCharCode(mvs.getUint8(mname + i));
  ok(mfire === "pak: region digest mismatch (tampered payload)",
     "multirig error name twin renders the contract text", mfire);
  eq(ex.lila_pak_load(mAddr, mpak.length), 5, "the good multirig pak reloads");
  ex.lila_pak_clear();
  eq(ex.lila_pak_region_count(), -1, "multirig clear drops the load");
}

// ---- v63 / wasm ABI 7: THE TYPED RIG VIEWS (the decoded-views backlog
// item, closed) ----
// The engine now PARSES the RIG1 regions at load and serves TYPED VIEWS
// through the same wasm surface. The pins: the join both ways (rig_count
// / rig_region / rig_mesh / mesh_rig), the counts + the cross-section
// law served as a view, the chassis + influence rows read at the LINEAR
// addresses (the arm's 3-joint chain, the leg's DISTINCT translation
// IBM (0,0,-4) + rigid rows), the STATIC case (the crate pak: MESH x2,
// no RIG1 -> rig_count 0, mesh_rig -1 — the mixed-file law's runtime
// face), and ONE COHERENT pairing lie (the RIG1 TOC index rewritten +
// digests recomputed so the shallow layers pass) firing -31 BY NAME.
{
  const mpak = fs.readFileSync(path.join(ROOT, "demo/forge_multirig/game.lilapak"));
  const page = ex.memory.grow(2);
  const rAddr = page * 65536;
  const rname = rAddr + 65536 - 3968;
  new Uint8Array(ex.memory.buffer, rAddr, mpak.length).set(mpak);
  const rvs = new DataView(ex.memory.buffer);

  eq(ex.lila_pak_load(rAddr, mpak.length), 5, "rigview lila_pak_load -> 5 regions");
  eq(ex.lila_pak_rig_count(), 2, "rigview rig_count == 2 (the typed table)");
  eq(ex.lila_pak_rig_region(0), 2, "rigview rig_region(0) == 2 (RIG1#0's TOC ordinal)");
  eq(ex.lila_pak_rig_region(1), 4, "rigview rig_region(1) == 4 (RIG1#1's TOC ordinal)");
  eq(ex.lila_pak_rig_mesh(0), 0, "rigview rig_mesh(0) == 0 (the arm's rig -> the arm's mesh)");
  eq(ex.lila_pak_rig_mesh(1), 1, "rigview rig_mesh(1) == 1 (the leg's rig -> the leg's mesh)");
  eq(ex.lila_pak_mesh_rig(0), 0, "rigview mesh_rig(0) == 0 (the join, mesh -> rig)");
  eq(ex.lila_pak_mesh_rig(1), 1, "rigview mesh_rig(1) == 1 (the join, mesh -> rig)");
  eq(ex.lila_pak_rig_joint_count(0), 3, "rigview rig_joint_count(0) == 3 (the arm's chain)");
  eq(ex.lila_pak_rig_joint_count(1), 1, "rigview rig_joint_count(1) == 1 (the leg's foot)");
  eq(ex.lila_pak_rig_vert_count(0), 8, "rigview rig_vert_count(0) == 8 == MESH#0's own (the cross-section law)");
  eq(ex.lila_pak_rig_vert_count(1), 6, "rigview rig_vert_count(1) == 6 == MESH#1's own (the cross-section law)");

  // the chassis + rows at the LINEAR addresses (the zero-copy views)
  const armPar = ex.lila_pak_rig_parents(0);
  ok(armPar !== 0 && rvs.getInt32(armPar, true) === -1 &&
     rvs.getInt32(armPar + 4, true) === 0 && rvs.getInt32(armPar + 8, true) === 1,
     "rigview arm parents == [-1, 0, 1] (the parents-first chain, typed)");
  const armIbm = ex.lila_pak_rig_ibms(0);
  ok(armIbm !== 0 && rvs.getFloat32(armIbm + 12 * 4, true) === 0 &&
     rvs.getFloat32(armIbm + 13 * 4, true) === 0 && rvs.getFloat32(armIbm + 14 * 4, true) === 0,
     "rigview arm IBM slot0 translation (0,0,0) (typed)");
  ok(rvs.getFloat32(armIbm + (16 + 12) * 4, true) === -2 &&
     rvs.getFloat32(armIbm + (16 + 13) * 4, true) === 0 &&
     rvs.getFloat32(armIbm + (16 + 14) * 4, true) === 0,
     "rigview arm IBM slot1 translation (-2,0,0) (typed)");
  const legIbm = ex.lila_pak_rig_ibms(1);
  ok(legIbm !== 0 && rvs.getFloat32(legIbm + 12 * 4, true) === 0 &&
     rvs.getFloat32(legIbm + 13 * 4, true) === 0 &&
     rvs.getFloat32(legIbm + 14 * 4, true) === -4,
     "rigview leg IBM translation (0,0,-4) in cells 12/13/14 (typed — the DISTINCT bind)");
  const legTr = ex.lila_pak_rig_rest_tr(1);
  ok(legTr !== 0 && rvs.getFloat32(legTr, true) === 0 &&
     rvs.getFloat32(legTr + 4, true) === 0 && rvs.getFloat32(legTr + 8, true) === 4,
     "rigview leg rest TR (0,0,4) — the foot's own rest translation (typed)");
  const legRq = ex.lila_pak_rig_rest_rq(1);
  ok(legRq !== 0 && rvs.getFloat32(legRq, true) === 0 &&
     rvs.getFloat32(legRq + 4, true) === 0 &&
     rvs.getFloat32(legRq + 8, true) === 0 && rvs.getFloat32(legRq + 12, true) === 1,
     "rigview leg rest RQ is the identity quat xyzw (typed)");
  const armJw = ex.lila_pak_rig_influences(0);
  ok(armJw !== 0 && rvs.getUint8(armJw) === 0 && rvs.getUint8(armJw + 1) === 2 &&
     rvs.getUint16(armJw + 4, true) === 256,
     "rigview arm row 0 joints [0,2,..] weights [256,..] (typed — the pads ride inert at 0)");
  let typedRowsOk = true;
  for (let rig = 0; rig < 2; rig++) {
    const jc = ex.lila_pak_rig_joint_count(rig);
    const vc = ex.lila_pak_rig_vert_count(rig);
    const jw = ex.lila_pak_rig_influences(rig);
    for (let v = 0; v < vc; v++) {
      let s = 0;
      for (let k = 0; k < 4; k++) s += rvs.getUint16(jw + v * 12 + 4 + 2 * k, true);
      if (s !== 256) typedRowsOk = false;
      for (let k = 0; k < 4; k++)
        if (rvs.getUint8(jw + v * 12 + k) >= jc) typedRowsOk = false;
    }
  }
  ok(typedRowsOk, "rigview every typed influence row sums to 256 EXACT and slots in range (both rigs)");
  // the zero-copy identity: the typed parents ARE the region's own bytes
  const rig0Ptr = ex.lila_pak_region_ptr(2);
  ok(armPar === rig0Ptr + 12,
     "rigview the typed parents pointer IS RIG1#0 + 12 (zero-copy, never a copy)");

  // THE STATIC CASE: the crate pak (MESH x2, no RIG1) — rig_count 0 and
  // mesh_rig -1 (the mixed-file law's runtime face; the additive claim)
  const cpak = fs.readFileSync(path.join(ROOT, "demo/forge_multipak/game.lilapak"));
  const cpage = ex.memory.grow(2);
  const cAddr2 = cpage * 65536;
  new Uint8Array(ex.memory.buffer, cAddr2, cpak.length).set(cpak);
  // the grow DETACHED rvs — every later read rides a fresh view
  const rvs2 = new DataView(ex.memory.buffer);
  eq(ex.lila_pak_load(cAddr2, cpak.length), 10, "rigview the crate pak loads (10 regions)");
  eq(ex.lila_pak_rig_count(), 0, "rigview crate rig_count == 0 (a static-only pak — zero rigs)");
  eq(ex.lila_pak_mesh_rig(0), -1, "rigview crate mesh_rig(0) == -1 — STATIC is not an error");
  eq(ex.lila_pak_mesh_rig(1), -1, "rigview crate mesh_rig(1) == -1 (the additive claim)");

  // ONE COHERENT PAIRING LIE: rewrite RIG1#0's TOC index 0 -> 9 (a rig
  // with no MESH#9) and RECOMPUTE the TOC digest so every shallow layer
  // passes — only the pairing law can catch it. -31 BY NAME.
  const bpak = Buffer.from(mpak);
  const tocRow = 48 + 2 * 48; // region 2 = RIG1#0
  bpak.writeUInt32LE(9, tocRow + 4);
  const tocDigest = createHash("sha256").update(bpak.subarray(48, 48 + 5 * 48)).digest();
  bpak.set(tocDigest, 16);
  const badAddr = cAddr2 + 65536;
  new Uint8Array(ex.memory.buffer, badAddr, bpak.length).set(bpak);
  eq(ex.lila_pak_load(badAddr, bpak.length), -31,
     "rigview the coherent pairing lie (RIG1#9 without MESH#9) fires -31");
  const plen = ex.lila_pak_error_name(-31, rname, 128);
  let pfire = "";
  for (let i = 0; i < plen; i++) pfire += String.fromCharCode(rvs2.getUint8(rname + i));
  ok(pfire === "pak: RIG1/MESH pairing violated (RIG1#i completes exactly one MESH#i)",
     "rigview the -31 fire renders BY NAME", pfire);
  eq(ex.lila_pak_region_count(), -1, "rigview the failed load installs nothing");
  // the good pak reloads; clear drops the plane
  eq(ex.lila_pak_load(rAddr, mpak.length), 5, "rigview the good multirig pak reloads");
  eq(ex.lila_pak_rig_count(), 2, "rigview the rigs re-derive on reload");
  ex.lila_pak_clear();
  eq(ex.lila_pak_rig_count(), -1, "rigview clear drops the rig table");
  eq(ex.lila_pak_rig_parents(0), 0, "rigview the typed parents NULL (0) after the clear");
}

fs.rmSync(tmp, { recursive: true, force: true });
console.log(`\nwasm ABI 6 pool + pack addressing: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
