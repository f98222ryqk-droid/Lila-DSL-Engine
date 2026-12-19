// liblila_dom_2d_audio — deterministic Canvas 2D, WebAudio and Input shims
// (Slice 5).
//
// This module is the typed surface for the engine's DOM 2D/audio/input bridge.
// A cartridge imports the three objects for documentation and IDE types; the
// TypeScript frontend skips imports and maps calls onto native DOM_OP
// selectors 26..64 over the hidden hashed __dom_aux[11264] array (plus
// __dom_state for the presented 64x48 framebuffer and __dom_prog for text).
//
// Canvas 2D: fillRect, strokeRect, fillText (engine 95-glyph 5x7 bitmap font),
// arc, roundRect, linear/radial gradients, colors/alpha and save/restore +
// translate/rotate/scale transforms. Shapes become 2D quads -> 10-byte
// meshlet.Row10 rows in OutArena.stream -> rasterized -> display_epilogue
// components -> 64x48 RGBA cells in __dom_state (runner --ppm/--ppm-dir).
//
// WebAudio: gain / oscillator / buffer source / destination graph with
// start/stop sample timing mapped onto the audio v2 output stream. render()
// produces one fixed 60 Hz frame (735 samples at 44.1 kHz) using integer
// synthesis (core.SIN_LUT / integer waveforms) and rolls an FNV-1a 64-bit
// hash over every generated i16 sample.
//
// Input / frame clock: beginFrame() polls the fixed-tick input word once per
// frame and derives keyDown / keyPressed and touch phase (0 none, 1 start,
// 2 move, 3 end). requestAnimationFrame() returns the fixed tick count;
// nowMs() returns tick * 1000 / 60.
//
// No runtime code is emitted from this file: the bindings are native ABI
// selectors, bit-identical across the Zig VM, C/LLVM AOT and WASM tiers.

export const liblila_dom_canvas = {
  clear(r: number, g: number, b: number, a: number): void {},
  setFill(r: number, g: number, b: number, a: number): void {},
  setStroke(r: number, g: number, b: number, a: number): void {},
  fillRect(x: number, y: number, w: number, h: number): void {},
  strokeRect(x: number, y: number, w: number, h: number): void {},
  fillText(text: string, x: number, y: number): void {},
  arc(x: number, y: number, r: number, start: number, end: number): void {},
  roundRect(x: number, y: number, w: number, h: number, r: number): void {},
  createLinearGradient(x0: number, y0: number, x1: number, y1: number): number { return 0; },
  createRadialGradient(x0: number, y0: number, r0: number, x1: number, y1: number, r1: number): number { return 0; },
  addColorStop(grad: number, offset: number, r: number, g: number, b: number, a: number): void {},
  setFillGradient(grad: number): void {},
  save(): void {},
  restore(): void {},
  translate(tx: number, ty: number): void {},
  scale(sx: number, sy: number): void {},
  rotate(rad: number): void {},
  present(): void {},
};

export const liblila_dom_audio = {
  createGain(): number { return 0; },
  createOscillator(): number { return 0; },
  createBufferSource(): number { return 0; },
  setGain(node: number, value: number): void {},
  setFrequency(node: number, hz: number): void {},
  setWaveform(node: number, kind: number): void {},   // 0 sine, 1 square, 2 saw, 3 triangle
  setBuffer(node: number, data: number[]): void {},
  connect(src: number, dst: number): void {},
  start(node: number, whenSec: number): void {},
  stop(node: number, whenSec: number): void {},
  destination(): number { return 0; },
  render(): void {},
};

export const liblila_dom_input = {
  beginFrame(): void {},
  keyDown(name: string): number { return 0; },      // left/right/up/down/fire/jump/a/b/start/select
  keyPressed(name: string): number { return 0; },
  touchActive(): number { return 0; },
  touchPhase(): number { return 0; },               // 0 none, 1 start, 2 move, 3 end
  touchX(): number { return 0; },
  touchY(): number { return 0; },
  requestAnimationFrame(): number { return 0; },
  nowMs(): number { return 0; },
};
