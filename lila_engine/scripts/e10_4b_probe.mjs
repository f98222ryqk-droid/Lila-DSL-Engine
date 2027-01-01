// e10_4b_probe.mjs — E10.4b live-page probe: default vs ?fastmath=1 on both
// Turbo Rush routes (js_cart_ssa.html and js_cart.html).
//
// Proves the host switch, records state hashes and WebGL pixels for a fixed
// 60 Hz input script, and (on the fast run) reports the exact per-kernel ULP
// worst case over the math calls the cart actually executed.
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
const TICKS = Number(arg("ticks", "360"));
const OUT = arg("out", "");
const ROUTE_ARG = arg("route", "all");
const DIAG_ONLY = process.argv.includes("--diag-only");
const CAPTURE_TICKS = String(arg("capture-ticks", "")).split(",").map((x) => Number(x)).filter((x) => Number.isFinite(x) && x > 0);
const HASH_EVERY = Math.max(1, Number(arg("hash-every", "10")) || 10);
let chromium = null;
for (const d of [process.env.LILA_PLAYWRIGHT_DIR, ...(process.env.NODE_PATH || "").split(path.delimiter), path.join(ROOT, "build/playwright/node_modules"), "playwright"].filter(Boolean)) {
  try { ({ chromium } = require(d === "playwright" ? d : path.join(d, "playwright"))); break; } catch (_) {}
}
if (!chromium) { console.error("e10_4b_probe: cannot load playwright"); process.exit(2); }

// r4_quiz-style input script: Enter starts at tick 0; steer taps, boost
// windows, pause/resume, quiz at 678 and an answer tap at 702 when T >= 900.
function buildMasks(T) {
  const masks = new Array(T).fill(0);
  const add = (a, b, bit) => { for (let t = Math.max(0, a); t < Math.min(T, b); t++) masks[t] |= bit; };
  for (let i = 0; i < Math.ceil(T / 30); i++) add(12 + i * 30, 18 + i * 30, i % 2 === 0 ? 1 : 2);
  add(0, 1, 1 << 8);
  add(40, 55, 1 << 4);
  add(130, 145, 1 << 4);
  add(220, 235, 1 << 4);
  add(300, 301, 1 << 9); add(306, 307, 1 << 9);
  add(380, 381, 1 << 8);
  add(500, 520, 1 << 4);
  add(620, 640, 1 << 4);
  add(760, 761, 1 << 9); add(766, 767, 1 << 9);
  add(860, 880, 1 << 4);
  return masks;
}

const routes = [
  {
    id: "ssa",
    page: "web/js_cart_ssa.html",
    cart: "turbo_rush_ssa_html.libyte",
    wasm: "lila_domjs_ssa.wasm",
    fastWasm: "lila_domjs_ssa_fastmath.wasm",
  },
  {
    id: "legacy",
    page: "web/js_cart.html",
    cart: "turbo_rush_html.libyte",
    wasm: "lila_domjs_glreal.wasm",
    fastWasm: "lila_domjs_glreal_fastmath.wasm",
  },
].filter((r) => ROUTE_ARG === "all" || ROUTE_ARG === r.id);
if (!routes.length) { console.error("bad --route"); process.exit(2); }

const MIME = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8", ".wasm": "application/wasm",
  ".libyte": "application/octet-stream", ".lila": "text/plain; charset=utf-8",
};
const server = http.createServer((req, res) => {
  try {
    const u = decodeURIComponent(new URL(req.url, "http://x").pathname);
    if (u === "/favicon.ico") { res.writeHead(204); res.end(); return; }
    const file = path.resolve(ROOT, "." + u);
    if (file !== ROOT && !file.startsWith(ROOT + path.sep)) { res.writeHead(403); res.end("no"); return; }
    const ext = path.extname(file);
    res.writeHead(200, { "content-type": MIME[ext] || "application/octet-stream", "cache-control": "no-store" });
    res.end(fs.readFileSync(file));
  } catch (_) { res.writeHead(404); res.end("not found"); }
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const BASE = `http://127.0.0.1:${server.address().port}`;

const browser = await chromium.launch({ args: ["--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-dev-shm-usage"] });

async function newPage() {
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 720 }, deviceScaleFactor: 1 });
  await ctx.route("**/*", (route) => {
    if (route.request().url().startsWith(BASE)) route.continue();
    else route.fulfill({ status: 200, contentType: "text/css", body: "" });
  });
  await ctx.addInitScript(() => { window.__JS_CLOCK_ORIGIN__ = 0; });
  const page = await ctx.newPage();
  const errors = [];
  page.on("pageerror", (e) => errors.push("pageerror:" + String(e).slice(0, 240)));
  page.on("console", (m) => { if (m.type() === "error") errors.push("console:" + m.text().slice(0, 240)); });
  return { ctx, page, errors };
}

async function readPixels(page) {
  return await page.evaluate(() => {
    const cv = document.getElementById("screen");
    const gl = cv.getContext("webgl") || cv.getContext("webgl2");
    if (!gl) return { error: "no webgl context" };
    const w = cv.width, h = cv.height;
    const buf = new Uint8Array(w * h * 4);
    gl.readPixels(0, 0, w, h, gl.RGBA, gl.UNSIGNED_BYTE, buf);
    let hash = 0xcbf29ce484222325n;
    for (let i = 0; i < buf.length; i++) { hash ^= BigInt(buf[i]); hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn; }
    let b64 = "";
    const chunk = 0x8000;
    for (let i = 0; i < buf.length; i += chunk) b64 += String.fromCharCode.apply(null, buf.subarray(i, i + chunk));
    return { w, h, hash: "0x" + hash.toString(16).toUpperCase().padStart(16, "0"), b64: btoa(b64) };
  });
}

const KERNELS = ["sin", "cos", "tan", "atan2", "exp", "log"];
function bitsToFloat(b) {
  const dv = new DataView(new ArrayBuffer(4));
  dv.setUint32(0, b >>> 0, true);
  return dv.getFloat32(0, true);
}
function decodeStats(raw) {
  if (!raw) return null;
  const out = {};
  for (let i = 0; i < 6; i++) {
    const r = raw.slice(i * 10, i * 10 + 10);
    out[KERNELS[i]] = {
      calls: r[0], bitDiffCalls: r[1], numericDiffCalls: r[2], signFlipCalls: r[3],
      maxSameSignUlp: r[4], maxUlpAtABits: r[5], maxUlpAtBBits: r[6],
      maxAbs: bitsToFloat(r[7]), maxAbsBits: r[7], maxAbsAtABits: r[8], maxAbsAtBBits: r[9],
    };
  }
  return out;
}

async function runRouteCompare(route, fast, masks) {
  const { ctx, page, errors } = await newPage();
  const q = [
    "compare=1", "gl=real", `cart=${route.cart}`,
    `wasm=${fast ? route.fastWasm : route.wasm}`,
  ];
  if (fast) q.push("fastmath=1", "ftrace=1");
  const url = `${BASE}/${route.page}?${q.join("&")}`;
  await page.goto(url, { waitUntil: "load", timeout: 60000 });
  await page.waitForFunction(() => window.__JS_COMPARE__ && window.__JS_COMPARE__.ready === true, null, { timeout: 60000 });
  const meta = await page.evaluate(() => ({
    host: window.__JS_HOST__ ? { fastmath: window.__JS_HOST__.fastmath, wasmUrl: window.__JS_HOST__.wasmUrl } : null,
    diag: (document.getElementById("lila-diag") || {}).textContent || "",
  }));
  if (fast) await page.evaluate(() => window.__JS_COMPARE__.fastmathTrace(true));
  const steps = await page.evaluate(({ masks, captureTicks, hashEvery }) => {
    const c = window.__JS_COMPARE__;
    const cv = document.getElementById("screen");
    const gl = cv.getContext("webgl") || cv.getContext("webgl2");
    const buf = gl ? new Uint8Array(cv.width * cv.height * 4) : null;
    const frameHash = () => {
      if (!gl || !buf) return null;
      gl.readPixels(0, 0, cv.width, cv.height, gl.RGBA, gl.UNSIGNED_BYTE, buf);
      let h = 0xcbf29ce484222325n;
      for (let i = 0; i < buf.length; i++) { h ^= BigInt(buf[i]); h = (h * 0x100000001b3n) & 0xffffffffffffffffn; }
      return "0x" + h.toString(16).toUpperCase().padStart(16, "0");
    };
    const frameHashes = [];
    const captureSet = new Set(captureTicks);
    const captured = [];
    const b64Of = () => {
      if (!gl || !buf) return "";
      gl.readPixels(0, 0, cv.width, cv.height, gl.RGBA, gl.UNSIGNED_BYTE, buf);
      let s = "";
      const chunk = 0x8000;
      for (let i = 0; i < buf.length; i += chunk) s += String.fromCharCode.apply(null, buf.subarray(i, i + chunk));
      return btoa(s);
    };
    for (let i = 0; i < masks.length; i++) {
      c.step(masks[i] >>> 0, (i + 1) * 1000 / 60);
      if (i === 0 || i === masks.length - 1 || (i + 1) % hashEvery === 0) frameHashes.push([i + 1, frameHash()]);
      if (captureSet.has(i + 1)) captured.push({ tick: i + 1, w: cv.width, h: cv.height, b64: b64Of() });
    }
    return { state: c.read(), stats: c.fastmathStats ? c.fastmathStats() : null, frameHashes, captured };
  }, { masks, captureTicks: CAPTURE_TICKS, hashEvery: HASH_EVERY });
  const statsRaw = fast ? steps.stats : null;
  const stats = decodeStats(statsRaw);
  const pixels = await readPixels(page);
  const state = steps.state;
  await ctx.close();
  return {
    route: route.id, fast, url,
    active: meta.host ? meta.host.fastmath : null,
    wasmUrl: meta.host ? meta.host.wasmUrl : null,
    stateHash: state.stateHash, frame: state.frame, framesRun: state.framesRun,
    glReal: state.glReal, aot: state.aot,
    stats, pixelHash: pixels.hash, pixelW: pixels.w, pixelH: pixels.h, b64: pixels.b64,
    frameHashes: steps.frameHashes, captured: steps.captured, errors,
  };
}

async function runLiveDiag(route, fast) {
  const { ctx, page, errors } = await newPage();
  const q = [
    "live=1", "gl=real", `cart=${route.cart}`,
    `wasm=${fast ? route.fastWasm : route.wasm}`, "diag=1",
  ];
  if (fast) q.push("fastmath=1");
  const url = `${BASE}/${route.page}?${q.join("&")}`;
  await page.goto(url, { waitUntil: "load", timeout: 60000 });
  await page.waitForFunction(() => window.__LIVE__ && window.__LIVE__.ready === true, null, { timeout: 60000 });
  await page.waitForFunction(() => window.__LIVE__.frames >= 3, null, { timeout: 60000 });
  await page.waitForTimeout(350);
  const data = await page.evaluate(() => ({
    live: { fastmath: window.__LIVE__.fastmath, wasmUrl: window.__LIVE__.wasmUrl, frames: window.__LIVE__.frames },
    diag: (document.getElementById("lila-diag") || {}).textContent || "",
  }));
  await ctx.close();
  return { route: route.id, fast, url, live: data.live, diag: data.diag, errors };
}

function diffFrameHashes(a, b) {
  if (!a || !b) return { error: "missing frame hashes" };
  const n = Math.min(a.length, b.length);
  const changedTicks = [];
  for (let i = 0; i < n; i++) if (a[i][1] !== b[i][1]) changedTicks.push(a[i][0]);
  return { samples: n, changed: changedTicks.length, firstChangedTick: changedTicks[0] ?? null, changedTicks };
}
function diffPixels(a, b) {
  if (!a || !b || !a.b64 || !b.b64) return { error: "missing pixels" };
  const A = Buffer.from(a.b64, "base64"), B = Buffer.from(b.b64, "base64");
  if (A.length !== B.length) return { error: "size differs", a: A.length, b: B.length };
  let diffPixels = 0, maxDelta = 0, sumAbs = 0, first = null, minX = 1e9, minY = 1e9, maxX = -1, maxY = -1;
  const w = a.w, h = a.h;
  for (let i = 0; i < A.length; i += 4) {
    const dr = Math.abs(A[i] - B[i]), dg = Math.abs(A[i + 1] - B[i + 1]), db = Math.abs(A[i + 2] - B[i + 2]), da = Math.abs(A[i + 3] - B[i + 3]);
    if (dr | dg | db | da) {
      diffPixels++;
      maxDelta = Math.max(maxDelta, dr, dg, db, da);
      sumAbs += dr + dg + db + da;
      const p = i / 4, x = p % w, y = Math.floor(p / w);
      if (!first) first = { x, y, a: [A[i], A[i + 1], A[i + 2], A[i + 3]], b: [B[i], B[i + 1], B[i + 2], B[i + 3]] };
      if (x < minX) minX = x; if (y < minY) minY = y; if (x > maxX) maxX = x; if (y > maxY) maxY = y;
    }
  }
  return { pixels: A.length / 4, diffPixels, pct: +(100 * diffPixels / (A.length / 4)).toFixed(6), maxChannelDelta: maxDelta, meanAbsChannelDelta: +(sumAbs / A.length).toFixed(6), firstDiff: first, bbox: diffPixels ? [minX, minY, maxX, maxY] : null };
}

const masks = buildMasks(TICKS);
const results = { ticks: TICKS, routes: {} };
let failed = false;
for (const route of routes) {
  const rr = { compare: {}, live: {}, diff: null };
  if (!DIAG_ONLY) {
    const oldR = await runRouteCompare(route, false, masks);
    const fastR = await runRouteCompare(route, true, masks);
    const diff = diffPixels(oldR, fastR);
    const frameHashDiff = diffFrameHashes(oldR.frameHashes, fastR.frameHashes);
    const capturedDiffs = [];
    for (const co of oldR.captured || []) {
      const cf = (fastR.captured || []).find((x) => x.tick === co.tick);
      if (cf) capturedDiffs.push({ tick: co.tick, ...diffPixels({ w: co.w, h: co.h, b64: co.b64 }, { w: cf.w, h: cf.h, b64: cf.b64 }) });
    }
    delete oldR.b64; delete fastR.b64; delete oldR.frameHashes; delete fastR.frameHashes; delete oldR.captured; delete fastR.captured;
    rr.compare = { old: oldR, fast: fastR };
    rr.diff = diff;
    rr.frameHashDiff = frameHashDiff;
    rr.capturedDiffs = capturedDiffs;
  }
  const liveOld = await runLiveDiag(route, false);
  const liveFast = await runLiveDiag(route, true);
  rr.live = { old: liveOld, fast: liveFast };
  const okOld = liveOld.live.fastmath && liveOld.live.fastmath.active === false && /current path/.test(liveOld.diag) && liveOld.errors.length === 0;
  const okFast = liveFast.live.fastmath && liveFast.live.fastmath.active === true && /E10\.4 fast kernels \(sin\/cos\/tan\/atan2\/exp\/log\)/.test(liveFast.diag) && liveFast.errors.length === 0;
  rr.live.ok = { old: !!okOld, fast: !!okFast };
  if (!okOld || !okFast) failed = true;
  results.routes[route.id] = rr;
}
await browser.close();
server.close();

for (const route of routes) {
  const r = results.routes[route.id];
  console.log(`E10_4B route=${route.id} ticks=${TICKS}`);
  if (r.compare && r.compare.old && r.compare.fast) {
    const o = r.compare.old, f = r.compare.fast;
    console.log(`  default: wasm=${o.wasmUrl} hash=${o.stateHash} frame=${o.frame} pixelHash=${o.pixelHash} errors=${o.errors.length}`);
    console.log(`  fast   : wasm=${f.wasmUrl} hash=${f.stateHash} frame=${f.frame} pixelHash=${f.pixelHash} errors=${f.errors.length}`);
    console.log(`  state-changed=${o.stateHash !== f.stateHash} pixel-changed=${o.pixelHash !== f.pixelHash}`);
    if (r.frameHashDiff) console.log(`  frame-hash-diff ${JSON.stringify(r.frameHashDiff)}`);
    if (r.diff) console.log(`  pixel-diff ${JSON.stringify(r.diff)}`);
    for (const cd of r.capturedDiffs || []) console.log(`  captured-diff tick=${cd.tick} ${JSON.stringify(cd)}`);
    if (f.stats) {
      for (const k of KERNELS) console.log(`  stat ${k} ${JSON.stringify(f.stats[k])}`);
    }
  }
  if (r.live && r.live.ok) {
    console.log(`  live-diag old=${r.live.ok.old} fast=${r.live.ok.fast}`);
    console.log(`  diag-old: ${JSON.stringify(r.live.old.diag.split("\n").slice(0, 4))}`);
    console.log(`  diag-fast: ${JSON.stringify(r.live.fast.diag.split("\n").slice(0, 4))}`);
  }
}
if (OUT) {
  fs.mkdirSync(path.dirname(OUT), { recursive: true });
  fs.writeFileSync(OUT, JSON.stringify(results, null, 1));
}
process.exit(failed ? 3 : 0);
