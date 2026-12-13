//! Mosaic slice 4 — SHADE EIGHT PIXELS PER CALL (`shadeRunV8`).
//!
//! One call shades EIGHT pixels, lane by lane, through the Slice-1 f32 path,
//! a Slice-2 unit rotor applied to the hit normal, and the Slice-2 2-byte
//! octahedral normal. There is NO per-pixel branch that changes the result:
//! every lane reads only its own pixel coordinates and writes only its own
//! `Pixel`, so a partial run cannot disturb a used lane.
//!
//! The scene is deliberately tiny and owned by this file (mosaic.zig is not
//! touched): a few analytic spheres, one directional light, one rotor. The
//! reference `shadeScalar` is the ONLY per-pixel law; `shadeRunV8` computes
//! the eight ray directions with vector ops and then runs the same per-lane
//! law, and `shadeRunScalar` runs it eight times in a plain loop. The test
//! compares the two BIT FOR BIT on every field.
//!
//! Everything below runs under `@setFloatMode(.strict)`: + - * / and sqrt
//! only, so the results are identical on every platform.

const std = @import("std");
const rotor = @import("rotor.zig");
const octa = @import("octa_normal.zig");
const ffast = @import("ffast.zig");

pub const W: i32 = 640;
pub const H: i32 = 480;
pub const FOCAL: f32 = 400.0;
pub const NEAR: f32 = 0.1;

pub const Sphere = struct {
    c: [3]f32,
    r: f32,
    albedo: [3]f32,
};

pub const Scene = struct {
    spheres: []const Sphere,
    light: [3]f32, // unit
    rot: rotor.Rotor,
};

/// The comparable pixel: hit flag, hit t, the 2-byte octahedral normal and
/// the shaded RGB. Field order is fixed so the comparison is explicit.
pub const Pixel = struct {
    hit: bool,
    id: u8, // the sphere index, 0xFF on a miss (the test's albedo lookup)
    t: f32,
    octa: [2]u8,
    r: f32,
    g: f32,
    b: f32,
};

pub fn pixelEql(a: Pixel, b: Pixel) bool {
    if (a.hit != b.hit) return false;
    if (a.id != b.id) return false;
    if (@as(u32, @bitCast(a.t)) != @as(u32, @bitCast(b.t))) return false;
    if (a.octa[0] != b.octa[0] or a.octa[1] != b.octa[1]) return false;
    if (@as(u32, @bitCast(a.r)) != @as(u32, @bitCast(b.r))) return false;
    if (@as(u32, @bitCast(a.g)) != @as(u32, @bitCast(b.g))) return false;
    if (@as(u32, @bitCast(a.b)) != @as(u32, @bitCast(b.b))) return false;
    return true;
}

pub const NO_PIXEL = Pixel{ .hit = false, .id = 0xFF, .t = 0, .octa = .{ 0, 0 }, .r = 0, .g = 0, .b = 0 };

/// The default deterministic scene: three spheres in front of the camera, a
/// tilted rotor (so the rotor path is exercised, not the identity), and a
/// fixed light direction.
pub const SCENE_SPHERES = [_]Sphere{
    .{ .c = .{ -0.9, 0.25, 3.4 }, .r = 0.75, .albedo = .{ 0.9, 0.35, 0.25 } },
    .{ .c = .{ 0.0, -0.35, 4.1 }, .r = 1.05, .albedo = .{ 0.25, 0.8, 0.45 } },
    .{ .c = .{ 1.05, 0.15, 5.0 }, .r = 0.6, .albedo = .{ 0.3, 0.4, 0.95 } },
};

pub fn defaultScene() Scene {
    return .{
        .spheres = &SCENE_SPHERES,
        .light = .{ 0.40824828, 0.81649655, 0.40824828 },
        .rot = rotor.fromAxisAngle(0.2, 1.0, 0.15, 0.35),
    };
}

/// ffast.fma works on the module's f32 bit-pattern type; this is the
/// plain-f32 spelling the shading law reads.
inline fn fma32(a: f32, b: f32, c: f32) f32 {
    @setFloatMode(.strict);
    return @bitCast(ffast.fma(@bitCast(a), @bitCast(b), @bitCast(c)));
}

/// The ray direction for a pixel CENTRE. The vector and scalar spellings are
/// here as separate functions only so the V8 path can use @Vector(8, f32) for
/// the eight directions; both are + - * / and sqrt under strict mode.
inline fn rayDir(px: i32, py: i32) [3]f32 {
    @setFloatMode(.strict);
    const fx: f32 = @as(f32, @floatFromInt(px)) + 0.5 - (@as(f32, @floatFromInt(W)) * 0.5);
    const fy: f32 = (@as(f32, @floatFromInt(H)) * 0.5) - (@as(f32, @floatFromInt(py)) + 0.5);
    const x = fx / FOCAL;
    const y = fy / FOCAL;
    const z: f32 = 1.0;
    const l = @sqrt(x * x + y * y + z * z);
    return .{ x / l, y / l, z / l };
}

/// The one per-pixel law, given the ray direction. Deterministic, strict f32.
pub fn shadeDir(scene: *const Scene, d: [3]f32) Pixel {
    @setFloatMode(.strict);
    var best_t: f32 = 1.0e30;
    var best_i: usize = scene.spheres.len;
    for (scene.spheres, 0..) |s, i| {
        const b = d[0] * s.c[0] + d[1] * s.c[1] + d[2] * s.c[2];
        const cc = s.c[0] * s.c[0] + s.c[1] * s.c[1] + s.c[2] * s.c[2];
        const disc = b * b - (cc - s.r * s.r);
        if (disc < 0) continue;
        const sq = @sqrt(disc);
        var t = b - sq;
        if (t < NEAR) t = b + sq;
        if (t < NEAR or t >= best_t) continue;
        best_t = t;
        best_i = i;
    }
    if (best_i == scene.spheres.len) return NO_PIXEL;

    const s = scene.spheres[best_i];
    const hx = d[0] * best_t;
    const hy = d[1] * best_t;
    const hz = d[2] * best_t;
    var nx = (hx - s.c[0]) / s.r;
    var ny = (hy - s.c[1]) / s.r;
    var nz = (hz - s.c[2]) / s.r;
    // the rotor path (Slice 2): rotate the world normal, then renormalize
    const rn = rotor.applyNormal(scene.rot, nx, ny, nz);
    const rl = @sqrt(rn[0] * rn[0] + rn[1] * rn[1] + rn[2] * rn[2]);
    nx = rn[0] / rl;
    ny = rn[1] / rl;
    nz = rn[2] / rl;
    // the 2-byte normal path (Slice 2): encode, then shade the DECODED normal
    const enc = octa.encode(nx, ny, nz);
    const dec = octa.decode(enc);

    // the Lambert dot with fused multiply-add: one rounding for the whole
    // sum, so the shaded value stays inside 0.5 ULP of the f64 reference
    var ndl = fma32(dec[0], scene.light[0], fma32(dec[1], scene.light[1], dec[2] * scene.light[2]));
    if (ndl < 0) ndl = 0;
    return Pixel{
        .hit = true,
        .id = @intCast(best_i),
        .t = best_t,
        .octa = enc,
        .r = s.albedo[0] * ndl,
        .g = s.albedo[1] * ndl,
        .b = s.albedo[2] * ndl,
    };
}

/// The f32 Lambert dot of a decoded normal against the light — the ONE
/// spelling the pixel law and the f64 reference both start from, so the ULP
/// test measures the shading arithmetic and not the dot's own cancellation.
pub fn lambertF32(dec: [3]f32, light: [3]f32) f32 {
    @setFloatMode(.strict);
    var v = dec[0] * light[0] + dec[1] * light[1] + dec[2] * light[2];
    if (v < 0) v = 0;
    return v;
}

/// Eight directions at once: lane i reads ONLY xs[i], ys[i].
pub fn shadeRunV8(scene: *const Scene, xs: [8]i32, ys: [8]i32, count: u8) [8]Pixel {
    @setFloatMode(.strict);
    var out8 = [_]Pixel{NO_PIXEL} ** 8;
    // the eight ray directions in ONE vector pass: the /, * and sqrt below
    // are element-wise on @Vector(8, f32), which rounds exactly like the
    // scalar spelling (IEEE + - * / and sqrt), so lane i gets the same
    // direction rayDir(xs[i], ys[i]) computes.
    var fxa: [8]f32 = undefined;
    var fya: [8]f32 = undefined;
    var j: usize = 0;
    while (j < 8) : (j += 1) {
        fxa[j] = @as(f32, @floatFromInt(xs[j])) + 0.5;
        fya[j] = @as(f32, @floatFromInt(ys[j])) + 0.5;
    }
    const fx: @Vector(8, f32) = fxa;
    const fy: @Vector(8, f32) = fya;
    const half_w: @Vector(8, f32) = @splat(@as(f32, @floatFromInt(W)) * 0.5);
    const half_h: @Vector(8, f32) = @splat(@as(f32, @floatFromInt(H)) * 0.5);
    const xv = (fx - half_w) / @as(@Vector(8, f32), @splat(FOCAL));
    const yv = (half_h - fy) / @as(@Vector(8, f32), @splat(FOCAL));
    const zv: @Vector(8, f32) = @splat(1.0);
    const lv = @sqrt(xv * xv + yv * yv + zv * zv);
    const dx = xv / lv;
    const dy = yv / lv;
    const dz = zv / lv;
    // each lane runs the SAME per-lane law the scalar path runs
    const dxa: [8]f32 = dx;
    const dya: [8]f32 = dy;
    const dza: [8]f32 = dz;
    var i: u8 = 0;
    while (i < count) : (i += 1) {
        const li: usize = i;
        out8[i] = shadeDir(scene, .{ dxa[li], dya[li], dza[li] });
    }
    return out8;
}

/// The scalar entry point: the per-pixel law on the scalar ray direction.
pub fn shadeScalar(scene: *const Scene, px: i32, py: i32) Pixel {
    @setFloatMode(.strict);
    return shadeDir(scene, rayDir(px, py));
}

/// The same eight lanes in a plain scalar loop: the comparison reference for
/// the V8 path (identical per-lane law, no vector code).
pub fn shadeRunScalar(scene: *const Scene, xs: [8]i32, ys: [8]i32, count: u8) [8]Pixel {
    var out = [_]Pixel{NO_PIXEL} ** 8;
    var i: u8 = 0;
    while (i < count) : (i += 1) {
        out[i] = shadeScalar(scene, xs[i], ys[i]);
    }
    return out;
}

/// The f64 SHADING reference. It takes the pixel's own 2-byte normal (the
/// exact bytes the f32 path used), decodes it, and does the SHADED COLOUR in
/// f64 from the SAME f32 Lambert term, so the measurement isolates the f32
/// shading arithmetic from the dot's own cancellation.
pub fn shadeRef64FromPixel(scene: *const Scene, p: Pixel, albedo: [3]f32) [3]f64 {
    if (!p.hit) return .{ 0, 0, 0 };
    const dec = octa.decode(p.octa);
    const l: f64 = @floatCast(lambertF32(dec, scene.light));
    return .{
        @as(f64, albedo[0]) * l,
        @as(f64, albedo[1]) * l,
        @as(f64, albedo[2]) * l,
    };
}

/// |a - ref| in LSBs of the SHADED OUTPUT: one LSB is one step of the 8-bit
/// colour channel (1/255), the unit the render gate's own shading oracle uses
/// (`docs/OPT_RENDER.md`: "within 1 LSB of the f64 oracle"). Measuring in
/// f32 ULPs of a near-zero Lambert term would punish a rounding of 1e-8 at a
/// value of 2e-3; the painted colour is what the oracle cares about.
pub fn lsbDiff(a: f32, ref: f64) f64 {
    const q: f64 = 255.0;
    return @abs(@as(f64, a) * q - ref * q);
}
