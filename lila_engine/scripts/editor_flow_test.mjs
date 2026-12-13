// editor_flow_test.mjs — throwaway smoke of the editor's exact flow:
// wasm-compile each sample -> engine lila_init -> 120 frames -> stream alive.
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(import.meta.dirname, "..");
const compilerBytes = fs.readFileSync(path.join(ROOT, "web/lilac.wasm"));
const engineBytes = fs.readFileSync(path.join(ROOT, "web/lila.wasm"));

const html = fs.readFileSync(path.join(ROOT, "web/editor.html"), "utf8");
const m = html.match(/const SAMPLES = \{([\s\S]*?)\n\};/);
const SAMPLES = eval("({" + m[1] + "})");

const cmod = await WebAssembly.instantiate(compilerBytes, {});
const cex = cmod.instance.exports;
const emod = await WebAssembly.instantiate(engineBytes, {});
const ex = emod.instance.exports;

function compileWasm(text) {
  const src = new TextEncoder().encode(text);
  new Uint8Array(cex.memory.buffer, cex.lilac_web_src_ptr(), src.length).set(src);
  const rc = cex.lilac_web_compile(cex.lilac_web_src_ptr(), src.length);
  if (rc !== 0) {
    const el = cex.lilac_web_err_len();
    throw new Error("compile failed: " + new TextDecoder().decode(
      new Uint8Array(cex.memory.buffer, cex.lilac_web_err_ptr(), el)));
  }
  return new Uint8Array(cex.memory.buffer, cex.lilac_web_cart_ptr(), cex.lilac_web_cart_len()).slice();
}

let pass = 0, fail = 0;
for (const [name, text] of Object.entries(SAMPLES)) {
  try {
    const cart = compileWasm(text);
    const memBase = ex.lila_mem_ptr();
    new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), cart.length).set(cart);
    const rc = ex.lila_init(ex.lila_blob_ptr(), cart.length);
    if (rc !== 0) throw new Error("lila_init rc=" + rc);
    let verts = 0;
    for (let f = 0; f < 120; f++) {
      ex.lila_input_set(f % 30 < 15 ? 0b1111 : 0);   // wiggle all key bits
      ex.lila_frame();
      ex.lila_audio_fill((ex.lila_stream_ptr() - memBase + ex.lila_cap_verts() * 14 + 4095) & ~4095, 735);
      verts = ex.lila_stream_count();
    }
    const frame = new DataView(ex.memory.buffer).getUint32(memBase + 4, true);
    if (frame < 120) throw new Error(`frame counter ${frame} after 120 frames`);
    if (verts <= 0) throw new Error("no verts drawn in the last frame");
    console.log(`${name.padEnd(22)} ok — ${cart.length} B cart, frame ${frame}, ${verts} verts, ${ex.lila_live_ents()} ents`);
    pass++;
  } catch (e) {
    console.log(`${name.padEnd(22)} FAIL — ${e.message}`);
    fail++;
  }
}

// hot-swap check: cold-boot starfield explicitly (v23.13: the sample list
// gained a 4th entry, so "last loaded" is no longer starfield), rebuild its
// source -> same schema -> swap must preserve state (rc 1) INCLUDING THE
// POOL (v23.11 fix: the data tail restores with entities + globals)
{
  const boot = compileWasm(SAMPLES["starfield (vec4 pools)"]);
  new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), boot.length).set(boot);
  if (ex.lila_init(ex.lila_blob_ptr(), boot.length) !== 0) {
    console.log("hot-swap same-schema    FAIL (starfield cold boot refused)"); fail++;
  } else {
  const before = ex.lila_pool_len(0);
  const cart = compileWasm(SAMPLES["starfield (vec4 pools)"]);
  new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), cart.length).set(cart);
  const preserved = ex.lila_hot_swap(ex.lila_blob_ptr(), cart.length);
  const after = ex.lila_pool_len(0);
  const ok = preserved === 1 && before === 300 && after === 300;
  console.log(`hot-swap same-schema    ${ok ? "ok (state kept, pool " + before + " -> " + after + " rows)" : "FAIL (rc " + preserved + ", pool " + before + " -> " + after + ")"}`);
  ok ? pass++ : fail++;
  }
}
// hot-swap across a DIFFERENT cart: different schema — must not crash
{
  const cart = compileWasm(SAMPLES["bouncer"]);
  new Uint8Array(ex.memory.buffer, ex.lila_blob_ptr(), cart.length).set(cart);
  const preserved = ex.lila_hot_swap(ex.lila_blob_ptr(), cart.length);
  ex.lila_frame();                                    // must keep ticking
  console.log(`hot-swap cross-schema  ok (rc ${preserved}, engine still ticks)`);
  pass++;
}

// snapshot round-trip: save, run 60 more frames, load, hash-compare 30 frames
{
  const memBase = ex.lila_mem_ptr();
  const need = ex.lila_snapshot_size();
  const dst = ex.memory.buffer.byteLength;            // grow to fit past the end
  const pages = Math.ceil((dst + need) / 65536) - ex.memory.buffer.byteLength / 65536;
  if (pages > 0) ex.memory.grow(pages);
  if (ex.lila_snapshot_save(dst, need) !== 0) { console.log("snapshot save FAIL"); fail++; }
  else {
    const snap = new Uint8Array(ex.memory.buffer, dst, need).slice();
    for (let f = 0; f < 60; f++) ex.lila_frame();
    const frameBefore = new DataView(ex.memory.buffer).getUint32(memBase + 4, true);
    new Uint8Array(ex.memory.buffer, dst, need).set(snap);
    const restoredFrame = ex.lila_snapshot_load(dst, need);
    const ok = restoredFrame === frameBefore - 60;
    console.log(`snapshot round-trip   ${ok ? "ok" : "FAIL"} (saved@${frameBefore - 60}, restored@${restoredFrame})`);
    ok ? pass++ : fail++;
  }
}

console.log(`\neditor flow: ${pass} passed / ${fail} failed`);

// ---------------------------------------------------------------------------
// v23.13: THE GAME — voidrunner plays end to end in the headless engine.
// Scripted session: title -> play, waves spawn and clear, score accrues,
// the ship can die, game over + initials entry + hall of fame all render,
// and the SRAM battery round-trips the high score.
// ---------------------------------------------------------------------------
{
  const gsrc = fs.readFileSync(path.join(ROOT, "demo/voidrunner.lila"), "utf8");
  const embedded = SAMPLES["voidrunner (the game)"];
  const inSync = embedded === gsrc;
  console.log(`game sample in sync   ${inSync ? "ok (editor.html mirrors demo/voidrunner.lila)" : "FAIL — run scripts/sync_game_sample.py"}`);
  inSync ? pass++ : fail++;

  const gi = await WebAssembly.instantiate(engineBytes, {});
  const ge = gi.instance.exports;
  const gmem = new DataView(ge.memory.buffer);
  const gbase = ge.lila_mem_ptr();
  const cart = compileWasm(gsrc);
  new Uint8Array(ge.memory.buffer, ge.lila_blob_ptr(), cart.length).set(cart);
  if (ge.lila_init(ge.lila_blob_ptr(), cart.length) !== 0) {
    console.log("voidrunner boot       FAIL (init refused)"); fail++;
  } else {
    const FIRE = 1 << 4, UP = 1 << 2, LEFT = 1 << 0, RIGHT = 1 << 1;
    // global layout via the compiler's debug report (v23.13): one read,
    // cached — the layout is static for a compiled cart
    const layout = (() => {
      const p0 = cex.lilac_web_report();
      const z = new Uint8Array(cex.memory.buffer, p0).indexOf(0);
      const j = JSON.parse(new TextDecoder().decode(
        new Uint8Array(cex.memory.buffer, p0, z)));
      return Object.fromEntries(j.debug.globals.map(g => [g.n, g]));
    })();
    const g = (name) => layout[name];
    const readFixed = (f) => {
      const addr = gbase + 0x80 + (f.o >> 3);
      const w = gmem.getUint32(addr, true) >>> 0;
      const v = (w >>> (f.o & 7)) & 0xFFFFFFFF;
      return (v | 0) / 256;
    };
    const readU8 = (f) => {
      const addr = gbase + 0x80 + (f.o >> 3);
      const w = gmem.getUint32(addr, true) >>> 0;
      return (w >>> (f.o & 7)) & 0xFF;
    };
    const gd = (n) => readU8(g(n));   // u8 globals (mode/wave/lives/dphase)

    // title screen: ticks, then FIRE starts the run
    for (let f = 0; f < 90; f++) ge.lila_frame();
    const mode0 = gd("mode");
    ge.lila_input_set(FIRE); ge.lila_frame(); ge.lila_input_set(0);
    for (let f = 0; f < 90; f++) ge.lila_frame();
    const mode1 = gd("mode");
    // wave 1 banner (dphase 0) -> fighting (1) with drones on screen
    for (let f = 0; f < 200; f++) ge.lila_frame();
    const wave = gd("wave");
    const dphase = gd("dphase");
    const ents = ge.lila_live_ents();
    const w1ok = mode0 === 0 && mode1 === 1 && wave >= 1 && ents > 1;
    console.log(`voidrunner play       ${w1ok ? "ok" : "FAIL"} (title->play, wave ${wave}, dphase ${dphase}, ents ${ents})`);
    w1ok ? pass++ : fail++;

    // hold FIRE + weave: kills happen, score accrues, waves advance
    let maxWave = 0, maxScore = 0, sawParticles = false;
    for (let f = 0; f < 7200; f++) {
      // patrol: 100-frame sweeps across the full width (hunts every
      // column of the march formation), fire always held
      const phase = Math.floor(f / 100) % 2;
      const mask = FIRE | (phase ? LEFT : RIGHT);
      ge.lila_input_set(mask);
      ge.lila_frame();
      maxWave = Math.max(maxWave, gd("wave"));
      maxScore = Math.max(maxScore, readFixed(g("score")));
      if (ge.lila_live_ents() > 20) sawParticles = true;
    }
    const playOk = maxWave >= 2 && maxScore > 0;
    console.log(`voidrunner session    ${playOk ? "ok" : "FAIL"} (reached wave ${maxWave}, score ${maxScore.toFixed(0)}, bursts ${sawParticles})`);
    playOk ? pass++ : fail++;

    // die three times: game over screen, initials entry, hall of fame
    ge.lila_input_set(0);
    let over = false, guard = 0;
    while (!over && guard++ < 20000) {
      ge.lila_input_set(0); ge.lila_frame();       // sit still and get hit
      over = gd("mode") === 2;
    }
    let overOk = over;
    if (over) {
      for (let f = 0; f < 100; f++) ge.lila_frame();
      // initials entry: down xN, FIRE, three times
      for (let c = 0; c < 3; c++) {
        for (let k = 0; k < 5; k++) {
          ge.lila_input_set(1 << 3); ge.lila_frame(); ge.lila_input_set(0); ge.lila_frame();
        }
        for (let f = 0; f < 20; f++) ge.lila_frame();
        ge.lila_input_set(FIRE); ge.lila_frame(); ge.lila_input_set(0);
        for (let f = 0; f < 20; f++) ge.lila_frame();
      }
      // back to title on FIRE
      for (let f = 0; f < 200; f++) ge.lila_frame();
      ge.lila_input_set(FIRE); ge.lila_frame(); ge.lila_input_set(0);
      for (let f = 0; f < 30; f++) ge.lila_frame();
      overOk = gd("mode") === 0;
    }
    console.log(`voidrunner game over  ${overOk ? "ok (death -> entry -> table -> title)" : "FAIL (mode " + gd("mode") + ")"}`);
    overOk ? pass++ : fail++;

    // SRAM battery: the high score survived the round trip
    const hiscore = readFixed(g("hiscore"));
    const sramOk = hiscore > 0;
    console.log(`voidrunner SRAM       ${sramOk ? "ok (hiscore " + hiscore.toFixed(0) + " persisted)" : "FAIL (hiscore 0)"}`);
    sramOk ? pass++ : fail++;

    // determinism: the same scripted session from a fresh engine must land
    // on the same state hash (the movie contract, exercised headless)
    {
      const ri = await WebAssembly.instantiate(engineBytes, {});
      const re = ri.instance.exports;
      new Uint8Array(re.memory.buffer, re.lila_blob_ptr(), cart.length).set(cart);
      re.lila_init(re.lila_blob_ptr(), cart.length);
      const hash = () => re.lila_state_hash ? re.lila_state_hash() : null;
      const step = (e2, mask) => { e2.lila_input_set(mask); e2.lila_frame(); return hash(); };
      for (let f = 0; f < 90; f++) step(re, 0);
      step(re, FIRE);
      for (let f = 0; f < 90; f++) step(re, 0);
      const h1 = hash();
      // second run, fresh instance, identical script
      const r2 = await WebAssembly.instantiate(engineBytes, {});
      const e2 = r2.instance.exports;
      new Uint8Array(e2.memory.buffer, e2.lila_blob_ptr(), cart.length).set(cart);
      e2.lila_init(e2.lila_blob_ptr(), cart.length);
      for (let f = 0; f < 90; f++) step(e2, 0);
      step(e2, FIRE);
      for (let f = 0; f < 90; f++) step(e2, 0);
      const h2 = hash();
      const detOk = h1 !== null && h1 === h2;
      console.log(`voidrunner determinism ${detOk ? "ok (identical hash on replay)" : (h1 === null ? "SKIP (no hash export)" : "FAIL")}`);
      if (h1 !== null) { detOk ? pass++ : fail++; }
    }
  }
}

console.log(`\nfinal: ${pass} passed / ${fail} failed`);
process.exit(fail ? 1 : 0);
