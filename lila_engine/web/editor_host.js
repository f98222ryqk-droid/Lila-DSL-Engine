// web/editor_host.js — Slice 3c/3d editor host: UI panel through web/ui_host.js,
// the Mosaic viewport through lila_present_frame, viewport pointer drag through
// the Wasm gizmo exports, and the Ctrl+S TOML export bridge. Presentation only;
// no game state lives in this module.
import { createUiHost } from "./ui_host.js";

function prevent(e) {
  if (e && typeof e.preventDefault === "function") e.preventDefault();
}

// Slice 18: screen-space gizmo overlay.
// The cart draws the gizmo inside the Mosaic scene, where the default
// night-sky depth fog washes its axis colours to blue-grey. After the scene
// pass, the host draws the selected node's three axis handles again in canvas
// pixels with pure RGB, using the documented Mosaic camera law
// (docs/EDITOR_GIZMO.md: cam3(28,12,-40), fov 90 horizontal, ut=1, vt=h/w).
// Only paintViewport() uses this; the cart and the wasm present tail are
// untouched, so golden hashes do not move.
const GIZMO_OVERLAY_RGB = [[255, 0, 0], [0, 255, 0], [0, 0, 255]];
const GIZMO_OVERLAY_LEN = 8.0;
const GIZMO_CAM = [28.0, 12.0, -40.0];

function projectGizmoPoint(p, w, h) {
  const dz = p[2] - GIZMO_CAM[2];
  if (!(dz > 0.0001)) return null;
  const ut = 1.0;
  const vt = h / w;
  const u = (p[0] - GIZMO_CAM[0]) / dz;
  const v = (p[1] - GIZMO_CAM[1]) / dz;
  return [((u + ut) * w) / (2 * ut) - 0.5, ((vt - v) * h) / (2 * vt) - 0.5];
}

function gizmoStamp(pix, w, h, cx, cy, rad, c) {
  const x0 = Math.round(cx), y0 = Math.round(cy);
  for (let dy = -rad; dy <= rad; dy++) {
    const y = y0 + dy;
    if (y < 0 || y >= h) continue;
    for (let dx = -rad; dx <= rad; dx++) {
      const x = x0 + dx;
      if (x < 0 || x >= w) continue;
      const i = (y * w + x) * 4;
      pix[i] = c[0]; pix[i + 1] = c[1]; pix[i + 2] = c[2]; pix[i + 3] = 255;
    }
  }
}

function drawGizmoOverlay(pix, w, h, origin, colors) {
  const o = projectGizmoPoint(origin, w, h);
  if (!o) return;
  const dark = [8, 10, 16];
  const tips = [];
  for (let a = 0; a < 3; a++) {
    const tipW = [origin[0], origin[1], origin[2]];
    tipW[a] += GIZMO_OVERLAY_LEN;
    const t = projectGizmoPoint(tipW, w, h);
    tips.push(t);
    if (t) gizmoStamp(pix, w, h, t[0], t[1], 3, dark); // dark ring behind each handle
  }
  for (let a = 0; a < 3; a++) {
    const t = tips[a];
    if (!t) continue;
    const n = Math.max(1, Math.ceil(Math.hypot(t[0] - o[0], t[1] - o[1]) * 2));
    for (let k = 0; k <= n; k++) {
      const f = k / n;
      gizmoStamp(pix, w, h, o[0] + (t[0] - o[0]) * f, o[1] + (t[1] - o[1]) * f, 1, colors[a]);
    }
    gizmoStamp(pix, w, h, t[0], t[1], 2, colors[a]);
  }
}

export function createEditorHost(opts = {}) {
  const panelCanvas = opts.panelCanvas;
  const viewportCanvas = opts.viewportCanvas || null;
  const ex = opts.exports;
  if (!panelCanvas || !ex) throw new Error("createEditorHost requires panelCanvas and exports");
  const win = opts.window || (typeof window !== "undefined" ? window : null);

  let sabotageLanded = false;
  let sabotageGizmoLanded = false;
  let dragging = false;
  let dragPointerId = null;
  let graphPanning = false;
  let graphPanPointerId = null;
  let graphPanLastX = 0;
  let graphPanLastY = 0;
  const uiHost = createUiHost({
    canvas: panelCanvas,
    window: opts.window,
    exports: ex,
    input: opts.input,
    getDpr: opts.getDpr,
    isReadOnly() {
      return typeof ex.lila_timetravel_read_only === "function" ? ex.lila_timetravel_read_only() !== 0 : false;
    },
  });

  let lastSaveSeq = typeof ex.lila_ui_editor_save_seq === "function" ? ex.lila_ui_editor_save_seq() : 0;
  let buf = null;
  let panelScratch = null;
  let panelScratchCtx = null;

  function ensureMosaicBuf() {
    if (buf) return buf;
    const w = ex.lila_screen_w();
    const h = ex.lila_screen_h();
    if (!(w > 0 && h > 0)) return null;
    const hitsBytes = w * h * 40;
    const outBytes = w * h * 4;
    const need = hitsBytes + outBytes;
    const oldPages = ex.memory.grow(Math.ceil(need / 65536));
    const base = oldPages * 65536;
    buf = { w, h, hits: base, out: base + hitsBytes, outBytes };
    if (viewportCanvas) {
      viewportCanvas.width = w;
      viewportCanvas.height = h;
    }
    return buf;
  }

  function paintPanel() {
    const ctx = panelCanvas.getContext ? panelCanvas.getContext("2d") : null;
    if (!ctx) return;
    const fr = uiHost.readFrameRgba();
    if (!fr || !fr.bytes) return;
    const img = typeof ImageData === "function" ? new ImageData(fr.bytes, fr.width, fr.height) : null;
    // The UI frame is 64x48; the panel canvas backing store is CSS size x DPR.
    // Scale the frame up (nearest neighbour) so it fills the panel instead of
    // sitting 64x48 in the top-left corner. Node mocks have no document and
    // fall through to the unscaled putImageData.
    if (img && typeof document !== "undefined" && typeof document.createElement === "function" &&
        typeof ctx.drawImage === "function") {
      if (!panelScratch) {
        panelScratch = document.createElement("canvas");
        panelScratch.width = fr.width;
        panelScratch.height = fr.height;
        panelScratchCtx = panelScratch.getContext("2d");
      }
      panelScratchCtx.putImageData(img, 0, 0);
      if (typeof ctx.setTransform === "function") ctx.setTransform(1, 0, 0, 1, 0, 0);
      ctx.imageSmoothingEnabled = false;
      ctx.drawImage(panelScratch, 0, 0, panelScratch.width, panelScratch.height,
                    0, 0, panelCanvas.width, panelCanvas.height);
      return;
    }
    if (img) ctx.putImageData(img, 0, 0);
  }

  function paintViewport() {
    if (!viewportCanvas) return false;
    const b = ensureMosaicBuf();
    if (!b) return false;
    const rc = ex.lila_present_frame(b.hits, b.out, b.w, b.h);
    if (rc !== 0) return false;
    const ctx = viewportCanvas.getContext ? viewportCanvas.getContext("2d") : null;
    if (!ctx) return true;
    const rgba = new Uint8Array(ex.memory.buffer, b.out, b.outBytes);
    const pix = new Uint8ClampedArray(rgba);
    // Selected node only: lila_ui_tree_index(0) is the tree selection and
    // lila_ui_gizmo_origin_* is the same origin the wasm picker uses.
    const sel = typeof ex.lila_ui_tree_index === "function" ? ex.lila_ui_tree_index(0) : -1;
    if (sel >= 0 && typeof ex.lila_ui_gizmo_origin_x === "function") {
      const origin = [
        ex.lila_ui_gizmo_origin_x(),
        ex.lila_ui_gizmo_origin_y(),
        typeof ex.lila_ui_gizmo_origin_z === "function" ? ex.lila_ui_gizmo_origin_z() : 0,
      ];
      drawGizmoOverlay(pix, b.w, b.h, origin, GIZMO_OVERLAY_RGB);
    }
    if (typeof ImageData === "function") ctx.putImageData(new ImageData(pix, b.w, b.h), 0, 0);
    else if (typeof ctx.putRgba === "function") ctx.putRgba(pix, b.w, b.h);
    return true;
  }

  function mapViewport(e, clamp) {
    if (!viewportCanvas || typeof viewportCanvas.getBoundingClientRect !== "function") return null;
    const rect = viewportCanvas.getBoundingClientRect();
    const w = ex.lila_screen_w();
    const h = ex.lila_screen_h();
    if (!(rect.width > 0 && rect.height > 0 && w > 0 && h > 0)) return null;
    const inside =
      e.clientX >= rect.left && e.clientX <= rect.left + rect.width &&
      e.clientY >= rect.top && e.clientY <= rect.top + rect.height;
    if (!inside && !clamp) return { x: 0, y: 0, inside: false };
    let x = ((e.clientX - rect.left) / rect.width) * w;
    let y = ((e.clientY - rect.top) / rect.height) * h;
    if (clamp) {
      x = Math.max(0, Math.min(w, x));
      y = Math.max(0, Math.min(h, y));
    }
    if (opts.sabotageGizmo) {
      sabotageGizmoLanded = true;
      x += 14; // deliberate corruption: pick ray no longer lands on the handle
    }
    return { x, y, inside: true };
  }

  function onViewportPointerDown(e) {
    if (e && e.button !== undefined && e.button !== 0) return;
    if (typeof ex.lila_timetravel_read_only === "function" && ex.lila_timetravel_read_only() !== 0) return;
    const m = mapViewport(e, false);
    if (!m || !m.inside) return;
    if (typeof ex.lila_ui_gizmo_pointer_down !== "function") return;
    const axis = ex.lila_ui_gizmo_pointer_down(m.x, m.y);
    if (axis >= 0) {
      dragging = true;
      dragPointerId = e.pointerId === undefined ? 1 : e.pointerId;
      if (viewportCanvas.setPointerCapture) {
        try { viewportCanvas.setPointerCapture(dragPointerId); } catch (_) {}
      }
      prevent(e);
    }
  }

  function onViewportPointerMove(e) {
    if (!dragging) return;
    if (dragPointerId !== null && e.pointerId !== undefined && e.pointerId !== dragPointerId) return;
    const m = mapViewport(e, true);
    if (!m) return;
    if (typeof ex.lila_ui_gizmo_pointer_move === "function") ex.lila_ui_gizmo_pointer_move(m.x, m.y);
    prevent(e);
  }

  function onViewportPointerUp(e) {
    if (!dragging) return;
    if (dragPointerId !== null && e.pointerId !== undefined && e.pointerId !== dragPointerId) return;
    if (typeof ex.lila_ui_gizmo_pointer_up === "function") ex.lila_ui_gizmo_pointer_up();
    if (viewportCanvas.releasePointerCapture) {
      try { viewportCanvas.releasePointerCapture(dragPointerId); } catch (_) {}
    }
    dragging = false;
    dragPointerId = null;
    prevent(e);
  }

  function mapPanelDelta(e) {
    if (!panelCanvas || typeof panelCanvas.getBoundingClientRect !== "function") return null;
    const rect = panelCanvas.getBoundingClientRect();
    const w = typeof ex.lila_ui_width === "function" ? ex.lila_ui_width() : 64;
    const h = typeof ex.lila_ui_height === "function" ? ex.lila_ui_height() : 48;
    if (!(rect.width > 0 && rect.height > 0 && w > 0 && h > 0)) return null;
    return {
      dx: ((e.clientX - graphPanLastX) / rect.width) * w,
      dy: ((e.clientY - graphPanLastY) / rect.height) * h,
    };
  }

  function onPanelPointerDown(e) {
    if (!e || e.button !== 1) return;
    if (typeof ex.lila_timetravel_read_only === "function" && ex.lila_timetravel_read_only() !== 0) return;
    if (typeof ex.lila_ui_fsm_pan !== "function") return;
    graphPanning = true;
    graphPanPointerId = e.pointerId === undefined ? 2 : e.pointerId;
    graphPanLastX = e.clientX;
    graphPanLastY = e.clientY;
    if (panelCanvas.setPointerCapture) {
      try { panelCanvas.setPointerCapture(graphPanPointerId); } catch (_) {}
    }
    prevent(e);
  }

  function onPanelPointerMove(e) {
    if (!graphPanning) return;
    if (graphPanPointerId !== null && e.pointerId !== undefined && e.pointerId !== graphPanPointerId) return;
    const d = mapPanelDelta(e);
    if (!d) return;
    if (d.dx !== 0 || d.dy !== 0) ex.lila_ui_fsm_pan(d.dx, d.dy);
    graphPanLastX = e.clientX;
    graphPanLastY = e.clientY;
    prevent(e);
  }

  function onPanelPointerUp(e) {
    if (!graphPanning) return;
    if (graphPanPointerId !== null && e.pointerId !== undefined && e.pointerId !== graphPanPointerId) return;
    graphPanning = false;
    graphPanPointerId = null;
    if (panelCanvas.releasePointerCapture) {
      try { panelCanvas.releasePointerCapture(graphPanPointerId); } catch (_) {}
    }
    prevent(e);
  }

  function panGraph(dx, dy) {
    if (typeof ex.lila_ui_fsm_pan !== "function") return false;
    ex.lila_ui_fsm_pan(Number(dx) || 0, Number(dy) || 0);
    return true;
  }

  function fsmGraph() {
    const n = (typeof ex.lila_ui_fsm_node_x === "function") ? 3 : 0;
    const nodes = [];
    for (let i = 0; i < n; i++) nodes.push([ex.lila_ui_fsm_node_x(i), ex.lila_ui_fsm_node_y(i)]);
    return {
      selKind: typeof ex.lila_ui_fsm_sel_kind === "function" ? ex.lila_ui_fsm_sel_kind() : 0,
      selIndex: typeof ex.lila_ui_fsm_sel_index === "function" ? ex.lila_ui_fsm_sel_index() : -1,
      dirty: typeof ex.lila_ui_fsm_dirty === "function" ? ex.lila_ui_fsm_dirty() : 0,
      nodes,
    };
  }

  function animTimeline() {
    const tracks = typeof ex.lila_ui_anim_track_count === "function" ? ex.lila_ui_anim_track_count() : 0;
    const count = typeof ex.lila_ui_anim_key_count === "function" ? ex.lila_ui_anim_key_count() : 0;
    const keyframes = [];
    for (let i = 0; i < count; i++) {
      keyframes.push({
        tick: typeof ex.lila_ui_anim_kf_tick === "function" ? ex.lila_ui_anim_kf_tick(i) : 0,
        value: typeof ex.lila_ui_anim_kf_value === "function" ? ex.lila_ui_anim_kf_value(i) : 0,
      });
    }
    return {
      trackCount: tracks,
      duration: typeof ex.lila_ui_anim_duration === "function" ? ex.lila_ui_anim_duration() : 0,
      playhead: typeof ex.lila_ui_anim_playhead === "function" ? ex.lila_ui_anim_playhead() : 0,
      selKind: typeof ex.lila_ui_anim_sel_kind === "function" ? ex.lila_ui_anim_sel_kind() : 0,
      selIndex: typeof ex.lila_ui_anim_sel_index === "function" ? ex.lila_ui_anim_sel_index() : -1,
      dirty: typeof ex.lila_ui_anim_dirty === "function" ? ex.lila_ui_anim_dirty() : 0,
      keyframes,
    };
  }

  function setAnimPlayhead(tick) {
    if (typeof ex.lila_ui_anim_set_playhead !== "function") return false;
    ex.lila_ui_anim_set_playhead(Number(tick) || 0);
    return true;
  }

  function readExport() {
    if (typeof ex.lila_ui_editor_export_ptr !== "function") return "";
    const ptr = ex.lila_ui_editor_export_ptr();
    const len = typeof ex.lila_ui_editor_export_len === "function" ? ex.lila_ui_editor_export_len() : 0;
    if (!ptr || len <= 0) return "";
    const bytes = new Uint8Array(ex.memory.buffer, ptr, len);
    let text = new TextDecoder().decode(bytes);
    if (sabotageLanded) {
      text = text.replace(/position = \[[^\]]*\]/, "position = [0.0, 0.0, 0.0]");
    }
    return text;
  }

  function frame() {
    uiHost.pollInput();
    ex.lila_frame();
    paintPanel();
    paintViewport();
    const seq = typeof ex.lila_ui_editor_save_seq === "function" ? ex.lila_ui_editor_save_seq() : 0;
    if (seq !== lastSaveSeq) {
      lastSaveSeq = seq;
      const text = readExport();
      if (typeof opts.onSave === "function") opts.onSave(text);
    }
    return seq;
  }

  function attach() {
    if (opts.sabotageEditor) {
      sabotageLanded = true;
      if (typeof console !== "undefined" && console.log) console.log("SABOTAGE editor-shell landed");
    }
    if (opts.sabotageGizmo) {
      sabotageGizmoLanded = true;
      if (typeof console !== "undefined" && console.log) console.log("SABOTAGE editor-gizmo landed");
    }
    uiHost.attach();
    if (viewportCanvas && typeof viewportCanvas.addEventListener === "function") {
      viewportCanvas.addEventListener("pointerdown", onViewportPointerDown);
    }
    if (typeof panelCanvas.addEventListener === "function") {
      panelCanvas.addEventListener("pointerdown", onPanelPointerDown);
    }
    if (win && typeof win.addEventListener === "function") {
      win.addEventListener("pointermove", onViewportPointerMove);
      win.addEventListener("pointerup", onViewportPointerUp);
      win.addEventListener("pointercancel", onViewportPointerUp);
      win.addEventListener("pointermove", onPanelPointerMove);
      win.addEventListener("pointerup", onPanelPointerUp);
      win.addEventListener("pointercancel", onPanelPointerUp);
    }
    return self;
  }

  function detach() {
    uiHost.detach();
    if (viewportCanvas && typeof viewportCanvas.removeEventListener === "function") {
      viewportCanvas.removeEventListener("pointerdown", onViewportPointerDown);
    }
    if (typeof panelCanvas.removeEventListener === "function") {
      panelCanvas.removeEventListener("pointerdown", onPanelPointerDown);
    }
    if (win && typeof win.removeEventListener === "function") {
      win.removeEventListener("pointermove", onViewportPointerMove);
      win.removeEventListener("pointerup", onViewportPointerUp);
      win.removeEventListener("pointercancel", onViewportPointerUp);
      win.removeEventListener("pointermove", onPanelPointerMove);
      win.removeEventListener("pointerup", onPanelPointerUp);
      win.removeEventListener("pointercancel", onPanelPointerUp);
    }
  }

  function ttCall(name, fallback, ...args) {
    return typeof ex[name] === "function" ? ex[name](...args) : fallback;
  }

  function timeTravelStatus() {
    return {
      enabled: typeof ex.lila_timetravel_enabled === "function" ? ex.lila_timetravel_enabled() !== 0 : false,
      paused: ttCall("lila_timetravel_paused", 0) !== 0,
      readOnly: ttCall("lila_timetravel_read_only", 0) !== 0,
      live: ttCall("lila_timetravel_live_frame", 0),
      view: ttCall("lila_timetravel_view_frame", 0),
      depth: ttCall("lila_timetravel_depth", 0),
      windowFirst: ttCall("lila_timetravel_window_first", 0),
      overlay: ttCall("lila_timetravel_overlay_on", 0) !== 0,
      ringBytes: ttCall("lila_timetravel_ring_bytes", 0),
      poolBytes: ttCall("lila_timetravel_pool_bytes", 0),
      poolUsed: ttCall("lila_timetravel_pool_used", 0),
    };
  }

  // Slice 5 dev fast-reload + live material preview. Reload writes the new
  // cartridge into the blob buffer and calls the existing lila_hot_swap; the
  // engine preserves frame/camera/state when the schema matches. Material
  // sliders are existing LILA UI controls in OutArena .ui state (unhashed),
  // so dragging them never touches c.mem or moves lila_state_hash.
  function reloadArtifact(cartBytes) {
    if (typeof ex.lila_hot_swap !== "function") return 0;
    const u8 = cartBytes instanceof Uint8Array ? cartBytes : new Uint8Array(cartBytes);
    const ptr = ex.lila_blob_ptr();
    new Uint8Array(ex.memory.buffer, ptr, u8.length).set(u8);
    return ex.lila_hot_swap(ptr, u8.length);
  }

  const MATERIAL_SLIDER_RECTS = {
    r: { id: 4, x: 52, y: 31, w: 11, h: 2 },
    g: { id: 5, x: 52, y: 33, w: 11, h: 2 },
    b: { id: 6, x: 52, y: 35, w: 11, h: 2 },
    roughness: { id: 7, x: 52, y: 37, w: 11, h: 2 },
    intensity: { id: 8, x: 52, y: 39, w: 11, h: 2 },
  };

  function setMaterialSlider(name, value) {
    const r = MATERIAL_SLIDER_RECTS[name];
    if (!r || typeof ex.lila_ui_pointer !== "function") return false;
    const v = Math.max(0, Math.min(1, Number(value)));
    if (!Number.isFinite(v)) return false;
    const ux = r.x + r.w * v;
    const uy = r.y + r.h * 0.5;
    ex.lila_ui_pointer(ux, uy, 1);
    ex.lila_ui_pointer(ux, uy, 0);
    return true;
  }

  function setMaterial(vals = {}) {
    for (const k of ["r", "g", "b", "roughness", "intensity"]) {
      if (vals[k] !== undefined) setMaterialSlider(k, vals[k]);
    }
    return materialValues();
  }

  function materialValues() {
    const out = {};
    for (const [k, r] of Object.entries(MATERIAL_SLIDER_RECTS)) {
      out[k] = typeof ex.lila_ui_slider === "function" ? ex.lila_ui_slider(r.id) : 0;
    }
    return out;
  }

  const self = {
    uiHost,
    panelCanvas,
    viewportCanvas,
    attach,
    detach,
    frame,
    paintPanel,
    paintViewport,
    readExport,
    reloadArtifact,
    reloadCart: reloadArtifact,
    setMaterial,
    materialValues,
    panGraph,
    fsmGraph,
    animTimeline,
    setAnimPlayhead,
    timeTravelStatus,
    pause() { return ttCall("lila_timetravel_pause", 0); },
    resume() { return ttCall("lila_timetravel_resume", 0); },
    togglePause() { return ttCall("lila_timetravel_toggle_pause", 0); },
    step() { return ttCall("lila_timetravel_step", -1); },
    scrubTo(frame) { return ttCall("lila_timetravel_scrub", -1, frame); },
    overlay(on) { return ttCall("lila_timetravel_overlay", 0, on === undefined ? -1 : (on ? 1 : 0)); },
    sabotageNotice() {
      return sabotageLanded || opts.sabotageEditor ? "SABOTAGE editor-shell landed" : "SABOTAGE editor-shell missed";
    },
    sabotageGizmoNotice() {
      return sabotageGizmoLanded || opts.sabotageGizmo ? "SABOTAGE editor-gizmo landed" : "SABOTAGE editor-gizmo missed";
    },
    get dragging() {
      return dragging;
    },
    get dirty() {
      return typeof ex.lila_ui_editor_dirty === "function" ? ex.lila_ui_editor_dirty() : 0;
    },
  };
  return self;
}
