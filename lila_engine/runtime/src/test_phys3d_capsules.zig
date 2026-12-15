//! A4b — capsule–capsule manifold degenerate-case tests (standalone zig test).
//!
//! Covers: parallel strips, exact perpendicular, segments crossing in the
//! middle (fallback normal), one capsule inside the other's radius band, and
//! a capsule resting with its axis parallel to the ground (box–capsule).
//! Every case asserts no NaN, a unit normal, positive depths, no negative
//! zero, exact deterministic point order/count and bit-identical repeat calls.

const std = @import("std");
const phys = @import("phys3d.zig");

const Vec3 = phys.Vec3;

fn v3(x: f32, y: f32, z: f32) Vec3 {
    return phys.vec3(x, y, z);
}

fn dot3(a: Vec3, b: Vec3) f32 {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

fn expectNoNegZero(v: f32) !void {
    if (v == 0.0) {
        const bits: u32 = @bitCast(v);
        try std.testing.expect(bits != 0x80000000);
    }
}

fn expectClean(m: phys.TestManifold) !void {
    try std.testing.expect(m.count > 0 and m.count <= 4);
    try std.testing.expect(std.math.isFinite(m.normal.x) and std.math.isFinite(m.normal.y) and std.math.isFinite(m.normal.z));
    try std.testing.expect(@abs(dot3(m.normal, m.normal) - 1.0) <= 1e-5);
    try expectNoNegZero(m.normal.x);
    try expectNoNegZero(m.normal.y);
    try expectNoNegZero(m.normal.z);
    var i: u32 = 0;
    while (i < m.count) : (i += 1) {
        const p = m.pos[i];
        try std.testing.expect(std.math.isFinite(p.x) and std.math.isFinite(p.y) and std.math.isFinite(p.z));
        try std.testing.expect(std.math.isFinite(m.depth[i]) and m.depth[i] > 0.0);
        try expectNoNegZero(p.x);
        try expectNoNegZero(p.y);
        try expectNoNegZero(p.z);
    }
}

fn sameBits(x: phys.TestManifold, y: phys.TestManifold) bool {
    if (x.count != y.count) return false;
    if (@as(u32, @bitCast(x.normal.x)) != @as(u32, @bitCast(y.normal.x))) return false;
    if (@as(u32, @bitCast(x.normal.y)) != @as(u32, @bitCast(y.normal.y))) return false;
    if (@as(u32, @bitCast(x.normal.z)) != @as(u32, @bitCast(y.normal.z))) return false;
    var i: u32 = 0;
    while (i < x.count) : (i += 1) {
        if (@as(u32, @bitCast(x.pos[i].x)) != @as(u32, @bitCast(y.pos[i].x))) return false;
        if (@as(u32, @bitCast(x.pos[i].y)) != @as(u32, @bitCast(y.pos[i].y))) return false;
        if (@as(u32, @bitCast(x.pos[i].z)) != @as(u32, @bitCast(y.pos[i].z))) return false;
        if (@as(u32, @bitCast(x.depth[i])) != @as(u32, @bitCast(y.depth[i]))) return false;
        if (x.feature[i] != y.feature[i]) return false;
    }
    return true;
}

test "capsule-capsule parallel strips" {
    @setFloatMode(.strict);
    const r1 = phys.capsuleCapsuleManifoldForTest(v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.25, v3(-0.5, 0.45, 0.0), v3(1.5, 0.45, 0.0), 0.25);
    try expectClean(r1);
    try std.testing.expectEqual(@as(u32, 2), r1.count);
    try std.testing.expect(@abs(r1.normal.x) < 1e-6 and @abs(r1.normal.y - 1.0) < 1e-6 and @abs(r1.normal.z) < 1e-6);
    var min_x: f32 = r1.pos[0].x;
    var max_x: f32 = r1.pos[0].x;
    var i: u32 = 1;
    while (i < r1.count) : (i += 1) {
        min_x = @min(min_x, r1.pos[i].x);
        max_x = @max(max_x, r1.pos[i].x);
    }
    try std.testing.expect(@abs(min_x + 0.5) < 1e-4 and @abs(max_x - 1.0) < 1e-4);
    try std.testing.expect(sameBits(r1, phys.capsuleCapsuleManifoldForTest(v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.25, v3(-0.5, 0.45, 0.0), v3(1.5, 0.45, 0.0), 0.25)));
    std.debug.print("CAPSULE_CASE parallel count={d} normal=({d},{d},{d})\n", .{ r1.count, r1.normal.x, r1.normal.y, r1.normal.z });
}

test "capsule-capsule perpendicular single point" {
    @setFloatMode(.strict);
    const r1 = phys.capsuleCapsuleManifoldForTest(v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.25, v3(0.0, 0.45, -1.0), v3(0.0, 0.45, 1.0), 0.25);
    try expectClean(r1);
    try std.testing.expectEqual(@as(u32, 1), r1.count);
    try std.testing.expect(@abs(r1.normal.x) < 1e-6 and @abs(r1.normal.y - 1.0) < 1e-6 and @abs(r1.normal.z) < 1e-6);
    try std.testing.expect(@abs(r1.depth[0] - 0.05) < 1e-5);
    try std.testing.expect(@abs(r1.pos[0].x) < 1e-5 and @abs(r1.pos[0].z) < 1e-5);
    try std.testing.expect(sameBits(r1, phys.capsuleCapsuleManifoldForTest(v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.25, v3(0.0, 0.45, -1.0), v3(0.0, 0.45, 1.0), 0.25)));
    std.debug.print("CAPSULE_CASE perpendicular count={d} normal=({d},{d},{d})\n", .{ r1.count, r1.normal.x, r1.normal.y, r1.normal.z });
}

test "capsule-capsule cross in middle fallback" {
    @setFloatMode(.strict);
    const r1 = phys.capsuleCapsuleManifoldForTest(v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.25, v3(0.0, 0.0, -1.0), v3(0.0, 0.0, 1.0), 0.25);
    try expectClean(r1);
    try std.testing.expectEqual(@as(u32, 1), r1.count);
    try std.testing.expect(@abs(r1.normal.x) < 1e-6 and @abs(r1.normal.y - 1.0) < 1e-6 and @abs(r1.normal.z) < 1e-6);
    try std.testing.expect(@abs(r1.depth[0] - 0.5) < 1e-5);
    try std.testing.expect(@abs(r1.pos[0].x) < 1e-5 and @abs(r1.pos[0].y) < 1e-5 and @abs(r1.pos[0].z) < 1e-5);
    try std.testing.expect(sameBits(r1, phys.capsuleCapsuleManifoldForTest(v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.25, v3(0.0, 0.0, -1.0), v3(0.0, 0.0, 1.0), 0.25)));
    std.debug.print("CAPSULE_CASE cross_middle count={d} normal=({d},{d},{d})\n", .{ r1.count, r1.normal.x, r1.normal.y, r1.normal.z });
}

test "capsule-capsule contained in radius band" {
    @setFloatMode(.strict);
    const r1 = phys.capsuleCapsuleManifoldForTest(v3(-0.3, 0.1, 0.0), v3(0.3, 0.1, 0.0), 0.2, v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.5);
    try expectClean(r1);
    try std.testing.expectEqual(@as(u32, 2), r1.count);
    try std.testing.expect(@abs(r1.normal.x) < 1e-6 and @abs(r1.normal.y + 1.0) < 1e-6 and @abs(r1.normal.z) < 1e-6);
    try std.testing.expect(@abs(r1.depth[0] - 0.6) < 1e-5);
    var min_x: f32 = r1.pos[0].x;
    var max_x: f32 = r1.pos[0].x;
    var i: u32 = 1;
    while (i < r1.count) : (i += 1) {
        min_x = @min(min_x, r1.pos[i].x);
        max_x = @max(max_x, r1.pos[i].x);
    }
    try std.testing.expect(@abs(min_x + 0.3) < 1e-4 and @abs(max_x - 0.3) < 1e-4);
    try std.testing.expect(sameBits(r1, phys.capsuleCapsuleManifoldForTest(v3(-0.3, 0.1, 0.0), v3(0.3, 0.1, 0.0), 0.2, v3(-1.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 0.5)));
    std.debug.print("CAPSULE_CASE contained count={d} normal=({d},{d},{d})\n", .{ r1.count, r1.normal.x, r1.normal.y, r1.normal.z });
}

test "box-capsule resting parallel to ground" {
    @setFloatMode(.strict);
    const r1 = phys.boxCapsuleManifoldForTest(v3(0.0, -0.5, 0.0), v3(5.0, 0.5, 5.0), v3(-0.5, 0.23, 0.0), v3(0.5, 0.23, 0.0), 0.25);
    try expectClean(r1);
    try std.testing.expectEqual(@as(u32, 2), r1.count);
    try std.testing.expect(@abs(r1.normal.x) < 1e-6 and @abs(r1.normal.y - 1.0) < 1e-6 and @abs(r1.normal.z) < 1e-6);
    try std.testing.expect(@abs(r1.depth[0] - 0.02) < 1e-4);
    var min_x: f32 = r1.pos[0].x;
    var max_x: f32 = r1.pos[0].x;
    var i: u32 = 1;
    while (i < r1.count) : (i += 1) {
        min_x = @min(min_x, r1.pos[i].x);
        max_x = @max(max_x, r1.pos[i].x);
    }
    try std.testing.expect(@abs(min_x + 0.5) < 1e-4 and @abs(max_x - 0.5) < 1e-4);
    try std.testing.expect(sameBits(r1, phys.boxCapsuleManifoldForTest(v3(0.0, -0.5, 0.0), v3(5.0, 0.5, 5.0), v3(-0.5, 0.23, 0.0), v3(0.5, 0.23, 0.0), 0.25)));
    std.debug.print("CAPSULE_CASE ground_parallel count={d} normal=({d},{d},{d})\n", .{ r1.count, r1.normal.x, r1.normal.y, r1.normal.z });
}
