// tools/opt_render_modern_wgsl.mjs — run the MODERN MOSAIC KERNEL's WGSL twin
// on a real WGSL implementation (Dawn on SwiftShader) and byte-compare it with
// the Zig kernel's output.
//
//   build/opt_modern/cases.bin  N * 192 B (the Zig probe's case file)
//   build/opt_modern/zig.bin    N * 192 B (the Zig kernel's words)
//   build/opt_modern/generated_renderer.wgsl  (the emitted WGSL file)
// writes wgsl.bin and prints `WGSL modern diff=... n=... bytes=...`.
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
const dir = process.env.OPT_MODERN_OUT || path.join(root, "build", "opt_modern");
const casesPath = path.join(dir, "cases.bin");
const zigPath = path.join(dir, "zig.bin");
const wgslOutPath = path.join(dir, "wgsl.bin");
const shaderPath = path.join(dir, "generated_renderer.wgsl");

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
      if (
        fs.existsSync(path.join(d, "libvulkan.so.1")) &&
        fs.existsSync(path.join(d, "vk_swiftshader_icd.json"))
      ) {
        return d;
      }
    }
  }
  console.error("error: no SwiftShader Vulkan in ~/.cache/ms-playwright/chromium-*/chrome-linux*");
  console.error("       fix: npx playwright install chromium");
  process.exit(2);
}

const chrome = findChromium();
if (!process.env.OPT_MODERN_WGSL_ENV) {
  const env = {
    ...process.env,
    OPT_MODERN_WGSL_ENV: "1",
    VK_ICD_FILENAMES: path.join(chrome, "vk_swiftshader_icd.json"),
    LD_LIBRARY_PATH: chrome + (process.env.LD_LIBRARY_PATH ? ":" + process.env.LD_LIBRARY_PATH : ""),
  };
  const r = spawnSync(process.execPath, [process.argv[1], ...process.argv.slice(2)], {
    stdio: "inherit",
    env,
  });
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

const cases = fs.readFileSync(casesPath);
const zig = fs.readFileSync(zigPath);
// v95: a CASE is 64 u32 (the lane pixels ride after the dirs); since Q19 the
// KERNEL's output is 56 u32 (seven words per lane — the 7th is the sun
// shadow's vis), so the two buffers differ in size and the compare walks the
// OUTPUT stride.
const caseBytes = 64 * 4;
const outBytes = 56 * 4;
if (cases.length === 0 || cases.length % caseBytes !== 0) {
  console.error(`error: ${casesPath} is not N*${caseBytes} bytes (${cases.length})`);
  process.exit(2);
}
const n = cases.length / caseBytes;
if (zig.length !== n * outBytes) {
  console.error(`error: ${zigPath} (${zig.length} B) is not N*${outBytes} bytes (n=${n})`);
  process.exit(2);
}

const src = device.createBuffer({
  size: cases.length,
  usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST,
});
device.queue.writeBuffer(src, 0, cases.buffer, cases.byteOffset, cases.length);

const outLen = n * outBytes;
const dst = device.createBuffer({
  size: outLen,
  usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC,
});
const rb = device.createBuffer({
  size: outLen,
  usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST,
});

const p = new ArrayBuffer(16);
new Uint32Array(p)[0] = n;
const params = device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
// Q19: the shared shadow map — the same bytes the Zig twin's setShadow reads
const shadowPath = casesPath.replace(/[^\/\\]+$/, "shadow.bin");
const shBytes = fs.readFileSync(shadowPath);
const shmap = device.createBuffer({ size: shBytes.length, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
device.queue.writeBuffer(shmap, 0, shBytes);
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
  compute: { module, entryPoint: "mq_main" },
});
const bind = device.createBindGroup({
  layout: pipeline.getBindGroupLayout(0),
  entries: [
    { binding: 0, resource: { buffer: src } },
    { binding: 1, resource: { buffer: dst } },
    { binding: 2, resource: { buffer: params } },
    { binding: 3, resource: { buffer: shmap } },
  ],
});

const enc = device.createCommandEncoder();
const pass = enc.beginComputePass();
pass.setPipeline(pipeline);
pass.setBindGroup(0, bind);
pass.dispatchWorkgroups(n);
pass.end();
enc.copyBufferToBuffer(dst, 0, rb, 0, outLen);
device.queue.submit([enc.finish()]);
await rb.mapAsync(GPUMapMode.READ);
const words = new Uint32Array(rb.getMappedRange().slice(0));
rb.unmap();

const out = Buffer.from(words.buffer, words.byteOffset, outLen);
fs.writeFileSync(wgslOutPath, Buffer.from(out));

let diff = 0;
let worst = 0;
let first = -1;
for (let i = 0; i < outLen; i += 4) {
  const a = zig.readUInt32LE(i);
  const b = out.readUInt32LE(i);
  if (a !== b) {
    diff++;
    if (first < 0) first = i;
    const w = Math.min(1, Math.abs((a >>> 0) - (b >>> 0)));
    if (w > worst) worst = w;
  }
}
const info = adapter.info ?? {};
console.log(`WGSL modern ran n=${n} adapter=${info.device ?? info.vendor ?? "swiftshader"}`);
console.log(`WGSL modern diff=${diff} words=${outLen / 4} worst=${worst}`);
if (first >= 0) {
  const c = Math.floor(first / outBytes);
  const off = first % outBytes;
  const lane = Math.floor((off / 4) % 56 / 7);
  const word = Math.floor((off / 4) % 7);
  console.log(`WGSL modern first_diff case=${c} lane=${lane} word=${word} zig=${zig.readUInt32LE(first)} wgsl=${out.readUInt32LE(first)}`);
}
process.exit(diff === 0 ? 0 : 1);
