//! Slice 14d-2: Opus range decoder (RFC 6716 / libopus entdec compatible).
//! Integer-only. The range coder reads forward from the buffer; raw bits are
//! read backward from the buffer end, exactly as the Opus bitstream defines.

const std = @import("std");

const EC_CODE_BITS: u32 = 32;
const EC_CODE_TOP: u32 = 0x8000_0000;
const EC_CODE_BOT: u32 = 0x0080_0000;
const EC_CODE_EXTRA: u32 = 7;

const correction = [8]i32{ 35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535 };

pub const Dec = struct {
    buf: []const u8,
    storage: u32,
    end_offs: u32 = 0,
    end_window: u32 = 0,
    nend_bits: i32 = 0,
    nbits_total: i32 = 9,
    offs: u32 = 0,
    rng: u32 = 0x80,
    val: u32 = 0,
    ext: u32 = 0,
    rem: u32 = 0,
    err: bool = false,

    pub fn init(buf: []const u8) Dec {
        var d = Dec{ .buf = buf, .storage = @intCast(buf.len) };
        d.nbits_total = 9;
        d.offs = 0;
        d.end_offs = 0;
        d.end_window = 0;
        d.nend_bits = 0;
        d.rng = 0x80;
        d.err = false;
        d.rem = d.readByte();
        d.val = d.rng - (d.rem >> 1) - 1;
        d.normalize();
        return d;
    }

    pub fn initNull() Dec {
        return Dec.init(&.{});
    }

    fn readByte(self: *Dec) u32 {
        if (self.offs < self.storage) {
            const b = self.buf[self.offs];
            self.offs += 1;
            return b;
        }
        return 0;
    }

    fn readByteFromEnd(self: *Dec) u32 {
        if (self.end_offs < self.storage) {
            self.end_offs += 1;
            return self.buf[self.storage - self.end_offs];
        }
        return 0;
    }

    fn normalize(self: *Dec) void {
        while (self.rng <= EC_CODE_BOT) {
            self.nbits_total += 8;
            self.rng <<= 8;
            var sym: u32 = self.rem;
            self.rem = self.readByte();
            sym = ((sym << 8) | self.rem) >> 1;
            self.val = ((self.val << 8) + ((~sym) & 0xff)) & (EC_CODE_TOP - 1);
        }
    }

    pub fn tell(self: *const Dec) i32 {
        return self.nbits_total - @as(i32, @intCast(ilog(self.rng)));
    }

    pub fn tellFrac(self: *const Dec) i32 {
        const nbits: i32 = self.nbits_total * 8;
        const log2: i32 = @intCast(ilog(self.rng));
        const tmp: u32 = self.rng >> @intCast(log2 - 16);
        var i: usize = @intCast((tmp >> 12) - 8);
        if (correction[i] < @as(i32, @intCast(tmp))) i += 1;
        return nbits - (log2 * 8 + @as(i32, @intCast(i)));
    }

    pub fn decode(self: *Dec, ft: u32) u32 {
        self.ext = self.rng / ft;
        const s: u32 = self.val / self.ext;
        var ret: u32 = 0;
        if (s + 1 <= ft) ret = ft - s - 1;
        return ret;
    }

    pub fn decodeBin(self: *Dec, nbits: u5) u32 {
        self.ext = self.rng >> nbits;
        const s: u32 = self.val / self.ext;
        const ft: u32 = @as(u32, 1) << nbits;
        var ret: u32 = 0;
        if (s + 1 <= ft) ret = ft - s - 1;
        return ret;
    }

    pub fn update(self: *Dec, fl: u32, fh: u32, ft: u32) void {
        const s: u32 = self.ext * (ft - fh);
        self.val -%= s;
        if (fl != 0) {
            self.rng = self.ext * (fh - fl);
        } else {
            self.rng -= s;
        }
        self.normalize();
    }

    pub fn bitLogp(self: *Dec, logp: u5) bool {
        const r: u32 = self.rng;
        const d: u32 = self.val;
        const s: u32 = r >> logp;
        const ret: bool = d < s;
        if (!ret) {
            self.val = d - s;
            self.rng = r - s;
        } else {
            self.rng = s;
        }
        self.normalize();
        return ret;
    }

    pub fn icdf(self: *Dec, table: []const u8, ftb: u5) u32 {
        const r: u32 = self.rng;
        const d: u32 = self.val;
        const ext: u32 = r >> ftb;
        var ret: usize = 0;
        var t: u32 = r;
        while (true) {
            const s = @as(u32, table[ret]) * ext;
            if (d >= s) {
                self.val = d - s;
                self.rng = t - s;
                break;
            }
            t = s;
            ret += 1;
        }
        self.normalize();
        return @intCast(ret);
    }

    pub fn uint(self: *Dec, ft_in: u32) u32 {
        var ft: u32 = ft_in;
        if (ft <= 1) return 0;
        ft -= 1;
        const nbits: u6 = @intCast(ilog(ft));
        if (nbits > 8) {
            const b: u5 = @intCast(nbits - 8);
            const ft_hi: u32 = (ft >> b) + 1;
            const s = self.decode(ft_hi);
            self.update(s, s + 1, ft_hi);
            const val: u32 = (s << b) | self.bits(b);
            if (val > ft) {
                self.err = true;
                return ft;
            }
            return val;
        } else {
            ft += 1;
            const s = self.decode(ft);
            self.update(s, s + 1, ft);
            return s;
        }
    }

    pub fn bits(self: *Dec, n: u5) u32 {
        var window = self.end_window;
        var filled = self.nend_bits;
        while (filled < n) {
            window |= self.readByteFromEnd() << @intCast(filled);
            filled += 8;
        }
        const mask: u64 = (@as(u64, 1) << n) - 1;
        const ret: u32 = @truncate(@as(u64, window) & mask);
        self.end_window = window >> n;
        self.nend_bits = filled - n;
        self.nbits_total += n;
        return ret;
    }

    fn laplaceFreq1(fs: u32, decay: u32) u32 {
        const tmp: u32 = 0x7fe0 - fs;
        return ((0x4000 - decay) * tmp) >> 15;
    }

    pub fn laplace(self: *Dec, fs_in: u32, decay: u32) i32 {
        var fs: u32 = fs_in;
        const val: u32 = self.decodeBin(15);
        var ret: i32 = 0;
        var fl: u32 = 0;
        if (val >= fs) {
            ret += 1;
            fl = fs;
            fs = laplaceFreq1(fs, decay) + 1;
        }
        while (fs > 1 and val >= fl + 2 * fs) {
            fs <<= 1;
            fl += fs;
            fs = (@as(u32, @intCast((@as(i32, @intCast(fs)) - 2) * @as(i32, @intCast(decay)))) >> 15) + 1;
            ret += 1;
        }
        if (fs <= 1) {
            const tmp: u32 = (val - fl) >> 1;
            ret += @intCast(tmp);
            fl += 2 * tmp;
        }
        if (val < fl + fs) {
            ret = -ret;
        } else {
            fl += fs;
        }
        const fh: u32 = @min(fl + fs, 0x8000);
        self.update(fl, fh, 0x8000);
        return ret;
    }
};

pub fn ilog(x: u32) u6 {
    if (x == 0) return 0;
    return @intCast(32 - @clz(x));
}
