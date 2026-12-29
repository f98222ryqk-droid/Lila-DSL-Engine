//! probe_terrain_twin.zig — B2: the Zig side of the terrain path's WGSL twin.
//!
//! Calls the SHIPPED function `modal_mesh.hitTerrain` on a 32 x 32 heightmap
//! and 512 rays, and writes:
//!
//!   build/terrain_twin/heights.bin  (cols+1)*(rows+1) f32 world-unit samples
//!   build/terrain_twin/grid.bin     12 f32: cols,rows,cell,ox,oy,oz,minh,maxh,tx,ty,tz,0
//!   build/terrain_twin/cases.bin    N * 8 f32: origin.xyz,0, dir.xyz,0
//!   build/terrain_twin/zig.bin      N * 2 u32: hit, t bits
//!
//! `tools/terrain_twin_wgsl.mjs` runs `modal_mesh_terrain.wgsl` on the same
//! bytes on a real WebGPU device and compares word for word.
//!
//! Usage (from runtime/): zig run -OReleaseFast src/probe_terrain_twin.zig
const std = @import("std");
const mm = @import("modal_mesh.zig");

const N = 512;
const COLS: u32 = 32;
const ROWS: u32 = 32;
const OUT_WORDS = 2;

fn fbits(x: f32) u32 {
    return @bitCast(x);
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    const io = threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    try dir.createDirPath(io, "../build/terrain_twin");

    var prng = std.Random.DefaultPrng.init(0xB2_7E44_A100_0002);
    const rnd = prng.random();

    const cell: f32 = 0.25;
    const ox: f32 = 0.5;
    const oy: f32 = -0.5;
    const oz: f32 = 1.0;
    const tx: f32 = 0.25;
    const ty: f32 = 0.1;
    const tz: f32 = 0.5;

    var g: mm.Grid = .{};
    g.loaded = true;
    g.cols = COLS;
    g.rows = ROWS;
    g.cell = cell;
    g.ox = ox;
    g.oy = oy;
    g.oz = oz;
    const n: usize = (COLS + 1) * (ROWS + 1);
    g.minh = 1e30;
    g.maxh = -1e30;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        // deterministic bumps: a sine-free hash ridge plus a smooth ramp
        const h = 0.12 + 0.35 * rnd.float(f32) + 0.05 * @as(f32, @floatFromInt(i % 7));
        g.heights[i] = h;
        if (h < g.minh) g.minh = h;
        if (h > g.maxh) g.maxh = h;
    }

    var cases: [N * 8]f32 = undefined;
    var outs: [N * OUT_WORDS]u32 = undefined;
    var hits: usize = 0;

    var ci: usize = 0;
    while (ci < N) : (ci += 1) {
        // eye jitter, and a 32 x 16 frame aimed across the map
        const jx = (rnd.float(f32) - 0.5) * 0.3;
        const jy = (rnd.float(f32) - 0.5) * 0.3;
        const u = 0.5 + 1.4 * (@as(f32, @floatFromInt(ci % 32)) + 0.5) / 32.0;
        const v = -0.35 + 0.9 * (@as(f32, @floatFromInt(ci / 32)) + 0.5) / 16.0;
        const o = mm.V3{ .x = 0.3 + jx, .y = 0.2 + jy, .z = 0.0 };
        const d = mm.norm(.{ .x = u, .y = v, .z = 1.0 });

        cases[ci * 8 + 0] = o.x;
        cases[ci * 8 + 1] = o.y;
        cases[ci * 8 + 2] = o.z;
        cases[ci * 8 + 3] = 0;
        cases[ci * 8 + 4] = d.x;
        cases[ci * 8 + 5] = d.y;
        cases[ci * 8 + 6] = d.z;
        cases[ci * 8 + 7] = 0;

        const t = mm.hitTerrain(&g, tx, ty, tz, o, d);
        if (t > 0) hits += 1;
        outs[ci * OUT_WORDS + 0] = if (t > 0) 1 else 0;
        outs[ci * OUT_WORDS + 1] = fbits(t);
    }

    const gridv: [12]f32 = .{
        @floatFromInt(COLS), @floatFromInt(ROWS), cell, ox, oy, oz,
        g.minh,              g.maxh,              tx,   ty, tz, 0,
    };

    try dir.writeFile(io, .{ .sub_path = "../build/terrain_twin/heights.bin", .data = std.mem.sliceAsBytes(g.heights[0..n]) });
    try dir.writeFile(io, .{ .sub_path = "../build/terrain_twin/grid.bin", .data = std.mem.sliceAsBytes(&gridv) });
    try dir.writeFile(io, .{ .sub_path = "../build/terrain_twin/cases.bin", .data = std.mem.sliceAsBytes(&cases) });
    try dir.writeFile(io, .{ .sub_path = "../build/terrain_twin/zig.bin", .data = std.mem.sliceAsBytes(&outs) });

    std.debug.print("TERRAIN TWIN cases={d} hits={d} cells={d} words={d}\n", .{ N, hits, COLS * ROWS, N * OUT_WORDS });
}
