// wasm_libyte_browser.mjs — run one .libyte cart in real Chromium via the
// wasm.zig module, and print the same hash lines the native runner prints.
//
// Usage:
//   node scripts/wasm_libyte_browser.mjs <fresh.wasm> <cart.libyte> [frames] [sample]
//
// Output (same shape as scripts/wasm_diff.mjs):
//   CHAIN <name> <frame> 0x<16 hex>    every <sample> frames
//   END   <name> frames=<N> hash=0x<16 hex>   lila_state_hash() after N frames
//
// The host runs with no input and no audio pull, matching the native runner's
// --noauto --no-audio pair. Playwright is resolved from
// $LILA_PLAYWRIGHT_DIR (default <engine>/build/playwright).
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const require = createRequire(import.meta.url);

const [wasmPath, cartPath, framesArg, sampleArg] = process.argv.slice(2);
if (!wasmPath || !cartPath) {
  console.error("usage: node scripts/wasm_libyte_browser.mjs <wasm> <cart.libyte> [frames] [sample]");
  process.exit(2);
}
const frames = parseInt(framesArg ?? "30", 10);
const sample = parseInt(sampleArg ?? "10", 10);
const name = path.basename(cartPath, ".libyte");

const pwDir = process.env.LILA_PLAYWRIGHT_DIR || path.join(ROOT, "build", "playwright");
let playwright;
try {
  playwright = require(path.join(pwDir, "node_modules", "playwright"));
} catch {
  playwright = require("playwright");
}

const wasmB64 = fs.readFileSync(wasmPath).toString("base64");
const cartB64 = fs.readFileSync(cartPath).toString("base64");

const browser = await playwright.chromium.launch({ args: ["--no-sandbox"] });
try {
  const page = await browser.newPage();
  await page.setContent("<!doctype html><html><body></body></html>");
  const result = await page.evaluate(async ({ wasmB64, cartB64, frames, sample }) => {
    const b64 = (s) => {
      const bin = atob(s);
      const out = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
      return out;
    };
    const { instance } = await WebAssembly.instantiate(b64(wasmB64), {});
    const ex = instance.exports;
    const blob = b64(cartB64);
    const ptr = ex.lila_blob_ptr();
    new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
    const rc = ex.lila_init(ptr, blob.length);
    if (rc !== 0) return { error: "E_WASM_INIT rc=" + rc };
    const hex = () =>
      BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
    const chain = [];
    for (let f = 1; f <= frames; f++) {
      ex.lila_frame();
      if (f % sample === 0 || f === frames) chain.push({ frame: f, hash: hex() });
    }
    return { end: hex(), chain };
  }, { wasmB64, cartB64, frames, sample });
  if (result.error) {
    console.log(result.error + " " + name);
    process.exit(3);
  }
  for (const c of result.chain) console.log(`CHAIN ${name} ${c.frame} 0x${c.hash}`);
  console.log(`END ${name} frames=${frames} hash=0x${result.end}`);
} finally {
  await browser.close();
}
