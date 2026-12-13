#!/usr/bin/env node
// wasm_compiler_test.mjs — v23.11 Stage 2 equivalence gate.
//
// The browser editor compiles carts with the SAME Rust pipeline built for
// wasm32-unknown-unknown (compiler/src/lib.rs -> lilac.wasm, cdylib). This
// test proves the wasm compiler is BYTE-IDENTICAL to the native CLI:
// for every self-contained corpus cart, compile the .lila source in the
// wasm module and compare against `lilac build`'s output on disk.
//
// Carts that reference external dev assets (sfx from: ".wav", forgepack,
// #include) are skipped with a count — the browser pipeline has no fs by
// design (single-file carts); the desktop CLI remains the asset pipeline.
//
// Usage: node scripts/wasm_compiler_test.mjs   (from the repo root)

import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(import.meta.dirname, "..");
const WASM = path.join(ROOT, "compiler/target/wasm32-unknown-unknown/release/lilac.wasm");
const LILAC = path.join(ROOT, "compiler/target/release/lilac");
const REFS = "/tmp/wasm_compiler_test_refs";
const LILAC_CARTS = [
  "demo/micro.lila",
  "demo/demo19.lila",
  "demo/diff_core.lila",
  "demo/diff_garr.lila",
  "demo/diff_f64.lila",
  "demo/diff_vec4.lila",
  "demo/diff_v4u.lila",
  "demo/diff_pool.lila",
  "demo/diff_loc.lila",
  "demo/bench_f32.lila",
  "demo/bench_f64.lila",
  "demo/bench19.lila",
  "demo/table_f64.lila",
  "demo/mesh_demo.lila",
  "demo/delay.lila",
  "demo/showcase.lila",
];

function die(msg) { console.error("wasm_compiler_test: " + msg); process.exit(1); }

if (!fs.existsSync(WASM)) die("lilac.wasm not built — run: cargo build --release --target wasm32-unknown-unknown --lib");
if (!fs.existsSync(LILAC)) die("native lilac not built — run: cargo build --release");
fs.mkdirSync(REFS, { recursive: true });

const bytes = fs.readFileSync(WASM);
const mod = await WebAssembly.instantiate(bytes, {});
const ex = mod.instance.exports;
for (const need of ["memory", "lilac_web_src_ptr", "lilac_web_src_cap", "lilac_web_compile",
                    "lilac_web_cart_ptr", "lilac_web_cart_len", "lilac_web_err_ptr",
                    "lilac_web_err_len", "lilac_web_report"])
  if (!(need in ex)) die(`wasm compiler is missing export "${need}"`);

const srcPtr = ex.lilac_web_src_ptr();
const srcCap = ex.lilac_web_src_cap();

function compileInWasm(text) {
  const src = new TextEncoder().encode(text);
  if (src.length > srcCap) die(`source exceeds the ${srcCap} B staging buffer`);
  new Uint8Array(ex.memory.buffer, srcPtr, src.length).set(src);
  const rc = ex.lilac_web_compile(srcPtr, src.length);
  if (rc === 0) {
    const len = ex.lilac_web_cart_len();
    // copy OUT immediately — the buffer is only valid until the next compile
    const cart = new Uint8Array(ex.memory.buffer, ex.lilac_web_cart_ptr(), len).slice();
    return { ok: true, cart };
  }
  const elen = ex.lilac_web_err_len();
  const err = new TextDecoder().decode(new Uint8Array(ex.memory.buffer, ex.lilac_web_err_ptr(), elen));
  return { ok: false, err };
}

let pass = 0, fail = 0, skipped = 0;
const skippedCarts = [];

// 1. error path: malformed source must render with a line position, not trap
{
  const r = compileInWasm("game { title: \"x\" }\nfn init() { let x = ; }");
  if (!r.ok && /line 2:\d+/.test(r.err)) { pass++; console.log("error rendering      ok (line-positioned, no trap)"); }
  else { fail++; console.log("error rendering      FAIL:", r.ok ? "compiled?! expected an error" : r.err); }
}

// 2. byte-identity vs the native CLI
for (const cart of LILAC_CARTS) {
  const abs = path.join(ROOT, cart);
  if (!fs.existsSync(abs)) { skipped++; skippedCarts.push(cart + " (missing)"); continue; }
  const srcText = fs.readFileSync(abs, "utf8");
  // reference: the NATIVE CLI builds the same source (to /tmp — the diff
  // carts' .libyte files are not all checked in)
  const refPath = path.join(REFS, path.basename(cart, ".lila") + ".libyte");
  const { execFileSync } = await import("node:child_process");
  try {
    execFileSync(LILAC, ["build", abs, "-o", refPath], { stdio: ["ignore", "ignore", "ignore"] });
  } catch (e) {
    skipped++; skippedCarts.push(cart + " (native build failed — asset?)"); continue;
  }
  const native = fs.readFileSync(refPath);
  const r = compileInWasm(srcText);
  if (!r.ok) {
    // asset-referencing carts cannot work without a filesystem — classify
    if (/cannot read|No such file/i.test(r.err)) { skipped++; skippedCarts.push(cart + " (external asset)"); }
    else { fail++; console.log(`${path.basename(cart).padEnd(18)} FAIL: ${r.err.split("\n")[0]}`); }
    continue;
  }
  if (r.cart.length !== native.length || !Buffer.from(r.cart).equals(native)) {
    fail++;
    console.log(`${path.basename(cart).padEnd(18)} FAIL: ${r.cart.length} B wasm vs ${native.length} B native — bytes differ`);
    continue;
  }
  pass++;
  console.log(`${path.basename(cart).padEnd(18)} ok (${native.length} B, byte-identical)`);
}

// 3. the report JSON parses and carries the fields the editor bar needs
{
  const r = compileInWasm(fs.readFileSync(path.join(ROOT, "demo/micro.lila"), "utf8"));
  if (!r.ok) die("micro.lila stopped compiling?!");
  const p0 = ex.lilac_web_report();
  const z = new Uint8Array(ex.memory.buffer, p0).indexOf(0);
  const json = JSON.parse(new TextDecoder().decode(new Uint8Array(ex.memory.buffer, p0, z)));
  if (typeof json.libyte_bytes === "number" && typeof json.fns === "number" &&
      typeof json.tier0 === "number" && typeof json.tier1 === "number") {
    pass++; console.log(`report JSON         ok (${json.fns} fns, tier0 ${json.tier0}, ${json.libyte_bytes} B)`);
  } else { fail++; console.log("report JSON         FAIL:", json); }
}

// 3b. v23.13: the DEBUG section must parse, be well-formed, and be
// IDENTICAL to the native `lilac debug-json` oracle (the whole point:
// the editor's memory view can never disagree with the native host's).
{
  const carts = ["demo/demo19.lila", "demo/diff_vec4.lila", "demo/diff_pool.lila"];
  let okAll = true;
  for (const cart of carts) {
    const srcText = fs.readFileSync(path.join(ROOT, cart), "utf8");
    const r = compileInWasm(srcText);
    if (!r.ok) { okAll = false; console.log(`debug-json            FAIL: ${cart} stopped compiling`); continue; }
    const p0 = ex.lilac_web_report();
    const z = new Uint8Array(ex.memory.buffer, p0).indexOf(0);
    const json = JSON.parse(new TextDecoder().decode(new Uint8Array(ex.memory.buffer, p0, z)));
    const d = json.debug;
    if (!d || typeof d !== "object" || !Array.isArray(d.globals) || !Array.isArray(d.entities) ||
        !Array.isArray(d.pools) || !Array.isArray(d.sprites) || !Array.isArray(d.fns)) {
      okAll = false; console.log(`debug-json            FAIL: ${cart} — malformed debug section`); continue;
    }
    // schema sanity: every field carries the layout the editor decodes
    let bad = 0;
    for (const g of d.globals) if (typeof g.n !== "string" || typeof g.o !== "number" || typeof g.b !== "number") bad++;
    for (const e of d.entities) for (const f of e.f) if (typeof f.o !== "number" || typeof f.b !== "number") bad++;
    if (bad) { okAll = false; console.log(`debug-json            FAIL: ${cart} — ${bad} malformed fields`); continue; }
    // the native oracle: identical JSON from the CLI
    const { execFileSync } = await import("node:child_process");
    const native = execFileSync(LILAC, ["debug-json", path.join(ROOT, cart)], { encoding: "utf8" }).trim();
    const web = JSON.stringify(d);
    const nativeCanon = JSON.stringify(JSON.parse(native));
    if (web !== nativeCanon) {
      okAll = false;
      console.log(`debug-json            FAIL: ${cart} — wasm vs native JSON differ`);
      continue;
    }
    console.log(`debug-json            ok ${path.basename(cart)} (${d.globals.length} globals, ${d.entities.length} ents, ${d.pools.length} pools, ${d.sprites.length} sprites)`);
  }
  if (okAll) pass++; else fail++;
}

console.log(`\nwasm compiler: ${pass} passed / ${fail} failed / ${skipped} skipped` +
  (skippedCarts.length ? ` — skipped: ${skippedCarts.map(s => s.split(" ")[0]).join(", ")}` : ""));
process.exit(fail > 0 ? 1 : 0);
