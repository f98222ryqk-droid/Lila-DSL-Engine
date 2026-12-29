// scripts/b_twins_browser.mjs — B9: run the four Lane B WGSL twins (B1 mesh,
// B2 terrain, B4 PBR, B5 post-FX) in real headless Chromium through
// `navigator.gpu` (WebGPU), not the node `webgpu` module the slice gates use.
//
// Why: the slice gates run the twins through Dawn's node binding. This leg
// proves the same shipped `.wgsl` files compile and agree in a browser's own
// WebGPU implementation on the same case bytes the Zig probes wrote:
//   B1 diff == 0 (3,584 words, 150 rays hit)
//   B2 diff == 0 (1,024 words, 106 rays hit)
//   B4 ulp_max <= 2 (110 words differ, 4,096 words, 1,024 samples)
//   B5 diff == 0 (6,144 pixels)
//
// Usage: node scripts/b_twins_browser.mjs
// Env:   LILA_PLAYWRIGHT_DIR (dir with node_modules/playwright)
//        B9_PBR_SHADER (optional override path for the PBR shader; sabotage)
// Exit 0 only when the adapter is SwiftShader and all four twins pass.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const BUILD = path.join(ROOT, "build");
const SRC = path.join(ROOT, "runtime", "src");
const ULP_MAX = 2;

function findPlaywright() {
  const dirs = [
    process.env.LILA_PLAYWRIGHT_DIR,
    path.join(ROOT, "build", "playwright"),
    ...(process.env.NODE_PATH || "").split(path.delimiter),
  ].filter(Boolean);
  for (const d of dirs) {
    for (const cand of [path.join(d, "node_modules", "playwright"), d]) {
      try {
        return require(cand);
      } catch {}
    }
  }
  console.error("error: cannot load Playwright. Run scripts/preflight_playwright.sh or set LILA_PLAYWRIGHT_DIR.");
  process.exit(2);
}
const { chromium } = findPlaywright();

function read(rel) {
  const p = path.join(BUILD, rel);
  if (!fs.existsSync(p)) {
    console.error(`error: ${p} is missing (run the Zig probe gate first)`);
    process.exit(2);
  }
  return fs.readFileSync(p);
}

// ---- local HTTP server (secure context for navigator.gpu) ------------------
const FILES = new Map();
const srv = http.createServer((req, res) => {
  const u = new URL(req.url, "http://127.0.0.1");
  const p = u.searchParams.get("p");
  if (p && FILES.has(p)) {
    res.writeHead(200, { "content-type": "application/octet-stream" });
    return res.end(FILES.get(p));
  }
  if (u.pathname === "/") {
    res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
    return res.end("<!doctype html><meta charset=utf-8><title>b_twins_browser</title>");
  }
  res.writeHead(404);
  res.end("missing");
});
await new Promise((r) => srv.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${srv.address().port}/`;

const browser = await chromium.launch({
  args: [
    "--no-sandbox",
    "--enable-unsafe-webgpu",
    "--use-angle=swiftshader",
    "--enable-features=Vulkan",
    "--enable-unsafe-swiftshader",
    "--use-vulkan=swiftshader",
    "--disable-vulkan-surface",
    "--enable-webgpu-developer-features",
  ],
});
let pageErrors = 0;
const page = await browser.newPage();
page.on("pageerror", (e) => {
  pageErrors++;
  console.error("pageerror:", e.message);
});
page.on("console", (m) => {
  if (m.type() === "error") {
    pageErrors++;
    console.error("console.error:", m.text());
  }
});
await page.goto(base);

const adapter = await page.evaluate(async () => {
  if (!navigator.gpu) return null;
  const a = await navigator.gpu.requestAdapter();
  if (!a) return null;
  const i = a.info || {};
  return { vendor: i.vendor || "", arch: i.architecture || "", desc: i.description || "" };
});
const isSwift = !!adapter && adapter.arch === "swiftshader";
console.log(`BROWSER TWIN adapter=${(adapter && (adapter.arch || adapter.vendor)) || "none"} info=${JSON.stringify(adapter)} secure=${base.startsWith("http://127.0.0.1")}`);

// Run one compute shader in the page with explicit bind groups and readback.
async function runCompute(spec) {
  for (const f of spec.files) FILES.set(f.key, fs.readFileSync(f.path));
  const wire = {
    shaderKey: spec.shaderKey,
    entry: spec.entry,
    n: spec.n,
    inKey: spec.inKey,
    outBytes: spec.outBytes,
    extra: spec.extra,
    paramsKey: spec.paramsKey || null,
    paramsBinding: spec.paramsBinding || 0,
  };
  const b64 = await page.evaluate(async (s) => {
    const a = await navigator.gpu.requestAdapter();
    const device = await a.requestDevice();
    device.pushErrorScope("validation");
    const get = async (k) => new Uint8Array(await (await fetch("/?p=" + encodeURIComponent(k))).arrayBuffer());
    const code = new TextDecoder().decode(await get(s.shaderKey));
    const module = device.createShaderModule({ code });
    if (module.getCompilationInfo) {
      const info = await module.getCompilationInfo();
      for (const m of info.messages) {
        if (m.type === "error") throw new Error(`wgsl ${m.lineNum}:${m.linePos} ${m.message}`);
      }
    }
    const pipeline = device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: s.entry } });
    const mk = (bytes, usage) => {
      const b = device.createBuffer({ size: Math.max(16, bytes.length), usage: usage | GPUBufferUsage.COPY_DST });
      if (bytes.length) device.queue.writeBuffer(b, 0, bytes.buffer, bytes.byteOffset, bytes.length);
      return b;
    };
    const entries = [];
    entries.push({ binding: 0, resource: { buffer: mk(await get(s.inKey), GPUBufferUsage.STORAGE) } });
    const bOut = device.createBuffer({ size: s.outBytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
    entries.push({ binding: 1, resource: { buffer: bOut } });
    for (const e of s.extra) {
      const usage = e.uniform ? GPUBufferUsage.UNIFORM : GPUBufferUsage.STORAGE;
      entries.push({ binding: e.binding, resource: { buffer: mk(await get(e.key), usage) } });
    }
    if (s.paramsKey) {
      entries.push({ binding: s.paramsBinding, resource: { buffer: mk(await get(s.paramsKey), GPUBufferUsage.UNIFORM) } });
    }
    entries.sort((x, y) => x.binding - y.binding);
    const bind = device.createBindGroup({ layout: pipeline.getBindGroupLayout(0), entries });
    const bRead = device.createBuffer({ size: s.outBytes, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
    const enc = device.createCommandEncoder();
    const pass = enc.beginComputePass();
    pass.setPipeline(pipeline);
    pass.setBindGroup(0, bind);
    pass.dispatchWorkgroups(Math.ceil(s.n / 64));
    pass.end();
    enc.copyBufferToBuffer(bOut, 0, bRead, 0, s.outBytes);
    device.queue.submit([enc.finish()]);
    const err = await device.popErrorScope();
    if (err) throw new Error("validation: " + err.message);
    await bRead.mapAsync(GPUMapMode.READ);
    const words = new Uint32Array(bRead.getMappedRange().slice(0));
    bRead.unmap();
    const u8 = new Uint8Array(words.buffer);
    let out = "";
    for (let i = 0; i < u8.length; i += 0x8000) out += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000));
    return btoa(out);
  }, wire);
  return Buffer.from(b64, "base64");
}

function f32Ulp(a, b) {
  const ia = a | 0, ib = b | 0;
  const oa = ia < 0 ? 0x80000000 - (ia & 0x7fffffff) : ia;
  const ob = ib < 0 ? 0x80000000 - (ib & 0x7fffffff) : ib;
  return Math.abs(oa - ob);
}

function compare(name, zig, out, mode) {
  if (zig.length !== out.length) throw new Error(`${name}: output length ${out.length} != reference ${zig.length}`);
  const nw = out.length / 4;
  let diff = 0, maxUlp = 0, first = -1, hits = 0;
  for (let i = 0; i < nw; i++) {
    const a = zig.readUInt32LE(i * 4), b = out.readUInt32LE(i * 4);
    if (a !== b) {
      diff++;
      if (first < 0) first = i;
      if (mode === "f32") {
        const d = f32Ulp(a, b);
        if (d > maxUlp) maxUlp = d;
      }
    }
  }
  if (mode === "hit7" || mode === "hit2") {
    const stride = mode === "hit7" ? 7 : 2;
    for (let i = 0; i < nw; i += stride) if (out.readUInt32LE(i * 4) === 1) hits++;
    console.log(`BROWSER TWIN ${name} diff=${diff} words=${nw} hits=${hits}`);
    return { diff, maxUlp, ok: diff === 0 && hits > 0 };
  }
  if (mode === "f32") {
    const samples = nw / 4;
    console.log(`BROWSER TWIN ${name} diff=${diff} ulp_max=${maxUlp} ulp_words=${diff} words=${nw} samples=${samples}`);
    return { diff, maxUlp, ok: maxUlp <= ULP_MAX };
  }
  console.log(`BROWSER TWIN ${name} diff=${diff} pixels=${nw}`);
  return { diff, maxUlp, ok: diff === 0 };
}

let allOk = isSwift && pageErrors === 0;

// ---- B1 mesh ----
{
  const d = "mesh_twin";
  const cases = read(`${d}/cases.bin`);
  const n = cases.length / 32;
  const row = read(`${d}/row.bin`);
  const tris = read(`${d}/idx.bin`).length / 12;
  const params = Buffer.alloc(16);
  params.writeUInt32LE(n, 0);
  params.writeUInt32LE(tris, 4);
  params.writeUInt32LE(row.readUInt32LE(12), 8);
  FILES.set("b9_p_mesh", params);
  const out = await runCompute({
    shaderKey: "b9_s_mesh", entry: "mm_main", n, inKey: "b9_cases", outBytes: n * 7 * 4,
    extra: [
      { key: "b9_verts", binding: 2 }, { key: "b9_nrms", binding: 3 },
      { key: "b9_idx", binding: 4 }, { key: "b9_row", binding: 5 },
    ],
    paramsKey: "b9_p_mesh", paramsBinding: 6,
    files: [
      { key: "b9_s_mesh", path: path.join(SRC, "modal_mesh_twin.wgsl") },
      { key: "b9_cases", path: path.join(BUILD, d, "cases.bin") },
      { key: "b9_verts", path: path.join(BUILD, d, "verts.bin") },
      { key: "b9_nrms", path: path.join(BUILD, d, "nrms.bin") },
      { key: "b9_idx", path: path.join(BUILD, d, "idx.bin") },
      { key: "b9_row", path: path.join(BUILD, d, "row.bin") },
    ],
  });
  const r = compare("b1", read(`${d}/zig.bin`), out, "hit7");
  allOk = allOk && r.ok;
}

// ---- B2 terrain ----
{
  const d = "terrain_twin";
  const cases = read(`${d}/cases.bin`);
  const n = cases.length / 32;
  const grid = read(`${d}/grid.bin`);
  const p = new Float32Array(12);
  p[0] = n;
  for (let i = 1; i < 12; i++) p[i] = grid.readFloatLE((i - 1) * 4);
  FILES.set("b9_p_ter", Buffer.from(p.buffer));
  const out = await runCompute({
    shaderKey: "b9_s_ter", entry: "mt_main", n, inKey: "b9_cases", outBytes: n * 2 * 4,
    extra: [{ key: "b9_heights", binding: 2 }],
    paramsKey: "b9_p_ter", paramsBinding: 3,
    files: [
      { key: "b9_s_ter", path: path.join(SRC, "modal_mesh_terrain.wgsl") },
      { key: "b9_cases", path: path.join(BUILD, d, "cases.bin") },
      { key: "b9_heights", path: path.join(BUILD, d, "heights.bin") },
    ],
  });
  const r = compare("b2", read(`${d}/zig.bin`), out, "hit2");
  allOk = allOk && r.ok;
}

// ---- B4 PBR ----
{
  const d = "pbr_twin";
  const cases = read(`${d}/cases.bin`);
  const n = cases.length / 96;
  const pf = Buffer.alloc(16);
  new Float32Array(pf.buffer)[0] = n;
  FILES.set("b9_p_pbr", pf);
  const shader = process.env.B9_PBR_SHADER || path.join(SRC, "pbr_material.wgsl");
  const out = await runCompute({
    shaderKey: "b9_s_pbr", entry: "pb_main", n, inKey: "b9_cases", outBytes: n * 4 * 4,
    extra: [],
    paramsKey: "b9_p_pbr", paramsBinding: 2,
    files: [
      { key: "b9_s_pbr", path: shader },
      { key: "b9_cases", path: path.join(BUILD, d, "cases.bin") },
    ],
  });
  const r = compare("b4", read(`${d}/zig.bin`), out, "f32");
  allOk = allOk && r.ok;
}

// ---- B5 post-FX ----
{
  const d = "postfx_twin";
  const cases = read(`${d}/cases.bin`);
  const n = cases.length / 24;
  const out = await runCompute({
    shaderKey: "b9_s_pfx", entry: "pf_main", n, inKey: "b9_cases", outBytes: n * 4,
    extra: [{ key: "b9_params", binding: 2, uniform: true }],
    files: [
      { key: "b9_s_pfx", path: path.join(SRC, "postfx.wgsl") },
      { key: "b9_cases", path: path.join(BUILD, d, "cases.bin") },
      { key: "b9_params", path: path.join(BUILD, d, "params.bin") },
    ],
  });
  const r = compare("b5", read(`${d}/zig.bin`), out, "word");
  allOk = allOk && r.ok;
}

await browser.close();
srv.close();

if (!isSwift) console.error("error: the browser adapter is not SwiftShader; the pinned numbers are for the software adapter");
if (pageErrors) console.error(`error: ${pageErrors} page errors`);
if (allOk) {
  console.log("B9 BROWSER TWINS OK: all four WGSL twins agree in Chromium WebGPU");
  process.exit(0);
}
console.error("B9 BROWSER TWINS FAIL");
process.exit(1);
