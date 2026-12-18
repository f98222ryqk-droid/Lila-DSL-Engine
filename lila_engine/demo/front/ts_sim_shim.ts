// demo/front/ts_sim_shim.ts — Slice 2 liblila_sim gate cart.
//
// A 300-frame multi-entity cartridge exercising the deterministic runtime:
//   * 3 dynamic 3D bodies (sphere, box, ball) on a static ground box + wall,
//     stepped at the fixed 1/60 s tick; their raw positions/velocities are
//     copied into hashed state every frame
//   * SplitMix64 RNG via liblila_sim.random()/rngU32() and Math.random()
//   * fixed clock via liblila_sim.dt/elapsed/nowMs and Date/performance.now
//   * zero-libm FMA math via Math.sin/cos/atan2/exp/pow and liblila_sim math
//   * SpatialGrid circle and box queries over moving Q24.8 positions
//   * deterministic A* on an inline 4x4 grid (obstacles are re-stamped)
//   * move_and_slide runners and solid walls (2D entity physics)
//
// The imports are stripped by the frontend: the bindings are native ABI
// opcodes, not JavaScript runtime code.

import { liblila_sim } from "../../runtime/shims/liblila_sim";

Lila.game({ title: "SIM SHIM 300", width: 160, height: 120, wrap: false });
Lila.style({ name: "main", light: [0.30, 0.62, 0.85], quantize: 24 });
Lila.render({ prims: [["glow", "orbs", 64]], maxPrims: 64 });
Lila.textSource("hud", "SIM");

// fixed Q24.8 arrays (4-byte cells)
const rots = [0.0, 0.0, 0.0, 1.0];
const raw = [
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
];
const pos = [
    0.0, 0.0,
    4.0, 0.0,
    -4.0, 0.0,
    0.0, 4.0,
    8.0, 8.0,
];
const near = [0, 0, 0, 0, 0, 0, 0, 0];
const near2 = [0, 0, 0, 0, 0, 0, 0, 0];

// 4x4 A* grid (1 = solid). The update loop toggles a cell to keep the
// obstacle layout in hashed state.
const grid = [
    0, 1, 0, 0,
    0, 0, 1, 0,
    1, 0, 0, 0,
    0, 0, 1, 0,
];
const path = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];

interface Body { x: fixed; y: fixed; vx: fixed; vy: fixed; }

let frame_tick = 0;
let seeded = 0;
let contacts_sum = 0;
let near_sum = 0;
let box_sum = 0;
let path_sum = 0;
let rng_acc = 0.0;
let clock_acc = 0.0;
let math_acc = 0.0;

function init() {
    seeded = liblila_sim.seed(12345);

    phys_reset();
    phys_gravity(f32(0.0), f32(-9.8), f32(0.0));
    // static ground + wall
    phys_add_box(f32(0.0), f32(-0.5), f32(0.0), f32(6.0), f32(0.5), f32(6.0), rots, 0);
    phys_add_box(f32(3.0), f32(2.0), f32(0.0), f32(0.25), f32(2.0), f32(2.0), rots, 0);

    // three dynamic bodies: sphere, box, bouncy ball
    let b0 = phys_add_body(f32(-2.0), f32(2.5), f32(0.0), f32(0.5), f32(1.0), f32(0.0), f32(0.5));
    phys_set_body_vel(b0, f32(1.25), f32(0.0), f32(0.5));
    let b1 = phys_add_body(
        f32(-0.5), f32(3.0), f32(1.0), f32(0.4), f32(0.25), f32(0.4),
        rots, 0, f32(1.0), f32(0.0), f32(0.5),
    );
    phys_set_body_vel(b1, f32(2.0), f32(0.5), f32(-0.5));
    let b2 = phys_add_body(f32(0.5), f32(2.0), f32(2.0), f32(0.4), f32(1.0), f32(0.8), f32(0.05));
    phys_set_body_vel(b2, f32(0.0), f32(0.0), f32(-3.0));
    phys_set_body_ang_vel(b0, f32(0.0), f32(1.5), f32(0.0));

    // move_and_slide: two runners and two solid walls/floor
    Lila.spawn(Body, { x: 12.0, y: 20.0, vx: 1.5, vy: 0.25, size_w: 8, size_h: 8, move_and_slide: true });
    Lila.spawn(Body, { x: 12.0, y: 40.0, vx: 1.5, vy: 0.0, size_w: 8, size_h: 8, move_and_slide: true });
    Lila.spawn(Body, { x: 40.0, y: 0.0, vx: 0.0, vy: 0.0, size_w: 4, size_h: 48, solid: true });
    Lila.spawn(Body, { x: 20.0, y: 56.0, vx: 0.0, vy: 0.0, size_w: 40, size_h: 4, solid: true });
}

function update() {
    frame_tick = frame_tick + 1;

    // 3D rigid bodies: fixed 1/60 s step
    let dt = liblila_sim.dt();
    let c = phys_step(dt);
    contacts_sum = contacts_sum + c;
    phys_get_body_pos(0, raw, 0);
    phys_get_body_vel(0, raw, 3);
    phys_get_body_pos(1, raw, 6);
    phys_get_body_vel(1, raw, 9);
    phys_get_body_pos(2, raw, 12);
    phys_get_body_vel(2, raw, 15);
    phys_get_body_ang_vel(2, raw, 18);
    phys_get_rot(2, raw, 21);

    // deterministic RNG: explicit bridge + intercepted Math.random
    let r0 = liblila_sim.random();
    let r1 = Math.random();
    let u = liblila_sim.rngU32();
    rng_acc = rng_acc + r0 + r1 + f32(u & 255) * f32(0.02);

    // fixed clock: liblila_sim + intercepted Date.now/performance.now
    let el = liblila_sim.elapsed();
    let ms = liblila_sim.nowMs();
    let dms = Date.now();
    let pms = performance.now();
    clock_acc = clock_acc + dt + el + ms * f32(0.02) + dms * f32(0.03) + pms * f32(0.04);

    // zero-libm FMA math: liblila_sim + intercepted Math.*
    let s = Math.sin(r0 * f32(6.28)) + liblila_sim.sin(r1 * f32(6.28));
    let co = Math.cos(f32(el)) + liblila_sim.cos(f32(ms) * f32(0.02));
    let at = Math.atan2(r0 - f32(0.5), r1 - f32(0.5)) + liblila_sim.atan2(r1 - f32(0.5), r0 - f32(0.5));
    let ex = Math.exp(f32(el) * f32(0.05)) + liblila_sim.exp(r0);
    let pw = Math.pow(r1 + f32(1.0), f32(2.0)) + liblila_sim.pow(r0 + f32(1.0), f32(1.5));
    math_acc = math_acc + s + co + at * f32(0.5) + ex + pw;

    // moving spatial-grid positions (Q24.8 cells, 2 per entity)
    let t = frame_tick;
    let fx = fixed(f32(t) * 0.25);
    pos[0] = fx;
    pos[1] = fixed(r0 * f32(12.0));
    pos[2] = fixed(f32(4.0) - f32(t % 16) * 0.25);
    pos[3] = fixed(f32(t % 12) * 0.5);
    pos[4] = fixed(r1 * f32(16.0));
    pos[5] = fixed(f32(8.0) - r0 * f32(16.0));
    pos[6] = fixed(f32(0.0) + f32(t % 8));
    pos[7] = fixed(f32(4.0) + f32(t % 6));
    pos[8] = fixed(f32(8.0) - f32(t % 10));
    pos[9] = fixed(f32(8.0) - f32(t % 8));

    let nc = liblila_sim.gridCircle(pos, 5, fixed(fx), fixed(f32(2.0)), fixed(6.0), near);
    let nb = liblila_sim.gridBox(pos, 5, fixed(-2.0), fixed(-2.0), fixed(r0 * f32(12.0)), fixed(12.0), near2);
    near_sum = near_sum + nc + near[0] + near[1];
    box_sum = box_sum + nb + near2[0] + near2[1];

    // A*: toggle one grid cell every 8 frames, then plan 0,0 -> 3,3
    if (t % 8 == 0) {
        grid[5] = 1 - grid[5];
    }
    let pn = liblila_sim.astar(grid, 4, 4, path, 0, 0, 3, 3);
    path_sum = path_sum + pn + path[0] + path[1];
}

function update(e: Body) {
    // move_and_slide moves the runners; nudge their vertical speed once
    // they reach the wall so the slide contributes to hashed state
    if (e.vx > 0.0 && e.x > 32.0) {
        e.vy = 0.5;
    }
}

function draw(e: Body) {
    Lila.drawq("orbs", e.x, e.y, 0.0, 2.0, 0, 0x66CCFFFF);
}
