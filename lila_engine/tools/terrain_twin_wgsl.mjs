// tools/terrain_twin_wgsl.mjs — B2: run the terrain path's WGSL twin
// (`runtime/src/modal_mesh_terrain.wgsl`) on a real WebGPU device (Dawn on
// SwiftShader) and compare it word for word with the Zig reference
// (`probe_terrain_twin.zig`).
//
//   build/terrain_twin/cases.bin    N * 8 f32
//   build/terrain_twin/zig.bin      N * 2 u32  (hit, t bits)
//   build/terrain_twin/heights.bin, grid.bin
//
// writes build/terrain_twin/wgsl.bin and prints
//   TERRAIN TWIN diff=<n> words=<m> hits=<h> adapter=<name>
// Exits 0 only when diff == 0.
import { createRequire } from "node:module";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.resolve(here, "..");
const dir = process.env.TERRAIN_TWIN_DIR || path.join(root, "build", "terrain_twin");
const shaderPath = process.env.TERRAIN_TWIN_WGSL || path.join(root, "runtime", "src", "modal_mesh_terrain.wgsl");
const OUT_WORDS = 2;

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
  process.exit(2);
}

const chrome = findChromium();
if (!process.env.TERRAIN_TWIN_WGSL_ENV) {
  const env = {
    ...process.env,
    TERRAIN_TWIN_WGSL_ENV: "1",
    VK_ICD_FILENAMES: path.join(chrome, "vk_swiftshader_icd.json"),
    LD_LIBRARY_PATH: chrome + (process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""),
  };
  const r = spawnSync(process.execPath, [process.argv[1], ...process.argv.slice(2)], { stdio: "inherit", env });
  process.exit(r.status ?? 2);
}

const require = createRequire(import.meta.url);
function findWgpu() {
  const cands = [
    process.env.WGSL_TOOLS_DIR ? path.join(process.env.WGSL_TOOLS_DIR, "webgpu") : null,
    path.join(root, "build", "wgsl_tools", "node_modules", "webgpu"),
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
const wgpu = findWgpu();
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
const heights = read("heights.bin");
const grid = read("grid.bin");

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
if (grid.length !== 12 * 4) {
  console.error(`error: grid.bin is not 48 bytes (${grid.length})`);
  process.exit(2);
}

const mk = (bytes, usage) => {
  const b = device.createBuffer({ size: Math.max(16, bytes.length), usage: usage | GPUBufferUsage.COPY_DST });
  device.queue.writeBuffer(b, 0, bytes.buffer, bytes.byteOffset, bytes.length);
  return b;
};

const bCases = mk(cases, GPUBufferUsage.STORAGE);
const bHeights = mk(heights, GPUBufferUsage.STORAGE);
const bOut = device.createBuffer({ size: outLen, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
const bRead = device.createBuffer({ size: outLen, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });

// params = n, cols, rows, cell | ox, oy, oz, minh | maxh, tx, ty, tz
const p = new Float32Array(12);
p[0] = n;
for (let i = 1; i < 12; i++) p[i] = grid.readFloatLE((i - 1) * 4);
const pf = new ArrayBuffer(48);
new Float32Array(pf).set(p);
const bParams = device.createBuffer({ size: 48, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
device.queue.writeBuffer(bParams, 0, pf);

const shader = fs.readFileSync(shaderPath, "utf8");
const module = device.createShaderModule({ code: shader });
if (module.getCompilationInfo) {
  const info = await module.getCompilationInfo();
  const errs = info.messages.filter((m) => m.type === "error");
  for (const m of errs) console.error(`wgsl ${m.lineNum}:${m.linePos} ${m.message}`);
  if (errs.length) process.exit(2);
}

const pipeline = device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "mt_main" } });
const bind = device.createBindGroup({
  layout: pipeline.getBindGroupLayout(0),
  entries: [
    { binding: 0, resource: { buffer: bCases } },
    { binding: 1, resource: { buffer: bOut } },
    { binding: 2, resource: { buffer: bHeights } },
    { binding: 3, resource: { buffer: bParams } },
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
  console.log(`TERRAIN TWIN first_diff case=${c} word=${w} zig=${zig.readUInt32LE(first)} wgsl=${out.readUInt32LE(first)}`);
}
const info = adapter.info ?? {};
console.log(`TERRAIN TWIN diff=${diff} words=${outLen / 4} hits=${hits} adapter=${info.device ?? info.vendor ?? "swiftshader"}`);
process.exit(diff === 0 ? 0 : 1);
