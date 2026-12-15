//! A1 — the 3D collision world.
//!
//! This module is a self-contained collision world with three collider kinds
//! (oriented box, sphere, capsule), a uniform 4-unit XZ grid broadphase and
//! two exact queries (`overlapSphere` and `rayCast`). It is ADDITIVE: every
//! byte of state lives in module statics OUTSIDE `c.mem`, so no state hash,
//! snapshot or legacy cart can see it. Nothing in `engine.frame()` calls it.
//!
//! FLOAT POLICY: f32 everywhere under `@setFloatMode(.strict)` (Zig's default
//! IEEE mode), no allocation, no hashed memory. The quadratic solver is the
//! stable Kahan pairing proved by the R10 probe:
//!
//!     q = -(h + copysign(sqrt(disc), h));  roots q/A and C/q
//!
//! DETERMINISM: every query visits candidate ids in ascending order (a 64-word
//! candidate bitset iterated with `@ctz`), and the ray cast's tie-break keeps
//! the lowest id on equal t. The output bytes are reproducible.
//!
//! CAPACITY / OVERFLOW: the world holds at most `MAX_COLLIDERS` = 4096
//! colliders. The call that would add number 4097 returns `error.WorldFull`
//! and latches `last_status = .full` (and `overflow_events`); the collider is
//! NOT added. There is no silent drop.

const std = @import("std");
const rotor = @import("rotor.zig");

pub const MAX_COLLIDERS: u32 = 4096;

/// Uniform broadphase grid: 4 world units a cell, 128x128 cells over
/// [-256, 256) in X and Z (the render blob grid's own 4-unit XZ layout).
/// A collider that crosses the grid edge or spans more than 4x4 cells goes to
/// the always-tested `large_ids` list, so the broadphase is a conservative
/// superset of the exact answer and never loses a collider.
pub const CELL_SIZE: f32 = 4.0;
pub const GRID_DIM: u32 = 128;
const GRID_MIN: f32 = -256.0;
const GRID_MAX: f32 = 256.0;
const GRID_BIAS: i32 = 64;
const GRID_MAX_SPAN: u32 = 4;
const GRID_CELLS: u32 = GRID_DIM * GRID_DIM;
const GRID_REFS_CAP: u32 = MAX_COLLIDERS * GRID_MAX_SPAN * GRID_MAX_SPAN;
const BROAD_EPS: f32 = 1e-3;

const INF: f32 = std.math.inf(f32);

pub const Vec3 = struct {
    x: f32,
    y: f32,
    z: f32,
};

pub inline fn vec3(x: f32, y: f32, z: f32) Vec3 {
    return .{ .x = x, .y = y, .z = z };
}

fn zero3() Vec3 {
    return .{ .x = 0.0, .y = 0.0, .z = 0.0 };
}

fn add3(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
}

fn sub3(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
}

fn mul3(a: Vec3, s: f32) Vec3 {
    return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
}

fn dot3(a: Vec3, b: Vec3) f32 {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

fn unit3(v: Vec3) Vec3 {
    @setFloatMode(.strict);
    const l2 = dot3(v, v);
    if (l2 == 0.0) return zero3();
    const inv = 1.0 / @sqrt(l2);
    return mul3(v, inv);
}

pub const Kind = enum(u8) {
    box = 0,
    sphere = 1,
    capsule = 2,
};

/// One collider. All three kinds share the record. For a box `rotor` is the
/// rotor32 (s, xy, yz, zx), `inv_rotor` its inverse, and `m3`/`mt3` are the
/// cached row-major rotation and its transpose built at add time. The AABB
/// is stored beside every collider and is what the grid is built from.
pub const Collider = struct {
    kind: Kind,
    center: Vec3,
    half: Vec3,
    radius: f32,
    a: Vec3,
    b: Vec3,
    rotor: rotor.Rotor,
    inv_rotor: rotor.Rotor,
    m3: [9]f32,
    mt3: [9]f32,
    aabb_min: Vec3,
    aabb_max: Vec3,
};

pub const Status = enum {
    ok,
    full,
    bad,
};

pub const AddError = error{WorldFull};

pub const QueryError = error{OutTooSmall};

var colliders: [MAX_COLLIDERS]Collider = undefined;
var n_colliders: u32 = 0;

/// The loud overflow status a caller can read after an add/reset.
pub var last_status: Status = .ok;
/// Number of refused adds since the last reset (never a silent drop).
pub var overflow_events: u32 = 0;

/// A2: cart-visible capacity override. The runner may SHRINK the world for a
/// small-capacity test (1..=MAX_COLLIDERS); it can never grow past the fixed
/// array. reset() keeps this value, engine.init sets it back to 4096.
var cap_limit: u32 = MAX_COLLIDERS;

pub fn setCapForRun(n: u32) u32 {
    cap_limit = if (n == 0) 1 else if (n > MAX_COLLIDERS) MAX_COLLIDERS else n;
    return cap_limit;
}

pub fn capacity() u32 {
    return cap_limit;
}

/// A2 cart-query state, all OUTSIDE c.mem (no hash/snapshot sees it).
pub const CART_MISS_F32: f32 = -1.0;
pub const CART_ID_NONE: f32 = -1.0;
pub var cart_overlap_ids: [MAX_COLLIDERS]u32 = undefined;
pub var cart_overlap_n: u32 = 0;
pub var cart_last_ray_valid: bool = false;
pub var cart_last_ray: RayHit = .{ .t = 0.0, .id = 0, .point = .{ .x = 0, .y = 0, .z = 0 }, .normal = .{ .x = 0, .y = 0, .z = 0 } };
pub var bad_events: u32 = 0;

/// A2 sabotage switches for the gate's corruption probes (runner flags).
pub var corrupt_ray_normal: bool = false;
pub var corrupt_overlap_order: bool = false;
pub var sabotage_normal_landed: bool = false;
pub var sabotage_order_landed: bool = false;

// ---- broadphase statics (outside c.mem) -----------------------------------
var grid_dirty: bool = true;
var grid_counts: [GRID_CELLS]u32 = undefined;
var grid_offsets: [GRID_CELLS + 1]u32 = undefined;
var grid_items: [GRID_REFS_CAP]u32 = undefined;
var large_ids: [MAX_COLLIDERS]u32 = undefined;
var large_n: u32 = 0;
var cand_bits: [MAX_COLLIDERS / 64]u64 = [_]u64{0} ** (MAX_COLLIDERS / 64);

pub fn reset() void {
    @setFloatMode(.strict);
    n_colliders = 0;
    large_n = 0;
    grid_dirty = true;
    last_status = .ok;
    overflow_events = 0;
    bad_events = 0;
    cart_overlap_n = 0;
    cart_last_ray_valid = false;
    sabotage_normal_landed = false;
    sabotage_order_landed = false;
    n_bodies = 0;
    body_gravity = zero3();
    sabotage_restitution_landed = false;
    sabotage_sweep_landed = false;
}

pub fn count() u32 {
    return n_colliders;
}

pub fn countKind(kind: Kind) u32 {
    var k: u32 = 0;
    var i: u32 = 0;
    while (i < n_colliders) : (i += 1) {
        if (colliders[i].kind == kind) k += 1;
    }
    return k;
}

/// Read-only view of one collider (a copy; writers are reset and add only).
pub fn get(id: u32) ?Collider {
    if (id >= n_colliders) return null;
    return colliders[id];
}

fn transpose3(m: [9]f32) [9]f32 {
    return .{
        m[0], m[3], m[6],
        m[1], m[4], m[7],
        m[2], m[5], m[8],
    };
}

pub fn addBox(center: Vec3, half: Vec3, r: rotor.Rotor) AddError!u32 {
    @setFloatMode(.strict);
    if (n_colliders >= cap_limit) {
        last_status = .full;
        overflow_events += 1;
        return error.WorldFull;
    }
    const q = rotor.normalize(r);
    const inv = rotor.Rotor{ q[0], -q[1], -q[2], -q[3] };
    const m3 = rotor.toM3(q);
    const mt3 = transpose3(m3);
    const ex = @abs(m3[0]) * half.x + @abs(m3[1]) * half.y + @abs(m3[2]) * half.z;
    const ey = @abs(m3[3]) * half.x + @abs(m3[4]) * half.y + @abs(m3[5]) * half.z;
    const ez = @abs(m3[6]) * half.x + @abs(m3[7]) * half.y + @abs(m3[8]) * half.z;
    const id = n_colliders;
    colliders[id] = .{
        .kind = .box,
        .center = center,
        .half = half,
        .radius = 0.0,
        .a = zero3(),
        .b = zero3(),
        .rotor = q,
        .inv_rotor = inv,
        .m3 = m3,
        .mt3 = mt3,
        .aabb_min = .{ .x = center.x - ex, .y = center.y - ey, .z = center.z - ez },
        .aabb_max = .{ .x = center.x + ex, .y = center.y + ey, .z = center.z + ez },
    };
    n_colliders += 1;
    grid_dirty = true;
    last_status = .ok;
    return id;
}

pub fn addSphere(center: Vec3, radius: f32) AddError!u32 {
    @setFloatMode(.strict);
    if (n_colliders >= cap_limit) {
        last_status = .full;
        overflow_events += 1;
        return error.WorldFull;
    }
    const id = n_colliders;
    colliders[id] = .{
        .kind = .sphere,
        .center = center,
        .half = zero3(),
        .radius = radius,
        .a = zero3(),
        .b = zero3(),
        .rotor = rotor.IDENTITY,
        .inv_rotor = rotor.IDENTITY,
        .m3 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
        .mt3 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
        .aabb_min = .{ .x = center.x - radius, .y = center.y - radius, .z = center.z - radius },
        .aabb_max = .{ .x = center.x + radius, .y = center.y + radius, .z = center.z + radius },
    };
    n_colliders += 1;
    grid_dirty = true;
    last_status = .ok;
    return id;
}

pub fn addCapsule(a: Vec3, b: Vec3, radius: f32) AddError!u32 {
    @setFloatMode(.strict);
    if (n_colliders >= cap_limit) {
        last_status = .full;
        overflow_events += 1;
        return error.WorldFull;
    }
    const id = n_colliders;
    colliders[id] = .{
        .kind = .capsule,
        .center = zero3(),
        .half = zero3(),
        .radius = radius,
        .a = a,
        .b = b,
        .rotor = rotor.IDENTITY,
        .inv_rotor = rotor.IDENTITY,
        .m3 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
        .mt3 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
        .aabb_min = .{
            .x = @min(a.x, b.x) - radius,
            .y = @min(a.y, b.y) - radius,
            .z = @min(a.z, b.z) - radius,
        },
        .aabb_max = .{
            .x = @max(a.x, b.x) + radius,
            .y = @max(a.y, b.y) + radius,
            .z = @max(a.z, b.z) + radius,
        },
    };
    n_colliders += 1;
    grid_dirty = true;
    last_status = .ok;
    return id;
}

// ---------------------------- broadphase -----------------------------------

const CellRange = struct {
    x0: u32,
    x1: u32,
    z0: u32,
    z1: u32,
};

fn cellCoord(v: f32) i32 {
    return @intFromFloat(@floor(v / CELL_SIZE));
}

/// The grid cell range of a collider, or null when it belongs in the
/// always-tested large list (outside the grid or spanning more than 4 cells
/// in either X or Z).
fn colliderCells(c: *const Collider) ?CellRange {
    @setFloatMode(.strict);
    if (c.aabb_min.x < GRID_MIN or c.aabb_max.x >= GRID_MAX or
        c.aabb_min.z < GRID_MIN or c.aabb_max.z >= GRID_MAX) return null;
    const gx0: i32 = cellCoord(c.aabb_min.x) + GRID_BIAS;
    const gx1: i32 = cellCoord(c.aabb_max.x) + GRID_BIAS;
    const gz0: i32 = cellCoord(c.aabb_min.z) + GRID_BIAS;
    const gz1: i32 = cellCoord(c.aabb_max.z) + GRID_BIAS;
    if (gx0 < 0 or gx1 < 0 or gx0 >= @as(i32, GRID_DIM) or gx1 >= @as(i32, GRID_DIM)) return null;
    if (gz0 < 0 or gz1 < 0 or gz0 >= @as(i32, GRID_DIM) or gz1 >= @as(i32, GRID_DIM)) return null;
    const sx: u32 = @intCast(gx1 - gx0 + 1);
    const sz: u32 = @intCast(gz1 - gz0 + 1);
    if (sx > GRID_MAX_SPAN or sz > GRID_MAX_SPAN) return null;
    return .{
        .x0 = @intCast(gx0),
        .x1 = @intCast(gx1),
        .z0 = @intCast(gz0),
        .z1 = @intCast(gz1),
    };
}

fn ensureGrid() void {
    @setFloatMode(.strict);
    if (!grid_dirty) return;
    @memset(grid_counts[0..], 0);
    large_n = 0;
    var id: u32 = 0;
    while (id < n_colliders) : (id += 1) {
        if (colliderCells(&colliders[id])) |r| {
            var z: u32 = r.z0;
            while (z <= r.z1) : (z += 1) {
                var x: u32 = r.x0;
                while (x <= r.x1) : (x += 1) {
                    grid_counts[z * GRID_DIM + x] += 1;
                }
            }
        } else {
            large_ids[large_n] = id;
            large_n += 1;
        }
    }
    var total: u32 = 0;
    var cell: u32 = 0;
    while (cell < GRID_CELLS) : (cell += 1) {
        grid_offsets[cell] = total;
        total += grid_counts[cell];
        grid_counts[cell] = grid_offsets[cell];
    }
    grid_offsets[GRID_CELLS] = total;
    // ids ascend in the fill pass, so every cell list is in ascending id order
    id = 0;
    while (id < n_colliders) : (id += 1) {
        if (colliderCells(&colliders[id])) |r| {
            var z: u32 = r.z0;
            while (z <= r.z1) : (z += 1) {
                var x: u32 = r.x0;
                while (x <= r.x1) : (x += 1) {
                    const ci = z * GRID_DIM + x;
                    const at = grid_counts[ci];
                    grid_items[at] = id;
                    grid_counts[ci] = at + 1;
                }
            }
        }
    }
    grid_dirty = false;
}

fn clearCandidates() void {
    @memset(cand_bits[0..], 0);
}

inline fn markCandidate(id: u32) void {
    cand_bits[id >> 6] |= @as(u64, 1) << @intCast(id & 63);
}

/// Mark every collider whose grid cells (or large entry) can touch the
/// supplied world AABB. Conservative: the query box is expanded by BROAD_EPS
/// so a boundary touch is never lost to rounding.
fn gatherAabb(min: Vec3, max: Vec3) void {
    @setFloatMode(.strict);
    clearCandidates();
    ensureGrid();
    var i: u32 = 0;
    while (i < large_n) : (i += 1) markCandidate(large_ids[i]);

    const qminx = min.x - BROAD_EPS;
    const qmaxx = max.x + BROAD_EPS;
    const qminz = min.z - BROAD_EPS;
    const qmaxz = max.z + BROAD_EPS;
    if (qmaxx < GRID_MIN or qminx >= GRID_MAX or qmaxz < GRID_MIN or qminz >= GRID_MAX) return;

    const cminx = if (qminx < GRID_MIN) GRID_MIN else qminx;
    const cmaxx = if (qmaxx >= GRID_MAX) GRID_MAX - 1e-3 else qmaxx;
    const cminz = if (qminz < GRID_MIN) GRID_MIN else qminz;
    const cmaxz = if (qmaxz >= GRID_MAX) GRID_MAX - 1e-3 else qmaxz;
    const gx0: i32 = cellCoord(cminx) + GRID_BIAS;
    const gx1: i32 = cellCoord(cmaxx) + GRID_BIAS;
    const gz0: i32 = cellCoord(cminz) + GRID_BIAS;
    const gz1: i32 = cellCoord(cmaxz) + GRID_BIAS;
    const x0: u32 = @intCast(@max(@as(i32, 0), @min(@as(i32, @intCast(GRID_DIM - 1)), gx0)));
    const x1: u32 = @intCast(@max(@as(i32, 0), @min(@as(i32, @intCast(GRID_DIM - 1)), gx1)));
    const z0: u32 = @intCast(@max(@as(i32, 0), @min(@as(i32, @intCast(GRID_DIM - 1)), gz0)));
    const z1: u32 = @intCast(@max(@as(i32, 0), @min(@as(i32, @intCast(GRID_DIM - 1)), gz1)));
    var z: u32 = z0;
    while (z <= z1) : (z += 1) {
        var x: u32 = x0;
        while (x <= x1) : (x += 1) {
            const ci = z * GRID_DIM + x;
            var k = grid_offsets[ci];
            const end = grid_offsets[ci + 1];
            while (k < end) : (k += 1) markCandidate(grid_items[k]);
        }
    }
}

/// Rebuild and report the broadphase counts (used by the probe and docs).
pub const GridStats = struct {
    cells: u32,
    refs: u32,
    large: u32,
};

pub fn gridStats() GridStats {
    ensureGrid();
    var occupied: u32 = 0;
    var refs: u32 = 0;
    var ci: u32 = 0;
    while (ci < GRID_CELLS) : (ci += 1) {
        const n = grid_offsets[ci + 1] - grid_offsets[ci];
        if (n != 0) {
            occupied += 1;
            refs += n;
        }
    }
    return .{ .cells = occupied, .refs = refs, .large = large_n };
}

// ----------------------------- exact tests ---------------------------------

const Interval = struct {
    lo: f32,
    hi: f32,
};

/// Solve A t^2 + 2 h t + C <= 0 with the stable Kahan pairing. Returns the
/// closed interval between the roots, or null when there is no real root.
fn quadInterval(A: f32, h: f32, C: f32) ?Interval {
    @setFloatMode(.strict);
    if (A == 0.0) {
        if (C <= 0.0) return .{ .lo = -INF, .hi = INF };
        return null;
    }
    const disc = h * h - A * C;
    if (disc < 0.0) return null;
    const s = @sqrt(disc);
    const q = -(h + std.math.copysign(s, h));
    if (q == 0.0) return .{ .lo = 0.0, .hi = 0.0 };
    const t1 = q / A;
    const t2 = C / q;
    return .{ .lo = @min(t1, t2), .hi = @max(t1, t2) };
}

fn sphereInterval(o: Vec3, d: Vec3, A: f32, center: Vec3, radius: f32) ?Interval {
    @setFloatMode(.strict);
    const oc = sub3(o, center);
    const h = dot3(oc, d);
    const C = dot3(oc, oc) - radius * radius;
    return quadInterval(A, h, C);
}

fn distSqPointSegment(p: Vec3, a: Vec3, b: Vec3) f32 {
    @setFloatMode(.strict);
    const ab = sub3(b, a);
    const len2 = dot3(ab, ab);
    var t: f32 = 0.0;
    if (len2 != 0.0) {
        t = dot3(sub3(p, a), ab) / len2;
        t = @max(@as(f32, 0.0), @min(@as(f32, 1.0), t));
    }
    const q = add3(a, mul3(ab, t));
    const dv = sub3(p, q);
    return dot3(dv, dv);
}

fn overlapOne(c: *const Collider, center: Vec3, radius: f32) bool {
    @setFloatMode(.strict);
    switch (c.kind) {
        .sphere => {
            const dv = sub3(center, c.center);
            const rr = radius + c.radius;
            return dot3(dv, dv) <= rr * rr;
        },
        .capsule => {
            const rr = radius + c.radius;
            return distSqPointSegment(center, c.a, c.b) <= rr * rr;
        },
        .box => {
            const rel = sub3(center, c.center);
            const lx = c.mt3[0] * rel.x + c.mt3[1] * rel.y + c.mt3[2] * rel.z;
            const ly = c.mt3[3] * rel.x + c.mt3[4] * rel.y + c.mt3[5] * rel.z;
            const lz = c.mt3[6] * rel.x + c.mt3[7] * rel.y + c.mt3[8] * rel.z;
            const dx = lx - @max(-c.half.x, @min(c.half.x, lx));
            const dy = ly - @max(-c.half.y, @min(c.half.y, ly));
            const dz = lz - @max(-c.half.z, @min(c.half.z, lz));
            return dx * dx + dy * dy + dz * dz <= radius * radius;
        },
    }
}

/// Every collider that touches the closed sphere, sorted by collider id.
/// `error.OutTooSmall` is loud (the output buffer is fixed and never drops a
/// hit silently).
pub fn overlapSphere(center: Vec3, radius: f32, out: []u32) QueryError!u32 {
    @setFloatMode(.strict);
    if (radius < 0.0) return 0;
    const qmin = vec3(center.x - radius, center.y - radius, center.z - radius);
    const qmax = vec3(center.x + radius, center.y + radius, center.z + radius);
    gatherAabb(qmin, qmax);
    var n: u32 = 0;
    var w: u32 = 0;
    while (w < cand_bits.len) : (w += 1) {
        var bits = cand_bits[w];
        while (bits != 0) {
            const b = @ctz(bits);
            bits &= bits - 1;
            const id = w * 64 + b;
            if (id < n_colliders and overlapOne(&colliders[id], center, radius)) {
                if (n >= out.len) return error.OutTooSmall;
                out[n] = id;
                n += 1;
            }
        }
    }
    return n;
}

pub const RayHit = struct {
    t: f32,
    id: u32,
    point: Vec3,
    normal: Vec3,
};

const LocalHit = struct { t: f32, normal: Vec3 };

fn rayBoxHit(c: *const Collider, origin: Vec3, dir: Vec3) ?LocalHit {
    @setFloatMode(.strict);
    const rel = sub3(origin, c.center);
    const lo = [3]f32{
        c.mt3[0] * rel.x + c.mt3[1] * rel.y + c.mt3[2] * rel.z,
        c.mt3[3] * rel.x + c.mt3[4] * rel.y + c.mt3[5] * rel.z,
        c.mt3[6] * rel.x + c.mt3[7] * rel.y + c.mt3[8] * rel.z,
    };
    const ld = [3]f32{
        c.mt3[0] * dir.x + c.mt3[1] * dir.y + c.mt3[2] * dir.z,
        c.mt3[3] * dir.x + c.mt3[4] * dir.y + c.mt3[5] * dir.z,
        c.mt3[6] * dir.x + c.mt3[7] * dir.y + c.mt3[8] * dir.z,
    };
    const hh = [3]f32{ c.half.x, c.half.y, c.half.z };

    // Origin inside (or on) the box: t = 0, normal toward the ray.
    if (@abs(lo[0]) <= hh[0] and @abs(lo[1]) <= hh[1] and @abs(lo[2]) <= hh[2]) {
        return .{ .t = 0.0, .normal = mul3(unit3(dir), -1.0) };
    }

    var tmin: f32 = -INF;
    var tmax: f32 = INF;
    var hit_axis: u32 = 0;
    var hit_sign: f32 = -1.0;
    var axis: u32 = 0;
    while (axis < 3) : (axis += 1) {
        const o = lo[axis];
        const d = ld[axis];
        const h = hh[axis];
        if (d == 0.0) {
            // Exact parallel to this slab: inside it or miss, no constraint.
            if (o < -h or o > h) return null;
        } else {
            var t1 = (-h - o) / d;
            var t2 = (h - o) / d;
            if (t1 > t2) {
                const tmp = t1;
                t1 = t2;
                t2 = tmp;
            }
            if (t1 > tmin) {
                tmin = t1;
                hit_axis = axis;
                hit_sign = if (d > 0.0) -1.0 else 1.0;
            }
            if (t2 < tmax) tmax = t2;
        }
        if (tmin > tmax) return null;
    }
    if (tmin < 0.0) return null;
    // local face normal is hit_sign * e_hit_axis; world = R * local = the
    // column hit_axis of the cached row-major rotation, scaled by hit_sign.
    const n = Vec3{
        .x = hit_sign * c.m3[hit_axis],
        .y = hit_sign * c.m3[3 + hit_axis],
        .z = hit_sign * c.m3[6 + hit_axis],
    };
    return .{ .t = tmin, .normal = n };
}

fn raySphereHit(c: *const Collider, origin: Vec3, dir: Vec3, A: f32) ?LocalHit {
    @setFloatMode(.strict);
    const oc = sub3(origin, c.center);
    const h = dot3(oc, dir);
    const C = dot3(oc, oc) - c.radius * c.radius;
    if (C <= 0.0) {
        return .{ .t = 0.0, .normal = mul3(unit3(dir), -1.0) };
    }
    const disc = h * h - A * C;
    if (disc < 0.0) return null;
    const s = @sqrt(disc);
    const q = -(h + std.math.copysign(s, h));
    if (q == 0.0) return null;
    const t1 = q / A;
    const t2 = C / q;
    const t = @min(t1, t2);
    if (t < 0.0) return null;
    const p = add3(origin, mul3(dir, t));
    return .{ .t = t, .normal = unit3(sub3(p, c.center)) };
}

fn clipInterval(iv: Interval, maxDist: f32) ?Interval {
    @setFloatMode(.strict);
    const lo = @max(iv.lo, 0.0);
    const hi = @min(iv.hi, maxDist);
    if (lo > hi) return null;
    return .{ .lo = lo, .hi = hi };
}

fn rayCapsuleHit(c: *const Collider, origin: Vec3, dir: Vec3, A: f32, maxDist: f32) ?LocalHit {
    @setFloatMode(.strict);
    const r2 = c.radius * c.radius;
    if (distSqPointSegment(origin, c.a, c.b) <= r2) {
        return .{ .t = 0.0, .normal = mul3(unit3(dir), -1.0) };
    }
    const ab = sub3(c.b, c.a);
    const len2 = dot3(ab, ab);
    if (len2 == 0.0) {
        if (sphereInterval(origin, dir, A, c.a, c.radius)) |iv| {
            if (clipInterval(iv, maxDist)) |cl| {
                const t = cl.lo;
                const p = add3(origin, mul3(dir, t));
                return .{ .t = t, .normal = unit3(sub3(p, c.a)) };
            }
        }
        return null;
    }

    var have = false;
    var best_t: f32 = INF;
    var best_normal: Vec3 = zero3();

    // 1. the cylinder side, clipped to the axial slab [0, 1]
    {
        const oa = sub3(origin, c.a);
        const s0 = dot3(oa, ab) / len2;
        const sd = dot3(dir, ab) / len2;
        const op = sub3(oa, mul3(ab, s0));
        const dp = sub3(dir, mul3(ab, sd));
        const Ap = dot3(dp, dp);
        const hp = dot3(op, dp);
        const Cp = dot3(op, op) - r2;
        if (quadInterval(Ap, hp, Cp)) |iv0| {
            var iv = iv0;
            if (sd == 0.0) {
                if (s0 < 0.0 or s0 > 1.0) {
                    iv.lo = 1.0;
                    iv.hi = -1.0;
                }
            } else {
                var ta = (0.0 - s0) / sd;
                var tb = (1.0 - s0) / sd;
                if (ta > tb) {
                    const tmp = ta;
                    ta = tb;
                    tb = tmp;
                }
                iv.lo = @max(iv.lo, ta);
                iv.hi = @min(iv.hi, tb);
            }
            if (iv.lo <= iv.hi) {
                if (clipInterval(iv, maxDist)) |cl| {
                    const t = cl.lo;
                    const p = add3(origin, mul3(dir, t));
                    const s = dot3(sub3(p, c.a), ab) / len2;
                    const radial = sub3(p, add3(c.a, mul3(ab, s)));
                    best_t = t;
                    best_normal = unit3(radial);
                    have = true;
                }
            }
        }
    }

    // 2. the two full end spheres (the cap union)
    const cap_centers = [2]Vec3{ c.a, c.b };
    for (cap_centers) |cc| {
        if (sphereInterval(origin, dir, A, cc, c.radius)) |iv| {
            if (clipInterval(iv, maxDist)) |cl| {
                const t = cl.lo;
                if (!have or t < best_t) {
                    const p = add3(origin, mul3(dir, t));
                    best_t = t;
                    best_normal = unit3(sub3(p, cc));
                    have = true;
                }
            }
        }
    }
    if (!have) return null;
    return .{ .t = best_t, .normal = best_normal };
}

/// Nearest hit on a ray. `t` is the multiplier of `dir` (pass a unit `dir`
/// to make `t` a world distance) and `maxDist` is a bound on `t`. A tie on
/// equal t keeps the lowest collider id. A ray that starts inside a box or
/// sphere returns t = 0 with the normal toward the ray (`-unit(dir)`).
pub fn rayCast(origin: Vec3, dir: Vec3, maxDist: f32) ?RayHit {
    @setFloatMode(.strict);
    if (maxDist < 0.0) return null;
    const A = dot3(dir, dir);
    if (A == 0.0) return null;

    const end = add3(origin, mul3(dir, maxDist));
    const qmin = vec3(@min(origin.x, end.x), @min(origin.y, end.y), @min(origin.z, end.z));
    const qmax = vec3(@max(origin.x, end.x), @max(origin.y, end.y), @max(origin.z, end.z));
    gatherAabb(qmin, qmax);

    var have = false;
    var best: RayHit = .{ .t = 0.0, .id = 0, .point = zero3(), .normal = zero3() };
    var w: u32 = 0;
    while (w < cand_bits.len) : (w += 1) {
        var bits = cand_bits[w];
        while (bits != 0) {
            const b = @ctz(bits);
            bits &= bits - 1;
            const id = w * 64 + b;
            if (id >= n_colliders) continue;
            const c = &colliders[id];
            const local = switch (c.kind) {
                .box => rayBoxHit(c, origin, dir),
                .sphere => raySphereHit(c, origin, dir, A),
                .capsule => rayCapsuleHit(c, origin, dir, A, maxDist),
            };
            if (local) |h| {
                if (h.t < 0.0 or h.t > maxDist) continue;
                // ids ascend; strict "<" keeps the lowest id on an equal t
                if (!have or h.t < best.t) {
                    have = true;
                    best = .{
                        .t = h.t,
                        .id = id,
                        .point = add3(origin, mul3(dir, h.t)),
                        .normal = h.normal,
                    };
                }
            }
        }
    }
    if (!have) return null;
    return best;
}

// ----------------------------- A2 cart API --------------------------------
// The nine PHYS_* opcodes reach these functions through the bridge leaves in
// lila_aot_bridge.zig. Every function validates its arguments and latches
// `last_status = .bad` on a refusal; a refused add never changes the world.

fn finite1(v: f32) bool {
    return std.math.isFinite(v);
}

fn finite3(v: Vec3) bool {
    return finite1(v.x) and finite1(v.y) and finite1(v.z);
}

fn cartBad() void {
    last_status = .bad;
    bad_events += 1;
}

pub fn markBad() void {
    cartBad();
}

pub fn cartAddBox(center: Vec3, half: Vec3, r: rotor.Rotor) void {
    @setFloatMode(.strict);
    if (!finite3(center) or !finite3(half) or half.x <= 0.0 or half.y <= 0.0 or half.z <= 0.0 or
        !finite1(r[0]) or !finite1(r[1]) or !finite1(r[2]) or !finite1(r[3]))
    {
        cartBad();
        return;
    }
    _ = addBox(center, half, r) catch {};
}

pub fn cartAddSphere(center: Vec3, radius: f32) void {
    @setFloatMode(.strict);
    if (!finite3(center) or !finite1(radius) or radius <= 0.0) {
        cartBad();
        return;
    }
    _ = addSphere(center, radius) catch {};
}

pub fn cartAddCapsule(a: Vec3, b: Vec3, radius: f32) void {
    @setFloatMode(.strict);
    if (!finite3(a) or !finite3(b) or !finite1(radius) or radius <= 0.0) {
        cartBad();
        return;
    }
    _ = addCapsule(a, b, radius) catch {};
}

/// Runs the overlap query, keeps the sorted-by-id hit list for PHYS_HIT and
/// returns the hit count. A bad argument clears the list, latches .bad and
/// returns 0.
pub fn cartOverlap(center: Vec3, radius: f32) i32 {
    @setFloatMode(.strict);
    if (!finite3(center) or !finite1(radius) or radius < 0.0) {
        cart_overlap_n = 0;
        cartBad();
        return 0;
    }
    const n = overlapSphere(center, radius, cart_overlap_ids[0..]) catch {
        cart_overlap_n = 0;
        cartBad();
        return 0;
    };
    if (corrupt_overlap_order and n >= 2) {
        var i: u32 = 0;
        while (i < n / 2) : (i += 1) {
            const tmp = cart_overlap_ids[i];
            cart_overlap_ids[i] = cart_overlap_ids[n - 1 - i];
            cart_overlap_ids[n - 1 - i] = tmp;
        }
        sabotage_order_landed = true;
    }
    cart_overlap_n = n;
    last_status = .ok;
    return @intCast(n);
}

pub const CartHit = struct {
    id: u32,
    aabb_min: Vec3,
    aabb_max: Vec3,
};

/// Hit index in the last overlap list, or null for an out-of-range index
/// (latches .bad).
pub fn cartHit(index: i32) ?CartHit {
    @setFloatMode(.strict);
    if (index < 0 or @as(u32, @intCast(index)) >= cart_overlap_n) {
        cartBad();
        return null;
    }
    const id = cart_overlap_ids[@intCast(index)];
    const c = get(id) orelse {
        cartBad();
        return null;
    };
    last_status = .ok;
    return .{ .id = id, .aabb_min = c.aabb_min, .aabb_max = c.aabb_max };
}

/// Casts a ray; the direction is normalized so the returned distance is a
/// world distance. Miss = CART_MISS_F32 (-1.0), a value no real hit (>= 0)
/// can take. The last-hit state is cleared on a miss or a bad argument.
pub fn cartRay(origin: Vec3, dir: Vec3, maxDist: f32) f32 {
    @setFloatMode(.strict);
    cart_last_ray_valid = false;
    if (!finite3(origin) or !finite3(dir) or !finite1(maxDist) or maxDist < 0.0) {
        cartBad();
        return CART_MISS_F32;
    }
    const l2 = dot3(dir, dir);
    if (!finite1(l2) or l2 <= 0.0) {
        cartBad();
        return CART_MISS_F32;
    }
    const d = mul3(dir, 1.0 / @sqrt(l2));
    const hit = rayCast(origin, d, maxDist) orelse {
        last_status = .ok;
        return CART_MISS_F32;
    };
    var normal = hit.normal;
    if (corrupt_ray_normal) {
        normal = mul3(normal, -1.0);
        sabotage_normal_landed = true;
    }
    cart_last_ray = .{ .t = hit.t, .id = hit.id, .point = hit.point, .normal = normal };
    cart_last_ray_valid = true;
    last_status = .ok;
    return hit.t;
}

pub const CartRayHit = struct {
    id: u32,
    point: Vec3,
    normal: Vec3,
};

/// The last ray hit, or null after a miss / bad argument / reset.
pub fn cartRayHit() ?CartRayHit {
    if (!cart_last_ray_valid) return null;
    return .{ .id = cart_last_ray.id, .point = cart_last_ray.point, .normal = cart_last_ray.normal };
}

/// 0 = ok, 1 = full (capacity refusal), 2 = bad argument. Does not clear the
/// latched status.
pub fn cartStatus() i32 {
    return switch (last_status) {
        .ok => 0,
        .full => 1,
        .bad => 2,
    };
}

// ----------------------------- A3 dynamic bodies --------------------------
// A separate list of 512 dynamic bodies outside c.mem. Static colliders stay
// in the A1 list above. Bodies integrate gravity and move through a fixed
// substep-clamped sweep with move-and-slide against static colliders and
// other bodies, contacts visited in (body id, other id) ascending order.
// Every byte is module state, so no state hash or legacy cart changes.

pub const MAX_BODIES: u32 = 512;
pub const BODY_MISS_F32: f32 = -1.0;
const GROUND_NY_EPS: f32 = 1e-3;
const GROUND_VEL_EPS: f32 = 1e-3;
const REST_EPS: f32 = 0.25;
const SAFETY_FRAC: f32 = 0.5;

pub const BodyShape = enum(u8) {
    sphere = 0,
    box = 1,
    capsule = 2,
    aabb = 3,
};

pub const Body = struct {
    shape: BodyShape,
    center: Vec3,
    half: Vec3,
    radius: f32,
    a: Vec3,
    b: Vec3,
    rotor: rotor.Rotor,
    inv_rotor: rotor.Rotor,
    m3: [9]f32,
    mt3: [9]f32,
    inv_mass: f32,
    vel: Vec3,
    restitution: f32,
    friction: f32,
    grounded: bool,
};

var bodies: [MAX_BODIES]Body = undefined;
var n_bodies: u32 = 0;
var body_gravity: Vec3 = zero3();
var body_cap_limit: u32 = MAX_BODIES;
var body_ground_hit: [MAX_BODIES]bool = undefined;
pub var corrupt_restitution: bool = false;
pub var corrupt_sweep: bool = false;
pub var sabotage_restitution_landed: bool = false;
pub var sabotage_sweep_landed: bool = false;

pub fn setBodyCapForRun(n: u32) u32 {
    body_cap_limit = if (n == 0) 1 else if (n > MAX_BODIES) MAX_BODIES else n;
    return body_cap_limit;
}

pub fn bodyCapacity() u32 {
    return body_cap_limit;
}

pub fn bodyCount() u32 {
    return n_bodies;
}

fn neg3(v: Vec3) Vec3 {
    return .{ .x = -v.x, .y = -v.y, .z = -v.z };
}

fn cross3(a: Vec3, b: Vec3) Vec3 {
    return .{
        .x = a.y * b.z - a.z * b.y,
        .y = a.z * b.x - a.x * b.z,
        .z = a.x * b.y - a.y * b.x,
    };
}

fn m3MulVec(m: [9]f32, v: Vec3) Vec3 {
    return .{
        .x = m[0] * v.x + m[1] * v.y + m[2] * v.z,
        .y = m[3] * v.x + m[4] * v.y + m[5] * v.z,
        .z = m[6] * v.x + m[7] * v.y + m[8] * v.z,
    };
}

fn clampf(v: f32, lo: f32, hi: f32) f32 {
    return @max(lo, @min(hi, v));
}

const ShapeTag = enum { sphere, box, capsule };

const Shape = struct {
    tag: ShapeTag,
    center: Vec3,
    half: Vec3,
    radius: f32,
    a: Vec3,
    b: Vec3,
    m3: [9]f32,
    mt3: [9]f32,
};

fn shapeOfCollider(c: *const Collider) Shape {
    return switch (c.kind) {
        .box => .{
            .tag = .box,
            .center = c.center,
            .half = c.half,
            .radius = 0.0,
            .a = zero3(),
            .b = zero3(),
            .m3 = c.m3,
            .mt3 = c.mt3,
        },
        .sphere => .{
            .tag = .sphere,
            .center = c.center,
            .half = zero3(),
            .radius = c.radius,
            .a = zero3(),
            .b = zero3(),
            .m3 = c.m3,
            .mt3 = c.mt3,
        },
        .capsule => .{
            .tag = .capsule,
            .center = c.center,
            .half = zero3(),
            .radius = c.radius,
            .a = c.a,
            .b = c.b,
            .m3 = c.m3,
            .mt3 = c.mt3,
        },
    };
}

fn shapeOfBody(b: *const Body) Shape {
    const tag: ShapeTag = switch (b.shape) {
        .sphere => .sphere,
        .capsule => .capsule,
        .box, .aabb => .box,
    };
    return .{
        .tag = tag,
        .center = b.center,
        .half = b.half,
        .radius = b.radius,
        .a = b.a,
        .b = b.b,
        .m3 = b.m3,
        .mt3 = b.mt3,
    };
}

const AabbBox = struct { min: Vec3, max: Vec3 };

fn shapeAabb(s: Shape) AabbBox {
    @setFloatMode(.strict);
    switch (s.tag) {
        .sphere => return .{
            .min = vec3(s.center.x - s.radius, s.center.y - s.radius, s.center.z - s.radius),
            .max = vec3(s.center.x + s.radius, s.center.y + s.radius, s.center.z + s.radius),
        },
        .capsule => return .{
            .min = vec3(@min(s.a.x, s.b.x) - s.radius, @min(s.a.y, s.b.y) - s.radius, @min(s.a.z, s.b.z) - s.radius),
            .max = vec3(@max(s.a.x, s.b.x) + s.radius, @max(s.a.y, s.b.y) + s.radius, @max(s.a.z, s.b.z) + s.radius),
        },
        .box => {
            const ex = @abs(s.m3[0]) * s.half.x + @abs(s.m3[1]) * s.half.y + @abs(s.m3[2]) * s.half.z;
            const ey = @abs(s.m3[3]) * s.half.x + @abs(s.m3[4]) * s.half.y + @abs(s.m3[5]) * s.half.z;
            const ez = @abs(s.m3[6]) * s.half.x + @abs(s.m3[7]) * s.half.y + @abs(s.m3[8]) * s.half.z;
            return .{
                .min = vec3(s.center.x - ex, s.center.y - ey, s.center.z - ez),
                .max = vec3(s.center.x + ex, s.center.y + ey, s.center.z + ez),
            };
        },
    }
}

const ContactGeom = struct { normal: Vec3, depth: f32 };

fn sphereSphereContact(ca: Vec3, ra: f32, cb: Vec3, rb: f32) ?ContactGeom {
    @setFloatMode(.strict);
    const dv = sub3(ca, cb);
    const sum = ra + rb;
    const d2 = dot3(dv, dv);
    if (d2 > sum * sum) return null;
    const dist = @sqrt(d2);
    if (dist == 0.0) return .{ .normal = vec3(0.0, 1.0, 0.0), .depth = sum };
    return .{ .normal = mul3(dv, 1.0 / dist), .depth = sum - dist };
}

fn sphereBoxContact(sc: Vec3, sr: f32, box: Shape) ?ContactGeom {
    @setFloatMode(.strict);
    const rel = sub3(sc, box.center);
    const local = m3MulVec(box.mt3, rel);
    const cx = clampf(local.x, -box.half.x, box.half.x);
    const cy = clampf(local.y, -box.half.y, box.half.y);
    const cz = clampf(local.z, -box.half.z, box.half.z);
    const dx = local.x - cx;
    const dy = local.y - cy;
    const dz = local.z - cz;
    const d2 = dx * dx + dy * dy + dz * dz;
    if (d2 > 0.0) {
        const dist = @sqrt(d2);
        if (dist > sr) return null;
        const ln = vec3(dx / dist, dy / dist, dz / dist);
        return .{ .normal = m3MulVec(box.m3, ln), .depth = sr - dist };
    }
    // Centre inside the box: push out through the nearest face.
    var face_d = box.half.x - @abs(local.x);
    var axis: u32 = 0;
    var sign: f32 = if (local.x >= 0.0) 1.0 else -1.0;
    const fy = box.half.y - @abs(local.y);
    if (fy < face_d) { face_d = fy; axis = 1; sign = if (local.y >= 0.0) 1.0 else -1.0; }
    const fz = box.half.z - @abs(local.z);
    if (fz < face_d) { face_d = fz; axis = 2; sign = if (local.z >= 0.0) 1.0 else -1.0; }
    var ln = zero3();
    if (axis == 0) ln.x = sign else if (axis == 1) ln.y = sign else ln.z = sign;
    return .{ .normal = m3MulVec(box.m3, ln), .depth = face_d + sr };
}

fn closestOnSegment(p: Vec3, a: Vec3, b: Vec3) Vec3 {
    @setFloatMode(.strict);
    const ab = sub3(b, a);
    const len2 = dot3(ab, ab);
    var t: f32 = 0.0;
    if (len2 > 0.0) {
        t = clampf(dot3(sub3(p, a), ab) / len2, 0.0, 1.0);
    }
    return add3(a, mul3(ab, t));
}

fn sphereCapsuleContact(sc: Vec3, sr: f32, cap: Shape) ?ContactGeom {
    @setFloatMode(.strict);
    const q = closestOnSegment(sc, cap.a, cap.b);
    const dv = sub3(sc, q);
    const sum = sr + cap.radius;
    const d2 = dot3(dv, dv);
    if (d2 > sum * sum) return null;
    const dist = @sqrt(d2);
    if (dist == 0.0) return .{ .normal = vec3(0.0, 1.0, 0.0), .depth = sum };
    return .{ .normal = mul3(dv, 1.0 / dist), .depth = sum - dist };
}

fn extentAlong(half: Vec3, axes: [3]Vec3, axis: Vec3) f32 {
    const x = @abs(dot3(axes[0], axis));
    const y = @abs(dot3(axes[1], axis));
    const z = @abs(dot3(axes[2], axis));
    return half.x * x + half.y * y + half.z * z;
}

fn boxBoxContact(a: Shape, b: Shape) ?ContactGeom {
    @setFloatMode(.strict);
    const axesA = [3]Vec3{
        vec3(a.m3[0], a.m3[3], a.m3[6]),
        vec3(a.m3[1], a.m3[4], a.m3[7]),
        vec3(a.m3[2], a.m3[5], a.m3[8]),
    };
    const axesB = [3]Vec3{
        vec3(b.m3[0], b.m3[3], b.m3[6]),
        vec3(b.m3[1], b.m3[4], b.m3[7]),
        vec3(b.m3[2], b.m3[5], b.m3[8]),
    };
    var axes: [15]Vec3 = undefined;
    axes[0] = axesA[0];
    axes[1] = axesA[1];
    axes[2] = axesA[2];
    axes[3] = axesB[0];
    axes[4] = axesB[1];
    axes[5] = axesB[2];
    var idx: u32 = 6;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        var j: u32 = 0;
        while (j < 3) : (j += 1) {
            axes[idx] = cross3(axesA[i], axesB[j]);
            idx += 1;
        }
    }
    const d = sub3(a.center, b.center);
    var best_overlap: f32 = INF;
    var best_axis: Vec3 = vec3(0.0, 1.0, 0.0);
    var have = false;
    for (axes) |raw| {
        const l2 = dot3(raw, raw);
        if (l2 < 1e-12) continue;
        const axis = mul3(raw, 1.0 / @sqrt(l2));
        const da = dot3(d, axis);
        const ea = extentAlong(a.half, axesA, axis);
        const eb = extentAlong(b.half, axesB, axis);
        const ov = ea + eb - @abs(da);
        if (ov <= 0.0) return null;
        if (!have or ov < best_overlap) {
            have = true;
            best_overlap = ov;
            best_axis = if (da >= 0.0) axis else neg3(axis);
        }
    }
    if (!have) return null;
    return .{ .normal = best_axis, .depth = best_overlap };
}

const SegmentPair = struct { p1: Vec3, p2: Vec3 };

fn closestSegments(a1: Vec3, b1: Vec3, a2: Vec3, b2: Vec3) SegmentPair {
    @setFloatMode(.strict);
    const d1 = sub3(b1, a1);
    const d2 = sub3(b2, a2);
    const r = sub3(a1, a2);
    const a = dot3(d1, d1);
    const e = dot3(d2, d2);
    const f = dot3(d2, r);
    var s: f32 = 0.0;
    var t: f32 = 0.0;
    const eps: f32 = 1e-12;
    if (a <= eps and e <= eps) {
        return .{ .p1 = a1, .p2 = a2 };
    }
    if (a <= eps) {
        t = clampf(f / e, 0.0, 1.0);
    } else {
        const c = dot3(d1, r);
        if (e <= eps) {
            s = clampf(-c / a, 0.0, 1.0);
        } else {
            const bb = dot3(d1, d2);
            const denom = a * e - bb * bb;
            if (denom != 0.0) s = clampf((bb * f - c * e) / denom, 0.0, 1.0);
            t = (bb * s + f) / e;
            if (t < 0.0) {
                t = 0.0;
                s = clampf(-c / a, 0.0, 1.0);
            } else if (t > 1.0) {
                t = 1.0;
                s = clampf((bb - c) / a, 0.0, 1.0);
            }
        }
    }
    return .{
        .p1 = add3(a1, mul3(d1, s)),
        .p2 = add3(a2, mul3(d2, t)),
    };
}

fn sphereCapsuleFallbackNormal(a: Shape, b: Shape) Vec3 {
    const ca = if (a.tag == .capsule) mul3(add3(a.a, a.b), 0.5) else a.center;
    const cb = if (b.tag == .capsule) mul3(add3(b.a, b.b), 0.5) else b.center;
    const d = sub3(ca, cb);
    const l2 = dot3(d, d);
    if (l2 == 0.0) return vec3(0.0, 1.0, 0.0);
    return unit3(d);
}

fn capsuleCapsuleContact(a: Shape, b: Shape) ?ContactGeom {
    @setFloatMode(.strict);
    const sp = closestSegments(a.a, a.b, b.a, b.b);
    const dv = sub3(sp.p1, sp.p2);
    const sum = a.radius + b.radius;
    const d2 = dot3(dv, dv);
    if (d2 > sum * sum) return null;
    const dist = @sqrt(d2);
    if (dist == 0.0) {
        return .{ .normal = sphereCapsuleFallbackNormal(a, b), .depth = sum };
    }
    return .{ .normal = mul3(dv, 1.0 / dist), .depth = sum - dist };
}

fn pointBoxDist2(p: Vec3, box: Shape) f32 {
    @setFloatMode(.strict);
    const local = m3MulVec(box.mt3, sub3(p, box.center));
    const dx = local.x - clampf(local.x, -box.half.x, box.half.x);
    const dy = local.y - clampf(local.y, -box.half.y, box.half.y);
    const dz = local.z - clampf(local.z, -box.half.z, box.half.z);
    return dx * dx + dy * dy + dz * dz;
}

/// Box-to-capsule contact. The closest segment point to the box is found by a
/// fixed 32-step ternary search on the convex squared-distance function; the
/// normal points from the box toward the capsule.
fn boxCapsuleContact(box: Shape, cap: Shape) ?ContactGeom {
    @setFloatMode(.strict);
    const ab = sub3(cap.b, cap.a);
    var lo: f32 = 0.0;
    var hi: f32 = 1.0;
    var iter: u32 = 0;
    while (iter < 32) : (iter += 1) {
        const m1 = (2.0 * lo + hi) / 3.0;
        const m2 = (lo + 2.0 * hi) / 3.0;
        const d1 = pointBoxDist2(add3(cap.a, mul3(ab, m1)), box);
        const d2 = pointBoxDist2(add3(cap.a, mul3(ab, m2)), box);
        if (d1 <= d2) hi = m2 else lo = m1;
    }
    const t = (lo + hi) * 0.5;
    const p = add3(cap.a, mul3(ab, t));
    const local = m3MulVec(box.mt3, sub3(p, box.center));
    const cx = clampf(local.x, -box.half.x, box.half.x);
    const cy = clampf(local.y, -box.half.y, box.half.y);
    const cz = clampf(local.z, -box.half.z, box.half.z);
    const dx = local.x - cx;
    const dy = local.y - cy;
    const dz = local.z - cz;
    const d2 = dx * dx + dy * dy + dz * dz;
    if (d2 > 0.0) {
        const dist = @sqrt(d2);
        if (dist > cap.radius) return null;
        const ln = vec3(dx / dist, dy / dist, dz / dist);
        return .{ .normal = m3MulVec(box.m3, ln), .depth = cap.radius - dist };
    }
    var face_d = box.half.x - @abs(local.x);
    var axis: u32 = 0;
    var sign: f32 = if (local.x >= 0.0) 1.0 else -1.0;
    const fy = box.half.y - @abs(local.y);
    if (fy < face_d) { face_d = fy; axis = 1; sign = if (local.y >= 0.0) 1.0 else -1.0; }
    const fz = box.half.z - @abs(local.z);
    if (fz < face_d) { face_d = fz; axis = 2; sign = if (local.z >= 0.0) 1.0 else -1.0; }
    var ln = zero3();
    if (axis == 0) ln.x = sign else if (axis == 1) ln.y = sign else ln.z = sign;
    return .{ .normal = m3MulVec(box.m3, ln), .depth = face_d + cap.radius };
}

/// Normal always points from B toward A (so A is pushed along +normal).
fn contactShapes(a: Shape, b: Shape) ?ContactGeom {
    @setFloatMode(.strict);
    switch (a.tag) {
        .sphere => switch (b.tag) {
            .sphere => return sphereSphereContact(a.center, a.radius, b.center, b.radius),
            .box => return sphereBoxContact(a.center, a.radius, b),
            .capsule => return sphereCapsuleContact(a.center, a.radius, b),
        },
        .box => switch (b.tag) {
            .sphere => {
                const g = sphereBoxContact(b.center, b.radius, a) orelse return null;
                return .{ .normal = neg3(g.normal), .depth = g.depth };
            },
            .box => return boxBoxContact(a, b),
            .capsule => {
                const g = boxCapsuleContact(a, b) orelse return null;
                return .{ .normal = neg3(g.normal), .depth = g.depth };
            },
        },
        .capsule => switch (b.tag) {
            .sphere => {
                const g = sphereCapsuleContact(b.center, b.radius, a) orelse return null;
                return .{ .normal = neg3(g.normal), .depth = g.depth };
            },
            .box => return boxCapsuleContact(b, a),
            .capsule => return capsuleCapsuleContact(a, b),
        },
    }
}

fn translateBody(b: *Body, delta: Vec3) void {
    b.center = add3(b.center, delta);
    if (b.shape == .capsule) {
        b.a = add3(b.a, delta);
        b.b = add3(b.b, delta);
    }
}

fn bodyMinExtent(b: *const Body) f32 {
    return switch (b.shape) {
        .sphere, .capsule => b.radius,
        .box, .aabb => @min(b.half.x, @min(b.half.y, b.half.z)),
    };
}

fn resolvePosition(ia: u32, ib: ?u32, g: ContactGeom) void {
    @setFloatMode(.strict);
    const a = &bodies[ia];
    if (ib) |j| {
        const b = &bodies[j];
        const invsum = a.inv_mass + b.inv_mass;
        if (invsum <= 0.0) return;
        if (g.normal.y >= 1.0 - GROUND_NY_EPS) body_ground_hit[ia] = true;
        if (g.normal.y <= -(1.0 - GROUND_NY_EPS)) body_ground_hit[j] = true;
        translateBody(a, mul3(g.normal, g.depth * (a.inv_mass / invsum)));
        translateBody(b, mul3(g.normal, -g.depth * (b.inv_mass / invsum)));
    } else {
        if (g.normal.y >= 1.0 - GROUND_NY_EPS) body_ground_hit[ia] = true;
        translateBody(a, mul3(g.normal, g.depth));
    }
}

fn applyContactVelocity(ia: u32, ib: ?u32, n: Vec3) void {
    @setFloatMode(.strict);
    const a = &bodies[ia];
    const inv_a = a.inv_mass;
    var inv_b: f32 = 0.0;
    var va = a.vel;
    var vb = zero3();
    if (ib) |j| {
        inv_b = bodies[j].inv_mass;
        vb = bodies[j].vel;
    }
    const invsum = inv_a + inv_b;
    if (invsum <= 0.0) return;
    const rel = sub3(va, vb);
    const vn = dot3(rel, n);
    if (vn < 0.0) {
        var e: f32 = a.restitution;
        var mu: f32 = a.friction;
        if (ib) |j| {
            e = @max(e, bodies[j].restitution);
            mu = @sqrt(a.friction * bodies[j].friction);
        }
        if (-vn > REST_EPS) {
            if (corrupt_restitution and e > 0.0) {
                sabotage_restitution_landed = true;
                e = 0.0;
            }
        } else {
            e = 0.0;
        }
        const jn = -(1.0 + e) * vn / invsum;
        const pvec = mul3(n, jn);
        va = add3(va, mul3(pvec, inv_a));
        if (ib) |j| vb = sub3(vb, mul3(pvec, bodies[j].inv_mass));
        const rel2 = sub3(va, vb);
        const vn2 = dot3(rel2, n);
        const vt = sub3(rel2, mul3(n, vn2));
        const sp2 = dot3(vt, vt);
        if (sp2 > 1e-12) {
            const speed = @sqrt(sp2);
            const tdir = mul3(vt, 1.0 / speed);
            var jt = speed / invsum;
            const lim = mu * jn;
            if (jt > lim) jt = lim;
            const fvec = mul3(tdir, -jt);
            va = add3(va, mul3(fvec, inv_a));
            if (ib) |j| vb = sub3(vb, mul3(fvec, bodies[j].inv_mass));
        }
        a.vel = va;
        if (ib) |j| bodies[j].vel = vb;
    }
}

/// One fixed step: gravity, then substep-clamped sweep and move-and-slide
/// against static colliders and other bodies. Returns contacts resolved.
pub fn step(dt: f32) i32 {
    @setFloatMode(.strict);
    if (!finite1(dt) or dt < 0.0) {
        cartBad();
        return 0;
    }
    if (dt == 0.0 or n_bodies == 0) {
        last_status = .ok;
        return 0;
    }
    var i: u32 = 0;
    while (i < n_bodies) : (i += 1) {
        bodies[i].vel = add3(bodies[i].vel, mul3(body_gravity, dt));
        bodies[i].grounded = false;
        body_ground_hit[i] = false;
    }
    var max_speed: f32 = 0.0;
    var min_r: f32 = INF;
    i = 0;
    while (i < n_bodies) : (i += 1) {
        const sp = @sqrt(dot3(bodies[i].vel, bodies[i].vel));
        if (sp > max_speed) max_speed = sp;
        const r = bodyMinExtent(&bodies[i]);
        if (r < min_r) min_r = r;
    }
    var n_sub: u32 = 1;
    const bound = SAFETY_FRAC * min_r;
    const max_move = max_speed * dt;
    if (bound > 0.0 and max_move > bound) {
        const ratio = max_move / bound;
        const c = @ceil(ratio);
        if (c > 1000000.0) {
            n_sub = 1000000;
        } else if (c > 1.0) {
            n_sub = @intFromFloat(c);
        }
    }
    if (corrupt_sweep) sabotage_sweep_landed = true;
    const sub_dt = dt / @as(f32, @floatFromInt(n_sub));
    var contacts: i32 = 0;
    var s: u32 = 0;
    while (s < n_sub) : (s += 1) {
        if (!corrupt_sweep) {
            i = 0;
            while (i < n_bodies) : (i += 1) {
                translateBody(&bodies[i], mul3(bodies[i].vel, sub_dt));
            }
        }
        i = 0;
        while (i < n_bodies) : (i += 1) {
            // Static colliders in ascending id order.
            const ab = shapeAabb(shapeOfBody(&bodies[i]));
            gatherAabb(ab.min, ab.max);
            var w: u32 = 0;
            while (w < cand_bits.len) : (w += 1) {
                var bits = cand_bits[w];
                while (bits != 0) {
                    const bit = @ctz(bits);
                    bits &= bits - 1;
                    const sid = w * 64 + bit;
                    if (sid >= n_colliders) continue;
                    const bs = shapeOfBody(&bodies[i]);
                    const cs = shapeOfCollider(&colliders[sid]);
                    if (contactShapes(bs, cs)) |g| {
                        if (g.depth > 0.0) {
                            resolvePosition(i, null, g);
                            applyContactVelocity(i, null, g.normal);
                            contacts += 1;
                        }
                    }
                }
            }
            // Other bodies in ascending other id (other id = MAX_COLLIDERS+j).
            var j: u32 = i + 1;
            while (j < n_bodies) : (j += 1) {
                const ai = shapeAabb(shapeOfBody(&bodies[i]));
                const aj = shapeAabb(shapeOfBody(&bodies[j]));
                if (ai.max.x < aj.min.x - BROAD_EPS or ai.min.x > aj.max.x + BROAD_EPS or
                    ai.max.y < aj.min.y - BROAD_EPS or ai.min.y > aj.max.y + BROAD_EPS or
                    ai.max.z < aj.min.z - BROAD_EPS or ai.min.z > aj.max.z + BROAD_EPS) continue;
                const bs = shapeOfBody(&bodies[i]);
                const bsj = shapeOfBody(&bodies[j]);
                if (contactShapes(bs, bsj)) |g| {
                    if (g.depth > 0.0) {
                        resolvePosition(i, j, g);
                        applyContactVelocity(i, j, g.normal);
                        contacts += 1;
                    }
                }
            }
        }
    }
    i = 0;
    while (i < n_bodies) : (i += 1) {
        if (body_ground_hit[i] and @abs(bodies[i].vel.y) <= GROUND_VEL_EPS) {
            bodies[i].grounded = true;
        } else {
            bodies[i].grounded = false;
        }
    }
    last_status = .ok;
    return contacts;
}

fn bodyShapeM3(r: rotor.Rotor) [9]f32 {
    return rotor.toM3(r);
}

fn makeBodyCommon(
    shape: BodyShape,
    center: Vec3,
    half: Vec3,
    radius: f32,
    a: Vec3,
    b: Vec3,
    r: rotor.Rotor,
    inv_mass: f32,
    restitution: f32,
    friction: f32,
) Body {
    if (shape == .box) {
        const q = rotor.normalize(r);
        const inv = rotor.Rotor{ q[0], -q[1], -q[2], -q[3] };
        const m3 = bodyShapeM3(q);
        return .{
            .shape = shape,
            .center = center,
            .half = half,
            .radius = radius,
            .a = a,
            .b = b,
            .rotor = q,
            .inv_rotor = inv,
            .m3 = m3,
            .mt3 = transpose3(m3),
            .inv_mass = inv_mass,
            .vel = zero3(),
            .restitution = restitution,
            .friction = friction,
            .grounded = false,
        };
    }
    return .{
        .shape = shape,
        .center = center,
        .half = half,
        .radius = radius,
        .a = a,
        .b = b,
        .rotor = rotor.IDENTITY,
        .inv_rotor = rotor.IDENTITY,
        .m3 = .{ 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0 },
        .mt3 = .{ 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0 },
        .inv_mass = inv_mass,
        .vel = zero3(),
        .restitution = restitution,
        .friction = friction,
        .grounded = false,
    };
}

fn bodyBad() i32 {
    cartBad();
    return -1;
}

fn bodyFull() i32 {
    last_status = .full;
    overflow_events += 1;
    return -1;
}

fn validBodyParams(mass: f32, restitution: f32, friction: f32) bool {
    return finite1(mass) and mass > 0.0 and
        finite1(restitution) and restitution >= 0.0 and restitution <= 1.0 and
        finite1(friction) and friction >= 0.0;
}

pub fn cartSetGravity(g: Vec3) void {
    @setFloatMode(.strict);
    if (!finite3(g)) {
        cartBad();
        return;
    }
    body_gravity = g;
    last_status = .ok;
}

pub fn cartAddBodySphere(center: Vec3, radius: f32, mass: f32, restitution: f32, friction: f32) i32 {
    @setFloatMode(.strict);
    if (!finite3(center) or !finite1(radius) or radius <= 0.0 or !validBodyParams(mass, restitution, friction)) return bodyBad();
    if (n_bodies >= body_cap_limit) return bodyFull();
    const id = n_bodies;
    bodies[id] = makeBodyCommon(.sphere, center, zero3(), radius, zero3(), zero3(), rotor.IDENTITY, 1.0 / mass, restitution, friction);
    n_bodies += 1;
    last_status = .ok;
    return @intCast(id);
}

pub fn cartAddBodyBox(center: Vec3, half: Vec3, r: rotor.Rotor, mass: f32, restitution: f32, friction: f32) i32 {
    @setFloatMode(.strict);
    if (!finite3(center) or !finite3(half) or half.x <= 0.0 or half.y <= 0.0 or half.z <= 0.0 or
        !finite1(r[0]) or !finite1(r[1]) or !finite1(r[2]) or !finite1(r[3]) or
        !validBodyParams(mass, restitution, friction)) return bodyBad();
    if (n_bodies >= body_cap_limit) return bodyFull();
    const id = n_bodies;
    bodies[id] = makeBodyCommon(.box, center, half, 0.0, zero3(), zero3(), r, 1.0 / mass, restitution, friction);
    n_bodies += 1;
    last_status = .ok;
    return @intCast(id);
}

pub fn cartAddBodyAabb(center: Vec3, half: Vec3, mass: f32, restitution: f32, friction: f32) i32 {
    @setFloatMode(.strict);
    if (!finite3(center) or !finite3(half) or half.x <= 0.0 or half.y <= 0.0 or half.z <= 0.0 or
        !validBodyParams(mass, restitution, friction)) return bodyBad();
    if (n_bodies >= body_cap_limit) return bodyFull();
    const id = n_bodies;
    bodies[id] = makeBodyCommon(.aabb, center, half, 0.0, zero3(), zero3(), rotor.IDENTITY, 1.0 / mass, restitution, friction);
    n_bodies += 1;
    last_status = .ok;
    return @intCast(id);
}

pub fn cartAddBodyCapsule(a: Vec3, b: Vec3, radius: f32, mass: f32, restitution: f32, friction: f32) i32 {
    @setFloatMode(.strict);
    if (!finite3(a) or !finite3(b) or !finite1(radius) or radius <= 0.0 or !validBodyParams(mass, restitution, friction)) return bodyBad();
    if (n_bodies >= body_cap_limit) return bodyFull();
    const id = n_bodies;
    const center = mul3(add3(a, b), 0.5);
    bodies[id] = makeBodyCommon(.capsule, center, zero3(), radius, a, b, rotor.IDENTITY, 1.0 / mass, restitution, friction);
    n_bodies += 1;
    last_status = .ok;
    return @intCast(id);
}

fn bodyIdOf(id: i32) ?u32 {
    if (id < 0) return null;
    const uid: u32 = @intCast(id);
    if (uid >= n_bodies) return null;
    return uid;
}

pub fn cartSetBodyVel(id: i32, v: Vec3) void {
    @setFloatMode(.strict);
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return;
    };
    if (!finite3(v)) {
        cartBad();
        return;
    }
    bodies[uid].vel = v;
    last_status = .ok;
}

pub fn cartBodyPos(id: i32) ?Vec3 {
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return null;
    };
    last_status = .ok;
    return bodies[uid].center;
}

pub fn cartBodyVel(id: i32) ?Vec3 {
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return null;
    };
    last_status = .ok;
    return bodies[uid].vel;
}

pub fn cartBodyGrounded(id: i32) i32 {
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return 0;
    };
    last_status = .ok;
    return if (bodies[uid].grounded) 1 else 0;
}

pub fn cartStep(dt: f32) i32 {
    return step(dt);
}

// --------------------------------- probe -----------------------------------

/// Run the small fixed world probe. The runner's `--phys-probe` calls this
/// and the gate script asserts every printed number and the checksum.
pub fn runProbe() void {
    @setFloatMode(.strict);
    reset();
    const q45 = rotor.fromAxisAngle(0.0, 0.0, 1.0, 0.7853981633974483);
    _ = addBox(vec3(0.0, 0.0, 5.0), vec3(1.0, 0.5, 0.75), q45) catch unreachable;
    _ = addBox(vec3(6.0, 0.0, 5.0), vec3(1.0, 1.0, 1.0), rotor.IDENTITY) catch unreachable;
    _ = addSphere(vec3(3.0, 0.0, 5.0), 1.0) catch unreachable;
    _ = addSphere(vec3(0.0, 4.0, 5.0), 0.5) catch unreachable;
    _ = addCapsule(vec3(-3.0, -1.0, 5.0), vec3(-3.0, 1.0, 5.0), 0.5) catch unreachable;
    _ = addCapsule(vec3(9.0, -2.0, 5.0), vec3(12.0, -2.0, 5.0), 0.75) catch unreachable;

    const boxes = countKind(.box);
    const spheres = countKind(.sphere);
    const capsules = countKind(.capsule);
    const gs = gridStats();
    std.debug.print("PHYS world colliders={d} boxes={d} spheres={d} capsules={d} cells={d} refs={d} large={d}\n", .{
        count(), boxes, spheres, capsules, gs.cells, gs.refs, gs.large,
    });

    var checksum: u64 = 1469598103934665603;
    const mix = struct {
        fn u64v(h: *u64, v: u64) void {
            h.* ^= v;
            h.* *%= 1099511628211;
        }
        fn f32v(h: *u64, v: f32) void {
            u64v(h, @as(u64, @as(u32, @bitCast(v))));
        }
    };

    var ids: [MAX_COLLIDERS]u32 = undefined;
    const n_ov = overlapSphere(vec3(0.0, 0.0, 5.0), 2.5, ids[0..]) catch unreachable;
    std.debug.print("PHYS overlap centre=(0,0,5) radius=2.5 count={d} ids=", .{n_ov});
    mix.u64v(&checksum, n_ov);
    var k: u32 = 0;
    while (k < n_ov) : (k += 1) {
        if (k != 0) std.debug.print(",", .{});
        std.debug.print("{d}", .{ids[k]});
        mix.u64v(&checksum, ids[k]);
    }
    std.debug.print("\n", .{});

    // ray through the rotated box: along +z through its centre
    const hit_box = rayCast(vec3(0.0, 0.0, -5.0), vec3(0.0, 0.0, 1.0), 30.0);
    if (hit_box) |h| {
        std.debug.print("PHYS ray box t={d:.4} id={d} n=({d:.4},{d:.4},{d:.4})\n", .{ h.t, h.id, h.normal.x, h.normal.y, h.normal.z });
        mix.f32v(&checksum, h.t);
        mix.u64v(&checksum, h.id);
        mix.f32v(&checksum, h.point.x);
        mix.f32v(&checksum, h.point.y);
        mix.f32v(&checksum, h.point.z);
        mix.f32v(&checksum, h.normal.x);
        mix.f32v(&checksum, h.normal.y);
        mix.f32v(&checksum, h.normal.z);
    } else {
        std.debug.print("PHYS ray box MISS\n", .{});
        mix.u64v(&checksum, 0xFFFFFFFF);
    }

    // ray at the sphere (from the front along +z? sphere is at (3,0,5))
    const hit_sphere = rayCast(vec3(3.0, 0.0, -5.0), vec3(0.0, 0.0, 1.0), 30.0);
    if (hit_sphere) |h| {
        std.debug.print("PHYS ray sphere t={d:.4} id={d}\n", .{ h.t, h.id });
        mix.f32v(&checksum, h.t);
        mix.u64v(&checksum, h.id);
    } else {
        std.debug.print("PHYS ray sphere MISS\n", .{});
        mix.u64v(&checksum, 0xFFFFFFFF);
    }

    // ray at the capsule's end cap (a vertical capsule at x=-3, y in [-1,1])
    const hit_cap = rayCast(vec3(-3.0, 4.0, 5.0), vec3(0.0, -1.0, 0.0), 30.0);
    if (hit_cap) |h| {
        std.debug.print("PHYS ray capsule t={d:.4} id={d}\n", .{ h.t, h.id });
        mix.f32v(&checksum, h.t);
        mix.u64v(&checksum, h.id);
    } else {
        std.debug.print("PHYS ray capsule MISS\n", .{});
        mix.u64v(&checksum, 0xFFFFFFFF);
    }

    // miss and maxDist refusal
    const miss = rayCast(vec3(0.0, -10.0, 5.0), vec3(0.0, -1.0, 0.0), 30.0);
    std.debug.print("PHYS ray miss hit={d}\n", .{@intFromBool(miss != null)});
    mix.u64v(&checksum, @intFromBool(miss != null));

    const short = rayCast(vec3(3.0, 0.0, -5.0), vec3(0.0, 0.0, 1.0), 5.0);
    std.debug.print("PHYS ray short hit={d}\n", .{@intFromBool(short != null)});
    mix.u64v(&checksum, @intFromBool(short != null));

    std.debug.print("PHYS checksum=0x{X:0>16}\n", .{checksum});
}
