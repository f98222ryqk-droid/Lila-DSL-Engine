//! Slice 2 — liblila_sim native simulation bridge.
//!
//! Deterministic services behind the SIM_* extended opcodes:
//!   * SplitMix64 RNG state stored in c.mem page 0 (ADDR_SIM_RNG_LO/HI) so the
//!     state hash, snapshot and rollback cover it for free;
//!   * fixed 60 Hz tick clock (dt = 1/60, elapsed = frame/60, nowMs =
//!     frame*1000/60) derived from ADDR_FRAME, with no host clock;
//!   * zero-libm FMA polynomials in ffast.zig (sin/cos/atan2/exp/pow);
//!   * SpatialGrid @ctz circle/box queries over raw Q24.8 global array cells.
//!
//! Every scratch buffer is a module static (never hashed, rebuilt from c.mem
//! on every query — rollback-safe by construction).

const std = @import("std");
const c = @import("core.zig");
const ff = @import("ffast.zig");
const rng = @import("rng.zig");
const sgrid = @import("spatial_grid.zig");

pub const SIM_MAX_ENT: u32 = 1024;
var sim_positions: [SIM_MAX_ENT][2]i32 = undefined;
var sim_ids: [SIM_MAX_ENT]u32 = undefined;
var sim_grid_buf: [sgrid.Grid.requiredBytes(SIM_MAX_ENT)]u8 align(8) = undefined;

fn readRng() u64 {
    const lo: u64 = c.rd32(c.ADDR_SIM_RNG_LO);
    const hi: u64 = c.rd32(c.ADDR_SIM_RNG_HI);
    return lo | (hi << 32);
}

fn writeRng(s: u64) void {
    c.wr32(c.ADDR_SIM_RNG_LO, @truncate(s));
    c.wr32(c.ADDR_SIM_RNG_HI, @truncate(s >> 32));
}

fn nextU64() u64 {
    var s = readRng();
    if (s == 0) s = rng.TEST_SEED;
    var sm = rng.SplitMix64.init(s);
    const v = sm.next();
    writeRng(sm.state);
    return v;
}

/// sim_seed(seed): set the SplitMix64 state to the low 32 bits of the seed.
/// Returns 0 (expression-compatible).
pub fn seed(v: i32) i32 {
    writeRng(@as(u64, @as(u32, @bitCast(v))));
    return 0;
}

/// sim_random(): uniform f32 in [0, 1) from the top 24 bits of the next u64.
pub fn randomF32() u32 {
    const v = nextU64();
    const mant: u32 = @intCast((v >> 40) & 0xFFFFFF);
    const one_plus: u32 = 0x3F800000 | mant;
    return ff.sub(one_plus, 0x3F800000);
}

/// sim_rng_u32(): upper 32 bits of the next SplitMix64 output (raw bits).
pub fn rngU32() i32 {
    const v = nextU64();
    return @bitCast(@as(u32, @truncate(v >> 32)));
}

/// sim_clock(sel): 0 dt, 1 elapsed seconds, 2 elapsed milliseconds (f32 bits).
pub fn clock(sel: u32) u32 {
    const frame: u32 = c.rd32(c.ADDR_FRAME);
    const f = ff.fromI32(@bitCast(frame));
    switch (sel) {
        0 => return ff.div(ff.fromI32(1), ff.fromI32(60)),
        1 => return ff.mul(f, ff.div(ff.fromI32(1), ff.fromI32(60))),
        else => return ff.mul(f, ff.div(ff.fromI32(1000), ff.fromI32(60))),
    }
}

/// sim_math(sel, a, b): 0 sin(a), 1 cos(a), 2 atan2(a, b), 3 exp(a), 4 pow(a, b).
pub fn math(sel: u32, a: i32, b: i32) i32 {
    const ab: u32 = @bitCast(a);
    const bb: u32 = @bitCast(b);
    const r: u32 = switch (sel) {
        0 => ff.sin32(ab),
        1 => ff.cos32(ab),
        2 => ff.atan2_32(ab, bb),
        3 => ff.exp32(ab),
        else => ff.pow32(ab, bb),
    };
    return @bitCast(r);
}

fn collectPositions(pos_id: u32, count_in: i32) u32 {
    if (pos_id >= c.n_arrs or c.arr_ent[pos_id] != 0xFF) return 0;
    const cap: u32 = c.arr_cap[pos_id];
    var n: u32 = if (count_in <= 0) 0 else @intCast(count_in);
    if (n > SIM_MAX_ENT) n = SIM_MAX_ENT;
    if (n * 2 > cap) n = cap / 2;
    const base = c.arr_base[pos_id];
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        sim_positions[i][0] = @bitCast(c.rd32(base + i * 8));
        sim_positions[i][1] = @bitCast(c.rd32(base + i * 8 + 4));
    }
    return n;
}

fn writeIds(out_id: u32, n: u32) i32 {
    if (out_id >= c.n_arrs or c.arr_ent[out_id] != 0xFF) return 0;
    const cap: u32 = c.arr_cap[out_id];
    const w = @min(n, cap);
    const base = c.arr_base[out_id];
    var i: u32 = 0;
    while (i < w) : (i += 1) {
        c.wr32(base + i * 4, @bitCast(sim_ids[i]));
    }
    return @intCast(w);
}

/// sim_grid(pos_arr, out_arr, kind): kind 0 = circle (count,cx,cz,r),
/// kind 1 = box (count,minx,minz,maxx,maxz). All coordinates are raw Q24.8.
pub fn grid(pos_id: u32, out_id: u32, kind: u32, args: [5]i32, nargs: u32) i32 {
    _ = nargs;
    const count = args[0];
    const n = collectPositions(pos_id, count);
    var g = sgrid.Grid.init(sim_grid_buf[0..], SIM_MAX_ENT);
    g.rebuild(sim_positions[0..n], n);
    const q: u32 = if (kind == 0)
        g.queryCircle(args[1], args[2], args[3], sim_ids[0..])
    else
        g.queryBox(args[1], args[2], args[3], args[4], sim_ids[0..]);
    return writeIds(out_id, q);
}
