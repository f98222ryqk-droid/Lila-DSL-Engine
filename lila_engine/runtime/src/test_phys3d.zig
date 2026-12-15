//! A1 — the 3D collision world test suite (standalone `zig test`).
//!
//! Everything here talks to the public `phys3d.zig` API only. The reference
//! geometry below is written separately in plain f64 (it never calls the
//! module's maths), so a sign or rotation error in `phys3d.zig` cannot hide.
//!
//! Coverage:
//!   * seeded random worlds: >= 2,000 query cases across the three collider
//!     kinds, including rotated boxes, compared against the f64 reference;
//!   * the named hard cases: rotated-box edge, tangent sphere, origin inside,
//!     capsule end cap, slab-parallel ray, equal-t tie, maxDist, empty cell;
//!   * determinism: the same world queried twice gives identical id order and
//!     identical f32 bits;
//!   * overflow: collider 4097 is refused loudly and is not added.

const std = @import("std");
const phys = @import("phys3d.zig");
const rotor = @import("rotor.zig");

const V3 = [3]f64;
const INF64: f64 = std.math.inf(f64);

fn v3(x: f32, y: f32, z: f32) phys.Vec3 {
    return phys.vec3(x, y, z);
}

fn dsub(a: V3, b: V3) V3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn dadd(a: V3, b: V3) V3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn dmul(a: V3, s: f64) V3 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

fn ddot(a: V3, b: V3) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn dunit(v: V3) V3 {
    const l2 = ddot(v, v);
    if (l2 == 0.0) return .{ 0.0, 0.0, 0.0 };
    const inv = 1.0 / @sqrt(l2);
    return .{ v[0] * inv, v[1] * inv, v[2] * inv };
}

fn fromVec3(v: phys.Vec3) V3 {
    return .{ @as(f64, v.x), @as(f64, v.y), @as(f64, v.z) };
}

fn toV3(a: [3]f64) V3 {
    return .{ @floatCast(a[0]), @floatCast(a[1]), @floatCast(a[2]) };
}

fn quatNormD(q: rotor.Rotor) [4]f64 {
    const w: f64 = q[0];
    const x: f64 = q[1];
    const y: f64 = q[2];
    const z: f64 = q[3];
    const n = @sqrt(w * w + x * x + y * y + z * z);
    if (n == 0.0) return .{ 1.0, 0.0, 0.0, 0.0 };
    return .{ w / n, x / n, y / n, z / n };
}

/// Independent f64 quaternion -> row-major 3x3 rotation.
fn quatToM3D(q0: rotor.Rotor) [9]f64 {
    const q = quatNormD(q0);
    const w = q[0];
    const x = q[1];
    const y = q[2];
    const z = q[3];
    return .{
        1.0 - 2.0 * (y * y + z * z), 2.0 * (x * y - w * z),       2.0 * (x * z + w * y),
        2.0 * (x * y + w * z),       1.0 - 2.0 * (x * x + z * z), 2.0 * (y * z - w * x),
        2.0 * (x * z - w * y),       2.0 * (y * z + w * x),       1.0 - 2.0 * (x * x + y * y),
    };
}

const RefKind = enum { box, sphere, capsule };

const RefCollider = struct {
    kind: RefKind,
    center: V3 = .{ 0, 0, 0 },
    half: V3 = .{ 0, 0, 0 },
    radius: f64 = 0,
    a: V3 = .{ 0, 0, 0 },
    b: V3 = .{ 0, 0, 0 },
    m: [9]f64 = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1 },
};

const RefHit = struct {
    t: f64,
    id: u32,
    point: V3,
    normal: V3,
};

fn refDistSqPointSegment(p: V3, a: V3, b: V3) f64 {
    const ab = dsub(b, a);
    const len2 = ddot(ab, ab);
    var t: f64 = 0.0;
    if (len2 != 0.0) {
        t = ddot(dsub(p, a), ab) / len2;
        t = @max(@as(f64, 0.0), @min(@as(f64, 1.0), t));
    }
    const q = dadd(a, dmul(ab, t));
    const d = dsub(p, q);
    return ddot(d, d);
}

fn refOverlapMargin(rc: *const RefCollider, center: V3, radius: f64) f64 {
    switch (rc.kind) {
        .sphere => {
            const dv = dsub(center, rc.center);
            return @sqrt(ddot(dv, dv)) - (radius + rc.radius);
        },
        .capsule => {
            return @sqrt(refDistSqPointSegment(center, rc.a, rc.b)) - (radius + rc.radius);
        },
        .box => {
            const rel = dsub(center, rc.center);
            // local = R^T * rel, m is row-major
            const lx = rc.m[0] * rel[0] + rc.m[3] * rel[1] + rc.m[6] * rel[2];
            const ly = rc.m[1] * rel[0] + rc.m[4] * rel[1] + rc.m[7] * rel[2];
            const lz = rc.m[2] * rel[0] + rc.m[5] * rel[1] + rc.m[8] * rel[2];
            const dx = lx - @max(-rc.half[0], @min(rc.half[0], lx));
            const dy = ly - @max(-rc.half[1], @min(rc.half[1], ly));
            const dz = lz - @max(-rc.half[2], @min(rc.half[2], lz));
            return @sqrt(dx * dx + dy * dy + dz * dz) - radius;
        },
    }
}

const RefInterval = struct { lo: f64, hi: f64 };

fn refQuadInterval(A: f64, h: f64, C: f64) ?RefInterval {
    if (A == 0.0) {
        if (C <= 0.0) return .{ .lo = -INF64, .hi = INF64 };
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

fn refSpherePiece(o: V3, d: V3, A: f64, center: V3, radius: f64) ?RefInterval {
    const oc = dsub(o, center);
    const h = ddot(oc, d);
    const C = ddot(oc, oc) - radius * radius;
    return refQuadInterval(A, h, C);
}

fn refClip(iv: RefInterval, maxDist: f64) ?RefInterval {
    const lo = @max(iv.lo, 0.0);
    const hi = @min(iv.hi, maxDist);
    if (lo > hi) return null;
    return .{ .lo = lo, .hi = hi };
}

fn refRayCollider(rc: *const RefCollider, o: V3, d: V3, A: f64, maxDist: f64) ?struct { t: f64, normal: V3 } {
    switch (rc.kind) {
        .sphere => {
            const oc = dsub(o, rc.center);
            const h = ddot(oc, d);
            const C = ddot(oc, oc) - rc.radius * rc.radius;
            if (C <= 0.0) return .{ .t = 0.0, .normal = dmul(dunit(d), -1.0) };
            const disc = h * h - A * C;
            if (disc < 0.0) return null;
            const s = @sqrt(disc);
            const q = -(h + std.math.copysign(s, h));
            if (q == 0.0) return null;
            const t1 = q / A;
            const t2 = C / q;
            const t = @min(t1, t2);
            if (t < 0.0 or t > maxDist) return null;
            const p = dadd(o, dmul(d, t));
            return .{ .t = t, .normal = dunit(dsub(p, rc.center)) };
        },
        .box => {
            const rel = dsub(o, rc.center);
            // local = R^T * rel (row-major R -> transpose rows are columns)
            const lo = [3]f64{
                rc.m[0] * rel[0] + rc.m[3] * rel[1] + rc.m[6] * rel[2],
                rc.m[1] * rel[0] + rc.m[4] * rel[1] + rc.m[7] * rel[2],
                rc.m[2] * rel[0] + rc.m[5] * rel[1] + rc.m[8] * rel[2],
            };
            const ld = [3]f64{
                rc.m[0] * d[0] + rc.m[3] * d[1] + rc.m[6] * d[2],
                rc.m[1] * d[0] + rc.m[4] * d[1] + rc.m[7] * d[2],
                rc.m[2] * d[0] + rc.m[5] * d[1] + rc.m[8] * d[2],
            };
            if (@abs(lo[0]) <= rc.half[0] and @abs(lo[1]) <= rc.half[1] and @abs(lo[2]) <= rc.half[2]) {
                return .{ .t = 0.0, .normal = dmul(dunit(d), -1.0) };
            }
            var tmin: f64 = -INF64;
            var tmax: f64 = INF64;
            var hit_axis: usize = 0;
            var hit_sign: f64 = -1.0;
            for (0..3) |ax| {
                const oo = lo[ax];
                const dd = ld[ax];
                const hh = rc.half[ax];
                if (dd == 0.0) {
                    if (oo < -hh or oo > hh) return null;
                } else {
                    var t1 = (-hh - oo) / dd;
                    var t2 = (hh - oo) / dd;
                    if (t1 > t2) {
                        const tmp = t1;
                        t1 = t2;
                        t2 = tmp;
                    }
                    if (t1 > tmin) {
                        tmin = t1;
                        hit_axis = ax;
                        hit_sign = if (dd > 0.0) -1.0 else 1.0;
                    }
                    if (t2 < tmax) tmax = t2;
                }
                if (tmin > tmax) return null;
            }
            if (tmin < 0.0 or tmin > maxDist) return null;
            const n = V3{
                hit_sign * rc.m[hit_axis],
                hit_sign * rc.m[3 + hit_axis],
                hit_sign * rc.m[6 + hit_axis],
            };
            return .{ .t = tmin, .normal = n };
        },
        .capsule => {
            const r2 = rc.radius * rc.radius;
            if (refDistSqPointSegment(o, rc.a, rc.b) <= r2) {
                return .{ .t = 0.0, .normal = dmul(dunit(d), -1.0) };
            }
            const ab = dsub(rc.b, rc.a);
            const len2 = ddot(ab, ab);
            if (len2 == 0.0) {
                if (refSpherePiece(o, d, A, rc.a, rc.radius)) |iv| {
                    if (refClip(iv, maxDist)) |cl| {
                        const p = dadd(o, dmul(d, cl.lo));
                        return .{ .t = cl.lo, .normal = dunit(dsub(p, rc.a)) };
                    }
                }
                return null;
            }
            var have = false;
            var best_t: f64 = INF64;
            var best_n: V3 = .{ 0, 0, 0 };
            {
                const oa = dsub(o, rc.a);
                const s0 = ddot(oa, ab) / len2;
                const sd = ddot(d, ab) / len2;
                const op = dsub(oa, dmul(ab, s0));
                const dp = dsub(d, dmul(ab, sd));
                const Ap = ddot(dp, dp);
                const hp = ddot(op, dp);
                const Cp = ddot(op, op) - r2;
                if (refQuadInterval(Ap, hp, Cp)) |iv0| {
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
                        if (refClip(iv, maxDist)) |cl| {
                            const t = cl.lo;
                            const p = dadd(o, dmul(d, t));
                            const s = ddot(dsub(p, rc.a), ab) / len2;
                            const radial = dsub(p, dadd(rc.a, dmul(ab, s)));
                            best_t = t;
                            best_n = dunit(radial);
                            have = true;
                        }
                    }
                }
            }
            const caps = [2]V3{ rc.a, rc.b };
            for (caps) |cc| {
                if (refSpherePiece(o, d, A, cc, rc.radius)) |iv| {
                    if (refClip(iv, maxDist)) |cl| {
                        const t = cl.lo;
                        if (!have or t < best_t) {
                            const p = dadd(o, dmul(d, t));
                            best_t = t;
                            best_n = dunit(dsub(p, cc));
                            have = true;
                        }
                    }
                }
            }
            if (!have) return null;
            return .{ .t = best_t, .normal = best_n };
        },
    }
}

fn refRayCast(refs: []const RefCollider, origin: phys.Vec3, dir: phys.Vec3, maxDist: f32) ?RefHit {
    if (maxDist < 0.0) return null;
    const o = fromVec3(origin);
    const d = fromVec3(dir);
    const A = ddot(d, d);
    if (A == 0.0) return null;
    const md: f64 = maxDist;
    var have = false;
    var best: RefHit = .{ .t = 0, .id = 0, .point = .{ 0, 0, 0 }, .normal = .{ 0, 0, 0 } };
    for (refs, 0..) |*rc, id| {
        if (refRayCollider(rc, o, d, A, md)) |h| {
            if (!have or h.t < best.t) {
                have = true;
                best = .{
                    .t = h.t,
                    .id = @intCast(id),
                    .point = dadd(o, dmul(d, h.t)),
                    .normal = h.normal,
                };
            }
        }
    }
    if (!have) return null;
    return best;
}

fn refOverlapIds(refs: []const RefCollider, center: phys.Vec3, radius: f32, out: []u32) u32 {
    const c = fromVec3(center);
    const r: f64 = radius;
    var n: u32 = 0;
    for (refs, 0..) |*rc, id| {
        if (refOverlapMargin(rc, c, r) <= 0.0) {
            out[n] = @intCast(id);
            n += 1;
        }
    }
    return n;
}

fn fabsf(x: f32) f32 {
    return @abs(x);
}

fn vecDiff(a: phys.Vec3, b: V3) f64 {
    const ax: f64 = a.x;
    const ay: f64 = a.y;
    const az: f64 = a.z;
    return @max(@abs(ax - b[0]), @max(@abs(ay - b[1]), @abs(az - b[2])));
}

// ------------------------------ known hard cases ---------------------------

test "hard case: ray through a rotated box edge" {
    phys.reset();
    const q = rotor.fromAxisAngle(0.0, 0.0, 1.0, 0.7853981633974483);
    const center = v3(1.0, 2.0, 3.0);
    _ = try phys.addBox(center, v3(1.0, 1.0, 1.0), q);
    // local ray from (2,2,0) along (-1,-1,0) crosses the box edge at (1,1,0)
    const lo = rotor.applyPoint(q, 2.0, 2.0, 0.0);
    const ld = rotor.applyPoint(q, -1.0, -1.0, 0.0);
    const o = v3(center.x + lo[0], center.y + lo[1], center.z + lo[2]);
    const d = v3(ld[0], ld[1], ld[2]);
    const hit = phys.rayCast(o, d, 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), hit.id);
    try std.testing.expect(@abs(hit.t - 1.0) <= 1e-5);
    const want_p = sel(rotor.applyPoint(q, 1.0, 1.0, 0.0));
    try std.testing.expect(vecDiff(hit.point, .{
        @as(f64, center.x) + want_p[0],
        @as(f64, center.y) + want_p[1],
        @as(f64, center.z) + want_p[2],
    }) <= 1e-4);
    // the chosen face normal is the rotated +x face (d_local.x < 0)
    const want_n = sel(rotor.applyPoint(q, 1.0, 0.0, 0.0));
    try std.testing.expect(vecDiff(hit.normal, want_n) <= 1e-4);

    // a ray riding along the far edge line (1,1,z) also enters the edge
    const eo_l = rotor.applyPoint(q, 1.0, 1.0, -3.0);
    const ed_l = rotor.applyPoint(q, 0.0, 0.0, 1.0);
    const eo = v3(center.x + eo_l[0], center.y + eo_l[1], center.z + eo_l[2]);
    const ed = v3(ed_l[0], ed_l[1], ed_l[2]);
    const eh = phys.rayCast(eo, ed, 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(@abs(eh.t - 2.0) <= 1e-4);
    const want_n2 = sel(rotor.applyPoint(q, 0.0, 0.0, -1.0));
    try std.testing.expect(vecDiff(eh.normal, want_n2) <= 1e-4);
}

fn sel(a: [3]f32) V3 {
    return .{ @as(f64, a[0]), @as(f64, a[1]), @as(f64, a[2]) };
}

test "hard case: tangent sphere ray" {
    phys.reset();
    _ = try phys.addSphere(v3(0.0, 0.0, 0.0), 1.0);
    const hit = phys.rayCast(v3(-2.0, 1.0, 0.0), v3(1.0, 0.0, 0.0), 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), hit.id);
    try std.testing.expect(@abs(hit.t - 2.0) <= 1e-6);
    try std.testing.expect(vecDiff(hit.normal, .{ 0.0, 1.0, 0.0 }) <= 1e-5);
    try std.testing.expect(vecDiff(hit.point, .{ 0.0, 1.0, 0.0 }) <= 1e-5);
    // a parallel ray one unit above is a clean miss
    const miss = phys.rayCast(v3(-2.0, 2.0, 0.0), v3(1.0, 0.0, 0.0), 10.0);
    try std.testing.expect(miss == null);
}

test "hard case: origin inside a box" {
    phys.reset();
    _ = try phys.addBox(v3(0.0, 0.0, 0.0), v3(1.0, 2.0, 3.0), rotor.IDENTITY);
    const hit = phys.rayCast(v3(0.2, -0.5, 1.0), v3(0.0, 0.0, 1.0), 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 0.0), hit.t);
    try std.testing.expect(vecDiff(hit.normal, .{ 0.0, 0.0, -1.0 }) <= 1e-6);
    try std.testing.expect(vecDiff(hit.point, .{ 0.2, -0.5, 1.0 }) <= 1e-6);

    // the same rule for a ray that starts inside a sphere
    phys.reset();
    _ = try phys.addSphere(v3(0.0, 0.0, 0.0), 2.0);
    const sh = phys.rayCast(v3(0.0, 1.0, 0.0), v3(0.0, 1.0, 0.0), 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 0.0), sh.t);
    try std.testing.expect(vecDiff(sh.normal, .{ 0.0, -1.0, 0.0 }) <= 1e-6);
}

test "hard case: capsule end-cap hit" {
    phys.reset();
    _ = try phys.addCapsule(v3(0.0, -2.0, 0.0), v3(0.0, 2.0, 0.0), 0.5);
    const hit = phys.rayCast(v3(0.0, 4.0, 0.0), v3(0.0, -1.0, 0.0), 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(@abs(hit.t - 1.5) <= 1e-6);
    try std.testing.expect(vecDiff(hit.normal, .{ 0.0, 1.0, 0.0 }) <= 1e-5);
    try std.testing.expect(vecDiff(hit.point, .{ 0.0, 2.5, 0.0 }) <= 1e-5);
    // side hit (cylinder piece): from x = 3, y = 0, direction -x
    const side = phys.rayCast(v3(3.0, 0.0, 0.0), v3(-1.0, 0.0, 0.0), 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(@abs(side.t - 2.5) <= 1e-6);
    try std.testing.expect(vecDiff(side.normal, .{ 1.0, 0.0, 0.0 }) <= 1e-5);
}

test "hard case: ray exactly parallel to a slab" {
    phys.reset();
    _ = try phys.addBox(v3(0.0, 0.0, 0.0), v3(1.0, 1.0, 1.0), rotor.IDENTITY);
    // parallel to the y and z slabs, inside both -> hits the x face
    const hit = phys.rayCast(v3(-3.0, 0.5, 0.0), v3(1.0, 0.0, 0.0), 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(@abs(hit.t - 2.0) <= 1e-6);
    try std.testing.expect(vecDiff(hit.normal, .{ -1.0, 0.0, 0.0 }) <= 1e-6);
    // parallel outside the y slab -> clean miss
    const miss = phys.rayCast(v3(-3.0, 2.0, 0.0), v3(1.0, 0.0, 0.0), 10.0);
    try std.testing.expect(miss == null);
}

test "hard case: tie on equal t" {
    phys.reset();
    // both spheres' near faces are at x = 1.5 exactly (dyadic coordinates)
    _ = try phys.addSphere(v3(3.0, 0.0, 0.0), 1.5);
    _ = try phys.addSphere(v3(2.0, 0.0, 0.0), 0.5);
    const hit = phys.rayCast(v3(0.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 10.0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 1.5), hit.t);
    try std.testing.expectEqual(@as(u32, 0), hit.id); // lowest id wins the tie
}

test "hard case: collider outside maxDist" {
    phys.reset();
    _ = try phys.addSphere(v3(5.0, 0.0, 0.0), 1.0);
    const miss = phys.rayCast(v3(0.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 3.0);
    try std.testing.expect(miss == null);
    const hit = phys.rayCast(v3(0.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 4.5) orelse return error.TestUnexpectedResult;
    try std.testing.expect(@abs(hit.t - 4.0) <= 1e-6);
}

test "hard case: an empty cell" {
    phys.reset();
    _ = try phys.addSphere(v3(0.0, 0.0, 0.0), 0.5);
    var out: [phys.MAX_COLLIDERS]u32 = undefined;
    try std.testing.expectEqual(@as(u32, 1), try phys.overlapSphere(v3(0.0, 0.0, 0.0), 1.0, out[0..]));
    // 20 units away: x=20 / 4 = cell 5, the collider is in cell 0
    try std.testing.expectEqual(@as(u32, 0), try phys.overlapSphere(v3(20.0, 0.0, 0.0), 0.5, out[0..]));
    try std.testing.expect(phys.rayCast(v3(20.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 5.0) == null);
}

test "overflow: collider 4097 is refused loudly and not added" {
    phys.reset();
    var i: u32 = 0;
    while (i < phys.MAX_COLLIDERS) : (i += 1) {
        const id = try phys.addSphere(v3(0.0, 0.0, 0.0), 0.5);
        try std.testing.expectEqual(i, id);
    }
    try std.testing.expectEqual(phys.MAX_COLLIDERS, phys.count());
    try std.testing.expectEqual(phys.Status.ok, phys.last_status);
    try std.testing.expectError(error.WorldFull, phys.addSphere(v3(10000.0, 0.0, 0.0), 1.0));
    try std.testing.expectEqual(phys.Status.full, phys.last_status);
    try std.testing.expectEqual(@as(u32, 1), phys.overflow_events);
    try std.testing.expectEqual(phys.MAX_COLLIDERS, phys.count());
    try std.testing.expect(phys.get(phys.MAX_COLLIDERS) == null);
    // the refused collider at x = 10000 is not in the world
    var out: [phys.MAX_COLLIDERS]u32 = undefined;
    try std.testing.expectEqual(@as(u32, 0), try phys.overlapSphere(v3(10000.0, 0.0, 0.0), 1.0, out[0..]));
    phys.reset();
    try std.testing.expectEqual(@as(u32, 0), phys.count());
    try std.testing.expectEqual(phys.Status.ok, phys.last_status);
    try std.testing.expectEqual(@as(u32, 0), phys.overflow_events);
    _ = try phys.addSphere(v3(0.0, 0.0, 0.0), 1.0);
}

test "collider AABBs are stored beside the collider" {
    phys.reset();
    const q = rotor.fromAxisAngle(0.3, -0.7, 0.5, 1.2);
    const center = v3(1.5, -2.0, 0.25);
    const half = v3(0.75, 1.25, 2.0);
    const id = try phys.addBox(center, half, q);
    const c = phys.get(id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(phys.Kind.box, c.kind);
    try std.testing.expectEqual(center.x, c.center.x);
    try std.testing.expectEqual(half.z, c.half.z);
    try std.testing.expectEqual(@as(f32, 1.0), rotor.norm(c.rotor));
    try std.testing.expectEqual(@as(f32, 1.0), rotor.norm(c.inv_rotor));
    const m = quatToM3D(q);
    const ex = @abs(m[0]) * @as(f64, half.x) + @abs(m[1]) * @as(f64, half.y) + @abs(m[2]) * @as(f64, half.z);
    const ey = @abs(m[3]) * @as(f64, half.x) + @abs(m[4]) * @as(f64, half.y) + @abs(m[5]) * @as(f64, half.z);
    const ez = @abs(m[6]) * @as(f64, half.x) + @abs(m[7]) * @as(f64, half.y) + @abs(m[8]) * @as(f64, half.z);
    try std.testing.expect(@abs(@as(f64, c.aabb_min.x) - (@as(f64, center.x) - ex)) <= 1e-4);
    try std.testing.expect(@abs(@as(f64, c.aabb_max.y) - (@as(f64, center.y) + ey)) <= 1e-4);
    try std.testing.expect(@abs(@as(f64, c.aabb_max.z) - (@as(f64, center.z) + ez)) <= 1e-4);
    // every corner of the box lies inside the stored AABB (within rounding)
    for (0..8) |corner| {
        const sx: f32 = if ((corner & 1) != 0) half.x else -half.x;
        const sy: f32 = if ((corner & 2) != 0) half.y else -half.y;
        const sz: f32 = if ((corner & 4) != 0) half.z else -half.z;
        const p = rotor.applyPoint(c.rotor, sx, sy, sz);
        try std.testing.expect(center.x + p[0] <= c.aabb_max.x + 1e-4);
        try std.testing.expect(center.x + p[0] >= c.aabb_min.x - 1e-4);
        try std.testing.expect(center.y + p[1] <= c.aabb_max.y + 1e-4);
        try std.testing.expect(center.y + p[1] >= c.aabb_min.y - 1e-4);
        try std.testing.expect(center.z + p[2] <= c.aabb_max.z + 1e-4);
        try std.testing.expect(center.z + p[2] >= c.aabb_min.z - 1e-4);
    }
}

test "determinism: same world queried twice gives identical ids and bits" {
    phys.reset();
    _ = try phys.addBox(v3(-1.0, 0.5, 4.0), v3(1.0, 0.75, 1.25), rotor.fromAxisAngle(0.2, 0.3, 0.9, 0.8));
    _ = try phys.addSphere(v3(3.0, -0.5, 5.0), 1.0);
    _ = try phys.addSphere(v3(3.0, 0.5, 5.0), 0.75);
    _ = try phys.addCapsule(v3(-3.0, -1.0, 5.0), v3(-3.0, 1.5, 5.0), 0.5);
    _ = try phys.addBox(v3(6.0, 2.0, 5.0), v3(0.5, 2.0, 0.5), rotor.fromAxisAngle(0.0, 1.0, 0.0, 0.6));

    var a: [phys.MAX_COLLIDERS]u32 = undefined;
    var b: [phys.MAX_COLLIDERS]u32 = undefined;
    const na = try phys.overlapSphere(v3(0.0, 0.0, 5.0), 4.0, a[0..]);
    const nb = try phys.overlapSphere(v3(0.0, 0.0, 5.0), 4.0, b[0..]);
    try std.testing.expectEqual(na, nb);
    try std.testing.expectEqualSlices(u32, a[0..na], b[0..nb]);
    try std.testing.expect(na > 0);

    const origins = [_]phys.Vec3{
        v3(-8.0, 0.0, 5.0), v3(3.0, 0.0, -5.0), v3(0.0, 5.0, 5.0),
        v3(-3.0, 4.0, 5.0), v3(10.0, 0.0, 5.0), v3(0.0, -10.0, 5.0),
    };
    const dirs = [_]phys.Vec3{
        v3(1.0, 0.0, 0.0), v3(0.0, 0.0, 1.0), v3(0.0, -1.0, 0.0),
        v3(0.0, -1.0, 0.0), v3(-1.0, 0.0, 0.0), v3(0.0, 1.0, 0.0),
    };
    var ray_count: u32 = 0;
    for (origins, dirs) |o, d| {
        const h1 = phys.rayCast(o, d, 30.0);
        const h2 = phys.rayCast(o, d, 30.0);
        try std.testing.expectEqual(h1 != null, h2 != null);
        if (h1) |x| {
            const y = h2.?;
            try std.testing.expectEqual(x.id, y.id);
            try std.testing.expectEqual(@as(u32, @bitCast(x.t)), @as(u32, @bitCast(y.t)));
            try std.testing.expectEqual(@as(u32, @bitCast(x.point.x)), @as(u32, @bitCast(y.point.x)));
            try std.testing.expectEqual(@as(u32, @bitCast(x.point.y)), @as(u32, @bitCast(y.point.y)));
            try std.testing.expectEqual(@as(u32, @bitCast(x.point.z)), @as(u32, @bitCast(y.point.z)));
            try std.testing.expectEqual(@as(u32, @bitCast(x.normal.x)), @as(u32, @bitCast(y.normal.x)));
            try std.testing.expectEqual(@as(u32, @bitCast(x.normal.y)), @as(u32, @bitCast(y.normal.y)));
            try std.testing.expectEqual(@as(u32, @bitCast(x.normal.z)), @as(u32, @bitCast(y.normal.z)));
            ray_count += 1;
        }
    }
    std.debug.print("PHYS3D determinism overlap={d} rays_hit={d} same=1\n", .{ na, ray_count });
}

// ------------------------- seeded random vs f64 reference -------------------

const RCAP = 24;

fn randUnit(rnd: std.Random) V3 {
    while (true) {
        const x = rnd.float(f64) * 2.0 - 1.0;
        const y = rnd.float(f64) * 2.0 - 1.0;
        const z = rnd.float(f64) * 2.0 - 1.0;
        const l2 = x * x + y * y + z * z;
        if (l2 > 0.05 and l2 <= 1.0) {
            const inv = 1.0 / @sqrt(l2);
            return .{ x * inv, y * inv, z * inv };
        }
    }
}

fn randCoord(rnd: std.Random, span: f32) f32 {
    return (rnd.float(f32) * 2.0 - 1.0) * span;
}

fn buildRandomWorld(rnd: std.Random, refs: *[RCAP]RefCollider) usize {
    phys.reset();
    var n: usize = 0;
    var i: usize = 0;
    while (i < RCAP) : (i += 1) {
        const kind: usize = i % 3;
        const center = v3(randCoord(rnd, 7.0), randCoord(rnd, 7.0), randCoord(rnd, 7.0));
        if (kind == 0) {
            const half_raw = if (i == 1) 4.5 else (0.35 + rnd.float(f32) * 1.65);
            const half = v3(
                half_raw,
                0.35 + rnd.float(f32) * 1.65,
                0.35 + rnd.float(f32) * 1.65,
            );
            const ax = randUnit(rnd);
            const ang = (rnd.float(f32) * 2.0 - 1.0) * std.math.pi;
            const q = rotor.fromAxisAngle(@floatCast(ax[0]), @floatCast(ax[1]), @floatCast(ax[2]), ang);
            const id = try_phys_addBox(center, half, q);
            refs[n] = .{
                .kind = .box,
                .center = .{ @as(f64, center.x), @as(f64, center.y), @as(f64, center.z) },
                .half = .{ @as(f64, half.x), @as(f64, half.y), @as(f64, half.z) },
                .m = quatToM3D(q),
            };
            std.debug.assert(id == n);
        } else if (kind == 1) {
            const r = 0.3 + rnd.float(f32) * 1.7;
            const id = try_phys_addSphere(center, r);
            refs[n] = .{
                .kind = .sphere,
                .center = .{ @as(f64, center.x), @as(f64, center.y), @as(f64, center.z) },
                .radius = @as(f64, r),
            };
            std.debug.assert(id == n);
        } else {
            const a = v3(randCoord(rnd, 7.0), randCoord(rnd, 7.0), randCoord(rnd, 7.0));
            const b = v3(randCoord(rnd, 7.0), randCoord(rnd, 7.0), randCoord(rnd, 7.0));
            const r = 0.25 + rnd.float(f32) * 0.85;
            const id = try_phys_addCapsule(a, b, r);
            refs[n] = .{
                .kind = .capsule,
                .a = .{ @as(f64, a.x), @as(f64, a.y), @as(f64, a.z) },
                .b = .{ @as(f64, b.x), @as(f64, b.y), @as(f64, b.z) },
                .radius = @as(f64, r),
            };
            std.debug.assert(id == n);
        }
        n += 1;
    }
    return n;
}

// The helper functions cannot return the error union in a loop without `try`
// in a non-test fn, so the test-facing world builder uses these wrappers.
fn try_phys_addBox(center: phys.Vec3, half: phys.Vec3, q: rotor.Rotor) u32 {
    return phys.addBox(center, half, q) catch unreachable;
}
fn try_phys_addSphere(center: phys.Vec3, r: f32) u32 {
    return phys.addSphere(center, r) catch unreachable;
}
fn try_phys_addCapsule(a: phys.Vec3, b: phys.Vec3, r: f32) u32 {
    return phys.addCapsule(a, b, r) catch unreachable;
}

test "random worlds: 2,500 queries against the f64 reference" {
    var prng = std.Random.DefaultPrng.init(0x5EED_3D01);
    const rnd = prng.random();
    var refs: [RCAP]RefCollider = undefined;
    var out_phys: [phys.MAX_COLLIDERS]u32 = undefined;
    var out_ref: [phys.MAX_COLLIDERS]u32 = undefined;

    var overlap_cases: u32 = 0;
    var ray_cases: u32 = 0;
    var overlap_hits: u32 = 0;
    var ray_hits: u32 = 0;
    var hit_by_kind = [3]u32{ 0, 0, 0 };
    var ambiguous_overlap: u32 = 0;
    var ambiguous_ray: u32 = 0;
    var worlds: u32 = 0;
    while (worlds < 20) : (worlds += 1) {
        const n_ref = buildRandomWorld(rnd, &refs);
        const nrefs = refs[0..n_ref];

        // 50 overlapSphere queries a world
        var qi: u32 = 0;
        while (qi < 50) : (qi += 1) {
            const center = v3(randCoord(rnd, 10.0), randCoord(rnd, 10.0), randCoord(rnd, 10.0));
            const radius = rnd.float(f32) * 3.0;
            const got_n = try phys.overlapSphere(center, radius, out_phys[0..]);
            const want_n = refOverlapIds(nrefs, center, radius, out_ref[0..]);
            overlap_cases += 1;
            overlap_hits += got_n;
            if (got_n != want_n) {
                // classify a pure boundary disagreement (f32 vs f64 rounding)
                var only_got = false;
                for (out_phys[0..got_n]) |id| {
                    if (std.mem.indexOfScalar(u32, out_ref[0..want_n], id) == null) {
                        const margin = refOverlapMargin(&nrefs[id], fromVec3(center), @as(f64, radius));
                        if (@abs(margin) > 2e-4) {
                            std.debug.print("OVERLAP MISMATCH extra id={d} margin={e}\n", .{ id, margin });
                            return error.TestUnexpectedResult;
                        }
                        only_got = true;
                    }
                }
                for (out_ref[0..want_n]) |id| {
                    if (std.mem.indexOfScalar(u32, out_phys[0..got_n], id) == null) {
                        const margin = refOverlapMargin(&nrefs[id], fromVec3(center), @as(f64, radius));
                        if (@abs(margin) > 2e-4) {
                            std.debug.print("OVERLAP MISMATCH missing id={d} margin={e}\n", .{ id, margin });
                            return error.TestUnexpectedResult;
                        }
                        only_got = true;
                    }
                }
                if (only_got) ambiguous_overlap += 1 else return error.TestUnexpectedResult;
            } else {
                try std.testing.expectEqualSlices(u32, out_ref[0..want_n], out_phys[0..got_n]);
            }
        }

        // 75 rays a world: 50 generic + 25 aimed at a collider
        var ri: u32 = 0;
        while (ri < 75) : (ri += 1) {
            var origin: phys.Vec3 = undefined;
            var dir: phys.Vec3 = undefined;
            var maxd: f32 = undefined;
            if (ri < 50) {
                origin = v3(randCoord(rnd, 12.0), randCoord(rnd, 12.0), randCoord(rnd, 12.0));
                const du = randUnit(rnd);
                dir = v3(@floatCast(du[0]), @floatCast(du[1]), @floatCast(du[2]));
                maxd = 1.0 + rnd.float(f32) * 28.0;
            } else {
                origin = v3(randCoord(rnd, 12.0), randCoord(rnd, 12.0), randCoord(rnd, 12.0));
                const ti = rnd.intRangeAtMost(usize, 0, n_ref - 1);
                const tc = nrefs[ti];
                const target: V3 = switch (tc.kind) {
                    .box => tc.center,
                    .sphere => tc.center,
                    .capsule => dadd(tc.a, dmul(dsub(tc.b, tc.a), 0.5)),
                };
                const jitter = V3{
                    rnd.float(f64) * 1.6 - 0.8,
                    rnd.float(f64) * 1.6 - 0.8,
                    rnd.float(f64) * 1.6 - 0.8,
                };
                const aim = dadd(target, jitter);
                const dv = dsub(aim, fromVec3(origin));
                const du = dunit(dv);
                dir = v3(@floatCast(du[0]), @floatCast(du[1]), @floatCast(du[2]));
                maxd = 5.0 + rnd.float(f32) * 25.0;
            }
            const got = phys.rayCast(origin, dir, maxd);
            const ref = refRayCast(nrefs, origin, dir, maxd);
            ray_cases += 1;
            if (got == null and ref == null) continue;
            if (got == null or ref == null) {
                // only a clear miss/hit disagreement is a failure
                const ref_hit = refRayCast(nrefs, origin, dir, 1.0e6);
                if (ref_hit) |rh| {
                    if (rh.t > maxd - 1e-3) {
                        ambiguous_ray += 1;
                        continue;
                    }
                }
                std.debug.print("RAY MISMATCH got={any} ref={any} maxd={d}\n", .{ got != null, ref != null, maxd });
                return error.TestUnexpectedResult;
            }
            const g = got.?;
            const r = ref.?;
            if (g.id != r.id) {
                std.debug.print("RAY ID MISMATCH got={d} ref={d} tg={d} tr={d}\n", .{ g.id, r.id, g.t, r.t });
                return error.TestUnexpectedResult;
            }
            const t_scale = @max(@as(f64, 1.0), @abs(r.t));
            if (@abs(@as(f64, g.t) - r.t) > 3e-3 * t_scale) {
                std.debug.print("RAY T MISMATCH id={d} got={d} ref={d}\n", .{ g.id, g.t, r.t });
                return error.TestUnexpectedResult;
            }
            if (vecDiff(g.point, r.point) > 3e-3 * t_scale) {
                std.debug.print("RAY POINT MISMATCH id={d}\n", .{g.id});
                return error.TestUnexpectedResult;
            }
            const gd = fromVec3(g.normal);
            const gn = dunit(gd);
            const rn = dunit(r.normal);
            const ndot = ddot(gn, rn);
            if (ndot < 0.998) {
                std.debug.print("RAY NORMAL MISMATCH id={d} dot={d} g=({d},{d},{d}) r=({d},{d},{d})\n", .{
                    g.id, ndot, gn[0], gn[1], gn[2], rn[0], rn[1], rn[2],
                });
                return error.TestUnexpectedResult;
            }
            ray_hits += 1;
            const kind_idx: usize = switch (nrefs[g.id].kind) {
                .box => 0,
                .sphere => 1,
                .capsule => 2,
            };
            hit_by_kind[kind_idx] += 1;
        }
    }
    std.debug.print(
        "PHYS3D random cases={d} overlaps={d} rays={d} overlap_hits={d} ray_hits={d} hit_box={d} hit_sphere={d} hit_capsule={d} ambiguous_overlap={d} ambiguous_ray={d}\n",
        .{ overlap_cases + ray_cases, overlap_cases, ray_cases, overlap_hits, ray_hits, hit_by_kind[0], hit_by_kind[1], hit_by_kind[2], ambiguous_overlap, ambiguous_ray },
    );
    try std.testing.expect(overlap_cases + ray_cases >= 2000);
    try std.testing.expect(hit_by_kind[0] > 0 and hit_by_kind[1] > 0 and hit_by_kind[2] > 0);
    try std.testing.expect(ambiguous_overlap <= overlap_cases / 20);
    try std.testing.expect(ambiguous_ray <= ray_cases / 20);
}
