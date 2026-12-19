// liblila_dom_webgl — deterministic WebGL -> Mosaic shim (Slice 4).
//
// This module is the typed surface for the engine's DOM/WebGL bridge. A
// cartridge imports it for documentation and IDE types; the TypeScript
// frontend skips imports and maps every `liblila_dom_webgl.*` call onto the
// DOM_OP extended opcode + the hidden `__dom_state` / `__dom_prog` f32 global
// arrays (both hashed, snapshotted and rolled back with the cartridge).
//
// Shaders are written in the deterministic GLSL subset (float/vec2/vec3/vec4/
// mat4, attribute/varying/uniform, local declarations, assignments, arithmetic,
// swizzles, constructors, dot/normalize/length/max/min/clamp/mix/sin/cos/abs/
// pow/sqrt/floor/ceil, gl_Position/gl_FragColor/gl_FragCoord). Unsupported
// GLSL fails at build time with a named E_GLSL_* error. The compiler emits one
// Mosaic node program (in __dom_prog) and one naga-validated WGSL module from
// the same typed AST.
//
// Geometry is packed into OutArena.stream as 10-byte quantized meshlets. The
// render path applies Unit Rotors to the model stage, rasterizes with depth
// test / cull face, evaluates the fragment node program, applies SAT soft
// shadows, then presents through the bloom + ACES display epilogue into the
// 64x48 RGBA framebuffer cells.
//
// No runtime code is emitted from this file: the bindings are native ABI
// opcodes, bit-identical across the Zig VM, C/LLVM AOT and WASM tiers.

export const liblila_dom_webgl = {
  // shaders
  createShader(type: number): number { return 0; },            // 35633 vertex / 35632 fragment
  shaderSource(shader: number, source: string): void {},
  compileShader(shader: number): void {},
  createProgram(): number { return 0; },
  attachShader(program: number, shader: number): void {},
  linkProgram(program: number): void {},
  useProgram(program: number): void {},
  getAttribLocation(program: number, name: string): number { return 0; },
  getUniformLocation(program: number, name: string): number { return 0; },
  // buffers / attributes
  createBuffer(): number { return 0; },
  bindBuffer(target: number, buffer: number): void {},         // 34962 ARRAY_BUFFER / 34963 ELEMENT_ARRAY_BUFFER
  bufferData(target: number, data: number[], usage: number): void {},
  enableVertexAttribArray(index: number): void {},
  vertexAttribPointer(index: number, size: number, type: number, normalized: number, stride: number, offset: number): void {},
  // uniforms
  uniformMatrix4fv(location: number, transpose: number, value: number[]): void {},
  uniform3f(location: number, x: number, y: number, z: number): void {},
  uniform4f(location: number, x: number, y: number, z: number, w: number): void {},
  uniform1f(location: number, x: number): void {},
  uniform1i(location: number, x: number): void {},
  // draws / frame state
  drawElements(mode: number, count: number, type: number, offset: number): void {},
  drawArrays(mode: number, first: number, count: number): void {},
  viewport(x: number, y: number, w: number, h: number): void {},
  clearColor(r: number, g: number, b: number, a: number): void {},
  clear(mask: number): void {},                                // 0x4000 color, 0x0100 depth
  enable(cap: number): void {},                                // 2929 DEPTH_TEST / 2884 CULL_FACE
  disable(cap: number): void {},
  // Mosaic present: bloom + ACES display epilogue -> RGBA framebuffer cells
  present(): void {},
};
