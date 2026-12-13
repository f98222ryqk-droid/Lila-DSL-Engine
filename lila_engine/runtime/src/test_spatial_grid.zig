//! Unit tests for the deterministic spatial grid (Phase 5.2).
//! Standalone: `zig test src/test_spatial_grid.zig` (or the gate script).

const std = @import("std");
const sg = @import("spatial_grid.zig");
const Grid = sg.Grid;

/// Zig 0.16 removed `std.time.Timer`; the Linux syscall is stable.
fn nowNs() u64 {
    const linux = std.os.linux;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn newBuf(n: u32) ![]u8 {
    // page_allocator: page-aligned, so the typed slices in init are aligned
    return std.heap.page_allocator.alloc(u8, Grid.requiredBytes(n));
}

fn fillRandom(rnd: std.Random, pos: [] [2]i32, spread: i32) void {
    for (pos) |*p| {
        p.* = .{
            rnd.intRangeAtMost(i32, -spread, spread),
            rnd.intRangeAtMost(i32, -spread, spread),
        };
    }
}

test "same input rebuilt twice gives identical bucket and candidate bytes" {
    const n: u32 = 1000;
    var prng = std.Random.DefaultPrng.init(0x5EED);
    var pos: [n][2]i32 = undefined;
    fillRandom(prng.random(), &pos, 4000);

    const b1 = try newBuf(n);
    defer std.heap.page_allocator.free(b1);
    const b2 = try newBuf(n);
    defer std.heap.page_allocator.free(b2);
    var g1 = Grid.init(b1, n);
    var g2 = Grid.init(b2, n);

    g1.rebuild(&pos, n);
    _ = g1.pairCandidates();
    g2.rebuild(&pos, n);
    _ = g2.pairCandidates();

    try std.testing.expectEqualSlices(u32, g1.cell_of, g2.cell_of);
    try std.testing.expectEqualSlices(u32, g1.items, g2.items);
    try std.testing.expectEqualSlices(u32, g1.counts, g2.counts);
    try std.testing.expectEqualSlices(u64, g1.mask, g2.mask);
    try std.testing.expectEqualSlices(u64, g1.pairs[0..g1.pair_n], g2.pairs[0..g2.pair_n]);
}

test "a point on a cell border is counted once and never lost" {
    const n: u32 = 5;
    const pos = [n][2]i32{
        .{ 0, 0 }, .{ 64, 0 }, .{ 0, 64 }, .{ 128, 64 }, .{ 64, 64 },
    };
    const buf = try newBuf(n);
    defer std.heap.page_allocator.free(buf);
    var g = Grid.init(buf, n);
    g.rebuild(&pos, n);

    var out: [16]u32 = undefined;
    const k = g.queryCircle(64, 0, 1, &out);
    try std.testing.expectEqual(@as(u32, 1), k);
    try std.testing.expectEqual(@as(u32, 1), out[0]);

    const kb = g.queryBox(64, 64, 64, 64, &out);
    try std.testing.expectEqual(@as(u32, 1), kb);
    try std.testing.expectEqual(@as(u32, 4), out[0]);

    // the whole field: each border point appears exactly once
    const kg = g.queryBox(-1000, -1000, 1000, 1000, &out);

    try std.testing.expectEqual(n, kg);
    var i: u32 = 0;
    while (i < kg) : (i += 1) {
        try std.testing.expectEqual(i, out[i]);
    }
}

test "circle and box match a brute-force scan on 1000 random cases" {
    const n: u32 = 1000;
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rnd = prng.random();
    var pos: [n][2]i32 = undefined;
    fillRandom(rnd, &pos, 4000);
    const buf = try newBuf(n);
    defer std.heap.page_allocator.free(buf);
    var g = Grid.init(buf, n);
    g.rebuild(&pos, n);

    var out: [n]u32 = undefined;
    var brute: [n]u32 = undefined;
    var case: u32 = 0;
    var circle_cases: u32 = 0;
    var box_cases: u32 = 0;
    while (case < 1000) : (case += 1) {
        if ((case & 1) == 0) {
            const cx = rnd.intRangeAtMost(i32, -4200, 4200);
            const cz = rnd.intRangeAtMost(i32, -4200, 4200);
            const r = rnd.intRangeAtMost(i32, 1, 500);
            const got = g.queryCircle(cx, cz, r, &out);
            var want: u32 = 0;
            const r2 = @as(i64, r) * @as(i64, r);
            for (pos, 0..) |p, i| {
                const dx = @as(i64, p[0]) - cx;
                const dz = @as(i64, p[1]) - cz;
                if (dx * dx + dz * dz <= r2) {
                    brute[want] = @intCast(i);
                    want += 1;
                }
            }
            try std.testing.expectEqual(want, got);
            try std.testing.expectEqualSlices(u32, brute[0..want], out[0..got]);
            circle_cases += 1;
        } else {
            const x0 = rnd.intRangeAtMost(i32, -4200, 4200);
            const z0 = rnd.intRangeAtMost(i32, -4200, 4200);
            const x1 = x0 + rnd.intRangeAtMost(i32, 0, 800);
            const z1 = z0 + rnd.intRangeAtMost(i32, 0, 800);
            const got = g.queryBox(x0, z0, x1, z1, &out);
            var want: u32 = 0;
            for (pos, 0..) |p, i| {
                if (p[0] >= x0 and p[0] <= x1 and p[1] >= z0 and p[1] <= z1) {
                    brute[want] = @intCast(i);
                    want += 1;
                }
            }
            try std.testing.expectEqual(want, got);
            try std.testing.expectEqualSlices(u32, brute[0..want], out[0..got]);
            box_cases += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 500), circle_cases);
    try std.testing.expectEqual(@as(u32, 500), box_cases);
    std.debug.print("spatial: brute-force agree on 500 circle + 500 box cases\n", .{});
}

test "50000-entity rebuild time (recorded, not asserted)" {
    const n: u32 = 50_000;
    var prng = std.Random.DefaultPrng.init(0x1234_5678);
    const pos = try std.heap.page_allocator.alloc([2]i32, n);
    defer std.heap.page_allocator.free(pos);
    fillRandom(prng.random(), pos, 20_000);
    const buf = try newBuf(n);
    defer std.heap.page_allocator.free(buf);
    var g = Grid.init(buf, n);

    g.rebuild(pos, n); // warm the pages
    var best: u64 = std.math.maxInt(u64);
    var run: u32 = 0;
    while (run < 5) : (run += 1) {
        const t0 = nowNs();
        g.rebuild(pos, n);
        const t1 = nowNs();
        const ns: u64 = t1 - t0;
        if (ns < best) best = ns;
    }
    var out: [64]u32 = undefined;
    const k = g.queryCircle(0, 0, 512, &out);
    const pairs = g.pairCandidates();
    std.debug.print(
        "spatial: 50000-entity rebuild best {d} ns ({d:.2} ms), circle(512) {d} hits, {d} pair candidates\n",
        .{ best, @as(f64, @floatFromInt(best)) / 1_000_000.0, k, pairs },
    );
    try std.testing.expect(best > 0);
}
