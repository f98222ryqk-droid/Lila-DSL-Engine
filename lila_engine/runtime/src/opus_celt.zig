//! Slice 14d-2b: fixed-point CELT PCM decode (mapping family 0, mono/stereo).
//! Integer-only: range decode, allocation, band quantization, TF, anti-collapse,
//! denormalise, inverse MDCT (shipped Q15 cosine table), window/overlap-add,
//! postfilter, deemphasis, pre-skip trim. No floating point in the decode path.
//!
//! The decoder streams one Opus packet at a time into a caller-owned bounded
//! PCM slice. It never allocates or stores whole-stream PCM internally.

const std = @import("std");
const range = @import("opus_range.zig");
const t = @import("opus_celt_tables.zig");

pub const Error = error{
    UnsupportedMode,
    BadPacket,
    BadChannels,
    OutputTooSmall,
};

pub fn errorName(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsupportedMode => "E_OPUS_UNSUPPORTED_MODE",
        error.BadPacket => "E_OPUS_BAD_PACKET",
        error.BadChannels => "E_OPUS_BAD_CHANNELS",
        error.OutputTooSmall => "E_OPUS_OUTPUT_TOO_SMALL",
        else => "E_OPUS_DECODE",
    };
}

/// Format "E_OPUS_UNSUPPORTED_MODE(config=N)" (or the plain name) into buf.
pub fn errorMessage(err: anyerror, config: u8, buf: []u8) []const u8 {
    if (err == error.UnsupportedMode) {
        return std.fmt.bufPrint(buf, "E_OPUS_UNSUPPORTED_MODE(config={d})", .{config}) catch "E_OPUS_UNSUPPORTED_MODE";
    }
    return errorName(err);
}

// ---------- fixed-point helpers (libopus fixed_generic semantics) ----------
inline fn w16(x: i32) i16 {
    return @bitCast(@as(u16, @truncate(@as(u32, @bitCast(x)))));
}
inline fn w32(x: i64) i32 {
    return @bitCast(@as(u32, @truncate(@as(u64, @bitCast(x)))));
}
inline fn sar(x: i32, s: u5) i32 {
    return x >> s;
}
inline fn pshr(x: i32, s: u5) i32 {
    return (x +% (@as(i32, 1) << (s - 1))) >> s;
}
inline fn shrAny(x: i32, s: i32) i32 {
    if (s > 0) return x >> @intCast(s);
    return w32(@as(i64, x) << @intCast(-s));
}
inline fn mult16(a: i16, b: i16) i32 {
    return @as(i32, a) * @as(i32, b);
}
inline fn mult16q15(a: i16, b: i16) i32 {
    return sar(mult16(a, b), 15);
}
inline fn mult16p15(a: i16, b: i16) i32 {
    return sar(mult16(a, b) +% 16384, 15);
}
inline fn mult1632q15(a: i16, b: i32) i32 {
    return w32(@as(i64, a) * @as(i64, b) >> 15);
}
inline fn mult3232q31(a: i32, b: i32) i32 {
    return w32(@as(i64, a) * @as(i64, b) >> 31);
}
inline fn fracMul16(a: i32, b: i32) i32 {
    return sar(16384 +% mult16(w16(a), w16(b)), 15);
}
inline fn saturate(x: i32, a: i32) i32 {
    if (x > a) return a;
    if (x < -a) return -a;
    return x;
}
inline fn clamp16i(x: i32) i16 {
    if (x > 32767) return 32767;
    if (x < -32768) return -32768;
    return @intCast(x);
}
fn ilog(x: u32) u6 {
    if (x == 0) return 0;
    return @intCast(32 - @clz(x));
}
fn ilog2(x: u32) i32 {
    return @as(i32, ilog(x)) - 1;
}
fn udiv(n: i32, d: i32) u32 {
    return @as(u32, @bitCast(n)) / @as(u32, @intCast(d));
}
fn udiv32(n: u32, d: u32) u32 {
    return n / d;
}
fn sudi(n: i32, d: i32) i32 {
    return @divTrunc(n, d);
}
fn modInv(x: i16) i16 {
    return w16(-@as(i32, x));
}

fn celtExp2Frac(x10: i16) i32 {
    const frac: i16 = w16(@as(i32, x10) << 4);
    var v: i16 = 10204;
    v = w16(14819 +% mult16q15(frac, v));
    v = w16(22804 +% mult16q15(frac, v));
    return w16(16383 +% mult16q15(frac, v));
}

fn celtExp2(x10in: i16) i32 {
    const x: i16 = x10in;
    const integer: i32 = sar(x, 10);
    if (integer > 14) return 0x7f000000;
    if (integer < -15) return 0;
    const sub: i16 = w16(x -% (@as(i16, @truncate(integer)) << 10));
    const frac = celtExp2Frac(sub);
    const sh = -integer - 2;
    if (sh > 0) return w32(@as(i64, frac) >> @intCast(sh));
    return w32(@as(i64, frac) << @intCast(-sh));
}

fn celtSqrt(xin: i32) i32 {
    if (xin == 0) return 0;
    if (@as(u32, @bitCast(xin)) >= 1073741824) return 32767;
    const k: i32 = (ilog2(@bitCast(xin)) >> 1) - 7;
    const x = shrAny(xin, 2 * k);
    const n: i16 = w16(x - 32768);
    const C = [_]i16{ 23175, 11561, -3011, 1699, -664 };
    var rt: i16 = C[4];
    var ci: usize = 4;
    while (ci > 0) {
        ci -= 1;
        rt = w16(@as(i32, C[ci]) +% mult16q15(n, rt));
    }
    return shrAny(@as(i32, rt), 7 - k);
}

fn celtRsqrtNorm(x: i32) i16 {
    const n: i16 = w16(x -% 32768);
    var rv: i16 = w16(6713 +% mult16q15(n, 0));
    rv = w16(-13490 +% mult16q15(n, rv));
    rv = w16(23557 +% mult16q15(n, rv));
    const r = rv;
    const r2: i16 = w16(mult16q15(r, r));
    const y: i16 = w16((((mult16q15(r2, n) +% r2) & 0xffff) -% 16384) << 1);
    var tmp: i16 = w16(mult16q15(y, 12288));
    tmp = w16(@as(i32, tmp) -% 16384);
    tmp = w16(mult16q15(y, tmp));
    return w16(@as(i32, r) +% mult16q15(r, tmp));
}

fn celtRcp(x: i32) i32 {
    const i = ilog2(@bitCast(x));
    const n: i16 = w16(shrAny(x, i - 15) - 32768);
    var r: i16 = w16(30840 +% mult16q15(-15420, n));
    var tt: i16 = w16(mult16q15(r, n));
    tt = w16(@as(i32, tt) +% (@as(i32, r) -% 32768));
    r = w16(@as(i32, r) -% mult16q15(r, tt));
    tt = w16(mult16q15(r, n));
    tt = w16(@as(i32, tt) +% (@as(i32, r) -% 32768));
    r = w16(@as(i32, r) -% (1 +% mult16q15(r, tt)));
    return shrAny(@as(i32, r), i - 16);
}

fn celtCosPi2(xin: i16) i16 {
    const x: i16 = xin;
    const x2: i16 = w16(mult16p15(x, x));
    var v: i16 = -626;
    v = w16(8277 +% mult16p15(x2, v));
    v = w16(-7651 +% mult16p15(x2, v));
    const base: i16 = w16(32767 -% x2);
    v = w16(@as(i32, base) +% mult16p15(x2, v));
    if (v > 32766) v = 32766;
    return w16(@as(i32, v) + 1);
}

fn celtCosNorm(xin: i32) i16 {
    var x: i32 = xin & 0x1ffff;
    if (x > (1 << 16)) x = (1 << 17) - x;
    if ((x & 0x7fff) != 0) {
        if (x < (1 << 15)) return celtCosPi2(w16(x));
        return modInv(celtCosPi2(w16(65536 - x)));
    }
    if ((x & 0xffff) != 0) return 0;
    if ((x & 0x1ffff) != 0) return -32767;
    return 32767;
}

fn bitexactCos(xin: i16) i16 {
    const x: i16 = xin;
    const tmp: i16 = w16((4096 + @as(i32, x) * @as(i32, x)) >> 13);
    const x2: i16 = tmp;
    var v: i16 = -626;
    v = w16(8277 +% fracMul16(v, x2));
    v = w16(-7651 +% fracMul16(x2, v));
    const x2b: i16 = w16((@as(i32, 32767) -% x2) +% fracMul16(x2, v));
    return w16(1 +% x2b);
}

fn bitexactLog2tan(isin: i32, icos: i32) i32 {
    const lc: i32 = @intCast(ilog(@bitCast(icos)));
    const ls: i32 = @intCast(ilog(@bitCast(isin)));
    const ic: i32 = w32(@as(i64, icos) << @intCast(15 - lc));
    const is: i32 = w32(@as(i64, isin) << @intCast(15 - ls));
    const a0: i32 = fracMul16(is, -2597);
    const a: i32 = fracMul16(is, a0 +% 7932);
    const b0: i32 = fracMul16(ic, -2597);
    const b: i32 = fracMul16(ic, b0 +% 7932);
    return (ls - lc) * 2048 +% a -% b;
}

// ---------- PVQ / band tools ----------
fn pvqU(n: u32, k: u32) u32 {
    const mn = @min(n, k);
    const mx = @max(n, k);
    return t.celtPvqUData[t.celtPvqURow[mn] + mx];
}
fn pvqV(n: u32, k: u32) u32 {
    if (k == 0) return 1;
    return pvqU(n, k) + pvqU(n, k + 1);
}

fn cwrsi(N: usize, K: u32, idx_in: u32, y: []i16) i32 {
    var i: u32 = idx_in;
    var yy: i32 = 0;
    var out: usize = 0;
    var n: u32 = @intCast(N);
    var k: u32 = K;
    while (n > 2) {
        if (k >= n) {
            var p: u32 = pvqU(n, k + 1);
            const s: bool = i >= p;
            if (s) i -%= p;
            const k0 = k;
            const q = pvqU(n, n);
            if (q > i) {
                k = n;
                while (true) {
                    k -= 1;
                    p = pvqU(k, n);
                    if (!(p > i)) break;
                }
            } else {
                p = pvqU(n, k);
                while (p > i) {
                    k -= 1;
                    p = pvqU(n, k);
                }
            }
            i -%= p;
            const delta: i32 = @intCast(k0 - k);
            const val: i16 = if (s) w16(-delta) else w16(delta);
            y[out] = val;
            out += 1;
            yy +%= @as(i32, val) * @as(i32, val);
        } else {
            const p = pvqU(k, n);
            const q = pvqU(k + 1, n);
            if (p <= i and i < q) {
                i -%= p;
                y[out] = 0;
                out += 1;
            } else {
                const s: bool = i >= q;
                if (s) i -%= q;
                const k0 = k;
                while (true) {
                    k -= 1;
                    const pp = pvqU(k, n);
                    if (!(pp > i)) {
                        i -%= pp;
                        break;
                    }
                }
                const delta: i32 = @intCast(k0 - k);
                const val: i16 = if (s) w16(-delta) else w16(delta);
                y[out] = val;
                out += 1;
                yy +%= @as(i32, val) * @as(i32, val);
            }
        }
        n -= 1;
    }
    // n == 2
    {
        const p: u32 = 2 * k + 1;
        const s: bool = i >= p;
        if (s) i -%= p;
        const k0 = k;
        k = (i + 1) >> 1;
        if (k != 0) i -%= (2 * k - 1);
        const delta: i32 = @intCast(k0 - k);
        const val: i16 = if (s) w16(-delta) else w16(delta);
        y[out] = val;
        out += 1;
        yy +%= @as(i32, val) * @as(i32, val);
    }
    // n == 1
    {
        const s: bool = i != 0;
        const kk: i32 = @intCast(k);
        y[out] = if (s) w16(-kk) else w16(kk);
        yy +%= @as(i32, y[out]) * @as(i32, y[out]);
    }
    return yy;
}

const BandCtx = struct {
    dec: *range.Dec,
    i: usize = 0,
    intensity: usize = 0,
    spread: i32 = 0,
    tf_change: i32 = 0,
    remaining_bits: i32 = 0,
    seed: u32 = 0,
    disable_inv: bool = false,
    avoid_split_noise: bool = false,
};

const Low = struct { arr: []i16, off: isize = 0 };

fn normaliseResidual(iy: []const i16, X: []i16, off: usize, N: usize, Ryy: i32, gain: i16) void {
    const k: i32 = ilog2(@bitCast(Ryy)) >> 1;
    const tt: i32 = shrAny(Ryy, 2 * (k - 7));
    const g: i16 = w16(mult16p15(celtRsqrtNorm(tt), gain));
    var j: usize = 0;
    while (j < N) : (j += 1) {
        X[off + j] = w16(pshr(@as(i32, g) * @as(i32, iy[j]), @intCast(k + 1)));
    }
}

fn renormaliseVector(X: []i16, off: usize, N: usize, gain: i16) void {
    var E: i32 = 1;
    var j: usize = 0;
    while (j < N) : (j += 1) {
        const v: i32 = X[off + j];
        E +%= v * v;
    }
    const k: i32 = ilog2(@bitCast(E)) >> 1;
    const tt: i32 = shrAny(E, 2 * (k - 7));
    const g: i16 = w16(mult16p15(celtRsqrtNorm(tt), gain));
    j = 0;
    while (j < N) : (j += 1) {
        X[off + j] = w16(pshr(@as(i32, g) * @as(i32, X[off + j]), @intCast(k + 1)));
    }
}

fn expRotation1(X: []i16, off: usize, length: usize, stride: usize, c: i16, s: i16) void {
    const ms = modInv(s);
    if (length <= stride) return;
    var p = off;
    var cnt: usize = length - stride;
    while (cnt > 0) : (cnt -= 1) {
        const x1: i16 = X[p];
        const x2: i16 = X[p + stride];
        X[p + stride] = w16(pshr(mult16(c, x2) +% mult16(s, x1), 15));
        X[p] = w16(pshr(mult16(c, x1) +% mult16(ms, x2), 15));
        p += 1;
    }
    if (off + length < 2 * stride + 1) return;
    var p2: isize = @as(isize, @intCast(off + length - 2 * stride - 1));
    while (p2 >= @as(isize, @intCast(off))) : (p2 -= 1) {
        const pi: usize = @intCast(p2);
        const x1: i16 = X[pi];
        const x2: i16 = X[pi + stride];
        X[pi + stride] = w16(pshr(mult16(c, x2) +% mult16(s, x1), 15));
        X[pi] = w16(pshr(mult16(c, x1) +% mult16(ms, x2), 15));
    }
}

fn celtDiv(a: i32, b: i32) i32 {
    return mult3232q31(a, celtRcp(b));
}

fn expRotation(X: []i16, off: usize, length: usize, dir: i32, stride: usize, K: u32, spread: i32) void {
    if (K == 0) return;
    if (2 * K >= length or spread == 0) return;
    const factor: i32 = t.spreadFactor[@intCast(spread - 1)];
    const denom: i32 = @as(i32, @intCast(length)) + factor * @as(i32, @intCast(K));
    const gain: i16 = w16(celtDiv(mult16(32767, @intCast(length)), denom));
    const theta: i16 = w16(mult16q15(gain, gain) >> 1);
    const c: i16 = celtCosNorm(theta);
    const s: i16 = celtCosNorm(w16(32767 -% theta));
    var stride2: usize = 0;
    if (length >= 8 * stride) {
        stride2 = 1;
        while ((stride2 * stride2 + stride2) * stride + (stride >> 2) < length) stride2 += 1;
    }
    const ln = length / stride;
    var i: usize = 0;
    while (i < stride) : (i += 1) {
        if (dir < 0) {
            if (stride2 != 0) expRotation1(X, off + i * ln, ln, stride2, s, c);
            expRotation1(X, off + i * ln, ln, 1, c, s);
        } else {
            expRotation1(X, off + i * ln, ln, 1, c, modInv(s));
            if (stride2 != 0) expRotation1(X, off + i * ln, ln, stride2, s, modInv(c));
        }
    }
}

fn fracDiv32(a: i32, b: i32) i32 {
    const shift = ilog2(@bitCast(b)) - 29;
    const aa = shrAny(a, shift);
    const bb = shrAny(b, shift);
    const rcp = w16(pshr(celtRcp(pshr(bb, 16)), 3));
    var result = mult1632q15(rcp, aa);
    const rem = pshr(aa, 2) -% mult3232q31(result, bb);
    result +%= w32(@as(i64, mult1632q15(rcp, rem)) << 2);
    if (result >= 536870912) return 2147483647;
    if (result <= -536870912) return -2147483647;
    return w32(@as(i64, result) << 2);
}

fn isqrt32(val_in: u32) u32 {
    var val = val_in;
    var g: u32 = 0;
    var bshift = @as(i32, ilog(val)) - 1;
    bshift >>= 1;
    var b: u32 = @as(u32, 1) << @intCast(bshift);
    while (bshift >= 0) : (bshift -= 1) {
        const tt: u64 = @as(u64, (g << 1) + b) << @intCast(bshift);
        if (tt <= val) {
            g += b;
            val -= @intCast(tt);
        }
        b >>= 1;
    }
    return g;
}

fn extractCollapseMask(iy: []const i16, N: usize, B: usize) u32 {
    if (B <= 1) return 1;
    const N0 = N / B;
    var cm: u32 = 0;
    var i: usize = 0;
    while (i < B) : (i += 1) {
        var tmp: i32 = 0;
        var j: usize = 0;
        while (j < N0) : (j += 1) tmp |= iy[i * N0 + j];
        if (tmp != 0) cm |= (@as(u32, 1) << @intCast(i));
    }
    return cm;
}

fn algUnquant(ctx: *BandCtx, X: []i16, off: usize, N: usize, K: u32, spread: i32, B: usize, gain: i16) u32 {
    var iy: [192]i16 = undefined;
    const idx = ctx.dec.uint(pvqV(@intCast(N), K));
    const Ryy = cwrsi(N, K, idx, iy[0..N]);
    normaliseResidual(iy[0..N], X, off, N, Ryy, gain);
    expRotation(X, off, N, -1, B, K, spread);
    return extractCollapseMask(iy[0..N], N, B);
}

fn haar1(X: []i16, off: usize, N0_in: usize, stride: usize) void {
    const N0 = N0_in >> 1;
    var i: usize = 0;
    while (i < stride) : (i += 1) {
        var j: usize = 0;
        while (j < N0) : (j += 1) {
            const idx1 = off + stride * 2 * j + i;
            const idx2 = off + stride * (2 * j + 1) + i;
            const tmp1 = mult16(23170, X[idx1]);
            const tmp2 = mult16(23170, X[idx2]);
            X[idx1] = w16(pshr(tmp1 +% tmp2, 15));
            X[idx2] = w16(pshr(tmp1 -% tmp2, 15));
        }
    }
}

fn deinterleaveHadamard(X: []i16, off: usize, N0: usize, stride: usize, hadamard: bool) void {
    const N = N0 * stride;
    var tmp: [1024]i16 = undefined;
    if (hadamard) {
        var oi: usize = 0;
        while (oi < stride) : (oi += 1) {
            const ord_i: usize = @intCast(t.orderyTable[stride - 2 + oi]);
            var j: usize = 0;
            while (j < N0) : (j += 1) tmp[ord_i * N0 + j] = X[off + j * stride + oi];
        }
    } else {
        var oi: usize = 0;
        while (oi < stride) : (oi += 1) {
            var j: usize = 0;
            while (j < N0) : (j += 1) tmp[oi * N0 + j] = X[off + j * stride + oi];
        }
    }
    @memcpy(X[off .. off + N], tmp[0..N]);
}

fn interleaveHadamard(X: []i16, off: usize, N0: usize, stride: usize, hadamard: bool) void {
    const N = N0 * stride;
    var tmp: [1024]i16 = undefined;
    if (hadamard) {
        var oi: usize = 0;
        while (oi < stride) : (oi += 1) {
            const ord_i: usize = @intCast(t.orderyTable[stride - 2 + oi]);
            var j: usize = 0;
            while (j < N0) : (j += 1) tmp[j * stride + oi] = X[off + ord_i * N0 + j];
        }
    } else {
        var oi: usize = 0;
        while (oi < stride) : (oi += 1) {
            var j: usize = 0;
            while (j < N0) : (j += 1) tmp[j * stride + oi] = X[off + oi * N0 + j];
        }
    }
    @memcpy(X[off .. off + N], tmp[0..N]);
}

fn quantBandN1(ctx: *BandCtx, X: []i16, offX: usize, Y: ?[]i16, offY: usize, lowband_out: ?Low) u32 {
    const stereo = Y != null;
    var c: usize = 0;
    while (c < (if (stereo) @as(usize, 2) else 1)) : (c += 1) {
        var sign: u32 = 0;
        if (ctx.remaining_bits >= (1 << 3)) {
            sign = ctx.dec.bits(1);
            ctx.remaining_bits -= 1 << 3;
        }
        if (c == 0) {
            X[offX] = if (sign != 0) -16384 else 16384;
        } else if (Y) |yy| {
            yy[offY] = if (sign != 0) -16384 else 16384;
        }
    }
    if (lowband_out) |lo| {
        const v: i32 = X[offX];
        lo.arr[@intCast(lo.off)] = w16(v >> 4);
    }
    return 1;
}

fn bits2pulses(LM: i32, band: usize, bits_in: i32) i32 {
    const ci: usize = @intCast(t.cacheIndex50[@intCast((LM + 1) * 21 + @as(i32, @intCast(band)))]);
    const cache = t.cacheBits50[ci..];
    var lo: i32 = 0;
    var hi: i32 = cache[0];
    const bits = bits_in - 1;
    var it: usize = 0;
    while (it < 6) : (it += 1) {
        const mid: i32 = (lo + hi + 1) >> 1;
        if (@as(i32, cache[@intCast(mid)]) >= bits) hi = mid else lo = mid;
    }
    const prev: i32 = if (lo == 0) -1 else @as(i32, cache[@intCast(lo)]);
    if (bits - prev <= @as(i32, cache[@intCast(hi)]) - bits) return lo;
    return hi;
}

fn pulses2bits(LM: i32, band: usize, q: i32) i32 {
    if (q == 0) return 0;
    const ci: usize = @intCast(t.cacheIndex50[@intCast((LM + 1) * 21 + @as(i32, @intCast(band)))]);
    return @as(i32, t.cacheBits50[ci + @as(usize, @intCast(q))]) + 1;
}

fn getPulses(i: i32) u32 {
    if (i < 8) return @intCast(i);
    const a: i32 = 8 + (i & 7);
    return @intCast(a << @intCast((i >> 3) - 1));
}

const SplitCtx = struct {
    inv: u32 = 0,
    imid: i16 = 0,
    iside: i16 = 0,
    delta: i32 = 0,
    itheta: i32 = 0,
    qalloc: i32 = 0,
};

fn computeQn(N: usize, b: i32, offset: i32, pulse_cap: i32, stereo: bool) i32 {
    var N2: i32 = @as(i32, @intCast(2 * N)) - 1;
    if (stereo and N == 2) N2 -= 1;
    var qb: i32 = sudi(b + N2 * offset, N2);
    qb = @min(b - pulse_cap - (4 << 3), qb);
    qb = @min(8 << 3, qb);
    if (qb < (1 << 3 >> 1)) return 1;
    var qn: i32 = @as(i32, t.exp2Table8[@intCast(qb & 7)]) >> @intCast(14 - (qb >> 3));
    qn = ((qn + 1) >> 1) << 1;
    return qn;
}

fn computeTheta(ctx: *BandCtx, sc: *SplitCtx, N: usize, bp: *i32, B: usize, B0: usize, LM: i32, stereo: bool, fillp: *u32) void {
    var b = bp.*;
    var fill = fillp.*;
    const i = ctx.i;
    const pulse_cap: i32 = @as(i32, t.logN400[i]) + LM * 8;
    const offset: i32 = (pulse_cap >> 1) - @as(i32, if (stereo and N == 2) 16 else 4);
    var qn = computeQn(N, b, offset, pulse_cap, stereo);
    if (stereo and i >= ctx.intensity) qn = 1;
    const tell = ctx.dec.tellFrac();
    var itheta: i32 = 0;
    var inv: u32 = 0;
    if (qn != 1) {
        if (stereo and N > 2) {
            const p0: i32 = 3;
            const x0: i32 = @divTrunc(qn, 2);
            const ft: i32 = p0 * (x0 + 1) + x0;
            const fs = @as(i32, @intCast(ctx.dec.decode(@intCast(ft))));
            var x: i32 = 0;
            if (fs < (x0 + 1) * p0) {
                x = @divTrunc(fs, p0);
            } else {
                x = x0 + 1 + (fs - (x0 + 1) * p0);
            }
            const fl: i32 = if (x <= x0) p0 * x else (x - 1 - x0) + (x0 + 1) * p0;
            const fh: i32 = if (x <= x0) p0 * (x + 1) else (x - x0) + (x0 + 1) * p0;
            ctx.dec.update(@intCast(fl), @intCast(fh), @intCast(ft));
            itheta = x;
        } else if (B0 > 1 or stereo) {
            itheta = @intCast(ctx.dec.uint(@intCast(qn + 1)));
        } else {
            const ft: i32 = ((qn >> 1) + 1) * ((qn >> 1) + 1);
            const fm = @as(i32, @intCast(ctx.dec.decode(@intCast(ft))));
            const qh: i32 = qn >> 1;
            var fl: i32 = 0;
            var fs: i32 = 0;
            if (fm < ((qh * (qh + 1)) >> 1)) {
                itheta = (@as(i32, @intCast(isqrt32(@intCast(8 * fm + 1)))) - 1) >> 1;
                fs = itheta + 1;
                fl = @divTrunc(itheta * (itheta + 1), 2);
            } else {
                itheta = (2 * (qn + 1) - @as(i32, @intCast(isqrt32(@intCast(8 * (ft - fm - 1) + 1))))) >> 1;
                fs = qn + 1 - itheta;
                fl = ft - @divTrunc((qn + 1 - itheta) * (qn + 2 - itheta), 2);
            }
            ctx.dec.update(@intCast(fl), @intCast(fl + fs), @intCast(ft));
        }
        itheta = @intCast(udiv(w32(itheta * 16384), qn));
    } else if (stereo) {
        if (b > (2 << 3) and ctx.remaining_bits > (2 << 3)) {
            inv = if (ctx.dec.bitLogp(2)) 1 else 0;
        } else inv = 0;
        if (ctx.disable_inv) inv = 0;
        itheta = 0;
    }
    const qalloc = ctx.dec.tellFrac() - tell;
    b -= qalloc;
    var imid: i16 = 0;
    var iside: i16 = 0;
    var delta: i32 = 0;
    if (itheta == 0) {
        imid = 32767;
        iside = 0;
        fill &= (@as(u32, 1) << @intCast(B)) - 1;
        delta = -16384;
    } else if (itheta == 16384) {
        imid = 0;
        iside = 32767;
        fill &= ((@as(u32, 1) << @intCast(B)) - 1) << @intCast(B);
        delta = 16384;
    } else {
        imid = bitexactCos(w16(itheta));
        iside = bitexactCos(w16(16384 - itheta));
        delta = fracMul16((@as(i32, @intCast(N)) - 1) << 7, bitexactLog2tan(iside, imid));
    }
    sc.inv = inv;
    sc.imid = imid;
    sc.iside = iside;
    sc.delta = delta;
    sc.itheta = itheta;
    sc.qalloc = qalloc;
    bp.* = b;
    fillp.* = fill;
}
fn lcgRand(seed: u32) u32 {
    return seed *% 1664525 +% 1013904223;
}

fn quantPartition(ctx: *BandCtx, X: []i16, off: usize, N_in: usize, b_in: i32, B_in: usize, lowband: ?Low, LM_in: i32, gain: i16, fill_in: u32) u32 {
    const N = N_in;
    var b = b_in;
    var B = B_in;
    var LM = LM_in;
    var fill = fill_in;
    const B0 = B;
    var cm: u32 = 0;
    var do_split = false;
    if (LM != -1 and N > 2) {
        const ci_i: i32 = t.cacheIndex50[@intCast((LM + 1) * 21 + @as(i32, @intCast(ctx.i)))];
        if (ci_i >= 0) {
            const cache = t.cacheBits50[@intCast(ci_i)..];
            if (b > @as(i32, cache[cache[0]]) + 12) do_split = true;
        }
    }
    if (do_split) {
        const N2 = N >> 1;
        const Yoff = off + N2;
        LM -= 1;
        if (B == 1) fill = (fill & 1) | (fill << 1);
        B = (B + 1) >> 1;
        var sc = SplitCtx{};
        var bp = b;
        var fp = fill;
        computeTheta(ctx, &sc, N2, &bp, B, B0, LM, false, &fp);
        b = bp;
        fill = fp;
        var delta = sc.delta;
        const itheta = sc.itheta;
        const qalloc = sc.qalloc;
        const mid: i16 = sc.imid;
        const side: i16 = sc.iside;
        if (B0 > 1 and (itheta & 0x3fff) != 0) {
            if (itheta > 8192) {
                delta -%= delta >> @intCast(4 - LM);
            } else {
                delta = @min(0, delta +% ((@as(i32, @intCast(N2)) << 3) >> @intCast(5 - LM)));
            }
        }
        var mbits: i32 = @max(0, @min(b, @divTrunc(b - delta, 2)));
        var sbits: i32 = b - mbits;
        ctx.remaining_bits -= qalloc;
        const next_lowband2: ?Low = if (lowband) |lb| Low{ .arr = lb.arr, .off = lb.off + @as(isize, @intCast(N2)) } else null;
        var rebalance = ctx.remaining_bits;
        const gain_mid: i16 = w16(mult16p15(gain, mid));
        const gain_side: i16 = w16(mult16p15(gain, side));
        if (mbits >= sbits) {
            cm = quantPartition(ctx, X, off, N2, mbits, B, lowband, LM, gain_mid, fill);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (3 << 3) and itheta != 0) sbits += rebalance - (3 << 3);
            cm |= quantPartition(ctx, X, Yoff, N2, sbits, B, next_lowband2, LM, gain_side, fill >> @intCast(B)) << @intCast(B0 >> 1);
        } else {
            cm = quantPartition(ctx, X, Yoff, N2, sbits, B, next_lowband2, LM, gain_side, fill >> @intCast(B)) << @intCast(B0 >> 1);
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (3 << 3) and itheta != 16384) mbits += rebalance - (3 << 3);
            cm |= quantPartition(ctx, X, off, N2, mbits, B, lowband, LM, gain_mid, fill);
        }
        return cm;
    }
    // no-split leaf
    var q: i32 = 0;
    if (LM >= -1) q = bits2pulses(LM, ctx.i, b);
    var curr_bits = pulses2bits(LM, ctx.i, q);
    ctx.remaining_bits -= curr_bits;
    while (ctx.remaining_bits < 0 and q > 0) {
        ctx.remaining_bits += curr_bits;
        q -= 1;
        curr_bits = pulses2bits(LM, ctx.i, q);
        ctx.remaining_bits -= curr_bits;
    }
    if (q != 0) {
        const K = getPulses(q);
        cm = algUnquant(ctx, X, off, N, K, ctx.spread, B, gain);
    } else {
        cm = 0;
        const cm_mask: u32 = (@as(u32, 1) << @intCast(B)) - 1;
        fill &= cm_mask;
        if (fill == 0) {
            var j: usize = 0;
            while (j < N) : (j += 1) X[off + j] = 0;
        } else {
            if (lowband == null) {
                var seed = ctx.seed;
                var j: usize = 0;
                while (j < N) : (j += 1) {
                    seed = lcgRand(seed);
                    X[off + j] = w16(@as(i32, @bitCast(seed)) >> 20);
                }
                ctx.seed = seed;
                cm = cm_mask;
            } else {
                var seed = ctx.seed;
                const lb = lowband.?;
                var j: usize = 0;
                while (j < N) : (j += 1) {
                    seed = lcgRand(seed);
                    const tv: i16 = if ((seed & 0x8000) != 0) 4 else -4;
                    X[off + j] = w16(@as(i32, lb.arr[@intCast(lb.off + @as(isize, @intCast(j)))]) +% tv);
                }
                ctx.seed = seed;
                cm = fill;
            }
            renormaliseVector(X, off, N, gain);
        }
    }
    return cm;
}

fn quantBand(ctx: *BandCtx, X: []i16, off: usize, N: usize, b: i32, B_in: usize, lowband_in: ?Low, LM: i32, lowband_out: ?Low, gain: i16, lowband_scratch: bool, fill_in: u32) u32 {
    if (N == 1) return quantBandN1(ctx, X, off, null, 0, lowband_out);
    var B = B_in;
    var fill = fill_in;
    var lowband = lowband_in;
    const N0 = N;
    const B0_orig = B;
    const longBlocks = (B0_orig == 1);
    var N_B: usize = udiv32(@intCast(N), @intCast(B));
    const tf_change_in = ctx.tf_change;
    var tf_change = tf_change_in;
    const recombine: usize = if (tf_change > 0) @intCast(tf_change) else 0;
    var scratch: [1024]i16 = undefined;
    if (lowband_scratch and lowband != null and (recombine != 0 or ((N_B & 1) == 0 and tf_change < 0) or B0_orig > 1)) {
        const lb = lowband.?;
        var j: usize = 0;
        while (j < N) : (j += 1) scratch[j] = lb.arr[@intCast(lb.off + @as(isize, @intCast(j)))];
        lowband = Low{ .arr = &scratch, .off = 0 };
    }
    var k: usize = 0;
    while (k < recombine) : (k += 1) {
        if (lowband) |lb| haar1(lb.arr, @intCast(lb.off), N >> @intCast(k), @as(usize, 1) << @intCast(k));
        fill = t.bitInterleaveTable[@intCast(fill & 0xF)] | (@as(u32, t.bitInterleaveTable[@intCast((fill >> 4) & 0xF)]) << 2);
    }
    B >>= @intCast(recombine);
    N_B <<= @intCast(recombine);
    var time_divide: usize = 0;
    while ((N_B & 1) == 0 and tf_change < 0) {
        if (lowband) |lb| haar1(lb.arr, @intCast(lb.off), N_B, B);
        fill |= fill << @intCast(B);
        B <<= 1;
        N_B >>= 1;
        time_divide += 1;
        tf_change += 1;
    }
    const B0 = B;
    const N_B0 = N_B;
    if (B0 > 1) {
        if (lowband) |lb| deinterleaveHadamard(lb.arr, @intCast(lb.off), N_B >> @intCast(recombine), B0 << @intCast(recombine), longBlocks);
    }
    var cm = quantPartition(ctx, X, off, N, b, B, lowband, LM, gain, fill);
    if (B0 > 1) {
        interleaveHadamard(X, off, N_B >> @intCast(recombine), B0 << @intCast(recombine), longBlocks);
    }
    var N_Br = N_B0;
    var Br = B0;
    k = 0;
    while (k < time_divide) : (k += 1) {
        Br >>= 1;
        N_Br <<= 1;
        cm |= cm >> @intCast(Br);
        haar1(X, off, N_Br, Br);
    }
    k = 0;
    while (k < recombine) : (k += 1) {
        cm = t.bitDeinterleaveTable[@intCast(cm & 0xF)];
        haar1(X, off, N0 >> @intCast(k), @as(usize, 1) << @intCast(k));
    }
    Br <<= @intCast(recombine);
    if (lowband_out) |lo| {
        const nn = celtSqrt(w32(@as(i64, @intCast(N0)) << 22));
        const n16: i16 = w16(nn);
        const arr = lo.arr;
        const o = lo.off;
        var j: usize = 0;
        while (j < N0) : (j += 1) {
            arr[@intCast(o + @as(isize, @intCast(j)))] = w16(mult16q15(n16, X[off + j]));
        }
    }
    cm &= (@as(u32, 1) << @intCast(Br)) - 1;
    return cm;
}

fn stereoMerge(X: []i16, offX: usize, Y: []i16, offY: usize, mid: i16, N: usize) void {
    var xp: i32 = 0;
    var side: i32 = 0;
    var j: usize = 0;
    while (j < N) : (j += 1) {
        const xv: i32 = X[offX + j];
        const yv: i32 = Y[offY + j];
        xp +%= xv * yv;
        side +%= yv * yv;
    }
    xp = mult1632q15(mid, xp);
    const mid2: i16 = w16(@as(i32, mid) >> 1);
    const mid2sq = mult16(mid2, mid2);
    const El = mid2sq +% side -% (2 *% xp);
    const Er = mid2sq +% side +% (2 *% xp);
    if (Er < 161061 or El < 161061) {
        j = 0;
        while (j < N) : (j += 1) Y[offY + j] = X[offX + j];
        return;
    }
    var kl = ilog2(@bitCast(El)) >> 1;
    var kr = ilog2(@bitCast(Er)) >> 1;
    const lgain: i16 = celtRsqrtNorm(shrAny(El, (kl - 7) << 1));
    const rgain: i16 = celtRsqrtNorm(shrAny(Er, (kr - 7) << 1));
    if (kl < 7) kl = 7;
    if (kr < 7) kr = 7;
    j = 0;
    while (j < N) : (j += 1) {
        const l: i16 = w16(mult16p15(mid, X[offX + j]));
        const r: i16 = Y[offY + j];
        X[offX + j] = w16(pshr(@as(i32, lgain) * @as(i32, w16(@as(i32, l) -% @as(i32, r))), @intCast(kl + 1)));
        Y[offY + j] = w16(pshr(@as(i32, rgain) * @as(i32, w16(@as(i32, l) +% @as(i32, r))), @intCast(kr + 1)));
    }
}

fn quantBandStereo(ctx: *BandCtx, X: []i16, offX: usize, Y: []i16, offY: usize, N: usize, b_in: i32, B: usize, lowband: ?Low, LM: i32, lowband_out: ?Low, lowband_scratch: bool, fill_in: u32) u32 {
    if (N == 1) return quantBandN1(ctx, X, offX, Y, offY, lowband_out);
    const orig_fill = fill_in;
    var sc = SplitCtx{};
    var bp = b_in;
    var fp = fill_in;
    computeTheta(ctx, &sc, N, &bp, B, B, LM, true, &fp);
    const b = bp;
    const fill = fp;
    const inv = sc.inv;
    const mid: i16 = sc.imid;
    const side: i16 = sc.iside;
    const delta = sc.delta;
    const itheta = sc.itheta;
    const qalloc = sc.qalloc;
    var cm: u32 = 0;
    if (N == 2) {
        var mbits = b;
        var sbits: i32 = 0;
        if (itheta != 0 and itheta != 16384) sbits = 1 << 3;
        mbits -= sbits;
        const c = itheta > 8192;
        ctx.remaining_bits -= qalloc + sbits;
        var sign: i32 = 0;
        if (sbits != 0) sign = @intCast(ctx.dec.bits(1));
        sign = 1 - 2 * sign;
        if (!c) {
            cm = quantBand(ctx, X, offX, N, mbits, B, lowband, LM, lowband_out, 32767, lowband_scratch, orig_fill);
            Y[offY] = w16(-@as(i32, sign) * @as(i32, X[offX + 1]));
            Y[offY + 1] = w16(@as(i32, sign) * @as(i32, X[offX]));
        } else {
            cm = quantBand(ctx, Y, offY, N, mbits, B, lowband, LM, lowband_out, 32767, lowband_scratch, orig_fill);
            X[offX] = w16(-@as(i32, sign) * @as(i32, Y[offY + 1]));
            X[offX + 1] = w16(@as(i32, sign) * @as(i32, Y[offY]));
        }
        var j: usize = 0;
        while (j < 2) : (j += 1) {
            X[offX + j] = w16(mult16q15(mid, X[offX + j]));
            Y[offY + j] = w16(mult16q15(side, Y[offY + j]));
            const tmpv: i16 = X[offX + j];
            X[offX + j] = w16(@as(i32, tmpv) -% @as(i32, Y[offY + j]));
            Y[offY + j] = w16(@as(i32, tmpv) +% @as(i32, Y[offY + j]));
        }
    } else {
        var mbits: i32 = @max(0, @min(b, @divTrunc(b - delta, 2)));
        var sbits: i32 = b - mbits;
        ctx.remaining_bits -= qalloc;
        var rebalance = ctx.remaining_bits;
        const gain_s: i16 = w16(mult16p15(32767, side));
        if (mbits >= sbits) {
            cm = quantBand(ctx, X, offX, N, mbits, B, lowband, LM, lowband_out, 32767, lowband_scratch, fill);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (3 << 3) and itheta != 0) sbits += rebalance - (3 << 3);
            cm |= quantBand(ctx, Y, offY, N, sbits, B, null, LM, null, gain_s, false, fill >> @intCast(B));
        } else {
            cm = quantBand(ctx, Y, offY, N, sbits, B, null, LM, null, gain_s, false, fill >> @intCast(B));
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (3 << 3) and itheta != 16384) mbits += rebalance - (3 << 3);
            cm |= quantBand(ctx, X, offX, N, mbits, B, lowband, LM, lowband_out, 32767, lowband_scratch, fill);
        }
        stereoMerge(X, offX, Y, offY, mid, N);
    }
    if (inv != 0) {
        var j: usize = 0;
        while (j < N) : (j += 1) Y[offY + j] = w16(-@as(i32, Y[offY + j]));
    }
    return cm;
}

// ---------- TF / allocation / energies ----------
fn tfDecode(start: usize, end: usize, isTransient: bool, tf_res: []i32, LM: i32, dec: *range.Dec) void {
    const budget_in = @as(i32, @intCast(dec.storage)) * 8;
    var budget = budget_in;
    var tell = dec.tell();
    var logp: u5 = if (isTransient) 2 else 4;
    const tf_select_rsv = LM > 0 and tell + @as(i32, logp) + 1 <= budget;
    if (tf_select_rsv) budget -= 1;
    var tf_changed: i32 = 0;
    var curr: i32 = 0;
    var i = start;
    while (i < end) : (i += 1) {
        if (tell + @as(i32, logp) <= budget) {
            const b = dec.bitLogp(logp);
            if (b) curr ^= 1;
            tell = dec.tell();
            tf_changed |= curr;
        }
        tf_res[i] = curr;
        logp = if (isTransient) 4 else 5;
    }
    var tf_select: i32 = 0;
    const ti: usize = @as(usize, @intCast(LM * 8 + (if (isTransient) @as(i32, 4) else 0) + tf_changed));
    if (tf_select_rsv and t.tfSelectTable[ti] != t.tfSelectTable[ti + 2]) {
        tf_select = if (dec.bitLogp(1)) 1 else 0;
    }
    i = start;
    while (i < end) : (i += 1) {
        const idx: usize = @intCast(LM * 8 + (if (isTransient) @as(i32, 4) else 0) + 2 * tf_select + tf_res[i]);
        tf_res[i] = t.tfSelectTable[idx];
    }
}

const AllocResult = struct {
    coded_bands: usize,
    pulses: [21]i32,
    ebits: [21]i32,
    fine_priority: [21]i32,
    balance: i32,
    intensity: usize,
    dual_stereo: bool,
};

fn interpBits2pulses(start: usize, end: usize, skip_start: usize, bits1_in: [21]i32, bits2_in: [21]i32, thresh_in: [21]i32, cap_in: [21]i32, total_in: i32, skip_rsv_in: i32, intensity_rsv_in: i32, dual_stereo_rsv_in: i32, C: usize, LM: i32, dec: *range.Dec) AllocResult {
    const bits1 = bits1_in;
    const bits2 = bits2_in;
    const thresh = thresh_in;
    const cap = cap_in;
    var total = total_in;
    const skip_rsv = skip_rsv_in;
    var intensity_rsv = intensity_rsv_in;
    var dual_stereo_rsv = dual_stereo_rsv_in;
    const alloc_floor: i32 = @as(i32, @intCast(C)) << 3;
    const stereo = C > 1;
    const logM: i32 = LM << 3;
    var psum: i32 = 0;
    var lo: i32 = 0;
    var hi: i32 = 1 << 6;
    var it: usize = 0;
    while (it < 6) : (it += 1) {
        const mid: i32 = (lo + hi) >> 1;
        psum = 0;
        var done = false;
        var j: isize = @as(isize, @intCast(end)) - 1;
        while (j >= @as(isize, @intCast(start))) : (j -= 1) {
            const ju: usize = @intCast(j);
            const tmp = bits1[ju] + ((mid * bits2[ju]) >> 6);
            if (tmp >= thresh[ju] or done) {
                done = true;
                psum += @min(tmp, cap[ju]);
            } else {
                if (tmp >= alloc_floor) psum += alloc_floor;
            }
        }
        if (psum > total) hi = mid else lo = mid;
    }
    psum = 0;
    var done = false;
    var bits = [_]i32{0} ** 21;
    var j: isize = @as(isize, @intCast(end)) - 1;
    while (j >= @as(isize, @intCast(start))) : (j -= 1) {
        const ju: usize = @intCast(j);
        var tmp = bits1[ju] + ((lo * bits2[ju]) >> 6);
        if (tmp < thresh[ju] and !done) {
            tmp = if (tmp >= alloc_floor) alloc_floor else 0;
        } else done = true;
        tmp = @min(tmp, cap[ju]);
        bits[ju] = tmp;
        psum += tmp;
    }
    var coded_bands = end;
    while (true) {
        const jj: usize = coded_bands - 1;
        if (jj <= skip_start) {
            total += skip_rsv;
            break;
        }
        var left = total - psum;
        const width_all: i32 = @as(i32, t.eBands[coded_bands]) - @as(i32, t.eBands[start]);
        var percoeff: i32 = 0;
        if (left >= 0) percoeff = @intCast(udiv(left, width_all)) else percoeff = -@as(i32, @intCast(udiv(-left, width_all)));
        left -= width_all * percoeff;
        const rem = @max(left - (@as(i32, t.eBands[jj]) - @as(i32, t.eBands[start])), 0);
        const band_width: i32 = @as(i32, t.eBands[coded_bands]) - @as(i32, t.eBands[jj]);
        var band_bits = bits[jj] + percoeff * band_width + rem;
        if (band_bits >= @max(thresh[jj], alloc_floor + (1 << 3))) {
            if (dec.bitLogp(1)) break;
            psum += 1 << 3;
            band_bits -= 1 << 3;
        }
        psum -= bits[jj] + intensity_rsv;
        if (intensity_rsv > 0) intensity_rsv = t.log2FracTable[jj - start];
        psum += intensity_rsv;
        if (band_bits >= alloc_floor) {
            psum += alloc_floor;
            bits[jj] = alloc_floor;
        } else bits[jj] = 0;
        coded_bands -= 1;
    }
    var intensity: usize = 0;
    if (intensity_rsv > 0) {
        intensity = start + dec.uint(@intCast(coded_bands + 1 - start));
    } else intensity = 0;
    if (intensity <= start) {
        total += dual_stereo_rsv;
        dual_stereo_rsv = 0;
    }
    var dual_stereo = false;
    if (dual_stereo_rsv > 0) dual_stereo = dec.bitLogp(1);
    var left = total - psum;
    const width_all: i32 = @as(i32, t.eBands[coded_bands]) - @as(i32, t.eBands[start]);
    var percoeff: i32 = 0;
    if (left >= 0) percoeff = @intCast(udiv(left, width_all)) else percoeff = -@as(i32, @intCast(udiv(-left, width_all)));
    left -= width_all * percoeff;
    var j2 = start;
    while (j2 < coded_bands) : (j2 += 1) {
        bits[j2] += percoeff * (@as(i32, t.eBands[j2 + 1]) - @as(i32, t.eBands[j2]));
    }
    j2 = start;
    while (j2 < coded_bands) : (j2 += 1) {
        const bw: i32 = @as(i32, t.eBands[j2 + 1]) - @as(i32, t.eBands[j2]);
        const tmp = @min(left, bw);
        bits[j2] += tmp;
        left -= tmp;
    }
    var balance: i32 = 0;
    var ebits = [_]i32{0} ** 21;
    var fine_priority = [_]i32{0} ** 21;
    j2 = start;
    while (j2 < coded_bands) : (j2 += 1) {
        const N0: i32 = @as(i32, t.eBands[j2 + 1]) - @as(i32, t.eBands[j2]);
        const NN: i32 = N0 << @intCast(LM);
        const bit = bits[j2] + balance;
        var excess: i32 = 0;
        if (NN > 1) {
            excess = @max(bit - cap[j2], 0);
            bits[j2] = bit - excess;
            var den: i32 = @as(i32, @intCast(C)) * NN;
            if (C == 2 and NN > 2 and !dual_stereo and j2 < intensity) den += 1;
            const NClogN: i32 = den * (@as(i32, t.logN400[j2]) + logM);
            var offset: i32 = (NClogN >> 1) - den * 21;
            if (NN == 2) offset += (den << 3) >> 2;
            if (bits[j2] + offset < (den * 2 << 3)) {
                offset += NClogN >> 2;
            } else if (bits[j2] + offset < (den * 3 << 3)) {
                offset += NClogN >> 3;
            }
            const eb: i32 = @max(0, bits[j2] + offset + (den << 2));
            ebits[j2] = @intCast(udiv(eb, den) >> 3);
            if (@as(i32, @intCast(C)) * ebits[j2] > (bits[j2] >> 3)) {
                ebits[j2] = bits[j2] >> @intCast(if (stereo) @as(i32, 1) else 0) >> 3;
            }
            ebits[j2] = @min(ebits[j2], 8);
            fine_priority[j2] = if (ebits[j2] * (den << 3) >= bits[j2] + offset) 1 else 0;
            bits[j2] -= @as(i32, @intCast(C)) * ebits[j2] << 3;
        } else {
            excess = @max(0, bit - (@as(i32, @intCast(C)) << 3));
            bits[j2] = bit - excess;
            ebits[j2] = 0;
            fine_priority[j2] = 1;
        }
        if (excess > 0) {
            const extra_fine = @min(excess >> @intCast((if (stereo) @as(i32, 1) else 0) + 3), 8 - ebits[j2]);
            ebits[j2] += extra_fine;
            const extra_bits: i32 = extra_fine * @as(i32, @intCast(C)) << 3;
            fine_priority[j2] = if (extra_bits >= excess - balance) 1 else 0;
            excess -= extra_bits;
        }
        balance = excess;
    }
    var j3 = coded_bands;
    while (j3 < end) : (j3 += 1) {
        ebits[j3] = bits[j3] >> @intCast(if (stereo) @as(i32, 1) else 0) >> 3;
        bits[j3] = 0;
        fine_priority[j3] = if (ebits[j3] < 1) 1 else 0;
    }
    return .{ .coded_bands = coded_bands, .pulses = bits, .ebits = ebits, .fine_priority = fine_priority, .balance = balance, .intensity = intensity, .dual_stereo = dual_stereo };
}
fn computeAllocation(start: usize, end: usize, offsets: [21]i32, cap: [21]i32, alloc_trim: i32, total_in: i32, C: usize, LM: i32, dec: *range.Dec) AllocResult {
    var total: i32 = @max(total_in, 0);
    const skip_rsv: i32 = if (total >= (1 << 3)) (1 << 3) else 0;
    total -= skip_rsv;
    var intensity_rsv: i32 = 0;
    var dual_stereo_rsv: i32 = 0;
    if (C == 2) {
        intensity_rsv = t.log2FracTable[end - start];
        if (intensity_rsv > total) {
            intensity_rsv = 0;
        } else {
            total -= intensity_rsv;
            dual_stereo_rsv = if (total >= (1 << 3)) (1 << 3) else 0;
            total -= dual_stereo_rsv;
        }
    }
    var bits1 = [_]i32{0} ** 21;
    var bits2 = [_]i32{0} ** 21;
    var thresh = [_]i32{0} ** 21;
    var trim_offset = [_]i32{0} ** 21;
    var j = start;
    while (j < end) : (j += 1) {
        const w: i32 = @as(i32, t.eBands[j + 1]) - @as(i32, t.eBands[j]);
        thresh[j] = @max(@as(i32, @intCast(C)) << 3, ((3 * w) << @intCast(LM) << 3) >> 4);
        trim_offset[j] = w32(@as(i64, @intCast(C)) * w * (alloc_trim - 5 - LM) * @as(i64, @intCast(end - j - 1)) * (@as(i64, 1) << @intCast(LM + 3))) >> 6;
        if ((w << @intCast(LM)) == 1) trim_offset[j] -= @as(i32, @intCast(C)) << 3;
    }
    var lo: i32 = 1;
    var hi: i32 = 10;
    while (lo <= hi) {
        const mid: i32 = (lo + hi) >> 1;
        var done = false;
        var psum: i32 = 0;
        var jj: isize = @as(isize, @intCast(end)) - 1;
        while (jj >= @as(isize, @intCast(start))) : (jj -= 1) {
            const ju: usize = @intCast(jj);
            const w: i32 = @as(i32, t.eBands[ju + 1]) - @as(i32, t.eBands[ju]);
            var bitsj: i32 = @intCast((@as(u32, @intCast(C * @as(usize, @intCast(w)))) * t.bandAllocation[@intCast(mid * 21 + @as(i32, @intCast(ju)))] << @intCast(LM)) >> 2);
            if (bitsj > 0) bitsj = @max(0, bitsj + trim_offset[ju]);
            bitsj += offsets[ju];
            if (bitsj >= thresh[ju] or done) {
                done = true;
                psum += @min(bitsj, cap[ju]);
            } else {
                if (bitsj >= @as(i32, @intCast(C)) << 3) psum += @as(i32, @intCast(C)) << 3;
            }
        }
        if (psum > total) hi = mid - 1 else lo = mid + 1;
    }
    hi = lo;
    lo -= 1;
    j = start;
    while (j < end) : (j += 1) {
        const w: i32 = @as(i32, t.eBands[j + 1]) - @as(i32, t.eBands[j]);
        var b1: i32 = if (lo >= 0) @intCast((@as(u32, @intCast(C * @as(usize, @intCast(w)))) * t.bandAllocation[@intCast(@max(lo, 0) * 21 + @as(i32, @intCast(j)))] << @intCast(LM)) >> 2) else 0;
        var b2: i32 = if (hi >= 11) cap[j] else if (hi >= 0) @intCast((@as(u32, @intCast(C * @as(usize, @intCast(w)))) * t.bandAllocation[@intCast(hi * 21 + @as(i32, @intCast(j)))] << @intCast(LM)) >> 2) else 0;
        if (b1 > 0) b1 = @max(0, b1 + trim_offset[j]);
        if (b2 > 0) b2 = @max(0, b2 + trim_offset[j]);
        if (lo > 0) b1 += offsets[j];
        b2 += offsets[j];
        if (offsets[j] > 0) {
            // skip_start tracks the last offset band; interp uses j value through skip_start ref
        }
        b2 = @max(0, b2 - b1);
        bits1[j] = b1;
        bits2[j] = b2;
    }
    var skip_start_eff = start;
    j = start;
    while (j < end) : (j += 1) {
        if (offsets[j] > 0) skip_start_eff = j;
    }
    return interpBits2pulses(start, end, skip_start_eff, bits1, bits2, thresh, cap, total, skip_rsv, intensity_rsv, dual_stereo_rsv, C, LM, dec);
}

fn unquantCoarseEnergy(st: *CeltState, start: usize, end: usize, intra: bool, dec: *range.Dec, C: usize, LM: i32) void {
    const probs = t.eProbModel[@intCast((LM * 2 + (if (intra) @as(i32, 1) else 0)) * 42)..];
    var prev = [_]i32{ 0, 0 };
    const coef: i16 = if (intra) 0 else (if (LM >= 3) 16384 else t.predCoefQ15[@intCast(LM)]);
    const beta: i16 = if (intra) t.betaIntraQ15[0] else (if (LM >= 3) 6554 else t.betaCoefQ15[@intCast(LM)]);
    const budget: i32 = @as(i32, @intCast(dec.storage)) * 8;
    var i = start;
    while (i < end) : (i += 1) {
        var c: usize = 0;
        while (c < C) : (c += 1) {
            const tell = dec.tell();
            var qi: i32 = 0;
            if (budget - tell >= 15) {
                const pi: usize = 2 * (if (i < 20) i else 20);
                qi = dec.laplace(@as(u32, probs[pi]) << 7, @as(u32, probs[pi + 1]) << 6);
            } else if (budget - tell >= 2) {
                qi = @intCast(dec.icdf(&t.smallEnergyIcdf, 2));
                qi = (qi >> 1) ^ (-(qi & 1));
            } else if (budget - tell >= 1) {
                qi = if (dec.bitLogp(1)) -1 else 0;
            } else qi = -1;
            const q: i32 = w32(@as(i64, qi) << 10);
            const idx = i + c * 21;
            var old_e: i32 = st.oldEB[idx];
            if (old_e < -(9 << 10)) old_e = -(9 << 10);
            st.oldEB[idx] = w16(old_e);
            var tmp: i32 = pshr(mult16(coef, w16(old_e)), 8) +% prev[c] +% w32(@as(i64, q) << 7);
            tmp = @max(-(28 << 17), tmp);
            st.oldEB[idx] = w16(pshr(tmp, 7));
            prev[c] = prev[c] +% w32(@as(i64, q) << 7) -% mult16(beta, w16(pshr(q, 8)));
        }
    }
}

fn unquantFineEnergy(st: *CeltState, start: usize, end: usize, fine_quant: [21]i32, dec: *range.Dec, C: usize) void {
    var i = start;
    while (i < end) : (i += 1) {
        if (fine_quant[i] <= 0) continue;
        var c: usize = 0;
        while (c < C) : (c += 1) {
            const q2 = dec.bits(@intCast(fine_quant[i]));
            const shifted = w32((@as(i64, q2) << 10) + 512);
            const shr = w16(shifted >> @intCast(fine_quant[i]));
            const idx = i + c * 21;
            st.oldEB[idx] = w16(@as(i32, st.oldEB[idx]) +% (@as(i32, shr) -% 512));
        }
    }
}

fn unquantEnergyFinalise(st: *CeltState, start: usize, end: usize, fine_quant: [21]i32, fine_priority: [21]i32, bits_left_in: i32, dec: *range.Dec, C: usize) void {
    var bits_left = bits_left_in;
    var prio: i32 = 0;
    while (prio < 2) : (prio += 1) {
        var i = start;
        while (i < end and bits_left >= @as(i32, @intCast(C))) : (i += 1) {
            if (fine_quant[i] >= 8 or fine_priority[i] != prio) continue;
            var c: usize = 0;
            while (c < C) : (c += 1) {
                const q2 = dec.bits(1);
                const base: i16 = w16((@as(i32, @intCast(q2)) << 10) - 512);
                const off = w16(@as(i32, base) >> @intCast(fine_quant[i] + 1));
                const idx = i + c * 21;
                st.oldEB[idx] = w16(@as(i32, st.oldEB[idx]) +% off);
                bits_left -= 1;
            }
        }
    }
}

fn antiCollapse(st: *CeltState, X: []i16, Y: []i16, collapse_masks: []u8, LM: i32, C: usize, size: usize, start: usize, end: usize, pulses: [21]i32, seed_in: u32) u32 {
    _ = size;
    var seed = seed_in;
    var i = start;
    while (i < end) : (i += 1) {
        const N0: usize = @intCast(@as(i32, t.eBands[i + 1]) - @as(i32, t.eBands[i]));
        const w: i32 = @intCast(N0);
        const depth: i32 = @intCast(udiv(1 + pulses[i], w) >> @intCast(LM));
        const th32 = w32(@as(i64, celtExp2(w16(-(@as(i32, depth) << 7)))) >> 1);
        const thresh: i32 = mult1632q15(16384, @min(32767, th32));
        var tt: i32 = @intCast(N0 << @intCast(LM));
        const shift: i32 = ilog2(@bitCast(tt)) >> 1;
        tt = w32(@as(i64, tt) << @intCast((7 - shift) << 1));
        const sqrt1: i16 = celtRsqrtNorm(tt);
        var c: usize = 0;
        while (c < C) : (c += 1) {
            const idx = i + c * 21;
            var prev1: i16 = st.oldLogE[idx];
            var prev2: i16 = st.oldLogE2[idx];
            if (C == 1) {
                prev1 = @max(prev1, st.oldLogE[21 + i]);
                prev2 = @max(prev2, st.oldLogE2[21 + i]);
            }
            var ediff: i32 = @as(i32, st.oldEB[idx]) - @as(i32, @min(prev1, prev2));
            ediff = @max(0, ediff);
            var rr: i16 = 0;
            if (ediff < 16384) {
                const r32 = w32(@as(i64, celtExp2(w16(-ediff))) >> 1);
                rr = w16(2 * @min(16383, r32));
            } else rr = 0;
            if (LM == 3) rr = w16(sar(mult16(23170, w16(@min(23169, @as(i32, rr)))), 14));
            rr = w16(@min(thresh, @as(i32, rr)) >> 1);
            rr = w16(mult16q15(sqrt1, rr));
            rr = w16(@as(i32, rr) >> @intCast(shift));
            const chX = if (c == 0) X else Y;
            const base: usize = @as(usize, @intCast((@as(i32, t.eBands[i])) << @intCast(LM)));
            var renorm = false;
            var k: usize = 0;
            while (k < (@as(usize, 1) << @intCast(LM))) : (k += 1) {
                if ((collapse_masks[i * C + c] & (@as(u8, 1) << @intCast(k))) == 0) {
                    var j: usize = 0;
                    while (j < N0) : (j += 1) {
                        seed = lcgRand(seed);
                        chX[base + (j << @intCast(LM)) + k] = if ((seed & 0x8000) != 0) rr else modInv(rr);
                    }
                    renorm = true;
                }
            }
            if (renorm) renormaliseVector(chX, base, N0 << @intCast(LM), 32767);
        }
    }
    return seed;
}

fn denormaliseBands(X: []const i16, freq: []i32, oldEB: []const i16, start_in: usize, end_in: usize, M: usize, silence: bool) void {
    const N = 120 * M;
    var start = start_in;
    var end = end_in;
    @memset(freq[0..N], 0);
    if (silence) {
        start = 0;
        end = 0;
    }
    var i = start;
    while (i < end) : (i += 1) {
        const mean: i32 = @as(i32, t.eMeansQ4[i]) << 6;
        var lg: i32 = @as(i32, oldEB[i]) + mean;
        if (lg > 32767) lg = 32767;
        if (lg < -32768) lg = -32768;
        const lg16: i16 = w16(lg);
        var shift: i32 = 16 - (lg16 >> 10);
        var g: i32 = 0;
        if (shift > 31) {
            shift = 0;
            g = 0;
        } else {
            const frac = w16(lg16 & 1023);
            g = celtExp2Frac(frac);
        }
        var j = M * @as(usize, @intCast(t.eBands[i]));
        const bend = M * @as(usize, @intCast(t.eBands[i + 1]));
        if (shift < 0) {
            if (shift <= -2) {
                g = 16384;
                shift = -2;
            }
            while (j < bend) : (j += 1) {
                const prod = mult16(X[j], w16(g));
                freq[j] = w32(@as(i64, prod) << @intCast(-shift));
            }
        } else {
            while (j < bend) : (j += 1) {
                const prod = mult16(X[j], w16(g));
                freq[j] = prod >> @intCast(shift);
            }
        }
    }
}

fn mdctBackward(freq: []const i32, B: usize, NB: usize, mem: []i32, outoff: usize) void {
    const N2 = NB;
    const factor: u32 = @intCast(960 / N2);
    var b: usize = 0;
    while (b < B) : (b += 1) {
        const o = outoff + NB * b;
        var p: usize = 0;
        while (p < N2) : (p += 1) {
            var sum: i64 = 0;
            var k: usize = 0;
            while (k < N2) : (k += 1) {
                const ck: i32 = if (B <= 1) freq[k] else freq[b + B * k];
                const idx0: u64 = @as(u64, 2 * p + 1) * @as(u64, 2 * k + 1) * factor;
                var m: u32 = @intCast(idx0 % 7680);
                if (m > 3840) m = 7680 - m;
                sum += @as(i64, ck) * @as(i64, t.cosMdctQ15[m]);
            }
            const raw = -w32((sum + 16384) >> 15);
            mem[o + 60 + (N2 - 1 - p)] = raw;
        }
    }
    b = 0;
    while (b < B) : (b += 1) {
        const o = outoff + NB * b;
        var ii: usize = 0;
        while (ii < 60) : (ii += 1) {
            const x1: i32 = mem[o + 119 - ii];
            const x2: i32 = mem[o + ii];
            const wp1: i32 = t.window120Q15[ii];
            const wp2: i32 = t.window120Q15[119 - ii];
            const new_lo = w32(@as(i64, wp2) * @as(i64, x2) >> 15) -% w32(@as(i64, wp1) * @as(i64, x1) >> 15);
            const new_hi = w32(@as(i64, wp1) * @as(i64, x2) >> 15) +% w32(@as(i64, wp2) * @as(i64, x1) >> 15);
            mem[o + ii] = new_lo;
            mem[o + 119 - ii] = new_hi;
        }
    }
}
const CeltState = struct {
    oldEB: [42]i16 = [_]i16{0} ** 42,
    oldLogE: [42]i16 = [_]i16{-28672} ** 42,
    oldLogE2: [42]i16 = [_]i16{-28672} ** 42,
    mem: [2][2168]i32 = [_][2168]i32{[_]i32{0} ** 2168} ** 2,
    deemph: [2]i32 = .{ 0, 0 },
    rng: u32 = 0,
    pf_period: i32 = 0,
    pf_period_old: i32 = 0,
    pf_gain: i16 = 0,
    pf_gain_old: i16 = 0,
    pf_tap: i32 = 0,
    pf_tap_old: i32 = 0,
    last_config: u8 = 0,
};

fn combFilter(mem: []i32, xoff: usize, T0_in: i32, T1_in: i32, N: usize, g0: i16, g1: i16, tap0_in: i32, tap1_in: i32, overlap_in: usize) void {
    if (g0 == 0 and g1 == 0) return;
    const gains = [_][3]i16{
        .{ 10048, 7112, 4248 },
        .{ 15200, 8784, 0 },
        .{ 26208, 3280, 0 },
    };
    const T0: isize = @max(T0_in, 15);
    const T1: isize = @max(T1_in, 15);
    const tap0: usize = @intCast(tap0_in);
    const tap1: usize = @intCast(tap1_in);
    const g00: i16 = w16(mult16p15(g0, gains[tap0][0]));
    const g01: i16 = w16(mult16p15(g0, gains[tap0][1]));
    const g02: i16 = w16(mult16p15(g0, gains[tap0][2]));
    const g10: i16 = w16(mult16p15(g1, gains[tap1][0]));
    const g11: i16 = w16(mult16p15(g1, gains[tap1][1]));
    const g12: i16 = w16(mult16p15(g1, gains[tap1][2]));
    const xo: isize = @intCast(xoff);
    var x1: i32 = mem[@intCast(xo - T1 + 1)];
    var x2: i32 = mem[@intCast(xo - T1)];
    var x3: i32 = mem[@intCast(xo - T1 - 1)];
    var x4: i32 = mem[@intCast(xo - T1 - 2)];
    var overlap = overlap_in;
    if (g0 == g1 and T0 == T1 and tap0 == tap1) overlap = 0;
    var i: usize = 0;
    while (i < overlap) : (i += 1) {
        const x0: i32 = mem[@intCast(xo + @as(isize, @intCast(i)) - T1 + 2)];
        const fq: i16 = w16(mult16q15(w16(t.window120Q15[i]), w16(t.window120Q15[i])));
        const g0f: i16 = w16(32767 -% @as(i32, fq));
        var val: i32 = mem[@intCast(xo + @as(isize, @intCast(i)))];
        val +%= mult1632q15(w16(mult16q15(g0f, g00)), mem[@intCast(xo + @as(isize, @intCast(i)) - T0)]);
        val +%= mult1632q15(w16(mult16q15(g0f, g01)), w32(@as(i64, mem[@intCast(xo + @as(isize, @intCast(i)) - T0 + 1)]) + mem[@intCast(xo + @as(isize, @intCast(i)) - T0 - 1)]));
        val +%= mult1632q15(w16(mult16q15(g0f, g02)), w32(@as(i64, mem[@intCast(xo + @as(isize, @intCast(i)) - T0 + 2)]) + mem[@intCast(xo + @as(isize, @intCast(i)) - T0 - 2)]));
        val +%= mult1632q15(w16(mult16q15(fq, g10)), x2);
        val +%= mult1632q15(w16(mult16q15(fq, g11)), w32(@as(i64, x1) + x3));
        val +%= mult1632q15(w16(mult16q15(fq, g12)), w32(@as(i64, x0) + x4));
        mem[@intCast(xo + @as(isize, @intCast(i)))] = saturate(val, 300000000);
        x4 = x3;
        x3 = x2;
        x2 = x1;
        x1 = x0;
    }
    if (g1 == 0) return;
    i = overlap;
    while (i < N) : (i += 1) {
        const x0: i32 = mem[@intCast(xo + @as(isize, @intCast(i)) - T1 + 2)];
        var val: i32 = mem[@intCast(xo + @as(isize, @intCast(i)))];
        val +%= mult1632q15(g10, x2);
        val +%= mult1632q15(g11, w32(@as(i64, x1) + x3));
        val +%= mult1632q15(g12, w32(@as(i64, x0) + x4));
        mem[@intCast(xo + @as(isize, @intCast(i)))] = saturate(val, 300000000);
        x4 = x3;
        x3 = x2;
        x2 = x1;
        x1 = x0;
    }
}

fn decodeCeltFrame(st: *CeltState, data: []const u8, config: u8, stereo_flag: bool, frame_out: *[2][960]i16) !usize {
    if (config < 16) {
        st.last_config = config;
        return error.UnsupportedMode;
    }
    st.last_config = config;
    const LM: i32 = @intCast(config & 3);
    const M: usize = @as(usize, 1) << @intCast(LM);
    const N: usize = 120 * M;
    const C: usize = if (stereo_flag) 2 else 1;
    const start: usize = 0;
    const end: usize = 21;
    const total_bits: i32 = @as(i32, @intCast(data.len)) * 8;
    var dec = range.Dec.init(data);
    if (C == 1) {
        var oi: usize = 0;
        while (oi < 21) : (oi += 1) {
            st.oldEB[oi] = @max(st.oldEB[oi], st.oldEB[21 + oi]);
        }
    }
    var tell = dec.tell();
    var silence = false;
    if (tell >= total_bits) silence = true else if (tell == 1) silence = dec.bitLogp(15);
    if (silence) {
        const cur = dec.tell();
        dec.nbits_total += total_bits - cur;
    }
    var post_gain: i16 = 0;
    var post_pitch: i32 = 0;
    var post_tap: i32 = 0;
    if (start == 0 and dec.tell() + 16 <= total_bits) {
        if (dec.bitLogp(1)) {
            const octave = dec.uint(6);
            const nb: u5 = @intCast(4 + octave);
            post_pitch = (@as(i32, 16) << @intCast(octave)) + @as(i32, @intCast(dec.bits(nb))) - 1;
            const qg = dec.bits(3);
            if (dec.tell() + 2 <= total_bits) post_tap = @intCast(dec.icdf(&t.tapsetIcdf, 2));
            post_gain = w16(3072 * (@as(i32, @intCast(qg)) + 1));
        }
        tell = dec.tell();
    } else tell = dec.tell();
    var is_transient = false;
    if (LM > 0 and tell + 3 <= total_bits) {
        is_transient = dec.bitLogp(3);
        tell = dec.tell();
    }
    const intra_ener = if (tell + 3 <= total_bits) dec.bitLogp(3) else false;
    unquantCoarseEnergy(st, start, end, intra_ener, &dec, C, LM);
    var tf_res = [_]i32{0} ** 21;
    tfDecode(start, end, is_transient, &tf_res, LM, &dec);
    tell = dec.tell();
    var spread_decision: i32 = 2;
    if (tell + 4 <= total_bits) spread_decision = @intCast(dec.icdf(&t.spreadIcdf, 5));
    var cap = [_]i32{0} ** 21;
    {
        var ci: usize = 0;
        while (ci < 21) : (ci += 1) {
            const width: i32 = @as(i32, t.eBands[ci + 1]) - @as(i32, t.eBands[ci]);
            const nwidth: i32 = width << @intCast(LM);
            const capidx: usize = 21 * @as(usize, @intCast(2 * LM + @as(i32, @intCast(C)) - 1)) + ci;
            cap[ci] = ((@as(i32, t.cacheCaps50[capidx]) + 64) * @as(i32, @intCast(C)) * nwidth) >> 2;
        }
    }
    var offsets = [_]i32{0} ** 21;
    var dynalloc_logp: i32 = 6;
    var total_bits_q: i32 = total_bits << 3;
    var tellq = dec.tellFrac();
    var i: usize = start;
    while (i < end) : (i += 1) {
        const width: i32 = @as(i32, @intCast(C)) * (@as(i32, t.eBands[i + 1]) - @as(i32, t.eBands[i])) * (@as(i32, 1) << @intCast(LM));
        const quanta: i32 = @min(width << 3, @max(6 << 3, width));
        var dynalloc_loop_logp = dynalloc_logp;
        var boost: i32 = 0;
        while (tellq + (dynalloc_loop_logp << 3) < total_bits_q and boost < cap[i]) {
            const flag = dec.bitLogp(@intCast(dynalloc_loop_logp));
            tellq = dec.tellFrac();
            if (!flag) break;
            boost += quanta;
            total_bits_q -= quanta;
            dynalloc_loop_logp = 1;
        }
        offsets[i] = boost;
        if (boost > 0) dynalloc_logp = @max(2, dynalloc_logp - 1);
    }
    const alloc_trim: i32 = if (tellq + (6 << 3) <= total_bits_q) @intCast(dec.icdf(&t.trimIcdf, 7)) else 5;
    var bits: i32 = ((@as(i32, @intCast(data.len)) * 8) << 3) - dec.tellFrac() - 1;
    const anti_rsv: i32 = if (is_transient and LM >= 2 and bits >= ((LM + 2) << 3)) (1 << 3) else 0;
    bits -= anti_rsv;
    const alloc = computeAllocation(start, end, offsets, cap, alloc_trim, bits, C, LM, &dec);
    unquantFineEnergy(st, start, end, alloc.ebits, &dec, C);
    // Move the synthesis history left before writing this frame.
    var ch: usize = 0;
    while (ch < C) : (ch += 1) {
        std.mem.copyForwards(i32, st.mem[ch][0 .. 2168 - N], st.mem[ch][N..2168]);
    }
    const outoff: usize = 2048 - N;
    var X = [_]i16{0} ** 960;
    var Y = [_]i16{0} ** 960;
    var collapse = [_]u8{0} ** 42;
    var norm = [_]i16{0} ** 624;
    var norm2 = [_]i16{0} ** 624;
    var bandctx = BandCtx{
        .dec = &dec,
        .intensity = alloc.intensity,
        .spread = spread_decision,
        .seed = st.rng,
        .disable_inv = false,
        .avoid_split_noise = M > 1,
    };
    const B: usize = if (is_transient) M else 1;
    var lowband_offset: usize = 0;
    var update_lowband = true;
    var balance = alloc.balance;
    var dual_stereo = alloc.dual_stereo;
    i = start;
    while (i < end) : (i += 1) {
        const last = (i == end - 1);
        const Xi = M * @as(usize, @intCast(t.eBands[i]));
        const Yi = Xi;
        const NN = M * (@as(usize, @intCast(t.eBands[i + 1])) - @as(usize, @intCast(t.eBands[i])));
        const tellb = dec.tellFrac();
        if (i != start) balance -= tellb;
        const remaining_bits: i32 = ((@as(i32, @intCast(data.len)) * 8) << 3) - anti_rsv - tellb - 1;
        bandctx.remaining_bits = remaining_bits;
        var bval: i32 = 0;
        if (i < alloc.coded_bands) {
            const curr_balance = sudi(balance, @intCast(@min(@as(usize, 3), alloc.coded_bands - i)));
            bval = @max(0, @min(16383, @min(remaining_bits + 1, alloc.pulses[i] + curr_balance)));
        } else bval = 0;
        const ebi: i32 = @as(i32, @intCast(M * @as(usize, @intCast(t.eBands[i])))) - @as(i32, @intCast(NN));
        const ebstart: i32 = @as(i32, @intCast(M * @as(usize, @intCast(t.eBands[start]))));
        if ((ebi >= ebstart or i == start + 1) and (update_lowband or lowband_offset == 0)) lowband_offset = i;
        bandctx.i = i;
        bandctx.tf_change = tf_res[i];
        const tf_change = tf_res[i];
        const lowband_scratch = !last;
        var effective_lowband: i32 = -1;
        if (lowband_offset != 0 and (spread_decision != 3 or B > 1 or tf_change < 0)) {
            effective_lowband = @max(0, @as(i32, @intCast(M * @as(usize, @intCast(t.eBands[lowband_offset])))) - @as(i32, @intCast(NN)));
        }
        var x_cm: u32 = 0;
        var y_cm: u32 = 0;
        if (effective_lowband != -1) {
            var fold_start: isize = @intCast(lowband_offset);
            while (true) {
                fold_start -= 1;
                const fs_u: usize = @intCast(fold_start);
                const edge: i32 = @as(i32, @intCast(M * @as(usize, @intCast(t.eBands[fs_u]))));
                if (!(edge > effective_lowband)) break;
            }
            var fold_end: isize = @as(isize, @intCast(lowband_offset)) - 1;
            while (true) {
                fold_end += 1;
                const fe_u: usize = @intCast(fold_end);
                const edge: i32 = @as(i32, @intCast(M * @as(usize, @intCast(t.eBands[fe_u]))));
                if (!(fold_end < @as(isize, @intCast(i)) and edge < effective_lowband + @as(i32, @intCast(NN)))) break;
            }
            var fi = fold_start;
            while (true) {
                const fu: usize = @intCast(fi);
                x_cm |= collapse[fu * C + 0];
                y_cm |= collapse[fu * C + C - 1];
                fi += 1;
                if (!(fi < fold_end)) break;
            }
        } else {
            x_cm = (@as(u32, 1) << @intCast(B)) - 1;
            y_cm = x_cm;
        }
        if (dual_stereo and i == alloc.intensity) {
            dual_stereo = false;
            var j: usize = 0;
            while (j < M * @as(usize, @intCast(t.eBands[i]))) : (j += 1) {
                norm[j] = w16((@as(i32, norm[j]) + @as(i32, norm2[j])) >> 1);
            }
        }
        const lowband: ?Low = if (effective_lowband != -1) Low{ .arr = norm[0..], .off = @intCast(effective_lowband) } else null;
        const lowband_out: ?Low = if (!last) Low{ .arr = norm[0..], .off = @intCast(M * @as(usize, @intCast(t.eBands[i]))) } else null;
        if (dual_stereo) {
            x_cm = quantBand(&bandctx, X[0..], Xi, NN, @divTrunc(bval, 2), B, lowband, LM, lowband_out, 32767, lowband_scratch, x_cm);
            const lb2: ?Low = if (effective_lowband != -1) Low{ .arr = norm2[0..], .off = @intCast(effective_lowband) } else null;
            const lo2: ?Low = if (!last) Low{ .arr = norm2[0..], .off = @intCast(M * @as(usize, @intCast(t.eBands[i]))) } else null;
            y_cm = quantBand(&bandctx, Y[0..], Yi, NN, @divTrunc(bval, 2), B, lb2, LM, lo2, 32767, lowband_scratch, y_cm);
        } else if (C == 2) {
            x_cm = quantBandStereo(&bandctx, X[0..], Xi, Y[0..], Yi, NN, bval, B, lowband, LM, lowband_out, lowband_scratch, x_cm | y_cm);
            y_cm = x_cm;
        } else {
            x_cm = quantBand(&bandctx, X[0..], Xi, NN, bval, B, lowband, LM, lowband_out, 32767, lowband_scratch, x_cm | y_cm);
            y_cm = x_cm;
        }
        collapse[i * C + 0] = @truncate(x_cm & 0xff);
        collapse[i * C + C - 1] = @truncate(y_cm & 0xff);
        balance += alloc.pulses[i] + tellb;
        update_lowband = bval > (@as(i32, @intCast(NN)) << 3);
        bandctx.avoid_split_noise = false;
    }
    st.rng = bandctx.seed;
    var anti_on = false;
    if (anti_rsv > 0) anti_on = dec.bits(1) != 0;
    unquantEnergyFinalise(st, start, end, alloc.ebits, alloc.fine_priority, @as(i32, @intCast(data.len)) * 8 - dec.tell(), &dec, C);
    if (anti_on) {
        _ = antiCollapse(st, X[0..], Y[0..], collapse[0..], LM, C, N, start, end, alloc.pulses, st.rng);
    }
    if (silence) {
        var k: usize = 0;
        while (k < C * 21) : (k += 1) st.oldEB[k] = -(28 << 10);
    }
    // Synthesis: denormalise -> inverse MDCT -> overlap-add in mem -> postfilter -> deemphasis.
    var freq: [960]i32 = undefined;
    ch = 0;
    while (ch < C) : (ch += 1) {
        denormaliseBands(X[0..], freq[0..N], st.oldEB[ch * 21 .. ch * 21 + 21], start, end, M, silence);
        const Bs: usize = if (is_transient) M else 1;
        const NB: usize = if (is_transient) 120 else N;
        mdctBackward(freq[0..N], Bs, NB, st.mem[ch][0..], outoff);
        var si: usize = 0;
        while (si < N) : (si += 1) {
            st.mem[ch][outoff + si] = saturate(st.mem[ch][outoff + si], 300000000);
        }
    }
    ch = 0;
    while (ch < C) : (ch += 1) {
        st.pf_period = @max(st.pf_period, 15);
        st.pf_period_old = @max(st.pf_period_old, 15);
        combFilter(st.mem[ch][0..], outoff, st.pf_period_old, st.pf_period, 120, st.pf_gain_old, st.pf_gain, st.pf_tap_old, st.pf_tap, 120);
        if (LM != 0) {
            combFilter(st.mem[ch][0..], outoff + 120, st.pf_period, post_pitch, N - 120, st.pf_gain, post_gain, st.pf_tap, post_tap, 120);
        }
        var m = st.deemph[ch];
        var j: usize = 0;
        while (j < N) : (j += 1) {
            const tmpv: i32 = st.mem[ch][outoff + j] +% m;
            m = mult1632q15(27853, tmpv);
            const v = pshr(tmpv, 12);
            frame_out[ch][j] = clamp16i(v);
        }
        st.deemph[ch] = m;
    }
    // Postfilter state update (matches libopus order).
    st.pf_period_old = st.pf_period;
    st.pf_gain_old = st.pf_gain;
    st.pf_tap_old = st.pf_tap;
    st.pf_period = post_pitch;
    st.pf_gain = post_gain;
    st.pf_tap = post_tap;
    if (LM != 0) {
        st.pf_period_old = st.pf_period;
        st.pf_gain_old = st.pf_gain;
        st.pf_tap_old = st.pf_tap;
    }
    if (C == 1) {
        var k: usize = 0;
        while (k < 21) : (k += 1) st.oldEB[21 + k] = st.oldEB[k];
    }
    if (!is_transient) {
        st.oldLogE2 = st.oldLogE;
        st.oldLogE = st.oldEB;
    } else {
        var k: usize = 0;
        while (k < 42) : (k += 1) st.oldLogE[k] = @min(st.oldLogE[k], st.oldEB[k]);
    }
    st.rng = dec.rng;
    return N;
}

/// Bounded streaming Opus decoder. Caller supplies the output PCM slice; the
/// decoder keeps only per-packet/frame state plus the clip store slice itself.
pub const Decoder = struct {
    celt: CeltState = .{},
    out_channels: u8 = 2,
    pre_skip_left: u32 = 0,
    stop_frames: u64 = std.math.maxInt(u64),
    frames_written: u64 = 0,
    last_config: u8 = 0,

    pub fn init(out_channels: u8, pre_skip: u16, stop_frames: u64) Decoder {
        return .{ .out_channels = out_channels, .pre_skip_left = pre_skip, .stop_frames = stop_frames };
    }

    pub const FrameSlices = struct {
        config: u8,
        stereo: bool,
        n: usize,
        offs: [48]usize,
        lens: [48]usize,
    };

    fn splitPacket(packet: []const u8) Error!FrameSlices {
        if (packet.len < 1) return error.BadPacket;
        const toc = packet[0];
        const config: u8 = toc >> 3;
        const stereo = ((toc >> 2) & 1) != 0;
        const code: u8 = toc & 3;
        const payload = packet[1..];
        var fs = FrameSlices{ .config = config, .stereo = stereo, .n = 0, .offs = undefined, .lens = undefined };
        switch (code) {
            0 => {
                fs.n = 1;
                fs.offs[0] = 0;
                fs.lens[0] = payload.len;
            },
            1 => {
                if (payload.len < 2 or (payload.len % 2) != 0) return error.BadPacket;
                fs.n = 2;
                fs.offs[0] = 0;
                fs.lens[0] = payload.len / 2;
                fs.offs[1] = fs.lens[0];
                fs.lens[1] = fs.lens[0];
            },
            2 => {
                if (payload.len < 3) return error.BadPacket;
                const last: usize = payload[payload.len - 1];
                const rem = payload.len - 1;
                if (last == 0 or last >= rem) return error.BadPacket;
                fs.n = 2;
                fs.offs[0] = 0;
                fs.lens[0] = rem - last;
                fs.offs[1] = rem - last;
                fs.lens[1] = last;
            },
            3 => {
                if (payload.len < 1) return error.BadPacket;
                const ch = payload[0];
                const frames: usize = ch & 0x3f;
                if (frames < 1 or frames > 48) return error.BadPacket;
                var pos: usize = 1;
                var pad: usize = 0;
                if ((ch & 0x40) != 0) {
                    while (true) {
                        if (pos >= payload.len) return error.BadPacket;
                        const pb = payload[pos];
                        pos += 1;
                        pad += pb;
                        if (pb != 255) break;
                    }
                    if (pad > payload.len - pos) return error.BadPacket;
                }
                const avail = payload.len - pos - pad;
                var start_data: usize = pos;
                var sizes: [48]usize = undefined;
                if ((ch & 0x80) != 0) {
                    var q: usize = pos;
                    const endq = pos + avail;
                    var sum: usize = 0;
                    var fi: usize = 0;
                    while (fi + 1 < frames) : (fi += 1) {
                        if (q >= endq) return error.BadPacket;
                        const b0 = payload[q];
                        var sz: usize = 0;
                        if (b0 < 252) {
                            sz = b0;
                            q += 1;
                        } else {
                            if (q + 1 >= endq) return error.BadPacket;
                            sz = 252 + @as(usize, b0 - 252) * 256 + payload[q + 1];
                            q += 2;
                        }
                        if (sz > 1275) return error.BadPacket;
                        sum += sz;
                        if (sum > endq - q) return error.BadPacket;
                        sizes[fi] = sz;
                    }
                    const last_sz = (endq - q) - sum;
                    if (last_sz > 1275) return error.BadPacket;
                    sizes[frames - 1] = last_sz;
                    start_data = q;
                } else {
                    if (avail < frames or (avail % frames) != 0) return error.BadPacket;
                    const sz = avail / frames;
                    if (sz > 1275) return error.BadPacket;
                    var fi: usize = 0;
                    while (fi < frames) : (fi += 1) sizes[fi] = sz;
                }
                fs.n = frames;
                var off: usize = start_data;
                var fi: usize = 0;
                while (fi < frames) : (fi += 1) {
                    fs.offs[fi] = off;
                    fs.lens[fi] = sizes[fi];
                    off += sizes[fi];
                }
            },
            else => return error.BadPacket,
        }
        // payload is relative to packet[1..]
        var k: usize = 0;
        while (k < fs.n) : (k += 1) fs.offs[k] += 1;
        return fs;
    }

    /// Decode one Opus packet into interleaved i16 PCM. Returns the number of
    /// i16 samples written. The output slice is the bounded clip store; only
    /// this packet's frame scratch is held internally.
    pub fn decodePacket(self: *Decoder, packet: []const u8, out: []i16) Error!usize {
        const fs = try splitPacket(packet);
        self.last_config = fs.config;
        self.celt.last_config = fs.config;
        if (fs.config < 16) return error.UnsupportedMode;
        var pcm_lr: [2][960]i16 = undefined;
        var written: usize = 0;
        var fi: usize = 0;
        while (fi < fs.n) : (fi += 1) {
            const start = fs.offs[fi];
            const len = fs.lens[fi];
            if (start + len > packet.len) return error.BadPacket;
            const payload = packet[start .. start + len];
            const nframes = try decodeCeltFrame(&self.celt, payload, fs.config, fs.stereo, &pcm_lr);
            const C: usize = if (fs.stereo) 2 else 1;
            var fidx: usize = 0;
            while (fidx < nframes) : (fidx += 1) {
                if (self.pre_skip_left > 0) {
                    self.pre_skip_left -= 1;
                    continue;
                }
                if (self.frames_written >= self.stop_frames) continue;
                if (C == self.out_channels) {
                    if (written + C > out.len) return error.OutputTooSmall;
                    var c: usize = 0;
                    while (c < C) : (c += 1) out[written + c] = pcm_lr[c][fidx];
                    written += C;
                } else if (C == 1 and self.out_channels == 2) {
                    if (written + 2 > out.len) return error.OutputTooSmall;
                    out[written] = pcm_lr[0][fidx];
                    out[written + 1] = pcm_lr[0][fidx];
                    written += 2;
                } else if (C == 2 and self.out_channels == 1) {
                    if (written + 1 > out.len) return error.OutputTooSmall;
                    out[written] = @intCast((@as(i32, pcm_lr[0][fidx]) + @as(i32, pcm_lr[1][fidx])) >> 1);
                    written += 1;
                } else return error.BadChannels;
                self.frames_written += 1;
            }
        }
        return written;
    }
};
