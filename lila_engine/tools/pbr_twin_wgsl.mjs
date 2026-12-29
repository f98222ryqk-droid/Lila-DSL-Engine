// tools/pbr_twin_wgsl.mjs — B4: run the GGX + IBL material WGSL twin
// (`runtime/src/pbr_material.wgsl`) on a real WebGPU device (Dawn on
// SwiftShader) and compare it word for word with the Zig reference
// (`probe_pbr_twin.zig`).
//
//   build/pbr_twin/cases.bin   N * 24 f32
//   build/pbr_twin/zig.bin     N * 4 u32  (linear RGB bits, 0)
//
// writes build/pbr_twin/wgsl.bin and prints
//   PBR TWIN diff=<n> words=<m> samples=<n> hash=0x<fnv> adapter=<name>
// Exits 0 only when every f32 output word is within ULP_MAX = 2 ULPs of the
// reference (the GPU fuses a*b+c, so 0..2 ULP apart is the expected result).
import { createRequire } from "node:module";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.resolve(here, "..");
const dir = process.env.PBR_TWIN_DIR || path.join(root, "build", "pbr_twin");
const shaderPath = process.env.PBR_TWIN_WGSL || path.join(root, "runtime", "src", "pbr_material.wgsl");
const IN_WORDS = 24;
const OUT_WORDS = 4;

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
if (!process.env.PBR_TWIN_WGSL_ENV) {
  const env = {
    ...process.env,
    PBR_TWIN_WGSL_ENV: "1",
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
const caseBytes = IN_WORDS * 4;
if (cases.length === 0 || cases.length % caseBytes !== 0) {
  console.error(`error: cases.bin is not N*${caseBytes} bytes (${cases.length})`);
  process.exit(2);
}
const n = cases.length / caseBytes;
const outLen = n * OUT_WORDS * 4;
if (zig.length !== outLen) {
  console.error(`error: zig.bin (${zig.length} B) is not ${outLen} bytes (n=${n})`);
  process.exit(2);
}

const mk = (bytes, usage) => {
  const b = device.createBuffer({ size: Math.max(16, bytes.length), usage: usage | GPUBufferUsage.COPY_DST });
  device.queue.writeBuffer(b, 0, bytes.buffer, bytes.byteOffset, bytes.length);
  return b;
};

const bCases = mk(cases, GPUBufferUsage.STORAGE);
const bOut = device.createBuffer({ size: outLen, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
const bRead = device.createBuffer({ size: outLen, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
const pf = new ArrayBuffer(16);
new Float32Array(pf)[0] = n;
const bParams = device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
device.queue.writeBuffer(bParams, 0, pf);

const shader = fs.readFileSync(shaderPath, "utf8");
const module = device.createShaderModule({ code: shader });
if (module.getCompilationInfo) {
  const info = await module.getCompilationInfo();
  const errs = info.messages.filter((m) => m.type === "error");
  for (const m of errs) console.error(`wgsl ${m.lineNum}:${m.linePos} ${m.message}`);
  if (errs.length) process.exit(2);
}

const pipeline = device.createComputePipeline({ layout: "auto", compute: { module, entryPoint: "pb_main" } });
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
enc.copyBufferToBuffer(bOut, 0, bRead, 0, outLen);
device.queue.submit([enc.finish()]);
await bRead.mapAsync(GPUMapMode.READ);
const words = new Uint32Array(bRead.getMappedRange().slice(0));
bRead.unmap();

const out = Buffer.from(words.buffer, words.byteOffset, outLen);
fs.writeFileSync(path.join(dir, "wgsl.bin"), out);

// f32 ULP distance on the ordered-int image of the bits.
function ulp(a, b) {
  const ia = a | 0;
  const ib = b | 0;
  const oa = ia < 0 ? 0x80000000 - (ia & 0x7fffffff) : ia;
  const ob = ib < 0 ? 0x80000000 - (ib & 0x7fffffff) : ib;
  return Math.abs(oa - ob);
}

const ULP_MAX = 2;
let diff = 0;
let maxUlp = 0;
let first = -1;
let hash = 0xcbf29ce484222325n;
for (let i = 0; i < outLen; i += 4) {
  const w = BigInt(words[i / 4]);
  hash ^= w & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  hash ^= (w >> 8n) & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  hash ^= (w >> 16n) & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  hash ^= (w >> 24n) & 0xffn;
  hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  const a = zig.readUInt32LE(i);
  const b = out.readUInt32LE(i);
  if (a !== b) {
    diff++;
    const d = ulp(a, b);
    if (d > maxUlp) maxUlp = d;
    if (first < 0) first = i;
  }
}
if (first >= 0) {
  const c = Math.floor(first / (OUT_WORDS * 4));
  const w = Math.floor((first % (OUT_WORDS * 4)) / 4);
  console.log(`PBR TWIN first_diff sample=${c} word=${w} zig=${zig.readUInt32LE(first)} wgsl=${out.readUInt32LE(first)}`);
}
const info = adapter.info ?? {};
console.log(
  `PBR TWIN ulp_max=${maxUlp} ulp_words=${diff} words=${outLen / 4} samples=${n} hash=0x${hash.toString(16).toUpperCase()} adapter=${info.device ?? info.vendor ?? "swiftshader"}`,
);
process.exit(maxUlp <= ULP_MAX ? 0 : 1);
