//! Slice 14c-2: streaming integer/fixed-point Vorbis PCM decoder.
//!
//! Decoder scope is the 14c-1 accepted feature set: Vorbis I, 48 kHz, mono or
//! stereo, floor 1, residue types 0/1/2, lookup type 0 scalar codebooks (floor)
//! and lookup type 1/2 VQ codebooks (residue), block sizes 256..2048.  Anything
//! else returns a named error; nothing is guessed.
//!
//! All arithmetic is integer.  Sample/scale conventions (also in docs/AUDIO.md):
//!   residue/MDCT coefficient domain: Q20 codebook values, Q24 floor curve,
//!     combined to spectral coefficients in Q20.
//!   audio domain: Q15 (same full-scale as the 14a mixer).
//!   MDCT: direct cosine matrix from the checked-in COS_Q22 table (Q22),
//!     accumulated in i64, rounded to Q15.
//!   window: checked-in Q20 sine-squared half-window, rounded multiply >> 20.
//!
//! No whole-PCM buffer is kept: each packet is decoded, overlap-added with the
//! previous packet's saved tail, and written straight to the WAV writer.

const std = @import("std");
const ogg = @import("ogg.zig");
const tw = @import("vorbis_twiddle.zig");

pub const MAX_CODEBOOKS: usize = 64;
pub const MAX_FLOORS: usize = 4;
pub const MAX_RESIDUES: usize = 8;
pub const MAX_MAPPINGS: usize = 8;
pub const MAX_MODES: usize = 64;
pub const MAX_BLOCK: usize = 2048;
pub const MAX_COEFF: usize = MAX_BLOCK / 2;
pub const MAX_FLOOR_VALUES: usize = 256;
pub const MAX_RESIDUE_CLASSES: usize = 64;
pub const MAX_COUPLING: usize = 8;
pub const MAX_CODEBOOK_ENTRIES: u32 = 1 << 20;

pub const Error = error{
    BadHeader,
    BadVersion,
    BadChannels,
    BadRate,
    BadBlocksize,
    BadFraming,
    BadComment,
    BadSetup,
    BadCodebook,
    CapCodebooks,
    CapFloors,
    CapResidues,
    CapMappings,
    CapModes,
    FloorType,
    ResidueType,
    MappingType,
    UnsupportedFloor0,
    UnsupportedCodebook,
    UnsupportedFeature,
    UnsupportedBlocksize,
    BadPacket,
    WriteFailed,
    OutOfMemory,
    ClipCap,
    OggBadCapture,
    OggBadVersion,
    OggBadSerial,
    OggTruncated,
    OggBadCrc,
    OggBadContinuation,
    OggPacketCap,
};

/// Stable named error strings for probes/gates and the forge CLI.
pub fn errorName(err: anyerror) []const u8 {
    return switch (err) {
        error.OggBadCapture => "E_OGG_BAD_CAPTURE",
        error.OggBadVersion => "E_OGG_BAD_VERSION",
        error.OggBadSerial => "E_OGG_BAD_SERIAL",
        error.OggTruncated => "E_OGG_TRUNCATED",
        error.OggBadCrc => "E_OGG_BAD_CRC",
        error.OggBadContinuation => "E_OGG_BAD_CONTINUATION",
        error.OggPacketCap => "E_OGG_PACKET_CAP",
        error.BadHeader => "E_VORBIS_BAD_HEADER",
        error.BadChannels => "E_VORBIS_BAD_CHANNELS",
        error.BadRate => "E_VORBIS_BAD_RATE",
        error.BadBlocksize, error.UnsupportedBlocksize => "E_VORBIS_BAD_BLOCKSIZE",
        error.BadFraming => "E_VORBIS_BAD_FRAMING",
        error.BadComment => "E_VORBIS_BAD_COMMENT",
        error.BadSetup => "E_VORBIS_BAD_SETUP",
        error.BadCodebook => "E_VORBIS_BAD_CODEBOOK",
        error.CapCodebooks => "E_VORBIS_CAP_CODEBOOKS",
        error.CapFloors => "E_VORBIS_CAP_FLOORS",
        error.CapResidues => "E_VORBIS_CAP_RESIDUES",
        error.CapMappings => "E_VORBIS_CAP_MAPPINGS",
        error.CapModes => "E_VORBIS_CAP_MODES",
        error.FloorType => "E_VORBIS_FLOOR_TYPE",
        error.ResidueType => "E_VORBIS_RESIDUE_TYPE",
        error.MappingType => "E_VORBIS_MAPPING_TYPE",
        error.UnsupportedFloor0 => "E_VORBIS_UNSUPPORTED_FLOOR0",
        error.UnsupportedCodebook => "E_VORBIS_UNSUPPORTED_CODEBOOK",
        error.UnsupportedFeature => "E_VORBIS_UNSUPPORTED_FEATURE",
        error.BadPacket => "E_VORBIS_BAD_PACKET",
        error.WriteFailed => "E_VORBIS_BAD_FILE",
        error.OutOfMemory => "E_VORBIS_OUT_OF_MEMORY",
        error.ClipCap => "E_AUDIO_CLIP_CAP",
        else => "E_VORBIS_UNSUPPORTED_FEATURE",
    };
}

pub const Stats = struct {
    frames: u64 = 0,
    channels: u8 = 0,
    sample_rate: u32 = 0,
    packets: usize = 0,
    audio_packets: usize = 0,
    bytes_written: u64 = 0,
};

const BitReader = struct {
    data: []const u8,
    bit: usize = 0,

    fn readBits(self: *BitReader, n: u6) Error!u32 {
        if (n == 0) return 0;
        const nn: usize = n;
        if (self.bit + nn > self.data.len * 8) return error.BadPacket;
        var v: u32 = 0;
        var i: usize = 0;
        while (i < nn) : (i += 1) {
            const at = self.bit + i;
            const b: u32 = (self.data[at >> 3] >> @intCast(at & 7)) & 1;
            v |= b << @intCast(i);
        }
        self.bit += nn;
        return v;
    }

    fn read1(self: *BitReader) Error!bool {
        return (try self.readBits(1)) != 0;
    }
};

fn ilogBits(x: u32) u6 {
    if (x == 0) return 0;
    return @intCast(32 - @clz(x));
}

fn lookup1Values(entries: u32, dim: u32) u32 {
    if (entries == 0 or dim == 0) return 0;
    if (dim == 1) return entries;
    const limit: u64 = entries;
    var lo: u64 = 1;
    var hi: u64 = @min(@as(u64, entries), 1 << 24);
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        var p: u64 = 1;
        var k: u32 = 0;
        while (k < dim) : (k += 1) {
            if (p > limit / mid) {
                p = limit + 1;
                break;
            }
            p *= mid;
        }
        if (p <= limit) lo = mid else hi = mid - 1;
    }
    return @intCast(lo);
}

const Node = struct {
    ch: [2]i32 = .{ -1, -1 },
    sym: i32 = -1,
};

const Codebook = struct {
    dimensions: u16 = 0,
    entries: u32 = 0,
    sparse: bool = false,
    lookup_type: u8 = 0,
    sequence_p: bool = false,
    value_bits: u8 = 0,
    lookup_values: u32 = 0,
    mults: []i32 = &.{}, // flattened [entry * dimensions + k], Q20
    nodes: []Node = &.{},
};

const Floor = struct {
    partitions: u32 = 0,
    partition_class: [32]u8 = [_]u8{0} ** 32,
    class_dim: [16]u8 = [_]u8{0} ** 16,
    class_subs: [16]u8 = [_]u8{0} ** 16,
    class_master: [16]u8 = [_]u8{0} ** 16,
    subbook: [16][8]i16 = [_][8]i16{[_]i16{-1} ** 8} ** 16,
    mult: u8 = 1,
    rangebits: u8 = 0,
    values: u16 = 0,
    x: [MAX_FLOOR_VALUES]u16 = [_]u16{0} ** MAX_FLOOR_VALUES,
    sorted_order: [MAX_FLOOR_VALUES]u8 = [_]u8{0} ** MAX_FLOOR_VALUES,
    low: [MAX_FLOOR_VALUES]u8 = [_]u8{0} ** MAX_FLOOR_VALUES,
    high: [MAX_FLOOR_VALUES]u8 = [_]u8{0} ** MAX_FLOOR_VALUES,
    quant_q: u32 = 0,
};

const Residue = struct {
    kind: u8 = 0,
    begin: u32 = 0,
    end: u32 = 0,
    part_size: u32 = 0,
    classifications: u32 = 0,
    classbook: u8 = 0,
    cascade: [MAX_RESIDUE_CLASSES]u8 = [_]u8{0} ** MAX_RESIDUE_CLASSES,
    books: [MAX_RESIDUE_CLASSES][8]i16 = [_][8]i16{[_]i16{-1} ** 8} ** MAX_RESIDUE_CLASSES,
};

const Mapping = struct {
    kind: u16 = 0,
    submaps: u32 = 0,
    coupling_count: u32 = 0,
    mag: [MAX_COUPLING]u8 = [_]u8{0} ** MAX_COUPLING,
    angle: [MAX_COUPLING]u8 = [_]u8{0} ** MAX_COUPLING,
    mux: [2]u8 = .{ 0, 0 },
    submap_floor: [16]u8 = [_]u8{0} ** 16,
    submap_residue: [16]u8 = [_]u8{0} ** 16,
};

const Mode = struct {
    blockflag: bool = false,
    mapping: u8 = 0,
};

const Header = struct {
    channels: u8 = 0,
    sample_rate: u32 = 0,
    blocksize_0: u32 = 0,
    blocksize_1: u32 = 0,
    codebook_count: usize = 0,
    codebooks: [MAX_CODEBOOKS]Codebook = [_]Codebook{.{}} ** MAX_CODEBOOKS,
    floor_count: usize = 0,
    floors: [MAX_FLOORS]Floor = [_]Floor{.{}} ** MAX_FLOORS,
    residue_count: usize = 0,
    residues: [MAX_RESIDUES]Residue = [_]Residue{.{}} ** MAX_RESIDUES,
    mapping_count: usize = 0,
    mappings: [MAX_MAPPINGS]Mapping = [_]Mapping{.{}} ** MAX_MAPPINGS,
    mode_count: usize = 0,
    modes: [MAX_MODES]Mode = [_]Mode{.{}} ** MAX_MODES,
};

fn unpackQ20(raw: u32) i32 {
    const sign = (raw & 0x8000_0000) != 0;
    const mant: i64 = @intCast(raw & 0x001f_ffff);
    const exp: i32 = @intCast((raw >> 21) & 0x3ff);
    const sh: i32 = exp - 768; // value = mant * 2^(exp-788); Q20 adds 20
    var v: i64 = mant;
    if (sh >= 0) {
        if (sh > 40) {
            v = 0x7fff_ffff;
        } else {
            var i: i32 = 0;
            while (i < sh and v <= 0x7fff_ffff) : (i += 1) v *= 2;
            if (v > 0x7fff_ffff) v = 0x7fff_ffff;
        }
    } else {
        const r: i32 = -sh;
        if (r >= 62) {
            v = 0;
        } else {
            const rr: u6 = @intCast(r);
            v = (v + (@as(i64, 1) << (rr - 1))) >> rr;
        }
    }
    const signed_v: i64 = if (sign) -v else v;
    return clampI32(signed_v);
}


fn parseCodebook(r: *BitReader, alloc: std.mem.Allocator, cb: *Codebook) Error!void {
    const sync = try r.readBits(24);
    if (sync != 0x56_4342) return error.BadCodebook;
    const dimensions = try r.readBits(16);
    const entries = try r.readBits(24);
    if (dimensions == 0 or entries == 0) return error.BadCodebook;
    if (entries > MAX_CODEBOOK_ENTRIES) return error.UnsupportedCodebook;
    cb.dimensions = @intCast(dimensions);
    cb.entries = entries;

    const lens = try alloc.alloc(u8, entries);
    defer alloc.free(lens);
    @memset(lens, 255);
    const ordered = try r.read1();
    if (!ordered) {
        cb.sparse = try r.read1();
        var i: u32 = 0;
        while (i < entries) : (i += 1) {
            const present = if (cb.sparse) try r.read1() else true;
            if (present) {
                const l: u8 = @intCast((try r.readBits(5)) + 1);
                lens[i] = l;
            }
        }
    } else {
        var current_entry: u32 = 0;
        var current_length: u32 = (try r.readBits(5)) + 1;
        while (current_entry < entries) {
            const bits = ilogBits(entries - current_entry);
            const number = try r.readBits(bits);
            if (number == 0) return error.BadCodebook;
            if (current_entry + number > entries) return error.BadCodebook;
            var k: u32 = 0;
            while (k < number) : (k += 1) {
                lens[current_entry + k] = @intCast(current_length);
            }
            current_entry += number;
            current_length += 1;
            if (current_length > 32 and current_entry < entries) return error.BadCodebook;
        }
    }

    // Canonical codeword assignment in entry order: lowest available leaf
    // (Vorbis spec / stb compute_codewords). Codes are stored bit-reversed
    // into the low len bits so the LSB-first stream reads match directly.
    const raw_codes = try alloc.alloc(u32, entries);
    defer alloc.free(raw_codes);
    @memset(raw_codes, 0);
    var available: [32]u32 = [_]u32{0} ** 32;
    var first: u32 = 0;
    while (first < entries and lens[first] == 255) : (first += 1) {}
    if (first < entries) {
        const flen = lens[first];
        if (flen == 0 or flen > 32) return error.BadCodebook;
        raw_codes[first] = 0;
        var i: usize = 1;
        while (i <= flen) : (i += 1) available[i] = @as(u32, 1) << @intCast(32 - i);
    }
    var ei: u32 = first + 1;
    while (ei < entries) : (ei += 1) {
        const len = lens[ei];
        if (len == 255) continue;
        if (len == 0 or len > 32) return error.BadCodebook;
        var z: usize = len;
        while (z > 0 and available[z] == 0) : (z -= 1) {}
        if (z == 0) return error.BadCodebook;
        const res = available[z];
        available[z] = 0;
        // Reverse the full 32-bit leaf and keep the low len bits.
        var rev: u32 = 0;
        var b: usize = 0;
        while (b < 32) : (b += 1) {
            const bs: u5 = @intCast(b);
            rev = (rev << 1) | ((res >> bs) & 1);
        }
        raw_codes[ei] = rev;
        if (z != len) {
            var y: usize = len;
            while (y > z) : (y -= 1) {
                available[y] = res + (@as(u32, 1) << @intCast(32 - y));
            }
        }
    }

    var nodes: std.ArrayList(Node) = .empty;
    try nodes.append(alloc, Node{});
    var i: u32 = 0;
    while (i < entries) : (i += 1) {
        const len = lens[i];
        if (len == 255) continue;
        const rev = raw_codes[i];
        var node_idx: usize = 0;
        var k: u8 = 0;
        while (k < len) : (k += 1) {
            const ks: u5 = @intCast(k);
            const bit: usize = @intCast((rev >> ks) & 1);
            var nxt = nodes.items[node_idx].ch[bit];
            if (nxt < 0) {
                nxt = @intCast(nodes.items.len);
                try nodes.append(alloc, Node{});
                nodes.items[node_idx].ch[bit] = nxt;
            }
            node_idx = @intCast(nxt);
        }
        if (nodes.items[node_idx].sym >= 0) return error.BadCodebook;
        nodes.items[node_idx].sym = @intCast(i);
    }
    cb.nodes = nodes.items;

    const lookup_type: u8 = @intCast(try r.readBits(4));
    if (lookup_type > 2) return error.UnsupportedCodebook;
    cb.lookup_type = lookup_type;
    if (lookup_type != 0) {
        const min_raw = try r.readBits(32);
        const delta_raw = try r.readBits(32);
        const value_bits: u8 = @intCast((try r.readBits(4)) + 1);
        cb.value_bits = value_bits;
        cb.sequence_p = try r.read1();
        const lookup_values: u32 = if (lookup_type == 1)
            lookup1Values(entries, dimensions)
        else
            entries * dimensions;
        if (lookup_values == 0) return error.BadCodebook;
        cb.lookup_values = lookup_values;
        const q_raw = try alloc.alloc(u32, lookup_values);
        defer alloc.free(q_raw);
        var qi: u32 = 0;
        while (qi < lookup_values) : (qi += 1) {
            q_raw[qi] = try r.readBits(@intCast(value_bits));
        }
        const min_q = unpackQ20(min_raw);
        const delta_q = unpackQ20(delta_raw);
        const total: u32 = entries * dimensions;
        if (total > MAX_CODEBOOK_ENTRIES * 16) return error.UnsupportedCodebook;
        const mults = try alloc.alloc(i32, total);
        @memset(mults, 0);
        if (lookup_type == 1) {
            var e: u32 = 0;
            while (e < entries) : (e += 1) {
                var last: i64 = 0;
                var div: u64 = 1;
                var k: u32 = 0;
                while (k < dimensions) : (k += 1) {
                    const off: u64 = @mod(@as(u64, e) / div, @as(u64, lookup_values));
                    const qval: i64 = @intCast(q_raw[@intCast(off)]);
                    const val: i64 = qval * @as(i64, delta_q) + @as(i64, min_q) + last;
                    mults[e * dimensions + k] = clampI32(val);
                    if (cb.sequence_p) last = val;
                    div *= lookup_values;
                }
            }
        } else {
            var e: u32 = 0;
            while (e < entries) : (e += 1) {
                var last: i64 = 0;
                var k: u32 = 0;
                while (k < dimensions) : (k += 1) {
                    const idx = e * dimensions + k;
                    const qval: i64 = @intCast(q_raw[idx]);
                    const val: i64 = qval * @as(i64, delta_q) + @as(i64, min_q) + last;
                    mults[idx] = clampI32(val);
                    if (cb.sequence_p) last = val;
                }
            }
        }
        cb.mults = mults;
    }
}

fn clampI32(v: i64) i32 {
    if (v > std.math.maxInt(i32)) return std.math.maxInt(i32);
    if (v < std.math.minInt(i32)) return std.math.minInt(i32);
    return @intCast(v);
}

fn parseSetup(packet: []const u8, channels: u8, hdr: *Header, alloc: std.mem.Allocator) Error!void {
    if (packet.len < 7 or packet[0] != 5 or !std.mem.eql(u8, packet[1..7], "vorbis"))
        return error.BadHeader;
    var r = BitReader{ .data = packet[7..] };

    const codebook_count: usize = @as(usize, try r.readBits(8)) + 1;
    if (codebook_count > MAX_CODEBOOKS) return error.CapCodebooks;
    hdr.codebook_count = codebook_count;
    var ci: usize = 0;
    while (ci < codebook_count) : (ci += 1) {
        try parseCodebook(&r, alloc, &hdr.codebooks[ci]);
    }

    const time_count: usize = @as(usize, try r.readBits(6)) + 1;
    var ti: usize = 0;
    while (ti < time_count) : (ti += 1) {
        if (try r.readBits(16) != 0) return error.BadSetup;
    }

    const floor_count: usize = @as(usize, try r.readBits(6)) + 1;
    if (floor_count > MAX_FLOORS) return error.CapFloors;
    hdr.floor_count = floor_count;
    var fi: usize = 0;
    while (fi < floor_count) : (fi += 1) {
        const kind = try r.readBits(16);
        if (kind != 1) {
            if (kind == 0) return error.UnsupportedFloor0;
            return error.FloorType;
        }
        var fl = &hdr.floors[fi];
        fl.partitions = try r.readBits(5);
        var max_class: i32 = -1;
        var p: u32 = 0;
        while (p < fl.partitions) : (p += 1) {
            const cl: u8 = @intCast(try r.readBits(4));
            fl.partition_class[p] = cl;
            if (@as(i32, cl) > max_class) max_class = @as(i32, cl);
        }
        const classes: u32 = @intCast(max_class + 1);
        var cl_i: u32 = 0;
        while (cl_i < classes) : (cl_i += 1) {
            const dim: u8 = @intCast((try r.readBits(3)) + 1);
            fl.class_dim[cl_i] = dim;
            const subs: u8 = @intCast(try r.readBits(2));
            fl.class_subs[cl_i] = subs;
            if (subs != 0) {
                const master: u8 = @intCast(try r.readBits(8));
                if (master >= codebook_count) return error.BadSetup;
                fl.class_master[cl_i] = master;
            }
            const nsub: u32 = @as(u32, 1) << @intCast(subs);
            var sb: u32 = 0;
            while (sb < nsub) : (sb += 1) {
                const raw: i16 = @intCast(try r.readBits(8));
                const book = raw - 1;
                if (book >= @as(i16, @intCast(codebook_count))) return error.BadSetup;
                fl.subbook[cl_i][sb] = book;
            }
        }
        fl.mult = @intCast((try r.readBits(2)) + 1);
        fl.rangebits = @intCast(try r.readBits(4));
        fl.quant_q = switch (fl.mult) {
            1 => 256,
            2 => 128,
            3 => 86,
            else => 64,
        };
        var x: [MAX_FLOOR_VALUES]u16 = [_]u16{0} ** MAX_FLOOR_VALUES;
        x[0] = 0;
        x[1] = @intCast(@as(u32, 1) << @intCast(fl.rangebits));
        var values: usize = 2;
        p = 0;
        while (p < fl.partitions) : (p += 1) {
            const cl = fl.partition_class[p];
            const dim = fl.class_dim[cl];
            var k: u32 = 0;
            while (k < dim) : (k += 1) {
                if (values >= MAX_FLOOR_VALUES) return error.BadSetup;
                x[values] = @intCast(try r.readBits(@intCast(fl.rangebits)));
                values += 1;
            }
        }
        fl.values = @intCast(values);
        fl.x = x;
        // Sort x ascending, keep original indices.
        var idx: [MAX_FLOOR_VALUES]u8 = undefined;
        var k: usize = 0;
        while (k < values) : (k += 1) idx[k] = @intCast(k);
        k = 1;
        while (k < values) : (k += 1) {
            const key = idx[k];
            var j = k;
            while (j > 0 and x[idx[j - 1]] > x[key]) : (j -= 1) {
                idx[j] = idx[j - 1];
            }
            idx[j] = key;
        }
        k = 0;
        while (k < values) : (k += 1) {
            if (k > 0 and x[idx[k]] == x[idx[k - 1]]) return error.BadSetup;
            fl.sorted_order[k] = idx[k];
        }
        // Neighbors for each point j >= 2: nearest earlier X below and above.
        var jj: usize = 2;
        while (jj < values) : (jj += 1) {
            var lo: usize = 0;
            var hi: usize = 1;
            var lx: i32 = 0;
            var hx: i32 = 1 << 30;
            var e: usize = 0;
            while (e < jj) : (e += 1) {
                const xv: i32 = x[e];
                const cur: i32 = x[jj];
                if (xv > lx and xv < cur) {
                    lo = e;
                    lx = xv;
                }
                if (xv < hx and xv > cur) {
                    hi = e;
                    hx = xv;
                }
            }
            fl.low[jj] = @intCast(lo);
            fl.high[jj] = @intCast(hi);
        }
    }

    const residue_count: usize = @as(usize, try r.readBits(6)) + 1;
    if (residue_count > MAX_RESIDUES) return error.CapResidues;
    hdr.residue_count = residue_count;
    var ri: usize = 0;
    while (ri < residue_count) : (ri += 1) {
        var re = &hdr.residues[ri];
        const kind = try r.readBits(16);
        if (kind > 2) return error.ResidueType;
        re.kind = @intCast(kind);
        re.begin = try r.readBits(24);
        re.end = try r.readBits(24);
        re.part_size = (try r.readBits(24)) + 1;
        re.classifications = (try r.readBits(6)) + 1;
        const classbook: u8 = @intCast(try r.readBits(8));
        if (classbook >= codebook_count) return error.BadSetup;
        re.classbook = classbook;
        var c: u32 = 0;
        while (c < re.classifications) : (c += 1) {
            const low = try r.readBits(3);
            const flag = try r.read1();
            const high: u32 = if (flag) try r.readBits(5) else 0;
            re.cascade[c] = @intCast(high * 8 + low);
        }
        c = 0;
        while (c < re.classifications) : (c += 1) {
            var stage: u32 = 0;
            while (stage < 8) : (stage += 1) {
                if ((re.cascade[c] & (@as(u32, 1) << @intCast(stage))) != 0) {
                    const book = try r.readBits(8);
                    if (book >= codebook_count) return error.BadSetup;
                    re.books[c][stage] = @intCast(book);
                } else {
                    re.books[c][stage] = -1;
                }
            }
        }
    }

    const mapping_count: usize = @as(usize, try r.readBits(6)) + 1;
    if (mapping_count > MAX_MAPPINGS) return error.CapMappings;
    hdr.mapping_count = mapping_count;
    var mi: usize = 0;
    while (mi < mapping_count) : (mi += 1) {
        var mp = &hdr.mappings[mi];
        const kind = try r.readBits(16);
        if (kind != 0) return error.MappingType;
        mp.kind = @intCast(kind);
        mp.submaps = if (try r.read1()) (try r.readBits(4)) + 1 else 1;
        if (try r.read1()) {
            mp.coupling_count = (try r.readBits(8)) + 1;
            if (mp.coupling_count > MAX_COUPLING) return error.BadSetup;
            const cbits = ilogBits(@as(u32, channels) - 1);
            var cs: u32 = 0;
            while (cs < mp.coupling_count) : (cs += 1) {
                const mag = try r.readBits(cbits);
                const ang = try r.readBits(cbits);
                if (mag == ang or mag >= channels or ang >= channels) return error.BadSetup;
                mp.mag[cs] = @intCast(mag);
                mp.angle[cs] = @intCast(ang);
            }
        }
        if (try r.readBits(2) != 0) return error.BadSetup;
        if (mp.submaps > 1) {
            var ch: u32 = 0;
            while (ch < channels) : (ch += 1) {
                const m: u8 = @intCast(try r.readBits(4));
                if (m >= mp.submaps) return error.BadSetup;
                mp.mux[ch] = m;
            }
        } else {
            mp.mux[0] = 0;
            mp.mux[1] = 0;
        }
        var s: u32 = 0;
        while (s < mp.submaps) : (s += 1) {
            _ = try r.readBits(8);
            const fl = try r.readBits(8);
            const re = try r.readBits(8);
            if (fl >= floor_count or re >= residue_count) return error.BadSetup;
            mp.submap_floor[s] = @intCast(fl);
            mp.submap_residue[s] = @intCast(re);
        }
    }

    const mode_count: usize = @as(usize, try r.readBits(6)) + 1;
    if (mode_count > MAX_MODES) return error.CapModes;
    hdr.mode_count = mode_count;
    var mo: usize = 0;
    while (mo < mode_count) : (mo += 1) {
        const blockflag = try r.read1();
        const windowtype = try r.readBits(16);
        const transformtype = try r.readBits(16);
        const mapidx: u8 = @intCast(try r.readBits(8));
        if (windowtype != 0 or transformtype != 0) return error.BadSetup;
        if (mapidx >= mapping_count) return error.BadSetup;
        hdr.modes[mo] = .{ .blockflag = blockflag, .mapping = mapidx };
    }
    if (!try r.read1()) return error.BadFraming;
}

fn mapOgg(e: ogg.Error) Error {
    return switch (e) {
        error.BadCapture => error.OggBadCapture,
        error.BadVersion => error.OggBadVersion,
        error.BadSerial => error.OggBadSerial,
        error.Truncated => error.OggTruncated,
        error.BadCrc => error.OggBadCrc,
        error.BadContinuation => error.OggBadContinuation,
        error.PacketCap => error.OggPacketCap,
    };
}

fn nextPacketMapped(r: *ogg.Reader, buf: []u8) Error!?[]const u8 {
    return r.nextPacket(buf) catch |e| return mapOgg(e);
}

fn parseHeader(alloc: std.mem.Allocator, bytes: []const u8) Error!Header {
    var hdr = Header{};
    var r = ogg.Reader.init(bytes);
    const buf = try alloc.alloc(u8, ogg.MAX_PACKET);
    defer alloc.free(buf);

    const p0 = (try nextPacketMapped(&r, buf)) orelse return error.BadHeader;
    if (p0.len < 30 or p0[0] != 1 or !std.mem.eql(u8, p0[1..7], "vorbis")) return error.BadHeader;
    var br = BitReader{ .data = p0[7..] };
    const version = try br.readBits(32);
    if (version != 0) return error.BadVersion;
    const channels: u8 = @intCast(try br.readBits(8));
    if (channels != 1 and channels != 2) return error.BadChannels;
    const rate = try br.readBits(32);
    if (rate != 48_000 and rate != 44_100) return error.BadRate;
    _ = try br.readBits(32);
    _ = try br.readBits(32);
    _ = try br.readBits(32);
    const e0 = try br.readBits(4);
    const e1 = try br.readBits(4);
    if (e0 < 6 or e0 > 13 or e1 < 6 or e1 > 13 or e0 > e1) return error.BadBlocksize;
    for ([_]u32{ e0, e1 }) |e| {
        const bs = @as(u32, 1) << @intCast(e);
        if (bs < 256 or bs > 2048) return error.UnsupportedBlocksize;
    }
    if (!try br.read1()) return error.BadFraming;
    hdr.channels = channels;
    hdr.sample_rate = rate;
    hdr.blocksize_0 = @as(u32, 1) << @intCast(e0);
    hdr.blocksize_1 = @as(u32, 1) << @intCast(e1);

    const p1 = (try nextPacketMapped(&r, buf)) orelse return error.BadHeader;
    if (p1.len < 7 or p1[0] != 3 or !std.mem.eql(u8, p1[1..7], "vorbis")) return error.BadHeader;
    var at: usize = 7;
    if (at + 4 > p1.len) return error.BadComment;
    const vlen = @as(usize, std.mem.readInt(u32, p1[at..][0..4], .little));
    at += 4;
    if (vlen > p1.len - at) return error.BadComment;
    at += vlen;
    if (at + 4 > p1.len) return error.BadComment;
    const count = @as(usize, std.mem.readInt(u32, p1[at..][0..4], .little));
    at += 4;
    if (count > (p1.len - at) / 4) return error.BadComment;
    var c: usize = 0;
    while (c < count) : (c += 1) {
        if (at + 4 > p1.len) return error.BadComment;
        const cl = @as(usize, std.mem.readInt(u32, p1[at..][0..4], .little));
        at += 4;
        if (cl > p1.len - at) return error.BadComment;
        at += cl;
    }
    if (at >= p1.len or (p1[at] & 1) == 0) return error.BadFraming;

    const p2 = (try nextPacketMapped(&r, buf)) orelse return error.BadHeader;
    try parseSetup(p2, channels, &hdr, alloc);
    return hdr;
}

fn decodeSymbol(cb: *const Codebook, br: *BitReader) Error!u32 {
    if (cb.nodes.len == 0) return error.BadCodebook;
    var idx: usize = 0;
    var depth: usize = 0;
    while (depth < 40) : (depth += 1) {
        const bit = try br.readBits(1);
        const nxt = cb.nodes[idx].ch[bit];
        if (nxt < 0) return error.BadPacket;
        idx = @intCast(nxt);
        if (cb.nodes[idx].sym >= 0) return @intCast(cb.nodes[idx].sym);
    }
    return error.BadPacket;
}

fn predictPoint(x: i32, x0: i32, x1: i32, y0: i32, y1: i32) i32 {
    const dy = y1 - y0;
    const adx = x1 - x0;
    if (adx == 0) return y0;
    var ady = dy;
    if (ady < 0) ady = -ady;
    const err = ady * (x - x0);
    const off = @divTrunc(err, adx);
    return if (dy < 0) y0 - off else y0 + off;
}

const FloorState = struct {
    fit: [MAX_FLOOR_VALUES]i32 = [_]i32{0} ** MAX_FLOOR_VALUES,
    step2: [MAX_FLOOR_VALUES]bool = [_]bool{false} ** MAX_FLOOR_VALUES,
    values: usize = 0,
    present: bool = false,
};

fn decodeFloor1Cb(fl: *const Floor, cbks: *const [MAX_CODEBOOKS]Codebook, br: *BitReader) Error!FloorState {
    var fs = FloorState{};
    fs.values = fl.values;
    const nz = try br.read1();
    if (!nz) return fs;
    const qbits = ilogBits(fl.quant_q - 1);
    fs.fit[0] = @intCast(try br.readBits(qbits));
    fs.fit[1] = @intCast(try br.readBits(qbits));
    var offset: usize = 2;
    var p: u32 = 0;
    while (p < fl.partitions) : (p += 1) {
        const cls = fl.partition_class[p];
        const cdim = fl.class_dim[cls];
        const cbits = fl.class_subs[cls];
        const csub: u32 = @as(u32, 1) << @intCast(cbits);
        var cval: u32 = 0;
        if (cbits != 0) {
            const master = fl.class_master[cls];
            if (master >= cbks.len) return error.BadSetup;
            cval = try decodeSymbol(&cbks[master], br);
        }
        var k: u32 = 0;
        while (k < cdim) : (k += 1) {
            const book_raw = fl.subbook[cls][cval & (csub - 1)];
            cval >>= @intCast(cbits);
            if (book_raw >= 0) {
                const book: usize = @intCast(book_raw);
                if (book >= cbks.len) return error.BadSetup;
                fs.fit[offset] = @intCast(try decodeSymbol(&cbks[book], br));
            } else {
                fs.fit[offset] = 0;
            }
            offset += 1;
        }
    }
    fs.step2[0] = true;
    fs.step2[1] = true;
    var j: usize = 2;
    while (j < fl.values) : (j += 1) {
        const low = fl.low[j];
        const high = fl.high[j];
        const pred = predictPoint(@intCast(fl.x[j]), @intCast(fl.x[low]), @intCast(fl.x[high]), fs.fit[low] & 0x7fff, fs.fit[high] & 0x7fff);
        const hiroom = @as(i32, @intCast(fl.quant_q)) - pred;
        const loroom = pred;
        const room = @min(hiroom, loroom) * 2;
        var val = fs.fit[j];
        if (val != 0) {
            if (val >= room) {
                if (hiroom > loroom) {
                    val = val - loroom;
                } else {
                    val = -1 - (val - hiroom);
                }
            } else {
                if ((val & 1) != 0) {
                    val = -((val + 1) >> 1);
                } else {
                    val >>= 1;
                }
            }
            fs.fit[j] = (val + pred) & 0x7fff;
            fs.fit[low] &= 0x7fff;
            fs.fit[high] &= 0x7fff;
            fs.step2[j] = true;
            fs.step2[low] = true;
            fs.step2[high] = true;
        } else {
            fs.fit[j] = pred;
            fs.step2[j] = false;
        }
    }
    fs.present = true;
    return fs;
}

const Decoder = struct {
    header: Header = .{},
    // per-packet residue/spectral/audio buffers
    res: [2][MAX_COEFF]i64 = [_][MAX_COEFF]i64{[_]i64{0} ** MAX_COEFF} ** 2,
    spec: [2][MAX_COEFF]i64 = [_][MAX_COEFF]i64{[_]i64{0} ** MAX_COEFF} ** 2,
    y: [2][MAX_BLOCK]i64 = [_][MAX_BLOCK]i64{[_]i64{0} ** MAX_BLOCK} ** 2,
    prev_win: [2][MAX_BLOCK / 2]i64 = [_][MAX_BLOCK / 2]i64{[_]i64{0} ** (MAX_BLOCK / 2)} ** 2,
    prev_len: usize = 0,
    floor_state: [2]FloorState = .{ .{}, .{} },
    floor_index: [2]usize = .{ 0, 0 },
    frame_pos: u64 = 0,

    fn decodePacket(self: *Decoder, packet: []const u8, out_l: []i16, out_r: []i16, is_stereo: bool) Error!usize {
        var br = BitReader{ .data = packet };
        const ptype = try br.readBits(1);
        if (ptype != 0) return error.BadPacket;
        const mbits = ilogBits(@as(u32, @intCast(self.header.mode_count - 1)));
        const mode_idx = try br.readBits(mbits);
        if (mode_idx >= self.header.mode_count) return error.BadPacket;
        const mode = self.header.modes[mode_idx];
        const n: usize = if (mode.blockflag) @intCast(self.header.blocksize_1) else @intCast(self.header.blocksize_0);
        if (n < 256 or n > MAX_BLOCK or (n & (n - 1)) != 0) return error.UnsupportedBlocksize;
        const n2 = n / 2;
        var prev_flag = false;
        var next_flag = false;
        if (mode.blockflag) {
            prev_flag = try br.read1();
            next_flag = try br.read1();
        }
        const window_center = n / 2;
        const b0: usize = @intCast(self.header.blocksize_0);
        var left_start: usize = 0;
        var left_end: usize = window_center;
        var right_start: usize = window_center;
        var right_end: usize = n;
        if (mode.blockflag and !prev_flag) {
            left_start = (n - b0) / 4;
            left_end = (n + b0) / 4;
        }
        if (mode.blockflag and !next_flag) {
            right_start = (n * 3 - b0) / 4;
            right_end = (n * 3 + b0) / 4;
        }

        const mapping = &self.header.mappings[mode.mapping];
        if (mapping.kind != 0) return error.MappingType;
        if (mapping.submaps > 16) return error.BadSetup;

        // Floors.
        var zero_channel = [2]bool{ true, true };
        var really_zero = [2]bool{ true, true };
        var ch: usize = 0;
        while (ch < self.header.channels) : (ch += 1) {
            const s: usize = mapping.mux[ch];
            if (s >= mapping.submaps) return error.BadSetup;
            const fi: usize = mapping.submap_floor[s];
            if (fi >= self.header.floor_count) return error.BadSetup;
            self.floor_index[ch] = fi;
            const fs = try decodeFloor1Cb(&self.header.floors[fi], &self.header.codebooks, &br);
            self.floor_state[ch] = fs;
            zero_channel[ch] = !fs.present;
            really_zero[ch] = !fs.present;
        }
        // Re-enable coupled channels.
        var cs: usize = 0;
        while (cs < mapping.coupling_count) : (cs += 1) {
            const m = mapping.mag[cs];
            const a = mapping.angle[cs];
            if (m >= self.header.channels or a >= self.header.channels) return error.BadSetup;
            if (!zero_channel[m] or !zero_channel[a]) {
                zero_channel[m] = false;
                zero_channel[a] = false;
            }
        }
        // Clear residue buffers.
        ch = 0;
        while (ch < self.header.channels) : (ch += 1) {
            @memset(self.res[ch][0..n2], 0);
        }
        // Residue decode per submap.
        var sm: usize = 0;
        while (sm < mapping.submaps) : (sm += 1) {
            const ri: usize = mapping.submap_residue[sm];
            if (ri >= self.header.residue_count) return error.BadSetup;
            try self.decodeResidue(&self.header.residues[ri], mapping, sm, n2, zero_channel, &br);
        }
        // Inverse coupling on residue values (Q20 domain).
        var rev_cs: usize = mapping.coupling_count;
        while (rev_cs > 0) {
            rev_cs -= 1;
            const m = mapping.mag[rev_cs];
            const a = mapping.angle[rev_cs];
            var j: usize = 0;
            while (j < n2) : (j += 1) {
                const mv = self.res[m][j];
                const av = self.res[a][j];
                if (mv > 0) {
                    if (av > 0) {
                        self.res[a][j] = mv - av;
                    } else {
                        self.res[a][j] = mv;
                        self.res[m][j] = mv + av;
                    }
                } else {
                    if (av > 0) {
                        self.res[a][j] = mv + av;
                    } else {
                        self.res[a][j] = mv;
                        self.res[m][j] = mv - av;
                    }
                }
            }
        }
        // Apply floor curve (residue * floor) and zero fully-zero channels.
        ch = 0;
        while (ch < self.header.channels) : (ch += 1) {
            if (really_zero[ch]) {
                @memset(self.spec[ch][0..n2], 0);
            } else {
                self.applyFloor(ch, n2);
            }
        }
        // IMDCT + overlap add per channel.
        ch = 0;
        while (ch < self.header.channels) : (ch += 1) {
            self.imdct(self.spec[ch][0..n2], n, self.y[ch][0..n].ptr);
        }
        const had_prev = self.prev_len > 0;
        if (self.prev_len > 0) {
            const plen = self.prev_len;
            const w = windowFor(plen * 2) orelse return error.UnsupportedBlocksize;
            ch = 0;
            while (ch < self.header.channels) : (ch += 1) {
                var j: usize = 0;
                while (j < plen) : (j += 1) {
                    const idx = left_start + j;
                    if (idx >= n) break;
                    const a = self.y[ch][idx] * @as(i64, w[j]);
                    const b = self.prev_win[ch][j] * @as(i64, w[plen - 1 - j]);
                    self.y[ch][idx] = (a + b + (@as(i64, 1) << 19)) >> 20;
                }
            }
        }
        const new_tail = right_end - right_start;
        if (new_tail > MAX_BLOCK / 2) return error.BadSetup;
        ch = 0;
        while (ch < self.header.channels) : (ch += 1) {
            var j: usize = 0;
            while (j < new_tail) : (j += 1) {
                self.prev_win[ch][j] = self.y[ch][right_start + j];
            }
        }
        self.prev_len = new_tail;
        if (!had_prev) return 0;
        var count: usize = 0;
        var i: usize = left_start;
        while (i < right_start) : (i += 1) {
            out_l[count] = clampSample(self.y[0][i]);
            if (is_stereo) out_r[count] = clampSample(self.y[1][i]);
            count += 1;
        }
        return count;
    }

    fn applyFloor(self: *Decoder, ch: usize, n2: usize) void {
        const fi = self.floor_index[ch];
        const fl = &self.header.floors[fi];
        const fs = &self.floor_state[ch];
        var curve: [MAX_COEFF]i32 = [_]i32{0} ** MAX_COEFF;
        var lx: usize = 0;
        var ly: i32 = fs.fit[0] * @as(i32, fl.mult);
        if (ly < 0) ly = 0;
        if (ly > 255) ly = 255;
        var q: usize = 1;
        while (q < fs.values) : (q += 1) {
            const j: usize = fl.sorted_order[q];
            if (!fs.step2[j]) continue;
            var hy: i32 = fs.fit[j] * @as(i32, fl.mult);
            if (hy < 0) hy = 0;
            if (hy > 255) hy = 255;
            const hx: usize = fl.x[j];
            if (lx != hx) {
                drawLine(&curve, lx, ly, hx, hy, n2);
            }
            lx = hx;
            ly = hy;
        }
        var x: usize = lx;
        while (x < n2) : (x += 1) curve[x] = tw.FLOOR_DB_Q24[@intCast(ly & 255)];
        var i: usize = 0;
        while (i < n2) : (i += 1) {
            const prod = self.res[ch][i] * @as(i64, curve[i]);
            self.spec[ch][i] = (prod + (@as(i64, 1) << 23)) >> 24; // Q20*Q24 -> Q20
        }
    }

    fn decodeResidue(self: *Decoder, re: *const Residue, mapping: *const Mapping, submap: usize, n2: usize, zero_channel: [2]bool, br: *BitReader) Error!void {
        const rtype = re.kind;
        if (rtype > 2) return error.ResidueType;
        // Channels in this submap, in mapping order.
        var sub_ch: [2]usize = .{ 0, 0 };
        var nch: usize = 0;
        var ch: usize = 0;
        while (ch < self.header.channels) : (ch += 1) {
            if (mapping.mux[ch] == submap) {
                sub_ch[nch] = ch;
                nch += 1;
            }
        }
        if (nch == 0) return;
        const cb = &self.header.codebooks[re.classbook];
        if (cb.lookup_type != 0) {
            // Classbook symbols are scalar indices; a VQ classbook is legal in
            // the file but not used by this decoder's accepted feature set.
            if (cb.lookup_type > 2) return error.UnsupportedCodebook;
        }
        const classwords: usize = cb.dimensions;
        if (classwords == 0) return error.BadSetup;
        const classifications: u32 = re.classifications;
        const part_size: usize = @intCast(re.part_size);
        const begin: usize = @intCast(re.begin);
        if (rtype == 2 and nch > 1) {
            const actual: usize = n2 * nch;
            const limit_begin = @min(begin, actual);
            const limit_end = @min(@as(usize, @intCast(re.end)), actual);
            if (limit_end <= limit_begin) return;
            const n_read = limit_end - limit_begin;
            const part_read = n_read / part_size;
            if (part_read == 0) return;
            var temp_classes: [MAX_COEFF]u8 = [_]u8{0} ** MAX_COEFF;
            if (part_read > temp_classes.len) return error.BadSetup;
            // If every channel in the submap is zero, nothing is decoded.
            var any_active = false;
            var si: usize = 0;
            while (si < nch) : (si += 1) {
                if (!zero_channel[sub_ch[si]]) any_active = true;
            }
            if (!any_active) return;
            var pass: usize = 0;
            while (pass < 8) : (pass += 1) {
                var pcount: usize = 0;
                while (pcount < part_read) {
                    const group_len = @min(classwords, part_read - pcount);
                    if (pass == 0) {
                        const temp = try decodeSymbol(cb, br);
                        var t = temp;
                        var idx: usize = classwords;
                        while (idx > 0) {
                            idx -= 1;
                            if (idx < group_len) {
                                if (t >= classifications * 64) return error.BadPacket;
                                temp_classes[pcount + idx] = @intCast(t % classifications);
                            }
                            t /= classifications;
                        }
                    }
                    var k: usize = 0;
                    while (k < group_len) : (k += 1) {
                        const part_index = pcount + k;
                        const cls = temp_classes[part_index];
                        if (cls >= classifications) return error.BadPacket;
                        const braw = re.books[cls][pass];
                        if (braw < 0) continue;
                        const book_idx: usize = @intCast(braw);
                        if (book_idx >= self.header.codebook_count) return error.BadSetup;
                        const book = &self.header.codebooks[book_idx];
                        if (book.lookup_type == 0) return error.UnsupportedCodebook;
                        const dim: usize = book.dimensions;
                        if (dim == 0) return error.BadSetup;
                        const z_start = begin + part_index * part_size;
                        var filled: usize = 0;
                        while (filled < part_size) {
                            const entry = try decodeSymbol(book, br);
                            if (entry >= book.entries) return error.BadPacket;
                            const base = @as(usize, entry) * dim;
                            var j: usize = 0;
                            while (j < dim and filled < part_size) : (j += 1) {
                                const z = z_start + filled;
                                const pos = z % nch;
                                const samp = z / nch;
                                if (samp < n2) {
                                    const target_ch = sub_ch[pos];
                                    if (!zero_channel[target_ch]) {
                                        self.res[target_ch][samp] += @as(i64, book.mults[base + j]);
                                    }
                                }
                                filled += 1;
                            }
                        }
                    }
                    pcount += group_len;
                }
            }
            return;
        }
        // Types 0 and 1, and type 2 with a single channel in the submap.
        const actual: usize = n2;
        const limit_begin = @min(begin, actual);
        const limit_end = @min(@as(usize, @intCast(re.end)), actual);
        if (limit_end <= limit_begin) return;
        const n_read = limit_end - limit_begin;
        const part_read = n_read / part_size;
        if (part_read == 0) return;
        var classes: [2][MAX_COEFF]u8 = [_][MAX_COEFF]u8{[_]u8{0} ** MAX_COEFF} ** 2;
        if (part_read > MAX_COEFF) return error.BadSetup;
        var pass: usize = 0;
        while (pass < 8) : (pass += 1) {
            var pcount: usize = 0;
            while (pcount < part_read) {
                const group_len = @min(classwords, part_read - pcount);
                if (pass == 0) {
                    var si: usize = 0;
                    while (si < nch) : (si += 1) {
                        const target_ch = sub_ch[si];
                        if (zero_channel[target_ch]) continue;
                        const temp = try decodeSymbol(cb, br);
                        var t = temp;
                        var idx: usize = classwords;
                        while (idx > 0) {
                            idx -= 1;
                            if (idx < group_len) {
                                if (t >= classifications * 64) return error.BadPacket;
                                classes[si][pcount + idx] = @intCast(t % classifications);
                            }
                            t /= classifications;
                        }
                    }
                }
                var k: usize = 0;
                while (k < group_len) : (k += 1) {
                    const part_index = pcount + k;
                    const offset = begin + part_index * part_size;
                    var si: usize = 0;
                    while (si < nch) : (si += 1) {
                        const target_ch = sub_ch[si];
                        if (zero_channel[target_ch]) continue;
                        const cls = classes[si][part_index];
                        if (cls >= classifications) return error.BadPacket;
                        const braw = re.books[cls][pass];
                        if (braw < 0) continue;
                        const book_idx: usize = @intCast(braw);
                        if (book_idx >= self.header.codebook_count) return error.BadSetup;
                        const book = &self.header.codebooks[book_idx];
                        if (book.lookup_type == 0) return error.UnsupportedCodebook;
                        const dim: usize = book.dimensions;
                        if (dim == 0) return error.BadSetup;
                        if (rtype == 0) {
                            const step = part_size / dim;
                            if (step == 0) continue;
                            const entries = try std.heap.page_allocator.alloc(u32, step);
                            defer std.heap.page_allocator.free(entries);
                            var e: usize = 0;
                            while (e < step) : (e += 1) entries[e] = try decodeSymbol(book, br);
                            var elem: usize = 0;
                            while (elem < dim) : (elem += 1) {
                                const o = elem * step;
                                var j: usize = 0;
                                while (j < step and o + j < part_size) : (j += 1) {
                                    const pos = offset + o + j;
                                    if (pos < n2) {
                                        const entry = entries[j];
                                        if (entry >= book.entries) return error.BadPacket;
                                        self.res[target_ch][pos] += @as(i64, book.mults[@as(usize, entry) * dim + elem]);
                                    }
                                }
                            }
                        } else {
                            var i: usize = 0;
                            while (i < part_size) {
                                const entry = try decodeSymbol(book, br);
                                if (entry >= book.entries) return error.BadPacket;
                                const base = @as(usize, entry) * dim;
                                var j: usize = 0;
                                while (j < dim and i < part_size) : (j += 1) {
                                    const pos = offset + i;
                                    if (pos < n2) self.res[target_ch][pos] += @as(i64, book.mults[base + j]);
                                    i += 1;
                                }
                            }
                        }
                    }
                }
                pcount += group_len;
            }
        }
    }

    fn imdct(self: *Decoder, spec: []const i64, n: usize, out: [*]i64) void {
        _ = self;
        const n2 = n / 2;
        const table_mask: u64 = 4 * @as(u64, n) - 1;
        const scale: u64 = tw.TWIDDLE_LEN / (4 * n);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const a: u64 = @intCast(2 * i + 1 + n2);
            var acc: i64 = 0;
            var k: usize = 0;
            while (k < n2) : (k += 1) {
                const b: u64 = @intCast(2 * k + 1);
                const t: usize = @intCast((a * b) & table_mask);
                const cosv: i64 = tw.COS_Q22[t * @as(usize, @intCast(scale))];
                acc += spec[k] * cosv;
            }
            // Q20 spectral * Q22 cosine = Q42 sum; convert to Q15.
            out[i] = (acc + (@as(i64, 1) << 26)) >> 27;
        }
    }
};

fn drawLine(out: *[MAX_COEFF]i32, x0: usize, y0: i32, x1_in: usize, y1: i32, n: usize) void {
    if (x1_in <= x0) return;
    const x1 = @min(x1_in, n);
    if (x0 >= x1) return;
    const dy = y1 - y0;
    const adx: i32 = @intCast(x1 - x0);
    var ady = dy;
    if (ady < 0) ady = -ady;
    const base = @divTrunc(dy, adx);
    const sy = if (dy < 0) base - 1 else base + 1;
    ady -= @as(i32, @intCast(if (base < 0) -base else base)) * adx;
    var x = x0;
    var y = y0;
    var err: i32 = 0;
    out[x] = tw.FLOOR_DB_Q24[@intCast(y & 255)];
    x += 1;
    while (x < x1) : (x += 1) {
        err += ady;
        if (err >= adx) {
            err -= adx;
            y += sy;
        } else {
            y += base;
        }
        out[x] = tw.FLOOR_DB_Q24[@intCast(y & 255)];
    }
}

fn windowFor(block_size: usize) ?[]const i32 {
    return switch (block_size) {
        256 => tw.WINDOW_256_Q20[0..],
        512 => tw.WINDOW_512_Q20[0..],
        1024 => tw.WINDOW_1024_Q20[0..],
        2048 => tw.WINDOW_2048_Q20[0..],
        else => null,
    };
}

fn clampSample(v: i64) i16 {
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return @intCast(v);
}

fn wavHeader(buf: *[44]u8, channels: u8, rate: u32, frames: u64) void {
    const data_bytes: u64 = frames * channels * 2;
    const riff_size: u64 = 36 + data_bytes;
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], @intCast(riff_size), .little);
    @memcpy(buf[8..12], "WAVE");
    @memcpy(buf[12..16], "fmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], channels, .little);
    std.mem.writeInt(u32, buf[24..28], rate, .little);
    std.mem.writeInt(u32, buf[28..32], rate * channels * 2, .little);
    std.mem.writeInt(u16, buf[32..34], @as(u16, channels) * 2, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], @intCast(data_bytes), .little);
}

/// Decode an Ogg Vorbis stream straight into a caller-owned bounded Q15
/// interleaved mixer buffer. Packets are decoded one at a time; no whole-PCM
/// intermediate is allocated. Returns error.ClipCap (E_AUDIO_CLIP_CAP) when
/// the stream does not fit `out`.
pub fn decodeOggToSamples(alloc: std.mem.Allocator, bytes: []const u8, out: []i16) Error!Stats {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const hdr = try parseHeader(a, bytes);
    if (hdr.sample_rate != 48_000) return error.BadRate;
    if (hdr.channels != 1 and hdr.channels != 2) return error.BadChannels;

    var scan = ogg.Reader.init(bytes);
    var last_granule: u64 = std.math.maxInt(u64);
    while (true) {
        const maybe_pg = scan.nextPage() catch |e| return mapOgg(e);
        const pg = maybe_pg orelse break;
        if (pg.granule != std.math.maxInt(u64)) last_granule = pg.granule;
    }
    if (last_granule == std.math.maxInt(u64)) return error.BadHeader;
    const total_frames = last_granule;
    const ch: u64 = hdr.channels;
    const need: u64 = total_frames * ch;
    if (need > out.len) return error.ClipCap;

    var dec = Decoder{ .header = hdr };
    var r = ogg.Reader.init(bytes);
    const pkt_buf = try a.alloc(u8, ogg.MAX_PACKET);
    var out_l: [MAX_BLOCK]i16 = undefined;
    var out_r: [MAX_BLOCK]i16 = undefined;
    var stats = Stats{
        .frames = total_frames,
        .channels = hdr.channels,
        .sample_rate = hdr.sample_rate,
        .bytes_written = 0,
    };
    var header_packets: usize = 0;
    while (true) {
        const pkt = (try nextPacketMapped(&r, pkt_buf)) orelse break;
        stats.packets += 1;
        if (header_packets < 3) {
            header_packets += 1;
            continue;
        }
        if (pkt.len == 0) continue;
        if ((pkt[0] & 1) != 0) continue;
        const count = dec.decodePacket(pkt, out_l[0..], out_r[0..], hdr.channels == 2) catch |e| {
            return e;
        };
        stats.audio_packets += 1;
        if (count == 0) continue;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (dec.frame_pos >= total_frames) break;
            const at: usize = @intCast(dec.frame_pos * ch);
            out[at] = out_l[i];
            if (hdr.channels == 2) out[at + 1] = out_r[i];
            dec.frame_pos += 1;
            stats.bytes_written += ch * 2;
        }
    }
    while (dec.frame_pos < total_frames) {
        const at: usize = @intCast(dec.frame_pos * ch);
        out[at] = 0;
        if (hdr.channels == 2) out[at + 1] = 0;
        dec.frame_pos += 1;
        stats.bytes_written += ch * 2;
    }
    return stats;
}

/// Decode an Ogg Vorbis stream to a streaming 16-bit PCM WAV file.
/// No whole-PCM buffer: each packet's samples are written immediately.
pub fn decodeOggToWav(alloc: std.mem.Allocator, bytes: []const u8, wav_path: []const u8) Error!Stats {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const hdr = try parseHeader(a, bytes);
    if (hdr.sample_rate != 48_000) return error.BadRate;
    if (hdr.channels != 1 and hdr.channels != 2) return error.BadChannels;

    // Pre-scan pages for the final granule position (output length).
    var scan = ogg.Reader.init(bytes);
    var total_frames: u64 = 0;
    var last_granule: u64 = std.math.maxInt(u64);
    while (true) {
        const maybe_pg = scan.nextPage() catch |e| return mapOgg(e);
        const pg = maybe_pg orelse break;
        if (pg.granule != std.math.maxInt(u64)) last_granule = pg.granule;
    }
    if (last_granule == std.math.maxInt(u64)) return error.BadHeader;
    total_frames = last_granule;

    const io = std.Io.Threaded.global_single_threaded.io();
    const file = std.Io.Dir.cwd().createFile(io, wav_path, .{ .truncate = true }) catch return error.WriteFailed;
    defer file.close(io);
    var fw_buf: [8192]u8 = undefined;
    var fw = file.writer(io, &fw_buf);
    var hdr_bytes: [44]u8 = undefined;
    wavHeader(&hdr_bytes, hdr.channels, hdr.sample_rate, total_frames);
    fw.interface.writeAll(hdr_bytes[0..]) catch return error.WriteFailed;

    var dec = Decoder{ .header = hdr };
    var r = ogg.Reader.init(bytes);
    const pkt_buf = try a.alloc(u8, ogg.MAX_PACKET);
    var out_l: [MAX_BLOCK]i16 = undefined;
    var out_r: [MAX_BLOCK]i16 = undefined;
    var stats = Stats{
        .frames = total_frames,
        .channels = hdr.channels,
        .sample_rate = hdr.sample_rate,
        .bytes_written = 44,
    };
    var header_packets: usize = 0;
    while (true) {
        const pkt = (try nextPacketMapped(&r, pkt_buf)) orelse break;
        stats.packets += 1;
        if (header_packets < 3) {
            header_packets += 1;
            continue;
        }
        if (pkt.len == 0) continue;
        if ((pkt[0] & 1) != 0) continue; // non-audio packet
        const count = dec.decodePacket(pkt, out_l[0..], out_r[0..], hdr.channels == 2) catch |e| {
            return e;
        };
        stats.audio_packets += 1;
        if (count == 0) continue;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (dec.frame_pos >= total_frames) break;
            var sample_pair: [4]u8 = undefined;
            var nbytes: usize = 0;
            std.mem.writeInt(i16, sample_pair[0..2], out_l[i], .little);
            nbytes += 2;
            if (hdr.channels == 2) {
                std.mem.writeInt(i16, sample_pair[2..4], out_r[i], .little);
                nbytes += 2;
            }
            fw.interface.writeAll(sample_pair[0..nbytes]) catch return error.WriteFailed;
            dec.frame_pos += 1;
            stats.bytes_written += nbytes;
        }
    }
    fw.interface.flush() catch return error.WriteFailed;
    // The stream should have delivered exactly the granule count. If it ended
    // early, zero-fill the remainder explicitly (never silently shorten).
    while (dec.frame_pos < total_frames) {
        var sample_pair: [4]u8 = undefined;
        std.mem.writeInt(i16, sample_pair[0..2], 0, .little);
        if (hdr.channels == 2) std.mem.writeInt(i16, sample_pair[2..4], 0, .little);
        fw.interface.writeAll(sample_pair[0 .. if (hdr.channels == 2) 4 else 2]) catch return error.WriteFailed;
        dec.frame_pos += 1;
        stats.bytes_written += if (hdr.channels == 2) 4 else 2;
    }
    fw.interface.flush() catch return error.WriteFailed;
    return stats;
}
