// canvas2d_only_probe.ts — Slice 3 Part 1 probe: live code calls only a small
// Canvas2D subset; dead functions carry WebGL, WebAudio, Input and the unused
// Canvas2D shim methods so DFE removes them from the binary and SSA module.

import { liblila_dom_webgl } from "../../runtime/shims/liblila_dom_webgl";
import { liblila_dom_canvas, liblila_dom_audio, liblila_dom_input } from "../../runtime/shims/liblila_dom_2d_audio";

Lila.game({ title: "SSA CTX CANVAS PROBE", width: 64, height: 48, wrap: false });

let tick = 0;

function dead_webgl(): void {
    let s = liblila_dom_webgl.createShader(35633);
    liblila_dom_webgl.shaderSource(s, "uniform vec4 u; void main() { gl_Position = u; }");
    liblila_dom_webgl.compileShader(s);
    let p = liblila_dom_webgl.createProgram();
    liblila_dom_webgl.attachShader(p, s);
    liblila_dom_webgl.linkProgram(p);
    liblila_dom_webgl.useProgram(p);
    let b = liblila_dom_webgl.createBuffer();
    liblila_dom_webgl.bindBuffer(34962, b);
    liblila_dom_webgl.enableVertexAttribArray(0);
    liblila_dom_webgl.vertexAttribPointer(0, 3, 5126, 0, 24, 0);
    liblila_dom_webgl.uniform3f(0, 1.0, 1.0, 1.0);
    liblila_dom_webgl.viewport(0, 0, 64, 48);
    liblila_dom_webgl.clearColor(0.0, 0.0, 0.0, 1.0);
    liblila_dom_webgl.clear(16384);
    liblila_dom_webgl.drawArrays(4, 0, 3);
    liblila_dom_webgl.present();
}

function dead_audio(): void {
    let g = liblila_dom_audio.createGain();
    let o = liblila_dom_audio.createOscillator();
    let d = liblila_dom_audio.destination();
    liblila_dom_audio.setGain(g, 0.5);
    liblila_dom_audio.setFrequency(o, 220.0);
    liblila_dom_audio.connect(o, g);
    liblila_dom_audio.connect(g, d);
    liblila_dom_audio.start(o, 0.0);
    liblila_dom_audio.render();
}

function dead_input(): void {
    liblila_dom_input.beginFrame();
    let a = liblila_dom_input.keyDown("left");
    let b = liblila_dom_input.keyPressed("fire");
    let c = liblila_dom_input.touchActive();
    let d = liblila_dom_input.requestAnimationFrame();
    let e = liblila_dom_input.nowMs();
    let keep = a + b + c + d + e;
}

function dead_unused_canvas(): void {
    liblila_dom_canvas.clear(0.0, 0.0, 0.0, 1.0);
    liblila_dom_canvas.setStroke(0.2, 0.9, 0.4, 1.0);
    liblila_dom_canvas.strokeRect(2.0, 2.0, 8.0, 8.0);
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

function init(): void {
    liblila_dom_canvas.setFill(1.0, 1.0, 1.0, 1.0);
}

function update(): void {
    tick = tick + 1;
    liblila_dom_canvas.clear(0.02, 0.03, 0.05, 1.0);
    liblila_dom_canvas.setFill(0.95, 0.55, 0.15, 1.0);
    liblila_dom_canvas.fillRect(4.0, 4.0, 16.0, 8.0);
    liblila_dom_canvas.setFill(1.0, 1.0, 1.0, 1.0);
    liblila_dom_canvas.fillText("LILA", 2.0, 20.0);
    liblila_dom_canvas.present();
}
