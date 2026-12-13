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
