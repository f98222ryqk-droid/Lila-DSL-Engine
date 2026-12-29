(() => {
"use strict";

const CART_NAME = "{{CART_NAME}}";
const BUILD_ID = "{{BUILD_ID}}";
const WASM_FILE = "{{WASM_FILE}}";
const CART_B64 = "{{CART_B64}}";
const PACK_ENABLED = {{PACK_ENABLED}};
const PACK_FILE = "{{PACK_FILE}}";
const SPF = 735;
const TICK = 1 / 60;

const cv = document.getElementById("screen");
const ctx = cv.getContext("2d");
const KEYMAP = {
  ArrowLeft: 1, KeyA: 1,
  ArrowRight: 2, KeyD: 2,
  ArrowUp: 4, KeyW: 4,
  Space: 8, KeyX: 8
};
let keyMask = 0, pointerMask = 0;

function setPointer(clientX, clientY) {
  const r = cv.getBoundingClientRect();
  const x = r.width > 0 ? (clientX - r.left) / r.width : 0.5;
  const y = r.height > 0 ? (clientY - r.top) / r.height : 0.5;
  let m = 8;
  if (x < 0.4) m |= 1; else if (x > 0.6) m |= 2;
  if (y < 0.4) m |= 4;
  pointerMask = m;
}
function touchPoint(e) {
  const t = e.touches && e.touches[0];
  if (t) setPointer(t.clientX, t.clientY);
}

addEventListener("keydown", (e) => {
  const b = KEYMAP[e.code];
  if (b) { keyMask |= b; e.preventDefault(); unlockAudio(); }
});
addEventListener("keyup", (e) => {
  const b = KEYMAP[e.code];
  if (b) { keyMask &= ~b; e.preventDefault(); }
});
addEventListener("blur", () => { keyMask = 0; pointerMask = 0; });
cv.addEventListener("pointerdown", (e) => {
  try { cv.setPointerCapture(e.pointerId); } catch (_) {}
  setPointer(e.clientX, e.clientY); e.preventDefault(); unlockAudio();
});
cv.addEventListener("pointermove", (e) => { if (e.buttons) setPointer(e.clientX, e.clientY); });
cv.addEventListener("pointerup", () => { pointerMask = 0; });
cv.addEventListener("pointercancel", () => { pointerMask = 0; });
cv.addEventListener("touchstart", (e) => { touchPoint(e); unlockAudio(); e.preventDefault(); }, { passive: false });
cv.addEventListener("touchmove", (e) => { touchPoint(e); e.preventDefault(); }, { passive: false });
cv.addEventListener("touchend", () => { pointerMask = 0; }, { passive: false });
cv.addEventListener("touchcancel", () => { pointerMask = 0; });

let actx = null, node = null, ringW = 0, ringR = 0;
const RING_LEN = 1 << 14, RING_MASK = RING_LEN - 1;
const ring = new Float32Array(RING_LEN);
function unlockAudio() {
  if (actx) { if (actx.state === "suspended") actx.resume(); return; }
  try { actx = new AudioContext({ sampleRate: 44100 }); }
  catch (_) { try { actx = new AudioContext(); } catch (_) { return; } }
  node = actx.createScriptProcessor(2048, 0, 1);
  node.onaudioprocess = (e) => {
    const out = e.outputBuffer.getChannelData(0);
    for (let i = 0; i < out.length; i++) {
      out[i] = ringR < ringW ? ring[ringR++ & RING_MASK] : 0;
    }
  };
  node.connect(actx.destination);
}

function b64bytes(b64) {
  const s = atob(b64), a = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) a[i] = s.charCodeAt(i);
  return a;
}
function showError(msg) {
  ctx.fillStyle = "#000";
  ctx.fillRect(0, 0, cv.width, cv.height);
  ctx.fillStyle = "#f88";
  ctx.font = "14px monospace";
  ctx.fillText(String(msg).slice(0, 64), 12, 28);
  console.error(msg);
}

let ex = null, mem = null, memBase = 0, blobPtr = 0, sramPtr = 0;
let scratchOff = 0, pcmView = null, capVerts = 6000;
let fillCache = new Map();
let packState = null, detMode = false, audioAbs = 0, audioDigest = 0x811c9dc5;

function hexHash() {
  if (!ex || !ex.lila_state_hash) return "0x0000000000000000";
  const h = BigInt.asUintN(64, BigInt(ex.lila_state_hash()));
  return "0x" + h.toString(16).toUpperCase().padStart(16, "0");
}

function fnvBytes(h, u8) {
  for (let i = 0; i < u8.length; i++) h = (((h ^ u8[i]) >>> 0) * 16777619) >>> 0;
  return h >>> 0;
}

async function loadPack() {
  const r = await fetch(PACK_FILE);
  if (!r.ok) throw new Error(`cannot fetch ${PACK_FILE}: HTTP ${r.status}`);
  const bytes = new Uint8Array(await r.arrayBuffer());
  const dataPages = Math.ceil(bytes.length / 65536);
  const basePage = ex.memory.grow(dataPages + 1);
  const addr = basePage * 65536;
  const scratch = addr + dataPages * 65536;
  new Uint8Array(ex.memory.buffer, addr, bytes.length).set(bytes);
  const rc = ex.lila_pak_load(addr, bytes.length);
  if (rc < 0) {
    let name = "";
    try {
      if (ex.lila_pak_error_name) {
        const n = ex.lila_pak_error_name(rc, scratch, 128) | 0;
        if (n > 0) {
          const len = Math.min(n, 127);
          const u8 = new Uint8Array(ex.memory.buffer, scratch, len);
          let s = "";
          for (let i = 0; i < len; i++) if (u8[i] !== 0) s += String.fromCharCode(u8[i]);
          name = s;
        }
      }
    } catch (_) {}
    throw new Error(`pak refused (rc ${rc}${name ? ": " + name : ""})`);
  }
  const regions = [];
  const nreg = ex.lila_pak_region_count ? (ex.lila_pak_region_count() | 0) : rc;
  for (let i = 0; i < nreg; i++) {
    const rrc = ex.lila_pak_region(i, scratch, scratch + 8, scratch + 12);
    if (rrc !== 0) throw new Error(`pak region row ${i} refused rc=${rrc}`);
    const dv = new DataView(ex.memory.buffer);
    const tu = new Uint8Array(ex.memory.buffer, scratch, 4);
    let tag = "";
    for (let j = 0; j < 4; j++) tag += String.fromCharCode(tu[j]);
    const index = dv.getUint32(scratch + 8, true);
    const len = dv.getUint32(scratch + 12, true);
    let digest = 0x811c9dc5;
    if (ex.lila_pak_region_ptr) {
      const p = ex.lila_pak_region_ptr(i);
      if (p) digest = fnvBytes(digest, new Uint8Array(ex.memory.buffer, p, len));
    }
    regions.push({ tag, index, len, digest: "0x" + (digest >>> 0).toString(16).toUpperCase().padStart(8, "0") });
  }
  return { addr, bytes: bytes.length, regions };
}

function remakeViews() {
  pcmView = new Int16Array(mem.buffer, memBase + scratchOff, SPF);
}

async function boot() {
  const cart = b64bytes(CART_B64);
  const r = await fetch(WASM_FILE);
  if (!r.ok) throw new Error(`cannot fetch ${WASM_FILE}: HTTP ${r.status}`);
  const wasmBytes = new Uint8Array(await r.arrayBuffer());
  const mod = await WebAssembly.instantiate(wasmBytes, {});
  ex = mod.instance.exports;
  for (const need of ["memory", "lila_init", "lila_frame", "lila_input_set",
                      "lila_stream_ptr", "lila_stream_count", "lila_audio_fill",
                      "lila_mem_ptr", "lila_blob_ptr", "lila_sram_ptr", "lila_sram_dirty"])
    if (!(need in ex)) throw new Error(`wasm is missing export "${need}"`);

  mem = ex.memory;
  memBase = ex.lila_mem_ptr();
  blobPtr = ex.lila_blob_ptr();
  sramPtr = ex.lila_sram_ptr();
  try {
    const saved = localStorage.getItem("lila_sram_v1");
    if (saved) new Uint8Array(mem.buffer, sramPtr, 256).set(b64bytes(saved));
  } catch (_) {}
  new Uint8Array(mem.buffer, blobPtr, cart.length).set(cart);
  const rc = ex.lila_init(blobPtr, cart.length);
  if (rc !== 0) throw new Error(`lila_init failed: rc=${rc}`);
  capVerts = ex.lila_cap_verts ? ex.lila_cap_verts() : 6000;
  // Audio scratch lives in the free tail padding of the engine audio region
  // (the old stream-relative offset broke when the stream moved to OutArena).
  // lila_audio_fill takes an ENGINE-space offset, so derive it from SRAM.
  scratchOff = (ex.lila_sram_ptr() - memBase) - 4096;
  if (PACK_ENABLED) {
    packState = await loadPack();
    console.log(`LILA pack ${PACK_FILE}: ${packState.regions.length} regions, ${packState.bytes} B`);
  }
  remakeViews();
  console.log(`LILA ${CART_NAME} build ${BUILD_ID}: abi ${ex.lila_version()}, mem ${ex.lila_mem_size() >> 20}MB`);
  detMode = new URLSearchParams(location.search).get("det") === "1";
  window.__LILA_EXPORT__ = {
    ready: true,
    cart: CART_NAME,
    pack: packState ? { loaded: true, bytes: packState.bytes, regions: packState.regions } : { loaded: false, regions: [] },
    hash: hexHash,
    step(n, mask) {
      const hashes = [];
      for (let f = 0; f < n; f++) {
        ex.lila_input_set((mask || 0) >>> 0);
        ex.lila_frame();
        const got = ex.lila_audio_fill(scratchOff, SPF);
        if (got > 0 && pcmView) {
          for (let i = 0; i < got; i++) {
            const v = pcmView[i];
            audioAbs += Math.abs(v);
            audioDigest = (((audioDigest ^ (v & 0xff)) >>> 0) * 16777619) >>> 0;
            audioDigest = (((audioDigest ^ ((v >> 8) & 0xff)) >>> 0) * 16777619) >>> 0;
          }
        }
        hashes.push(hexHash());
      }
      renderStream();
      return { hashes, last: hashes.length ? hashes[hashes.length - 1] : null, audioAbs,
               audioDigest: "0x" + (audioDigest >>> 0).toString(16).toUpperCase().padStart(8, "0") };
    }
  };
  if (!detMode) requestAnimationFrame(loop);
}

let last = 0, acc = 0;
function loop(t) {
  requestAnimationFrame(loop);
  if (last === 0) last = t;
  acc += Math.min((t - last) / 1000, 5 * TICK);
  last = t;
  let steps = 0;
  while (acc >= TICK && steps < 5) {
    ex.lila_input_set((keyMask | pointerMask) >>> 0);
    ex.lila_frame();
    const got = ex.lila_audio_fill(scratchOff, SPF);
    if (got > 0 && pcmView) {
      for (let i = 0; i < got; i++) {
        if (ringW - ringR >= RING_LEN) ringR++;
        ring[ringW++ & RING_MASK] = pcmView[i] / 32768;
      }
    }
    acc -= TICK;
    steps++;
  }
  if (steps === 5) acc = 0;
  renderStream();
  if (ex.lila_sram_dirty()) {
    try {
      const bytes = new Uint8Array(mem.buffer, sramPtr, 256);
      let s = "";
      for (let i = 0; i < 256; i++) s += String.fromCharCode(bytes[i]);
      localStorage.setItem("lila_sram_v1", btoa(s));
    } catch (_) {}
  }
}

function renderStream() {
  const n = ex.lila_stream_count();
  ctx.setTransform(1, 0, 0, 1, 0, 0);
  ctx.globalCompositeOperation = "source-over";
  ctx.fillStyle = "#000";
  ctx.fillRect(0, 0, cv.width, cv.height);
  if (n <= 0) return;
  let count = Math.min(n, capVerts);
  count -= count % 3;
  const dv = new DataView(mem.buffer, ex.lila_stream_ptr(), count * 14);
  let op = "source-over";
  for (let i = 0; i < count; i += 3) {
    const o0 = i * 14;
    const rgba = dv.getUint32(o0 + 8, true);
    const tok = dv.getUint16(o0 + 12, true);
    const want = (tok & 1) ? "lighter" : "source-over";
    if (want !== op) ctx.globalCompositeOperation = op = want;
    let style = fillCache.get(rgba);
    if (style === undefined) {
      const a = rgba & 255, r = (rgba >>> 24) & 255, g = (rgba >>> 16) & 255, b = (rgba >>> 8) & 255;
      style = `rgba(${r},${g},${b},${a / 255})`;
      if (fillCache.size < 4096) fillCache.set(rgba, style);
    }
    ctx.fillStyle = style;
    ctx.beginPath();
    ctx.moveTo(dv.getInt16(o0, true), dv.getInt16(o0 + 2, true));
    ctx.lineTo(dv.getInt16(o0 + 14, true), dv.getInt16(o0 + 16, true));
    ctx.lineTo(dv.getInt16(o0 + 28, true), dv.getInt16(o0 + 30, true));
    ctx.closePath();
    ctx.fill();
  }
}

boot().catch((e) => showError(e && e.message ? e.message : e));
})();
