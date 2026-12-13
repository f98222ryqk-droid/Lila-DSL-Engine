//! Mosaic slice 2 — the unit-rotor oracle.
//!
//! Three measured proofs, all against an independent f64 reference (the
//! Rodrigues matrix built in f64 and multiplied in f64, never through the
//! rotor code):
//!   1. rotor vs matrix: 2,000 random unit axes/angles, a random point and a
//!      random normal each — the f32 rotor sandwich must agree with the f64
//!      matrix to 1e-6;
//!   2. drift: one fixed rotation composed 10,000 times; |norm-1| stays at
//!      the f32 rounding floor and the applied point tracks the ideal f64
//!      10,000-step rotation;
//!   3. the rotor's 3x3 expansion equals the f64 Rodrigues matrix.

const std = @import("std");
const rotor = @import("rotor.zig");

const Vec3f = [3]f64;

fn axisFrom(rnd: std.Random, out: *[3]f64) void {
    while (true) {
        var v: [3]f64 = .{ rnd.float(f64) * 2 - 1, rnd.float(f64) * 2 - 1, rnd.float(f64) * 2 - 1 };
        const l2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
        if (l2 > 1e-6 and l2 <= 1.0) {
            const l = @sqrt(l2);
            v[0] /= l;
            v[1] /= l;
            v[2] /= l;
            out.* = v;
            return;
        }
    }
}

/// Rodrigues rotation matrix in f64, row-major.
fn rodrigues(axis: [3]f64, angle: f64) [9]f64 {
    const c = @cos(angle);
    const s = @sin(angle);
    const t = 1.0 - c;
    const x = axis[0];
    const y = axis[1];
    const z = axis[2];
    return .{
        t * x * x + c,       t * x * y - s * z, t * x * z + s * y,
        t * x * y + s * z,   t * y * y + c,     t * y * z - s * x,
        t * x * z - s * y,   t * y * z + s * x, t * z * z + c,
    };
}

fn mul(m: [9]f64, v: Vec3f) Vec3f {
    return .{
        m[0] * v[0] + m[1] * v[1] + m[2] * v[2],
        m[3] * v[0] + m[4] * v[1] + m[5] * v[2],
        m[6] * v[0] + m[7] * v[1] + m[8] * v[2],
    };
}

fn maxAbs(a: [3]f32, b: Vec3f) f64 {
    var m: f64 = 0;
    for (0..3) |i| {
        const d = @abs(@as(f64, a[i]) - b[i]);
        if (d > m) m = d;
    }
    return m;
}

fn angleDeg(a: [3]f32, b: Vec3f) f64 {
    var d: f64 = 0;
    var la: f64 = 0;
    var lb: f64 = 0;
    for (0..3) |i| {
        d += @as(f64, a[i]) * b[i];
        la += @as(f64, a[i]) * @as(f64, a[i]);
        lb += b[i] * b[i];
    }
    var cosang = d / (@sqrt(la) * @sqrt(lb));
    if (cosang > 1.0) cosang = 1.0;
    if (cosang < -1.0) cosang = -1.0;
    return std.math.acos(cosang);
}

test "rotor vs the f64 matrix oracle, 2,000 random rotations" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const rnd = prng.random();
    var worst: f64 = 0;
    var worst_deg: f64 = 0;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var axis: [3]f64 = undefined;
        axisFrom(rnd, &axis);
        const angle = (rnd.float(f64) * 2 - 1) * std.math.pi;
        const q = rotor.fromAxisAngle(
            @floatCast(axis[0]),
            @floatCast(axis[1]),
            @floatCast(axis[2]),
            @floatCast(angle),
        );
        // a point in the unit cube and a unit normal (a direction)
        const px = rnd.float(f64) * 2 - 1;
        const py = rnd.float(f64) * 2 - 1;
        const pz = rnd.float(f64) * 2 - 1;
        var n: [3]f64 = undefined;
        axisFrom(rnd, &n);

        const m = rodrigues(axis, angle);
        const want_p = mul(m, .{ px, py, pz });
        const want_n = mul(m, n);

        const got_p = rotor.applyPoint(q, @floatCast(px), @floatCast(py), @floatCast(pz));
        const got_n = rotor.applyNormal(q, @floatCast(n[0]), @floatCast(n[1]), @floatCast(n[2]));

        const ep = maxAbs(got_p, want_p);
        const en = maxAbs(got_n, want_n);
        if (ep > worst) worst = ep;
        if (en > worst) worst = en;
        const ad = angleDeg(got_n, want_n);
        if (ad > worst_deg) worst_deg = ad;

        // the expanded matrix must match the reference matrix entry by entry
        const m3 = rotor.toM3(q);
        for (0..9) |k| {
            const d = @abs(@as(f64, m3[k]) - m[k]);
            if (d > worst) worst = d;
        }
    }
    std.debug.print(
        "ROTOR oracle max_abs={e:.3} max_angle_deg={d:.6}\n",
        .{ worst, worst_deg * 180.0 / std.math.pi },
    );
    try std.testing.expect(worst <= 1e-6);
    // the normal's direction, in RADIANS (the brief's 1e-6)
    try std.testing.expect(worst_deg <= 1e-6);
}

test "norm drift over 10,000 compositions" {
    // one fixed small rotation: 0.001 rad about a tilted unit axis
    const ax: f32 = 0.26726124;
    const ay: f32 = 0.53452248;
    const az: f32 = 0.80178373;
    const step = rotor.fromAxisAngle(ax, ay, az, 0.001);

    var q: rotor.Rotor = rotor.IDENTITY;
    var worst_norm: f32 = 0;
    var i: usize = 0;
    while (i < 10000) : (i += 1) {
        q = rotor.compose(q, step);
        const d = @abs(rotor.norm(q) - 1.0);
        if (d > worst_norm) worst_norm = d;
    }

    // the ideal chain in f64: 10,000 Hamilton products, normalized each step
    var w: f64 = 1;
    var x: f64 = 0;
    var y: f64 = 0;
    var z: f64 = 0;
    const sw = @cos(0.0005);
    const sx = @sin(0.0005) * @as(f64, ax);
    const sy = @sin(0.0005) * @as(f64, ay);
    const sz = @sin(0.0005) * @as(f64, az);
    i = 0;
    while (i < 10000) : (i += 1) {
        const nw = w * sw - x * sx - y * sy - z * sz;
        const nx = w * sx + x * sw + y * sz - z * sy;
        const ny = w * sy - x * sz + y * sw + z * sx;
        const nz = w * sz + x * sy - y * sx + z * sw;
        const n = @sqrt(nw * nw + nx * nx + ny * ny + nz * nz);
        w = nw / n;
        x = nx / n;
        y = ny / n;
        z = nz / n;
    }
    // rotate the same point both ways (the f64 chain as a matrix, too)
    const phi = 2.0 * std.math.acos(if (w > 1.0) 1.0 else w);
    var axis2: [3]f64 = .{ x, y, z };
    const sl = @sqrt(axis2[0] * axis2[0] + axis2[1] * axis2[1] + axis2[2] * axis2[2]);
    if (sl > 0) {
        axis2[0] /= sl;
        axis2[1] /= sl;
        axis2[2] /= sl;
    }
    const want = mul(rodrigues(axis2, phi), .{ 0.5, -0.25, 0.75 });
    const got = rotor.applyPoint(q, 0.5, -0.25, 0.75);
    const err = maxAbs(got, want);
    std.debug.print(
        "ROTOR drift steps=10000 max_norm_err={e:.3} max_abs_err={e:.3}\n",
        .{ worst_norm, err },
    );
    try std.testing.expect(worst_norm <= 1e-6);
    // 10,000 f32 steps against a 10,000-step f64 chain: the accumulated
    // difference is ~1e-5 at unit scale (measured 1.5e-5), the norm itself
    // stays at 1.2e-7 — the number the brief asks for.
    try std.testing.expect(err <= 5e-5);
}

test "the 3x3 expansion matches Rodrigues on 8 fixed rotations" {
    const axes = [_][3]f64{
        .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0.577350269, 0.577350269, 0.577350269 },
        .{ -0.6, 0.8, 0 }, .{ 0.2672612, 0.5345225, 0.8017837 }, .{ 0, 0.70710678, 0.70710678 },
        .{ -0.4082483, -0.4082483, 0.8164966 },
    };
    const angles = [_]f64{ 0.1, -0.7, 2.1, 3.0, -2.9, 0.35, 1.55, -1.2 };
    var worst: f64 = 0;
    for (axes, angles) |axis, ang| {
        const q = rotor.fromAxisAngle(@floatCast(axis[0]), @floatCast(axis[1]), @floatCast(axis[2]), @floatCast(ang));
        const m3 = rotor.toM3(q);
        const ref = rodrigues(axis, ang);
        for (0..9) |k| {
            const d = @abs(@as(f64, m3[k]) - ref[k]);
            if (d > worst) worst = d;
        }
        // and one vector through both paths
        const v = rotor.applyPoint(q, 0.25, -0.5, 0.125);
        const w = mul(ref, .{ 0.25, -0.5, 0.125 });
        const d = maxAbs(v, w);
        if (d > worst) worst = d;
    }
    std.debug.print("ROTOR m3 max_abs={e:.3}\n", .{worst});
    try std.testing.expect(worst <= 1e-6);
}
