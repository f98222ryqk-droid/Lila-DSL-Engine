//! Mosaic slice 2 — OCTAHEDRAL NORMALS: a unit normal in 2 bytes.
//!
//! The spec row [[octahedral]] normal16 (spec/render_spec.toml, generated
//! constants octahedral_normal_bytes = 2 and octahedral_max_microdeg =
//! 400000 in gen_spec_registry.zig) says a normal is stored in TWO bytes,
//! not three floats (12 bytes). This module is the codec.
//!
//! ## The mapping
//!
//! The octahedral map sends the unit sphere to the [-1,1]^2 square:
//!
//!   l1 = |x| + |y| + |z|
//!   u  = x / l1,  v = y / l1                 (the z >= 0 half: planar)
//!   z < 0 half: fold the square onto itself —
//!   (u, v) = ((1 - |v|) * sgn(u), (1 - |u|) * sgn(v))
//!
//! The inverse is the same fold in reverse, then a normalize:
//!
//!   z = 1 - |u| - |v|
//!   if z < 0: u' = (1 - |v|) * sgn(u), v' = (1 - |u|) * sgn(v), z = -z
//!   n  = normalize(u', v', z)
//!
//! Each square axis is quantized to 256 cells (8 bits, cell pitch 2/256 =
//! 0.0078125 in u, v), and the ENCODER then refines: it decodes the 3x3
//! block of cells around the naive one and keeps the cell whose decoded
//! direction is angularly closest. The fold doubles the map's derivative
//! near the diagonals, and that refinement is what keeps the worst error
//! close to the layout's own limit instead of a full cell pitch above it.
//! The decode renormalizes, so a decoded normal is unit to the f32 rounding
//! floor (pinned by the test's 1e-6).
//!
//! Everything is strict IEEE f32: +, -, *, /, sqrt, abs, select only, so
//! the codec is bit-identical on every platform (the MOSAIC doctrine).
//!
//! The worst angular error is MEASURED by test_mosaic_octa_meshlet.zig over
//! 100,000 seeded-random unit normals — never assumed here.

const std = @import("std");

/// The wire form: two signed 8-bit octahedral coordinates.
pub const Enc = [2]u8;

/// The quantized square range. 127 is the largest positive cell; the negative
/// side reaches -127 (the all-bits-one byte is never used).
const Q: f32 = 127.0;

inline fn signOf(v: f32) f32 {
    return if (v < 0) -1.0 else 1.0;
}

/// Encode a normal to two bytes. The input need not be exactly unit; it is
/// normalized first (a zero vector encodes as +z, the identity direction).
pub fn encode(nx: f32, ny: f32, nz: f32) Enc {
    const len = @sqrt(nx * nx + ny * ny + nz * nz);
    var x = nx;
    var y = ny;
    var z = nz;
    if (len > 0) {
        x = x / len;
        y = y / len;
        z = z / len;
    } else {
        x = 0;
        y = 0;
        z = 1;
    }
    const l1 = @abs(x) + @abs(y) + @abs(z);
    var u: f32 = 0;
    var v: f32 = 0;
    if (l1 > 0) {
        u = x / l1;
        v = y / l1;
    }
    if (z < 0) {
        const fu = (1.0 - @abs(v)) * signOf(u);
        const fv = (1.0 - @abs(u)) * signOf(v);
        u = fu;
        v = fv;
    }
    // The two bytes are 256 CELLS per axis, each 2/256 of the square wide.
    // The byte names the cell CENTRE: cell(b) = -1 + (b + 0.5)/128, so the
    // quantizer is floor((u+1)*128) clamped to 0..255 (the full range).
    const su = std.math.clamp(@floor((u + 1.0) * 128.0), 0.0, 255.0);
    const sv = std.math.clamp(@floor((v + 1.0) * 128.0), 0.0, 255.0);
    const b0: i32 = @intFromFloat(su);
    const b1: i32 = @intFromFloat(sv);
    // REFINEMENT: the octahedral fold doubles the map's derivative near the
    // diagonals, so the naive cell can be a full cell width off. Try the
    // 3x3 block around it and keep the closest decoded direction. Cost: 9
    // decodes at PACK time only (the hot path is decode).
    var best: Enc = .{ @intCast(b0), @intCast(b1) };
    var best_dot: f32 = -2.0;
    var di: i32 = -1;
    while (di <= 1) : (di += 1) {
        var dj: i32 = -1;
        while (dj <= 1) : (dj += 1) {
            const ci: i32 = std.math.clamp(b0 + di, 0, 255);
            const cj: i32 = std.math.clamp(b1 + dj, 0, 255);
            const cand: Enc = .{ @intCast(ci), @intCast(cj) };
            const d = decode(cand);
            const dot = x * d[0] + y * d[1] + z * d[2];
            if (dot > best_dot) {
                best_dot = dot;
                best = cand;
            }
        }
    }
    return best;
}

/// Decode two bytes back to a unit normal (renormalized).
pub fn decode(e: Enc) [3]f32 {
    // the byte IS the cell centre: centre(b) = -1 + (b + 0.5)/128
    var u: f32 = (@as(f32, @floatFromInt(e[0])) + 0.5) / 128.0 - 1.0;
    var v: f32 = (@as(f32, @floatFromInt(e[1])) + 0.5) / 128.0 - 1.0;
    // z IS the folded coordinate's sign source: the fold moves (u, v) only,
    // it does NOT negate z. (Negating z here decodes the -z pole to +z —
    // measured as a 178.9 deg error before the fix.)
    const z = 1.0 - @abs(u) - @abs(v);
    if (z < 0) {
        const fu = (1.0 - @abs(v)) * signOf(u);
        const fv = (1.0 - @abs(u)) * signOf(v);
        u = fu;
        v = fv;
    }
    const len = @sqrt(u * u + v * v + z * z);
    if (len > 0) {
        return .{ u / len, v / len, z / len };
    }
    return .{ 0, 0, 1 };
}

/// The angle between two directions, in degrees (f64 reference, test only).
pub fn angleDeg(a: [3]f32, b: [3]f32) f64 {
    const ax: f64 = @floatCast(a[0]);
    const ay: f64 = @floatCast(a[1]);
    const az: f64 = @floatCast(a[2]);
    const bx: f64 = @floatCast(b[0]);
    const by: f64 = @floatCast(b[1]);
    const bz: f64 = @floatCast(b[2]);
    const la = @sqrt(ax * ax + ay * ay + az * az);
    const lb = @sqrt(bx * bx + by * by + bz * bz);
    if (la == 0 or lb == 0) return 180.0;
    var c = (ax * bx + ay * by + az * bz) / (la * lb);
    c = std.math.clamp(c, -1.0, 1.0);
    return std.math.acos(c) * 180.0 / std.math.pi;
}

test "the two-byte codec is 2 bytes and decodes unit" {
    const e = encode(0.0, 0.6, 0.8);
    try std.testing.expectEqual(@as(usize, 2), @sizeOf(Enc));
    const d = decode(e);
    const l = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    try std.testing.expect(@abs(l - 1.0) < 1e-6);
    // the layout limit, not a hand-picked number: N = 256^2 directions,
    // limit = 2*sqrt(3/N) radians, allowance 1.05x
    const limit_deg = 2.0 * std.math.sqrt(3.0 / 65536.0) * 180.0 / std.math.pi;
    try std.testing.expect(angleDeg(.{ 0.0, 0.6, 0.8 }, d) < limit_deg * 1.05);
    // a repeated encode is stable (the wire form is a fixed point)
    try std.testing.expectEqualSlices(u8, &e, &encode(d[0], d[1], d[2]));
}
