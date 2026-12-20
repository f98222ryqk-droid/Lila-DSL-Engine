// editor_app_test.mjs — Slice 3c Node synthetic-DOM gate for the editor shell.
// No real browser is available here: mock DOM events drive web/editor_host.js +
// web/ui_host.js against web/lila.wasm + web/editor_kit.libyte.
// Usage: node scripts/editor_app_test.mjs --wasm <path> --cart <path> [--scene-cart <path>] [--out <file>] [--sabotage]
import fs from "node:fs";
import { createWebInput } from "../web/input_actions.js";
import { createEditorHost } from "../web/editor_host.js";

const argv = process.argv.slice(2);
let wasmPath = null, cartPath = null, sceneCartPath = null, outPath = null, sabotage = false;
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--wasm") wasmPath = argv[++i];
  else if (argv[i] === "--cart") cartPath = argv[++i];
  else if (argv[i] === "--scene-cart") sceneCartPath = argv[++i];
  else if (argv[i] === "--out") outPath = argv[++i];
  else if (argv[i] === "--sabotage") sabotage = true;
}
if (!wasmPath || !cartPath) {
  console.error("usage: node scripts/editor_app_test.mjs --wasm <path> --cart <path> [--scene-cart <path>] [--out <file>] [--sabotage]");
  process.exit(2);
}
const wasmBytes = fs.readFileSync(wasmPath);
const cartBytes = fs.readFileSync(cartPath);

class MockTarget {
  constructor() { this.listeners = new Map(); }
  addEventListener(type, fn, options) {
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
  constructor(rect = { left: 20, top: 30, width: 400, height: 300 }, withCtx = false) {
    super();
    this.rect = { ...rect };
    this.width = 64; this.height = 48;
    this.withCtx = withCtx; this.frames = [];
  }
  getBoundingClientRect() { return { ...this.rect }; }
  setPointerCapture() {}
  releasePointerCapture() {}
  getContext() {
    if (!this.withCtx) return null;
    const self = this;
    return {
      putImageData(img) { self.frames.push({ w: img.width, h: img.height, data: img.data }); },
      drawImage() {},
    };
  }
}

class MockWindow extends MockTarget {
  constructor() { super(); this.innerWidth = 1024; this.innerHeight = 768; this.devicePixelRatio = 1; }
}

let pass = 0, fail = 0;
function ok(name, cond, detail = "") {
  if (cond) { pass++; console.log(`PASS: ${name}`); }
  else { fail++; console.log(`FAIL: ${name}${detail ? " — " + detail : ""}`); }
}

function clientFor(rect, ux, uy) {
  return {
    clientX: rect.left + (ux / 64) * rect.width,
    clientY: rect.top + (uy / 48) * rect.height,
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
  const panel = new MockCanvas({ left: 20, top: 30, width: 400, height: 300 }, false);
  const viewport = new MockCanvas({ left: 20, top: 30, width: 320, height: 240 }, false);
  const input = createWebInput({ getGamepads: () => [] });
  let savedText = "";
  const host = createEditorHost({
    panelCanvas: panel,
    viewportCanvas: viewport,
    exports: ex,
    input,
    window: win,
    sabotageEditor: sabotage,
    onSave(text) { savedText = text; },
  });
  const line = console.log;
  host.attach();
  host.frame();
  return {
    ex, win, panel, viewport, input, host,
    get savedText() { return savedText; },
    clearSaved() { savedText = ""; },
    tick(n = 1) { for (let i = 0; i < n; i++) host.frame(); },
  };
}

function click(b, ux, uy) {
  const c = clientFor(b.panel.rect, ux, uy);
  b.panel.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointerup", { pointerId: 1, pointerType: "mouse", clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 0 });
}

function keyDown(b, code, key, extra = {}) {
  b.win.dispatch("keydown", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, repeat: false, ...extra });
}
function keyUp(b, code, key, extra = {}) {
  b.win.dispatch("keyup", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, ...extra });
}
function tapAction(b, code) {
  keyDown(b, code, code);
  b.tick(1);
  keyUp(b, code, code);
  b.tick(1);
}
function typeChar(b, ch) {
  keyDown(b, "", ch);
  keyUp(b, "", ch);
}
function clearTextBox(b) {
  const len = b.ex.lila_ui_text_len(2);
  for (let i = 0; i < len + 1; i++) {
    keyDown(b, "", "Backspace");
    keyUp(b, "", "Backspace");
  }
}
function setField(b, f, value) {
  // field list ctl 1: x=24..63 y=1..30 with 5 rows
  const fy = 1 + 29 * ((f + 0.5) / 5);
  click(b, 30, fy);
  b.tick(1);
  // value box ctl 2: x=24..63 y=31..40
  click(b, 30, 35);
  b.tick(1);
  keyDown(b, "", "End"); keyUp(b, "", "End");
  clearTextBox(b);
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

function fnv(bytes) {
  let h = 0xcbf29ce484222325n;
  for (const b of bytes) { h ^= BigInt(b); h = (h * 0x100000001b3n) & 0xffffffffffffffffn; }
  return h.toString(16).padStart(16, "0");
}
function nonBlank(shot) {
  if (!shot) return false;
  const set = new Set();
  for (let i = 0; i < shot.bytes.length; i += 4) {
    set.add(`${shot.bytes[i]},${shot.bytes[i + 1]},${shot.bytes[i + 2]}`);
    if (set.size > 8) return true;
  }
  return false;
}

// ---------------------------------------------------------------------------
const b = await boot();
const ex = b.ex;

// [1] UI panel + Mosaic viewport
{
  const fr = b.host.uiHost.readFrameRgba();
  ok("UI panel exports a 64x48 RGBA frame", !!fr && fr.width === 64 && fr.height === 48 && fr.bytes.length === 64 * 48 * 4);
  const shot0 = captureMosaic(ex);
  ok("Mosaic viewport renders non-blank scene pixels", nonBlank(shot0), `fnv=${shot0 ? fnv(shot0.bytes) : "null"}`);
  let viewOk = b.host.paintViewport();
  ok("host.paintViewport() succeeds through lila_present_frame", viewOk === true && b.viewport.width === 128 && b.viewport.height === 96);
  b._shot0 = shot0;
}

// [2] scene-cart equality (proves oriented box row path matches standalone scene lowering)
// Slice 3d: clear selection first so the selected-node gizmo is not drawn;
// with no gizmo the editor viewport must still equal the standalone scene.
if (sceneCartPath) {
  keyDown(b, "Escape", "Escape"); b.tick(1); keyUp(b, "Escape", "Escape"); b.tick(1);
  const shotEditorNoGizmo = captureMosaic(ex);
  const scBytes = fs.readFileSync(sceneCartPath);
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const sx = instance.exports;
  const bp = sx.lila_blob_ptr();
  new Uint8Array(sx.memory.buffer, bp, scBytes.length).set(scBytes);
  const rc = sx.lila_init(bp, scBytes.length);
  sx.lila_frame(); sx.lila_frame();
  const shot = captureMosaic(sx);
  // Slice 6a: the editor also draws the FSM animation box (an extra oriented
  // box driven by clip time). Compare every scene pixel outside that box:
  // interior scene pixels must be byte-identical; AA edge pixels may differ by
  // at most 4 levels (tile dithering sees one extra primitive). Significant
  // (>4) differences are allowed only inside the animation-box screen region.
  let samePixels = 0, sigDiff = 0, outsideSig = 0, maxSmall = 0;
  if (rc === 0 && shot && shotEditorNoGizmo && shot.bytes.length === shotEditorNoGizmo.bytes.length) {
    for (let i = 0; i < shot.bytes.length; i += 4) {
      const pi = i / 4, px = pi % shot.w, py = (pi / shot.w) | 0;
      let d = 0;
      for (let ch = 0; ch < 3; ch++) d = Math.max(d, Math.abs(shot.bytes[i + ch] - shotEditorNoGizmo.bytes[i + ch]));
      if (d === 0) samePixels++;
      else if (d > 4) {
        sigDiff++;
        if (!(px >= 70 && px <= 96 && py >= 18 && py <= 48)) outsideSig++;
      } else if (d > maxSmall) maxSmall = d;
    }
  }
  const totalPix = shot ? shot.w * shot.h : 0;
  const same = rc === 0 && shot && shotEditorNoGizmo && shot.bytes.length === shotEditorNoGizmo.bytes.length &&
    outsideSig === 0 && sigDiff > 0 && samePixels >= totalPix - 512;
  ok("editor viewport (no selection gizmo) equals standalone scene lowering outside the FSM animation box", same,
    `editor=${shotEditorNoGizmo ? fnv(shotEditorNoGizmo.bytes) : "null"} scene=${shot ? fnv(shot.bytes) : "null"} same=${samePixels}/${totalPix} box_diff=${sigDiff} outside=${outsideSig} max_aa=${maxSmall}`);
  click(b, 5, 1 + (40 / 3) * 0.5); // restore selection row 0 for the next check
  b.tick(1);
}

// [3] tree hierarchy + pointer click selects rows
{
  ok("initial selection is row 0 (Root)", ex.lila_ui_tree_index(0) === 0);
  const rowH = 40 / 3;
  click(b, 5, 1 + rowH * 2.5);
  b.tick(1);
  const third = ex.lila_ui_tree_index(0);
  click(b, 5, 1 + rowH * 1.5);
  b.tick(1);
  const second = ex.lila_ui_tree_index(0);
  click(b, 5, 1 + rowH * 0.5);
  b.tick(1);
  const first = ex.lila_ui_tree_index(0);
  ok("clicking tree rows selects node 0/1/2", first === 0 && second === 1 && third === 2, `first=${first} second=${second} third=${third}`);
}

// [4] named actions W/S/Escape on the tree
{
  click(b, 5, 1 + (40 / 3) * 0.5); // focus tree at row 0
  b.tick(1);
  const start = ex.lila_ui_tree_index(0);
  tapAction(b, "KeyS");
  const down = ex.lila_ui_tree_index(0);
  tapAction(b, "KeyW");
  const up = ex.lila_ui_tree_index(0);
  tapAction(b, "Escape");
  const cleared = ex.lila_ui_tree_index(0);
  const focusAfter = ex.lila_ui_focus();
  ok("W/S move selection and Escape clears it (named actions only)", start === 0 && down === 1 && up === 0 && cleared === -1 && focusAfter === 0,
    `start=${start} down=${down} up=${up} cleared=${cleared} focus=${focusAfter}`);
  click(b, 5, 1 + (40 / 3) * 0.5);
  b.tick(1);
}

// [5] inspector shows node fields and edits name/position/rotation/scale/colour
{
  // Root initial name
  const nameLen = ex.lila_ui_text_len(2);
  let name0 = "";
  for (let i = 0; i < nameLen; i++) name0 += String.fromCharCode(ex.lila_ui_text_char_at(2, i));
  ok("inspector shows selected node NAME", name0 === "Root", `got '${name0}'`);

  setField(b, 0, "Player");
  ok("editing NAME marks dirty and updates export", b.host.dirty === 1, `dirty=${b.host.dirty}`);

  setField(b, 1, "40,28,0");
  const shotPos = captureMosaic(ex);
  const posChanged = b._shot0 && shotPos && shotPos.bytes.some((v, i) => v !== b._shot0.bytes[i]);
  ok("editing POSITION marks dirty and redraws viewport", b.host.dirty === 1 && posChanged,
    `dirty=${b.host.dirty} posChanged=${posChanged} h0=${b._shot0 ? fnv(b._shot0.bytes) : "null"} h1=${shotPos ? fnv(shotPos.bytes) : "null"}`);

  // rotation field shows ang cells 0,0,227 for 20 degrees
  const fy = 1 + 29 * ((2 + 0.5) / 5);
  click(b, 30, fy); b.tick(1);
  let rotTxt = "";
  for (let i = 0; i < ex.lila_ui_text_len(2); i++) rotTxt += String.fromCharCode(ex.lila_ui_text_char_at(2, i));
  ok("inspector shows rotation in ang cells (0, 0, 228)", rotTxt === "0, 0, 228", `got '${rotTxt}'`);
  setField(b, 2, "0,0,512");
  setField(b, 3, "2.5,1.5,1");
  setField(b, 4, "255,136,0");
  ok("editing ROTATION/SCALE/COLOUR keeps dirty on", b.host.dirty === 1, `dirty=${b.host.dirty}`);
}

// [6] Ctrl+S exports TOML and clears dirty
{
  b.clearSaved();
  const seqBefore = ex.lila_ui_editor_save_seq();
  keyDown(b, "ControlLeft", "Control");
  keyDown(b, "KeyS", "s", { ctrlKey: true });
  b.tick(1);
  keyUp(b, "KeyS", "s", { ctrlKey: true });
  keyUp(b, "ControlLeft", "Control");
  b.tick(1);
  const text = b.savedText || b.host.readExport();
  const seqAfter = ex.lila_ui_editor_save_seq();
  ok("Ctrl+S increments save sequence and clears dirty", seqAfter === seqBefore + 1 && b.host.dirty === 0 && ex.lila_ui_editor_dirty() === 0,
    `seq ${seqBefore}->${seqAfter} dirty=${b.host.dirty}`);
  ok("exported TOML contains edited name/parent links", text.includes('name = "Player"') && text.includes('parent = "Player"'), text.slice(0, 200));
  ok("exported TOML contains edited position", text.includes("position = [40.0, 28.0, 0.0]"));
  ok("exported TOML contains edited rotation in degrees (45.0)", text.includes("rotation = [0.0, 0.0, 45.0]"));
  ok("exported TOML contains edited scale", text.includes("scale = [2.5, 1.5, 1.0]"));
  ok("exported TOML contains edited colour #FF8800", text.includes('color = "#FF8800"'));
  if (outPath) fs.writeFileSync(outPath, text);
}

// [7] selection state + editor UI state stay out of hashed c.mem
{
  // Load a fresh copy and compare the state hash before and after click/focus/
  // typing that only changes UI state (no valid node edit yet: empty text sets 0
  // only when typed; here just select/focus/save).
  const baseRun = await boot();
  baseRun.tick(5); // same total frame count as the UI-only run below
  const h0 = BigInt.asUintN(64, BigInt(baseRun.ex.lila_state_hash()));
  const c = await boot();
  c.tick(1);
  click(c, 5, 1 + (40 / 3) * 1.5); // select Child (click only, no gameplay input)
  c.tick(1);
  click(c, 30, 1 + 29 * ((2 + 0.5) / 5)); // choose ROTATION field
  c.tick(1);
  click(c, 30, 35); // focus value box
  c.tick(2);
  const h1 = BigInt.asUintN(64, BigInt(c.ex.lila_state_hash()));
  ok("tree selection/field/focus UI state does not change the state hash", h0 === h1, `0x${h0.toString(16)} vs 0x${h1.toString(16)}`);
  // Now edit and confirm the scene entity fields do change the hash.
  click(c, 5, 1 + (40 / 3) * 0.5); c.tick(1);
  setField(c, 1, "33,32,0");
  const h2 = BigInt.asUintN(64, BigInt(c.ex.lila_state_hash()));
  ok("editing a scene node transform changes the state hash", h2 !== h1, `0x${h1.toString(16)} vs 0x${h2.toString(16)}`);
}

console.log(`editor app checks: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
