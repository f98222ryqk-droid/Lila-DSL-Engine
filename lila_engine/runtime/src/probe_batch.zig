//! probe_batch.zig — B6: the cull + instancing-batch proof.
//!
//! Builds a 1,088-instance scene (three kinds, plus frustum-edge straddlers, a
//! few behind the camera and a few past the far plane), culls and batches it
//! with the SHIPPED `batch.cullAndBatch`, then rasterizes the SAME scene twice
//! into a 96 x 64 frame with one additive circle splat per instance:
//!
//!   brute : every instance, input order, one draw per instance (no cull)
//!   batched: only the survivors, grouped by kind (one draw per kind)
//!
//! It prints both FNV-1a pixel hashes, the byte difference between the frames
//! (must be 0), the draw counts and the cull counts:
//!
//!   BATCH culled=.. kept=.. instances=.. draws_brute=.. draws_batched=..
//!         hash_brute=0x.. hash_batched=0x.. diff_bytes=0
//!
//! Usage (from runtime/): zig run -OReleaseFast src/probe_batch.zig
const std = @import("std");
const batch = @import("batch.zig");

const W: usize = 96;
const H: usize = 64;
const N_CORE: usize = 1024;
const N_EDGE: usize = 32;
const N_BEHIND: usize = 16;
const N_FAR: usize = 16;
const N: usize = N_CORE + N_EDGE + N_BEHIND + N_FAR;

const TY: f32 = 0.57735026; // tan(30 deg)
const TX: f32 = 0.8660254; // TY * 96/64
const NEAR: f32 = 0.1;
const FAR: f32 = 50.0;
const FX: f32 = 48.0 / TX;

/// additive splat of one instance into the i32 frame
fn splat(px: []i32, it: batch.Instance) void {
    if (it.z <= NEAR) return;
    const sx = 48.0 + FX * it.x / it.z;
    const sy = 32.0 - FX * it.y / it.z;
    const rp = FX * it.r / it.z;
    if (rp <= 0.0) return;
    const r = it.rgba;
    const cr: i32 = @intCast((r >> 24) & 0xFF);
    const cg: i32 = @intCast((r >> 16) & 0xFF);
    const cb: i32 = @intCast((r >> 8) & 0xFF);
    const x0: i32 = @intFromFloat(@floor(sx - rp));
    const x1: i32 = @intFromFloat(@ceil(sx + rp));
    const y0: i32 = @intFromFloat(@floor(sy - rp));
    const y1: i32 = @intFromFloat(@ceil(sy + rp));
    var y = y0;
    while (y <= y1) : (y += 1) {
        if (y < 0 or y >= @as(i32, H)) continue;
        var x = x0;
        while (x <= x1) : (x += 1) {
            if (x < 0 or x >= @as(i32, W)) continue;
            const dx = (@as(f32, @floatFromInt(x)) + 0.5) - sx;
            const dy = (@as(f32, @floatFromInt(y)) + 0.5) - sy;
            if (dx * dx + dy * dy > rp * rp) continue;
            const o = (@as(usize, @intCast(y)) * W + @as(usize, @intCast(x))) * 3;
            px[o + 0] += cr;
            px[o + 1] += cg;
            px[o + 2] += cb;
        }
    }
}

fn frameHash(px: []const i32) struct { hash: u64, bytes: [W * H * 3]u8 } {
    var bytes: [W * H * 3]u8 = undefined;
    var hash: u64 = 0xcbf29ce484222325;
    for (px, 0..) |v, i| {
        const q: i32 = if (v < 0) 0 else if (v > 255) 255 else v;
        bytes[i] = @intCast(q);
        hash ^= @intCast(q);
        hash *%= 0x100000001b3;
    }
    return .{ .hash = hash, .bytes = bytes };
}

pub fn main() !void {
    var prng = std.Random.DefaultPrng.init(0xB6_0000_2026_1229);
    const rnd = prng.random();

    var insts: [N]batch.Instance = undefined;
    var i: usize = 0;
    while (i < N_CORE) : (i += 1) {
        insts[i] = .{
            .x = (rnd.float(f32) - 0.5) * 24.0,
            .y = (rnd.float(f32) - 0.5) * 18.0,
            .z = 1.0 + rnd.float(f32) * 49.0,
            .r = 0.08 + rnd.float(f32) * 0.55,
            .kind = @intCast(i % 3),
            .rgba = (@as(u32, @intCast(20 + (i * 7) % 60)) << 24) |
                (@as(u32, @intCast(60 + (i * 11) % 120)) << 16) |
                (@as(u32, @intCast(90 + (i * 5) % 90)) << 8) | 0xFF,
        };
    }
    // frustum-edge straddlers: the sphere crosses the right plane, so the cull
    // must keep it (its circle is partly on screen) but a margin-less cull drops it
    i = N_CORE;
    while (i < N_CORE + N_EDGE) : (i += 1) {
        const k: f32 = @floatFromInt(i - N_CORE);
        const z = 3.0 + k * 0.6;
        insts[i] = .{
            .x = TX * z + 0.15,
            .y = 0.0,
            .z = z,
            .r = 0.6,
            .kind = @intCast((i - N_CORE) % 3),
            .rgba = 0xFFC04080,
        };
    }
    // behind the camera and past the far plane: both paths must drop them
    i = N_CORE + N_EDGE;
    while (i < N_CORE + N_EDGE + N_BEHIND) : (i += 1) {
        insts[i] = .{ .x = 0, .y = 0, .z = -1.0, .r = 0.5, .kind = @intCast(i % 3), .rgba = 0xFF00FF00 };
    }
    i = N_CORE + N_EDGE + N_BEHIND;
    while (i < N) : (i += 1) {
        insts[i] = .{ .x = 0, .y = 0, .z = 80.0, .r = 0.5, .kind = @intCast(i % 3), .rgba = 0xFFFF0000 };
    }

    var planes: [batch.MAX_PLANES]batch.Plane = undefined;
    batch.frustum(TX, TY, NEAR, FAR, &planes);

    // brute: no cull, one draw per instance, input order
    var brute = [_]i32{0} ** (W * H * 3);
    var draws_brute: u32 = 0;
    for (insts) |it| {
        if (it.z <= NEAR or it.z > FAR) continue;
        draws_brute += 1;
        splat(&brute, it);
    }

    // batched: cull + group by kind
    var order: [N]u32 = undefined;
    var batches: [batch.MAX_KINDS]batch.Batch = undefined;
    const res = batch.cullAndBatch(&insts, &planes, &order, &batches);

    var culled = [_]i32{0} ** (W * H * 3);
    var b: u32 = 0;
    while (b < res.draws) : (b += 1) {
        const bt = batches[b];
        var k: u32 = 0;
        while (k < bt.count) : (k += 1) {
            splat(&culled, insts[order[bt.first + k]]);
        }
    }

    const fb = frameHash(&brute);
    const fc = frameHash(&culled);
    var diff: usize = 0;
    for (fb.bytes, fc.bytes) |a, c| {
        if (a != c) diff += 1;
    }

    std.debug.print(
        "BATCH culled={d} kept={d} instances={d} draws_brute={d} draws_batched={d} hash_brute=0x{X} hash_batched=0x{X} diff_bytes={d}\n",
        .{ res.culled, res.kept, N, draws_brute, res.draws, fb.hash, fc.hash, diff },
    );
}
