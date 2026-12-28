//! F1 — native hardware float differential + FP-lock suite.
//!
//!   ~/.local/zig/zig test src/test_fp_native.zig -O ReleaseFast
//!   FP_NATIVE_SABOTAGE=ftz|nan|swap ... (anti-vacuous legs; must FAIL)
//!
//! Proves, under the RAII FP lock (FTZ=0, DAZ=0, RNE):
//!   * every f32/f64 op in F1's list — +, -, *, /, sqrt, explicit fma,
//!     eq/ne/lt/gt/le/ge, min, max, abs, floor, ceil, trunc, round —
//!     over >= 100,000 patterns EACH, bit-for-bit equal to the
//!     pure-integer softfloat.zig oracle (canonical NaN contract);
//!   * the vm.zig 0xFE11 MATH_EXT secondary switch on `a` for all 15
//!     sub-opcodes matches the oracle (canonF32/canonF64 boundary);
//!   * fpenv.guard() saves -> forces FTZ=0/DAZ=0/RNE -> restores.
//!
//! Sabotage modes (test harness corruptions; the gate asserts each one
//! prints "SABOTAGE ... landed" AND exits non-zero):
//!   ftz  — leave FTZ/DAZ ON in the host MXCSR during the run;
//!   nan  — skip NaN canonicalization on f32 add;
//!   swap — run f32 sub as ff.add.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");
const ff = @import("ffast.zig");
const sf = @import("softfloat.zig");
const fpenv = @import("fpenv.zig");
const vm = @import("vm.zig");

const PATTERNS: usize = 100_000;

var sab_ftz: bool = false;
var sab_nan: bool = false;
var sab_swap: bool = false;

fn initSabotage() void {
    const p = std.c.getenv("FP_NATIVE_SABOTAGE") orelse return;
    const got = std.mem.span(p);
    sab_ftz = std.mem.eql(u8, got, "ftz");
    sab_nan = std.mem.eql(u8, got, "nan");
    sab_swap = std.mem.eql(u8, got, "swap");
}

/// xorshift64* — deterministic, no allocation.
var rng_state: u64 = 0x9E37_79B9_7F4A_7C15;
fn nextU64() u64 {
    var x = rng_state;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_state = x;
    return x *% 0x2545_F491_4F6C_DD1D;
}

const corners32 = [_]u32{
    0x0000_0000, 0x8000_0000, // +0, -0
    0x0000_0001, 0x8000_0001, // min subnormal
    0x007F_FFFF, 0x807F_FFFF, // max subnormal
    0x0080_0000, 0x8080_0000, // min normal
    0x3F80_0000, 0xBF80_0000, // +-1
    0x3F80_0001, 0xBF80_0001,
    0x7F7F_FFFF, 0xFF7F_FFFF, // max finite
    0x7F80_0000, 0xFF80_0000, // +-inf
    0x7FC0_0000, 0xFFC0_0000, // quiet NaNs
    0x7F80_0001, 0xFF80_0001, // signaling NaN payloads
    0x7FFF_FFFF, 0xFFFF_FFFF, // all-ones payloads
    0x3F00_0000, 0xBF00_0000, // +-0.5
    0x3FC0_0000, 0xBFC0_0000, // +-1.5
    0x4020_0000, 0xC020_0000, // +-2.5
    0x3380_0000, 0xB380_0000, // +-2^-24 (rounding tie probes)
    0x4B00_0000, 0xCB00_0000, // +-2^23
};

const corners64 = [_]u64{
    0x0000_0000_0000_0000, 0x8000_0000_0000_0000,
    0x0000_0000_0000_0001, 0x8000_0000_0000_0001,
    0x000F_FFFF_FFFF_FFFF, 0x800F_FFFF_FFFF_FFFF,
    0x0010_0000_0000_0000, 0x8010_0000_0000_0000,
    0x3FF0_0000_0000_0000, 0xBFF0_0000_0000_0000,
    0x3FF0_0000_0000_0001, 0xBFF0_0000_0000_0001,
    0x7FEF_FFFF_FFFF_FFFF, 0xFFEF_FFFF_FFFF_FFFF,
    0x7FF0_0000_0000_0000, 0xFFF0_0000_0000_0000,
    0x7FF8_0000_0000_0000, 0xFFF8_0000_0000_0000,
    0x7FF0_0000_0000_0001, 0xFFF0_0000_0000_0001,
    0x7FFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF,
    0x3FE0_0000_0000_0000, 0xBFE0_0000_0000_0000, // +-0.5
    0x3FF8_0000_0000_0000, 0xBFF8_0000_0000_0000, // +-1.5
    0x4004_0000_0000_0000, 0xC004_0000_0000_0000, // +-2.5
    0x3CA0_0000_0000_0000, 0xBCA0_0000_0000_0000, // +-2^-53
    0x4330_0000_0000_0000, 0xC330_0000_0000_0000, // +-2^52
};

fn pat32(i: usize) u32 {
    const k = i & 15;
    if (k == 0) return corners32[nextU64() % corners32.len];
    if (k == 1) {
        // subnormal: exponent 0, nonzero mantissa
        return (@as(u32, @truncate(nextU64())) & 0x807F_FFFF) | 0x0000_0001;
    }
    if (k == 2) {
        // small normal near the subnormal boundary (FTZ/rounding probe)
        const e: u32 = 1 + @as(u32, @truncate(nextU64() % 8));
        return (@as(u32, @truncate(nextU64())) & 0x807F_FFFF) | (e << 23);
    }
    if (k == 3) {
        // finite with a moderate exponent so operators meet
        const e: u32 = 110 + @as(u32, @truncate(nextU64() % 36));
        const s: u32 = @as(u32, @truncate(nextU64())) & 0x8000_0000;
        return s | (e << 23) | (@as(u32, @truncate(nextU64())) & 0x7F_FFFF);
    }
    return @truncate(nextU64());
}

fn pat64(i: usize) u64 {
    const k = i & 15;
    if (k == 0) return corners64[nextU64() % corners64.len];
    if (k == 1) {
        return (@as(u64, nextU64()) & 0x800F_FFFF_FFFF_FFFF) | 0x0000_0000_0000_0001;
    }
    if (k == 2) {
        const e: u64 = 1 + (nextU64() % 8);
        return (@as(u64, nextU64()) & 0x800F_FFFF_FFFF_FFFF) | (e << 52);
    }
    if (k == 3) {
        const e: u64 = 1000 + (nextU64() % 48);
        const s: u64 = nextU64() & 0x8000_0000_0000_0000;
        return s | (e << 52) | (nextU64() & 0x000F_FFFF_FFFF_FFFF);
    }
    return nextU64();
}

fn eqBits32(got: u32, want: u32) bool {
    return got == want;
}
fn eqBits64(got: u64, want: u64) bool {
    return got == want;
}

const Counts = struct {
    ops: usize = 0,
    patterns: usize = 0,
    mismatches: usize = 0,
};

fn f32AddHw(a: u32, b: u32) u32 {
    if (sab_nan) return @bitCast(@as(f32, @bitCast(a)) + @as(f32, @bitCast(b)));
    return ff.add(a, b);
}
fn f32SubHw(a: u32, b: u32) u32 {
    if (sab_swap) return ff.add(a, b);
    return ff.sub(a, b);
}

fn runF32(cnt: *Counts) void {
    var i: usize = 0;
    while (i < PATTERNS) : (i += 1) {
        const a = pat32(i);
        const b = pat32(i * 7 + 3);
        const d = pat32(i * 13 + 5);
        inline for (.{
            .{ "add", ff.add(a, b), sf.add(a, b) },
            .{ "sub", ff.sub(a, b), sf.sub(a, b) },
            .{ "mul", ff.mul(a, b), sf.mul(a, b) },
            .{ "div", ff.div(a, b), sf.div(a, b) },
            .{ "sqrt", ff.sqrt(a), sf.sqrt(a) },
            .{ "fma", ff.fma(a, b, d), sf.fma(a, b, d) },
            .{ "min", @as(u32, @bitCast(ff.fmin(@bitCast(a), @bitCast(b)))), sf.fmin(a, b) },
            .{ "max", @as(u32, @bitCast(ff.fmax(@bitCast(a), @bitCast(b)))), sf.fmax(a, b) },
            .{ "abs", @as(u32, @bitCast(ff.fabs32(@bitCast(a)))), sf.fabs(a) },
            .{ "floor", @as(u32, @bitCast(ff.ffloor(@bitCast(a)))), sf.floor(a) },
            .{ "ceil", @as(u32, @bitCast(ff.fceil(@bitCast(a)))), sf.ceil(a) },
            .{ "trunc", @as(u32, @bitCast(ff.ftrunc(@bitCast(a)))), sf.trunc(a) },
            .{ "round", @as(u32, @bitCast(ff.fround(@bitCast(a)))), sf.round(a) },
        }) |row| {
            cnt.ops += 1;
            cnt.patterns += 1;
            if (!eqBits32(row[1], row[2])) cnt.mismatches += 1;
        }
        // sabotage-aware legs: the clean run exercises the production wrappers;
        // these two rows only differ when a sabotage mode is armed.
        cnt.ops += 1;
        cnt.patterns += 1;
        if (!eqBits32(f32AddHw(a, b), sf.add(a, b))) cnt.mismatches += 1;
        cnt.ops += 1;
        cnt.patterns += 1;
        if (!eqBits32(f32SubHw(a, b), sf.sub(a, b))) cnt.mismatches += 1;
        // comparisons (6 ops)
        const cmp = .{
            .{ ff.eq(a, b), sf.eq(a, b) },
            .{ ff.lt(a, b), sf.lt(a, b) },
            .{ ff.le(a, b), sf.le(a, b) },
            .{ ff.lt(b, a), sf.gt(a, b) },
            .{ ff.le(b, a), sf.ge(a, b) },
            .{ @as(bool, !ff.eq(a, b)), sf.ne(a, b) },
        };
        inline for (cmp) |row| {
            cnt.ops += 1;
            cnt.patterns += 1;
            if (row[0] != row[1]) cnt.mismatches += 1;
        }
    }
}

fn runF64(cnt: *Counts) void {
    var i: usize = 0;
    while (i < PATTERNS) : (i += 1) {
        const a = pat64(i);
        const b = pat64(i * 7 + 3);
        const d = pat64(i * 13 + 5);
        inline for (.{
            .{ "f64_add", ff.f64_add(a, b), sf.f64_add(a, b) },
            .{ "f64_sub", ff.f64_sub(a, b), sf.f64_sub(a, b) },
            .{ "f64_mul", ff.f64_mul(a, b), sf.f64_mul(a, b) },
            .{ "f64_div", ff.f64_div(a, b), sf.f64_div(a, b) },
            .{ "f64_sqrt", ff.f64_sqrt(a), sf.f64_sqrt(a) },
            .{ "f64_fma", ff.f64_fma(a, b, d), sf.f64_fma(a, b, d) },
            .{ "f64_min", ff.f64_fmin(a, b), sf.f64_fmin(a, b) },
            .{ "f64_max", ff.f64_fmax(a, b), sf.f64_fmax(a, b) },
            .{ "f64_abs", ff.f64_fabs(a), sf.f64_fabs(a) },
            .{ "f64_floor", ff.f64_floor(a), sf.f64_floor(a) },
            .{ "f64_ceil", ff.f64_ceil(a), sf.f64_ceil(a) },
            .{ "f64_trunc", ff.f64_trunc(a), sf.f64_trunc(a) },
            .{ "f64_round", ff.f64_round(a), sf.f64_round(a) },
        }) |row| {
            cnt.ops += 1;
            cnt.patterns += 1;
            if (!eqBits64(row[1], row[2])) cnt.mismatches += 1;
        }
        const cmp = .{
            .{ ff.f64_eq(a, b), sf.f64_eq(a, b) },
            .{ ff.f64_ne(a, b), sf.f64_ne(a, b) },
            .{ ff.f64_lt(a, b), sf.f64_lt(a, b) },
            .{ ff.f64_gt(a, b), sf.f64_gt(a, b) },
            .{ ff.f64_le(a, b), sf.f64_le(a, b) },
            .{ ff.f64_ge(a, b), sf.f64_ge(a, b) },
        };
        inline for (cmp) |row| {
            cnt.ops += 1;
            cnt.patterns += 1;
            if (row[0] != row[1]) cnt.mismatches += 1;
        }
    }
}

test "fp native: locked hardware equals softfloat.zig over 100,000 patterns per op" {
    initSabotage();
    const guard = fpenv.guard();
    defer guard.restore();
    if (sab_ftz) fpenv.testOnlySetFtz(true);
    if (fpenv.applicable()) {
        try std.testing.expect(fpenv.isLocked() or sab_ftz);
    }
    var cnt = Counts{};
    runF32(&cnt);
    runF64(&cnt);
    std.debug.print("FP_NATIVE fuzz patterns_per_op={d} comparisons={d} mismatches={d} ftz={any} nan={any} swap={any}\n", .{
        PATTERNS, cnt.ops * PATTERNS / @max(cnt.ops, 1) * 0 + cnt.patterns, cnt.mismatches, sab_ftz, sab_nan, sab_swap,
    });
    if (sab_ftz or sab_nan or sab_swap) {
        const mode = if (sab_ftz) "ftz" else if (sab_nan) "nan" else "swap";
        if (cnt.mismatches > 0) {
            std.debug.print("FP_NATIVE SABOTAGE {s} landed mismatches={d}\n", .{ mode, cnt.mismatches });
        } else {
            std.debug.print("FP_NATIVE SABOTAGE {s} DID NOT LAND mismatches=0\n", .{mode});
        }
        // The gate requires this run to FAIL: a landed corruption must be
        // caught by the differential (mismatches > 0 => expect fails).
        try std.testing.expectEqual(@as(usize, 0), cnt.mismatches);
        return;
    }
    std.debug.print("FP_NATIVE PASS patterns={d} mismatches=0\n", .{cnt.patterns});
    try std.testing.expectEqual(@as(usize, 0), cnt.mismatches);
}

fn vmMathExt(sub: i32, stack_cells: []const i32) [2]i32 {
    vm.resetVm();
    const st = vm.statePtr();
    for (stack_cells, 0..) |cell, k| st.stack[k] = cell;
    st.sp = @intCast(stack_cells.len);
    vm.dispatch(c.OP_MATH_EXT, sub, 0, 0, 0);
    if (st.sp == 0) return .{ 0, 0 };
    const top = st.stack[st.sp - 1];
    const below = if (st.sp >= 2) st.stack[st.sp - 2] else 0;
    return .{ top, below };
}

test "fp native: OP_MATH_EXT is 0xFE11 and all 15 sub-opcodes match the oracle" {
    try std.testing.expectEqual(@as(u16, 0xFE11), c.OP_MATH_EXT);
    try std.testing.expectEqual(@as(u16, 0xFE), c.OP_EXT);
    try std.testing.expectEqual(@as(i32, 14), c.MATH_EXT_LAST);
    const guard = fpenv.guard();
    defer guard.restore();
    var mismatches: usize = 0;
    var checks: usize = 0;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const a32 = pat32(i);
        const b32 = pat32(i * 7 + 3);
        // f32 binary: min(1), max(2)
        inline for (.{ .{ c.MATH_F32_MIN, sf.fmin(a32, b32) }, .{ c.MATH_F32_MAX, sf.fmax(a32, b32) } }) |row| {
            const got = vmMathExt(row[0], &.{ @bitCast(a32), @bitCast(b32) });
            checks += 1;
            if (@as(u32, @bitCast(got[0])) != c.canonF32(row[1])) mismatches += 1;
        }
        // f32 unary: abs(3), floor(4), ceil(5), trunc(6), round(7)
        inline for (.{
            .{ c.MATH_F32_ABS, sf.fabs(a32) },
            .{ c.MATH_F32_FLOOR, sf.floor(a32) },
            .{ c.MATH_F32_CEIL, sf.ceil(a32) },
            .{ c.MATH_F32_TRUNC, sf.trunc(a32) },
            .{ c.MATH_F32_ROUND, sf.round(a32) },
        }) |row| {
            const got = vmMathExt(row[0], &.{@bitCast(a32)});
            checks += 1;
            if (@as(u32, @bitCast(got[0])) != c.canonF32(row[1])) mismatches += 1;
        }
        const a64 = pat64(i);
        const b64 = pat64(i * 7 + 3);
        const d64 = pat64(i * 13 + 5);
        // f64 fma(0)
        {
            const got = vmMathExt(c.MATH_F64_FMA, &.{
                @bitCast(@as(u32, @truncate(a64))), @bitCast(@as(u32, @truncate(a64 >> 32))),
                @bitCast(@as(u32, @truncate(b64))), @bitCast(@as(u32, @truncate(b64 >> 32))),
                @bitCast(@as(u32, @truncate(d64))), @bitCast(@as(u32, @truncate(d64 >> 32))),
            });
            const got64: u64 = (@as(u64, @as(u32, @bitCast(got[0]))) << 32) | @as(u32, @bitCast(got[1]));
            checks += 1;
            if (got64 != c.canonF64(sf.f64_fma(a64, b64, d64))) mismatches += 1;
        }
        // f64 binary min(8), max(9)
        inline for (.{ .{ c.MATH_F64_MIN, sf.f64_fmin(a64, b64) }, .{ c.MATH_F64_MAX, sf.f64_fmax(a64, b64) } }) |row| {
            const got = vmMathExt(row[0], &.{
                @bitCast(@as(u32, @truncate(a64))), @bitCast(@as(u32, @truncate(a64 >> 32))),
                @bitCast(@as(u32, @truncate(b64))), @bitCast(@as(u32, @truncate(b64 >> 32))),
            });
            const got64: u64 = (@as(u64, @as(u32, @bitCast(got[0]))) << 32) | @as(u32, @bitCast(got[1]));
            checks += 1;
            if (got64 != c.canonF64(row[1])) mismatches += 1;
        }
        // f64 unary abs(10), floor(11), ceil(12), trunc(13), round(14)
        inline for (.{
            .{ c.MATH_F64_ABS, sf.f64_fabs(a64) },
            .{ c.MATH_F64_FLOOR, sf.f64_floor(a64) },
            .{ c.MATH_F64_CEIL, sf.f64_ceil(a64) },
            .{ c.MATH_F64_TRUNC, sf.f64_trunc(a64) },
            .{ c.MATH_F64_ROUND, sf.f64_round(a64) },
        }) |row| {
            const got = vmMathExt(row[0], &.{
                @bitCast(@as(u32, @truncate(a64))), @bitCast(@as(u32, @truncate(a64 >> 32))),
            });
            const got64: u64 = (@as(u64, @as(u32, @bitCast(got[0]))) << 32) | @as(u32, @bitCast(got[1]));
            checks += 1;
            if (got64 != c.canonF64(row[1])) mismatches += 1;
        }
    }
    std.debug.print("FP_NATIVE MATH_EXT subops=15 checks={d} mismatches={d}\n", .{ checks, mismatches });
    try std.testing.expectEqual(@as(usize, 0), mismatches);
}

test "fp native: fpenv guard forces FTZ=0 DAZ=0 RNE and restores the host value" {
    if (!fpenv.applicable()) {
        std.debug.print("FP_NATIVE fpenv: not applicable on this target (wasm has no control register)\n", .{});
        return;
    }
    const old = fpenv.bits();
    const mask: u32 = if (builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .aarch64_be)
        fpenv.ARM_MASK
    else
        fpenv.MASK_BOTH | fpenv.ROUND_MASK;
    const bad = old | mask; // FTZ/DAZ + non-RNE rounding deliberately set
    fpenv.testOnlyWrite(bad);
    defer fpenv.testOnlyWrite(old);
    {
        const g = fpenv.guard();
        const inside = fpenv.bits();
        try std.testing.expectEqual(@as(u32, 0), inside & mask);
        try std.testing.expect(fpenv.isLocked());
        std.debug.print("FP_NATIVE fpenv inside=0x{X} mask=0x{X} locked=1\n", .{ inside, mask });
        g.restore();
    }
    const after = fpenv.bits();
    try std.testing.expectEqual(bad, after);
    std.debug.print("FP_NATIVE fpenv restored=0x{X} (host value put back)\n", .{after});
}

test "fp native: ffast closes at the canonical NaN boundary for both widths" {
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), c.canonF32(0xFFC0_DEAD));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), c.canonF64(0xFFF8_0000_0000_DEAD));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), ff.f64_add(0x7FF0_0000_0000_0001, 0x7FF0_0000_0000_0000));
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), ff.add(0x7F80_0001, 0x3F80_0000));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), ff.f64_fabs(0xFFF8_0000_0000_0001));
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), @as(u32, @bitCast(ff.fabs32(@bitCast(@as(u32, 0xFFC0_0001))))));
}
