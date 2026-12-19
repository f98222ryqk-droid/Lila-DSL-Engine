// audio_only_probe.ts — Slice 3 Part 1 probe: live code calls only a small
// WebAudio shim subset; dead functions carry WebGL, Canvas2D, Input and the
// unused WebAudio methods so DFE removes them from the binary and SSA module.

import { liblila_dom_webgl } from "../../runtime/shims/liblila_dom_webgl";
import { liblila_dom_canvas, liblila_dom_audio, liblila_dom_input } from "../../runtime/shims/liblila_dom_2d_audio";

const waveBuf = [0.0, 0.5, -0.5, 0.0];

Lila.game({ title: "SSA CTX AUDIO PROBE", width: 64, height: 48, wrap: false });

let gainNode = 0;
let oscNode = 0;
let destNode = 0;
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
    liblila_dom_webgl.viewport(0, 0, 64, 48);
    liblila_dom_webgl.clearColor(0.0, 0.0, 0.0, 1.0);
    liblila_dom_webgl.clear(16384);
    liblila_dom_webgl.drawArrays(4, 0, 3);
    liblila_dom_webgl.present();
}

function dead_canvas(): void {
    liblila_dom_canvas.clear(0.0, 0.0, 0.0, 1.0);
    liblila_dom_canvas.setFill(1.0, 0.0, 0.0, 1.0);
    liblila_dom_canvas.fillRect(1.0, 1.0, 8.0, 8.0);
    liblila_dom_canvas.fillText("DEAD", 2.0, 12.0);
    liblila_dom_canvas.arc(16.0, 16.0, 5.0, 0.0, 6.28);
    liblila_dom_canvas.save();
    liblila_dom_canvas.restore();
    liblila_dom_canvas.present();
}

function dead_input(): void {
    liblila_dom_input.beginFrame();
    let a = liblila_dom_input.keyDown("left");
    let b = liblila_dom_input.keyPressed("fire");
    let c = liblila_dom_input.touchX();
    let d = liblila_dom_input.touchY();
    let e = liblila_dom_input.touchPhase();
    let f = liblila_dom_input.requestAnimationFrame();
    let g = liblila_dom_input.nowMs();
    let keep = a + b + c + d + e + f + g;
}

function dead_unused_audio(): void {
    let b = liblila_dom_audio.createBufferSource();
    let d = liblila_dom_audio.destination();
    liblila_dom_audio.setWaveform(b, 1);
    liblila_dom_audio.setBuffer(b, waveBuf);
    liblila_dom_audio.connect(b, d);
    liblila_dom_audio.stop(b, 1.0);
}

function init(): void {
    gainNode = liblila_dom_audio.createGain();
    oscNode = liblila_dom_audio.createOscillator();
    destNode = liblila_dom_audio.destination();
    liblila_dom_audio.setGain(gainNode, 0.5);
    liblila_dom_audio.setFrequency(oscNode, 220.0);
    liblila_dom_audio.connect(oscNode, gainNode);
    liblila_dom_audio.connect(gainNode, destNode);
    liblila_dom_audio.start(oscNode, 0.0);
}

function update(): void {
    tick = tick + 1;
    liblila_dom_audio.render();
}
