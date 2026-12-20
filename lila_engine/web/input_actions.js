// web/input_actions.js — browser/mobile input shim for Slice 2a.
//
// The action map itself is baked into the cart by `lilac` (compiler side);
// this module only turns DOM keyboard events, Gamepad API state and touch
// areas into the 23-word raw device frame and writes it into the cart's
// hidden `__InputRaw` pool through the stable Wasm export
// `lila_pool_cell_write` (the same ABI the native runner mirrors with
// core.wr32). It never parses `.lainput` text.
//
// Usage in a host page whose main loop already owns the Wasm instance:
//
//   import { createWebInput, findRawPool } from "./input_actions.js";
//   const input = createWebInput().attach(window);
//   input.touchArea(document.querySelector("#pad-a"), "a");
//   const rawPool = findRawPool(exports);
//   // each frame, BEFORE lila_frame():
//   input.poll();
//   input.writeTo(exports, rawPool);

export const RAW_MAGIC_HI = 0x494e; // "IN"
export const RAW_MAGIC_LO = 0x5054; // "PT"
export const RAW_FIELDS = 12;

export const F_MAGIC_HI = 0;
export const F_MAGIC_LO = 1;
export const F_BTN = 2;
export const F_AX = [3, 4, 5, 6];
export const F_KLO0 = 7;
export const F_KLO1 = 8;
export const F_KHI0 = 9;
export const F_KHI1 = 10;
export const F_TOUCH = 11;

// DOM KeyboardEvent.code -> bit index (mirrors compiler/src/input_format.rs
// and runtime/src/input_actions.zig). Bits 0..31 live in keys_lo, 32..63 in
// keys_hi.
export const KEY_NAMES = [
  "KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI", "KeyJ",
  "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR", "KeyS", "KeyT",
  "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ",
  "Digit1", "Digit2", "Digit3", "Digit4", "Digit5", "Digit6", "Digit7", "Digit8", "Digit9",
  "Digit0",
  "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown",
  "Space", "Enter", "Escape", "Tab", "Backspace",
  "ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight",
];
export const KEY_BITS = Object.fromEntries(KEY_NAMES.map((n, i) => [n, i]));

export const GAMEPAD_BUTTON_NAMES = [
  "a", "b", "x", "y", "lb", "rb", "lt", "rt", "back", "start", "l3", "r3",
  "dpad_up", "dpad_down", "dpad_left", "dpad_right",
];
export const GAMEPAD_AXIS_NAMES = ["left_x", "left_y", "right_x", "right_y"];
export const TOUCH_AREA_NAMES = ["left", "right", "up", "down", "a", "b", "start", "select"];
export const TOUCH_BITS = Object.fromEntries(TOUCH_AREA_NAMES.map((n, i) => [n, i]));

export function newRawState() {
  return {
    keysLo: 0,
    keysHi: 0,
    touch: 0,
    pads: Array.from({ length: 4 }, () => ({ btn: 0, ax: [0, 0, 0, 0] })),
  };
}

export function clearRawState(raw) {
  raw.keysLo = 0;
  raw.keysHi = 0;
  raw.touch = 0;
  for (const p of raw.pads) {
    p.btn = 0;
    p.ax[0] = p.ax[1] = p.ax[2] = p.ax[3] = 0;
  }
}

export function setKey(raw, code, down) {
  if (!(code in KEY_BITS)) return false;
  const bit = KEY_BITS[code];
  if (bit < 32) {
    const mask = (1 << bit) >>> 0;
    raw.keysLo = down ? (raw.keysLo | mask) >>> 0 : (raw.keysLo & ~mask) >>> 0;
  } else {
    const mask = (1 << (bit - 32)) >>> 0;
    raw.keysHi = down ? (raw.keysHi | mask) >>> 0 : (raw.keysHi & ~mask) >>> 0;
  }
  return true;
}

export function setTouch(raw, area, down) {
  if (!(area in TOUCH_BITS)) return false;
  const mask = (1 << TOUCH_BITS[area]) >>> 0;
  raw.touch = down ? (raw.touch | mask) >>> 0 : (raw.touch & ~mask) >>> 0;
  return true;
}

// Gamepad axis [-1, 1] -> Q24.8 raw fixed bits, round-half-away-from-zero.
export function axisFixed(v) {
  if (typeof v !== "number" || !Number.isFinite(v)) return 0;
  const c = Math.max(-1, Math.min(1, v));
  const mag = Math.floor(Math.abs(c) * 256 + 0.5);
  if (mag === 0) return 0;
  return c < 0 ? -mag : mag;
}

// Poll up to 4 controllers from the Web Gamepad API (standard mapping).
// Missing/disconnected slots reset to neutral raw state (zero), no error.
export function pollGamepads(raw, gamepads) {
  const list = gamepads || [];
  for (let c = 0; c < 4; c++) {
    const pad = raw.pads[c];
    pad.btn = 0;
    pad.ax[0] = pad.ax[1] = pad.ax[2] = pad.ax[3] = 0;
    const gp = list[c];
    if (!gp || gp.connected === false) continue;
    const buttons = gp.buttons || [];
    let btn = 0;
    for (let b = 0; b < 16; b++) {
      const st = buttons[b];
      if (!st) continue;
      const on = !!st.pressed || (typeof st.value === "number" && st.value > 0.5);
      if (on) btn = (btn | (1 << b)) >>> 0;
    }
    pad.btn = btn;
    const axes = gp.axes || [];
    for (let a = 0; a < 4; a++) pad.ax[a] = axisFixed(axes[a] || 0);
  }
  return raw;
}

// 23 raw device words in the movie/device-stream order.
export function rawToWords(raw) {
  const w = [raw.keysLo >>> 0, raw.keysHi >>> 0, raw.touch >>> 0];
  for (let c = 0; c < 4; c++) {
    const p = raw.pads[c];
    w.push(p.btn >>> 0, p.ax[0] | 0, p.ax[1] | 0, p.ax[2] | 0, p.ax[3] | 0);
  }
  return w;
}

// Find the hidden raw-device pool by its magic pair. -1 when the cart has no
// input_map (the feature-off path).
export function findRawPool(ex) {
  if (typeof ex.lila_pool_count !== "function") return -1;
  const n = ex.lila_pool_count();
  for (let p = 0; p < n; p++) {
    if (ex.lila_pool_fields(p) !== RAW_FIELDS) continue;
    const hi = (ex.lila_pool_cell_read(p, F_MAGIC_HI, 0, 0) >>> 0) & 0xffff;
    const lo = (ex.lila_pool_cell_read(p, F_MAGIC_LO, 0, 0) >>> 0) & 0xffff;
    if (hi === RAW_MAGIC_HI && lo === RAW_MAGIC_LO) return p;
  }
  return -1;
}

export function writeWordsToEngine(ex, poolId, words) {
  if (poolId < 0) return false;
  const wr = (f, row, v) => ex.lila_pool_cell_write(poolId, f, row, 0, v | 0) === 0;
  if (!wr(F_KLO0, 0, words[0] & 0xffff)) return false;
  if (!wr(F_KLO1, 0, (words[0] >>> 16) & 0xffff)) return false;
  if (!wr(F_KHI0, 0, words[1] & 0xffff)) return false;
  if (!wr(F_KHI1, 0, (words[1] >>> 16) & 0xffff)) return false;
  if (!wr(F_TOUCH, 0, words[2] & 0xffff)) return false;
  for (let r = 0; r < 4; r++) {
    const base = 3 + r * 5;
    if (!wr(F_BTN, r, words[base] & 0xffff)) return false;
    for (let a = 0; a < 4; a++) {
      if (!wr(F_AX[a], r, words[base + 1 + a] | 0)) return false;
    }
  }
  return true;
}

export function writeRawToEngine(ex, poolId, raw) {
  return writeWordsToEngine(ex, poolId, rawToWords(raw));
}

// Browser host helper. `attach(window)` wires keydown/keyup (and blur clears
// held keys); `touchArea(el, area)` wires Pointer Events for a touch area;
// `poll()` refreshes the four gamepad slots; `writeTo(ex, poolId)` writes the
// raw frame to the cart before `lila_frame()`.
export function createWebInput(opts = {}) {
  const raw = newRawState();
  const getGamepads =
    opts.getGamepads ||
    (() => (typeof navigator !== "undefined" && navigator.getGamepads ? navigator.getGamepads() : []));
  const self = {
    raw,
    poll() {
      pollGamepads(raw, getGamepads());
      return raw;
    },
    writeTo(ex, poolId) {
      return writeRawToEngine(ex, poolId, raw);
    },
    attach(target) {
      if (!target) return self;
      target.addEventListener("keydown", (e) => {
        if (setKey(raw, e.code, true) && opts.preventDefault !== false && e.preventDefault) e.preventDefault();
      });
      target.addEventListener("keyup", (e) => {
        if (setKey(raw, e.code, false) && opts.preventDefault !== false && e.preventDefault) e.preventDefault();
      });
      target.addEventListener("blur", () => {
        raw.keysLo = 0;
        raw.keysHi = 0;
      });
      return self;
    },
    touchArea(el, area) {
      if (!el) return self;
      const down = (e) => {
        if (setTouch(raw, area, true) && e.preventDefault) e.preventDefault();
      };
      const up = (e) => {
        if (setTouch(raw, area, false) && e.preventDefault) e.preventDefault();
      };
      el.addEventListener("pointerdown", down);
      el.addEventListener("pointerup", up);
      el.addEventListener("pointercancel", up);
      el.addEventListener("pointerleave", up);
      return self;
    },
  };
  return self;
}
