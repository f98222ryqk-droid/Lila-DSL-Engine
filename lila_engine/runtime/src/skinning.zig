//! B7 — skeletal blend and vertex skinning.
//!
//! A vertex carries up to four (joint, weight) pairs. The blend is the weighted
//! sum of the joint matrices (linear blend skinning), normalized by the weight
//! sum when that sum is not 1. The skinned position is the blended matrix
//! applied to (x, y, z, 1).
//!
//! This is the f32 law the renderer runs. `probe_skinning.zig` checks it against
//! an f64 evaluation of the same definition and against the shipped rigid
//! `render3d.skin3`, and `scripts/test_B7.sh` is the gate.

pub const Vec4 = struct { x: f32 = 0, y: f32 = 0, z: f32 = 0, w: f32 = 0 };

/// Row-major 4x4.
pub const Mat4 = struct {
    m: [16]f32 = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },

    pub fn identity() Mat4 {
        return .{};
    }

    pub fn at(self: Mat4, row: usize, col: usize) f32 {
        return self.m[row * 4 + col];
    }
};

pub const MAX_JOINTS_PER_VERTEX: usize = 4;

pub const Skin = struct {
    joints: [MAX_JOINTS_PER_VERTEX]u32 = .{ 0, 0, 0, 0 },
    weights: [MAX_JOINTS_PER_VERTEX]f32 = .{ 0, 0, 0, 0 },
};

/// Weighted sum of the four joint matrices. A weight sum of 1 is used as is;
/// any other positive sum divides the sum, so the blend is always affine. A
/// weight sum <= 0 returns the zero matrix (the vertex collapses to the origin),
/// which is the documented degenerate case.
pub fn blendMatrix(joints: []const Mat4, skin: Skin) Mat4 {
    var out = Mat4{ .m = .{0} ** 16 };
    var wsum: f32 = 0;
    var k: usize = 0;
    while (k < MAX_JOINTS_PER_VERTEX) : (k += 1) {
        const w = skin.weights[k];
        if (w == 0) continue;
        const j = joints[skin.joints[k]];
        var i: usize = 0;
        while (i < 16) : (i += 1) out.m[i] += j.m[i] * w;
        wsum += w;
    }
    if (wsum <= 0) return .{ .m = .{0} ** 16 };
    if (wsum != 1) {
        var i: usize = 0;
        while (i < 16) : (i += 1) out.m[i] /= wsum;
    }
    return out;
}

/// Matrix times (x, y, z, 1), perspective divide left to the caller.
pub fn skinPoint(m: Mat4, x: f32, y: f32, z: f32) Vec4 {
    return .{
        .x = m.m[0] * x + m.m[1] * y + m.m[2] * z + m.m[3],
        .y = m.m[4] * x + m.m[5] * y + m.m[6] * z + m.m[7],
        .z = m.m[8] * x + m.m[9] * y + m.m[10] * z + m.m[11],
        .w = m.m[12] * x + m.m[13] * y + m.m[14] * z + m.m[15],
    };
}

/// The whole shipped path: blend, then transform.
pub fn skinVertex(joints: []const Mat4, skin: Skin, x: f32, y: f32, z: f32) Vec4 {
    return skinPoint(blendMatrix(joints, skin), x, y, z);
}

/// Rotation about a unit axis by `angle` radians, then translation, row-major.
pub fn rigid(ax: f32, ay: f32, az: f32, angle: f32, tx: f32, ty: f32, tz: f32) Mat4 {
    const c = @cos(angle);
    const s = @sin(angle);
    const len = @sqrt(ax * ax + ay * ay + az * az);
    const x = ax / len;
    const y = ay / len;
    const z = az / len;
    const t = 1.0 - c;
    return .{ .m = .{
        c + x * x * t,     x * y * t - z * s, x * z * t + y * s, tx,
        y * x * t + z * s, c + y * y * t,     y * z * t - x * s, ty,
        z * x * t - y * s, z * y * t + x * s, c + z * z * t,     tz,
        0,                 0,                 0,                 1,
    } };
}

/// Translation-only matrix with integer entries: exactly representable in f32,
/// the case where the rigid fixed-point `render3d.skin3` and this law must agree
/// with no rounding at all.
pub fn translation(tx: i32, ty: i32, tz: i32) Mat4 {
    return .{ .m = .{
        1, 0, 0, @floatFromInt(tx),
        0, 1, 0, @floatFromInt(ty),
        0, 0, 1, @floatFromInt(tz),
        0, 0, 0, 1,
    } };
}
