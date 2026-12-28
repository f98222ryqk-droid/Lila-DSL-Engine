// scripts/turbo_diff_fuzz.mjs — Slice E5: deterministic differential fuzzer
// with a host-fed clock API (varied dt pattern + non-zero origin) and
// pointer / DOM-click input channels. Slice E4 ran only at dtMs=1000/60,
// originMs=0 with key input; those five runs stay unchanged.
//
// Runs the unmodified original Turbo Rush page (demo/turbo_rush/
// turbo_rush_source.html, pinned sha256) and the transpiled Lila cart
// (web/js_cart.html?compare=1&gl=real on web/lila_domjs_glreal.wasm) side by
// side in headless Chromium (Playwright). Reuses the E1 test-clock/xorshift32
// injection pattern (addInitScript shim, served HTML bytes never changed).
//
// For every checked-in run (fixed seed + fixed input script + fixed clock
// settings) it steps both sides tick by tick. At every sampled tick it compares:
//   1. a canonical state hash (FNV-1a-64 over the comparable state/DOM fields)
//   2. the DOM text fields both pages expose (score, coins, speed, hearts,
//      magnet timer, quiz text, Wrecked stat texts)
//   3. the region pixel predicates the existing 24-row oracle uses (same
//      detector regions + thresholds), plus the player car bounding box.
// The raw engine state hashes (original closure hash vs cart memory hash) live
// in different state spaces and are recorded for diagnostics only; the
// compared state hash is the canonical hash over fields both sides expose.
//
// Input channels faithfully comparable on both sides (shared key bits 0..9,
// same mapping as web/turbo_compare_map.json and js_cart.html):
//   0 ArrowLeft, 1 ArrowRight, 2 ArrowUp, 3 ArrowDown, 4 Space, 5 w, 6 a,
//   7 b, 8 Enter, 9 Escape.
// Turbo Rush has no jump control; Space/Up/w (boost) is used as the vertical /
// boost action. Enter restarts only from the OVER (Wrecked) state; short runs
// only exercise an Enter pulse during PLAY (ignored on both sides).
//
// Pointer / click channels (Slice E5): the original page listens ONLY to
// Pointer Events (canvas pointerdown/pointermove steering, boostBtn
// pointerdown, window pointerup/pointercancel) and Element click events on
// HUD/menu buttons (startBtn, pauseBtn, resumeBtn, againBtn, muteBtn, ...).
// It registers no touchstart/touchmove/touchend and no mousedown/mousemove/
// mouseup listeners, so those are not wired as separate channels; a touch drag
// reaches the original through pointer events with pointerType "touch". The
// cart compare host exposes __JS_COMPARE__.pointer(type,target,x,y,id,ptype)
// and .click(elementId), backed by the DOMJS_GLREAL-only host event API; both
// sides receive the same scheduled events before the frame callback.
//
// Clock (Slice E5): the harness computes the exact f64 timestamp for every
// tick (origin + sum of the run's dt pattern) and feeds that same value to
// both sides. Original: performance.now() starts at origin and the rAF
// callback receives timestamp[t]. Cart: window.__JS_CLOCK_ORIGIN__ sets the
// initial performance.now() (before lila_init), and __JS_COMPARE__.step(mask,
// timestamp[t]) calls lila_js_clock_set_next(f64), which frameBegin splits
// into the existing hi/mid/lo f32 limbs; js_front reconstructs the exact f64
// sum in the promoted rAF callback. Root cause of the E4 clock divergences:
// the cart's initial performance.now() was an f32 cell fixed at 0, so a
// non-zero origin shifted the first dt (clamped to 0.04 s), and an f32-
// truncated per-tick timestamp changed dt in the last bits (score 168 vs 169,
// quiz text differs at tick 678). Fix: exact f64 per-tick timestamps, and the
// initial origin is set before script start. The compiled cart reads the
// initial performance.now() through an f32 builtin, so the origin must be
// exactly representable in f32; the runtime rejects any other origin loudly
// (no silent rounding, no clamping). With origin 0 and dt 1000/60 the
// timestamps are the exact same f64 sequence as E4, so the five E4 runs keep
// their state hashes. Clock variation is now part of the passing suite.
//
// On the first mismatch the run pair stops: the tool prints the run id, seed,
// input script, tick, both state hashes, the failed check, saves screenshots
// and a JSON record under the output dir (default build/turbo_diff_fuzz/), and
// exits non-zero (3).
//
// Sabotage hooks (for the anti-vacuous gate):
//   TURBO_DIFF_FUZZ_SABOTAGE=orig_input  original-only Escape pause at tick 0
//                                        of run r1_base40 (expected mismatch)
//   TURBO_DIFF_FUZZ_SABOTAGE=cart_input  cart-only Escape pause at tick 0 of
//                                        run r1_base40 (expected mismatch)
//   TURBO_DIFF_FUZZ_SABOTAGE=cart_byte   served cart byte 0 flipped in memory
//                                        (cart boot fails at tick 0)
//   TURBO_DIFF_FUZZ_SABOTAGE=cart_clock_origin  run r6_clock: cart initial
//                                        clock origin shifted +4 ms only
//   TURBO_DIFF_FUZZ_SABOTAGE=cart_pointer run r7_pointer: extra sticky
//                                        cart-only left pointerdown at tick 1
//   TURBO_DIFF_FUZZ_SABOTAGE=cart_click   run r9_click: extra cart-only
//                                        pauseBtn DOM click at tick 0
//
// Usage:
//   node scripts/turbo_diff_fuzz.mjs [--repo <root>] [--source <path>]
//        [--cart <path>] [--wasm <path>] [--out <dir>] [--seed-name NAME]
//        [--runs id1,id2] [--smoke] [--list] [--timing]
//   --timing adds per-run/per-side phase timing log lines only; it does not
//   change the compared checks or their order.
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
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
if (!chromium) { console.error("turbo_diff_fuzz: cannot load playwright (set LILA_PLAYWRIGHT_DIR or NODE_PATH)"); process.exit(2); }

function arg(name, dflt) {
  const i = process.argv.indexOf("--" + name);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : dflt;
}
const ROOT = path.resolve(arg("repo", path.resolve(path.dirname(new URL(import.meta.url).pathname), "..")));
const W = 512, H = 384;
const SOURCE_SHA = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396";

// Slice E9b: optional unified-oracle report over the existing CDP host.
// Default mode is unchanged when --e9-oracle is absent.
const E9 = process.argv.includes("--e9-oracle") || process.env.TURBO_E9_ORACLE === "1";
function e9ChannelFor(check) {
  if (check === "state_hash") return "state";
  if (check.startsWith("dom.")) return "ui_text";
  if (check.startsWith("pixel")) return "visual";
  return "other";
}

const GAME = {
  id: "turbo_rush",
  source: arg("source", "demo/turbo_rush/turbo_rush_source.html"),
  sourceSha: SOURCE_SHA,
  cart: arg("cart", "turbo_rush/turbo_rush_html.libyte"),
  wasm: arg("wasm", "web/lila_domjs_glreal.wasm"),
  host: "web/js_cart.html",
  origCanvas: "c",
  cartCanvas: "screen",
  seedMixMul: 0x9E3779B97F4A7C15n,
  seedMask: 0xFFFFFC00n, // free input bits 10..31 carry the seed
  keyBits: {
    left: 0, right: 1, up: 2, down: 3, space: 4,
    w: 5, a: 6, b: 7, enter: 8, escape: 9,
  },
  // DOM text ids compared (both pages expose these ids). qGrid is NOT compared:
  // the original's qGrid.textContent concatenates the descendants (.q-tile
  // buttons), while the cart compare-host domText(id) returns the element's own
  // text only, so qGrid reads "" on the cart for the same DOM state. The quiz
  // overlay is still compared via qText/qNum + pixel.quizBlue/quizWhite.
  domIds: ["score", "coinCount", "speedVal", "magnetTVal", "qText", "qNum",
    "goTitle", "finalScore", "goDist", "goCoins", "goQuiz"],
  // Canvas-rendered region pixel predicates: same regions + thresholds as the
  // existing 24-row browser oracle (scripts/turbo_browser_oracle.mjs /
  // test_turbo_rush_full.sh), rows 8-13. The oracle's DOM-overlay rows (5, 6
  // quiz blue/white; 14-16 wrecked card; 24 magnet chip) are screenshot-only
  // DOM chrome: the cart compare host renders no DOM overlay (js_cart compare
  // mode shows the canvas only), so those rows are NOT compared as pixels
  // here instead of forced/vacuous; DOM state covers qText/qNum/qBanner,
  // heartsAlive and goTitle/finalScore/goDist/goCoins/goQuiz.
  pixelChecks: [
    { name: "collisionRed", kind: "ge", threshold: 30 },    // row 8
    { name: "rampOrange", kind: "ge", threshold: 50 },      // row 9
    { name: "magnetRed", kind: "ge", threshold: 60 },       // row 10
    { name: "trafficYellow", kind: "ge", threshold: 150 },  // row 11
    { name: "coinTrail", kind: "ge", threshold: 40 },       // row 12
    { name: "playerBody", kind: "ge", threshold: 200 },     // row 13
  ],
};

function resolvePath(p) { return path.isAbsolute(p) ? p : path.join(ROOT, p); }
const SRC_PATH = resolvePath(GAME.source);
const CART_PATH = resolvePath(GAME.cart);
const WASM_PATH = resolvePath(GAME.wasm);
const OUT = resolvePath(arg("out", "build/turbo_diff_fuzz"));
const SEED_NAME = arg("seed-name", "COMPARE");
const SAB = process.env.TURBO_DIFF_FUZZ_SABOTAGE || "";
const TIMING = process.argv.includes("--timing") || process.env.TURBO_DIFF_FUZZ_TIMING === "1";
const roundMs = (v) => Math.round(v * 10) / 10;
function newSideTiming() {
  return { bootMs: 0, stepInMs: 0, stepRtMs: 0, pixInMs: 0, pixRtMs: 0, stepCalls: 0, chunkCalls: 0, pixCalls: 0,
    frameMs: 0, glMs: 0, nonGlMs: 0, glCalls: 0, hudDrawMs: 0, readMs: 0,
    stepCallMs: 0, domMs: 0, classMs: 0, snapReadMs: 0 };
}
function logRunTiming(run, timing, extra) {
  if (!TIMING) return;
  const wall = performance.now() - timing.runStartPerf;
  for (const side of ["orig", "cart"]) {
    const s = timing[side];
    let extra = "";
    if (side === "cart") extra = ` stepCallMs=${roundMs(s.stepCallMs)} frameMs=${roundMs(s.frameMs)} glMs=${roundMs(s.glMs)} nonGlMs=${roundMs(s.nonGlMs)} glCalls=${s.glCalls} hudDrawMs=${roundMs(s.hudDrawMs)} readMs=${roundMs(s.readMs)} domMs=${roundMs(s.domMs)} classMs=${roundMs(s.classMs)} snapReadMs=${roundMs(s.snapReadMs)}`;
    console.log(`DIFF FUZZ TIMING run=${run.id} side=${side} bootMs=${roundMs(s.bootMs)} chunkCalls=${s.chunkCalls} stepCalls=${s.stepCalls} stepInMs=${roundMs(s.stepInMs)} stepRtMs=${roundMs(s.stepRtMs)} stepWaitMs=${roundMs(s.stepRtMs - s.stepInMs)} pixCalls=${s.pixCalls} pixInMs=${roundMs(s.pixInMs)} pixRtMs=${roundMs(s.pixRtMs)} pixWaitMs=${roundMs(s.pixRtMs - s.pixInMs)}${extra}`);
  }
  const other = wall - timing.stepWallMs - timing.pixelWallMs - timing.jsCompareMs - timing.screenshotJsonMs - timing.orig.bootMs - timing.cart.bootMs;
  const bd = timing.bootDetail ? ` bootDetail=origCtx:${roundMs(timing.bootDetail.origCtxMs)} origNav:${roundMs(timing.bootDetail.origNavMs)} cartCtx:${roundMs(timing.bootDetail.cartCtxMs)} cartInit:${roundMs(timing.bootDetail.cartInitMs)} cartGoto:${roundMs(timing.bootDetail.cartGotoMs)} cartWait:${roundMs(timing.bootDetail.cartWaitMs)} cartBootEval:${roundMs(timing.bootDetail.cartBootEvalMs)} cartReset:${roundMs(timing.bootDetail.cartResetMs)}` : "";
  console.log(`DIFF FUZZ TIMING run=${run.id} ticks=${extra.ticks} samples=${extra.samples} checks=${extra.checks} runWallMs=${roundMs(wall)} bootOrigMs=${roundMs(timing.orig.bootMs)} bootCartMs=${roundMs(timing.cart.bootMs)} stepWallMs=${roundMs(timing.stepWallMs)} pixelWallMs=${roundMs(timing.pixelWallMs)} jsCompareMs=${roundMs(timing.jsCompareMs)} screenshotJsonMs=${roundMs(timing.screenshotJsonMs)} otherMs=${roundMs(other)}${bd}`);
}
const SAB_TARGET = {
  orig_input: "r1_base40", cart_input: "r1_base40", cart_byte: "r1_base40",
  cart_clock_origin: "r6_clock", cart_pointer: "r7_pointer", cart_click: "r9_click",
};

// ---------------------------------------------------------------- fixed runs
// Deterministic checked-in run list. Each run has a seed, a clock origin, a
// fixed input script (held key segments, ticks inclusive..exclusive) and a
// sampling cadence. sampleEvery samples ticks 0, k, 2k, ... plus the last tick.
const RUNS = [
  {
    id: "r1_base40", seed: 148, ticks: 40, sampleEvery: 8,
    clock: { dtMs: 1000 / 60, originMs: 0 },
    inputs: [{ from: 0, to: 1, keys: ["enter"] }],
    smoke: true,
  },
  {
    id: "r2_steer", seed: 7, ticks: 140, sampleEvery: 28,
    clock: { dtMs: 1000 / 60, originMs: 0 },
    inputs: [
      { from: 0, to: 1, keys: ["enter"] },
      { from: 5, to: 15, keys: ["left"] },
      { from: 20, to: 35, keys: ["right"] },
      { from: 40, to: 52, keys: ["space"] },
      { from: 60, to: 75, keys: ["left"] },
      { from: 90, to: 110, keys: ["right"] },
      { from: 112, to: 113, keys: ["escape"] },
      { from: 118, to: 119, keys: ["escape"] },
      { from: 124, to: 125, keys: ["enter"] },
      { from: 128, to: 136, keys: ["left"] },
    ],
    smoke: true,
  },
  {
    id: "r3_delay", seed: 999999, ticks: 100, sampleEvery: 25,
    clock: { dtMs: 1000 / 60, originMs: 0 },
    inputs: [
      { from: 5, to: 6, keys: ["enter"] },
      { from: 12, to: 20, keys: ["left"] },
      { from: 24, to: 34, keys: ["right"] },
      { from: 30, to: 38, keys: ["space"] },
      { from: 60, to: 61, keys: ["escape"] },
      { from: 68, to: 69, keys: ["escape"] },
      { from: 90, to: 91, keys: ["enter"] },
      { from: 96, to: 99, keys: ["left"] },
    ],
    smoke: true,
  },
  {
    id: "r4_quiz", seed: 1234, ticks: 900,
    samples: [0, 120, 360, 600, 678, 680, 690, 700, 720, 768, 800, 850, 899],
    clock: { dtMs: 1000 / 60, originMs: 0 },
    // Left/right steering taps (6 ticks, alternating every 30 ticks), Enter to
    // start, several boost windows. The default quiz opens at tick 678 with no
    // key held; the fresh tap at 702 answers it and play resumes (~tick 780).
    // The run continues past resume to exercise coin/score DOM + pixels.
    inputs: Array.from({ length: 29 }, (_, i) => ({
      from: 12 + i * 30, to: 18 + i * 30,
      keys: [i % 2 === 0 ? "left" : "right"],
    })).concat([
      { from: 0, to: 1, keys: ["enter"] },
      { from: 40, to: 55, keys: ["space"] },
      { from: 130, to: 145, keys: ["space"] },
      { from: 220, to: 235, keys: ["space"] },
      { from: 300, to: 301, keys: ["escape"] },
      { from: 306, to: 307, keys: ["escape"] },
      { from: 380, to: 381, keys: ["enter"] },
      { from: 500, to: 520, keys: ["space"] },
      { from: 620, to: 640, keys: ["space"] },
      { from: 760, to: 761, keys: ["escape"] },
      { from: 766, to: 767, keys: ["escape"] },
      { from: 860, to: 880, keys: ["space"] },
    ]),
  },
  {
    id: "r5_mix", seed: 424242, ticks: 160, sampleEvery: 40,
    clock: { dtMs: 1000 / 60, originMs: 0 },
    // mixed steer + boost taps, pause/resume, Enter pulse during PLAY
    inputs: [
      { from: 0, to: 1, keys: ["enter"] },
      { from: 8, to: 18, keys: ["left", "space"] },
      { from: 24, to: 38, keys: ["right"] },
      { from: 45, to: 57, keys: ["space"] },
      { from: 70, to: 71, keys: ["escape"] },
      { from: 78, to: 79, keys: ["escape"] },
      { from: 100, to: 101, keys: ["enter"] },
      { from: 110, to: 125, keys: ["left"] },
      { from: 135, to: 150, keys: ["right"] },
    ],
  },
  {
    id: "r6_clock", seed: 20261227, ticks: 700,
    samples: [0, 60, 120, 240, 360, 480, 600, 678, 690, 699],
    // varied per-tick dt pattern (ms) + non-zero f32-exact origin (ms)
    clock: { originMs: 12345, pattern: [1000 / 60, 16.0, 17.0] },
    inputs: [
      { from: 0, to: 1, keys: ["enter"] },
      { from: 20, to: 34, keys: ["left"] },
      { from: 60, to: 80, keys: ["space"] },
      { from: 120, to: 136, keys: ["right"] },
      { from: 200, to: 216, keys: ["left"] },
      { from: 300, to: 312, keys: ["space"] },
      { from: 420, to: 436, keys: ["right"] },
      { from: 520, to: 540, keys: ["space"] },
    ],
  },
  {
    id: "r7_pointer", seed: 31337, ticks: 112, sampleEvery: 14,
    clock: { dtMs: 1000 / 60, originMs: 0 },
    inputs: [{ from: 0, to: 1, keys: ["enter"] }],
    // mouse-pointer drag steering on the canvas (original pointerdown/move/up)
    pointer: [
      { tick: 5, type: "pointerdown", target: "c", x: 430, y: 200, pointerId: 1, pointerType: "mouse" },
      { tick: 20, type: "pointermove", target: "c", x: 70, y: 200, pointerId: 1, pointerType: "mouse" },
      { tick: 35, type: "pointermove", target: "c", x: 450, y: 220, pointerId: 1, pointerType: "mouse" },
      { tick: 50, type: "pointerup", target: "c", x: 450, y: 220, pointerId: 1, pointerType: "mouse" },
      { tick: 75, type: "pointerdown", target: "c", x: 60, y: 180, pointerId: 1, pointerType: "mouse" },
      { tick: 95, type: "pointerup", target: "c", x: 60, y: 180, pointerId: 1, pointerType: "mouse" },
    ],
  },
  {
    id: "r8_touch", seed: 8181, ticks: 112, sampleEvery: 16,
    clock: { dtMs: 1000 / 60, originMs: 0 },
    inputs: [{ from: 0, to: 1, keys: ["enter"] }],
    // touch drag steering: the original reads touch pointers via pointer events
    pointer: [
      { tick: 6, type: "pointerdown", target: "c", x: 60, y: 220, pointerId: 11, pointerType: "touch" },
      { tick: 24, type: "pointermove", target: "c", x: 470, y: 220, pointerId: 11, pointerType: "touch" },
      { tick: 42, type: "pointermove", target: "c", x: 50, y: 200, pointerId: 11, pointerType: "touch" },
      { tick: 60, type: "pointerup", target: "c", x: 50, y: 200, pointerId: 11, pointerType: "touch" },
      { tick: 90, type: "pointerdown", target: "c", x: 450, y: 190, pointerId: 12, pointerType: "touch" },
      { tick: 112, type: "pointerup", target: "c", x: 450, y: 190, pointerId: 12, pointerType: "touch" },
    ],
  },
  {
    id: "r9_click", seed: 5150, ticks: 112, sampleEvery: 16,
    clock: { dtMs: 1000 / 60, originMs: 0 },
    // DOM button clicks only: startBtn starts, pauseBtn pauses, resumeBtn resumes.
    inputs: [],
    clicks: [
      { tick: 0, id: "startBtn" },
      { tick: 60, id: "pauseBtn" },
      { tick: 70, id: "resumeBtn" },
    ],
  },
];

// ---------------------------------------------------------------- helpers
const sha256 = (file) => crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex");
const sha256Buf = (buf) => crypto.createHash("sha256").update(buf).digest("hex");
const fnv64 = (str) => {
  let h = 0xcbf29ce484222325n;
  const b = Buffer.from(str, "utf8");
  for (const x of b) { h ^= BigInt(x); h = (h * 0x100000001b3n) & 0xffffffffffffffffn; }
  return h.toString(16).toUpperCase().padStart(16, "0");
};
function seedMix(seed) {
  return Number((BigInt(seed >>> 0) * GAME.seedMixMul) & 0xffffffffn) >>> 0;
}
function bitFor(keys) {
  let m = 0;
  for (const k of keys) {
    if (!(k in GAME.keyBits)) throw new Error("unknown input key " + k);
    m |= (1 << GAME.keyBits[k]) >>> 0;
  }
  return m >>> 0;
}
function buildMasks(run) {
  const T = run.ticks;
  const masks = new Array(T).fill(0);
  for (const seg of run.inputs || []) {
    const bit = bitFor(seg.keys);
    const a = Math.max(0, seg.from | 0);
    const b = Math.min(T, seg.to == null ? a + 1 : seg.to | 0);
    for (let t = a; t < b; t++) masks[t] = (masks[t] | bit) >>> 0;
  }
  const mix = seedMix(run.seed) & Number(GAME.seedMask);
  masks[0] = (masks[0] | mix) >>> 0;
  return masks;
}
function sampleTicksFor(run) {
  const s = new Set([0, run.ticks - 1]);
  if (run.sampleEvery > 0) for (let t = 0; t < run.ticks; t += run.sampleEvery) s.add(t);
  if (Array.isArray(run.samples)) for (const t of run.samples) if (t >= 0 && t < run.ticks) s.add(t);
  return [...s].sort((a, b) => a - b);
}
function relToRepo(p) {
  const rel = path.relative(ROOT, p);
  if (!rel.startsWith("..") && !path.isAbsolute(rel)) return rel.split(path.sep).join("/");
  return null;
}
function urlEncodePath(rel) { return rel.split("/").map(encodeURIComponent).join("/"); }

// Run selection
const LIST = process.argv.includes("--list");
const ONLY = arg("runs", "");
const SMOKE = process.argv.includes("--smoke");
if (LIST) { for (const r of RUNS) console.log(r.id, "seed=" + r.seed, "ticks=" + r.ticks); process.exit(0); }
let selected = RUNS;
if (SMOKE) selected = RUNS.filter((r) => r.smoke);
if (ONLY) {
  const want = new Set(ONLY.split(",").map((x) => x.trim()).filter(Boolean));
  selected = RUNS.filter((r) => want.has(r.id));
  if (!selected.length) { console.error("turbo_diff_fuzz: no run matches --runs " + ONLY); process.exit(2); }
}
if (!selected.length) { console.error("turbo_diff_fuzz: no runs selected"); process.exit(2); }
function clockDts(run) {
  const c = run.clock || {};
  if (Array.isArray(c.pattern) && c.pattern.length) return c.pattern;
  return [c.dtMs == null ? 1000 / 60 : c.dtMs];
}
function clockTimestamps(run) {
  const dts = clockDts(run);
  const origin = Number(run.clock && run.clock.originMs != null ? run.clock.originMs : 0);
  let acc = origin;
  const out = new Array(run.ticks);
  for (let t = 0; t < run.ticks; t++) { acc += dts[t % dts.length]; out[t] = acc; }
  return out;
}
for (const run of selected) {
  const c = run.clock || {};
  const origin = Number(c.originMs != null ? c.originMs : 0);
  if (!Number.isFinite(origin)) {
    console.error(`turbo_diff_fuzz: run ${run.id} has a non-finite clock origin ${c.originMs}`);
    process.exit(2);
  }
  if (Math.fround(origin) !== origin) {
    console.error(`turbo_diff_fuzz: run ${run.id} clock origin ${origin} is not exactly representable in f32 (the compiled cart reads its initial performance.now() via an f32 builtin; choose an f32-exact origin)`);
    process.exit(2);
  }
  for (const dt of clockDts(run)) {
    if (!Number.isFinite(dt) || dt <= 0) {
      console.error(`turbo_diff_fuzz: run ${run.id} has a bad clock dt ${dt}`);
      process.exit(2);
    }
  }
}

// ---------------------------------------------------------------- source / cart pins
for (const [label, p] of [["source", SRC_PATH], ["cart", CART_PATH], ["wasm", WASM_PATH]]) {
  if (!fs.existsSync(p)) { console.error(`turbo_diff_fuzz: missing ${label} ${p}`); process.exit(2); }
}
const shaBefore = sha256(SRC_PATH);
if (GAME.source.id === "turbo_rush" && GAME.source === "demo/turbo_rush/turbo_rush_source.html" && shaBefore !== SOURCE_SHA) {
  console.error(`turbo_diff_fuzz: source sha256 ${shaBefore} != pinned ${SOURCE_SHA}`);
  process.exit(2);
}
const cartDiskBytes = fs.readFileSync(CART_PATH);
const cartDiskSha = sha256Buf(cartDiskBytes);
const wasmSha = sha256(WASM_PATH);
fs.mkdirSync(OUT, { recursive: true });

// ---------------------------------------------------------------- sabotage (cart byte)
let cartServedBytes = null, cartServedSha = null, cartServedHits = 0;
if (SAB === "cart_byte") {
  cartServedBytes = Buffer.from(cartDiskBytes);
  const old = cartServedBytes[0];
  cartServedBytes[0] = old ^ 0xff;
  cartServedSha = sha256Buf(cartServedBytes);
  if (cartServedSha === cartDiskSha) { console.error("turbo_diff_fuzz: cart byte sabotage did not change bytes"); process.exit(2); }
  console.log(`DIFF FUZZ SABOTAGE landed: served cart byte @0 0x${old.toString(16).padStart(2, "0")} -> 0x${cartServedBytes[0].toString(16).padStart(2, "0")} (disk sha256=${cartDiskSha.slice(0, 16)} served sha256=${cartServedSha.slice(0, 16)})`);
}

// ---------------------------------------------------------------- read-only HTTP server
const server = http.createServer((req, res) => {
  const u = decodeURIComponent(new URL(req.url, "http://x").pathname);
  if (u === "/favicon.ico") { res.writeHead(204); res.end(); return; }
  if (u.startsWith("/extcart/")) {
    if (SAB === "cart_byte") {
      cartServedHits++;
      res.writeHead(200, { "content-type": "application/octet-stream" });
      res.end(cartServedBytes);
      return;
    }
    res.writeHead(200, { "content-type": "application/octet-stream" });
    res.end(cartDiskBytes);
    return;
  }
  if (!u.startsWith("/repo/")) { res.writeHead(404); res.end("not found"); return; }
  const rel = u.slice("/repo/".length);
  const file = path.resolve(ROOT, rel);
  if (!file.startsWith(ROOT + path.sep)) { res.writeHead(403); res.end("no"); return; }
  if (SAB === "cart_byte" && file === CART_PATH) {
    cartServedHits++;
    res.writeHead(200, { "content-type": "application/octet-stream" });
    res.end(cartServedBytes);
    return;
  }
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); res.end("not found"); return; }
    const ext = path.extname(file);
    const mime = ext === ".html" ? "text/html; charset=utf-8"
      : ext === ".js" ? "text/javascript; charset=utf-8"
      : ext === ".wasm" ? "application/wasm"
      : ext === ".json" ? "application/json"
      : "application/octet-stream";
    res.writeHead(200, { "content-type": mime });
    res.end(data);
  });
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const BASE = `http://127.0.0.1:${server.address().port}`;

const cartRel = relToRepo(CART_PATH);
const cartUrl = cartRel ? urlEncodePath(path.posix.relative("web", cartRel)) : `/extcart/${encodeURIComponent(path.basename(CART_PATH))}`;
const wasmRel = relToRepo(WASM_PATH);
const wasmUrl = wasmRel ? urlEncodePath(path.posix.relative("web", wasmRel)) : null;
if (!wasmUrl) { console.error("turbo_diff_fuzz: wasm must live inside the repo"); process.exit(2); }
const HOST_URL = `${BASE}/repo/${urlEncodePath(GAME.host)}?compare=1&gl=real&cart=${cartUrl}&wasm=${wasmUrl}`;
const ORIG_URL = `${BASE}/repo/${urlEncodePath(GAME.source)}`;

// ---------------------------------------------------------------- E1 test-clock + xorshift32 shim
// Injected before the original page's own script (page.addInitScript). Served
// HTML bytes are never changed. Adds preserveDrawingBuffer (same wrapper the
// compare page uses) so the canvas can be read back immediately after a tick.
function installShim({ seedName, originMs }) {
  // Real monotonic clock for the fuzzer's own --timing probe (performance.now
  // itself is replaced by the deterministic test clock below).
  const __realNow = performance.now.bind(performance);
  window.__REAL_NOW__ = () => __realNow();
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
  // Test clock: performance.now() returns the run's origin at script start,
  // then each tick receives the exact f64 timestamp the harness computed
  // (origin + running sum of dt pattern). Both sides get the same number.
  let acc = Number(originMs) || 0, tick = 0;
  performance.now = function () { return acc; };
  const rafQ = new Map(); let rafId = 1;
  window.requestAnimationFrame = function (cb) { const id = rafId++; rafQ.set(id, cb); return id; };
  window.cancelAnimationFrame = function (id) { rafQ.delete(id); };
  const evTimers = []; let timerId = 1;
  window.setTimeout = function (cb, ms) {
    const ticks = Math.ceil(Math.max(0, Number(ms) || 0) * 60 / 1000);
    evTimers.push({ id: timerId, cb, due: tick + ticks, done: false });
    return timerId++;
  };
  window.clearTimeout = function (id) { for (const t of evTimers) if (t.id === id) t.done = true; };
  const KEY = ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", " ", "w", "a", "b", "Enter", "Escape"];
  // Pointer Events / DOM click channel (only channels the original listens to).
  window.__ORIG_POINTER__ = function (ev) {
    const type = String((ev && ev.type) || "");
    const init = {
      pointerId: (Number(ev && ev.pointerId) | 0) || 1,
      clientX: Number((ev && ev.x) || 0), clientY: Number((ev && ev.y) || 0),
      pointerType: String((ev && ev.pointerType) || "mouse"), bubbles: true, cancelable: true, isPrimary: true,
    };
    let pe;
    try { pe = new PointerEvent(type, init); }
    catch (_) { pe = new Event(type, { bubbles: true, cancelable: true }); Object.assign(pe, init); }
    if (type === "pointerup" || type === "pointercancel") {
      const canvas = document.getElementById("c") || window;
      canvas.dispatchEvent(pe);
      return true;
    }
    const target = document.getElementById((ev && ev.target) || "c");
    if (!target) return false;
    target.dispatchEvent(pe);
    return true;
  };
  window.__ORIG_CLICK__ = function (id) {
    const el = document.getElementById(String(id || ""));
    if (!el) return false;
    el.click();
    return true;
  };
  window.__ORIG_STEP__ = function (mask, nowMs, events) {
    tick++;
    if (nowMs !== undefined && nowMs !== null) acc = Number(nowMs);
    else acc += 1000 / 60;
    const now = acc;
    const evs = events || {};
    for (const pe of (evs.pointer || [])) {
      if (!window.__ORIG_POINTER__(pe)) throw new Error("original pointer target missing: " + JSON.stringify(pe));
    }
    for (const cl of (evs.clicks || [])) {
      if (!window.__ORIG_CLICK__(cl.id)) throw new Error("original click target missing: " + cl.id);
    }
    const cur = mask >>> 0, diff = (cur ^ window.__ORIG_PREV_IN__) >>> 0;
    window.__ORIG_PREV_IN__ = cur;
    for (let bit = 0; bit < 10; bit++) {
      if (!(diff & (1 << bit))) continue;
      const down = (cur & (1 << bit)) !== 0;
      window.dispatchEvent(new KeyboardEvent(down ? "keydown" : "keyup", { key: KEY[bit], bubbles: true, cancelable: true }));
    }
    const cbs = []; for (const cb of rafQ.values()) cbs.push(cb); rafQ.clear();
    for (const cb of cbs) {
      try { cb(now); } catch (e) { window.__ORIG_ERRORS__.push(String(e && e.stack || e)); }
    }
    for (;;) {
      let hit = null;
      for (const t of evTimers) if (!t.done && t.due <= tick) { hit = t; break; }
      if (!hit) break;
      hit.done = true;
      try { hit.cb(); } catch (e) { window.__ORIG_ERRORS__.push(String(e && e.stack || e)); }
    }
    return tick;
  };
  // Keep the WebGL drawing buffer readable right after a step.
  const _gc = HTMLCanvasElement.prototype.getContext;
  HTMLCanvasElement.prototype.getContext = function (type, attrs) {
    if (type === "webgl" || type === "experimental-webgl" || type === "webgl2") {
      attrs = Object.assign({}, attrs || {}, { preserveDrawingBuffer: true });
    }
    return _gc.call(this, type, attrs);
  };
  try { window.AudioContext = undefined; window.webkitAudioContext = undefined; } catch (_) {}
  const store = new Map();
  if (seedName) store.set("tr_name", seedName);
  const fake = {
    getItem: (k) => store.has(k) ? store.get(k) : null,
    setItem: (k, v) => store.set(String(k), String(v)),
    removeItem: (k) => store.delete(String(k)),
    clear: () => store.clear(),
    key: (i) => Array.from(store.keys())[i] || null,
    get length() { return store.size; },
  };
  try { Object.defineProperty(window, "localStorage", { value: fake, configurable: true }); } catch (_) {}
  window.__ORIG_STORE__ = store;
}

// ---------------------------------------------------------------- pixel snapshot (in-page)
// Canvas readback (512x384) on both sides with the same regions/predicates as
// scripts/turbo_browser_oracle.mjs PIX + bodyFull for the canvas-rendered rows
// (8-13). Both canvases are read after the tick with preserveDrawingBuffer so
// the comparison sees the exact frame each side drew. Overlay pixels (quiz
// panel, wrecked card, HUD chips) are not part of the canvas on the cart
// compare host; they are covered by DOM text/class checks instead.
const PIX_SRC = `(function () {
  const W = 512, H = 384;
  const cv = document.getElementById(window.__CANVAS_ID__);
  if (!cv) return { error: "canvas #" + window.__CANVAS_ID__ + " missing" };
  const g2d = document.createElement("canvas"); g2d.width = cv.width; g2d.height = cv.height;
  const g = g2d.getContext("2d"); g.drawImage(cv, 0, 0);
  const d = g.getImageData(0, 0, cv.width, cv.height).data;
  const scaleX = cv.width / W, scaleY = cv.height / H;
  const cw = cv.width;
  // Precomputed pixel maps replace the old per-pixel helper (which allocated a
  // 3-element array for every read, about 1.5M arrays per snapshot). Values are
  // computed with the same floor/min mapping and in the same scan order.
  const xmap = new Int32Array(W), ymap = new Int32Array(H);
  for (let x = 0; x < W; x++) xmap[x] = Math.min(cw - 1, Math.floor((x + 0.5) * scaleX)) * 4;
  for (let y = 0; y < H; y++) ymap[y] = Math.min(cv.height - 1, Math.floor((y + 0.5) * scaleY)) * cw * 4;
  function cnt(x0, x1, y0, y1, pred) {
    let n = 0;
    for (let y = y0; y < y1; y++) {
      const row = ymap[y];
      for (let x = x0; x < x1; x++) {
        const i = row + xmap[x];
        if (pred(d[i], d[i + 1], d[i + 2])) n++;
      }
    }
    return n;
  }
  const near = (r0, g0, b0, tr, tg, tb) => (r, g, b) => Math.abs(r - r0) <= tr && Math.abs(g - g0) <= tg && Math.abs(b - b0) <= tb;
  const body = { n: 0, x0: W, x1: -1, y0: H, y1: -1 };
  const rowCnt = new Array(H).fill(0), rowMin = new Array(H).fill(W), rowMax = new Array(H).fill(-1);
  for (let y = 0; y < H; y++) {
    const row = ymap[y];
    for (let x = 0; x < W; x++) {
      const i = row + xmap[x], r = d[i], g3 = d[i + 1], b = d[i + 2];
      if (r > 100 && g3 < 80 && b < 75 && r - g3 > 40) {
        body.n++; rowCnt[y]++;
        if (x < rowMin[y]) rowMin[y] = x;
        if (x > rowMax[y]) rowMax[y] = x;
      }
    }
  }
  // Row-filtered bbox: ignore rows with < 5 body pixels (isolated specks from
  // coins/traffic far from the car) so one stray pixel cannot stretch the bbox.
  for (let y = 0; y < H; y++) if (rowCnt[y] >= 5) {
    if (y < body.y0) body.y0 = y; if (y > body.y1) body.y1 = y;
    if (rowMin[y] < body.x0) body.x0 = rowMin[y];
    if (rowMax[y] > body.x1) body.x1 = rowMax[y];
  }
  if (body.y1 < 0) { body.x0 = 0; body.y0 = 0; body.x1 = -1; body.y1 = -1; }
  // Coarse full-canvas fingerprint: 16x12 block mean RGB. Clean GPU raster
  // differences in a few pixels move a 32x32 block mean by < 0.05; a seed or
  // scenery change moves many blocks by several units.
  const BX = 16, BY = 12, blocks = new Array(BX * BY * 3);
  for (let by = 0; by < BY; by++) for (let bx = 0; bx < BX; bx++) {
    let sr = 0, sg = 0, sb = 0, n = 0;
    const x0 = Math.floor(bx * W / BX), x1 = Math.floor((bx + 1) * W / BX);
    const y0 = Math.floor(by * H / BY), y1 = Math.floor((by + 1) * H / BY);
    for (let y = y0; y < y1; y++) {
      const row = ymap[y];
      for (let x = x0; x < x1; x++) {
        const i = row + xmap[x]; sr += d[i]; sg += d[i + 1]; sb += d[i + 2]; n++;
      }
    }
    const k = (by * BX + bx) * 3;
    blocks[k] = Math.round(sr / n * 100) / 100;
    blocks[k + 1] = Math.round(sg / n * 100) / 100;
    blocks[k + 2] = Math.round(sb / n * 100) / 100;
  }
  return {
    blocks,
    collisionRed: cnt(140, 340, 170, 250, (r, g3, b) => r > 200 && g3 < 100 && b < 100),
    rampOrange: cnt(140, 372, 140, 330, near(237, 148, 26, 18, 16, 18)),
    magnetRed: cnt(170, 240, 145, 230, (r, g3, b) => r >= 100 && r <= 215 && g3 <= 55 && b <= 65 && r - g3 > 80),
    trafficYellow: cnt(220, 340, 190, 255, (r, g3, b) => r >= 150 && g3 >= 110 && b <= 110 && g3 - b >= 60 && r - g3 >= 25),
    coinTrail: cnt(140, 372, 150, 320, near(253, 207, 62, 10, 10, 10)),
    playerBody: cnt(180, 305, 255, 340, (r, g3, b) => r > 100 && g3 < 80 && b < 75 && r - g3 > 40),
    body,
  };
})()`;

// ---------------------------------------------------------------- page step + snapshot helpers
// Evaluated inside the respective page. Both read the DOM text ids passed in
// `ids`, return the same keys, and compute their own raw state hash.
function origBatchAndSnap({ masks, nowMsList, eventsList, snap, ids, pixSrc, timing }) {
  const t0 = timing ? window.__REAL_NOW__() : 0;
  let stepMs = 0;
  for (let i = 0; i < masks.length; i++) {
    const ts = timing ? window.__REAL_NOW__() : 0;
    try {
      window.__ORIG_STEP__(masks[i], nowMsList[i], eventsList[i]);
    } catch (e) {
      return { __error: String(e && e.message || e), __errorIndex: i };
    }
    if (timing) stepMs += window.__REAL_NOW__() - ts;
  }
  if (!snap) {
    if (timing) return { __nosnap: true, __inMs: window.__REAL_NOW__() - t0, __stepMs: stepMs };
    return null;
  }
  const td0 = timing ? window.__REAL_NOW__() : 0;
  const text = (id) => {
    const e = document.getElementById(id);
    return e ? String(e.textContent || "").trim() : null;
  };
  const dom = {};
  for (const id of ids) dom[id] = text(id);
  const hs = Array.from(document.querySelectorAll("#hearts .heart"));
  dom.heartsAlive = hs.filter((e) => !/(^|\s)lost(\s|$)/.test(e.className || "")).length;
  dom.heartsLost = hs.filter((e) => /(^|\s)lost(\s|$)/.test(e.className || "")).length;
  const raw = {
    state: typeof state !== "undefined" ? state : null,
    time: typeof time !== "undefined" ? time : null,
    speed: typeof speed !== "undefined" ? speed : null,
    dist: typeof dist !== "undefined" ? dist : null,
    score: typeof score !== "undefined" ? score : null,
    coinsGot: typeof coinsGot !== "undefined" ? coinsGot : null,
    hearts: typeof hearts !== "undefined" ? hearts : null,
    boost: typeof boost !== "undefined" ? boost : null,
    boosting: typeof boosting !== "undefined" ? boosting : null,
    px: typeof px !== "undefined" ? px : null,
    steer: typeof steer !== "undefined" ? steer : null,
    playerY: typeof playerY !== "undefined" ? playerY : null,
    playerVY: typeof playerVY !== "undefined" ? playerVY : null,
    invuln: typeof invuln !== "undefined" ? invuln : null,
    shake: typeof shake !== "undefined" ? shake : null,
    combo: typeof combo !== "undefined" ? combo : null,
    topSpeed: typeof topSpeed !== "undefined" ? topSpeed : null,
    bestChain: typeof bestChain !== "undefined" ? bestChain : null,
    flips: typeof flips !== "undefined" ? flips : null,
    traffic: typeof traffic !== "undefined" ? traffic.length : null,
    coinEnts: typeof coins !== "undefined" ? coins.length : null,
    ramps: typeof ramps !== "undefined" ? ramps.length : null,
    magnets: typeof magnets !== "undefined" ? magnets.length : null,
    parts: typeof partCount !== "undefined" ? partCount : null,
  };
  const bytes = new TextEncoder().encode(JSON.stringify(raw));
  let h = 0xcbf29ce484222325n;
  for (let i = 0; i < bytes.length; i++) { h ^= BigInt(bytes[i]); h = (h * 0x100000001b3n) & 0xffffffffffffffffn; }
  const rawStateHash = h.toString(16).toUpperCase().padStart(16, "0");
  let pixels = null;
  if (pixSrc) { window.__CANVAS_ID__ = "c"; pixels = eval(pixSrc); }
  const res = {
    dom,
    rawStateHash,
    rawState: { state: raw.state, time: raw.time, speed: raw.speed, score: raw.score, coinsGot: raw.coinsGot, hearts: raw.hearts },
    pixels,
    errors: (window.__ORIG_ERRORS__ || []).slice(),
  };
  if (timing) {
    res.__inMs = window.__REAL_NOW__() - t0;
    res.__stepMs = stepMs; res.__snapMs = res.__inMs - stepMs;
  }
  return res;
}
function cartBatchAndSnap({ masks, nowMsList, eventsList, snap, ids, pixSrc, timing }) {
  const t0 = timing ? window.__REAL_NOW__() : 0;
  const c = window.__JS_COMPARE__;
  let stepMs = 0, frameMs = 0, glMs = 0, nonGlMs = 0, glCalls = 0, hudDrawMs = 0, readMs = 0;
  for (let i = 0; i < masks.length; i++) {
    const evs = eventsList[i] || {};
    try {
      for (const pe of (evs.pointer || [])) {
        const rc = c.pointer(pe);
        if (rc !== 1) throw new Error("cart pointer event not dispatched: " + JSON.stringify(pe) + " rc=" + rc);
      }
      for (const cl of (evs.clicks || [])) {
        const rc = c.click(cl.id);
        if (rc !== 1) throw new Error("cart click not dispatched: " + cl.id + " rc=" + rc);
      }
      const ts = timing ? window.__REAL_NOW__() : 0;
      c.step(masks[i] >>> 0, nowMsList[i]);
      if (timing) {
        stepMs += window.__REAL_NOW__() - ts;
        const info = window.__JS_STEP_TIMING__;
        if (info) {
          frameMs += info.frameMs || 0; glMs += info.glMs || 0; nonGlMs += info.nonGlMs || 0;
          glCalls += info.glCalls || 0; hudDrawMs += info.hudDrawMs || 0; readMs += info.readMs || 0;
        }
      }
    } catch (e) {
      return { __error: String(e && e.message || e), __errorIndex: i };
    }
  }
  if (!snap) {
    if (timing) return { __nosnap: true, __inMs: window.__REAL_NOW__() - t0, __stepMs: stepMs, __step: { frameMs, glMs, nonGlMs, glCalls, hudDrawMs, readMs } };
    return null;
  }
  const text = (id) => {
    const v = c.domText(id);
    return v == null ? null : String(v).trim();
  };
  const dom = {};
  const td0 = timing ? window.__REAL_NOW__() : 0;
  for (const id of ids) dom[id] = text(id);
  const td1 = timing ? window.__REAL_NOW__() : 0;
  const alive = c.domClassCount("heart", "lost");
  const td2 = timing ? window.__REAL_NOW__() : 0;
  dom.heartsAlive = alive;
  dom.heartsLost = 3 - alive;
  const st = c.read();
  const td3 = timing ? window.__REAL_NOW__() : 0;
  let pixels = null;
  if (pixSrc) { window.__CANVAS_ID__ = "screen"; pixels = eval(pixSrc); }
  const res = {
    dom,
    rawStateHash: st.stateHash,
    rawState: { frame: st.frame, stateHash: st.stateHash },
    pixels,
    errors: [],
  };
  if (timing) {
    res.__inMs = td3 - t0; res.__stepMs = stepMs;
    res.__domMs = td1 - td0; res.__classMs = td2 - td1; res.__snapReadMs = td3 - td2;
    res.__step = { frameMs, glMs, nonGlMs, glCalls, hudDrawMs, readMs };
  }
  return res;
}

function canonicalState(dom, tick) {
  const s = { tick };
  for (const id of GAME.domIds) s[id] = dom[id];
  s.heartsAlive = dom.heartsAlive;
  return s;
}
function pixelBool(chk, v) { return chk.kind === "ge" ? v >= chk.threshold : v < chk.threshold; }
function bboxAgrees(a, b, tol = 2) {
  // Ignore stray pixels (< 50): the tracked car body is thousands of pixels.
  // This avoids a 1-pixel raster residue far from the car on sparse frames.
  const ea = !a || a.n < 50 || a.x1 < a.x0;
  const eb = !b || b.n < 50 || b.x1 < b.x0;
  if (ea || eb) return ea === eb;
  return Math.abs(a.x0 - b.x0) <= tol && Math.abs(a.x1 - b.x1) <= tol &&
    Math.abs(a.y0 - b.y0) <= tol && Math.abs(a.y1 - b.y1) <= tol;
}
function inputSummary(run) {
  return {
    seed: run.seed,
    clock: run.clock,
    ticks: run.ticks,
    sampleEvery: run.sampleEvery,
    samples: run.samples || null,
    inputs: (run.inputs || []).map((s) => ({ from: s.from, to: s.to == null ? s.from + 1 : s.to, keys: s.keys })),
    pointer: run.pointer || null,
    clicks: run.clicks || null,
  };
}
function eventsForTick(run, t) {
  return {
    pointer: (run.pointer || []).filter((e) => e.tick === t).map((e) => Object.assign({}, e)),
    clicks: (run.clicks || []).filter((e) => e.tick === t).map((e) => Object.assign({}, e)),
  };
}

// ---------------------------------------------------------------- browser
// Two browser processes so the original page and the cart run on separate
// renderer cores (this 2-core machine overlaps the two sides per tick).
const CHROME_ARGS = ["--no-sandbox", "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--disable-dev-shm-usage"];
const browserOrig = await chromium.launch({ args: CHROME_ARGS });
const browserCart = await chromium.launch({ args: CHROME_ARGS });
// Reuse the cart page/context per clock origin: page load and wasm instantiation
// are a measured boot hotspot. Each run still calls reset() to start from a
// fresh lila_init state; a fresh page is already freshly initialised by boot.
const cartPagePool = new Map();
let activeCartPageErrors = [];

async function saveMismatch(run, info) {
  const rec = {
    tool: "turbo_diff_fuzz",
    generatedAt: new Date().toISOString(),
    runId: run.id,
    seed: run.seed,
    clock: run.clock,
    inputScript: inputSummary(run),
    tick: info.tick,
    failedCheck: info.check,
    detail: info.detail,
    original: info.original || null,
    cartResult: info.cart || null,
    failures: info.failures || [],
    files: {
      originalScreenshot: `mismatch_${run.id}_original.png`,
      cartScreenshot: `mismatch_${run.id}_cart.png`,
      json: `mismatch_${run.id}.json`,
    },
    sourceFile: { path: GAME.source, sha256Before: shaBefore, sha256After: sha256(SRC_PATH), pinned: GAME.sourceSha },
    cartFile: { path: GAME.cart, sha256: cartDiskSha, servedSha256: cartServedSha || cartDiskSha },
    wasmFile: { path: GAME.wasm, sha256: wasmSha },
    sabotage: SAB || null,
  };
  fs.writeFileSync(path.join(OUT, `mismatch_${run.id}.json`), JSON.stringify(rec, null, 1));
  try { if (info.origPage) await info.origPage.screenshot({ path: path.join(OUT, `mismatch_${run.id}_original.png`), timeout: 15000 }); } catch (_) {}
  try { if (info.cartPage) await info.cartPage.screenshot({ path: path.join(OUT, `mismatch_${run.id}_cart.png`), timeout: 15000 }); } catch (_) {}
  return rec;
}

let totalChecks = 0, totalTicks = 0, totalSamples = 0, totalMismatches = 0;
const runSummaries = [];
const e9 = {
  state: { checks: 0, mismatches: 0, firstTick: null, detail: "canonical state hash (existing E5 oracle)" },
  visual: { checks: 0, mismatches: 0, firstTick: null, detail: "existing pixel predicates + body bbox tol=2px + block mean RGB maxDelta<=1.0" },
  ui_text: { checks: 0, mismatches: 0, firstTick: null, detail: "existing DOM text fields (ordered JSON equality)" },
  other: { checks: 0, mismatches: 0, firstTick: null, detail: "page errors / boot checks" },
  audio: { checks: 0, mismatches: 0, firstTick: null, detail: "unavailable: Turbo Rush browser hosts emit no audio" },
};
function e9RecordMismatch(check, tick) {
  if (!E9) return;
  const ch = e9ChannelFor(check);
  e9[ch].mismatches++;
  if (e9[ch].firstTick == null) e9[ch].firstTick = tick;
}
const wallStart = Date.now();

for (const run of selected) {
  const runStart = Date.now();
  const runStartPerf = performance.now();
  const timing = { orig: newSideTiming(), cart: newSideTiming(), stepWallMs: 0, pixelWallMs: 0, jsCompareMs: 0, screenshotJsonMs: 0, runStartPerf };
  const trueOrigin = Number(run.clock && run.clock.originMs != null ? run.clock.originMs : 0);
  let cartOrigin = trueOrigin;
  if (SAB === "cart_clock_origin" && run.id === SAB_TARGET.cart_clock_origin) {
    cartOrigin = trueOrigin + 4;
    if (cartOrigin === trueOrigin || Math.fround(cartOrigin) !== cartOrigin) {
      console.error(`turbo_diff_fuzz: cart_clock_origin sabotage cannot perturb origin ${trueOrigin} by +4 ms within f32`);
      process.exit(2);
    }
    console.log(`DIFF FUZZ SABOTAGE landed: run=${run.id} cart clock origin ${trueOrigin} -> ${cartOrigin} ms (original keeps ${trueOrigin})`);
  }
  const timestamps = clockTimestamps(run);
  const masks = buildMasks(run);
  const samples = sampleTicksFor(run);
  const sampleSet = new Set(samples);
  const word0 = masks[0] >>> 0;
  const expectedCart = GAME.cart;
  let checks = 0, sampled = 0, ticksRun = 0;
  const tOrigCtx0 = performance.now();
  const origCtx = await browserOrig.newContext({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
  const origPage = await origCtx.newPage();
  const origPreNavMs = performance.now() - tOrigCtx0;
  const cartKey = String(cartOrigin);
  const cartFresh = !cartPagePool.has(cartKey);
  let cartPreNavMs = 0;
  if (cartFresh) {
    const tCartCtx0 = performance.now();
    const cartCtx = await browserCart.newContext({ viewport: { width: W, height: H }, deviceScaleFactor: 1 });
    const cartPage = await cartCtx.newPage();
    cartPreNavMs = performance.now() - tCartCtx0;
    cartPage.on("pageerror", (e) => activeCartPageErrors.push("cart:" + String(e).slice(0, 200)));
    cartPagePool.set(cartKey, { ctx: cartCtx, page: cartPage });
  }
  const { page: cartPage } = cartPagePool.get(cartKey);
  const pageErrors = [];
  activeCartPageErrors = pageErrors;
  origPage.on("pageerror", (e) => pageErrors.push("original:" + String(e).slice(0, 200)));
  let stop = false;
  try {
    const tOrigNav0 = performance.now();
    const tOrigInit0 = performance.now();
    await origPage.addInitScript(installShim, { seedName: SEED_NAME, originMs: trueOrigin });
    const tOrigGoto0 = performance.now();
    await origPage.goto(ORIG_URL, { waitUntil: "load", timeout: 60000 });
    await origPage.addStyleTag({ content: "*,*::before,*::after{animation:none!important;transition:none!important}" });
    await origPage.evaluate((w) => { window.__ORIG_RESET_RNG__(w); window.__ORIG_PREV_IN__ = 0; }, word0);
    timing.orig.bootMs = origPreNavMs + (performance.now() - tOrigNav0);

    timing.bootDetail = { origCtxMs: origPreNavMs, origNavMs: performance.now() - tOrigInit0,
      cartCtxMs: cartPreNavMs, cartInitMs: 0, cartGotoMs: 0, cartWaitMs: 0, cartBootEvalMs: 0, cartResetMs: 0 };
    const tCartNav0 = performance.now();
    let boot;
    if (cartFresh) {
      await cartPage.addInitScript(({ originMs, timing }) => { window.__REAL_NOW__ = performance.now.bind(performance); window.__JS_CLOCK_ORIGIN__ = originMs; window.__JS_TIMING__ = timing; }, { originMs: cartOrigin, timing: TIMING });
      const tCartGoto0 = performance.now();
      timing.bootDetail.cartInitMs = tCartGoto0 - tCartNav0;
      await cartPage.goto(HOST_URL, { waitUntil: "load", timeout: 60000 });
      const tCartGoto1 = performance.now();
      await cartPage.waitForFunction(() => (window.__JS_COMPARE__ && window.__JS_COMPARE__.ready === true) ||
        (document.getElementById("banner") && document.getElementById("banner").textContent.trim().length > 0), null, { timeout: 30000 }).catch(() => {});
      const tCartWait1 = performance.now();
      const b = await cartPage.evaluate(() => ({
        ready: !!(window.__JS_COMPARE__ && window.__JS_COMPARE__.ready === true),
        banner: ((document.getElementById("banner") || {}).textContent || "").trim(),
        status: ((document.getElementById("status") || {}).textContent || "").trim(),
        host: window.__JS_HOST__ || null,
      }));
      const tCartBoot1 = performance.now();
      timing.bootDetail.cartGotoMs = tCartGoto1 - tCartGoto0; timing.bootDetail.cartWaitMs = tCartWait1 - tCartGoto1; timing.bootDetail.cartBootEvalMs = tCartBoot1 - tCartWait1;
      boot = b;
    } else {
      boot = await cartPage.evaluate(() => ({
        ready: !!(window.__JS_COMPARE__ && window.__JS_COMPARE__.ready === true),
        banner: ((document.getElementById("banner") || {}).textContent || "").trim(),
        status: ((document.getElementById("status") || {}).textContent || "").trim(),
        host: window.__JS_HOST__ || null,
      }));
      timing.bootDetail.cartBootEvalMs = performance.now() - tCartNav0;
    }
    if (!boot.ready) {
      totalMismatches++;
      if (E9) e9RecordMismatch("cart_boot", 0);
      const info = {
        tick: 0, check: "cart_boot",
        detail: `cart did not boot: banner=${JSON.stringify(boot.banner)} status=${JSON.stringify(boot.status)} pageErrors=${JSON.stringify(pageErrors.slice(0, 3))}`,
        original: { note: "not compared (cart boot failed)", stateHash: null, rawStateHash: null },
        cart: { note: "cart boot failed", stateHash: null, rawStateHash: null, boot, pageErrors: pageErrors.slice(0, 5) },
        failures: [{ check: "cart_boot", detail: boot.banner || boot.status || "not ready" }],
        origPage, cartPage,
      };
      const tBootSave0 = performance.now();
      await saveMismatch(run, info);
      timing.screenshotJsonMs += performance.now() - tBootSave0;
      console.log(`DIFF FUZZ MISMATCH run=${run.id} seed=${run.seed} tick=0 check=cart_boot origStateHash=none cartStateHash=none origRawStateHash=none cartRawStateHash=none detail=${info.detail}`);
      console.log(`DIFF FUZZ MISMATCH inputScript=${JSON.stringify(inputSummary(run))}`);
      totalTicks += 0;
      stop = true;
      logRunTiming(run, timing, { ticks: 0, samples: 0, checks: 0 });
      runSummaries.push({ id: run.id, seed: run.seed, ticks: 0, samples: 0, checks: 0, mismatches: 1, wallMs: Date.now() - runStart, sabotage: SAB || null });
      break;
    }
    if (cartFresh) {
      // The fresh page boot already called lila_init with the right clock origin.
      timing.cart.bootMs = cartPreNavMs + (performance.now() - tCartNav0);
    } else {
      const tCartReset0 = performance.now();
      await cartPage.evaluate(() => window.__JS_COMPARE__.reset());
      timing.bootDetail.cartResetMs = performance.now() - tCartReset0;
      timing.cart.bootMs = timing.bootDetail.cartResetMs;
    }

    for (let t = 0; t < run.ticks; t++) {
      totalTicks++;
      ticksRun = t + 1;
      let origMask = masks[t] >>> 0;
      let cartMask = masks[t] >>> 0;
      if (SAB === "orig_input" && run.id === SAB_TARGET.orig_input && t === 0) {
        const before = origMask;
        origMask = (origMask | (1 << GAME.keyBits.escape)) >>> 0;
        if (origMask !== before && (cartMask & (1 << GAME.keyBits.escape)) === 0) {
          console.log(`DIFF FUZZ SABOTAGE landed: run=${run.id} tick=0 original-only input mask 0x${before.toString(16)} -> 0x${origMask.toString(16)} (cart keeps 0x${cartMask.toString(16)})`);
        }
      }
      if (SAB === "cart_input" && run.id === SAB_TARGET.cart_input && t === 0) {
        const before = cartMask;
        cartMask = (cartMask | (1 << GAME.keyBits.escape)) >>> 0;
        if (cartMask !== before && (origMask & (1 << GAME.keyBits.escape)) === 0) {
          console.log(`DIFF FUZZ SABOTAGE landed: run=${run.id} tick=0 cart-only input mask 0x${before.toString(16)} -> 0x${cartMask.toString(16)} (original keeps 0x${origMask.toString(16)})`);
        }
      }
      const nowMs = timestamps[t];
      const baseEvents = eventsForTick(run, t);
      let origEvents = baseEvents, cartEvents = baseEvents;
      if (SAB === "cart_pointer" && run.id === SAB_TARGET.cart_pointer && t === 1) {
        // Sticky (never released) left finger on the cart only, after startGame
        // has run (tick 0): the original has no pointer event at tick 1 and
        // steers right from tick 5, so the car positions diverge.
        const extra = { tick: 1, type: "pointerdown", target: "c", x: 60, y: 200, pointerId: 99, pointerType: "touch" };
        cartEvents = { pointer: [...baseEvents.pointer, extra], clicks: [...baseEvents.clicks] };
        console.log(`DIFF FUZZ SABOTAGE landed: run=${run.id} tick=1 cart-only sticky pointerdown target=c x=60 y=200 pointerId=99 pointerType=touch (original gets no pointer event at tick 1)`);
      }
      if (SAB === "cart_click" && run.id === SAB_TARGET.cart_click && t === 0) {
        const extra = { tick: 0, id: "pauseBtn" };
        cartEvents = { pointer: [...baseEvents.pointer], clicks: [...baseEvents.clicks, extra] };
        console.log(`DIFF FUZZ SABOTAGE landed: run=${run.id} tick=0 cart-only DOM click pauseBtn (original clicks at tick 0: ${baseEvents.clicks.map((e) => e.id).join("+") || "none"})`);
      }
      const doSnap = sampleSet.has(t);
      const origSnap = doSnap || (SAB === "orig_input" && run.id === SAB_TARGET.orig_input && t === 0);
      let o = null, c = null;
      const tStep0 = performance.now();
      try {
        if (TIMING) {
          const op = origPage.evaluate(origBatchAndSnap, { masks: [origMask], nowMsList: [nowMs], eventsList: [origEvents], snap: origSnap, ids: GAME.domIds, pixSrc: null, timing: true })
            .then((v) => ({ v, rt: performance.now() - tStep0 }));
          const cp = cartPage.evaluate(cartBatchAndSnap, { masks: [cartMask], nowMsList: [nowMs], eventsList: [cartEvents], snap: doSnap, ids: GAME.domIds, pixSrc: null, timing: true })
            .then((v) => ({ v, rt: performance.now() - tStep0 }));
          const [ro, rc] = await Promise.all([op, cp]);
          o = ro.v; c = rc.v;
          if (o && o.__error) { const err = new Error(o.__error); err.__tick = t + (o.__errorIndex || 0); throw err; }
          if (c && c.__error) { const err = new Error(c.__error); err.__tick = t + (c.__errorIndex || 0); throw err; }
          timing.orig.chunkCalls++; timing.cart.chunkCalls++;
          timing.orig.stepRtMs += ro.rt; timing.orig.stepInMs += (o && o.__inMs) || 0; timing.orig.stepCalls++;
          timing.cart.stepRtMs += rc.rt; timing.cart.stepInMs += (c && c.__inMs) || 0; timing.cart.stepCalls++;
          const sd = c && c.__step;
          if (sd) {
            timing.cart.frameMs += sd.frameMs || 0; timing.cart.glMs += sd.glMs || 0; timing.cart.nonGlMs += sd.nonGlMs || 0;
            timing.cart.glCalls += sd.glCalls || 0; timing.cart.hudDrawMs += sd.hudDrawMs || 0; timing.cart.readMs += sd.readMs || 0;
          }
          timing.cart.stepCallMs += (c && c.__stepMs) || 0;
          timing.cart.domMs += (c && c.__domMs) || 0; timing.cart.classMs += (c && c.__classMs) || 0; timing.cart.snapReadMs += (c && c.__snapReadMs) || 0;
        } else {
          [o, c] = await Promise.all([
            origPage.evaluate(origBatchAndSnap, { masks: [origMask], nowMsList: [nowMs], eventsList: [origEvents], snap: origSnap, ids: GAME.domIds, pixSrc: null }),
            cartPage.evaluate(cartBatchAndSnap, { masks: [cartMask], nowMsList: [nowMs], eventsList: [cartEvents], snap: doSnap, ids: GAME.domIds, pixSrc: null }),
          ]);
          if (o && o.__error) { const err = new Error(o.__error); err.__tick = t + (o.__errorIndex || 0); throw err; }
          if (c && c.__error) { const err = new Error(c.__error); err.__tick = t + (c.__errorIndex || 0); throw err; }
        }
        timing.stepWallMs += performance.now() - tStep0;
      } catch (e) {
        timing.stepWallMs += performance.now() - tStep0;
        const errTick = (e && e.__tick != null) ? e.__tick : t;
        totalMismatches++;
        const info = {
          tick: errTick, check: "page_evaluate",
          detail: String(e && e.message || e).slice(0, 400),
          original: { stateHash: null, rawStateHash: null }, cart: { stateHash: null, rawStateHash: null },
          failures: [{ check: "page_evaluate", detail: String(e && e.message || e).slice(0, 400) }],
          origPage, cartPage,
        };
        const tStepSave0 = performance.now();
        await saveMismatch(run, info);
        timing.screenshotJsonMs += performance.now() - tStepSave0;
        if (E9) e9RecordMismatch("page_evaluate", errTick);
        console.log(`DIFF FUZZ MISMATCH run=${run.id} seed=${run.seed} tick=${errTick} check=page_evaluate origStateHash=none cartStateHash=none origRawStateHash=none cartRawStateHash=none detail=${info.detail}`);
        console.log(`DIFF FUZZ MISMATCH inputScript=${JSON.stringify(inputSummary(run))}`);
        stop = true;
        break;
      }
      if (!doSnap) continue;
      // Pixel snapshots are read separately per side at the sampled ticks. They
      // are taken right after the step.
      let op = null, cp = null;
      const tp0 = performance.now();
      if (TIMING) {
        const fn = ({ src, canvasId }) => {
          const t0 = window.__REAL_NOW__();
          window.__CANVAS_ID__ = canvasId;
          const pix = eval(src);
          return { pix, inMs: window.__REAL_NOW__() - t0 };
        };
        const opp = origPage.evaluate(fn, { src: PIX_SRC, canvasId: "c" })
          .then((r) => ({ r, rt: performance.now() - tp0 }));
        const cpp = cartPage.evaluate(fn, { src: PIX_SRC, canvasId: "screen" })
          .then((r) => ({ r, rt: performance.now() - tp0 }));
        try {
          const [ro, rc] = await Promise.all([opp, cpp]);
          op = ro.r.pix; cp = rc.r.pix;
          timing.orig.pixInMs += ro.r.inMs; timing.orig.pixRtMs += ro.rt; timing.orig.pixCalls++;
          timing.cart.pixInMs += rc.r.inMs; timing.cart.pixRtMs += rc.rt; timing.cart.pixCalls++;
        } catch (e) {
          op = op || { error: String(e && e.message || e).slice(0, 200) };
          cp = cp || { error: String(e && e.message || e).slice(0, 200) };
        }
      } else {
        try {
          [op, cp] = await Promise.all([
            origPage.evaluate(({ src }) => { window.__CANVAS_ID__ = "c"; return eval(src); }, { src: PIX_SRC }),
            cartPage.evaluate(({ src }) => { window.__CANVAS_ID__ = "screen"; return eval(src); }, { src: PIX_SRC }),
          ]);
        } catch (e) {
          op = op || { error: String(e && e.message || e).slice(0, 200) };
          cp = cp || { error: String(e && e.message || e).slice(0, 200) };
        }
      }
      timing.pixelWallMs += performance.now() - tp0;
      sampled++;
      totalSamples++;
      const tCmp0 = performance.now();
      const failures = [];
      const origC = canonicalState(o.dom, t);
      const cartC = canonicalState(c.dom, c.rawState && typeof c.rawState.frame === "number" ? c.rawState.frame : -1);
      const origHash = fnv64(JSON.stringify(origC));
      const cartHash = fnv64(JSON.stringify(cartC));
      checks++;
      e9.state.checks++;
      if (origHash !== cartHash) {
        const fd = [];
        for (const k of Object.keys(origC)) if (JSON.stringify(origC[k]) !== JSON.stringify(cartC[k])) fd.push(`${k}: original=${JSON.stringify(origC[k])} cart=${JSON.stringify(cartC[k])}`);
        failures.push({ check: "state_hash", detail: `canonical state hashes differ (${fd.slice(0, 6).join("; ")})` });
      }
      const domKeys = [...GAME.domIds, "heartsAlive"];
      for (const k of domKeys) {
        checks++;
        e9.ui_text.checks++;
        if (JSON.stringify(o.dom[k]) !== JSON.stringify(c.dom[k])) {
          failures.push({ check: "dom." + k, detail: `original=${JSON.stringify(o.dom[k])} cart=${JSON.stringify(c.dom[k])}` });
        }
      }
      // Pixel region predicates (same thresholds as the 24-row oracle).
      if (op && !op.error && cp && !cp.error) {
        for (const chk of GAME.pixelChecks) {
          checks++;
          e9.visual.checks++;
          const a = pixelBool(chk, op[chk.name]);
          const b = pixelBool(chk, cp[chk.name]);
          if (a !== b) {
            failures.push({ check: "pixel." + chk.name, detail: `original=${op[chk.name]} (${a}) cart=${cp[chk.name]} (${b}) rule=${chk.kind} ${chk.threshold}` });
          }
        }
        checks++;
        e9.visual.checks++;
        if (!bboxAgrees(op.body, cp.body, 2)) {
          failures.push({ check: "pixel.playerBodyBbox", detail: `original=${JSON.stringify(op.body)} cart=${JSON.stringify(cp.body)} tolerance=2px` });
        }
        checks++;
        e9.visual.checks++;
        if (Array.isArray(op.blocks) && Array.isArray(cp.blocks) && op.blocks.length === cp.blocks.length) {
          let maxD = 0, over = 0;
          for (let i = 0; i < op.blocks.length; i++) {
            const dd = Math.abs(op.blocks[i] - cp.blocks[i]);
            if (dd > maxD) maxD = dd;
            if (dd > 1.0) over++;
          }
          if (maxD > 1.0) {
            failures.push({ check: "pixel.canvasBlocks", detail: `block mean RGB maxDelta=${maxD.toFixed(3)} overTolerance=${over}/${op.blocks.length} tolerance=1.0` });
          }
        } else {
          failures.push({ check: "pixel.canvasBlocks", detail: `missing block fingerprint original=${!!op.blocks} cart=${!!cp.blocks}` });
        }
      } else {
        checks++;
        e9.visual.checks++;
        failures.push({ check: "pixel_read", detail: `original=${JSON.stringify(op)} cart=${JSON.stringify(cp)}` });
      }
      // Runtime error channels.
      checks++;
      e9.other.checks++;
      const errs = [...(o.errors || []), ...pageErrors];
      if (errs.length) failures.push({ check: "page_errors", detail: errs.slice(0, 3).join(" | ") });
      timing.jsCompareMs += performance.now() - tCmp0;
      // Sabotage extras: orig_input should be caught; cart_seed too.
      if (failures.length) {
        const first = failures[0];
        totalMismatches++;
        for (const f of failures) e9RecordMismatch(f.check, t);
        const info = {
          tick: t, check: first.check, detail: first.detail, failures,
          original: {
            stateHash: origHash, rawStateHash: o.rawStateHash, dom: o.dom,
            rawState: o.rawState, pixels: op,
          },
          cart: {
            stateHash: cartHash, rawStateHash: c.rawStateHash, dom: c.dom,
            rawState: c.rawState, pixels: cp,
          },
          origPage, cartPage,
        };
        const tSave0 = performance.now();
        await saveMismatch(run, info);
        timing.screenshotJsonMs += performance.now() - tSave0;
        console.log(`DIFF FUZZ MISMATCH run=${run.id} seed=${run.seed} tick=${t} check=${first.check} origStateHash=${origHash} cartStateHash=${cartHash} origRawStateHash=${o.rawStateHash} cartRawStateHash=${c.rawStateHash} detail=${first.detail}`);
        console.log(`DIFF FUZZ MISMATCH inputScript=${JSON.stringify(inputSummary(run))} files=${path.join(OUT, `mismatch_${run.id}.json`)}`);
        stop = true;
        break;
      }
    }
  } finally {
    try { await origCtx.close(); } catch (_) {}
  }
  if (stop) {
    logRunTiming(run, timing, { ticks: ticksRun, samples: sampled, checks });
    runSummaries.push({ id: run.id, seed: run.seed, ticks: ticksRun, samples: sampled, checks, mismatches: 1, wallMs: Date.now() - runStart, sabotage: SAB || null });
    break;
  }
  totalChecks += checks;
  logRunTiming(run, timing, { ticks: run.ticks, samples: sampled, checks });
  const wallMs = Date.now() - runStart;
  runSummaries.push({ id: run.id, seed: run.seed, ticks: run.ticks, samples: sampled, checks, mismatches: 0, wallMs, clock: run.clock, inputScript: inputSummary(run) });
  console.log(`DIFF FUZZ run=${run.id} seed=${run.seed} ticks=${run.ticks} samples=${sampled} checks=${checks} mismatches=0 wallMs=${wallMs}`);
}

await browserOrig.close();
for (const e of cartPagePool.values()) { try { await e.ctx.close(); } catch (_) {} }
await browserCart.close();
server.close();
if (SAB === "cart_byte" && cartServedHits === 0) {
  console.error("turbo_diff_fuzz: cart byte sabotage was NOT served");
  process.exit(2);
}
const wallMs = Date.now() - wallStart;
const shaAfter = sha256(SRC_PATH);
const sourceOk = shaAfter === shaBefore && (GAME.source !== "demo/turbo_rush/turbo_rush_source.html" || shaAfter === SOURCE_SHA);

const summary = {
  tool: "turbo_diff_fuzz",
  generatedAt: new Date().toISOString(),
  game: GAME.id,
  source: { path: GAME.source, sha256Before: shaBefore, sha256After: shaAfter, pinned: GAME.sourceSha, unchanged: sourceOk },
  cart: { path: GAME.cart, sha256: cartDiskSha, servedSha256: cartServedSha || cartDiskSha, servedHits: cartServedHits },
  wasm: { path: GAME.wasm, sha256: wasmSha },
  runs: runSummaries,
  totals: {
    runs: runSummaries.length,
    ticks: totalTicks,
    samples: runSummaries.reduce((a, r) => a + r.samples, 0),
    checks: runSummaries.reduce((a, r) => a + r.checks, 0),
    mismatches: totalMismatches,
    wallMs,
    wallSec: +(wallMs / 1000).toFixed(3),
  },
  sabotage: SAB || null,
};
fs.writeFileSync(path.join(OUT, totalMismatches ? "mismatch_summary.json" : "summary.json"), JSON.stringify(summary, null, 1));

for (const r of runSummaries) {
  if (r.mismatches === 0) continue;
}
console.log(`DIFF FUZZ source=${GAME.source} sha256=${shaAfter} unchanged=${sourceOk} pinned=${GAME.sourceSha}`);
console.log(`DIFF FUZZ cart=${GAME.cart} sha256=${cartDiskSha} wasm=${GAME.wasm} sha256=${wasmSha}`);
console.log(`DIFF FUZZ summary: runs=${runSummaries.length} ticksPerRun=${runSummaries.map((r) => r.ticks).join(",")} totalTicks=${summary.totals.ticks} samples=${summary.totals.samples} checks=${summary.totals.checks} mismatches=${totalMismatches} wallTimeMs=${wallMs} wallTimeSec=${summary.totals.wallSec}`);
if (!sourceOk) { console.error("turbo_diff_fuzz: source sha256 changed or does not match pin"); process.exit(2); }
if (E9) {
  const chanReport = {};
  for (const key of ["state", "visual", "ui_text", "audio"]) {
    const c = e9[key];
    const available = !(key === "audio");
    chanReport[key] = {
      status: !available ? "unavailable" : (c.mismatches === 0 ? "pass" : "fail"),
      checks: c.checks,
      mismatches: c.mismatches,
      firstTick: c.firstTick,
      detail: c.detail,
    };
  }
  const failedChannels = Object.keys(chanReport).filter((k) => chanReport[k].status === "fail");
  const e9rep = {
    tool: "e9_oracle",
    hostPair: "turbo_original_chromium_vs_lila_js_cart_chromium",
    leftHost: "original_page_chromium_cdp",
    rightHost: "lila_js_cart_chromium_cdp",
    runs: runSummaries.map((r) => ({ id: r.id, seed: r.seed, ticks: r.ticks, samples: r.samples, checks: r.checks, mismatches: r.mismatches })),
    totals: summary.totals,
    channels: chanReport,
    other: { status: e9.other.mismatches === 0 ? "pass" : "fail", checks: e9.other.checks, mismatches: e9.other.mismatches, firstTick: e9.other.firstTick },
    failedChannels,
    sabotage: SAB || null,
    clock: "host-fed non-zero origin + dt pattern (existing E5 shim)",
    rng: "xorshift32 seeded per run on both sides",
    pass: failedChannels.length === 0 && e9.other.mismatches === 0,
  };
  fs.writeFileSync(path.join(OUT, "e9_oracle.json"), JSON.stringify(e9rep, null, 1));
  console.log(`E9 ORACLE turbo hostPair=${e9rep.hostPair} runs=${runSummaries.length} ticks=${summary.totals.ticks} samples=${summary.totals.samples} checks=${summary.totals.checks}`);
  for (const key of ["state", "visual", "ui_text", "audio"]) {
    const c = chanReport[key];
    console.log(`E9 ORACLE channel=${key} status=${c.status} checks=${c.checks} mismatches=${c.mismatches} firstTick=${c.firstTick == null ? "none" : c.firstTick} detail=${c.detail}`);
  }
  console.log(`E9 ORACLE RESULT ${e9rep.pass ? "PASS" : "FAIL channels=" + failedChannels.join(",")}`);
}
process.exit(totalMismatches === 0 ? 0 : 3);
