// hardware_page_test.mjs — Playwright harness for web/hardware.html.
//
// Serves the web/ folder as-is from a local static HTTP server, opens
// hardware.html in headless Chromium (phone-sized viewport), and checks the
// device, graphics, cart, pin verdict, JSON and copy-button behaviour.
//
// Usage:
//   node scripts/hardware_page_test.mjs --web <dir> [--sabotage]
//
// Normal mode: prints PASS/FAIL lines and exits 0 when every check passes.
// Sabotage mode: rewrites the served hardware.js pin to a wrong hash, proves
// the swap landed in the page ("SABOTAGE pin broken ..."), proves the page
// renders FAIL in red, and exits non-zero (1 when proven, 2 when not proven).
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
  ".png": "image/png",
  ".txt": "text/plain; charset=utf-8",
};

let pass = 0;
let fail = 0;
function check(name, cond, detail = "") {
  if (cond) {
    pass++;
    console.log("PASS: " + name + (detail ? " — " + detail : ""));
  } else {
    fail++;
    console.log("FAIL: " + name + (detail ? " — " + detail : ""));
  }
}

function parseRgb(value) {
  const m = /rgba?\((\d+),\s*(\d+),\s*(\d+)/.exec(String(value || ""));
  return m ? { r: Number(m[1]), g: Number(m[2]), b: Number(m[3]) } : null;
}
function isGreenColor(value) {
  const c = parseRgb(value);
  return !!c && c.g > c.r && c.g > c.b && c.g >= 100;
}
function isRedColor(value) {
  const c = parseRgb(value);
  return !!c && c.r > c.g && c.r > c.b && c.r >= 100;
}

const HASH_RE = /^0x[0-9A-F]{16}$/;

const server = http.createServer((req, res) => {
  try {
    const pathname = decodeURIComponent(new URL(req.url, "http://127.0.0.1").pathname);
    const rel = pathname === "/" ? "/hardware.html" : pathname;
    const file = path.resolve(webDir, "." + rel);
    if (file !== webDir && !file.startsWith(webDir + path.sep)) {
      res.writeHead(403, { "content-type": "text/plain" });
      res.end("forbidden");
      return;
    }
    const data = fs.readFileSync(file);
    const ext = path.extname(file).toLowerCase();
    res.writeHead(200, {
      "content-type": MIME[ext] || "application/octet-stream",
      "cache-control": "no-store",
    });
    res.end(data);
  } catch (err) {
    res.writeHead(404, { "content-type": "text/plain" });
    res.end("not found: " + err.message);
  }
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const port = server.address().port;
const baseUrl = "http://127.0.0.1:" + port;

const wasmSizeOnDisk = fs.statSync(path.join(webDir, "lila.wasm")).size;
const cartSizeOnDisk = fs.statSync(path.join(webDir, "ui_kit.libyte")).size;
const hardwareJs = fs.readFileSync(path.join(webDir, "hardware.js"), "utf8");
const pinMatch = /const EXPECTED_HASH = "(0x[0-9A-F]{16})";/.exec(hardwareJs);
if (!pinMatch) {
  console.log("FAIL: web/hardware.js has no EXPECTED_HASH pin");
  server.close();
  process.exit(2);
}
const repoTargetHash = pinMatch[1];

let browser = null;
let exitCode = 2;
try {
  browser = await playwright.chromium.launch({ args: ["--no-sandbox"] });
  const context = await browser.newContext({
    viewport: { width: 390, height: 844 },
    deviceScaleFactor: 2,
  });
  try {
    await context.grantPermissions(["clipboard-read", "clipboard-write"], {
      origin: baseUrl,
    });
  } catch {
    // the page has a fallback copy path; the clipboard check reports itself
  }

  let wrongHash = null;
  if (sabotage) {
    const lastDigit = parseInt(repoTargetHash.slice(-1), 16);
    wrongHash =
      repoTargetHash.slice(0, -1) + ((lastDigit ^ 0x1).toString(16).toUpperCase());
    const patched = hardwareJs.replace(
      pinMatch[0],
      'const EXPECTED_HASH = "' + wrongHash + '";'
    );
    if (patched === hardwareJs) {
      console.log("FAIL: sabotage patch did not change hardware.js");
      process.exitCode = 2;
      throw new Error("sabotage patch did not change hardware.js");
    }
    console.log("SABOTAGE pin broken in the served hardware.js: " + repoTargetHash + " -> " + wrongHash);
    await context.route("**/hardware.js", (route) =>
      route.fulfill({
        status: 200,
        contentType: "text/javascript; charset=utf-8",
        body: patched,
      })
    );
  }

  const page = await context.newPage();
  const pageErrors = [];
  page.on("pageerror", (err) => pageErrors.push(String(err)));
  await page.goto(baseUrl + "/hardware.html", { waitUntil: "domcontentloaded" });
  await page.waitForFunction(() => window.__hardwareReady === true, null, {
    timeout: 120000,
  });

  const snap = await page.evaluate(() => {
    const t = (id) => {
      const el = document.getElementById(id);
      return el ? el.textContent.trim() : "";
    };
    const verdictEl = document.getElementById("hash-verdict");
    const verdictStyle = verdictEl ? getComputedStyle(verdictEl) : null;
    const reportEl = document.getElementById("report-json");
    const api = window.HARDWARE_PAGE || {};
    const correct = api.evaluateHash
      ? api.evaluateHash(api.EXPECTED_HASH, api.EXPECTED_HASH)
      : null;
    const wrongValue =
      api.EXPECTED_HASH === "0x0000000000000000"
        ? "0x1111111111111111"
        : "0x0000000000000000";
    const wrong = api.evaluateHash
      ? api.evaluateHash(api.EXPECTED_HASH, wrongValue)
      : null;
    const badFormat = api.evaluateHash ? api.evaluateHash("", api.EXPECTED_HASH) : null;
    return {
      fields: {
        ua: t("dev-ua"),
        platform: t("dev-platform"),
        cores: t("dev-cores"),
        memory: t("dev-memory"),
        screen: t("dev-screen"),
        dpr: t("dev-dpr"),
        kind: t("dev-kind"),
        gpuStatus: t("gpu-status"),
        gpuAdapter: t("gpu-adapter"),
        gpuFallback: t("gpu-fallback"),
        gpuVendor: t("gpu-vendor"),
        gpuArch: t("gpu-architecture"),
        gpuDevice: t("gpu-device"),
        gpuDescription: t("gpu-description"),
        gpuLimitStorage: t("gpu-limit-storage"),
        gpuLimitBuffer: t("gpu-limit-buffer"),
        gpuLimitWorkgroup: t("gpu-limit-workgroup"),
        glRenderer: t("gl-renderer"),
        glVendor: t("gl-vendor"),
        glStatus: t("gl-status"),
        cartHash: t("cart-hash"),
        cartExpected: t("cart-expected"),
        cartFrames: t("cart-frames"),
        cartMean: t("cart-mean"),
        cartMedian: t("cart-median"),
        cartWorst: t("cart-worst"),
        cartWasmSize: t("cart-wasm-size"),
        cartFile: t("cart-file"),
        verdictText: verdictEl ? verdictEl.textContent.trim() : "",
        verdictClass: verdictEl ? verdictEl.className : "",
        verdictColor: verdictStyle ? verdictStyle.color : "",
        jsonText: reportEl ? reportEl.textContent.trim() : "",
        copyButton: !!document.getElementById("copy-report"),
        copyDisabled: document.getElementById("copy-report")?.disabled ?? true,
        overallStatus: t("overall-status"),
        innerWidth: window.innerWidth,
        scrollWidth: document.documentElement.scrollWidth,
        ready: window.__hardwareReady === true,
      },
      apiExpectedHash: api.EXPECTED_HASH,
      apiFrames: api.FRAMES,
      green: correct,
      red: wrong,
      badFormat,
      report: window.__hardwareReport,
    };
  });

  const report = snap.report;
  const f = snap.fields;

  if (sabotage) {
    check(
      "SABOTAGE pin landed in the served page",
      snap.apiExpectedHash === wrongHash && report.verdict.expectedHash === wrongHash,
      "served pin=" + snap.apiExpectedHash
    );
    check(
      "measured hash is still the real repo hash",
      !!report.cart && report.cart.hash === repoTargetHash && HASH_RE.test(report.cart.hash),
      report.cart ? report.cart.hash : "no cart"
    );
    check(
      "wrong pin makes the page render FAIL in red",
      f.verdictText === "FAIL" &&
        /\bfail\b/.test(f.verdictClass) &&
        isRedColor(f.verdictColor),
      'text="' + f.verdictText + '" class="' + f.verdictClass + '" color=' + f.verdictColor
    );
    check(
      "report verdict is red/fail while the measured hash is unchanged",
      report.verdict.pass === false &&
        report.verdict.label === "FAIL" &&
        report.verdict.color === "red" &&
        report.cart.verdict.pass === false,
      "report verdict=" + report.verdict.label
    );
    check(
      "evaluateHash logic: red on a wrong hash, green on the correct hash",
      snap.red && snap.red.pass === false && snap.red.label === "FAIL" && snap.red.color === "red" &&
        snap.green && snap.green.pass === true && snap.green.label === "PASS" && snap.green.color === "green",
      "wrong=" + JSON.stringify(snap.red) + " correct=" + JSON.stringify(snap.green)
    );
    let jsonLabel = "";
    try {
      jsonLabel = JSON.parse(f.jsonText).verdict.label;
    } catch {
      jsonLabel = "unparseable";
    }
    check(
      "visible JSON report also shows FAIL",
      jsonLabel === "FAIL",
      "json.verdict.label=" + jsonLabel
    );
    if (fail === 0) {
      console.log(
        "SABOTAGE OK: wrong pin " +
          wrongHash +
          " made the page render FAIL in red (measured " +
          report.cart.hash +
          ", served pin " +
          snap.apiExpectedHash +
          ")"
      );
      exitCode = 1;
    } else {
      console.log("SABOTAGE FAILED: red path was not proven (" + fail + " checks failed)");
      exitCode = 2;
    }
  } else {
    // ---- section 1: device ------------------------------------------------
    check(
      "page loads in headless Chromium and finishes the report",
      f.ready && !!report && f.overallStatus === "done",
      "status=" + f.overallStatus
    );
    check(
      "page has no runtime errors",
      Array.isArray(report.errors) && report.errors.length === 0 && pageErrors.length === 0,
      "errors=" + JSON.stringify(report.errors || []) + " pageErrors=" + JSON.stringify(pageErrors)
    );
    check(
      "section 1 fills in: all device fields have text",
      [f.ua, f.platform, f.cores, f.memory, f.screen, f.dpr, f.kind].every((s) => s.length > 0),
      "kind=" + f.kind
    );
    check(
      "device report has userAgent, platform, cores, screen and DPR",
      typeof report.device.userAgent === "string" &&
        report.device.userAgent.length > 0 &&
        typeof report.device.platform === "string" &&
        report.device.platform.length > 0 &&
        Number.isFinite(report.device.hardwareConcurrency) &&
        report.device.hardwareConcurrency > 0 &&
        report.device.screen &&
        report.device.screen.width > 0 &&
        report.device.screen.height > 0 &&
        Number.isFinite(report.device.devicePixelRatio) &&
        report.device.devicePixelRatio > 0,
      "cores=" + report.device.hardwareConcurrency +
        " memory=" + report.device.deviceMemory +
        " screen=" + report.device.screen.text +
        " dpr=" + report.device.devicePixelRatio
    );
    check(
      "device memory is reported when present, otherwise stated as absent",
      (typeof report.device.deviceMemory === "number" && f.memory.includes(String(report.device.deviceMemory))) ||
        (report.device.deviceMemory === null && /not available/i.test(f.memory)),
      f.memory
    );
    check(
      "device kind names Apple Silicon, Intel, ARM64 or something else and marks guesses",
      /Apple Silicon|Intel|ARM64|Something else/.test(report.device.kind.label) &&
        (report.device.kind.guess ? /guess/i.test(f.kind) : /guess/i.test(f.kind) === false),
      report.device.kind.label + " (guess=" + report.device.kind.guess + ")"
    );

    // ---- section 2: graphics ---------------------------------------------
    const gpu = report.graphics.webgpu;
    const gl = report.graphics.webgl2;
    check(
      "section 2 fills in: all WebGPU fields have text",
      [
        f.gpuStatus,
        f.gpuAdapter,
        f.gpuFallback,
        f.gpuVendor,
        f.gpuArch,
        f.gpuDevice,
        f.gpuDescription,
        f.gpuLimitStorage,
        f.gpuLimitBuffer,
        f.gpuLimitWorkgroup,
      ].every((s) => s.length > 0),
      "status=" + f.gpuStatus
    );
    check(
      "WebGPU reports adapter presence and fallback flag plainly",
      typeof gpu.apiAvailable === "boolean" &&
        typeof gpu.adapterReturned === "boolean" &&
        ["yes", "no", "unknown"].includes(gpu.isFallbackAdapter) &&
        typeof gpu.status === "string" &&
        gpu.status.length > 0,
      "api=" + gpu.apiAvailable + " adapterReturned=" + gpu.adapterReturned +
        " fallback=" + gpu.isFallbackAdapter
    );
    if (gpu.adapterReturned) {
      const lim = gpu.limits || {};
      check(
        "WebGPU adapter returned vendor/architecture/device/description fields",
        gpu.adapterInfo &&
          ["vendor", "architecture", "device", "description"].every(
            (k) => typeof gpu.adapterInfo[k] === "string"
          ),
        "vendor=" + gpu.adapterInfo.vendor + " arch=" + gpu.adapterInfo.architecture +
          " device=" + gpu.adapterInfo.device + " description=" + gpu.adapterInfo.description
      );
      check(
        "WebGPU top limits are read",
        Number.isFinite(lim.maxStorageBufferBindingSize) &&
          Number.isFinite(lim.maxBufferSize) &&
          Number.isFinite(lim.maxComputeWorkgroupStorageSize),
        "maxStorageBufferBindingSize=" + lim.maxStorageBufferBindingSize +
          " maxBufferSize=" + lim.maxBufferSize +
          " maxComputeWorkgroupStorageSize=" + lim.maxComputeWorkgroupStorageSize
      );
    } else {
      check(
        "WebGPU null or unavailable state is stated plainly",
        /null|not available|no usable|no WebGPU|failed/i.test(f.gpuStatus) &&
          (/null|not available/i.test(f.gpuAdapter)),
        f.gpuStatus + " | adapter=" + f.gpuAdapter
      );
    }
    check(
      "section 2 fills in: WebGL2 renderer, vendor and status have text",
      [f.glRenderer, f.glVendor, f.glStatus].every((s) => s.length > 0) &&
        (gl.available ? gl.renderer.length > 0 && gl.vendor.length > 0 : true),
      "renderer=" + f.glRenderer + " | vendor=" + f.glVendor + " | status=" + f.glStatus
    );

    // ---- section 3: cart run ---------------------------------------------
    const cart = report.cart;
    check(
      "section 3 fills in: cart run reports a 16-hex state hash",
      !!cart && HASH_RE.test(cart.hash) && f.cartHash === cart.hash,
      "hash=" + (cart ? cart.hash : "none")
    );
    check(
      "cart runs the fixed 120-frame count",
      !!cart &&
        cart.framesRequested === 120 &&
        cart.frameCount === 120 &&
        /120/.test(f.cartFrames) &&
        snap.apiFrames === 120,
      "frames=" + (cart ? cart.frameCount : "none")
    );
    check(
      "mean, median and worst frame times are reported in ms",
      !!cart &&
        Number.isFinite(cart.meanMs) &&
        cart.meanMs > 0 &&
        Number.isFinite(cart.medianMs) &&
        cart.medianMs > 0 &&
        Number.isFinite(cart.worstMs) &&
        cart.worstMs >= cart.medianMs &&
        /ms/.test(f.cartMean) &&
        /ms/.test(f.cartMedian) &&
        /ms/.test(f.cartWorst),
      "mean=" + (cart ? cart.meanMs : "none") + " ms median=" +
        (cart ? cart.medianMs : "none") + " ms worst=" + (cart ? cart.worstMs : "none") +
        " ms (frame " + (cart ? cart.worstFrame + 1 : "none") + ")"
    );
    check(
      "loaded Wasm size matches web/lila.wasm on disk",
      !!cart &&
        cart.wasmSizeBytes === wasmSizeOnDisk &&
        f.cartWasmSize.includes(String(wasmSizeOnDisk)) &&
        cart.cartFile === "ui_kit.libyte" &&
        cart.cartSizeBytes === cartSizeOnDisk,
      "wasm=" + (cart ? cart.wasmSizeBytes : "none") + " B, cart=" +
        (cart ? cart.cartSizeBytes : "none") + " B"
    );

    // ---- pinned hash logic: green on correct, red on wrong ---------------
    check(
      "measured hash equals the repo pin and renders PASS in green",
      !!cart &&
        cart.expectedHash === repoTargetHash &&
        cart.hash === repoTargetHash &&
        f.verdictText === "PASS" &&
        /\bpass\b/.test(f.verdictClass) &&
        isGreenColor(f.verdictColor),
      'hash=' + (cart ? cart.hash : "none") + ' pin=' + repoTargetHash +
        ' text="' + f.verdictText + '" class="' + f.verdictClass + '" color=' + f.verdictColor
    );
    check(
      "pinned hash logic: green on the correct hash, red on a wrong hash",
      snap.green &&
        snap.green.pass === true &&
        snap.green.label === "PASS" &&
        snap.green.color === "green" &&
        snap.red &&
        snap.red.pass === false &&
        snap.red.label === "FAIL" &&
        snap.red.color === "red" &&
        snap.badFormat &&
        snap.badFormat.pass === false &&
        snap.badFormat.color === "red",
      "correct=" + JSON.stringify(snap.green) + " wrong=" + JSON.stringify(snap.red)
    );

    // ---- JSON report shown + copy button ---------------------------------
    let shown = null;
    try {
      shown = JSON.parse(f.jsonText);
    } catch {
      shown = null;
    }
    check(
      "report JSON is shown on the page and matches the run",
      !!shown &&
        shown.schema === "lila-hardware-report/v1" &&
        shown.verdict &&
        shown.verdict.label === "PASS" &&
        shown.cart &&
        shown.cart.hash === cart.hash &&
        shown.device &&
        shown.graphics,
      "chars=" + f.jsonText.length + " schema=" + (shown ? shown.schema : "unparseable")
    );
    check(
      "copy button exists and is enabled",
      f.copyButton && f.copyDisabled === false,
      "button=" + f.copyButton + " disabled=" + f.copyDisabled
    );
    let copyOk = false;
    let copyDetail = "";
    try {
      await page.click("#copy-report");
      await page.waitForFunction(
        () => /Copied|Copy failed/i.test(document.getElementById("copy-status")?.textContent || ""),
        null,
        { timeout: 8000 }
      );
      const statusText = await page.evaluate(() => document.getElementById("copy-status").textContent.trim());
      const clipText = await page.evaluate(() => navigator.clipboard.readText());
      const clipReport = JSON.parse(clipText);
      copyOk =
        /^Copied/i.test(statusText) &&
        clipReport &&
        clipReport.schema === "lila-hardware-report/v1" &&
        clipReport.cart &&
        clipReport.cart.hash === cart.hash &&
        clipReport.verdict &&
        clipReport.verdict.label === "PASS";
      copyDetail = 'status="' + statusText + '" clipboardChars=' + clipText.length;
    } catch (err) {
      copyDetail = "copy check error: " + (err && err.message ? err.message : String(err));
    }
    check("copy button copies the whole report JSON to the clipboard", copyOk, copyDetail);

    // ---- phone layout ----------------------------------------------------
    check(
      "page has no horizontal overflow at a 390 px phone viewport",
      f.scrollWidth <= f.innerWidth + 1,
      "scrollWidth=" + f.scrollWidth + " innerWidth=" + f.innerWidth
    );

    console.log("REPORT_JSON_BEGIN");
    console.log(JSON.stringify(report, null, 2));
    console.log("REPORT_JSON_END");
    console.log(
      "HARDWARE PAGE HARNESS: PASS=" + pass + " FAIL=" + fail
    );
    exitCode = fail === 0 ? 0 : 1;
  }
} catch (err) {
  console.log("FAIL: harness error: " + (err && err.stack ? err.stack : String(err)));
  exitCode = 2;
} finally {
  if (browser) {
    try {
      await browser.close();
    } catch {
      // ignore close errors
    }
  }
  server.close();
}
process.exit(exitCode);
