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
const engine_config = @import("engine_config.zig");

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
    sabotage_manifold_landed = false;
    sabotage_warmstart_landed = false;
    sabotage_capsule_normal_landed = false;
    sabotage_capsule_order_landed = false;
    sabotage_suspension_landed = false;
    sabotage_throttle_landed = false;
    sabotage_capsule_roll_landed = false;
    prev_cache_n = 0;
    next_cache_n = 0;
    n_manifolds = 0;
    total_contact_points = 0;
    solver_iterations = SOLVER_ITERS_DEFAULT;
    solver_slop = SOLVER_SLOP_DEFAULT;
    solver_restitution_threshold = REST_EPS_DEFAULT;
    n_joints = 0;
    n_triggers = 0;
    ccd_sweep_hits = 0;
    sabotage_joint_limit_landed = false;
    for (&trigger_seen_sweep) |*t| t.* = false;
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
    var t_out = hit.t;
    if (corrupt_suspension) {
        sabotage_suspension_landed = true;
        t_out = hit.t * 0.25;
    }
    cart_last_ray = .{ .t = t_out, .id = hit.id, .point = add3(origin, mul3(d, t_out)), .normal = normal };
    cart_last_ray_valid = true;
    last_status = .ok;
    return t_out;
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

// ----------------------------- A3/A4 dynamic bodies -----------------------
// A separate list of 512 dynamic bodies outside c.mem. Static colliders stay
// in the A1 list above. Bodies integrate gravity and move through a fixed
// substep-clamped sweep; contacts are solved by a deterministic sequential
// impulse solver with contact manifolds, rotation, warm starting and split
// impulse position correction. Every byte is module state, so no state hash or
// legacy cart changes.

pub const MAX_BODIES: u32 = 512;
pub const BODY_MISS_F32: f32 = -1.0;
pub const STATIC_ID_BASE: u32 = MAX_BODIES;
const GROUND_NY_EPS: f32 = 1e-3;
const GROUND_VEL_EPS: f32 = 1e-3;
const REST_EPS_DEFAULT: f32 = 0.25;
const SOLVER_ITERS_DEFAULT: u32 = 10;
const SOLVER_ITERS_MAX: u32 = 64;
const POS_ITERS: u32 = 3;
const SOLVER_SLOP_DEFAULT: f32 = 0.005;
const POS_BETA: f32 = 1.0;
const SAFETY_FRAC: f32 = 0.5;
const MAX_MANIFOLDS: u32 = 2048;
const MAX_CACHE_POINTS: u32 = 8192;
const PI_F32: f32 = 3.14159265358979323846;
/// v1.0 S2 — rolling friction damping between two touching capsules.
/// Applied once per substep to a capsule body with a capsule-capsule contact:
/// w *= 1 / (1 + CAPSULE_ROLL_DAMPING * sub_dt). Units: 1/s.
pub const CAPSULE_ROLL_DAMPING: f32 = 8.0;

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
    segment_half: f32,
    a: Vec3,
    b: Vec3,
    rotor: rotor.Rotor,
    inv_rotor: rotor.Rotor,
    m3: [9]f32,
    mt3: [9]f32,
    mass: f32,
    inv_mass: f32,
    vel: Vec3,
    ang_vel: Vec3,
    pvel: Vec3,
    pang_vel: Vec3,
    inv_inertia_body: [9]f32,
    inv_inertia_world: [9]f32,
    restitution: f32,
    friction: f32,
    grounded: bool,
};

const ContactPoint = struct {
    pos: Vec3,
    rA: Vec3,
    rB: Vec3,
    depth: f32,
    feature: u32,
    inv_kn: f32,
    inv_kt1: f32,
    inv_kt2: f32,
    rest_target: f32,
    jn: f32,
    jt1: f32,
    jt2: f32,
    pjn: f32,
};

const Manifold = struct {
    a_id: u32,
    b_id: u32,
    normal: Vec3,
    e: f32,
    mu: f32,
    t1: Vec3,
    t2: Vec3,
    count: u32,
    capsule_pair: bool,
    points: [4]ContactPoint,
};

const CacheEntry = struct {
    a_id: u32,
    b_id: u32,
    feature: u32,
    jn: f32,
    jt1: f32,
    jt2: f32,
};

var bodies: [MAX_BODIES]Body = undefined;
var n_bodies: u32 = 0;
var body_gravity: Vec3 = zero3();
var body_cap_limit: u32 = MAX_BODIES;
var body_ground_hit: [MAX_BODIES]bool = undefined;
var manifolds: [MAX_MANIFOLDS]Manifold = undefined;
var n_manifolds: u32 = 0;
var total_contact_points: u32 = 0;
var capsule_touched: [MAX_BODIES]bool = undefined;
var prev_cache: [MAX_CACHE_POINTS]CacheEntry = undefined;
var prev_cache_n: u32 = 0;
var next_cache: [MAX_CACHE_POINTS]CacheEntry = undefined;
var next_cache_n: u32 = 0;
var solver_iterations: u32 = SOLVER_ITERS_DEFAULT;
var solver_slop: f32 = SOLVER_SLOP_DEFAULT;
var solver_restitution_threshold: f32 = REST_EPS_DEFAULT;
pub var corrupt_restitution: bool = false;
pub var corrupt_sweep: bool = false;
pub var corrupt_manifold: bool = false;
pub var corrupt_warmstart: bool = false;
pub var corrupt_capsule_normal: bool = false;
pub var corrupt_capsule_order: bool = false;
pub var corrupt_suspension: bool = false;
pub var corrupt_throttle: bool = false;
pub var corrupt_capsule_roll: bool = false;
pub var sabotage_restitution_landed: bool = false;
pub var sabotage_sweep_landed: bool = false;
pub var sabotage_manifold_landed: bool = false;
pub var sabotage_warmstart_landed: bool = false;
pub var sabotage_capsule_normal_landed: bool = false;
pub var sabotage_capsule_order_landed: bool = false;
pub var sabotage_suspension_landed: bool = false;
pub var sabotage_throttle_landed: bool = false;
pub var sabotage_capsule_roll_landed: bool = false;

pub fn clearBodyCaches() void {
    prev_cache_n = 0;
    next_cache_n = 0;
    n_manifolds = 0;
    total_contact_points = 0;
}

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

fn halfAt(h: Vec3, i: u32) f32 {
    if (i == 0) return h.x;
    if (i == 1) return h.y;
    return h.z;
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

fn boxAxes(s: Shape) [3]Vec3 {
    return .{
        vec3(s.m3[0], s.m3[3], s.m3[6]),
        vec3(s.m3[1], s.m3[4], s.m3[7]),
        vec3(s.m3[2], s.m3[5], s.m3[8]),
    };
}

fn extentAlong(half: Vec3, axes: [3]Vec3, axis: Vec3) f32 {
    const x = @abs(dot3(axes[0], axis));
    const y = @abs(dot3(axes[1], axis));
    const z = @abs(dot3(axes[2], axis));
    return half.x * x + half.y * y + half.z * z;
}

fn closestOnSegment(p: Vec3, a: Vec3, b: Vec3) Vec3 {
    @setFloatMode(.strict);
    const ab = sub3(b, a);
    const den = dot3(ab, ab);
    if (den == 0.0) return a;
    const t = clampf(dot3(sub3(p, a), ab) / den, 0.0, 1.0);
    return add3(a, mul3(ab, t));
}

const SegmentPair = struct { p1: Vec3, p2: Vec3 };

fn closestSegments(a1: Vec3, b1: Vec3, a2: Vec3, b2: Vec3) SegmentPair {
    @setFloatMode(.strict);
    const d1 = sub3(b1, a1);
    const d2 = sub3(b2, a2);
    const rr = sub3(a1, a2);
    const a = dot3(d1, d1);
    const e = dot3(d2, d2);
    const f = dot3(d2, rr);
    var s: f32 = 0.0;
    var t: f32 = 0.0;
    const eps: f32 = 1e-12;
    if (a <= eps and e <= eps) return .{ .p1 = a1, .p2 = a2 };
    if (a <= eps) {
        t = clampf(f / e, 0.0, 1.0);
    } else {
        const c = dot3(d1, rr);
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
    return .{ .p1 = add3(a1, mul3(d1, s)), .p2 = add3(a2, mul3(d2, t)) };
}

// --------------------------- rotors and inertia ---------------------------

fn rotorFromYToDir(dir_in: Vec3) rotor.Rotor {
    @setFloatMode(.strict);
    const u = unit3(dir_in);
    const l2 = dot3(u, u);
    if (l2 == 0.0) return rotor.IDENTITY;
    const dy = clampf(u.y, -1.0, 1.0);
    if (dy > 0.999999) return rotor.IDENTITY;
    if (dy < -0.999999) return rotor.fromAxisAngle(1.0, 0.0, 0.0, PI_F32);
    const ax = cross3(vec3(0.0, 1.0, 0.0), u); // (uz, 0, -ux)
    const l = @sqrt(dot3(ax, ax));
    if (l < 1e-12) return rotor.IDENTITY;
    const ang = std.math.acos(dy);
    return rotor.fromAxisAngle(ax.x / l, ax.y / l, ax.z / l, ang);
}

fn diagInertia(ix: f32, iy: f32, iz: f32) [9]f32 {
    const invx: f32 = if (ix > 1e-12) 1.0 / ix else 0.0;
    const invy: f32 = if (iy > 1e-12) 1.0 / iy else 0.0;
    const invz: f32 = if (iz > 1e-12) 1.0 / iz else 0.0;
    return .{ invx, 0.0, 0.0, 0.0, invy, 0.0, 0.0, 0.0, invz };
}

fn computeInvInertiaBody(shape: BodyShape, half: Vec3, radius: f32, segment_half: f32, mass: f32) [9]f32 {
    @setFloatMode(.strict);
    switch (shape) {
        .sphere => {
            const i = 0.4 * mass * radius * radius;
            return diagInertia(i, i, i);
        },
        .box, .aabb => {
            const ix = (mass / 3.0) * (half.y * half.y + half.z * half.z);
            const iy = (mass / 3.0) * (half.x * half.x + half.z * half.z);
            const iz = (mass / 3.0) * (half.x * half.x + half.y * half.y);
            return diagInertia(ix, iy, iz);
        },
        .capsule => {
            // Capsule local axis is +Y: cylinder of half-length h plus two
            // hemispherical caps (combined mass treated as one sphere at the
            // centre with parallel-axis offset h for X/Z).
            const r = radius;
            const h = segment_half;
            const vc = PI_F32 * r * r * (2.0 * h);
            const vs = (4.0 / 3.0) * PI_F32 * r * r * r;
            const total = vc + vs;
            const mc = if (total > 0.0) mass * vc / total else 0.0;
            const ms = if (total > 0.0) mass * vs / total else mass;
            const iy = 0.5 * mc * r * r + 0.4 * ms * r * r;
            const ix = mc * (r * r / 4.0 + h * h / 3.0) + 0.4 * ms * r * r + ms * h * h;
            return diagInertia(ix, iy, ix);
        },
    }
}

fn updateBodyDerived(b: *Body) void {
    @setFloatMode(.strict);
    b.rotor = rotor.normalize(b.rotor);
    b.inv_rotor = .{ b.rotor[0], -b.rotor[1], -b.rotor[2], -b.rotor[3] };
    b.m3 = rotor.toM3(b.rotor);
    b.mt3 = transpose3(b.m3);
    if (b.shape == .capsule) {
        const up = rotor.applyPoint(b.rotor, 0.0, 1.0, 0.0);
        const off = mul3(vec3(up[0], up[1], up[2]), b.segment_half);
        b.a = sub3(b.center, off);
        b.b = add3(b.center, off);
    }
    var iw: [9]f32 = undefined;
    var r: u32 = 0;
    while (r < 3) : (r += 1) {
        var c: u32 = 0;
        while (c < 3) : (c += 1) {
            var sum: f32 = 0.0;
            var k: u32 = 0;
            while (k < 3) : (k += 1) {
                sum += b.m3[r * 3 + k] * b.inv_inertia_body[k * 3 + k] * b.m3[c * 3 + k];
            }
            iw[r * 3 + c] = sum;
        }
    }
    b.inv_inertia_world = iw;
}

fn makeBodyCommon(
    shape: BodyShape,
    center: Vec3,
    half: Vec3,
    radius: f32,
    a: Vec3,
    b: Vec3,
    r: rotor.Rotor,
    mass: f32,
    restitution: f32,
    friction: f32,
    segment_half: f32,
) Body {
    var body = Body{
        .shape = shape,
        .center = center,
        .half = half,
        .radius = radius,
        .segment_half = segment_half,
        .a = a,
        .b = b,
        .rotor = rotor.normalize(r),
        .inv_rotor = rotor.IDENTITY,
        .m3 = .{ 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0 },
        .mt3 = .{ 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0 },
        .mass = mass,
        .inv_mass = 1.0 / mass,
        .vel = zero3(),
        .ang_vel = zero3(),
        .pvel = zero3(),
        .pang_vel = zero3(),
        .inv_inertia_body = computeInvInertiaBody(shape, half, radius, segment_half, mass),
        .inv_inertia_world = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 },
        .restitution = restitution,
        .friction = friction,
        .grounded = false,
    };
    updateBodyDerived(&body);
    return body;
}

// ----------------------------- contact manifolds --------------------------

const RawPoint = struct {
    pos: Vec3,
    depth: f32,
    feature: u32,
};

const RawManifold = struct {
    normal: Vec3,
    count: u32,
    points: [4]RawPoint,
};

fn rawOne(normal: Vec3, pos: Vec3, depth: f32, feature: u32) RawManifold {
    var raw = RawManifold{ .normal = normal, .count = 0, .points = undefined };
    raw.points[0] = .{ .pos = pos, .depth = depth, .feature = feature };
    raw.count = 1;
    return raw;
}

// --- A4b multi-point capsule manifold helpers ------------------------------

const RAW_DUP_EPS2: f32 = 1e-8;
const CAPSULE_ENDPOINT_DOT_MIN: f32 = 0.95;

const RawCandidate = struct {
    pos: Vec3,
    depth: f32,
    feature: u32,
};

fn canonF32(v: f32) f32 {
    @setFloatMode(.strict);
    if (v == 0.0) return 0.0;
    return v;
}

fn canonVec3(v: Vec3) Vec3 {
    @setFloatMode(.strict);
    return vec3(canonF32(v.x), canonF32(v.y), canonF32(v.z));
}

fn rawEmpty() RawManifold {
    return RawManifold{ .normal = vec3(0.0, 1.0, 0.0), .count = 0, .points = undefined };
}

fn unitPreserve(v: Vec3, fallback: Vec3) Vec3 {
    @setFloatMode(.strict);
    const l2 = dot3(v, v);
    if (!(l2 > 1e-24) or !std.math.isFinite(l2)) return canonVec3(fallback);
    const inv = 1.0 / @sqrt(l2);
    const u = canonVec3(mul3(v, inv));
    if (!std.math.isFinite(u.x) or !std.math.isFinite(u.y) or !std.math.isFinite(u.z)) return canonVec3(fallback);
    return u;
}

fn canonicalSignUnit(v: Vec3, fallback: Vec3) Vec3 {
    @setFloatMode(.strict);
    var u = unitPreserve(v, fallback);
    if (u.x < 0.0 or (u.x == 0.0 and (u.y < 0.0 or (u.y == 0.0 and u.z < 0.0)))) {
        u = canonVec3(neg3(u));
    }
    return u;
}

fn segDir(s: Shape) Vec3 {
    @setFloatMode(.strict);
    const d = sub3(s.b, s.a);
    const l2 = dot3(d, d);
    if (!(l2 > 1e-12)) return zero3();
    return mul3(d, 1.0 / @sqrt(l2));
}

fn perpDecider(axis: Vec3, fallback: Vec3) Vec3 {
    @setFloatMode(.strict);
    const ax = @abs(axis.x);
    const ay = @abs(axis.y);
    const az = @abs(axis.z);
    var ref = vec3(1.0, 0.0, 0.0);
    if (ax <= ay and ax <= az) ref = vec3(1.0, 0.0, 0.0)
    else if (ay <= az) ref = vec3(0.0, 1.0, 0.0)
    else ref = vec3(0.0, 0.0, 1.0);
    const c3 = cross3(axis, ref);
    if (!(dot3(c3, c3) > 1e-12)) return canonVec3(fallback);
    return canonicalSignUnit(c3, fallback);
}

fn addRawCandidate(list: *[10]RawCandidate, cand_n: *u32, pos: Vec3, depth: f32, feature: u32) void {
    @setFloatMode(.strict);
    if (!(depth > 0.0) or !std.math.isFinite(depth)) return;
    const p = canonVec3(pos);
    if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y) or !std.math.isFinite(p.z)) return;
    var i: u32 = 0;
    while (i < cand_n.*) : (i += 1) {
        const dv = sub3(p, list[i].pos);
        if (dot3(dv, dv) <= RAW_DUP_EPS2) return;
    }
    if (cand_n.* >= 10) return;
    list[cand_n.*] = .{ .pos = p, .depth = depth, .feature = feature };
    cand_n.* += 1;
}

fn finishRawManifold(normal_in: Vec3, list: *[10]RawCandidate, count_in: u32) RawManifold {
    @setFloatMode(.strict);
    var raw = RawManifold{ .normal = canonVec3(normal_in), .count = 0, .points = undefined };
    var cn = count_in;
    while (cn > 4) {
        var mi: u32 = 0;
        var md = list[0].depth;
        var i: u32 = 1;
        while (i < cn) : (i += 1) {
            if (list[i].depth < md) { md = list[i].depth; mi = i; }
        }
        var j: u32 = mi;
        while (j + 1 < cn) : (j += 1) list[j] = list[j + 1];
        cn -= 1;
    }
    var i: u32 = 0;
    while (i < cn) : (i += 1) {
        raw.points[i] = .{ .pos = list[i].pos, .depth = list[i].depth, .feature = list[i].feature };
    }
    raw.count = cn;
    return raw;
}

fn capsuleCapsuleNormal(a: Shape, b: Shape, dv: Vec3, d2: f32) Vec3 {
    @setFloatMode(.strict);
    if (d2 > 1e-12) return unitPreserve(dv, vec3(0.0, 1.0, 0.0));
    const da = segDir(a);
    const db = segDir(b);
    const c3 = cross3(da, db);
    if (dot3(c3, c3) > 1e-12) return canonicalSignUnit(c3, vec3(0.0, 1.0, 0.0));
    if (dot3(da, da) > 0.5) return perpDecider(da, vec3(0.0, 1.0, 0.0));
    if (dot3(db, db) > 0.5) return perpDecider(db, vec3(0.0, 1.0, 0.0));
    return vec3(0.0, 1.0, 0.0);
}

const SphereBoxHit = struct {
    box_to_sphere: Vec3,
    pos: Vec3,
    depth: f32,
    feature: u32,
};

fn sphereBoxHit(sc: Vec3, sr: f32, box: Shape) ?SphereBoxHit {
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
        const nw = m3MulVec(box.m3, ln);
        const pw = add3(box.center, m3MulVec(box.m3, vec3(cx, cy, cz)));
        return .{ .box_to_sphere = nw, .pos = pw, .depth = sr - dist, .feature = 0 };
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
    var pl = local;
    if (axis == 0) pl.x = sign * box.half.x else if (axis == 1) pl.y = sign * box.half.y else pl.z = sign * box.half.z;
    const nw = m3MulVec(box.m3, ln);
    const pw = add3(box.center, m3MulVec(box.m3, pl));
    return .{ .box_to_sphere = nw, .pos = pw, .depth = face_d + sr, .feature = axis * 2 + (if (sign >= 0.0) @as(u32, 1) else 0) };
}

fn sphereCapsuleHit(sc: Vec3, sr: f32, cap: Shape) ?SphereBoxHit {
    @setFloatMode(.strict);
    const q = closestOnSegment(sc, cap.a, cap.b);
    const dv = sub3(sc, q);
    const sum = sr + cap.radius;
    const d2 = dot3(dv, dv);
    if (d2 > sum * sum) return null;
    const dist = @sqrt(d2);
    var n_cap_to_sphere = vec3(0.0, 1.0, 0.0);
    if (dist > 0.0) n_cap_to_sphere = mul3(dv, 1.0 / dist);
    const depth = sum - dist;
    const pos = add3(q, mul3(n_cap_to_sphere, cap.radius - depth * 0.5));
    return .{ .box_to_sphere = n_cap_to_sphere, .pos = pos, .depth = depth, .feature = 0 };
}

fn sphereSphereRaw(a: Shape, b: Shape) RawManifold {
    const dv = sub3(b.center, a.center);
    const sum = a.radius + b.radius;
    const d2 = dot3(dv, dv);
    const dist = @sqrt(d2);
    var n = vec3(0.0, 1.0, 0.0);
    if (dist > 0.0) n = mul3(dv, 1.0 / dist);
    const depth = sum - dist;
    const pos = add3(a.center, mul3(n, a.radius - depth * 0.5));
    return rawOne(n, pos, depth, 0);
}

fn sphereBoxRaw(a: Shape, b: Shape) RawManifold {
    const h = sphereBoxHit(a.center, a.radius, b) orelse return RawManifold{ .normal = vec3(0.0, 1.0, 0.0), .count = 0, .points = undefined };
    const n = neg3(h.box_to_sphere);
    if (h.feature == 0) return rawOne(n, h.pos, h.depth, 0);
    return rawOne(n, h.pos, h.depth, h.feature);
}

fn boxSphereRaw(a: Shape, b: Shape) RawManifold {
    const h = sphereBoxHit(b.center, b.radius, a) orelse return RawManifold{ .normal = vec3(0.0, 1.0, 0.0), .count = 0, .points = undefined };
    return rawOne(h.box_to_sphere, h.pos, h.depth, h.feature);
}

fn sphereCapsuleRaw(a: Shape, b: Shape) RawManifold {
    const h = sphereCapsuleHit(a.center, a.radius, b) orelse return RawManifold{ .normal = vec3(0.0, 1.0, 0.0), .count = 0, .points = undefined };
    return rawOne(neg3(h.box_to_sphere), h.pos, h.depth, 0);
}

fn capsuleSphereRaw(a: Shape, b: Shape) RawManifold {
    const h = sphereCapsuleHit(b.center, b.radius, a) orelse return RawManifold{ .normal = vec3(0.0, 1.0, 0.0), .count = 0, .points = undefined };
    return rawOne(h.box_to_sphere, h.pos, h.depth, 0);
}

fn supportPoint(box: Shape, dir: Vec3) Vec3 {
    @setFloatMode(.strict);
    const ax = boxAxes(box);
    var p = box.center;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const s: f32 = if (dot3(ax[i], dir) >= 0.0) halfAt(box.half, i) else -halfAt(box.half, i);
        p = add3(p, mul3(ax[i], s));
    }
    return p;
}

fn clipPolyPlane(poly: *[16]Vec3, count_in: u32, pn: Vec3, limit: f32) u32 {
    @setFloatMode(.strict);
    if (count_in == 0) return 0;
    var out: [16]Vec3 = undefined;
    var m: u32 = 0;
    var i: u32 = 0;
    while (i < count_in) : (i += 1) {
        const p = poly[i];
        const q = poly[(i + 1) % count_in];
        const dp = dot3(p, pn) - limit;
        const dq = dot3(q, pn) - limit;
        const inp = dp <= 0.0;
        const inq = dq <= 0.0;
        if (inp and inq) {
            if (m < 16) { out[m] = q; m += 1; }
        } else if (inp and !inq) {
            const den = dp - dq;
            const t = if (den != 0.0) dp / den else 0.0;
            if (m < 16) { out[m] = add3(p, mul3(sub3(q, p), t)); m += 1; }
        } else if (!inp and inq) {
            const den = dp - dq;
            const t = if (den != 0.0) dp / den else 0.0;
            if (m < 16) { out[m] = add3(p, mul3(sub3(q, p), t)); m += 1; }
            if (m < 16) { out[m] = q; m += 1; }
        }
    }
    var j: u32 = 0;
    while (j < m) : (j += 1) poly[j] = out[j];
    return m;
}

fn boxBoxRaw(a: Shape, b: Shape) ?RawManifold {
    @setFloatMode(.strict);
    const axesA = boxAxes(a);
    const axesB = boxAxes(b);
    var axes: [15]Vec3 = undefined;
    axes[0] = axesA[0];
    axes[1] = axesA[1];
    axes[2] = axesA[2];
    axes[3] = axesB[0];
    axes[4] = axesB[1];
    axes[5] = axesB[2];
    var ai: u32 = 0;
    while (ai < 3) : (ai += 1) {
        var bi: u32 = 0;
        while (bi < 3) : (bi += 1) {
            axes[6 + ai * 3 + bi] = cross3(axesA[ai], axesB[bi]);
        }
    }
    const d = sub3(b.center, a.center);
    var best_ov: f32 = INF;
    var best_kind: u32 = 0; // 0 face A, 1 face B, 2 cross
    var best_idx: u32 = 0;
    var best_axis = vec3(0.0, 1.0, 0.0);
    var k: u32 = 0;
    while (k < 15) : (k += 1) {
        const raw = axes[k];
        const l2 = dot3(raw, raw);
        if (l2 < 1e-12) continue;
        const axis = mul3(raw, 1.0 / @sqrt(l2));
        const da = dot3(d, axis);
        const ov = extentAlong(a.half, axesA, axis) + extentAlong(b.half, axesB, axis) - @abs(da);
        if (ov <= 0.0) return null;
        // Small tie tolerance: keep the earlier (A-face-first) reference so
        // nearly aligned faces do not flip reference face/feature each frame.
        if (ov < best_ov - 1e-4) {
            best_ov = ov;
            best_axis = if (da >= 0.0) axis else neg3(axis);
            if (k < 3) {
                best_kind = 0;
                best_idx = k;
            } else if (k < 6) {
                best_kind = 1;
                best_idx = k - 3;
            } else {
                best_kind = 2;
                best_idx = k - 6;
            }
        }
    }
    const n = best_axis; // unit from A to B
    if (best_kind == 2) {
        const pa = supportPoint(a, n);
        const pb = supportPoint(b, neg3(n));
        const pos = mul3(add3(pa, pb), 0.5);
        return rawOne(n, pos, best_ov, 0x100 + best_idx);
    }
    const ref_is_a = best_kind == 0;
    const ref = if (ref_is_a) a else b;
    const inc = if (ref_is_a) b else a;
    const ref_axes = if (ref_is_a) axesA else axesB;
    const inc_axes = if (ref_is_a) axesB else axesA;
    const ref_n = if (ref_is_a) n else neg3(n);
    const ref_axis = ref_axes[best_idx];
    const rsign: f32 = if (dot3(ref_axis, ref_n) >= 0.0) 1.0 else -1.0;
    const j = (best_idx + 1) % 3;
    const kk = (best_idx + 2) % 3;
    const u = ref_axes[j];
    const v = ref_axes[kk];
    const eu = halfAt(ref.half, j);
    const ev = halfAt(ref.half, kk);
    const fc = add3(ref.center, mul3(ref_axis, rsign * halfAt(ref.half, best_idx)));
    var poly: [16]Vec3 = undefined;
    const combos = [4][2]f32{
        .{ 1.0, 1.0 },
        .{ -1.0, 1.0 },
        .{ -1.0, -1.0 },
        .{ 1.0, -1.0 },
    };
    var pi: u32 = 0;
    while (pi < 4) : (pi += 1) {
        const c = combos[pi];
        poly[pi] = add3(fc, add3(mul3(u, eu * c[0]), mul3(v, ev * c[1])));
    }
    var pt_count: u32 = 4;
    // Incident face: most anti-parallel to the reference face normal.
    var ii: u32 = 0;
    var max_abs = @abs(dot3(inc_axes[0], ref_n));
    const d1i = @abs(dot3(inc_axes[1], ref_n));
    if (d1i > max_abs) { max_abs = d1i; ii = 1; }
    const d2i = @abs(dot3(inc_axes[2], ref_n));
    if (d2i > max_abs) { max_abs = d2i; ii = 2; }
    const inc_axis = inc_axes[ii];
    const isign: f32 = if (dot3(inc_axis, ref_n) <= 0.0) 1.0 else -1.0;
    const inc_n = mul3(inc_axis, isign);
    const iu_idx = (ii + 1) % 3;
    const iv_idx = (ii + 2) % 3;
    const iu = inc_axes[iu_idx];
    const iv = inc_axes[iv_idx];
    const h1 = halfAt(inc.half, iu_idx);
    const h2 = halfAt(inc.half, iv_idx);
    const ic = add3(inc.center, mul3(inc_n, halfAt(inc.half, ii)));
    pi = 0;
    while (pi < 4) : (pi += 1) {
        const c = combos[pi];
        poly[pi] = add3(ic, add3(mul3(iu, h1 * c[0]), mul3(iv, h2 * c[1])));
    }
    pt_count = 4;
    pt_count = clipPolyPlane(&poly, pt_count, u, dot3(fc, u) + eu);
    pt_count = clipPolyPlane(&poly, pt_count, neg3(u), -dot3(fc, u) + eu);
    pt_count = clipPolyPlane(&poly, pt_count, v, dot3(fc, v) + ev);
    pt_count = clipPolyPlane(&poly, pt_count, neg3(v), -dot3(fc, v) + ev);
    var raw = RawManifold{ .normal = n, .count = 0, .points = undefined };
    const ref_feat: u32 = ((if (ref_is_a) best_idx else 3 + best_idx) * 2 + (if (rsign >= 0.0) @as(u32, 1) else 0));
    pi = 0;
    while (pi < pt_count) : (pi += 1) {
        const p = poly[pi];
        const depth = dot3(sub3(fc, p), ref_n);
        if (depth > 0.0) {
            if (raw.count < 4) {
                raw.points[raw.count] = .{ .pos = p, .depth = depth, .feature = ref_feat * 4 + raw.count };
                raw.count += 1;
            } else {
                var mi: u32 = 0;
                var md = raw.points[0].depth;
                var q: u32 = 1;
                while (q < 4) : (q += 1) {
                    if (raw.points[q].depth < md) { md = raw.points[q].depth; mi = q; }
                }
                if (depth > md) {
                    raw.points[mi] = .{ .pos = p, .depth = depth, .feature = ref_feat * 4 + mi };
                }
            }
        }
    }
    if (raw.count == 0) {
        const pa = supportPoint(a, n);
        const pb = supportPoint(b, neg3(n));
        const pos = mul3(add3(pa, pb), 0.5);
        return rawOne(n, pos, best_ov, ref_feat * 4);
    }
    return raw;
}

fn pointBoxDist2(p: Vec3, box: Shape) f32 {
    @setFloatMode(.strict);
    const local = m3MulVec(box.mt3, sub3(p, box.center));
    const dx = local.x - clampf(local.x, -box.half.x, box.half.x);
    const dy = local.y - clampf(local.y, -box.half.y, box.half.y);
    const dz = local.z - clampf(local.z, -box.half.z, box.half.z);
    return dx * dx + dy * dy + dz * dz;
}

const BoxCapPointHit = struct {
    normal: Vec3, // box -> capsule
    pos: Vec3,
    depth: f32,
};

fn boxCapsulePointHit(box: Shape, p: Vec3, radius: f32) ?BoxCapPointHit {
    @setFloatMode(.strict);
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
        if (dist > radius) return null;
        const depth = radius - dist;
        if (!(depth > 0.0)) return null;
        const ln = vec3(dx / dist, dy / dist, dz / dist);
        const nw = canonVec3(m3MulVec(box.m3, ln));
        const pos = canonVec3(add3(p, mul3(nw, -(radius - depth * 0.5))));
        return .{ .normal = nw, .pos = pos, .depth = depth };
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
    var pl = local;
    if (axis == 0) pl.x = sign * box.half.x else if (axis == 1) pl.y = sign * box.half.y else pl.z = sign * box.half.z;
    const nw = canonVec3(m3MulVec(box.m3, ln));
    const pw = canonVec3(add3(box.center, m3MulVec(box.m3, pl)));
    return .{ .normal = nw, .pos = pw, .depth = face_d + radius };
}

fn boxCapsuleRaw(box: Shape, cap: Shape) RawManifold {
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
    var cands: [10]RawCandidate = undefined;
    var cand_n: u32 = 0;
    const main_hit = boxCapsulePointHit(box, p, cap.radius);
    var normal = vec3(0.0, 1.0, 0.0);
    var have_normal = false;
    if (main_hit) |h| {
        normal = h.normal;
        have_normal = true;
    }
    // Exact endpoint projections come first so a flat capsule's two support
    // points are the exact segment ends (the ternary main point can differ
    // from an end by a a few last bits and break left/right symmetry).
    const ends = [2]Vec3{ cap.a, cap.b };
    var ei: u32 = 0;
    while (ei < 2) : (ei += 1) {
        const h = boxCapsulePointHit(box, ends[ei], cap.radius) orelse continue;
        if (have_normal) {
            if (dot3(h.normal, normal) < CAPSULE_ENDPOINT_DOT_MIN) continue;
        } else {
            normal = h.normal;
            have_normal = true;
        }
        addRawCandidate(&cands, &cand_n, h.pos, h.depth, 1 + ei);
    }
    // Segment/box-plane crossings: where the capsule segment crosses a box
    // slab boundary (for example, a horizontal capsule overhanging a box
    // edge), add the contact projected there. Without this a flat capsule
    // gets contacts only at its ends and misses the box edge under its span.
    const la = m3MulVec(box.mt3, sub3(cap.a, box.center));
    const lb = m3MulVec(box.mt3, sub3(cap.b, box.center));
    var axis_i: u32 = 0;
    while (axis_i < 3) : (axis_i += 1) {
        const al: f32 = if (axis_i == 0) la.x else if (axis_i == 1) la.y else la.z;
        const bl: f32 = if (axis_i == 0) lb.x else if (axis_i == 1) lb.y else lb.z;
        const den = bl - al;
        if (@abs(den) > 1e-9) {
            const hl = halfAt(box.half, axis_i);
            var si: u32 = 0;
            while (si < 2) : (si += 1) {
                const plane: f32 = if (si == 0) -hl else hl;
                const tc = (plane - al) / den;
                if (tc > 0.0 and tc < 1.0) {
                    const pc = add3(cap.a, mul3(ab, tc));
                    if (boxCapsulePointHit(box, pc, cap.radius)) |h| {
                        if (have_normal) {
                            if (dot3(h.normal, normal) < CAPSULE_ENDPOINT_DOT_MIN) continue;
                        } else {
                            normal = h.normal;
                            have_normal = true;
                        }
                        addRawCandidate(&cands, &cand_n, h.pos, h.depth, 3 + axis_i * 2 + si);
                    }
                }
            }
        }
    }
    // Main closest point is last: exact endpoint/edge candidates win dedupe.
    if (main_hit) |h| addRawCandidate(&cands, &cand_n, h.pos, h.depth, 0);
    if (cand_n == 0) return rawEmpty();
    return finishRawManifold(normal, &cands, cand_n);
}

fn capsuleBoxRaw(a: Shape, b: Shape) RawManifold {
    var r = boxCapsuleRaw(b, a);
    if (r.count > 0) r.normal = canonVec3(neg3(r.normal));
    return r;
}

fn capsuleCapsuleRaw(a: Shape, b: Shape) RawManifold {
    // A4b: closest segment pair plus endpoint projections onto the other
    // axis. All candidates share one A -> B normal; endpoint normals that
    // deviate from it by more than the threshold are corner noise and drop.
    @setFloatMode(.strict);
    const sp = closestSegments(a.a, a.b, b.a, b.b);
    const dv = sub3(sp.p2, sp.p1);
    const sum = a.radius + b.radius;
    const d2 = dot3(dv, dv);
    if (d2 > sum * sum) return rawEmpty();
    const dist = @sqrt(d2);
    const n = capsuleCapsuleNormal(a, b, dv, d2); // A -> B, unit, no -0
    var cands: [10]RawCandidate = undefined;
    var cand_n: u32 = 0;
    const main_depth = sum - dist;
    if (main_depth > 0.0) {
        const main_pos = add3(sp.p1, mul3(n, a.radius - main_depth * 0.5));
        addRawCandidate(&cands, &cand_n, main_pos, main_depth, 0);
    }
    // Endpoint spheres of A projected onto B's segment (A -> B normal).
    const a_ends = [2]Vec3{ a.a, a.b };
    var ai: u32 = 0;
    while (ai < 2) : (ai += 1) {
        const e = a_ends[ai];
        const q = closestOnSegment(e, b.a, b.b);
        const dvec = sub3(q, e);
        const dd2 = dot3(dvec, dvec);
        if (dd2 > sum * sum) continue;
        var ne = n;
        var de = sum;
        if (dd2 > 1e-12) {
            const dl = @sqrt(dd2);
            ne = unitPreserve(dvec, n);
            de = sum - dl;
        }
        if (!(de > 0.0) or dot3(ne, n) < CAPSULE_ENDPOINT_DOT_MIN) continue;
        const pos = add3(e, mul3(ne, a.radius - de * 0.5));
        addRawCandidate(&cands, &cand_n, pos, de, 1 + ai);
    }
    // Endpoint spheres of B projected onto A's segment (A -> B normal).
    const b_ends = [2]Vec3{ b.a, b.b };
    var bi: u32 = 0;
    while (bi < 2) : (bi += 1) {
        const e = b_ends[bi];
        const q = closestOnSegment(e, a.a, a.b);
        const dvec = sub3(e, q);
        const dd2 = dot3(dvec, dvec);
        if (dd2 > sum * sum) continue;
        var ne = n;
        var de = sum;
        if (dd2 > 1e-12) {
            const dl = @sqrt(dd2);
            ne = unitPreserve(dvec, n);
            de = sum - dl;
        }
        if (!(de > 0.0) or dot3(ne, n) < CAPSULE_ENDPOINT_DOT_MIN) continue;
        const pos = add3(q, mul3(ne, a.radius - de * 0.5));
        addRawCandidate(&cands, &cand_n, pos, de, 3 + bi);
    }
    if (cand_n == 0) return rawEmpty();
    var raw = finishRawManifold(n, &cands, cand_n);
    if (corrupt_capsule_normal) {
        sabotage_capsule_normal_landed = true;
        raw.normal = canonVec3(neg3(raw.normal));
    }
    if (corrupt_capsule_order and raw.count > 1) {
        sabotage_capsule_order_landed = true;
        var l: u32 = 0;
        var r: u32 = raw.count - 1;
        while (l < r) : (l += 1) {
            const tmp = raw.points[l];
            raw.points[l] = raw.points[r];
            raw.points[r] = tmp;
            r -= 1;
        }
    }
    return raw;
}

fn rawManifoldForPair(a: Shape, b: Shape) RawManifold {
    @setFloatMode(.strict);
    switch (a.tag) {
        .sphere => switch (b.tag) {
            .sphere => return sphereSphereRaw(a, b),
            .box => return sphereBoxRaw(a, b),
            .capsule => return sphereCapsuleRaw(a, b),
        },
        .box => switch (b.tag) {
            .sphere => return boxSphereRaw(a, b),
            .box => return boxBoxRaw(a, b) orelse RawManifold{ .normal = vec3(0.0, 1.0, 0.0), .count = 0, .points = undefined },
            .capsule => return boxCapsuleRaw(a, b),
        },
        .capsule => switch (b.tag) {
            .sphere => return capsuleSphereRaw(a, b),
            .box => return capsuleBoxRaw(a, b),
            .capsule => return capsuleCapsuleRaw(a, b),
        },
    }
}

fn addRawManifold(a_id: u32, b_id: u32, raw: RawManifold, center_a: Vec3, center_b: Vec3, capsule_pair: bool) void {
    @setFloatMode(.strict);
    if (raw.count == 0 or n_manifolds >= MAX_MANIFOLDS) return;
    var rcount = raw.count;
    if (corrupt_manifold and rcount > 1) {
        sabotage_manifold_landed = true;
        rcount = 1;
    }
    var m = Manifold{
        .a_id = a_id,
        .b_id = b_id,
        .normal = raw.normal,
        .e = 0.0,
        .mu = 0.0,
        .t1 = zero3(),
        .t2 = zero3(),
        .count = 0,
        .capsule_pair = capsule_pair,
        .points = undefined,
    };
    var k: u32 = 0;
    while (k < rcount) : (k += 1) {
        const rp = raw.points[k];
        if (rp.depth <= 0.0) continue;
        var p: ContactPoint = undefined;
        p.pos = rp.pos;
        p.rA = sub3(rp.pos, center_a);
        p.rB = sub3(rp.pos, center_b);
        p.depth = rp.depth;
        p.feature = rp.feature;
        p.inv_kn = 0.0;
        p.inv_kt1 = 0.0;
        p.inv_kt2 = 0.0;
        p.rest_target = 0.0;
        p.jn = 0.0;
        p.jt1 = 0.0;
        p.jt2 = 0.0;
        p.pjn = 0.0;
        m.points[m.count] = p;
        m.count += 1;
        total_contact_points += 1;
    }
    if (m.count > 0) {
        manifolds[n_manifolds] = m;
        n_manifolds += 1;
    }
}

// ----------------------------- contact building ---------------------------

fn buildContactManifolds() void {
    @setFloatMode(.strict);
    n_manifolds = 0;
    total_contact_points = 0;
    var i: u32 = 0;
    while (i < n_bodies) : (i += 1) {
        const ba = &bodies[i];
        const sa = shapeOfBody(ba);
        const abox = shapeAabb(sa);
        // Body-body partners first in (a id, b id) order: b ids are < STATIC_ID_BASE.
        var j: u32 = i + 1;
        while (j < n_bodies) : (j += 1) {
            const bb = &bodies[j];
            const sb = shapeOfBody(bb);
            const bbox = shapeAabb(sb);
            if (abox.max.x < bbox.min.x - BROAD_EPS or abox.min.x > bbox.max.x + BROAD_EPS or
                abox.max.y < bbox.min.y - BROAD_EPS or abox.min.y > bbox.max.y + BROAD_EPS or
                abox.max.z < bbox.min.z - BROAD_EPS or abox.min.z > bbox.max.z + BROAD_EPS) continue;
            const raw = rawManifoldForPair(sa, sb);
            addRawManifold(i, j, raw, ba.center, bb.center, sa.tag == .capsule and sb.tag == .capsule);
        }
        // Static colliders in ascending collider id (encoded ids > every body id).
        gatherAabb(abox.min, abox.max);
        var w: u32 = 0;
        while (w < cand_bits.len) : (w += 1) {
            var bits = cand_bits[w];
            while (bits != 0) {
                const bit = @ctz(bits);
                bits &= bits - 1;
                const sid = w * 64 + bit;
                if (sid >= n_colliders) continue;
                const cs = shapeOfCollider(&colliders[sid]);
                const raw = rawManifoldForPair(sa, cs);
                addRawManifold(i, STATIC_ID_BASE + sid, raw, ba.center, cs.center, sa.tag == .capsule and cs.tag == .capsule);
            }
        }
    }
}

fn tangentBasis(n: Vec3) struct { t1: Vec3, t2: Vec3 } {
    @setFloatMode(.strict);
    const ax = @abs(n.x);
    const ay = @abs(n.y);
    const az = @abs(n.z);
    var ref = vec3(1.0, 0.0, 0.0);
    if (ax <= ay and ax <= az) ref = vec3(1.0, 0.0, 0.0)
    else if (ay <= az) ref = vec3(0.0, 1.0, 0.0)
    else ref = vec3(0.0, 0.0, 1.0);
    var t1 = cross3(n, ref);
    const l2 = dot3(t1, t1);
    if (l2 < 1e-12) {
        t1 = vec3(0.0, 1.0, 0.0);
    } else {
        t1 = mul3(t1, 1.0 / @sqrt(l2));
    }
    const t2 = cross3(n, t1);
    return .{ .t1 = t1, .t2 = t2 };
}

fn bodyAt(id: u32) ?*Body {
    if (id < n_bodies) return &bodies[id];
    return null;
}

fn pointVelocity(b: *const Body, r: Vec3) Vec3 {
    return add3(b.vel, cross3(b.ang_vel, r));
}

fn relativeVelocityAt(a: *Body, b: ?*Body, rA: Vec3, rB: Vec3) Vec3 {
    var rel = pointVelocity(a, rA);
    if (b) |bb| rel = sub3(rel, pointVelocity(bb, rB));
    return rel;
}

fn pseudoPointVelocity(b: *const Body, r: Vec3) Vec3 {
    return add3(b.pvel, cross3(b.pang_vel, r));
}

fn relativePseudoVelocityAt(a: *Body, b: ?*Body, rA: Vec3, rB: Vec3) Vec3 {
    var rel = pseudoPointVelocity(a, rA);
    if (b) |bb| rel = sub3(rel, pseudoPointVelocity(bb, rB));
    return rel;
}

fn effectiveInvMass(a: *Body, b: ?*Body, rA: Vec3, rB: Vec3, dir: Vec3) f32 {
    @setFloatMode(.strict);
    var k = a.inv_mass;
    if (b) |bb| k += bb.inv_mass;
    const raxn = cross3(rA, dir);
    const ia = m3MulVec(a.inv_inertia_world, raxn);
    k += dot3(cross3(ia, rA), dir);
    if (b) |bb| {
        const rbxn = cross3(rB, dir);
        const ib = m3MulVec(bb.inv_inertia_world, rbxn);
        k += dot3(cross3(ib, rB), dir);
    }
    if (k < 1e-12) return 0.0;
    return 1.0 / k;
}

fn applyVelocityImpulsePair(a: *Body, b: ?*Body, rA: Vec3, rB: Vec3, impulse_on_b: Vec3) void {
    @setFloatMode(.strict);
    const on_a = neg3(impulse_on_b);
    a.vel = add3(a.vel, mul3(on_a, a.inv_mass));
    a.ang_vel = add3(a.ang_vel, m3MulVec(a.inv_inertia_world, cross3(rA, on_a)));
    if (b) |bb| {
        bb.vel = add3(bb.vel, mul3(impulse_on_b, bb.inv_mass));
        bb.ang_vel = add3(bb.ang_vel, m3MulVec(bb.inv_inertia_world, cross3(rB, impulse_on_b)));
    }
}

fn applyPseudoImpulsePair(a: *Body, b: ?*Body, rA: Vec3, rB: Vec3, impulse_on_b: Vec3) void {
    @setFloatMode(.strict);
    const on_a = neg3(impulse_on_b);
    a.pvel = add3(a.pvel, mul3(on_a, a.inv_mass));
    a.pang_vel = add3(a.pang_vel, m3MulVec(a.inv_inertia_world, cross3(rA, on_a)));
    if (b) |bb| {
        bb.pvel = add3(bb.pvel, mul3(impulse_on_b, bb.inv_mass));
        bb.pang_vel = add3(bb.pang_vel, m3MulVec(bb.inv_inertia_world, cross3(rB, impulse_on_b)));
    }
}

fn cacheFind(cache: []const CacheEntry, a_id: u32, b_id: u32, feature: u32) ?CacheEntry {
    var i: u32 = 0;
    while (i < cache.len) : (i += 1) {
        if (cache[i].a_id == a_id and cache[i].b_id == b_id and cache[i].feature == feature) return cache[i];
    }
    return null;
}

fn prepareManifolds() void {
    @setFloatMode(.strict);
    var mi: u32 = 0;
    while (mi < n_manifolds) : (mi += 1) {
        const m = &manifolds[mi];
        const a = &bodies[m.a_id];
        const bb = bodyAt(m.b_id);
        m.e = if (bb) |b| @max(a.restitution, b.restitution) else a.restitution;
        m.mu = if (bb) |b| @sqrt(a.friction * b.friction) else a.friction;
        const tb = tangentBasis(m.normal);
        m.t1 = tb.t1;
        m.t2 = tb.t2;
        // Grounded contact marking from the manifold normal (A -> B).
        if (m.normal.y <= -(1.0 - GROUND_NY_EPS)) body_ground_hit[m.a_id] = true;
        if (m.b_id < n_bodies and m.normal.y >= 1.0 - GROUND_NY_EPS) body_ground_hit[m.b_id] = true;
        var pi: u32 = 0;
        while (pi < m.count) : (pi += 1) {
            const p = &m.points[pi];
            p.inv_kn = effectiveInvMass(a, bb, p.rA, p.rB, m.normal);
            p.inv_kt1 = effectiveInvMass(a, bb, p.rA, p.rB, m.t1);
            p.inv_kt2 = effectiveInvMass(a, bb, p.rA, p.rB, m.t2);
            const rel = relativeVelocityAt(a, bb, p.rA, p.rB);
            const vn0 = dot3(rel, m.normal);
            var e = m.e;
            if (corrupt_restitution and e > 0.0 and vn0 > solver_restitution_threshold) {
                sabotage_restitution_landed = true;
                e = 0.0;
            }
            p.rest_target = if (vn0 > solver_restitution_threshold and e > 0.0) -e * vn0 else 0.0;
            p.jn = 0.0;
            p.jt1 = 0.0;
            p.jt2 = 0.0;
            p.pjn = 0.0;
        }
    }
}

fn warmStartManifolds() void {
    @setFloatMode(.strict);
    var mi: u32 = 0;
    while (mi < n_manifolds) : (mi += 1) {
        const m = &manifolds[mi];
        const a = &bodies[m.a_id];
        const bb = bodyAt(m.b_id);
        var pi: u32 = 0;
        while (pi < m.count) : (pi += 1) {
            const p = &m.points[pi];
            if (cacheFind(prev_cache[0..prev_cache_n], m.a_id, m.b_id, p.feature)) |ce| {
                if (corrupt_warmstart) {
                    sabotage_warmstart_landed = true;
                    // Corrupted warm start: drop the cached impulse instead of
                    // applying it, leaving p.jn/jt at zero.
                } else {
                    p.jn = ce.jn;
                    p.jt1 = ce.jt1;
                    p.jt2 = ce.jt2;
                    const j_on_b = add3(add3(mul3(m.normal, p.jn), mul3(m.t1, p.jt1)), mul3(m.t2, p.jt2));
                    applyVelocityImpulsePair(a, bb, p.rA, p.rB, j_on_b);
                }
            }
        }
    }
}

/// v1.0 S2 — capsule-on-capsule rolling resistance. A touching capsule body
/// loses angular velocity by the documented coefficient once per substep;
/// sabotage skips the damping and records that it landed.
fn applyCapsuleRollingDamping(sub_dt: f32) void {
    @setFloatMode(.strict);
    var mi: u32 = 0;
    while (mi < n_manifolds) : (mi += 1) {
        const m = &manifolds[mi];
        if (!m.capsule_pair) continue;
        if (m.a_id < n_bodies) capsule_touched[m.a_id] = true;
        if (m.b_id < n_bodies) capsule_touched[m.b_id] = true;
    }
    if (corrupt_capsule_roll) {
        sabotage_capsule_roll_landed = true;
        return;
    }
    const scale: f32 = 1.0 / (1.0 + CAPSULE_ROLL_DAMPING * sub_dt);
    var i: u32 = 0;
    while (i < n_bodies) : (i += 1) {
        if (capsule_touched[i]) {
            bodies[i].ang_vel = mul3(bodies[i].ang_vel, scale);
            capsule_touched[i] = false;
        }
    }
}

fn solveVelocityIterations() void {
    @setFloatMode(.strict);
    var it: u32 = 0;
    while (it < solver_iterations) : (it += 1) {
        var mi: u32 = 0;
        while (mi < n_manifolds) : (mi += 1) {
            const m = &manifolds[mi];
            const a = &bodies[m.a_id];
            const bb = bodyAt(m.b_id);
            var pi: u32 = 0;
            while (pi < m.count) : (pi += 1) {
                const p = &m.points[pi];
                // Normal constraint.
                const rel_n = relativeVelocityAt(a, bb, p.rA, p.rB);
                const vn = dot3(rel_n, m.normal);
                const djn = (vn - p.rest_target) * p.inv_kn;
                const new_jn = @max(0.0, p.jn + djn);
                const apply_jn = new_jn - p.jn;
                p.jn = new_jn;
                applyVelocityImpulsePair(a, bb, p.rA, p.rB, mul3(m.normal, apply_jn));
                // Tangent friction directions.
                const lim = m.mu * p.jn;
                const rel_t1 = relativeVelocityAt(a, bb, p.rA, p.rB);
                const vt1 = dot3(rel_t1, m.t1);
                const djt1 = vt1 * p.inv_kt1;
                const new_jt1 = clampf(p.jt1 + djt1, -lim, lim);
                const apply_jt1 = new_jt1 - p.jt1;
                p.jt1 = new_jt1;
                applyVelocityImpulsePair(a, bb, p.rA, p.rB, mul3(m.t1, apply_jt1));
                const rel_t2 = relativeVelocityAt(a, bb, p.rA, p.rB);
                const vt2 = dot3(rel_t2, m.t2);
                const djt2 = vt2 * p.inv_kt2;
                const new_jt2 = clampf(p.jt2 + djt2, -lim, lim);
                const apply_jt2 = new_jt2 - p.jt2;
                p.jt2 = new_jt2;
                applyVelocityImpulsePair(a, bb, p.rA, p.rB, mul3(m.t2, apply_jt2));
            }
        }
    }
}

fn buildNextCache() void {
    @setFloatMode(.strict);
    next_cache_n = 0;
    var mi: u32 = 0;
    while (mi < n_manifolds) : (mi += 1) {
        const m = &manifolds[mi];
        var pi: u32 = 0;
        while (pi < m.count) : (pi += 1) {
            if (next_cache_n >= MAX_CACHE_POINTS) return;
            const p = &m.points[pi];
            next_cache[next_cache_n] = .{
                .a_id = m.a_id,
                .b_id = m.b_id,
                .feature = p.feature,
                .jn = p.jn,
                .jt1 = p.jt1,
                .jt2 = p.jt2,
            };
            next_cache_n += 1;
        }
    }
}

fn copyNextCacheToPrev() void {
    var i: u32 = 0;
    while (i < next_cache_n) : (i += 1) prev_cache[i] = next_cache[i];
    prev_cache_n = next_cache_n;
}

fn solvePositionsSplit(sub_dt: f32) void {
    @setFloatMode(.strict);
    if (sub_dt <= 0.0) return;
    var it: u32 = 0;
    while (it < POS_ITERS) : (it += 1) {
        var mi: u32 = 0;
        while (mi < n_manifolds) : (mi += 1) {
            const m = &manifolds[mi];
            const a = &bodies[m.a_id];
            const bb = bodyAt(m.b_id);
            var pi: u32 = 0;
            while (pi < m.count) : (pi += 1) {
                const p = &m.points[pi];
                const pen = p.depth - solver_slop;
                if (pen <= 0.0) continue;
                const bias = POS_BETA * pen / sub_dt;
                const rel_p = relativePseudoVelocityAt(a, bb, p.rA, p.rB);
                const pvn = dot3(rel_p, m.normal);
                const dp = (pvn + bias) * p.inv_kn;
                const new_pjn = @max(0.0, p.pjn + dp);
                const apply_dp = new_pjn - p.pjn;
                p.pjn = new_pjn;
                applyPseudoImpulsePair(a, bb, p.rA, p.rB, mul3(m.normal, apply_dp));
            }
        }
    }
    var i: u32 = 0;
    while (i < n_bodies) : (i += 1) {
        const b = &bodies[i];
        b.center = add3(b.center, mul3(b.pvel, sub_dt));
        integrateRotorBody(b, b.pang_vel, sub_dt);
        updateBodyDerived(b);
        b.pvel = zero3();
        b.pang_vel = zero3();
    }
}

// ------------------------------ body helpers ------------------------------

fn integrateRotorBody(b: *Body, omega: Vec3, dt: f32) void {
    @setFloatMode(.strict);
    const l2 = dot3(omega, omega);
    if (l2 <= 0.0) return;
    const l = @sqrt(l2);
    const r = rotor.fromAxisAngle(omega.x / l, omega.y / l, omega.z / l, l * dt);
    b.rotor = rotor.compose(r, b.rotor);
}

fn bodyMinExtent(b: *const Body) f32 {
    return switch (b.shape) {
        .sphere, .capsule => b.radius,
        .box, .aabb => @min(b.half.x, @min(b.half.y, b.half.z)),
    };
}

// ===========================================================================
// Slice 7 — joints, CCD and trigger volumes (bounded deterministic solver).
// All state is module statics like the rest of phys3d; hashState() folds the
// Slice 7 state into the engine state hash only while a joint or trigger is
// active, so legacy physics carts and all pre-Slice-7 goldens are unchanged.
// ===========================================================================

pub const MAX_JOINTS: u32 = 128;
pub const MAX_TRIGGERS: u32 = 128;
/// Fixed joint solver iteration count per substep. Hashed in hashState().
pub const JOINT_ITERS: u32 = 8;
/// Speed threshold (world units/second) for the swept CCD test.
pub const CCD_SPEED_THRESHOLD: f32 = 50.0;
const JOINT_BETA: f32 = 0.35;
const CCD_SKIN: f32 = 0.001;

pub const JointKind = enum(u8) { hinge = 0, slider = 1, spring = 2, distance = 3, ball = 4 };

pub const Joint = struct {
    kind: JointKind,
    a: i32,
    b: i32,
    anchor_a: Vec3,
    anchor_b: Vec3,
    axis: Vec3,
    lower: f32,
    upper: f32,
    motor_speed: f32,
    motor_force: f32,
    stiffness: f32,
    damping: f32,
    length: f32,
    measure: f32,
    impulse: f32,
    limit_hit: bool,
};

pub const Trigger = struct {
    min: Vec3,
    max: Vec3,
};

var joints: [MAX_JOINTS]Joint = undefined;
var n_joints: u32 = 0;
var triggers: [MAX_TRIGGERS]Trigger = undefined;
var n_triggers: u32 = 0;
var trigger_inside: [MAX_TRIGGERS]bool = [_]bool{false} ** MAX_TRIGGERS;
var trigger_enter: [MAX_TRIGGERS]f32 = [_]f32{0.0} ** MAX_TRIGGERS;
var trigger_stay: [MAX_TRIGGERS]f32 = [_]f32{0.0} ** MAX_TRIGGERS;
var trigger_exit: [MAX_TRIGGERS]f32 = [_]f32{0.0} ** MAX_TRIGGERS;
var trigger_seen_sweep: [MAX_TRIGGERS]bool = [_]bool{false} ** MAX_TRIGGERS;
var ccd_sweep_hits: u32 = 0;
pub var corrupt_joint_limit: bool = false;
pub var sabotage_joint_limit_landed: bool = false;

pub fn slice7Active() bool {
    return engine_config.PHYSICS_JOINTS and (n_joints != 0 or n_triggers != 0);
}

fn jointValidBodies(a: i32, b: i32) bool {
    if (a < 0 or @as(u32, @intCast(a)) >= n_bodies) return false;
    if (b < 0) return true;
    if (b == a) return false;
    return @as(u32, @intCast(b)) < n_bodies;
}

fn angularEffMass(a: *const Body, b: ?*const Body, axis: Vec3) f32 {
    var k = dot3(axis, m3MulVec(a.inv_inertia_world, axis));
    if (b) |bb| k += dot3(axis, m3MulVec(bb.inv_inertia_world, axis));
    if (k < 1e-12) return 0.0;
    return 1.0 / k;
}

fn applyAngularImpulsePair(a: *Body, b: ?*Body, axis: Vec3, impulse_on_b: f32) void {
    a.ang_vel = sub3(a.ang_vel, mul3(m3MulVec(a.inv_inertia_world, axis), impulse_on_b));
    if (b) |bb| {
        bb.ang_vel = add3(bb.ang_vel, mul3(m3MulVec(bb.inv_inertia_world, axis), impulse_on_b));
    }
}

pub fn cartAddJoint(kind_raw: i32, a_raw: i32, b_raw: i32,
    anchor_a: Vec3, anchor_b: Vec3, axis_in: Vec3,
    lower: f32, upper: f32, motor_speed: f32, motor_force: f32,
    stiffness: f32, damping: f32) i32
{
    @setFloatMode(.strict);
    if (comptime !engine_config.PHYSICS_JOINTS) {
        cartBad();
        return -1;
    }
    if (kind_raw < 0 or kind_raw > 4 or !jointValidBodies(a_raw, b_raw) or
        !finite3(anchor_a) or !finite3(anchor_b) or !finite3(axis_in) or
        !finite1(lower) or !finite1(upper) or !finite1(motor_speed) or !finite1(motor_force) or
        !finite1(stiffness) or !finite1(damping)) {
        cartBad();
        return -1;
    }
    if (n_joints >= MAX_JOINTS) {
        last_status = .full;
        overflow_events += 1;
        return -1;
    }
    const kind: JointKind = @enumFromInt(@as(u8, @intCast(kind_raw)));
    if (kind == .hinge or kind == .slider) {
        if (!(lower <= upper) or motor_force < 0.0) {
            cartBad();
            return -1;
        }
    } else if (kind == .spring or kind == .distance) {
        if (!(lower > 0.0) or stiffness < 0.0 or damping < 0.0) {
            cartBad();
            return -1;
        }
    }
    const l2 = dot3(axis_in, axis_in);
    if (!(l2 > 1e-12)) {
        cartBad();
        return -1;
    }
    const axis = mul3(axis_in, 1.0 / @sqrt(l2));
    const id = n_joints;
    joints[id] = .{
        .kind = kind,
        .a = a_raw,
        .b = b_raw,
        .anchor_a = anchor_a,
        .anchor_b = anchor_b,
        .axis = axis,
        .lower = lower,
        .upper = upper,
        .motor_speed = motor_speed,
        .motor_force = motor_force,
        .stiffness = stiffness,
        .damping = damping,
        .length = if (kind == .spring or kind == .distance) lower else 0.0,
        .measure = 0.0,
        .impulse = 0.0,
        .limit_hit = false,
    };
    n_joints += 1;
    last_status = .ok;
    return @intCast(id);
}

pub fn cartJointRead(id: i32, out: *[4]f32) bool {
    @setFloatMode(.strict);
    if (id == -1) {
        out.* = .{ @floatFromInt(n_joints), @floatFromInt(n_triggers), @floatFromInt(ccd_sweep_hits), @floatFromInt(JOINT_ITERS) };
        last_status = .ok;
        return true;
    }
    if (id < 0 or @as(u32, @intCast(id)) >= n_joints) {
        out.* = .{ BODY_MISS_F32, BODY_MISS_F32, BODY_MISS_F32, BODY_MISS_F32 };
        cartBad();
        return false;
    }
    const j = &joints[@intCast(id)];
    out.* = .{ j.measure, j.impulse, if (j.limit_hit) 1.0 else 0.0, @floatFromInt(@intFromEnum(j.kind)) };
    last_status = .ok;
    return true;
}

pub fn cartAddTrigger(center: Vec3, half: Vec3) i32 {
    @setFloatMode(.strict);
    if (comptime !engine_config.PHYSICS_JOINTS) {
        cartBad();
        return -1;
    }
    if (!finite3(center) or !finite3(half) or half.x <= 0.0 or half.y <= 0.0 or half.z <= 0.0) {
        cartBad();
        return -1;
    }
    if (n_triggers >= MAX_TRIGGERS) {
        last_status = .full;
        overflow_events += 1;
        return -1;
    }
    const id = n_triggers;
    triggers[id] = .{
        .min = sub3(center, half),
        .max = add3(center, half),
    };
    trigger_inside[id] = false;
    trigger_enter[id] = 0.0;
    trigger_stay[id] = 0.0;
    trigger_exit[id] = 0.0;
    n_triggers += 1;
    last_status = .ok;
    return @intCast(id);
}

pub fn cartTriggerRead(id: i32, out: *[4]f32) bool {
    @setFloatMode(.strict);
    if (id < 0 or @as(u32, @intCast(id)) >= n_triggers) {
        out.* = .{ BODY_MISS_F32, BODY_MISS_F32, BODY_MISS_F32, BODY_MISS_F32 };
        cartBad();
        return false;
    }
    const tid: usize = @intCast(id);
    out.* = .{ trigger_enter[tid], trigger_stay[tid], trigger_exit[tid], if (trigger_inside[tid]) 1.0 else 0.0 };
    last_status = .ok;
    return true;
}

fn jointBodies(j: *const Joint) struct { a: *Body, b: ?*Body } {
    const a = &bodies[@intCast(j.a)];
    const b: ?*Body = if (j.b >= 0) &bodies[@intCast(j.b)] else null;
    return .{ .a = a, .b = b };
}

fn solvePointError(a: *Body, b: ?*Body, rA: Vec3, rB: Vec3, delta: Vec3, sub_dt: f32, beta: f32, correct_pos: bool) f32 {
    @setFloatMode(.strict);
    const len = @sqrt(dot3(delta, delta));
    if (len < 1e-7) return 0.0;
    const n = mul3(delta, 1.0 / len);
    const mass = effectiveInvMass(a, b, rA, rB, n);
    if (mass <= 0.0) return 0.0;
    _ = sub_dt;
    _ = beta;
    const vn = dot3(relativeVelocityAt(a, b, rA, rB), n);
    const imp = vn * mass;
    applyVelocityImpulsePair(a, b, rA, rB, mul3(n, imp));
    if (correct_pos) {
        const inva = a.inv_mass;
        const invb: f32 = if (b) |bb| bb.inv_mass else 0.0;
        const tot = inva + invb;
        if (tot > 1e-12) {
            const corr = len * 0.5;
            a.center = add3(a.center, mul3(n, corr * inva / tot));
            if (b) |bb| bb.center = sub3(bb.center, mul3(n, corr * invb / tot));
        }
    }
    return imp;
}

fn solveJoint(j: *Joint, sub_dt: f32) void {
    @setFloatMode(.strict);
    const pair = jointBodies(j);
    const a = pair.a;
    const b = pair.b;
    const rA = m3MulVec(a.m3, j.anchor_a);
    const pA = add3(a.center, rA);
    var rB = zero3();
    var pB = j.anchor_b;
    if (b) |bb| {
        rB = m3MulVec(bb.m3, j.anchor_b);
        pB = add3(bb.center, rB);
    }
    const axis_w_raw = m3MulVec(a.m3, j.axis);
    const al2 = dot3(axis_w_raw, axis_w_raw);
    const axis_w = if (al2 > 1e-12) mul3(axis_w_raw, 1.0 / @sqrt(al2)) else j.axis;
    j.limit_hit = false;
    switch (j.kind) {
        .ball => {
            const delta = sub3(pB, pA);
            const imp = solvePointError(a, b, rA, rB, delta, sub_dt, JOINT_BETA, true);
            j.impulse = imp;
            j.measure = @sqrt(dot3(delta, delta));
        },
        .distance => {
            const delta = sub3(pB, pA);
            const dist = @sqrt(dot3(delta, delta));
            if (dist > 1e-7) {
                const n = mul3(delta, 1.0 / dist);
                const err = dist - j.length;
                const mass = effectiveInvMass(a, b, rA, rB, n);
                if (mass > 0.0) {
                    const vn = dot3(relativeVelocityAt(a, b, rA, rB), n);
                    const imp = vn * mass;
                    applyVelocityImpulsePair(a, b, rA, rB, mul3(n, imp));
                    j.impulse = imp;
                    const inva = a.inv_mass;
                    const invb: f32 = if (b) |bb| bb.inv_mass else 0.0;
                    const tot = inva + invb;
                    if (tot > 1e-12) {
                        const corr = err * 0.5;
                        a.center = add3(a.center, mul3(n, corr * inva / tot));
                        if (b) |bb| bb.center = sub3(bb.center, mul3(n, corr * invb / tot));
                    }
                }
                j.measure = dist - j.length;
            }
        },
        .spring => {
            const delta = sub3(pB, pA);
            const dist = @sqrt(dot3(delta, delta));
            if (dist > 1e-7) {
                const n = mul3(delta, 1.0 / dist);
                const rel = relativeVelocityAt(a, b, rA, rB);
                const vn = dot3(rel, n);
                const force = j.stiffness * (dist - j.length) - j.damping * vn;
                const imp = -force * sub_dt;
                applyVelocityImpulsePair(a, b, rA, rB, mul3(n, imp));
                j.impulse = imp;
                j.measure = dist - j.length;
            }
        },
        .slider => {
            const delta = sub3(pB, pA);
            const along = dot3(delta, axis_w);
            const perp = sub3(delta, mul3(axis_w, along));
            _ = solvePointError(a, b, rA, rB, perp, sub_dt, JOINT_BETA, true);
            const wrel0 = sub3(a.ang_vel, if (b) |bb| bb.ang_vel else zero3());
            const ang_mass = angularEffMass(a, b, axis_w);
            if (j.motor_force > 0.0) {
                const max_imp = j.motor_force * sub_dt;
                const rel_w = dot3(wrel0, axis_w);
                const drive = clampf((j.motor_speed - rel_w) * ang_mass, -max_imp, max_imp);
                applyAngularImpulsePair(a, b, axis_w, -drive);
            }
            // Slider lock: all angular velocity.
            const wrel1 = sub3(a.ang_vel, if (b) |bb| bb.ang_vel else zero3());
            const ang_mass2 = angularEffMass(a, b, axis_w);
            applyAngularImpulsePair(a, b, axis_w, dot3(wrel1, axis_w) * ang_mass2);
            var lo = j.lower;
            var hi = j.upper;
            if (corrupt_joint_limit) {
                sabotage_joint_limit_landed = true;
                lo = -1e9;
                hi = 1e9;
            }
            // Motor drives linear motion along the slider axis.
            if (j.motor_force > 0.0) {
                const mass = effectiveInvMass(a, b, rA, rB, axis_w);
                if (mass > 0.0) {
                    const rel_v = dot3(relativeVelocityAt(a, b, rA, rB), axis_w);
                    const max_imp = j.motor_force * sub_dt;
                    const drive = clampf((j.motor_speed - rel_v) * mass, -max_imp, max_imp);
                    applyVelocityImpulsePair(a, b, rA, rB, mul3(axis_w, -drive));
                }
            }
            const pA2 = add3(a.center, m3MulVec(a.m3, j.anchor_a));
            var pB2 = j.anchor_b;
            if (b) |bb| pB2 = add3(bb.center, m3MulVec(bb.m3, j.anchor_b));
            var cur = dot3(sub3(pB2, pA2), axis_w);
            if (cur < lo) {
                j.limit_hit = true;
                _ = solvePointError(a, b, rA, rB, mul3(axis_w, cur - lo), sub_dt, JOINT_BETA, true);
                cur = lo;
            } else if (cur > hi) {
                j.limit_hit = true;
                _ = solvePointError(a, b, rA, rB, mul3(axis_w, cur - hi), sub_dt, JOINT_BETA, true);
                cur = hi;
            }
            j.measure = cur;
            j.impulse = dot3(relativeVelocityAt(a, b, rA, rB), axis_w);
        },
        .hinge => {
            _ = solvePointError(a, b, rA, rB, sub3(pB, pA), sub_dt, JOINT_BETA, true);
            const wrel = sub3(a.ang_vel, if (b) |bb| bb.ang_vel else zero3());
            const w_ax = dot3(wrel, axis_w);
            const w_perp = sub3(wrel, mul3(axis_w, w_ax));
            a.ang_vel = sub3(a.ang_vel, mul3(w_perp, 0.5));
            if (b) |bb| bb.ang_vel = add3(bb.ang_vel, mul3(w_perp, 0.5));
            if (j.motor_force > 0.0) {
                const wrel0 = sub3(a.ang_vel, if (b) |bb| bb.ang_vel else zero3());
                const am = angularEffMass(a, b, axis_w);
                const max_imp = j.motor_force * sub_dt;
                const drive = clampf((j.motor_speed - dot3(wrel0, axis_w)) * am, -max_imp, max_imp);
                applyAngularImpulsePair(a, b, axis_w, -drive);
            }
            const wrel1 = sub3(a.ang_vel, if (b) |bb| bb.ang_vel else zero3());
            j.measure += dot3(wrel1, axis_w) * sub_dt;
            var lo = j.lower;
            var hi = j.upper;
            if (corrupt_joint_limit) {
                sabotage_joint_limit_landed = true;
                lo = -1e9;
                hi = 1e9;
            }
            const w2 = sub3(a.ang_vel, if (b) |bb| bb.ang_vel else zero3());
            const w2a = dot3(w2, axis_w);
            if (j.measure <= lo and w2a < 0.0) {
                j.limit_hit = true;
                const am = angularEffMass(a, b, axis_w);
                applyAngularImpulsePair(a, b, axis_w, w2a * am);
            } else if (j.measure >= hi and w2a > 0.0) {
                j.limit_hit = true;
                const am = angularEffMass(a, b, axis_w);
                applyAngularImpulsePair(a, b, axis_w, w2a * am);
            }
            j.measure = clampf(j.measure, lo, hi);
            j.impulse = w2a;
        },
    }
}

fn solveJoints(sub_dt: f32) void {
    @setFloatMode(.strict);
    if (n_joints == 0 or sub_dt <= 0.0) return;
    var it: u32 = 0;
    while (it < JOINT_ITERS) : (it += 1) {
        var ji: u32 = 0;
        while (ji < n_joints) : (ji += 1) {
            solveJoint(&joints[ji], sub_dt);
        }
    }
    var i: u32 = 0;
    while (i < n_bodies) : (i += 1) updateBodyDerived(&bodies[i]);
}

const SweepHit = struct { t: f32, normal: Vec3 };

fn sweepAabb(start: Vec3, end: Vec3, bmin: Vec3, bmax: Vec3) ?SweepHit {
    @setFloatMode(.strict);
    const d = sub3(end, start);
    var tmin: f32 = 0.0;
    var tmax: f32 = 1.0;
    var axis: u32 = 0;
    var sign: f32 = 0.0;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        const o = if (i == 0) start.x else if (i == 1) start.y else start.z;
        const dd = if (i == 0) d.x else if (i == 1) d.y else d.z;
        const mn = if (i == 0) bmin.x else if (i == 1) bmin.y else bmin.z;
        const mx = if (i == 0) bmax.x else if (i == 1) bmax.y else bmax.z;
        if (@abs(dd) < 1e-9) {
            if (o < mn or o > mx) return null;
        } else {
            var t1 = (mn - o) / dd;
            var t2 = (mx - o) / dd;
            var sgn: f32 = -1.0;
            if (t1 > t2) {
                const tmp = t1; t1 = t2; t2 = tmp;
                sgn = 1.0;
            }
            if (t1 > tmin) { tmin = t1; axis = i; sign = sgn; }
            if (t2 < tmax) tmax = t2;
            if (tmin > tmax) return null;
        }
    }
    if (tmin < 0.0 or tmin > 1.0) return null;
    var n = zero3();
    if (axis == 0) n.x = sign else if (axis == 1) n.y = sign else n.z = sign;
    if (sign == 0.0) n = vec3(0.0, 1.0, 0.0);
    return .{ .t = tmin, .normal = n };
}

fn sweepCcdBody(b: *Body, end: Vec3) void {
    @setFloatMode(.strict);
    const sp2 = dot3(b.vel, b.vel);
    if (sp2 < CCD_SPEED_THRESHOLD * CCD_SPEED_THRESHOLD) {
        b.center = end;
        return;
    }
    const sh = shapeOfBody(b);
    const sa = shapeAabb(sh);
    const half = vec3((sa.max.x - sa.min.x) * 0.5, (sa.max.y - sa.min.y) * 0.5, (sa.max.z - sa.min.z) * 0.5);
    const start = b.center;
    var best_t: f32 = 2.0;
    var best_n = zero3();
    // Static dynamic-world bodies (mass 0) are solid for CCD as well.
    var bid: u32 = 0;
    while (bid < n_bodies) : (bid += 1) {
        if (&bodies[bid] == b) continue;
        const ob = &bodies[bid];
        if (ob.inv_mass != 0.0) continue;
        const osa = shapeAabb(shapeOfBody(ob));
        const omn = vec3(osa.min.x - half.x, osa.min.y - half.y, osa.min.z - half.z);
        const omx = vec3(osa.max.x + half.x, osa.max.y + half.y, osa.max.z + half.z);
        if (sweepAabb(start, end, omn, omx)) |h| {
            if (h.t < best_t) { best_t = h.t; best_n = h.normal; }
        }
    }
    var cid: u32 = 0;
    while (cid < n_colliders) : (cid += 1) {
        const c = &colliders[cid];
        const mn = vec3(c.aabb_min.x - half.x, c.aabb_min.y - half.y, c.aabb_min.z - half.z);
        const mx = vec3(c.aabb_max.x + half.x, c.aabb_max.y + half.y, c.aabb_max.z + half.z);
        if (sweepAabb(start, end, mn, mx)) |h| {
            if (h.t < best_t) { best_t = h.t; best_n = h.normal; }
        }
    }
    var tid: u32 = 0;
    while (tid < n_triggers) : (tid += 1) {
        const tr = &triggers[tid];
        const mn = vec3(tr.min.x - half.x, tr.min.y - half.y, tr.min.z - half.z);
        const mx = vec3(tr.max.x + half.x, tr.max.y + half.y, tr.max.z + half.z);
        if (sweepAabb(start, end, mn, mx)) |h| {
            if (h.t >= 0.0 and h.t <= 1.0) trigger_seen_sweep[tid] = true;
        }
    }
    if (best_t <= 1.0) {
        ccd_sweep_hits += 1;
        const safe_t = @max(@as(f32, 0.0), best_t - CCD_SKIN);
        b.center = add3(start, mul3(sub3(end, start), safe_t));
        const vn = dot3(b.vel, best_n);
        if (vn < 0.0) {
            b.vel = sub3(b.vel, mul3(best_n, (1.0 + b.restitution) * vn));
        }
        updateBodyDerived(b);
    } else {
        b.center = end;
    }
}

fn updateTriggers() void {
    @setFloatMode(.strict);
    var tid: u32 = 0;
    while (tid < n_triggers) : (tid += 1) {
        const tr = &triggers[tid];
        var inside = trigger_seen_sweep[tid];
        var i: u32 = 0;
        while (i < n_bodies) : (i += 1) {
            const sa = shapeAabb(shapeOfBody(&bodies[i]));
            if (sa.max.x >= tr.min.x and sa.min.x <= tr.max.x and
                sa.max.y >= tr.min.y and sa.min.y <= tr.max.y and
                sa.max.z >= tr.min.z and sa.min.z <= tr.max.z) {
                inside = true;
                break;
            }
        }
        const prev = trigger_inside[tid];
        trigger_enter[tid] = if (inside and !prev) 1.0 else 0.0;
        trigger_stay[tid] = if (inside and prev) 1.0 else 0.0;
        trigger_exit[tid] = if (!inside and prev) 1.0 else 0.0;
        trigger_inside[tid] = inside;
        trigger_seen_sweep[tid] = false;
    }
}

fn hashF32(h: *std.hash.Wyhash, v: f32) void {
    const bits: u32 = @bitCast(v);
    h.update(std.mem.asBytes(&bits));
}

/// Fold Slice 7 state into an existing state hash. No-op for legacy physics
/// carts (no joints or triggers), keeping every pre-Slice-7 hash unchanged.
pub fn hashState(h: *std.hash.Wyhash) void {
    if (comptime !engine_config.PHYSICS_JOINTS) return;
    if (!slice7Active()) return;
    h.update(std.mem.asBytes(&n_joints));
    h.update(std.mem.asBytes(&n_triggers));
    h.update(std.mem.asBytes(&JOINT_ITERS));
    h.update(std.mem.asBytes(&ccd_sweep_hits));
    var ji: u32 = 0;
    while (ji < n_joints) : (ji += 1) {
        const j = &joints[ji];
        hashF32(h, j.measure);
        hashF32(h, j.impulse);
        h.update(std.mem.asBytes(&j.limit_hit));
        h.update(std.mem.asBytes(&j.kind));
    }
    var ti: u32 = 0;
    while (ti < n_triggers) : (ti += 1) {
        hashF32(h, trigger_enter[ti]);
        hashF32(h, trigger_stay[ti]);
        hashF32(h, trigger_exit[ti]);
        h.update(std.mem.asBytes(&trigger_inside[ti]));
    }
    var i: u32 = 0;
    while (i < n_bodies) : (i += 1) {
        const b = &bodies[i];
        hashF32(h, b.center.x); hashF32(h, b.center.y); hashF32(h, b.center.z);
        hashF32(h, b.vel.x); hashF32(h, b.vel.y); hashF32(h, b.vel.z);
        hashF32(h, b.ang_vel.x); hashF32(h, b.ang_vel.y); hashF32(h, b.ang_vel.z);
        hashF32(h, b.rotor[0]); hashF32(h, b.rotor[1]); hashF32(h, b.rotor[2]); hashF32(h, b.rotor[3]);
    }
}

/// One fixed step: gravity, then substep-clamped move, manifold build,
/// sequential impulse velocity solve (default 10 iterations), split-impulse
/// position solve (3 iterations, slop 0.005), and grounded update. Returns the
/// total number of contact points resolved.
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
        bodies[i].pvel = zero3();
        bodies[i].pang_vel = zero3();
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
    var ti0: u32 = 0;
    while (ti0 < n_triggers) : (ti0 += 1) trigger_seen_sweep[ti0] = false;
    const sub_dt = dt / @as(f32, @floatFromInt(n_sub));
    var total_points: i32 = 0;
    var s: u32 = 0;
    while (s < n_sub) : (s += 1) {
        if (!corrupt_sweep) {
            i = 0;
            while (i < n_bodies) : (i += 1) {
                const b = &bodies[i];
                const end = add3(b.center, mul3(b.vel, sub_dt));
                if (comptime engine_config.PHYSICS_JOINTS) {
                    if (n_colliders != 0 or n_triggers != 0) {
                        sweepCcdBody(b, end);
                    } else {
                        b.center = end;
                    }
                } else {
                    b.center = end;
                }
                integrateRotorBody(b, b.ang_vel, sub_dt);
                updateBodyDerived(b);
            }
            if (comptime engine_config.PHYSICS_JOINTS) solveJoints(sub_dt);
        }
        buildContactManifolds();
        prepareManifolds();
        warmStartManifolds();
        solveVelocityIterations();
        applyCapsuleRollingDamping(sub_dt);
        buildNextCache();
        copyNextCacheToPrev();
        total_points += @intCast(total_contact_points);
        solvePositionsSplit(sub_dt);
    }
    i = 0;
    while (i < n_bodies) : (i += 1) {
        if (body_ground_hit[i] and @abs(bodies[i].vel.y) <= GROUND_VEL_EPS) {
            bodies[i].grounded = true;
        } else {
            bodies[i].grounded = false;
        }
    }
    if (comptime engine_config.PHYSICS_JOINTS) updateTriggers();
    last_status = .ok;
    return total_points;
}

// ===========================================================================
// Slice 2 — rollback trailer for module statics outside c.mem.
//
// Only non-empty worlds carry a trailer: a cart that never touches physics
// keeps the exact legacy 44 + MEM_SIZE snapshot bytes (state-gate goldens).
// The trailer is intentionally complete for the active world: colliders,
// bodies, gravity, solver parameters, the warm-start cache and the scalar
// status/telemetry fields that feed cart queries.
// ===========================================================================

const SNAP_MAGIC: u32 = 0x32594850; // "PHY2"
const SNAP_SCALARS: usize = 15 * 4;

fn snapActive() bool {
    return n_colliders != 0 or n_bodies != 0 or prev_cache_n != 0 or cart_overlap_n != 0 or cart_last_ray_valid or n_joints != 0 or n_triggers != 0;
}

fn slice7SnapSize() usize {
    if (!slice7Active()) return 0;
    return 8 + @as(usize, n_joints) * @sizeOf(Joint) + @as(usize, n_triggers) * @sizeOf(Trigger) + @as(usize, n_triggers) + 4;
}

fn snapScalarsSize() usize {
    return SNAP_SCALARS;
}

pub fn snapshotSize() usize {
    if (!snapActive()) return 0;
    const head: usize = 4 * 4; // magic, n_colliders, n_bodies, prev_cache_n
    return head + snapScalarsSize() +
        @as(usize, n_colliders) * @sizeOf(Collider) +
        @as(usize, n_bodies) * @sizeOf(Body) +
        @as(usize, prev_cache_n) * @sizeOf(CacheEntry) + slice7SnapSize();
}

fn putU32(dst: []u8, off: *usize, v: u32) void {
    std.mem.writeInt(u32, dst[off.*..][0..4], v, .little);
    off.* += 4;
}

fn putF32(dst: []u8, off: *usize, v: f32) void {
    putU32(dst, off, @bitCast(v));
}

fn getU32(src: []const u8, off: *usize) u32 {
    const v = std.mem.readInt(u32, src[off.*..][0..4], .little);
    off.* += 4;
    return v;
}

fn getF32(src: []const u8, off: *usize) f32 {
    return @bitCast(getU32(src, off));
}

pub fn writeSnapshot(dst: []u8) usize {
    const need = snapshotSize();
    if (need == 0 or dst.len < need) return 0;
    var o: usize = 0;
    putU32(dst, &o, SNAP_MAGIC);
    putU32(dst, &o, n_colliders);
    putU32(dst, &o, n_bodies);
    putU32(dst, &o, prev_cache_n);
    putF32(dst, &o, body_gravity.x);
    putF32(dst, &o, body_gravity.y);
    putF32(dst, &o, body_gravity.z);
    putU32(dst, &o, solver_iterations);
    putF32(dst, &o, solver_slop);
    putF32(dst, &o, solver_restitution_threshold);
    putU32(dst, &o, @intFromEnum(last_status));
    putU32(dst, &o, cap_limit);
    putU32(dst, &o, body_cap_limit);
    putU32(dst, &o, overflow_events);
    putU32(dst, &o, bad_events);
    putU32(dst, &o, cart_overlap_n);
    putU32(dst, &o, @intFromBool(cart_last_ray_valid));
    putU32(dst, &o, @intCast(n_manifolds));
    putU32(dst, &o, total_contact_points);
    const cb = std.mem.sliceAsBytes(colliders[0..n_colliders]);
    @memcpy(dst[o .. o + cb.len], cb);
    o += cb.len;
    const bb = std.mem.sliceAsBytes(bodies[0..n_bodies]);
    @memcpy(dst[o .. o + bb.len], bb);
    o += bb.len;
    const pb = std.mem.sliceAsBytes(prev_cache[0..prev_cache_n]);
    @memcpy(dst[o .. o + pb.len], pb);
    o += pb.len;
    if (slice7Active()) {
        putU32(dst, &o, n_joints);
        putU32(dst, &o, n_triggers);
        const jb = std.mem.sliceAsBytes(joints[0..n_joints]);
        @memcpy(dst[o .. o + jb.len], jb);
        o += jb.len;
        const tb = std.mem.sliceAsBytes(triggers[0..n_triggers]);
        @memcpy(dst[o .. o + tb.len], tb);
        o += tb.len;
        var k: u32 = 0;
        while (k < n_triggers) : (k += 1) {
            dst[o] = @intFromBool(trigger_inside[k]);
            o += 1;
        }
        putU32(dst, &o, ccd_sweep_hits);
    }
    return o;
}

pub fn restoreSnapshot(src: []const u8) bool {
    if (src.len < 16 + snapScalarsSize()) return false;
    var o: usize = 0;
    if (getU32(src, &o) != SNAP_MAGIC) return false;
    const nc = getU32(src, &o);
    const nb = getU32(src, &o);
    const pc = getU32(src, &o);
    if (nc > MAX_COLLIDERS or nb > MAX_BODIES or pc > MAX_CACHE_POINTS) return false;
    const need = 16 + snapScalarsSize() +
        @as(usize, nc) * @sizeOf(Collider) +
        @as(usize, nb) * @sizeOf(Body) +
        @as(usize, pc) * @sizeOf(CacheEntry);
    if (src.len != need) {
        if (src.len < need + 8) return false;
        const nj0 = std.mem.readInt(u32, src[need..][0..4], .little);
        const nt0 = std.mem.readInt(u32, src[need + 4 ..][0..4], .little);
        if (nj0 > MAX_JOINTS or nt0 > MAX_TRIGGERS) return false;
        const extra = 8 + @as(usize, nj0) * @sizeOf(Joint) + @as(usize, nt0) * (@sizeOf(Trigger) + 1) + 4;
        if (src.len != need + extra) return false;
    }
    body_gravity = .{ .x = getF32(src, &o), .y = getF32(src, &o), .z = getF32(src, &o) };
    solver_iterations = getU32(src, &o);
    solver_slop = getF32(src, &o);
    solver_restitution_threshold = getF32(src, &o);
    const st = getU32(src, &o);
    last_status = if (st <= 2) @enumFromInt(st) else .bad;
    cap_limit = getU32(src, &o);
    body_cap_limit = getU32(src, &o);
    overflow_events = getU32(src, &o);
    bad_events = getU32(src, &o);
    cart_overlap_n = getU32(src, &o);
    cart_last_ray_valid = getU32(src, &o) != 0;
    n_manifolds = getU32(src, &o);
    total_contact_points = getU32(src, &o);
    n_colliders = nc;
    n_bodies = nb;
    prev_cache_n = pc;
    next_cache_n = 0;
    const cb_len = @as(usize, nc) * @sizeOf(Collider);
    if (cb_len != 0) {
        const dstb = std.mem.sliceAsBytes(colliders[0..nc]);
        @memcpy(dstb, src[o .. o + cb_len]);
        o += cb_len;
    }
    const bb_len = @as(usize, nb) * @sizeOf(Body);
    if (bb_len != 0) {
        const dstb = std.mem.sliceAsBytes(bodies[0..nb]);
        @memcpy(dstb, src[o .. o + bb_len]);
        o += bb_len;
    }
    const pb_len = @as(usize, pc) * @sizeOf(CacheEntry);
    if (pb_len != 0) {
        const dstb = std.mem.sliceAsBytes(prev_cache[0..pc]);
        @memcpy(dstb, src[o .. o + pb_len]);
        o += pb_len;
    }
    if (src.len > need) {
        const nj = getU32(src, &o);
        const nt = getU32(src, &o);
        if (nj > MAX_JOINTS or nt > MAX_TRIGGERS) return false;
        n_joints = nj;
        n_triggers = nt;
        const jb_len = @as(usize, nj) * @sizeOf(Joint);
        if (jb_len != 0) {
            @memcpy(std.mem.sliceAsBytes(joints[0..nj]), src[o .. o + jb_len]);
            o += jb_len;
        }
        const tb_len = @as(usize, nt) * @sizeOf(Trigger);
        if (tb_len != 0) {
            @memcpy(std.mem.sliceAsBytes(triggers[0..nt]), src[o .. o + tb_len]);
            o += tb_len;
        }
        var k: u32 = 0;
        while (k < nt) : (k += 1) {
            trigger_inside[k] = src[o] != 0;
            o += 1;
        }
        ccd_sweep_hits = getU32(src, &o);
        var q: u32 = 0;
        while (q < nt) : (q += 1) {
            trigger_enter[q] = 0.0;
            trigger_stay[q] = 0.0;
            trigger_exit[q] = 0.0;
            trigger_seen_sweep[q] = false;
        }
    }
    grid_dirty = true;
    return true;
}

fn bodyIdOf(id: i32) ?u32 {
    if (id < 0) return null;
    const uid: u32 = @intCast(id);
    if (uid >= n_bodies) return null;
    return uid;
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
    bodies[id] = makeBodyCommon(.sphere, center, zero3(), radius, zero3(), zero3(), rotor.IDENTITY, mass, restitution, friction, 0.0);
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
    bodies[id] = makeBodyCommon(.box, center, half, 0.0, zero3(), zero3(), r, mass, restitution, friction, 0.0);
    n_bodies += 1;
    last_status = .ok;
    return @intCast(id);
}

pub fn cartAddBodyAabb(center: Vec3, half: Vec3, mass: f32, restitution: f32, friction: f32) i32 {
    @setFloatMode(.strict);
    const static_body = finite1(mass) and mass == 0.0;
    if (!finite3(center) or !finite3(half) or half.x <= 0.0 or half.y <= 0.0 or half.z <= 0.0 or
        (!static_body and !validBodyParams(mass, restitution, friction)) or
        (static_body and (!finite1(restitution) or restitution < 0.0 or restitution > 1.0 or !finite1(friction) or friction < 0.0))) return bodyBad();
    if (n_bodies >= body_cap_limit) return bodyFull();
    const id = n_bodies;
    bodies[id] = makeBodyCommon(.aabb, center, half, 0.0, zero3(), zero3(), rotor.IDENTITY, if (static_body) 1.0 else mass, restitution, friction, 0.0);
    if (static_body) {
        bodies[id].mass = 0.0;
        bodies[id].inv_mass = 0.0;
        bodies[id].inv_inertia_body = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 };
        bodies[id].inv_inertia_world = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 };
    }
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
    const d = sub3(b, a);
    const len = @sqrt(dot3(d, d));
    const seg_half = len * 0.5;
    const q = if (seg_half > 0.0) rotorFromYToDir(mul3(d, 1.0 / len)) else rotor.IDENTITY;
    bodies[id] = makeBodyCommon(.capsule, center, zero3(), radius, a, b, q, mass, restitution, friction, seg_half);
    n_bodies += 1;
    last_status = .ok;
    return @intCast(id);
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

pub fn cartSetBodyAngVel(id: i32, w: Vec3) void {
    @setFloatMode(.strict);
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return;
    };
    if (!finite3(w)) {
        cartBad();
        return;
    }
    bodies[uid].ang_vel = w;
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

pub fn cartBodyAngVel(id: i32) ?Vec3 {
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return null;
    };
    last_status = .ok;
    return bodies[uid].ang_vel;
}

pub fn cartBodyRot(id: i32) ?rotor.Rotor {
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return null;
    };
    last_status = .ok;
    return bodies[uid].rotor;
}

pub fn cartApplyImpulse(id: i32, impulse: Vec3, point: Vec3) void {
    @setFloatMode(.strict);
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return;
    };
    if (!finite3(impulse) or !finite3(point)) {
        cartBad();
        return;
    }
    const b = &bodies[uid];
    const r = sub3(point, b.center);
    b.vel = add3(b.vel, mul3(impulse, b.inv_mass));
    b.ang_vel = add3(b.ang_vel, m3MulVec(b.inv_inertia_world, cross3(r, impulse)));
    last_status = .ok;
}

pub fn cartApplyTorqueImpulse(id: i32, impulse: Vec3) void {
    @setFloatMode(.strict);
    const uid = bodyIdOf(id) orelse {
        cartBad();
        return;
    };
    if (!finite3(impulse)) {
        cartBad();
        return;
    }
    if (corrupt_throttle) {
        sabotage_throttle_landed = true;
        last_status = .ok;
        return;
    }
    const b = &bodies[uid];
    b.ang_vel = add3(b.ang_vel, m3MulVec(b.inv_inertia_world, impulse));
    last_status = .ok;
}

pub fn cartSetSolver(iterations: i32, slop: f32, threshold: f32) i32 {
    @setFloatMode(.strict);
    var bad = false;
    var it: u32 = SOLVER_ITERS_DEFAULT;
    if (iterations >= 1 and iterations <= @as(i32, @intCast(SOLVER_ITERS_MAX))) {
        it = @intCast(iterations);
    } else {
        bad = true;
    }
    var sl: f32 = SOLVER_SLOP_DEFAULT;
    if (finite1(slop) and slop >= 0.0 and slop <= 0.5) {
        sl = slop;
    } else {
        bad = true;
    }
    var th: f32 = REST_EPS_DEFAULT;
    if (finite1(threshold) and threshold >= 0.0 and threshold <= 1.0) {
        th = threshold;
    } else {
        bad = true;
    }
    solver_iterations = it;
    solver_slop = sl;
    solver_restitution_threshold = th;
    if (bad) {
        cartBad();
        return 2;
    }
    last_status = .ok;
    return 0;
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

// ------------------------- A4b manifold test hooks -------------------------

pub const TestManifold = struct {
    normal: Vec3,
    count: u32,
    pos: [4]Vec3,
    depth: [4]f32,
    feature: [4]u32,
};

const TEST_I3: [9]f32 = .{ 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0 };

fn packTestManifold(raw: RawManifold) TestManifold {
    var out = TestManifold{
        .normal = raw.normal,
        .count = raw.count,
        .pos = .{ zero3(), zero3(), zero3(), zero3() },
        .depth = .{ 0.0, 0.0, 0.0, 0.0 },
        .feature = .{ 0, 0, 0, 0 },
    };
    var i: u32 = 0;
    while (i < raw.count and i < 4) : (i += 1) {
        out.pos[i] = raw.points[i].pos;
        out.depth[i] = raw.points[i].depth;
        out.feature[i] = raw.points[i].feature;
    }
    return out;
}

pub fn capsuleCapsuleManifoldForTest(a0: Vec3, a1: Vec3, r_a: f32, b0: Vec3, b1: Vec3, r_b: f32) TestManifold {
    const sa = Shape{
        .tag = .capsule,
        .center = mul3(add3(a0, a1), 0.5),
        .half = zero3(),
        .radius = r_a,
        .a = a0,
        .b = a1,
        .m3 = TEST_I3,
        .mt3 = TEST_I3,
    };
    const sb = Shape{
        .tag = .capsule,
        .center = mul3(add3(b0, b1), 0.5),
        .half = zero3(),
        .radius = r_b,
        .a = b0,
        .b = b1,
        .m3 = TEST_I3,
        .mt3 = TEST_I3,
    };
    return packTestManifold(capsuleCapsuleRaw(sa, sb));
}

pub fn boxCapsuleManifoldForTest(center: Vec3, half: Vec3, a: Vec3, b: Vec3, radius: f32) TestManifold {
    const box = Shape{
        .tag = .box,
        .center = center,
        .half = half,
        .radius = 0.0,
        .a = zero3(),
        .b = zero3(),
        .m3 = TEST_I3,
        .mt3 = TEST_I3,
    };
    const cap = Shape{
        .tag = .capsule,
        .center = mul3(add3(a, b), 0.5),
        .half = zero3(),
        .radius = radius,
        .a = a,
        .b = b,
        .m3 = TEST_I3,
        .mt3 = TEST_I3,
    };
    return packTestManifold(boxCapsuleRaw(box, cap));
}
