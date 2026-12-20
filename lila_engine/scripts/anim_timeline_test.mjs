// scripts/anim_timeline_test.mjs — Slice 6b Node synthetic-DOM gate for the
// animation timeline editor. Drives web/editor_host.js + web/ui_host.js against
// web/lila.wasm + web/editor_kit.libyte and proves:
//   (d) dragging a keyframe changes hashed keyframe state and the next-tick sim
//       output (viewport pixels + state hash vs an untouched control), and
//       Ctrl+Z restores the exact old keyframe tick/value and next-tick state;
//   (e) selecting a keyframe and moving the playhead change 0 hashed bytes;
//   plus timeline layout/playhead outside c.mem, inspector value edit + undo.
// Usage: node scripts/anim_timeline_test.mjs --wasm <path> --cart <path> [--sabotage]
import fs from "node:fs";
import { createWebInput } from "../web/input_actions.js";
import { createEditorHost } from "../web/editor_host.js";

const argv = process.argv.slice(2);
let sabotage = false;
for (const a of argv) if (a === "--sabotage") sabotage = true;
if (sabotage) console.log("SABOTAGE anim-timeline landed: dragged keyframe tick expectation shifted 2 -> 5");
const wasmBytes = fs.readFileSync(argv[argv.indexOf("--wasm") + 1] || "web/lila.wasm");
const cartBytes = fs.readFileSync(argv[argv.indexOf("--cart") + 1] || "web/editor_kit.libyte");

class MockTarget {
  constructor() { this.listeners = new Map(); }
  addEventListener(type, fn) { if (!this.listeners.has(type)) this.listeners.set(type, []); this.listeners.get(type).push(fn); }
  removeEventListener(type, fn) { const l = this.listeners.get(type); if (l) this.listeners.set(type, l.filter((f) => f !== fn)); }
  dispatch(type, props = {}) {
    const ev = { type, defaultPrevented: false, preventDefault() { this.defaultPrevented = true; }, ...props };
    for (const fn of [...(this.listeners.get(type) || [])]) fn(ev);
    return ev;
  }
}
class MockCanvas extends MockTarget {
  constructor(rect = { left: 20, top: 30, width: 400, height: 300 }) {
    super(); this.rect = { ...rect }; this.width = 64; this.height = 48;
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
  if (cond) { pass++; console.log(`PASS: ${name}${detail ? " [" + detail + "]" : ""}`); }
  else { fail++; console.log(`FAIL: ${name}${detail ? " — " + detail : ""}`); }
}

async function boot() {
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const ex = instance.exports;
  const bp = ex.lila_blob_ptr();
  new Uint8Array(ex.memory.buffer, bp, cartBytes.length).set(cartBytes);
  if (ex.lila_init(bp, cartBytes.length) !== 0) throw new Error("lila_init failed");
  const win = new MockWindow(), panel = new MockCanvas(), viewport = new MockCanvas();
  const input = createWebInput({ getGamepads: () => [] });
  const host = createEditorHost({ panelCanvas: panel, viewportCanvas: viewport, exports: ex, input, window: win, onSave() {} });
  host.attach();
  host.frame();
  return {
    ex, win, panel, viewport, input, host,
    tick(n = 1) { for (let i = 0; i < n; i++) host.frame(); },
  };
}
function clientFor(ux, uy) { return { clientX: 20 + (ux / 64) * 400, clientY: 30 + (uy / 48) * 300 }; }
function click(b, ux, uy) {
  const c = clientFor(ux, uy);
  b.panel.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointerup", { pointerId: 1, pointerType: "mouse", clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 0 });
}
function drag(b, ux0, uy0, ux1, uy1) {
  const c0 = clientFor(ux0, uy0), c1 = clientFor(ux1, uy1);
  b.panel.dispatch("pointerdown", { pointerId: 1, pointerType: "mouse", clientX: c0.clientX, clientY: c0.clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointermove", { pointerId: 1, pointerType: "mouse", clientX: c1.clientX, clientY: c1.clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointerup", { pointerId: 1, pointerType: "mouse", clientX: c1.clientX, clientY: c1.clientY, button: 0, buttons: 0 });
}
function keyDown(b, code, key, extra = {}) { b.win.dispatch("keydown", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, repeat: false, ...extra }); }
function keyUp(b, code, key, extra = {}) { b.win.dispatch("keyup", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, ...extra }); }
function tapUndo(b) {
  keyDown(b, "ControlLeft", "Control");
  keyDown(b, "KeyZ", "z", { ctrlKey: true });
  b.tick(1);
  keyUp(b, "KeyZ", "z", { ctrlKey: true });
  keyUp(b, "ControlLeft", "Control");
  b.tick(1);
}
function typeChar(b, ch) { keyDown(b, "", ch); keyUp(b, "", ch); }
function clearTextBox(b) {
  const len = b.ex.lila_ui_text_len(2);
  for (let i = 0; i < len + 1; i++) { keyDown(b, "", "Backspace"); keyUp(b, "", "Backspace"); }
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
function pixelDiff(a, b) {
  if (!a || !b || a.bytes.length !== b.bytes.length) return -1;
  let n = 0;
  for (let i = 0; i < a.bytes.length; i += 4) {
    if (a.bytes[i] !== b.bytes[i] || a.bytes[i + 1] !== b.bytes[i + 1] || a.bytes[i + 2] !== b.bytes[i + 2]) n++;
  }
  return n;
}
const hashHex = (ex) => BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).padStart(16, "0");
function memBytes(ex) {
  const base = ex.lila_mem_ptr(), used = ex.lila_sim_used();
  return new Uint8Array(ex.memory.buffer, base, used).slice();
}
function byteDiff(a, b) {
  if (!a || !b || a.length !== b.length) return -1;
  let n = 0;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) n++;
  return n;
}
const tickX = (tick) => 24 + 1 + (tick / 12) * 39; // q.x + 1 + tick/dur*(q.w-1?) refined below
const rowY = (row) => 42 + (row + 0.5) * 2.5;       // 2 tracks in y=42..47
// timelineTickX in runtime: q.x + 1 + tick/dur * (q.w - 2) = 25 + tick/12*37
const tX = (tick) => 25 + (tick / 12) * 37;
void tickX;

// [1] Timeline layout/metadata lives outside c.mem; initial clip state.
{
  const b = await boot();
  const tl = b.host.animTimeline();
  ok("(layout) timeline reports 2 tracks, 8 keyframes, duration 12, 2 rows of ticks/values",
    tl.trackCount === 2 && tl.keyframes.length === 8 && tl.duration === 12 &&
    tl.keyframes.map((k) => k.tick).join(",") === "0,4,9,12,0,4,9,12" &&
    tl.keyframes.map((k) => k.value.toFixed(2)).join(",") === "1.00,3.00,1.50,1.00,0.00,6.00,2.00,0.00",
    JSON.stringify(tl));
  const playhead0 = tl.playhead;
  b.tick(3);
  const tl2 = b.host.animTimeline();
  ok("(layout) playhead tracks the current sim tick while the timeline runs",
    playhead0 === 1 && tl2.playhead === 4, `playhead ${playhead0} -> ${tl2.playhead}`);
}

// [2] (e) Selecting a keyframe and moving the playhead change 0 hashed bytes.
{
  const b = await boot();
  b.ex.lila_timetravel_enable();
  b.ex.lila_timetravel_pause();
  b.tick(1);
  const h0 = hashHex(b.ex);
  const mem0 = memBytes(b.ex);
  click(b, tX(4), rowY(0)); // select keyframe 1 (tick 4, track h)
  b.tick(1);
  const tlSel = b.host.animTimeline();
  const h1 = hashHex(b.ex);
  const mem1 = memBytes(b.ex);
  const moved = b.host.setAnimPlayhead(9);
  const tlPh = b.host.animTimeline();
  const h2 = hashHex(b.ex);
  const mem2 = memBytes(b.ex);
  const dSel = byteDiff(mem0, mem1), dPh = byteDiff(mem1, mem2);
  ok("(e) clicking keyframe 1 selects it (selKind=1 selIndex=1) and changes 0 hashed bytes",
    tlSel.selKind === 1 && tlSel.selIndex === 1 && h1 === h0 && dSel === 0,
    `selKind=${tlSel.selKind} selIndex=${tlSel.selIndex} hash ${h0} -> ${h1} diff_bytes=${dSel}/${mem0.length}`);
  ok("(e) moving the playhead to tick 9 changes 0 hashed bytes",
    moved === true && tlPh.playhead === 9 && h2 === h1 && dPh === 0,
    `playhead=${tlPh.playhead} hash ${h1} -> ${h2} diff_bytes=${dPh}/${mem1.length}`);
}

// [3] (d) Dragging keyframe 1 tick 4 -> 2 changes next-tick sim output; undo restores.
{
  const base = await boot();
  const ed = await boot();
  base.tick(1); // tick 2
  ed.tick(1);   // tick 2
  const beforeHash = hashHex(ed.ex);
  const beforeKey = ed.host.animTimeline().keyframes[5];
  // Drag keyframe 5 (row 1 = channel y, tick 4) to tick 2.
  drag(ed, tX(4), rowY(1), tX(2), rowY(1));
  const afterUpDrag = ed.ex.lila_ui_anim_drag_active();
  ed.tick(1); // demo update writes the dragged tick into hashed __anim_tick; sim advances to tick 3
  const afterDragTl = ed.host.animTimeline();
  const undoSteps = ed.ex.lila_ui_undo_steps(), undoCursor = ed.ex.lila_ui_undo_cursor();
  const expectedTick = sabotage ? 5 : 2; // anti-vacuous: sabotaged expectation must fail
  ok("(d) drag moves keyframe 5 tick 4 -> 2 in the timeline and marks the editor dirty",
    afterDragTl.keyframes[5].tick === expectedTick && ed.host.animTimeline().selIndex === 5 && ed.host.dirty === 1,
    `tick=${afterDragTl.keyframes[5].tick} expected=${expectedTick} selIndex=${afterDragTl.selIndex} dirty=${ed.host.dirty} dragActiveAfterUp=${afterUpDrag} undo=${undoCursor}/${undoSteps}`);
  ok("(d) the dragged keyframe reaches hashed state (state hash changes)",
    hashHex(ed.ex) !== beforeHash, `hash ${beforeHash} -> ${hashHex(ed.ex)}`);
  // Advance both to tick 4: the sim now samples the edited keyframe.
  base.tick(2);
  ed.tick(1);
  const baseShot = captureMosaic(base.ex);
  const edShot = captureMosaic(ed.ex);
  const dPix = pixelDiff(baseShot, edShot);
  const simDiff = hashHex(base.ex) !== hashHex(ed.ex);
  ok("(d) next-tick sim output differs from the untouched control (pixels + state hash)",
    dPix > 0 && simDiff, `pixels=${dPix} baseHash=${hashHex(base.ex)} draggedHash=${hashHex(ed.ex)}`);
  // Undo through the existing stack: keyframe tick/value restored exactly.
  tapUndo(ed);
  const undoneTl = ed.host.animTimeline();
  ok("(d) Ctrl+Z restores the exact old keyframe tick/value (4 and 6.00)",
    undoneTl.keyframes[5].tick === beforeKey.tick && Math.abs(undoneTl.keyframes[5].value - beforeKey.value) < 1e-6,
    `tick=${undoneTl.keyframes[5].tick} value=${undoneTl.keyframes[5].value} old=${beforeKey.tick}/${beforeKey.value} undo=${ed.ex.lila_ui_undo_cursor()}/${ed.ex.lila_ui_undo_steps()} beforeUndo=${undoCursor}/${undoSteps}`);
  // tapUndo advanced ed two frames; catch the untouched control up to the same
  // tick, then one clean tick so both input edge arrays are back to idle.
  base.tick(2);
  base.tick(1); ed.tick(1);
  const restorePix = pixelDiff(captureMosaic(base.ex), captureMosaic(ed.ex));
  ok("(d) after undo the next-tick state matches the untouched control exactly",
    restorePix === 0 && hashHex(base.ex) === hashHex(ed.ex),
    `pixels=${restorePix} baseHash=${hashHex(base.ex)} undoneHash=${hashHex(ed.ex)}`);
}

// [4] Inspector value edit works and undo restores the exact old value.
{
  const b = await boot();
  b.tick(1);
  click(b, tX(4), rowY(0)); // select keyframe 1: tick 4, value 2.5
  b.tick(1);
  // field list ctl 1 has 2 rows TICK|VALUE; row 1 = VALUE.
  click(b, 30, 1 + 29 * ((1 + 0.5) / 2));
  b.tick(1);
  click(b, 30, 35); // value text ctl 2
  b.tick(1);
  keyDown(b, "", "End"); keyUp(b, "", "End");
  clearTextBox(b);
  for (const ch of "3.5") typeChar(b, ch);
  b.tick(2);
  const edited = b.host.animTimeline();
  const v = edited.keyframes[1].value;
  ok("(value) inspector VALUE edit changes keyframe 1 value 3.00 -> 3.50 in hashed state",
    Math.abs(v - 3.5) < 1e-6, `value=${v}`);
  tapUndo(b);
  const back = b.host.animTimeline().keyframes[1].value;
  ok("(value) Ctrl+Z restores the exact old keyframe value 3.00",
    Math.abs(back - 3.0) < 1e-6, `value=${back}`);
}

console.log(`anim timeline checks: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
