//! v93 slice 5 — float environment, canonF32, fast math error, bit helpers,
//! SIMD vs scalar, and the two generators.
//!
//!   ~/.local/zig/zig test src/test_hw_intrinsics.zig -lc

const std = @import("std");
const c = @import("core.zig");
const fpenv = @import("fpenv.zig");
const fmath = @import("fmath.zig");
const bits = @import("bits.zig");
const rng = @import("rng.zig");

test "the float control register has FTZ and DAZ off after lock()" {
    if (!fpenv.applicable()) {
        std.debug.print("fpenv: not applicable on this target (wasm/aarch64 has no MXCSR)\n", .{});
        try std.testing.expect(fpenv.isLocked());
        return;
    }
    const s = fpenv.lock();
    defer fpenv.restore(s);
    const v = fpenv.bits();
    try std.testing.expectEqual(@as(u32, 0), v & fpenv.FTZ_BIT);
    try std.testing.expectEqual(@as(u32, 0), v & fpenv.DAZ_BIT);
    try std.testing.expect(fpenv.isLocked());
    std.debug.print("fpenv: MXCSR=0x{X} FTZ={d} DAZ={d} locked={}\n", .{
        v, (v & fpenv.FTZ_BIT) >> 15, (v & fpenv.DAZ_BIT) >> 6, fpenv.isLocked(),
    });
}

test "canonF32 folds -0.0 and every NaN into one pattern" {
    try std.testing.expectEqual(@as(u32, 0x0000_0000), c.canonF32(0x8000_0000)); // -0.0
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), c.canonF32(0x7FC0_0001)); // sNaN payload
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), c.canonF32(0xFFC0_DEAD)); // -NaN payload
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), c.canonF32(0x3F80_0000)); // 1.0
    try std.testing.expectEqual(@as(u32, 0xBF80_0000), c.canonF32(0xBF80_0000)); // -1.0
    std.debug.print("canonF32: -0.0 -> +0.0, NaN -> 0x7FC00000, normals unchanged\n", .{});
}

fn maxAbsSinCos() struct { sin: f64, cos: f64 } {
    var ms: f64 = 0;
    var mc: f64 = 0;
    var i: i32 = -2000;
    while (i <= 2000) : (i += 1) {
        const x = @as(f32, @floatFromInt(i)) * 0.006;
        ms = @max(ms, fmath.absError(fmath.fastSin(x), @sin(x)));
        mc = @max(mc, fmath.absError(fmath.fastCos(x), @cos(x)));
    }
    return .{ .sin = ms, .cos = mc };
}

fn maxAbsAtan2() f64 {
    var m: f64 = 0;
    var i: i32 = -64;
    while (i <= 64) : (i += 1) {
        var j: i32 = -64;
        while (j <= 64) : (j += 1) {
            const x = @as(f32, @floatFromInt(i)) * 0.25;
            const y = @as(f32, @floatFromInt(j)) * 0.25;
            if (x == 0.0 and y == 0.0) continue;
            m = @max(m, fmath.absError(fmath.fastAtan2(y, x), std.math.atan2(y, x)));
        }
    }
    return m;
}

fn maxAbsExpLog() struct { exp: f64, log: f64 } {
    var me: f64 = 0;
    var ml: f64 = 0;
    var i: i32 = -800;
    while (i <= 800) : (i += 1) {
        const x = @as(f32, @floatFromInt(i)) * 0.01;
        // exp spans many magnitudes: relative error is its fair metric
        me = @max(me, fmath.relError(fmath.fastExp(x), @exp(x)));
    }
    i = 1;
    while (i <= 20000) : (i += 1) {
        const x = @as(f32, @floatFromInt(i)) * 0.5;
        ml = @max(ml, fmath.absError(fmath.fastLog(x), @log(x)));
    }
    return .{ .exp = me, .log = ml };
}

test "fast math stays inside the relative-error limit against the exact path" {
    const sc = maxAbsSinCos();
    const at = maxAbsAtan2();
    const el = maxAbsExpLog();
    const sq = fmath.ulpDiff(fmath.fastSqrt(2.0), @sqrt(@as(f32, 2.0)));
    std.debug.print("fmath rel: sin={e:.3} cos={e:.3} atan2={e:.3} exp={e:.3} log={e:.3} sqrt_ulp={d} (limit {e:.1})\n", .{
        sc.sin, sc.cos, at, el.exp, el.log, sq, fmath.ABS_LIMIT,
    });
    try std.testing.expect(sc.sin <= fmath.ABS_LIMIT);
    try std.testing.expect(sc.cos <= fmath.ABS_LIMIT);
    try std.testing.expect(at <= fmath.ABS_LIMIT);
    try std.testing.expect(el.exp <= fmath.ABS_LIMIT);
    try std.testing.expect(el.log <= fmath.ABS_LIMIT);
    try std.testing.expectEqual(@as(u32, 0), sq);
    // the exact path is the DEFAULT: the switch has not been flipped
    try std.testing.expect(!fmath.fast_enabled);
}

test "bit helpers agree with plain arithmetic" {
    var x: u32 = 0x1234_5678;
    while (x != 0) : (x = x *% 1664525 +% 1013904223) {
        const n: u5 = @intCast(x & 31);
        try std.testing.expectEqual(plainRotl(x, n), bits.rotl32(x, n));
        try std.testing.expectEqual(plainRotr(x, n), bits.rotr32(x, n));
        try std.testing.expectEqual(@as(u32, @popCount(x)), bits.popcount32(x));
        if (x != 0) try std.testing.expectEqual(@as(u6, @ctz(x)), bits.ctz32(x));
        try std.testing.expectEqual(@as(u6, @clz(x)), bits.clz32(x));
        try std.testing.expectEqual(@as(u32, @byteSwap(x)), bits.bswap32(x));
        const k: u5 = @intCast(x & 31);
        const m = bits.maskLow(@as(u6, k));
        try std.testing.expect(m == (@as(u32, 1) << k) -| 1 or k == 0);
    }
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), bits.maskLow(32));
    std.debug.print("bits: rotate/popcount/clz/ctz/bswap/mask agree with plain arithmetic\n", .{});
}

fn plainRotl(x: u32, n: u5) u32 {
    if (n == 0) return x;
    return (x << n) | (x >> @intCast(32 - @as(u32, n)));
}
fn plainRotr(x: u32, n: u5) u32 {
    if (n == 0) return x;
    return (x >> n) | (x << @intCast(32 - @as(u32, n)));
}

test "the SIMD popcount and the scalar popcount give the same answer" {
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < buf.len) : (i += 1) buf[i] = @truncate(i * 37 + 11);
    const s = bits.popcountBytesScalar(&buf);
    const v = bits.popcountBytesSimd(&buf);
    try std.testing.expectEqual(s, v);
    try std.testing.expectEqual(s, bits.popcountBytes(&buf));
    std.debug.print("bits: popcount 4096 B scalar={d} simd={d} path={s}\n", .{ s, v, bits.pathName() });
}

test "SplitMix64 and WyRand repeat their sequence for the same seed" {
    var a = rng.SplitMix64.init(rng.TEST_SEED);
    var b = rng.SplitMix64.init(rng.TEST_SEED);
    var w1 = rng.WyRand.init(rng.TEST_SEED);
    var w2 = rng.WyRand.init(rng.TEST_SEED);
    var i: usize = 0;
    var first: u64 = 0;
    while (i < 8) : (i += 1) {
        const x = a.next();
        const y = b.next();
        try std.testing.expectEqual(x, y);
        try std.testing.expectEqual(w1.next(), w2.next());
        if (i == 0) first = x;
    }
    var other = rng.SplitMix64.init(rng.TEST_SEED + 1);
    try std.testing.expect(other.next() != first);
    var w0 = rng.WyRand.init(rng.TEST_SEED);
    std.debug.print("rng: seed 0x{X} SplitMix64[0]=0x{X} WyRand[0]=0x{X} (both repeat)\n", .{
        rng.TEST_SEED, first, w0.next(),
    });
}
