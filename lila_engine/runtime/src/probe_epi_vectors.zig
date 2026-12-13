//! Mosaic slice 5 — the epilogue vector emitter (Zig side of the WGSL twin).
//!
//! Writes, from the runtime directory:
//!   ../build/epilogue_vectors/in.bin    N * 3 little-endian f32 (linear RGB)
//!   ../build/epilogue_vectors/zig.bin   N * 3 u8 (the Zig epilogue's bytes)
//!
//! N = 300,000. The inputs are deterministic and COVER the brief's cases:
//! negatives small enough to matter, exact zero, values in (0,1), exact 1,
//! and values above 1 up to 100. Pixel i has coordinate (i % 1920, i / 1920)
//! so the dither and the vignette vary exactly like a real 1920x1080 frame.
//!
//! Fixed paths, no arguments: this std has no std.process.args.

const std = @import("std");
const epi = @import("display_epilogue.zig");

const N: usize = 300_000;
const W: u32 = 1920;
const H: u32 = 1080;

fn xorshift(s: *u64) u64 {
    var x = s.*;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    s.* = x;
    return x;
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;

    const lin = try alloc.alloc(f32, N * 3);
    defer alloc.free(lin);
    const out = try alloc.alloc(u8, N * 3);
    defer alloc.free(out);

    var seed: u64 = 0x9E37_79B9_7F4A_7C15;
    var n_neg: usize = 0;
    var n_zero: usize = 0;
    var n_one: usize = 0;
    var n_above: usize = 0;
    var n_unit: usize = 0;
    var i: usize = 0;
    while (i < N) : (i += 1) {
        const r = xorshift(&seed);
        const u = @as(f32, @floatFromInt(r & 0xFFFFFF)) / 16777216.0; // [0,1)
        var chan: [3]f32 = undefined;
        switch (i % 10) {
            0 => { // exact zero
                chan = .{ 0.0, 0.0, 0.0 };
                n_zero += 1;
            },
            1 => { // exact 1
                chan = .{ 1.0, 1.0, 1.0 };
                n_one += 1;
            },
            2 => { // small negatives that matter
                chan = .{ -0.000001, -0.001, -0.25 * (u + 0.5) };
                n_neg += 1;
            },
            3 => { // just above 1
                chan = .{ 1.0 + u * 1e-3, 1.0 + u * 0.5, 1.0 + u * 20.0 };
                n_above += 1;
            },
            4 => { // high values up to 100
                const hi = 1.0 + u * 99.0;
                chan = .{ hi, hi * 0.5 + 0.5, 100.0 };
                n_above += 1;
            },
            5 => { // the exact ends and a mid value
                chan = .{ 0.0, 1.0, 0.5 };
                n_zero += 1;
                n_one += 1;
            },
            6 => { // inside (0,1)
                chan = .{ u, u * u, 1.0 - u };
                n_unit += 1;
            },
            7 => { // inside (0,1), near the ends
                chan = .{ u * 0.01, u * 1e-4, 1.0 - u * 0.01 };
                n_unit += 1;
            },
            8 => { // negatives plus in-range (mixed)
                chan = .{ -1.0 - u, u, 2.0 + u };
                n_neg += 1;
                n_above += 1;
            },
            else => { // a wider positive range, includes >1
                chan = .{ u * 100.0, u, -0.5 * u };
                if (chan[0] > 1.0) n_above += 1;
                if (chan[2] < 0.0) n_neg += 1;
            },
        }
        lin[i * 3 + 0] = chan[0];
        lin[i * 3 + 1] = chan[1];
        lin[i * 3 + 2] = chan[2];
    }

    const st = epi.Style{};
    i = 0;
    while (i < N) : (i += 1) {
        const x: u32 = @intCast(i % W);
        const y: u32 = @intCast(i / W);
        const p = epi.pixel(lin[i * 3 + 0], lin[i * 3 + 1], lin[i * 3 + 2], x, y, W, H, &st);
        out[i * 3 + 0] = p[0];
        out[i * 3 + 1] = p[1];
        out[i * 3 + 2] = p[2];
    }

    var threaded: std.Io.Threaded = .init(alloc, .{});
    const io = threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    try dir.createDirPath(io, "../build/epilogue_vectors");
    {
        const raw = try alloc.alloc(u8, N * 3 * 4);
        defer alloc.free(raw);
        for (lin, 0..) |v, k| {
            std.mem.writeInt(u32, raw[k * 4 ..][0..4], @bitCast(v), .little);
        }
        try dir.writeFile(io, .{ .sub_path = "../build/epilogue_vectors/in.bin", .data = raw });
    }
    try dir.writeFile(io, .{ .sub_path = "../build/epilogue_vectors/zig.bin", .data = out });
    std.debug.print("VECTORS n={d} neg={d} zero={d} one={d} unit={d} above1={d}\n", .{ N, n_neg, n_zero, n_one, n_unit, n_above });
}
