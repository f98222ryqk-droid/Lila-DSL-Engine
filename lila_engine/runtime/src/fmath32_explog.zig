//! F2b — native f32 exp/exp2/log/log2/pow and hyperbolic kernels using
//! double-float f32 arithmetic (~48 bits). No binary64 value is used.

const df = @import("fmath32_df.zig");
const DF = df.DF;

const NAN32: u32 = 0x7FC0_0000;
const SIGN: u32 = 0x8000_0000;
const ABS_MASK: u32 = 0x7FFF_FFFF;
const EXP_MASK: u32 = 0x7F80_0000;
const FRAC_MASK: u32 = 0x007F_FFFF;
const INF_BITS: u32 = 0x7F80_0000;

const LN2: DF = .{ .hi = @bitCast(@as(u32, 0x3F317218)), .lo = @bitCast(@as(u32, 0xB102E308)) };
const INV_LN2: DF = .{ .hi = @bitCast(@as(u32, 0x3FB8AA3B)), .lo = @bitCast(@as(u32, 0x32A57060)) };
const LN2_16: DF = .{ .hi = @bitCast(@as(u32, 0x3D317218)), .lo = @bitCast(@as(u32, 0xAF02E308)) };
const INV_LN2_16: DF = .{ .hi = @bitCast(@as(u32, 0x41B8AA3B)), .lo = @bitCast(@as(u32, 0x34A57060)) };

const EXP_TABLE = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3F800000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3F85AAC3)), .lo = @bitCast(@as(u32, 0x334F9891)) },
    .{ .hi = @bitCast(@as(u32, 0x3F8B95C2)), .lo = @bitCast(@as(u32, 0xB260ABA1)) },
    .{ .hi = @bitCast(@as(u32, 0x3F91C3D3)), .lo = @bitCast(@as(u32, 0x33675624)) },
    .{ .hi = @bitCast(@as(u32, 0x3F9837F0)), .lo = @bitCast(@as(u32, 0x33231B71)) },
    .{ .hi = @bitCast(@as(u32, 0x3F9EF532)), .lo = @bitCast(@as(u32, 0x33412342)) },
    .{ .hi = @bitCast(@as(u32, 0x3FA5FED7)), .lo = @bitCast(@as(u32, 0xB32C9D5E)) },
    .{ .hi = @bitCast(@as(u32, 0x3FAD583F)), .lo = @bitCast(@as(u32, 0xB22DEAF6)) },
    .{ .hi = @bitCast(@as(u32, 0x3FB504F3)), .lo = @bitCast(@as(u32, 0x32CFE77A)) },
    .{ .hi = @bitCast(@as(u32, 0x3FBD08A4)), .lo = @bitCast(@as(u32, 0xB3414FE8)) },
    .{ .hi = @bitCast(@as(u32, 0x3FC5672A)), .lo = @bitCast(@as(u32, 0x320AA837)) },
    .{ .hi = @bitCast(@as(u32, 0x3FCE248C)), .lo = @bitCast(@as(u32, 0x3228FC24)) },
    .{ .hi = @bitCast(@as(u32, 0x3FD744FD)), .lo = @bitCast(@as(u32, 0xB2D4A58A)) },
    .{ .hi = @bitCast(@as(u32, 0x3FE0CCDF)), .lo = @bitCast(@as(u32, 0xB21EAB59)) },
    .{ .hi = @bitCast(@as(u32, 0x3FEAC0C7)), .lo = @bitCast(@as(u32, 0xB24116DE)) },
    .{ .hi = @bitCast(@as(u32, 0x3FF5257D)), .lo = @bitCast(@as(u32, 0x32292436)) },
};

const LOG_TABLE = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x00000000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3CFC14D8)), .lo = @bitCast(@as(u32, 0x30678330)) },
    .{ .hi = @bitCast(@as(u32, 0x3D785186)), .lo = @bitCast(@as(u32, 0x2D0B1533)) },
    .{ .hi = @bitCast(@as(u32, 0x3DB78694)), .lo = @bitCast(@as(u32, 0x312E56B5)) },
    .{ .hi = @bitCast(@as(u32, 0x3DF1383B)), .lo = @bitCast(@as(u32, 0x3162AF2E)) },
    .{ .hi = @bitCast(@as(u32, 0x3E14AA98)), .lo = @bitCast(@as(u32, 0xB17C015C)) },
    .{ .hi = @bitCast(@as(u32, 0x3E2FF984)), .lo = @bitCast(@as(u32, 0xB1F586C3)) },
    .{ .hi = @bitCast(@as(u32, 0x3E4A92D5)), .lo = @bitCast(@as(u32, 0xB0C2EA53)) },
    .{ .hi = @bitCast(@as(u32, 0x3E647FBE)), .lo = @bitCast(@as(u32, 0x31735344)) },
    .{ .hi = @bitCast(@as(u32, 0x3E7DC8C3)), .lo = @bitCast(@as(u32, 0x31D5E3E3)) },
    .{ .hi = @bitCast(@as(u32, 0x3E8B3AE5)), .lo = @bitCast(@as(u32, 0x323ABA61)) },
    .{ .hi = @bitCast(@as(u32, 0x3E974716)), .lo = @bitCast(@as(u32, 0xB1A3DC5A)) },
    .{ .hi = @bitCast(@as(u32, 0x3EA30C5E)), .lo = @bitCast(@as(u32, 0x310717B1)) },
    .{ .hi = @bitCast(@as(u32, 0x3EAE8DEE)), .lo = @bitCast(@as(u32, 0xB027F636)) },
    .{ .hi = @bitCast(@as(u32, 0x3EB9CEC0)), .lo = @bitCast(@as(u32, 0xB2144300)) },
    .{ .hi = @bitCast(@as(u32, 0x3EC4D19C)), .lo = @bitCast(@as(u32, 0x31D8284B)) },
    .{ .hi = @bitCast(@as(u32, 0x3ECF991F)), .lo = @bitCast(@as(u32, 0x324BF985)) },
    .{ .hi = @bitCast(@as(u32, 0x3EDA27BC)), .lo = @bitCast(@as(u32, 0xB1866E14)) },
    .{ .hi = @bitCast(@as(u32, 0x3EE47FBE)), .lo = @bitCast(@as(u32, 0x31F35344)) },
    .{ .hi = @bitCast(@as(u32, 0x3EEEA350)), .lo = @bitCast(@as(u32, 0x31983894)) },
    .{ .hi = @bitCast(@as(u32, 0x3EF8947B)), .lo = @bitCast(@as(u32, 0xAFA1F227)) },
    .{ .hi = @bitCast(@as(u32, 0x3F012A95)), .lo = @bitCast(@as(u32, 0x3234BA20)) },
    .{ .hi = @bitCast(@as(u32, 0x3F05F397)), .lo = @bitCast(@as(u32, 0x3204A550)) },
    .{ .hi = @bitCast(@as(u32, 0x3F0AA61F)), .lo = @bitCast(@as(u32, 0xB2D0B2A1)) },
    .{ .hi = @bitCast(@as(u32, 0x3F0F42FB)), .lo = @bitCast(@as(u32, 0xB147DF98)) },
    .{ .hi = @bitCast(@as(u32, 0x3F13CAF1)), .lo = @bitCast(@as(u32, 0xB2D764EE)) },
    .{ .hi = @bitCast(@as(u32, 0x3F183EBA)), .lo = @bitCast(@as(u32, 0xB2CB0EF4)) },
    .{ .hi = @bitCast(@as(u32, 0x3F1C9F07)), .lo = @bitCast(@as(u32, 0xB2CA9D5E)) },
    .{ .hi = @bitCast(@as(u32, 0x3F20EC7F)), .lo = @bitCast(@as(u32, 0x3284672B)) },
    .{ .hi = @bitCast(@as(u32, 0x3F2527C3)), .lo = @bitCast(@as(u32, 0xB193F051)) },
    .{ .hi = @bitCast(@as(u32, 0x3F295169)), .lo = @bitCast(@as(u32, 0x324B78B5)) },
    .{ .hi = @bitCast(@as(u32, 0x3F2D6A02)), .lo = @bitCast(@as(u32, 0x32C359F3)) },
};

const EXP_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3F800000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3F800000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3F000000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3E2AAAAB)), .lo = @bitCast(@as(u32, 0xB1AAAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3D2AAAAB)), .lo = @bitCast(@as(u32, 0xB0AAAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3C088889)), .lo = @bitCast(@as(u32, 0xAFEEEEEF)) },
    .{ .hi = @bitCast(@as(u32, 0x3AB60B61)), .lo = @bitCast(@as(u32, 0xAE13E93F)) },
    .{ .hi = @bitCast(@as(u32, 0x39500D01)), .lo = @bitCast(@as(u32, 0xAC3FCBFD)) },
};

const LOG_ODD = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3F800000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3EAAAAAB)), .lo = @bitCast(@as(u32, 0xB22AAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3E4CCCCD)), .lo = @bitCast(@as(u32, 0xB14CCCCD)) },
    .{ .hi = @bitCast(@as(u32, 0x3E124925)), .lo = @bitCast(@as(u32, 0xB1DB6DB7)) },
    .{ .hi = @bitCast(@as(u32, 0x3DE38E39)), .lo = @bitCast(@as(u32, 0xB0638E39)) },
};

const SINH_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3E2AAAAB)), .lo = @bitCast(@as(u32, 0xB1AAAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3C088889)), .lo = @bitCast(@as(u32, 0xAFEEEEEF)) },
    .{ .hi = @bitCast(@as(u32, 0x39500D01)), .lo = @bitCast(@as(u32, 0xAC3FCBFD)) },
    .{ .hi = @bitCast(@as(u32, 0x3638EF1D)), .lo = @bitCast(@as(u32, 0x292AD8E6)) },
};
const COSH_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3F000000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3D2AAAAB)), .lo = @bitCast(@as(u32, 0xB0AAAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3AB60B61)), .lo = @bitCast(@as(u32, 0xAE13E93F)) },
    .{ .hi = @bitCast(@as(u32, 0x37D00D01)), .lo = @bitCast(@as(u32, 0xAABFCBFD)) },
};
const TANH_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0xBEAAAAAB)), .lo = @bitCast(@as(u32, 0x322AAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3E088889)), .lo = @bitCast(@as(u32, 0xB1EEEEEF)) },
    .{ .hi = @bitCast(@as(u32, 0xBD5D0DD1)), .lo = @bitCast(@as(u32, 0x300BC8BD)) },
    .{ .hi = @bitCast(@as(u32, 0x3CB327A4)), .lo = @bitCast(@as(u32, 0x3002C110)) },
    .{ .hi = @bitCast(@as(u32, 0xBC11371B)), .lo = @bitCast(@as(u32, 0x2FA193DC)) },
};

inline fn isNanBits(b: u32) bool {
    return (b & EXP_MASK) == EXP_MASK and (b & FRAC_MASK) != 0;
}
inline fn isInfBits(b: u32) bool {
    return (b & ABS_MASK) == EXP_MASK;
}
inline fn isZeroBits(b: u32) bool {
    return (b & ABS_MASK) == 0;
}
inline fn signOf(b: u32) bool {
    return (b & SIGN) != 0;
}
inline fn canonBits(b: u32) u32 {
    if (isNanBits(b)) return NAN32;
    return b;
}
inline fn canon(x: f32) u32 {
    if (x != x) return NAN32;
    return @bitCast(x);
}

inline fn evalPolyAsc(comptime C: []const DF, x: DF) DF {
    var p = C[C.len - 1];
    inline for (0..C.len - 1) |i| {
        p = df.add(df.mul(p, x), C[C.len - 2 - i]);
    }
    return p;
}

const ExpSplit = struct { d: DF, k: i32 };

inline fn expSplit(x: DF) ExpSplit {
    const n = df.roundI32(df.mul(x, INV_LN2_16));
    const q = @divFloor(n, 16);
    const j: usize = @intCast(@mod(n, 16));
    const nf: f32 = @floatFromInt(n);
    const r = df.sub(x, df.mul(df.of(nf), LN2_16));
    const e = evalPolyAsc(&EXP_C, r);
    const d = df.mul(e, EXP_TABLE[j]);
    return .{ .d = d, .k = q };
}

fn expCoreDF(z: DF) u32 {
    if (z.hi > 100.0) return INF_BITS;
    if (z.hi < -110.0) return 0;
    const sp = expSplit(z);
    return df.scaleRound(sp.d, sp.k);
}

pub fn expF32(a: u32) u32 {
    const ab = a & ABS_MASK;
    if (ab > EXP_MASK) return NAN32;
    if (ab == EXP_MASK) return if (signOf(a)) 0 else INF_BITS;
    if (ab == 0) return 0x3F80_0000;
    const x: f32 = @bitCast(a);
    return expCoreDF(df.of(x));
}

pub fn exp2F32(a: u32) u32 {
    const ab = a & ABS_MASK;
    if (ab > EXP_MASK) return NAN32;
    if (ab == EXP_MASK) return if (signOf(a)) 0 else INF_BITS;
    if (ab == 0) return 0x3F80_0000;
    const x: f32 = @bitCast(a);
    if (x > 129.0) return INF_BITS;
    if (x < -151.0) return 0;
    const n = df.roundI32(df.of(x * 16.0));
    const q = @divFloor(n, 16);
    const j: usize = @intCast(@mod(n, 16));
    const nf: f32 = @floatFromInt(n);
    const r = df.sub(df.of(x), df.of(nf * 0.0625));
    const rr = df.mul(r, LN2);
    const e = evalPolyAsc(&EXP_C, rr);
    const d = df.mul(e, EXP_TABLE[j]);
    return df.scaleRound(d, q);
}

inline fn logReduced(ab: u32) struct { e: i32, m: f32 } {
    const expf: u32 = (ab >> 23) & 0xFF;
    if (expf == 0) {
        const xs: f32 = @as(f32, @bitCast(ab)) * 16777216.0;
        const b: u32 = @bitCast(xs);
        const e: i32 = @as(i32, @intCast((b >> 23) & 0xFF)) - 127 - 24;
        const m: f32 = @bitCast((b & 0x807F_FFFF) | (127 << 23));
        return .{ .e = e, .m = m };
    }
    return .{
        .e = @as(i32, @intCast(expf)) - 127,
        .m = @bitCast((ab & 0x807F_FFFF) | (127 << 23)),
    };
}

inline fn logM(m: f32) DF {
    var j: usize = @intFromFloat((m - 1.0) * 32.0);
    if (j > 31) j = 31;
    const m0: f32 = 1.0 + @as(f32, @floatFromInt(j)) * 0.03125;
    const u = df.sub(df.of(m), df.of(m0));
    const den = df.add(df.of(m), df.of(m0));
    const f = df.div(u, den);
    const s = df.sqr(f);
    const p = evalPolyAsc(&LOG_ODD, s); // 1 + s/3 + s^2/5 + ...
    var sum = df.mul(f, p);
    sum = df.add(sum, sum);
    return df.add(LOG_TABLE[j], sum);
}

inline fn logDD(ab: u32) DF {
    const rd = logReduced(ab);
    const lm = logM(rd.m);
    const el = df.mul(df.of(@as(f32, @floatFromInt(rd.e))), LN2);
    return df.add(lm, el);
}

pub fn logF32(a: u32) u32 {
    const ab = a & ABS_MASK;
    if (ab > EXP_MASK) return NAN32;
    if (ab == EXP_MASK) return if (signOf(a)) NAN32 else INF_BITS;
    if (ab == 0) return 0xFF80_0000;
    if (signOf(a)) return NAN32;
    if (ab == 0x3F80_0000) return 0;
    const l = logDD(ab);
    return canon(df.toF32(l));
}

pub fn log2F32(a: u32) u32 {
    const ab = a & ABS_MASK;
    if (ab > EXP_MASK) return NAN32;
    if (ab == EXP_MASK) return if (signOf(a)) NAN32 else INF_BITS;
    if (ab == 0) return 0xFF80_0000;
    if (signOf(a)) return NAN32;
    if (ab == 0x3F80_0000) return 0;
    if ((ab & FRAC_MASK) == 0) {
        const e: i32 = @as(i32, @intCast((ab >> 23) & 0xFF)) - 127;
        return @bitCast(@as(f32, @floatFromInt(e)));
    }
    const l = logDD(ab);
    const q = df.mul(l, INV_LN2);
    return canon(df.toF32(q));
}

inline fn isIntegerBits(a: u32) bool {
    const ab = a & ABS_MASK;
    if (ab == 0 or ab >= EXP_MASK) return false;
    const e: i32 = @as(i32, @intCast((ab >> 23) & 0xFF)) - 127;
    if (e < 0) return false;
    if (e >= 23) return true;
    const frac_bits: u5 = @intCast(23 - e);
    const mask = (@as(u32, 1) << frac_bits) - 1;
    return (ab & mask) == 0;
}

inline fn isOddIntegerBits(a: u32) bool {
    const ab = a & ABS_MASK;
    if (ab == 0 or ab >= EXP_MASK) return false;
    const e: i32 = @as(i32, @intCast((ab >> 23) & 0xFF)) - 127;
    if (e < 0) return false;
    if (e >= 24) return false;
    const shift: u5 = @intCast(23 - e);
    return ((ab >> shift) & 1) != 0;
}

pub fn powF32(xb: u32, yb: u32) u32 {
    const axb = xb & ABS_MASK;
    const ayb = yb & ABS_MASK;
    if (ayb == 0) return 0x3F80_0000;
    if (xb == 0x3F80_0000) return 0x3F80_0000;
    if (ayb > EXP_MASK) return NAN32;
    if (axb > EXP_MASK) return NAN32;
    const xneg = signOf(xb);
    const yneg = signOf(yb);
    const y_abs_inf = ayb == EXP_MASK;
    const x_abs_inf = axb == EXP_MASK;
    if (y_abs_inf) {
        if (axb == 0x3F80_0000) return 0x3F80_0000;
        if (axb > 0x3F80_0000) return if (yneg) 0 else INF_BITS;
        return if (yneg) INF_BITS else 0;
    }
    if (x_abs_inf) {
        if (!xneg) return if (yneg) 0 else INF_BITS;
        if (isIntegerBits(yb)) {
            const odd = isOddIntegerBits(yb);
            if (yneg) return if (odd) SIGN else 0;
            return if (odd) (SIGN | INF_BITS) else INF_BITS;
        }
        return if (yneg) 0 else INF_BITS;
    }
    if (axb == 0) {
        const odd = isIntegerBits(yb) and isOddIntegerBits(yb);
        const neg_res = xneg and odd;
        if (yneg) {
            if (neg_res) return SIGN | INF_BITS;
            return INF_BITS;
        }
        if (neg_res) return SIGN;
        return 0;
    }
    var neg_res = false;
    if (xneg) {
        if (!isIntegerBits(yb)) return NAN32;
        neg_res = isOddIntegerBits(yb);
    }
    const y: f32 = @bitCast(yb);
    const l = logDD(axb);
    const approx = l.hi * y;
    if (approx != approx or isInfBits(@bitCast(approx))) {
        const prod_neg = ((@as(u32, @bitCast(l.hi)) ^ yb) & SIGN) != 0;
        if (prod_neg) return if (neg_res) SIGN else 0;
        return if (neg_res) (SIGN | INF_BITS) else INF_BITS;
    }
    const z = df.mul(l, df.of(y));
    if (z.hi > 100.0) return if (neg_res) (SIGN | INF_BITS) else INF_BITS;
    if (z.hi < -110.0) return if (neg_res) SIGN else 0;
    var rb = expCoreDF(z);
    if (neg_res) rb |= SIGN;
    return rb;
}

inline fn expDFNormal(x: DF) DF {
    const sp = expSplit(x);
    return df.dfScalePow2(sp.d, sp.k);
}

pub fn sinhF32(a: u32) u32 {
    const ab = a & ABS_MASK;
    if (ab > EXP_MASK) return NAN32;
    if (ab == EXP_MASK) return a;
    if (ab == 0) return a;
    const neg = signOf(a);
    const ax: f32 = @bitCast(ab);
    if (ax > 100.0) return if (neg) (SIGN | INF_BITS) else INF_BITS;
    if (ax < 0.25) {
        const xd = df.of(ax);
        const x2 = df.sqr(xd);
        const p = evalPolyAsc(&SINH_C, x2);
        const s = df.add(xd, df.mul(df.mul(xd, x2), p));
        var out = canon(df.toF32(s));
        if (neg) out |= SIGN;
        return out;
    }
    if (ax > 20.0) {
        const sp = expSplit(df.of(ax));
        var out = df.scaleRound(sp.d, sp.k - 1); // exp(x)/2
        if (neg) out |= SIGN;
        return out;
    }
    const e1 = expDFNormal(df.of(ax));
    const e2 = expDFNormal(df.of(-ax));
    const s = df.mulF(df.sub(e1, e2), 0.5);
    var out = canon(df.toF32(s));
    if (neg) out |= SIGN;
    return out;
}

pub fn coshF32(a: u32) u32 {
    const ab = a & ABS_MASK;
    if (ab > EXP_MASK) return NAN32;
    if (ab == EXP_MASK) return INF_BITS;
    if (ab == 0) return 0x3F80_0000;
    const ax: f32 = @bitCast(ab);
    if (ax > 100.0) return INF_BITS;
    if (ax < 0.25) {
        const xd = df.of(ax);
        const x2 = df.sqr(xd);
        const p = evalPolyAsc(&COSH_C, x2);
        const c = df.add(df.of(1.0), df.mul(x2, p));
        return canon(df.toF32(c));
    }
    if (ax > 20.0) {
        const sp = expSplit(df.of(ax));
        return df.scaleRound(sp.d, sp.k - 1);
    }
    const e1 = expDFNormal(df.of(ax));
    const e2 = expDFNormal(df.of(-ax));
    const c = df.mulF(df.add(e1, e2), 0.5);
    return canon(df.toF32(c));
}

pub fn tanhF32(a: u32) u32 {
    const ab = a & ABS_MASK;
    if (ab > EXP_MASK) return NAN32;
    if (ab == EXP_MASK) return if (signOf(a)) (SIGN | 0x3F80_0000) else 0x3F80_0000;
    if (ab == 0) return a;
    const neg = signOf(a);
    const ax: f32 = @bitCast(ab);
    var out: u32 = undefined;
    if (ax > 20.0) {
        out = 0x3F80_0000;
    } else if (ax < 0.125) {
        const xd = df.of(ax);
        const x2 = df.sqr(xd);
        const p = evalPolyAsc(&TANH_C, x2);
        const s = df.add(xd, df.mul(df.mul(xd, x2), p));
        out = canon(df.toF32(s));
    } else {
        const e2 = expDFNormal(df.of(-2.0 * ax));
        const one = df.of(1.0);
        const num = df.sub(one, e2);
        const den = df.add(one, e2);
        out = canon(df.toF32(df.div(num, den)));
    }
    if (neg) out |= SIGN;
    return out;
}
