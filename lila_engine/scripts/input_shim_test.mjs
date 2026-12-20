// input_shim_test.mjs — Node-side logic test for web/input_actions.js
// (keyboard events, Gamepad API polling, touch areas, raw word layout) and
// for writing those words into the committed web/lila.wasm. A real browser /
// mobile touch device is not available in this environment; this test covers
// the pure shim math and the WASM pool-write integration.

import fs from "node:fs";
import path from "node:path";
import {
  newRawState, setKey, setTouch, pollGamepads, rawToWords,
  findRawPool, writeRawToEngine, KEY_BITS, TOUCH_BITS,
} from "../web/input_actions.js";

const ROOT = path.resolve(new URL("..", import.meta.url).pathname);
const argv = process.argv.slice(2);
const cart = argv[0] || null;
let checks = 0;
let failed = 0;
function check(name, cond, detail = "") {
  checks++;
  if (!cond) {
    failed++;
    console.error(`FAIL ${name}${detail ? " — " + detail : ""}`);
  }
}
function eq(name, got, want) {
  check(name, JSON.stringify(got) === JSON.stringify(want), `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`);
}

// ---- keyboard events ----
const raw = newRawState();
eq("unknown key ignored", setKey(raw, "KeyNope", true), false);
setKey(raw, "ArrowRight", true);
setKey(raw, "KeyD", true);
eq("keys_lo KeyD", raw.keysLo & (1 << KEY_BITS.KeyD), 1 << KEY_BITS.KeyD);
eq("keys_hi ArrowRight", raw.keysHi & (1 << (KEY_BITS.ArrowRight - 32)), 1 << (KEY_BITS.ArrowRight - 32));
setKey(raw, "KeyD", false);
eq("keyup clears KeyD", raw.keysLo & (1 << KEY_BITS.KeyD), 0);
const rawMod = newRawState();
setKey(rawMod, "ShiftLeft", true);
setKey(rawMod, "KeyF", true);
check("shift modifier bits", (rawMod.keysHi & (1 << (45 - 32))) !== 0 && (rawMod.keysLo & (1 << KEY_BITS.KeyF)) !== 0);

// ---- gamepad polling: 0, 1, 2 and 4 controllers ----
const gpNone = pollGamepads(newRawState(), [null, null, null, null]);
eq("no controllers neutral", rawToWords(gpNone), [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);

const mkPad = (axes, buttons) => ({
  connected: true,
  axes,
  buttons: Array.from({ length: 16 }, (_, i) => ({ pressed: !!buttons[i], value: buttons[i] ? 1 : 0 })),
});
const gpOne = pollGamepads(newRawState(), [mkPad([0.25, -1, 0, 0], { 0: true })]);
eq("one controller axis fixed", [gpOne.pads[0].ax[0], gpOne.pads[0].ax[1]], [64, -256]);
eq("one controller button a", gpOne.pads[0].btn, 1);
eq("missing controllers neutral pads", [gpOne.pads[1].btn, gpOne.pads[2].btn, gpOne.pads[3].btn], [0, 0, 0]);

const gpTwo = pollGamepads(newRawState(), [
  mkPad([1, 0, 0, 0], {}),
  mkPad([0.5, 0, 0, 0], { 0: true }),
  null,
  null,
]);
eq("two controllers raw words", rawToWords(gpTwo).slice(3, 13), [0, 256, 0, 0, 0, 1, 128, 0, 0, 0]);

const gpFour = pollGamepads(newRawState(), [
  null,
  null,
  mkPad([-1, 0, 0, 0], { 12: true }),
  mkPad([0.5, 0, 0, 0], {}),
]);
eq("controller 2 dpad_up + -1 axis", [gpFour.pads[2].btn, gpFour.pads[2].ax[0]], [1 << 12, -256]);
eq("controller 3 +0.5 axis", gpFour.pads[3].ax[0], 128);

// ---- touch areas ----
const rawTouch = newRawState();
setTouch(rawTouch, "a", true);
setTouch(rawTouch, "b", true);
check("touch bits a+b", rawTouch.touch === ((1 << TOUCH_BITS.a) | (1 << TOUCH_BITS.b)));
setTouch(rawTouch, "a", false);
check("touch release a keeps b", rawTouch.touch === (1 << TOUCH_BITS.b));

// ---- WASM integration: find hidden pool and write shim-produced words ----
if (cart) {
  const WASM = process.env.LILA_WASM || path.join(ROOT, "web/lila.wasm");
  const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
  const ex = instance.exports;
  const blob = fs.readFileSync(cart);
  const ptr = ex.lila_blob_ptr();
  new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
  const rc = ex.lila_init(ptr, blob.length);
  check("wasm init rc", rc === 0, `rc=${rc}`);
  const pool = findRawPool(ex);
  check("hidden raw pool found", pool >= 0, `pool=${pool}`);
  if (pool >= 0) {
    const w = rawToWords(gpTwo);
    check("write raw words to wasm pool", writeRawToEngine(ex, pool, gpTwo));
    check("pool cell row1 ax0 readback", ex.lila_pool_cell_read(pool, 3 + 0, 1, 0) === 128); // ax0 field=3? F_AX0=3 row1
    check("pool cell row0 klo readback", (ex.lila_pool_cell_read(pool, 7, 0, 0) & 0xffff) === (w[0] & 0xffff));
    ex.lila_frame();
    const h = BigInt.asUintN(64, BigInt(ex.lila_state_hash()));
    check("wasm frame ran after shim write", h !== 0n);
  }
}

console.log(`input_shim_test: ${checks - failed}/${checks} checks passed`);
if (failed > 0) process.exit(1);
