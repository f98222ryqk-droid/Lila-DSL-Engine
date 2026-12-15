//! A1 — the deliberate-corruption probe for the 3D collision world.
//!
//! The gate runs this FIRST. Each wrong query is computed beside the real
//! one and MUST change the result (the sabotage "lands"); only then is it
//! "caught". The probe prints `landed=1 caught=1` on every line and exits 3
//! only when all corruptions landed. Exit 0 means a corruption slipped
//! through and the gate fails as vacuous.
//!
//!   1. rotated box ray: a query that ignores the box rotor and slabs against
//!      its world AABB (wrong t and wrong normal)
//!   2. tie on equal t: a query that lets the higher id win instead of the
//!      lowest id
//!   3. maxDist: a query that ignores the maxDist bound (collider outside it)

const std = @import("std");
const phys = @import("phys3d.zig");
const rotor = @import("rotor.zig");

fn v3(x: f32, y: f32, z: f32) phys.Vec3 {
    return phys.vec3(x, y, z);
}

/// The wrong query for a box: ignore the rotor, slab against the stored AABB.
/// Returns the entry t and a world-axis normal.
fn corruptBoxRay(c: *const phys.Collider, o: phys.Vec3, d: phys.Vec3, maxd: f32) ?struct { t: f32, nx: f32, ny: f32, nz: f32 } {
    const lo = [3]f32{ c.aabb_min.x, c.aabb_min.y, c.aabb_min.z };
    const hi = [3]f32{ c.aabb_max.x, c.aabb_max.y, c.aabb_max.z };
    const oo = [3]f32{ o.x, o.y, o.z };
    const dd = [3]f32{ d.x, d.y, d.z };
    var tmin: f32 = -std.math.inf(f32);
    var tmax: f32 = std.math.inf(f32);
    var axis: u32 = 0;
    var sign: f32 = -1.0;
    for (0..3) |ax| {
        if (dd[ax] == 0.0) {
            if (oo[ax] < lo[ax] or oo[ax] > hi[ax]) return null;
        } else {
            var t1 = (lo[ax] - oo[ax]) / dd[ax];
            var t2 = (hi[ax] - oo[ax]) / dd[ax];
            if (t1 > t2) {
                const tmp = t1;
                t1 = t2;
                t2 = tmp;
            }
            if (t1 > tmin) {
                tmin = t1;
                axis = @intCast(ax);
                sign = if (dd[ax] > 0.0) -1.0 else 1.0;
            }
            if (t2 < tmax) tmax = t2;
        }
        if (tmin > tmax) return null;
    }
    if (tmin < 0.0 or tmin > maxd) return null;
    return .{
        .t = tmin,
        .nx = if (axis == 0) sign else 0.0,
        .ny = if (axis == 1) sign else 0.0,
        .nz = if (axis == 2) sign else 0.0,
    };
}

/// The wrong tie-break: iterate ascending but update on `<=`, so the HIGHEST
/// id wins an equal-t tie.
const TieItem = struct { id: u32, t: f32 };

fn corruptTieId(ids_and_t: []const TieItem) u32 {
    var pick: u32 = ids_and_t[0].id;
    var best: f32 = ids_and_t[0].t;
    for (ids_and_t[1..]) |x| {
        if (x.t <= best) {
            best = x.t;
            pick = x.id;
        }
    }
    return pick;
}

pub fn main() !void {
    var landed: u32 = 0;
    var caught: u32 = 0;
    const total: u32 = 3;

    // 1. rotated box: real slab in the box frame vs the AABB-only wrong query
    phys.reset();
    const q = rotor.fromAxisAngle(0.0, 0.0, 1.0, 0.7853981633974483);
    _ = try phys.addBox(v3(0.0, 0.0, 5.0), v3(1.0, 0.5, 0.75), q);
    const good = phys.rayCast(v3(-6.0, 0.0, 5.0), v3(1.0, 0.0, 0.0), 30.0);
    const c = phys.get(0).?;
    const bad = corruptBoxRay(&c, v3(-6.0, 0.0, 5.0), v3(1.0, 0.0, 0.0), 30.0);
    if (good) |g| {
        if (bad) |b| {
            const t_changed = @abs(g.t - b.t) > 1e-3;
            const n_changed = @abs(g.normal.x - b.nx) > 1e-3 or
                @abs(g.normal.y - b.ny) > 1e-3 or
                @abs(g.normal.z - b.nz) > 1e-3;
            if (t_changed and n_changed) {
                landed += 1;
                caught += 1;
                std.debug.print(
                    "CORRUPT phys rotated_box t_good={d:.4} t_bad={d:.4} landed=1 caught=1\n",
                    .{ g.t, b.t },
                );
            } else {
                std.debug.print(
                    "CORRUPT phys rotated_box t_good={d:.4} t_bad={d:.4} landed=0 caught=0\n",
                    .{ g.t, b.t },
                );
            }
        } else {
            std.debug.print("CORRUPT phys rotated_box bad=MISS landed=0 caught=0\n", .{});
        }
    } else {
        std.debug.print("CORRUPT phys rotated_box good=MISS landed=0 caught=0\n", .{});
    }

    // 2. tie on equal t: two spheres whose near faces are both at x = 1.5
    phys.reset();
    _ = try phys.addSphere(v3(3.0, 0.0, 0.0), 1.5);
    _ = try phys.addSphere(v3(2.0, 0.0, 0.0), 0.5);
    const tie_good = phys.rayCast(v3(0.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 10.0);
    // measure each collider alone so the wrong tie rule has real t values
    var t_each: [2]f32 = .{ 0, 0 };
    for (0..2) |k| {
        const saved_center = if (k == 0) v3(3.0, 0.0, 0.0) else v3(2.0, 0.0, 0.0);
        const saved_r: f32 = if (k == 0) 1.5 else 0.5;
        phys.reset();
        _ = try phys.addSphere(saved_center, saved_r);
        const h = phys.rayCast(v3(0.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 10.0) orelse return error.TestUnexpectedResult;
        t_each[k] = h.t;
    }
    const tie_bad = corruptTieId(&[_]TieItem{
        .{ .id = 0, .t = t_each[0] },
        .{ .id = 1, .t = t_each[1] },
    });
    if (tie_good) |g| {
        if (g.id != tie_bad and @abs(t_each[0] - t_each[1]) == 0.0) {
            landed += 1;
            caught += 1;
            std.debug.print(
                "CORRUPT phys tie id_good={d} id_bad={d} t={d:.4} landed=1 caught=1\n",
                .{ g.id, tie_bad, g.t },
            );
        } else {
            std.debug.print(
                "CORRUPT phys tie id_good={d} id_bad={d} landed=0 caught=0\n",
                .{ g.id, tie_bad },
            );
        }
    } else {
        std.debug.print("CORRUPT phys tie good=MISS landed=0 caught=0\n", .{});
    }

    // 3. collider outside maxDist: real query refuses it, wrong query ignores maxDist
    phys.reset();
    _ = try phys.addSphere(v3(5.0, 0.0, 0.0), 1.0);
    const md_good = phys.rayCast(v3(0.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 3.0);
    const md_bad = phys.rayCast(v3(0.0, 0.0, 0.0), v3(1.0, 0.0, 0.0), 100.0);
    if (md_good == null and md_bad != null) {
        landed += 1;
        caught += 1;
        std.debug.print(
            "CORRUPT phys maxdist hit_good=0 hit_bad=1 t_bad={d:.4} landed=1 caught=1\n",
            .{md_bad.?.t},
        );
    } else {
        std.debug.print(
            "CORRUPT phys maxdist hit_good={d} hit_bad={d} landed=0 caught=0\n",
            .{ @intFromBool(md_good != null), @intFromBool(md_bad != null) },
        );
    }

    if (landed == total and caught == total) {
        std.debug.print("CORRUPT all {d} caught landed=1\n", .{total});
        std.process.exit(3);
    }
    std.debug.print("CORRUPT NOT all caught landed={d}/{d} caught={d}/{d}\n", .{ landed, total, caught, total });
}
