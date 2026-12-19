//! Mosaic slice 5 — the single-pass display epilogue proofs.
//!
//!   EPI frames n=10 diffs=<n> px=<n>
//!     ten REAL frames from this tree (five from demo/render_demo.lila and
//!     four from demo/render_world.lila at 96x64, one from the render
//!     gate's pk fixture cart at 320x180 — ten distinct pictures),
//!     single-pass bytes vs multi-pass bytes — the fusion must be lossless
//!   EPI order cut=<n> worst=<n>
//!     the tree's OLD order (grade BEFORE the tonemap) vs the HDRP order on
//!     the same real frame — a measured, expected difference
//!   EPI timing multi_ms=<v> single_ms=<v> px=<n>
//!     one 1920x1080 frame through five walks vs one walk (ReleaseFast)
//!   EPI bounds tm0/tm1/mono/range/finite, dither mean/amp, transfer t0/t1/tie
//!
//! THE TEN FRAMES are ten REAL renders of this tree, committed as fixtures in
//! `runtime/test_data/epilogue_frames/` (P6 PPM). Provenance, each rendered by
//! the tree's own synthesized analytic renderer (build_game.sh --render):
//!   frame_1..5  demo/render_demo.lila      frames 1, 20, 14, 10, 5
//!   frame_6..9  demo/render_world.lila     frames 15, 5, 1, 11
//!   frame_10    the render gate's pk fixture cart (320x180)
//! They are ten DISTINCT pictures (checked by md5 in the gate). No synthetic
//! data is substituted; if a frame is missing the test fails loudly.
//!
//! This Zig std has no std.fs.cwd and no std.time.Timer, so the test reads and
//! spawns with the Linux syscalls directly (fork/execve/waitpid, open/read,
//! clock_gettime) — the same discipline engine.zig uses.

const std = @import("std");
const linux = std.os.linux;
const epi = @import("display_epilogue.zig");

const FRAME_DIR = "test_data/epilogue_frames";

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn readAll(alloc: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    var pbuf: [512]u8 = undefined;
    const pz = try std.fmt.bufPrintZ(&pbuf, "{s}", .{path});
    const rc = linux.open(pz.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(rc)) < 0) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const buf = try alloc.alloc(u8, max);
    var n: usize = 0;
    while (n < max) {
        const got = linux.read(fd, buf.ptr + n, max - n);
        if (@as(isize, @bitCast(got)) < 0) return error.ReadFailed;
        if (got == 0) break;
        n += got;
    }
    const exact = try alloc.dupe(u8, buf[0..n]);
    alloc.free(buf);
    return exact;
}

fn exists(path: []const u8) bool {
    var pbuf: [512]u8 = undefined;
    const pz = std.fmt.bufPrintZ(&pbuf, "{s}", .{path}) catch return false;
    const rc = linux.open(pz.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(rc)) < 0) return false;
    _ = linux.close(@intCast(rc));
    return true;
}

fn ensureFrames() !void {
    var k: u32 = 1;
    while (k <= 10) : (k += 1) {
        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, FRAME_DIR ++ "/frame_{d}.ppm", .{k});
        if (!exists(path)) {
            std.debug.print("EPI frames MISSING fixture {s} — the ten real frames live in runtime/test_data/epilogue_frames (see the header)\n", .{path});
            return error.NoRealFrames;
        }
    }
}

const Frame = struct { w: u32, h: u32, rgb: []u8 };

fn readPpm(alloc: std.mem.Allocator, path: []const u8) !Frame {
    const data = try readAll(alloc, path, 64 << 20);
    defer alloc.free(data);
    var it = std.mem.tokenizeAny(u8, data, " \t\r\n");
    const magic = it.next() orelse return error.BadPpm;
    if (!std.mem.eql(u8, magic, "P6")) return error.BadPpm;
    const ws = it.next() orelse return error.BadPpm;
    const hs = it.next() orelse return error.BadPpm;
    const maxs = it.next() orelse return error.BadPpm;
    if (!std.mem.eql(u8, maxs, "255")) return error.BadPpm;
    const w = try std.fmt.parseInt(u32, ws, 10);
    const h = try std.fmt.parseInt(u32, hs, 10);
    // the payload starts right after the one whitespace byte past the maxval
    const payload_at = (std.mem.indexOf(u8, data, maxs) orelse return error.BadPpm) + maxs.len + 1;
    const need = @as(usize, w) * h * 3;
    if (data.len < payload_at + need) return error.BadPpm;
    const rgb = try alloc.dupe(u8, data[payload_at .. payload_at + need]);
    return .{ .w = w, .h = h, .rgb = rgb };
}

fn linearOf(alloc: std.mem.Allocator, f: Frame) ![][3]f32 {
    const n = @as(usize, f.w) * f.h;
    const px = try alloc.alloc([3]f32, n);
    for (0..n) |i| {
        px[i] = .{
            @as(f32, @floatFromInt(f.rgb[i * 3 + 0])) / 255.0,
            @as(f32, @floatFromInt(f.rgb[i * 3 + 1])) / 255.0,
            @as(f32, @floatFromInt(f.rgb[i * 3 + 2])) / 255.0,
        };
    }
    return px;
}

/// The tree's OLD order, for the measured comparison: the grade runs on the
/// LINEAR value BEFORE the tonemap (present.frame's own order), then exposure,
/// tonemap, dither, transfer. Everything else is the same law and the same
/// steps, so only the ORDER differs.
fn oldOrderPixel(r: f32, g: f32, b: f32, x: u32, y: u32, w: u32, h: u32, st: *const epi.Style) [3]u8 {
    const gr = epi.grade(r, g, b, x, y, w, h, st);
    const v = [3]f32{ gr[0] * st.exposure, gr[1] * st.exposure, gr[2] * st.exposure };
    const t = [3]f32{ epi.tonemap(v[0]), epi.tonemap(v[1]), epi.tonemap(v[2]) };
    const d = epi.ditherAt(x, y, st);
    return .{
        epi.quantize(epi.transfer(epi.clamp01((t[0] * 255.0 + d) / 255.0))),
        epi.quantize(epi.transfer(epi.clamp01((t[1] * 255.0 + d) / 255.0))),
        epi.quantize(epi.transfer(epi.clamp01((t[2] * 255.0 + d) / 255.0))),
    };
}

test "the ten real frames: single pass == multi pass bytes" {
    const alloc = std.testing.allocator;
    try ensureFrames();
    const st = epi.Style{};
    var total_px: usize = 0;
    var diffs: usize = 0;
    var order_diffs: usize = 0;
    var order_worst: i32 = 0;
    var k: u32 = 1;
    while (k <= 10) : (k += 1) {
        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, FRAME_DIR ++ "/frame_{d}.ppm", .{k});
        const fr = try readPpm(alloc, path);
        defer alloc.free(fr.rgb);
        const lin = try linearOf(alloc, fr);
        defer alloc.free(lin);
        const n = @as(usize, fr.w) * fr.h;
        const out_s = try alloc.alloc(u8, n * 3);
        defer alloc.free(out_s);
        const out_m = try alloc.alloc(u8, n * 3);
        defer alloc.free(out_m);
        const a = try alloc.alloc(f32, n * 3);
        defer alloc.free(a);
        const b = try alloc.alloc(f32, n * 3);
        defer alloc.free(b);
        epi.runSingle(lin, fr.w, fr.h, &st, out_s);
        epi.runMulti(lin, fr.w, fr.h, &st, a, b, out_m);
        for (out_s, out_m) |s, m| {
            if (s != m) diffs += 1;
        }
        if (k == 1) {
            var y: u32 = 0;
            while (y < fr.h) : (y += 1) {
                var x: u32 = 0;
                while (x < fr.w) : (x += 1) {
                    const i = @as(usize, y) * fr.w + x;
                    const p = lin[i];
                    const old = oldOrderPixel(p[0], p[1], p[2], x, y, fr.w, fr.h, &st);
                    const new = epi.pixel(p[0], p[1], p[2], x, y, fr.w, fr.h, &st);
                    var ch: usize = 0;
                    while (ch < 3) : (ch += 1) {
                        const d = @as(i32, new[ch]) - @as(i32, old[ch]);
                        if (d != 0) {
                            order_diffs += 1;
                            const ad: i32 = if (d < 0) -d else d;
                            if (ad > order_worst) order_worst = ad;
                        }
                    }
                }
            }
        }
        total_px += n;
    }
    std.debug.print("EPI frames n=10 diffs={d} px={d}\n", .{ diffs, total_px });
    try std.testing.expect(diffs == 0);
    std.debug.print("EPI order cut={d} worst={d}\n", .{ order_diffs, order_worst });
    // the order DOES change bytes (grade after vs before the tonemap)
    try std.testing.expect(order_diffs > 0);
}

// SLICE 2 — the wavefront compaction: on the same ten real frames, the
// compacted single-pass bytes must equal the uncompacted single-pass bytes
// for EVERY evidence pattern (all light, all heavy, a checkerboard, and the
// scene-like plane classification). Coverage is a law too: the walk must
// write every pixel exactly once.
test "the ten real frames: compacted single pass == single pass bytes" {
    const alloc = std.testing.allocator;
    try ensureFrames();
    const st = epi.Style{};
    var total_px: usize = 0;
    var diffs: usize = 0;
    var cover_bad: usize = 0;
    var patterns: u32 = 0;
    const ntx_max: usize = 64;
    var masks: [ntx_max]u32 = undefined;
    var k: u32 = 1;
    while (k <= 10) : (k += 1) {
        var path_buf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, FRAME_DIR ++ "/frame_{d}.ppm", .{k});
        const fr = try readPpm(alloc, path);
        defer alloc.free(fr.rgb);
        const lin = try linearOf(alloc, fr);
        defer alloc.free(lin);
        const n = @as(usize, fr.w) * fr.h;
        const out_s = try alloc.alloc(u8, n * 3);
        defer alloc.free(out_s);
        const out_c = try alloc.alloc(u8, n * 3);
        defer alloc.free(out_c);
        const ev = try alloc.alloc(u8, n);
        defer alloc.free(ev);
        epi.runSingle(lin, fr.w, fr.h, &st, out_s);
        var pat: u32 = 0;
        while (pat < 4) : (pat += 1) {
            switch (pat) {
                0 => @memset(ev, 0),
                1 => @memset(ev, 1),
                2 => {
                    for (0..n) |i| {
                        const x: u32 = @intCast(i % fr.w);
                        const y: u32 = @intCast(i / fr.w);
                        ev[i] = if (((x >> 3) + (y >> 3)) % 2 == 0) 1 else 0;
                    }
                },
                else => epi.evidenceFromPlane(lin, fr.w, fr.h, ev),
            }
            @memset(out_c, 0xAA);
            const wrote = epi.runSingleCompacted(lin, fr.w, fr.h, ev, masks[0..], &st, out_c);
            for (out_s, out_c) |s, c| {
                if (s != c) diffs += 1;
            }
            if (wrote != n) cover_bad += 1;
            patterns += 1;
        }
        total_px += n;
    }
    std.debug.print("EPI compact frames n=10 patterns={d} diffs={d} cover_bad={d} px={d}\n", .{ patterns, diffs, cover_bad, total_px });
    try std.testing.expect(diffs == 0);
    try std.testing.expect(cover_bad == 0);
}

/// The median of five timings (the brief asks for repeated runs).
fn median5(v: [5]u64) u64 {
    var t = v;
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        var j: usize = i + 1;
        while (j < 5) : (j += 1) {
            if (t[j] < t[i]) {
                const x = t[i];
                t[i] = t[j];
                t[j] = x;
            }
        }
    }
    return t[2];
}

test "one 1920x1080 frame: multi-pass vs single-pass timing" {
    const alloc = std.testing.allocator;
    const W: u32 = 1920;
    const H: u32 = 1080;
    const n = @as(usize, W) * H;
    const lin = try alloc.alloc([3]f32, n);
    defer alloc.free(lin);
    // deterministic HDR-ish content (not a frame; the timing needs a plane)
    var s: u64 = 0x5EED_1234;
    for (lin) |*p| {
        s = s *% 6364136223846793005 +% 1442695040888963407;
        const r = @as(f32, @floatFromInt((s >> 40) & 0xFFFF)) / 65535.0;
        s = s *% 6364136223846793005 +% 1442695040888963407;
        const g = @as(f32, @floatFromInt((s >> 40) & 0xFFFF)) / 65535.0;
        s = s *% 6364136223846793005 +% 1442695040888963407;
        const b = @as(f32, @floatFromInt((s >> 40) & 0xFFFF)) / 65535.0;
        p.* = .{ r * 3.0 - 0.25, g * 2.0, b * 1.5 };
    }
    const out = try alloc.alloc(u8, n * 3);
    defer alloc.free(out);
    const a = try alloc.alloc(f32, n * 3);
    defer alloc.free(a);
    const b = try alloc.alloc(f32, n * 3);
    defer alloc.free(b);
    const st = epi.Style{};

    // warm every path, then FIVE alternated rounds with ONE clock source; the
    // MEDIAN of the five is reported for each (the brief asks for a median of
    // repeated runs, not the best of one)
    const ev = try alloc.alloc(u8, n);
    defer alloc.free(ev);
    epi.evidenceFromPlane(lin, W, H, ev);
    var masks: [64]u32 = undefined;
    var multi: [5]u64 = undefined;
    var single: [5]u64 = undefined;
    var compact: [5]u64 = undefined;
    epi.runMulti(lin, W, H, &st, a, b, out);
    epi.runSingle(lin, W, H, &st, out);
    _ = epi.runSingleCompacted(lin, W, H, ev, masks[0..], &st, out);
    var round: u32 = 0;
    while (round < 5) : (round += 1) {
        const t0 = nowNs();
        epi.runMulti(lin, W, H, &st, a, b, out);
        const t1 = nowNs();
        epi.runSingle(lin, W, H, &st, out);
        const t2 = nowNs();
        _ = epi.runSingleCompacted(lin, W, H, ev, masks[0..], &st, out);
        const t3 = nowNs();
        multi[round] = t1 - t0;
        single[round] = t2 - t1;
        compact[round] = t3 - t2;
    }
    std.debug.print("EPI timing multi_ms={d:.3} single_ms={d:.3} compact_ms={d:.3} px={d} rounds=5 stat=median\n", .{
        @as(f64, @floatFromInt(median5(multi))) / 1e6,
        @as(f64, @floatFromInt(median5(single))) / 1e6,
        @as(f64, @floatFromInt(median5(compact))) / 1e6,
        n,
    });
}

test "regression: dither clamp in code space (no /255 collapse)" {
    var st = epi.Style{};
    st.exposure = 1.0;
    st.saturation = 1.0;
    st.contrast = 1.0;
    st.vignette = 0.0;
    st.dither = false;
    const p = epi.pixel(0.25, 0.5, 1.0, 10, 10, 64, 48, &st);
    const def = epi.pixel(0.25, 0.5, 1.0, 10, 10, 64, 48, &epi.Style{});
    std.debug.print("EPI regression flat_out=({d},{d},{d}) default_out=({d},{d},{d})\n", .{ p[0], p[1], p[2], def[0], def[1], def[2] });
    // The pre-fix /255 formula collapsed every non-zero channel to 16.
    try std.testing.expect(p[0] != 16 or p[1] != 16 or p[2] != 16);
    try std.testing.expect(p[0] < p[1] and p[1] < p[2]);
    try std.testing.expect(p[0] >= 150 and p[0] <= 162);
    try std.testing.expect(p[1] >= 195 and p[1] <= 207);
    try std.testing.expect(p[2] >= 222 and p[2] <= 235);
    // Exact law: clamp in code space [0,255], divide by 255, transfer, quantize.
    const t = [3]f32{ epi.tonemap(0.25), epi.tonemap(0.5), epi.tonemap(1.0) };
    const g = epi.gradeCtx(t[0], t[1], t[2], 10, 10, epi.Ctx.init(64, 48), &st);
    for (0..3) |ch| {
        const want = epi.quantize(epi.transfer(epi.clamp01((g[ch] * 255.0) / 255.0)));
        try std.testing.expectEqual(want, p[ch]);
    }
}

test "bounds: tonemap ends, monotonicity, range, finiteness" {
    try std.testing.expectEqual(@as(f32, 0.0), epi.tonemap(0.0));
    // THE TREE'S CURVE IS THE ACES FIT: it reaches its white point (exactly
    // 1.0, then clamps) at x ~ 7.242, NOT at 1.0. The brief's "tonemap(1)
    // exactly 1" cannot hold for this curve without swapping it out, which
    // the brief forbids. Both numbers print so the gate can see the fact.
    const tm1 = epi.tonemap(1.0);
    try std.testing.expectEqual(@as(f32, 1.0), epi.tonemap(10.0));
    var prev: f32 = -1.0;
    var i: u32 = 0;
    while (i < 1_000_000) : (i += 1) {
        // an ascending sweep of the whole input range: -0.5 .. 100
        const x = -0.5 + 100.5 * @as(f32, @floatFromInt(i)) / 1_000_000.0;
        const y = epi.tonemap(x);
        try std.testing.expect(!std.math.isNan(y));
        try std.testing.expect(!std.math.isInf(y));
        try std.testing.expect(y >= 0.0 and y <= 1.0);
        try std.testing.expect(y >= prev);
        prev = y;
    }
    // the explicit probes: negative small, zero, (0,1), exact 1, above 1 to 100
    const probes = [_]f32{ -1e-7, -1e-30, 0.0, 1e-7, 0.001, 0.5, 0.999999, 1.0, 1.000001, 2.0, 10.0, 100.0 };
    for (probes) |x| {
        const y = epi.tonemap(x);
        try std.testing.expect(!std.math.isNan(y) and !std.math.isInf(y));
        try std.testing.expect(y >= 0.0 and y <= 1.0);
    }
    // full-scale epilogue finiteness over the same probe set
    const st = epi.Style{};
    for (probes) |x| {
        const p = epi.pixel(x, -x, x, 3, 5, 1920, 1080, &st);
        _ = p;
    }
    std.debug.print("EPI bounds tm0={d} tm1_at1={d} tm1_clamp={d} mono=1 range=1 finite=1\n", .{ epi.tonemap(0.0), tm1, epi.tonemap(10.0) });
}

test "bounds: dither zero mean over one period, amplitude <= 1 LSB" {
    var sum: f32 = 0;
    var amp: f32 = 0;
    for (0..4) |y| {
        for (0..4) |x| {
            const d = epi.ditherAt(@intCast(x), @intCast(y), &epi.Style{});
            sum += d;
            if (@abs(d) > amp) amp = @abs(d);
        }
    }
    std.debug.print("EPI bounds dither mean={d:.9} amp={d:.9} period=16\n", .{ sum / 16.0, amp });
    try std.testing.expectEqual(@as(f32, 0.0), sum);
    try std.testing.expect(amp <= 1.0);
}

test "bounds: transfer exact at 0 and 1, nearest quantize with ties up" {
    try std.testing.expectEqual(@as(f32, 0.0), epi.transfer(0.0));
    try std.testing.expectEqual(@as(f32, 1.0), epi.transfer(1.0));
    // an exact .5 in code space: the code whose (v*255) is exactly n+.5
    var tie_byte: u8 = 0;
    var found = false;
    var n: u32 = 0;
    while (n < 254) : (n += 1) {
        const v = (@as(f32, @floatFromInt(n)) + 0.5) / 255.0;
        const prod = v * 255.0;
        if (prod == @as(f32, @floatFromInt(n)) + 0.5) {
            tie_byte = epi.quantize(v);
            try std.testing.expectEqual(@as(u8, @intCast(n + 1)), tie_byte);
            // just below the tie rounds DOWN
            const below = v - (0.25 / 255.0);
            try std.testing.expectEqual(@as(u8, @intCast(n)), epi.quantize(below));
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
    std.debug.print("EPI bounds transfer t0={d} t1={d} tie={d}\n", .{ epi.transfer(0.0), epi.transfer(1.0), tie_byte });
}
