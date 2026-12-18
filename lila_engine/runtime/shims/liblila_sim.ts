// liblila_sim — deterministic simulation, physics & math bridge (Slice 2).
//
// This module is the typed surface for the engine's deterministic services.
// A cartridge imports it for documentation and IDE types; the TypeScript
// frontend skips imports and maps every `liblila_sim.*` call (and the host
// globals it intercepts) directly onto SIM_* extended opcodes:
//
//   * SplitMix64 RNG — state lives in page 0 (hashed, snapshotted, rewound
//     with the cartridge). `seed(n)` writes the 64-bit state; `random()`
//     returns an f32 in [0, 1) from the top 24 bits; `rngU32()` returns raw
//     upper 32 bits.
//   * Fixed 60 Hz clock — `dt()` = 1/60, `elapsed()` = frame/60 seconds,
//     `nowMs()` = frame*1000/60 milliseconds. No host clock exists.
//   * Zero-libm FMA math — `sin/cos/atan2/exp/pow` run the ffast.zig
//     polynomials (only f32 add/sub/mul/div/fma; no libm, no @round/@sqrt).
//   * SpatialGrid queries — `gridCircle(pos, count, cx, cz, r, out)` and
//     `gridBox(pos, count, minx, minz, maxx, maxz, out)` read `pos` as raw
//     Q24.8 x/z pairs (2 cells per entity), rebuild the deterministic bucket
//     grid and write ascending entity indices into `out`. Returns the count.
//   * A* pathfinding — `astar(grid, gw, gh, path, sx, sy, tx, ty)` uses the
//     engine's deterministic binary-heap planner (cell 0 = walkable).
//   * 3D rigid bodies / car physics — the engine's `phys_*` statements
//     (phys_reset, phys_gravity, phys_add_box/sphere/capsule, phys_add_body,
//     phys_step, phys_get_body_pos/vel, phys_set_body_vel, ...) drive the
//     same deterministic solver as the LILA language. Their world state is
//     covered by the snapshot physics trailer, so save/load rollback is
//     byte-exact.
//   * move_and_slide — spawn entities with `move_and_slide: true` and
//     `solid: true` walls; the engine's swept slide runs on the fixed step.
//
// The host globals are intercepted automatically:
//   Math.random()      -> sim_random()
//   Date.now()         -> sim_now_ms()
//   performance.now()  -> sim_now_ms()
//   Math.sin/cos/atan2/exp/pow -> sim_sin/sim_cos/sim_atan2/sim_exp/sim_pow
//
// No runtime code is emitted from this file: the bindings are native ABI
// opcodes, bit-identical across the Zig VM, C/LLVM AOT and WASM tiers.

export interface GridPoint {
  x: number;
  z: number;
}

export const liblila_sim = {
  seed(seed: number): number {
    return 0;
  },
  random(): number {
    return 0;
  },
  rngU32(): number {
    return 0;
  },
  dt(): number {
    return 0;
  },
  elapsed(): number {
    return 0;
  },
  nowMs(): number {
    return 0;
  },
  sin(x: number): number {
    return 0;
  },
  cos(x: number): number {
    return 0;
  },
  atan2(y: number, x: number): number {
    return 0;
  },
  exp(x: number): number {
    return 0;
  },
  pow(x: number, y: number): number {
    return 0;
  },
  gridCircle(
    pos: number[],
    count: number,
    cx: number,
    cz: number,
    r: number,
    out: number[],
  ): number {
    return 0;
  },
  gridBox(
    pos: number[],
    count: number,
    minx: number,
    minz: number,
    maxx: number,
    maxz: number,
    out: number[],
  ): number {
    return 0;
  },
  astar(
    grid: number[],
    gw: number,
    gh: number,
    path: number[],
    sx: number,
    sy: number,
    tx: number,
    ty: number,
  ): number {
    return 0;
  },
};
