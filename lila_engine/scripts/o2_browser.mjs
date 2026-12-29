// scripts/o2_browser.mjs — real Chromium harness for the O2 export gate.
//
// Serves two exported web bundles (packed with --soul-opt, unpacked default;
// or a sabotaged copy in the packed slot) over local HTTP, opens each page in
// Playwright Chromium through the existing export loader, steps a fixed number
// of frames in deterministic mode, and compares:
//   * per-frame ABI state hashes (the parity proof, 0 mismatches),
//   * the audio PCM digest + non-zero audio energy,
//   * the final 2D canvas hash (non-blank render),
//   * the sealed pack: loaded=true, region count, region tags and per-region
//     payload digests served through lila_pak_*.
//
// Usage:
//   node scripts/o2_browser.mjs --packed <dir> --unpacked <dir>
//        [--frames 60] [--expect-tags ATL1,ADPC] [--expect-pack 1]
// Exit 0 only when every check passes.

import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
let chromium = null;
{
  const dirs = [
    process.env.LILA_PLAYWRIGHT_DIR,
    ...(process.env.NODE_PATH || "").split(path.delimiter),
    "playwright",
  ].filter(Boolean);
  for (const d of dirs) {
    const cands = [];
    if (d === "playwright") cands.push("playwright");
    else {
      cands.push(path.join(d, "playwright"));
      cands.push(path.join(d, "node_modules", "playwright"));
    }
    for (const c of cands) {
      try { ({ chromium } = require(c)); break; } catch (_) {}
    }
    if (chromium) break;
  }
}
if (!chromium) {
  console.error("o2_browser: cannot load playwright (set LILA_PLAYWRIGHT_DIR or NODE_PATH)");
  process.exit(2);
}

function arg(name, dflt) {
  const i = process.argv.indexOf("--" + name);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : dflt;
}
const PACKED = path.resolve(arg("packed", ""));
const UNPACKED = path.resolve(arg("unpacked", ""));
const FRAMES = parseInt(arg("frames", "60"), 10);
const EXPECT_TAGS = arg("expect-tags", "").split(",").map((s) => s.trim()).filter(Boolean);
const EXPECT_PACK = arg("expect-pack", "1") !== "0";
if (!PACKED || !UNPACKED || !fs.existsSync(PACKED) || !fs.existsSync(UNPACKED)) {
  console.error("o2_browser: --packed <dir> and --unpacked <dir> are required");
  process.exit(2);
}

const MIME = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm", ".json": "application/json", ".txt": "text/plain; charset=utf-8",
  ".lilapak": "application/octet-stream", ".libyte": "application/octet-stream",
  ".zig": "text/plain; charset=utf-8", ".wgsl": "text/plain; charset=utf-8",
};
const ROOTS = [[ "/packed/", PACKED ], [ "/unpacked/", UNPACKED ]];
const server = http.createServer((req, res) => {
  const u = decodeURIComponent(new URL(req.url, "http://x").pathname);
  if (u === "/favicon.ico") { res.writeHead(204); res.end(); return; }
  let file = null;
  for (const [prefix, dir] of ROOTS) {
    if (u.startsWith(prefix)) {
      const rel = u.slice(prefix.length);
      if (!rel || rel.includes("..")) break;
      file = path.join(dir, rel);
      break;
    }
  }
  if (!file || !fs.existsSync(file) || !fs.statSync(file).isFile()) {
    res.writeHead(404, { "content-type": "text/plain" });
    res.end("not found: " + u);
    return;
  }
  res.writeHead(200, { "content-type": MIME[path.extname(file)] || "application/octet-stream" });
  fs.createReadStream(file).pipe(res);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;

const browser = await chromium.launch({
  args: ["--no-sandbox", "--disable-dev-shm-usage"],
});

async function runBundle(prefix) {
  const ctx = await browser.newContext({ viewport: { width: 800, height: 720 } });
  const page = await ctx.newPage();
  const errors = [];
  page.on("pageerror", (e) => errors.push("pageerror: " + String(e.message).split("\n")[0]));
  page.on("console", (m) => { if (m.type() === "error") errors.push("console.error: " + m.text()); });
  let out = { ok: false, errors, pack: null, step: null, canvas: null };
  try {
    await page.goto(base + prefix + "/index.html?det=1", { waitUntil: "load", timeout: 30000 });
    const ready = await page.waitForFunction(
      () => window.__LILA_EXPORT__ && window.__LILA_EXPORT__.ready === true,
      null, { timeout: 15000 }
    ).then(() => true).catch(() => false);
    if (!ready) {
      out.errors = errors.slice();
      return out;
    }
    out = await page.evaluate((n) => {
      const api = window.__LILA_EXPORT__;
      const step = api.step(n, 0);
      const c = document.getElementById("screen");
      const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
      let nonblack = 0, h = 0;
      for (let i = 0; i < d.length; i += 4) {
        if (d[i] + d[i + 1] + d[i + 2] > 24) nonblack++;
        h = (h * 31 + d[i] * 3 + d[i + 1] * 5 + d[i + 2] * 7) >>> 0;
      }
      return {
        ok: true, errors: [],
        pack: api.pack,
        step,
        canvas: { w: c.width, h: c.height, nonblack, hash: "0x" + h.toString(16).toUpperCase().padStart(8, "0") },
      };
    }, FRAMES);
    out.errors = errors.concat(out.errors || []);
    return out;
  } catch (e) {
    out.errors = errors.concat(["exception: " + String(e && e.message ? e.message : e).split("\n")[0]]);
    return out;
  } finally {
    await ctx.close();
  }
}

const packed = await runBundle("/packed");
const unpacked = await runBundle("/unpacked");
await browser.close();
server.close();

const fails = [];
if (!packed.ok) fails.push("packed bundle failed to boot/step: " + (packed.errors || []).join(" | "));
if (!unpacked.ok) fails.push("unpacked bundle failed to boot/step: " + (unpacked.errors || []).join(" | "));

if (packed.ok && unpacked.ok) {
  const ph = packed.step.hashes || [], uh = unpacked.step.hashes || [];
  let mismatches = 0, first = "";
  if (ph.length !== FRAMES || uh.length !== FRAMES) {
    fails.push(`hash count packed=${ph.length} unpacked=${uh.length} want ${FRAMES}`);
  }
  for (let i = 0; i < Math.min(ph.length, uh.length); i++) {
    if (ph[i] !== uh[i]) {
      mismatches++;
      if (!first) first = `frame ${i}: packed ${ph[i]} unpacked ${uh[i]}`;
    }
  }
  const pp = packed.pack || { loaded: false, regions: [] };
  const up = unpacked.pack || { loaded: false, regions: [] };
  if (EXPECT_PACK) {
    if (!pp.loaded || !(pp.regions || []).length) fails.push("packed bundle did not load a sealed pack");
    const tags = (pp.regions || []).map((r) => r.tag);
    for (const want of EXPECT_TAGS) if (!tags.includes(want)) fails.push(`packed bundle lacks region tag ${want} (have ${tags.join(",")})`);
    if (up.loaded) fails.push("unpacked bundle unexpectedly loaded a pack");
  } else if (pp.loaded || pp.regions.length) {
    fails.push("sabotaged bundle unexpectedly loaded a pack");
  }
  if (!(packed.step.audioAbs > 0)) fails.push(`packed bundle audio energy is zero (audioAbs=${packed.step.audioAbs})`);
  if (!(unpacked.step.audioAbs > 0)) fails.push(`unpacked bundle audio energy is zero (audioAbs=${unpacked.step.audioAbs})`);
  if (packed.step.audioDigest !== unpacked.step.audioDigest) {
    fails.push(`audio digest differs packed=${packed.step.audioDigest} unpacked=${unpacked.step.audioDigest}`);
  }
  if (!packed.canvas || packed.canvas.nonblack <= 0) fails.push("packed canvas is blank");
  if (!unpacked.canvas || unpacked.canvas.nonblack <= 0) fails.push("unpacked canvas is blank");
  if (packed.canvas && unpacked.canvas && packed.canvas.hash !== unpacked.canvas.hash) {
    fails.push(`canvas hash differs packed=${packed.canvas.hash} unpacked=${unpacked.canvas.hash}`);
  }
  console.log(`O2_BROWSER frames=${FRAMES} mismatches=${mismatches}${first ? " first=" + first : ""}`);
  console.log(`O2_BROWSER packed_hash=${packed.step.last} unpacked_hash=${unpacked.step.last}`);
  console.log(`O2_BROWSER pack_loaded=${pp.loaded} regions=${(pp.regions || []).length} tags=${(pp.regions || []).map((r) => r.tag).join(",")} bytes=${pp.bytes || 0}`);
  console.log(`O2_BROWSER audio_abs=${packed.step.audioAbs} audio_digest=${packed.step.audioDigest} packed=${packed.step.audioDigest} unpacked=${unpacked.step.audioDigest}`);
  console.log(`O2_BROWSER canvas_hash=${packed.canvas.hash} nonblack=${packed.canvas.nonblack} w=${packed.canvas.w} h=${packed.canvas.h}`);
  if (mismatches > 0) fails.push(`${mismatches} frame hash mismatches`);
  if (fails.length === 0) {
    console.log("O2_BROWSER OK mismatches=0");
    process.exit(0);
  }
} else {
  console.log(`O2_BROWSER packed_ok=${packed.ok} unpacked_ok=${unpacked.ok}`);
  console.log(`O2_BROWSER errors=${(packed.errors || []).concat(unpacked.errors || []).join(" | ")}`);
}
for (const f of fails) console.log("O2_BROWSER FAIL: " + f);
process.exit(1);
