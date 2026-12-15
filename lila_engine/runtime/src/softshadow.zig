//! softshadow.zig — Slice E1/E2: opt-in PCSS soft shadows (fixed point).
//!
//! The default Mosaic present path is untouched: a cart must opt in with the
//! runner flag `--soft-shadows` or the `shadow_pcss(on)` opcode, and the light
//! size must be non-zero via the `light_radius(rad)`` opcode (Q24.8 radians,
//! default 0 = hard shadow, the existing hard path).
//!
//! Slice E2 adds the opt-in `shadow_casters(on)` opcode (or `--all-casters`):
//! every solid caster casts, with a 32-world-unit bound cap (the old 4-unit
//! skip was E1's receiver/plane guard). The map window then fits the casters
//! instead of staying fixed at 16 world units, so a wide wall and a large mesh
//! can share one frame. Ground/receiver rows are marked by the drawq token
//! 0xFFFF and never cast. World-space label glyphs are queued by the engine
//! as extra casters; screen-space HUD labels are not queued (the engine's
//! `label_screen` flag is the discriminator).
//!
//! THE MAP (fixed 256x256, 16 texels per world unit, light-space [-8,+8]):
//!   - light space: axis = -normalize(light_dir) (points INTO the scene);
//!     u/v are an orthonormal basis around axis.
//!   - a caster row (sphere bound of the prim: box half-diagonal, ellipsoid
//!     max axis, capsule/cylinder radius) is projected as a disc in (u,v) and
//!     writes its nearest depth `center.axis - radius/2` into the map
//!     (nearest depth wins; ties keep the lower id; casters with r > 4 are
//!     skipped as receivers/planes, glow rows never cast).
//!   - all map maths is Q16.16 integer: f32 inputs convert once with
//!     `toQ16` (truncate toward zero after x*65536, NaN -> 0); every later
//!     multiply/shift is i64 integer arithmetic. No float-only path.
//!
//! THE PCSS LOOKUP (exact numbers):
//!   - receiver depth pd = dot(p, axis) Q16.16 minus bias 0.08 world (5243).
//!   - blocker search: 16 taps (PATTERN below) inside the search radius
//!     `search_tex = clamp(alpha_rad * 32, 1, 12)` texels Q16.16. Each tap is
//!     `center + round(offset_q8 * search / 256)` texels, sampled nearest
//!     texel; outside map / empty / same receiver id (skip_id) = lit; a tap
//!     is a blocker when `map_depth < pd` (strict). The blocker depth is the
//!     arithmetic floor of the blocker depth sum / blocker count (i64).
//!     No blocker => visibility 1.
//!   - penumbra: `pen_tex = clamp(((pd - bd) * alpha_q16) >> 12, 0, 20 texels)`
//!     (Q16.16 texels; the >>12 combines the /65536 fixed divide and the
//!     *16 texels/world scale). This is the filter radius; wider blocker
//!     distance -> wider penumbra.
//!   - filtered compare: 16 taps (same PATTERN) inside `pen_tex`; each tap is
//!     `center + round(offset_q8 * pen_tex / 256)` texels, sampled nearest;
//!     empty/outside/same receiver id or `pd <= depth + 0?` (strict:
//!     `pd <= depth`) = lit, otherwise shadowed. Visibility is
//!     `lit_count / 16` (equal weights; exact f32 integer ratio).
//!   - coordinate rounding everywhere: Q16.16 value to nearest integer texel
//!     is `roundQ16` (half away from zero), i64 arithmetic.
//!   - deterministic seeded pattern: PATTERN is a compile-time 16-point
//!     disc (centre + 15 Vogel points, fixed seed 0x5EED1234) in Q8.8;
//!     each pixel rotates the pattern by `rot = hash(x,y,0x5EED1234) & 3`
//!     quarter turns (90-degree integer rotations). The same pattern/seed
//!     is used on every tier (interp / AOT C / LLVM / wasm) — no RNG at
//!     runtime, no tier-dependent floats.
//!
//! CART OPCODES (spec/render_spec.toml):
//!   LIGHT_RADIUS (0xFC) pops radius as Q24.8 radians raw (fixed literal raw
//!                      or int); default 0 = hard shadow.
//!   SHADOW_PCSS  (0xFD) pops on/off (0/1); opt-in PCSS flag (the runner
//!                      `--soft-shadows` flag is the other opt-in).
//! Both write module state OUTSIDE c.mem (never hashed, never snapshotted).
//! The runner copies the state into present.Style before the display tail.

const std = @import("std");

pub const N: u32 = 256;
pub const HALF_WORLD: i32 = 8;
pub const WORLD_Q: i32 = HALF_WORLD * 65536;
/// texels per world unit: 256 / (2*8) = 16
pub const SCALE: i32 = 16;
pub const SCALE_Q: i32 = SCALE * 65536;
pub const FAR_DEPTH: i32 = 0x7FFFFFFF;
pub const BLOCKER_TAPS: u32 = 16;
pub const FILTER_TAPS: u32 = 16;
/// 0.08 world bias in Q16.16
pub const BIAS_Q: i32 = 5243;
pub const MAX_FILTER_Q: i32 = 20 * 65536;
pub const MAX_SEARCH_Q: i32 = 12 * 65536;
/// E2: the old 4-world caster skip is the default (E1 pixels unchanged); the
/// opt-in `shadow_casters` path raises it to 32 world units. Anything past
/// the cap is a receiver/plane and is skipped, exactly like the old guard.
pub const OLD_CASTER_CAP_Q16: i32 = 4 * 65536;
pub const ALL_CASTER_CAP_Q16: i32 = 32 * 65536;

// ---------------------------------------------------------------------------
// cart/opcode configuration (module state OUTSIDE c.mem; never hashed)
// ---------------------------------------------------------------------------

/// Effective radii/flag from the run's cart opcodes. `saw_radius` lets the
/// runner distinguish "old cart, never touched" (keep the legacy Style
/// light_ang = 0.075 and the old path fully intact) from an explicit
/// `light_radius(0)` (hard shadow, existing hard path at radius 0).
pub var cart_pcss: bool = false;
pub var cart_radius_raw: i32 = 0; // Q24.8 radians
pub var saw_radius_op: bool = false;
/// E2 opt-in: the cart opcode and the runner flag are OR-ed. Both live
/// outside c.mem (never hashed, never snapshotted).
pub var cart_casters: bool = false;
pub var runner_casters: bool = false;
pub var saw_casters_op: bool = false;

pub fn allCastersActive() bool {
    return cart_casters or runner_casters;
}

pub fn resetCart() void {
    cart_pcss = false;
    cart_radius_raw = 0;
    saw_radius_op = false;
    cart_casters = false;
    saw_casters_op = false;
    landed_penumbra = false;
    landed_blocker_center = false;
    landed_caster_cap = false;
    landed_mesh_radius = false;
    lookups = 0;
    n_extras = 0;
}

pub fn setLightRadiusRaw(raw: i32) void {
    cart_radius_raw = raw;
    saw_radius_op = true;
}

pub fn setPcss(on: i32) void {
    cart_pcss = on != 0;
}

pub fn setCasters(on: i32) void {
    cart_casters = on != 0;
    saw_casters_op = true;
}

/// Runner debug/sabotage levers (teeth of scripts/test_softshadow.sh and
/// scripts/test_casters.sh).
pub var sabotage_penumbra: bool = false;
pub var sabotage_blocker_center: bool = false;
pub var sabotage_caster_cap: bool = false;
pub var sabotage_mesh_radius: bool = false;
pub var landed_penumbra: bool = false;
pub var landed_blocker_center: bool = false;
pub var landed_caster_cap: bool = false;
pub var landed_mesh_radius: bool = false;
pub var lookups: u64 = 0;

// ---------------------------------------------------------------------------
// fixed-point helpers
// ---------------------------------------------------------------------------

/// f32 -> Q16.16 (truncate toward zero after the *65536 scale; NaN -> 0).
pub fn toQ16(x: f32) i32 {
    @setFloatMode(.strict);
    const s = x * 65536.0;
    if (!(s == s)) return 0;
    if (s >= 2147483000.0) return 0x7FFFFFF0;
    if (s <= -2147483000.0) return -0x7FFFFFF0;
    return @intFromFloat(s);
}

/// Q16.16 -> nearest integer (half away from zero), i64 input.
pub inline fn roundQ16(v: i64) i32 {
    if (v >= 0) return @intCast(@min((v + 32768) >> 16, @as(i64, 0x7FFFFFFF)));
    return @intCast(@max(-(((-v) + 32768) >> 16), @as(i64, -0x7FFFFFFF)));
}

/// Floor divide for Q16.16 -> integer (non-negative map coords).
inline fn floorQ16(v: i64) i32 {
    return @intCast(v >> 16);
}

inline fn dot3(a: [3]i32, b: [3]i32) i64 {
    return @as(i64, a[0]) * @as(i64, b[0]) +
        @as(i64, a[1]) * @as(i64, b[1]) +
        @as(i64, a[2]) * @as(i64, b[2]);
}

// ---------------------------------------------------------------------------
// seeded sample pattern (Q8.8, [-256, 256], deterministic compile-time)
// ---------------------------------------------------------------------------
// PATTERN[0] is the exact centre; PATTERN[1..16] are 15 Vogel-disc points
// with the golden angle, quantized to Q8.8. Fixed seed rotates the starting
// angle (the per-pixel rotation uses the integer hash in patternRot).
const PATTERN: [16][2]i32 = blk: {
    @setFloatMode(.strict);
    var out: [16][2]i32 = undefined;
    out[0] = .{ 0, 0 };
    const golden: f32 = 2.399963229728653; // pi * (3 - sqrt(5))
    const seed_ang: f32 = 0.7310585786300049; // fixed seed phase
    var i: usize = 1;
    while (i < 16) : (i += 1) {
        const r = @sqrt((@as(f32, @floatFromInt(i)) + 0.5) / 15.0);
        const a = seed_ang + @as(f32, @floatFromInt(i)) * golden;
        const x = @cos(a) * r * 256.0;
        const y = @sin(a) * r * 256.0;
        const qx: i32 = @intFromFloat(@round(@min(@max(x, -256.0), 256.0)));
        const qy: i32 = @intFromFloat(@round(@min(@max(y, -256.0), 256.0)));
        out[i] = .{ qx, qy };
    }
    // make sure the centre is the only zero and all points are distinct
    var j: usize = 1;
    while (j < 16) : (j += 1) {
        if (out[j][0] == 0 and out[j][1] == 0) out[j][0] = 128;
    }
    break :blk out;
};

/// Deterministic per-pixel seed -> quarter-turn rotation 0..3.
inline fn patternRot(x: u32, y: u32) u2 {
    var h: u32 = (x *% 0x9E3779B1) ^ (y *% 0x85EBCA77) ^ 0x5EED1234;
    h ^= h >> 15;
    h *%= 0x2C1B3C6D;
    h ^= h >> 12;
    return @truncate(h & 3);
}

inline fn rotateOffset(dx: i32, dy: i32, rot: u2) struct { x: i32, y: i32 } {
    return switch (rot) {
        0 => .{ .x = dx, .y = dy },
        1 => .{ .x = -dy, .y = dx },
        2 => .{ .x = -dx, .y = -dy },
        3 => .{ .x = dy, .y = -dx },
    };
}

// ---------------------------------------------------------------------------
// the fixed light-space shadow depth map (module statics, outside c.mem)
// ---------------------------------------------------------------------------

var map_depth: [N * N]i32 = [_]i32{FAR_DEPTH} ** (N * N);
var map_id: [N * N]u16 = [_]u16{0} ** (N * N);
var axis_q: [3]i32 = .{ 0, 0, 65536 };
var u_q: [3]i32 = .{ 65536, 0, 0 };
var v_q: [3]i32 = .{ 0, 65536, 0 };
var map_cu_q: i64 = 0;
var map_cv_q: i64 = 0;
/// E2: the map window is fitted to the casters when `shadow_casters` is on;
/// the E1 path keeps the exact fixed 16-world window (pixels unchanged).
var map_half_q: i64 = WORLD_Q;
var map_scale_q: i64 = SCALE_Q;
var map_on: bool = false;
pub var map_casters: u32 = 0;
pub var map_texels: u32 = 0;

const Pending = struct {
    c_q: [3]i32,
    rad_q: i32,
    id: u32,
};
var pending: [2048]Pending = undefined;
var n_pending: usize = 0;

/// E2 extra casters (world-space label glyph blocks), queued by the runner /
/// wasm host from the engine's text pass. Q24.8 cells; outside c.mem.
const Extra = struct { c_q: [3]i32, rad_q: i32 };
var extras: [2048]Extra = undefined;
var n_extras: usize = 0;

pub fn beginExtras() void {
    n_extras = 0;
}

pub fn addExtraCasterQ(cx: i32, cy: i32, cz: i32, r: i32) void {
    if (n_extras >= extras.len) return;
    if (r <= 0) return;
    extras[n_extras] = .{ .c_q = .{ cx, cy, cz }, .rad_q = r };
    n_extras += 1;
}

/// The caster cap in Q16.16 world units: 4 (E1 default) or 32 (E2 opt-in).
pub fn casterCapQ16For(all: bool) i32 {
    return if (all) ALL_CASTER_CAP_Q16 else OLD_CASTER_CAP_Q16;
}

pub fn casterCapQ16() i32 {
    return casterCapQ16For(allCastersActive());
}

/// The disc footprint in whole texels: rad_q16 * scale_q16 >> 32.
pub fn footprintTexelsQ16(rad_q16: i32, scale_q16: i32) i32 {
    if (rad_q16 <= 0 or scale_q16 <= 0) return 0;
    return @intCast((@as(i64, rad_q16) * @as(i64, scale_q16)) >> 32);
}

/// Exact Q24.8 AABB bound of a vertex stream (3 cells per vertex). The
/// extents are integer-exact; the radius is the f32 length of the box
/// half-diagonal (the same sphere bound the map rasterises).
pub const MeshBoundQ24 = struct {
    cx: i32,
    cy: i32,
    cz: i32,
    hx: i32,
    hy: i32,
    hz: i32,
};

pub fn meshBoundQ24(verts: []const i32) ?MeshBoundQ24 {
    if (verts.len < 9 or verts.len % 3 != 0) return null;
    var minx: i64 = std.math.maxInt(i64);
    var miny: i64 = std.math.maxInt(i64);
    var minz: i64 = std.math.maxInt(i64);
    var maxx: i64 = std.math.minInt(i64);
    var maxy: i64 = std.math.minInt(i64);
    var maxz: i64 = std.math.minInt(i64);
    var i: usize = 0;
    while (i + 2 < verts.len) : (i += 3) {
        const x: i64 = verts[i];
        const y: i64 = verts[i + 1];
        const z: i64 = verts[i + 2];
        minx = @min(minx, x);
        miny = @min(miny, y);
        minz = @min(minz, z);
        maxx = @max(maxx, x);
        maxy = @max(maxy, y);
        maxz = @max(maxz, z);
    }
    if (maxx <= minx or maxy <= miny or maxz <= minz) return null;
    return .{
        .cx = @intCast(@divTrunc(minx + maxx, 2)),
        .cy = @intCast(@divTrunc(miny + maxy, 2)),
        .cz = @intCast(@divTrunc(minz + maxz, 2)),
        .hx = @intCast(@divTrunc(maxx - minx, 2)),
        .hy = @intCast(@divTrunc(maxy - miny, 2)),
        .hz = @intCast(@divTrunc(maxz - minz, 2)),
    };
}

pub fn meshRadiusQ24(b: MeshBoundQ24) f32 {
    const hx: f32 = @as(f32, @floatFromInt(b.hx)) / 256.0;
    const hy: f32 = @as(f32, @floatFromInt(b.hy)) / 256.0;
    const hz: f32 = @as(f32, @floatFromInt(b.hz)) / 256.0;
    return @sqrt(hx * hx + hy * hy + hz * hz);
}

inline fn q24ToQ16(v: i32) i32 {
    const q: i64 = @as(i64, v) * 256;
    if (q > 0x7FFFFFF0) return 0x7FFFFFF0;
    if (q < -0x7FFFFFF0) return -0x7FFFFFF0;
    return @intCast(q);
}

/// Start a frame's map: normalise the light, build the fixed basis, clear.
pub fn clear(light_dir: [3]f32) void {
    @setFloatMode(.strict);
    const lx = light_dir[0];
    const ly = light_dir[1];
    const lz = light_dir[2];
    const ll = @sqrt(lx * lx + ly * ly + lz * lz);
    const inv = if (ll > 1e-9) 1.0 / ll else 1.0;
    // axis points INTO the scene (-light_dir); smaller depth = closer to light
    const ax = -lx * inv;
    const ay = -ly * inv;
    const az = -lz * inv;
    // orthonormal u/v basis: pick the helper least parallel to axis
    var hx: f32 = 0.0;
    var hy: f32 = 1.0;
    var hz: f32 = 0.0;
    if (@abs(ay) > 0.9) {
        hx = 1.0;
        hy = 0.0;
        hz = 0.0;
    }
    // u = normalise(cross(axis, h))
    var ux = ay * hz - az * hy;
    var uy = az * hx - ax * hz;
    var uz = ax * hy - ay * hx;
    const ul = @sqrt(ux * ux + uy * uy + uz * uz);
    const uinv = if (ul > 1e-9) 1.0 / ul else 1.0;
    ux *= uinv;
    uy *= uinv;
    uz *= uinv;
    // v = cross(axis, u)
    const vx = ay * uz - az * uy;
    const vy = az * ux - ax * uz;
    const vz = ax * uy - ay * ux;
    axis_q = .{ toQ16(ax), toQ16(ay), toQ16(az) };
    u_q = .{ toQ16(ux), toQ16(uy), toQ16(uz) };
    v_q = .{ toQ16(vx), toQ16(vy), toQ16(vz) };
    map_cu_q = 0;
    map_cv_q = 0;
    map_half_q = WORLD_Q;
    map_scale_q = SCALE_Q;
    map_on = false;
    map_casters = 0;
    map_texels = 0;
    n_pending = 0;
}

/// Queue one caster bound sphere. `id` is the prim row index (the receiver
/// skips its own id in the lookup). Huge rows (receivers/planes, r > the
/// active cap) and glow rows are refused. The map window is fitted in
/// finish(). The E1 default cap is 4 world units; `shadow_casters` raises it
/// to 32 (anything past 32 is a receiver/plane and stays out).
pub fn addCaster(cx: f32, cy: f32, cz: f32, r: f32, id: u32) bool {
    @setFloatMode(.strict);
    if (!(r > 0.0)) return false;
    const cap: f32 = if (allCastersActive()) 32.0 else 4.0;
    if (r > cap) return false;
    if (sabotage_caster_cap and r > 4.0) {
        landed_caster_cap = true;
        return false;
    }
    const rad_q: i32 = toQ16(r);
    if (rad_q <= 0) return false;
    if (n_pending >= pending.len) return false;
    pending[n_pending] = .{
        .c_q = .{ toQ16(cx), toQ16(cy), toQ16(cz) },
        .rad_q = rad_q,
        .id = id,
    };
    n_pending += 1;
    map_casters += 1;
    return true;
}

/// Queue a caster whose centre/radius are already Q24.8 (the engine's world
/// label glyph blocks). Same cap and sabotage laws as addCaster.
pub fn addCasterQ(cx: i32, cy: i32, cz: i32, r: i32) bool {
    if (r <= 0) return false;
    const rad_q = q24ToQ16(r);
    if (rad_q <= 0 or rad_q > casterCapQ16()) return false;
    if (sabotage_caster_cap and rad_q > OLD_CASTER_CAP_Q16) {
        landed_caster_cap = true;
        return false;
    }
    if (n_pending >= pending.len) return false;
    pending[n_pending] = .{
        .c_q = .{ q24ToQ16(cx), q24ToQ16(cy), q24ToQ16(cz) },
        .rad_q = rad_q,
        .id = 0xFFFF,
    };
    n_pending += 1;
    map_casters += 1;
    return true;
}

/// Append the queued world-label casters to the pending list. Called by
/// present.pcssPrepare after clear(); only the E2 opt-in path admits them.
pub fn addExtras() void {
    if (!allCastersActive()) return;
    var i: usize = 0;
    while (i < n_extras) : (i += 1) {
        const e = extras[i];
        _ = addCasterQ(e.c_q[0], e.c_q[1], e.c_q[2], e.rad_q);
    }
}

/// Fit the map window to the queued casters (fixed 16 texels/world scale,
/// 16-world side; window centred on the caster bounding box) and rasterise
/// every caster's disc. Returns true iff at least one caster was drawn.
pub fn finish() bool {
    @setFloatMode(.strict);
    if (n_pending == 0) return false;
    var min_u: i64 = std.math.maxInt(i64);
    var max_u: i64 = std.math.minInt(i64);
    var min_v: i64 = std.math.maxInt(i64);
    var max_v: i64 = std.math.minInt(i64);
    var pi: usize = 0;
    while (pi < n_pending) : (pi += 1) {
        const p = &pending[pi];
        const u_c: i64 = dot3(p.c_q, u_q) >> 16;
        const v_c: i64 = dot3(p.c_q, v_q) >> 16;
        const rr: i64 = p.rad_q;
        min_u = @min(min_u, u_c - rr);
        max_u = @max(max_u, u_c + rr);
        min_v = @min(min_v, v_c - rr);
        max_v = @max(max_v, v_c + rr);
    }
    map_cu_q = @divFloor(min_u + max_u, 2);
    map_cv_q = @divFloor(min_v + max_v, 2);
    if (allCastersActive()) {
        const span_u = max_u - min_u;
        const span_v = max_v - min_v;
        const span = @max(span_u, span_v);
        if (span > 0) {
            // one world unit of padding, at least one texel per world unit
            const want = @divTrunc(@as(i64, N) * 65536 * 65536, span + 65536);
            map_scale_q = @min(@as(i64, SCALE_Q), @max(@as(i64, 65536), want));
            map_half_q = @divTrunc(@as(i64, N) * 65536 * 65536, 2 * map_scale_q);
        }
    }
    @memset(map_depth[0..], FAR_DEPTH);
    @memset(map_id[0..], 0);
    map_on = false;
    map_texels = 0;
    pi = 0;
    while (pi < n_pending) : (pi += 1) {
        const p = &pending[pi];
        const u_c: i64 = (dot3(p.c_q, u_q) >> 16) - map_cu_q;
        const v_c: i64 = (dot3(p.c_q, v_q) >> 16) - map_cv_q;
        const d_c: i64 = dot3(p.c_q, axis_q) >> 16;
        const rad_q: i64 = p.rad_q;
        // texel coordinate (0..N) is ((u_rel + half_world) * scale)
        const tx_c: i64 = ((u_c + map_half_q) * map_scale_q) >> 16;
        const ty_c: i64 = ((v_c + map_half_q) * map_scale_q) >> 16;
        const rad_tex: i64 = (rad_q * map_scale_q) >> 16;
        const x0: i32 = @intCast(@max(@as(i64, 0), (tx_c - rad_tex) >> 16));
        const y0: i32 = @intCast(@max(@as(i64, 0), (ty_c - rad_tex) >> 16));
        const x1: i32 = @intCast(@min(@as(i64, N - 1), (tx_c + rad_tex + 65535) >> 16));
        const y1: i32 = @intCast(@min(@as(i64, N - 1), (ty_c + rad_tex + 65535) >> 16));
        if (x0 > x1 or y0 > y1) continue;
        const cd: i64 = d_c - (rad_q >> 1);
        const r2: i64 = rad_q * rad_q;
        const tag: u16 = @intCast(@min(p.id + 1, 65535));
        const step_q: i64 = @divTrunc(@as(i64, 65536) * 65536, map_scale_q);
        var yy: i32 = y0;
        while (yy <= y1) : (yy += 1) {
            // texel centre relative world coordinate: -half + (2*i+1)/2 * step
            const wv: i64 = -map_half_q + @divTrunc(@as(i64, 2 * yy + 1) * step_q, 2);
            const dv: i64 = wv - v_c;
            var xx: i32 = x0;
            while (xx <= x1) : (xx += 1) {
                const wu: i64 = -map_half_q + @divTrunc(@as(i64, 2 * xx + 1) * step_q, 2);
                const du: i64 = wu - u_c;
                if (du * du + dv * dv > r2) continue;
                const idx: usize = @as(usize, @intCast(yy)) * N + @as(usize, @intCast(xx));
                if (cd < map_depth[idx]) {
                    map_depth[idx] = @intCast(@max(@min(cd, @as(i64, FAR_DEPTH - 1)), -@as(i64, FAR_DEPTH - 1)));
                    map_id[idx] = tag;
                    map_texels += 1;
                }
            }
        }
        map_on = true;
    }
    return map_on;
}

/// Sample the map at integer texel (sx,sy); returns depth or null = lit
/// (outside map, empty, or the receiver's own id).
inline fn sample(center_x: i32, center_y: i32, ox: i32, oy: i32, skip_tag: u16, pd: i64) ?i64 {
    const sx = center_x + ox;
    const sy = center_y + oy;
    if (sx < 0 or sy < 0 or sx >= @as(i32, @intCast(N)) or sy >= @as(i32, @intCast(N))) return null;
    const idx: usize = @as(usize, @intCast(sy)) * N + @as(usize, @intCast(sx));
    const tag = map_id[idx];
    if (tag == 0 or tag == skip_tag) return null;
    const d = map_depth[idx];
    if (d == FAR_DEPTH) return null;
    // note: pd unused here (blocker check is done by the caller)
    _ = pd;
    return d;
}

/// PCSS visibility at a camera-relative receiver point. `alpha_raw` is the
/// cart light radius in Q24.8 radians; `px,py` are screen pixel coords used
/// only for the deterministic seed rotation. Returns 1.0 (lit) when the map
/// is inactive, the point is outside the map, or the radius is <= 0 (hard
/// centre compare); otherwise a multiple of 1/16.
pub fn lookup(px: f32, py: f32, pz: f32, skip_id: u32, alpha_raw: i32, sx: u32, sy: u32) f32 {
    @setFloatMode(.strict);
    if (!map_on) return 1.0;
    const alpha_q: i64 = @as(i64, alpha_raw) * 256; // Q24.8 -> Q16.16 radians
    if (alpha_q <= 0) return 1.0;
    const p_q = [3]i32{ toQ16(px), toQ16(py), toQ16(pz) };
    const u_p: i64 = (dot3(p_q, u_q) >> 16) - map_cu_q;
    const v_p: i64 = (dot3(p_q, v_q) >> 16) - map_cv_q;
    const d_p: i64 = dot3(p_q, axis_q) >> 16;
    const tx_p: i64 = ((u_p + map_half_q) * map_scale_q) >> 16;
    const ty_p: i64 = ((v_p + map_half_q) * map_scale_q) >> 16;
    const cx: i32 = @intCast(tx_p >> 16);
    const cy: i32 = @intCast(ty_p >> 16);
    if (cx < 0 or cy < 0 or cx >= @as(i32, @intCast(N)) or cy >= @as(i32, @intCast(N))) return 1.0;
    const pd: i64 = d_p - BIAS_Q;
    const skip_tag: u16 = if (skip_id + 1 >= 65535) 65535 else @intCast(skip_id + 1);
    const rot = patternRot(sx, sy);
    lookups +%= 1;

    if (sabotage_blocker_center) landed_blocker_center = true;

    // ---- blocker search: 16 taps inside search_tex ----
    // search radius = clamp(alpha_rad * 32, 1, 12) texels (Q16.16)
    var search_q: i64 = (@as(i64, alpha_raw) * 32 * 65536) >> 8; // raw/256*32*65536
    if (search_q < 65536) search_q = 65536;
    if (search_q > MAX_SEARCH_Q) search_q = MAX_SEARCH_Q;

    var sum: i64 = 0;
    var count: i64 = 0;
    if (sabotage_blocker_center) {
        // tooth: break the blocker search to the centre texel only
        if (sample(cx, cy, 0, 0, skip_tag, pd)) |d| {
            if (d < pd) {
                sum = d;
                count = 1;
            }
        }
    } else {
        var i: u32 = 0;
        while (i < BLOCKER_TAPS) : (i += 1) {
            const ro = rotateOffset(PATTERN[i][0], PATTERN[i][1], rot);
            const ox64: i64 = (@as(i64, ro.x) * search_q) >> 8;
            const oy64: i64 = (@as(i64, ro.y) * search_q) >> 8;
            const ox = roundQ16(ox64);
            const oy = roundQ16(oy64);
            if (sample(cx, cy, ox, oy, skip_tag, pd)) |d| {
                if (d < pd) {
                    sum += d;
                    count += 1;
                }
            }
        }
    }
    if (count == 0) return 1.0;
    const bd: i64 = @divFloor(sum, count);
    const dist: i64 = pd - bd;
    if (dist <= 0) return 1.0;

    // ---- penumbra estimate from blocker distance ----
    var pen_q: i64 = (dist * alpha_q) >> 12; // Q16.16 texels
    if (pen_q < 0) pen_q = 0;
    if (pen_q > MAX_FILTER_Q) pen_q = MAX_FILTER_Q;
    if (sabotage_penumbra) {
        // tooth: force the penumbra estimate to a constant 4-texel radius
        pen_q = 4 * 65536;
        landed_penumbra = true;
    }

    // ---- filtered compare: 16 taps inside pen_tex ----
    var lit: i64 = 0;
    var j: u32 = 0;
    while (j < FILTER_TAPS) : (j += 1) {
        const ro = rotateOffset(PATTERN[j][0], PATTERN[j][1], rot);
        const ox64: i64 = (@as(i64, ro.x) * pen_q) >> 8;
        const oy64: i64 = (@as(i64, ro.y) * pen_q) >> 8;
        const ox = roundQ16(ox64);
        const oy = roundQ16(oy64);
        if (sample(cx, cy, ox, oy, skip_tag, pd)) |d| {
            if (pd <= d) lit += 1;
        } else {
            lit += 1;
        }
    }
    return @as(f32, @floatFromInt(lit)) * (1.0 / 16.0);
}

// ---------------------------------------------------------------------------
// Slice E2 unit pins (exact numbers)
// ---------------------------------------------------------------------------

test "E2 mesh bound: exact Q24.8 AABB from the mesh's own vertices" {
    // A rectangular slab: x +/-4.0, y +/-1.5, z +/-0.75 (Q24.8 cells).
    const v = [_]i32{
        -4 * 256, -3 * 128, -3 * 64,
        4 * 256,  -3 * 128, -3 * 64,
        4 * 256,  3 * 128,  -3 * 64,
        -4 * 256, 3 * 128,  -3 * 64,
        -4 * 256, -3 * 128, 3 * 64,
        4 * 256,  -3 * 128, 3 * 64,
        4 * 256,  3 * 128,  3 * 64,
        -4 * 256, 3 * 128,  3 * 64,
    };
    const b = meshBoundQ24(&v).?;
    try std.testing.expectEqual(@as(i32, 0), b.cx);
    try std.testing.expectEqual(@as(i32, 0), b.cy);
    try std.testing.expectEqual(@as(i32, 0), b.cz);
    try std.testing.expectEqual(@as(i32, 4 * 256), b.hx);
    try std.testing.expectEqual(@as(i32, 3 * 128), b.hy);
    try std.testing.expectEqual(@as(i32, 3 * 64), b.hz);
    try std.testing.expectApproxEqAbs(@as(f32, 4.337338), meshRadiusQ24(b), 0.00001);
}

test "E2 caster footprint: 4-unit default cap, 32-unit opt-in cap, exact texels" {
    try std.testing.expectEqual(@as(i32, 4 * 65536), casterCapQ16For(false));
    try std.testing.expectEqual(@as(i32, 32 * 65536), casterCapQ16For(true));
    // 5 world units at 16 texels/world = 80 texels; 32 units = 512 texels.
    try std.testing.expectEqual(@as(i32, 80), footprintTexelsQ16(5 * 65536, 16 * 65536));
    try std.testing.expectEqual(@as(i32, 512), footprintTexelsQ16(32 * 65536, 16 * 65536));
    // the dynamic-fit scale for a 20-world span is 12 texels/world (floor).
    try std.testing.expectEqual(@as(i32, 12), footprintTexelsQ16(1 * 65536, 12 * 65536));
}
