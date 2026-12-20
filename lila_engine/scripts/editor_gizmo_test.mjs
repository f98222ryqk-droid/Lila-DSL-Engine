// editor_gizmo_test.mjs — Slice 3d Node synthetic-DOM gate for the viewport
// transform gizmo, drag snapping, picking, and the undo/redo command stack.
// No real browser is available here: mock DOM pointer/keyboard events drive
// web/editor_host.js + web/ui_host.js against web/lila.wasm + web/editor_kit.libyte.
// Usage: node scripts/editor_gizmo_test.mjs --wasm <path> --cart <path> [--sabotage]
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
  console.error("usage: node scripts/editor_gizmo_test.mjs --wasm <path> --cart <path> [--sabotage]");
  process.exit(2);
}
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

// Documented Mosaic camera law (docs/EDITOR_GIZMO.md), reproduced independently:
// cam3(28,12,-40), fov 90 horizontal (ut=1), vt=h/w, square pixels.
const CAM = [28, 12, -40];
const GW = 128, GH = 96;
const GIZMO_LEN = 8.0;
const SNAP_RAW = 64; // 0.25 scene units in Q24.8

function project(p) {
  const dz = p[2] - CAM[2];
  const ut = 1.0;
  const vt = GH / GW;
  const du = 2 * ut / GW;
  const dv = 2 * vt / GH;
  const u = (p[0] - CAM[0]) / dz;
  const v = (p[1] - CAM[1]) / dz;
  return [(u + ut) / du - 0.5, (vt - v) / dv - 0.5];
}

function addAxis(p, axis, len) {
  const q = [...p];
  q[axis] += len;
  return q;
}

function clientFor(rect, gx, gy) {
  return {
    clientX: rect.left + (gx / GW) * rect.width,
    clientY: rect.top + (gy / GH) * rect.height,
  };
}

async function boot() {
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const ex = instance.exports;
  const bp = ex.lila_blob_ptr();
  new Uint8Array(ex.memory.buffer, bp, cartBytes.length).set(cartBytes);
  const rc = ex.lila_init(bp, cartBytes.length);
  if (rc !== 0) throw new Error(`lila_init rc=${rc}`);
  const win = new MockWindow();
  const panel = new MockCanvas({ left: 20, top: 30, width: 400, height: 300 });
  const viewport = new MockCanvas({ left: 20, top: 30, width: 512, height: 384 });
  const input = createWebInput({ getGamepads: () => [] });
  const host = createEditorHost({
    panelCanvas: panel,
    viewportCanvas: viewport,
    exports: ex,
    input,
    window: win,
    sabotageGizmo: sabotage,
  });
  host.attach();
  host.frame();
  return { ex, win, panel, viewport, input, host, tick(n = 1) { for (let i = 0; i < n; i++) host.frame(); } };
}

function pos(b) {
  return [b.ex.lila_ui_gizmo_origin_x(), b.ex.lila_ui_gizmo_origin_y(), b.ex.lila_ui_gizmo_origin_z()];
}
function thash(b) {
  return BigInt.asUintN(64, BigInt(b.ex.lila_ui_transform_hash())).toString(16).padStart(16, "0");
}
function fmt(p) { return `[${p.map((v) => Number(v).toFixed(4)).join(", ")}]`; }

function vDown(b, gp) {
  const c = clientFor(b.viewport.rect, gp[0], gp[1]);
  b.viewport.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 1 });
}
function vMove(b, gp) {
  const c = clientFor(b.viewport.rect, gp[0], gp[1]);
  b.win.dispatch("pointermove", { pointerId: 1, pointerType: "mouse", clientX: c.clientX, clientY: c.clientY, buttons: 1 });
}
function vUp(b, gp) {
  const c = clientFor(b.viewport.rect, gp[0], gp[1]);
  b.win.dispatch("pointerup", { pointerId: 1, pointerType: "mouse", clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 0 });
}

function handlePoint(p, axis) { return project(addAxis(p, axis, GIZMO_LEN)); }
function targetPoint(p, axis, candidate) { return project(addAxis(p, axis, GIZMO_LEN + (candidate - p[axis]))); }

function dragAxis(b, axis, candidate) {
  const p0 = pos(b);
  const start = handlePoint(p0, axis);
  const target = targetPoint(p0, axis, candidate);
  vDown(b, start);
  b.tick(1);
  vMove(b, target);
  b.tick(1);
  vUp(b, target);
  b.tick(2);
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
function tapRedo(b) {
  keyDown(b, "ShiftLeft", "Shift");
  keyDown(b, "ControlLeft", "Control");
  keyDown(b, "KeyZ", "z", { ctrlKey: true, shiftKey: true });
  b.tick(1);
  keyUp(b, "KeyZ", "z", { ctrlKey: true, shiftKey: true });
  keyUp(b, "ControlLeft", "Control");
  keyUp(b, "ShiftLeft", "Shift");
  b.tick(1);
}

function clickPanel(b, ux, uy) {
  const rect = b.panel.rect;
  const clientX = rect.left + (ux / 64) * rect.width;
  const clientY = rect.top + (uy / 48) * rect.height;
  b.panel.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX, clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointerup", { pointerId: 1, pointerType: "mouse", clientX, clientY, button: 0, buttons: 0 });
}
function typeChar(b, ch) {
  keyDown(b, "", ch); keyUp(b, "", ch);
}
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

// [1] Gizmo rendered for selected node; colours outside hashed gameplay state
{
  const b = await boot();
  const withGizmo = captureMosaic(b.ex);
  const hBeforeDeselect = thash(b);
  keyDown(b, "Escape", "Escape"); b.tick(1); keyUp(b, "Escape", "Escape"); b.tick(1);
  const noGizmo = captureMosaic(b.ex);
  const hAfterDeselect = thash(b);
  const changed = shotDiff(withGizmo, noGizmo);
  ok("selected-node gizmo adds pixels to the Mosaic viewport (deselect removes them)", changed > 0, `pixels=${changed}`);
  ok("gizmo selection/deselect is UI-only: transform-cell hash is unchanged", hAfterDeselect === hBeforeDeselect, `before=0x${hBeforeDeselect} after=0x${hAfterDeselect}`);
}

// [2] (a) drag along X moves only X; dirty flag + viewport redraw during drag
let saved = null;
{
  const b = await boot();
  const p0 = pos(b);
  const h0 = thash(b);
  const shot0 = captureMosaic(b.ex);
  const start = handlePoint(p0, 0);
  const target = targetPoint(p0, 0, 40.0);
  vDown(b, start);
  b.tick(1);
  const axis = b.ex.lila_ui_gizmo_axis();
  const active0 = b.ex.lila_ui_gizmo_active();
  vMove(b, target);
  b.tick(1);
  const shotDuring = captureMosaic(b.ex);
  const duringDiff = shotDiff(shot0, shotDuring);
  const dirtyDuring = b.ex.lila_ui_editor_dirty();
  vUp(b, target);
  b.tick(2);
  const p1 = pos(b);
  const dx = p1[0] - p0[0], dy = p1[1] - p0[1], dz = p1[2] - p0[2];
  ok("(a) X drag: picking hit axis 0 at handle centre", axis === 0 && active0 === 1, `axis=${axis} active=${active0}`);
  ok("(a) X drag moves only X (Y and Z unchanged)", Math.abs(p0[0] - 32) < 1e-6 && Math.abs(p1[0] - 40) < 1e-6 && Math.abs(p1[1] - p0[1]) < 1e-6 && Math.abs(p1[2] - p0[2]) < 1e-6,
    `before=${fmt(p0)} after=${fmt(p1)} dx=${dx.toFixed(4)} dy=${dy.toFixed(4)} dz=${dz.toFixed(4)}`);
  ok("drag turns the dirty flag on and redraws the viewport during the drag", dirtyDuring === 1 && duringDiff > 0,
    `dirty=${dirtyDuring} redrawPixels=${duringDiff}`);
  saved = { b, p0, p1, h0, hAfterDrag: thash(b), shot0 };
}

// [3] (c) undo restores byte-identical transform-cell hash
{
  const { b, p0, h0, hAfterDrag } = saved;
  tapUndo(b);
  const pu = pos(b);
  const hu = thash(b);
  ok("(c) Ctrl+Z restores the byte-identical transform-cell hash", hu === h0 && Math.abs(pu[0] - p0[0]) < 1e-6 && Math.abs(pu[1] - p0[1]) < 1e-6 && Math.abs(pu[2] - p0[2]) < 1e-6,
    `beforeDrag=0x${h0} afterUndo=0x${hu} pos=${fmt(pu)}`);
  ok("undo stack: one drag = one step, cursor moves back", b.ex.lila_ui_undo_steps() === 1 && b.ex.lila_ui_undo_cursor() === 0,
    `steps=${b.ex.lila_ui_undo_steps()} cursor=${b.ex.lila_ui_undo_cursor()}`);
  saved.hUndo = hu;
}

// [4] (d) redo re-applies the drag
{
  const { b, p1, hAfterDrag } = saved;
  tapRedo(b);
  const pr = pos(b);
  const hr = thash(b);
  ok("(d) Ctrl+Shift+Z redo re-applies the drag (same transform hash)", hr === hAfterDrag && Math.abs(pr[0] - p1[0]) < 1e-6 && Math.abs(pr[1] - p1[1]) < 1e-6 && Math.abs(pr[2] - p1[2]) < 1e-6,
    `afterDrag=0x${hAfterDrag} afterRedo=0x${hr} pos=${fmt(pr)}`);
  ok("redo stack cursor returns to the top", b.ex.lila_ui_undo_steps() === 1 && b.ex.lila_ui_undo_cursor() === 1,
    `steps=${b.ex.lila_ui_undo_steps()} cursor=${b.ex.lila_ui_undo_cursor()}`);
}

// [5] (b) Alt-held snap gives exact 0.25 multiples
{
  const b = await boot();
  const p0 = pos(b);
  keyDown(b, "AltLeft", "Alt", { altKey: true });
  b.tick(1);
  dragAxis(b, 0, 44.15);
  keyUp(b, "AltLeft", "Alt");
  b.tick(1);
  const p1 = pos(b);
  const raw = Math.round(p1[0] * 256);
  const quarter = raw / SNAP_RAW;
  ok("(b) Alt snap gives an exact 0.25 multiple on the dragged axis", raw % SNAP_RAW === 0 && Math.abs(p1[0] - 44.25) < 1e-6 && Math.abs(p1[1] - p0[1]) < 1e-6 && Math.abs(p1[2] - p0[2]) < 1e-6,
    `candidate=44.15 snapped=${p1[0].toFixed(4)} raw=${raw} raw%64=${raw % SNAP_RAW} quarters=${quarter} pos=${fmt(p1)}`);
}

// [6] (e) undo stack bounded at 64 with oldest step dropped
{
  const b = await boot();
  const initial = pos(b);
  let hashAfterDrag1 = "";
  let hashAfterDrag2 = "";
  for (let i = 1; i <= 65; i++) {
    const before = pos(b);
    const cand = before[0] === 32 ? 33 : 32;
    dragAxis(b, 0, cand);
    if (i === 1) hashAfterDrag1 = thash(b);
    if (i === 2) hashAfterDrag2 = thash(b);
  }
  const stepsAfter65 = b.ex.lila_ui_undo_steps();
  const cursorAfter65 = b.ex.lila_ui_undo_cursor();
  const p65 = pos(b);
  ok("(e) undo stack stays bounded at 64 after 65 drags", stepsAfter65 === 64 && cursorAfter65 === 64,
    `steps=${stepsAfter65} cursor=${cursorAfter65} pos=${fmt(p65)}`);
  for (let i = 0; i < 64; i++) tapUndo(b);
  const stepsAfter64Undo = b.ex.lila_ui_undo_steps();
  const cursorAfter64Undo = b.ex.lila_ui_undo_cursor();
  const pAfter64Undo = pos(b);
  const hAfter64Undo = thash(b);
  tapUndo(b); // 65th undo must be a no-op because the oldest step was dropped
  const pAfter65Undo = pos(b);
  const cursorAfter65Undo = b.ex.lila_ui_undo_cursor();
  ok("(e) oldest of 65 steps dropped: 64 undos land on drag 2's before-state and a 65th undo is a no-op",
    stepsAfter64Undo === 64 && cursorAfter64Undo === 0 && Math.abs(pAfter64Undo[0] - 33) < 1e-6 &&
    hAfter64Undo === hashAfterDrag1 && hAfter64Undo !== hashAfterDrag2 &&
    Math.abs(pAfter65Undo[0] - 33) < 1e-6 && cursorAfter65Undo === 0,
    `initial=${fmt(initial)} after65=${fmt(p65)} after64undo=${fmt(pAfter64Undo)} after65undo=${fmt(pAfter65Undo)} hash=${hAfter64Undo} drag1=${hashAfterDrag1}`);
}

// [7] (f) picking misses far from all handles
{
  const b = await boot();
  const h0 = thash(b);
  const p0 = pos(b);
  const far = [120, 90];
  // independent check that the far point is outside the 9 px tolerance of every handle
  let minD = Infinity;
  for (let a = 0; a < 3; a++) {
    const hp = handlePoint(p0, a);
    minD = Math.min(minD, Math.hypot(hp[0] - far[0], hp[1] - far[1]));
  }
  vDown(b, far);
  b.tick(1);
  const active = b.ex.lila_ui_gizmo_active();
  const axis = b.ex.lila_ui_gizmo_axis();
  vUp(b, far);
  b.tick(1);
  ok("(f) pointer far from every handle misses: no drag starts and no undo step is created",
    active === 0 && axis === -1 && b.ex.lila_ui_undo_steps() === 0 && thash(b) === h0 && Math.abs(pos(b)[0] - p0[0]) < 1e-6,
    `pointer=${fmt(far)} minHandleDist=${minD.toFixed(3)}px active=${active} axis=${axis} steps=${b.ex.lila_ui_undo_steps()}`);
}

// [8] inspector edit + drag share one undo/redo model
{
  const b = await boot();
  const p0 = pos(b);
  const h0 = thash(b);
  setField(b, 1, "40,28,0");
  const pi = pos(b);
  const stepsAfterEdit = b.ex.lila_ui_undo_steps();
  dragAxis(b, 0, 42.0);
  const pd = pos(b);
  const stepsAfterDrag = b.ex.lila_ui_undo_steps();
  tapUndo(b);
  const pUndo1 = pos(b);
  tapUndo(b);
  const pUndo2 = pos(b);
  const hUndo2 = thash(b);
  tapRedo(b);
  const pRedo1 = pos(b);
  tapRedo(b);
  const pRedo2 = pos(b);
  ok("inspector edit and drag are undoable in one stack (edit -> drag -> undo -> undo -> redo -> redo)",
    stepsAfterEdit === 1 && stepsAfterDrag === 2 &&
    Math.abs(pi[0] - 40) < 1e-6 && Math.abs(pi[1] - 28) < 1e-6 && Math.abs(pd[0] - 42) < 1e-6 &&
    Math.abs(pUndo1[0] - 40) < 1e-6 && Math.abs(pUndo1[1] - 28) < 1e-6 &&
    Math.abs(pUndo2[0] - p0[0]) < 1e-6 && Math.abs(pUndo2[1] - p0[1]) < 1e-6 && hUndo2 === h0 &&
    Math.abs(pRedo1[0] - 40) < 1e-6 && Math.abs(pRedo1[1] - 28) < 1e-6 &&
    Math.abs(pRedo2[0] - 42) < 1e-6 && Math.abs(pRedo2[1] - 28) < 1e-6,
    `p0=${fmt(p0)} edit=${fmt(pi)} drag=${fmt(pd)} undo1=${fmt(pUndo1)} undo2=${fmt(pUndo2)} redo1=${fmt(pRedo1)} redo2=${fmt(pRedo2)} steps=${stepsAfterEdit}/${stepsAfterDrag}`);
}

console.log(`editor gizmo checks: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
