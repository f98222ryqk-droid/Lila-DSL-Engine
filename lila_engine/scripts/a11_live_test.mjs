// a11_live_test.mjs — Playwright gate for the generic live browser bridge
// (?live=1&gl=real) running the rebuilt transpiled Turbo Rush cart.
//
// Serves web/ from a local static HTTP server, opens js_cart.html in headless
// Chromium with a 640x480 viewport at deviceScaleFactor 2, and proves:
//   - the page runs web/turbo_rush_html.libyte (not the S3 cart), AOT on;
//   - canvas backing store == innerWidth * devicePixelRatio;
//   - real DOM text equals the transpiled program's mirrored DOM text;
//   - a real WebGL context drew the scene (pixel probe has >1 colour);
//   - a real AudioContext with created nodes runs after the first gesture;
//   - frames advance on requestAnimationFrame with variable delta;
//   - touch and key events reach the transpiled program's listeners.
//
// Usage: node scripts/a11_live_test.mjs [--web <dir>] [--sabotage]
// Normal mode prints PASS/FAIL lines, exits 0 only when every check passes.
// Sabotage mode rewrites the served js_cart.html viewport clamp to 512x384,
// proves the swap landed, then exits 1 when the named check fails (2 when the
// sabotage did not take effect).
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { createRequire } from "node:module";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const require = createRequire(import.meta.url);
const argv = process.argv.slice(2);
function arg(name, fallback = null) {
  const i = argv.indexOf(name);
  return i >= 0 && i + 1 < argv.length ? argv[i + 1] : fallback;
}
const webDir = path.resolve(arg("--web", path.join(ROOT, "web")));
const sabotage = argv.includes("--sabotage");
const pwDir = process.env.LILA_PLAYWRIGHT_DIR || path.join(ROOT, "build", "playwright");
let playwright;
try {
  playwright = require(path.join(pwDir, "node_modules", "playwright"));
} catch {
  playwright = require("playwright");
}

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".wasm": "application/wasm",
  ".libyte": "application/octet-stream",
  ".lila": "text/plain; charset=utf-8",
};

let pass = 0, fail = 0;
const failedNames = [];
function check(name, cond, detail = "") {
  if (cond) {
    pass++;
    console.log("PASS: " + name + (detail ? " — " + detail : ""));
  } else {
    fail++;
    failedNames.push(name);
    console.log("FAIL: " + name + (detail ? " — " + detail : ""));
  }
}
function fnv1a64(bytes) {
  let h = 0xcbf29ce484222325n;
  for (let i = 0; i < bytes.length; i++) {
    h ^= BigInt(bytes[i]);
    h = (h * 0x100000001b3n) & 0xffffffffffffffffn;
  }
  return "0x" + h.toString(16).toUpperCase().padStart(16, "0");
}

const EXPECTED_SABOTAGE_FAIL = "canvas backing store equals innerWidth * devicePixelRatio";
const SABOTAGE_FROM = "const W = Math.max(1, Math.round(window.innerWidth * dpr));";
const SABOTAGE_TO = "const W = 512; // SABOTAGE: viewport clamp restored";
let sabotageLanded = false;

const server = http.createServer((req, res) => {
  try {
    const pathname = decodeURIComponent(new URL(req.url, "http://127.0.0.1").pathname);
    const rel = pathname === "/" ? "/js_cart.html" : pathname;
    const file = path.resolve(webDir, "." + rel);
    if (file !== webDir && !file.startsWith(webDir + path.sep)) {
      res.writeHead(403, { "content-type": "text/plain" });
      res.end("forbidden");
      return;
    }
    let data = fs.readFileSync(file);
    if (sabotage && path.basename(file) === "js_cart.html") {
      const html = data.toString("utf8");
      if (!html.includes(SABOTAGE_FROM)) {
        res.writeHead(500, { "content-type": "text/plain" });
        res.end("sabotage target line missing");
        return;
      }
      const swapped = html.replace(SABOTAGE_FROM, SABOTAGE_TO);
      data = Buffer.from(swapped, "utf8");
      sabotageLanded = swapped.includes(SABOTAGE_TO) && !swapped.includes(SABOTAGE_FROM);
    }
    res.writeHead(200, {
      "content-type": MIME[path.extname(file).toLowerCase()] || "application/octet-stream",
      "cache-control": "no-store",
    });
    res.end(data);
  } catch (err) {
    res.writeHead(404, { "content-type": "text/plain" });
    res.end("not found: " + err.message);
  }
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const baseUrl = "http://127.0.0.1:" + server.address().port;

const cartPath = path.join(webDir, "turbo_rush_html.libyte");
const s3Path = path.join(webDir, "turbo_rush_s3.libyte");
const cartBytes = fs.readFileSync(cartPath);
const cartHash = fnv1a64(cartBytes);
const s3Hash = fs.existsSync(s3Path) ? fnv1a64(fs.readFileSync(s3Path)) : null;

let browser = null;
let exitCode = 2;
try {
  browser = await playwright.chromium.launch({
    args: [
      "--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader",
      "--enable-unsafe-swiftshader", "--autoplay-policy=no-user-gesture-required",
    ],
  });
  const context = await browser.newContext({
    viewport: { width: 640, height: 480 },
    deviceScaleFactor: 2,
    hasTouch: true,
  });
  const page = await context.newPage();
  const logs = [];
  const pageErrors = [];
  page.on("console", (m) => logs.push(m.type() + ": " + m.text()));
  page.on("pageerror", (e) => pageErrors.push(e.message));

  await page.goto(`${baseUrl}/js_cart.html?live=1&gl=real&cart=turbo_rush_html.libyte&wasm=lila_domjs_glreal.wasm`);
  await page.waitForFunction(() => window.__LIVE__ && window.__LIVE__.ready === true, null, { timeout: 60000 });

  async function live() { return page.evaluate(() => window.__LIVE__ || null); }
  async function waitFrames(n, ms = 60000) {
    const t0 = Date.now();
    while (Date.now() - t0 < ms) {
      const f = await page.evaluate(() => (window.__LIVE__ ? window.__LIVE__.frames : -1));
      if (f >= n) return f;
      await page.waitForTimeout(100);
    }
    return -1;
  }
  async function domState() {
    return page.evaluate(() => {
      const g = (id) => { const e = document.getElementById(id); return e ? { text: e.textContent, cls: e.className, style: e.getAttribute("style"), value: e.value, kids: e.children.length } : null; };
      const r = (id) => { const e = document.getElementById(id); if (!e) return null; const b = e.getBoundingClientRect(); return { x: b.x + b.width / 2, y: b.y + b.height / 2, w: b.width, h: b.height }; };
      return {
        menu: g("menu"), hud: g("hud"), paused: g("paused"), score: g("score"), hearts: g("hearts"),
        nameInput: g("nameInput"), hintL: g("hintL"), hintR: g("hintR"), boostBtn: g("boostBtn"),
        swatches: document.querySelectorAll("#swatches button").length,
        boostRect: r("boostBtn"), startRect: r("startBtn"),
      };
    });
  }
  const cdp = await context.newCDPSession(page);
  async function touch(type, points) {
    await cdp.send("Input.dispatchTouchEvent", {
      type,
      touchPoints: points.map((p) => ({ x: p.x, y: p.y, id: p.id || 1, radiusX: 2, radiusY: 2, force: 1 })),
    });
  }

  // [1] cart identity / AOT
  const s0 = await live();
  check("cart URL is web/turbo_rush_html.libyte", String(s0.cartUrl).endsWith("turbo_rush_html.libyte"), `cartUrl=${s0.cartUrl}`);
  check("cart bytes equal web/turbo_rush_html.libyte", s0.cartBytes === cartBytes.length, `${s0.cartBytes} vs ${cartBytes.length}`);
  check("cart hash equals web/turbo_rush_html.libyte (not S3 cart)", s0.cartHash === cartHash && (s3Hash === null || s0.cartHash !== s3Hash || cartBytes.length === 0), `${s0.cartHash} vs rebuilt ${cartHash}, s3 ${s3Hash}`);
  check("rebuilt cart is installed through AOT", s0.aot === true, `aot=${s0.aot}`);

  // [2] native resolution / high DPR
  await page.waitForTimeout(150);
  const vp = await page.evaluate(() => ({
    iw: window.innerWidth, ih: window.innerHeight, dpr: Number(window.devicePixelRatio) || 1,
    cw: (document.querySelector("#lila-live-root canvas") || document.querySelector("canvas") || {}).width || 0, ch: (document.querySelector("#lila-live-root canvas") || document.querySelector("canvas") || {}).height || 0,
    live: window.__LIVE__.viewport,
  }));
  const wantW = Math.round(vp.iw * vp.dpr), wantH = Math.round(vp.ih * vp.dpr);
  check("canvas backing store equals innerWidth * devicePixelRatio", vp.cw === wantW && vp.ch === wantH, `${vp.cw}x${vp.ch} vs ${wantW}x${wantH} (inner ${vp.iw}x${vp.ih} dpr ${vp.dpr})`);

  // [3] mirrored DOM/CSS tree, start screen driven by the program
  const d0 = await domState();
  check("start screen DOM is mirrored with CSS", !!d0.menu && d0.menu.cls.indexOf("hidden") < 0 && d0.swatches > 0 && !!d0.nameInput, `menu=${d0.menu && d0.menu.cls} swatches=${d0.swatches}`);
  const domCmp = await page.evaluate(() => {
    const norm = (s) => String(s == null ? "" : s).replace(/\s+/g, " ").trim();
    const out = [];
    for (const el of Array.from(document.querySelectorAll("#lila-live-root [id]"))) {
      if (!el.id || el.children.length > 0) continue; // leaf elements: own text vs program text
      const rt = window.__LIVE__.domText(el.id);
      if (rt === null || rt === undefined) continue;
      const dom = norm(el.textContent);
      const prog = norm(rt);
      if (dom.length > 0 || prog.length > 0) out.push({ id: el.id, dom, prog, equal: dom === prog });
    }
    return out;
  });
  const domEqual = domCmp.filter((x) => x.equal);
  const domBad = domCmp.filter((x) => !x.equal);
  check("real DOM text equals transpiled program DOM text", domEqual.length >= 8 && domBad.length === 0, `${domEqual.length} leaf ids equal, ${domBad.length} mismatched${domBad.length ? " (" + domBad.slice(0, 5).map((x) => x.id + ":" + JSON.stringify(x.dom) + "!=" + JSON.stringify(x.prog)).join("; ") + ")" : ""}`);
  check("CSS rule sheet is populated from the program", (await live()).dom.cssRules > 20, `cssRules=${(await live()).dom.cssRules}`);
  const heading = await page.evaluate(() => {
    const norm = (s) => String(s == null ? "" : s).replace(/\s+/g, " ").trim();
    const el = document.querySelector("#menu .title");
    return {
      dom: norm(el ? el.textContent : null),
      prog: norm(window.__LIVE__.domTextSelector("#menu .title")),
    };
  });
  check("live heading text equals transpiled program heading text (TURBO + RUSH!)", heading.dom === heading.prog && /TURBO/.test(heading.dom) && /RUSH!/.test(heading.dom), `dom=${JSON.stringify(heading.dom)} prog=${JSON.stringify(heading.prog)}`);
  const startStyle = await page.evaluate(() => {
    const title = document.querySelector("#menu .title");
    const em = document.querySelector("#menu .title em");
    const tag = document.querySelector("#menu .tag");
    const hint = document.querySelector("#menu .controls-hint");
    return {
      titleSize: title ? parseFloat(getComputedStyle(title).fontSize) : 0,
      emStyle: em ? getComputedStyle(em).fontStyle : null,
      boxSizing: tag ? getComputedStyle(tag).boxSizing : null,
      hintText: hint ? hint.textContent.replace(/\s+/g, " ").trim() : null,
    };
  });
  // viewport-based title size: clamp(46px, 11vw, 96px) at the live viewport
  const vpNow = await page.evaluate(() => ({ iw: window.innerWidth, ih: window.innerHeight }));
  const wantTitle = Math.min(96, Math.max(46, 0.11 * vpNow.iw));
  check("start layout carries box-sizing/font-style and viewport title size", startStyle.boxSizing === "border-box" && startStyle.emStyle === "normal" && Math.abs(startStyle.titleSize - wantTitle) < 1.5, `box=${startStyle.boxSizing} em=${startStyle.emStyle} title=${startStyle.titleSize} want=${wantTitle.toFixed(2)}`);
  check("rules text reaches the start screen", !!startStyle.hintText && startStyle.hintText.indexOf("Hold the LEFT / RIGHT") >= 0 && startStyle.hintText.indexOf("Hold SPACE / W") >= 0 && startStyle.hintText.indexOf("Hit ramps for BIG AIR") >= 0 && startStyle.hintText.indexOf("Chain CLOSE!/HOP!") >= 0, `${JSON.stringify((startStyle.hintText || "").slice(0, 80))}...`);

  // [4] start the game with a real gesture; audio unlocks and plays
  await page.click("#swatches button:nth-child(3)");
  await page.fill("#nameInput", "");
  await page.type("#nameInput", "ACE");
  await page.click("#startBtn");
  await waitFrames(8, 60000);
  const d1 = await domState();
  check("start button hides menu and shows HUD", d1.menu && d1.menu.cls.indexOf("hidden") >= 0 && d1.hud && d1.hud.cls.indexOf("hidden") < 0, `menu=${d1.menu && d1.menu.cls} hud=${d1.hud && d1.hud.cls}`);
  check("program HUD shows chosen name and lives", d1.nameInput && d1.nameInput.value === "ACE" && d1.hearts && d1.hearts.kids === 3, `name=${d1.nameInput && d1.nameInput.value} hearts=${d1.hearts && d1.hearts.kids}`);

  const a1 = await live();
  check("real WebAudio context exists after first gesture", !!a1.audio.exists && a1.audio.ctor === "AudioContext", `ctor=${a1.audio.ctor} state=${a1.audio.state}`);
  const boostStyle = await page.evaluate(() => {
    const b = document.getElementById("boostBtn");
    return b ? { bg: getComputedStyle(b).backgroundImage, m: getComputedStyle(b).getPropertyValue("--m").trim(), inline: b.getAttribute("style") } : null;
  });
  check("boost ring carries the gold conic fill in play (not a missing var)", !!boostStyle && /conic-gradient/.test(String(boostStyle.bg)) && /255, 210, 63/.test(String(boostStyle.bg)) && boostStyle.m !== "" && parseFloat(boostStyle.m) > 0, `m=${boostStyle && boostStyle.m} bg=${String(boostStyle && boostStyle.bg).slice(0, 90)}`);
  check("WebAudio graph has live created nodes and started sources", a1.audio.state === "running" && a1.audio.oscillators > 0 && a1.audio.filters > 0 && a1.audio.gains > 0 && a1.audio.started > 0 && a1.audio.events > 0, `osc=${a1.audio.oscillators} filter=${a1.audio.filters} gain=${a1.audio.gains} started=${a1.audio.started} events=${a1.audio.events}`);

  // [5] real WebGL context drew the scene (pixel probe over the drawing buffer)
  check("real WebGL context is active and drew geometry", a1.gl.real === true && /WebGL/i.test(String(a1.gl.version)) && a1.gl.calls > 0 && a1.gl.pixels && a1.gl.pixels.distinct > 1, `version=${a1.gl.version} calls=${a1.gl.calls} distinct=${a1.gl.pixels && a1.gl.pixels.distinct} center=${a1.gl.pixels && a1.gl.pixels.center}`);

  // [6] frames advance on rAF with variable delta
  const fA = (await live()).frames;
  const rafA = (await live()).rafLog.slice();
  await page.waitForTimeout(700);
  const lB = await live();
  const rafB = lB.rafLog.slice(-20);
  const dts = rafB.map((x) => x.dt).filter((d) => d > 0).map((d) => Math.round(d * 100) / 100);
  const distinctDt = new Set(dts).size;
  check("frames advance on requestAnimationFrame with variable delta", lB.frames > fA && rafB.length >= 3 && distinctDt >= 2, `frames ${fA}->${lB.frames}, dt samples=${dts.slice(0, 6).join(",")} distinct=${distinctDt}`);

  // [7] touch steering reaches the program's pointer listeners
  const preTouch = await live();
  await touch("touchStart", [{ x: 120, y: 300, id: 1 }]);
  await waitFrames((await live()).frames + 3, 30000);
  const dTouch = await domState();
  const lTouch = await live();
  await touch("touchEnd", []);
  await waitFrames((await live()).frames + 3, 30000);
  const dTouchUp = await domState();
  check("touch steering reaches the program (left hold lights its hint)", lTouch.input.pointer > preTouch.input.pointer && dTouch.hintL && /\bon\b/.test(dTouch.hintL.cls), `pointer ${preTouch.input.pointer}->${lTouch.input.pointer}, hintL=${dTouch.hintL && dTouch.hintL.cls}`);
  check("touch release reaches the program (hint clears)", dTouchUp.hintL && !/\bon\b/.test(dTouchUp.hintL.cls), `hintL=${dTouchUp.hintL && dTouchUp.hintL.cls}`);

  // [8] touch on the boost button reaches the program
  const dPreBoost = await domState();
  const preBoost = await live();
  if (dPreBoost.boostRect) {
    const bp = [{ x: dPreBoost.boostRect.x, y: dPreBoost.boostRect.y, id: 2 }];
    await touch("touchStart", bp);
    await waitFrames((await live()).frames + 5, 30000);
    const dBoost = await domState();
    const lBoost = await live();
    await touch("touchEnd", []);
    await waitFrames((await live()).frames + 2, 30000);
    check("touch on boost button reaches the program (meter changes)", lBoost.input.pointer > preBoost.input.pointer && dBoost.boostBtn && dBoost.boostBtn.style !== dPreBoost.boostBtn.style, `pointer ${preBoost.input.pointer}->${lBoost.input.pointer}, style ${dPreBoost.boostBtn && dPreBoost.boostBtn.style} -> ${dBoost.boostBtn && dBoost.boostBtn.style}`);
  } else {
    check("touch on boost button reaches the program (meter changes)", false, "no boost button rect");
  }

  // [9] keyboard events reach the program's own listeners (pause/resume overlay)
  await page.keyboard.press("Escape");
  await waitFrames((await live()).frames + 3, 30000);
  const dPause = await domState();
  await page.keyboard.press("Escape");
  await waitFrames((await live()).frames + 3, 30000);
  const dResume = await domState();
  check("key events reach the program (Escape pauses and resumes)", dPause.paused && dPause.paused.cls.indexOf("hidden") < 0 && dResume.paused && dResume.paused.cls.indexOf("hidden") >= 0, `paused=${dPause.paused && dPause.paused.cls} resumed=${dResume.paused && dResume.paused.cls}`);

  // [10] HUD updates stay live after frames
  const dEnd = await domState();
  check("live HUD text updates from the program", dEnd.score && dEnd.score.text !== d0.score.text, `score ${d0.score && d0.score.text} -> ${dEnd.score && dEnd.score.text}`);
  check("no page errors", pageErrors.length === 0, pageErrors.slice(0, 2).join("; "));

  if (sabotage) {
    console.log("SABOTAGE: served js_cart.html viewport clamp swapped -> " + (sabotageLanded ? "landed" : "NOT landed"));
    if (!sabotageLanded) {
      console.log("SABOTAGE NOT PROVEN: replacement did not land in the served page");
      exitCode = 2;
    } else if (fail > 0 && failedNames.includes(EXPECTED_SABOTAGE_FAIL)) {
      console.log("SABOTAGE OK: broken check named: " + EXPECTED_SABOTAGE_FAIL);
      exitCode = 1;
    } else {
      console.log("SABOTAGE NOT PROVEN: expected FAIL line missing: " + EXPECTED_SABOTAGE_FAIL);
      exitCode = 2;
    }
  } else {
    exitCode = fail === 0 ? 0 : 1;
  }
} catch (err) {
  console.log("FAIL: harness threw — " + (err && err.stack ? err.stack : err));
  exitCode = 2;
} finally {
  try { if (browser) await browser.close(); } catch (_) {}
  server.close();
}
console.log(`A11 LIVE GATE: PASS=${pass} FAIL=${fail}`);
process.exit(exitCode);
