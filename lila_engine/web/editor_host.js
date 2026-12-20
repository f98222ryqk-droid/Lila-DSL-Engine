// web/editor_host.js — Slice 3c editor host: UI panel through web/ui_host.js
// plus the Mosaic viewport through lila_present_frame, and the Ctrl+S TOML
// export bridge to the page textarea. Presentation only; no game state lives
// in this module.
import { createUiHost } from "./ui_host.js";

export function createEditorHost(opts = {}) {
  const panelCanvas = opts.panelCanvas;
  const viewportCanvas = opts.viewportCanvas || null;
  const ex = opts.exports;
  if (!panelCanvas || !ex) throw new Error("createEditorHost requires panelCanvas and exports");

  let sabotageLanded = false;
  const uiHost = createUiHost({
    canvas: panelCanvas,
    window: opts.window,
    exports: ex,
    input: opts.input,
    getDpr: opts.getDpr,
  });

  let lastSaveSeq = typeof ex.lila_ui_editor_save_seq === "function" ? ex.lila_ui_editor_save_seq() : 0;
  let buf = null;
  let viewCtx = null;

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
    if (typeof ImageData === "function") ctx.putImageData(new ImageData(fr.bytes, fr.width, fr.height), 0, 0);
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
    if (typeof ImageData === "function") ctx.putImageData(new ImageData(new Uint8ClampedArray(rgba), b.w, b.h), 0, 0);
    else if (typeof ctx.putRgba === "function") ctx.putRgba(rgba, b.w, b.h);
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
    uiHost.attach();
    return self;
  }

  const self = {
    uiHost,
    panelCanvas,
    viewportCanvas,
    attach,
    detach: () => uiHost.detach(),
    frame,
    paintPanel,
    paintViewport,
    readExport,
    sabotageNotice() {
      return sabotageLanded || opts.sabotageEditor ? "SABOTAGE editor-shell landed" : "SABOTAGE editor-shell missed";
    },
    get dirty() {
      return typeof ex.lila_ui_editor_dirty === "function" ? ex.lila_ui_editor_dirty() : 0;
    },
  };
  return self;
}
