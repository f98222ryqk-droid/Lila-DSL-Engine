// scripts/b_twins_lavapipe.mjs — B10: run the four Lane B WGSL twins
// (B1 mesh, B2 terrain, B4 PBR, B5 post-FX) on Mesa's software Vulkan driver
// (lavapipe 25) through the node `webgpu` binding (Dawn), and measure them
// against the Zig reference bytes the probes wrote:
//   build/mesh_twin/zig.bin      N * 7 u32  (hit, t bits, n bits x3, shade bits, colour)
//   build/terrain_twin/zig.bin   N * 2 u32  (hit, t bits)
//   build/pbr_twin/zig.bin       N * 4 u32  (linear RGB bits, 0)
//   build/postfx_twin/zig.bin    N u32      (packed pixels)
//
// Independent from the slice gates (B1/B4/B5) and from B9 (Chromium WebGPU):
// this leg is a SECOND Vulkan driver. It prints per twin:
//   b1: diff, strict_diff (hit / t / colour words), ulp_max, hits, hash
//   b2: diff, hits, hash
//   b4: diff, ulp_max, rel_max, abs_max, samples, hash
//   b5: diff, pixels, hash
// and writes the outputs to build/<twin>/wgsl_lvp.bin.
//
// Tolerances (driver-independent, chosen from the measured lavapipe numbers;
// see docs/B10_SECOND_DRIVER.md):
//   b1: strict words (hit, t, colour) exact; f32 words <= 8 ULP (measured 2)
//   b2: all words exact (measured 0)
//   b4: every f32 word <= 512 ULP and relative error <= 1e-4
//       (measured 84 ULP, 5.1e-6 relative)
//   b5: all pixels exact (measured 0)
//
// Usage: node scripts/b_twins_lavapipe.mjs
// Env:   WGSL_TOOLS_DIR (dir holding node_modules/webgpu) or the default
//        ~/.cache/lila/wgsl_tools/node_modules
//        VK_ICD_FILENAMES / LD_LIBRARY_PATH are passed in by test_B10.sh
//        B10_B4_SHADER (optional PBR shader override; sabotage leg)
//        B10_ADAPTER (optional required adapter substring, default "llvmpipe")
// Exit 0 only when the adapter is the expected lavapipe device and all four
// twins are inside the bounds above.
import { createRequire } from "node:module";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const here = path.dirname(new URL(import.meta.url).pathname);
const ROOT = path.resolve(here, "..");
const BUILD = path.join(ROOT, "build");
const SRC = path.join(ROOT, "runtime", "src");

const B1_ULP_MAX = 8;
const B4_ULP_MAX = 512;
const B4_REL_MAX = 1e-4;

function findWgpu() {
  const cands = [
    process.env.WGSL_TOOLS_DIR ? path.join(process.env.WGSL_TOOLS_DIR, "webgpu") : null,
    path.join(BUILD, "wgsl_tools", "node_modules", "webgpu"),
    path.join(os.homedir(), ".cache", "lila", "wgsl_tools", "node_modules", "webgpu"),
  ].filter(Boolean);
  for (const c of cands) {
    try {
      return require(c);
    } catch {}
  }
  console.error("error: the webgpu node module was not found. Install it with: npm i webgpu (in a dir) and set WGSL_TOOLS_DIR, or place it at lila_engine/build/wgsl_tools/node_modules/webgpu");
  process.exit(2);
}
const require = createRequire(import.meta.url);
const wgpu = findWgpu();
Object.assign(globalThis, wgpu.globals);
const gpu = wgpu.create([]);
const adapter = await gpu.requestAdapter();
if (!adapter) {
  console.error("error: requestAdapter() returned null (no Vulkan device)");
  process.exit(2);
}
const info = adapter.info ?? {};
const adapterDesc = `${info.device ?? info.vendor ?? "?"} ${info.description ?? ""}`.trim();
console.log(`LAVA ADAPTER vendor=${info.vendor ?? "?"} arch=${info.architecture ?? "?"} device=${info.device ?? "?"} desc=${info.description ?? ""}`);
const want = process.env.B10_ADAPTER || "llvmpipe";
const adapterOk = adapterDesc.toLowerCase().includes(want.toLowerCase());
if (!adapterOk) console.error(`error: adapter "${adapterDesc}" is not the expected "${want}" device`);

const device = await adapter.requestDevice();
device.addEventListener?.("uncapturederror", (e) => console.error("wgpu:", e.error?.message ?? e));

function read(twin, name) {
  const p = path.join(BUILD, twin, name);
  if (!fs.existsSync(p)) {
    console.error(`error: ${p} is missing (run the Zig probe gate first)`);
    process.exit(2);
  }
  return fs.readFileSync(p);
}

const mk = (bytes, usage) => {
  const b = device.createBuffer({ size: Math.max(16, bytes.length), usage: usage | GPUBufferUsage.COPY_DST });
  device.queue.writeBuffer(b, 0, bytes.buffer, bytes.byteOffset, bytes.length);
  return b;
};

async function runCompute(spec) {
  const module = device.createShaderModule({ code: fs.readFileSync(spec.shaderPath, "utf8") });
  if (module.getCompilationInfo) {
    const ci = await module.getCompilationInfo();
    const errs = ci.messages.filter((m) => m.type === "error");
    for (const m of errs) console.error(`wgsl ${m.lineNum}:${m.linePos} ${m.message}`);
    if (errs.length) process.exit(2);
  }
  const pipeline = device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: spec.entry } });
  const entries = [{ binding: 0, resource: { buffer: mk(spec.bytes[0], GPUBufferUsage.STORAGE) } }];
  const bOut = device.createBuffer({ size: spec.outLen, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
  entries.push({ binding: 1, resource: { buffer: bOut } });
  for (const e of spec.extra) {
    entries.push({ binding: e.binding, resource: { buffer: mk(e.bytes, e.uniform ? GPUBufferUsage.UNIFORM : GPUBufferUsage.STORAGE) } });
  }
  entries.sort((x, y) => x.binding - y.binding);
  const bind = device.createBindGroup({ layout: pipeline.getBindGroupLayout(0), entries });
  const bRead = device.createBuffer({ size: spec.outLen, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
  const enc = device.createCommandEncoder();
  const pass = enc.beginComputePass();
  pass.setPipeline(pipeline);
  pass.setBindGroup(0, bind);
  pass.dispatchWorkgroups(Math.ceil(spec.n / 64));
  pass.end();
  enc.copyBufferToBuffer(bOut, 0, bRead, 0, spec.outLen);
  device.queue.submit([enc.finish()]);
  await bRead.mapAsync(GPUMapMode.READ);
  const words = new Uint32Array(bRead.getMappedRange().slice(0));
  bRead.unmap();
  return Buffer.from(words.buffer, words.byteOffset, spec.outLen);
}

function fnv(out) {
  let h = 0xcbf29ce484222325n;
  for (let i = 0; i < out.length; i++) {
    h ^= BigInt(out[i]);
    h = (h * 0x100000001b3n) & 0xffffffffffffffffn;
  }
  return "0x" + h.toString(16).toUpperCase();
}

function f32Ulp(a, b) {
  const ia = a | 0, ib = b | 0;
  const oa = ia < 0 ? 0x80000000 - (ia & 0x7fffffff) : ia;
  const ob = ib < 0 ? 0x80000000 - (ib & 0x7fffffff) : ib;
  return Math.abs(oa - ob);
}
const f32 = new Float32Array(1);
const u32 = new Uint32Array(f32.buffer);
function toF32(bits) {
  u32[0] = bits >>> 0;
  return f32[0];
}

let allOk = adapterOk;

// ---- B1 mesh ----------------------------------------------------------------
{
  const twin = "mesh_twin";
  const cases = read(twin, "cases.bin");
  const n = cases.length / 32;
  const row = read(twin, "row.bin");
  const idx = read(twin, "idx.bin");
  const tris = idx.length / 12;
  const params = Buffer.alloc(16);
  params.writeUInt32LE(n, 0);
  params.writeUInt32LE(tris, 4);
  params.writeUInt32LE(row.readUInt32LE(12), 8);
  const out = await runCompute({
    shaderPath: path.join(SRC, "modal_mesh_twin.wgsl"),
    entry: "mm_main", n, outLen: n * 7 * 4,
    bytes: [cases],
    extra: [
      { bytes: read(twin, "verts.bin"), binding: 2 },
      { bytes: read(twin, "nrms.bin"), binding: 3 },
      { bytes: idx, binding: 4 },
      { bytes: row, binding: 5 },
      { bytes: params, binding: 6, uniform: true },
    ],
  });
  fs.writeFileSync(path.join(BUILD, twin, "wgsl_lvp.bin"), out);
  const zig = read(twin, "zig.bin");
  if (zig.length !== out.length) throw new Error(`b1 length ${out.length} != ${zig.length}`);
  const nw = out.length / 4;
  let diff = 0, strictDiff = 0, maxUlp = 0, hits = 0;
  for (let i = 0; i < nw; i++) {
    const a = zig.readUInt32LE(i * 4), b = out.readUInt32LE(i * 4);
    const w = i % 7;
    if (w === 0 && b === 1) hits++;
    if (a !== b) {
      diff++;
      if (w === 0 || w === 1 || w === 6) strictDiff++;
      else maxUlp = Math.max(maxUlp, f32Ulp(a, b));
    }
  }
  const ok = hits === 150 && strictDiff === 0 && maxUlp <= B1_ULP_MAX;
  console.log(`LAVA TWIN b1 diff=${diff} strict_diff=${strictDiff} ulp_max=${maxUlp} hits=${hits} words=${nw} hash=${fnv(out)} ok=${ok}`);
  allOk = allOk && ok;
}

// ---- B2 terrain -------------------------------------------------------------
{
  const twin = "terrain_twin";
  const cases = read(twin, "cases.bin");
  const n = cases.length / 32;
  const grid = read(twin, "grid.bin");
  const p = new Float32Array(12);
  p[0] = n;
  for (let i = 1; i < 12; i++) p[i] = grid.readFloatLE((i - 1) * 4);
  const out = await runCompute({
    shaderPath: path.join(SRC, "modal_mesh_terrain.wgsl"),
    entry: "mt_main", n, outLen: n * 2 * 4,
    bytes: [cases],
    extra: [
      { bytes: read(twin, "heights.bin"), binding: 2 },
      { bytes: Buffer.from(p.buffer), binding: 3, uniform: true },
    ],
  });
  fs.writeFileSync(path.join(BUILD, twin, "wgsl_lvp.bin"), out);
  const zig = read(twin, "zig.bin");
  if (zig.length !== out.length) throw new Error(`b2 length ${out.length} != ${zig.length}`);
  const nw = out.length / 4;
  let diff = 0, hits = 0;
  for (let i = 0; i < nw; i++) {
    const a = zig.readUInt32LE(i * 4), b = out.readUInt32LE(i * 4);
    if (i % 2 === 0 && b === 1) hits++;
    if (a !== b) diff++;
  }
  const ok = diff === 0 && hits === 106;
  console.log(`LAVA TWIN b2 diff=${diff} hits=${hits} words=${nw} hash=${fnv(out)} ok=${ok}`);
  allOk = allOk && ok;
}

// ---- B4 PBR -----------------------------------------------------------------
{
  const twin = "pbr_twin";
  const cases = read(twin, "cases.bin");
  const n = cases.length / 96;
  const pf = Buffer.alloc(16);
  new Float32Array(pf.buffer)[0] = n;
  const shaderPath = process.env.B10_B4_SHADER || path.join(SRC, "pbr_material.wgsl");
  const out = await runCompute({
    shaderPath,
    entry: "pb_main", n, outLen: n * 4 * 4,
    bytes: [cases],
    extra: [{ bytes: pf, binding: 2, uniform: true }],
  });
  fs.writeFileSync(path.join(BUILD, twin, "wgsl_lvp.bin"), out);
  const zig = read(twin, "zig.bin");
  if (zig.length !== out.length) throw new Error(`b4 length ${out.length} != ${zig.length}`);
  const nw = out.length / 4;
  let diff = 0, maxUlp = 0, maxRel = 0, maxAbs = 0;
  for (let i = 0; i < nw; i++) {
    const a = zig.readUInt32LE(i * 4), b = out.readUInt32LE(i * 4);
    if (a === b) continue;
    diff++;
    maxUlp = Math.max(maxUlp, f32Ulp(a, b));
    const za = toF32(a), ob = toF32(b);
    const abs = Math.abs(ob - za);
    if (Number.isFinite(abs)) maxAbs = Math.max(maxAbs, abs);
    if (Number.isFinite(abs) && Number.isFinite(za)) {
      const rel = abs / Math.max(Math.abs(za), 1e-6);
      if (Number.isFinite(rel)) maxRel = Math.max(maxRel, rel);
    }
  }
  const ok = Number.isFinite(maxRel) && maxUlp <= B4_ULP_MAX && maxRel <= B4_REL_MAX;
  console.log(`LAVA TWIN b4 diff=${diff} ulp_max=${maxUlp} rel_max=${maxRel.toExponential(3)} abs_max=${maxAbs.toExponential(3)} samples=${n} words=${nw} hash=${fnv(out)} ok=${ok}`);
  allOk = allOk && ok;
}

// ---- B5 post-FX -------------------------------------------------------------
{
  const twin = "postfx_twin";
  const cases = read(twin, "cases.bin");
  const n = cases.length / 24;
  const out = await runCompute({
    shaderPath: path.join(SRC, "postfx.wgsl"),
    entry: "pf_main", n, outLen: n * 4,
    bytes: [cases],
    extra: [{ bytes: read(twin, "params.bin"), binding: 2, uniform: true }],
  });
  fs.writeFileSync(path.join(BUILD, twin, "wgsl_lvp.bin"), out);
  const zig = read(twin, "zig.bin");
  if (zig.length !== out.length) throw new Error(`b5 length ${out.length} != ${zig.length}`);
  let diff = 0;
  for (let i = 0; i < n; i++) if (zig.readUInt32LE(i * 4) !== out.readUInt32LE(i * 4)) diff++;
  const ok = diff === 0;
  console.log(`LAVA TWIN b5 diff=${diff} pixels=${n} hash=${fnv(out)} ok=${ok}`);
  allOk = allOk && ok;
}

if (allOk) {
  console.log("B10 LAVAPIPE TWINS OK: all four WGSL twins are inside the lavapipe bounds");
  process.exit(0);
}
console.error("B10 LAVAPIPE TWINS FAIL");
process.exit(1);
