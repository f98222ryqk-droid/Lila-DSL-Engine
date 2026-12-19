// demo/front/ts_dom_2d_audio_shim.ts — Slice 5 liblila_dom Canvas2D /
// WebAudio / Input shim gate cart.
//
// A 64x48 Canvas2D scene + WebAudio node graph + keyboard/touch input read
// through the deterministic fixed tick, compiled through the normal frontend
// pipeline. The imports are stripped by the frontend: calls become native
// DOM_OP selectors over the hidden hashed __dom_aux array.

import { liblila_dom_canvas, liblila_dom_audio, liblila_dom_input } from "../../runtime/shims/liblila_dom_2d_audio";

Lila.game({ title: "DOM 2D AUDIO SHIM", width: 64, height: 48, wrap: false });
Lila.style({ name: "main", light: [0.35, 0.60, 0.85], quantize: 24 });

const waveBuf = [
  0.0, 0.25, 0.5, 0.25, 0.0, -0.25, -0.5, -0.25,
  0.0, 0.13, 0.38, 0.5, 0.38, 0.13, -0.13, -0.25,
];

let gainNode = 0;
let oscNode = 0;
let bufNode = 0;
let destNode = 0;
let linGrad = 0;
let radGrad = 0;
let linGrad2 = 0;
let paddleX = 12.0;
let paddleTarget = 12.0;
let keyPresses = 0;
let touchStarts = 0;
let touchMoves = 0;
let touchEnds = 0;
let tick = 0;
let clockMs = 0.0;

function init() {
    gainNode = liblila_dom_audio.createGain();
    oscNode = liblila_dom_audio.createOscillator();
    bufNode = liblila_dom_audio.createBufferSource();
    destNode = liblila_dom_audio.destination();
    liblila_dom_audio.setGain(gainNode, 0.5);
    liblila_dom_audio.setFrequency(oscNode, 220.0);
    liblila_dom_audio.setWaveform(oscNode, 0);
    liblila_dom_audio.setGain(bufNode, 0.75);
    liblila_dom_audio.setBuffer(bufNode, waveBuf);
    liblila_dom_audio.connect(oscNode, gainNode);
    liblila_dom_audio.connect(bufNode, gainNode);
    liblila_dom_audio.connect(gainNode, destNode);
    liblila_dom_audio.start(oscNode, 0.0);
    liblila_dom_audio.start(bufNode, 0.25);
    liblila_dom_audio.stop(bufNode, 5.0);

    linGrad = liblila_dom_canvas.createLinearGradient(2.0, 20.0, 30.0, 20.0);
    liblila_dom_canvas.addColorStop(linGrad, 0.0, 0.95, 0.25, 0.2, 1.0);
    liblila_dom_canvas.addColorStop(linGrad, 0.5, 0.2, 0.9, 0.35, 1.0);
    liblila_dom_canvas.addColorStop(linGrad, 1.0, 0.2, 0.35, 0.95, 1.0);
    radGrad = liblila_dom_canvas.createRadialGradient(48.0, 26.0, 0.0, 48.0, 26.0, 7.0);
    liblila_dom_canvas.addColorStop(radGrad, 0.0, 1.0, 0.9, 0.25, 1.0);
    liblila_dom_canvas.addColorStop(radGrad, 1.0, 0.15, 0.15, 0.7, 1.0);
    linGrad2 = liblila_dom_canvas.createLinearGradient(36.0, 36.0, 56.0, 44.0);
    liblila_dom_canvas.addColorStop(linGrad2, 0.0, 0.9, 0.3, 0.8, 1.0);
    liblila_dom_canvas.addColorStop(linGrad2, 1.0, 0.2, 0.9, 0.9, 1.0);
}

function update() {
    liblila_dom_input.beginFrame();
    tick = liblila_dom_input.requestAnimationFrame();
    clockMs = liblila_dom_input.nowMs();
    if (liblila_dom_input.keyDown("left") != 0) {
        paddleTarget = f32(paddleTarget - 0.6);
    }
    if (liblila_dom_input.keyDown("right") != 0) {
        paddleTarget = f32(paddleTarget + 0.6);
    }
    if (liblila_dom_input.keyPressed("fire") != 0) {
        keyPresses = keyPresses + 1;
        liblila_dom_audio.setFrequency(oscNode, f32(220.0 + keyPresses * 11.0));
    }
    if (liblila_dom_input.touchActive() != 0) {
        paddleTarget = liblila_dom_input.touchX();
        touchMoves = touchMoves + 1;
    }
    let ph = liblila_dom_input.touchPhase();
    if (ph == 1) { touchStarts = touchStarts + 1; }
    if (ph == 3) { touchEnds = touchEnds + 1; }
    if (paddleTarget < 6.0) { paddleTarget = 6.0; }
    if (paddleTarget > 34.0) { paddleTarget = 34.0; }
    paddleX = f32(paddleX + (paddleTarget - paddleX) * 0.25);

    liblila_dom_audio.render();

    liblila_dom_canvas.clear(0.02, 0.03, 0.05, 1.0);
    liblila_dom_canvas.setFill(1.0, 1.0, 1.0, 1.0);
    liblila_dom_canvas.fillText("LILA", 2.0, 2.0);

    liblila_dom_canvas.setFillGradient(linGrad);
    liblila_dom_canvas.fillRect(2.0, 20.0, 28.0, 12.0);
    liblila_dom_canvas.setFillGradient(radGrad);
    liblila_dom_canvas.arc(48.0, 26.0, 7.0, 0.0, 6.28);
    liblila_dom_canvas.setFillGradient(linGrad2);
    liblila_dom_canvas.roundRect(36.0, 36.0, 20.0, 8.0, 2.0);

    liblila_dom_canvas.save();
    liblila_dom_canvas.translate(paddleX, 36.0);
    liblila_dom_canvas.rotate(f32(0.2 + 0.01 * tick));
    liblila_dom_canvas.scale(1.0, 0.75);
    liblila_dom_canvas.setFill(0.95, 0.55, 0.15, 0.9);
    liblila_dom_canvas.fillRect(-4.0, -4.0, 8.0, 8.0);
    liblila_dom_canvas.restore();

    liblila_dom_canvas.setStroke(0.2, 0.95, 0.55, 1.0);
    liblila_dom_canvas.strokeRect(4.0, 34.0, 22.0, 10.0);
    liblila_dom_canvas.present();
}
