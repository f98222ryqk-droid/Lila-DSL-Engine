//! probe_postfx_twin.zig — B5: the Zig side of the post-FX twin.
//!
//! Shades a 96 x 64 "frame" (6,144 pixels) through the SHIPPED post-fX law
//! `postfx.pixel` (which takes its ACES tonemap and Bayer table from the
//! shipped `present.zig`) and writes:
//!
//!   build/postfx_twin/cases.bin    N * 6 f32  (HDR rgb, bloom veil rgb)
//!   build/postfx_twin/params.bin   8 f32      (w, h, tonemap, dither,
//!                                              exposure, saturation,
//!                                              contrast, vignette)
//!   build/postfx_twin/zig.bin      N * 1 u32  (RGBA bytes, little endian)
//!
//! `tools/postfx_twin_wgsl.mjs` runs `postfx.wgsl` on the same bytes on a real
//! WebGPU device and compares every pixel word for word; both sides print the
//! same FNV-1a hash of the frame (the frame-hash parity of this slice).
//!
//! Usage (from runtime/): zig run -OReleaseFast src/probe_postfx_twin.zig
const std = @import("std");
const postfx = @import("postfx.zig");
const present = @import("present.zig");

const W: u32 = 96;
const H: u32 = 64;
const N: usize = W * H;

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    const io = threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    try dir.createDirPath(io, "../build/postfx_twin");

    var prng = std.Random.DefaultPrng.init(0xB5_0000_2026_1229);
    const rnd = prng.random();

    const st: present.Style = .{};
    const p = postfx.paramsFromStyle(&st, W, H);

    var cases: [N * 6]f32 = undefined;
    var outs: [N]u32 = undefined;
    var lit: usize = 0;

    var y: u32 = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            const i: usize = @as(usize, y) * W + x;
            // HDR radiance in [0, 3.2) with bright highlights, and a veil in
            // [0, 0.6): the two inputs the tail consumes.
            const hr = rnd.float(f32) * 3.2;
            const hg = rnd.float(f32) * 3.2;
            const hb = rnd.float(f32) * 3.2;
            const vr = rnd.float(f32) * 0.6;
            const vg = rnd.float(f32) * 0.6;
            const vb = rnd.float(f32) * 0.6;
            cases[i * 6 + 0] = hr;
            cases[i * 6 + 1] = hg;
            cases[i * 6 + 2] = hb;
            cases[i * 6 + 3] = vr;
            cases[i * 6 + 4] = vg;
            cases[i * 6 + 5] = vb;

            const hdr = [3]f32{ hr, hg, hb };
            const veil = [3]f32{ vr, vg, vb };
            const px = postfx.pixel(&hdr, &veil, x, y, &p);
            outs[i] = @as(u32, px[0]) | (@as(u32, px[1]) << 8) | (@as(u32, px[2]) << 16) | (@as(u32, px[3]) << 24);
            if (px[0] != 0 or px[1] != 0 or px[2] != 0) lit += 1;
        }
    }

    const pv: [8]f32 = .{ p.w, p.h, p.tonemap, p.dither, p.exposure, p.saturation, p.contrast, p.vignette };

    try dir.writeFile(io, .{ .sub_path = "../build/postfx_twin/cases.bin", .data = std.mem.sliceAsBytes(&cases) });
    try dir.writeFile(io, .{ .sub_path = "../build/postfx_twin/params.bin", .data = std.mem.sliceAsBytes(&pv) });
    try dir.writeFile(io, .{ .sub_path = "../build/postfx_twin/zig.bin", .data = std.mem.sliceAsBytes(&outs) });

    var hash: u64 = 0xcbf29ce484222325;
    for (outs) |wd| {
        var k: u3 = 0;
        while (k < 4) : (k += 1) {
            const sh: u5 = @intCast(@as(u32, k) * 8);
            hash ^= (wd >> sh) & 0xFF;
            hash *%= 0x100000001b3;
        }
    }
    std.debug.print("POSTFX TWIN pixels={d} words={d} lit={d} hash=0x{X}\n", .{ N, N, lit, hash });
}
