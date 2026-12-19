// demo/front/ts_dom_webgl_shim.ts — Slice 4 liblila_dom WebGL shim gate cart.
//
// A 64x48 WebGL scene compiled through the normal frontend pipeline:
//   * cube vertex buffer (interleaved pos3 + normal3, Fixed array -> f32)
//   * index buffer (36 indices)
//   * GLSL subset vertex + fragment shaders compiled to Mosaic nodes + WGSL
//   * uniform mat4 uMVP, vec3 uColor (animated), float uTime (animated)
//   * clearColor / clear / viewport / enable DEPTH_TEST + CULL_FACE
//   * drawElements(TRIANGLES) + present (bloom + ACES epilogue)
//
// The imports are stripped by the frontend: the bindings are native DOM_OP
// bridge opcodes over the hidden hashed __dom_state / __dom_prog arrays.

import { liblila_dom_webgl } from "../../runtime/shims/liblila_dom_webgl";

Lila.game({ title: "DOM WEBGL SHIM", width: 64, height: 48, wrap: false });
Lila.style({ name: "main", light: [0.35, 0.60, 0.85], quantize: 24 });

// cube: 8 vertices x (pos3, normal3)
const verts = [
  -0.7, -0.7,  0.7,  -0.6, -0.6,  0.5,
   0.7, -0.7,  0.7,   0.6, -0.6,  0.5,
   0.7,  0.7,  0.7,   0.6,  0.6,  0.5,
  -0.7,  0.7,  0.7,  -0.6,  0.6,  0.5,
  -0.7, -0.7, -0.7,  -0.5, -0.5, -0.7,
   0.7, -0.7, -0.7,   0.5, -0.5, -0.7,
   0.7,  0.7, -0.7,   0.5,  0.5, -0.7,
  -0.7,  0.7, -0.7,  -0.5,  0.5, -0.7,
];

// 12 triangles, CCW from outside
const indices = [
  0, 1, 2,  0, 2, 3,
  1, 5, 6,  1, 6, 2,
  3, 2, 6,  3, 6, 7,
  4, 0, 3,  4, 3, 7,
  5, 4, 7,  5, 7, 6,
  4, 5, 1,  4, 1, 0,
];

// column-major perspective-ish projection (w = 3 - z)
const mvp = [
  1.0, 0.0, 0.0, 0.0,
  0.0, 1.1, 0.0, 0.0,
  0.0, 0.0, 0.5, -1.0,
  0.0, 0.0, 0.2,  3.0,
];

let vs_handle = 0;
let fs_handle = 0;
let prog = 0;
let vbo = 0;
let ibo = 0;
let loc_pos = 0;
let loc_norm = 0;
let loc_mvp = 0;
let loc_col = 0;
let loc_time = 0;
let tms = 0.0;
let tick = 0;

function init() {
    vs_handle = liblila_dom_webgl.createShader(35633);
    liblila_dom_webgl.shaderSource(vs_handle, "attribute vec3 aPos;\nattribute vec3 aNormal;\nuniform mat4 uMVP;\nvarying vec3 vNormal;\nvarying vec3 vPos;\nvoid main() {\n  gl_Position = uMVP * vec4(aPos, 1.0);\n  vNormal = aNormal;\n  vPos = aPos;\n}\n");
    liblila_dom_webgl.compileShader(vs_handle);

    fs_handle = liblila_dom_webgl.createShader(35632);
    liblila_dom_webgl.shaderSource(fs_handle, "precision mediump float;\nuniform vec3 uColor;\nuniform float uTime;\nvarying vec3 vNormal;\nvarying vec3 vPos;\nvoid main() {\n  float d = max(dot(normalize(vNormal), normalize(vec3(0.4, 0.8, 0.6))), 0.0);\n  float wave = 0.5 + 0.5 * sin(uTime + vPos.x * 3.0 + vPos.y * 2.0);\n  vec3 c = uColor * (0.4 + 0.6 * d) * (0.65 + 0.35 * wave) + vec3(0.08, 0.1, 0.14);\n  gl_FragColor = vec4(c, 1.0);\n}\n");
    liblila_dom_webgl.compileShader(fs_handle);

    prog = liblila_dom_webgl.createProgram();
    liblila_dom_webgl.attachShader(prog, vs_handle);
    liblila_dom_webgl.attachShader(prog, fs_handle);
    liblila_dom_webgl.linkProgram(prog);
    liblila_dom_webgl.useProgram(prog);

    loc_pos = liblila_dom_webgl.getAttribLocation(prog, "aPos");
    loc_norm = liblila_dom_webgl.getAttribLocation(prog, "aNormal");
    loc_mvp = liblila_dom_webgl.getUniformLocation(prog, "uMVP");
    loc_col = liblila_dom_webgl.getUniformLocation(prog, "uColor");
    loc_time = liblila_dom_webgl.getUniformLocation(prog, "uTime");

    vbo = liblila_dom_webgl.createBuffer();
    liblila_dom_webgl.bindBuffer(34962, vbo);
    liblila_dom_webgl.bufferData(34962, verts, 35044);
    ibo = liblila_dom_webgl.createBuffer();
    liblila_dom_webgl.bindBuffer(34963, ibo);
    liblila_dom_webgl.bufferData(34963, indices, 35044);

    liblila_dom_webgl.bindBuffer(34962, vbo);
    liblila_dom_webgl.enableVertexAttribArray(loc_pos);
    liblila_dom_webgl.vertexAttribPointer(loc_pos, 3, 5126, 0, 24, 0);
    liblila_dom_webgl.enableVertexAttribArray(loc_norm);
    liblila_dom_webgl.vertexAttribPointer(loc_norm, 3, 5126, 0, 24, 12);

    liblila_dom_webgl.uniformMatrix4fv(loc_mvp, 0, mvp);
    liblila_dom_webgl.viewport(0, 0, 64, 48);
    liblila_dom_webgl.enable(2929);
    liblila_dom_webgl.enable(2884);
    liblila_dom_webgl.clearColor(0.02, 0.03, 0.06, 1.0);
    liblila_dom_webgl.disable(2884);
    liblila_dom_webgl.enable(2884);
}

function update() {
    tick = tick + 1;
    tms = f32(tms + 0.06);
    if (Lila.key("left")) { tms = f32(tms + 0.05); }
    let cr = 0.72 + 0.18 * Math.sin(tms);
    let cg = 0.80 + 0.14 * Math.cos(tms * 0.7);
    liblila_dom_webgl.clearColor(0.02 + 0.01 * Math.sin(tms * 0.5), 0.03, 0.06, 1.0);
    liblila_dom_webgl.clear(16640);
    liblila_dom_webgl.useProgram(prog);
    liblila_dom_webgl.uniformMatrix4fv(loc_mvp, 0, mvp);
    liblila_dom_webgl.uniform3f(loc_col, cr, cg, 0.95);
    liblila_dom_webgl.uniform1f(loc_time, tms);
    liblila_dom_webgl.drawElements(4, 36, 5123, 0);
    liblila_dom_webgl.present();
}
