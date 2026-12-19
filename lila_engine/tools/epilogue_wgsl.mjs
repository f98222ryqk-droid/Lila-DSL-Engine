// tools/epilogue_wgsl.mjs — run the WGSL epilogue on a REAL WGSL implementation.
//
// Dawn (the `webgpu` npm package) on SwiftShader's CPU Vulkan. Reads
// build/epilogue_vectors/in.bin (N*3 f32 LE), dispatches
// runtime/src/display_epilogue.wgsl, writes build/epilogue_vectors/wgsl.bin
// (N*3 u8) and prints the byte diff against zig.bin.
//
// The Vulkan loader reads LD_LIBRARY_PATH only at process start, so when the
// env is not set this script re-execs itself with the SwiftShader paths from
// the Chromium that playwright installed. Missing pieces fail LOUDLY.

import { createRequire } from "node:module";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const here = path.dirname(new URL(import.meta.url).pathname);
const root = path.resolve(here, "..");
const dir = path.join(root, "build", "epilogue_vectors");
const inPath = path.join(dir, "in.bin");
const zigPath = path.join(dir, "zig.bin");
const wgslPath = path.join(dir, "wgsl.bin");
const shaderPath = path.join(root, "runtime", "src", "display_epilogue.wgsl");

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
  console.error("error: no SwiftShader Vulkan in ~/.cache/ms-playwright/chromium-*/chrome-linux*")
  console.error("       fix: npx playwright install chromium");
  process.exit(2);
}

const chrome = findChromium();
if (!process.env.EPI_WGSL_ENV) {
  const env = {
    ...process.env,
    EPI_WGSL_ENV: "1",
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

const input = fs.readFileSync(inPath);
const n = input.length / 12;
if (!Number.isInteger(n) || n === 0) {
  console.error(`error: ${inPath} is not N*3 f32 (${input.length} bytes)`);
  process.exit(2);
}
const outBytes = n * 3 * 4;

const src = device.createBuffer({ size: input.length, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC });
device.queue.writeBuffer(src, 0, input.buffer, input.byteOffset, input.length);

const dst = device.createBuffer({ size: outBytes, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC });
const rb = device.createBuffer({ size: outBytes, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });

// Params: E, saturation, contrast, vignette (f32), width, height, n, dither (u32)
const p = new ArrayBuffer(32);
const f = new Float32Array(p, 0, 4);
const u = new Uint32Array(p, 16, 4);
f[0] = 1.22;
f[1] = 1.24;
f[2] = 1.10;
f[3] = 0.34;
u[0] = 1920;
u[1] = 1080;
u[2] = n;
u[3] = 1;
const params = device.createBuffer({ size: 32, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
device.queue.writeBuffer(params, 0, p);

const shader = fs.readFileSync(shaderPath, "utf8");
const module = device.createShaderModule({ code: shader });
if (module.getCompilationInfo) {
  const info = await module.getCompilationInfo();
  const errs = info.messages.filter((m) => m.type === "error");
  for (const m of errs) console.error(`wgsl ${m.lineNum}:${m.linePos} ${m.message}`);
  if (errs.length) process.exit(2);
}

const pipeline = device.createComputePipeline({
  layout: "auto",
  compute: { module, entryPoint: "main" },
});
const bind = device.createBindGroup({
  layout: pipeline.getBindGroupLayout(0),
  entries: [
    { binding: 0, resource: { buffer: params } },
    { binding: 1, resource: { buffer: src } },
    { binding: 2, resource: { buffer: dst } },
  ],
});

const enc = device.createCommandEncoder();
const pass = enc.beginComputePass();
pass.setPipeline(pipeline);
pass.setBindGroup(0, bind);
pass.dispatchWorkgroups(Math.ceil(n / 64));
pass.end();
enc.copyBufferToBuffer(dst, 0, rb, 0, outBytes);
device.queue.submit([enc.finish()]);
await rb.mapAsync(GPUMapMode.READ);
const words = new Uint32Array(rb.getMappedRange().slice(0));
rb.unmap();

const wgsl = Buffer.alloc(n * 3);
for (let i = 0; i < n * 3; i++) wgsl[i] = words[i] & 0xff;
fs.writeFileSync(wgslPath, wgsl);

const zig = fs.readFileSync(zigPath);
let diff = 0;
let worst = 0;
let first = -1;
for (let i = 0; i < n * 3; i++) {
  const d = Math.abs(zig[i] - wgsl[i]);
  if (d !== 0) {
    diff++;
    if (d > worst) worst = d;
    if (first < 0) first = i;
  }
}
const info = adapter.info ?? {};
console.log(`WGSL ran n=${n} adapter=${info.device ?? info.vendor ?? "swiftshader"}`);
console.log(`WGSL bytes diff=${diff} n=${n * 3} worst=${worst}`);

// RG10 parity: pack the WGSL bytes to 10-bit channels and compare with the
// Zig 8-lane SIMD probe (build/epilogue_vectors/zig_rg10.bin).
const q10 = (b) => ((b * 1023 + 127) / 255) | 0;
const wgslRg = Buffer.alloc(n * 4);
let firstWord = 0;
for (let i = 0; i < n; i++) {
  const w = ((q10(wgsl[i * 3]) & 1023) | ((q10(wgsl[i * 3 + 1]) & 1023) << 10) |
    ((q10(wgsl[i * 3 + 2]) & 1023) << 20) | (3 << 30)) >>> 0;
  if (i === 0) firstWord = w;
  wgslRg.writeUInt32LE(w, i * 4);
}
fs.writeFileSync(path.join(dir, "wgsl_rg10.bin"), wgslRg);
const zigRgPath = path.join(dir, "zig_rg10.bin");
if (fs.existsSync(zigRgPath)) {
  const zigRg = fs.readFileSync(zigRgPath);
  let rgDiff = Math.abs(zigRg.length - wgslRg.length) / 4;
  let rgWorst = 0;
  for (let i = 0; i < Math.min(zigRg.length, wgslRg.length); i += 4) {
    if (zigRg.readUInt32LE(i) !== wgslRg.readUInt32LE(i)) {
      rgDiff++;
      rgWorst = 1;
    }
  }
  console.log(`WGSL RG10 diff=${rgDiff} n=${n} first=0x${firstWord.toString(16).toUpperCase()} worst=${rgWorst}`);
} else {
  console.log(`WGSL RG10 n=${n} first=0x${firstWord.toString(16).toUpperCase()} zig_missing=1`);
}
if (first >= 0) {
  const px = Math.floor(first / 3);
  const ch = first % 3;
  const v = new Float32Array(input.buffer, input.byteOffset, n * 3)[first];
  console.log(`WGSL first_diff px=${px} ch=${ch} in=${v} zig=${zig[first]} wgsl=${wgsl[first]}`);
}
process.exit(diff === 0 ? 0 : 1);
