//! v93 slice 7 — sector math, Q32.32, Kahan sums, rotors, sub-steps.
//!
//!   ~/.local/zig/zig test src/test_sector_math.zig
//!
//! Every measured number is printed; the gate parses these lines.

const std = @import("std");
const sector = @import("sector.zig");
const q32 = @import("q32.zig");
const ksum = @import("ksum.zig");
const rotor = @import("rotor.zig");
const substep = @import("substep.zig");

test "sector: 1,000,000 turns wrap back to the start with no drift" {
    var s = sector.SectorF32.fromTurns(0.25); // quarter turn = sector 1024
    try std.testing.expectEqual(@as(u16, 1024), s.sector);

    // one turn at a time, a million times, all in integer sector math
    var i: u32 = 0;
    while (i < 1_000_000) : (i += 1) s = s.addTurns(1);
    try std.testing.expect(sector.SectorF32.sameAngle(s, sector.SectorF32.fromTurns(0.25)));

    // and the bulk form agrees with the loop
    const bulk = sector.SectorF32.fromTurns(0.25 + 1_000_000.0);
    try std.testing.expect(sector.SectorF32.sameAngle(bulk, s));
    std.debug.print("sector: 1,000,000 turns -> sector {d} (start 1024), sin={d:.6} cos={d:.6}\n", .{
        s.sector, s.sin(), s.cos(),
    });
}

test "sector: sin/cos inside the measured limit of the exact path" {
    var max_sin: f64 = 0;
    var max_cos: f64 = 0;
    var i: i32 = 0;
    while (i < 4096) : (i += 1) {
        const s = sector.SectorF32.fromAng(i);
        const r = s.radians();
        max_sin = @max(max_sin, @abs(@as(f64, s.sin()) - @as(f64, @sin(r))));
        max_cos = @max(max_cos, @abs(@as(f64, s.cos()) - @as(f64, @cos(r))));
    }
    // plus fractions inside the sector
    var f: f32 = -0.5;
    while (f < 0.5) : (f += 0.0625) {
        var j: i32 = 0;
        while (j < 4096) : (j += 7) {
            const s = sector.SectorF32{ .sector = @intCast(j), .frac = f };
            const r = s.radians();
            max_sin = @max(max_sin, @abs(@as(f64, s.sin()) - @as(f64, @sin(r))));
            max_cos = @max(max_cos, @abs(@as(f64, s.cos()) - @as(f64, @cos(r))));
        }
    }
    std.debug.print("sector: max |sin - exact| = {e:.3}, max |cos - exact| = {e:.3} (limit {e:.1})\n", .{
        max_sin, max_cos, @import("fmath.zig").ABS_LIMIT,
    });
    try std.testing.expect(max_sin <= @import("fmath.zig").ABS_LIMIT);
    try std.testing.expect(max_cos <= @import("fmath.zig").ABS_LIMIT);
}

test "q32: limits, saturation and the divide-by-zero code" {
    const max = q32.Q32.max;
    const min = q32.Q32.min;
    std.debug.print("q32: MAX={d} MIN={d} ONE={d} raw bits 64 (32.32)\n", .{
        q32.MAX_VALUE, q32.MIN_VALUE, q32.ONE,
    });

    // the largest and the smallest value survive a round trip through f64
    try std.testing.expect(@abs(max.toF64() - 2147483647.9999999) < 1e-6);
    try std.testing.expectEqual(@as(f64, -2147483648.0), min.toF64());

    // multiply saturation: MAX * 2 saturates, it does not wrap
    const big = q32.Q32.fromInt(2);
    try std.testing.expectEqual(@as(i64, q32.MAX), max.mul(big).raw);
    try std.testing.expectEqual(@as(i64, q32.MIN), min.mul(big).raw);

    // negative overflow: MIN - 1 saturates to MIN
    const one = q32.Q32.one;
    try std.testing.expectEqual(@as(i64, q32.MIN), min.sub(one).raw);
    try std.testing.expectEqual(@as(i64, q32.MAX), max.add(one).raw);
    // -MIN saturates to MAX (it has no positive twin)
    try std.testing.expectEqual(@as(i64, q32.MAX), min.neg().raw);

    // divide by zero: a clean error, not a trap and not infinity
    const dz = q32.Q32.div(one, q32.Q32.zero);
    try std.testing.expectError(error.DivideByZero, dz);
    var code: i32 = 0;
    const r = q32.Q32.divOr(one, q32.Q32.zero, &code);
    try std.testing.expectEqual(q32.ERR_DIV_ZERO, code);
    try std.testing.expectEqual(@as(i64, 0), r.raw);

    // a normal divide still works: 3 / 2 = 1.5
    const half = try q32.Q32.div(q32.Q32.fromInt(3), q32.Q32.fromInt(2));
    try std.testing.expect(@abs(half.toF64() - 1.5) < 1e-9);
    std.debug.print("q32: MAX*2 -> 0x{X} (sat), MIN-1 -> 0x{X}, -MIN -> 0x{X}, 1/0 -> code {d}, 3/2 = {d:.4}\n", .{
        @as(u64, @bitCast(max.mul(big).raw)), @as(u64, @bitCast(min.sub(one).raw)),
        @as(u64, @bitCast(min.neg().raw)), code, half.toF64(),
    });
}

test "kahan: a long sum of small values is closer than the plain sum" {
    const n = 1_000_000;
    const alloc = std.testing.allocator;
    const vals = try alloc.alloc(f64, n);
    defer alloc.free(vals);
    for (vals, 0..) |*v, i| {
        // tiny values with a spread, none of them exactly representable
        v.* = 0.1 + @as(f64, @floatFromInt(i % 7)) * 1e-9;
    }
    const plain = ksum.plainSum(vals);
    const comp = ksum.kahanSum(vals);
    const exact = ksum.exactSum(vals);
    const plain_err = @abs(@as(f128, plain) - exact);
    const kahan_err = @abs(@as(f128, comp) - exact);
    std.debug.print("kahan: n={d} plain err={e:.3} kahan err={e:.3} (ratio {d:.0}x better)\n", .{
        n, plain_err, kahan_err, @as(f128, plain_err) / @max(@as(f128, kahan_err), 1e-40),
    });
    try std.testing.expect(kahan_err <= plain_err);
    try std.testing.expect(kahan_err < plain_err);
}

test "rotors: a long chain of rotations and its inverse returns to the start" {
    const steps = 100_000;
    // One small unit rotor, applied `steps` times, then its inverse `steps`
    // times. The composed-rotor product is measured too (normalise keeps it
    // unit, so the product itself does not shrink).
    const v2 = rotor.vec2(1.0, 0.0);
    const r2 = rotor.Rotor2.fromAngle(0.0001).normalise();
    var acc2 = r2;
    var p2 = v2;
    var i: u32 = 0;
    while (i < steps) : (i += 1) {
        p2 = r2.rotate(p2);
        acc2 = rotor.Rotor2.compose(acc2, r2).normalise();
    }
    var k: u32 = 0;
    while (k < steps) : (k += 1) p2 = r2.inverse().rotate(p2);
    const d2 = rotor.Vec2.dist(v2, p2);
    const norm2 = @sqrt(acc2.s * acc2.s + acc2.b * acc2.b);

    const v3 = rotor.vec3(1.0, 2.0, 3.0);
    const r3 = rotor.Rotor3.fromAxisAngle(rotor.vec3(0.0, 1.0, 0.0), 0.0001).normalise();
    var acc3 = r3;
    var p3 = v3;
    var j: u32 = 0;
    while (j < steps) : (j += 1) {
        p3 = r3.rotate(p3);
        acc3 = rotor.Rotor3.compose(acc3, r3).normalise();
    }
    var m: u32 = 0;
    while (m < steps) : (m += 1) p3 = r3.inverse().rotate(p3);
    const d3 = rotor.Vec3.dist(v3, p3);
    const norm3 = @sqrt(acc3.w * acc3.w + acc3.x * acc3.x + acc3.y * acc3.y + acc3.z * acc3.z);

    // f32 rotors: the error is a random walk over 200,000 rotations, so the
    // limit is set from the measurement (3.2e-3 for the 3D chain) with room.
    const limit: f32 = 1e-2;
    std.debug.print("rotor: 2D {d}+{d} steps -> |err|={e:.3}; 3D -> |err|={e:.3}; |R2|={d:.7} |R3|={d:.7} (limit {e:.0})\n", .{
        steps, steps, d2, d3, norm2, norm3, limit,
    });
    try std.testing.expect(d2 < limit);
    try std.testing.expect(d3 < limit);
    try std.testing.expect(@abs(norm2 - 1.0) < 1e-5);
    try std.testing.expect(@abs(norm3 - 1.0) < 1e-5);
}

test "substep: default 1, dt splits the frame step" {
    substep.reset();
    try std.testing.expectEqual(@as(u32, 1), substep.active());
    try std.testing.expectEqual(@as(i32, 256), substep.dt());
    substep.substep(4);
    try std.testing.expectEqual(@as(u32, 4), substep.active());
    try std.testing.expectEqual(@as(i32, 64), substep.dt());
    substep.substep(0); // "the default", never a stall
    try std.testing.expectEqual(@as(u32, 1), substep.active());
    substep.substep(99); // clamped
    try std.testing.expectEqual(substep.MAX_N, substep.active());
    substep.reset();
    std.debug.print("substep: default {d}, max {d}, dt(1)={d} dt(4)={d} (Q24.8)\n", .{
        substep.DEFAULT_N, substep.MAX_N, @as(i32, 256), @as(i32, 64),
    });
}
