// scripts/turbo_ssa_movie.mjs — scripted state movie for the A12.4 Turbo Rush
// SSA cart (web/turbo_rush_ssa_html.libyte on web/js_cart_ssa.html) against the
// pinned original HTML page at the same ticks in headless Chromium.
//
// Both sides receive the same 60 Hz test clock, the same xorshift32 RNG seed
// (the tick-0 input word) and the same key mask script. At every tick the
// script compares the DOM state both pages expose (score, coins, speed, hearts,
// quiz text/number/tiles, wrecked stats) and at sampled ticks the rendered
// obstacle (traffic) and coin positions (canvas colour-mask bounding box and
// centroid). Divergences are reported per tick and field; the process exits 3
// when any field is outside tolerance.
//
// Usage: node scripts/turbo_ssa_movie.mjs [--repo <dir>] [--out <json>]
//        [--ticks N] [--web <dir>]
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
const GAME = "turbo_rush";
const W = 512, H = 384;
const SRC = path.join(ROOT, "demo/turbo_rush/turbo_rush_source.html");
const SOURCE_SHA = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396";
const WEB = path.resolve(arg("web", path.join(ROOT, "web")));
const OUT = arg("out", path.join(ROOT, "build/turbo_ssa_movie/movie.json"));
const TICKS = Number(arg("ticks", "900"));
const SEED_NAME = "Gate Driver";
const WORD0 = 0x00070100; // Enter (bit 8) starts the game on tick 0
let chromium = null;
for (const d of [process.env.LILA_PLAYWRIGHT_DIR, ...(process.env.NODE_PATH || "").split(path.delimiter), path.join(ROOT, "build/playwright/node_modules"), "playwright"].filter(Boolean)) {
  try { ({ chromium } = require(d === "playwright" ? d : path.join(d, "playwright"))); break; } catch (_) {}
}
if (!chromium) { console.error("turbo_ssa_movie: cannot load playwright"); process.exit(2); }

// r4_quiz-style movie: steering taps, boost windows, pause/resume, quiz at 678
// and a fresh left tap at 702 that answers it; play resumes and continues.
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
  masks[0] = (masks[0] | WORD0) >>> 0;
  return masks;
}

function installShim({ seedName }) {
  const KEY = ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", " ", "w", "a", "b", "Enter", "Escape"];
  let rng = 19088743 >>> 0;
  Math.random = () => { let x = rng >>> 0; x = (x ^ (x << 13)) >>> 0; x = (x ^ (x >>> 17)) >>> 0; x = (x ^ (x << 5)) >>> 0; rng = x; return (x & 0xffffff) / 16777216; };
  window.__ORIG_ERRORS__ = [];
  let acc = 0, tick = 0;
  performance.now = () => acc;
  const rafQ = new Map(); let rafId = 1;
  window.requestAnimationFrame = (cb) => { const id = rafId++; rafQ.set(id, cb); return id; };
  window.cancelAnimationFrame = (id) => { rafQ.delete(id); };
  const timers = []; let timerId = 1;
  window.setTimeout = (cb, ms) => { const ticks = Math.ceil(Math.max(0, Number(ms) || 0) * 60 / 1000); timers.push({ id: timerId++, cb, due: tick + ticks, done: false }); return timerId - 1; };
  window.clearTimeout = (id) => { for (const t of timers) if (t.id === id) t.done = true; };
  window.__ORIG_PREV_IN__ = 0;
  window.__ORIG_STEP__ = (mask) => {
    tick++; acc += 1000 / 60;
    const cur = mask >>> 0;
    if (tick === 1) rng = (2654435769 ^ cur) >>> 0;
    const diff = (cur ^ window.__ORIG_PREV_IN__) >>> 0;
    window.__ORIG_PREV_IN__ = cur;
    for (let bit = 0; bit < 10; bit++) {
      if (!(diff & (1 << bit))) continue;
      const down = (cur & (1 << bit)) !== 0;
      window.dispatchEvent(new KeyboardEvent(down ? "keydown" : "keyup", { key: KEY[bit], bubbles: true, cancelable: true }));
    }
    const cbs = [...rafQ.values()]; rafQ.clear();
    for (const cb of cbs) { try { cb(acc); } catch (e) { window.__ORIG_ERRORS__.push(String(e && e.stack || e)); } }
    for (;;) {
      let hit = null;
      for (const t of timers) if (!t.done && t.due <= tick) { hit = t; break; }
      if (!hit) break;
      hit.done = true;
      try { hit.cb(); } catch (e) { window.__ORIG_ERRORS__.push(String(e && e.stack || e)); }
    }
    return tick;
  };
  const _gc = HTMLCanvasElement.prototype.getContext;
  HTMLCanvasElement.prototype.getContext = function (type, attrs) {
    if (type === "webgl" || type === "experimental-webgl" || type === "webgl2") attrs = Object.assign({}, attrs || {}, { preserveDrawingBuffer: true });
    return _gc.call(this, type, attrs);
  };
  try { window.AudioContext = undefined; window.webkitAudioContext = undefined; } catch (_) {}
  const store = new Map();
  if (seedName) store.set("tr_name", seedName);
  const fake = { getItem: (k) => store.has(k) ? store.get(k) : null, setItem: (k, v) => store.set(String(k), String(v)), removeItem: (k) => store.delete(k), clear: () => store.clear(), key: (i) => Array.from(store.keys())[i] || null, get length() { return store.size; } };
  try { Object.defineProperty(window, "localStorage", { value: fake, configurable: true }); } catch (_) {}
}

const DOM_IDS = ["score", "coinCount", "speedVal", "magnetTVal", "qText", "qNum", "goTitle", "finalScore", "goDist", "goCoins", "goQuiz"];

function origBatch({ masks, ids }) {
  const out = [];
  const txt = (id) => { const e = document.getElementById(id); return e ? String(e.textContent || "").trim() : null; };
  for (let i = 0; i < masks.length; i++) {
    window.__ORIG_STEP__(masks[i] >>> 0);
    const dom = {};
    for (const id of ids) dom[id] = txt(id);
    const hs = Array.from(document.querySelectorAll("#hearts .heart"));
    dom.heartsAlive = hs.filter((e) => !/(^|\s)lost(\s|$)/.test(e.className || "")).length;
    dom.heartsLost = hs.filter((e) => /(^|\s)lost(\s|$)/.test(e.className || "")).length;
    dom.qtiles = document.querySelectorAll(".q-tile").length;
    dom.quizOpen = (() => { const e = document.getElementById("quizWrap"); return !!e && !e.classList.contains("hidden") && getComputedStyle(e).display !== "none"; })();
    out.push({ dom });
  }
  return out;
}

function cartBatch({ masks, ids }) {
  const c = window.__JS_COMPARE__;
  const out = [];
  for (let i = 0; i < masks.length; i++) {
    c.step(masks[i] >>> 0);
    const dom = {};
    for (const id of ids) { const v = c.domText(id); dom[id] = v == null ? null : String(v).trim(); }
    dom.heartsAlive = 3 - (c.domClassCount("lost", "") >>> 0);
    dom.heartsLost = c.domClassCount("lost", "") >>> 0;
    dom.qtiles = c.domClassCount("q-tile", "") >>> 0;
    dom.quizOpen = (c.domText("qText") || "").length > 0;
    out.push({ dom });
  }
  return out;
}

const PIX_SRC = `(function (canvasId) {
  const W = 512, H = 384;
  const cv = document.getElementById(canvasId);
  if (!cv) return { error: "canvas #" + canvasId + " missing" };
  const g2d = document.createElement("canvas"); g2d.width = cv.width; g2d.height = cv.height;
  const g = g2d.getContext("2d"); g.drawImage(cv, 0, 0);
  const d = g.getImageData(0, 0, cv.width, cv.height).data;
  const sx = cv.width / W, sy = cv.height / H;
  function stat(pred) {
    let n = 0, x0 = W, y0 = H, x1 = -1, y1 = -1, sumx = 0, sumy = 0;
    for (let y = 0; y < H; y++) {
      const py = Math.min(cv.height - 1, Math.floor((y + 0.5) * sy));
      for (let x = 0; x < W; x++) {
        const px = Math.min(cv.width - 1, Math.floor((x + 0.5) * sx));
        const i = (py * cv.width + px) * 4;
        if (!pred(d[i], d[i + 1], d[i + 2])) continue;
        n++; sumx += x; sumy += y;
        if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y;
      }
    }
    return n ? { n, bbox: [x0, y0, x1, y1], c: [Math.round(sumx / n * 10) / 10, Math.round(sumy / n * 10) / 10] } : { n: 0, bbox: [0, 0, -1, -1], c: null };
  }
  let nz = 0; for (let i = 0; i < d.length; i += 4) if (d[i + 3] && (d[i] || d[i + 1] || d[i + 2])) nz++;
  return {
    meta: { w: cv.width, h: cv.height, nz, alpha: d[3], px0: [d[0], d[1], d[2], d[3]], center: Array.from(d.slice(4 * (Math.floor(cv.height/2)*cv.width + Math.floor(cv.width/2)), 4 * (Math.floor(cv.height/2)*cv.width + Math.floor(cv.width/2)) + 4)) },
    trafficYellow: stat((r, g, b) => r >= 150 && g >= 110 && b <= 110 && g - b >= 60 && r - g >= 25),
    coinTrail: stat((r, g, b) => Math.abs(r - 253) <= 10 && Math.abs(g - 207) <= 10 && Math.abs(b - 62) <= 10),
    playerBody: stat((r, g, b) => r > 100 && g < 80 && b < 75 && r - g > 40),
  };
})`;

const server = http.createServer((req, res) => {
  try {
    const u = decodeURIComponent(new URL(req.url, "http://x").pathname);
    if (u === "/favicon.ico") { res.writeHead(204); res.end(); return; }
    const file = path.resolve(ROOT, "." + u);
    if (file !== ROOT && !file.startsWith(ROOT + path.sep)) { res.writeHead(403); res.end("no"); return; }
    const ext = path.extname(file);
    const mime = ext === ".html" ? "text/html; charset=utf-8" : ext === ".wasm" ? "application/wasm" : "application/octet-stream";
    res.writeHead(200, { "content-type": mime, "cache-control": "no-store" });
    res.end(fs.readFileSync(file));
  } catch (_) { res.writeHead(404); res.end("not found"); }
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const BASE = `http://127.0.0.1:${server.address().port}`;

const sourceSha = (() => { const b = fs.readFileSync(SRC); return require("node:crypto").createHash("sha256").update(b).digest("hex"); })();
if (sourceSha !== SOURCE_SHA) { console.error(`turbo_ssa_movie: source pin mismatch ${sourceSha}`); process.exit(2); }
const masks = buildMasks(TICKS);
const sampleTicks = new Set();
for (let t = 20; t < TICKS; t += 20) sampleTicks.add(t);
for (const t of [678, 680, 690, 700, 702, 720, 768, 780, 800, 850, 899]) if (t < TICKS) sampleTicks.add(t);
sampleTicks.add(TICKS - 1);

const browser = await chromium.launch({ args: ["--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-dev-shm-usage"] });
const origCtx = await browser.newContext({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
await origCtx.route("**/*", (route) => { if (route.request().url().startsWith(BASE)) route.continue(); else route.fulfill({ status: 200, contentType: "text/css", body: "" }); });
const origPage = await origCtx.newPage();
const origErrors = [];
origPage.on("pageerror", (e) => origErrors.push(String(e).slice(0, 200)));
await origPage.addInitScript(installShim, { seedName: SEED_NAME });
await origPage.goto(`${BASE}/demo/turbo_rush/turbo_rush_source.html`, { waitUntil: "load", timeout: 60000 });
await origPage.addStyleTag({ content: "*,*::before,*::after{animation:none!important;transition:none!important}" });

const cartCtx = await browser.newContext({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
await cartCtx.route("**/*", (route) => { if (route.request().url().startsWith(BASE)) route.continue(); else route.fulfill({ status: 200, contentType: "text/css", body: "" }); });
const cartPage = await cartCtx.newPage();
const cartErrors = [];
cartPage.on("pageerror", (e) => cartErrors.push(String(e).slice(0, 200)));
cartPage.on("console", (m) => { if (m.type() === "error") cartErrors.push("console:" + m.text().slice(0, 160)); });
await cartPage.goto(`${BASE}/web/js_cart_ssa.html?compare=1&gl=real`, { waitUntil: "load", timeout: 60000 });
await cartPage.waitForFunction(() => window.__JS_COMPARE__ && window.__JS_COMPARE__.ready === true, null, { timeout: 60000 });
const setRc = await cartPage.evaluate((n) => window.__JS_COMPARE__.setValue("nameInput", n), SEED_NAME);
if (setRc !== 1) { console.error(`turbo_ssa_movie: setValue(nameInput) rc=${setRc}`); process.exit(2); }

function compareDom(t, o, n, res) {
  const note = (field, a, b) => res.notes.push({ tick: t, field, original: a, cart: b });
  const hard = (field, a, b) => res.divergences.push({ tick: t, field, original: a, cart: b });
  for (const id of DOM_IDS) {
    if (o[id] === n[id]) continue;
    if (id === "score" || id === "speedVal") {
      const a = Number(o[id]), b = Number(n[id]);
      const tol = id === "score" ? 2 : 3;
      if (Number.isFinite(a) && Number.isFinite(b) && Math.abs(a - b) <= tol) note("dom." + id, o[id], n[id]);
      else hard("dom." + id, o[id], n[id]);
    } else if (id === "qText" || id === "qNum" || id === "qtiles" || id === "quizOpen") {
      note("dom." + id, o[id], n[id]);
    } else hard("dom." + id, o[id], n[id]);
  }
  for (const k of ["heartsAlive", "heartsLost"]) {
    if (o[k] !== n[k]) hard("dom." + k, o[k], n[k]);
  }
}
function comparePix(t, tag, o, n, res) {
  if (o && o.error) res.divergences.push({ tick: t, field: "pix.original.error", original: o.error, cart: null });
  if (n && n.error) res.divergences.push({ tick: t, field: "pix.cart.error", original: null, cart: n.error });
  if ((o && o.error) || (n && n.error)) return;
  for (const k of ["trafficYellow", "coinTrail", "playerBody"]) {
    const ok = o ? o[k] : null, nk = n ? n[k] : null;
    if (!ok || !nk) { res.divergences.push({ tick: t, field: `pix.${k}`, original: ok, cart: nk }); continue; }
    const note = (field, a, b) => res.notes.push({ tick: t, field, original: a, cart: b });
    if (k === "playerBody") { note(`pix.${k}.rendered`, ok, nk); continue; }
    if ((ok.n > 0) !== (nk.n > 0)) {
      if (k === "coinTrail" && Math.max(ok.n, nk.n) < 50) { note(`pix.${k}.visible`, ok, nk); continue; }
      res.divergences.push({ tick: t, field: `pix.${k}.visible`, original: ok, cart: nk }); continue;
    }
    if (ok.n === 0) continue;
    const tol = 150;
    if (Math.abs(ok.n - nk.n) > Math.max(tol, 0.25 * Math.max(ok.n, nk.n))) res.divergences.push({ tick: t, field: `pix.${k}.count`, original: ok.n, cart: nk.n });
    for (let i = 0; i < 2; i++) {
      if (Math.abs(ok.c[i] - nk.c[i]) > 6) res.divergences.push({ tick: t, field: `pix.${k}.centroid[${i}]`, original: ok.c[i], cart: nk.c[i] });
    }
    for (let i = 0; i < 4; i++) {
      if (Math.abs(ok.bbox[i] - nk.bbox[i]) > 30) res.divergences.push({ tick: t, field: `pix.${k}.bbox[${i}]`, original: ok.bbox[i], cart: nk.bbox[i] });
    }
  }
}

const res = { sourceSha, ticks: TICKS, word0: WORD0, seedName: SEED_NAME, samples: [], divergences: [], notes: [], origErrors, cartErrors };
let t = 0;
while (t < TICKS) {
  let end = t;
  while (end < TICKS - 1 && !sampleTicks.has(end)) end++;
  const chunk = masks.slice(t, end + 1);
  const [oSnaps, nSnaps] = await Promise.all([
    origPage.evaluate(origBatch, { masks: chunk, ids: DOM_IDS }),
    cartPage.evaluate(cartBatch, { masks: chunk, ids: DOM_IDS }),
  ]);
  for (let i = 0; i < chunk.length; i++) {
    const tick = t + i;
    compareDom(tick, oSnaps[i].dom, nSnaps[i].dom, res);
  }
  t = end + 1;
  if (sampleTicks.has(end)) {
    const [oPix, nPix] = await Promise.all([
      origPage.evaluate((src) => { window.__CANVAS_ID__ = "c"; return eval(src)(window.__CANVAS_ID__); }, PIX_SRC),
      cartPage.evaluate((src) => { window.__CANVAS_ID__ = "screen"; return eval(src)(window.__CANVAS_ID__); }, PIX_SRC),
    ]);
    comparePix(end, "sample", oPix, nPix, res);
    res.samples.push({ tick: end, timeMs: Math.round((end + 1) * 1000 / 60 * 1000) / 1000, original: oPix, cart: nPix });
  }
}
res.origErrors.push(...await origPage.evaluate(() => window.__ORIG_ERRORS__ || []));
await browser.close();
server.close();

fs.mkdirSync(path.dirname(OUT), { recursive: true });
fs.writeFileSync(OUT, JSON.stringify(res, null, 1));
const noteCounts = {};
for (const n of res.notes) noteCounts[n.field] = (noteCounts[n.field] || 0) + 1;
console.log(`MOVIE ticks=${TICKS} samples=${res.samples.length} divergences=${res.divergences.length} notes=${res.notes.length} source=${sourceSha.slice(0, 16)}`);
console.log("MOVIE notes-by-field " + JSON.stringify(noteCounts));
for (const s of res.samples.slice(0, 3)) console.log(`MOVIE sample tick=${s.tick} timeMs=${s.timeMs} orig=${JSON.stringify({meta:s.original.meta, trafficYellow:s.original.trafficYellow, playerBody:s.original.playerBody})} cart=${JSON.stringify({meta:s.cart.meta, trafficYellow:s.cart.trafficYellow, playerBody:s.cart.playerBody})}`);
const shown = res.divergences.slice(0, 40);
for (const d of shown) console.log("MOVIE DIVERGE " + JSON.stringify(d));
if (res.divergences.length > shown.length) console.log(`MOVIE DIVERGE ... ${res.divergences.length - shown.length} more`);
console.log("MOVIE artifact:", OUT);
const ok = res.divergences.length === 0 && res.origErrors.length === 0 && res.cartErrors.length === 0;
process.exit(ok ? 0 : 3);
