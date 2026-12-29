//! B6 — frustum culling and instancing batching.
//!
//! One pass over a draw list: keep every instance whose bounding sphere touches
//! the camera frustum, then group the survivors by kind with a stable counting
//! sort so one draw call (one "batch") carries every instance of a kind.
//!
//! The picture must not change: culling only drops instances that cannot touch
//! a pixel, and the batched draw order is additive (commutative), so the frame
//! is identical to the unculled, one-draw-per-instance reference. This module is
//! the cull + the batch builder only; the caller keeps its own rasterizer.

pub const MAX_KINDS: usize = 8;
pub const MAX_PLANES: usize = 6;

/// A frustum plane: the inside half space is `dot(n, p) + d >= 0`. `n` is unit.
pub const Plane = struct {
    nx: f32 = 0,
    ny: f32 = 0,
    nz: f32 = 0,
    d: f32 = 0,
};

/// One draw instance: a sphere of radius `r` at `p`, a kind (the batch key) and
/// an RGBA colour.
pub const Instance = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    r: f32 = 0,
    kind: u32 = 0,
    rgba: u32 = 0xFFFFFFFF,
};

/// One draw call: instances `order[first .. first + count]` all share `kind`.
pub const Batch = struct {
    kind: u32 = 0,
    first: u32 = 0,
    count: u32 = 0,
};

pub const Result = struct {
    /// batch (draw call) count
    draws: u32 = 0,
    /// instances that survived the cull
    kept: u32 = 0,
    /// instances dropped by the cull
    culled: u32 = 0,
};

fn normalizePlane(p: *Plane) void {
    const len = @sqrt(p.nx * p.nx + p.ny * p.ny + p.nz * p.nz);
    if (len <= 0) return;
    p.nx /= len;
    p.ny /= len;
    p.nz /= len;
    p.d /= len;
}

/// Build the 6 planes of a symmetric frustum looking down +Z from the origin.
/// `tx` and `ty` are tan(half-fov-x) and tan(half-fov-y); `near`/`far` are the
/// clip distances along +Z.
pub fn frustum(tx: f32, ty: f32, near: f32, far: f32, out: *[MAX_PLANES]Plane) void {
    out[0] = .{ .nx = 0, .ny = 0, .nz = 1, .d = -near };
    out[1] = .{ .nx = 0, .ny = 0, .nz = -1, .d = far };
    // right: tx*z - x >= 0   left: x + tx*z >= 0
    out[2] = .{ .nx = -1, .ny = 0, .nz = tx, .d = 0 };
    out[3] = .{ .nx = 1, .ny = 0, .nz = tx, .d = 0 };
    // top: ty*z - y >= 0     bottom: y + ty*z >= 0
    out[4] = .{ .nx = 0, .ny = -1, .nz = ty, .d = 0 };
    out[5] = .{ .nx = 0, .ny = 1, .nz = ty, .d = 0 };
    for (out) |*p| normalizePlane(p);
}

/// True when the sphere touches every plane's inside half space.
pub fn sphereInFrustum(planes: []const Plane, x: f32, y: f32, z: f32, r: f32) bool {
    for (planes) |p| {
        const dist = p.nx * x + p.ny * y + p.nz * z + p.d;
        if (dist < -r) return false;
    }
    return true;
}

/// Cull, then group the survivors by kind in input order (stable counting sort
/// over `MAX_KINDS`). Writes the kept indices into `order` and the batches into
/// `batches`; both slices must have room for every instance.
pub fn cullAndBatch(
    insts: []const Instance,
    planes: []const Plane,
    order: []u32,
    batches: []Batch,
) Result {
    var res: Result = .{};
    if (order.len < insts.len) return res;

    var counts = [_]u32{0} ** MAX_KINDS;
    // pass 1: count the kept instances per kind, in input order
    for (insts) |it| {
        if (it.kind >= MAX_KINDS) continue;
        if (!sphereInFrustum(planes, it.x, it.y, it.z, it.r)) {
            res.culled += 1;
            continue;
        }
        counts[it.kind] += 1;
        res.kept += 1;
    }

    // prefix offsets, one batch per non-empty kind
    var start = [_]u32{0} ** MAX_KINDS;
    var acc: u32 = 0;
    var kind: u32 = 0;
    while (kind < MAX_KINDS) : (kind += 1) {
        start[kind] = acc;
        if (counts[kind] > 0) {
            if (res.draws < batches.len) {
                batches[res.draws] = .{ .kind = kind, .first = acc, .count = counts[kind] };
            }
            res.draws += 1;
        }
        acc += counts[kind];
    }

    // pass 2: fill the order array (stable within a kind)
    var fill = start;
    for (insts, 0..) |it, i| {
        if (it.kind >= MAX_KINDS) continue;
        if (!sphereInFrustum(planes, it.x, it.y, it.z, it.r)) continue;
        order[fill[it.kind]] = @intCast(i);
        fill[it.kind] += 1;
    }
    return res;
}
