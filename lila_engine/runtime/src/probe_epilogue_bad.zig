//! Mosaic slice 5 — the epilogue's corruption probe (the gate runs this FIRST).
//!
//! Four deliberate sabotages, each must be DETECTED (a non-zero difference
//! against the correct law) before the clean suite may run:
//!   CORRUPT epi tonemap worst=<n>   one tonemap coefficient flipped
//!   CORRUPT epi dither diffs=<n>    the dither amplitude set to zero
//!   CORRUPT epi exposure diffs=<n>  the exposure sign flipped
//!   CORRUPT epi grade diffs=<n>     the grade step moved before the tonemap
//!
//! Exit 3 only when all four are caught; exit 0 otherwise, so the gate can
//! tell "the probe found nothing" from "the probe caught everything".

const std = @import("std");
const epi = @import("display_epilogue.zig");

const W: u32 = 640;
const H: u32 = 360;

fn inputAt(i: usize) [3]f32 {
    // a deterministic HDR-ish plane: negatives, zeros, (0,1), exact 1, >1
    var s: u64 = 0xC0FF_EE01 +% @as(u64, i) *% 0x9E3779B97F4A7C15;
    s ^= s >> 33;
    s *%= 0xFF51AFD7ED558CCD;
    s ^= s >> 33;
    const a = @as(f32, @floatFromInt(s & 0xFFFF)) / 65535.0;
    const b = @as(f32, @floatFromInt((s >> 16) & 0xFFFF)) / 65535.0;
    const c = @as(f32, @floatFromInt((s >> 32) & 0xFFFF)) / 65535.0;
    return .{ a * 4.0 - 0.5, b, c * 2.0 };
}

fn corruptTonemap(v: f32) f32 {
    // the flipped coefficient: 2.51 -> -2.51 (the numerator leaves its range)
    const y = @max(v, 0.0);
    const num = y * (-2.51 * y + 0.03);
    const den = y * (2.43 * y + 0.59) + 0.14;
    const r = num / den;
    return @min(@max(r, 0.0), 1.0);
}

fn epiWith(x: f32, st: *const epi.Style, mode: enum { no_dither, neg_exposure }) [3]u8 {
    var s = st.*;
    switch (mode) {
        .no_dither => s.dither = false,
        .neg_exposure => s.exposure = -s.exposure,
    }
    return epi.pixel(x, x * 0.5, x * 0.25, 7, 9, W, H, &s);
}

fn byteDiff(a: [3]u8, b: [3]u8) u32 {
    var worst: u32 = 0;
    for (a, b) |x, y| {
        const d = @abs(@as(i32, x) - @as(i32, y));
        if (@as(u32, @intCast(d)) > worst) worst = @as(u32, @intCast(d));
    }
    return worst;
}

const N = @as(usize, W) * H;
var lin_buf: [N][3]f32 = undefined;
var good_buf: [N * 3]u8 = undefined;

pub fn main() !void {
    const st = epi.Style{};
    const lin = lin_buf[0..];
    const good = good_buf[0..];
    const n = N;
    for (0..n) |i| lin[i] = inputAt(i);
    epi.runSingle(lin, W, H, &st, good);

    // 1 — the flipped tonemap coefficient (pixel-level, the worst channel)
    var tm_worst: u32 = 0;
    for (0..n) |i| {
        const p = lin[i];
        // the corrupted five-step law, same order, one coefficient flipped
        const er = p[0] * st.exposure;
        const eg = p[1] * st.exposure;
        const eb = p[2] * st.exposure;
        const t = [3]f32{ corruptTonemap(er), corruptTonemap(eg), corruptTonemap(eb) };
        const x: u32 = @intCast(i % W);
        const y: u32 = @intCast(i / W);
        const g = epi.grade(t[0], t[1], t[2], x, y, W, H, &st);
        const d = epi.ditherAt(x, y, &st);
        const bad = [3]u8{
            epi.quantize(epi.transfer(epi.clamp01((g[0] * 255.0 + d) / 255.0))),
            epi.quantize(epi.transfer(epi.clamp01((g[1] * 255.0 + d) / 255.0))),
            epi.quantize(epi.transfer(epi.clamp01((g[2] * 255.0 + d) / 255.0))),
        };
        const ref = [3]u8{ good[i * 3], good[i * 3 + 1], good[i * 3 + 2] };
        const w = byteDiff(bad, ref);
        if (w > tm_worst) tm_worst = w;
    }
    std.debug.print("CORRUPT epi tonemap worst={d}\n", .{tm_worst});

    // 2 — the dither amplitude set to zero
    var dith_diffs: usize = 0;
    var exp_diffs: usize = 0;
    var grade_diffs: usize = 0;
    for (0..n) |i| {
        const p = lin[i];
        const x: u32 = @intCast(i % W);
        const y: u32 = @intCast(i / W);
        const ref = [3]u8{ good[i * 3], good[i * 3 + 1], good[i * 3 + 2] };
        const no_d = epiWith(p[0], &st, .no_dither);
        if (byteDiff(no_d, ref) > 0) dith_diffs += 1;
        const neg_e = epiWith(p[0], &st, .neg_exposure);
        if (byteDiff(neg_e, ref) > 0) exp_diffs += 1;
        // 4 — the grade moved BEFORE the tonemap
        const gr = epi.grade(p[0], p[1], p[2], x, y, W, H, &st);
        const v = [3]f32{ gr[0] * st.exposure, gr[1] * st.exposure, gr[2] * st.exposure };
        const tt = [3]f32{ epi.tonemap(v[0]), epi.tonemap(v[1]), epi.tonemap(v[2]) };
        const d = epi.ditherAt(x, y, &st);
        const bad4 = [3]u8{
            epi.quantize(epi.transfer(epi.clamp01((tt[0] * 255.0 + d) / 255.0))),
            epi.quantize(epi.transfer(epi.clamp01((tt[1] * 255.0 + d) / 255.0))),
            epi.quantize(epi.transfer(epi.clamp01((tt[2] * 255.0 + d) / 255.0))),
        };
        if (byteDiff(bad4, ref) > 0) grade_diffs += 1;
    }
    std.debug.print("CORRUPT epi dither diffs={d}\n", .{dith_diffs});
    std.debug.print("CORRUPT epi exposure diffs={d}\n", .{exp_diffs});
    std.debug.print("CORRUPT epi grade diffs={d}\n", .{grade_diffs});

    const caught = tm_worst > 0 and dith_diffs > 0 and exp_diffs > 0 and grade_diffs > 0;
    std.process.exit(if (caught) 3 else 0);
}
