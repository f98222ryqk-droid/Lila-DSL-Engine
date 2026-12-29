//! F2b — native f32 sin/cos/tan kernels (DF ~48-bit f32 arithmetic).
//!
//! Only locked f32 +, -, *, / (and explicit fmaRaw32 through the DF twoProd)
//! plus integer bit work. Small/medium arguments use a 4-chunk exact split of
//! pi/2; huge arguments use an exact integer Payne-Hanek reduction against a
//! 2048-bit 2/pi table. No binary64 value appears in this kernel.

const df = @import("fmath32_df.zig");
const DF = df.DF;

const NAN32: u32 = 0x7FC0_0000;
const SIGN: u32 = 0x8000_0000;
const EXP_MASK: u32 = 0x7F80_0000;
const FRAC_MASK: u32 = 0x007F_FFFF;

const PI_2: DF = .{ .hi = @bitCast(@as(u32, 0x3FC90FDB)), .lo = @bitCast(@as(u32, 0xB33BBD2E)) };
const INV_PIO2: DF = .{ .hi = @bitCast(@as(u32, 0x3F22F983)), .lo = @bitCast(@as(u32, 0x32DC9C88)) };

// pi/2 split into four consecutive 24-bit f32 slices (top 96 bits).
const PIO2_CHUNKS = [4]f32{
    @bitCast(@as(u32, 0x3FC90FDB)),
    @bitCast(@as(u32, 0xB33BBD2E)),
    @bitCast(@as(u32, 0xA6F72CED)),
    @bitCast(@as(u32, 0x194C5170)),
};

const SIN_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3F800000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0xBE2AAAAB)), .lo = @bitCast(@as(u32, 0x31AAAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0x3C088889)), .lo = @bitCast(@as(u32, 0xAFEEEEEF)) },
    .{ .hi = @bitCast(@as(u32, 0xB9500D01)), .lo = @bitCast(@as(u32, 0x2C3FCBFD)) },
    .{ .hi = @bitCast(@as(u32, 0x3638EF1D)), .lo = @bitCast(@as(u32, 0x292AD8E6)) },
    .{ .hi = @bitCast(@as(u32, 0xB2D7322B)), .lo = @bitCast(@as(u32, 0xA5FEA89C)) },
    .{ .hi = @bitCast(@as(u32, 0x2F309231)), .lo = @bitCast(@as(u32, 0xA2C5792F)) },
    .{ .hi = @bitCast(@as(u32, 0xAB573F9F)), .lo = @bitCast(@as(u32, 0x9E667704)) },
    .{ .hi = @bitCast(@as(u32, 0x274A963C)), .lo = @bitCast(@as(u32, 0x9AFCF52B)) },
};
const COS_C = [_]DF{
    .{ .hi = @bitCast(@as(u32, 0x3F800000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0xBF000000)), .lo = @bitCast(@as(u32, 0x00000000)) },
    .{ .hi = @bitCast(@as(u32, 0x3D2AAAAB)), .lo = @bitCast(@as(u32, 0xB0AAAAAB)) },
    .{ .hi = @bitCast(@as(u32, 0xBAB60B61)), .lo = @bitCast(@as(u32, 0x2E13E93F)) },
    .{ .hi = @bitCast(@as(u32, 0x37D00D01)), .lo = @bitCast(@as(u32, 0xAABFCBFD)) },
    .{ .hi = @bitCast(@as(u32, 0xB493F27E)), .lo = @bitCast(@as(u32, 0x2808760A)) },
    .{ .hi = @bitCast(@as(u32, 0x310F76C7)), .lo = @bitCast(@as(u32, 0x24FF8D89)) },
    .{ .hi = @bitCast(@as(u32, 0xAD49CBA5)), .lo = @bitCast(@as(u32, 0xA08C07CA)) },
    .{ .hi = @bitCast(@as(u32, 0x29573F9F)), .lo = @bitCast(@as(u32, 0x1C667704)) },
};

const TWO_OVER_PI_LIMBS = [_]u64{
    0x9F3A1F35CAF27F1D, 0xC33D26EF6B1E5EF8, 0x32C2DE4F98327DBB, 0xA5FF07053F7E33E8,
    0xDDAF44D15719053E, 0x8359C4768B961CA6, 0x19C367CDDCE8092A, 0x60E27BC08C6B47C4,
    0x06061556CA73A8C9, 0x8DFFD8804D732731, 0x6599855F14A06840, 0xA9E391615EE61B08,
    0xF0CFBC209AF4361D, 0x56033046FC7B6BAB, 0x6BFB5FB11F8D5D08, 0x3D0739F78A5292EA,
    0x7527BAC7EBE5F17B, 0x4F463F669E5FEA2D, 0x6D367ECF27CB09B7, 0xEF2F118B5A0A6D1F,
    0x1FF897FFDE05980F, 0x9C845F8BBDF9283B, 0x3991D639835339F4, 0xE99C7026B45F7E41,
    0xE88235F52EBB4484, 0xFE1DEB1CB129A73E, 0x06492EEA09D1921C, 0xB7246E3A424DD2E0,
    0xFE5163ABDEBBC561, 0xDB6295993C439041, 0xFC2757D1F534DDC0, 0xA2F9836E4E441529,
};
const PH_BITS: i32 = 2048;
const PH_LIMBS: usize = 32;

inline fn isNan(b: u32) bool {
    return (b & EXP_MASK) == EXP_MASK and (b & FRAC_MASK) != 0;
}

const Reduced = struct { r: DF, q: u2 };

inline fn evalPoly(comptime C: [9]DF, t: DF) DF {
    var p = C[8];
    inline for (0..8) |i| {
        p = df.add(df.mul(p, t), C[7 - i]);
    }
    return p;
}

inline fn evalSin(r: DF) DF {
    const t = df.sqr(r);
    return df.mul(r, evalPoly(SIN_C, t));
}

inline fn evalCos(r: DF) DF {
    const t = df.sqr(r);
    return evalPoly(COS_C, t);
}

inline fn reduceFast(ax: f32) Reduced {
    const k = df.roundI32(df.mul(df.of(ax), INV_PIO2));
    const kf: f32 = @floatFromInt(k);
    var r = df.of(ax);
    inline for (PIO2_CHUNKS) |c| {
        r = df.sub(r, df.twoProd(kf, c));
    }
    const q: u2 = @intCast(k & 3);
    return .{ .r = r, .q = q };
}

inline fn getBit(limbs: *const [PH_LIMBS + 1]u64, idx: i32) u64 {
    if (idx < 0 or idx >= @as(i32, (PH_LIMBS + 1) * 64)) return 0;
    const u: usize = @intCast(idx);
    return (limbs[u >> 6] >> @intCast(u & 63)) & 1;
}

/// Extract 48 bits of the fractional stream starting at start_idx (or its
/// bitwise complement when invert=true), normalized to the first 1 bit, and
/// return the value in units of 2^0 scaled by 2^-shift.
inline fn extractFrac(p: *const [PH_LIMBS + 1]u64, start_idx: i32, invert: bool, shift: i32) DF {
    var idx = start_idx;
    var found: i32 = -1;
    var scanned: i32 = 0;
    while (scanned < 160 and idx > -80) : ({
        idx -= 1;
        scanned += 1;
    }) {
        const b = getBit(p, idx);
        const vb: u64 = if (invert) 1 - b else b;
        if (vb == 1) {
            found = idx;
            break;
        }
    }
    if (found < 0) return df.of(0.0);
    var w: u64 = 0;
    var j: i32 = 0;
    while (j < 48) : (j += 1) {
        const b = getBit(p, found - j);
        const vb: u64 = if (invert) 1 - b else b;
        w = (w << 1) | vb;
    }
    const p_exp: i32 = found - 47 - shift;
    const hi_i: u32 = @intCast(w >> 24);
    const lo_i: u32 = @intCast(w & 0xFF_FFFF);
    const hi_f = df.scalePow2(@as(f32, @floatFromInt(hi_i)), p_exp + 24);
    const lo_f = df.scalePow2(@as(f32, @floatFromInt(lo_i)), p_exp);
    return .{ .hi = hi_f, .lo = lo_f };
}

fn reduceHuge(ab: u32) Reduced {
    const exp: i32 = @intCast((ab >> 23) & 0xFF);
    const e: i32 = exp - 150; // x = m * 2^e, m 24 bits
    const m: u64 = (@as(u64, 1) << 23) | (ab & FRAC_MASK);
    var p: [PH_LIMBS + 1]u64 = undefined;
    var carry: u128 = 0;
    var i: usize = 0;
    while (i < PH_LIMBS) : (i += 1) {
        const prod: u128 = @as(u128, TWO_OVER_PI_LIMBS[i]) * @as(u128, m) + carry;
        p[i] = @truncate(prod);
        carry = prod >> 64;
    }
    p[PH_LIMBS] = @truncate(carry);
    const shift: i32 = PH_BITS - e;
    const intmod: u32 = @intCast((getBit(&p, shift + 1) << 1) | getBit(&p, shift));
    const f0 = getBit(&p, shift - 1);
    if (f0 == 0) {
        const f = extractFrac(&p, shift - 1, false, shift);
        return .{ .r = df.mul(f, PI_2), .q = @intCast(intmod & 3) };
    }
    const comp = extractFrac(&p, shift - 1, true, shift);
    return .{ .r = df.mul(df.neg(comp), PI_2), .q = @intCast((intmod + 1) & 3) };
}

fn reduce(ab: u32) Reduced {
    const exp = (ab >> 23) & 0xFF;
    if (exp >= 127 + 20) return reduceHuge(ab);
    return reduceFast(@bitCast(ab));
}

inline fn finish(v: f32, neg: bool) u32 {
    var b: u32 = @bitCast(v);
    if (isNan(b)) b = NAN32;
    return if (neg) b ^ SIGN else b;
}

pub fn sinF32(a: u32) u32 {
    const ab = a & ~SIGN;
    const exp = (ab >> 23) & 0xFF;
    if (exp == 0xFF) return NAN32;
    if (ab == 0) return a;
    const neg = (a & SIGN) != 0;
    const red = reduce(ab);
    const v = switch (red.q) {
        0 => evalSin(red.r),
        1 => evalCos(red.r),
        2 => df.neg(evalSin(red.r)),
        3 => df.neg(evalCos(red.r)),
    };
    return finish(df.toF32(v), neg);
}

pub fn cosF32(a: u32) u32 {
    const ab = a & ~SIGN;
    const exp = (ab >> 23) & 0xFF;
    if (exp == 0xFF) return NAN32;
    if (ab == 0) return 0x3F80_0000;
    const red = reduce(ab);
    const v = switch (red.q) {
        0 => evalCos(red.r),
        1 => df.neg(evalSin(red.r)),
        2 => df.neg(evalCos(red.r)),
        3 => evalSin(red.r),
    };
    return finish(df.toF32(v), false);
}

pub fn tanF32(a: u32) u32 {
    const ab = a & ~SIGN;
    const exp = (ab >> 23) & 0xFF;
    if (exp == 0xFF) return NAN32;
    if (ab == 0) return a;
    const neg = (a & SIGN) != 0;
    const red = reduce(ab);
    const s = evalSin(red.r);
    const c = evalCos(red.r);
    const v = switch (red.q) {
        0, 2 => df.div(s, c),
        1, 3 => df.neg(df.div(c, s)),
    };
    return finish(df.toF32(v), neg);
}
