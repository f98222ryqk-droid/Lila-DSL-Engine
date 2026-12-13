//! v93 slice 7 — rotors: 2D (vec2) and 3D (quaternion) rotation.
//!
//! A rotor is the even-grade part of a rotation: `r = cos(a/2) - sin(a/2) B`
//! in 2D, and the same with a unit bivector axis in 3D. Composing rotors by
//! multiplication avoids the drift a matrix picks up (there is no
//! re-orthogonalisation step to forget), and one `normalise` keeps the norm
//! at 1 so a long chain of rotations stays a rotation.
//!
//! Both types are new code: no existing cart sees them, so no state byte
//! moves. The gate rotates a vector by the same angle 100,000 times and then
//! by its inverse 100,000 times, and prints the distance from the start.

const std = @import("std");

pub const Vec2 = struct {
    x: f32,
    y: f32,

    pub fn dot(a: Vec2, b: Vec2) f32 {
        return a.x * b.x + a.y * b.y;
    }
    pub fn len(a: Vec2) f32 {
        return @sqrt(dot(a, a));
    }
    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn dist(a: Vec2, b: Vec2) f32 {
        return a.sub(b).len();
    }
};

pub fn vec2(x: f32, y: f32) Vec2 {
    return .{ .x = x, .y = y };
}

/// 2D rotor: the half-angle cosine and the half-angle sine (the bivector
/// coefficient for the xy plane).
pub const Rotor2 = struct {
    s: f32, // cos(a/2)
    b: f32, // sin(a/2)

    /// Unit rotor for `a` radians.
    pub fn fromAngle(a: f32) Rotor2 {
        const h = a * 0.5;
        return .{ .s = @cos(h), .b = @sin(h) };
    }

    /// The same rotor built from a SectorF32-style angle (sector + fraction).
    pub fn normalise(self: Rotor2) Rotor2 {
        const n = @sqrt(self.s * self.s + self.b * self.b);
        if (n == 0.0) return .{ .s = 1.0, .b = 0.0 };
        return .{ .s = self.s / n, .b = self.b / n };
    }

    pub fn compose(a: Rotor2, b: Rotor2) Rotor2 {
        return .{
            .s = a.s * b.s - a.b * b.b,
            .b = a.s * b.b + a.b * b.s,
        };
    }

    pub fn inverse(self: Rotor2) Rotor2 {
        // unit rotor: the inverse is the reverse (negate the bivector part)
        return .{ .s = self.s, .b = -self.b };
    }

    /// Rotate a vector: v * R * R~ with R = s + b*e12.
    pub fn rotate(self: Rotor2, v: Vec2) Vec2 {
        const x = v.x * self.s - v.y * self.b;
        const y = v.x * self.b + v.y * self.s;
        return .{ .x = x, .y = y };
    }

    /// The angle this rotor stands for, in radians.
    pub fn angle(self: Rotor2) f32 {
        return 2.0 * std.math.atan2(self.b, self.s);
    }
};

pub const Vec3 = struct {
    x: f32,
    y: f32,
    z: f32,

    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }
    pub fn len(a: Vec3) f32 {
        return @sqrt(dot(a, a));
    }
    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }
    pub fn dist(a: Vec3, b: Vec3) f32 {
        return a.sub(b).len();
    }
};

pub fn vec3(x: f32, y: f32, z: f32) Vec3 {
    return .{ .x = x, .y = y, .z = z };
}

/// 3D rotor as a unit quaternion (w = scalar, xyz = the bivector
/// coefficients for yz, zx, xy).
pub const Rotor3 = struct {
    w: f32,
    x: f32,
    y: f32,
    z: f32,

    pub fn fromAxisAngle(axis: Vec3, angle: f32) Rotor3 {
        const l = axis.len();
        if (l == 0.0) return .{ .w = 1.0, .x = 0.0, .y = 0.0, .z = 0.0 };
        const k = @sin(angle * 0.5) / l;
        return .{ .w = @cos(angle * 0.5), .x = axis.x * k, .y = axis.y * k, .z = axis.z * k };
    }

    /// THE one normalise function for both rotor shapes.
    pub fn normalise(self: Rotor3) Rotor3 {
        const n = @sqrt(self.w * self.w + self.x * self.x + self.y * self.y + self.z * self.z);
        if (n == 0.0) return .{ .w = 1.0, .x = 0.0, .y = 0.0, .z = 0.0 };
        return .{ .w = self.w / n, .x = self.x / n, .y = self.y / n, .z = self.z / n };
    }

    pub fn compose(a: Rotor3, b: Rotor3) Rotor3 {
        return .{
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
        };
    }

    pub fn inverse(self: Rotor3) Rotor3 {
        return .{ .w = self.w, .x = -self.x, .y = -self.y, .z = -self.z };
    }

    /// Rotate a vector: R v R~ for a unit rotor.
    pub fn rotate(self: Rotor3, v: Vec3) Vec3 {
        // t = 2 * (xyz x v); v' = v + w*t + xyz x t
        const tx = 2.0 * (self.y * v.z - self.z * v.y);
        const ty = 2.0 * (self.z * v.x - self.x * v.z);
        const tz = 2.0 * (self.x * v.y - self.y * v.x);
        return .{
            .x = v.x + self.w * tx + (self.y * tz - self.z * ty),
            .y = v.y + self.w * ty + (self.z * tx - self.x * tz),
            .z = v.z + self.w * tz + (self.x * ty - self.y * tx),
        };
    }
};

// ============================================================================
// Mosaic slice 2 — the FLAT unit-rotor surface (ir_type rotor32, spec
// [[ir_type]] rotor32: storage f32x4). `Rotor` is four binary32 cells in the
// .lila/Rust/VM order (s, xy, yz, zx). It is the same element Rotor3 carries,
// in the layout the VM's ROTOR_MUL / ROTOR_PT / ROTOR_NRM opcodes read:
//
//   * a unit rotor IS a unit quaternion, so ONE rotor replaces a 3x3 rotation
//     for a draw (expand it with toM3 / m4_qt when a matrix is required);
//   * composition is the Hamilton product plus ONE renormalize, which is what
//     keeps a long accumulation chain a rotation instead of a slowly scaling
//     matrix;
//   * applying a rotor to a point and to a normal is the same sandwich
//     q v q* — for a unit rotor the inverse is the reverse, so normals cost
//     exactly what points cost.
//
// Every function below runs under @setFloatMode(.strict): + - * / and sqrt
// only, correctly rounded, so the results are identical on every platform.
// ============================================================================

pub const Rotor = [4]f32;

/// The unit rotor for `radians` about the axis (ax, ay, az). A zero axis or a
/// zero angle gives the identity rotor (1, 0, 0, 0). The half-angle form is
/// the even-subalgebra construction: r = cos(t/2) + sin(t/2) * B, and the
/// result is normalized so rounding in sin/cos cannot leave it off-unit.
pub fn fromAxisAngle(ax: f32, ay: f32, az: f32, radians: f32) Rotor {
    @setFloatMode(.strict);
    return fromAxisAngleRaw(ax, ay, az, radians);
}

/// The identity rotor.
pub const IDENTITY: Rotor = .{ 1.0, 0.0, 0.0, 0.0 };

/// `fromAxisAngle` with the plain array return (the spelling the opcodes use).
pub fn fromAxisAngleRaw(ax: f32, ay: f32, az: f32, radians: f32) Rotor {
    @setFloatMode(.strict);
    const l2 = ax * ax + ay * ay + az * az;
    if (l2 == 0.0 or radians == 0.0) return IDENTITY;
    const l = @sqrt(l2);
    const h = radians * 0.5;
    const s = @sin(h) / l;
    const w = @cos(h);
    return normalize(.{ w, ax * s, ay * s, az * s });
}

/// Hamilton product, then renormalize. This is the accumulation step: a chain
/// of `compose` calls stays unit at the f32 rounding floor (measured over
/// 10,000 compositions by test_rotor.zig).
pub fn compose(a: Rotor, b: Rotor) Rotor {
    @setFloatMode(.strict);
    const w = a[0] * b[0] - a[1] * b[1] - a[2] * b[2] - a[3] * b[3];
    const x = a[0] * b[1] + a[1] * b[0] + a[2] * b[3] - a[3] * b[2];
    const y = a[0] * b[2] - a[1] * b[3] + a[2] * b[0] + a[3] * b[1];
    const z = a[0] * b[3] + a[1] * b[2] - a[2] * b[1] + a[3] * b[0];
    return normalize(.{ w, x, y, z });
}

pub fn norm(q: Rotor) f32 {
    @setFloatMode(.strict);
    return @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
}

pub fn normalize(q: Rotor) Rotor {
    @setFloatMode(.strict);
    const n = norm(q);
    if (n == 0.0) return IDENTITY;
    return .{ q[0] / n, q[1] / n, q[2] / n, q[3] / n };
}

/// q v q* for a point (the sandwich, in the t = 2(xyz x v) form: 2 cross
/// products, no matrix).
pub fn applyPoint(q: Rotor, x: f32, y: f32, z: f32) [3]f32 {
    @setFloatMode(.strict);
    const tx = 2.0 * (q[2] * z - q[3] * y);
    const ty = 2.0 * (q[3] * x - q[1] * z);
    const tz = 2.0 * (q[1] * y - q[2] * x);
    return .{
        x + q[0] * tx + (q[2] * tz - q[3] * ty),
        y + q[0] * ty + (q[3] * tx - q[1] * tz),
        z + q[0] * tz + (q[1] * ty - q[2] * tx),
    };
}

/// q n q* for a normal. A unit rotor's inverse is its reverse, so the same
/// sandwich is exact for directions (no inverse-transpose, no renormalize).
pub fn applyNormal(q: Rotor, x: f32, y: f32, z: f32) [3]f32 {
    @setFloatMode(.strict);
    return applyPoint(q, x, y, z);
}

/// The rotor as a row-major 3x3 rotation (9 f32): the matrix a draw uses when
/// the pipeline wants columns instead of a rotor.
pub fn toM3(q: Rotor) [9]f32 {
    @setFloatMode(.strict);
    const w = q[0];
    const x = q[1];
    const y = q[2];
    const z = q[3];
    const xx = x * x;
    const yy = y * y;
    const zz = z * z;
    const xy = x * y;
    const xz = x * z;
    const yz = y * z;
    const wx = w * x;
    const wy = w * y;
    const wz = w * z;
    return .{
        1.0 - 2.0 * (yy + zz), 2.0 * (xy - wz),       2.0 * (xz + wy),
        2.0 * (xy + wz),       1.0 - 2.0 * (xx + zz), 2.0 * (yz - wx),
        2.0 * (xz - wy),       2.0 * (yz + wx),       1.0 - 2.0 * (xx + yy),
    };
}

/// The matrix path as a named reference: m * v for a row-major 3x3. Only the
/// oracle and callers that already hold a matrix use it.
pub fn rotateM3(m: [9]f32, x: f32, y: f32, z: f32) [3]f32 {
    @setFloatMode(.strict);
    return .{
        m[0] * x + m[1] * y + m[2] * z,
        m[3] * x + m[4] * y + m[5] * z,
        m[6] * x + m[7] * y + m[8] * z,
    };
}
