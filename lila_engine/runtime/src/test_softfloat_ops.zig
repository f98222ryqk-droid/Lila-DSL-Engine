//! F1 — differential oracle test for softfloat.zig.
//!
//! Compares the pure-integer oracle against the host hardware f32/f64
//! operations (@setFloatMode(.strict)) over a corner lattice plus a
//! deterministic 200,000-pattern sweep per operation. Hardware NaN payloads
//! are canonicalized the same way the engine contract canonicalizes them.
//!
//!   ~/.local/zig/zig test src/test_softfloat_ops.zig -O ReleaseFast

const std = @import("std");
const sf = @import("softfloat.zig");
const ff = @import("ffast.zig");

const N32: u32 = sf.NAN_F32;
const N64: u64 = sf.NAN_F64;

fn f32of(b: u32) f32 {
    return @bitCast(b);
}
fn u32of(x: f32) u32 {
    return @bitCast(x);
}
fn f64of(b: u64) f64 {
    return @bitCast(b);
}
fn u64of(x: f64) u64 {
    return @bitCast(x);
}

fn hc32(x: f32) u32 {
    if (x != x) return N32;
    return @bitCast(x);
}
fn hc64(x: f64) u64 {
    if (x != x) return N64;
    return @bitCast(x);
}

fn hwAdd32(a: u32, b: u32) u32 {
    @setFloatMode(.strict);
    return hc32(f32of(a) + f32of(b));
}
fn hwSub32(a: u32, b: u32) u32 {
    @setFloatMode(.strict);
    return hc32(f32of(a) - f32of(b));
}
fn hwMul32(a: u32, b: u32) u32 {
    @setFloatMode(.strict);
    return hc32(f32of(a) * f32of(b));
}
fn hwDiv32(a: u32, b: u32) u32 {
    @setFloatMode(.strict);
    return hc32(f32of(a) / f32of(b));
}
fn hwSqrt32(a: u32) u32 {
    @setFloatMode(.strict);
    return hc32(@sqrt(f32of(a)));
}
fn hwFma32(a: u32, b: u32, c: u32) u32 {
    // F1: the ONLY @mulAdd lives in ffast.fma; this leg validates the same leaf.
    return ff.fma(a, b, c);
}
fn hwAbs32(a: u32) u32 {
    @setFloatMode(.strict);
    if (f32of(a) != f32of(a)) return N32;
    return a & 0x7FFFFFFF;
}
fn hwFloor32(a: u32) u32 {
    @setFloatMode(.strict);
    return hc32(@floor(f32of(a)));
}
fn hwCeil32(a: u32) u32 {
    @setFloatMode(.strict);
    return hc32(@ceil(f32of(a)));
}
fn hwTrunc32(a: u32) u32 {
    @setFloatMode(.strict);
    return hc32(@trunc(f32of(a)));
}
fn hwRound32(a: u32) u32 {
    @setFloatMode(.strict);
    return hc32(@round(f32of(a)));
}

fn hwAdd64(a: u64, b: u64) u64 {
    @setFloatMode(.strict);
    return hc64(f64of(a) + f64of(b));
}
fn hwSub64(a: u64, b: u64) u64 {
    @setFloatMode(.strict);
    return hc64(f64of(a) - f64of(b));
}
fn hwMul64(a: u64, b: u64) u64 {
    @setFloatMode(.strict);
    return hc64(f64of(a) * f64of(b));
}
fn hwDiv64(a: u64, b: u64) u64 {
    @setFloatMode(.strict);
    return hc64(f64of(a) / f64of(b));
}
fn hwSqrt64(a: u64) u64 {
    @setFloatMode(.strict);
    return hc64(@sqrt(f64of(a)));
}
fn hwFma64(a: u64, b: u64, c: u64) u64 {
    // F1: the ONLY @mulAdd lives in ffast.fma; this leg validates the same leaf.
    return ff.f64_fma(a, b, c);
}
fn hwAbs64(a: u64) u64 {
    @setFloatMode(.strict);
    if (f64of(a) != f64of(a)) return N64;
    return a & 0x7FFFFFFFFFFFFFFF;
}
fn hwFloor64(a: u64) u64 {
    @setFloatMode(.strict);
    return hc64(@floor(f64of(a)));
}
fn hwCeil64(a: u64) u64 {
    @setFloatMode(.strict);
    return hc64(@ceil(f64of(a)));
}
fn hwTrunc64(a: u64) u64 {
    @setFloatMode(.strict);
    return hc64(@trunc(f64of(a)));
}
fn hwRound64(a: u64) u64 {
    @setFloatMode(.strict);
    return hc64(@round(f64of(a)));
}

const Rng = struct {
    s: u64,
    fn next(self: *Rng) u64 {
        var x = self.s;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.s = x;
        return x *% 0x2545F4914F6CDD1D;
    }
};

// Simulate the two f32/f64 engines with the oracle's min/max contract, used
// only to check the oracle's own branch law on corners.
fn refMin32(a: u32, b: u32) u32 {
    const an = (a & 0x7F800000) == 0x7F800000 and (a & 0x7FFFFF) != 0;
    const bn = (b & 0x7F800000) == 0x7F800000 and (b & 0x7FFFFF) != 0;
    if (an and bn) return N32;
    if (bn) return a;
    if (an) return b;
    const fa = f32of(a);
    const fb = f32of(b);
    return if (fa < fb) a else b;
}
fn refMax32(a: u32, b: u32) u32 {
    const an = (a & 0x7F800000) == 0x7F800000 and (a & 0x7FFFFF) != 0;
    const bn = (b & 0x7F800000) == 0x7F800000 and (b & 0x7FFFFF) != 0;
    if (an and bn) return N32;
    if (bn) return a;
    if (an) return b;
    const fa = f32of(a);
    const fb = f32of(b);
    return if (fa > fb) a else b;
}
fn refMin64(a: u64, b: u64) u64 {
    const an = (a & 0x7FF0000000000000) == 0x7FF0000000000000 and (a & 0xFFFFFFFFFFFFF) != 0;
    const bn = (b & 0x7FF0000000000000) == 0x7FF0000000000000 and (b & 0xFFFFFFFFFFFFF) != 0;
    if (an and bn) return N64;
    if (bn) return a;
    if (an) return b;
    const fa = f64of(a);
    const fb = f64of(b);
    return if (fa < fb) a else b;
}
fn refMax64(a: u64, b: u64) u64 {
    const an = (a & 0x7FF0000000000000) == 0x7FF0000000000000 and (a & 0xFFFFFFFFFFFFF) != 0;
    const bn = (b & 0x7FF0000000000000) == 0x7FF0000000000000 and (b & 0xFFFFFFFFFFFFF) != 0;
    if (an and bn) return N64;
    if (bn) return a;
    if (an) return b;
    const fa = f64of(a);
    const fb = f64of(b);
    return if (fa > fb) a else b;
}

const EXP32 = [_]u32{ 0, 1, 2, 3, 10, 30, 60, 100, 126, 127, 128, 150, 200, 250, 253, 254, 255 };
const EXP64 = [_]u32{ 0, 1, 2, 3, 10, 30, 100, 300, 600, 1022, 1023, 1024, 1100, 1500, 2000, 2045, 2046, 2047 };

fn gen32(r: *Rng, i: usize) u32 {
    const x = r.next();
    if ((i & 1) == 0) return @truncate(x);
    const e = EXP32[@intCast(x % EXP32.len)];
    const frac: u32 = @truncate((x >> 32) & 0x7FFFFF);
    const sign: u32 = @truncate((x >> 56) & 1);
    return (sign << 31) | (e << 23) | frac;
}

fn gen64(r: *Rng, i: usize) u64 {
    const x = r.next();
    if ((i & 1) == 0) return x;
    const e = EXP64[@intCast(x % EXP64.len)];
    const frac: u64 = (x >> 11) & 0xFFFFFFFFFFFFF;
    const sign: u64 = (x >> 63) & 1;
    return (sign << 63) | (@as(u64, e) << 52) | frac;
}

const Corners = struct {
    c32: []const u32,
    c64: []const u64,
};

const C32 = [_]u32{
    0x00000000, 0x80000000, 0x00000001, 0x80000001, 0x00000002, 0x007FFFFF,
    0x807FFFFF, 0x00800000, 0x80800000, 0x3F800000, 0xBF800000, 0x3F000000,
    0xBF000000, 0x3FC00000, 0x40200000, 0xC0200000, 0x40400000, 0xC0400000,
    0x3F7FFFFF, 0x3F800001, 0x4B000000, 0x4B7FFFFF, 0x7F7FFFFF, 0xFF7FFFFF,
    0x7F800000, 0xFF800000, 0x7FC00000, 0xFFC00000, 0x7F800001, 0x7FC01234,
    0xFFC01234, 0xFFFFFFFF, 0x7FFFFFFF,
};
const C64 = [_]u64{
    0x0000000000000000, 0x8000000000000000, 0x0000000000000001, 0x8000000000000001,
    0x0000000000000002, 0x000FFFFFFFFFFFFF, 0x800FFFFFFFFFFFFF, 0x0010000000000000,
    0x8010000000000000, 0x3FF0000000000000, 0xBFF0000000000000, 0x3FE0000000000000,
    0xBFE0000000000000, 0x3FF8000000000000, 0x4004000000000000, 0xC004000000000000,
    0x4008000000000000, 0xC008000000000000, 0x3FEFFFFFFFFFFFFF, 0x3FF0000000000001,
    0x4330000000000000, 0x433FFFFFFFFFFFFF, 0x7FEFFFFFFFFFFFFF, 0xFFEFFFFFFFFFFFFF,
    0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000000, 0xFFF8000000000000,
    0x7FF0000000000001, 0x7FF8000000001234, 0xFFF8000000001234, 0xFFFFFFFFFFFFFFFF,
    0x7FFFFFFFFFFFFFFF,
};

test "softfloat oracle vs hardware: 100% bit-identical over the sweep" {
    var r = Rng{ .s = 0x9E3779B97F4A7C15 };
    var checked: [32]u64 = [_]u64{0} ** 32;
    var f64_minmax: u64 = 0;
    var fails: u32 = 0;
    var first_fail: [256]u8 = undefined;
    var first_len: usize = 0;

    const fail = struct {
        fn note(buf: *[256]u8, len: *usize, comptime fmt: []const u8, args: anytype, nfails: *u32) void {
            nfails.* += 1;
            if (len.* == 0) {
                const s = std.fmt.bufPrint(buf, fmt, args) catch "";
                len.* = s.len;
            }
        }
    }.note;

    // ---- f32 binary ops ----
    for (0..200_000) |i| {
        const a = gen32(&r, i);
        const b = gen32(&r, i * 3 + 1);
        checked[0] += 1;
        if (sf.add(a, b) != hwAdd32(a, b)) fail(&first_fail, &first_len, "add32 {x:0>8} {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, b, sf.add(a, b), hwAdd32(a, b) }, &fails);
        checked[1] += 1;
        if (sf.sub(a, b) != hwSub32(a, b)) fail(&first_fail, &first_len, "sub32 {x:0>8} {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, b, sf.sub(a, b), hwSub32(a, b) }, &fails);
        checked[2] += 1;
        if (sf.mul(a, b) != hwMul32(a, b)) fail(&first_fail, &first_len, "mul32 {x:0>8} {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, b, sf.mul(a, b), hwMul32(a, b) }, &fails);
        checked[3] += 1;
        if (sf.div(a, b) != hwDiv32(a, b)) fail(&first_fail, &first_len, "div32 {x:0>8} {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, b, sf.div(a, b), hwDiv32(a, b) }, &fails);
        const fa = f32of(a);
        const fb = f32of(b);
        checked[4] += 1; if (sf.eq(a, b) != (fa == fb)) fail(&first_fail, &first_len, "eq32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
        checked[5] += 1; if (sf.ne(a, b) != (fa != fb)) fail(&first_fail, &first_len, "ne32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
        checked[6] += 1; if (sf.lt(a, b) != (fa < fb)) fail(&first_fail, &first_len, "lt32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
        checked[7] += 1; if (sf.gt(a, b) != (fa > fb)) fail(&first_fail, &first_len, "gt32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
        checked[8] += 1; if (sf.le(a, b) != (fa <= fb)) fail(&first_fail, &first_len, "le32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
        checked[9] += 1; if (sf.ge(a, b) != (fa >= fb)) fail(&first_fail, &first_len, "ge32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
        checked[10] += 1; if (sf.fmin(a, b) != refMin32(a, b)) fail(&first_fail, &first_len, "fmin32 {x:0>8} {x:0>8}: sf={x:0>8} ref={x:0>8}", .{ a, b, sf.fmin(a, b), refMin32(a, b) }, &fails);
        checked[11] += 1; if (sf.fmax(a, b) != refMax32(a, b)) fail(&first_fail, &first_len, "fmax32 {x:0>8} {x:0>8}: sf={x:0>8} ref={x:0>8}", .{ a, b, sf.fmax(a, b), refMax32(a, b) }, &fails);
        // fma: third operand from the same stream
        const c = gen32(&r, i * 5 + 2);
        checked[12] += 1;
        if (sf.fma(a, b, c) != hwFma32(a, b, c)) fail(&first_fail, &first_len, "fma32 {x:0>8} {x:0>8} {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, b, c, sf.fma(a, b, c), hwFma32(a, b, c) }, &fails);
    }

    // ---- f32 unary ops ----
    for (0..200_000) |i| {
        const a = gen32(&r, i * 7 + 3);
        checked[13] += 1; if (sf.sqrt(a) != hwSqrt32(a)) fail(&first_fail, &first_len, "sqrt32 {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, sf.sqrt(a), hwSqrt32(a) }, &fails);
        checked[14] += 1; if (sf.fabs(a) != hwAbs32(a)) fail(&first_fail, &first_len, "abs32 {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, sf.fabs(a), hwAbs32(a) }, &fails);
        checked[15] += 1; if (sf.floor(a) != hwFloor32(a)) fail(&first_fail, &first_len, "floor32 {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, sf.floor(a), hwFloor32(a) }, &fails);
        checked[16] += 1; if (sf.ceil(a) != hwCeil32(a)) fail(&first_fail, &first_len, "ceil32 {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, sf.ceil(a), hwCeil32(a) }, &fails);
        checked[17] += 1; if (sf.trunc(a) != hwTrunc32(a)) fail(&first_fail, &first_len, "trunc32 {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, sf.trunc(a), hwTrunc32(a) }, &fails);
        checked[18] += 1; if (sf.round(a) != hwRound32(a)) fail(&first_fail, &first_len, "round32 {x:0>8}: sf={x:0>8} hw={x:0>8}", .{ a, sf.round(a), hwRound32(a) }, &fails);
    }

    // ---- f64 binary ops ----
    for (0..200_000) |i| {
        const a = gen64(&r, i * 11 + 5);
        const b = gen64(&r, i * 13 + 7);
        checked[19] += 1;
        if (sf.f64_add(a, b) != hwAdd64(a, b)) fail(&first_fail, &first_len, "add64 {x:0>16} {x:0>16}: sf={x:0>16} hw={x:0>16}", .{ a, b, sf.f64_add(a, b), hwAdd64(a, b) }, &fails);
        checked[20] += 1;
        if (sf.f64_sub(a, b) != hwSub64(a, b)) fail(&first_fail, &first_len, "sub64 {x:0>16} {x:0>16}: sf={x:0>16} hw={x:0>16}", .{ a, b, sf.f64_sub(a, b), hwSub64(a, b) }, &fails);
        checked[21] += 1;
        if (sf.f64_mul(a, b) != hwMul64(a, b)) fail(&first_fail, &first_len, "mul64 {x:0>16} {x:0>16}: sf={x:0>16} hw={x:0>16}", .{ a, b, sf.f64_mul(a, b), hwMul64(a, b) }, &fails);
        checked[22] += 1;
        if (sf.f64_div(a, b) != hwDiv64(a, b)) fail(&first_fail, &first_len, "div64 {x:0>16} {x:0>16}: sf={x:0>16} hw={x:0>16}", .{ a, b, sf.f64_div(a, b), hwDiv64(a, b) }, &fails);
        const fa = f64of(a);
        const fb = f64of(b);
        checked[23] += 1; if (sf.f64_eq(a, b) != (fa == fb)) fail(&first_fail, &first_len, "eq64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
        checked[24] += 1; if (sf.f64_ne(a, b) != (fa != fb)) fail(&first_fail, &first_len, "ne64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
        checked[25] += 1; if (sf.f64_lt(a, b) != (fa < fb)) fail(&first_fail, &first_len, "lt64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
        checked[26] += 1; if (sf.f64_gt(a, b) != (fa > fb)) fail(&first_fail, &first_len, "gt64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
        checked[27] += 1; if (sf.f64_le(a, b) != (fa <= fb)) fail(&first_fail, &first_len, "le64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
        checked[28] += 1; if (sf.f64_ge(a, b) != (fa >= fb)) fail(&first_fail, &first_len, "ge64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
        f64_minmax += 1; if (sf.f64_fmin(a, b) != refMin64(a, b)) fail(&first_fail, &first_len, "fmin64 {x:0>16} {x:0>16}: sf={x:0>16} ref={x:0>16}", .{ a, b, sf.f64_fmin(a, b), refMin64(a, b) }, &fails);
        f64_minmax += 1; if (sf.f64_fmax(a, b) != refMax64(a, b)) fail(&first_fail, &first_len, "fmax64 {x:0>16} {x:0>16}: sf={x:0>16} ref={x:0>16}", .{ a, b, sf.f64_fmax(a, b), refMax64(a, b) }, &fails);
        const c = gen64(&r, i * 17 + 9);
        checked[29] += 1;
        if (sf.f64_fma(a, b, c) != hwFma64(a, b, c)) fail(&first_fail, &first_len, "fma64 {x:0>16} {x:0>16} {x:0>16}: sf={x:0>16} hw={x:0>16}", .{ a, b, c, sf.f64_fma(a, b, c), hwFma64(a, b, c) }, &fails);
    }

    // ---- f64 unary ops ----
    for (0..200_000) |i| {
        const a = gen64(&r, i * 19 + 11);
        checked[30] += 1;
        if (sf.f64_sqrt(a) != hwSqrt64(a)) fail(&first_fail, &first_len, "sqrt64 {x:0>16}: sf={x:0>16} hw={x:0>16}", .{ a, sf.f64_sqrt(a), hwSqrt64(a) }, &fails);
        parity64(&checked, a, &first_fail, &first_len, &fails);
    }

    // ---- corners: every pair + unary + triples of the corner lattice ----
    for (C32) |a| {
        checked[13] += 1; if (sf.sqrt(a) != hwSqrt32(a)) fail(&first_fail, &first_len, "corner sqrt32 {x:0>8}", .{a}, &fails);
        checked[14] += 1; if (sf.fabs(a) != hwAbs32(a)) fail(&first_fail, &first_len, "corner abs32 {x:0>8}", .{a}, &fails);
        checked[15] += 1; if (sf.floor(a) != hwFloor32(a)) fail(&first_fail, &first_len, "corner floor32 {x:0>8}", .{a}, &fails);
        checked[16] += 1; if (sf.ceil(a) != hwCeil32(a)) fail(&first_fail, &first_len, "corner ceil32 {x:0>8}", .{a}, &fails);
        checked[17] += 1; if (sf.trunc(a) != hwTrunc32(a)) fail(&first_fail, &first_len, "corner trunc32 {x:0>8}", .{a}, &fails);
        checked[18] += 1; if (sf.round(a) != hwRound32(a)) fail(&first_fail, &first_len, "corner round32 {x:0>8}", .{a}, &fails);
        for (C32) |b| {
            checked[0] += 1; if (sf.add(a, b) != hwAdd32(a, b)) fail(&first_fail, &first_len, "corner add32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
            checked[1] += 1; if (sf.sub(a, b) != hwSub32(a, b)) fail(&first_fail, &first_len, "corner sub32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
            checked[2] += 1; if (sf.mul(a, b) != hwMul32(a, b)) fail(&first_fail, &first_len, "corner mul32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
            checked[3] += 1; if (sf.div(a, b) != hwDiv32(a, b)) fail(&first_fail, &first_len, "corner div32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
            checked[10] += 1; if (sf.fmin(a, b) != refMin32(a, b)) fail(&first_fail, &first_len, "corner fmin32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
            checked[11] += 1; if (sf.fmax(a, b) != refMax32(a, b)) fail(&first_fail, &first_len, "corner fmax32 {x:0>8} {x:0>8}", .{ a, b }, &fails);
            for (C32) |c| {
                checked[12] += 1;
                if (sf.fma(a, b, c) != hwFma32(a, b, c)) fail(&first_fail, &first_len, "corner fma32 {x:0>8} {x:0>8} {x:0>8}", .{ a, b, c }, &fails);
            }
        }
    }
    for (C64) |a| {
        checked[30] += 1; if (sf.f64_sqrt(a) != hwSqrt64(a)) fail(&first_fail, &first_len, "corner sqrt64 {x:0>16}", .{a}, &fails);
        parity64(&checked, a, &first_fail, &first_len, &fails);
        for (C64) |b| {
            checked[19] += 1; if (sf.f64_add(a, b) != hwAdd64(a, b)) fail(&first_fail, &first_len, "corner add64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
            checked[20] += 1; if (sf.f64_sub(a, b) != hwSub64(a, b)) fail(&first_fail, &first_len, "corner sub64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
            checked[21] += 1; if (sf.f64_mul(a, b) != hwMul64(a, b)) fail(&first_fail, &first_len, "corner mul64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
            checked[22] += 1; if (sf.f64_div(a, b) != hwDiv64(a, b)) fail(&first_fail, &first_len, "corner div64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
            checked[31] += 1; if (sf.f64_fmin(a, b) != refMin64(a, b)) fail(&first_fail, &first_len, "corner fmin64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
            checked[31] += 1; if (sf.f64_fmax(a, b) != refMax64(a, b)) fail(&first_fail, &first_len, "corner fmax64 {x:0>16} {x:0>16}", .{ a, b }, &fails);
        }
    }
    // f64 FMA corners (a subset of triples to stay fast)
    for (C64) |a| {
        for (C64) |b| {
            for (C64) |c| {
                checked[29] += 1;
                if (sf.f64_fma(a, b, c) != hwFma64(a, b, c)) fail(&first_fail, &first_len, "corner fma64 {x:0>16} {x:0>16} {x:0>16}", .{ a, b, c }, &fails);
            }
        }
    }

    std.debug.print(
        "softfloat oracle vs hardware: add32={d} sub32={d} mul32={d} div32={d} cmp32={d} minmax32={d} fma32={d} unary32={d} | add64={d} sub64={d} mul64={d} div64={d} cmp64={d} minmax64={d} fma64={d} sqrt64={d} unary64={d} | mismatches={d}\n",
        .{ checked[0], checked[1], checked[2], checked[3], checked[4] + checked[5] + checked[6] + checked[7] + checked[8] + checked[9], checked[10] + checked[11], checked[12], checked[13] + checked[14] + checked[15] + checked[16] + checked[17] + checked[18], checked[19], checked[20], checked[21], checked[22], checked[23] + checked[24] + checked[25] + checked[26] + checked[27] + checked[28], f64_minmax, checked[29], checked[30], checked[31], fails },
    );
    if (fails != 0) {
        std.debug.print("FIRST MISMATCH: {s}\n", .{first_fail[0..first_len]});
    }
    try std.testing.expectEqual(@as(u32, 0), fails);
}

fn parity64(checked: *[32]u64, a: u64, first_fail: *[256]u8, first_len: *usize, fails: *u32) void {
    const note = struct {
        fn f(buf: *[256]u8, len: *usize, comptime fmt: []const u8, args: anytype, nf: *u32) void {
            nf.* += 1;
            if (len.* == 0) {
                const s = std.fmt.bufPrint(buf, fmt, args) catch "";
                len.* = s.len;
            }
        }
    }.f;
    checked[31] += 1; if (sf.f64_fabs(a) != hwAbs64(a)) note(first_fail, first_len, "abs64 {x:0>16}", .{a}, fails);
    checked[31] += 1; if (sf.f64_floor(a) != hwFloor64(a)) note(first_fail, first_len, "floor64 {x:0>16}", .{a}, fails);
    checked[31] += 1; if (sf.f64_ceil(a) != hwCeil64(a)) note(first_fail, first_len, "ceil64 {x:0>16}", .{a}, fails);
    checked[31] += 1; if (sf.f64_trunc(a) != hwTrunc64(a)) note(first_fail, first_len, "trunc64 {x:0>16}", .{a}, fails);
    checked[31] += 1; if (sf.f64_round(a) != hwRound64(a)) note(first_fail, first_len, "round64 {x:0>16}", .{a}, fails);
    const fa = f64of(a);
    checked[23] += 1; if (sf.f64_eq(a, a) != (fa == fa)) note(first_fail, first_len, "eq64 self {x:0>16}", .{a}, fails);
    checked[24] += 1; if (sf.f64_ne(a, a) != (fa != fa)) note(first_fail, first_len, "ne64 self {x:0>16}", .{a}, fails);
    checked[25] += 1; if (sf.f64_lt(a, a) != (fa < fa)) note(first_fail, first_len, "lt64 self {x:0>16}", .{a}, fails);
    checked[26] += 1; if (sf.f64_gt(a, a) != (fa > fa)) note(first_fail, first_len, "gt64 self {x:0>16}", .{a}, fails);
    checked[27] += 1; if (sf.f64_le(a, a) != (fa <= fa)) note(first_fail, first_len, "le64 self {x:0>16}", .{a}, fails);
    checked[28] += 1; if (sf.f64_ge(a, a) != (fa >= fa)) note(first_fail, first_len, "ge64 self {x:0>16}", .{a}, fails);
}
