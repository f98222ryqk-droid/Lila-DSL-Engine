// scripts/turbo_ssa_live.mjs — live browser check for the A12.4 Turbo Rush SSA
// cart in web/js_cart_ssa.html?live=1&gl=real against the pinned original page.
// Checks the four visual gaps (TYPE NAME placeholder with no baked seed name,
// 16px mode-row, emoji spacing in mirrored text, title width/vertical layout),
// then starts the game, drives, boosts, toggles ARCADE/BRAIN, waits for the
// quiz, and answers a row. Saves screenshots into docs/shots/.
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
const SHOTS = path.resolve(arg("shots", path.join(ROOT, "docs/shots")));
const SOURCE_SHA = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396";
let chromium = null;
for (const d of [process.env.LILA_PLAYWRIGHT_DIR, ...(process.env.NODE_PATH || "").split(path.delimiter), path.join(ROOT, "build/playwright/node_modules"), "playwright"].filter(Boolean)) {
  try { ({ chromium } = require(d === "playwright" ? d : path.join(d, "playwright"))); break; } catch (_) {}
}
if (!chromium) { console.error("turbo_ssa_live: cannot load playwright"); process.exit(2); }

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
const sourceSha = (() => { const b = fs.readFileSync(path.join(ROOT, "demo/turbo_rush/turbo_rush_source.html")); return require("node:crypto").createHash("sha256").update(b).digest("hex"); })();
if (sourceSha !== SOURCE_SHA) { console.error(`turbo_ssa_live: source pin mismatch ${sourceSha}`); process.exit(2); }

fs.mkdirSync(SHOTS, { recursive: true });
const browser = await chromium.launch({ args: ["--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-dev-shm-usage"] });
const checks = [];
const check = (name, ok, detail) => { checks.push({ name, ok: !!ok, detail }); console.log(`LIVE ${ok ? "PASS" : "FAIL"} ${name}${detail ? " :: " + detail : ""}`); };

// ---- original page layout reference ---------------------------------------
const origCtx = await browser.newContext({ viewport: { width: 1280, height: 720 }, deviceScaleFactor: 1 });
await origCtx.route("**/*", (route) => { if (route.request().url().startsWith(BASE)) route.continue(); else route.fulfill({ status: 200, contentType: "text/css", body: "" }); });
const origPage = await origCtx.newPage();
await origPage.goto(`${BASE}/demo/turbo_rush/turbo_rush_source.html`, { waitUntil: "load", timeout: 60000 });
await origPage.evaluate(() => document.fonts.ready);
await origPage.addStyleTag({ content: "*,*::before,*::after{animation:none!important;transition:none!important}" });
await origPage.waitForTimeout(200);
const orig = await origPage.evaluate(() => {
  const g = (s) => { const e = document.querySelector(s); if (!e) return null; const c = getComputedStyle(e); const r = e.getBoundingClientRect(); return { text: (e.textContent || "").trim().replace(/\s+/g, " "), fs: c.fontSize, w: +r.width.toFixed(1), h: +r.height.toFixed(1), x: +r.x.toFixed(1), y: +r.y.toFixed(1) }; };
  return { ribbon: g("#ribbonEl"), title: g(".title"), plate: g(".plate"), qModeRow: g("#qModeRow"), inner: g(".overlay-inner"), quizModeBtn: g("#quizModeBtn"), heartModeBtn: g("#heartModeBtn"), modeSlow: g("#modeSlow"), modeHeart: g("#modeHeart"), startBtn: g("#startBtn") };
});
await origPage.screenshot({ path: path.join(SHOTS, "a12_4_orig_menu.png") });
await origPage.close();

// ---- live cart page (real DOM, real WebGL) --------------------------------
const liveCtx = await browser.newContext({ viewport: { width: 1280, height: 720 }, deviceScaleFactor: 1 });
await liveCtx.route("**/*", (route) => { if (route.request().url().startsWith(BASE)) route.continue(); else route.fulfill({ status: 200, contentType: "text/css", body: "" }); });
const page = await liveCtx.newPage();
const errors = [];
page.on("pageerror", (e) => errors.push("pageerror:" + String(e).slice(0, 200)));
page.on("console", (m) => { if (m.type() === "error") errors.push("console:" + m.text().slice(0, 200)); });
await page.goto(`${BASE}/web/js_cart_ssa.html?live=1&gl=real&cart=turbo_rush_ssa_html.libyte&wasm=lila_domjs_ssa.wasm`, { waitUntil: "load", timeout: 60000 });
await page.waitForFunction(() => window.__LIVE__ && window.__LIVE__.ready === true, null, { timeout: 60000 });
await page.evaluate(() => document.fonts.ready);
await page.addStyleTag({ content: "*,*::before,*::after{animation:none!important;transition:none!important}" });
await page.waitForTimeout(250);

const menu = await page.evaluate(() => {
  const g = (s) => { const e = document.querySelector(s); if (!e) return null; const c = getComputedStyle(e); const r = e.getBoundingClientRect(); return { text: (e.textContent || "").trim().replace(/\s+/g, " "), ph: e.getAttribute("placeholder"), val: e.value === undefined ? null : e.value, fs: c.fontSize, w: +r.width.toFixed(1), h: +r.height.toFixed(1), x: +r.x.toFixed(1), y: +r.y.toFixed(1) }; };
  const live = window.__LIVE__;
  return { ribbon: g("#ribbonEl"), title: g(".title"), plate: g(".plate"), qModeRow: g("#qModeRow"), inner: g(".overlay-inner"), quizModeBtn: g("#quizModeBtn"), heartModeBtn: g("#heartModeBtn"), modeSlow: g("#modeSlow"), modeHeart: g("#modeHeart"), startBtn: g("#startBtn"), name: g("#nameInput"), gl: live.gl, frames: live.frames };
});
const near = (a, b, tol = 1.5) => Math.abs(a - b) <= tol;

check("no-console-errors", errors.length === 0, errors.join(" | "));
check("live-gl-real", menu.gl && menu.gl.real === true && menu.gl.calls > 0, JSON.stringify(menu.gl));
check("visual-name-placeholder", menu.name && menu.name.ph === "TYPE NAME" && menu.name.val === "" && !/Gate Driver|COMPARE/.test(menu.name.val || ""), JSON.stringify({ ph: menu.name && menu.name.ph, val: menu.name && menu.name.val }));
check("visual-mode-row-16px", menu.qModeRow && menu.qModeRow.fs === "16px" && menu.qModeRow.fs === orig.qModeRow.fs, `cart=${menu.qModeRow && menu.qModeRow.fs} orig=${orig.qModeRow.fs}`);
const emojiChecks = [["ribbon", /^(🧠 BRAIN EDITION|🏁 ARCADE EDITION)$/], ["quizModeBtn", /^🧠 QUESTIONS: (ON|OFF)$/], ["heartModeBtn", /^❤️ MODE: /], ["modeSlow", /^🐢 SLOW DOWN$/], ["modeHeart", /^💔 LOSE HEART$/], ["startBtn", /^🏁 START ENGINE$/]];
const emojiBad = emojiChecks.filter(([k, re]) => !menu[k] || !re.test(menu[k].text) || menu[k].text !== orig[k].text).map(([k]) => `${k}=${JSON.stringify(menu[k] && menu[k].text)} vs ${JSON.stringify(orig[k] && orig[k].text)}`);
check("visual-emoji-spaces", emojiBad.length === 0, emojiBad.join("; "));
const titleDelta = menu.title ? { w: +(menu.title.w - orig.title.w).toFixed(1), x: +(menu.title.x - orig.title.x).toFixed(1), y: +(menu.title.y - orig.title.y).toFixed(1), h: +(menu.title.h - orig.title.h).toFixed(1) } : null;
check("visual-title-width", menu.title && near(menu.title.w, orig.title.w, 2) && near(menu.title.h, orig.title.h, 2) && near(menu.title.y, orig.title.y, 2), `cart=${menu.title && menu.title.w} orig=${orig.title.w} delta=${JSON.stringify(titleDelta)}`);
const plateDelta = menu.plate ? +(menu.plate.y - orig.plate.y).toFixed(1) : null;
const innerDelta = menu.inner ? { y: +(menu.inner.y - orig.inner.y).toFixed(1), h: +(menu.inner.h - orig.inner.h).toFixed(1) } : null;
check("visual-vertical-layout", menu.plate && menu.inner && near(menu.plate.y, orig.plate.y, 2) && near(menu.inner.h, orig.inner.h, 2), `plate.dy=${plateDelta} inner=${JSON.stringify(innerDelta)}`);
await page.screenshot({ path: path.join(SHOTS, "a12_4_live_menu.png") });

  // ---- ARCADE / BRAIN toggle ---------------------------------------------
  await page.click("#quizModeBtn");
  await page.waitForTimeout(200);
  const off = await page.evaluate(() => ({ ribbon: document.getElementById("ribbonEl").textContent.trim(), btn: document.getElementById("quizModeBtn").textContent.trim(), hidden: document.getElementById("qModeRow").classList.contains("hidden") }));
  await page.click("#quizModeBtn");
  await page.waitForTimeout(200);
  const on = await page.evaluate(() => ({ ribbon: document.getElementById("ribbonEl").textContent.trim(), btn: document.getElementById("quizModeBtn").textContent.trim(), hidden: document.getElementById("qModeRow").classList.contains("hidden") }));
  check("toggle-arcade-brain", off.ribbon === "🏁 ARCADE EDITION" && off.btn === "🧠 QUESTIONS: OFF" && off.hidden && on.ribbon === "🧠 BRAIN EDITION" && on.btn === "🧠 QUESTIONS: ON" && !on.hidden, JSON.stringify({ off, on }));

  // ---- start, drive, boost ------------------------------------------------
  await page.fill("#nameInput", "Gate Driver");
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => { const e = document.getElementById("speedVal"); return e && Number(String(e.textContent).replace(/[^0-9.]/g, "")) > 1; }, null, { timeout: 15000 });
  await page.waitForTimeout(1200);
  const drive = await page.evaluate(() => ({ speed: Number(String(document.getElementById("speedVal").textContent).replace(/[^0-9.]/g, "")), score: String(document.getElementById("score").textContent).trim(), frame: window.__LIVE__.frames, live: window.__LIVE__.live, glCalls: window.__LIVE__.gl.calls, menuHidden: document.getElementById("menu").classList.contains("hidden") }));
  check("game-starts-and-drives", drive.live && drive.menuHidden && drive.speed > 20 && drive.frame > 30 && drive.glCalls > 0, JSON.stringify(drive));

  const beforeBoost = drive.speed;
  await page.keyboard.down("Space");
  let peak = beforeBoost;
  for (let i = 0; i < 12; i++) {
    await page.waitForTimeout(120);
    const s = await page.evaluate(() => Number(String(document.getElementById("speedVal").textContent).replace(/[^0-9.]/g, "")));
    if (s > peak) peak = s;
  }
  await page.screenshot({ path: path.join(SHOTS, "a12_4_live_boost.png") });
  await page.keyboard.up("Space");
  check("boost-works", peak > beforeBoost + 3, `speed before=${beforeBoost} peak=${peak}`);
  await page.screenshot({ path: path.join(SHOTS, "a12_4_live_play.png") });

  // ---- drive until quiz opens (scripted steering taps) --------------------
  // Software WebGL is slow at 1280x720; shrink the viewport so the game clock
  // (dt capped per frame) reaches the quiz start sooner.
  await page.setViewportSize({ width: 512, height: 384 });
  let quiz = null, steerDir = "ArrowLeft", lastTap = Date.now();
  const deadline = Date.now() + 65000;
  while (Date.now() < deadline) {
    const st = await page.evaluate(() => {
      const wrap = document.getElementById("quizWrap");
      const tiles = [...document.querySelectorAll(".q-tile")];
      const over = document.getElementById("gameover");
      return { quizOpen: !!wrap && !wrap.classList.contains("hidden") && getComputedStyle(wrap).display !== "none", rows: tiles.length, over: !!over && !over.classList.contains("hidden") && getComputedStyle(over).display !== "none", q: (document.getElementById("qText") || {}).textContent || "", tileTexts: tiles.map((t) => (t.textContent || "").trim()) };
    });
    if (st.over) { quiz = { error: "gameover before quiz" }; break; }
    if (st.quizOpen && st.rows === 4) { quiz = st; break; }
    const now = Date.now();
    if (now - lastTap > 440) {
      if (steerDir === "ArrowLeft") { await page.keyboard.down("ArrowLeft"); await page.waitForTimeout(110); await page.keyboard.up("ArrowLeft"); steerDir = "ArrowRight"; }
      else { await page.keyboard.down("ArrowRight"); await page.waitForTimeout(110); await page.keyboard.up("ArrowRight"); steerDir = "ArrowLeft"; }
      lastTap = Date.now();
    } else await page.waitForTimeout(40);
  }
  check("quiz-opens-four-rows", !!quiz && quiz.rows === 4 && quiz.tileTexts.every((t) => t.length > 0), quiz && !quiz.error ? JSON.stringify({ q: quiz.q, rows: quiz.tileTexts }) : JSON.stringify(quiz));
  if (quiz && quiz.rows === 4) {
    await page.screenshot({ path: path.join(SHOTS, "a12_4_live_quiz.png") });
    await page.locator(".q-tile").first().dispatchEvent("pointerdown").catch(() => {});
    let closed = false, locked = false;
    try {
      await page.waitForFunction(() => { const wrap = document.getElementById("quizWrap"); return !!wrap && (wrap.classList.contains("hidden") || getComputedStyle(wrap).display === "none"); }, null, { timeout: 4000 });
      closed = true;
    } catch (_) {}
    locked = await page.evaluate(() => { const tiles = [...document.querySelectorAll(".q-tile")]; return tiles.some((t) => /sel|lock|correct|wrong|picked/.test(t.className)); });
    check("quiz-row-click-answers", closed || locked, `closed=${closed} locked=${locked}`);
  }
  check("no-console-errors", errors.length === 0, errors.join(" | "));

await browser.close();
server.close();
const failed = checks.filter((c) => !c.ok);
console.log(`LIVE checks=${checks.length} failed=${failed.length} shots=${SHOTS}`);
if (failed.length) { console.log("LIVE FAILED: " + failed.map((f) => f.name).join(", ")); process.exit(3); }
