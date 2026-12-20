// ui_host_test.mjs — Slice 3a Node synthetic-DOM gate for web/ui_host.js.
//
// No real browser is available here. This script constructs minimal DOM-like
// EventTarget objects (mock window/canvas with getBoundingClientRect, DPR,
// pointer capture calls and client coordinates), dispatches synthetic pointer,
// wheel, key, touch, resize, focus and blur events into web/ui_host.js, and
// checks the Wasm UI control state through the new lila_ui_* exports.
//
// Usage:
//   node scripts/ui_host_test.mjs --wasm <path> --cart <path> [--sabotage]

import fs from "node:fs";
import path from "node:path";
import { createWebInput } from "../web/input_actions.js";
import { createUiHost } from "../web/ui_host.js";

const argv = process.argv.slice(2);
let wasmPath = null;
let cartPath = null;
let sabotageMode = false;
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--wasm") wasmPath = argv[++i];
  else if (argv[i] === "--cart") cartPath = argv[++i];
  else if (argv[i] === "--sabotage") sabotageMode = true;
}
if (!wasmPath || !cartPath) {
  console.error("usage: node scripts/ui_host_test.mjs --wasm <path> --cart <path> [--sabotage]");
  process.exit(2);
}
const wasmBytes = fs.readFileSync(wasmPath);
const cartBytes = fs.readFileSync(cartPath);

class MockTarget {
  constructor() {
    this.listeners = new Map();
  }
  addEventListener(type, fn, options) {
    if (!this.listeners.has(type)) this.listeners.set(type, []);
    this.listeners.get(type).push(fn);
  }
  removeEventListener(type, fn) {
    const list = this.listeners.get(type);
    if (list) this.listeners.set(type, list.filter((f) => f !== fn));
  }
  dispatch(type, props = {}) {
    const ev = {
      type,
      defaultPrevented: false,
      preventDefault() {
        this.defaultPrevented = true;
      },
      ...props,
    };
    for (const fn of [...(this.listeners.get(type) || [])]) fn(ev);
    return ev;
  }
}

class MockCanvas extends MockTarget {
  constructor(rect) {
    super();
    this.rect = { ...rect };
    this.width = 64;
    this.height = 48;
    this.captureCalls = [];
    this.releaseCalls = [];
  }
  getBoundingClientRect() {
    return { ...this.rect };
  }
  setPointerCapture(id) {
    this.captureCalls.push(id);
  }
  releasePointerCapture(id) {
    this.releaseCalls.push(id);
  }
}

class MockWindow extends MockTarget {
  constructor() {
    super();
    this.innerWidth = 1024;
    this.innerHeight = 768;
    this.devicePixelRatio = 1;
  }
}

let pass = 0;
let fail = 0;
function ok(name, cond, detail = "") {
  if (cond) {
    pass++;
    console.log(`PASS: ${name}`);
  } else {
    fail++;
    console.log(`FAIL: ${name}${detail ? " — " + detail : ""}`);
  }
}
function near(a, b, eps = 1e-4) {
  return Math.abs(a - b) <= eps;
}
function clientFor(rect, ux, uy) {
  return {
    clientX: rect.left + (ux / 64) * rect.width,
    clientY: rect.top + (uy / 48) * rect.height,
  };
}

async function boot({ rect, dpr = 1, sabotageScale = false }) {
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const ex = instance.exports;
  const bp = ex.lila_blob_ptr();
  new Uint8Array(ex.memory.buffer, bp, cartBytes.length).set(cartBytes);
  const rc = ex.lila_init(bp, cartBytes.length);
  if (rc !== 0) throw new Error(`lila_init rc=${rc}`);
  ex.lila_frame(); // layout pass + first drawn UI frame

  const win = new MockWindow();
  win.devicePixelRatio = dpr;
  const canvas = new MockCanvas(rect);
  const input = createWebInput({ getGamepads: () => [] });
  let dprVal = dpr;
  const host = createUiHost({
    canvas,
    window: win,
    exports: ex,
    input,
    getDpr: () => dprVal,
    sabotageScale,
  });
  host.attach();
  return {
    ex,
    win,
    canvas,
    input,
    host,
    setDpr(v) {
      dprVal = v;
      win.devicePixelRatio = v;
    },
  };
}

function dispatchClick(b, ux, uy, pointerId = 1, pointerType = "mouse") {
  const c = clientFor(b.canvas.rect, ux, uy);
  b.canvas.dispatch("pointerdown", { pointerId, pointerType, clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointerup", { pointerId, pointerType, clientX: c.clientX, clientY: c.clientY, button: 0, buttons: 0 });
}

if (sabotageMode) {
  // The host prints "SABOTAGE ui-scale landed" on attach (first stdout line).
  // The coordinate check below is expected to MISS, making this mode exit 1;
  // the shell gate asserts the notice line first and the non-zero exit.
  const b = await boot({ rect: { left: 20, top: 30, width: 400, height: 300 }, dpr: 1, sabotageScale: true });
  dispatchClick(b, 16, 5.5);
  const focus = b.ex.lila_ui_focus();
  const open = b.ex.lila_ui_select_open(0);
  console.log(`sabotage click result: focus=${focus} select_open=${open} (expected miss)`);
  process.exit(focus === 0 && open === 1 ? 0 : 1);
}

// ---------------------------------------------------------------------------
// [1] click lands on expected control at 3 window sizes x 2 device pixel ratios
// ---------------------------------------------------------------------------
const sizes = [
  { name: "window 640x480 / canvas 320x240", rect: { left: 20, top: 30, width: 320, height: 240 }, dprs: [1, 2] },
  { name: "window 1024x768 / canvas 512x384", rect: { left: 100, top: 60, width: 512, height: 384 }, dprs: [1, 2] },
  { name: "window 800x600 / canvas 400x300", rect: { left: 0, top: 0, width: 400, height: 300 }, dprs: [1, 2] },
];

let frameChecked = false;
for (const sz of sizes) {
  for (const dpr of sz.dprs) {
    const b = await boot({ rect: sz.rect, dpr });
    const ex = b.ex;
    const backingOk =
      b.canvas.width === Math.max(1, Math.round(sz.rect.width * dpr)) &&
      b.canvas.height === Math.max(1, Math.round(sz.rect.height * dpr));

    if (!frameChecked) {
      const fr = b.host.readFrameRgba();
      let nonBg = 0;
      let alphaBad = 0;
      if (fr && fr.bytes) {
        const bg = [fr.bytes[0], fr.bytes[1], fr.bytes[2]];
        for (let i = 0; i < fr.bytes.length; i += 4) {
          if (fr.bytes[i + 3] !== 255) alphaBad++;
          if (fr.bytes[i] !== bg[0] || fr.bytes[i + 1] !== bg[1] || fr.bytes[i + 2] !== bg[2]) nonBg++;
        }
      }
      ok(
        "Wasm UI frame export is 64x48 RGBA and non-blank",
        !!fr && fr.width === 64 && fr.height === 48 && fr.bytes.length === 64 * 48 * 4 && alphaBad === 0 && nonBg > 500,
        fr ? `width=${fr.width} height=${fr.height} nonBg=${nonBg} alphaBad=${alphaBad}` : "null frame"
      );
      frameChecked = true;
    }

    // select (ctl 0) at (16, 5.5): click opens, click again closes.
    dispatchClick(b, 16, 5.5, 1);
    const selOpen = ex.lila_ui_select_open(0) === 1 && ex.lila_ui_focus() === 0;
    dispatchClick(b, 16, 5.5, 1);
    const selClosed = ex.lila_ui_select_open(0) === 0;

    // tabs (ctl 4) third segment at (25.33, 43) -> tab index 2.
    dispatchClick(b, 25.33, 43, 1);
    const tabsOk = ex.lila_ui_focus() === 4 && ex.lila_ui_tab_index(4) === 2;

    // slider (ctl 5, rect 32..52) at 3/4 = x47 -> value 0.75.
    dispatchClick(b, 47, 26, 1);
    const sliderOk = ex.lila_ui_focus() === 5 && near(ex.lila_ui_slider(5), 0.75);

    ok(
      `click lands on expected controls at ${sz.name}, DPR ${dpr}`,
      backingOk && selOpen && selClosed && tabsOk && sliderOk,
      `backing=${b.canvas.width}x${b.canvas.height} selOpen=${selOpen} selClosed=${selClosed} tabs=${tabsOk} slider=${sliderOk}`
    );
  }
}

// ---------------------------------------------------------------------------
// [2] wheel over scroll moves it; wheel outside scroll / outside canvas is inert
// ---------------------------------------------------------------------------
{
  const rect = { left: 10, top: 20, width: 400, height: 300 };
  const b = await boot({ rect, dpr: 1 });
  const ex = b.ex;
  const cScroll = clientFor(rect, 16, 15.5);
  const before = ex.lila_ui_scroll(1);
  b.canvas.dispatch("wheel", { clientX: cScroll.clientX, clientY: cScroll.clientY, deltaY: rect.height / 2, deltaMode: 0 });
  const afterScrollWheel = ex.lila_ui_scroll(1);
  const max = ex.lila_ui_scroll_max(1);
  ok(
    "wheel over scroll container moves it",
    afterScrollWheel > before && afterScrollWheel <= max + 1e-4,
    `before=${before} after=${afterScrollWheel} max=${max}`
  );

  const cSelect = clientFor(rect, 16, 5.5);
  b.canvas.dispatch("wheel", { clientX: cSelect.clientX, clientY: cSelect.clientY, deltaY: rect.height / 2, deltaMode: 0 });
  const afterOther = ex.lila_ui_scroll(1);
  ok(
    "wheel over a non-scroll control does nothing",
    near(afterOther, afterScrollWheel, 1e-6),
    `scroll=${afterOther} expected=${afterScrollWheel}`
  );

  b.canvas.dispatch("wheel", { clientX: rect.left - 20, clientY: rect.top + 100, deltaY: rect.height / 2, deltaMode: 0 });
  const afterOutside = ex.lila_ui_scroll(1);
  ok(
    "wheel outside the canvas does nothing",
    near(afterOutside, afterScrollWheel, 1e-6),
    `scroll=${afterOutside} expected=${afterScrollWheel}`
  );
}

// ---------------------------------------------------------------------------
// [3] drag capture: owner survives leaving canvas; second finger ignored;
//     pointer up releases; next click lands.
// ---------------------------------------------------------------------------
{
  const rect = { left: 50, top: 40, width: 320, height: 240 };
  const b = await boot({ rect, dpr: 1 });
  const ex = b.ex;
  const start = clientFor(rect, 16, 15.5); // scroll container center
  const tabsPt = clientFor(rect, 25.33, 43);
  const sliderPt = clientFor(rect, 47, 26);

  b.canvas.dispatch("pointerdown", { pointerId: 7, pointerType: "mouse", clientX: start.clientX, clientY: start.clientY, button: 0, buttons: 1 });
  const cap0 = b.host.getCapture();
  const drag = b.win.dispatch("pointermove", { pointerId: 7, pointerType: "mouse", clientX: start.clientX, clientY: rect.top - 100, buttons: 1 });
  const afterOut = ex.lila_ui_scroll(1);
  const capOut = b.host.getCapture();
  ok(
    "drag keeps owner control after pointer leaves canvas",
    cap0.active && cap0.pointerId === 7 && cap0.ownerId === 1 && b.canvas.captureCalls.includes(7) &&
      capOut.active && capOut.pointerId === 7 && capOut.ownerId === 1 && afterOut > 0 && drag.defaultPrevented,
    `cap0=${JSON.stringify(cap0)} capOut=${JSON.stringify(capOut)} scroll=${afterOut}`
  );

  const tabBefore = ex.lila_ui_tab_index(4);
  const sliderBefore = ex.lila_ui_slider(5);
  b.canvas.dispatch("pointerdown", { pointerId: 8, pointerType: "touch", clientX: tabsPt.clientX, clientY: tabsPt.clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointermove", { pointerId: 8, pointerType: "touch", clientX: sliderPt.clientX, clientY: sliderPt.clientY, buttons: 1 });
  const capSecond = b.host.getCapture();
  const secondIgnored =
    capSecond.active && capSecond.pointerId === 7 && capSecond.ownerId === 1 &&
    ex.lila_ui_tab_index(4) === tabBefore && near(ex.lila_ui_slider(5), sliderBefore) &&
    !b.canvas.captureCalls.includes(8);
  b.win.dispatch("pointerup", { pointerId: 8, pointerType: "touch", clientX: sliderPt.clientX, clientY: sliderPt.clientY, buttons: 0 });
  const capSecondUp = b.host.getCapture();
  ok(
    "second finger cannot steal the captured owner",
    secondIgnored && capSecondUp.active && capSecondUp.pointerId === 7 && capSecondUp.ownerId === 1,
    `capSecond=${JSON.stringify(capSecond)} capSecondUp=${JSON.stringify(capSecondUp)} tab=${ex.lila_ui_tab_index(4)} slider=${ex.lila_ui_slider(5)}`
  );

  b.win.dispatch("pointerup", { pointerId: 7, pointerType: "mouse", clientX: start.clientX, clientY: rect.top - 100, buttons: 0 });
  const capUp = b.host.getCapture();
  const released = !capUp.active && b.canvas.releaseCalls.includes(7);
  const scrollAtRelease = ex.lila_ui_scroll(1);
  b.canvas.dispatch("pointerdown", { pointerId: 9, pointerType: "mouse", clientX: tabsPt.clientX, clientY: tabsPt.clientY, button: 0, buttons: 1 });
  b.win.dispatch("pointerup", { pointerId: 9, pointerType: "mouse", clientX: tabsPt.clientX, clientY: tabsPt.clientY, buttons: 0 });
  ok(
    "pointer up releases owner capture and the next click lands",
    released && ex.lila_ui_focus() === 4 && ex.lila_ui_tab_index(4) === 2 && !b.host.getCapture().active &&
      near(ex.lila_ui_scroll(1), scrollAtRelease),
    `released=${released} cap=${JSON.stringify(b.host.getCapture())} focus=${ex.lila_ui_focus()} tab=${ex.lila_ui_tab_index(4)}`
  );
}

// ---------------------------------------------------------------------------
// [4] typing changes text, suppresses game actions, held key fires once,
//     action layer still works outside text, blur clears held keys.
// ---------------------------------------------------------------------------
{
  const rect = { left: 0, top: 0, width: 512, height: 384 };
  const b = await boot({ rect, dpr: 2 });
  const ex = b.ex;
  dispatchClick(b, 16, 25.5, 1); // text input (ctl 2)
  ok(
    "click focuses the text input",
    ex.lila_ui_focus() === 2 && ex.lila_ui_focus_is_text() === 1,
    `focus=${ex.lila_ui_focus()} isText=${ex.lila_ui_focus_is_text()}`
  );

  b.win.dispatch("keydown", { key: "a", code: "KeyA", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  const rawA = b.input.raw.keysLo;
  const lenA = ex.lila_ui_text_len(2);
  const chA = ex.lila_ui_text_char_at(2, 0);
  ok(
    "typing 'a' changes text and does not fire a game action",
    lenA === 1 && chA === 97 && rawA === 0 && ex.lila_ui_tab_index(4) === 0,
    `len=${lenA} ch=${chA} rawKeysLo=${rawA} tab=${ex.lila_ui_tab_index(4)}`
  );

  b.win.dispatch("keydown", { key: "a", code: "KeyA", repeat: true });
  b.win.dispatch("keydown", { key: "a", code: "KeyA", repeat: true });
  b.host.pollInput();
  ex.lila_frame();
  ok(
    "held key repeat does not double fire (typing changes text once)",
    ex.lila_ui_text_len(2) === 1 && ex.lila_ui_text_char_at(2, 0) === 97 && b.input.raw.keysLo === 0,
    `len=${ex.lila_ui_text_len(2)} raw=${b.input.raw.keysLo}`
  );
  b.win.dispatch("keyup", { key: "a", code: "KeyA" });

  // KeyE is bound to ui_tab_next when not typing; in a text box it must
  // insert 'e' and must NOT advance the tabs page.
  b.win.dispatch("keydown", { key: "e", code: "KeyE", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  ok(
    "typing 'e' does not fire the ui_tab_next game action",
    ex.lila_ui_text_len(2) === 2 && ex.lila_ui_text_char_at(2, 0) === 97 && ex.lila_ui_text_char_at(2, 1) === 101 &&
      ex.lila_ui_tab_index(4) === 0 && b.input.raw.keysLo === 0,
    `textLen=${ex.lila_ui_text_len(2)} tab=${ex.lila_ui_tab_index(4)} raw=${b.input.raw.keysLo}`
  );
  b.win.dispatch("keyup", { key: "e", code: "KeyE" });

  b.win.dispatch("keydown", { key: "Enter", code: "Enter", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  ok(
    "Enter in a text box submits through the text layer, not a raw action",
    ex.lila_ui_text_submitted(2) === 1 && b.input.raw.keysLo === 0 && b.input.raw.keysHi === 0,
    `submitted=${ex.lila_ui_text_submitted(2)} rawLo=${b.input.raw.keysLo} rawHi=${b.input.raw.keysHi}`
  );
  b.win.dispatch("keyup", { key: "Enter", code: "Enter" });

  b.win.dispatch("keydown", { key: "Backspace", code: "Backspace", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  ok(
    "Backspace edits the text box and does not set a raw action key",
    ex.lila_ui_text_len(2) === 1 && ex.lila_ui_text_char_at(2, 0) === 97 && b.input.raw.keysHi === 0,
    `textLen=${ex.lila_ui_text_len(2)} ch0=${ex.lila_ui_text_char_at(2, 0)} rawHi=${b.input.raw.keysHi}`
  );
  b.win.dispatch("keyup", { key: "Backspace", code: "Backspace" });

  // Blur while a key is held clears the held set, so the same key works again.
  b.win.dispatch("keydown", { key: "x", code: "KeyX", repeat: false });
  const lenX = ex.lila_ui_text_len(2);
  b.win.dispatch("blur", {});
  b.win.dispatch("keydown", { key: "x", code: "KeyX", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  ok(
    "window blur clears held keys and raw state",
    lenX === 2 && ex.lila_ui_text_len(2) === 3 && ex.lila_ui_text_char_at(2, 2) === 120 &&
      b.input.raw.keysLo === 0 && b.input.raw.keysHi === 0,
    `lenX=${lenX} lenAfter=${ex.lila_ui_text_len(2)} rawLo=${b.input.raw.keysLo}`
  );
  b.win.dispatch("keyup", { key: "x", code: "KeyX" });
}

{
  // Outside a text box the action layer still receives raw keys; a held game
  // action key fires once because repeated keydowns are ignored.
  const rect = { left: 30, top: 20, width: 400, height: 300 };
  const b = await boot({ rect, dpr: 1 });
  const ex = b.ex;
  dispatchClick(b, 16, 15.5, 1); // scroll control (ctl 1, not text)
  const focusBefore = ex.lila_ui_focus();
  b.win.dispatch("keydown", { key: "e", code: "KeyE", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  const tab1 = ex.lila_ui_tab_index(4);
  const rawE = (b.input.raw.keysLo & (1 << 4)) !== 0;
  b.win.dispatch("keydown", { key: "e", code: "KeyE", repeat: true });
  b.win.dispatch("keydown", { key: "e", code: "KeyE", repeat: true });
  b.host.pollInput();
  ex.lila_frame();
  const tabHeld = ex.lila_ui_tab_index(4);
  ok(
    "game action KeyE works outside text and a held key fires once",
    focusBefore === 1 && tab1 === 1 && rawE && tabHeld === 1,
    `focus=${focusBefore} tab=${tab1} rawE=${rawE} tabHeld=${tabHeld}`
  );
  b.win.dispatch("keyup", { key: "e", code: "KeyE" });
  b.host.pollInput();
  ex.lila_frame(); // register release frame
  b.win.dispatch("keydown", { key: "e", code: "KeyE", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  ok(
    "game action fires again after keyup and release frame",
    ex.lila_ui_tab_index(4) === 2,
    `tab=${ex.lila_ui_tab_index(4)}`
  );
  b.win.dispatch("keyup", { key: "e", code: "KeyE" });
  b.host.pollInput();
  ex.lila_frame();
  b.win.dispatch("keydown", { key: "Tab", code: "Tab", repeat: false });
  b.host.pollInput();
  ex.lila_frame();
  const tabFocus = ex.lila_ui_focus();
  const rawTab = (b.input.raw.keysHi & (1 << (43 - 32))) !== 0; // Tab bit 43 -> keysHi bit 11
  ok(
    "Tab action moves focus to the text input",
    tabFocus === 2 && rawTab,
    `focus=${tabFocus} rawTab=${rawTab}`
  );
  b.win.dispatch("keyup", { key: "Tab", code: "Tab" });
}

// ---------------------------------------------------------------------------
// [5] touch start/move/end drive controls; second touch ignored
// ---------------------------------------------------------------------------
{
  const rect = { left: 30, top: 20, width: 400, height: 300 };
  const b = await boot({ rect, dpr: 1 });
  const ex = b.ex;
  const touch = (id, c) => ({ identifier: id, clientX: c.clientX, clientY: c.clientY });
  const pStart = clientFor(rect, 42, 26); // slider fraction 0.5
  const pMove = clientFor(rect, 47, 26); // slider fraction 0.75
  const pOut = { clientX: rect.left + rect.width + 100, clientY: pMove.clientY }; // clamped to 1.0
  const pTabs = clientFor(rect, 25.33, 43);

  b.canvas.dispatch("touchstart", { touches: [touch(11, pStart)], changedTouches: [touch(11, pStart)] });
  const capStart = b.host.getCapture();
  const vStart = ex.lila_ui_slider(5);
  b.win.dispatch("touchmove", { touches: [touch(11, pMove)], changedTouches: [touch(11, pMove)] });
  const vMove = ex.lila_ui_slider(5);

  b.canvas.dispatch("touchstart", {
    touches: [touch(11, pMove), touch(12, pTabs)],
    changedTouches: [touch(12, pTabs)],
  });
  const capSecond = b.host.getCapture();
  const secondIgnored =
    capSecond.active && capSecond.touchId === 11 && capSecond.ownerId === 5 && ex.lila_ui_tab_index(4) === 0;
  b.win.dispatch("touchend", { touches: [touch(11, pMove)], changedTouches: [touch(12, pTabs)] });
  const capAfterSecondEnd = b.host.getCapture();

  b.win.dispatch("touchmove", { touches: [touch(11, pOut)], changedTouches: [touch(11, pOut)] });
  const vOut = ex.lila_ui_slider(5);
  b.win.dispatch("touchend", { touches: [], changedTouches: [touch(11, pOut)] });
  const capEnd = b.host.getCapture();
  ok(
    "touch start/move/end drive the slider and the second finger is ignored",
    capStart.active && capStart.touchId === 11 && capStart.ownerId === 5 &&
      near(vStart, 0.5) && near(vMove, 0.75) && secondIgnored &&
      capAfterSecondEnd.active && capAfterSecondEnd.touchId === 11 && capAfterSecondEnd.ownerId === 5 &&
      near(vOut, 1.0) && !capEnd.active,
    `vStart=${vStart} vMove=${vMove} vOut=${vOut} capStart=${JSON.stringify(capStart)} capSecond=${JSON.stringify(capSecond)} capEnd=${JSON.stringify(capEnd)}`
  );
}

// ---------------------------------------------------------------------------
// [6] resize keeps hit boxes correct and refits the backing store
// ---------------------------------------------------------------------------
{
  const rect1 = { left: 64, top: 48, width: 320, height: 240 };
  const b = await boot({ rect: rect1, dpr: 1 });
  const ex = b.ex;
  dispatchClick(b, 25.33, 43, 1); // tabs segment 3 at old size
  const beforeFocus = ex.lila_ui_focus();
  const beforeTab = ex.lila_ui_tab_index(4);

  const rect2 = { left: 120, top: 30, width: 640, height: 480 };
  b.canvas.rect = rect2;
  b.setDpr(1.5);
  b.win.innerWidth = 1024;
  b.win.innerHeight = 768;
  b.win.dispatch("resize", {});
  const backingOk = b.canvas.width === Math.round(640 * 1.5) && b.canvas.height === Math.round(480 * 1.5);

  dispatchClick(b, 16, 25.5, 2); // text input at new size
  const textFocus = ex.lila_ui_focus();
  const textClickOk = textFocus === 2 && ex.lila_ui_focus_is_text() === 1;
  dispatchClick(b, 16, 5.5, 3); // select at new size
  const selOk = ex.lila_ui_focus() === 0 && ex.lila_ui_select_open(0) === 1;
  ok(
    "resize refits canvas and keeps hit boxes correct",
    beforeFocus === 4 && beforeTab === 2 && backingOk && textClickOk && selOk,
    `backing=${b.canvas.width}x${b.canvas.height} textFocus=${textFocus} selFocus=${ex.lila_ui_focus()} open=${ex.lila_ui_select_open(0)}`
  );
}

console.log(`UI HOST TEST: PASS ${pass} FAIL ${fail}`);
process.exit(fail > 0 ? 1 : 0);
