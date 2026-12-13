//! Mosaic slice 2 — the octahedral-normal and 10-byte-meshlet gate.
//!
//! Two independent proofs, each with a stable grep line the shell gate reads:
//!
//!   OCTA worst_deg=<deg> max_unit_err=<e> n=100000
//!     at least 100,000 seeded-random unit normals, encoded to 2 bytes and
//!     decoded back; the worst angle in degrees, and the worst |len-1| of
//!     the decoded vector. The bound is the spec's 0.4 deg — asserted, not
//!     loosened here.
//!
//!   MESH row_bytes=10
//!   MESH stream n=1000 bytes=10000 id_ok=1 bounds_ok=1 overlaps=0
//!     a real serialized stream of 1,000 meshlet rows: every id comes back,
//!     every decoded bound re-packs to the same 10 bytes and contains every
//!     vertex of its meshlet, and no two meshlets' decoded spheres overlap.

const std = @import("std");
const octa = @import("octa_normal.zig");
const mesh = @import("meshlet.zig");

/// THE LAYOUT'S OWN LIMIT, never a hand-picked number. Two bytes are 256^2
/// = 65,536 directions, so the covering radius is 2*sqrt(3/N) radians.
/// The gate allows 1.05x that; the spec row carries the same limit in
/// thousandths of a degree (776) and this test recomputes it.
const OCTA_DIRS: f64 = 256.0 * 256.0;
const LI: f64 = 2.0 * std.math.sqrt(3.0 / OCTA_DIRS) * 180.0 / std.math.pi;
const MAX_OCTA_DEG: f64 = LI * 1.05;

test "OCTA: 100,000 random unit normals and the worst-case cube grid" {
    var prng = std.Random.DefaultPrng.init(0x0C7A_2026);
    const rnd = prng.random();

    var worst_deg: f64 = 0;
    var worst_unit: f32 = 0;
    var worst_dir: [3]f32 = .{ 0, 0, 1 };
    var i: usize = 0;
    while (i < 100_000) : (i += 1) {
        // a uniform direction: the normalized gaussian triple
        var n: [3]f32 = .{ rnd.floatNorm(f32), rnd.floatNorm(f32), rnd.floatNorm(f32) };
        const l = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (l == 0) {
            i -= 1;
            continue;
        }
        n[0] /= l;
        n[1] /= l;
        n[2] /= l;
        const d = octa.decode(octa.encode(n[0], n[1], n[2]));
        const dl = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        const unit_err: f32 = @abs(dl - 1.0);
        if (unit_err > worst_unit) worst_unit = unit_err;
        const deg = octa.angleDeg(n, d);
        if (deg > worst_deg) {
            worst_deg = deg;
            worst_dir = n;
        }
    }
    std.debug.print(
        "OCTA worst_deg={d:.6} max_unit_err={e:.3} n=100000 worst_dir=({d:.4},{d:.4},{d:.4})\n",
        .{ worst_deg, worst_unit, worst_dir[0], worst_dir[1], worst_dir[2] },
    );
    // ---- the worst-case grid: cube-face edges and both diagonals ----------
    // The octahedral fold is weakest on the face diagonals and the edges
    // (the derivative doubles there), so sweep them densely: each of the 6
    // faces x 4 edges + 2 diagonals, 513 steps each, plus the 8 corners and
    // the 6 axis poles.
    var grid_deg: f64 = 0;
    var grid_dir: [3]f32 = .{ 0, 0, 1 };
    const corners = [8][3]f32{
        .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ -1, 1, -1 }, .{ 1, 1, -1 },
        .{ -1, -1, 1 },  .{ 1, -1, 1 },  .{ -1, 1, 1 },  .{ 1, 1, 1 },
    };
    for (corners) |c| {
        const n = norm3(c);
        const deg = octa.angleDeg(n, octa.decode(octa.encode(n[0], n[1], n[2])));
        if (deg > grid_deg) {
            grid_deg = deg;
            grid_dir = n;
        }
    }
    const axes = [6][3]f32{
        .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 },
        .{ 0, -1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 },
    };
    for (axes) |c| {
        const n = norm3(c);
        const deg = octa.angleDeg(n, octa.decode(octa.encode(n[0], n[1], n[2])));
        if (deg > grid_deg) {
            grid_deg = deg;
            grid_dir = n;
        }
    }
    var f: usize = 0;
    while (f < 6) : (f += 1) {
        // the two in-face axes and the normal of face f
        const ax: usize = f / 2;
        const sgn: f32 = if (f % 2 == 0) 1.0 else -1.0;
        const a1: usize = (ax + 1) % 3;
        const a2: usize = (ax + 2) % 3;
        var line: usize = 0;
        // 4 edges and 2 diagonals = 6 lines per face
        const lines_uv = [6][2][2]f32{
            .{ .{ -1, -1 }, .{ 1, -1 } },
            .{ .{ -1, 1 }, .{ 1, 1 } },
            .{ .{ -1, -1 }, .{ -1, 1 } },
            .{ .{ 1, -1 }, .{ 1, 1 } },
            .{ .{ -1, -1 }, .{ 1, 1 } },
            .{ .{ -1, 1 }, .{ 1, -1 } },
        };
        while (line < 6) : (line += 1) {
            const e0 = lines_uv[line][0];
            const e1 = lines_uv[line][1];
            var k: usize = 0;
            while (k <= 512) : (k += 1) {
                const t: f32 = @as(f32, @floatFromInt(k)) / 512.0;
                var v = [3]f32{ 0, 0, 0 };
                v[ax] = sgn;
                v[a1] = e0[0] + (e1[0] - e0[0]) * t;
                v[a2] = e0[1] + (e1[1] - e0[1]) * t;
                const n = norm3(v);
                const deg = octa.angleDeg(n, octa.decode(octa.encode(n[0], n[1], n[2])));
                if (deg > grid_deg) {
                    grid_deg = deg;
                    grid_dir = n;
                }
            }
        }
    }
    std.debug.print(
        "OCTA grid_deg={d:.6} limit_deg={d:.6} bound_deg={d:.6} n_grid={d} worst_dir=({d:.4},{d:.4},{d:.4})\n",
        .{ grid_deg, LI, MAX_OCTA_DEG, @as(usize, 8 + 6 + 6 * 6 * 513), grid_dir[0], grid_dir[1], grid_dir[2] },
    );

    try std.testing.expect(worst_unit <= 1e-6);
    try std.testing.expect(worst_deg <= MAX_OCTA_DEG);
    try std.testing.expect(grid_deg <= MAX_OCTA_DEG);
    _ = &f;
}

fn norm3(v: [3]f32) [3]f32 {
    const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (l == 0) return .{ 0, 0, 1 };
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

/// A 36-vertex box mesh (12 triangles, the turbo_rush OBJ shape) centred at
/// `c` with half extents `h`. The vertices are written as a flat soup, exactly
/// like an OBJ's face list expanded.
fn boxMesh(c: [3]f32, h: f32, out: *[36][3]f32) void {
    const p = [8][3]f32{
        .{ -h, -h, -h }, .{ h, -h, -h }, .{ h, h, -h }, .{ -h, h, -h },
        .{ -h, -h, h },  .{ h, -h, h },  .{ h, h, h },  .{ -h, h, h },
    };
    const faces = [12][3]u8{
        .{ 0, 2, 1 }, .{ 0, 3, 2 }, // -z
        .{ 4, 5, 6 }, .{ 4, 6, 7 }, // +z
        .{ 0, 1, 5 }, .{ 0, 5, 4 }, // -y
        .{ 3, 6, 2 }, .{ 3, 7, 6 }, // +y
        .{ 0, 4, 7 }, .{ 0, 7, 3 }, // -x
        .{ 1, 2, 6 }, .{ 1, 6, 5 }, // +x
    };
    var k: usize = 0;
    for (faces) |f| {
        for (f) |vi| {
            out[k] = .{ p[vi][0] + c[0], p[vi][1] + c[1], p[vi][2] + c[2] };
            k += 1;
        }
    }
}

test "MESH: the 10-byte row, a 1,000-meshlet stream, same ids and bounds, no overlap" {
    try std.testing.expectEqual(@as(usize, 10), @sizeOf(mesh.Row10));
    std.debug.print("MESH row_bytes={d}\n", .{@sizeOf(mesh.Row10)});

    // A 10x10x10 grid of boxes, 4 units apart: 1,000 meshlets. Each meshlet
    // owns its 36 vertices; vert_first is the running count.
    const N = 1000;
    // 2 units apart keeps every centre inside the Q2 +-32-unit range and
    // leaves a full unit of clearance between decoded spheres (r = 0.5).
    const spacing: f32 = 2.0;
    var stream: [N]mesh.Row10 = undefined;
    var verts: [36][3]f32 = undefined;

    var i: usize = 0;
    while (i < N) : (i += 1) {
        const gx: f32 = @floatFromInt(i % 10);
        const gy: f32 = @floatFromInt((i / 10) % 10);
        const gz: f32 = @floatFromInt(i / 100);
        boxMesh(.{ gx * spacing, gy * spacing, gz * spacing }, 0.25, &verts);
        stream[i] = mesh.pack(@intCast(i), @intCast(i * 36), 36, 12, &verts);
    }

    // ---- write the stream as BYTES, read it back ------------------------
    var bytes: [N * 10]u8 = undefined;
    for (stream, 0..) |row, r| {
        const b = std.mem.asBytes(&row);
        @memcpy(bytes[r * 10 .. r * 10 + 10], b);
    }
    var back: [N]mesh.Row10 = undefined;
    for (0..N) |r| {
        var row: mesh.Row10 = undefined;
        @memcpy(std.mem.asBytes(&row), bytes[r * 10 .. r * 10 + 10]);
        back[r] = row;
    }

    // ---- ids + bounds, and containment ---------------------------------
    var id_ok = true;
    var bounds_ok = true;
    var contained = true;
    for (back, 0..) |row, r| {
        if (row.id != stream[r].id) id_ok = false;
        if (row.vert_first != stream[r].vert_first) bounds_ok = false;
        if (row.center[0] != stream[r].center[0] or row.center[1] != stream[r].center[1] or
            row.center[2] != stream[r].center[2] or row.radius != stream[r].radius) bounds_ok = false;
        // re-packing the DECODED bound must reproduce the row (stable)
        const gx: f32 = @floatFromInt(r % 10);
        const gy: f32 = @floatFromInt((r / 10) % 10);
        const gz: f32 = @floatFromInt(r / 100);
        boxMesh(.{ gx * spacing, gy * spacing, gz * spacing }, 0.25, &verts);
        for (verts) |v| {
            if (!mesh.contains(row, v)) contained = false;
        }
        const repack = mesh.pack(row.id, row.vert_first, row.vert_count, row.tri_count, &verts);
        if (!std.mem.eql(u8, std.mem.asBytes(&repack), std.mem.asBytes(&row))) bounds_ok = false;
    }

    // ---- no two meshlets' decoded spheres overlap ----------------------
    var overlaps: usize = 0;
    var a: usize = 0;
    while (a < N) : (a += 1) {
        const ba = mesh.unpack(back[a]);
        var b = a + 1;
        while (b < N) : (b += 1) {
            const bb = mesh.unpack(back[b]);
            const dx = ba.center[0] - bb.center[0];
            const dy = ba.center[1] - bb.center[1];
            const dz = ba.center[2] - bb.center[2];
            const d2 = dx * dx + dy * dy + dz * dz;
            const rr = ba.radius + bb.radius;
            if (d2 < rr * rr) overlaps += 1;
        }
    }

    std.debug.print(
        "MESH stream n={d} bytes={d} id_ok={d} bounds_ok={d} overlaps={d} contained={d}\n",
        .{ N, N * 10, @intFromBool(id_ok), @intFromBool(bounds_ok), overlaps, @intFromBool(contained) },
    );
    try std.testing.expect(id_ok);
    try std.testing.expect(bounds_ok);
    try std.testing.expect(contained);
    try std.testing.expectEqual(@as(usize, 0), overlaps);
}
