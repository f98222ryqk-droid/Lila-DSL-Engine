// tools/modal_mesh_wgsl.mjs — B1: run the mesh draw-path's WGSL twin
// (`runtime/src/modal_mesh_twin.wgsl`) on a real WebGPU device (Dawn on
// SwiftShader, from the Chromium that playwright installed) and compare it
// word for word with the Zig reference (`probe_mesh_twin.zig`).
//
//   build/mesh_twin/cases.bin  N * 8 f32
//   build/mesh_twin/zig.bin    N * 7 u32   (the reference)
//   build/mesh_twin/verts.bin, nrms.bin, idx.bin, row.bin
//
// writes build/mesh_twin/wgsl.bin and prints
//   MESH TWIN diff=<n> words=<m> hits=<h> adapter=<name>
// Exits 0 only when diff == 0. Missing pieces fail LOUDLY (exit 2).
import { createRequire } from "node:module";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.resolve(here, "..");
const dir = process.env.MESH_TWIN_DIR || path.join(root, "build", "mesh_twin");
const shaderPath = process.env.MESH_TWIN_WGSL || path.join(root, "runtime", "src", "modal_mesh_twin.wgsl");
const OUT_WORDS = 7;

function findChromium() {
  const cache = path.join(os.homedir(), ".cache", "ms-playwright");
  let names = [];
  try {
    names = fs.readdirSync(cache).filter((n) => n.startsWith("chromium-"));
  } catch {
    names = [];
  }
  for (const n of names) {
    for (const sub of ["chrome-linux", "chrome-linux64"]) {
      const d = path.join(cache, n, sub);
      if (fs.existsSync(path.join(d, "libvulkan.so.1")) && fs.existsSync(path.join(d, "vk_swiftshader_icd.json"))) {
        return d;
      }
    }
  }
  console.error("error: no SwiftShader Vulkan in ~/.cache/ms-playwright/chromium-*/chrome-linux*");
  console.error("       fix: npx playwright install chromium");
  process.exit(2);
}

const chrome = findChromium();
if (!process.env.MESH_TWIN_WGSL_ENV) {
  const env = {
    ...process.env,
    MESH_TWIN_WGSL_ENV: "1",
    VK_ICD_FILENAMES: path.join(chrome, "vk_swiftshader_icd.json"),
    LD_LIBRARY_PATH: chrome + (process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""),
  };
  const r = spawnSync(process.execPath, [process.argv[1], ...process.argv.slice(2)], { stdio: "inherit", env });
  process.exit(r.status ?? 2);
}

const require = createRequire(import.meta.url);
const wgpu = require(path.join(root, "build", "wgsl_tools", "node_modules", "webgpu"));
Object.assign(globalThis, wgpu.globals);
const gpu = wgpu.create([]);
const adapter = await gpu.requestAdapter();
if (!adapter) {
  console.error("error: requestAdapter() returned null (no Vulkan device)");
  process.exit(2);
}
const device = await adapter.requestDevice();
device.addEventListener?.("uncapturederror", (e) => console.error("wgpu:", e.error?.message ?? e));

const read = (name) => {
  const p = path.join(dir, name);
  if (!fs.existsSync(p)) {
    console.error(`error: ${p} is missing`);
    process.exit(2);
  }
  return fs.readFileSync(p);
};

const cases = read("cases.bin");
const zig = read("zig.bin");
const verts = read("verts.bin");
const nrms = read("nrms.bin");
const idx = read("idx.bin");
const row = read("row.bin");

const caseBytes = 8 * 4;
if (cases.length === 0 || cases.length % caseBytes !== 0) {
  console.error(`error: cases.bin is not N*${caseBytes} bytes (${cases.length})`);
  process.exit(2);
}
const n = cases.length / caseBytes;
const outLen = n * OUT_WORDS * 4;
if (zig.length !== outLen) {
  console.error(`error: zig.bin (${zig.length} B) is not N*${outLen / n} bytes (n=${n})`);
  process.exit(2);
}
if (row.length !== 12 * 4) {
  console.error(`error: row.bin is not 48 bytes (${row.length})`);
  process.exit(2);
}
const tris = idx.length / 12;

const mk = (bytes, usage) => {
  const b = device.createBuffer({ size: Math.max(16, bytes.length), usage: usage | GPUBufferUsage.COPY_DST });
  device.queue.writeBuffer(b, 0, bytes.buffer, bytes.byteOffset, bytes.length);
  return b;
};

const bCases = mk(cases, GPUBufferUsage.STORAGE);
const bVerts = mk(verts, GPUBufferUsage.STORAGE);
const bNrms = mk(nrms, GPUBufferUsage.STORAGE);
const bIdx = mk(idx, GPUBufferUsage.STORAGE);
const bRow = mk(row, GPUBufferUsage.STORAGE);
const bOut = device.createBuffer({ size: outLen, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
const bRead = device.createBuffer({ size: outLen, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
const p = new ArrayBuffer(16);
const pv = new Uint32Array(p);
pv[0] = n;
pv[1] = tris;
pv[2] = row.readUInt32LE(12);
pv[3] = 0;
const bParams = device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
device.queue.writeBuffer(bParams, 0, p);

const shader = fs.readFileSync(shaderPath, "utf8");
const module = device.createShaderModule({ code: shader });
if (module.getCompilationInfo) {
  const info = await module.getCompilationInfo();
  const errs = info.messages.filter((m) => m.type === "error");
  for (const m of errs) console.error(`wgsl ${m.lineNum}:${m.linePos} ${m.message}`);
  if (errs.length) process.exit(2);
}

const pipeline = device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "mm_main" } });
const bind = device.createBindGroup({
  layout: pipeline.getBindGroupLayout(0),
  entries: [
    { binding: 0, resource: { buffer: bCases } },
    { binding: 1, resource: { buffer: bOut } },
    { binding: 2, resource: { buffer: bVerts } },
    { binding: 3, resource: { buffer: bNrms } },
    { binding: 4, resource: { buffer: bIdx } },
    { binding: 5, resource: { buffer: bRow } },
    { binding: 6, resource: { buffer: bParams } },
  ],
});

const enc = device.createCommandEncoder();
const pass = enc.beginComputePass();
pass.setPipeline(pipeline);
pass.setBindGroup(0, bind);
pass.dispatchWorkgroups(Math.ceil(n / 64));
pass.end();
enc.copyBufferToBuffer(bOut, 0, bRead, 0, outLen);
device.queue.submit([enc.finish()]);
await bRead.mapAsync(GPUMapMode.READ);
const words = new Uint32Array(bRead.getMappedRange().slice(0));
bRead.unmap();

const out = Buffer.from(words.buffer, words.byteOffset, outLen);
fs.writeFileSync(path.join(dir, "wgsl.bin"), out);

let diff = 0;
let hits = 0;
let first = -1;
for (let i = 0; i < outLen; i += 4) {
  if (words[i / 4] === 1) hits++;
  const a = zig.readUInt32LE(i);
  const b = out.readUInt32LE(i);
  if (a !== b) {
    diff++;
    if (first < 0) first = i;
  }
}
if (first >= 0) {
  const c = Math.floor(first / (OUT_WORDS * 4));
  const w = Math.floor((first % (OUT_WORDS * 4)) / 4);
  console.log(`MESH TWIN first_diff case=${c} word=${w} zig=${zig.readUInt32LE(first)} wgsl=${out.readUInt32LE(first)}`);
}
const info = adapter.info ?? {};
console.log(`MESH TWIN diff=${diff} words=${outLen / 4} hits=${hits} adapter=${info.device ?? info.vendor ?? "swiftshader"}`);
process.exit(diff === 0 ? 0 : 1);
