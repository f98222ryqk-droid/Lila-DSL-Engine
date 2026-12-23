// web/ui_host.js — Slice 3a browser host bridge for LILA UI controls.
//
// Turns DOM pointer / wheel / keyboard / touch / focus / blur / resize events
// into the Wasm UI host exports (runtime/src/ui_controls.zig -> wasm.zig
// `lila_ui_*`) and into the Slice 2a raw input action pool
// (web/input_actions.js). It is additive: existing pages that do not import
// this module are untouched.
//
// Key rule (documented in docs/WEB_UI_HOST.md):
//   - When a text control is focused, editing keys (printable ASCII,
//     Backspace, Delete, Enter, ArrowLeft/Right, Home, End) are consumed by
//     the text control through lila_ui_text_* and are NOT written to the raw
//     input pool. They therefore cannot also fire game actions.
//   - Shift stays in the raw pool (so Shift+Tab navigation still works) and
//     also drives the text selection modifier directly.
//   - Any keydown with repeat=true, or a key whose code is already held, is
//     ignored. Only the first keydown performs a UI text edit or sets a raw
//     key bit, so a held key fires once. Window blur clears held keys, raw
//     keys and any captured pointer.
//
// Pointer rule:
//   - A pointerdown on a control captures that single pointer id and keeps
//     forwarding drag moves (clamped to the canvas edge) even when the
//     pointer leaves the canvas. A second pointer/finger cannot steal the
//     capture; only the owning pointer's pointerup/cancel releases it.
//   - Non-captured input outside the canvas maps to neutral (-1,-1,0) / is
//     ignored for wheel. Captured drags clamp to the canvas edge instead.

import { createWebInput, findRawPool, setKey } from "./input_actions.js";

export const UI_FB_W = 64;
export const UI_FB_H = 48;
const NEUTRAL = -1;

function prevent(e) {
  if (e && typeof e.preventDefault === "function") e.preventDefault();
}

/// Resize the canvas backing store to CSS size * devicePixelRatio. CSS keeps
/// the on-page size; the frame is 64x48 logical pixels drawn into this backing.
export function fitCanvas(canvas, dpr) {
  const rect = canvas && canvas.getBoundingClientRect ? canvas.getBoundingClientRect() : { width: 0, height: 0 };
  const cssW = Math.max(1, rect.width || 0);
  const cssH = Math.max(1, rect.height || 0);
  const width = Math.max(1, Math.round(cssW * dpr));
  const height = Math.max(1, Math.round(cssH * dpr));
  if (canvas) {
    if (canvas.width !== width) canvas.width = width;
    if (canvas.height !== height) canvas.height = height;
  }
  return { dpr, cssW, cssH, width, height };
}

/// Convert CSS client coordinates into UI framebuffer coordinates (64x48).
/// CSS px -> device px (multiply by DPR) -> framebuffer logical px (divide by
/// the fitted backing width/height). Non-clamped calls outside the canvas map
/// to neutral (-1,-1) with `inside:false`; `clamp:true` keeps the mapped point
/// clamped to the canvas edge for an active captured drag.
export function mapClientToUi(clientX, clientY, canvas, dpr, uiW = UI_FB_W, uiH = UI_FB_H, opts = {}) {
  const rect = canvas.getBoundingClientRect();
  const cssW = rect.width || 0;
  const cssH = rect.height || 0;
  if (cssW <= 0 || cssH <= 0) {
    return { x: NEUTRAL, y: NEUTRAL, inside: false, u: 0, v: 0, rect };
  }
  const inside =
    clientX >= rect.left &&
    clientX <= rect.left + cssW &&
    clientY >= rect.top &&
    clientY <= rect.top + cssH;
  const backingW = canvas.width > 0 ? canvas.width : Math.max(1, Math.round(cssW * dpr));
  const backingH = canvas.height > 0 ? canvas.height : Math.max(1, Math.round(cssH * dpr));
  const devX = (clientX - rect.left) * dpr;
  const devY = (clientY - rect.top) * dpr;
  let u = (devX / backingW) * uiW;
  let v = (devY / backingH) * uiH;
  if (opts.sabotageScale) {
    // Anti-vacuous gate knob: double the mapped coordinate as if DPR were
    // applied twice / the scale were broken on purpose.
    u *= 2;
    v *= 2;
  }
  if (!inside && !opts.clamp) {
    return { x: NEUTRAL, y: NEUTRAL, inside: false, u, v, rect };
  }
  if (opts.clamp) {
    u = Math.max(0, Math.min(uiW, u));
    v = Math.max(0, Math.min(uiH, v));
  }
  return { x: u, y: v, inside, u, v, rect };
}

/// Create a UI host bridge. Call `host.attach()` to wire listeners; call
/// `host.pollInput()` before each `lila_frame()` and `host.readFrameRgba()`
/// after it to paint the 64x48 frame.
export function createUiHost(opts = {}) {
  const canvas = opts.canvas;
  const win = opts.window || null;
  const ex = opts.exports;
  if (!canvas || !ex) throw new Error("createUiHost requires canvas and exports");
  const attachTarget = win || canvas;

  const input = opts.input || createWebInput({ getGamepads: opts.getGamepads });
  let rawPool = opts.rawPool;
  if (rawPool === undefined) rawPool = findRawPool(ex);

  const heldKeys = new Set();
  const consumedKeys = new Set();
  // Short taps: a raw key pressed and released between two frames must still
  // reach the engine for one frame. pendingDown maps held -> code for keys
  // currently held; sampled marks keys a poll has already written; keyup of
  // an unsampled key defers the clear until after the next write.
  const pendingDown = new Map();
  const sampled = new Set();
  const pendingRelease = [];
  let active = null; // { source:'pointer'|'touch', id, ownerId, lastX, lastY }
  let textShiftId = -1;
  let sabotageLanded = false;
  let attached = false;
  const listenerRecords = [];

  const isReadOnly = () => (typeof opts.isReadOnly === "function" ? !!opts.isReadOnly() : false);
  const uiW = () => (typeof ex.lila_ui_width === "function" ? ex.lila_ui_width() : UI_FB_W);
  const uiH = () => (typeof ex.lila_ui_height === "function" ? ex.lila_ui_height() : UI_FB_H);

  function getDpr() {
    if (typeof opts.getDpr === "function") return opts.getDpr();
    if (typeof opts.getDpr === "number") return opts.getDpr;
    if (win && typeof win.devicePixelRatio === "number") return win.devicePixelRatio;
    return 1;
  }

  function map(clientX, clientY, clamp = false) {
    const out = mapClientToUi(clientX, clientY, canvas, getDpr(), uiW(), uiH(), {
      clamp,
      sabotageScale: !!opts.sabotageScale,
    });
    if (opts.sabotageScale) sabotageLanded = true;
    return out;
  }

  function forwardPointer(x, y, down) {
    if (typeof ex.lila_ui_pointer === "function") ex.lila_ui_pointer(x, y, down ? 1 : 0);
  }

  function hitAt(x, y) {
    if (typeof ex.lila_ui_hit !== "function") return -1;
    return ex.lila_ui_hit(x, y);
  }

  function focusId() {
    if (typeof ex.lila_ui_focus !== "function") return -1;
    return ex.lila_ui_focus();
  }

  function textFocusId() {
    if (typeof ex.lila_ui_focus_is_text !== "function") return -1;
    if (!ex.lila_ui_focus_is_text()) return -1;
    return focusId();
  }

  function beginCapture(source, id, ownerId, x, y) {
    active = { source, id, ownerId, lastX: x, lastY: y };
    if (source === "pointer" && typeof canvas.setPointerCapture === "function") {
      try {
        canvas.setPointerCapture(id);
      } catch (_) {
        // Synthetic targets / detached canvas may not support capture; the
        // window-level listeners still keep the logical owner.
      }
    }
  }

  function finishCapture(x, y) {
    if (!active) return;
    if (active.source === "pointer" && typeof canvas.releasePointerCapture === "function") {
      try {
        canvas.releasePointerCapture(active.id);
      } catch (_) {}
    }
    forwardPointer(x, y, 0);
    active = null;
  }

  function releaseCaptureNeutral() {
    if (!active) return;
    if (active.source === "pointer" && typeof canvas.releasePointerCapture === "function") {
      try {
        canvas.releasePointerCapture(active.id);
      } catch (_) {}
    }
    forwardPointer(active.lastX, active.lastY, 0);
    active = null;
  }

  // ---- pointer events ----
  function onPointerDown(e) {
    // Middle-button drag is the FSM graph pan; editor_host owns it.
    if (e && e.button === 1) return;
    if (isReadOnly()) {
      prevent(e);
      return;
    }
    if (active) {
      // A second finger/pointer must not steal the current owner.
      prevent(e);
      return;
    }
    const pid = e.pointerId === undefined ? 1 : e.pointerId;
    const m = map(e.clientX, e.clientY, false);
    if (!m.inside) return; // outside canvas is neutral: no down, no focus
    // Pointerdown is prevented below, so the browser would not move DOM focus
    // here; do it ourselves so keys reach the game after a click on the panel
    // (and leave any focused DOM form control).
    if (typeof canvas.focus === "function" && typeof document !== "undefined" && document.activeElement !== canvas) {
      try { canvas.focus({ preventScroll: true }); } catch (_) {}
    }
    const hit = hitAt(m.x, m.y);
    forwardPointer(m.x, m.y, 1);
    if (hit >= 0) beginCapture("pointer", pid, hit, m.x, m.y);
    prevent(e);
  }

  function onPointerMove(e) {
    if (active) {
      if (active.source !== "pointer" || e.pointerId !== active.id) return;
      const m = map(e.clientX, e.clientY, true);
      forwardPointer(m.x, m.y, 1);
      active.lastX = m.x;
      active.lastY = m.y;
      prevent(e);
      return;
    }
    const m = map(e.clientX, e.clientY, false);
    if (m.inside) forwardPointer(m.x, m.y, 0);
    else forwardPointer(NEUTRAL, NEUTRAL, 0);
  }

  function onPointerUp(e) {
    if (!active || active.source !== "pointer") return;
    if (e.pointerId !== active.id) return; // second pointer release is ignored
    const hasCoords = Number.isFinite(e.clientX) && Number.isFinite(e.clientY);
    let x = active.lastX;
    let y = active.lastY;
    if (hasCoords) {
      const m = map(e.clientX, e.clientY, true);
      x = m.x;
      y = m.y;
    }
    finishCapture(x, y);
    prevent(e);
  }

  // ---- wheel ----
  function onWheel(e) {
    if (isReadOnly()) {
      prevent(e);
      return;
    }
    const m = map(e.clientX, e.clientY, false);
    if (!m.inside) return; // outside canvas does nothing
    let scrollHit = false;
    if (typeof ex.lila_ui_hit_is_scroll === "function") {
      scrollHit = ex.lila_ui_hit_is_scroll(m.x, m.y) !== 0;
    } else {
      scrollHit = hitAt(m.x, m.y) >= 0;
    }
    if (!scrollHit) return; // wheel outside a scroll container does nothing
    forwardPointer(m.x, m.y, 0); // update hover to the scroll container
    const rect = m.rect;
    let dy = e.deltaY || 0;
    if (e.deltaMode === 1) dy *= 16; // lines -> CSS px
    if (e.deltaMode === 2) dy *= rect.height || uiH(); // pages -> CSS px
    const deltaUi = dy * (uiH() / (rect.height || 1));
    if (deltaUi !== 0 && typeof ex.lila_ui_wheel === "function") ex.lila_ui_wheel(deltaUi);
    prevent(e);
  }

  // ---- touch events (drive the same pointer layer) ----
  function findTouch(list, id) {
    if (!list) return null;
    for (let i = 0; i < list.length; i++) {
      if (list[i] && list[i].identifier === id) return list[i];
    }
    return null;
  }

  function onTouchStart(e) {
    if (isReadOnly()) {
      prevent(e);
      return;
    }
    if (active) {
      // A second finger must not steal the owner.
      prevent(e);
      return;
    }
    const list = e.changedTouches && e.changedTouches.length ? e.changedTouches : e.touches;
    const t = list && list[0];
    if (!t) return;
    const m = map(t.clientX, t.clientY, false);
    if (!m.inside) return;
    const hit = hitAt(m.x, m.y);
    forwardPointer(m.x, m.y, 1);
    if (hit >= 0) beginCapture("touch", t.identifier, hit, m.x, m.y);
    prevent(e);
  }

  function onTouchMove(e) {
    if (!active || active.source !== "touch") return;
    const t = findTouch(e.changedTouches, active.id) || findTouch(e.touches, active.id);
    if (!t) return;
    const m = map(t.clientX, t.clientY, true);
    forwardPointer(m.x, m.y, 1);
    active.lastX = m.x;
    active.lastY = m.y;
    prevent(e);
  }

  function onTouchEnd(e) {
    if (!active || active.source !== "touch") return;
    const t = findTouch(e.changedTouches, active.id);
    if (!t) return; // another finger ending must not release the owner
    const m = map(t.clientX, t.clientY, true);
    finishCapture(m.x, m.y);
    prevent(e);
  }

  // ---- keyboard events ----
  function isShift(e) {
    return e.key === "Shift" || e.code === "ShiftLeft" || e.code === "ShiftRight";
  }

  function isEditingKey(e) {
    const k = e.key;
    if (k === "Enter" || k === "Backspace" || k === "Delete" || k === "ArrowLeft" ||
        k === "ArrowRight" || k === "Home" || k === "End") return true;
    if (e.ctrlKey || e.metaKey || e.altKey) return false;
    if (typeof k !== "string" || k.length !== 1) return false;
    const cp = k.codePointAt(0);
    return cp >= 32 && cp <= 126; // ASCII printable supported by the UI text layer
  }

  function setTextShift(down, textId) {
    if (down) {
      if (textId >= 0) textShiftId = textId;
    }
    const id = down ? textId : textShiftId;
    if (id >= 0 && typeof ex.lila_ui_text_shift === "function") ex.lila_ui_text_shift(id, down ? 1 : 0);
    if (!down) textShiftId = -1;
  }

  function applyTextKey(id, e) {
    const k = e.key;
    if (k === "Enter") return ex.lila_ui_text_key(id, 7);
    if (k === "Backspace") return ex.lila_ui_text_key(id, 1);
    if (k === "Delete") return ex.lila_ui_text_key(id, 2);
    if (k === "ArrowLeft") return ex.lila_ui_text_key(id, 3);
    if (k === "ArrowRight") return ex.lila_ui_text_key(id, 4);
    if (k === "Home") return ex.lila_ui_text_key(id, 5);
    if (k === "End") return ex.lila_ui_text_key(id, 6);
    if (typeof k === "string" && k.length === 1) {
      const cp = k.codePointAt(0);
      if (cp >= 32 && cp <= 126) return ex.lila_ui_text_char(id, cp);
    }
    return undefined;
  }

  // A focused DOM form control (range, button, select, textarea) owns its own
  // keys: the global game layer must not steal arrows/Space/Tab from it.
  function isDomControl(e) {
    const t = e && e.target;
    if (!t || t === canvas) return false;
    const tag = typeof t.tagName === "string" ? t.tagName.toUpperCase() : "";
    return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || tag === "BUTTON" ||
      tag === "OPTION" || t.isContentEditable === true;
  }

  function rawKeyDown(held, code) {
    if (!code || !input || !setKey(input.raw, code, true)) return false;
    for (let i = pendingRelease.length - 1; i >= 0; i--) {
      if (pendingRelease[i].held === held) pendingRelease.splice(i, 1);
    }
    pendingDown.set(held, code);
    sampled.delete(held);
    return true;
  }

  function rawKeyUp(held, code) {
    if (!code || !input) return false;
    if (pendingDown.has(held) && !sampled.has(held)) {
      pendingRelease.push({ held, code });
      return true;
    }
    pendingDown.delete(held);
    sampled.delete(held);
    return setKey(input.raw, code, false);
  }

  function onKeyDown(e) {
    if (isReadOnly()) return;
    if (isDomControl(e)) return;
    const code = e.code || "";
    const held = code || e.key || "";
    if (!held) return;
    if (e.repeat || heldKeys.has(held)) {
      if (textFocusId() >= 0 && isEditingKey(e)) prevent(e);
      return;
    }
    heldKeys.add(held);

    const tf = textFocusId();
    if (tf >= 0 && isShift(e)) {
      // Keep Shift in the raw pool so Shift+Tab (ui_focus_prev) still works,
      // and drive text selection directly.
      setTextShift(true, tf);
      rawKeyDown(held, code);
      if (opts.preventDefault !== false) prevent(e);
      return;
    }
    if (tf >= 0 && isEditingKey(e)) {
      consumedKeys.add(held);
      applyTextKey(tf, e);
      if (opts.preventDefault !== false) prevent(e);
      return;
    }
    if (rawKeyDown(held, code)) {
      if (opts.preventDefault !== false) prevent(e);
    }
  }

  function onKeyUp(e) {
    if (isDomControl(e)) return;
    const code = e.code || "";
    const held = code || e.key || "";
    heldKeys.delete(held);
    if (isShift(e)) {
      rawKeyUp(held, code);
      setTextShift(false);
      return;
    }
    if (consumedKeys.has(held)) {
      consumedKeys.delete(held);
      if (opts.preventDefault !== false) prevent(e);
      return;
    }
    if (rawKeyUp(held, code)) {
      if (opts.preventDefault !== false) prevent(e);
    }
  }

  function onBlur() {
    heldKeys.clear();
    consumedKeys.clear();
    pendingDown.clear();
    sampled.clear();
    pendingRelease.length = 0;
    setTextShift(false);
    if (input) {
      input.raw.keysLo = 0;
      input.raw.keysHi = 0;
      input.raw.touch = 0;
    }
    releaseCaptureNeutral();
  }

  function onFocus() {
    // No state to restore; keys start clean after blur.
  }

  function onResize() {
    resize();
  }

  function add(target, type, fn, options) {
    if (!target || typeof target.addEventListener !== "function") return;
    target.addEventListener(type, fn, options);
    listenerRecords.push({ target, type, fn, options });
  }

  function resize() {
    return fitCanvas(canvas, getDpr());
  }

  function pollInput() {
    if (input) {
      input.poll();
      if (typeof rawPool === "number" && rawPool >= 0) input.writeTo(ex, rawPool);
      // The frame saw these keys; releases that arrived before the write land
      // now, so a short tap is visible for exactly one frame.
      for (const held of pendingDown.keys()) sampled.add(held);
      if (pendingRelease.length) {
        for (const r of pendingRelease) {
          setKey(input.raw, r.code, false);
          pendingDown.delete(r.held);
          sampled.delete(r.held);
        }
        pendingRelease.length = 0;
      }
    }
    return input ? input.raw : null;
  }

  function readFrameRgba() {
    if (typeof ex.lila_ui_present_rgba !== "function") return null;
    const ptr = ex.lila_ui_present_rgba();
    if (!ptr) return null;
    const width = uiW();
    const height = uiH();
    const bytes = new Uint8ClampedArray(ex.memory.buffer, ptr, width * height * 4);
    return { ptr, width, height, bytes };
  }

  function getCapture() {
    if (!active) {
      return { active: false, source: null, pointerId: null, touchId: null, ownerId: -1, x: -1, y: -1 };
    }
    return {
      active: true,
      source: active.source,
      pointerId: active.source === "pointer" ? active.id : null,
      touchId: active.source === "touch" ? active.id : null,
      ownerId: active.ownerId,
      x: active.lastX,
      y: active.lastY,
    };
  }

  function attach() {
    if (attached) return self;
    attached = true;
    if (opts.sabotageScale) {
      sabotageLanded = true;
      if (typeof console !== "undefined" && console.log) console.log("SABOTAGE ui-scale landed");
    }
    add(canvas, "pointerdown", onPointerDown);
    add(canvas, "wheel", onWheel, { passive: false });
    add(canvas, "touchstart", onTouchStart, { passive: false });
    add(attachTarget, "pointermove", onPointerMove);
    add(attachTarget, "pointerup", onPointerUp);
    add(attachTarget, "pointercancel", onPointerUp);
    add(attachTarget, "touchmove", onTouchMove, { passive: false });
    add(attachTarget, "touchend", onTouchEnd, { passive: false });
    add(attachTarget, "touchcancel", onTouchEnd, { passive: false });
    if (win) {
      add(win, "keydown", onKeyDown);
      add(win, "keyup", onKeyUp);
      add(win, "blur", onBlur);
      add(win, "focus", onFocus);
      add(win, "resize", onResize);
    }
    resize();
    return self;
  }

  function detach() {
    if (!attached) return self;
    attached = false;
    for (const rec of listenerRecords) {
      if (rec.target && typeof rec.target.removeEventListener === "function") {
        rec.target.removeEventListener(rec.type, rec.fn, rec.options);
      }
    }
    listenerRecords.length = 0;
    return self;
  }

  const self = {
    canvas,
    window: win,
    input,
    rawPool,
    attach,
    detach,
    resize,
    map: (clientX, clientY, clamp = false) => map(clientX, clientY, clamp),
    pollInput,
    readFrameRgba,
    getCapture,
    focus: focusId,
    sabotageNotice() {
      return sabotageLanded || opts.sabotageScale ? "SABOTAGE ui-scale landed" : "SABOTAGE ui-scale missed";
    },
    get dpr() {
      return getDpr();
    },
  };
  return self;
}
