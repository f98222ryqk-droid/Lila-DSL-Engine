// tools/postfx_twin_wgsl.mjs — B5: run the post-FX WGSL twin
// (`runtime/src/postfx.wgsl`) on a real WebGPU device (Dawn on SwiftShader) and
// compare the 8-bit frame pixel for pixel with the Zig reference
// (`probe_postfx_twin.zig`).
//
//   build/postfx_twin/cases.bin    N * 6 f32
//   build/postfx_twin/params.bin   8 f32
//   build/postfx_twin/zig.bin      N * 1 u32 (RGBA)
//
// writes build/postfx_twin/wgsl.bin and prints
//   POSTFX TWIN diff=<n> words=<m> pixels=<n> hash=0x<fnv> adapter=<name>
// Exits 0 only when diff == 0.
import { createRequire } from "node:module";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.resolve(here, "..");
const dir = process.env.POSTFX_TWIN_DIR || path.join(root, "build", "postfx_twin");
const shaderPath = process.env.POSTFX_TWIN_WGSL || path.join(root, "runtime", "src", "postfx.wgsl");
const IN_WORDS = 6;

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
if (!process.env.POSTFX_TWIN_WGSL_ENV) {
  const env = {
    ...process.env,
    POSTFX_TWIN_WGSL_ENV: "1",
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
const params = read("params.bin");
const zig = read("zig.bin");
const caseBytes = IN_WORDS * 4;
if (cases.length === 0 || cases.length % caseBytes !== 0) {
  console.error(`error: cases.bin is not N*${caseBytes} bytes (${cases.length})`);
  process.exit(2);
}
const n = cases.length / caseBytes;
if (zig.length !== n * 4) {
  console.error(`error: zig.bin (${zig.length} B) is not ${n * 4} bytes (n=${n})`);
  process.exit(2);
}
if (params.length !== 32) {
  console.error(`error: params.bin is not 32 bytes (${params.length})`);
  process.exit(2);
}

const mk = (bytes, usage) => {
  const b = device.createBuffer({ size: Math.max(16, bytes.length), usage: usage | GPUBufferUsage.COPY_DST });
  device.queue.writeBuffer(b, 0, bytes.buffer, bytes.byteOffset, bytes.length);
  return b;
};

const bCases = mk(cases, GPUBufferUsage.STORAGE);
const bOut = device.createBuffer({ size: n * 4, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
const bRead = device.createBuffer({ size: n * 4, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
const bParams = mk(params, GPUBufferUsage.UNIFORM);

const shader = fs.readFileSync(shaderPath, "utf8");
const module = device.createShaderModule({ code: shader });
if (module.getCompilationInfo) {
  const info = await module.getCompilationInfo();
  const errs = info.messages.filter((m) => m.type === "error");
  for (const m of errs) console.error(`wgsl ${m.lineNum}:${m.linePos} ${m.message}`);
  if (errs.length) process.exit(2);
}

const pipeline = device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "pf_main" } });
const bind = device.createBindGroup({
  layout: pipeline.getBindGroupLayout(0),
  entries: [
    { binding: 0, resource: { buffer: bCases } },
    { binding: 1, resource: { buffer: bOut } },
    { binding: 2, resource: { buffer: bParams } },
  ],
});

const enc = device.createCommandEncoder();
const pass = enc.beginComputePass();
pass.setPipeline(pipeline);
pass.setBindGroup(0, bind);
pass.dispatchWorkgroups(Math.ceil(n / 64));
pass.end();
enc.copyBufferToBuffer(bOut, 0, bRead, 0, n * 4);
device.queue.submit([enc.finish()]);
await bRead.mapAsync(GPUMapMode.READ);
const words = new Uint32Array(bRead.getMappedRange().slice(0));
bRead.unmap();

const out = Buffer.from(words.buffer, words.byteOffset, n * 4);
fs.writeFileSync(path.join(dir, "wgsl.bin"), out);

let diff = 0;
let first = -1;
let hash = 0xcbf29ce484222325n;
for (let i = 0; i < n; i++) {
  const w = BigInt(words[i]);
  hash ^= w & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  hash ^= (w >> 8n) & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  hash ^= (w >> 16n) & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  hash ^= (w >> 24n) & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  if (zig.readUInt32LE(i * 4) !== words[i]) {
    diff++;
    if (first < 0) first = i;
  }
}
if (first >= 0) {
  const px = first % 96;
  const py = Math.floor(first / 96);
  console.log(`POSTFX TWIN first_diff pixel=(${px},${py}) zig=0x${zig.readUInt32LE(first * 4).toString(16)} wgsl=0x${words[first].toString(16)}`);
}
const info = adapter.info ?? {};
console.log(
  `POSTFX TWIN diff=${diff} pixels=${n} hash=0x${hash.toString(16).toUpperCase()} adapter=${info.device ?? info.vendor ?? "swiftshader"}`,
);
process.exit(diff === 0 ? 0 : 1);
