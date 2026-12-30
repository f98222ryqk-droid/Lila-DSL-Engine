// e10_4b_framediff.mjs — lockstep canvas diff of default vs ?fastmath=1
// for one Turbo Rush route over every tick of the fixed input script.
// Two same-origin iframes step together; pixels are compared inside the page.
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
const TICKS = Number(arg("ticks", "900"));
const ROUTE_ARG = arg("route", "ssa");
const OUT = arg("out", "");
const FAST_ARG = arg("fastmath", "1");
const START_NAME = "COMPARE";
let chromium = null;
for (const d of [process.env.LILA_PLAYWRIGHT_DIR, ...(process.env.NODE_PATH || "").split(path.delimiter), path.join(ROOT, "build/playwright/node_modules"), "playwright"].filter(Boolean)) {
  try { ({ chromium } = require(d === "playwright" ? d : path.join(d, "playwright"))); break; } catch (_) {}
}
if (!chromium) { console.error("e10_4b_framediff: cannot load playwright"); process.exit(2); }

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

const routes = {
  ssa: { page: "web/js_cart_ssa.html", cart: "turbo_rush_ssa_html.libyte", wasm: "lila_domjs_ssa.wasm", fastWasm: "lila_domjs_ssa_fastmath.wasm" },
  legacy: { page: "web/js_cart.html", cart: "turbo_rush_html.libyte", wasm: "lila_domjs_glreal.wasm", fastWasm: "lila_domjs_glreal_fastmath.wasm" },
};
const route = routes[ROUTE_ARG];
if (!route) { console.error("bad --route"); process.exit(2); }

const MIME = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm", ".libyte": "application/octet-stream", ".lila": "text/plain; charset=utf-8",
};
const server = http.createServer((req, res) => {
  try {
    const url = new URL(req.url, "http://x");
    if (url.pathname === "/__harness") {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
      res.end(`<!doctype html><meta charset="utf-8"><style>body{margin:0}iframe{width:520px;height:400px;border:0}</style>
<iframe id="o"></iframe><iframe id="f"></iframe><script>
const p=new URLSearchParams(location.search);
document.getElementById('o').src=p.get('old');
document.getElementById('f').src=p.get('fast');
</script>`);
      return;
    }
    if (url.pathname === "/favicon.ico") { res.writeHead(204); res.end(); return; }
    const file = path.resolve(ROOT, "." + decodeURIComponent(url.pathname));
    if (file !== ROOT && !file.startsWith(ROOT + path.sep)) { res.writeHead(403); res.end("no"); return; }
    res.writeHead(200, { "content-type": MIME[path.extname(file)] || "application/octet-stream", "cache-control": "no-store" });
    res.end(fs.readFileSync(file));
  } catch (_) { res.writeHead(404); res.end("not found"); }
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const BASE = `http://127.0.0.1:${server.address().port}`;

const browser = await chromium.launch({ args: ["--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-dev-shm-usage"] });
const ctx = await browser.newContext({ viewport: { width: 1280, height: 720 }, deviceScaleFactor: 1 });
await ctx.route("**/*", (r) => {
  if (r.request().url().startsWith(BASE)) r.continue();
  else r.fulfill({ status: 200, contentType: "text/css", body: "" });
});
await ctx.addInitScript(() => { window.__JS_CLOCK_ORIGIN__ = 0; });
const page = await ctx.newPage();
const errors = [];
page.on("pageerror", (e) => errors.push("pageerror:" + String(e).slice(0, 200)));
page.on("console", (m) => { if (m.type() === "error") errors.push("console:" + m.text().slice(0, 200)); });
const baseQ = `compare=1&gl=real&cart=${route.cart}`;
const oldUrl = `/${route.page}?${baseQ}&wasm=${route.wasm}`;
const fastUrl = `/${route.page}?${baseQ}&wasm=${route.fastWasm}&fastmath=${encodeURIComponent(FAST_ARG)}&ftrace=1`;
await page.goto(`${BASE}/__harness?${new URLSearchParams({ old: oldUrl, fast: fastUrl })}`, { waitUntil: "load", timeout: 60000 });
await page.waitForFunction(() => {
  const o = document.getElementById("o").contentWindow, f = document.getElementById("f").contentWindow;
  return o && f && o.__JS_COMPARE__ && f.__JS_COMPARE__ && o.__JS_COMPARE__.ready === true && f.__JS_COMPARE__.ready === true;
}, null, { timeout: 60000 });
const masks = buildMasks(TICKS);
const data = await page.evaluate(({ masks, startName, route }) => {
  const of = document.getElementById("o"), ff = document.getElementById("f");
  const oc = of.contentWindow, fc = ff.contentWindow;
  const oCmp = oc.__JS_COMPARE__, fCmp = fc.__JS_COMPARE__;
  if (fCmp.fastmathTrace) fCmp.fastmathTrace(true);
  // Put both carts in the same state as a real start: the harness must not
  // rely on one route's build seed. SSA exposes setValue (the same
  // host_set_value path the live page uses); the legacy cart already reads its
  // seeded COMPARE name at init and has no compare setValue method.
  const setStartName = (cmp, label) => {
    if (typeof cmp.setValue === "function") {
      const rc = cmp.setValue("nameInput", startName);
      if (rc !== 1) throw new Error(`route ${route} ${label}: setValue(nameInput, ${startName}) failed rc=${rc}`);
      return { method: "setValue", rc };
    }
    return { method: "pre-seeded", rc: null };
  };
  const startNameInfo = {
    old: setStartName(oCmp, "old"),
    fast: setStartName(fCmp, "fast"),
  };
  const readGameState = (cmp, label, tick) => {
    const s = cmp.read();
    const visibleOverlay = cmp.domClassCount ? cmp.domClassCount("overlay", "hidden") : -1;
    const err = cmp.domClassCount ? cmp.domClassCount("err", "") : -1;
    const inPlay = visibleOverlay === 0 && err === 0;
    const state = { tick, frame: s.frame, framesRun: s.framesRun, stateHash: s.stateHash, visibleOverlay, err, inPlay };
    if (!inPlay) {
      throw new Error(`route ${route} ${label} is not in PLAY at tick ${tick}: ${JSON.stringify(state)}`);
    }
    return state;
  };
  const ocv = of.contentDocument.getElementById("screen"), fcv = ff.contentDocument.getElementById("screen");
  const ogl = ocv.getContext("webgl") || ocv.getContext("webgl2");
  const fgl = fcv.getContext("webgl") || fcv.getContext("webgl2");
  const w = ocv.width, h = ocv.height;
  const ob = new Uint8Array(w * h * 4), fb = new Uint8Array(w * h * 4);
  let framesChanged = 0, totalDiffPixels = 0;
  let worstPixels = { tick: 0, diffPixels: 0, maxChannelDelta: 0, pct: 0, firstDiff: null, bbox: null };
  let worstDelta = { tick: 0, diffPixels: 0, maxChannelDelta: 0, pct: 0, firstDiff: null, bbox: null };
  const changedTicks = [];
  const gameState = { tick2: null, tick900: null };
  for (let i = 0; i < masks.length; i++) {
    const t = (i + 1) * 1000 / 60;
    oCmp.step(masks[i] >>> 0, t);
    fCmp.step(masks[i] >>> 0, t);
    ogl.readPixels(0, 0, w, h, ogl.RGBA, ogl.UNSIGNED_BYTE, ob);
    fgl.readPixels(0, 0, w, h, fgl.RGBA, fgl.UNSIGNED_BYTE, fb);
    if (i === 1) {
      gameState.tick2 = { old: readGameState(oCmp, "old", 2), fast: readGameState(fCmp, "fast", 2) };
    }
    if (i === masks.length - 1) {
      const tick = i + 1;
      gameState.tick900 = { old: readGameState(oCmp, "old", tick), fast: readGameState(fCmp, "fast", tick) };
    }
    let dp = 0, md = 0, sumAbs = 0, first = null, minX = 1e9, minY = 1e9, maxX = -1, maxY = -1;
    for (let p = 0; p < ob.length; p += 4) {
      const dr = Math.abs(ob[p] - fb[p]), dg = Math.abs(ob[p + 1] - fb[p + 1]), db = Math.abs(ob[p + 2] - fb[p + 2]), da = Math.abs(ob[p + 3] - fb[p + 3]);
      if (dr | dg | db | da) {
        dp++; sumAbs += dr + dg + db + da;
        if (dr > md) md = dr; if (dg > md) md = dg; if (db > md) md = db; if (da > md) md = da;
        if (!first) { const q = p / 4; first = { x: q % w, y: Math.floor(q / w), old: [ob[p], ob[p + 1], ob[p + 2], ob[p + 3]], fast: [fb[p], fb[p + 1], fb[p + 2], fb[p + 3]] }; }
        const q = p / 4, x = q % w, y = Math.floor(q / w);
        if (x < minX) minX = x; if (y < minY) minY = y; if (x > maxX) maxX = x; if (y > maxY) maxY = y;
      }
    }
    if (dp > 0) {
      framesChanged++; totalDiffPixels += dp; changedTicks.push(i + 1);
      const rec = { tick: i + 1, diffPixels: dp, maxChannelDelta: md, pct: +(100 * dp / (w * h)).toFixed(6), meanAbsChannelDelta: +(sumAbs / ob.length).toFixed(6), firstDiff: first, bbox: [minX, minY, maxX, maxY] };
      if (dp > worstPixels.diffPixels) { const { tick, ...rest } = rec; worstPixels = { tick, ...rest }; }
      if (md > worstDelta.maxChannelDelta) { const { tick, ...rest } = rec; worstDelta = { tick, ...rest }; }
    }
  }
  const os = oCmp.read(), fs = fCmp.read();
  return {
    w, h, stateHashOld: os.stateHash, stateHashFast: fs.stateHash, frame: fs.frame,
    startName: startNameInfo, gameState,
    framesChanged, totalDiffPixels, changedTicks, worstPixels, worstDelta,
    stats: fCmp.fastmathStats ? fCmp.fastmathStats() : null,
  };
}, { masks, startName: START_NAME, route: ROUTE_ARG });
await ctx.close(); await browser.close(); server.close();
const out = { route: ROUTE_ARG, ticks: TICKS, fastmath: FAST_ARG, ...data, errors };
if (OUT) { fs.mkdirSync(path.dirname(OUT), { recursive: true }); fs.writeFileSync(OUT, JSON.stringify(out, null, 1)); }
console.log(JSON.stringify({ route: ROUTE_ARG, ticks: TICKS, fastmath: FAST_ARG, startName: out.startName, gameState: out.gameState, framesChanged: out.framesChanged, totalDiffPixels: out.totalDiffPixels, worstPixels: out.worstPixels, worstDelta: out.worstDelta, stateHashOld: out.stateHashOld, stateHashFast: out.stateHashFast, errors: out.errors }, null, 1));
process.exit(errors.length ? 3 : 0);
