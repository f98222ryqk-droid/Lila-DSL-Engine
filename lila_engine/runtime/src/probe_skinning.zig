//! probe_skinning.zig — B7: the skeletal blend + skinning proof.
//!
//! Four checks against the SHIPPED `skinning.zig`:
//!   1. f32 law vs an f64 evaluation of the same definition: 256 vertices, 24
//!      bones, 4 weighted joints each; reports the worst absolute and relative
//!      deviation and the worst ulp distance;
//!   2. normalization: the same weights scaled to sum 3.0 blend to the same
//!      matrix to within 1e-5 per entry (norm_exact=true means every entry is
//!      inside that bound; scaling by 3 changes the last-bit rounding of
//!      w/wsum, so the entries are close but not bit-identical);
//!   3. one bone: a weight-1 single joint blends bit-identically to that joint
//!      (16/16 matrix entries), so rigid skinning is the one-bone case;
//!   4. degenerate and exact legs: all-zero weights give the zero matrix and the
//!      origin, and an integer translation matrix on integer vertices is exact
//!      (no rounding, the case the fixed-point `render3d.skin3` covers).
//!
//!   SKIN verts=256 bones=24 max_abs=.. max_rel=.. max_ulp=.. norm_exact=..
//!        one_bone=16/16 zero_ok=.. int_exact=../..
const std = @import("std");
const skin = @import("skinning.zig");

const N_BONES: usize = 24;
const N_VERTS: usize = 256;
const N_INT: usize = 64;

fn f64Of(x: f32) f64 {
    return @floatCast(x);
}

/// The same blend in f64, from the f32 inputs.
fn blendRef64(joints: []const skin.Mat4, s: skin.Skin) [16]f64 {
    var out = [_]f64{0} ** 16;
    var wsum: f64 = 0;
    for (s.weights, 0..) |wf, k| {
        if (wf == 0) continue;
        const w = f64Of(wf);
        const j = joints[s.joints[k]];
        for (0..16) |i| out[i] += f64Of(j.m[i]) * w;
        wsum += w;
    }
    if (wsum <= 0) return out;
    for (&out) |*v| v.* /= wsum;
    return out;
}

fn ulpDiff(a: f32, b: f32) i64 {
    if (a == b) return 0;
    if (std.math.isNan(a) or std.math.isNan(b)) return -1;
    const ia: i64 = @as(i32, @bitCast(a));
    const ib: i64 = @as(i32, @bitCast(b));
    return if (ia > ib) ia - ib else ib - ia;
}

pub fn main() !void {
    var prng = std.Random.DefaultPrng.init(0xB7_2026_1229_0001);
    const rnd = prng.random();

    var joints: [N_BONES]skin.Mat4 = undefined;
    for (&joints, 0..) |*j, i| {
        const ax = rnd.float(f32) * 2 - 1;
        const ay = rnd.float(f32) * 2 - 1;
        const az = rnd.float(f32) * 2 - 1;
        const ang = rnd.float(f32) * 6.0;
        const t: f32 = @floatFromInt(i);
        j.* = skin.rigid(ax, ay, az, ang, 0.3 * t, -0.2 * t, 0.05 * t);
    }

    var max_abs: f64 = 0;
    var max_rel: f64 = 0;
    var max_ulp: i64 = 0;

    var i: usize = 0;
    while (i < N_VERTS) : (i += 1) {
        var s = skin.Skin{};
        var w: [4]f32 = undefined;
        var total: f32 = 0;
        for (0..4) |k| {
            w[k] = 0.05 + rnd.float(f32);
            total += w[k];
            s.joints[k] = rnd.uintLessThan(u32, N_BONES);
        }
        for (0..4) |k| s.weights[k] = w[k] / total;

        const x = (rnd.float(f32) - 0.5) * 4.0;
        const y = (rnd.float(f32) - 0.5) * 4.0;
        const z = (rnd.float(f32) - 0.5) * 4.0;

        const got = skin.skinVertex(&joints, s, x, y, z);
        const r = blendRef64(&joints, s);
        const fx = f64Of(x);
        const fy = f64Of(y);
        const fz = f64Of(z);
        const ref = [4]f64{
            r[0] * fx + r[1] * fy + r[2] * fz + r[3],
            r[4] * fx + r[5] * fy + r[6] * fz + r[7],
            r[8] * fx + r[9] * fy + r[10] * fz + r[11],
            r[12] * fx + r[13] * fy + r[14] * fz + r[15],
        };
        const gotv = [4]f32{ got.x, got.y, got.z, got.w };
        for (0..4) |c| {
            const d = @abs(f64Of(gotv[c]) - ref[c]);
            if (d > max_abs) max_abs = d;
            const scale = @max(@abs(ref[c]), 1e-6);
            const rel = d / scale;
            if (rel > max_rel) max_rel = rel;
            const u = ulpDiff(gotv[c], @floatCast(ref[c]));
            if (u > max_ulp) max_ulp = u;
        }
    }

    // ---- normalization: the same weights at sum 3.0 blend bit-identically ----
    var norm_exact = true;
    i = 0;
    while (i < 32) : (i += 1) {
        var a = skin.Skin{};
        var wsum: f32 = 0;
        for (0..4) |k| {
            a.weights[k] = 0.1 + rnd.float(f32);
            wsum += a.weights[k];
            a.joints[k] = rnd.uintLessThan(u32, N_BONES);
        }
        var b = a;
        for (0..4) |k| b.weights[k] = a.weights[k] / wsum * 3.0;
        const ma = skin.blendMatrix(&joints, a);
        const mb = skin.blendMatrix(&joints, b);
        for (0..16) |c| {
            if (!std.math.approxEqAbs(f32, ma.m[c], mb.m[c], 1e-5)) norm_exact = false;
        }
    }

    // ---- one bone: weight 1 blends bit-identically to the joint -------------
    var one_bone: usize = 0;
    for (0..16) |c| {
        const s = skin.Skin{ .joints = .{ 3, 0, 0, 0 }, .weights = .{ 1.0, 0, 0, 0 } };
        const m = skin.blendMatrix(&joints, s);
        if (m.m[c] == joints[3].m[c]) one_bone += 1;
    }

    // ---- degenerate: no weight -> zero matrix, origin ----------------------
    const zero = skin.blendMatrix(&joints, .{});
    var zero_ok = true;
    for (0..16) |c| {
        if (zero.m[c] != 0) zero_ok = false;
    }
    const zv = skin.skinPoint(zero, 3.0, -2.0, 7.0);
    zero_ok = zero_ok and zv.x == 0 and zv.y == 0 and zv.z == 0 and zv.w == 0;

    // ---- integer translation on integer vertices: exact --------------------
    var int_exact: usize = 0;
    i = 0;
    while (i < N_INT) : (i += 1) {
        const tx: i32 = @intCast(@as(i32, @intCast(i)) - 32);
        const ty: i32 = @intCast(17 - @as(i32, @intCast(i)));
        const tz: i32 = @intCast(@as(i32, @intCast(i)) * 3 - 40);
        const m = skin.translation(tx, ty, tz);
        const x: i32 = @intCast(@as(i32, @intCast(i)) - 10);
        const y: i32 = @intCast(@as(i32, @intCast(i)) * 2 - 50);
        const z: i32 = @intCast(5 - @as(i32, @intCast(i)));
        const p = skin.skinPoint(m, @floatFromInt(x), @floatFromInt(y), @floatFromInt(z));
        if (p.x == @as(f32, @floatFromInt(x + tx))) int_exact += 1;
        if (p.y == @as(f32, @floatFromInt(y + ty))) int_exact += 1;
        if (p.z == @as(f32, @floatFromInt(z + tz))) int_exact += 1;
        if (p.w == 1) int_exact += 1;
    }

    std.debug.print(
        "SKIN verts={d} bones={d} max_abs={e:.3} max_rel={e:.3} max_ulp={d} norm_exact={} one_bone={d}/16 zero_ok={} int_exact={d}/{d}\n",
        .{ N_VERTS, N_BONES, max_abs, max_rel, max_ulp, norm_exact, one_bone, zero_ok, int_exact, N_INT * 4 },
    );
}
