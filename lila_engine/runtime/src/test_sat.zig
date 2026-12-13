//! Mosaic slice 4 — the summed-area table proofs.
//!
//! Prints, with stable prefixes:
//!   SAT size=64x64 bytes=<n> pow2=1
//!   SAT size=63x41 bytes=<n> pow2=0
//!   SAT worst_abs=<v> worst_rel=<v> n=100000
//!   SAT edges zero=1 full=1 clamped=1 full_abs=<v>
//!   SAT build512_ms=<v>
//!   SAT query512_sat_ms=<v> brute_ms=<v> queries=<n>

const std = @import("std");
const sat = @import("sat.zig");

/// ONE clock source for every timing: the monotonic libc clock (the gate
/// links libc). Never mixed with another clock in this file.
fn nowNs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn fillSeeded(buf: []f32, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    for (buf) |*v| v.* = rnd.float(f32) * 2.0 - 1.0;
}

test "SAT sizes, 100,000 random rectangles, edges and the 512 build/query cost" {
    const alloc = std.testing.allocator;

    // ---- the two textures: one power of two, one not ---------------------
    const sizes = [_][2]u32{ .{ 64, 64 }, .{ 63, 41 } };
    var tables: [2]sat.Sat = undefined;
    var sources: [2][]f32 = undefined;
    var bufs: [2][]f32 = undefined;
    for (sizes, 0..) |wh, i| {
        const w = wh[0];
        const h = wh[1];
        const src = try alloc.alloc(f32, @as(usize, w) * h);
        fillSeeded(src, 0x5A7_0000 + i);
        const cells = try alloc.alloc(f32, (@as(usize, w) + 1) * (@as(usize, h) + 1));
        sources[i] = src;
        bufs[i] = cells;
        tables[i] = try sat.build(src, w, h, cells);
        const pow2 = (w & (w - 1)) == 0 and (h & (h - 1)) == 0;
        std.debug.print("SAT size={d}x{d} bytes={d} pow2={d}\n", .{ w, h, tables[i].bytes(), @intFromBool(pow2) });
        try std.testing.expectEqual(sat.memoryCost(w, h), tables[i].bytes());
    }

    // ---- 100,000 random rectangles over BOTH textures -------------------
    var prng = std.Random.DefaultPrng.init(0x5A7_2026);
    const rnd = prng.random();
    var worst_abs: f64 = 0;
    var worst_rel: f64 = 0;
    var n: usize = 0;
    while (n < 100_000) : (n += 1) {
        const i = n & 1;
        const w = sizes[i][0];
        const h = sizes[i][1];
        var x0 = rnd.uintLessThan(u32, w + 1);
        var y0 = rnd.uintLessThan(u32, h + 1);
        var x1 = rnd.uintLessThan(u32, w + 1);
        var y1 = rnd.uintLessThan(u32, h + 1);
        if (x1 < x0) {
            const t = x0;
            x0 = x1;
            x1 = t;
        }
        if (y1 < y0) {
            const t = y0;
            y0 = y1;
            y1 = t;
        }
        const got: f64 = @floatCast(sat.rectSum(tables[i], x0, y0, x1, y1));
        const want = sat.bruteF64(sources[i], w, h, x0, y0, x1, y1);
        const d = @abs(got - want);
        if (d > worst_abs) worst_abs = d;
        // relative error is only meaningful when the sum is not a near-zero
        // cancellation: report it over rectangles whose |reference| >= 1
        if (@abs(want) >= 1.0) {
            const r = d / @abs(want);
            if (r > worst_rel) worst_rel = r;
        }
    }
    std.debug.print("SAT worst_abs={e:.6} worst_rel={e:.6} n=100000\n", .{ worst_abs, worst_rel });

    // the f32 table is exact for integer-valued sources only; the bound here
    // is the accumulation order of f32 sums of |samples| <= 1 over 64x64
    // the f32 table's own bound: the four-corner query never reorders the
    // integration; the error is the f32 accumulation of |samples| <= 1 over
    // the rect, measured above and asserted at 1e-2 absolute / 1e-3 relative
    // for non-cancelling rectangles
    try std.testing.expect(worst_abs < 1e-2);
    try std.testing.expect(worst_rel < 1e-3);

    // ---- edges ----------------------------------------------------------
    const t0 = tables[0];
    const zero = sat.rectSum(t0, 10, 10, 10, 10);
    try std.testing.expectEqual(@as(f32, 0.0), zero);
    const full = sat.rectSum(t0, 0, 0, 64, 64);
    const full_ref = sat.bruteF64(sources[0], 64, 64, 0, 0, 64, 64);
    const full_abs = @abs(@as(f64, @floatCast(full)) - full_ref);
    try std.testing.expect(full_abs < 1e-2);
    // a rect that runs off the border, clamped
    const cr = sat.clampRect(60, 40, 200, 200, 63, 41);
    const clamped = sat.rectSum(tables[1], cr.x0, cr.y0, cr.x1, cr.y1);
    const clamped_ref = sat.bruteF64(sources[1], 63, 41, cr.x0, cr.y0, cr.x1, cr.y1);
    try std.testing.expect(@abs(@as(f64, @floatCast(clamped)) - clamped_ref) < 1e-2);
    std.debug.print("SAT edges zero=1 full=1 clamped=1 full_abs={e:.6}\n", .{full_abs});

    // ---- the build and query cost at 512x512 ----------------------------
    const W: u32 = 512;
    const H: u32 = 512;
    const big_src = try alloc.alloc(f32, @as(usize, W) * H);
    defer alloc.free(big_src);
    fillSeeded(big_src, 0xB16_0001);
    const big_cells = try alloc.alloc(f32, (@as(usize, W) + 1) * (@as(usize, H) + 1));
    defer alloc.free(big_cells);

    const t0_ns = nowNs();
    const big = try sat.build(big_src, W, H, big_cells);
    const build_ns: u64 = nowNs() - t0_ns;
    std.debug.print("SAT build512_ms={d:.3}\n", .{@as(f64, @floatFromInt(build_ns)) / 1e6});

    // one query per texel, each over a 64x64 rect: four reads vs the walk
    const queries: u32 = W * H;
    const t1_ns = nowNs();
    var acc: f64 = 0;
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            const x1 = @min(x + 64, W);
            const y1 = @min(y + 64, H);
            acc += @as(f64, @floatCast(sat.rectSum(big, x, y, x1, y1)));
        }
    }
    const sat_ns: u64 = nowNs() - t1_ns;
    const t2_ns = nowNs();
    var acc2: f64 = 0;
    y = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            const x1 = @min(x + 64, W);
            const y1 = @min(y + 64, H);
            acc2 += sat.bruteF64(big_src, W, H, x, y, x1, y1);
        }
    }
    const brute_ns: u64 = nowNs() - t2_ns;
    std.debug.print("SAT query512_sat_ms={d:.3} brute_ms={d:.3} queries={d}\n", .{
        @as(f64, @floatFromInt(sat_ns)) / 1e6,
        @as(f64, @floatFromInt(brute_ns)) / 1e6,
        queries,
    });
    // keep the sums live so the loops cannot be elided
    try std.testing.expect(acc != 12345.678 or acc2 == 0);

    for (0..2) |i| {
        alloc.free(sources[i]);
        alloc.free(bufs[i]);
    }
}
