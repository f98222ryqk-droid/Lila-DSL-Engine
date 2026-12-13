// demo/front/game.ts — the LILA TypeScript frontend's proof cart
// (docs/FRONTENDS.md).
//
// This is the SAME game as demo/render_world.lila, authored in native
// TypeScript: interfaces of scalar fields, functions with typed params,
// and Lila.* config calls. `lilac build game.ts` runs the adapter ->
// LilaFrontIr -> the 4 mapping laws -> the lower bridge -> the EXACT
// pipeline a .lila cart takes (one checker, one codegen, one .libyte).
//
// Try it:
//   lilac front demo/front/game.ts --emit-lila   # inspect the lowering
//   lilac build demo/front/game.ts               # -> game.libyte
//   lilac render demo/front/game.ts -o build/front_ts
//
// NOTE the frontend's global-field-uniqueness law at work: Orb, Beam and
// Wall all declare `x`/`y`/`z`, so those fields name-mangle to
// `Orb__x`-style spellings in the lowered form — while every diagnostic
// and --emit-lila view keeps the display names straight.

Lila.game({ title: "TS WORLD FIELD", width: 96, height: 64, wrap: false });

// ---- the opt_render v2 declarative surface (the structural world) ----
Lila.world({
    space: "iso_2_5d",           // 2D_plane | iso_2_5d | heightmap | voxel_grid | free_3D
    camera: "fixed_angle",       // locked | translate_only | fixed_angle | free_6dof
    angle: 35,
    bounds: [128, 96, 24],       // the tight world envelope
});

Lila.entities({
    terrain: ["static_grid", 2048],     // immutable rows — the D2 bake candidate
    actors:  ["dynamic_sprites", 64],   // bounded count — register-unrolled
    vfx:     ["analytic_fields", 32],   // the drawq plane's rings
});

Lila.lighting({
    sun: [-4, -8, -3, "soft_penumbra"],
    lamps: 4,                   // exact bound — unrolled, zero light loops
});

Lila.style({
    name: "w3",
    light: [0.30, 0.62, 0.85],  // cel band thresholds
    sun: [1, 2, 1],
    fog: [0x8090A8, 4.0, 16.0],
    quantize: 24,
});

Lila.render({
    prims: [
        ["sphere", "orbs", 64],
        ["capsule", "beams", 16],
        ["box", "walls", 16],
        ["glow", "sparks", 32],
    ],
    style: "w3",
    maxPrims: 224,
    tile: 32,
});

// ---- the state (LAW 1: interfaces of scalar fields -> entities) ----
interface Orb  { x: fixed; y: fixed; z: fixed; r: fixed; life: u8 = 90; }
interface Beam { x: fixed; y: fixed; z: fixed; phase: fixed = 0.0; }
interface Wall { x: fixed; y: fixed; z: fixed; }

Lila.global({ t: ["u16", 0], hits: ["u16", 0], aim: ["fixed", 48.0] });
Lila.textSource("hud", "WORLD");
Lila.animSource("bob", [[0, 0], [32, 20], [64, 0]]);

// ---- the systems (LAW 4: Init/Update0/UpdateEnt/Draw0/DrawEnt) ----
function init() {
    Lila.spawn(Wall, { x: 42.0, y: 26.0, z: 2.0 });
    Lila.spawn(Wall, { x: 54.0, y: 26.0, z: 2.0 });
    Lila.spawn(Wall, { x: 42.0, y: 38.0, z: 2.0 });
    Lila.spawn(Wall, { x: 54.0, y: 38.0, z: 2.0 });

    for (let i = 0; i < 4; i++) {
        Lila.spawn(Beam, { x: 43.5 + i * 3.0, y: 32.0, z: 4.0, phase: i * 0.8 });
    }
}

function update() {
    t = t + 1;
    if (Lila.key("fire")) {
        if (t % 12 == 0) {
            Lila.spawn(Orb, { x: aim, y: 4.0, z: 10.0, r: 1.25 });
            hits = hits + 1;
        }
    }
    if (Lila.key("left"))  { aim = aim - 1.0; }
    if (Lila.key("right")) { aim = aim + 1.0; }
}

// deterministic math maps onto the LUT intrinsics (LAW 2) — sin takes an
// angle, so the LUT boundary is explicit at the call site
function aimWobble(): fixed {
    return Math.sin(Lila.ang(aim)) / 4.0;
}

function draw(e: Orb)  { Lila.drawq("orbs",   e.x, e.y, e.z, e.r, 0, 0x8844CCFF); }
function draw(e: Beam) { Lila.drawq("beams",  e.x, e.y + e.phase, e.z, 0.75, 2.5, 0x66CCFFFF); }
function draw(e: Wall) { Lila.drawq("walls",  e.x, e.y, e.z, 0.5, 0, 0xB0B0B0FF); }

function draw() {
    Lila.drawq("sparks", 48.0, 32.0 + Lila.anim("bob", t) / 4, 6.0, 1.5, 0, 0x80FFAA44);
    Lila.text("hud", 2, 2, 0x88AAFF);
    Lila.num(hits, 2, 10, 0xFFFFFF);
}
