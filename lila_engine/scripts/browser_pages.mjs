// scripts/browser_pages.mjs — real headless Chromium gate for the web pages.
//
// Every page is served over local HTTP (never file://), opened in Playwright
// Chromium, and driven with real pointer/keyboard/clipboard input. Any page
// error, console error or HTTP >= 400 response fails the leg. Each leg also
// has an anti-vacuous sabotage twin: the server swaps in a mutated copy of the
// page (bad id / broken call), the script first asserts the mutation reached
// the served bytes, then asserts the same leg FAILS on it.
//
// Usage: node browser_pages.mjs --repo <lila_engine> --export <export dir>
//                               [--web <web dir>] [--shots <dir>] [--only <leg>]
// Exit code 0 only when every normal leg passes and every sabotage leg is
// proven to land and fail.

import http from "node:http";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";

// Playwright is installed outside the repo on CI/cloud machines; ESM ignores
// NODE_PATH, so resolve it through createRequire from the known node_modules
// dirs (NODE_PATH is exported by test_browser_pages.sh).
const require = createRequire(import.meta.url);
let chromium = null;
{
  const dirs = [
    process.env.LILA_PLAYWRIGHT_DIR,
    ...(process.env.NODE_PATH || "").split(path.delimiter),
    "playwright",
  ].filter(Boolean);
  for (const d of dirs) {
    try { ({ chromium } = require(d === "playwright" ? d : path.join(d, "playwright"))); break; } catch (_) {}
  }
}
if (!chromium) {
  console.error("browser_pages: cannot load playwright (set LILA_PLAYWRIGHT_DIR or NODE_PATH)");
  process.exit(2);
}

function arg(name, dflt) {
  const i = process.argv.indexOf("--" + name);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : dflt;
}
const REPO = path.resolve(arg("repo", path.resolve(path.dirname(new URL(import.meta.url).pathname), "..")));
const WEB = path.resolve(arg("web", path.join(REPO, "web")));
const EXPORT = arg("export", "");
const SHOTS = arg("shots", "");
const ONLY = arg("only", "");
if (!EXPORT) { console.error("browser_pages: --export <dir> is required"); process.exit(2); }
if (SHOTS) fs.mkdirSync(SHOTS, { recursive: true });

const GW = 128, GH = 96;
const CAM = [28, 12, -40];
// Documented Mosaic camera law (docs/EDITOR_GIZMO.md), reproduced here so the
// gate knows where the gizmo handles should be without asking the page.
function project(p) {
  const dz = p[2] - CAM[2];
  const u = (p[0] - CAM[0]) / dz;
  const v = (p[1] - CAM[1]) / dz;
  return [((u + 1) / (2 / GW)) - 0.5, ((0.75 - v) / (2 * 0.75 / GH)) - 0.5];
}
function posOf(toml, name) {
  const chunk = toml.split("[[node]]").find((s) => s.includes(`name = "${name}"`));
  if (!chunk) return null;
  const m = chunk.match(/position = \[([^\]]+)\]/);
  return m ? m[1].split(",").map(Number) : null;
}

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
  const ch = ct === 6 ? 4 : ct === 2 ? 3 : ct === 0 ? 1 : 4;
  const raw = zlib.inflateSync(Buffer.concat(idat));
  const stride = w * ch;
  const out = Buffer.alloc(h * stride);
  let prev = Buffer.alloc(stride);
  for (let y = 0; y < h; y++) {
    const f = raw[y * (stride + 1)];
    const line = Buffer.from(raw.subarray(y * (stride + 1) + 1, y * (stride + 1) + 1 + stride));
    if (f === 1) { for (let x = ch; x < stride; x++) line[x] = (line[x] + line[x - ch]) & 255; }
    else if (f === 2) { for (let x = 0; x < stride; x++) line[x] = (line[x] + prev[x]) & 255; }
    else if (f === 3) {
      for (let x = 0; x < stride; x++) {
        const a = x >= ch ? line[x - ch] : 0;
        line[x] = (line[x] + ((a + prev[x]) >> 1)) & 255;
      }
    } else if (f === 4) {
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
function pngStats(png) {
  let nonblack = 0, white = 0;
  const cols = new Set();
  for (let i = 0; i < png.data.length; i += png.ch) {
    const r = png.data[i], g = png.data[i + 1], b = png.data[i + 2];
    if (r + g + b > 24) nonblack++;
    if (r > 245 && g > 245 && b > 245) white++;
    if (cols.size < 20000) cols.add((r << 16) | (g << 8) | b);
  }
  return { w: png.w, h: png.h, nonblack, white, uniq: cols.size };
}

// ---------------------------------------------------------------- HTTP server
const MIME = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
  ".wasm": "application/wasm", ".json": "application/json", ".txt": "text/plain; charset=utf-8",
  ".ts": "text/plain; charset=utf-8", ".libyte": "application/octet-stream",
  ".png": "image/png", ".svg": "image/svg+xml", ".ico": "image/x-icon",
};
const roots = [["/web/", WEB], ["/export/", path.resolve(EXPORT)], ["/repo/", REPO]];
const mutations = new Map(); // pathname -> {body, marker, hits}
const served = new Map();    // pathname -> count

const server = http.createServer((req, res) => {
  const u = decodeURIComponent(new URL(req.url, "http://x").pathname);
  if (u === "/favicon.ico") { res.writeHead(204); res.end(); return; }
  let file = null;
  for (const [prefix, dir] of roots) {
    if (u === prefix || u.startsWith(prefix)) {
      let rel = u.slice(prefix.length);
      if (rel === "") rel = "index.html";
      file = path.join(dir, rel);
      break;
    }
  }
  if (!file) { res.writeHead(404); res.end("not found"); return; }
  const m = mutations.get(u);
  if (m) {
    m.hits++; served.set(u, (served.get(u) || 0) + 1);
    res.writeHead(200, { "content-type": MIME[path.extname(file)] || "application/octet-stream" });
    res.end(m.body);
    return;
  }
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404, { "content-type": "text/plain" }); res.end("not found"); return; }
    res.writeHead(200, { "content-type": MIME[path.extname(file)] || "application/octet-stream" });
    res.end(data);
  });
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;

const browser = await chromium.launch({
  args: ["--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-dev-shm-usage"],
});

// ---------------------------------------------------------------- helpers
function newRec(name) {
  const r = {
    name, pass: 0, fail: 0, skipped: 0, fails: [], notes: [], errs: new Set(),
    ok(n, cond, detail = "") {
      if (cond) { r.pass++; } else { r.fail++; r.fails.push(n + (detail ? " — " + detail : "")); }
    },
    skip(n, detail = "") { r.skipped++; r.notes.push("SKIP " + n + (detail ? " — " + detail : "")); },
    error(msg) {
      const m = String(msg).slice(0, 240);
      if (r.errs.has(m)) return;
      r.errs.add(m); r.fail++; r.fails.push("ERROR " + m);
    },
  };
  return r;
}

async function openPage(rec, opts) {
  const { url, width = 1280, height = 860, dsf = 1, perms = [], wait = 0 } = opts;
  const ctx = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: dsf, permissions: perms });
  // Any non-local request (e.g. demo/turbo_rush Google Fonts) is answered with
  // an empty local response so the gate is offline-safe and logs no errors.
  let external = 0;
  await ctx.route("**/*", (route) => {
    const u = route.request().url();
    if (!u.startsWith(base)) {
      external++;
      const rt = route.request().resourceType();
      return route.fulfill({ status: 200, contentType: rt === "stylesheet" ? "text/css" : "text/plain", body: "" });
    }
    return route.continue();
  });
  const page = await ctx.newPage();
  const logs = [];
  page.on("pageerror", (e) => rec.error("pageerror: " + String(e.message).split("\n")[0]));
  page.on("console", (m) => {
    const t = m.text();
    logs.push(m.type() + ": " + t);
    if (m.type() === "error") rec.error("console.error: " + t);
  });
  page.on("response", (r) => { if (r.status() >= 400) rec.error("HTTP " + r.status() + " " + r.url().replace(base, "")); });
  try { await page.goto(base + url, { waitUntil: "load", timeout: 30000 }); }
  catch (e) { rec.error("goto " + url + " failed: " + e.message.split("\n")[0]); }
  if (wait) await page.waitForTimeout(wait);
  return { ctx, page, logs, get external() { return external; } };
}

const canvasStats = (page, id) => page.evaluate((id) => {
  const c = document.getElementById(id);
  if (!c) return null;
  const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
  let nonblack = 0, white = 0; const cols = new Set();
  for (let i = 0; i < d.length; i += 4) {
    const r = d[i], g = d[i + 1], b = d[i + 2];
    if (r + g + b > 24) nonblack++;
    if (r > 245 && g > 245 && b > 245) white++;
    if (cols.size < 20000) cols.add((r << 16) | (g << 8) | b);
  }
  return { w: c.width, h: c.height, nonblack, white, uniq: cols.size };
}, id);

const canvasHash = (page, id) => page.evaluate((id) => {
  const c = document.getElementById(id);
  if (!c) return null;
  const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
  let h = 0;
  for (let i = 0; i < d.length; i += 4) h = (h * 31 + d[i] * 3 + d[i + 1] * 5 + d[i + 2] * 7) >>> 0;
  return h;
}, id);

function shotFile(name) {
  if (!SHOTS) return null;
  return path.join(SHOTS, name);
}

// ---------------------------------------------------------------- legs
async function legIndex(rec) {
  const { ctx, page } = await openPage(rec, { url: "/web/index.html?game=turbo_rush_s3.libyte", width: 1000, height: 760, wait: 400 });
  try {
    await page.waitForFunction(() => {
      const h = document.getElementById("hud");
      const m = h && /frame\s+(\d+)/.exec(h.textContent);
      return m && parseInt(m[1], 10) > 0;
    }, null, { timeout: 15000 }).catch(() => {});
    const hud = ((await page.locator("#hud").textContent().catch(() => "")) || "").replace(/\s+/g, " ");
    const m = hud.match(/frame\s+(\d+)/); const n0 = m ? +m[1] : 0;
    rec.ok("index: HUD reports a running frame loop", n0 > 0, "hud=" + hud.slice(0, 80));
    rec.ok("index: HUD shows zero dropped/denied draw calls", /dropped 0/.test(hud) && /denied 0/.test(hud), hud.slice(0, 80));
    const st = await canvasStats(page, "screen");
    rec.ok("index: 512x512 canvas draws a real non-blank scene", !!st && st.w === 512 && st.h === 512 && st.nonblack > 10000 && st.uniq >= 100 && st.white < st.nonblack, JSON.stringify(st));
    await page.waitForTimeout(500);
    const hud2 = (await page.locator("#hud").textContent()) || "";
    const m2 = hud2.match(/frame\s+(\d+)/); const n1 = m2 ? +m2[1] : 0;
    rec.ok("index: frame counter advances in real time", n1 > n0, `${n0} -> ${n1}`);
    const h0 = await canvasHash(page, "screen");
    await page.keyboard.down("ArrowRight"); await page.waitForTimeout(140); await page.keyboard.up("ArrowRight"); await page.waitForTimeout(350);
    const h1 = await canvasHash(page, "screen");
    rec.ok("index: keyboard input keeps the game loop running", h1 !== h0 && ((await page.locator("#banner").textContent()) || "").trim() === "", `${h0} -> ${h1}`);
    const sf = shotFile("index.png"); if (sf) await page.screenshot({ path: sf });
  } finally { await ctx.close(); }
}

async function legTurboFrozen(rec) {
  const read = async () => {
    const { ctx, page } = await openPage(rec, { url: "/web/turbo_rush.html?auto=1&frame=150", width: 900, height: 700, wait: 200 });
    try {
      await page.waitForFunction(() => window.__LILA_DEMO__ && window.__LILA_DEMO__.ready === true, null, { timeout: 15000 }).catch(() => {});
      return {
        d: await page.evaluate(() => (window.__LILA_DEMO__ ? JSON.parse(JSON.stringify(window.__LILA_DEMO__)) : null)),
        st: await canvasStats(page, "screen"),
        hudFrame: ((await page.locator("#hud-frame").textContent().catch(() => "")) || "").trim(),
        hud: ((await page.locator("#hud").textContent().catch(() => "")) || "").replace(/\s+/g, " "),
        shot: await page.screenshot(),
      };
    } finally { await ctx.close(); }
  };
  const a = await read();
  const d = a.d;
  rec.ok("turbo: __LILA_DEMO__ reports ready", !!d && d.ready === true, JSON.stringify(d && { ready: d.ready, frame: d.frame }));
  rec.ok("turbo: frozen at frame 150 (framesRun 151, seed 7)", !!d && d.frame === 150 && d.framesRun === 151 && d.seed === 7 && d.auto === true, JSON.stringify(d && { frame: d.frame, framesRun: d.framesRun, seed: d.seed, auto: d.auto }));
  rec.ok("turbo: screen 512x384 with rows written", !!d && d.width === 512 && d.height === 384 && d.rows > 0, JSON.stringify(d && { w: d.width, h: d.height, rows: d.rows }));
  rec.ok("turbo: state hash equals native 0x4A529B660BDE761B", !!d && d.stateHash === "4A529B660BDE761B", d && d.stateHash);
  const st = a.st;
  rec.ok("turbo: canvas pixel sample is a real scene (not blank, not white)", !!st && st.w === 512 && st.h === 384 && st.nonblack > 150000 && st.uniq >= 200 && st.white > 20 && st.white < st.nonblack * 0.2, JSON.stringify(st));
  rec.ok("turbo: HUD shows frame 150 and race values", a.hudFrame === "150" && /SPD/.test(a.hud) && /SCORE/.test(a.hud), `frame=${a.hudFrame} hud=${a.hud.slice(0, 70)}`);
  if (SHOTS) fs.writeFileSync(shotFile("turbo_rush_150.png"), a.shot);
  const b = await read();
  rec.ok("turbo: a second real-browser load gives the same state hash", !!b.d && b.d.stateHash === "4A529B660BDE761B", b.d && b.d.stateHash);
}

async function legTurboLive(rec) {
  const { ctx, page } = await openPage(rec, { url: "/web/turbo_rush.html", width: 900, height: 700, wait: 300 });
  try {
    await page.waitForFunction(() => window.__LILA_DEMO__ && window.__LILA_DEMO__.ready === true && window.__LILA_DEMO__.frame > 5, null, { timeout: 15000 }).catch(() => {});
    const d0 = await page.evaluate(() => { const d = window.__LILA_DEMO__; return d ? { frame: d.frame, hash: d.stateHash } : null; });
    rec.ok("turbo live: rAF loop runs without ?auto", !!d0 && d0.frame > 5, JSON.stringify(d0));
    const h0 = await canvasHash(page, "screen");
    await page.keyboard.down("KeyX"); await page.waitForTimeout(140); await page.keyboard.up("KeyX"); await page.waitForTimeout(700);
    const d1 = await page.evaluate(() => { const d = window.__LILA_DEMO__; return d ? { frame: d.frame, hash: d.stateHash } : null; });
    const h1 = await canvasHash(page, "screen");
    rec.ok("turbo live: frames advance and a real KeyX starts the race (state hash changes)", !!d1 && d1.frame > d0.frame && d1.hash !== d0.hash, JSON.stringify({ f0: d0 && d0.frame, f1: d1 && d1.frame, h0: d0 && d0.hash, h1: d1 && d1.hash }));
    rec.ok("turbo live: canvas keeps drawing distinct frames", h0 !== null && h0 !== h1, `${h0} -> ${h1}`);
  } finally { await ctx.close(); }
}

async function legUiPreview(rec) {
  // --- DPR 1: scaling, pointer, wheel, drag, keyboard focus order, text, clipboard
  {
    const { ctx, page } = await openPage(rec, { url: "/web/ui_preview.html", width: 1000, height: 720, perms: ["clipboard-read", "clipboard-write"], wait: 500 });
    try {
      const cv = page.locator("#screen");
      let rect = await cv.boundingBox();
      const size = await page.evaluate(() => { const c = document.getElementById("screen"); const r = c.getBoundingClientRect(); return { bw: c.width, bh: c.height, cw: r.width, ch: r.height, dpr: devicePixelRatio }; });
      rec.ok("ui_preview: canvas backing = round(CSS x DPR) at DPR 1", size.dpr === 1 && size.bw === Math.round(size.cw * size.dpr) && size.bh === Math.round(size.ch * size.dpr), JSON.stringify(size));
      rec.ok("ui_preview: canvas keeps its 4:3 CSS aspect", !!rect && Math.abs(rect.width / rect.height - 4 / 3) < 0.02, rect ? `css ${rect.width}x${rect.height}` : "no rect");
      const st0 = await canvasStats(page, "screen");
      rec.ok("ui_preview: UI frame is non-blank", !!st0 && st0.nonblack > 2000 && st0.uniq >= 8, JSON.stringify(st0));

      const UW = 64, UH = 48;
      const g = (r, x, y) => [r.x + (x / UW) * r.width, r.y + (y / UH) * r.height];
      const clickG = async (x, y) => { const [cx, cy] = g(rect, x, y); await page.mouse.click(cx, cy); await page.waitForTimeout(170); };

      const hBase = await canvasHash(page, "screen");
      await clickG(16, 5.5);
      const hOpen = await canvasHash(page, "screen");
      await clickG(16, 5.5);
      const hClosed = await canvasHash(page, "screen");
      rec.ok("ui_preview: pointer click toggles the select and closes back to baseline", hOpen !== hBase && hClosed === hBase, `${hBase} / ${hOpen} / ${hClosed}`);
      await clickG(25.33, 43);
      const hTabs = await canvasHash(page, "screen");
      rec.ok("ui_preview: pointer click on the tabs changes the frame", hTabs !== hBase, `${hBase} -> ${hTabs}`);
      await clickG(47, 26);
      const hSlider = await canvasHash(page, "screen");
      rec.ok("ui_preview: pointer click on the slider changes the frame", hSlider !== hTabs, `${hTabs} -> ${hSlider}`);
      const [sx, sy] = g(rect, 16, 15.5);
      await page.mouse.move(sx, sy); await page.mouse.wheel(0, 120); await page.waitForTimeout(180);
      const hWheel = await canvasHash(page, "screen");
      rec.ok("ui_preview: wheel over the scroll area changes the frame", hWheel !== hSlider, `${hSlider} -> ${hWheel}`);

      // drag inside the scroll widget (pointer capture + move)
      await page.reload({ waitUntil: "load" }); await page.waitForTimeout(450);
      rect = await cv.boundingBox();
      const hDrag0 = await canvasHash(page, "screen");
      const [ax, ay] = g(rect, 16, 17), [bx, by] = g(rect, 16, 11);
      await page.mouse.move(ax, ay); await page.mouse.down(); await page.waitForTimeout(60);
      await page.mouse.move(bx, by, { steps: 5 }); await page.waitForTimeout(100); await page.mouse.up(); await page.waitForTimeout(170);
      const hDrag1 = await canvasHash(page, "screen");
      rec.ok("ui_preview: drag inside the scroll area changes the frame", hDrag1 !== hDrag0, `${hDrag0} -> ${hDrag1}`);

      // keyboard focus order with short taps (must not be dropped between frames)
      await page.reload({ waitUntil: "load" }); await page.waitForTimeout(450);
      rect = await cv.boundingBox();
      const tap = async (code, shift = false) => {
        if (shift) await page.keyboard.down("Shift");
        await page.keyboard.down(code); await page.waitForTimeout(60); await page.keyboard.up(code);
        if (shift) await page.keyboard.up("Shift");
        await page.waitForTimeout(170);
      };
      const hK0 = await canvasHash(page, "screen");
      await tap("Tab"); const hK1 = await canvasHash(page, "screen");
      rec.ok("ui_preview: a short real Tab tap moves UI focus to the first control", hK1 !== hK0, `${hK0} -> ${hK1}`);
      await tap("Tab"); const hK2 = await canvasHash(page, "screen");
      rec.ok("ui_preview: second Tab moves focus to the next control", hK2 !== hK1 && hK2 !== hK0, `${hK1} -> ${hK2}`);
      await tap("Tab", true); const hK3 = await canvasHash(page, "screen");
      rec.ok("ui_preview: Shift+Tab moves focus back", hK3 === hK1, `${hK3} vs ${hK1}`);

      // text focus and typing
      await page.reload({ waitUntil: "load" }); await page.waitForTimeout(450);
      rect = await cv.boundingBox();
      const hT0 = await canvasHash(page, "screen");
      await clickG(16, 25.5);
      const hT1 = await canvasHash(page, "screen");
      for (const ch of "hello") { await page.keyboard.down(ch); await page.waitForTimeout(34); await page.keyboard.up(ch); await page.waitForTimeout(34); }
      await page.waitForTimeout(170);
      const hT2 = await canvasHash(page, "screen");
      rec.ok("ui_preview: click focuses the text control and typed characters change the frame", hT1 !== hT0 && hT2 !== hT1, `${hT0} / ${hT1} / ${hT2}`);
      await tap("Tab");
      const hT3 = await canvasHash(page, "screen");
      rec.ok("ui_preview: Tab leaves the text control and moves focus", hT3 !== hT2, `${hT2} -> ${hT3}`);

      // clipboard (if this browser context grants it on localhost)
      let clipOk = false, clipWhy = "";
      try {
        const r = await page.evaluate(async () => {
          if (!navigator.clipboard || !window.isSecureContext) return { ok: false, why: "no clipboard API or insecure context" };
          await navigator.clipboard.writeText("lila-browser-gate");
          const t = await navigator.clipboard.readText();
          return { ok: t === "lila-browser-gate", why: t };
        });
        clipOk = r.ok; clipWhy = r.why;
      } catch (e) { clipWhy = e.message; }
      if (clipOk) rec.ok("ui_preview: clipboard write/read round-trip on localhost", true);
      else if (/permission|denied|not allowed|no clipboard/i.test(clipWhy)) rec.skip("ui_preview: clipboard (permission not granted here)", clipWhy);
      else rec.ok("ui_preview: clipboard write/read round-trip on localhost", false, clipWhy);
      const sf = shotFile("ui_preview.png"); if (sf) await page.screenshot({ path: sf });
    } finally { await ctx.close(); }
  }
  // --- DPR 2: backing store doubles, click mapping still correct, resize refits
  {
    const { ctx, page } = await openPage(rec, { url: "/web/ui_preview.html", width: 1000, height: 720, dsf: 2, wait: 500 });
    try {
      const size = await page.evaluate(() => { const c = document.getElementById("screen"); const r = c.getBoundingClientRect(); return { bw: c.width, bh: c.height, cw: r.width, ch: r.height, dpr: devicePixelRatio }; });
      rec.ok("ui_preview: DPR 2 backing = round(CSS x 2)", size.dpr === 2 && size.bw === Math.round(size.cw * 2) && size.bh === Math.round(size.ch * 2), JSON.stringify(size));
      let rect = await page.locator("#screen").boundingBox();
      const h0 = await canvasHash(page, "screen");
      await page.mouse.click(rect.x + (16 / 64) * rect.width, rect.y + (5.5 / 48) * rect.height);
      await page.waitForTimeout(180);
      const h1 = await canvasHash(page, "screen");
      rec.ok("ui_preview: pointer mapping is correct at DPR 2", h1 !== h0, `${h0} -> ${h1}`);
      await page.setViewportSize({ width: 520, height: 600 }); await page.waitForTimeout(550);
      const s2 = await page.evaluate(() => { const c = document.getElementById("screen"); const r = c.getBoundingClientRect(); return { bw: c.width, bh: c.height, cw: r.width, ch: r.height, dpr: devicePixelRatio }; });
      rec.ok("ui_preview: canvas backing refits after a viewport resize (DPR 2)", s2.bw < size.bw && s2.bw === Math.round(s2.cw * 2) && s2.bh === Math.round(s2.ch * 2), JSON.stringify(s2));
      await page.reload({ waitUntil: "load" }); await page.waitForTimeout(500);
      rect = await page.locator("#screen").boundingBox();
      const hb = await canvasHash(page, "screen");
      await page.mouse.click(rect.x + (16 / 64) * rect.width, rect.y + (5.5 / 48) * rect.height);
      await page.waitForTimeout(180);
      const ha = await canvasHash(page, "screen");
      rec.ok("ui_preview: click still hits the select after resize", ha !== hb, `${hb} -> ${ha}`);
    } finally { await ctx.close(); }
  }
}

async function legEditorApp(rec) {
  const openApp = async () => {
    const o = await openPage(rec, { url: "/web/editor_app.html", width: 1280, height: 860, perms: ["clipboard-read", "clipboard-write"], wait: 200 });
    const { page } = o;
    await page.waitForFunction(() => document.getElementById("tt-toggle") && document.getElementById("viewport") && document.getElementById("panel"), null, { timeout: 15000 }).catch(() => {});
    await page.waitForTimeout(900);
    const rect = await page.locator("#viewport").boundingBox();
    const prect = await page.locator("#panel").boundingBox();
    const cc = (gp) => [rect.x + (gp[0] / GW) * rect.width, rect.y + (gp[1] / GH) * rect.height];
    const pc = async (lx, ly) => { await page.mouse.click(prect.x + (lx / 64) * prect.width, prect.y + (ly / 48) * prect.height); await page.waitForTimeout(100); };
    const tap = async (code, ms = 70) => { await page.keyboard.down(code); await page.waitForTimeout(ms); await page.keyboard.up(code); await page.waitForTimeout(190); };
    const chord = async (mods, code) => {
      for (const m of mods) await page.keyboard.down(m);
      await page.keyboard.down(code); await page.waitForTimeout(90); await page.keyboard.up(code);
      for (const m of [...mods].reverse()) await page.keyboard.up(m);
      await page.waitForTimeout(270);
    };
    const save = async () => {
      await page.keyboard.down("Control"); await page.waitForTimeout(60);
      await page.keyboard.down("KeyS"); await page.waitForTimeout(80); await page.keyboard.up("KeyS");
      await page.waitForTimeout(40); await page.keyboard.up("Control"); await page.waitForTimeout(300);
      return page.locator("#scene-text").inputValue();
    };
    return { ...o, rect, prect, cc, pc, tap, chord, save };
  };
  const settle = async (a) => { await a.page.click("#tt-toggle"); await a.page.waitForTimeout(260); await a.pc(30, 47); };

  // --- [1] panel scaling + viewport + gizmo visibility + tree + pointer capture drag/outside + undo/redo
  {
    const a = await openApp();
    try {
      rec.ok("editor_app: boots with an empty status line", ((await a.page.locator("#status").textContent()) || "").trim() === "");
      const panel = await a.page.evaluate(() => {
        const c = document.getElementById("panel"); const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
        let nb = 0, out = 0;
        for (let y = 0; y < c.height; y++) for (let x = 0; x < c.width; x++) {
          const i = (y * c.width + x) * 4;
          if (d[i] + d[i + 1] + d[i + 2] > 24) { nb++; if (x >= 70 || y >= 54) out++; }
        }
        return { w: c.width, h: c.height, nb, out };
      });
      rec.ok("editor_app: 64x48 panel frame is scaled up to fill the panel backing store", panel.nb > 50000 && panel.out > 50000 && panel.w >= 300, JSON.stringify(panel));
      const vp = await canvasStats(a.page, "viewport");
      rec.ok("editor_app: viewport draws a non-blank Mosaic scene", !!vp && vp.nonblack > 500 && vp.uniq >= 30, JSON.stringify(vp));
      await settle(a);
      rec.ok("editor_app: timeline Pause freezes the scene", /paused/.test(await a.page.locator("#tt-status").textContent()) && /Resume/.test(await a.page.locator("#tt-toggle").textContent()), await a.page.locator("#tt-status").textContent());

      let t = await a.save();
      const p0 = posOf(t, "Root");
      rec.ok("editor_app: Ctrl+S exports TOML with Root at [32,32,0] and does not move the tree selection", !!p0 && p0.join(",") === "32,32,0" && /Saved TOML \(\d+ bytes\)/.test(await a.page.locator("#status").textContent()), `Root=${p0} status=${await a.page.locator("#status").textContent()}`);
      const hSel = await canvasHash(a.page, "viewport");

      // gizmo handle pixels at the three projected axis ends; compare selected vs deselected
      const rootP = [32, 32, 0];
      const handleGps = [0, 1, 2].map((ax) => project([rootP[0] + (ax === 0 ? 8 : 0), rootP[1] + (ax === 1 ? 8 : 0), rootP[2] + (ax === 2 ? 8 : 0)]));
      const pts = handleGps.map((g) => [Math.round((g[0] / GW) * 128), Math.round((g[1] / GH) * 96)]);
      await a.page.evaluate((pts) => { window.__gatePts = pts; }, pts);
      await a.page.evaluate(() => {
        const c = document.getElementById("viewport");
        window.__gateSnap = new Uint8Array(c.getContext("2d").getImageData(0, 0, c.width, c.height).data);
      });
      await a.tap("Escape");
      const desel = await a.page.evaluate(() => {
        const c = document.getElementById("viewport"); const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data; const s = window.__gateSnap;
        let n = 0;
        for (let i = 0; i < d.length; i += 4) if (Math.abs(d[i] - s[i]) + Math.abs(d[i + 1] - s[i + 1]) + Math.abs(d[i + 2] - s[i + 2]) > 12) n++;
        // each handle is sampled in a 5x5 window around its projected tip
        const p = window.__gatePts.map(([x, y]) => {
          let changed = 0;
          for (let yy = y - 2; yy <= y + 2; yy++) for (let xx = x - 2; xx <= x + 2; xx++) {
            const i = (yy * c.width + xx) * 4;
            if (Math.abs(s[i] - d[i]) + Math.abs(s[i + 1] - d[i + 1]) + Math.abs(s[i + 2] - d[i + 2]) > 12) changed++;
          }
          const i = (y * c.width + x) * 4;
          return { changed, sel: [s[i], s[i + 1], s[i + 2]], off: [d[i], d[i + 1], d[i + 2]] };
        });
        return { n, p };
      });
      const hEsc = await canvasHash(a.page, "viewport");
      const changedHandles = desel.p.filter((q) => q.changed > 0).length;
      rec.ok("editor_app: Escape clears the selection and removes the gizmo/wire overlay from the viewport", desel.n > 100 && hEsc !== hSel, `px_diff=${desel.n} axis_tip_pixels_changed=${changedHandles}/3 axis_tip_selected_rgb=${JSON.stringify(desel.p.map((q) => q.sel))}`);

      await a.pc(4, 1 + (40 / 3) * 0.5);
      const hR0 = await canvasHash(a.page, "viewport");
      await a.pc(4, 1 + (40 / 3) * 1.5);
      const hR1 = await canvasHash(a.page, "viewport");
      await a.pc(4, 1 + (40 / 3) * 0.5);
      const hR0b = await canvasHash(a.page, "viewport");
      rec.ok("editor_app: tree click moves selection and the gizmo follows (Root/Child/Root)", hR0 === hSel && hR1 !== hR0 && hR0b === hR0, `${hSel} / ${hR1} / ${hR0b}`);
      rec.ok("editor_app: clicking the panel canvas moves DOM focus to it", (await a.page.evaluate(() => document.activeElement && document.activeElement.id)) === "panel");

      // Slice 18: the screen-space gizmo overlay draws pure RGB axis colours
      // (the in-scene gizmo alone is washed to blue-grey by the night-sky fog).
      const axisSamples = [
        { axis: "X", tip: project([40, 32, 0]), mid: project([36, 32, 0]) },
        { axis: "Y", tip: project([32, 40, 0]), mid: project([32, 36, 0]) },
        { axis: "Z", tip: project([32, 32, 8]), mid: project([32, 32, 4]) },
      ];
      const samplePts = axisSamples.flatMap((q) => [q.tip.map(Math.round), q.mid.map(Math.round)]);
      const rgb = await a.page.evaluate((pts) => {
        const c = document.getElementById("viewport");
        const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
        return pts.map(([x, y]) => { const i = (y * c.width + x) * 4; return [d[i], d[i + 1], d[i + 2]]; });
      }, samplePts);
      const meas = axisSamples.map((q, i) => ({ axis: q.axis, tip: rgb[i * 2], mid: rgb[i * 2 + 1] }));
      const near = (c, k) => c[k] >= 200 && c[(k + 1) % 3] <= 60 && c[(k + 2) % 3] <= 60;
      const nearIdx = { X: 0, Y: 1, Z: 2 };
      const nearOk = meas.every((m) => near(m.tip, nearIdx[m.axis]) && near(m.mid, nearIdx[m.axis]));
      rec.ok("editor_app: selected X/Y/Z gizmo axis tips render pure red, green and blue", nearOk, JSON.stringify(meas));
      const dist = (p, q) => Math.abs(p[0] - q[0]) + Math.abs(p[1] - q[1]) + Math.abs(p[2] - q[2]);
      const pairOk = dist(meas[0].tip, meas[1].tip) >= 300 && dist(meas[0].tip, meas[2].tip) >= 300 && dist(meas[1].tip, meas[2].tip) >= 300;
      rec.ok("editor_app: the three gizmo axis colours are clearly different from each other", pairOk, `dXY=${dist(meas[0].tip, meas[1].tip)} dXZ=${dist(meas[0].tip, meas[2].tip)} dYZ=${dist(meas[1].tip, meas[2].tip)}`);

      // real mouse drag on the X axis: Root 32 -> 40
      const s1 = a.cc(project([32 + 8, 32, 0]));
      const t1 = a.cc(project([32 + 8 + (40 - 32), 32, 0]));
      await a.page.mouse.move(...s1); await a.page.mouse.down(); await a.page.waitForTimeout(80);
      const capDown = await a.page.evaluate(() => document.getElementById("viewport").hasPointerCapture(1));
      await a.page.mouse.move(t1[0], t1[1], { steps: 4 }); await a.page.waitForTimeout(110);
      const capMove = await a.page.evaluate(() => document.getElementById("viewport").hasPointerCapture(1));
      await a.page.mouse.up(); await a.page.waitForTimeout(150);
      const capUp = await a.page.evaluate(() => document.getElementById("viewport").hasPointerCapture(1));
      rec.ok("editor_app: pointerdown on a gizmo axis sets pointer capture; pointerup clears it", capDown === true && capMove === true && capUp === false, `${capDown}/${capMove}/${capUp}`);
      t = await a.save(); const pDrag = posOf(t, "Root");
      rec.ok("editor_app: real mouse drag on the X axis moves Root to x=40", !!pDrag && pDrag.join(",") === "40,32,0", String(pDrag));

      // drag that ends outside the canvas must keep tracking (capture)
      const s2 = a.cc(project([48, 32, 0]));
      await a.page.mouse.move(...s2); await a.page.mouse.down(); await a.page.waitForTimeout(70);
      const out = [a.rect.x + a.rect.width + 70, a.rect.y + a.rect.height * 0.2];
      await a.page.mouse.move(out[0], out[1], { steps: 6 }); await a.page.waitForTimeout(110);
      const capOut = await a.page.evaluate(() => document.getElementById("viewport").hasPointerCapture(1));
      await a.page.mouse.up(); await a.page.waitForTimeout(150);
      t = await a.save(); const pOut = posOf(t, "Root");
      rec.ok("editor_app: drag keeps tracking after the pointer leaves the canvas", capOut === true && !!pOut && pOut[0] > 40 && pOut[1] === 32, `capture=${capOut} pos=${pOut}`);
      await a.chord(["Control"], "KeyZ"); t = await a.save(); const pUndo = posOf(t, "Root");
      rec.ok("editor_app: Ctrl+Z undoes the drag back to x=40", !!pUndo && pUndo.join(",") === "40,32,0", String(pUndo));
      await a.chord(["Control", "Shift"], "KeyZ"); t = await a.save(); const pRedo = posOf(t, "Root");
      rec.ok("editor_app: Ctrl+Shift+Z redoes the drag", !!pRedo && pOut && pRedo.join(",") === pOut.join(","), String(pRedo));
      if (SHOTS) await a.page.screenshot({ path: shotFile("editor_app.png") });
    } finally { await a.ctx.close(); }
  }

  // --- [2] real Alt-held drag snaps to an exact 0.25 multiple
  {
    const b = await openApp();
    try {
      await settle(b);
      await b.page.keyboard.down("Alt"); await b.page.waitForTimeout(130);
      const s = b.cc(project([32 + 8, 32, 0]));
      const tg = b.cc(project([32 + 8 + (44.15 - 32), 32, 0]));
      await b.page.mouse.move(...s); await b.page.mouse.down(); await b.page.waitForTimeout(70);
      await b.page.mouse.move(tg[0], tg[1], { steps: 5 }); await b.page.waitForTimeout(120);
      await b.page.mouse.up(); await b.page.waitForTimeout(110);
      await b.page.keyboard.up("Alt"); await b.page.waitForTimeout(170);
      const t = await b.save(); const p = posOf(t, "Root");
      const raw = p ? Math.round(p[0] * 256) : -1;
      rec.ok("editor_app: real Alt-held drag snaps Root to an exact 0.25 multiple (44.25)", !!p && Math.abs(p[0] - 44.25) < 1e-9 && raw % 64 === 0 && p[1] === 32 && p[2] === 0, `pos=${p} raw=${raw} raw%64=${raw % 64}`);
      await b.chord(["Control"], "KeyZ");
      const pUndo = posOf(await b.save(), "Root");
      rec.ok("editor_app: Ctrl+Z undoes the snap edit back to [32,32,0]", !!pUndo && pUndo.join(",") === "32,32,0", String(pUndo));

      // real drags on the Y and Z axis handles prove all three axes are pickable
      const dragAxis = async (from, to) => {
        const s = b.cc(project(from)), tg = b.cc(project(to));
        await b.page.mouse.move(...s); await b.page.mouse.down(); await b.page.waitForTimeout(70);
        await b.page.mouse.move(tg[0], tg[1], { steps: 5 }); await b.page.waitForTimeout(110);
        await b.page.mouse.up(); await b.page.waitForTimeout(140);
        return posOf(await b.save(), "Root");
      };
      // (the +Y handle sits near the top edge at gp y=2.7, so drag it to 33.5)
      const pY = await dragAxis([32, 32 + 8, 0], [32, 32 + 8 + (33.5 - 32), 0]);
      rec.ok("editor_app: real mouse drag on the Y axis handle moves Root to y=33.5", !!pY && pY.join(",") === "32,33.5,0", String(pY));
      await b.chord(["Control"], "KeyZ");
      const pYUndo = posOf(await b.save(), "Root");
      const pZ = await dragAxis([32, 32, 8], [32, 32, 8 + 6]);
      rec.ok("editor_app: real mouse drag on the Z axis handle moves Root to z=6", !!pZ && pZ.join(",") === "32,32,6", `y_undo=${pYUndo} z_drag=${pZ}`);
    } finally { await b.ctx.close(); }
  }

  // --- [3] inspector value box takes text focus; typed keys edit the node
  {
    const c = await openApp();
    try {
      await settle(c);
      await c.pc(30, 1 + 29 * ((1 + 0.5) / 5)); // POSITION field row
      await c.pc(30, 35);                        // value box
      await c.page.keyboard.press("End"); await c.page.waitForTimeout(80);
      for (let i = 0; i < 17; i++) { await c.page.keyboard.down("Backspace"); await c.page.waitForTimeout(34); await c.page.keyboard.up("Backspace"); await c.page.waitForTimeout(34); }
      for (const ch of "41,32,0") { await c.page.keyboard.down(ch); await c.page.waitForTimeout(55); await c.page.keyboard.up(ch); await c.page.waitForTimeout(55); }
      await c.page.waitForTimeout(170);
      const t = await c.save(); const p = posOf(t, "Root");
      rec.ok("editor_app: value box takes text focus and typed digits/commas set Root position to [41,32,0]", !!p && p.join(",") === "41,32,0", String(p));
    } finally { await c.ctx.close(); }
  }

  // --- [4] W/S/Escape, timeline controls + layout, material range, clipboard copy
  {
    const d = await openApp();
    try {
      const page = d.page;
      await settle(d);
      const h0 = await canvasHash(page, "viewport");
      await d.tap("KeyS"); const hS = await canvasHash(page, "viewport");
      rec.ok("editor_app: short S tap after a panel click moves the tree selection", hS !== h0, `${h0} -> ${hS}`);
      await d.tap("KeyW"); const hW = await canvasHash(page, "viewport");
      rec.ok("editor_app: W moves the selection back to Root", hW === h0, `${hW} vs ${h0}`);
      await d.tap("Escape"); const hE = await canvasHash(page, "viewport");
      rec.ok("editor_app: Escape from the panel clears the selection", hE !== h0 && hE !== hS, `${hE}`);

      // copy the saved TOML to the clipboard
      await d.pc(30, 47);
      const t = await d.save();
      await page.click("#copy"); await page.waitForTimeout(240);
      const cs = await page.locator("#status").textContent();
      let clip = "";
      try { clip = await page.evaluate(() => navigator.clipboard.readText()); } catch (e) {}
      rec.ok("editor_app: Copy puts the saved TOML on the clipboard", /TOML copied/.test(cs) && clip === t && t.length > 100, `status="${cs}" clip=${clip.length}B text=${t.length}B`);

      const st0 = await page.locator("#tt-status").textContent();
      const f0 = +((st0.match(/frame\s+(\d+)/) || [])[1] || NaN);
      await page.click("#tt-step"); await page.waitForTimeout(230);
      const st1 = await page.locator("#tt-status").textContent();
      const f1 = +((st1.match(/frame\s+(\d+)/) || [])[1] || NaN);
      rec.ok("editor_app: timeline Step advances the paused frame by one", f1 === f0 + 1, `${f0} -> ${f1}`);
      await page.click("#tt-overlay"); await page.waitForTimeout(170);
      rec.ok("editor_app: Overlay button toggles and reports its state", /Overlay: on/.test(await page.locator("#tt-overlay").textContent()) && /overlay/.test(await page.locator("#tt-status").textContent()), await page.locator("#tt-status").textContent());
      await page.click("#tt-overlay"); await page.waitForTimeout(140);

      // timeline layout: one visible, ordered, non-overlapping row inside .tt-bar
      const lay = await page.evaluate(() => {
        const bar = document.querySelector(".tt-bar"); if (!bar) return null;
        const br = bar.getBoundingClientRect();
        const kids = [...bar.children].map((e) => { const r = e.getBoundingClientRect(); return { id: e.id || String(e.className), l: Math.round(r.left), r: Math.round(r.right), t: Math.round(r.top), b: Math.round(r.bottom), vis: r.width > 0 && r.height > 0 }; });
        return { bar: { l: Math.round(br.left), r: Math.round(br.right), t: Math.round(br.top), b: Math.round(br.bottom) }, kids };
      });
      const need = ["tt-toggle", "tt-step", "tt-back", "tt-range", "tt-fwd", "tt-overlay", "tt-status"];
      let rowOk = !!lay && need.every((n) => lay.kids.some((k) => k.id === n));
      if (rowOk) {
        const ks = lay.kids;
        const tops = ks.map((k) => k.t), bots = ks.map((k) => k.b);
        const oneRow = Math.max(...tops) - Math.min(...tops) <= 8 && Math.max(...bots) - Math.min(...bots) <= 8;
        const inside = ks.every((k) => k.l >= lay.bar.l - 1 && k.r <= lay.bar.r + 1 && k.t >= lay.bar.t - 1 && k.b <= lay.bar.b + 1);
        let ordered = true, noOverlap = true;
        for (let i = 1; i < ks.length; i++) { if (ks[i].l < ks[i - 1].r - 1) noOverlap = false; if (ks[i].l < ks[i - 1].l) ordered = false; }
        rowOk = oneRow && inside && ordered && noOverlap && ks.every((k) => k.vis);
      }
      rec.ok("editor_app: timeline bar is one visible, ordered, non-overlapping row", rowOk, lay ? JSON.stringify(lay.kids.map((k) => `${k.id}:${k.l}-${k.r}@${k.t}`)) : "no .tt-bar");

      // focused native range owns its arrow keys
      const ts0 = await page.locator("#tt-status").textContent();
      await page.locator("#tt-range").focus(); await page.keyboard.press("ArrowLeft"); await page.waitForTimeout(220);
      const ts1 = await page.locator("#tt-status").textContent();
      rec.ok("editor_app: focused timeline range owns ArrowLeft (host does not steal it)", ts0 !== ts1, `${ts0} -> ${ts1}`);

      const ms0 = await page.locator("#mat-status").textContent();
      const sw0 = await page.locator("#mat-swatch").evaluate((e) => getComputedStyle(e).backgroundColor);
      await page.locator("#mat-r").focus(); await page.keyboard.press("ArrowRight"); await page.waitForTimeout(200);
      const ms1 = await page.locator("#mat-status").textContent();
      const sw1 = await page.locator("#mat-swatch").evaluate((e) => getComputedStyle(e).backgroundColor);
      rec.ok("editor_app: focused material range owns ArrowRight (status text and swatch colour update)", ms0 !== ms1 && sw0 !== sw1 && /^rgb\(/.test(sw1), `${ms0} -> ${ms1}; ${sw0} -> ${sw1}`);

    } finally { await d.ctx.close(); }
  }
}

async function legEditor(rec) {
  const { ctx, page, logs } = await openPage(rec, { url: "/web/editor.html", width: 1280, height: 860, perms: ["clipboard-read", "clipboard-write"], wait: 1200 });
  try {
    await page.waitForFunction(() => { const s = document.getElementById("status"); return s && /running/.test(s.textContent); }, null, { timeout: 20000 }).catch(() => {});
    const status = (await page.locator("#status").textContent().catch(() => "")) || "";
    rec.ok("editor: boots and reports running in the status bar", /running/.test(status), status.slice(0, 110));
    const con0 = await page.locator("#console").innerText().catch(() => "");
    rec.ok("editor: engine boot log is present in the console panel", /engine booted: wasm abi 7/.test(con0), con0.replace(/\s+/g, " ").slice(0, 110));
    rec.ok("editor: WebGL canvas #screenGL is the visible surface, #screen is hidden", (await page.locator("#screenGL").isVisible()) && !(await page.locator("#screen").isVisible()));

    const png = pngStats(decodePng(await page.locator("#screenGL").screenshot()));
    rec.ok("editor: WebGL frame has real rendered pixels (non-blank, many colours)", png.nonblack > 50000 && png.uniq >= 10 && png.white < png.nonblack, JSON.stringify(png));
    if (SHOTS) await page.screenshot({ path: shotFile("editor.png") });

    // side tabs
    const tabSeen = {};
    for (const tab of ["watch", "ents", "pools", "sprites", "pak"]) {
      await page.click(`button[data-tab="${tab}"]`); await page.waitForTimeout(180);
      tabSeen[tab] = ((await page.locator("#panel").innerText()) || "").replace(/\s+/g, " ").trim().slice(0, 60);
    }
    rec.ok("editor: all five side tabs switch the panel to distinct content", new Set(Object.values(tabSeen)).size === 5 && Object.values(tabSeen).every((t) => t.length > 0), JSON.stringify(tabSeen));

    // source text focus + find bar
    await page.click("#src"); await page.waitForTimeout(120);
    rec.ok("editor: source textarea takes DOM focus on click", (await page.evaluate(() => document.activeElement && document.activeElement.id)) === "src");
    await page.keyboard.press("Control+f"); await page.waitForTimeout(180);
    rec.ok("editor: Ctrl+F opens the find bar and focuses its input", await page.evaluate(() => document.getElementById("findbar").classList.contains("open") && document.activeElement.id === "findin"));
    await page.keyboard.type("pulse", { delay: 40 }); await page.waitForTimeout(380);
    const cnt = ((await page.locator("#findcnt").textContent()) || "").trim();
    rec.ok("editor: find counts matches in the source", /^\d+\/\d+$/.test(cnt), `findcnt="${cnt}"`);
    const focusAfterType = await page.evaluate(() => document.activeElement && document.activeElement.id);
    const selLen0 = await page.evaluate(() => { const s = document.getElementById("src"); return s.selectionEnd - s.selectionStart; });
    rec.ok("editor: find-as-you-type keeps focus in the find box while selecting the match in the source", focusAfterType === "findin" && selLen0 > 0, `focus=${focusAfterType} selection=${selLen0}`);
    const srcBeforeEnter = (await page.locator("#src").inputValue()) || "";
    await page.keyboard.press("Enter"); await page.waitForTimeout(160);
    const selLen = await page.evaluate(() => { const s = document.getElementById("src"); return s.selectionEnd - s.selectionStart; });
    const srcAfterEnter = (await page.locator("#src").inputValue()) || "";
    rec.ok("editor: Enter in the find box jumps to a match instead of editing the source", selLen > 0 && srcAfterEnter === srcBeforeEnter && (await page.evaluate(() => document.activeElement.id)) === "findin", `selection=${selLen} source_unchanged=${srcAfterEnter === srcBeforeEnter}`);
    await page.keyboard.press("Escape"); await page.waitForTimeout(160);
    rec.ok("editor: Escape closes the find bar and returns focus to the source", await page.evaluate(() => !document.getElementById("findbar").classList.contains("open") && document.activeElement.id === "src"));

    // F1 reference from the source editor and from its filter box
    await page.keyboard.press("F1"); await page.waitForTimeout(200);
    const refOpen1 = await page.evaluate(() => document.getElementById("ref").classList.contains("open") && document.getElementById("refbody").children.length > 0);
    const refFocus = await page.evaluate(() => document.activeElement.id);
    rec.ok("editor: F1 opens the reference while the source editor has focus", refOpen1 && refFocus === "refin", `open=${refOpen1} focus=${refFocus}`);
    const refBefore = ((await page.locator("#refbody").innerText()) || "").length;
    await page.keyboard.type("fog", { delay: 45 }); await page.waitForTimeout(220);
    const refAfter = ((await page.locator("#refbody").innerText()) || "").length;
    rec.ok("editor: typing in the reference filter changes the listed entries", refAfter > 0 && refAfter !== refBefore, `${refBefore} -> ${refAfter}`);
    await page.keyboard.press("Escape"); await page.waitForTimeout(180);
    rec.ok("editor: Escape closes the reference while its filter has focus and returns to the source", await page.evaluate(() => !document.getElementById("ref").classList.contains("open") && document.activeElement.id === "src"));
    await page.keyboard.press("F1"); await page.waitForTimeout(180);
    const reopened = await page.evaluate(() => document.getElementById("ref").classList.contains("open"));
    await page.keyboard.press("F1"); await page.waitForTimeout(180);
    const closedByF1 = await page.evaluate(() => !document.getElementById("ref").classList.contains("open"));
    rec.ok("editor: F1 toggles the reference open and closed", reopened && closedByF1, `reopened=${reopened} closed=${closedByF1}`);

    // edit the source and hot-swap with Ctrl+Enter
    await page.click("#src"); await page.keyboard.press("Control+End");
    await page.keyboard.type("\n// browser gate edit\n", { delay: 20 });
    rec.ok("editor: typed text lands in the source textarea at the caret", ((await page.locator("#src").inputValue()) || "").endsWith("// browser gate edit\n"));
    await page.keyboard.press("Control+Enter"); await page.waitForTimeout(1300);
    const st2 = (await page.locator("#status").textContent()) || "";
    const con2 = await page.locator("#console").innerText().catch(() => "");
    rec.ok("editor: Ctrl+Enter rebuilds and hot-swaps the cart", /hot-swapped/.test(st2) && /hot-swap:/.test(con2), `${st2.replace(/\s+/g, " ").slice(0, 90)} | ${con2.slice(-90).replace(/\s+/g, " ")}`);
    const png2 = pngStats(decodePng(await page.locator("#screenGL").screenshot()));
    rec.ok("editor: WebGL frame still renders after the hot-swap", png2.nonblack > 50000 && png2.uniq >= 10, JSON.stringify(png2));

    // share link -> clipboard
    await page.click("#sharebtn"); await page.waitForTimeout(300);
    let clip = "";
    try { clip = await page.evaluate(() => navigator.clipboard.readText()); } catch (e) {}
    const hash = await page.evaluate(() => location.hash);
    rec.ok("editor: share button copies a #s= link for this exact source to the clipboard", /#s=/.test(clip) && clip.startsWith(base + "/web/editor.html#s=") && hash.startsWith("#s="), `clip=${clip.length}B hash=${hash.slice(0, 16)}…`);
  } finally { await ctx.close(); }
}

async function legExport(rec) {
  const { ctx, page, logs } = await openPage(rec, { url: "/export/index.html", width: 800, height: 720, wait: 400 });
  try {
    rec.ok("export: --title reaches the page title", (await page.title()) === "Browser Gate Micro", await page.title());
    await page.waitForFunction(() => { const c = document.getElementById("screen"); return c && c.width === 512; }, null, { timeout: 15000 }).catch(() => {});
    await page.waitForTimeout(800);
    rec.ok("export: loader logs its build line", logs.some((l) => /LILA micro build .* abi 7/.test(l)), logs.slice(0, 3).join(" | ").slice(0, 120));
    const st = await canvasStats(page, "screen");
    rec.ok("export: loader boots the wasm cart and renders a non-blank 512x512 frame", !!st && st.w === 512 && st.h === 512 && st.nonblack >= 100 && st.uniq >= 20, JSON.stringify(st));
    const h0 = await canvasHash(page, "screen"); await page.waitForTimeout(520); const h1 = await canvasHash(page, "screen");
    rec.ok("export: the exported bundle animates its frame", h0 !== null && h0 !== h1, `${h0} -> ${h1}`);
    await page.keyboard.down("ArrowRight"); await page.waitForTimeout(150); await page.keyboard.up("ArrowRight"); await page.waitForTimeout(280);
    const h2 = await canvasHash(page, "screen");
    rec.ok("export: keyboard input is accepted without breaking the loop", h2 !== h1, `${h1} -> ${h2}`);
    if (SHOTS) await page.screenshot({ path: shotFile("export_index.png") });
  } finally { await ctx.close(); }
}

async function legTurboSource(rec) {
  const { ctx, page } = await openPage(rec, { url: "/repo/demo/turbo_rush/turbo_rush_source.html", width: 1000, height: 700, wait: 1000 });
  try {
    rec.ok("turbo_source: old WebGL page loads (title)", /Turbo Rush/.test(await page.title()), await page.title());
    const c = await page.evaluate(() => { const c = document.getElementById("c"); if (!c) return null; const r = c.getBoundingClientRect(); return { w: c.width, h: c.height, cw: Math.round(r.width), ch: Math.round(r.height) }; });
    rec.ok("turbo_source: full-screen WebGL canvas exists", !!c && c.cw >= 900 && c.ch >= 600, JSON.stringify(c));
    const menu = pngStats(decodePng(await page.screenshot()));
    rec.ok("turbo_source: menu screen renders a colourful non-blank frame", menu.nonblack > 400000 && menu.uniq >= 200 && menu.white < menu.nonblack, JSON.stringify(menu));
    if (SHOTS) await page.screenshot({ path: shotFile("turbo_source_menu.png") });
    const start = page.locator("#startBtn");
    rec.ok("turbo_source: START button is visible", await start.isVisible());
    await page.fill("#nameInput", "Gate");
    await start.click(); await page.waitForTimeout(1500);
    const game = pngStats(decodePng(await page.screenshot()));
    rec.ok("turbo_source: clicking START starts the race and the canvas keeps drawing", game.nonblack > 400000 && game.uniq >= 200, JSON.stringify(game));
    rec.ok("turbo_source: the menu button is hidden once the race starts", !(await start.isVisible()));
    await page.keyboard.down("ArrowRight"); await page.waitForTimeout(260); await page.keyboard.up("ArrowRight"); await page.waitForTimeout(120);
    const game2 = pngStats(decodePng(await page.screenshot()));
    rec.ok("turbo_source: the running game animates the canvas", JSON.stringify(game2) !== JSON.stringify(game) && game2.nonblack > 400000, JSON.stringify(game2));
    if (SHOTS) await page.screenshot({ path: shotFile("turbo_source_game.png") });
  } finally { await ctx.close(); }
}

async function legLilaDemo(rec) {
  const { ctx, page } = await openPage(rec, { url: "/repo/turbo_rush/lila_demo.html", width: 1200, height: 900, wait: 700 });
  try {
    rec.ok("lila_demo: page loads (title)", /TURBO/i.test(await page.title()), await page.title());
    const frame = page.frames().find((f) => /turbo_rush_source\.html/.test(f.url()));
    rec.ok("lila_demo: Play tab iframe resolves to the old WebGL game", !!frame, frame ? frame.url().split("/").pop() : "no turbo_rush_source frame");
    if (frame) rec.ok("lila_demo: iframe page is the Turbo Rush game", /Turbo Rush/.test(await frame.title().catch(() => "")));
    await page.click('nav.tabs button[data-tab="lila"]');
    await page.waitForFunction(() => { const s = document.getElementById("lila-status"); return s && /running frame\s+\d+/.test(s.textContent); }, null, { timeout: 25000 }).catch(() => {});
    const st0 = (await page.locator("#lila-status").textContent().catch(() => "")) || "";
    rec.ok("lila_demo: Lila tab boots the engine (status running)", /running frame\s+\d+/.test(st0), st0.slice(0, 90));
    rec.ok("lila_demo: no boot banner error", ((await page.locator("#lila-banner").textContent().catch(() => "")) || "").trim() === "", await page.locator("#lila-banner").textContent().catch(() => ""));
    const stat = await canvasStats(page, "lila-canvas");
    rec.ok("lila_demo: Lila canvas draws a real non-blank frame", !!stat && stat.nonblack > 100000 && stat.uniq >= 100, JSON.stringify(stat));
    const f0 = +((st0.match(/frame\s+(\d+)/) || [])[1] || NaN);
    await page.waitForTimeout(550);
    const st1 = (await page.locator("#lila-status").textContent()) || "";
    const f1 = +((st1.match(/frame\s+(\d+)/) || [])[1] || NaN);
    rec.ok("lila_demo: frames advance in the Lila tab", f1 > f0, `${f0} -> ${f1}`);
    rec.ok("lila_demo: zero dropped or denied draw calls", /dropped 0/.test(st1) && /denied 0/.test(st1), st1.slice(0, 90));
    if (SHOTS) await page.screenshot({ path: shotFile("lila_demo.png") });
  } finally { await ctx.close(); }
}

async function legTranspiledCart(rec) {
  // Browser-JS host (web/js_cart.html) running the REAL transpiled cart built
  // from the unmodified HTML (turbo_rush/turbo_rush_html.libyte) on the
  // general browser-JS engine wasm (web/lila_domjs.wasm).
  const cartFile = path.join(REPO, "turbo_rush/turbo_rush_html.libyte");
  const lilaFile = path.join(REPO, "turbo_rush/turbo_rush_html.lila");
  const wasmFile = path.join(REPO, "web/lila_domjs.wasm");
  const sha = (f) => { try { return require("node:crypto").createHash("sha256").update(fs.readFileSync(f)).digest("hex"); } catch (_) { return ""; } };
  rec.ok("transpiled cart: committed cart is the pinned js_front build of the unmodified HTML",
    sha(cartFile) === "0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1" &&
    sha(lilaFile) === "fd4d24047e45b6bc7d83cecbf9163429eea438255f18c2093d235eafbc5d0ec9" &&
    sha(wasmFile) === "fc9fc5e735c10fbf0e5932b393c493ab66c70778d7957728241c13dfa203a1b3" &&
    fs.existsSync(path.join(REPO, "scripts/build_transpiled_turbo.sh")),
    JSON.stringify({ cart: sha(cartFile).slice(0, 16), lila: sha(lilaFile).slice(0, 16), wasm: sha(wasmFile).slice(0, 16) }));

  const domStatsOf = (pg) => pg.evaluate(() => {
      const c = document.getElementById("screen");
      const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
      let nonblack = 0, white = 0, sky = 0, road = 0, red = 0, yellow = 0;
      const cols = new Set();
      for (let i = 0; i < d.length; i += 4) {
        const r = d[i], g = d[i + 1], b = d[i + 2];
        if (r + g + b > 24) nonblack++;
        if (r > 245 && g > 245 && b > 245) white++;
        if (Math.abs(r - 158) <= 20 && Math.abs(g - 217) <= 20 && Math.abs(b - 245) <= 20) sky++;
        if (Math.abs(r - 73) <= 14 && Math.abs(g - 78) <= 14 && Math.abs(b - 90) <= 14) road++;
        if (r > 120 && g < 80 && b < 75 && r - g > 45) red++;
        if (Math.abs(r - 255) <= 18 && Math.abs(g - 210) <= 28 && b < 135) yellow++;
        if (cols.size < 20000) cols.add((r << 16) | (g << 8) | b);
      }
      return { w: c.width, h: c.height, nonblack, white, sky, road, red, yellow, uniq: cols.size };
  });

  const url = "/repo/web/js_cart.html?cart=../turbo_rush/turbo_rush_html.libyte&compare=1";
  const { ctx, page } = await openPage(rec, { url, width: 1000, height: 800, wait: 200 });
  try {
    await page.waitForFunction(() => window.__JS_COMPARE__ && window.__JS_COMPARE__.ready === true, null, { timeout: 30000 }).catch(() => {});
    const st0 = await page.evaluate(() => window.__JS_COMPARE__ ? window.__JS_COMPARE__.step(0) : null);
    rec.ok("transpiled cart: boots in the browser on the general JS host (512x384, browser-JS runtime active)",
      !!st0 && st0.frame === 0 && st0.width === 512 && st0.height === 384 && st0.jsActive === 1 && st0.stateHash === "5EC091A48C71B084",
      JSON.stringify(st0));
    // Frame 0 is the start menu: full-bleed canvas, lots of ink, sky behind it.
    const px0 = await domStatsOf(page);
    rec.ok("transpiled cart: frame 0 canvas is the real menu scene (not blank, not a flat fill)",
      !!px0 && px0.w === 512 && px0.h === 384 && px0.nonblack > 190000 && px0.uniq >= 1000 && px0.white > 1000 && px0.white < px0.nonblack * 0.5 && px0.yellow > 1000 && px0.sky > 1000,
      JSON.stringify(px0));
    // Enter (bit 8) at frame 1 starts the race, then 9 more frames to frame 10
    // (one browser-JS frame costs ~0.36 s in software wasm, so this leg keeps
    // the frame count small; the compare gate measures longer runs).
    await page.evaluate(() => { window.__JS_COMPARE__.step(1 << 8); for (let f = 2; f <= 10; f++) window.__JS_COMPARE__.step(0); });
    const r10 = await page.evaluate(() => window.__JS_COMPARE__.read());
    rec.ok("transpiled cart: Enter starts the race; frame 10 state hash is the measured BABCFE71699110CD", !!r10 && r10.frame === 10 && r10.stateHash === "BABCFE71699110CD", JSON.stringify(r10));
    const px10 = await domStatsOf(page);
    rec.ok("transpiled cart: frame 10 canvas is a real race scene (sky, road, red car, HUD ink, many colours)",
      !!px10 && px10.nonblack > 190000 && px10.uniq >= 1000 && px10.sky > 20000 && px10.road > 30000 && px10.red > 500 && px10.yellow > 1000 && px10.white > 1000,
      JSON.stringify(px10));
    rec.ok("transpiled cart: frame 0 (menu) and frame 10 (race) differ (the game animates)", !!px0 && !!px10 && px0.nonblack === px10.nonblack && JSON.stringify(px0) !== JSON.stringify(px10));
    if (SHOTS) await page.screenshot({ path: shotFile("js_cart_10.png") });

    // Input reaches the cart: reset, frame 0, Enter at frame 1, hold ArrowRight (bit 1) from frame 4.
    await page.evaluate(async () => { await window.__JS_COMPARE__.reset(); window.__JS_COMPARE__.step(0); window.__JS_COMPARE__.step(1 << 8); for (let f = 2; f <= 10; f++) window.__JS_COMPARE__.step(f >= 4 ? (1 << 1) : 0); });
    const rKey = await page.evaluate(() => window.__JS_COMPARE__.read());
    rec.ok("transpiled cart: logical ArrowRight input (bit 1, from the shared map, frames 4..10) moves the frame-10 state hash to 216C0381F06DBEEE", !!rKey && rKey.frame === 10 && rKey.stateHash === "216C0381F06DBEEE", JSON.stringify(rKey));
    // Replay from reset reproduces frame 10 exactly.
    const r2 = await page.evaluate(async () => { await window.__JS_COMPARE__.reset(); window.__JS_COMPARE__.step(0); window.__JS_COMPARE__.step(1 << 8); for (let f = 2; f <= 10; f++) window.__JS_COMPARE__.step(0); return window.__JS_COMPARE__.read(); });
    rec.ok("transpiled cart: reset + replay reproduces the frame-10 state hash", !!r2 && r2.stateHash === "BABCFE71699110CD", JSON.stringify(r2));
  } finally { await ctx.close(); }

  // Live mode: real rAF loop and real keyboard Enter start the game.
  {
    const liveUrl = "/repo/web/js_cart.html?cart=../turbo_rush/turbo_rush_html.libyte";
    const { ctx, page } = await openPage(rec, { url: liveUrl, width: 1000, height: 800, wait: 300 });
    try {
      await page.waitForFunction(() => window.__JS_HOST__ && window.__JS_HOST__.ready === true && window.__JS_HOST__.frame > 2, null, { timeout: 30000 }).catch(() => {});
      const h0 = await page.evaluate(() => window.__JS_HOST__ ? { frame: window.__JS_HOST__.frame, hash: window.__JS_HOST__.stateHash } : null);
      rec.ok("transpiled cart live: rAF loop advances frames", !!h0 && h0.frame > 2, JSON.stringify(h0));
      await page.keyboard.press("Enter"); await page.keyboard.down("ArrowRight"); await page.waitForTimeout(500); await page.keyboard.up("ArrowRight"); await page.waitForTimeout(150);
      const h1 = await page.evaluate(() => window.__JS_HOST__ ? { frame: window.__JS_HOST__.frame, hash: window.__JS_HOST__.stateHash } : null);
      const live = await domStatsOf(page);
      rec.ok("transpiled cart live: frames advance, real Enter + ArrowRight reach the cart, canvas stays a real scene",
        !!h1 && h1.frame > h0.frame && h1.hash !== h0.hash && live.nonblack > 190000 && live.uniq >= 200,
        JSON.stringify({ f0: h0 && h0.frame, f1: h1 && h1.frame, h0: h0 && h0.hash, h1: h1 && h1.hash, px: live.nonblack, uniq: live.uniq }));
    } finally { await ctx.close(); }
  }
}

async function legTurboCompare(rec) {
  // Default compare page: left = original WebGL (turbo_rush_source.html),
  // right = the REAL transpiled cart (web/js_cart.html + turbo_rush_html.libyte
  // on web/lila_domjs.wasm). ?right=s3 keeps the S3 baseline reachable.
  const { ctx, page } = await openPage(rec, { url: "/repo/web/turbo_compare.html", width: 1280, height: 1000, wait: 400 });
  try {
    await page.waitForFunction(() => window.__COMPARE__ && window.__COMPARE__.ready === true, null, { timeout: 90000 }).catch(() => {});
    const rightSrc = await page.evaluate(() => ({ right: window.__COMPARE__.right, src: document.getElementById("lila-frame").getAttribute("src") }));
    rec.ok("compare: default right side is the transpiled cart on the general JS host", rightSrc.right === "transpiled" && /^js_cart\.html\?compare=1&cart=\.\.\/turbo_rush\/turbo_rush_html\.libyte&wasm=lila_domjs_trace\.wasm$/.test(rightSrc.src), JSON.stringify(rightSrc));
    // Independent read: the gate reads both 512x384 canvases itself and computes
    // the pixel diff, without trusting the page's own numbers.
    const read = () => page.evaluate(() => {
      const W = 512, H = 384;
      const oi = document.getElementById("orig-frame"), li = document.getElementById("lila-frame");
      const oc = oi.contentDocument && oi.contentDocument.getElementById("c");
      const rc = li.contentDocument && li.contentDocument.getElementById("screen");
      const co = document.createElement("canvas"); co.width = W; co.height = H;
      const cl = document.createElement("canvas"); cl.width = W; cl.height = H;
      const go = co.getContext("2d", { willReadFrequently: true });
      const gl = cl.getContext("2d", { willReadFrequently: true });
      go.drawImage(oc, 0, 0, W, H); gl.drawImage(rc, 0, 0, W, H);
      const a = go.getImageData(0, 0, W, H).data, b = gl.getImageData(0, 0, W, H).data;
      let diff = 0, maxD = 0, sum = 0;
      for (let i = 0; i < a.length; i += 4) {
        const dr = Math.abs(a[i] - b[i]), dg = Math.abs(a[i + 1] - b[i + 1]), db = Math.abs(a[i + 2] - b[i + 2]);
        const d = Math.max(dr, dg, db);
        if (d > 0) diff++;
        if (d > maxD) maxD = d;
        sum += dr + dg + db;
      }
      const heat = document.getElementById("diff-canvas").getContext("2d").getImageData(0, 0, W, H).data;
      let heatColored = 0;
      for (let i = 0; i < heat.length; i += 4) if (heat[i] > 20 || heat[i + 1] > 20 || heat[i + 2] > 20) heatColored++;
      const m = window.__COMPARE__ ? window.__COMPARE__.metrics() : null;
      const v = document.getElementById("verdict");
      const ow = oi.contentWindow;
      return {
        m,
        indep: { diffCount: diff, maxDelta: maxD, identicalPct: ((W * H - diff) / (W * H)) * 100, meanAbs: sum / (W * H * 3) },
        verdictText: v.textContent, verdictClass: v.className,
        frameO: (document.getElementById("m-frame-o") || {}).textContent,
        frameL: (document.getElementById("m-frame-l") || {}).textContent,
        heatColored,
        canvasO: { w: oc.width, h: oc.height },
        canvasL: { w: rc.width, h: rc.height },
        origState: ow && ow.__ORIG_HOOK__ ? ow.__ORIG_HOOK__.state() : null,
      };
    });
    const check = (label, r, expectFrame) => {
      const m = r.m;
      const base = `compare ${label}: `;
      rec.ok(base + "both sides report frame " + expectFrame + "", !!m && m.frame === expectFrame && r.frameO === String(expectFrame) && r.frameL === String(expectFrame) && r.canvasO.w === 512 && r.canvasO.h === 384 && r.canvasL.w === 512 && r.canvasL.h === 384,
        JSON.stringify({ mf: m && m.frame, frameO: r.frameO, frameL: r.frameL, co: r.canvasO, cl: r.canvasL }));
      rec.ok(base + "state hashes and HUD values are real readouts", !!m && /^[0-9A-F]{16}$/.test(m.originalHash) && /^[0-9A-F]{16}$/.test(m.lilaHash) && !!m.originalHud && m.originalHud.hearts >= 0 && m.originalHud.hearts <= 3 && m.lilaHud && typeof m.lilaHud.score === "number" && typeof m.lilaHud.speed === "number" && typeof m.lilaHud.coins === "number" && typeof m.lilaHud.hearts === "number" && m.lilaHud.hearts >= 0 && m.lilaHud.hearts <= 3 && !!m.lilaHud.label && m.lilaHud.label.includes("hearts") && !!r.origState && r.origState.state === "PLAY",
        JSON.stringify(m && { oh: m.originalHash, lh: m.lilaHash, ohud: m.originalHud, lhud: m.lilaHud }));
      const indepMatch = !!m && r.indep.diffCount === m.diffCount && r.indep.maxDelta === m.maxDelta && Math.abs(r.indep.identicalPct - m.identicalPct) < 1e-9;
      rec.ok(base + "page pixel numbers equal the gate's independent pixel diff", indepMatch,
        JSON.stringify({ page: m && { diff: m.diffCount, max: m.maxDelta, pct: m.identicalPct }, gate: r.indep }));
      const stateDiffers = !!m && (m.originalHash !== m.lilaHash || m.originalHud.score !== m.lilaHud.score || m.originalHud.speed !== m.lilaHud.speed || m.originalHud.coins !== m.lilaHud.coins || m.originalHud.hearts !== m.lilaHud.hearts);
      const verdictOk = !!m && r.verdictText.startsWith("DIFF") && !/MATCH/.test(r.verdictClass) && / diff /.test(r.verdictClass + " ") && r.verdictText.includes("identical pixels") && r.verdictText.includes(m.diffCount + " px") && r.verdictText.includes("max delta " + m.maxDelta) && stateDiffers;
      rec.ok(base + "verdict is DIFF and matches the measured numbers", verdictOk,
        JSON.stringify({ verdict: r.verdictText.slice(0, 200), cls: r.verdictClass, stateDiffers }));
      if (m) {
        rec.notes.push(`MEASURED ${label} (frame ${m.frame}, right ${m.right}, seed ${m.seed}, input ${m.input}): identical ${m.identicalPct.toFixed(4)}% (${m.identical} px), diff ${m.diffCount} px, max delta ${m.maxDelta}, mean abs delta ${r.indep.meanAbs.toFixed(3)}; original hash ${m.originalHash} hud ${m.originalHud.label}; Lila hash ${m.lilaHash} hud ${m.lilaHud.label}`);
      }
      return m;
    };
    const goFrame = async (n) => {
      // One transpiled browser-JS frame costs ~0.3 s in software wasm; the Go
      // button's handler runs the whole stepped advance synchronously (90 frames
      // = ~27 s here), so the click itself needs a long timeout.
      await page.fill("#go-frame", String(n), { timeout: 60000 });
      await page.click("#btn-go", { timeout: 180000 });
      await page.waitForFunction((n) => window.__COMPARE__ && window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === n, n, { timeout: n >= 60 ? 120000 : 60000 }).catch(() => {});
      return read();
    };

    const r0 = await read();
    const m0 = check("frame 0 (start)", r0, 0);
    const r60 = await goFrame(60);
    const m60 = check("frame 60", r60, 60);
    const r150 = await goFrame(150);
    const m150 = check("frame 150", r150, 150);
    rec.ok("compare: diff heat map draws the differing pixels (non-black cells)", r150.heatColored > 1000, `heatColored=${r150.heatColored}`);
    if (SHOTS) await page.screenshot({ path: shotFile("turbo_compare.png") });

    // Restart gives the same seeded run: frame 0 hashes equal the first run.
    await page.click("#btn-restart");
    await page.waitForFunction(() => window.__COMPARE__ && window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === 0 && document.getElementById("ctl-status").textContent.includes("frame 0"), null, { timeout: 60000 }).catch(() => {});
    const rR = await read();
    check("frame 0 after restart", rR, 0);
    rec.ok("compare: restart with the same seed reproduces both frame-0 state hashes", !!m0 && !!rR.m && rR.m.originalHash === m0.originalHash && rR.m.lilaHash === m0.lilaHash && rR.m.identicalPct === m0.identicalPct,
      JSON.stringify({ before: m0 && [m0.originalHash, m0.lilaHash, m0.identicalPct], after: rR.m && [rR.m.originalHash, rR.m.lilaHash, rR.m.identicalPct] }));

    // Real keyboard input: hold ArrowRight from frame 20 to frame 60 on both sides.
    await goFrame(20);
    await page.keyboard.down("ArrowRight");
    await page.waitForTimeout(60);
    await page.fill("#go-frame", "60", { timeout: 60000 });
    await page.click("#btn-go", { timeout: 180000 });
    await page.waitForFunction(() => window.__COMPARE__ && window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === 60, null, { timeout: 120000 }).catch(() => {});
    await page.keyboard.up("ArrowRight");
    await page.waitForTimeout(80);
    const rKey = await read();
    const mKey = check("frame 60 after real ArrowRight input", rKey, 60);
    rec.ok("compare: the same real ArrowRight input reaches both sides", !!mKey && m60 && /right/.test(mKey.input) && !!rKey.origState && rKey.origState.px > 0.2 && mKey.lilaHash !== m60.lilaHash && mKey.originalHash !== m60.originalHash,
      JSON.stringify({ input: mKey && mKey.input, origPx: rKey.origState && rKey.origState.px, origSteer: rKey.origState && rKey.origState.steer, lilaHash: mKey && mKey.lilaHash, lilaHashNoInput: m60 && m60.lilaHash }));

    // Step advances both sides by exactly one frame; Play/Pause runs both together.
    await page.click("#btn-step");
    await page.waitForFunction(() => window.__COMPARE__ && window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === 61, null, { timeout: 10000 }).catch(() => {});
    const rStep = await read();
    check("frame 61 after Step", rStep, 61);
    await page.click("#btn-play", { timeout: 30000 });
    await page.waitForTimeout(900);
    await page.click("#btn-play", { timeout: 30000 });
    await page.waitForTimeout(150);
    const rPlay = await read();
    rec.ok("compare: Play runs both sides in lockstep and Pause stops them on the same frame", !!rPlay.m && rPlay.m.frame > 61 && !!rPlay.origState && rPlay.origState.state === "PLAY" && /stopped/.test(await page.locator("#ctl-status").textContent()),
      JSON.stringify({ frame: rPlay.m && rPlay.m.frame, status: await page.locator("#ctl-status").textContent() }));
  } finally { await ctx.close(); }

  // ?right=s3 keeps the old hand-written S3 baseline reachable (manual step mode
  // turbo_rush.html?compare=1), with its pins untouched.
  {
    const { ctx, page } = await openPage(rec, { url: "/repo/web/turbo_compare.html?right=s3", width: 1280, height: 1000, wait: 400 });
    try {
      await page.waitForFunction(() => window.__COMPARE__ && window.__COMPARE__.ready === true, null, { timeout: 30000 }).catch(() => {});
      const r = await page.evaluate(() => {
        const li = document.getElementById("lila-frame");
        const lw = li.contentWindow;
        return { right: window.__COMPARE__.right, src: li.getAttribute("src"), m: window.__COMPARE__.metrics(),
          lilaApi: !!(lw && lw.__LILA_COMPARE__ && lw.__LILA_COMPARE__.ready) };
      });
      rec.ok("compare ?right=s3: S3 baseline selector loads turbo_rush.html?compare=1 (manual step mode) and runs", r.right === "s3" && r.src === "turbo_rush.html?compare=1" && r.lilaApi && !!r.m && r.m.right === "s3" && r.m.frame === 0 && r.m.originalHash === "8ECCB1855B79D83B" && r.m.originalHud.score === 0 && r.m.originalHud.speed === 34 && r.m.originalHud.hearts === 3 && r.m.originalHud.coins === 0 && /^[0-9A-F]{16}$/.test(r.m.lilaHash),
        JSON.stringify(r));
      if (r.m) rec.notes.push(`MEASURED s3 baseline frame 0 (?right=s3): identical ${r.m.identicalPct.toFixed(4)}%, diff ${r.m.diffCount} px, max delta ${r.m.maxDelta}; original hash ${r.m.originalHash} hud ${r.m.originalHud.label}; S3 hash ${r.m.lilaHash} hud ${r.m.lilaHud.label}`);
    } finally { await ctx.close(); }
  }
}

async function legTranspiledCompare(rec) {
  // Short, focused leg for the shared input/seed mapping on the transpiled
  // compare page. The heavy parity table lives in the turbo_compare leg; this
  // leg proves the shared map drives BOTH sides and is anti-vacuous under a
  // wrong-input-bit sabotage of web/turbo_compare_map.json.
  const mapFile = path.join(REPO, "web/turbo_compare_map.json");
  const map = JSON.parse(fs.readFileSync(mapFile, "utf8"));
  rec.ok("transpiled compare: shared map defines logical start/right/left/space on each side's own key/bit",
    map.actions.start.orig.key === "Enter" && map.actions.start.transpiled.bit === 8 &&
    map.actions.start.s3.bit === 3 && map.actions.right.orig.key === "ArrowRight" &&
    map.actions.right.transpiled.bit === 1 && map.actions.right.s3.bit === 1 &&
    map.actions.left.transpiled.bit === 0 && map.actions.space.transpiled.bit === 4 &&
    map.actions.space.orig.key === " " && map.keys.ArrowRight === "right" &&
    typeof map.rng.seed_mix_mul === "string" && map.rng.seed_base === 2654435769,
    JSON.stringify({ actions: map.actions, keys: map.keys }));

  const { ctx, page } = await openPage(rec, { url: "/repo/web/turbo_compare.html", width: 1280, height: 1000, wait: 400 });
  try {
    await page.waitForFunction(() => window.__COMPARE__ && window.__COMPARE__.ready === true, null, { timeout: 90000 }).catch(() => {});
    const r0 = await page.evaluate(() => {
      const m = window.__COMPARE__.metrics();
      const pm = window.__COMPARE__.map();
      return { right: window.__COMPARE__.right, pmRight: pm && pm.actions && pm.actions.right, m };
    });
    rec.ok("transpiled compare: page loaded the shared map file (right action -> transpiled bit and original key)",
      JSON.stringify(r0.pmRight) === JSON.stringify(map.actions.right) && r0.right === "transpiled", JSON.stringify(r0.pmRight));
    const hudEq = (m) => !!m && !!m.originalHud && !!m.lilaHud &&
      m.originalHud.score === m.lilaHud.score && m.originalHud.speed === m.lilaHud.speed &&
      m.originalHud.coins === m.lilaHud.coins && m.originalHud.hearts === m.lilaHud.hearts;
    rec.ok("transpiled compare: frame 0 HUD values are equal on both sides (score, speed, hearts, coins)",
      !!r0.m && r0.m.frame === 0 && r0.m.right === "transpiled" && hudEq(r0.m), JSON.stringify(r0.m && { o: r0.m.originalHud, l: r0.m.lilaHud }));
    if (r0.m) rec.notes.push(`MEASURED transpiled compare frame 0: identical ${r0.m.identicalPct.toFixed(4)}%, diff ${r0.m.diffCount} px, max delta ${r0.m.maxDelta}; original hash ${r0.m.originalHash} hud ${r0.m.originalHud.label}; Lila hash ${r0.m.lilaHash} hud ${r0.m.lilaHud.label}`);
    const go = async (n) => {
      await page.fill("#go-frame", String(n), { timeout: 60000 }); await page.click("#btn-go", { timeout: 180000 });
      await page.waitForFunction((n) => window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === n, n, { timeout: 90000 }).catch(() => {});
      return page.evaluate(() => ({ m: window.__COMPARE__.metrics(), st: (document.getElementById("orig-frame").contentWindow.__ORIG_HOOK__ || {}).state ? document.getElementById("orig-frame").contentWindow.__ORIG_HOOK__.state() : null, verdict: document.getElementById("verdict").textContent }));
    };
    // Baseline: frame 12 with no steering (Enter/start is sent on frame 0 by the page).
    const r12 = await go(12);
    rec.ok("transpiled compare: frame 12 HUD values are equal on both sides (score, speed, hearts, coins)",
      !!r12.m && r12.m.frame === 12 && hudEq(r12.m), JSON.stringify(r12.m && { o: r12.m.originalHud, l: r12.m.lilaHud }));
    rec.ok("transpiled compare: frame 12 verdict is DIFF and states the measured pixel numbers",
      !!r12.m && r12.m.verdict.ok === false && /^DIFF/.test(r12.verdict) && r12.verdict.includes(r12.m.diffCount + " px") && r12.verdict.includes("max delta " + r12.m.maxDelta) && r12.verdict.includes("identical pixels"), r12.verdict.slice(0, 180));
    if (r12.m) rec.notes.push(`MEASURED transpiled compare frame 12: identical ${r12.m.identicalPct.toFixed(4)}%, diff ${r12.m.diffCount} px, max delta ${r12.m.maxDelta}; original hash ${r12.m.originalHash} hud ${r12.m.originalHud.label}; Lila hash ${r12.m.lilaHash} hud ${r12.m.lilaHud.label}`);
    const base = r12.m;
    // Gameplay-level proof that input reaches the transpiled cart: hash the
    // right canvas pixels (state hash alone also changes with any input-word
    // bit, so pixels are the honest signal).
    const lilaPxHash = () => page.evaluate(() => {
      const c = document.getElementById("lila-frame").contentDocument.getElementById("screen");
      const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
      let h = 2166136261 >>> 0;
      for (let i = 0; i < d.length; i += 4) {
        h = Math.imul(h ^ d[i], 16777619) >>> 0;
        h = Math.imul(h ^ d[i + 1], 16777619) >>> 0;
        h = Math.imul(h ^ d[i + 2], 16777619) >>> 0;
      }
      return h.toString(16);
    });
    const baseLilaPx = await lilaPxHash();
    // Restart + real ArrowRight from frame 4 to frame 12, driven through the
    // shared map's original key and the page's own key->action table.
    await page.click("#btn-restart");
    await page.waitForFunction(() => window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === 0 && document.getElementById("ctl-status").textContent.includes("frame 0"), null, { timeout: 60000 }).catch(() => {});
    await go(4);
    await page.keyboard.down(map.actions.right.orig.key);
    await page.waitForTimeout(80);
    const rKey = await go(12);
    await page.keyboard.up(map.actions.right.orig.key);
    await page.waitForTimeout(80);
    const keyLilaPx = await lilaPxHash();
    const keyAction = map.keys[map.actions.right.orig.key] || map.keys["ArrowRight"];
    rec.ok("transpiled compare: real ArrowRight (shared map key -> action " + keyAction + ") reaches both sides",
      !!rKey.m && rKey.m.frame === 12 && new RegExp(keyAction).test(rKey.m.input) && !!rKey.st && rKey.st.px > 0.2 && rKey.m.originalHash !== base.originalHash,
      JSON.stringify({ input: rKey.m && rKey.m.input, px: rKey.st && rKey.st.px, oh: rKey.m && rKey.m.originalHash, baseOh: base && base.originalHash }));
    rec.ok("transpiled compare: transpiled canvas pixels change under the mapped ArrowRight key (steering reaches the cart)",
      !!rKey.m && !!base && keyLilaPx !== baseLilaPx && rKey.m.lilaHash !== base.lilaHash,
      JSON.stringify({ lilaPx: keyLilaPx, lilaPxNoInput: baseLilaPx, lh: rKey.m && rKey.m.lilaHash, lhNoInput: base && base.lilaHash }));
    if (rKey.m) rec.notes.push(`MEASURED transpiled compare frame 12 + ArrowRight: identical ${rKey.m.identicalPct.toFixed(4)}%, diff ${rKey.m.diffCount} px, max delta ${rKey.m.maxDelta}; original hash ${rKey.m.originalHash} hud ${rKey.m.originalHud.label}; Lila hash ${rKey.m.lilaHash} hud ${rKey.m.lilaHud.label}`);
    // Single Step advances both sides by exactly one frame.
    await page.click("#btn-step");
    await page.waitForFunction(() => window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === 13, null, { timeout: 30000 }).catch(() => {});
    const rStep = await page.evaluate(() => window.__COMPARE__.metrics());
    rec.ok("transpiled compare: single Step advances both sides by one frame (12 -> 13)",
      !!rStep && rStep.frame === 13 && !!rStep.lilaHud && !!rStep.originalHud && rStep.input === "none", JSON.stringify(rStep && { frame: rStep.frame, input: rStep.input, oh: rStep.originalHash, lh: rStep.lilaHash }));
  } finally { await ctx.close(); }
}

async function legTranspiledCalls(rec) {
  // Slice C: per-frame WebGL call-stream diff. Left = the original's real
  // WebGL context wrapped by a page-level tracer; right = the transpiled
  // cart's runtime trace (DOMJS_TRACE build of the general browser-JS wasm).
  // Frames 0, 60 and 150 with the shared seed/input from turbo_compare_map.json.
  const traceFile = path.join(REPO, "web/lila_domjs_trace.wasm");
  const defaultFile = path.join(REPO, "web/lila_domjs.wasm");
  const sha = (f) => { try { return require("node:crypto").createHash("sha256").update(fs.readFileSync(f)).digest("hex"); } catch (_) { return ""; } };
  // Slice D: the trace artifact is no longer committed; the gate builds it on
  // demand with scripts/build_web_js_wasm.sh --trace. Assert it is the trace
  // build and not the committed default (trace-off) wasm.
  const traceMod = (() => { try { return new WebAssembly.Module(fs.readFileSync(traceFile)); } catch (_) { return null; } })();
  const traceExports = traceMod ? WebAssembly.Module.exports(traceMod).map((e) => e.name) : [];
  rec.ok("transpiled calls: trace wasm was built on demand with --trace (not the committed default wasm)",
    !!traceMod && fs.existsSync(traceFile) && sha(traceFile) !== sha(defaultFile) && traceExports.includes("lila_js_gltrace_enabled") && traceExports.includes("lila_js_gltrace_frame_reset"),
    JSON.stringify({ sha: sha(traceFile).slice(0, 16), size: fs.existsSync(traceFile) ? fs.statSync(traceFile).size : 0, exports: traceExports.filter((n) => n.includes("gltrace")) }));

  const fnvText = (text) => {
    const b = Buffer.from(text || "", "utf8");
    let h = 0x811c9dc5;
    for (let i = 0; i < b.length; i++) { h ^= b[i]; h = Math.imul(h, 0x01000193) >>> 0; }
    return (h >>> 0).toString(16).padStart(8, "0");
  };
  const splitLines = (text) => {
    const a = text ? text.split("\n") : [];
    if (a.length && a[a.length - 1] === "") a.pop();
    return a;
  };
  // Independent record diff (does not trust the page's own verdict).
  const indepDiff = (ot, tt) => {
    const ol = splitLines(ot), tl = splitLines(tt);
    const n = Math.min(ol.length, tl.length);
    let identical = 0, first = null;
    for (let i = 0; i < n; i++) {
      if (ol[i] === tl[i]) { identical++; continue; }
      let ro = {}, rl = {};
      try { ro = JSON.parse(ol[i]); } catch (_) { ro = { m: "?" }; }
      try { rl = JSON.parse(tl[i]); } catch (_) { rl = { m: "?" }; }
      const sameM = ro.m === rl.m;
      first = { index: i, side: "both", method: sameM ? ro.m : ro.m + " vs " + rl.m };
      break;
    }
    if (!first && ol.length !== tl.length) {
      const i = n;
      if (ol.length > tl.length) {
        let ro = {}; try { ro = JSON.parse(ol[i]); } catch (_) {}
        first = { index: i, side: "original", method: ro.m };
      } else {
        let rl = {}; try { rl = JSON.parse(tl[i]); } catch (_) {}
        first = { index: i, side: "transpiled", method: rl.m };
      }
    }
    const match = ol.length === tl.length && first === null;
    return { verdict: match ? "CALLS-MATCH" : "CALLS-DIFF", ol, tl, identical, first };
  };
  // Slice D two-part verdict:
  // (a) STRUCT-MATCH — equal call counts, same method at every index, same
  //     call order, every non-float argument equal, shader source bytes
  //     equal, draw granularity equal, no unknown methods.
  // (b) float budget — every float field present in a record differs by at
  //     most 8 ULP (uniform payload hex arrays and f32 scalars). bufferData
  //     records store only an fnv hash of their float payload (no element
  //     fields), so buffer fnv diffs are counted and reported separately.
  const FLOAT_FIELDS = {
    uniformMatrix4fv: { bytes: "arr" }, uniform3fv: { bytes: "arr" }, uniform4fv: { bytes: "arr" },
    uniform1f: { x: "scalar" }, uniform2f: { x: "scalar", y: "scalar" }, uniform3f: { x: "scalar", y: "scalar", z: "scalar" },
  };
  const isFloatField = (m, k) => !!(FLOAT_FIELDS[m] && FLOAT_FIELDS[m][k]);
  const f32FromScalarHex = (h) => parseInt(h, 16) >>> 0;
  const f32FromBytesHex = (h, i) => {
    const s = h.slice(i * 8, i * 8 + 8);
    const b0 = parseInt(s.slice(0, 2), 16), b1 = parseInt(s.slice(2, 4), 16), b2 = parseInt(s.slice(4, 6), 16), b3 = parseInt(s.slice(6, 8), 16);
    return ((b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) >>> 0);
  };
  const ordF32 = (u) => ((u & 0x80000000) ? (~u) : (u ^ 0x80000000)) >>> 0;
  const ulpF32 = (a, b) => Math.abs(ordF32(a) - ordF32(b));
  // ULP budget is measured at the float field's magnitude scale: the ULP
  // unit is ulp(max |component| of the field in both records), and each
  // component is charged |a-b| / unit. This is the standard relative-error
  // measure; raw element-wise ULP (large where a matrix element is near zero
  // next to a large translation term) is reported too, not asserted.
  const f32Val = (u) => { const d = new DataView(new ArrayBuffer(4)); d.setUint32(0, u, false); return d.getFloat32(0, false); };
  const f32Bits = (v) => { const d = new DataView(new ArrayBuffer(4)); d.setFloat32(0, v, false); return d.getUint32(0, false) >>> 0; };
  const ulpUnitAt = (x) => {
    const ax = Math.abs(x);
    if (ax === 0) return 1.401298464324817e-45;
    const u = f32Bits(ax);
    return f32Val(u + 1) - ax;
  };
  const bitsOfField = (rec, key, kind, f32FromScalarHexUnused) => {
    if (kind === "arr") { const out = []; for (let j = 0; j < rec[key].length / 8; j++) out.push(f32FromBytesHex(rec[key], j)); return out; }
    return [f32FromScalarHex(rec[key])];
  };
  const structuralDiff = (a, b) => {
    if (a.m !== b.m) return "method";
    const ka = Object.keys(a).filter((k) => k !== "m"), kb = Object.keys(b).filter((k) => k !== "m");
    if (ka.join(",") !== kb.join(",")) return "keys";
    for (const k of ka) {
      if (isFloatField(a.m, k)) continue; // float budget, part (b)
      if (a.m === "bufferData" && k === "fnv") continue; // float payload hash, reported separately
      if (JSON.stringify(a[k]) !== JSON.stringify(b[k])) return "arg:" + k;
    }
    return "";
  };
  const ULP_BUDGET = 8;

  const { ctx, page } = await openPage(rec, { url: "/repo/web/turbo_compare.html", width: 1280, height: 1000, wait: 400 });
  try {
    await page.waitForFunction(() => window.__COMPARE__ && window.__COMPARE__.ready === true, null, { timeout: 90000 }).catch(() => {});
    const read = () => page.evaluate(() => {
      const m = window.__COMPARE__.metrics();
      const os = window.__COMPARE__.callStream("original");
      const ts = window.__COMPARE__.callStream("transpiled");
      return {
        m,
        calls: m ? m.calls : null,
        os: os ? { count: os.count, digest: os.digest, enabled: os.enabled, text: os.text, records: os.records, frame: os.frame } : null,
        ts: ts ? { count: ts.count, digest: ts.digest, enabled: ts.enabled, text: ts.text, records: ts.records, frame: ts.frame } : null,
        panel: {
          verdict: (document.getElementById("m-calls-verdict") || {}).textContent,
          counts: (document.getElementById("m-calls-counts") || {}).textContent,
          digests: (document.getElementById("m-calls-digests") || {}).textContent,
          first: (document.getElementById("m-calls-first") || {}).textContent,
        },
      };
    });
    const goFrame = async (n) => {
      await page.fill("#go-frame", String(n), { timeout: 60000 });
      await page.click("#btn-go", { timeout: 180000 });
      await page.waitForFunction((n) => window.__COMPARE__ && window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === n, n, { timeout: n >= 60 ? 120000 : 60000 }).catch(() => {});
      await page.waitForTimeout(60);
      return read();
    };
    const checkFrame = (n, r) => {
      const base = `transpiled calls frame ${n}: `;
      const c = r.calls, os = r.os, ts = r.ts;
      rec.ok(base + "both tracers are enabled and the page renders the call-stream panel", !!c && c.enabled === true && !!os && !!ts && os.enabled === true && ts.enabled === true && r.panel.verdict && /CALLS-/.test(r.panel.verdict),
        JSON.stringify({ ce: c && c.enabled, oe: os && os.enabled, te: ts && ts.enabled, panel: r.panel }));
      if (!c || !os || !ts) return;
      const ind = indepDiff(os.text, ts.text);
      // Whole-frame stream dumpable to JSON: records parse and match the count.
      rec.ok(base + "full frame stream dumps to JSON (records parse, count matches)",
        Array.isArray(os.records) && Array.isArray(ts.records) && os.records.length === os.count && ts.records.length === ts.count && (() => { try { JSON.parse(JSON.stringify({ o: os.records, t: ts.records })); return true; } catch (_) { return false; } })(),
        JSON.stringify({ oc: os.count, or: os.records && os.records.length, tc: ts.count, tr: ts.records && ts.records.length }));
      // ---- part (a): STRUCT-MATCH ----
      const om = os.records.map((x) => x.m), tm = ts.records.map((x) => x.m);
      let firstMethodDiff = -1;
      for (let i = 0; i < Math.min(om.length, tm.length); i++) if (om[i] !== tm[i]) { firstMethodDiff = i; break; }
      const drawSig = (recs) => recs.filter((x) => x.m === "drawElements" || x.m === "drawArrays").map((x) => JSON.stringify(x));
      const so = os.records.filter((x) => x.m === "shaderSource"), st = ts.records.filter((x) => x.m === "shaderSource");
      const shaderSrcOk = JSON.stringify(so) === JSON.stringify(st);
      const drawsOk = JSON.stringify(drawSig(os.records)) === JSON.stringify(drawSig(ts.records));
      // ---- part (b): float budget over the recorded float fields ----
      let structCount = 0, structEx = null, maxUlp = 0, over1 = 0, floatFields = 0, bufFnvDiffs = 0, rawMaxUlp = 0, worstField = null;
      let nonModelMax = 0, nonModelOver1 = 0, modelMax = 0, modelOver1 = 0;
      const byLoc = {};
      const N = Math.min(os.records.length, ts.records.length);
      for (let i = 0; i < N; i++) {
        const a = os.records[i], b = ts.records[i];
        const ffAll = FLOAT_FIELDS[a.m];
        if (ffAll) {
          for (const k of Object.keys(ffAll)) {
            if (ffAll[k] === "arr" && typeof a[k] !== "string") continue;
            const lk = (a.loc || a.m) + " " + k;
            if (!byLoc[lk]) byLoc[lk] = { max: 0, over1: 0, n: 0 };
          }
        }
        if (JSON.stringify(a) === JSON.stringify(b)) continue;
        const sd = structuralDiff(a, b);
        if (sd) { structCount++; if (!structEx) structEx = { i, m: a.m, sd }; }
        if (a.m === "bufferData" && a.fnv !== b.fnv) bufFnvDiffs++;
        const ff = FLOAT_FIELDS[a.m];
        if (!ff) continue;
        for (const k of Object.keys(ff)) {
          if (typeof a[k] !== "string" || typeof b[k] !== "string") continue;
          if (ff[k] === "arr" && a[k].length !== b[k].length) continue;
          const ba = bitsOfField(a, k, ff[k]), bb = bitsOfField(b, k, ff[k]);
          let scale = 0;
          for (const u of ba) { const v = Math.abs(f32Val(u)); if (v > scale) scale = v; }
          for (const u of bb) { const v = Math.abs(f32Val(u)); if (v > scale) scale = v; }
          const unit = ulpUnitAt(scale);
          for (let j = 0; j < ba.length; j++) {
            if (ba[j] === bb[j]) continue;
            floatFields++;
            const rawU = ulpF32(ba[j], bb[j]);
            if (rawU > rawMaxUlp) rawMaxUlp = rawU;
            const u = Math.abs(f32Val(ba[j]) - f32Val(bb[j])) / unit;
            if (u > 1) over1++;
            const lk = (a.loc || a.m) + " " + k;
            if (!byLoc[lk]) byLoc[lk] = { max: 0, over1: 0, n: 0 };
            byLoc[lk].n++; if (u > 1) byLoc[lk].over1++; if (u > byLoc[lk].max) byLoc[lk].max = u;
            const isModel = a.loc === "u:uModel";
            if (isModel) { if (u > 1) modelOver1++; if (u > modelMax) modelMax = u; }
            else { if (u > 1) nonModelOver1++; if (u > nonModelMax) nonModelMax = u; }
            if (u > maxUlp) { maxUlp = u; worstField = { i, m: a.m, k, j, loc: a.loc || a.p || null, a: f32Val(ba[j]), b: f32Val(bb[j]), scale, resolution: unit, rawU: rawU }; }
          }
        }
      }
      const countsOk = os.count === ts.count && ind.ol.length === ind.tl.length && c.originalCount === os.count && c.transpiledCount === ts.count && os.frame === n && ts.frame === n;
      const orderOk = firstMethodDiff < 0 && om.length === tm.length && !os.records.some((x) => x.unknown) && !ts.records.some((x) => x.unknown);
      const structOk = countsOk && orderOk && shaderSrcOk && drawsOk && structCount === 0;
      rec.ok(base + "STRUCT-MATCH: call counts, call order, method at every index, every non-float argument, shader source bytes, draw granularity and no unknown methods", structOk,
        JSON.stringify({ verdict: structOk ? "STRUCT-MATCH" : "STRUCT-DIFF", countsOk, orderOk, shaderSrcOk, drawsOk, structCount, structEx, firstMethodDiff, draws: drawSig(os.records).length, oc: os.count, tc: ts.count }));
      const floatOk = maxUlp <= ULP_BUDGET;
      const fieldReport = Object.keys(byLoc).sort().map((k) => `${k}: max ${byLoc[k].max.toFixed(3)} ULP, ${byLoc[k].over1} over 1`).join("; ");
      rec.ok(base + `float budget: every float field including uModel differs by at most ${ULP_BUDGET} ULP (measured max ${maxUlp.toFixed(3)} ULP on ${worstField ? (worstField.loc || worstField.m) + " " + worstField.k : "none"}, ${over1} components over 1 ULP in total; per field: ${fieldReport})`, floatOk,
        JSON.stringify({ maxUlp, over1, worstField, floatFields, budget: ULP_BUDGET, bufFnvDiffs, rawElementMaxUlp: rawMaxUlp, byLoc }));
      // Record-by-record diff: page numbers equal the gate's independent diff.
      const pageFd = c.firstDivergence;
      const fdIndexOk = pageFd ? (pageFd.index === (ind.first ? ind.first.index : -1) && pageFd.side === (ind.first ? ind.first.side : "") && pageFd.method === (ind.first ? ind.first.method : "")) : !ind.first;
      rec.ok(base + "page call-stream verdict and first divergence equal the gate's independent record diff",
        c.verdict === ind.verdict && c.identicalRecords === ind.identical && fdIndexOk,
        JSON.stringify({ page: { v: c.verdict, id: c.identicalRecords, fd: pageFd && { i: pageFd.index, s: pageFd.side, m: pageFd.method } }, gate: { v: ind.verdict, id: ind.identical, fd: ind.first } }));
      rec.ok(base + "frame digests equal FNV-1a-32 over the canonical record text and are shown on the page",
        os.digest === fnvText(os.text) && ts.digest === fnvText(ts.text) && c.originalDigest === os.digest && c.transpiledDigest === ts.digest && r.panel.digests.includes(os.digest) && r.panel.digests.includes(ts.digest),
        JSON.stringify({ od: os.digest, of: fnvText(os.text), td: ts.digest, tf: fnvText(ts.text), cd: c.originalDigest, ct: c.transpiledDigest }));
      // HUD parity on the same frames (unchanged from Slice B).
      rec.ok(base + "HUD values are equal on both sides (score, speed, coins, hearts)",
        !!r.m && !!r.m.originalHud && !!r.m.lilaHud && r.m.originalHud.score === r.m.lilaHud.score && r.m.originalHud.speed === r.m.lilaHud.speed && r.m.originalHud.coins === r.m.lilaHud.coins && r.m.originalHud.hearts === r.m.lilaHud.hearts,
        JSON.stringify({ o: r.m && r.m.originalHud, l: r.m && r.m.lilaHud }));
      if (n === 0) {
        const src = os.records.filter((x) => x.m === "shaderSource");
        const withSrc = src.filter((x) => typeof x.src === "string" && x.src.length > 0);
        const noSrc = src.filter((x) => x.src === undefined && typeof x.fnv === "string" && typeof x.len === "number");
        rec.ok(base + "record shape: 4 shaderSource (3 first-sight full texts + 1 repeat), 42 bufferData, clear + 4 createShader + drawElements present",
          src.length === 4 && withSrc.length === 3 && noSrc.length === 1 && os.records.filter((x) => x.m === "bufferData").length === 42 && os.records.filter((x) => x.m === "createShader").length === 4 && os.records.some((x) => x.m === "clear") && os.records.filter((x) => x.m === "drawElements").length > 50,
          JSON.stringify({ shaderSource: src.length, withSrc: withSrc.length, noSrc: noSrc.length, createShader: os.records.filter((x) => x.m === "createShader").length, clear: os.records.filter((x) => x.m === "clear").length, bufferData: os.records.filter((x) => x.m === "bufferData").length, drawElements: os.records.filter((x) => x.m === "drawElements").length }));
      }
      const fd = c.firstDivergence;
      rec.notes.push(`MEASURED calls frame ${n}: ${structOk ? "STRUCT-MATCH" : "STRUCT-DIFF"} floatBudget=${floatOk ? "OK" : "FAIL"} maxULP=${maxUlp.toFixed(3)} worst=${worstField ? (worstField.loc || worstField.m) + "." + worstField.k : "none"} over1ULP=${over1} fields=${fieldReport} rawElementMaxULP=${rawMaxUlp} floatFields=${floatFields} bufferDataFnvDiffs=${bufFnvDiffs}; rawRecordVerdict=${c.verdict} originalCount=${c.originalCount} transpiledCount=${c.transpiledCount} identicalRecords=${c.identicalRecords} firstRawDivergence=${fd ? "#" + fd.index + " (" + fd.side + ") " + fd.method : "none"} originalDigest=${c.originalDigest} transpiledDigest=${c.transpiledDigest}; structuralDiffs=${structCount}`);
    };
    const r0 = await read();
    checkFrame(0, r0);
    for (const n of [60, 150]) checkFrame(n, await goFrame(n));
  } finally { await ctx.close(); }
}

async function legTranspiledPixelsReal(rec) {
  // Slice D: transpiled cart on a real WebGL context (?gl=real, DOMJS_GLREAL
  // wasm). Both canvases rasterize with the same browser GL rasteriser, with
  // the in-canvas DOM overlay off (real GL output only).
  const realFile = path.join(REPO, "web/lila_domjs_glreal.wasm");
  const realMod = (() => { try { return new WebAssembly.Module(fs.readFileSync(realFile)); } catch (_) { return null; } })();
  const realImports = realMod ? WebAssembly.Module.imports(realMod) : [];
  const realExports = realMod ? WebAssembly.Module.exports(realMod).map((e) => e.name) : [];
  rec.ok("transpiled pixels real: DOMJS_GLREAL wasm was built on demand (env.lila_gl_bridge import + lila_js_glreal_set export)",
    !!realMod && realImports.some((i) => i.module === "env" && i.name === "lila_gl_bridge") && realExports.includes("lila_js_glreal_set"),
    JSON.stringify({ imports: realImports, hasSet: realExports.includes("lila_js_glreal_set") }));
  // Pinned measured floors (percent of 512x384 canvas pixels identical).
  const FLOOR = { 0: 100, 60: 100, 150: 100 };
  const { ctx, page } = await openPage(rec, { url: "/repo/web/turbo_compare.html?gl=real", width: 1280, height: 1000, wait: 400 });
  try {
    await page.waitForFunction(() => window.__COMPARE__ && (window.__COMPARE__.ready === true || window.__COMPARE__.error), null, { timeout: 120000 }).catch(() => {});
    const read = () => page.evaluate(() => ({
      m: window.__COMPARE__.metrics(),
      verdict: (document.getElementById("verdict") || {}).textContent || "",
    }));
    const hudEq = (m) => !!m && !!m.originalHud && !!m.lilaHud &&
      m.originalHud.score === m.lilaHud.score && m.originalHud.speed === m.lilaHud.speed &&
      m.originalHud.coins === m.lilaHud.coins && m.originalHud.hearts === m.lilaHud.hearts;
    const check = (n, r) => {
      const m = r.m, base = `transpiled pixels real frame ${n}: `;
      const floor = FLOOR[n];
      rec.ok(base + "right canvas draws on the real WebGL context (?gl=real, DOMJS_GLREAL wasm)",
        !!m && m.frame === n && m.glReal === true && m.lilaGlReal === true,
        JSON.stringify(m && { frame: m.frame, glReal: m.glReal, lilaGlReal: m.lilaGlReal }));
      rec.ok(base + "HUD values are equal on both sides (score, speed, coins, hearts)",
        hudEq(m), JSON.stringify(m && { o: m.originalHud, l: m.lilaHud }));
      if (!m) return;
      rec.ok(base + `identical pixel fraction is at or above the pinned floor ${floor}% (measured ${m.identicalPct.toFixed(4)}%, max delta ${m.maxDelta}, mean abs ${m.meanAbs.toFixed(4)})`,
        m.identicalPct >= floor,
        JSON.stringify({ identicalPct: m.identicalPct, floor, diffCount: m.diffCount, maxDelta: m.maxDelta, meanAbs: m.meanAbs }));
      rec.notes.push(`MEASURED transpiled pixels real frame ${n}: identical ${m.identicalPct.toFixed(4)}% (${m.identical} px), diff ${m.diffCount} px, max delta ${m.maxDelta}, mean abs delta ${m.meanAbs.toFixed(4)}; floor ${floor}%; HUD original ${m.originalHud.label} / Lila ${m.lilaHud.label}`);
    };
    const r0 = await read();
    check(0, r0);
    for (const n of [60, 150]) {
      await page.fill("#go-frame", String(n), { timeout: 60000 });
      await page.click("#btn-go", { timeout: 240000 });
      await page.waitForFunction((n) => window.__COMPARE__.metrics() && window.__COMPARE__.metrics().frame === n, n, { timeout: 180000 }).catch(() => {});
      await page.waitForTimeout(60);
      check(n, await read());
    }
  } finally { await ctx.close(); }
}

// Build a sabotage cart where ONE promoted source accumulator chain
// (`wheelSpin`) is forced back to f32, through the real js_front + lilac
// pipeline into a temp file. The committed cart is not modified.
function buildForcedF32Cart() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "lila-sab-f32-"));
  const cfg = path.join(REPO, "runtime/src/engine_config.zig");
  const origCfg = fs.readFileSync(cfg);
  const lila = path.join(tmp, "sab.lila");
  const cart = path.join(tmp, "sab.libyte");
  try {
    execFileSync("node", ["--expose-internals", path.join(REPO, "scripts/js_front.mjs"),
      path.join(REPO, "demo/turbo_rush/turbo_rush_source.html"), "-o", lila, "--seed-name", "COMPARE"],
      { cwd: REPO, env: Object.assign({}, process.env, { JS_FRONT_SABOTAGE_F32_CHAIN: "wheelSpin" }), stdio: "pipe" });
    try {
      const profileCmd = `source "${path.join(REPO, "scripts/engine_profiles.sh")}"; load_profile custom; apply_override mem_mb=8; apply_override max_fns=512; apply_override max_instr=400000; apply_override max_pool=65535; engine_write_config web_js "${cfg}"`;
      execFileSync("bash", ["-c", profileCmd], { cwd: REPO, env: process.env, stdio: "pipe" });
      execFileSync(path.join(REPO, "compiler/target/release/lilac"), ["build", lila, "-o", cart], { cwd: REPO, env: process.env, stdio: "pipe" });
    } finally {
      fs.writeFileSync(cfg, origCfg);
    }
    return fs.readFileSync(cart);
  } finally {
    try { fs.rmSync(tmp, { recursive: true, force: true }); } catch (_) {}
  }
}

// ---------------------------------------------------------------- run
const legs = [
  ["index", legIndex, { file: "web/index.html", find: 'id="screen"', replace: 'id="scren"', root: REPO, url: "/web/index.html" }],
  ["turbo_rush_frozen", legTurboFrozen, { file: "web/turbo_rush.html", find: 'id="hud-frame"', replace: 'id="hud-framX"', root: REPO, url: "/web/turbo_rush.html" }],
  ["turbo_rush_live", legTurboLive, { file: "web/turbo_rush.html", find: 'id="screen"', replace: 'id="scren"', root: REPO, url: "/web/turbo_rush.html" }],
  ["ui_preview", legUiPreview, { file: "web/ui_preview.html", find: 'id="screen"', replace: 'id="scren"', root: REPO, url: "/web/ui_preview.html" }],
  ["editor_app", legEditorApp, {
    file: "web/editor_host.js", mutate: "/web/editor_host.js",
    find: "const GIZMO_OVERLAY_RGB = [[255, 0, 0], [0, 255, 0], [0, 0, 255]];",
    replace: "const GIZMO_OVERLAY_RGB = [[109, 131, 155], [109, 131, 155], [109, 131, 155]];",
    expectFail: "gizmo axis tips render pure", root: REPO, url: "/web/editor_app.html",
  }],
  ["editor", legEditor, { file: "web/editor.html", find: 'id="status"', replace: 'id="statuX"', root: REPO, url: "/web/editor.html" }],
  ["export_bundle", legExport, { file: "loader.js", find: "ex.lila_init(blobPtr", replace: "ex.lila_initX(blobPtr", root: path.resolve(EXPORT), url: "/export/index.html" }],
  ["turbo_rush_source", legTurboSource, { file: "demo/turbo_rush/turbo_rush_source.html", find: 'id="startBtn"', replace: 'id="startBtX"', root: REPO, url: "/repo/demo/turbo_rush/turbo_rush_source.html" }],
  ["lila_demo", legLilaDemo, { file: "turbo_rush/lila_demo.html", find: 'src="../demo/turbo_rush/turbo_rush_source.html"', replace: 'src="../demo/turbo_rush/missing_gate.html"', root: REPO, url: "/repo/turbo_rush/lila_demo.html" }],
  ["transpiled_cart", legTranspiledCart, {
    file: "web/js_cart.html", mutate: "/repo/web/js_cart.html",
    find: "const src = new Uint8Array(ex.memory.buffer, ptr, w * h * 3);",
    replace: "const src = new Uint8Array(ex.memory.buffer, ptr, 0); /* SABOTAGE: empty frame */",
    expectFail: "transpiled cart: frame 0 canvas is the real menu scene", root: REPO, url: "/repo/web/js_cart.html",
  }],
  ["turbo_compare", legTurboCompare, {
    file: "web/turbo_compare.html", mutate: "/repo/web/turbo_compare.html",
    find: "const ok = s.diff.diffCount === 0 && s.diff.maxDelta === 0 && stateEq;",
    replace: "const ok = true; /* SABOTAGE: fake MATCH */",
    expectFail: "verdict is DIFF and matches the measured numbers", root: REPO, url: "/repo/web/turbo_compare.html",
  }],
  ["transpiled_compare", legTranspiledCompare, {
    file: "web/turbo_compare_map.json", mutate: "/repo/web/turbo_compare_map.json",
    find: '"right": { "orig": { "key": "ArrowRight" }, "transpiled": { "bit": 1 }, "s3": { "bit": 1 } },',
    replace: '"right": { "orig": { "key": "ArrowRight" }, "transpiled": { "bit": 14 }, "s3": { "bit": 1 } },',
    expectFail: "transpiled compare: transpiled canvas pixels change under the mapped ArrowRight key",
    root: REPO, url: "/repo/web/turbo_compare.html",
  }],
  ["transpiled_calls", legTranspiledCalls, {
    file: "web/js_cart.html", mutate: "/repo/web/js_cart.html",
    find: "    digest: glTraceHex(ex.lila_js_gltrace_digest()),\n    text,\n  };",
    replace: "    digest: glTraceHex(ex.lila_js_gltrace_digest()),\n    text: (() => { const ls = text.split(\"\\n\").filter((x) => x.length); const i = ls.map((x, j) => x.includes('\\\"m\\\":\\\"drawElements\\\"') ? j : -1).filter((j) => j >= 0).pop(); if (i !== undefined) ls.splice(i, 1); return ls.join(\"\\n\") + \"\\n\"; })(), /* SABOTAGE: drop the last draw record */\n  };",
    expectFail: "transpiled calls frame 0: STRUCT-MATCH",
    root: REPO, url: "/repo/web/turbo_compare.html",
    extra: [{
      tag: "float",
      replace: "    digest: glTraceHex(ex.lila_js_gltrace_digest()),\n    text: (() => { const ls = text.split(\"\\n\"); for (let i = 0; i < ls.length; i++) { if (ls[i].includes('\\\"m\\\":\\\"uniformMatrix4fv\\\"')) { const m = ls[i].match(/\\\"bytes\\\":\\\"([0-9a-f]+)\\\"/); if (m) { const dv = new DataView(new ArrayBuffer(4)); for (let k = 0; k < 4; k++) dv.setUint8(k, parseInt(m[1].slice(k * 2, k * 2 + 2), 16)); dv.setFloat32(0, dv.getFloat32(0, true) + 1e-3, true); let nh = \"\"; for (let k = 0; k < 4; k++) nh += dv.getUint8(k).toString(16).padStart(2, \"0\"); ls[i] = ls[i].slice(0, m.index) + '\\\"bytes\\\":\\\"' + nh + m[1].slice(8) + '\\\"' + ls[i].slice(m.index + m[0].length); } break; } } return ls.join(\"\\n\"); })(), /* SABOTAGE: change one matrix element by 1e-3 */\n  };",
      expectFail: "transpiled calls frame 0: float budget",
    }, {
      tag: "f32chain",
      file: "turbo_rush/turbo_rush_html.libyte",
      mutate: "/repo/turbo_rush/turbo_rush_html.libyte",
      bodyBuilder: buildForcedF32Cart,
      marker: "JS_FRONT_SABOTAGE_F32_CHAIN=wheelSpin forced cart",
      expectFail: "transpiled calls frame (0|60|150): float budget",
    }],
  }],
  ["transpiled_pixels_real", legTranspiledPixelsReal, {
    file: "web/js_cart.html", mutate: "/repo/web/js_cart.html",
    find: "      case 27: gl.clearColor(f(a), f(b), f(c), f(d)); return 0;\n      case 28: gl.clear(a | 0); return 0;\n      case 29: gl.enable(a | 0); return 0;\n      case 30: gl.disable(a | 0); return 0;\n      case 31: gl.viewport(a | 0, b | 0, c | 0, d | 0); return 0;\n      case 32: gl.drawElements(a | 0, b | 0, c | 0, d | 0); return 0;",
    replace: "      case 27: gl.clearColor(f(a), f(b), f(c), f(d)); return 0;\n      case 28: window.__SAB_PEND__ = null; gl.clear(a | 0); return 0; /* SABOTAGE: drop the deferred last draw of the previous frame */\n      case 29: gl.enable(a | 0); return 0;\n      case 30: gl.disable(a | 0); return 0;\n      case 31: gl.viewport(a | 0, b | 0, c | 0, d | 0); return 0;\n      case 32: if (window.__SAB_PEND__) gl.drawElements(window.__SAB_PEND__[0], window.__SAB_PEND__[1], window.__SAB_PEND__[2], window.__SAB_PEND__[3]); window.__SAB_PEND__ = [a | 0, b | 0, c | 0, d | 0]; return 0; /* SABOTAGE: keep the last draw pending; the next clear drops it */",
    expectFail: "transpiled pixels real frame (0|60|150): identical pixel fraction is at or above the pinned floor",
    root: REPO, url: "/repo/web/turbo_compare.html?gl=real",
  }],
].filter(([name]) => !ONLY || name === ONLY);

let totalPass = 0, totalFail = 0, totalSkip = 0, sabotageOk = 0, sabotageBad = 0;

for (const [name, fn, sab] of legs) {
  console.log(`\n== LEG ${name}`);
  const rec = newRec(name);
  try { await fn(rec); } catch (e) { rec.error("exception: " + (e && e.message ? e.message.split("\n")[0] : String(e))); }
  totalPass += rec.pass; totalFail += rec.fail; totalSkip += rec.skipped;
  for (const n of rec.notes) console.log("  " + n);
  for (const f of rec.fails) console.log("  FAIL: " + f);
  console.log(`LEG ${name}: PASS ${rec.pass} FAIL ${rec.fail} SKIP ${rec.skipped}`);
}

// sabotage (anti-vacuous) legs: mutate one served file, assert the mutation
// really reached the browser, then assert the same leg FAILS on it. A leg may
// list extra sabotage jobs (`sab.extra`) that reuse the same leg function.
const sabotageJobs = [];
for (const [name, fn, sab] of legs) {
  if (!sab) continue;
  sabotageJobs.push([name, fn, sab]);
  for (const extra of sab.extra || []) sabotageJobs.push([name + ":" + (extra.tag || "extra"), fn, Object.assign({}, sab, extra)]);
}
for (const [name, fn, sab] of sabotageJobs) {
  console.log(`\n== SABOTAGE ${name}`);
  const urlPath = new URL(sab.mutate || sab.url, base).pathname;
  const filePath = path.join(sab.root, sab.file);
  let orig = "";
  try { orig = fs.readFileSync(filePath, "utf8"); } catch (e) { orig = ""; }
  const post = { hits: 0, body: "", ok: false, marker: sab.marker || sab.replace || "" };
  if (sab.bodyBuilder) {
    try {
      const body = await sab.bodyBuilder();
      const origBuf = fs.readFileSync(filePath);
      post.body = body;
      post.ok = Buffer.isBuffer(body) && body.length > 0 && !body.equals(origBuf);
      post.marker = sab.marker || "forced-f32-cart";
    } catch (e) {
      post.ok = false;
      console.log(`SABOTAGE ${name}: bodyBuilder failed: ${String(e && e.message ? e.message : e).slice(0, 200)}`);
    }
  } else if (orig && orig.includes(sab.find)) {
    post.body = orig.split(sab.find).join(sab.replace);
    post.ok = post.body !== orig && post.body.includes(sab.replace) && !post.body.includes(sab.find + " ") ;
  }
  // the mutation must have changed the served bytes before the browser sees it
  const landedFile = post.ok && (sab.bodyBuilder ? true : post.body !== orig);
  if (!landedFile) {
    sabotageBad++;
    console.log(`SABOTAGE ${name}: NOT LANDED — pattern ${JSON.stringify(sab.bodyBuilder ? "(built cart)" : sab.find)} not found in ${sab.file} (or replacement is a no-op)`);
    continue;
  }
  mutations.set(urlPath, { body: post.body, marker: post.marker, hits: 0 });
  const before = mutations.get(urlPath).hits;
  const rec = newRec("sabotage:" + name);
  try { await fn(rec); } catch (e) { rec.error("exception: " + (e && e.message ? e.message.split("\n")[0] : String(e))); }
  const hits = mutations.get(urlPath).hits - before;
  mutations.delete(urlPath);
  const landed = hits > 0;
  const expect = sab.expectFail ? new RegExp(sab.expectFail) : null;
  const expectHit = !expect || rec.fails.some((f) => expect.test(f));
  const targetHit = rec.fails.find((f) => expect && expect.test(f)) || "";
  const killed = rec.fail > 0 && expectHit;
  if (landed && killed) {
    sabotageOk++;
    console.log(`SABOTAGE ${name}: LANDED (served mutated ${sab.file} ${hits}x, marker ${JSON.stringify(post.marker)}) and KILLED the leg (${rec.fail} failures${expect ? `; target assertion failed: ${targetHit.slice(0, 120)}` : `, first: ${(rec.fails[0] || "").slice(0, 110)}`})`);
  } else {
    sabotageBad++;
    if (!landed) console.log(`SABOTAGE ${name}: NOT LANDED — mutated bytes were never served (hits=${hits})`);
    else if (!expectHit) console.log(`SABOTAGE ${name}: LANDED and the leg failed, but the expected assertion (${expect.source}) did NOT fail — anti-vacuous check failed; failures: ${JSON.stringify(rec.fails.slice(0, 4).map((f) => f.slice(0, 160)))}`);
    else console.log(`SABOTAGE ${name}: LANDED but leg still PASSED (${rec.pass} pass) — vacuous leg!`);
  }
}

await browser.close();
server.close();

console.log("\n================ BROWSER PAGES GATE SUMMARY ================");
console.log(`checks: PASS ${totalPass} FAIL ${totalFail} SKIP ${totalSkip}`);
console.log(`sabotage legs: ${sabotageOk} landed+killed / ${sabotageJobs.length} (bad ${sabotageBad})`);
console.log(`RESULT: ${totalFail === 0 && sabotageBad === 0 && sabotageOk === sabotageJobs.length ? "PASS" : "FAIL"}`);
process.exit(totalFail === 0 && sabotageBad === 0 && sabotageOk === sabotageJobs.length ? 0 : 1);
