/* ============================================================
   TURBO RUSH — Simulation Core (turbo_rush_sim.ts) v3.1
   ------------------------------------------------------------
   The browser shell (WebGL, DOM, AudioContext, addEventListener,
   requestAnimationFrame) is stripped. The deterministic gameplay
   core is kept: car physics, traffic AI, coins, ramps, boost,
   collision, scoring, state machine.

   This file exercises the transpiler's three normalizations:
     A. Arrow-to-Fn lifting: const clamp = (v,a,b) => ... -> fn clamp
     B. Tuple/color scalarization: RGBA -> packed u32 (0xRRGGBBAA)
     C. Host-boundary stripping: no gl/DOM/Audio — just Lila.* API

   And Law 5 (3D Scene & Camera Lowering):
     M.lookAt -> cam3(x, y, z, yaw, pitch) — folded at compile time
     draw(G.box, M.mul(M.trans, M.scale), col) ->
       draw3d(baked_mesh_slot, verts, x, y, z, yaw, col)
     M.rotY(a) -> the draw3d yaw argument (runtime, ang units)
     M.rotZ(a) / M.rotX(a) with a LITERAL angle -> baked posed mesh
       slots (v3.1: the original's car body roll now transpiles)
     Lila.proj3(x,y,z) + Lila.projx()/projy()/projok() -> cam3-aware
       world->screen reads for billboard clouds (v3.1)
   Draw-space is LILA-native: x right, y forward, z up.

   v3.1 — THE FEATURE-PARITY PASS (vs the original WebGL game):
   every gameplay/visual feature of turbo-rush.ts that was missing
   from v3 or did not transpile cleanly:
     - MOUNTAINS + SNOW CAPS on the horizon (8 baked pyramids)
     - DRIFTING 3D-ANCHORED CLOUDS (proj3-projected sky sprites —
       the original's cloud puffs, at 6 verts instead of 288)
     - PLAYER PAINT ORDER FIX: Player now declared AFTER Traffic —
       the car paints ON TOP of traffic (v3 declared it first, so
       passing cars overpainted the player)
     - CAMERA SHAKE on crash (decaying x/z jitter on cam3)
     - BOOST CAMERA PULL-BACK (the FOV kick the fixed-90 engine
       cannot do — the chase cam lerps back/up while boosting)
     - MENU ORBIT CAMERA + CAR TURNTABLE (cam3 circles the car,
       atan2-aimed — the original menu's showcase pose)
     - STEER YAW: the whole car pivots into turns (rotY, runtime ang,
       offset-rotated parts — the original's M.rotY(-steer*.25); the
       original's 0.1-rad body roll needs a rigid-body matrix, which
       per-part baked rolls can't express without seams, so the yaw
       carries the lean)
     - LANDING SQUASH (baked squashed body dims) + DUST BURST +
       AIR TIME + "BIG AIR 20" bonus popup (+20 over 0.45s aloft)
     - POPUPS: TURBO! / coin 15 / CLOSE 30 / -1 HP / BIG AIR 20 —
       rising, fading screen texts (the original's popupAt layer)
     - COIN PATTERNS: straight lines AND zigzags, plus the RAMP
       ARC (7 coins over every ramp, sin-arched heights)
     - COIN BOB (sin float) on top of the spin
     - TRAFFIC RIDES RAMP SURFACES (the original's vertical(ent): cars
       track the ramp height while crossing, gravity-only — the launch
       kick is player-only) and the collision/near-miss checks are now
       3D (|playerY - carAlt| < 1.1 — jumping OVER a car does not crash,
       exactly the original's Math.abs(playerY - t.y) rule)
     - TRAFFIC WOBBLE (per-car phase, like the original's
       rotY(sin(time*2+ph)*.03))
     - FULL-DEPTH LANE DASHES: v3 drew dashes only 68 units deep;
       v3.1 wraps them individually to 280 (the original: 528)
     - FULL-DEPTH MOW BANDS with world-cell parity (360 deep)
     - CRASH DEBRIS doubled (12 chunks, 4 colors)
     - BEST SCORE PERSISTENCE: Lila.saved(0) reload at boot
     - GAME-OVER STATS: score + distance + top speed + best
   ============================================================ */

/* ---------- Normalization A: arrow-to-fn lifting ---------- */
const clamp = (v: number, a: number, b: number): number => v < a ? a : v > b ? b : v;
const ri = (a: number, b: number): number => a + Math.floor(Math.random() * (b - a + 1));

/* ---------- Lila engine config ---------- */
Lila.game({ title: "TURBO RUSH", width: 512, height: 384, fps: 60 });
Lila.key("left");
Lila.key("right");
Lila.key("boost");
Lila.key("fire");
Lila.key("pause");

/* ---------- HUD sprites (screen-space polys, fan-triangulated) ---------- */
Lila.sprite("sun", 12, [0, -8, 6, -6, 8, 0, 6, 6, 0, 8, -6, 6, -8, 0, -6, -6], 0xFFF6D8, { add: true });
Lila.sprite("heart", 6, [0, 4, -4, 0, -4, -2, -2, -3, 0, -2, 2, -3, 4, -2, 4, 0], 0xFF4040);
Lila.sprite("plate", 8, [-23, -5, 23, -5, 26, -2, 26, 2, 23, 5, -23, 5, -26, 2, -26, -2], 0xF2F6FF);
Lila.sprite("pillS", 8, [-29, -6, 29, -6, 29, 6, -29, 6], 0x1F3864);
Lila.sprite("pillL", 8, [-36, -6, 36, -6, 39, -3, 39, 3, 36, 6, -36, 6, -39, 3, -39, -3], 0x1F3864);
Lila.sprite("pillC", 8, [-10, -6, 10, -6, 13, -3, 13, 3, 10, 6, -10, 6, -13, 3, -13, -3], 0xF2F6FF);
Lila.sprite("bring", 10, [0, -16, 5, -15, 10, -13, 13, -10, 15, -5, 16, 0, 15, 5, 13, 10, 10, 13, 5, 15, 0, 16, -5, 15, -10, 13, -13, 10, -15, 5, -16, 0, -15, -5, -13, -10, -10, -13, -5, -15], 0xFFD23F);
Lila.sprite("bcore", 10, [0, -13, 4, -12, 8, -11, 11, -8, 12, -4, 13, 0, 12, 4, 11, 8, 8, 11, 4, 12, 0, 13, -4, 12, -8, 11, -11, 8, -12, 4, -13, 0, -12, -4, -11, -8, -8, -11, -4, -12], 0xF2F6FF);
Lila.sprite("pbtn", 6, [0, -4, 2, -3, 4, -1, 4, 1, 2, 3, 0, 4, -2, 3, -4, 1, -4, -1, -2, -3], 0x1F3864);
Lila.sprite("pbar", 2, [-1, -3, 1, -3, 1, 3, -1, 3], 0xF2F6FF);
Lila.sprite("pmut", 4, [-4, -2, -1, -2, 2, -4, 2, 4, -1, 2, -4, 2], 0xF2F6FF);
Lila.sprite("coinic", 5, [0, -4, 3, -3, 4, 0, 3, 3, 0, 4, -3, 3, -4, 0, -3, -3], 0xFFC93C);
Lila.sprite("cloud", 6, [-8, -1, -4, -3, 2, -3, 8, -1, 5, 1, -5, 1], 0xFFFFFF);
Lila.sprite("chevL", 3, [-4, -3, 2, 0, -4, 3], 0xFFFFFF);
Lila.sprite("chevR", 3, [4, -3, -2, 0, 4, 3], 0xFFFFFF);

/* ---------- text atoms (4x5 vector font, 10px advance) ---------- */
Lila.text("title", "TURBO RUSH");
Lila.text("sub", "FIRE TO RACE");
Lila.text("hint", "A/D  SPACE  P");
Lila.text("score", "SCORE");
Lila.text("kmh", "KM/H");
Lila.text("name", "SANAD");
Lila.text("boost", "BOOST");
Lila.text("paused", "PAUSED");
Lila.text("wreck", "WRECKED!");
Lila.text("best", "BEST");
Lila.text("hold", "HOLD");
Lila.text("dist", "DIST");
Lila.text("top", "TOP");
/* popup atoms — the original's floating score texts */
Lila.text("ptb", "TURBO!");
Lila.text("pcl", "CLOSE 30");
Lila.text("pba", "BIG AIR 20");
Lila.text("php", "-1 HP");

/* ---------- colors (Normalization B: packed RGBA int literals) ----------

/* ---------- game state (scalar globals only) ---------- */
let state: u8 = 0;
let score: fixed = 0;
let coinsGot: u8 = 0;
let dist: fixed = 0;
let topSpeed: fixed = 0;
let best: fixed = 0;
let t: u16 = 0;
let roadScroll: fixed = 0;
let spdU: fixed = 0;
let spdK: fixed = 0;
let pxm: fixed = 0;
let hp: u8 = 0;
let bgm: fixed = 0;
/* v3.1 camera dynamics: decaying crash shake + boost pull-back */
let shake: u8 = 0;
let shX: fixed = 0;
let shZ: fixed = 0;
let camB: fixed = 7.5;
let camH: fixed = 3.6;
let boostWas: u8 = 0;
let popCd: u8 = 0;

/* ---------- entities (scalar fields only — Normalization B) ----------
   Declaration order IS the paint order (draw0 -> entities by type):
   sky clouds first (behind everything 3D), mountains, roadside
   dressing, road paint (bands, dashes), ramps, coins, traffic —
   then the PLAYER ON TOP OF TRAFFIC (v3 declared it first: passing
   cars overpainted the car; v3.1 fixes the order), particles, the
   HUD, and the popups LAST (never overpainted). */
interface Cloud { x: fixed; y: fixed; z: fixed; s: fixed; v: fixed; }
interface Mtn { x: fixed; y: fixed; kind: u8; }
interface Tree { x: fixed; z: fixed; kind: u8; }
interface Band { x: fixed; y: fixed; k: u8; }
interface Dash { x: fixed; y: fixed; }
interface Ramp { x: fixed; y: fixed; }
interface Coin { x: fixed; y: fixed; h: fixed; ph: u8; }
interface Traffic {
  x: fixed; y: fixed; alt: fixed; va: fixed; speed: fixed; lane: u8;
  truck: bool; halfW: fixed; halfLen: fixed; scored: bool; col: u8;
  wob: fixed;
}
interface Player {
  x: fixed; y: fixed; vy: fixed; speed: fixed; boost: fixed;
  hearts: u8; invuln: u8; steer: fixed; airT: u8; sq: u8;
}
interface Particle { x: fixed; y: fixed; z: fixed; vx: fixed; vy: fixed; vz: fixed; life: u8; max: u8; kind: u8; }
interface Hud { ok: u8; }
interface Popup { x: fixed; y: fixed; vy: fixed; life: u8; kind: u8; }

/* ---------- Law 5: 3D geometry registry + matrix library ----------
   The transpiler detects M and G by name, activates 3D mode, and lowers:
     M.lookAt([eye], [target], [up]) -> cam3(x, y, z, yaw, pitch)
     M.rotY(a) -> the draw3d yaw arg (runtime ang units, 4096 = 360)
     M.rotZ(a) / M.rotX(a) with a literal -> baked posed mesh (v3.1)
     draw(G.box, M.mul(M.trans(x,y,z), M.scale(sx,sy,sz)), col) ->
       draw3d(<baked mesh slot>, verts, x, y, z, yaw, col) */
const G = { box: 0, cyl: 0, wedge: 0, pyr: 0 };
const M = { trans: 0, scale: 0, rotY: 0, rotZ: 0, rotX: 0, mul: 0, lookAt: 0, persp: 0 };

/* ---------- init ---------- */
function init() {
  best = Lila.saved(0);
  Lila.spawn(Player, { x: 0, y: 0, vy: 0, speed: 18, boost: 40, hearts: 3, invuln: 30, steer: 0, airT: 0, sq: 0 });
  for (let i = 0; i < 4; i++) {
    Lila.spawn(Traffic, { x: -2.8 + (i % 3) * 2.8, y: 140 + i * 70, alt: 0, va: 0, speed: 11 + i * 2, lane: i % 3, truck: i == 3, halfW: 1, halfLen: i == 3 ? 2.5 : 1.7, scored: false, col: i, wob: i * 17 });
  }
  for (let i = 0; i < 17; i++) {
    let side = i % 2 == 0 ? -1 : 1;
    Lila.spawn(Tree, { x: side * (6.5 + (i * 29) % 18), z: 10 + i * 13, kind: i % 5 });
  }
  /* v3.1: the horizon — 7 mountains, 3 sizes, 4 snow caps */
  Lila.spawn(Mtn, { x: -170, y: 300, kind: 1 });
  Lila.spawn(Mtn, { x: -95, y: 320, kind: 0 });
  Lila.spawn(Mtn, { x: -48, y: 285, kind: 2 });
  Lila.spawn(Mtn, { x: 60, y: 310, kind: 0 });
  Lila.spawn(Mtn, { x: 118, y: 335, kind: 2 });
  Lila.spawn(Mtn, { x: 175, y: 300, kind: 1 });
  Lila.spawn(Mtn, { x: -215, y: 330, kind: 3 });
  /* v3.1: the sky — 5 drifting clouds, world-anchored via proj3 */
  Lila.spawn(Cloud, { x: -60, y: 210, z: 32, s: 20, v: 0.9 });
  Lila.spawn(Cloud, { x: 55, y: 300, z: 40, s: 24, v: 0.7 });
  Lila.spawn(Cloud, { x: 120, y: 150, z: 27, s: 16, v: 1.2 });
  Lila.spawn(Cloud, { x: -125, y: 90, z: 36, s: 18, v: 1.0 });
  Lila.spawn(Cloud, { x: 20, y: 360, z: 44, s: 26, v: 0.6 });
  /* v3.1: full-depth road paint — mow bands (parity-locked) + dashes */
  for (let i = 0; i < 12; i++) {
    Lila.spawn(Band, { x: i % 2 == 0 ? -104 : 104, y: 6 + i * 30, k: i % 2 });
  }
  for (let i = 0; i < 20; i++) {
    Lila.spawn(Dash, { x: i % 2 == 0 ? -1.4 : 1.4, y: 2.4 + (i >> 1) * 28 });
  }
  Lila.spawn(Hud, { ok: 0 });
  state = 0;
}

/* ---------- helpers ---------- */
function popup(kind: u8, x: fixed, y: fixed) {
  /* rate-limited: pickups and near-misses can fire several frames in a
     row at boost speed — without the cooldown the live popup stack
     alone blows the 6000-vert budget (v3.1 fix) */
  if (popCd != 0) { return; }
  popCd = 12;
  Lila.spawn(Popup, { x: x, y: y, vy: -1.3, life: 42, kind: kind });
}

/* ---------- update ---------- */
function update() {
  t = t + 1;

  /* ----- ambient layer (runs in every state, like the original) ----- */
  for (const c of Lila.all(Cloud)) {
    /* v3.1 fix: clouds drift TOWARD the camera (the original's
       c.z += (speed*.05 + c.v)*dt) and respawn FAR ahead when they
       pass behind — v3.0's respawn sent them behind the camera where
       they never rendered (the VLM caught the empty sky) */
    c.y = c.y - ((state == 1 ? spdU * 5 / 100 : 1.5) + c.v);
    if (c.y < -20) {
      c.y = 330 + ri(0, 50);
      c.x = (ri(0, 1) == 0 ? -1 : 1) * (30 + ri(0, 120));
      c.z = 26 + ri(0, 20);
      c.s = 14 + ri(0, 12);
    }
  }
  for (const pt of Lila.all(Particle)) {
    pt.life = pt.life - 1;
    if (pt.life == 0) { Lila.kill(pt); continue; }
    /* v3.1: proper 3-space particles — x right, y forward, z up;
       gravity acts on z, the ground bounce at z 0.25 */
    pt.vz = pt.vz - 16 / 60;
    pt.x = pt.x + pt.vx / 60;
    pt.y = pt.y + pt.vy / 60;
    pt.z = pt.z + pt.vz / 60;
    if (pt.z < 0.25 && pt.vz < 0) { pt.z = 0.25; pt.vz = -pt.vz * 45 / 100; pt.vx = pt.vx * 7 / 10; }
  }
  for (const p of Lila.all(Popup)) {
    p.y = p.y + p.vy;
    p.life = p.life - 1;
    if (p.life == 0) { Lila.kill(p); }
  }
  if (popCd != 0) { popCd = popCd - 1; }
  if (shake != 0) {
    shake = shake - 1;
    shX = (Math.random() - 0.5) * shake * 0.030;
    shZ = (Math.random() - 0.5) * shake * 0.055;
  } else {
    shX = 0;
    shZ = 0;
  }

  if (state == 0 || state == 3) {
    if (Lila.btn("fire")) {
      for (const p of Lila.all(Player)) { Lila.kill(p); }
      for (const c of Lila.all(Traffic)) { Lila.kill(c); }
      for (const c of Lila.all(Coin)) { Lila.kill(c); }
      for (const r of Lila.all(Ramp)) { Lila.kill(r); }
      for (const pt of Lila.all(Particle)) { Lila.kill(pt); }
      for (const p of Lila.all(Popup)) { Lila.kill(p); }
      Lila.spawn(Player, { x: 0, y: 0, vy: 0, speed: 18, boost: 40, hearts: 3, invuln: 30, steer: 0, airT: 0, sq: 0 });
      for (let i = 0; i < 4; i++) {
        Lila.spawn(Traffic, { x: -2.8 + (i % 3) * 2.8, y: 140 + i * 70, alt: 0, va: 0, speed: 11 + i * 2, lane: i % 3, truck: i == 3, halfW: 1, halfLen: i == 3 ? 2.5 : 1.7, scored: false, col: i, wob: i * 17 });
      }
      dist = 0; score = 0; coinsGot = 0; topSpeed = 0; roadScroll = 0;
      shake = 0; shX = 0; shZ = 0; camB = 7.5; camH = 3.6; boostWas = 0; popCd = 0;
      state = 1;
    }
    return;
  }

  if (state == 2) {
    if (Lila.btn("pause")) { state = 1; }
    return;
  }
  if (Lila.btn("pause")) { state = 2; return; }

  for (const q of Lila.all(Player)) {
    let boosting = Lila.btn("boost") && q.boost > 1;
    q.boost = q.boost + (boosting ? -34 : 5) / 60;
    if (q.boost > 100) { q.boost = 100; }
    if (q.boost < 0) { q.boost = 0; }
    bgm = q.boost;

    /* v3.1: the boost FOV kick — the engine's fov is a fixed 90, so the
       chase cam lerps back/up instead (reads as a wider, faster view) */
    let camBT = boosting ? 8.0 : 7.5;
    let camHT = boosting ? 3.85 : 3.6;
    camB = camB + (camBT - camB) * 5 / 60;
    camH = camH + (camHT - camH) * 5 / 60;

    let target = 24 + dist * 12 / 1000;
    if (target > 46) { target = 46; }
    if (boosting) { target = target + 16; }
    q.speed = q.speed + (target - q.speed) * 16 / 600;
    dist = dist + q.speed / 60;
    score = score + q.speed * 6 / 600;
    roadScroll = roadScroll + q.speed;
    if (roadScroll > 768) { roadScroll = roadScroll - 768; }
    spdU = q.speed;
    spdK = q.speed * 36 / 10;
    pxm = q.x;
    hp = q.hearts;
    let ts = q.speed * 36 / 10;
    if (ts > topSpeed) { topSpeed = ts; }

    let st = 0;
    if (Lila.btn("left")) { st = st - 1; }
    if (Lila.btn("right")) { st = st + 1; }
    q.steer = q.steer + (st - q.steer) * 7 / 60;
    q.x = q.x + q.steer * 105 / 100 * q.speed / 26 / 60;
    if (q.x < -3.25) { q.x = -3.25; }
    if (q.x > 3.25) { q.x = 3.25; }

    /* ramp ground height under the car (player sits at y 0) */
    let ground: fixed = 0;
    for (const r of Lila.all(Ramp)) {
      let d = r.y;
      if (d < 0) { d = -d; }
      if (d < 2) {
        let h = 115 * (2 - d) / 400;
        if (h > ground) { ground = h; }
      }
    }
    if (q.y <= ground && q.vy <= 0) {
      /* v3.1: the landing juice — squash, dust burst, BIG AIR bonus */
      if (q.vy < -3.6) {
        q.sq = 9;
        for (let i = 0; i < 6; i++) {
          Lila.spawn(Particle, { x: q.x - 1 + i * 0.25, y: 0.6, z: 0.25, vx: -3 + i, vy: 2, vz: 4, life: 26, max: 26, kind: 1 });
        }
        if (q.airT > 27) {
          score = score + 20;
          popup(4, 256 + pxm * 18 - 50, 285);
        }
      }
      q.y = ground;
      q.vy = 0;
      q.airT = 0;
      if (ground > 0.01) { q.vy = q.speed * 26 / 100; }
    } else {
      q.vy = q.vy - 22 / 60;
      q.y = q.y + q.vy / 60;
      if (q.y < ground) { q.y = ground; q.vy = 0; }
    }
    if (q.y > 0.15) { q.airT = q.airT + 1; }
    if (q.sq != 0) { q.sq = q.sq - 1; }
    if (q.invuln != 0) { q.invuln = q.invuln - 1; }
    /* v3.1: TURBO! popup on the boost rising edge (once per press) */
    if (boosting && boostWas == 0) {
      popup(0, 256 + pxm * 18 - 30, 300);
    }
    boostWas = boosting ? 1 : 0;

    for (const c of Lila.all(Traffic)) {
      let rel = q.speed - c.speed;
      c.y = c.y - rel / 60;
      /* traffic vertical: gravity + ground clamp only — the ramp KICK is
         player-only in the original (vertical(ent) kicks only playerProxy),
         so cars never launch; the field stays for the 3D collision check
         (|playerY - carAlt| < 1.1 blocks the hit while the player flies
         OVER a car, exactly the original's Math.abs(playerY - t.y) rule) */
      let tg: fixed = 0;
      for (const r of Lila.all(Ramp)) {
        let rd = r.y - c.y;
        if (rd < 0) { rd = -rd; }
        if (rd < 2) {
          let h = 115 * (2 - rd) / 400;
          if (h > tg) { tg = h; }
        }
      }
      if (c.alt <= tg && c.va <= 0) {
        c.alt = tg;
        c.va = 0;
      } else {
        c.va = c.va - 22 / 60;
        c.alt = c.alt + c.va / 60;
        if (c.alt < tg) { c.alt = tg; c.va = 0; }
      }
      if (c.y < -14) { Lila.kill(c); continue; }
      let dz = c.y;
      if (dz < 0) { dz = -dz; }
      let dx = c.x - q.x;
      if (dx < 0) { dx = -dx; }
      let dv = q.y - c.alt;
      if (dv < 0) { dv = -dv; }
      if (q.invuln == 0 && dz < c.halfLen + 1.4 && dx < c.halfW + 0.75 && dv < 1.1) {
        q.hearts = q.hearts - 1;
        q.invuln = 132;
        q.speed = q.speed * 35 / 100;
        if (q.speed < 10) { q.speed = 10; }
        hp = q.hearts;
        shake = 16;
        for (let i = 0; i < 5; i++) {
          Lila.spawn(Particle, { x: (q.x + c.x) / 2, y: c.y / 2, z: c.alt + 0.6, vx: -5.5 + i, vy: 2, vz: 5, life: 38, max: 38, kind: 3 + i % 4 });
        }
        popup(3, 256 + pxm * 18 - 25, 295);
        if (q.hearts == 0) {
          state = 3;
          let sc = score;
          if (sc > best) { best = sc; Lila.save(0, sc); }
        }
      }
      if (!c.scored && c.y < 2.8) {
        c.scored = true;
        if (dx < c.halfW + 1.7 && dv < 1.1) {
          score = score + 30;
          popup(2, 256 + (c.x - pxm) * 20 - 40, 290);
        }
      }
    }

    for (const c of Lila.all(Coin)) {
      c.y = c.y - q.speed / 60;
      if (c.y < -10) { Lila.kill(c); continue; }
      let dz = c.y;
      if (dz < 0) { dz = -dz; }
      let dx = c.x - q.x;
      if (dx < 0) { dx = -dx; }
      let eh = 0.9 + c.h;
      if (dz < 1.5 && dx < 1.7 && q.y < eh + 1.2 && q.y > eh - 1.4) {
        Lila.kill(c);
        coinsGot = coinsGot + 1;
        score = score + 15;
        q.boost = q.boost + 16;
        if (q.boost > 100) { q.boost = 100; }
        for (let i = 0; i < 3; i++) {
          Lila.spawn(Particle, { x: c.x, y: c.y, z: eh, vx: -2 + i, vy: 0, vz: 6, life: 28, max: 28, kind: 2 });
        }
        popup(1, 256 + (c.x - pxm) * 30 - 10, 300);
      }
    }

    /* boost exhaust flames — spray backward + up, short-lived */
    if (boosting && (t & 1) == 0) {
      Lila.spawn(Particle, {
        x: q.x + ((t & 2) == 0 ? -0.5 : 0.5), y: -1.9, z: 0.4, vx: 0, vy: -9, vz: 1.5, life: 14, max: 14, kind: 0,
      });
    }
  }

  for (const r of Lila.all(Ramp)) {
    r.y = r.y - spdU / 60;
    if (r.y < -14) { Lila.kill(r); }
  }

  for (const tr of Lila.all(Tree)) {
    tr.z = tr.z - spdU / 60;
    if (tr.z < -6) {
      let side = (t & 1) == 0 ? -1 : 1;
      tr.x = side * (6.5 + ri(0, 18));
      tr.z = 170 + ri(0, 30);
      tr.kind = t % 5;
    }
  }

  /* v3.1: bands/dashes wrap individually — full-depth road paint */
  for (const b of Lila.all(Band)) {
    b.y = b.y - spdU / 60;
    if (b.y < -30) {
      b.y = b.y + 360;
      b.k = b.k + 12;
    }
  }
  for (const d of Lila.all(Dash)) {
    d.y = d.y - spdU / 60;
    if (d.y < -2) {
      d.y = d.y + 364;
    }
  }

  let want = 4 + dist / 500;
  if (want > 10) { want = 10; }
  let n = 0;
  for (const c of Lila.all(Traffic)) { n = n + 1; }
  if (n < want) {
    let lane = t % 3;
    let y = 400 + ri(0, 80);
    for (const c of Lila.all(Traffic)) {
      let dy = c.y - y;
      if (dy < 0) { dy = -dy; }
      if (c.lane == lane && dy < 45) { y = y + 90; }
    }
    let truck = Math.random() < 0.25;
    Lila.spawn(Traffic, {
      x: -2.8 + lane * 2.8, y: y, alt: 0, va: 0, speed: 11 + ri(0, 11), lane: lane, truck: truck,
      halfW: truck ? 1.05 : 0.95, halfLen: truck ? 2.5 : 1.7, scored: false, col: t / 7 % 7, wob: ri(0, 60),
    });
  }

  /* v3.1: coin patterns — straight lines AND zigzags (the original's
     spawnCoinPattern: 55% line of 7, else zigzag of 8) */
  if (t % 90 == 0) {
    let lane = t / 30 % 3;
    let x = -2.8 + lane * 2.8;
    if ((t / 90) % 2 == 0) {
      for (let i = 0; i < 7; i++) {
        Lila.spawn(Coin, { x: x, y: 400 + i * 6, h: 0, ph: i * 40 });
      }
    } else {
      let l = lane;
      for (let i = 0; i < 8; i++) {
        Lila.spawn(Coin, { x: -2.8 + l * 2.8, y: 400 + i * 7, h: 0, ph: i * 40 });
        if (i % 2 == 1) { l = (l + 1 + t / 45 % 2) % 3; }
      }
    }
  }

  if (t % 300 == 0 && dist > 250) {
    let lane = t / 5 % 3;
    let x = -2.8 + lane * 2.8;
    Lila.spawn(Ramp, { x: x, y: 430 });
    /* the ramp arc — 7 coins over the jump, sin-arched (the original's
       spawnRamp coin trail) */
    for (let i = 0; i < 7; i++) {
      let h = Math.sin(i / 6 * Math.PI) * 2.2;
      Lila.spawn(Coin, { x: x, y: 442 - i * 5, h: h, ph: i * 40 });
    }
  }
}

/* ---------- world draw — Law 5 lowers the 3D calls ----------
   Chase cam matching the original (VLM-fitted): eye 7.5 behind / 3.6 up,
   aiming 16.5 ahead / 0.23 up (~ -8.0 deg down-tilt). v3.1 adds the
   menu orbit (cam3 circles the car, atan2-aimed), the crash shake
   (shX/shZ jitter) and the boost pull-back (camB/camH lerp). */
function draw() {
  let view = M.lookAt([0, -7.5, 3.6], [0, 16.5, 0.23], [0, 0, 1]);

  if (state == 0) {
    /* v3.1 menu showcase: the camera orbits the car (radius 5.5 — INSIDE
       the tree ring so no scenery looms over the lens; the original's
       8-radius orbit + 8.5+ tree clearance), atan2-aimed back at the
       origin (the empirically verified cam3-yaw form: atan2(camY, -camX));
       the car turns on a turntable (see draw(p: Player)) */
    let a = t / 85;
    let cx = Math.sin(a) * 5.5;
    let cy = Math.cos(a) * 5.5 - 3;
    Lila.cam3(cx, cy, 3.4, Math.atan2(cy, 0 - cx), -285);
  } else {
    Lila.cam3(pxm * 55 / 100 + shX, 0 - camB, camH + shZ, 0, -91);
  }

  /* ground v3.2.2 (the horizon fix + the near-plane fix): tile the ground
     into 60-unit-deep STRIPS on ONE shared lattice — the first strip spans
     [-4, 56] so (a) its near edge rides 3.5 units ahead of the camera
     (cam y -7.5; the v3.2 first pass centered a strip whose near edge sat
     1.5 units from the lens, and the near-plane clip tore the quad — raw
     sky at screen x 64/448, caught by the live canvas probe), and (b) NO
     strip ever straddles the camera. Ground below y -3.55 projects below
     the screen bottom (pitch -91 ang), so nothing visible is lost. The
     lattice continues [56,116] … [806,866] — 15 strips — sharing edges
     with the road/shoulder segments so no seam can open beside the road
     (an earlier pass mislatticed grass at 64 vs road at 60 and left a
     42.5-unit gap at y (-4, 38.5)). Every tri spans <= ~90 view units,
     holding the Q24.8 quantization budget; far strips blend into the fog
     line like the original. Draw calls only — the sim core never touches
     these. */
  for (let i = 0; i < 15; i++) {
    let sy = 26 + i * 60;
    draw(G.box, M.mul(M.trans(-201.5, sy, -0.62), M.scale(405, 60, 1)), 0x4FB84EFF);
    draw(G.box, M.mul(M.trans(201.5, sy, -0.62), M.scale(405, 60, 1)), 0x4FB84EFF);
    draw(G.box, M.mul(M.trans(0, sy, -0.52), M.scale(8.8, 60, 1)), 0x4A4F5CFF);
    draw(G.box, M.mul(M.trans(-4.3, sy, -0.02), M.scale(0.11, 60, 0.1)), 0xF8F8F0FF);
    draw(G.box, M.mul(M.trans(4.3, sy, -0.02), M.scale(0.11, 60, 0.1)), 0xF8F8F0FF);
  }
}

/* ---------- per-entity draws (paint order = declaration order) ---------- */

function draw(c: Cloud) {
  /* v3.1: world-anchored sky sprite — proj3 through the cam3 registers
     (screen px + perspective scale), fog-tinted white. Drawn FIRST so
     the 3D pass (mountains, traffic) paints over it correctly. */
  let sc = Lila.proj3(c.x, c.y, c.z);
  if (Lila.projok()) {
    let al = 176;
    if (c.y < -80) { al = 208; }
    Lila.draw("cloud", Lila.projx(), Lila.projy(), 0, sc * c.s / 16, 0xFFFFFF00 + al);
  }
}

function draw(m: Mtn) {
  /* v3.1: the horizon — 3 baked pyramid sizes, snow caps on 4.
     Fog (130..470) washes them to pale silhouettes exactly like the
     original's mountains at the fog range. */
  if (m.kind == 0) {
    draw(G.pyr, M.mul(M.trans(m.x, m.y, 0), M.scale(54, 54, 36)), 0x7FA8C9FF);
    draw(G.pyr, M.mul(M.trans(m.x, m.y, 11), M.scale(22, 22, 14)), 0xF2F7FBFF);
  } else if (m.kind == 1) {
    draw(G.pyr, M.mul(M.trans(m.x, m.y, 0), M.scale(74, 74, 48)), 0x7FA8C9FF);
    draw(G.pyr, M.mul(M.trans(m.x, m.y, 15), M.scale(30, 30, 18)), 0xF2F7FBFF);
  } else if (m.kind == 2) {
    draw(G.pyr, M.mul(M.trans(m.x, m.y, 0), M.scale(96, 96, 62)), 0x8FB4D4FF);
  } else {
    draw(G.pyr, M.mul(M.trans(m.x, m.y, 0), M.scale(64, 64, 40)), 0x76A0C4FF);
  }
}

function draw(b: Band) {
  /* v3.1: full-depth mow bands (30-unit lattice, 360 deep), color
     locked to the WORLD band index so the pattern never pops on wrap.
     Bands past y 200 are sub-pixel at the fog line — culled (the
     vert budget is 6000/frame and the sky features need headroom). */
  if (b.y > 200) { return; }
  draw(G.box, M.mul(M.trans(b.x, b.y, 0.01), M.scale(195.6, 30, 0.02)), (b.k & 1) == 0 ? 0x5BC95AFF : 0x4FB84EFF);
}

function draw(d: Dash) {
  /* v3.1: full-depth lane dashes (21.5-unit lattice, 280 deep — v3
     stopped at 68; the original runs them 528). Culled past y 200
     (sub-pixel at the fog line, frees the vert budget). */
  if (d.y > 200) { return; }
  draw(G.box, M.mul(M.trans(d.x, d.y, 0.01), M.scale(0.32, 0.85, 0.06)), 0xF6F6EFFF);
}

function draw(tr: Tree) {
  /* fog-dot cull — trees past z 150 are sub-pixel dots at the fog line */
  if (tr.z > 150) { return; }
  if (tr.kind < 2) {
    draw(G.box, M.mul(M.trans(tr.x, tr.z, 1.1), M.scale(0.9, 0.9, 2.3)), 0x8A5A33FF);
    if (tr.kind == 0) {
      draw(G.box, M.mul(M.trans(tr.x, tr.z, 3.2), M.scale(4.0, 4.0, 3.6)), 0x2E9E4FFF);
      draw(G.box, M.mul(M.trans(tr.x, tr.z, 5.1), M.scale(2.2, 2.2, 2.0)), 0x37B45CFF);
    } else {
      draw(G.box, M.mul(M.trans(tr.x, tr.z, 3.1), M.scale(3.2, 3.2, 3.0)), 0x37B45CFF);
      draw(G.box, M.mul(M.trans(tr.x, tr.z, 4.7), M.scale(1.9, 1.9, 1.8)), 0x2E9E4FFF);
    }
  } else if (tr.kind == 2) {
    draw(G.box, M.mul(M.trans(tr.x, tr.z, 0.7), M.scale(2.5, 2.1, 1.5)), 0x2E9E4FFF);
  } else if (tr.kind == 3) {
    draw(G.box, M.mul(M.trans(tr.x, tr.z, 0.6), M.scale(1.8, 1.5, 1.1)), 0x9AA3ADFF);
  } else {
    /* roadside billboard: chunky pole + wide panel with the white sign
    face (the original's two-sided billboard — v3.1 added the face so it
    reads as a billboard, not a stray gray slab) */
    draw(G.box, M.mul(M.trans(tr.x, tr.z, 1.1), M.scale(1.0, 1.0, 2.2)), 0x8A5A33FF);
    let par = tr.z - Math.floor(tr.z / 2) * 2;
    let pc = par < 0.5 ? 0xA18FD8FF : 0x5B9BE0FF;
    draw(G.box, M.mul(M.trans(tr.x, tr.z, 2.6), M.scale(3.4, 0.1, 1.6)), pc);
    draw(G.box, M.mul(M.trans(tr.x, tr.z + (tr.x < 0 ? 0.12 : -0.12), 2.6), M.scale(2.2, 0.12, 0.9)), 0xF6F6EFFF);
  }
}

function draw(r: Ramp) {
  draw(G.wedge, M.mul(M.trans(r.x, r.y, 0), M.scale(3.6, 4.2, 1.15)), 0xFF9F1CFF);
  draw(G.box, M.mul(M.trans(r.x, r.y - 4.6, 0.03), M.scale(2.6, 0.8, 0.06)), 0xF6F6EFFF);
  draw(G.box, M.mul(M.trans(r.x, r.y - 6.4, 0.03), M.scale(2.6, 0.8, 0.06)), 0xF6F6EFFF);
}

function draw(c: Coin) {
  /* fog-dot cull + spinning gold slab — rotY folds to the draw3d yaw
     argument. v3.1: the height field (ramp arcs) + the sin bob float.
     Coins past y 180 are ~6px specks at the fog line — culled to keep
     the 6000-vert budget clear during sustained boost. */
  if (c.y > 180) { return; }
  let bob = Math.sin(t / 20 + c.ph) * 0.15;
  draw(G.box, M.mul(M.mul(M.trans(c.x, c.y, 0.9 + c.h + bob), M.rotY((t + c.ph) * 41)), M.scale(1.1, 0.28, 1.1)), 0xFFC93CFF);
}

function draw(c: Traffic) {
  /* fog-dot culls: cars beyond y 260 are ~4px dots; cars past the
     camera (y < -12) are gone — both skip the whole draw (v3 drew
     5-9 boxes per car regardless of distance). */
  if (c.y > 260 || c.y < -12) { return; }
  let col = c.col == 0 ? 0xFF8A3DFF : c.col == 1 ? 0x4DA8FFFF : c.col == 2 ? 0xB78BFFFF : c.col == 3 ? 0x57D9A3FF : c.col == 4 ? 0xF96BA8FF : c.col == 5 ? 0xE8ECF2FF : 0xFFD23FFF;
  let near = c.y < 80;   /* detail boxes only within 80 units (v3.1: v3 drew wheels/lights/bumpers for EVERY car at any distance) */
  /* v3.1: the wobble — every part of the car swings ±1.4 deg on the
     per-car phase (the original's rotY(sin(time*2+ph)*.03)) */
  let wob = Math.sin(t / 18 + c.wob) * 16;
  let az = 0.55 + c.alt;
  if (c.truck) {
    draw(G.box, M.mul(M.trans(c.x, c.y, az), M.mul(M.rotY(wob), M.scale(1.9, 4.8, 0.6))), 0x2A2E38FF);
    draw(G.box, M.mul(M.trans(c.x, c.y + 1.75, az + 0.8), M.mul(M.rotY(wob), M.scale(1.85, 1.5, 1))), col);
    if (near) {
      draw(G.box, M.mul(M.trans(c.x, c.y - 0.9, az + 1.05), M.mul(M.rotY(wob), M.scale(2.05, 3, 1.9))), 0xE8ECF2FF);
      draw(G.cyl, M.mul(M.trans(c.x - 0.98, c.y - 1.7, az - 0.07), M.mul(M.rotY(wob), M.scale(0.36, 0.9, 0.96))), 0x20242EFF);
      draw(G.cyl, M.mul(M.trans(c.x + 0.98, c.y - 1.7, az - 0.07), M.mul(M.rotY(wob), M.scale(0.36, 0.9, 0.96))), 0x20242EFF);
    }
  } else {
    draw(G.box, M.mul(M.trans(c.x, c.y, az), M.mul(M.rotY(wob), M.scale(1.8, 3.3, 0.55))), col);
    draw(G.box, M.mul(M.trans(c.x, c.y - 0.3, az + 0.49), M.mul(M.rotY(wob), M.scale(1.45, 1.6, 0.5))), 0x29364EFF);
    if (near) {
      draw(G.box, M.mul(M.trans(c.x, c.y - 1.68, az - 0.2), M.mul(M.rotY(wob), M.scale(1.86, 0.4, 0.28))), 0x2A2E38FF);
      draw(G.box, M.mul(M.trans(c.x - 0.55, c.y - 1.84, az + 0.07), M.mul(M.rotY(wob), M.scale(0.36, 0.12, 0.16))), 0xFF4040FF);
      draw(G.box, M.mul(M.trans(c.x + 0.55, c.y - 1.84, az + 0.07), M.mul(M.rotY(wob), M.scale(0.36, 0.12, 0.16))), 0xFF4040FF);
      draw(G.cyl, M.mul(M.trans(c.x - 0.95, c.y - 1.2, az - 0.13), M.mul(M.rotY(wob), M.scale(0.34, 0.84, 0.84))), 0x20242EFF);
      draw(G.cyl, M.mul(M.trans(c.x + 0.95, c.y - 1.2, az - 0.13), M.mul(M.rotY(wob), M.scale(0.34, 0.84, 0.84))), 0x20242EFF);
    }
  }
}

function draw(p: Player) {
  if (p.invuln != 0 && (p.invuln & 4) == 0) { return; }

  /* v3.1: the pose — the whole car YAWS into turns (rotY, runtime ang)
     exactly like the original's M.rotY(-steer*.25) applied to the base
     matrix: every part's offset rotates by (ca, sa) around the car
     base, then the part itself yaws by cy. In the menu the car turns
     on a slow turntable instead. */
  let rad: fixed = state == 0 ? Math.sin(t / 45) * 0.23 : p.steer * 0.24;
  let cy: fixed = rad * 651.89844;
  let ca: fixed = Math.cos(rad);
  let sa: fixed = Math.sin(rad);
  let bob: fixed = state == 0 ? Math.sin(t / 18) * 0.04 : 0;

  /* front bumper (offset (0, 1.68)) — part offsets rotate by (ca, sa)
     around the car base: x = p.x + ox*ca - oy*sa, y = ox*sa + oy*ca */
  draw(G.box, M.mul(M.trans(p.x - 1.68 * sa, 1.68 * ca, p.y + 0.35 + bob), M.mul(M.rotY(cy), M.scale(2.06, 0.4, 0.34))), 0xE06050FF);
  /* BODY + cabin + spoiler — the squash branch (baked dim variant);
     the roll experiment (v3.1 fold, rotZ-baked meshes) read as
     seams at this resolution, so the yaw alone carries the lean */
  if (p.sq != 0) {
    /* v3.1 landing squash — 9 frames of a flattened, widened body */
    draw(G.box, M.mul(M.trans(p.x, bob, p.y + 0.42), M.mul(M.rotY(cy), M.scale(2.14, 3.4, 0.40))), 0xFF4B3EFF);
    draw(G.box, M.mul(M.trans(p.x + 0.3 * sa, 0 - 0.3 * ca, p.y + 0.82 + bob), M.mul(M.rotY(cy), M.scale(1.4, 1.4, 0.40))), 0x29364EFF);
  } else {
    draw(G.box, M.mul(M.trans(p.x, bob, p.y + 0.55), M.mul(M.rotY(cy), M.scale(2.0, 3.4, 0.55))), 0xFF4B3EFF);
    draw(G.box, M.mul(M.trans(p.x + 0.3 * sa, 0 - 0.3 * ca, p.y + 1.0 + bob), M.mul(M.rotY(cy), M.scale(1.4, 1.4, 0.48))), 0x29364EFF);
    draw(G.box, M.mul(M.trans(p.x + 1.62 * sa, 0 - 1.62 * ca, p.y + 1.04 + bob), M.mul(M.rotY(cy), M.scale(1.8, 0.5, 0.1))), 0xE06050FF);
  }
  /* cabin rides the body roll (drawn in the body branch above) */
  /* spoiler struts (offsets (±0.6, -1.6)) */
  draw(G.box, M.mul(M.trans(p.x + 0.6 * ca + 1.6 * sa, 0.6 * sa - 1.6 * ca, p.y + 0.87 + bob), M.mul(M.rotY(cy), M.scale(0.12, 0.14, 0.28))), 0xE06050FF);
  draw(G.box, M.mul(M.trans(p.x - 0.6 * ca + 1.6 * sa, 0 - 0.6 * sa - 1.6 * ca, p.y + 0.87 + bob), M.mul(M.rotY(cy), M.scale(0.12, 0.14, 0.28))), 0xE06050FF);
  /* rear bumper (offset (0, -1.68)) */
  draw(G.box, M.mul(M.trans(p.x + 1.68 * sa, 0 - 1.68 * ca, p.y + 0.35 + bob), M.mul(M.rotY(cy), M.scale(2.06, 0.4, 0.34))), 0xE06050FF);
  /* taillights (offsets (±0.6, -1.84)) */
  draw(G.box, M.mul(M.trans(p.x + 0.6 * ca + 1.84 * sa, 0.6 * sa - 1.84 * ca, p.y + 0.62 + bob), M.mul(M.rotY(cy), M.scale(0.36, 0.12, 0.16))), 0xFF4040FF);
  draw(G.box, M.mul(M.trans(p.x - 0.6 * ca + 1.84 * sa, 0 - 0.6 * sa - 1.84 * ca, p.y + 0.62 + bob), M.mul(M.rotY(cy), M.scale(0.36, 0.12, 0.16))), 0xFF4040FF);
  /* wheels — front (±1.05, 1.15), rear (±1.05, -1.2) */
  draw(G.cyl, M.mul(M.trans(p.x + 1.05 * ca - 1.15 * sa, 1.05 * sa + 1.15 * ca, p.y + 0.42 + bob), M.mul(M.rotY(cy), M.scale(0.34, 0.84, 0.84))), 0x20242EFF);
  draw(G.cyl, M.mul(M.trans(p.x - 1.05 * ca - 1.15 * sa, 0 - 1.05 * sa + 1.15 * ca, p.y + 0.42 + bob), M.mul(M.rotY(cy), M.scale(0.34, 0.84, 0.84))), 0x20242EFF);
  draw(G.cyl, M.mul(M.trans(p.x + 1.05 * ca + 1.2 * sa, 1.05 * sa - 1.2 * ca, p.y + 0.42 + bob), M.mul(M.rotY(cy), M.scale(0.34, 0.84, 0.84))), 0x20242EFF);
  draw(G.cyl, M.mul(M.trans(p.x - 1.05 * ca + 1.2 * sa, 0 - 1.05 * sa - 1.2 * ca, p.y + 0.42 + bob), M.mul(M.rotY(cy), M.scale(0.34, 0.84, 0.84))), 0x20242EFF);
}

function draw(pt: Particle) {
  /* kind 0 boost flame (flicker) · 1 landing dust · 2 coin sparkle ·
     3-6 crash debris (orange / red / gray / navy). Two baked sizes:
     fresh particles read bigger, dying ones shrink. */
  let col = 0xFF9F1CFF;
  if (pt.kind == 0) {
    col = (t & 1) == 0 ? 0xFFB020FF : 0xFFE066FF;
  } else if (pt.kind == 1) {
    col = (t & 1) == 0 ? 0xCBBFA8FF : 0xB8AC94FF;
  } else if (pt.kind == 2) {
    col = (t & 1) == 0 ? 0xFFC93CFF : 0xFFFFFFFF;
  } else if (pt.kind == 4) {
    col = 0xFF5C4DFF;
  } else if (pt.kind == 5) {
    col = 0x9AA3ADFF;
  } else if (pt.kind == 6) {
    col = 0x2C4E9FFF;
  }
  if (pt.life > 20) {
    draw(G.pyr, M.mul(M.trans(pt.x, pt.y, pt.z), M.scale(0.32, 0.32, 0.32)), col);
  } else {
    draw(G.pyr, M.mul(M.trans(pt.x, pt.y, pt.z), M.scale(0.24, 0.24, 0.24)), col);
  }
}

/* ---------- the HUD — drawn by the LAST-but-one entity type, so
   nothing in the 3D pass can ever overpaint it ---------- */
function draw(h: Hud) {
  /* the sun: 9 additive FLAT discs, radii stepped ~6px, alpha
     increments 4-8% each — one smooth radial bloom (the Canvas2D
     host's gradient ramps fill between the steps; v3.1 keeps the
     vert budget clear during boost) */
  Lila.draw("sun", 438, 90, 0, 8.75, 0xFFF2C804);
  Lila.draw("sun", 438, 90, 0, 7.75, 0xFFF2C806);
  Lila.draw("sun", 438, 90, 0, 6.75, 0xFFF2C808);
  Lila.draw("sun", 438, 90, 0, 5.75, 0xFFF2C809);
  Lila.draw("sun", 438, 90, 0, 4.75, 0xFFF2C80B);
  Lila.draw("sun", 438, 90, 0, 3.75, 0xFFF2C80D);
  Lila.draw("sun", 438, 90, 0, 2.75, 0xFFF2C80F);
  Lila.draw("sun", 438, 90, 0, 1.9, 0xFFF2C813);
  Lila.draw("sun", 438, 90, 0, 1.3, 0xFFF2C818);

  /* pause + mute buttons, top-right */
  Lila.draw("pbtn", 451, 26, 0, 4, 0xFFFFFFE8);
  Lila.draw("pbar", 448, 26, 0, 2.6, 0xFFFFFFFF);
  Lila.draw("pbar", 455, 26, 0, 2.6, 0xFFFFFFFF);
  Lila.draw("pbtn", 495, 26, 0, 4, 0xFFFFFFE8);
  Lila.draw("pmut", 492, 26, 0, 3, 0xFFFFFFFF);

  if (state == 0) {
    /* menu — texts pushed to the frame edges so the orbiting car stays
       unobstructed at screen center */
    Lila.draw_text("title", 208, 48, 0xFFD23FFF);
    Lila.draw_text("sub", 199, 80, 0xFFFFFFFF);
    Lila.draw_text("hint", 194, 316, 0x88AAFFFF);
    Lila.draw_text("best", 218, 344, 0xFFFFFF90);
    Lila.draw_num(best, 264, 344, 0xFFD23F90);
    return;
  }

  /* hearts, top-center */
  Lila.draw("heart", 211, 29, 0, 3, hp > 0 ? 0xFFFFFFE8 : 0xFFFFFF50);
  Lila.draw("heart", 256, 29, 0, 3, hp > 1 ? 0xFFFFFFE8 : 0xFFFFFF50);
  Lila.draw("heart", 301, 29, 0, 3, hp > 2 ? 0xFFFFFFE8 : 0xFFFFFF50);

  /* driver name plate under the hearts */
  Lila.draw("plate", 256, 74, 0, 2.6, 0xFFFFFFFF);
  Lila.draw_text("name", 232, 69, 0x1F3864FF);

  if (state == 3) {
    /* wrecked screen — v3.1: the original's full stat block
       (score + distance + top speed + best) */
    Lila.draw_text("wreck", 222, 120, 0xFF4040FF);
    Lila.draw_text("score", 232, 160, 0xFFFFFFE8);
    Lila.draw_num(score, 238, 184, 0xFFD23FFF);
    Lila.draw_text("dist", 190, 216, 0xFFFFFFB0);
    Lila.draw_num(dist, 246, 216, 0xFFFFFFE8);
    Lila.draw_text("top", 196, 240, 0xFFFFFFB0);
    Lila.draw_num(topSpeed, 246, 240, 0xFFFFFFE8);
    Lila.draw_text("best", 196, 264, 0xFFFFFFB0);
    Lila.draw_num(best, 246, 264, 0xFFD23FB0);
    Lila.draw_text("hint", 194, 300, 0x88AAFFFF);
    return;
  }

  /* play + pause HUD — coin pill + navy speed badge. v3.1: the score
     text/num shadow copies dropped (a text atom costs ~60 verts/char;
     the outline luxury went to the 3D scene's vert budget) */
  Lila.draw_text("score", 13, 8, 0xFFFFFFFF);
  Lila.draw_num(score, 13, 23, 0xFFD23FFF);
  Lila.draw("pillC", 46, 58, 0, 2.6, 0xFFFFFFFF);
  Lila.draw("coinic", 24, 58, 0, 2.6, 0xFFFFFFFF);
  Lila.draw_num(coinsGot, 40, 53, 0xFFC93CFF);
  Lila.draw("pillL", 128, 352, 0, 2.2, 0xFFFFFFFF);
  Lila.draw_num(spdK, 63, 343, 0xFFD23FFF);
  Lila.draw_text("kmh", 100, 343, 0xFFFFFFFF);
  /* steering chevrons (the HOLD labels ride the touch overlay in the
     original — dropped here: ~60 verts per text char, the budget went
     to the 3D scene instead) */
  Lila.draw("chevL", 16, 229, 0, 2, 0xFFFFFFD0);
  Lila.draw("chevR", 440, 229, 0, 2, 0xFFFFFFD0);
  /* the boost gauge: a gold ring that lights when charged (the BOOST
     text label dropped — 5 chars x ~60 verts; the ring's color state
     carries the meaning) */
  Lila.draw("bring", 410, 340, 0, 2.6, bgm > 1 ? 0xFFD23FFF : 0x8898A860);
  Lila.draw("bcore", 410, 340, 0, 2.6, 0xFFFFFFFF);

  if (state == 2) {
    Lila.draw_text("paused", 219, 166, 0xFFFFFFFF);
  }
}

/* ---------- popups — the LAST type: floating score texts on top ---------- */
function draw(p: Popup) {
  /* kind 0 TURBO! (text) · 1 coin 15 · 2 CLOSE 30 · 3 -1 HP (text) ·
     4 BIG AIR 20 — rising, alpha fading. The numeric kinds use
     draw_num: a text atom costs ~60 verts/CHAR (the 4x5 glyph quads),
     a digit ~40 — the difference kept the 6000-vert budget clear
     when several popups ride at once (v3.1 fix). */
  let fade = p.life * 5;
  if (fade > 230) { fade = 230; }
  if (p.kind == 0) {
    Lila.draw_text("ptb", p.x, p.y, 0xFFD23F00 + fade);
  } else if (p.kind == 1) {
    Lila.draw_num(15, p.x, p.y, 0xFFC93C00 + fade);
  } else if (p.kind == 2) {
    Lila.draw_num(30, p.x, p.y, 0x9FE8FF00 + fade);
  } else if (p.kind == 3) {
    Lila.draw_text("php", p.x, p.y, 0xFF505000 + fade);
  } else {
    Lila.draw_num(20, p.x, p.y, 0x9CFF6E00 + fade);
  }
}
