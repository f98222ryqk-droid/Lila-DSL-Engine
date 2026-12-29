//! F2b — native f32 asin/acos/atan2 kernels (DF ~48-bit f32 arithmetic).
//! Only locked f32 +, -, *, / (explicit fmaRaw32 inside DF twoProd), f32
//! sqrt via ffast, comparisons and integer bit work.

const df = @import("fmath32_df.zig");
const DF = df.DF;

const NAN32: u32 = 0x7FC0_0000;
const SIGN: u32 = 0x8000_0000;
const ABS_MASK: u32 = 0x7FFF_FFFF;
const EXP_MASK: u32 = 0x7F80_0000;
const FRAC_MASK: u32 = 0x007F_FFFF;

const PI_HI: u32 = 0x4049_0FDB;
const PI_2_HI: u32 = 0x3FC9_0FDB;
const PI_4_HI: u32 = 0x3F49_0FDB;

const PI: DF = .{ .hi = @bitCast(@as(u32, 0x40490FDB)), .lo = @bitCast(@as(u32, 0xB3BBBD2E)) };
const PI_2: DF = .{ .hi = @bitCast(@as(u32, 0x3FC90FDB)), .lo = @bitCast(@as(u32, 0xB33BBD2E)) };
const PI_4: DF = .{ .hi = @bitCast(@as(u32, 0x3F490FDB)), .lo = @bitCast(@as(u32, 0xB2BBBD2E)) };
const PI3_4: DF = .{ .hi = @bitCast(@as(u32, 0x4016CBE4)), .lo = @bitCast(@as(u32, 0xB1CCDE2E)) };

const ASIN_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3D119ABD)), .lo = @bitCast(@as(u32, 0xAF246177)) },
    .{ .hi = @bitCast(@as(u32, 0xBD2AD95D)), .lo = @bitCast(@as(u32, 0x300C8DCA)) },
    .{ .hi = @bitCast(@as(u32, 0x3D1A910A)), .lo = @bitCast(@as(u32, 0xB0D5ED98)) },
    .{ .hi = @bitCast(@as(u32, 0xBC34955D)), .lo = @bitCast(@as(u32, 0x2F51246B)) },
    .{ .hi = @bitCast(@as(u32, 0x3C281561)), .lo = @bitCast(@as(u32, 0xAFD82F60)) },
    .{ .hi = @bitCast(@as(u32, 0x3B947EF4)), .lo = @bitCast(@as(u32, 0x2C1E406A)) },
    .{ .hi = @bitCast(@as(u32, 0x3BDA3C35)), .lo = @bitCast(@as(u32, 0x2F753EE4)) },
    .{ .hi = @bitCast(@as(u32, 0x3BEEB163)), .lo = @bitCast(@as(u32, 0xAED352D1)) },
    .{ .hi = @bitCast(@as(u32, 0x3C09836E)), .lo = @bitCast(@as(u32, 0x2F6B3074)) },
    .{ .hi = @bitCast(@as(u32, 0x3C1FEE46)), .lo = @bitCast(@as(u32, 0x2F0E148F)) },
    .{ .hi = @bitCast(@as(u32, 0x3C3D43D0)), .lo = @bitCast(@as(u32, 0x2F8E829D)) },
    .{ .hi = @bitCast(@as(u32, 0x3C64CCCC)), .lo = @bitCast(@as(u32, 0x2F99C196)) },
    .{ .hi = @bitCast(@as(u32, 0x3C8E2762)), .lo = @bitCast(@as(u32, 0x306FDE33)) },
    .{ .hi = @bitCast(@as(u32, 0x3CB745D1)), .lo = @bitCast(@as(u32, 0x3068A96D)) },
    .{ .hi = @bitCast(@as(u32, 0x3CF8E38E)), .lo = @bitCast(@as(u32, 0x2FE38E99)) },
    .{ .hi = @bitCast(@as(u32, 0x3D36DB6E)), .lo = @bitCast(@as(u32, 0xB0924925)) },
    .{ .hi = @bitCast(@as(u32, 0x3D99999A)), .lo = @bitCast(@as(u32, 0xB14CCCCD)) },
    .{ .hi = @bitCast(@as(u32, 0x3E2AAAAB)), .lo = @bitCast(@as(u32, 0xB1AAAAAB)) },
};

const ATAN_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3BEC315C)), .lo = @bitCast(@as(u32, 0x2F135CF1)) },
    .{ .hi = @bitCast(@as(u32, 0xBC9F4417)), .lo = @bitCast(@as(u32, 0xB03707EE)) },
    .{ .hi = @bitCast(@as(u32, 0x3CF20B02)), .lo = @bitCast(@as(u32, 0x3053AB99)) },
    .{ .hi = @bitCast(@as(u32, 0xBD122102)), .lo = @bitCast(@as(u32, 0x2C432329)) },
    .{ .hi = @bitCast(@as(u32, 0x3D22B632)), .lo = @bitCast(@as(u32, 0x309BE1A4)) },
    .{ .hi = @bitCast(@as(u32, 0xBD31EAA4)), .lo = @bitCast(@as(u32, 0x2F517648)) },
    .{ .hi = @bitCast(@as(u32, 0x3D43073C)), .lo = @bitCast(@as(u32, 0x301E45BA)) },
    .{ .hi = @bitCast(@as(u32, 0xBD5793C9)), .lo = @bitCast(@as(u32, 0xB0C5A8C2)) },
    .{ .hi = @bitCast(@as(u32, 0x3D70F0EA)), .lo = @bitCast(@as(u32, 0xAD6E7D88)) },
    .{ .hi = @bitCast(@as(u32, 0xBD888888)), .lo = @bitCast(@as(u32, 0xB13D1512)) },
    .{ .hi = @bitCast(@as(u32, 0x3D9D89D9)), .lo = @bitCast(@as(u32, 0xB147C907)) },
    .{ .hi = @bitCast(@as(u32, 0xBDBA2E8C)), .lo = @bitCast(@as(u32, 0x313A3FF1)) },
    .{ .hi = @bitCast(@as(u32, 0x3DE38E39)), .lo = @bitCast(@as(u32, 0xB0638F50)) },
    .{ .hi = @bitCast(@as(u32, 0xBE124925)), .lo = @bitCast(@as(u32, 0x31DB6DB7)) },
    .{ .hi = @bitCast(@as(u32, 0x3E4CCCCD)), .lo = @bitCast(@as(u32, 0xB14CCCCD)) },
    .{ .hi = @bitCast(@as(u32, 0xBEAAAAAB)), .lo = @bitCast(@as(u32, 0x322AAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3F800000)), .lo = @bitCast(@as(u32, 0x9717630F)) },
};

inline fn isNanBits(b: u32) bool {
    return (b & EXP_MASK) == EXP_MASK and (b & FRAC_MASK) != 0;
}

inline fn canon(x: f32) u32 {
    if (x != x) return NAN32;
    return @bitCast(x);
}

inline fn evalDesc(comptime C: []const DF, t: DF) DF {
    var p = C[0];
    inline for (1..C.len) |i| {
        p = df.add(df.mul(p, t), C[i]);
    }
    return p;
}

inline fn asinSeries(x: DF) DF {
    const t = df.sqr(x);
    const p = evalDesc(&ASIN_C, t);
    const xt = df.mul(x, t);
    return df.add(x, df.mul(xt, p));
}

inline fn atanDD(r: DF) DF {
    var z = r;
    var base = df.of(0.0);
    if (r.hi > 0.4375) {
        const num = df.sub(r, df.of(1.0));
        const den = df.add(r, df.of(1.0));
        z = df.div(num, den);
        base = PI_4;
    }
    const t = df.sqr(z);
    const p = evalDesc(&ATAN_C, t);
    return df.add(base, df.mul(z, p));
}

pub fn asinF32(a: u32) u32 {
    const b = a;
    if (isNanBits(b)) return NAN32;
    const neg = (b & SIGN) != 0;
    const ab = b & ABS_MASK;
    if (ab > 0x3F80_0000) return NAN32;
    if (ab == 0x3F80_0000) return if (neg) (SIGN | PI_2_HI) else PI_2_HI;
    if (ab == 0) return b;
    const x: f32 = @bitCast(ab);
    var r: DF = undefined;
    if (ab < 0x3F00_0000) {
        r = asinSeries(df.of(x));
    } else {
        const t = df.mulF(df.sub(df.of(1.0), df.of(x)), 0.5);
        const s = df.sqrt(t);
        const as = asinSeries(s);
        r = df.sub(PI_2, df.add(as, as));
    }
    if (neg) r = df.neg(r);
    return canon(df.toF32(r));
}

pub fn acosF32(a: u32) u32 {
    const b = a;
    if (isNanBits(b)) return NAN32;
    const neg = (b & SIGN) != 0;
    const ab = b & ABS_MASK;
    if (ab > 0x3F80_0000) return NAN32;
    if (ab == 0x3F80_0000) return if (neg) PI_HI else 0;
    const u: f32 = @bitCast(ab);
    var r: DF = undefined;
    if (ab < 0x3F00_0000) {
        const sx = if (neg) -u else u;
        r = df.sub(PI_2, asinSeries(df.of(sx)));
    } else {
        const t = df.mulF(df.sub(df.of(1.0), df.of(u)), 0.5);
        const s = df.sqrt(t);
        const as = asinSeries(s);
        const tw = df.add(as, as);
        r = if (!neg) tw else df.sub(PI, tw);
    }
    return canon(df.toF32(r));
}

const MantExp = struct { m: f32, e: i32 };
inline fn normMantExp(ab: u32) MantExp {
    const ef: u32 = (ab >> 23) & 0xFF;
    const frac: u32 = ab & FRAC_MASK;
    if (ef == 0) {
        const top: i32 = 31 - @as(i32, @intCast(@clz(ab)));
        const e: i32 = top - 149;
        const v: f32 = @bitCast(ab);
        return .{ .m = df.scalePow2(v, -e), .e = e };
    }
    return .{
        .m = @bitCast((@as(u32, 127) << 23) | frac),
        .e = @as(i32, @intCast(ef)) - 127,
    };
}

pub fn atan2F32(yb: u32, xb: u32) u32 {
    if (isNanBits(yb) or isNanBits(xb)) return NAN32;
    const ysign = (yb & SIGN) != 0;
    const xsign = (xb & SIGN) != 0;
    const ay = yb & ABS_MASK;
    const ax = xb & ABS_MASK;
    const y_inf = ay == EXP_MASK;
    const x_inf = ax == EXP_MASK;
    const y_zero = ay == 0;
    const x_zero = ax == 0;

    if (y_inf) {
        if (x_inf) {
            var r = PI_4_HI;
            if (xsign) r = @bitCast(df.toF32(PI3_4));
            if (ysign) r ^= SIGN;
            return r;
        }
        return if (ysign) (SIGN | PI_2_HI) else PI_2_HI;
    }
    if (x_inf) {
        if (xsign) {
            return if (ysign) (SIGN | PI_HI) else PI_HI;
        }
        return if (ysign) SIGN else 0;
    }
    if (y_zero) {
        if (xsign) {
            return if (ysign) (SIGN | PI_HI) else PI_HI;
        }
        return if (ysign) SIGN else 0;
    }
    if (x_zero) {
        return if (ysign) (SIGN | PI_2_HI) else PI_2_HI;
    }

    const my = normMantExp(ay);
    const mx = normMantExp(ax);
    var q: DF = undefined;
    var d: i32 = undefined;
    if (ay <= ax) {
        q = df.div(df.of(my.m), df.of(mx.m));
        d = my.e - mx.e;
    } else {
        q = df.div(df.of(mx.m), df.of(my.m));
        d = mx.e - my.e;
    }
    // Tiny ratio (d <= -31 => r < 2^-30): atan(r) = r to far below f32
    // precision. Handle the quadrant directly so subnormal ratios keep
    // their corrected rounded bits and pi-shifts round to pi or pi/2.
    if (d <= -31) {
        if (ay <= ax) {
            if (!xsign) {
                const rb = df.scaleRound(q, d);
                return if (ysign) (SIGN | rb) else rb;
            }
            return if (ysign) (SIGN | PI_HI) else PI_HI;
        }
        return if (ysign) (SIGN | PI_2_HI) else PI_2_HI;
    }
    const r = df.dfScalePow2(q, d);
    var ang: DF = undefined;
    if (ay <= ax) {
        ang = atanDD(r);
    } else {
        const at = atanDD(r);
        ang = df.sub(PI_2, at);
    }
    var res: DF = undefined;
    if (!xsign) {
        res = if (ysign) df.neg(ang) else ang;
    } else {
        const pm = df.sub(PI, ang);
        res = if (ysign) df.neg(pm) else pm;
    }
    return canon(df.toF32(res));
}
