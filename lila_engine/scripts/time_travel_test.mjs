// time_travel_test.mjs — Slice 4 Node gate for the live inspector +
// time-travel debugger. Drives web/editor_host.js + web/ui_host.js against
// web/lila.wasm + web/editor_kit.libyte.
// Usage: node scripts/time_travel_test.mjs --wasm <path> --cart <path> [--sabotage]
import fs from "node:fs";
import { createWebInput } from "../web/input_actions.js";
import { createEditorHost } from "../web/editor_host.js";

const argv = process.argv.slice(2);
let wasmPath = null, cartPath = null, sabotage = false;
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--wasm") wasmPath = argv[++i];
  else if (argv[i] === "--cart") cartPath = argv[++i];
  else if (argv[i] === "--sabotage") sabotage = true;
}
if (!wasmPath || !cartPath) {
  console.error("usage: node scripts/time_travel_test.mjs --wasm <path> --cart <path> [--sabotage]");
  process.exit(2);
}
if (sabotage) console.log("SABOTAGE time-travel landed");
const wasmBytes = fs.readFileSync(wasmPath);
const cartBytes = fs.readFileSync(cartPath);

class MockTarget {
  constructor() { this.listeners = new Map(); }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }
  removeEventListener(type, fn) {
    const list = this.listeners.get(type);
    if (list) this.listeners.set(type, list.filter((f) => f !== fn));
  }
  dispatch(type, props = {}) {
    const ev = { type, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; }, ...props };
    for (const fn of [...(this.listeners.get(type) || [])]) fn(ev);
    return ev;
  }
}

class MockCanvas extends MockTarget {
  constructor(rect) {
    super();
    this.rect = { ...rect };
    this.width = 64; this.height = 48;
  }
  getBoundingClientRect() { return { ...this.rect }; }
  setPointerCapture() {}
  releasePointerCapture() {}
  getContext() { return null; }
}

class MockWindow extends MockTarget {
  constructor() { super(); this.innerWidth = 1024; this.innerHeight = 768; this.devicePixelRatio = 1; }
}

let pass = 0, fail = 0;
function ok(name, cond, detail = "") {
  if (cond) { pass++; console.log(`PASS: ${name}${detail ? " — " + detail : ""}`); }
  else { fail++; console.log(`FAIL: ${name}${detail ? " — " + detail : ""}`); }
}

async function boot(opts = {}) {
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const real = instance.exports;
  const bp = real.lila_blob_ptr();
  new Uint8Array(real.memory.buffer, bp, cartBytes.length).set(cartBytes);
  const rc = real.lila_init(bp, cartBytes.length);
  if (rc !== 0) throw new Error(`lila_init rc=${rc}`);
  let ex = real;
  if (sabotage) {
    ex = {};
    for (const k of Object.keys(real)) {
      const v = real[k];
      ex[k] = typeof v === "function" ? (...args) => v(...args) : v;
    }
    ex.lila_timetravel_scrub = (frame) => {
      const r = real.lila_timetravel_scrub(frame);
      const base = real.lila_mem_ptr();
      const used = real.lila_sim_used();
      new Uint8Array(real.memory.buffer, base + used - 17, 1)[0] ^= 1;
      return r;
    };
  }
  const win = new MockWindow();
  const panel = new MockCanvas({ left: 20, top: 30, width: 400, height: 300 });
  const viewport = new MockCanvas({ left: 20, top: 30, width: 512, height: 384 });
  const input = createWebInput({ getGamepads: () => [] });
  const host = createEditorHost({ panelCanvas: panel, viewportCanvas: viewport, exports: ex, input, window: win });
  if (opts.enable !== false) ex.lila_timetravel_enable();
  host.attach();
  return {
    ex, win, panel, viewport, input, host,
    tick(n = 1) { for (let i = 0; i < n; i++) host.frame(); },
  };
}

function hash(b) {
  return BigInt.asUintN(64, BigInt(b.ex.lila_state_hash())).toString(16).padStart(16, "0");
}
function transformHash(b) {
  return BigInt.asUintN(64, BigInt(b.ex.lila_ui_transform_hash())).toString(16).padStart(16, "0");
}
function pos(b) {
  return [b.ex.lila_ui_gizmo_origin_x(), b.ex.lila_ui_gizmo_origin_y(), b.ex.lila_ui_gizmo_origin_z()];
}
function fmt(p) { return `[${p.map((v) => Number(v).toFixed(4)).join(", ")}]`; }
function simBytes(b) {
  const base = b.ex.lila_mem_ptr();
  const used = b.ex.lila_sim_used();
  return new Uint8Array(b.ex.memory.buffer.slice(base, base + used));
}
function byteDiff(a, b) {
  if (a.length !== b.length) return -1;
  let n = 0;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) n++;
  return n;
}
function captureMosaic(ex) {
  const w = ex.lila_screen_w(), h = ex.lila_screen_h();
  const hitsBytes = w * h * 40, outBytes = w * h * 4;
  const old = ex.memory.grow(Math.ceil((hitsBytes + outBytes) / 65536));
  const base = old * 65536;
  const rc = ex.lila_present_frame(base, base + hitsBytes, w, h);
  if (rc !== 0) return null;
  return { w, h, bytes: new Uint8Array(ex.memory.buffer, base + hitsBytes, outBytes).slice() };
}
function shotDiff(a, b) {
  if (!a || !b || a.bytes.length !== b.bytes.length) return -1;
  let n = 0;
  for (let i = 0; i < a.bytes.length; i += 4) {
    if (a.bytes[i] !== b.bytes[i] || a.bytes[i + 1] !== b.bytes[i + 1] || a.bytes[i + 2] !== b.bytes[i + 2]) n++;
  }
  return n;
}
function keyDown(b, code, key, extra = {}) {
  b.win.dispatch("keydown", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, repeat: false, ...extra });
}
function keyUp(b, code, key, extra = {}) {
  b.win.dispatch("keyup", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, ...extra });
}
function tapUndo(b) {
  keyDown(b, "ControlLeft", "Control");
  keyDown(b, "KeyZ", "z", { ctrlKey: true });
  b.tick(1);
  keyUp(b, "KeyZ", "z", { ctrlKey: true });
  keyUp(b, "ControlLeft", "Control");
  b.tick(1);
}
function clickPanel(b, ux, uy) {
  const rect = b.panel.rect;
  const clientX = rect.left + (ux / 64) * rect.width;
  const clientY = rect.top + (uy / 48) * rect.height;
  b.panel.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX, clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointerup", { pointerId: 1, pointerType: "mouse", clientX, clientY, button: 0, buttons: 0 });
}
function typeChar(b, ch) { keyDown(b, "", ch); keyUp(b, "", ch); }
function setField(b, f, value) {
  const fy = 1 + 29 * ((f + 0.5) / 5);
  clickPanel(b, 30, fy); b.tick(1);
  clickPanel(b, 30, 35); b.tick(1);
  keyDown(b, "", "End"); keyUp(b, "", "End");
  const len = b.ex.lila_ui_text_len(2);
  for (let i = 0; i < len + 1; i++) { keyDown(b, "", "Backspace"); keyUp(b, "", "Backspace"); }
  for (const ch of value) typeChar(b, ch);
  b.tick(2);
}

// (a) 100 frames straight vs 100 frames with pause and step in the middle
{
  const a = await boot();
  a.tick(100);
  const hA = hash(a), liveA = a.ex.lila_timetravel_live_frame(), depthA = a.ex.lila_timetravel_depth();

  const b = await boot();
  b.tick(50);
  b.ex.lila_timetravel_pause();
  b.tick(5); // paused presentation ticks must not advance or mutate state
  const livePaused = b.ex.lila_timetravel_live_frame();
  const pausedFlag = b.ex.lila_timetravel_paused();
  b.ex.lila_timetravel_step();
  const liveAfterStep = b.ex.lila_timetravel_live_frame();
  b.tick(2);
  const liveStill = b.ex.lila_timetravel_live_frame();
  b.ex.lila_timetravel_resume();
  b.tick(49);
  const hB = hash(b), liveB = b.ex.lila_timetravel_live_frame(), depthB = b.ex.lila_timetravel_depth();
  ok("(a) 100 straight frames vs 100 with pause/step give the same state hash",
    liveA === 100 && liveB === 100 && hA === hB && livePaused === 50 && pausedFlag === 1 && liveAfterStep === 51 && liveStill === 51,
    `straight=0x${hA} frame=${liveA} depth=${depthA} | pause/step=0x${hB} frame=${liveB} depth=${depthB} pausedAt=${livePaused} stepTo=${liveAfterStep} hold=${liveStill}`);
}

// (b) scrub to frame 40 and back to frame 100 equals no scrub
{
  const ref = await boot();
  ref.tick(40);
  const h40 = hash(ref);
  const b = await boot();
  b.tick(100);
  const hNoScrub = hash(b);
  b.ex.lila_timetravel_pause();
  const rc40 = b.ex.lila_timetravel_scrub(40);
  const view40 = b.ex.lila_timetravel_view_frame();
  const ro40 = b.ex.lila_timetravel_read_only();
  b.tick(2); // read-only draw ticks must not mutate the snapshot
  const hScrubbed = hash(b), viewStill = b.ex.lila_timetravel_view_frame();
  const rc100 = b.ex.lila_timetravel_scrub(100);
  const view100 = b.ex.lila_timetravel_view_frame();
  b.tick(1);
  const roBack = b.ex.lila_timetravel_read_only();
  const hBack = hash(b);
  ok("(b) scrub to 40 and back to 100 matches the reference frame-40 and no-scrub hashes",
    rc40 === 40 && view40 === 40 && ro40 === 1 && viewStill === 40 && hScrubbed === h40 &&
    rc100 === 100 && view100 === 100 && roBack === 0 && hBack === hNoScrub,
    `ref40=0x${h40} scrubbed=0x${hScrubbed} readOnly=${ro40} | noScrub=0x${hNoScrub} back=0x${hBack} readOnly=${roBack}`);
}

// (c) fixed 64-frame ring drops the oldest and stays bounded
{
  const b = await boot();
  b.tick(63);
  const d63 = b.ex.lila_timetravel_depth(), f63 = b.ex.lila_timetravel_window_first(), l63 = b.ex.lila_timetravel_live_frame();
  b.tick(1); // live 64: 65 retained states would overflow -> drop frame 0
  const d64 = b.ex.lila_timetravel_depth(), f64 = b.ex.lila_timetravel_window_first(), l64 = b.ex.lila_timetravel_live_frame();
  b.tick(1);
  const d65 = b.ex.lila_timetravel_depth(), f65 = b.ex.lila_timetravel_window_first(), l65 = b.ex.lila_timetravel_live_frame();
  b.tick(5); // live 70
  const d70 = b.ex.lila_timetravel_depth(), f70 = b.ex.lila_timetravel_window_first(), l70 = b.ex.lila_timetravel_live_frame();
  const ringBytes = b.ex.lila_timetravel_ring_bytes();
  const poolBytes = b.ex.lila_timetravel_pool_bytes();
  const poolUsed = b.ex.lila_timetravel_pool_used();
  b.ex.lila_timetravel_pause();
  const oldScrub = b.ex.lila_timetravel_scrub(0);
  const beforeFirst = b.ex.lila_timetravel_scrub(f70 - 1);
  const atFirst = b.ex.lila_timetravel_scrub(f70);
  const depthAfter = b.ex.lila_timetravel_depth();
  ok("(c) 64-frame ring is full at 63, drops frame 0 at 64, and stays bounded at 70",
    l63 === 63 && d63 === 64 && f63 === 0 && l64 === 64 && d64 === 64 && f64 === 1 &&
    l65 === 65 && d65 === 64 && f65 === 2 && l70 === 70 && d70 === 64 && f70 === 7 &&
    oldScrub === -1 && beforeFirst === -1 && atFirst === f70 && depthAfter === 64 &&
    ringBytes > 0 && ringBytes <= 20480 && poolUsed <= poolBytes,
    `live63 depth=${d63} first=${f63} | live64 depth=${d64} first=${f64} (dropped 0) | live65 depth=${d65} first=${f65} | live70 depth=${d70} first=${f70} | scrub(0)=${oldScrub} scrub(${f70 - 1})=${beforeFirst} scrub(${f70})=${atFirst} | ring=${ringBytes}B pool=${poolUsed}/${poolBytes}B`);
}

// (d) paused inspector edit reaches live on resume; undo after resume reverts it
{
  const b = await boot();
  b.tick(5);
  const p0 = pos(b), t0 = transformHash(b), h0 = hash(b);
  b.ex.lila_timetravel_pause();
  b.tick(1);
  const livePaused = b.ex.lila_timetravel_live_frame();
  setField(b, 1, "40,28,0");
  const pEdit = pos(b), tEdit = transformHash(b), hEdit = hash(b);
  const liveEdit = b.ex.lila_timetravel_live_frame();
  const depthEdit = b.ex.lila_timetravel_depth();
  const stepsEdit = b.ex.lila_ui_undo_steps(), cursorEdit = b.ex.lila_ui_undo_cursor();
  b.ex.lila_timetravel_resume();
  b.tick(1);
  const pResume = pos(b), tResume = transformHash(b);
  const liveResume = b.ex.lila_timetravel_live_frame();
  tapUndo(b);
  const pUndo = pos(b), tUndo = transformHash(b);
  const hUndo = hash(b), liveUndo = b.ex.lila_timetravel_live_frame();
  const stepsUndo = b.ex.lila_ui_undo_steps(), cursorUndo = b.ex.lila_ui_undo_cursor();
  const near = (x, y) => Math.abs(x - y) < 1e-6;
  ok("(d) paused inspector edit reaches live on resume and Ctrl+Z after resume reverts it",
    livePaused === 5 && near(p0[0], 32) && near(p0[1], 32) &&
    near(pEdit[0], 40) && near(pEdit[1], 28) && tEdit !== t0 && hEdit !== h0 && liveEdit === 5 &&
    stepsEdit === 1 && cursorEdit === 1 &&
    near(pResume[0], 40) && near(pResume[1], 28) && tResume === tEdit && liveResume === 6 && depthEdit === 1 &&
    near(pUndo[0], p0[0]) && near(pUndo[1], p0[1]) && tUndo === t0 && liveUndo === 8 &&
    stepsUndo === 1 && cursorUndo === 0,
    `before=${fmt(p0)} t=0x${t0} | pausedEdit=${fmt(pEdit)} t=0x${tEdit} h=0x${hEdit} live=${liveEdit} depth=${depthEdit} steps=${stepsEdit}/${cursorEdit} | resumed=${fmt(pResume)} t=0x${tResume} live=${liveResume} | undo=${fmt(pUndo)} t=0x${tUndo} h=0x${hUndo} live=${liveUndo} steps=${stepsUndo}/${cursorUndo}`);
}

// (e) overlay toggles wire boxes with 0 bytes of hashed state change
{
  const b = await boot();
  b.tick(10);
  b.ex.lila_timetravel_pause();
  b.tick(1);
  const hOff = hash(b), liveOff = b.ex.lila_timetravel_live_frame(), ovOff = b.ex.lila_timetravel_overlay_on();
  const memOff = simBytes(b);
  const shotOff = captureMosaic(b.ex);
  const ovOn = b.ex.lila_timetravel_overlay(1);
  b.tick(1);
  const hOn = hash(b), liveOn = b.ex.lila_timetravel_live_frame();
  const memOn = simBytes(b);
  const shotOn = captureMosaic(b.ex);
  const changed = byteDiff(memOff, memOn);
  const pixelDiff = shotDiff(shotOff, shotOn);
  const ovAfter = b.ex.lila_timetravel_overlay_on();
  ok("(e) overlay toggle changes 0 bytes of hashed state (wire boxes drawn, frame frozen)",
    hOff === hOn && changed === 0 && liveOff === liveOn && ovOff === 0 && ovOn === 1 && ovAfter === 1 && pixelDiff > 0,
    `off=0x${hOff} on=0x${hOn} hashedByteDiff=${changed}/${memOff.length} live=${liveOff}/${liveOn} overlay=${ovOff}->${ovOn} pixelsChanged=${pixelDiff}`);
}

console.log(`time-travel checks: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
