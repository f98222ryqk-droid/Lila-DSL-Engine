// scripts/dev_reload_test.mjs — Slice 5 dev fast-reload + live material/WGSL gate.
// Usage: node scripts/dev_reload_test.mjs --lilac <lilac> --wasm <lila.wasm>
//          --project <dir with editor_kit.lila/.lilascene/.lilainput> --tmp <dir>
//          [--runs 7] [--sabotage]
// The harness starts `lilac build ... --dev`, drives the editor host against
// the real wasm engine, and measures file-change -> hot-swap-applied latency.
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { spawn } from "node:child_process";
import { performance } from "node:perf_hooks";
import { createWebInput } from "../web/input_actions.js";
import { createEditorHost } from "../web/editor_host.js";
import { createDevReloader } from "../web/dev_reload.js";

const argv = process.argv.slice(2);
let lilacPath = null, wasmPath = null, projectDir = null, tmpDir = null, runs = 7, sabotage = false;
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--lilac") lilacPath = argv[++i];
  else if (argv[i] === "--wasm") wasmPath = argv[++i];
  else if (argv[i] === "--project") projectDir = argv[++i];
  else if (argv[i] === "--tmp") tmpDir = argv[++i];
  else if (argv[i] === "--runs") runs = Number(argv[++i]);
  else if (argv[i] === "--sabotage") sabotage = true;
}
if (!lilacPath || !wasmPath || !projectDir || !tmpDir) {
  console.error("usage: node scripts/dev_reload_test.mjs --lilac <lilac> --wasm <wasm> --project <dir> --tmp <dir> [--runs N] [--sabotage]");
  process.exit(2);
}
if (runs < 5) runs = 5;

const wasmBytes = fs.readFileSync(wasmPath);
const srcPath = path.join(projectDir, "editor_kit.lila");
const scenePath = path.join(projectDir, "editor_scene.lilascene");
const inputPath = path.join(projectDir, "editor_kit.lilainput");
const artifactPath = path.join(tmpDir, "editor_kit.libyte");
const statusPath = path.join(tmpDir, "dev_status.json");
const wgslPath = path.join(tmpDir, "live.wgsl");
const wgslLivePath = path.join(tmpDir, "last_good.live.wgsl");

let pass = 0, fail = 0;
function ok(name, cond, detail = "") {
  if (cond) { pass++; console.log(`PASS: ${name}${detail ? " — " + detail : ""}`); }
  else { fail++; console.log(`FAIL: ${name}${detail ? " — " + detail : ""}`); }
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha256 = (data) => crypto.createHash("sha256").update(data).digest("hex");
const now = () => performance.now();
function machineLoad() {
  try {
    const load = fs.readFileSync("/proc/loadavg", "utf8").trim();
    const nproc = typeof osCpuCount === "function" ? osCpuCount() : null;
    return `loadavg=${load} nproc=${nproc ?? "?"}`;
  } catch (_e) { return `loadavg=unavailable nproc=${nprocFallback()}`; }
}
import os from "node:os";
function osCpuCount() { return os.availableParallelism ? os.availableParallelism() : os.cpus().length; }
function nprocFallback() { return os.cpus().length; }

class MockTarget {
  constructor() { this.listeners = new Map(); }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }
  removeEventListener(type, fn) {
    const list = this.listeners.get(type);
    if (list) this.listeners.set(type, list.filter((f) => f !== fn));
  }
  dispatch(type, props = {}) {
    const ev = { type, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; }, ...props };
    for (const fn of [...(this.listeners.get(type) || [])]) fn(ev);
    return ev;
  }
}
class MockCanvas extends MockTarget {
  constructor(rect, w, h) {
    super();
    this.rect = { ...rect };
    this.width = w; this.height = h;
  }
  getBoundingClientRect() { return { ...this.rect }; }
  setPointerCapture() {}
  releasePointerCapture() {}
  getContext() { return null; }
}
class MockWindow extends MockTarget {
  constructor() { super(); this.innerWidth = 1024; this.innerHeight = 768; this.devicePixelRatio = 1; }
}

function captureMosaic(ex) {
  const w = ex.lila_screen_w(), h = ex.lila_screen_h();
  const hitsBytes = w * h * 40, outBytes = w * h * 4;
  const old = ex.memory.grow(Math.ceil((hitsBytes + outBytes) / 65536));
  const base = old * 65536;
  const rc = ex.lila_present_frame(base, base + hitsBytes, w, h);
  if (rc !== 0) return null;
  return { w, h, bytes: new Uint8Array(ex.memory.buffer, base + hitsBytes, outBytes).slice() };
}
function pixelDiff(a, b) {
  if (!a || !b || a.bytes.length !== b.bytes.length) return -1;
  let n = 0;
  for (let i = 0; i < a.bytes.length; i += 4) {
    if (a.bytes[i] !== b.bytes[i] || a.bytes[i + 1] !== b.bytes[i + 1] || a.bytes[i + 2] !== b.bytes[i + 2]) n++;
  }
  return n;
}
function nonBlank(shot) {
  if (!shot) return false;
  const set = new Set();
  for (let i = 0; i < shot.bytes.length; i += 4) {
    set.add(`${shot.bytes[i]},${shot.bytes[i + 1]},${shot.bytes[i + 2]}`);
    if (set.size > 8) return true;
  }
  return false;
}
function simBytes(ex) {
  const base = ex.lila_mem_ptr(), used = ex.lila_sim_used();
  return new Uint8Array(ex.memory.buffer.slice(base, base + used));
}
function byteDiff(a, b) {
  if (a.length !== b.length) return -1;
  let n = 0;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) n++;
  return n;
}
function readU32(ex, off) { return new DataView(ex.memory.buffer, ex.lila_mem_ptr() + off, 4).getUint32(0, true); }
function readI32(ex, off) { return new DataView(ex.memory.buffer, ex.lila_mem_ptr() + off, 4).getInt32(0, true); }
function snapshot(ex) {
  const hash = BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).padStart(16, "0");
  return {
    frame: readU32(ex, 0x04),
    cam: [readI32(ex, 0x54), readI32(ex, 0x58), readI32(ex, 0x5c), readI32(ex, 0x60), readI32(ex, 0x64), readI32(ex, 0x68), readI32(ex, 0x6c)],
    hash,
  };
}
function sameSnapshot(a, b) {
  return a.frame === b.frame && a.hash === b.hash && a.cam.every((v, i) => v === b.cam[i]);
}

async function boot() {
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const ex = instance.exports;
  const cart = fs.readFileSync(artifactPath);
  const bp = ex.lila_blob_ptr();
  new Uint8Array(ex.memory.buffer, bp, cart.length).set(cart);
  const rc = ex.lila_init(bp, cart.length);
  if (rc !== 0) throw new Error(`lila_init rc=${rc}`);
  const win = new MockWindow();
  const panel = new MockCanvas({ left: 20, top: 30, width: 400, height: 300 }, 64, 48);
  const viewport = new MockCanvas({ left: 20, top: 30, width: 512, height: 384 }, 128, 96);
  const input = createWebInput({ getGamepads: () => [] });
  const host = createEditorHost({ panelCanvas: panel, viewportCanvas: viewport, exports: ex, input, window: win });
  host.attach();
  host.frame();
  return { ex, host };
}

function readStatus() {
  try { return JSON.parse(fs.readFileSync(statusPath, "utf8")); } catch (_e) { return null; }
}
function readArtifact() { return new Uint8Array(fs.readFileSync(artifactPath)); }
async function waitFor(fn, timeoutMs, label) {
  const t0 = now();
  while (now() - t0 < timeoutMs) {
    const v = await fn();
    if (v) return v;
    await sleep(2);
  }
  throw new Error(`timeout waiting for ${label}`);
}

function startWatcher() {
  const proc = spawn(lilacPath, [
    "build", srcPath, "-o", artifactPath, "--dev",
    "--wgsl", wgslPath, "--wgsl-live", wgslLivePath, "--status", statusPath,
  ], { stdio: ["ignore", "pipe", "pipe"] });
  let out = "", err = "";
  proc.stdout.on("data", (d) => { out += d.toString(); });
  proc.stderr.on("data", (d) => { err += d.toString(); });
  proc.on("exit", (code) => { if (code !== null && code !== 0) console.log(`watcher exited code=${code} stderr=${err.slice(0, 300)}`); });
  return proc;
}

const proc = startWatcher();
let reloader = null;
let booted = null;
let sabotageLanded = false;
try {
  console.log(`machine load before: ${machineLoad()}`);
  // Initial shader + wait for watcher first build + naga validation.
  fs.writeFileSync(wgslPath, `@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f { var p = array<vec2f, 3>(vec2f(0.0, 0.0), vec2f(0.0, 1.0), vec2f(1.0, 0.0)); return vec4f(p[i], 0.0, 1.0); }\n@fragment fn fs() -> @location(0) vec4f { return vec4f(1.0, 0.5, 0.2, 1.0); }\n`);
  const init = await waitFor(() => {
    const s = readStatus();
    return s && s.rev >= 1 && s.wgsl_present && s.wgsl_ok && fs.existsSync(artifactPath) && fs.existsSync(wgslLivePath) ? s : null;
  }, 15000, "initial dev build + wgsl validation");
  fs.copyFileSync(artifactPath, path.join(tmpDir, "initial_artifact.libyte"));
  ok("dev watcher initial build produced artifact and naga-valid live shader", init.rev >= 1 && init.artifact_bytes > 0 && init.wgsl_ms > 0,
    `rev=${init.rev} artifact=${init.artifact_bytes}B build=${init.build_ms.toFixed(2)}ms wgsl=${init.wgsl_ms.toFixed(3)}ms error=${JSON.stringify(init.error)}`);

  booted = await boot();
  const { ex, host } = booted;
  if (sabotage) {
    // Anti-vacuous leg: corrupt the reload bridge so hot-swap reports success
    // without installing the new cartridge. The gate must FAIL and say so.
    sabotageLanded = true;
    host.reloadArtifact = () => 1;
    console.log("SABOTAGE dev-reload landed: reload bridge stubbed to report success without hot_swap");
  }
  reloader = createDevReloader({
    host,
    initialArtifact: fs.readFileSync(artifactPath),
    initialRev: init.rev,
    readStatus: async () => readStatus(),
    readArtifact: async () => readArtifact(),
  });

  // ---------------- (c) live material preview: pixels change, 0 hashed bytes ----------------
  ex.lila_timetravel_enable();
  ex.lila_timetravel_pause();
  host.frame(); host.frame();
  {
    const shot0 = captureMosaic(ex);
    const m0 = host.materialValues();
    const snap0 = snapshot(ex);
    const sim0 = simBytes(ex);
    host.setMaterial({ r: 0.15, g: 0.85, b: 0.25, roughness: 0.85, intensity: 0.25 });
    const m1 = host.materialValues();
    host.frame();
    const shot1 = captureMosaic(ex);
    const snap1 = snapshot(ex);
    const sim1 = simBytes(ex);
    const dPix = pixelDiff(shot0, shot1);
    const dBytes = byteDiff(sim0, sim1);
    ok("live colour+roughness+intensity edit changes viewport pixels on the next frame",
      dPix > 0 && Math.abs(m1.r - 0.15) < 0.02 && Math.abs(m1.g - 0.85) < 0.02 && Math.abs(m1.roughness - 0.85) < 0.02,
      `pixels=${dPix} before=${JSON.stringify(m0)} after=${JSON.stringify(m1)}`);
    ok("material edit re-hashes 0 bytes of gameplay state",
      snap0.hash === snap1.hash && dBytes === 0 && snap0.frame === snap1.frame,
      `before=0x${snap0.hash} after=0x${snap1.hash} simUsed=${ex.lila_sim_used()}B changedBytes=${dBytes}`);
    // Second edit: roughness/intensity only, from the new colour baseline.
    const shot2 = captureMosaic(ex);
    host.setMaterial({ roughness: 0.1, intensity: 0.9 });
    host.frame();
    const shot3 = captureMosaic(ex);
    const snap3 = snapshot(ex);
    const sim3 = simBytes(ex);
    ok("roughness/intensity-only edit also changes pixels with 0 hashed bytes",
      pixelDiff(shot2, shot3) > 0 && snap3.hash === snap1.hash && byteDiff(sim1, sim3) === 0,
      `pixels=${pixelDiff(shot2, shot3)} hashAfter=0x${snap3.hash} changedBytes=${byteDiff(sim1, sim3)}`);
  }
  ex.lila_timetravel_resume();
  ex.lila_timetravel_disable();
  host.frame();

  // ---------------- (a)(b) one-file .lila change: timing + new behaviour + state kept ----------------
  const timings = [];
  const previewScales = ["1.2", "2.4", "1.8", "3.0", "1.5", "2.7", "2.1"];
  let lastArtifactSha = sha256(fs.readFileSync(artifactPath));
  for (let i = 0; i < runs; i++) {
    host.frame();
    const beforeShot = captureMosaic(ex);
    const beforeSnap = snapshot(ex);
    const beforeRev = readStatus().rev;
    let text = fs.readFileSync(srcPath, "utf8");
    const sc = previewScales[i % previewScales.length];
    if (!/let sc = [0-9.]+ \+ rough \* 1\.2 \+ inten \* 1\.2;/.test(text)) throw new Error("source missing material preview scale line");
    text = text.replace(/let sc = [0-9.]+ \+ rough \* 1\.2 \+ inten \* 1\.2;/, `let sc = ${sc} + rough * 1.2 + inten * 1.2;`);
    const t0 = performance.now();
    fs.writeFileSync(srcPath, text);
    let result = null;
    while (performance.now() - t0 < 5000) {
      result = await reloader.pollOnce();
      if (result && result.status.rev > beforeRev && result.applied && result.applied.applied) break;
      await sleep(1);
    }
    const t1 = performance.now();
    const ms = t1 - t0;
    timings.push(ms);
    if (!result || !result.applied || !result.applied.applied) throw new Error(`reload run ${i} did not apply: ${JSON.stringify(result)}`);
    const afterSwapSnap = snapshot(ex);
    const newArtifactBytes = fs.readFileSync(artifactPath);
    const newArtifactSha = sha256(newArtifactBytes);
    // Slice 6a: also prove hot_swap actually installed the new cartridge: the
    // engine's blob buffer must equal the new artifact bytes (the FSM animation
    // box moves every frame, so pixel motion alone cannot prove a reload).
    const engineCartSha = sha256(Buffer.from(new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), newArtifactBytes.length)));
    host.frame();
    const afterShot = captureMosaic(ex);
    const dPix = pixelDiff(beforeShot, afterShot);
    ok(`run ${i + 1}: one .lila file change reloads new behaviour, frame/camera kept`,
      result.applied.preserved === 1 && afterSwapSnap.frame === beforeSnap.frame &&
      afterSwapSnap.cam.every((v, k) => v === beforeSnap.cam[k]) &&
      newArtifactSha !== lastArtifactSha && engineCartSha === newArtifactSha && dPix > 0,
      `reload=${ms.toFixed(2)}ms build=${result.status.buildMs.toFixed(2)}ms rev=${result.status.rev} frame=${beforeSnap.frame}->${afterSwapSnap.frame} cam=${afterSwapSnap.cam.join(",")} pixels=${dPix} sha=${newArtifactSha.slice(0, 12)} engine_blob=${engineCartSha.slice(0, 12)}`);
    lastArtifactSha = newArtifactSha;
  }
  {
    const sorted = [...timings].sort((a, b) => a - b);
    const median = sorted.length % 2 ? sorted[Math.floor(sorted.length / 2)] : (sorted[sorted.length / 2 - 1] + sorted[sorted.length / 2]) / 2;
    const min = sorted[0], max = sorted[sorted.length - 1];
    console.log(`RELOAD_TIMINGS runs=${timings.length} median=${median.toFixed(2)}ms min=${min.toFixed(2)}ms max=${max.toFixed(2)}ms spread=${(max - min).toFixed(2)}ms values=[${timings.map((v) => v.toFixed(2)).join(", ")}]`);
    ok(`(b) median reload time over ${timings.length} runs is recorded and under 100 ms`,
      timings.length >= 5 && median > 0 && median < 100,
      `median=${median.toFixed(2)}ms min=${min.toFixed(2)}ms max=${max.toFixed(2)}ms spread=${(max - min).toFixed(2)}ms`);
  }
  console.log(`machine load after reload runs: ${machineLoad()}`);

  // ---------------- dependency watcher: .lilascene and .lilainput one-file changes ----------------
  {
    const beforeRev = readStatus().rev;
    let st = fs.readFileSync(scenePath, "utf8");
    st = st.replace(/color = "#66CCFF"/, 'color = "#FF00FF"');
    const t0 = performance.now();
    fs.writeFileSync(scenePath, st);
    const r = await waitFor(async () => {
      const res = await reloader.pollOnce();
      return res && res.status.rev > beforeRev && res.applied && res.applied.applied ? res : null;
    }, 5000, ".lilascene rebuild");
    const ms = performance.now() - t0;
    ok("changing one .lilascene file triggers a dev rebuild + hot swap",
      r.applied.preserved === 1 && r.status.artifactBytes > 0, `reload=${ms.toFixed(2)}ms build=${r.status.buildMs.toFixed(2)}ms rev=${r.status.rev}`);
  }
  {
    const beforeRev = readStatus().rev;
    let it = fs.readFileSync(inputPath, "utf8");
    it = it.replace(/key = "KeyW"/, 'key = "KeyT"');
    const t0 = performance.now();
    fs.writeFileSync(inputPath, it);
    const r = await waitFor(async () => {
      const res = await reloader.pollOnce();
      return res && res.status.rev > beforeRev && res.applied && res.applied.applied ? res : null;
    }, 5000, ".lilainput rebuild");
    const ms = performance.now() - t0;
    ok("changing one .lilainput file triggers a dev rebuild + hot swap",
      r.applied.preserved === 1 && r.status.artifactBytes > 0, `reload=${ms.toFixed(2)}ms build=${r.status.buildMs.toFixed(2)}ms rev=${r.status.rev}`);
  }

  // ---------------- (d) live WGSL: naga recompile at reload time, broken rejected, last good live ----------------
  {
    host.frame();
    const goodShot = captureMosaic(ex);
    const goodLiveSha = sha256(fs.readFileSync(wgslLivePath));
    const goodStatus = readStatus();
    const goodHash = goodStatus.wgsl_hash;
    const goodCompile = goodStatus.wgsl_ms;
    // Change to a different valid shader, wait for naga validation at reload time.
    const valid2 = `@vertex fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f { var p = array<vec2f, 3>(vec2f(0.0, 0.0), vec2f(0.0, 1.0), vec2f(1.0, 0.0)); return vec4f(p[i], 0.0, 1.0); }\n@fragment fn fs() -> @location(0) vec4f { return vec4f(0.2, 0.8, 0.4, 1.0); }\n`;
    const t0 = performance.now();
    fs.writeFileSync(wgslPath, valid2);
    const goodRes = await waitFor(async () => {
      const res = await reloader.pollOnce();
      return res && res.status.wgslOk && res.status.liveWgslHash !== goodHash ? res : null;
    }, 5000, "valid WGSL recompile");
    const ms2 = performance.now() - t0;
    const valid2LiveSha = sha256(fs.readFileSync(wgslLivePath));
    ok("live WGSL change is recompiled through naga and validated",
      goodRes.status.wgslMs > 0 && valid2LiveSha !== goodLiveSha && reloader.lastGoodWgsl && reloader.lastGoodWgsl.hash === goodRes.status.liveWgslHash,
      `total=${ms2.toFixed(2)}ms naga=${goodRes.status.wgslMs.toFixed(3)}ms initialNaga=${goodCompile.toFixed(3)}ms hash=${goodRes.status.liveWgslHash}`);
    // Inject a broken shader. Must yield named error, keep last good live, viewport not black.
    const goodShot2 = captureMosaic(ex);
    const beforeBrokenLiveSha = sha256(fs.readFileSync(wgslLivePath));
    const beforeBrokenStatus = readStatus();
    const broken = "@fragment fn fs( -> vec4f { this is not wgsl\n";
    const tBad = performance.now();
    fs.writeFileSync(wgslPath, broken);
    const badRes = await waitFor(async () => {
      const res = await reloader.pollOnce();
      return res && res.status.wgslPresent && !res.status.wgslOk ? res : null;
    }, 5000, "broken WGSL rejection");
    const msBad = performance.now() - tBad;
    host.frame();
    const afterBrokenShot = captureMosaic(ex);
    const afterBrokenLiveSha = sha256(fs.readFileSync(wgslLivePath));
    const afterBrokenStatus = readStatus();
    const namedErr = /^E_WGSL_(PARSE|VALIDATE):/.test(badRes.status.wgslError || "");
    ok("broken WGSL rejected with a named error (E_WGSL_PARSE/E_WGSL_VALIDATE)",
      namedErr && badRes.status.wgslError === reloader.lastWgslError,
      `total=${msBad.toFixed(2)}ms naga=${badRes.status.wgslMs.toFixed(3)}ms error=${(badRes.status.wgslError || "").split("\n")[0].slice(0, 150)}`);
    ok("last good WGSL stays live after broken shader (live file + reloader hash unchanged)",
      afterBrokenLiveSha === beforeBrokenLiveSha &&
      afterBrokenStatus.last_good_wgsl_hash === beforeBrokenStatus.last_good_wgsl_hash &&
      reloader.lastGoodWgsl && reloader.lastGoodWgsl.hash === afterBrokenStatus.last_good_wgsl_hash,
      `liveSha=${afterBrokenLiveSha.slice(0, 12)} lastGood=${afterBrokenStatus.last_good_wgsl_hash}`);
    // Slice 6a: the editor also draws the FSM animation box, whose height/offset
    // follow clip time and change between the two host.frame() calls. Differences
    // greater than 4 levels per channel are allowed only inside the box's screen
    // region (x 55..100, y 15..50 of 128x96); outside pixels stay byte-identical
    // apart from tiny tile AA/dither changes (<=4), so a broken/black viewport
    // still fails loudly.
    let outsideDiff = 0, insideDiff = 0, outsideSig = 0, maxSmall = 0;
    if (goodShot2 && afterBrokenShot && goodShot2.bytes.length === afterBrokenShot.bytes.length) {
      for (let i = 0; i < goodShot2.bytes.length; i += 4) {
        let d = 0;
        for (let ch = 0; ch < 3; ch++) d = Math.max(d, Math.abs(goodShot2.bytes[i + ch] - afterBrokenShot.bytes[i + ch]));
        if (d === 0) continue;
        const pi = i / 4, px = pi % goodShot2.w, py = (pi / goodShot2.w) | 0;
        if (px >= 55 && px <= 100 && py >= 15 && py <= 50) insideDiff++;
        else {
          outsideDiff++;
          if (d > 4) outsideSig++;
          if (d <= 4 && d > maxSmall) maxSmall = d;
        }
      }
    }
    ok("viewport still renders the last good frame after broken shader (not black; FSM box region excluded)",
      outsideSig === 0 && nonBlank(afterBrokenShot),
      `outsideDiff=${outsideDiff} outsideSig=${outsideSig} maxSmallOutside=${maxSmall} boxDiff=${insideDiff} pixelDiff=${pixelDiff(goodShot2, afterBrokenShot)} viewport=${afterBrokenShot ? afterBrokenShot.w + "x" + afterBrokenShot.h : "null"} lastGoodHash=${goodRes.status.liveWgslHash}`);
  }
  console.log(`machine load after all checks: ${machineLoad()}`);
  if (sabotage && !sabotageLanded) console.log("SABOTAGE dev-reload missed");
} catch (e) {
  fail++;
  console.log(`FAIL: harness exception — ${e && e.stack ? e.stack : e}`);
} finally {
  try { proc.kill("SIGTERM"); } catch (_e) {}
}
console.log(`DEV_RELOAD_GATE pass=${pass} fail=${fail} sabotage=${sabotage ? (sabotageLanded ? "landed" : "missed") : "off"}`);
process.exit(fail === 0 ? 0 : 1);
