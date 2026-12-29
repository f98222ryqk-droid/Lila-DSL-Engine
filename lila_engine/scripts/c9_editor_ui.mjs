// scripts/c9_editor_ui.mjs — C9 editor UI Playwright harness.
//
// Drives the real web/editor.html headless in two Chromium launches:
//   1. default launch (no WebGPU flags): no real adapter -> WebGPU selection
//      must stay on WebGL2 with the adapter reason shown;
//   2. C5 flags (SwiftShader Vulkan): real adapter -> WebGPU selection works,
//      persists across reload, and the C5 gate suite + single gate path still
//      pass inside the same harness run.
// It also runs the same deterministic click sequence twice and checks the
// exact state hashes, checks the new project/build/preview panels, and fails
// on any pageerror or console error.
//
// Usage:
//   node scripts/c9_editor_ui.mjs --wasm <lila.wasm> --cart <web_probe.libyte>
//        --project <c9_project.lila> --out <dir> --web <web dir>
// Env: LILA_PLAYWRIGHT_DIR.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const ROOT = path.resolve(new URL("..", import.meta.url).pathname);

function arg(name, dflt) {
  const i = process.argv.indexOf("--" + name);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : dflt;
}
const WASM = path.resolve(arg("wasm", ""));
const CART = path.resolve(arg("cart", ""));
const PROJECT = path.resolve(arg("project", ""));
const OUT = path.resolve(arg("out", ""));
const WEB = path.resolve(arg("web", path.join(ROOT, "web")));
const PAGE_TIMEOUT = +arg("timeout", process.env.C9_PAGE_TIMEOUT || "60000");
if (!arg("wasm", "") || !arg("cart", "") || !arg("project", "") || !arg("out", "")) {
  console.error("usage: node scripts/c9_editor_ui.mjs --wasm <wasm> --cart <cart> --project <lila> --out <dir> [--web <dir>]");
  process.exit(2);
}
for (const f of [WASM, CART, PROJECT]) {
  if (!fs.existsSync(f)) { console.error("c9_editor_ui: missing input " + f); process.exit(2); }
}
fs.mkdirSync(OUT, { recursive: true });

const pwDirs = [
  process.env.LILA_PLAYWRIGHT_DIR,
  ...(process.env.NODE_PATH || "").split(path.delimiter),
  path.join(ROOT, "build", "playwright"),
].filter(Boolean);
let chromium = null;
for (const d of pwDirs) {
  for (const cand of [path.join(d, "node_modules", "playwright"), path.join(d, "playwright"), d]) {
    try { ({ chromium } = require(cand)); break; } catch (_) {}
  }
  if (chromium) break;
}
if (!chromium) {
  console.error("c9_editor_ui: cannot load Playwright (set LILA_PLAYWRIGHT_DIR)");
  process.exit(2);
}

const MIME = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm", ".libyte": "application/octet-stream",
  ".json": "application/json", ".png": "image/png",
};
const srv = http.createServer((req, res) => {
  const p = decodeURIComponent(req.url.split("?")[0]);
  if (p === "/lila.wasm") {
    res.writeHead(200, { "Content-Type": "application/wasm", "Cache-Control": "no-store" });
    return fs.createReadStream(WASM).pipe(res);
  }
  if (p === "/gate/web_probe.libyte") {
    res.writeHead(200, { "Content-Type": "application/octet-stream", "Cache-Control": "no-store" });
    return fs.createReadStream(CART).pipe(res);
  }
  if (p === "/favicon.ico") { res.writeHead(204); return res.end(); }
  const fp = path.join(WEB, p === "/" ? "index.html" : p);
  if (!fp.startsWith(WEB + path.sep) || !fs.existsSync(fp) || fs.statSync(fp).isDirectory()) {
    res.writeHead(404); return res.end();
  }
  res.writeHead(200, { "Content-Type": MIME[path.extname(fp)] || "application/octet-stream", "Cache-Control": "no-store" });
  fs.createReadStream(fp).pipe(res);
});

let passed = 0, failed = 0;
const failures = [];
const T0 = Date.now();
const stamp = (m) => console.log(`C9TIME ${String(Date.now() - T0).padStart(6)} ms  ${m}`);
function check(ok, msg) {
  if (ok) { passed++; console.log("PASS: " + msg); }
  else { failed++; failures.push(msg); console.log("FAIL: " + msg); }
}
function eq(got, want, msg) {
  check(got === want, `${msg} (got ${JSON.stringify(got)}, want ${JSON.stringify(want)})`);
}
function has(text, sub, msg) {
  check(typeof text === "string" && text.includes(sub), `${msg} (got ${JSON.stringify(text)})`);
}

// Pinned deterministic state hashes for the C9 click sequence (measured on
// the clean run; see docs/EDITOR_UI_C9.md). Empty string means "print only"
// during first measurement; final gate pins all four.
const EXPECT = {
  f0: "0x8c4b939a4bf93871",
  f5: "0x8ab5c1f084f7f5d7",
  f8: "0x9efc8d1312ff3970",
  f10: "0xafec6041838e4f4",
};
const C5_EXPECT = {
  A_f1: ["b23ded943cf165d7", "61fd14c23545d256", "698aedff78f4af0a", 1],
  B_f1: ["cd54e60f5f93e2ee", "b0fbe21e1252dc7b", "698aedff78f4af0a", 1],
  C_f1: ["2c65970ab6a8a63e", "2c65970ab6a8a63e", "698aedff78f4af0a", 0],
  E_f1: ["8006df079bb3d641", "8006df079bb3d641", "698aedff78f4af0a", 0],
  F_f1: ["d1e1f614b57a0097", "d1e1f614b57a0097", "698aedff78f4af0a", 0],
  A_f4: ["c7170c8802cdb717", "a4daab818ed14b16", "ca29596d57d13757", 1],
  E_f4: ["3be4063c65657195", "3be4063c65657195", "ca29596d57d13757", 0],
};

async function openEditor(context, base, onErr) {
  const page = await context.newPage();
  const errs = { page: [], console: [] };
  page.on("pageerror", (e) => errs.page.push(String(e && e.message ? e.message : e)));
  page.on("console", (m) => { if (m.type() === "error") errs.console.push(m.text()); });
  await page.goto(base + "/editor.html", { waitUntil: "load", timeout: 20000 });
  await page.waitForFunction(
    () => window.__lilaC9 && window.__lilaC9.state.ready && window.__lilaC9.state.booted,
    null, { timeout: PAGE_TIMEOUT });
  await ensurePaused(page);
  if (onErr) onErr.push(errs);
  return { page, errs };
}
async function ensurePaused(page) {
  const s = await getState(page);
  if (!s.paused) await page.click("#pause");
  await page.waitForFunction(() => window.__lilaC9.state.paused === true, null, { timeout: 10000 });
}
const getState = (page) => page.evaluate(() => window.__lilaC9.state);
const getDom = (page) => page.evaluate(() => {
  const sel = document.getElementById("backend");
  const rs = document.getElementById("backendreason");
  return {
    selValue: sel ? sel.value : null,
    selActual: sel ? sel.dataset.actual : null,
    selAvailable: sel ? sel.dataset.available : null,
    reason: rs ? rs.textContent : null,
    reasonActual: rs ? rs.dataset.actual : null,
    reasonRequested: rs ? rs.dataset.requested : null,
    reasonAvailable: rs ? rs.dataset.available : null,
    bodyBackend: document.body.dataset.c9Backend,
    bodyRequested: document.body.dataset.c9Requested,
    saved: localStorage.getItem("lila_backend_c9"),
    tabs: Array.from(document.querySelectorAll("#tabs button")).map((b) => b.dataset.tab),
    screenGLHidden: document.getElementById("screenGL").classList.contains("hidden"),
    screenHidden: document.getElementById("screen").classList.contains("hidden"),
    pvFrame: (document.getElementById("c9pvframe") || {}).textContent || null,
    pvHash: (document.getElementById("c9pvhash") || {}).textContent || null,
    pvBackend: (document.getElementById("c9pvbackend") || {}).textContent || null,
    pvStream: (document.getElementById("c9pvstream") || {}).textContent || null,
    pvReason: (document.getElementById("c9pvreason") || {}).textContent || null,
    pvCanvas: (() => {
      const c = document.getElementById("c9pvcanvas");
      if (!c) return null;
      try {
        const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
        let nonZero = 0, bright = 0;
        for (let i = 0; i < d.length; i += 4) {
          if (d[i] || d[i + 1] || d[i + 2] || d[i + 3]) nonZero++;
          if (d[i] + d[i + 1] + d[i + 2] > 30 && d[i + 3] > 0) bright++;
        }
        return { w: c.width, h: c.height, nonZero, bright };
      } catch (e) { return { w: c.width, h: c.height, error: String(e) }; }
    })(),
    pName: (document.getElementById("c9pname") || {}).textContent || null,
    pSrc: (document.getElementById("c9psrc") || {}).textContent || null,
    pCart: (document.getElementById("c9pcart") || {}).textContent || null,
    pBuilds: (document.getElementById("c9pbuilds") || {}).textContent || null,
    pRuns: (document.getElementById("c9pruns") || {}).textContent || null,
    pState: (document.getElementById("c9pstate") || {}).textContent || null,
    pBackend: (document.getElementById("c9pbackend") || {}).textContent || null,
    pReason: (document.getElementById("c9pbackendreason") || {}).textContent || null,
  };
});
async function shot(page, name) {
  const f = path.join(OUT, name);
  await page.screenshot({ path: f, fullPage: false });
  check(fs.existsSync(f) && fs.statSync(f).size > 4000, `screenshot ${name} written (${fs.existsSync(f) ? fs.statSync(f).size : 0} bytes)`);
}
function checkErr(errs, label) {
  eq(errs.page.length, 0, `${label}: no pageerror (${JSON.stringify(errs.page)})`);
  eq(errs.console.length, 0, `${label}: no console errors (${JSON.stringify(errs.console)})`);
}

// Deterministic click sequence: project open -> pause -> build-only -> run ->
// pause -> preview tab -> reset -> 5 preview steps -> 3 topbar steps.
async function clickSequence(page, projectPath) {
  const pre = await getState(page);
  await page.click('#tabs button[data-tab="project"]');
  await page.waitForSelector("#c9ptable");
  await ensurePaused(page);
  await page.setInputFiles("#file", projectPath);
  await page.waitForFunction(
    (a) => window.__lilaC9.state.projectName === a.name && window.__lilaC9.state.buildCount > a.bc && window.__lilaC9.state.lastBuildOk,
    { name: path.basename(projectPath), bc: pre.buildCount }, { timeout: 30000 });
  // cold open starts running again; pause, then build-only must not change state
  await ensurePaused(page);
  const beforeBuild = await getState(page);
  const beforeBuildDom = await getDom(page);
  check(beforeBuild.projectName === path.basename(projectPath), "project open: panel name is the opened file");
  check(beforeBuild.projectOpenCount === 1, "project open: open counter is 1");
  check(beforeBuildDom.pName === path.basename(projectPath), "project panel shows project name");
  check(+beforeBuildDom.pSrc > 0 && beforeBuildDom.pSrc === String(beforeBuild.projectBytes), "project panel shows source bytes");
  await page.click("#c9pbuild");
  await page.waitForFunction(
    (bc) => window.__lilaC9.state.buildCount > bc && window.__lilaC9.state.lastBuildOk,
    beforeBuild.buildCount, { timeout: 20000 });
  const afterBuild = await getState(page);
  eq(afterBuild.buildCount, beforeBuild.buildCount + 1, "build-only increments build counter");
  eq(afterBuild.runCount, 0, "build-only leaves run counter at 0");
  eq(afterBuild.frame, beforeBuild.frame, "build-only does not advance the frame");
  eq(afterBuild.hash, beforeBuild.hash, "build-only does not change the state hash");
  const afterBuildDom = await getDom(page);
  check(afterBuildDom.pBuilds === String(afterBuild.buildCount) && afterBuildDom.pState === "ok", "project panel updates builds and last build ok");
  await shot(page, "shot_project_panel.png");
  await page.click("#c9prun");
  await page.waitForFunction(
    (bc) => window.__lilaC9.state.buildCount > bc, afterBuild.buildCount, { timeout: 20000 });
  await page.waitForFunction(() => window.__lilaC9.state.runCount === 1, null, { timeout: 10000 });
  await ensurePaused(page);
  await page.click('#tabs button[data-tab="preview"]');
  await page.waitForSelector("#c9pvcanvas");
  await page.click("#c9pvreset");
  await page.waitForFunction(() => window.__lilaC9.state.frame === 0, null, { timeout: 10000 });
  const f0 = await getState(page);
  for (let i = 1; i <= 5; i++) {
    await page.click("#c9pvstep");
    await page.waitForFunction((n) => window.__lilaC9.state.frame === n, i, { timeout: 10000 });
  }
  const f5 = await getState(page);
  for (let i = 6; i <= 8; i++) {
    await page.click("#step");
    await page.waitForFunction((n) => window.__lilaC9.state.frame === n, i, { timeout: 10000 });
  }
  const f8 = await getState(page);
  return { f0, f5, f8, afterBuild };
}

async function selectWebGPU(page, wantBackend, timeout = 12000) {
  await page.selectOption("#backend", "webgpu");
  try {
    await page.waitForFunction((want) => {
      const s = window.__lilaC9.state;
      return s.requested === "webgpu" && s.backend === want;
    }, wantBackend, { timeout });
    if (wantBackend === "webgpu") {
      await page.waitForFunction(() => window.__lilaC9.state.gpuError === "" && window.__lilaC9.state.gpuPresent >= 1,
        null, { timeout });
    }
    return true;
  } catch (_e) {
    console.log(`NOTE: selectWebGPU(${wantBackend}) wait ended without the expected state; checks below report what actually happened`);
    return false;
  }
}

srv.listen(0, "127.0.0.1", async () => {
  const port = srv.address().port;
  const base = `http://127.0.0.1:${port}`;
  const allErrs = [];
  const browsers = [];
  try {
    // ---------------- no-adapter launch (default Chromium flags) -----------
    const noAdBrowser = await chromium.launch({ headless: true, args: ["--no-sandbox"] });
    browsers.push(noAdBrowser);
    const noAdCtx = await noAdBrowser.newContext({ viewport: { width: 1440, height: 900 } });
    const { page: np } = await openEditor(noAdCtx, base, allErrs);
    let st = await getState(np);
    let dom = await getDom(np);
    eq(st.adapter, "absent", "no-adapter: default launch has no real WebGPU adapter");
    check(st.adapterReason.includes("requestAdapter() returned null") || st.adapterReason.includes("navigator.gpu is not available"),
      `no-adapter: adapter reason is explicit (${st.adapterReason})`);
    eq(st.backend, "webgl2", "no-adapter: backend starts WebGL2");
    eq(st.requested, "webgl2", "no-adapter: requested starts WebGL2");
    has(st.reason, "WebGL2 active (default)", "no-adapter: default reason says WebGL2 active");
    has(st.reason, "WebGPU unavailable", "no-adapter: default reason says WebGPU unavailable");
    eq(dom.selValue, "webgl2", "no-adapter: selector shows WebGL2");
    eq(dom.selActual, "webgl2", "no-adapter: selector data-actual is webgl2");
    eq(dom.selAvailable, "0", "no-adapter: selector data-available is 0");
    eq(dom.reasonAvailable, "0", "no-adapter: reason data-available is 0");
    check(dom.reason && dom.reason === st.reason, "no-adapter: reason text is visible and matches state");
    check(["project", "preview", "watch", "ents", "pools", "sprites", "pak"].every((t) => dom.tabs.includes(t)),
      `no-adapter: all panels exist in tab bar (${JSON.stringify(dom.tabs)})`);

    // project panel exists with real values; preview panel exists and shows frame 0/hash
    await np.click('#tabs button[data-tab="project"]');
    await np.waitForSelector("#c9ptable");
    dom = await getDom(np);
    check(dom.pName && dom.pName.length > 0, `project panel renders name (${dom.pName})`);
    check(+dom.pSrc > 0 && +dom.pCart > 0 && dom.pBuilds === "1" && dom.pState === "ok",
      `project panel renders build facts (src=${dom.pSrc} cart=${dom.pCart} builds=${dom.pBuilds} state=${dom.pState})`);
    await np.click('#tabs button[data-tab="preview"]');
    await np.waitForSelector("#c9pvcanvas");
    await ensurePaused(np);
    await np.click("#c9pvreset");
    await np.waitForFunction(() => window.__lilaC9.state.frame === 0, null, { timeout: 10000 });
    dom = await getDom(np);
    check(dom.pvFrame === "-" || dom.pvFrame === "0", `preview panel renders a frame value (${dom.pvFrame})`);
    check(dom.pvHash && dom.pvHash.startsWith("0x") && dom.pvBackend === "webgl2" && /^\d+$/.test(String(dom.pvStream)),
      `preview panel renders hash/backend/stream (${dom.pvHash}, ${dom.pvBackend}, ${dom.pvStream})`);
    check(dom.pvCanvas && dom.pvCanvas.w === 160 && dom.pvCanvas.h === 120 && !dom.pvCanvas.error && dom.pvCanvas.bright > 20,
      `preview canvas exists and holds a drawn frame (${JSON.stringify(dom.pvCanvas)})`);

    // WebGPU requested with no adapter: must remain WebGL2, reason shown, persisted honestly
    await selectWebGPU(np, "webgl2");
    st = await getState(np);
    dom = await getDom(np);
    eq(st.backend, "webgl2", "no-adapter: selecting WebGPU keeps actual backend WebGL2");
    eq(st.requested, "webgpu", "no-adapter: requested preference is WebGPU");
    eq(st.gpuPresent, 0, "no-adapter: no WebGPU frame is presented");
    has(st.reason, "WebGL2 active (fallback)", "no-adapter: fallback reason names active backend");
    has(st.reason, "WebGPU requested but unavailable", "no-adapter: fallback reason says WebGPU unavailable");
    has(st.reason, st.adapterReason, "no-adapter: fallback reason quotes the real adapter reason");
    has(st.reason, "remains WebGL2", "no-adapter: fallback reason is honest about what did not change");
    eq(dom.selValue, "webgpu", "no-adapter: selector keeps requested WebGPU visible");
    eq(dom.selActual, "webgl2", "no-adapter: selector data-actual remains webgl2");
    eq(dom.bodyBackend, "webgl2", "no-adapter: body data backend remains webgl2");
    eq(dom.saved, "webgpu", "no-adapter: requested WebGPU preference persisted");
    check(dom.reason && dom.reason === st.reason, "no-adapter: fallback reason is visible in UI");
    has(dom.pvReason || "", "WebGPU requested but unavailable", "no-adapter: preview panel echoes the reason");
    await shot(np, "shot_no_adapter.png");
    await np.reload({ waitUntil: "load", timeout: 20000 });
    await np.waitForFunction(() => window.__lilaC9 && window.__lilaC9.state.ready && window.__lilaC9.state.booted,
      null, { timeout: PAGE_TIMEOUT });
    await ensurePaused(np);
    st = await getState(np);
    dom = await getDom(np);
    eq(st.requested, "webgpu", "no-adapter reload: saved WebGPU preference restored");
    eq(st.backend, "webgl2", "no-adapter reload: fallback keeps actual WebGL2");
    eq(dom.selValue, "webgpu", "no-adapter reload: selector shows saved WebGPU");
    eq(dom.selActual, "webgl2", "no-adapter reload: data-actual is webgl2");
    has(st.reason, "saved WebGPU unavailable", "no-adapter reload: reason explains saved preference is unavailable");
    has(st.reason, "remains WebGL2", "no-adapter reload: reason says backend unchanged");
    eq(dom.saved, "webgpu", "no-adapter reload: localStorage still webgpu");
    // selecting WebGL2 clears the fallback and is honest about the change
    await np.selectOption("#backend", "webgl2");
    await np.waitForFunction(() => window.__lilaC9.state.requested === "webgl2" && window.__lilaC9.state.backend === "webgl2",
      null, { timeout: 10000 });
    st = await getState(np);
    dom = await getDom(np);
    has(st.reason, "changed from WebGPU to WebGL2", "no-adapter: selecting WebGL2 reports the change honestly");
    eq(dom.saved, "webgl2", "no-adapter: selecting WebGL2 persists webgl2");
    checkErr(allErrs[0], "no-adapter editor");
    await noAdCtx.close();

    stamp("no-adapter leg done");
    // ---------------- adapter launch (C5 WebGPU flags) --------------------
    const adBrowser = await chromium.launch({
      headless: true,
      args: [
        "--no-sandbox", "--enable-unsafe-webgpu", "--use-angle=swiftshader",
        "--enable-features=Vulkan", "--enable-unsafe-swiftshader",
      ],
    });
    browsers.push(adBrowser);

    // run 1: full sequence + WebGPU + persistence
    const ctx1 = await adBrowser.newContext({ viewport: { width: 1440, height: 900 } });
    const { page: p1 } = await openEditor(ctx1, base, allErrs);
    let s1 = await getState(p1);
    let d1 = await getDom(p1);
    eq(s1.adapter, "present", "adapter: C5 flags expose a real WebGPU adapter");
    check(s1.adapterInfo && !!s1.adapterInfo.vendor && !!s1.adapterInfo.architecture,
      `adapter: reports vendor/architecture (${JSON.stringify(s1.adapterInfo)})`);
    eq(s1.backend, "webgl2", "adapter: normal boot stays WebGL2 by default");
    eq(s1.requested, "webgl2", "adapter: default requested preference is WebGL2");
    has(s1.reason, "WebGL2 active (default)", "adapter: default reason says WebGL2 active");
    has(s1.reason, "WebGPU available", "adapter: default reason says WebGPU available");
    eq(d1.selValue, "webgl2", "adapter: selector defaults to WebGL2");
    eq(d1.selActual, "webgl2", "adapter: selector data-actual defaults to webgl2");
    eq(d1.selAvailable, "1", "adapter: selector data-available is 1");
    check(d1.screenHidden === true && d1.screenGLHidden === false, "adapter: WebGL2 stage canvas is the visible stage");

    // panel existence check on adapter page too
    check(["project", "preview", "watch", "ents", "pools", "sprites", "pak"].every((t) => d1.tabs.includes(t)),
      `adapter: all panels exist in tab bar (${JSON.stringify(d1.tabs)})`);
    await p1.click('#tabs button[data-tab="project"]');
    await p1.waitForSelector("#c9ptable");
    const r1 = await clickSequence(p1, PROJECT);
    d1 = await getDom(p1);
    eq(d1.pvFrame, "8", "adapter run1: preview panel frame is 8 after sequence");
    eq(d1.pvHash, r1.f8.hash, "adapter run1: preview panel hash matches state hash");
    eq(d1.pvBackend, "webgl2", "adapter run1: preview panel backend is webgl2");
    check(+d1.pvStream > 0, `adapter run1: preview panel shows stream verts (${d1.pvStream})`);
    check(d1.pvCanvas && d1.pvCanvas.w === 160 && d1.pvCanvas.h === 120 && d1.pvCanvas.bright > 100,
      `adapter run1: preview canvas has drawn pixels (${JSON.stringify(d1.pvCanvas)})`);
    for (const [k, v] of Object.entries({ f0: r1.f0.hash, f5: r1.f5.hash, f8: r1.f8.hash })) {
      console.log(`C9HASH run1 ${k}=${v}`);
      if (EXPECT[k]) eq(v, EXPECT[k], `adapter run1: pinned state hash ${k}`);
    }
    eq(r1.f5.frame, 5, "adapter run1: preview steps advanced to frame 5");
    eq(r1.f8.frame, 8, "adapter run1: topbar steps advanced to frame 8");
    eq(r1.f8.runCount, 1, "adapter run1: project run counter is 1");
    await shot(p1, "shot_preview_panel.png");

    // WebGPU switch: actual backend changes, state hash does NOT change
    const beforeGpu = await getState(p1);
    await selectWebGPU(p1, "webgpu");
    const afterGpu = await getState(p1);
    d1 = await getDom(p1);
    eq(afterGpu.backend, "webgpu", "adapter: selecting WebGPU switches the real backend");
    eq(afterGpu.requested, "webgpu", "adapter: requested preference is WebGPU");
    check(afterGpu.gpuPresent >= 1 && afterGpu.gpuError === "", `adapter: WebGPU presented real frames (${afterGpu.gpuPresent}, err=${afterGpu.gpuError})`);
    has(afterGpu.reason, "WebGPU active (selected)", "adapter: switch reason says WebGPU active");
    has(afterGpu.reason, "changed from WebGL2 to WebGPU", "adapter: switch reason reports the change");
    eq(d1.selValue, "webgpu", "adapter: selector shows WebGPU");
    eq(d1.selActual, "webgpu", "adapter: selector data-actual is webgpu");
    eq(d1.bodyBackend, "webgpu", "adapter: body data backend is webgpu");
    eq(d1.saved, "webgpu", "adapter: selection persisted to localStorage");
    eq(afterGpu.frame, beforeGpu.frame, "adapter: backend switch does not change frame");
    eq(afterGpu.hash, beforeGpu.hash, "adapter: backend switch does not change state hash");
    eq(d1.screenHidden, false, "adapter: WebGPU draws on the visible stage canvas");
    eq(d1.screenGLHidden, true, "adapter: WebGL2 stage is hidden while WebGPU is active");
    // step 2 frames on WebGPU: state hash deterministic and same as WebGL2
    for (let i = 9; i <= 10; i++) {
      await p1.click("#c9pvstep");
      await p1.waitForFunction((n) => window.__lilaC9.state.frame === n, i, { timeout: 10000 });
    }
    await p1.waitForFunction((n) => window.__lilaC9.state.gpuPresent > n, beforeGpu.gpuPresent,
      { timeout: 20000 }).catch(() => {});
    const f10 = await getState(p1);
    d1 = await getDom(p1);
    eq(f10.frame, 10, "adapter run1: frame 10 after two WebGPU steps");
    console.log(`C9HASH run1 f10=${f10.hash}`);
    if (EXPECT.f10) eq(f10.hash, EXPECT.f10, "adapter run1: pinned state hash f10");
    eq(d1.pvFrame, "10", "adapter run1: preview panel frame is 10");
    eq(d1.pvHash, f10.hash, "adapter run1: preview panel hash matches state hash on WebGPU");
    eq(d1.pvBackend, "webgpu", "adapter run1: preview panel backend is webgpu");
    await shot(p1, "shot_webgpu_selected.png");
    checkErr(allErrs[allErrs.length - 1], "adapter editor run1");

    // persistence: reload restores saved WebGPU with a real GPU present path
    await p1.reload({ waitUntil: "load", timeout: 20000 });
    await p1.waitForFunction(() => window.__lilaC9 && window.__lilaC9.state.ready && window.__lilaC9.state.booted,
      null, { timeout: PAGE_TIMEOUT });
    await ensurePaused(p1);
    await p1.waitForFunction(() => window.__lilaC9.state.backend === "webgpu" && window.__lilaC9.state.gpuPresent >= 1,
      null, { timeout: 30000 });
    let rp = await getState(p1);
    let rd = await getDom(p1);
    eq(rp.requested, "webgpu", "adapter reload: saved WebGPU preference restored");
    eq(rp.backend, "webgpu", "adapter reload: actual backend is WebGPU");
    eq(rd.selValue, "webgpu", "adapter reload: selector shows WebGPU");
    eq(rd.selActual, "webgpu", "adapter reload: selector data-actual is webgpu");
    has(rp.reason, "WebGPU active (restored saved selection)", "adapter reload: reason reports restored WebGPU selection");
    has(rp.reason, "previous default was WebGL2", "adapter reload: reason is honest about the old default");
    eq(rd.saved, "webgpu", "adapter reload: localStorage stays webgpu");
    // switch back to WebGL2 and verify persistence
    await p1.selectOption("#backend", "webgl2");
    await p1.waitForFunction(() => window.__lilaC9.state.requested === "webgl2" && window.__lilaC9.state.backend === "webgl2",
      null, { timeout: 10000 });
    rp = await getState(p1);
    rd = await getDom(p1);
    has(rp.reason, "changed from WebGPU to WebGL2", "adapter: switching back to WebGL2 reports the change");
    eq(rd.saved, "webgl2", "adapter: WebGL2 selection persisted");
    eq(rd.screenGLHidden, false, "adapter: WebGL2 stage canvas is visible again");
    await p1.reload({ waitUntil: "load", timeout: 20000 });
    await p1.waitForFunction(() => window.__lilaC9 && window.__lilaC9.state.ready && window.__lilaC9.state.booted,
      null, { timeout: PAGE_TIMEOUT });
    await ensurePaused(p1);
    rp = await getState(p1);
    eq(rp.requested, "webgl2", "adapter reload: persisted WebGL2 restored");
    eq(rp.backend, "webgl2", "adapter reload: backend is WebGL2");
    has(rp.reason, "WebGL2 active (default)", "adapter reload: WebGL2 default reason restored");
    checkErr(allErrs[allErrs.length - 1], "adapter editor run1 reloads");
    await ctx1.close();

    stamp("adapter run1 + persistence done");
    // run 2: same click sequence on a fresh context must give exact same hashes
    const ctx2 = await adBrowser.newContext({ viewport: { width: 1440, height: 900 } });
    const { page: p2 } = await openEditor(ctx2, base, allErrs);
    const r2 = await clickSequence(p2, PROJECT);
    await selectWebGPU(p2, "webgpu");
    const f8b = await getState(p2);
    for (let i = 9; i <= 10; i++) {
      await p2.click("#c9pvstep");
      await p2.waitForFunction((n) => window.__lilaC9.state.frame === n, i, { timeout: 10000 });
    }
    const f10b = await getState(p2);
    for (const [k, v] of Object.entries({ f0: r2.f0.hash, f5: r2.f5.hash, f8: r2.f8.hash, f10: f10b.hash })) {
      console.log(`C9HASH run2 ${k}=${v}`);
    }
    eq(r2.f0.hash, r1.f0.hash, "determinism: run2 frame 0 hash equals run1");
    eq(r2.f5.hash, r1.f5.hash, "determinism: run2 frame 5 hash equals run1");
    eq(r2.f8.hash, r1.f8.hash, "determinism: run2 frame 8 hash equals run1");
    eq(f8b.hash, r2.f8.hash, "determinism: WebGPU switch leaves frame 8 hash unchanged");
    eq(f10b.hash, f10.hash, "determinism: run2 frame 10 hash equals run1 on WebGPU");
    if (EXPECT.f0) eq(r2.f0.hash, EXPECT.f0, "determinism: pinned frame 0 hash");
    if (EXPECT.f5) eq(r2.f5.hash, EXPECT.f5, "determinism: pinned frame 5 hash");
    if (EXPECT.f8) eq(r2.f8.hash, EXPECT.f8, "determinism: pinned frame 8 hash");
    if (EXPECT.f10) eq(f10b.hash, EXPECT.f10, "determinism: pinned frame 10 hash");
    checkErr(allErrs[allErrs.length - 1], "adapter editor run2");
    await ctx2.close();

    stamp("adapter run2 done");
    // ---------------- C5 gate inside the same harness run ------------------
    const c5ctx = await adBrowser.newContext({ viewport: { width: 1440, height: 900 } });
    const c5page = await c5ctx.newPage();
    const c5errs = { page: [], console: [] };
    c5page.on("pageerror", (e) => c5errs.page.push(String(e && e.message ? e.message : e)));
    c5page.on("console", (m) => { if (m.type() === "error") c5errs.console.push(m.text()); });
    await c5page.goto(base + "/editor.html?gate=web_probe&c5=1&suite=1&minstream=300&tol=1",
      { waitUntil: "load", timeout: 20000 });
    await c5page.waitForFunction(() => document.title === "GATE_DONE", null, { timeout: PAGE_TIMEOUT });
    const txt = await c5page.evaluate(() => document.getElementById("gateout").textContent || "");
    const m = txt.match(/GATEJSON(\{.*\})/s);
    check(!!m, "C5 suite: page produced GATEJSON");
    let j = {};
    try { j = m ? JSON.parse(m[1]) : {}; } catch (e) { console.log("C5 parse error: " + e); }
    eq(j.fail, 0, `C5 suite: overall fail=0 (error=${j.error || "none"})`);
    check(!j.error, `C5 suite: no error (${j.error || "none"})`);
    check(j.adapter && !!j.adapter.vendor && !!j.adapter.architecture,
      `C5 suite: real adapter vendor/arch (${JSON.stringify(j.adapter)})`);
    const res = {};
    for (const r of (j.results || [])) res[r.config] = r;
    eq(Object.keys(res).sort().join(","), Object.keys(C5_EXPECT).sort().join(","),
      "C5 suite: all 7 pinned configs present");
    for (const [cfg, [egh, egp, est, emd]] of Object.entries(C5_EXPECT)) {
      const r = res[cfg] || {};
      check(r.glPixelHash === egh && r.gpuPixelHash === egp && r.hash === est &&
        r.fail === 0 && r.diffCount === 0 && r.parityPixels === true &&
        r.tol === 1 && r.maxDiff === emd && r.knobs !== undefined && (r.frame === 1 || r.frame === 4),
        `C5 suite ${cfg}: frame=${r.frame} knobs=${r.knobs} GL=${r.glPixelHash} GPU=${r.gpuPixelHash} state=${r.hash} maxDiff=${r.maxDiff} diffCount=${r.diffCount}`);
    }
    checkErr(c5errs, "C5 suite gate page");
    await c5page.close();
    await c5ctx.close();

    stamp("C5 suite done");
    // C5 single-gate path also pinned (A_f1, frame 1, knobs 0)
    const sctx = await adBrowser.newContext({ viewport: { width: 1440, height: 900 } });
    const spage = await sctx.newPage();
    const serrs = { page: [], console: [] };
    spage.on("pageerror", (e) => serrs.page.push(String(e && e.message ? e.message : e)));
    spage.on("console", (m) => { if (m.type() === "error") serrs.console.push(m.text()); });
    await spage.goto(base + "/editor.html?gate=web_probe&c5=1&cfg=A_f1&frame=1&knobs=0&minstream=300&tol=1",
      { waitUntil: "load", timeout: 20000 });
    await spage.waitForFunction(() => document.title === "GATE_DONE", null, { timeout: PAGE_TIMEOUT });
    const stxt = await spage.evaluate(() => document.getElementById("gateout").textContent || "");
    const sm = stxt.match(/GATEJSON(\{.*\})/s);
    check(!!sm, "C5 single gate: page produced GATEJSON");
    let sj = {};
    try { sj = sm ? JSON.parse(sm[1]) : {}; } catch (e) { console.log("C5 single parse error: " + e); }
    eq(sj.fail, 0, `C5 single gate: fail=0 (error=${sj.error || "none"})`);
    eq(sj.glPixelHash, C5_EXPECT.A_f1[0], "C5 single gate: GL pixel hash pinned");
    eq(sj.gpuPixelHash, C5_EXPECT.A_f1[1], "C5 single gate: GPU pixel hash pinned");
    eq(sj.hash, C5_EXPECT.A_f1[2], "C5 single gate: state hash pinned");
    eq(sj.maxDiff, C5_EXPECT.A_f1[3], "C5 single gate: maxDiff pinned");
    eq(sj.diffCount, 0, "C5 single gate: diffCount 0");
    checkErr(serrs, "C5 single gate page");
    await spage.close();
    await sctx.close();
    stamp("C5 single gate done");
  } catch (e) {
    failed++;
    const msg = String(e && e.stack ? e.stack : e).split("\n").slice(0, 4).join(" | ");
    failures.push("harness exception: " + msg);
    console.log("FAIL: harness exception: " + msg);
  } finally {
    for (const b of browsers) await b.close().catch(() => {});
    srv.close();
  }
  console.log(`C9 RESULT: ${passed} passed, ${failed} failed`);
  if (failed) console.log("C9 FAILURES: " + JSON.stringify(failures.slice(0, 10)));
  process.exit(failed === 0 ? 0 : 1);
});
