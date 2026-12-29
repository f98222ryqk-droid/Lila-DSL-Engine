// scripts/c5_webgpu_parity.mjs — C5 browser WebGPU vs WebGL2 parity harness.
//
// Serves the real editor page + freshly built lila.wasm + the web_probe cart
// over local HTTP, opens headless Chromium with WebGPU enabled (SwiftShader
// Vulkan in this sandbox), and prints the page's GATEJSON verdict on stdout.
// The page boots one engine per fixture config, renders the same stream on
// the real WebGL2 renderer and on the native WebGPU path, and reports exact
// per-frame pixel hashes, the final state hash, and the pixel delta.
//
// Usage:
//   node scripts/c5_webgpu_parity.mjs --wasm <lila.wasm> --cart <web_probe.libyte>
//        [--web <web dir>] [--tol 1] [--timeout 60000]
// Env: LILA_PLAYWRIGHT_DIR (dir containing node_modules/playwright).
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
const WEB = path.resolve(arg("web", path.join(ROOT, "web")));
const TOL = arg("tol", "1");
const PAGE_TIMEOUT = +arg("timeout", process.env.C5_PAGE_TIMEOUT || "60000");
if (!arg("wasm", "") || !arg("cart", "")) {
  console.error("usage: node scripts/c5_webgpu_parity.mjs --wasm <wasm> --cart <cart> [--web <dir>]");
  process.exit(2);
}
if (!fs.existsSync(WASM) || !fs.existsSync(CART)) {
  console.error("c5_webgpu_parity: missing wasm or cart input");
  process.exit(2);
}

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
  console.error("c5_webgpu_parity: cannot load Playwright (set LILA_PLAYWRIGHT_DIR)");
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
    res.writeHead(200, { "Content-Type": "application/wasm" });
    return fs.createReadStream(WASM).pipe(res);
  }
  if (p === "/gate/web_probe.libyte") {
    res.writeHead(200, { "Content-Type": "application/octet-stream" });
    return fs.createReadStream(CART).pipe(res);
  }
  if (p === "/favicon.ico") { res.writeHead(204); return res.end(); }
  const fp = path.join(WEB, p === "/" ? "index.html" : p);
  if (!fp.startsWith(WEB + path.sep) || !fs.existsSync(fp) || fs.statSync(fp).isDirectory()) {
    res.writeHead(404); return res.end();
  }
  res.writeHead(200, { "Content-Type": MIME[path.extname(fp)] || "application/octet-stream" });
  fs.createReadStream(fp).pipe(res);
});

function emit(o) {
  process.stdout.write("GATEJSON" + JSON.stringify(o) + "\n");
}

srv.listen(0, "127.0.0.1", async () => {
  const port = srv.address().port;
  let browser = null;
  try {
    browser = await chromium.launch({
      headless: true,
      args: [
        "--no-sandbox",
        "--enable-unsafe-webgpu",
        "--use-angle=swiftshader",
        "--enable-features=Vulkan",
        "--enable-unsafe-swiftshader",
      ],
    });
    const page = await browser.newPage();
    const pageErrors = [];
    const consoleErrors = [];
    page.on("pageerror", (e) => pageErrors.push(String(e && e.message ? e.message : e)));
    page.on("console", (m) => {
      if (m.type() === "error") consoleErrors.push(m.text());
    });
    const url = `http://127.0.0.1:${port}/editor.html?gate=web_probe&c5=1&suite=1&minstream=300&tol=${encodeURIComponent(TOL)}`;
    await page.goto(url, { waitUntil: "load", timeout: 20000 });
    await page.waitForFunction(() => document.title === "GATE_DONE", null, { timeout: PAGE_TIMEOUT });
    const text = await page.evaluate(() => document.getElementById("gateout").textContent || "");
    const m = text.match(/GATEJSON(\{.*\})/s);
    if (!m) throw new Error("page finished without GATEJSON");
    const j = JSON.parse(m[1]);
    if (pageErrors.length) j.pageErrors = pageErrors;
    if (consoleErrors.length) j.consoleErrors = consoleErrors;
    emit(j);
  } catch (e) {
    // A setup error (cannot launch Chromium) is distinct from a verdict that
    // failed inside the page. Emit a failed verdict only after launch worked.
    if (!browser) {
      console.error("c5_webgpu_parity: browser launch failed: " + String(e && e.message ? e.message : e).split("\n")[0]);
      process.exitCode = 2;
    } else {
      emit({ fail: 1, error: "harness: " + String(e && e.message ? e.message : e).split("\n")[0] });
    }
  } finally {
    if (browser) await browser.close().catch(() => {});
    srv.close();
  }
});
