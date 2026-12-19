// webgl_only_probe.ts — Slice 3 Part 1 probe: a cart whose live code calls
// only a small WebGL shim subset. The dead functions call every other shim
// family (Canvas2D, WebAudio, Input, unused WebGL methods) so whole-program
// DFE must erase those functions and every native DOM op inside them (0 B).

import { liblila_dom_webgl } from "../../runtime/shims/liblila_dom_webgl";
import { liblila_dom_canvas, liblila_dom_audio, liblila_dom_input } from "../../runtime/shims/liblila_dom_2d_audio";

const waveBuf = [0.0, 0.5, -0.5, 0.0];

Lila.game({ title: "SSA CTX WEBGL PROBE", width: 64, height: 48, wrap: false });

let shader = 0;
let program = 0;
let buffer = 0;
let tick = 0;

function dead_canvas(): void {
    liblila_dom_canvas.clear(0.0, 0.0, 0.0, 1.0);
    liblila_dom_canvas.setFill(1.0, 0.0, 0.0, 1.0);
    liblila_dom_canvas.setStroke(0.0, 1.0, 0.0, 1.0);
    liblila_dom_canvas.fillRect(1.0, 1.0, 8.0, 8.0);
    liblila_dom_canvas.strokeRect(2.0, 2.0, 8.0, 8.0);
    liblila_dom_canvas.fillText("DEAD", 2.0, 12.0);
    liblila_dom_canvas.arc(16.0, 16.0, 5.0, 0.0, 6.28);
    liblila_dom_canvas.roundRect(4.0, 20.0, 10.0, 6.0, 2.0);
    let g0 = liblila_dom_canvas.createLinearGradient(0.0, 0.0, 8.0, 0.0);
    let g1 = liblila_dom_canvas.createRadialGradient(8.0, 8.0, 0.0, 8.0, 8.0, 4.0);
    liblila_dom_canvas.addColorStop(g0, 0.0, 1.0, 1.0, 1.0, 1.0);
    liblila_dom_canvas.addColorStop(g1, 1.0, 0.0, 0.0, 0.0, 1.0);
    liblila_dom_canvas.setFillGradient(g0);
    liblila_dom_canvas.save();
    liblila_dom_canvas.translate(2.0, 2.0);
    liblila_dom_canvas.scale(1.0, 1.0);
    liblila_dom_canvas.rotate(0.5);
    liblila_dom_canvas.restore();
    liblila_dom_canvas.present();
}

function dead_audio(): void {
    let g = liblila_dom_audio.createGain();
    let o = liblila_dom_audio.createOscillator();
    let b = liblila_dom_audio.createBufferSource();
    let d = liblila_dom_audio.destination();
    liblila_dom_audio.setGain(g, 0.5);
    liblila_dom_audio.setFrequency(o, 220.0);
    liblila_dom_audio.setWaveform(o, 0);
    liblila_dom_audio.setBuffer(b, waveBuf);
    liblila_dom_audio.connect(o, g);
    liblila_dom_audio.connect(g, d);
    liblila_dom_audio.start(o, 0.0);
    liblila_dom_audio.stop(o, 1.0);
    liblila_dom_audio.render();
}

function dead_input(): void {
    liblila_dom_input.beginFrame();
    let a = liblila_dom_input.keyDown("left");
    let b = liblila_dom_input.keyPressed("fire");
    let c = liblila_dom_input.touchActive();
    let d = liblila_dom_input.touchPhase();
    let e = liblila_dom_input.touchX();
    let f = liblila_dom_input.touchY();
    let g = liblila_dom_input.requestAnimationFrame();
    let h = liblila_dom_input.nowMs();
    let keep = a + b + c + d + e + f + g + h;
}

function dead_unused_webgl(): void {
    liblila_dom_webgl.uniform4f(0, 1.0, 1.0, 1.0, 1.0);
    liblila_dom_webgl.uniform1f(0, 1.0);
    liblila_dom_webgl.uniform1i(0, 0);
    liblila_dom_webgl.drawElements(4, 3, 5123, 0);
    liblila_dom_webgl.disable(2884);
}

function init(): void {
    shader = liblila_dom_webgl.createShader(35633);
    liblila_dom_webgl.shaderSource(shader, "uniform vec4 u; void main() { gl_Position = u; }");
    liblila_dom_webgl.compileShader(shader);
    program = liblila_dom_webgl.createProgram();
    liblila_dom_webgl.attachShader(program, shader);
    liblila_dom_webgl.linkProgram(program);
    liblila_dom_webgl.useProgram(program);
    buffer = liblila_dom_webgl.createBuffer();
    liblila_dom_webgl.bindBuffer(34962, buffer);
    liblila_dom_webgl.enableVertexAttribArray(0);
    liblila_dom_webgl.vertexAttribPointer(0, 3, 5126, 0, 24, 0);
    liblila_dom_webgl.viewport(0, 0, 64, 48);
    liblila_dom_webgl.clearColor(0.02, 0.03, 0.06, 1.0);
    liblila_dom_webgl.enable(2929);
}

function update(): void {
    tick = tick + 1;
    liblila_dom_webgl.clear(16640);
    liblila_dom_webgl.useProgram(program);
    liblila_dom_webgl.uniform3f(0, 0.5, 0.6, 0.9);
    liblila_dom_webgl.drawArrays(4, 0, 3);
    liblila_dom_webgl.present();
}
