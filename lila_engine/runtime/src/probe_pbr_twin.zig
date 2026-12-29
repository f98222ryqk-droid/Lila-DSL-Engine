//! probe_pbr_twin.zig — B4: the Zig side of the GGX + IBL material twin.
//!
//! Calls the SHIPPED law `pbr_material.shade` on 1,024 deterministic samples and
//! writes:
//!
//!   build/pbr_twin/cases.bin   N * 24 f32  (N, V, L, albedo, metallic,
//!                                            sky, ground, roughness, light)
//!   build/pbr_twin/zig.bin     N * 4 u32   (linear RGB bits, 0)
//!
//! `tools/pbr_twin_wgsl.mjs` runs `pbr_material.wgsl` on the same bytes on a
//! real WebGPU device and compares word for word. Both sides print the same
//! FNV-1a hash of their output words (the frame hash of the material pass).
//!
//! Usage (from runtime/): zig run -OReleaseFast src/probe_pbr_twin.zig
const std = @import("std");
const pbr = @import("pbr_material.zig");

const N = 1024;

fn normalize(x: f32, y: f32, z: f32) [3]f32 {
    const l = @sqrt(x * x + y * y + z * z);
    return .{ x / l, y / l, z / l };
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    const io = threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    try dir.createDirPath(io, "../build/pbr_twin");

    var prng = std.Random.DefaultPrng.init(0xB4_0000_2026_1229);
    const rnd = prng.random();

    var cases: [N * pbr.WORDS_IN]f32 = undefined;
    var outs: [N * pbr.WORDS_OUT]u32 = undefined;

    var i: usize = 0;
    while (i < N) : (i += 1) {
        // a deterministic hemisphere normal on a 32 x 32 direction grid, with
        // jitter so the samples are not a regular lattice
        const gi: f32 = @floatFromInt(i);
        const u = (gi + 0.5) / 32.0;
        const w = (gi / 32.0 + 0.5) / 32.0;
        const jx = (rnd.float(f32) - 0.5) * 0.25;
        const jy = (rnd.float(f32) - 0.5) * 0.25;
        const jz = (rnd.float(f32) - 0.5) * 0.25;
        const n = normalize(u * 2.0 - 1.0 + jx, w * 2.0 - 1.0 + jy, 0.6 + jz);

        var v = normalize(rnd.float(f32) * 2.0 - 1.0, rnd.float(f32) * 2.0 - 1.0, rnd.float(f32) + 0.2);
        var l = normalize(rnd.float(f32) * 2.0 - 1.0, rnd.float(f32) * 2.0 - 1.0, rnd.float(f32) * 1.5 + 0.1);
        // keep the view and the light on the normal's side: a valid shading case
        if (n[0] * v[0] + n[1] * v[1] + n[2] * v[2] < 0) v = .{ -v[0], -v[1], -v[2] };
        if (n[0] * l[0] + n[1] * l[1] + n[2] * l[2] < 0) l = .{ -l[0], -l[1], -l[2] };

        const b = i * pbr.WORDS_IN;
        cases[b + 0] = n[0];
        cases[b + 1] = n[1];
        cases[b + 2] = n[2];
        cases[b + 3] = 0;
        cases[b + 4] = v[0];
        cases[b + 5] = v[1];
        cases[b + 6] = v[2];
        cases[b + 7] = 0;
        cases[b + 8] = l[0];
        cases[b + 9] = l[1];
        cases[b + 10] = l[2];
        cases[b + 11] = 0;
        cases[b + 12] = 0.05 + 0.9 * rnd.float(f32);
        cases[b + 13] = 0.05 + 0.9 * rnd.float(f32);
        cases[b + 14] = 0.05 + 0.9 * rnd.float(f32);
        cases[b + 15] = rnd.float(f32);
        cases[b + 16] = 0.10 + 0.5 * rnd.float(f32);
        cases[b + 17] = 0.12 + 0.5 * rnd.float(f32);
        cases[b + 18] = 0.20 + 0.5 * rnd.float(f32);
        cases[b + 19] = 0.02 + 0.18 * rnd.float(f32);
        cases[b + 20] = 0.02 + 0.16 * rnd.float(f32);
        cases[b + 21] = 0.02 + 0.14 * rnd.float(f32);
        cases[b + 22] = 0.02 + 0.98 * rnd.float(f32);
        cases[b + 23] = 1.0 + 3.0 * rnd.float(f32);

        var o: [pbr.WORDS_OUT]f32 = undefined;
        pbr.shade(cases[b..][0..pbr.WORDS_IN], &o);
        outs[i * pbr.WORDS_OUT + 0] = @bitCast(o[0]);
        outs[i * pbr.WORDS_OUT + 1] = @bitCast(o[1]);
        outs[i * pbr.WORDS_OUT + 2] = @bitCast(o[2]);
        outs[i * pbr.WORDS_OUT + 3] = @bitCast(o[3]);
    }

    try dir.writeFile(io, .{ .sub_path = "../build/pbr_twin/cases.bin", .data = std.mem.sliceAsBytes(&cases) });
    try dir.writeFile(io, .{ .sub_path = "../build/pbr_twin/zig.bin", .data = std.mem.sliceAsBytes(&outs) });

    var lit: usize = 0;
    var si: usize = 0;
    while (si < N) : (si += 1) {
        const o = si * pbr.WORDS_OUT;
        if (outs[o] != 0 or outs[o + 1] != 0 or outs[o + 2] != 0) lit += 1;
    }
    var hash: u64 = 0xcbf29ce484222325;
    for (outs) |wd| {
        var k: u3 = 0;
        while (k < 4) : (k += 1) {
            const sh: u5 = @intCast(@as(u32, k) * 8);
            hash ^= (wd >> sh) & 0xFF;
            hash *%= 0x100000001b3;
        }
    }
    std.debug.print("PBR TWIN cases={d} words={d} lit={d} hash=0x{X}\n", .{ N, N * pbr.WORDS_OUT, lit, hash });
}
