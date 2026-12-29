//! probe_mesh_twin.zig — B1: the Zig side of the mesh draw-path WGSL twin.
//!
//! The shipped mesh path lives in `modal_mesh.zig` (`xformRot`, `hitTri`,
//! `shadeMesh`, `norm`, `dot`, `cross`). This probe calls THOSE functions (not
//! copies) on a fixed octahedron row and writes:
//!
//!   build/mesh_twin/cases.bin  N * 8 f32  (origin.xyz, 0, dir.xyz, 0)
//!   build/mesh_twin/verts.bin  NV * 4 f32 (position.xyz, 1)
//!   build/mesh_twin/nrms.bin   NV * 4 f32 (normal.xyz, 0)
//!   build/mesh_twin/idx.bin    NT * 3 u32
//!   build/mesh_twin/row.bin    12 f32     (t.xyz, colour, c0,s0,c1,s1, c2,s2, tri_count, 0)
//!   build/mesh_twin/zig.bin    N * 7 u32  (hit, t bits, n bits x3, shade bits, colour)
//!
//! `tools/modal_mesh_wgsl.mjs` runs `modal_mesh_twin.wgsl` on the same bytes on
//! a real WebGPU device and compares word for word. Zero mismatches is the law.
//!
//! Usage (from runtime/): zig run -OReleaseFast src/probe_mesh_twin.zig
const std = @import("std");
const mm = @import("modal_mesh.zig");

const N = 512;
const OUT_WORDS = 7;

// The octahedron: 6 vertices, 8 outward triangles. Its normals are the unit
// vertex directions, so a transformed normal is exact mul/add plus one norm.
const V = [6][3]f32{
    .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 },
    .{ 0, -1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 },
};
const IDX = [8][3]u32{
    .{ 0, 2, 4 }, .{ 2, 1, 4 }, .{ 1, 3, 4 }, .{ 3, 0, 4 },
    .{ 2, 0, 5 }, .{ 1, 2, 5 }, .{ 3, 1, 5 }, .{ 0, 3, 5 },
};

fn fbits(x: f32) u32 {
    return @bitCast(x);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    const io = threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    try dir.createDirPath(io, "../build/mesh_twin");

    var prng = std.Random.DefaultPrng.init(0xB1_5EED_0000_0001);
    const rnd = prng.random();

    const t = [3]f32{ 0.0, 0.0, 4.0 };
    const rot = mm.rotFromAngles(0.3, -0.2, 0.5);
    const colour: u32 = 0x4080FFFF;

    var cases: [N * 8]f32 = undefined;
    var outs: [N * OUT_WORDS]u32 = undefined;

    var hits: usize = 0;
    var ci: usize = 0;
    while (ci < N) : (ci += 1) {
        // the ray: a jittered eye point and a jittered direction across the frame
        const jx = (rnd.float(f32) - 0.5) * 0.35;
        const jy = (rnd.float(f32) - 0.5) * 0.35;
        // a 32 x 16 frame aimed at the octahedron, plus grazing edges
        const u = -0.45 + 0.90 * (@as(f32, @floatFromInt(ci % 32)) + 0.5) / 32.0;
        const v = -0.22 + 0.44 * (@as(f32, @floatFromInt(ci / 32)) + 0.5) / 16.0;
        const o = mm.V3{ .x = jx, .y = jy, .z = 0.0 };
        const d = mm.norm(.{ .x = u + jx * 0.1, .y = v + jy * 0.1, .z = 1.0 });

        cases[ci * 8 + 0] = o.x;
        cases[ci * 8 + 1] = o.y;
        cases[ci * 8 + 2] = o.z;
        cases[ci * 8 + 3] = 0;
        cases[ci * 8 + 4] = d.x;
        cases[ci * 8 + 5] = d.y;
        cases[ci * 8 + 6] = d.z;
        cases[ci * 8 + 7] = 0;

        // the shipped law, statement for statement (the mesh branch of render())
        var best_t: f32 = 1e30;
        var hit = false;
        var acc = mm.V3{ .x = 0, .y = 0, .z = 0 };
        for (IDX) |tri| {
            const a = mm.xformRot(V[tri[0]], t, rot);
            const b = mm.xformRot(V[tri[1]], t, rot);
            const cc = mm.xformRot(V[tri[2]], t, rot);
            const tt = mm.hitTri(o, d, a, b, cc);
            if (tt > 0 and tt < best_t) {
                best_t = tt;
                hit = true;
                const na = mm.xformRot(V[tri[0]], .{ 0, 0, 0 }, rot);
                const nb = mm.xformRot(V[tri[1]], .{ 0, 0, 0 }, rot);
                const nc = mm.xformRot(V[tri[2]], .{ 0, 0, 0 }, rot);
                acc = mm.norm(.{ .x = na.x + nb.x + nc.x, .y = na.y + nb.y + nc.y, .z = na.z + nb.z + nc.z });
            }
        }
        const base = ci * OUT_WORDS;
        if (!hit) {
            outs[base + 0] = 0;
            outs[base + 1] = fbits(-1.0);
            outs[base + 2] = 0;
            outs[base + 3] = 0;
            outs[base + 4] = 0;
            outs[base + 5] = 0;
            outs[base + 6] = colour;
        } else {
            hits += 1;
            outs[base + 0] = 1;
            outs[base + 1] = fbits(best_t);
            outs[base + 2] = fbits(acc.x);
            outs[base + 3] = fbits(acc.y);
            outs[base + 4] = fbits(acc.z);
            outs[base + 5] = fbits(mm.shadeMesh(acc));
            outs[base + 6] = colour;
        }
    }

    var verts: [6 * 4]f32 = undefined;
    var nrms: [6 * 4]f32 = undefined;
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        verts[i * 4 + 0] = V[i][0];
        verts[i * 4 + 1] = V[i][1];
        verts[i * 4 + 2] = V[i][2];
        verts[i * 4 + 3] = 1;
        nrms[i * 4 + 0] = V[i][0];
        nrms[i * 4 + 1] = V[i][1];
        nrms[i * 4 + 2] = V[i][2];
        nrms[i * 4 + 3] = 0;
    }
    const idx: [8 * 3]u32 = blk: {
        var out: [8 * 3]u32 = undefined;
        for (IDX, 0..) |tri, k| {
            out[k * 3 + 0] = tri[0];
            out[k * 3 + 1] = tri[1];
            out[k * 3 + 2] = tri[2];
        }
        break :blk out;
    };
    const row: [12]f32 = .{
        t[0], t[1], t[2], @bitCast(colour),
        rot.c0, rot.s0, rot.c1, rot.s1,
        rot.c2, rot.s2, @floatFromInt(IDX.len), 0,
    };

    try dir.writeFile(io, .{ .sub_path = "../build/mesh_twin/cases.bin", .data = std.mem.sliceAsBytes(&cases) });
    try dir.writeFile(io, .{ .sub_path = "../build/mesh_twin/zig.bin", .data = std.mem.sliceAsBytes(&outs) });
    try dir.writeFile(io, .{ .sub_path = "../build/mesh_twin/verts.bin", .data = std.mem.sliceAsBytes(&verts) });
    try dir.writeFile(io, .{ .sub_path = "../build/mesh_twin/nrms.bin", .data = std.mem.sliceAsBytes(&nrms) });
    try dir.writeFile(io, .{ .sub_path = "../build/mesh_twin/idx.bin", .data = std.mem.sliceAsBytes(&idx) });
    try dir.writeFile(io, .{ .sub_path = "../build/mesh_twin/row.bin", .data = std.mem.sliceAsBytes(&row) });

    std.debug.print("MESH TWIN cases={d} hits={d} tris={d} words={d}\n", .{ N, hits, IDX.len, N * OUT_WORDS });
}
