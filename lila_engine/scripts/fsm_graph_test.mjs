// fsm_graph_test.mjs — Slice 6a Node synthetic-DOM gate for the FSM graph editor.
// Drives the real editor cart through web/editor_host.js + web/ui_host.js against
// web/lila.wasm and proves:
//   (c) the live FSM current state reaches the graph box highlight (pixels),
//   (d) editing a transition trigger in the inspector changes sim behaviour on
//       the next tick (clean fsm_prev does nothing; edited fsm_prev fires),
//   (e) changing graph node positions/pan changes 0 bytes of hashed c.mem,
//   plus graph selection (state and transition), pan (middle drag + named
//   action), graph dirty marking, and trigger edit.
// Usage: node scripts/fsm_graph_test.mjs --wasm <path> --cart <path> [--sabotage]
import fs from "node:fs";
import { createWebInput } from "../web/input_actions.js";
import { createEditorHost } from "../web/editor_host.js";

const argv = process.argv.slice(2);
let sabotage = false;
for (const a of argv) if (a === "--sabotage") sabotage = true;
if (sabotage) console.log("SABOTAGE fsm-graph landed: graph highlight expectation shifted state 1 -> 2");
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
function keyDown(b, code, key) { b.win.dispatch("keydown", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, repeat: false }); }
function keyUp(b, code, key) { b.win.dispatch("keyup", { code, key: key || code, ctrlKey: false, shiftKey: false, altKey: false, metaKey: false, repeat: false }); }
function tapAction(b, code) { keyDown(b, code, code); b.tick(1); keyUp(b, code, code); b.tick(1); }
function panelPx(b, ux, uy) {
  // Logical layout coords (same coords hit-testing and node positions use)
  // map to the 64x48 framebuffer by W/game_w = 0.5, H/game_h = 0.5.
  const fr = b.host.uiHost.readFrameRgba();
  const x = Math.round(ux * 0.5), y = Math.round(uy * 0.5);
  const i = (y * 64 + x) * 4;
  return { rgb: [fr.bytes[i], fr.bytes[i + 1], fr.bytes[i + 2]], xy: [x, y] };
}
const isCurrent = (rgb) => rgb[0] >= 250 && rgb[1] >= 210 && rgb[2] <= 40;   // (1.0,0.85,0.10) -> 255,217,26
const isIdle = (rgb) => rgb[0] <= 70 && rgb[1] >= 70 && rgb[1] <= 100 && rgb[2] >= 120 && rgb[2] <= 150; // 56,82,133
const isSelected = (rgb) => rgb[0] >= 70 && rgb[0] <= 90 && rgb[1] >= 205 && rgb[2] >= 245; // 77,217,255

const b = await boot();
b.tick(2);
const g0 = b.host.fsmGraph();
ok("(graph) 3 state boxes at stored positions [[17,8],[17,20],[17,32]], no selection, clean",
  g0.nodes.map((n) => [Math.round(n[0]), Math.round(n[1])].join(",")).join(" ") === "17,8 17,20 17,32" &&
  g0.selKind === 0 && g0.selIndex === -1 && g0.dirty === 0, JSON.stringify(g0));

// Initial highlight: state 0 is current (yellow), states 1/2 idle blue.
const p0a = panelPx(b, 17, 8), p1a = panelPx(b, 17, 20), p2a = panelPx(b, 17, 32);
ok("(c) initial current state 0 highlights box 0 yellow, boxes 1/2 idle blue",
  isCurrent(p0a.rgb) && isIdle(p1a.rgb) && isIdle(p2a.rgb),
  `state0=${p0a.rgb}@${p0a.xy} state1=${p1a.rgb}@${p1a.xy} state2=${p2a.rgb}@${p2a.xy}`);

// Click state 1 box -> state selection + selected fill cyan.
click(b, 17, 20); b.tick(2);
const gs = b.host.fsmGraph();
const p1s = panelPx(b, 17, 20);
ok("click state box selects state 1 (selKind=1, selIndex=1) and draws selected fill",
  gs.selKind === 1 && gs.selIndex === 1 && isSelected(p1s.rgb),
  `selKind=${gs.selKind} selIndex=${gs.selIndex} rgb=${p1s.rgb}`);

// Click transition 0 arrow (vertical segment midpoint (17,14)) -> edge 0 selection.
click(b, 17, 14); b.tick(2);
const ge = b.host.fsmGraph();
ok("click transition arrow selects transition 0 (selKind=2, selIndex=0)",
  ge.selKind === 2 && ge.selIndex === 0 && ge.dirty === 0,
  `selKind=${ge.selKind} selIndex=${ge.selIndex} dirty=${ge.dirty}`);

// Inspector field 0 shows the trigger of transition 0; edit it to fsm_prev.
click(b, 30, 1 + 29 * (0.5 / 5)); b.tick(1); // select inspector row 0 (trigger)
click(b, 30, 35); b.tick(1);                 // focus value text box
const len0 = b.ex.lila_ui_text_len(2);
let txt0 = "";
for (let i = 0; i < len0; i++) txt0 += String.fromCharCode(b.ex.lila_ui_text_char_at(2, i));
keyDown(b, "", "End"); keyUp(b, "", "End");
for (let i = 0; i < len0 + 1; i++) { keyDown(b, "", "Backspace"); keyUp(b, "", "Backspace"); }
for (const ch of "fsm_prev") { keyDown(b, "", ch); keyUp(b, "", ch); }
b.tick(2);
const ged = b.host.fsmGraph();
ok("editing transition trigger in inspector (field 0: fsm_next -> fsm_prev) marks graph dirty",
  txt0 === "fsm_next" && ged.dirty === 1 && b.ex.lila_ui_fsm_dirty() === 1,
  `before='${txt0}' dirty=${ged.dirty} export_dirty=${b.ex.lila_ui_fsm_dirty()}`);

// Prove the edit changes sim behaviour on the next tick: fsm_prev (KeyR) now
// fires transition 0 (idle -> run). Blur the text box via the tree first.
click(b, 5, 1 + (40 / 3) * 0.5); b.tick(1);
const focusAfterBlur = b.ex.lila_ui_focus_kind();
tapAction(b, "KeyR");
const p0r = panelPx(b, 17, 8), p1r = panelPx(b, 17, 20);
const editedTarget = sabotage ? 2 : 1; // anti-vacuous: sabotaged expectation must fail
const editedState = isCurrent(p1r.rgb) ? 1 : (isCurrent(p0r.rgb) ? 0 : -1);
ok("(d) after trigger edit, fsm_prev fires idle->run on the next tick (state 1 highlighted)",
  focusAfterBlur === 7 && editedState === editedTarget,
  `focusKind=${focusAfterBlur} highlighted=${editedState} expected=${editedTarget} p0=${p0r.rgb} p1=${p1r.rgb}`);
ok("(c) current state moved from box 0 to box 1: box 0 returns to idle blue, box 1 becomes yellow",
  isIdle(p0r.rgb) && isCurrent(p1r.rgb),
  `state0=${p0r.rgb}@${p0r.xy} state1=${p1r.rgb}@${p1r.xy}`);

// Clean boot: fsm_prev is not bound to transition 0, so pressing KeyR leaves state 0 current.
const c = await boot(); c.tick(2);
tapAction(c, "KeyR");
const p0c = panelPx(c, 17, 8), p1c = panelPx(c, 17, 20);
ok("control: clean graph fsm_prev (KeyR) does not change state (still state 0 yellow, state 1 blue)",
  isCurrent(p0c.rgb) && isIdle(p1c.rgb), `state0=${p0c.rgb} state1=${p1c.rgb}`);

// fsm_next (KeyF) on a clean boot reaches the graph highlight state 1.
const d = await boot(); d.tick(2);
tapAction(d, "KeyF");
const p0d = panelPx(d, 17, 8), p1d = panelPx(d, 17, 20);
ok("(c) fsm_next (KeyF) from idle highlights state 1 on the graph (state0 blue, state1 yellow)",
  isIdle(p0d.rgb) && isCurrent(p1d.rgb), `state0=${p0d.rgb} state1=${p1d.rgb}`);

// Pan: middle-button drag and named action move node positions.
const e = await boot(); e.tick(2);
const beforePan = e.host.fsmGraph().nodes[0].map((v) => Math.round(v * 10) / 10);
const cs = clientFor(17, 20);
e.panel.dispatch("pointerdown", { pointerId: 2, pointerType: "mouse", clientX: cs.clientX, clientY: cs.clientY, button: 1, buttons: 4 });
e.win.dispatch("pointermove", { pointerId: 2, pointerType: "mouse", clientX: cs.clientX + 25, clientY: cs.clientY + 12.5, button: 1, buttons: 4 });
e.win.dispatch("pointerup", { pointerId: 2, pointerType: "mouse", clientX: cs.clientX + 25, clientY: cs.clientY + 12.5, button: 1, buttons: 0 });
e.tick(1);
const dragNodes = e.host.fsmGraph().nodes[0].map((v) => Math.round(v * 10) / 10);
tapAction(e, "KeyA"); // graph_pan_left named action: -1 logical unit x
const leftNodes = e.host.fsmGraph().nodes[0].map((v) => Math.round(v * 10) / 10);
ok("pan works via middle drag (+4,+2 logical) and named action graph_pan_left (-1,0)",
  dragNodes[0] === beforePan[0] + 4 && dragNodes[1] === beforePan[1] + 2 &&
  leftNodes[0] === dragNodes[0] - 1 && leftNodes[1] === dragNodes[1],
  `before=${beforePan} drag=${dragNodes} action=${leftNodes}`);

// (e) Node positions / pan change 0 bytes of hashed state.
const baseFn = await boot(); baseFn.tick(8); // boot already ran 1 frame -> 9 total
const baseHash = BigInt.asUintN(64, BigInt(baseFn.ex.lila_state_hash()));
const msize = baseFn.ex.lila_mem_size(), mptr = baseFn.ex.lila_mem_ptr();
const baseMem = new Uint8Array(baseFn.ex.memory.buffer, mptr, msize).slice();
const movedFn = await boot();
movedFn.ex.lila_ui_fsm_set_node(0, 30.0, 10.0);
movedFn.ex.lila_ui_fsm_set_node(1, 30.0, 22.0);
movedFn.ex.lila_ui_fsm_set_node(2, 30.0, 34.0);
movedFn.host.panGraph(4, 2);
movedFn.tick(8);
const movedHash = BigInt.asUintN(64, BigInt(movedFn.ex.lila_state_hash()));
const movedMem = new Uint8Array(movedFn.ex.memory.buffer, movedFn.ex.lila_mem_ptr(), msize);
let diffBytes = 0;
for (let i = 0; i < msize; i++) if (baseMem[i] !== movedMem[i]) diffBytes++;
const movedNodes = movedFn.host.fsmGraph().nodes.map((n) => [Math.round((n[0] - 4) * 10) / 10, Math.round((n[1] - 2) * 10) / 10]);
ok("(e) changing graph node positions/pan changes 0 bytes of hashed c.mem",
  movedNodes[0].join(",") === "30,10" && movedNodes[1].join(",") === "30,22" && movedNodes[2].join(",") === "30,34" &&
  movedHash === baseHash && diffBytes === 0,
  `nodes=${JSON.stringify(movedNodes)} hash_base=0x${baseHash.toString(16)} hash_moved=0x${movedHash.toString(16)} diff_bytes=${diffBytes}/${msize}`);

console.log(`fsm graph checks: ${pass} passed / ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
