//! RG10 parity probe for the fixed display epilogue path.
//!
//! Reads the same deterministic 300,000-pixel linear plane as
//! probe_epi_vectors.zig, evaluates it through the 8-lane SIMD kernel
//! (`epilogue.pixel8`) and writes packed RG10 words
//! (r10 | g10<<10 | b10<<20 | a2<<30, a=3) to
//! ../build/epilogue_vectors/zig_rg10.bin.
//! tools/epilogue_wgsl.mjs derives the WGSL-side RG10 file from the bytes
//! produced by the real display_epilogue.wgsl compute shader on Dawn.

const std = @import("std");
const epi = @import("display_epilogue.zig");

const N: usize = 300_000;
const W: u32 = 1920;
const H: u32 = 1080;

fn q10(b: u8) u32 {
    return (@as(u32, b) * 1023 + 127) / 255;
}

fn rg10(p: [3]u8) u32 {
    return (q10(p[0]) & 1023) | ((q10(p[1]) & 1023) << 10) |
        ((q10(p[2]) & 1023) << 20) | (3 << 30);
}

pub fn main(init: std.process.Init) !void {
    @setFloatMode(.strict);
    const io = init.io;
    const alloc = init.arena.allocator();
    const dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);

    const raw_bytes = try alloc.alloc(u8, N * 12);
    const raw = try dir.readFile(io, "../build/epilogue_vectors/in.bin", raw_bytes);
    if (raw.len != N * 12) {
        std.debug.print("EPI_RG10 bad input size {d} (want {d})\n", .{ raw.len, N * 12 });
        return error.BadInput;
    }
    const lin = try alloc.alloc([3]f32, N);
    for (0..N) |i| {
        const base = i * 12;
        lin[i] = .{
            @bitCast(std.mem.readInt(u32, raw[base..][0..4], .little)),
            @bitCast(std.mem.readInt(u32, raw[base + 4 ..][0..4], .little)),
            @bitCast(std.mem.readInt(u32, raw[base + 8 ..][0..4], .little)),
        };
    }
    const words = try alloc.alloc(u32, N);
    const out_bytes = try alloc.alloc(u8, N * 4);
    const st = epi.Style{};
    const ctx = epi.Ctx.init(W, H);

    var i: usize = 0;
    while (i < N) {
        const y: u32 = @intCast(i / W);
        const row_end: usize = @min(N, (@as(usize, y) + 1) * W);
        while (i + 8 <= row_end) : (i += 8) {
            const x: u32 = @intCast(i - @as(usize, y) * W);
            const p = epi.pixel8(lin, W, y, x, ctx, &st);
            inline for (0..8) |k| {
                words[i + k] = rg10(p[k]);
                std.mem.writeInt(u32, out_bytes[(i + k) * 4 ..][0..4], words[i + k], .little);
            }
        }
        while (i < row_end) : (i += 1) {
            const x: u32 = @intCast(i - @as(usize, y) * W);
            const p = epi.pixelCtx(lin[i][0], lin[i][1], lin[i][2], x, y, ctx, &st);
            words[i] = rg10(p);
            std.mem.writeInt(u32, out_bytes[i * 4 ..][0..4], words[i], .little);
        }
    }
    try dir.writeFile(io, .{ .sub_path = "../build/epilogue_vectors/zig_rg10.bin", .data = out_bytes });
    std.debug.print("EPI_RG10 zig n={d} first=0x{X}\n", .{ N, words[0] });
}
