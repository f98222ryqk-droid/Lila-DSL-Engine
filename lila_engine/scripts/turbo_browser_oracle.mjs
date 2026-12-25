// scripts/turbo_browser_oracle.mjs — Chromium oracle for the Slice 1 (phase [8])
// Turbo Rush check rows.
//
// Measures the pinned ORIGINAL HTML page live in Playwright Chromium (read-only:
// the file is served byte-for-byte; a test-clock/shim script is injected before
// the page's own script), at the same seeds, input masks, events and ticks the
// compiled cart gate runs, and extracts the same DOM fields and 512x384 pixel
// region counts as scripts/test_turbo_rush_full.sh phase [8].
//
// The f64 transpiled cart side is read from the gate's own run artifacts
// (--gate-dir, default build/turbo_rush_full): DOM dumps and 512x384 PPM frames
// produced by the runner for the cart under test. Rows are compared one by one;
// the script never edits the source HTML or any gate assertion.
//
// Usage:
//   node scripts/turbo_browser_oracle.mjs --repo <root> --gate-dir <dir>
//        [--out <json>] [--no-cart]
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import crypto from "node:crypto";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
let chromium = null;
{
  const dirs = [process.env.LILA_PLAYWRIGHT_DIR, ...(process.env.NODE_PATH || "").split(path.delimiter), "playwright"].filter(Boolean);
  for (const d of dirs) {
    try { ({ chromium } = require(d === "playwright" ? d : path.join(d, "playwright"))); break; } catch (_) {}
  }
}
if (!chromium) { console.error("turbo_browser_oracle: cannot load playwright"); process.exit(2); }

function arg(name, dflt) {
  const i = process.argv.indexOf("--" + name);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : dflt;
}
const REPO = path.resolve(arg("repo", path.resolve(path.dirname(new URL(import.meta.url).pathname), "..")));
const GATE = path.resolve(arg("gate-dir", path.join(REPO, "build/turbo_rush_full")));
const OUT = arg("out", path.join(GATE, "orig_browser_oracle.json"));
const SRC_PATH = path.join(REPO, "demo/turbo_rush/turbo_rush_source.html");
const SRC_SHA = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396";
const W = 512, H = 384;
const HDR = Buffer.from("P6\n512 384\n255\n");

// ---------------------------------------------------------------- PNG decode
function decodePng(buf) {
  let pos = 8, w = 0, h = 0, ct = 6;
  const idat = [];
  while (pos < buf.length) {
    const len = buf.readUInt32BE(pos);
    const typ = buf.toString("ascii", pos + 4, pos + 8);
    const body = buf.subarray(pos + 8, pos + 8 + len);
    if (typ === "IHDR") { w = body.readUInt32BE(0); h = body.readUInt32BE(4); ct = body[9]; }
    else if (typ === "IDAT") idat.push(body);
    pos += 12 + len;
  }
  const ch = ct === 6 ? 4 : ct === 2 ? 3 : 4;
  const raw = zlib.inflateSync(Buffer.concat(idat));
  const stride = w * ch;
  const out = Buffer.alloc(h * stride);
  let prev = Buffer.alloc(stride);
  for (let y = 0; y < h; y++) {
    const f = raw[y * (stride + 1)];
    const line = Buffer.from(raw.subarray(y * (stride + 1) + 1, y * (stride + 1) + 1 + stride));
    if (f === 1) { for (let x = ch; x < stride; x++) line[x] = (line[x] + line[x - ch]) & 255; }
    else if (f === 2) { for (let x = 0; x < stride; x++) line[x] = (line[x] + prev[x]) & 255; }
    else if (f === 3) { for (let x = 0; x < stride; x++) { const a = x >= ch ? line[x - ch] : 0; line[x] = (line[x] + ((a + prev[x]) >> 1)) & 255; } }
    else if (f === 4) {
      for (let x = 0; x < stride; x++) {
        const a = x >= ch ? line[x - ch] : 0, b = prev[x], c = x >= ch ? prev[x - ch] : 0;
        const pa = Math.abs(b - c), pb = Math.abs(a - c), pc = Math.abs(a + b - 2 * c);
        line[x] = (line[x] + (pa <= pb && pa <= pc ? a : pb <= pc ? b : c)) & 255;
      }
    }
    line.copy(out, y * stride);
    prev = line;
  }
  return { w, h, ch, data: out };
}

// ---------------------------------------------------------------- pixel predicates
function pngToRgb(png) {
  if (png.w !== W || png.h !== H) throw new Error(`screenshot is ${png.w}x${png.h}, expected ${W}x${H}`);
  const d = Buffer.alloc(W * H * 3);
  for (let i = 0, j = 0; i < W * H; i++, j += png.ch) {
    d[i * 3] = png.data[j]; d[i * 3 + 1] = png.data[j + 1]; d[i * 3 + 2] = png.data[j + 2];
  }
  return d;
}
function ppmToRgb(file) {
  const raw = fs.readFileSync(file);
  if (!raw.subarray(0, HDR.length).equals(HDR) || raw.length !== HDR.length + W * H * 3) throw new Error("bad PPM " + file);
  return raw.subarray(HDR.length);
}
function cnt(d, x0, x1, y0, y1, pred) {
  let n = 0;
  for (let y = y0; y < y1; y++) {
    const base = y * W;
    for (let x = x0; x < x1; x++) {
      const i = (base + x) * 3;
      if (pred(d[i], d[i + 1], d[i + 2])) n++;
    }
  }
  return n;
}
const near = (r0, g0, b0, tr, tg, tb) => (r, g, b) => Math.abs(r - r0) <= tr && Math.abs(g - g0) <= tg && Math.abs(b - b0) <= tb;
const PIX = {
  quizBlue: d => cnt(d, 30, 482, 120, 370, near(47, 168, 255, 20, 20, 20)),
  quizWhite: d => cnt(d, 30, 482, 120, 370, near(255, 255, 255, 12, 12, 12)),
  collisionRed: d => cnt(d, 140, 340, 170, 250, (r, g, b) => r > 200 && g < 100 && b < 100),
  rampOrange: d => cnt(d, 140, 372, 140, 330, near(237, 148, 26, 18, 16, 18)),
  magnetRed: d => cnt(d, 170, 240, 145, 230, (r, g, b) => r >= 100 && r <= 215 && g <= 55 && b <= 65 && r - g > 80),
  trafficYellow: d => cnt(d, 220, 340, 190, 255, (r, g, b) => r >= 150 && g >= 110 && b <= 110 && g - b >= 60 && r - g >= 25),
  coinTrail: d => cnt(d, 140, 372, 150, 320, near(253, 207, 62, 10, 10, 10)),
  playerBody: d => cnt(d, 180, 305, 255, 340, (r, g, b) => r > 100 && g < 80 && b < 75 && r - g > 40),
  wreckedWhite: d => cnt(d, 0, 512, 0, 384, (r, g, b) => r > 245 && g > 245 && b > 245),
  wreckedTitle: d => cnt(d, 40, 470, 70, 150, near(255, 92, 77, 12, 16, 16)),
  wreckedYellow: d => cnt(d, 40, 470, 120, 240, (r, g, b) => Math.abs(r - 255) <= 15 && Math.abs(g - 210) <= 20 && b < 130),
  magChipOrange: d => cnt(d, 10, 170, 90, 150, near(255, 138, 42, 15, 18, 18)),
};
function bodyFull(d) {
  let n = 0, x0 = W, x1 = -1, y0 = H, y1 = -1;
  for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) {
    const i = (y * W + x) * 3, r = d[i], g = d[i + 1], b = d[i + 2];
    if (r > 100 && g < 80 && b < 75 && r - g > 40) { n++; if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y; }
  }
  return { n, bbox: n ? [x0, y0, x1, y1] : null };
}

// ---------------------------------------------------------------- read-only HTTP server
const server = http.createServer((req, res) => {
  const u = decodeURIComponent(new URL(req.url, "http://x").pathname);
  if (u === "/favicon.ico") { res.writeHead(204); res.end(); return; }
  if (!u.startsWith("/repo/")) { res.writeHead(404); res.end("not found"); return; }
  const rel = u.slice("/repo/".length);
  // Keep the oracle read-only on the original: only repo files, never writes.
  const file = path.resolve(REPO, rel);
  if (!file.startsWith(REPO + path.sep)) { res.writeHead(403); res.end("no"); return; }
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); res.end("not found"); return; }
    const ext = path.extname(file);
    const mime = ext === ".html" ? "text/html; charset=utf-8" : ext === ".js" ? "text/javascript" : "application/octet-stream";
    res.writeHead(200, { "content-type": mime });
    res.end(data);
  });
});
await new Promise(r => server.listen(0, "127.0.0.1", r));
const BASE = `http://127.0.0.1:${server.address().port}`;

// Cart-side trajectory reader: per-frame HUD (score, coins, speed, hearts lost,
// wrecked overlay) from the gate runner's DOM dump log. Sample frames are all
// 0..2599 in the trajectory parity leg; missing samples are reported as gaps.
function cartTrajectoryFromLog(file) {
  if (!fs.existsSync(file)) return null;
  const traj = new Map();
  let cur = null, pending = null, h = null;
  for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    let m = /^DOM_DUMP_SAMPLE frame=(\d+)$/.exec(line);
    if (m) { pending = Number(m[1]); continue; }
    if (line.startsWith("DOM_DUMP elements=")) {
      cur = pending; pending = null;
      h = { score: null, coins: null, speed: null, wrecked: 0, hearts: [] };
      if (cur != null) traj.set(cur, h);
      continue;
    }
    if (line.startsWith("DOM_DUMP_END")) { cur = null; h = null; continue; }
    if (cur == null || !h) continue;
    m = /^DOM idx=(\d+) tag=(\S+) id=(\S*) class="(.*?)" display=(\S+) text="(.*?)"/.exec(line);
    if (!m) continue;
    const idx = Number(m[1]), tag = m[2], id = m[3], cls = m[4], disp = m[5], text = m[6];
    if (id === "score") h.score = text;
    else if (id === "coinCount") h.coins = text;
    else if (id === "speedVal") h.speed = text;
    else if (id === "gameover") h.wrecked = (disp !== "none" && !cls.split(/\s+/).includes("hidden")) ? 1 : 0;
    if (tag === "span" && cls.split(/\s+/).includes("heart")) h.hearts.push({ idx, cls });
  }
  const out = [];
  for (let f = 0; f < 2600; f++) {
    const e = traj.get(f);
    if (!e) { out.push([f, null, null, null, null, null]); continue; }
    const uniq = []; const seen = new Set();
    for (const x of e.hearts) { if (seen.has(x.idx)) continue; seen.add(x.idx); uniq.push(x); }
    const lost = uniq.filter(x => x.cls.split(/\s+/).includes("lost")).length;
    out.push([f, e.score, e.coins, e.speed, lost, e.wrecked]);
  }
  return out;
}

function compareTrajectory(origTraj, cartTraj) {
  const res = { frames: 0, compared: 0, divergenceCount: 0, divergences: [] };
  if (!origTraj || !cartTraj) return res;
  res.frames = origTraj.length;
  for (let f = 0; f < origTraj.length; f++) {
    const o = origTraj[f], c = cartTraj[f];
    if (!c || c[1] === null) {
      res.divergenceCount++;
      if (res.divergences.length < 20) res.divergences.push({ frame: f, reason: "missing cart sample", original: o, cart: c || null });
      continue;
    }
    res.compared++;
    if (o[1] !== c[1] || o[2] !== c[2] || o[3] !== c[3] || o[4] !== c[4] || o[5] !== c[5]) {
      res.divergenceCount++;
      if (res.divergences.length < 20) res.divergences.push({ frame: f,
        original: { score: o[1], coins: o[2], speed: o[3], lost: o[4], wrecked: o[5] },
        cart: { score: c[1], coins: c[2], speed: c[3], lost: c[4], wrecked: c[5] } });
    }
  }
  return res;
}

// Fast cart-vs-oracle trajectory parity check (no browser): uses the original
// trajectory measured by the Chromium oracle (JSON) and a cart game DOM log.
if (process.argv.includes("--trajectory-check")) {
  const fromJson = arg("from-json", path.join(GATE, "orig_browser_oracle.json"));
  const cartLog = arg("cart-log", path.join(GATE, "game.log"));
  const ora = JSON.parse(fs.readFileSync(fromJson, "utf8"));
  const origTraj = ora.original?.game?.trajectory || null;
  const cartTraj = cartTrajectoryFromLog(cartLog);
  const tr = compareTrajectory(origTraj, cartTraj);
  console.log(`TRAJECTORY frames=${tr.frames} compared=${tr.compared} divergences=${tr.divergenceCount}`);
  for (const d of tr.divergences) console.log("TRAJECTORY DIVERGE " + JSON.stringify(d));
  process.exit(tr.frames === 2600 && tr.divergenceCount === 0 ? 0 : 3);
}

const browser = await chromium.launch({
  args: ["--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-dev-shm-usage"],
});

// Test-clock + deterministic-RNG shim. Injected before the page's own script via
// page.addInitScript; the served HTML bytes are never changed. Mirrors the
// browser-JS runtime: xorshift32 (init 0x1234567, reset at frame 0 to
// 0x9E3779B9 ^ word0), rAF clock 1000/60 ms per tick, key events for the input
// mask bits dispatched at the start of each tick before the frame callback,
// virtual setTimeout keyed on ticks (ceil(ms*60/1000)), quiet audio/storage.
function installShim(seedName) {
  let rng = 19088743 >>> 0;
  function xorshift() {
    let x = rng >>> 0;
    x = (x ^ (x << 13)) >>> 0; x = (x ^ (x >>> 17)) >>> 0; x = (x ^ (x << 5)) >>> 0;
    rng = x;
    return (x & 0xffffff) / 16777216;
  }
  Math.random = xorshift;
  window.__ORIG_RESET_RNG__ = function (word) { rng = (2654435769 ^ (word >>> 0)) >>> 0; };
  window.__ORIG_ERRORS__ = [];
  let vnow = 0, tick = 0;
  performance.now = function () { return vnow; };
  const rafQ = new Map(); let rafId = 1;
  window.requestAnimationFrame = function (cb) { const id = rafId++; rafQ.set(id, cb); return id; };
  window.cancelAnimationFrame = function (id) { rafQ.delete(id); };
  const timers = []; let timerId = 1;
  window.setTimeout = function (cb, ms) {
    const ticks = Math.ceil(Math.max(0, Number(ms) || 0) * 60 / 1000);
    evTimers.push({ id: timerId, cb, due: tick + ticks, done: false });
    return timerId++;
  };
  const evTimers = [];
  window.clearTimeout = function (id) { for (const t of evTimers) if (t.id === id) t.done = true; };
  const KEY = ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", " ", "w", "a", "b", "Enter", "Escape"];
  window.__ORIG_STEP__ = function (mask) {
    tick++;
    vnow += 1000 / 60;
    const cur = mask >>> 0, diff = (cur ^ window.__ORIG_PREV_IN__) >>> 0;
    window.__ORIG_PREV_IN__ = cur;
    for (let bit = 0; bit < 10; bit++) {
      if (!(diff & (1 << bit))) continue;
      const down = (cur & (1 << bit)) !== 0;
      const ev = new KeyboardEvent(down ? "keydown" : "keyup", { key: KEY[bit], bubbles: true, cancelable: true });
      window.dispatchEvent(ev);
    }
    const cbs = []; for (const cb of rafQ.values()) cbs.push(cb); rafQ.clear();
    for (const cb of cbs) {
      try { cb(vnow); } catch (e) { window.__ORIG_ERRORS__.push(String(e && e.stack || e)); }
    }
    // due timers (runtime pumpReady: fire while due <= tick)
    for (;;) {
      let hit = null;
      for (const t of evTimers) if (!t.done && t.due <= tick) { hit = t; break; }
      if (!hit) break;
      hit.done = true;
      try { hit.cb(); } catch (e) { window.__ORIG_ERRORS__.push(String(e && e.stack || e)); }
    }
    return tick;
  };
  try { window.AudioContext = undefined; window.webkitAudioContext = undefined; } catch (_) {}
  const store = new Map();
  if (seedName) store.set("tr_name", seedName);
  const fake = {
    getItem: k => store.has(k) ? store.get(k) : null,
    setItem: (k, v) => store.set(String(k), String(v)),
    removeItem: k => store.delete(String(k)),
    clear: () => store.clear(),
    key: i => Array.from(store.keys())[i] || null,
    get length() { return store.size; },
  };
  try { Object.defineProperty(window, "localStorage", { value: fake, configurable: true }); } catch (_) {}
  window.__ORIG_STORE__ = store;
}

function domSnap() {
  const q = (s) => document.querySelector(s);
  const txt = (s) => { const e = q(s); return e ? (e.textContent || "").trim() : null; };
  const style = (s) => { const e = q(s); return e ? { display: getComputedStyle(e).display, cls: e.className || "", inClass: e.classList.contains("hidden") } : null; };
  const hearts = Array.from(document.querySelectorAll("#hearts .heart")).map(e => e.className);
  const tiles = Array.from(document.querySelectorAll("#qGrid .q-tile")).map(t => ({
    cls: t.className,
    ans: (t.querySelector(".q-ans") || {}).textContent || "",
    key: (t.querySelector(".q-key") || {}).textContent || "",
  }));
  return {
    state: typeof state !== "undefined" ? state : null,
    score: txt("#score"), coins: txt("#coinCount"), speed: txt("#speedVal"),
    qText: txt("#qText"), qNum: txt("#qNum"), qGrid: txt(".q-tile") ? tiles.map(t => t.ans + " " + t.key).join(" ") : (q("#qGrid") ? "" : null),
    tiles, quizWrap: style("#quizWrap"),
    magnetChip: style("#magnetChip"), magnetT: txt("#magnetTVal"),
    gameover: style("#gameover"), goTitle: txt("#goTitle"), finalScore: txt("#finalScore"),
    goDist: txt("#goDist"), goCoins: txt("#goCoins"), goQuiz: txt("#goQuiz"),
    heartsLost: hearts.filter(c => /(^|\s)lost(\s|$)/.test(c)).length, heartClasses: hearts,
  };
}

async function openOriginal() {
  const ctx = await browser.newContext({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
  let external = 0;
  await ctx.route("**/*", (route) => {
    const u = route.request().url();
    if (!u.startsWith(BASE)) { external++; return route.fulfill({ status: 200, contentType: "text/plain", body: "" }); }
    return route.continue();
  });
  const page = await ctx.newPage();
  const errs = [];
  page.on("pageerror", e => errs.push(String(e).slice(0, 200)));
  page.on("console", m => { if (m.type() === "error") errs.push("console:" + m.text().slice(0, 160)); });
  await page.addInitScript(installShim, "Gate Driver");
  await page.goto(`${BASE}/repo/demo/turbo_rush/turbo_rush_source.html`, { waitUntil: "load", timeout: 60000 });
  // Disable CSS animations/transitions so screenshots are deterministic.
  await page.addStyleTag({ content: "*,*::before,*::after{animation:none!important;transition:none!important}" });
  return { ctx, page, errs };
}

async function runScenario(name, spec) {
  const { ctx, page, errs } = await openOriginal();
  const res = { samples: {}, shots: {}, trajectory: [], closeFrame: null, domCloseFrame: null, errors: [], errs };
  const shotFrames = new Set(spec.shots || []);
  const sampleFrames = new Set(spec.samples || []);
  const shotDir = path.join(path.dirname(OUT), "orig_oracle_shots");
  fs.mkdirSync(shotDir, { recursive: true });
  // Setup: reset RNG to the frame-0 input word; optional pre-start click.
  await page.evaluate(({ word0, clickQuizOff }) => {
    window.__ORIG_RESET_RNG__(word0);
    window.__ORIG_PREV_IN__ = 0;
    if (clickQuizOff) { const b = document.getElementById("quizModeBtn"); if (b) b.click(); }
  }, { word0: spec.word0, clickQuizOff: !!spec.quizOff });
  const grab = async (f) => {
    res.samples[f] = await page.evaluate(domSnap);
    if (shotFrames.has(f)) {
      let pngBuf = null;
      for (let attempt = 0; attempt < 3 && !pngBuf; attempt++) {
        try { pngBuf = await page.screenshot({ type: "png", timeout: 60000 }); }
        catch (e) { if (attempt === 2) throw e; await page.waitForTimeout(250); }
      }
      fs.writeFileSync(path.join(shotDir, `${name}.f${String(f).padStart(4, "0")}.png`), pngBuf);
      const png = decodePng(pngBuf);
      const rgb = pngToRgb(png);
      res.shots[f] = {
        playerBodyFull: bodyFull(rgb),
        quizBlue: PIX.quizBlue(rgb), quizWhite: PIX.quizWhite(rgb),
        collisionRed: PIX.collisionRed(rgb), rampOrange: PIX.rampOrange(rgb), magnetRed: PIX.magnetRed(rgb),
        trafficYellow: PIX.trafficYellow(rgb), coinTrail: PIX.coinTrail(rgb), playerBody: PIX.playerBody(rgb),
        wreckedWhite: PIX.wreckedWhite(rgb), wreckedTitle: PIX.wreckedTitle(rgb), wreckedYellow: PIX.wreckedYellow(rgb),
        magChipOrange: PIX.magChipOrange(rgb),
      };
    }
  };
  let cur = -1;
  const stepTo = async (target) => {
    // step frames cur+1..target in-page in one evaluate
    await page.evaluate(({ a, b, masks }) => {
      for (let f = a; f <= b; f++) window.__ORIG_STEP__(masks[f] || 0);
    }, { a: cur + 1, b: target, masks: spec.masks });
    cur = target;
  };
  for (const f of [...sampleFrames].sort((a, b) => a - b)) {
    if (spec.trajectory) {
      if (cur < f) {
        const chunk = await page.evaluate(({ a, b, masks }) => {
          const txt = (id) => { const e = document.getElementById(id); return e ? (e.textContent || "").trim() : null; };
          const out = [];
          for (let x = a; x <= b; x++) {
            window.__ORIG_STEP__(masks[x] || 0);
            let lost = 0;
            for (const h of document.querySelectorAll("#hearts .heart")) {
              if (/(^|\s)lost(\s|$)/.test(h.className || "")) lost++;
            }
            const go = document.getElementById("gameover");
            const wrecked = !!go && !go.classList.contains("hidden") && go.style.display !== "none";
            out.push([x, txt("score"), txt("coinCount"), txt("speedVal"), lost, wrecked ? 1 : 0]);
          }
          return out;
        }, { a: cur + 1, b: f, masks: spec.masks });
        for (const r of chunk) res.trajectory.push(r);
        cur = f;
      }
    } else {
      await stepTo(f);
    }
    await grab(f);
  }
  if (spec.findCloseAfter != null) {
    // step frame by frame in-page until #quizWrap is hidden, recording the frame
    const start = cur;
    const close = await page.evaluate(({ a, b, masks, onlyAfter }) => {
      for (let f = a; f <= b; f++) {
        window.__ORIG_STEP__(masks[f] || 0);
        const w = document.getElementById("quizWrap");
        if (f > onlyAfter && w && getComputedStyle(w).display === "none") return f;
      }
      return null;
    }, { a: cur + 1, b: spec.findCloseAfter, masks: spec.masks, onlyAfter: spec.closeOnlyAfter || 0 });
    res.closeFrame = close;
    if (close != null) {
      cur = close;
      shotFrames.add(close);
      await grab(close);
      if (spec.shotsAfterClose) {
        const f2 = close + (spec.shotsAfterClose || 0);
        shotFrames.add(f2);
        await stepTo(f2);
        await grab(f2);
      }
    }
  }
  res.errors = await page.evaluate(() => window.__ORIG_ERRORS__ || []);
  res.errs = errs;
  await ctx.close();
  return res;
}

// masks from the gate's movie files (same word0 / pulses)
function masksFor(frames, word0, pulses) {
  const m = new Uint32Array(frames);
  m[0] = word0 >>> 0;
  for (const f of pulses || []) m[f] = (m[f] | 1) >>> 0;
  return Array.from(m);
}

// ---------------------------------------------------------------- cart side (gate artifacts)
function parseDomLog(file) {
  const text = fs.readFileSync(file, "utf8").replace(/\r/g, "");
  const secs = {}; let cur = null, pending = null;
  for (const line of text.split("\n")) {
    let m = /^DOM_DUMP_SAMPLE frame=(\d+)$/.exec(line);
    if (m) { pending = Number(m[1]); continue; }
    if (line.startsWith("DOM_DUMP elements=")) { cur = pending != null ? pending : "final"; pending = null; secs[cur] = { dom: [] }; continue; }
    if (line.startsWith("DOM_DUMP_END")) { cur = null; continue; }
    if (cur == null) continue;
    if (line.startsWith("DOM ")) {
      m = /^DOM idx=(\d+) tag=(\S+) id=(\S*) class="(.*?)" display=(\S+) text="(.*?)" value="(.*?)" full="(.*)"$/.exec(line);
      if (m) secs[cur].dom.push({ idx: +m[1], tag: m[2], id: m[3], cls: m[4], display: m[5], text: m[6], value: m[7], full: m[8] });
    }
  }
  return secs;
}
const byId = (sec, id) => sec ? sec.dom.find(e => e.id === id) : null;
const cartTiles = (sec) => sec ? sec.dom.filter(e => e.tag === "button" && e.cls.split(/\s+/).includes("q-tile")) : [];
const cartHearts = (sec) => sec ? sec.dom.filter(e => e.tag === "span" && e.cls.split(/\s+/).includes("heart")) : [];

function cartValues() {
  const v = {};
  const quizLog = parseDomLog(path.join(GATE, "quizdef.log"));
  const gameLog = parseDomLog(path.join(GATE, "game.log"));
  const magLog = parseDomLog(path.join(GATE, "magnet.log"));
  // quizdef
  const s690 = quizLog[690], s720 = quizLog[720], s780 = quizLog[780];
  const qt690 = byId(s690, "qText"), qg690 = byId(s690, "qGrid");
  v.quizQuestion = { qText: qt690 ? qt690.text : null, qGrid: qg690 ? qg690.full : null };
  const t720 = cartTiles(s720);
  const scoreText = (sec) => { const e = byId(sec, "score"); return e ? Number(e.text) : null; };
  const cls = (t) => t.cls.split(/\s+/);
  v.quizAnswer = {
    classes: t720.map(t => t.cls),
    correctIdx: t720.findIndex(t => cls(t).includes("correct")),
    revealIdx: t720.findIndex(t => cls(t).includes("reveal")),
    wrongIdx: t720.findIndex(t => cls(t).includes("wrong")),
    scoreBefore: scoreText(s690), scoreAfter: scoreText(s720),
    delta: (scoreText(s720) ?? 0) - (scoreText(s690) ?? 0),
  };
  const qw780 = byId(s780, "quizWrap");
  v.quizClosedAt780 = { open: qw780 ? qw780.display !== "none" && !qw780.cls.split(/\s+/).includes("hidden") : null, display: qw780 ? qw780.display : null };
  try {
    const rgb = ppmToRgb(path.join(GATE, "quizdef.ppm.f0780"));
    v.quizClosedPixels780 = { blue: PIX.quizBlue(rgb), white: PIX.quizWhite(rgb) };
  } catch (_) {}
  v.quizdef = {
    quizQuestion: v.quizQuestion, quizAnswer: v.quizAnswer,
    quizClosedAt780: v.quizClosedAt780, quizClosedPixels780: v.quizClosedPixels780,
    closeFrameNote: "gate cart run is 800 frames; 1700 ms timer at tick 701 => due tick 803 => closes at frame 802 (same timer rule on both sides)",
  };
  // game
  const g = (f) => gameLog[f];
  const heartsAt = (f) => {
    const hs = cartHearts(g(f));
    // DOM dumps can list the same #hearts subtree twice in one sample; keep the first 3 unique-by-idx entries.
    const uniq = []; const seen = new Set();
    for (const h of hs) { if (seen.has(h.idx)) continue; seen.add(h.idx); uniq.push(h); }
    return uniq;
  };
  const lostAt = (f) => heartsAt(f).filter(h => h.cls.split(/\s+/).includes("lost")).length;
  v.game = {
    heartsAt880: { n: heartsAt(880).length, lost: lostAt(880), score: byId(g(880), "score")?.text, coins: byId(g(880), "coinCount")?.text },
    at960: { lost: lostAt(960), redpop: PIX.collisionRed(ppmToRgb(path.join(GATE, "game.ppm.f0960"))), score: byId(g(960), "score")?.text, coins: byId(g(960), "coinCount")?.text },
    at1520: { ramp: PIX.rampOrange(ppmToRgb(path.join(GATE, "game.ppm.f1520"))), magnet: PIX.magnetRed(ppmToRgb(path.join(GATE, "game.ppm.f1520"))) },
    at1600: {
      traffic: PIX.trafficYellow(ppmToRgb(path.join(GATE, "game.ppm.f1600"))),
      coin: PIX.coinTrail(ppmToRgb(path.join(GATE, "game.ppm.f1600"))),
      body: PIX.playerBody(ppmToRgb(path.join(GATE, "game.ppm.f1600"))),
      lost: lostAt(1600),
    },
    at2599: {
      white: PIX.wreckedWhite(ppmToRgb(path.join(GATE, "game.ppm"))),
      title: PIX.wreckedTitle(ppmToRgb(path.join(GATE, "game.ppm"))),
      yellow: PIX.wreckedYellow(ppmToRgb(path.join(GATE, "game.ppm"))),
      overlay: byId(g(2599), "gameover") ? byId(g(2599), "gameover").display : null,
      overlayCls: byId(g(2599), "gameover")?.cls,
      finalScore: byId(g(2599), "finalScore")?.text,
      goDist: byId(g(2599), "goDist")?.text,
      goCoins: byId(g(2599), "goCoins")?.text,
      goTitle: byId(g(2599), "goTitle")?.text,
      lost: lostAt(2599), heartsN: heartsAt(2599).length,
    },
  };
  // magnet
  const m5920 = byId(magLog[1520], "magnetChip"), m5560 = byId(magLog[1560], "magnetChip");
  v.magnet = {
    at1520: {
      chipDisplay: m5920 ? m5920.display : null, chipCls: m5920?.cls,
      orange: PIX.magChipOrange(ppmToRgb(path.join(GATE, "magnet.ppm.f1520"))),
    },
    at1560: {
      chipDisplay: m5560 ? m5560.display : null, chipCls: m5560?.cls,
      timer: byId(magLog[1560], "magnetTVal")?.text,
      orange: PIX.magChipOrange(ppmToRgb(path.join(GATE, "magnet.ppm.f1560"))),
    },
    at1640: { timer: byId(magLog[1640], "magnetTVal")?.text, chipDisplay: byId(magLog[1640], "magnetChip")?.display },
    at1699: { timer: byId(magLog[1699], "magnetTVal")?.text, chipDisplay: byId(magLog[1699], "magnetChip")?.display },
  };
  return v;
}

// ---------------------------------------------------------------- main
const shaBefore = crypto.createHash("sha256").update(fs.readFileSync(SRC_PATH)).digest("hex");
const WORD0 = 0x00070100;
const scenarios = {
  quizdef: await runScenario("quizdef", {
    word0: WORD0, quizOff: false,
    masks: masksFor(860, WORD0, [700, 701]),
    samples: [600, 690, 720, 780],
    shots: [690, 720, 780],
    findCloseAfter: 840, closeOnlyAfter: 720, shotsAfterClose: 2,
  }),
  game: await runScenario("game", {
    word0: WORD0, quizOff: true, trajectory: true,
    masks: masksFor(2600, WORD0, []),
    samples: [880, 960, 1520, 1600, 2480, 2599],
    shots: [960, 1520, 1600, 2599],
  }),
  magnet: await runScenario("magnet", {
    word0: WORD0, quizOff: true,
    masks: masksFor(1700, WORD0, Array.from({ length: 180 }, (_, i) => 1460 + i)),
    samples: [1520, 1560, 1600, 1640, 1699],
    shots: [1520, 1560],
  }),
};
await browser.close();
server.close();
const shaAfter = crypto.createHash("sha256").update(fs.readFileSync(SRC_PATH)).digest("hex");

const q = scenarios.quizdef, gs = scenarios.game, ms = scenarios.magnet;
const q690 = q.samples[690], q720 = q.samples[720], q780 = q.samples[780];
const closeF = q.closeFrame;
const closeShot = closeF != null ? q.shots[closeF] : null;
const closeSnap = closeF != null ? q.samples[closeF] : null;
const orig = {
  quizdef: {
    question690: { qText: q690.qText, qGrid: q690.qGrid },
    answer720: {
      classes: q720.tiles.map(t => t.cls),
      correctIdx: q720.tiles.findIndex(t => t.cls.split(/\s+/).includes("correct")),
      revealIdx: q720.tiles.findIndex(t => t.cls.split(/\s+/).includes("reveal")),
      wrongIdx: q720.tiles.findIndex(t => t.cls.split(/\s+/).includes("wrong")),
      scoreBefore: Number(q690.score), scoreAfter: Number(q720.score),
      delta: Number(q720.score) - Number(q690.score),
    },
    at780: { open: q780.quizWrap && q780.quizWrap.display !== "none", display: q780.quizWrap?.display, pixels: q.shots[780] ? { blue: q.shots[780].quizBlue, white: q.shots[780].quizWhite } : null },
    closeFrame: closeF,
    closePixels: closeShot ? { blue: closeShot.quizBlue, white: closeShot.quizWhite } : null,
    closeSnapshot: closeSnap ? { display: closeSnap.quizWrap?.display, cls: closeSnap.quizWrap?.cls } : null,
    errors: q.errors, pageErrors: q.errs,
  },
  game: {
    at880: gs.samples[880],
    at960: { snap: gs.samples[960], pixels: { redpop: gs.shots[960]?.collisionRed } },
    at1520: { snap: gs.samples[1520], pixels: { ramp: gs.shots[1520]?.rampOrange, magnet: gs.shots[1520]?.magnetRed } },
    at1600: {
      snap: gs.samples[1600],
      pixels: { traffic: gs.shots[1600]?.trafficYellow, coin: gs.shots[1600]?.coinTrail, body: gs.shots[1600]?.playerBody, bodyFull: gs.shots[1600]?.playerBodyFull },
    },
    at2480: gs.samples[2480],
    trajectory: gs.trajectory,
    at2599: {
      snap: gs.samples[2599],
      pixels: { white: gs.shots[2599]?.wreckedWhite, title: gs.shots[2599]?.wreckedTitle, yellow: gs.shots[2599]?.wreckedYellow },
    },
    errors: gs.errors, pageErrors: gs.errs,
  },
  magnet: {
    at1520: { snap: ms.samples[1520], pixels: { orange: ms.shots[1520]?.magChipOrange } },
    at1560: { snap: ms.samples[1560], pixels: { orange: ms.shots[1560]?.magChipOrange } },
    at1640: ms.samples[1640], at1699: ms.samples[1699],
    errors: ms.errors, pageErrors: ms.errs,
  },
};
const cart = fs.existsSync(path.join(GATE, "game.log")) ? cartValues() : null;

// 24 rows: original value, cart value, agreement verdict (rule below)
const rows = [];
function add(id, line, check, origVal, cartVal, agree) {
  rows.push({ id, line, check, original: origVal, cart: cartVal, agree });
}
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const qOrig = orig.quizdef, qCart = cart?.quizdef, gOrig = orig.game, gCart = cart?.game, mOrig = orig.magnet, mCart = cart?.magnet;

add(1, "1033", "default Q1 question + answer tiles", qOrig.question690, qCart?.quizQuestion, eq(qOrig.question690.qText, qCart?.quizQuestion?.qText) && eq(qOrig.question690.qGrid, qCart?.quizQuestion?.qGrid));
add(2, "~1048", "default answer correct tile", { classes: qOrig.answer720.classes, revealIdx: qOrig.answer720.revealIdx, wrongIdx: qOrig.answer720.wrongIdx }, { classes: qCart?.quizAnswer.classes, revealIdx: qCart?.quizAnswer.revealIdx, wrongIdx: qCart?.quizAnswer.wrongIdx }, eq(qOrig.answer720.classes, qCart?.quizAnswer.classes));
add(3, "~1052", "default correct score delta", qOrig.answer720.delta, qCart?.quizAnswer.delta, qOrig.answer720.delta === qCart?.quizAnswer.delta);
add(4, "~1057", "default quiz closes after answer", { openAt780: qOrig.at780.open, closeFrame: qOrig.closeFrame }, { openAt780: qCart?.quizClosedAt780?.open, closeFrame: "not-run-to-close (run is 800f; 1700ms timeout => ~802)" }, qOrig.at780.open === qCart?.quizClosedAt780?.open);
add(5, "~1059", "default open tiles visible at f780 (timer not elapsed)", { openAt780: qOrig.at780.open, blueAt780: qOrig.at780.pixels?.blue, blueAtClose: qOrig.closePixels?.blue }, { openAt780: qCart?.quizClosedAt780?.open, blueAt780: qCart?.quizClosedPixels780?.blue }, (qOrig.at780.pixels?.blue >= 3000) === (qCart?.quizClosedPixels780?.blue >= 3000) && qOrig.at780.open === qCart?.quizClosedAt780?.open);
add(6, "~1060", "default open panel visible at f780 (timer not elapsed)", { openAt780: qOrig.at780.open, whiteAt780: qOrig.at780.pixels?.white, whiteAtClose: qOrig.closePixels?.white }, { openAt780: qCart?.quizClosedAt780?.open, whiteAt780: qCart?.quizClosedPixels780?.white }, (qOrig.at780.pixels?.white >= 30000) === (qCart?.quizClosedPixels780?.white >= 30000) && qOrig.at780.open === qCart?.quizClosedAt780?.open);
add(7, "1092", "no heart lost by f960 (original)", { lost: gOrig.at960.snap.heartsLost, heartsLostAt880: gOrig.at880.heartsLost, heartsLostAt1600: gOrig.at1600.snap.heartsLost, heartsLostAt2599: gOrig.at2599.snap.heartsLost }, { lost: gCart?.at960.lost, lostAt1600: gCart?.at1600.lost, lostAt2599: gCart?.at2599.lost }, gOrig.at960.snap.heartsLost === gCart?.at960.lost);
add(8, "1096", "no collision pop at f960 (original)", gOrig.at960.pixels.redpop, gCart?.at960.redpop, (gOrig.at960.pixels.redpop >= 30) === (gCart?.at960.redpop >= 30));
add(9, "1101", "ramp wedge rendered at f1520 (original)", gOrig.at1520.pixels.ramp, gCart?.at1520.ramp, (gOrig.at1520.pixels.ramp >= 50) === (gCart?.at1520.ramp >= 50));
add(10, "1102", "no magnet pickup item at f1520 (original)", gOrig.at1520.pixels.magnet, gCart?.at1520.magnet, (gOrig.at1520.pixels.magnet >= 60) === (gCart?.at1520.magnet >= 60));
add(11, "1110", "traffic car yellow (f1600)", gOrig.at1600.pixels.traffic, gCart?.at1600.traffic, (gOrig.at1600.pixels.traffic >= 150) === (gCart?.at1600.traffic >= 150));
add(12, "1111", "coin trail (f1600)", gOrig.at1600.pixels.coin, gCart?.at1600.coin, (gOrig.at1600.pixels.coin >= 40) === (gCart?.at1600.coin >= 40));
add(13, "1112", "player car red body (f1600)", gOrig.at1600.pixels.body, gCart?.at1600.body, (gOrig.at1600.pixels.body >= 200) === (gCart?.at1600.body >= 200));
add(14, "1124", "Wrecked card absent at f2599 (original)", gOrig.at2599.pixels.white, gCart?.at2599.white, (gOrig.at2599.pixels.white < 50000) === (gCart?.at2599.white < 50000));
add(15, "1125", "Wrecked title absent at f2599 (original)", gOrig.at2599.pixels.title, gCart?.at2599.title, (gOrig.at2599.pixels.title < 1000) === (gCart?.at2599.title < 1000));
add(16, "1126", "Wrecked score text absent at f2599 (original)", gOrig.at2599.pixels.yellow, gCart?.at2599.yellow, (gOrig.at2599.pixels.yellow < 1500) === (gCart?.at2599.yellow < 1500));
add(17, "1134", "Wrecked overlay display (f2599)", gOrig.at2599.snap.gameover, { display: gCart?.at2599.overlay, cls: gCart?.at2599.overlayCls }, eq(gOrig.at2599.snap.gameover?.display, gCart?.at2599.overlay));
add(18, "1137", "Wrecked final score stat (f2599)", gOrig.at2599.snap.finalScore, gCart?.at2599.finalScore, eq(gOrig.at2599.snap.finalScore, gCart?.at2599.finalScore));
add(19, "1138", "Wrecked distance stat (f2599)", gOrig.at2599.snap.goDist, gCart?.at2599.goDist, eq(gOrig.at2599.snap.goDist, gCart?.at2599.goDist));
add(20, "1139", "Wrecked coins stat (f2599)", gOrig.at2599.snap.goCoins, gCart?.at2599.goCoins, eq(gOrig.at2599.snap.goCoins, gCart?.at2599.goCoins));
add(21, "1141", "Wrecked all hearts lost false; 1 heart lost by f2599 (original)", { lost: gOrig.at2599.snap.heartsLost, allLost: gOrig.at2599.snap.heartsLost === 3 }, { lost: gCart?.at2599.lost, allLost: gCart?.at2599.lost === 3 }, gOrig.at2599.snap.heartsLost === gCart?.at2599.lost && (gOrig.at2599.snap.heartsLost === 3) === (gCart?.at2599.lost === 3));
add(22, "1155", "magnet chip stays hidden at f1560 (original)", { display: mOrig.at1560.snap.magnetChip?.display, cls: mOrig.at1560.snap.magnetChip?.cls }, { display: mCart?.at1560.chipDisplay, cls: mCart?.at1560.chipCls }, eq(mOrig.at1560.snap.magnetChip?.display === "none" && mOrig.at1560.snap.magnetChip?.inClass, mCart?.at1560.chipDisplay === "none" && (mCart?.at1560.chipCls || "").split(/\s+/).includes("hidden")));
add(23, "1156", "magnet timer stays 0 at f1560 (original)", mOrig.at1560.snap.magnetT, mCart?.at1560.timer, eq(mOrig.at1560.snap.magnetT, mCart?.at1560.timer));
add(24, "1160", "magnet chip orange border absent at f1560 (original)", { orange: mOrig.at1560.pixels.orange, orangeBefore1520: mOrig.at1520.pixels.orange }, { orange: mCart?.at1560.orange, orangeBefore1520: mCart?.at1520.orange }, (mOrig.at1560.pixels.orange < 150) === (mCart?.at1560.orange < 150));

// Oracle sabotage hooks (gate teeth): corrupt one measured original value so
// the comparison must report a divergence; the gate asserts the marker landed.
const ORA_SAB = process.env.TURBO_ORACLE_SABOTAGE || "";
if (ORA_SAB === "row") {
  const r = rows.find(x => x.id === 1);
  if (r) {
    r.cart = { qText: r.cart?.qText, qGrid: r.cart?.qGrid };
    r.cart.qText = "SABOTAGE + ?";
    r.agree = eq(r.original.qText, r.cart.qText) && eq(r.original.qGrid, r.cart.qGrid);
    console.log("ORACLE SABOTAGE landed: row 1 cart qText mutated");
  } else console.log("ORACLE SABOTAGE NOT LANDED: row 1 missing");
}
if (ORA_SAB === "trajectory") {
  const tr0 = orig.game.trajectory;
  if (tr0 && tr0[1000]) {
    tr0[1000][1] = String(Number(tr0[1000][1]) + 1);
    console.log("ORACLE SABOTAGE landed: original trajectory frame 1000 score +1");
  } else console.log("ORACLE SABOTAGE NOT LANDED: frame 1000 missing");
}
const cartTraj = cartTrajectoryFromLog(path.join(GATE, "game.log"));
const trajectory = compareTrajectory(orig.game.trajectory, cartTraj);
trajectory.sabotage = ORA_SAB || null;

const artifact = {
  generatedAt: new Date().toISOString(),
  source: { path: "demo/turbo_rush/turbo_rush_source.html", sha256Before: shaBefore, sha256After: shaAfter, pinned: SRC_SHA, unchanged: shaBefore === shaAfter && shaBefore === SRC_SHA },
  gateDir: GATE,
  cartSha256: fs.existsSync(path.join(REPO, "turbo_rush/turbo_rush_html.libyte")) ? crypto.createHash("sha256").update(fs.readFileSync(path.join(REPO, "turbo_rush/turbo_rush_html.libyte"))).digest("hex") : null,
  original: orig,
  cart,
  trajectory: {
    source: "original page: live Chromium per-frame HUD (score, coins, speed, hearts lost, wrecked) frames 0..2599; cart: game.log DOM_DUMP_SAMPLE frames 0..2599",
    rule: "0 divergence over all 2600 frames on (score, coins, speed, heartsLost, wrecked)",
    frames: trajectory.frames,
    compared: trajectory.compared,
    divergenceCount: trajectory.divergenceCount,
    divergences: trajectory.divergences,
    sabotage: trajectory.sabotage,
  },
  cartTrajectory: cartTraj,
  rows,
  divergences: rows.filter(r => !r.agree).map(r => ({ id: r.id, line: r.line, check: r.check, original: r.original, cart: r.cart })),
};
fs.writeFileSync(OUT, JSON.stringify(artifact, null, 1));
console.log("ORACLE source unchanged:", artifact.source.unchanged, "sha", shaBefore);
console.log("ORACLE cart sha:", artifact.cartSha256);
for (const r of rows) {
  console.log(`${r.agree ? "AGREE" : "DIVERGE"} row ${String(r.id).padStart(2)} L${r.line} ${r.check}: original=${JSON.stringify(r.original)} cart=${JSON.stringify(r.cart)}`);
}
console.log(`ORACLE rows=${rows.length} agree=${rows.filter(r => r.agree).length} diverge=${rows.filter(r => !r.agree).length}`);
console.log(`ORACLE trajectory frames=${trajectory.frames} compared=${trajectory.compared} divergences=${trajectory.divergenceCount}` + (trajectory.divergences.length ? " first=" + JSON.stringify(trajectory.divergences[0]) : ""));
console.log("ORACLE artifact:", OUT);
process.exit(rows.every(r => r.agree) && trajectory.frames === 2600 && trajectory.divergenceCount === 0 ? 0 : 3);
