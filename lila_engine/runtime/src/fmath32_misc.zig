//! F2b — native f32 hypot/cbrt/fmod kernels using DF f32 arithmetic and
//! exact integer bit work. No binary64 value is used.

const df = @import("fmath32_df.zig");
const DF = df.DF;

const NAN32: u32 = 0x7FC0_0000;
const SIGN: u32 = 0x8000_0000;
const ABS: u32 = 0x7FFF_FFFF;
const EXP_MASK: u32 = 0x7F80_0000;
const FRAC_MASK: u32 = 0x007F_FFFF;

const ONE_THIRD: DF = .{ .hi = @bitCast(@as(u32, 0x3EAAAAAB)), .lo = @bitCast(@as(u32, 0xB22AAAAB)) };

inline fn isNanBits(b: u32) bool {
    return (b & EXP_MASK) == EXP_MASK and (b & FRAC_MASK) != 0;
}
inline fn isInfBits(b: u32) bool {
    return (b & ABS) == EXP_MASK;
}
inline fn isZeroBits(b: u32) bool {
    return (b & ABS) == 0;
}
inline fn canon(x: f32) u32 {
    if (x != x) return NAN32;
    return @bitCast(x);
}

pub fn hypotF32(xb: u32, yb: u32) u32 {
    if (isNanBits(xb) or isNanBits(yb)) {
        if (isInfBits(xb) or isInfBits(yb)) return 0x7F80_0000;
        return NAN32;
    }
    if (isInfBits(xb) or isInfBits(yb)) return 0x7F80_0000;
    const ax = xb & ABS;
    const ay = yb & ABS;
    if (isZeroBits(ax) and isZeroBits(ay)) return 0;
    const a_bits = if (ax >= ay) ax else ay;
    const b_bits = if (ax >= ay) ay else ax;
    const top: i32 = 31 - @as(i32, @intCast(@clz(a_bits)));
    const exp_field: u32 = (a_bits >> 23) & 0xFF;
    const ea: i32 = if (exp_field == 0) top - 149 else @as(i32, @intCast(exp_field)) - 127;
    const a: f32 = @bitCast(a_bits);
    const b: f32 = @bitCast(b_bits);
    const as = df.scalePow2(a, -ea);
    const bs = df.scalePow2(b, -ea);
    const s = df.add(df.sqr(df.of(as)), df.sqr(df.of(bs)));
    const r = df.sqrt(s);
    return df.scaleRound(r, ea);
}

const Norm = struct { m: u64, e: i32 };

inline fn normBits(ax: u32) Norm {
    const exp: u32 = (ax >> 23) & 0xFF;
    const frac: u32 = ax & FRAC_MASK;
    if (exp == 0) {
        const lz: u32 = @clz(frac);
        const sh: u5 = @intCast(lz - 8);
        return .{ .m = @as(u64, frac) << sh, .e = -149 - @as(i32, @intCast(sh)) };
    }
    return .{ .m = (@as(u64, 1) << 23) | frac, .e = @as(i32, @intCast(exp)) - 150 };
}

pub fn cbrtF32(a: u32) u32 {
    if (isNanBits(a)) return NAN32;
    if (isZeroBits(a)) return a;
    if (isInfBits(a)) return a;
    const sign = a & SIGN;
    const nb = normBits(a & ABS);
    const e3 = nb.e + 23; // x = (m * 2^-23) * 2^e3, d in [1,2)
    const q = @divFloor(e3, 3);
    const rem: u32 = @intCast(e3 - 3 * q); // 0,1,2
    const zbits: u32 = ((@as(u32, @intCast(127 + @as(i32, @intCast(rem)))) << 23) |
        (@as(u32, @intCast(nb.m)) & FRAC_MASK));
    const z: f32 = @bitCast(zbits);
    var r = df.of(1.0);
    var it: usize = 0;
    while (it < 8) : (it += 1) {
        const r2 = df.sqr(r);
        const qv = df.div(df.of(z), r2);
        r = df.mul(df.add(df.mulF(r, 2.0), qv), ONE_THIRD);
    }
    const out = df.scaleRound(r, q);
    return sign | (out & ABS);
}

pub fn fmodF32(xb: u32, yb: u32) u32 {
    if (isNanBits(xb) or isNanBits(yb)) return NAN32;
    if (isInfBits(xb)) return NAN32;
    if (isZeroBits(yb)) return NAN32;
    if (isZeroBits(xb)) return xb;
    if (isInfBits(yb)) return xb;
    const sx = xb & SIGN;
    const ax = xb & ABS;
    const ay = yb & ABS;
    if (ax < ay) return xb;
    if (ax == ay) return sx;
    const nx = normBits(ax);
    const ny = normBits(ay);
    var rem: u64 = 0;
    var i: i32 = 0;
    while (i < 24) : (i += 1) {
        const sh: u5 = @intCast(23 - i);
        const bit = (nx.m >> sh) & 1;
        rem = (rem << 1) | bit;
        if (rem >= ny.m) rem -= ny.m;
    }
    var dx: i32 = nx.e - ny.e;
    while (dx > 0) : (dx -= 1) {
        rem <<= 1;
        if (rem >= ny.m) rem -= ny.m;
    }
    if (rem == 0) return sx;
    const bl: i32 = 64 - @as(i32, @intCast(@clz(rem)));
    const be: i32 = ny.e + bl + 126;
    if (be >= 1) {
        const mant: u32 = @intCast((rem << @intCast(24 - bl)) & FRAC_MASK);
        return sx | (@as(u32, @intCast(be)) << 23) | mant;
    }
    const sh2: i32 = ny.e + 149;
    var k: u64 = 0;
    if (sh2 >= 0) {
        k = rem << @intCast(sh2);
    } else {
        k = rem >> @intCast(-sh2);
    }
    if (k == 0) return sx;
    return sx | @as(u32, @intCast(k));
}
