//! Slice 14d-1: Ogg Opus container/header parse and packet TOC scan only.
//!
//! The Ogg pages, CRC32, serial binding and packet join come from the existing
//! `ogg.zig` reader (no second container reader). On top of that this file:
//!   - parses `OpusHead` (version, channels, pre-skip, input rate, output gain,
//!     mapping family) and `OpusTags` (vendor string, comment count/lengths);
//!   - walks every audio packet, parses the Opus TOC byte (config, stereo,
//!     frame-count code), sums the 48 kHz frame durations, checks the packet
//!     length/frame-count law, and compares page granules with the sum.
//!
//! No PCM decode lives here. Named errors:
//!   E_OPUS_BAD_MAGIC, E_OPUS_BAD_VERSION, E_OPUS_BAD_CHANNELS,
//!   E_OPUS_BAD_MAPPING, E_OPUS_BAD_TAGS, E_OPUS_TRUNCATED,
//!   E_OPUS_BAD_PACKET, E_OPUS_BAD_GRANULE,
//!   plus the reused Ogg container names E_OGG_BAD_CRC / E_OGG_BAD_CAPTURE /
//!   E_OGG_BAD_VERSION / E_OGG_BAD_SERIAL / E_OGG_TRUNCATED /
//!   E_OGG_BAD_CONTINUATION / E_OGG_PACKET_CAP.

const std = @import("std");
const ogg = @import("ogg.zig");

pub const Error = error{
    BadMagic,
    BadVersion,
    BadChannels,
    BadMapping,
    BadTags,
    Truncated,
    BadPacket,
    BadGranule,
    OggBadCapture,
    OggBadVersion,
    OggBadSerial,
    OggTruncated,
    OggBadCrc,
    OggBadContinuation,
    OggPacketCap,
};

pub fn errorName(err: anyerror) []const u8 {
    return switch (err) {
        error.BadMagic => "E_OPUS_BAD_MAGIC",
        error.BadVersion => "E_OPUS_BAD_VERSION",
        error.BadChannels => "E_OPUS_BAD_CHANNELS",
        error.BadMapping => "E_OPUS_BAD_MAPPING",
        error.BadTags => "E_OPUS_BAD_TAGS",
        error.Truncated => "E_OPUS_TRUNCATED",
        error.BadPacket => "E_OPUS_BAD_PACKET",
        error.BadGranule => "E_OPUS_BAD_GRANULE",
        error.OggBadCapture => "E_OGG_BAD_CAPTURE",
        error.OggBadVersion => "E_OGG_BAD_VERSION",
        error.OggBadSerial => "E_OGG_BAD_SERIAL",
        error.OggTruncated => "E_OGG_TRUNCATED",
        error.OggBadCrc => "E_OGG_BAD_CRC",
        error.OggBadContinuation => "E_OGG_BAD_CONTINUATION",
        error.OggPacketCap => "E_OGG_PACKET_CAP",
        else => "E_OPUS_BAD_PACKET",
    };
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

fn rd16(b: []const u8, o: usize) u16 {
    return @as(u16, b[o]) | (@as(u16, b[o + 1]) << 8);
}

fn rd32(b: []const u8, o: usize) u32 {
    return @as(u32, b[o]) |
        (@as(u32, b[o + 1]) << 8) |
        (@as(u32, b[o + 2]) << 16) |
        (@as(u32, b[o + 3]) << 24);
}

pub const Result = struct {
    version: u8 = 0,
    channels: u8 = 0,
    pre_skip: u16 = 0,
    input_rate: u32 = 0,
    output_gain: i16 = 0,
    mapping_family: u8 = 0,
    stream_count: u8 = 0,
    coupled_count: u8 = 0,
    vendor_len: u32 = 0,
    comment_count: u32 = 0,
    pages: usize = 0,
    packets: usize = 0,
    total_frames: u64 = 0,
    toc_config: u8 = 0,
    first_granule: u64 = 0,
    last_granule: u64 = 0,
};

const Head = struct {
    version: u8,
    channels: u8,
    pre_skip: u16,
    input_rate: u32,
    output_gain: i16,
    mapping_family: u8,
    stream_count: u8,
    coupled_count: u8,
};

fn parseHead(p: []const u8) Error!Head {
    if (p.len < 8) {
        if (p.len > 0 and std.mem.startsWith(u8, "OpusHead", p)) return error.Truncated;
        return error.BadMagic;
    }
    if (!std.mem.eql(u8, p[0..8], "OpusHead")) return error.BadMagic;
    if (p.len < 19) return error.Truncated;
    const version = p[8];
    // RFC 7845: version numbers above 15 are not backward compatible.
    if (version > 15) return error.BadVersion;
    const channels = p[9];
    if (channels == 0) return error.BadChannels;
    const pre_skip = rd16(p, 10);
    const input_rate = rd32(p, 12);
    const output_gain: i16 = @bitCast(rd16(p, 16));
    const family = p[18];
    if (family != 0 and family != 1 and family != 255) return error.BadMapping;
    var streams: u8 = 1;
    var coupled: u8 = 0;
    if (family == 0) {
        if (channels > 2) return error.BadChannels;
    } else {
        if (p.len < 21 + @as(usize, channels)) return error.Truncated;
        streams = p[19];
        coupled = p[20];
        if (streams == 0 or coupled > streams) return error.BadMapping;
        const total_ch: u32 = @as(u32, streams) + @as(u32, coupled);
        if (@as(u32, channels) > total_ch) return error.BadMapping;
        var mi: usize = 0;
        while (mi < channels) : (mi += 1) {
            const m = p[21 + mi];
            if (m != 255 and @as(u32, m) >= total_ch) return error.BadMapping;
        }
    }
    return .{
        .version = version,
        .channels = channels,
        .pre_skip = pre_skip,
        .input_rate = input_rate,
        .output_gain = output_gain,
        .mapping_family = family,
        .stream_count = streams,
        .coupled_count = coupled,
    };
}

const Tags = struct {
    vendor_len: u32,
    comment_count: u32,
};

fn parseTags(p: []const u8) Error!Tags {
    if (p.len < 8) {
        if (p.len > 0 and std.mem.startsWith(u8, "OpusTags", p)) return error.Truncated;
        return error.BadTags;
    }
    if (!std.mem.eql(u8, p[0..8], "OpusTags")) return error.BadTags;
    if (p.len < 12) return error.Truncated;
    const vendor_len = rd32(p, 8);
    var pos: usize = 12;
    if (@as(usize, vendor_len) > p.len - pos) return error.Truncated;
    pos += @as(usize, vendor_len);
    if (p.len - pos < 4) return error.Truncated;
    const comment_count = rd32(p, pos);
    pos += 4;
    var ci: u32 = 0;
    while (ci < comment_count) : (ci += 1) {
        if (p.len - pos < 4) return error.Truncated;
        const clen = rd32(p, pos);
        pos += 4;
        if (@as(usize, clen) > p.len - pos) return error.Truncated;
        pos += @as(usize, clen);
    }
    return .{ .vendor_len = vendor_len, .comment_count = comment_count };
}

/// Opus TOC config -> frame duration in samples at 48 kHz.
/// 0..11 SILK-only NB/MB/WB (10/20/40/60 ms), 12..15 Hybrid SWB/FB
/// (10/20 ms), 16..31 CELT NB/WB/SWB/FB (2.5/5/10/20 ms).
fn configSamples(config: u8) u32 {
    if (config < 12) {
        return switch (config % 4) {
            0 => 480,
            1 => 960,
            2 => 1920,
            else => 2880,
        };
    }
    if (config < 16) return if ((config & 1) == 0) 480 else 960;
    return switch (config % 4) {
        0 => 120,
        1 => 240,
        2 => 480,
        else => 960,
    };
}

const PacketInfo = struct {
    config: u8,
    frames: u32,
    duration: u64,
};

/// Parse the Opus TOC and check the packet length against the demanded frame
/// count. Code 0 = 1 frame, code 1 = 2 equal frames (payload must be even),
/// code 2 = 2 different frames (length byte at the end), code 3 = 1..48
/// frames from the second byte (padding and VBR length table handled).
fn parsePacket(pkt: []const u8) Error!PacketInfo {
    if (pkt.len < 1) return error.BadPacket;
    const toc = pkt[0];
    const config: u8 = toc >> 3;
    const code: u8 = toc & 3;
    const fs = configSamples(config);
    const payload = pkt[1..];
    var frames: u32 = 0;

    switch (code) {
        0 => {
            frames = 1;
            if (payload.len < 1) return error.BadPacket;
        },
        1 => {
            frames = 2;
            if (payload.len < 2 or (payload.len % 2) != 0) return error.BadPacket;
        },
        2 => {
            frames = 2;
            if (payload.len < 3) return error.BadPacket;
            const last: usize = payload[payload.len - 1];
            const rem = payload.len - 1;
            if (last == 0 or last >= rem) return error.BadPacket;
        },
        3 => {
            if (payload.len < 1) return error.BadPacket;
            const ch = payload[0];
            frames = ch & 0x3f;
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
            if ((ch & 0x80) != 0) {
                // VBR: frames-1 lengths are coded before the frame bytes.
                var q: usize = pos;
                const end = pos + avail;
                var sum: usize = 0;
                var fi: u32 = 0;
                while (fi + 1 < frames) : (fi += 1) {
                    if (q >= end) return error.BadPacket;
                    const b0 = payload[q];
                    var sz: usize = 0;
                    if (b0 < 252) {
                        sz = b0;
                        q += 1;
                    } else {
                        if (q + 1 >= end) return error.BadPacket;
                        sz = 252 + (@as(usize, b0 - 252) * 256) + @as(usize, payload[q + 1]);
                        q += 2;
                    }
                    if (sz > 1275) return error.BadPacket;
                    sum += sz;
                    if (sum > end - q) return error.BadPacket;
                }
                const last_sz = (end - q) - sum;
                if (last_sz > 1275) return error.BadPacket;
            } else {
                // CBR: equal frame sizes; total data must split evenly.
                if (avail < frames or (avail % frames) != 0) return error.BadPacket;
                if ((avail / frames) > 1275) return error.BadPacket;
            }
        },
        else => return error.BadPacket,
    }
    const duration: u64 = @as(u64, fs) * @as(u64, frames);
    if (duration > 5760) return error.BadPacket; // max packet duration 120 ms
    return .{ .config = config, .frames = frames, .duration = duration };
}

/// Parse one Ogg Opus file with the existing Ogg page/CRC reader.
pub fn parse(bytes: []const u8) Error!Result {
    var r = ogg.Reader.init(bytes);
    var pkt_buf: [ogg.MAX_PACKET]u8 = undefined;

    const p0 = (r.nextPacket(pkt_buf[0..]) catch |e| return mapOgg(e)) orelse return error.Truncated;
    const head = try parseHead(p0);
    if (r.page.granule != 0) return error.BadGranule;

    const p1 = (r.nextPacket(pkt_buf[0..]) catch |e| return mapOgg(e)) orelse return error.BadTags;
    const tags = try parseTags(p1);
    if (r.page.granule != 0) return error.BadGranule;

    var out = Result{
        .version = head.version,
        .channels = head.channels,
        .pre_skip = head.pre_skip,
        .input_rate = head.input_rate,
        .output_gain = head.output_gain,
        .mapping_family = head.mapping_family,
        .stream_count = head.stream_count,
        .coupled_count = head.coupled_count,
        .vendor_len = tags.vendor_len,
        .comment_count = tags.comment_count,
    };

    var total: u64 = 0;
    var last_pkt_dur: u64 = 0;
    var have_page = false;
    var cur_seq: u32 = 0;
    var cur_gran: u64 = 0;
    var cur_cum: u64 = 0;
    var prev_gran: u64 = 0;
    var first_gran: u64 = 0;
    var saw_config = false;
    var audio_packets: usize = 0;

    while (true) {
        const pkt = (r.nextPacket(pkt_buf[0..]) catch |e| return mapOgg(e)) orelse break;
        const pi = try parsePacket(pkt);
        if (!saw_config) {
            out.toc_config = pi.config;
            saw_config = true;
        }
        audio_packets += 1;
        total += pi.duration;
        last_pkt_dur = pi.duration;
        const pg = r.page;
        if (pg.granule == std.math.maxInt(u64)) return error.BadGranule;
        if (!have_page) {
            have_page = true;
            cur_seq = pg.sequence;
            cur_gran = pg.granule;
            first_gran = pg.granule;
            prev_gran = pg.granule;
            cur_cum = total;
        } else if (pg.sequence != cur_seq) {
            // Every page that completes audio packets except the last must
            // match the summed duration exactly.
            if (cur_gran != cur_cum) return error.BadGranule;
            if (pg.granule < prev_gran) return error.BadGranule;
            prev_gran = pg.granule;
            cur_seq = pg.sequence;
            cur_gran = pg.granule;
            cur_cum = total;
        } else {
            cur_cum = total;
        }
    }
    if (!have_page or audio_packets == 0) return error.BadPacket;
    // Last page may trim the end of the final packet, but no more than that.
    if (cur_gran > total) return error.BadGranule;
    if (total - cur_gran > last_pkt_dur) return error.BadGranule;

    out.pages = r.stats.pages;
    out.packets = audio_packets;
    out.total_frames = total;
    out.first_granule = first_gran;
    out.last_granule = cur_gran;
    return out;
}

fn writePage(buf: []u8, pos: *usize, header_type: u8, granule: u64, seq: u32, body: []const u8) void {
    const start = pos.*;
    @memset(buf[start .. start + 28 + body.len], 0);
    buf[start] = 'O';
    buf[start + 1] = 'g';
    buf[start + 2] = 'g';
    buf[start + 3] = 'S';
    buf[start + 4] = 0;
    buf[start + 5] = header_type;
    std.mem.writeInt(u64, buf[start + 6 ..][0..8], granule, .little);
    std.mem.writeInt(u32, buf[start + 14 ..][0..4], 1, .little);
    std.mem.writeInt(u32, buf[start + 18 ..][0..4], seq, .little);
    buf[start + 26] = 1;
    buf[start + 27] = @intCast(body.len);
    @memcpy(buf[start + 28 .. start + 28 + body.len], body);
    const page = buf[start .. start + 28 + body.len];
    const crc = ogg.oggCrc(page);
    std.mem.writeInt(u32, buf[start + 22 ..][0..4], crc, .little);
    pos.* = start + 28 + body.len;
}

/// Tiny reachable entry point for the OPUS-gated bridge export. Builds one
/// valid 3-page Opus stream in a stack buffer, runs the real page/CRC/packet
/// parse, and returns 1 when the header/TOC/granule facts match.
pub fn abiProbe() callconv(.c) i32 {
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    const head = [_]u8{ 'O', 'p', 'u', 's', 'H', 'e', 'a', 'd', 1, 1, 0x38, 0x01, 0x80, 0xbb, 0, 0, 0, 0, 0 };
    const tags = [_]u8{ 'O', 'p', 'u', 's', 'T', 'a', 'g', 's', 0, 0, 0, 0, 0, 0, 0, 0 };
    const audio = [_]u8{ 0x00, 0xAA };
    writePage(buf[0..], &n, 2, 0, 0, head[0..]);
    writePage(buf[0..], &n, 0, 0, 1, tags[0..]);
    writePage(buf[0..], &n, 4, 480, 2, audio[0..]);
    const r = parse(buf[0..n]) catch return -1;
    if (r.channels != 1 or r.input_rate != 48000 or r.pre_skip != 312) return -1;
    if (r.mapping_family != 0 or r.packets != 1 or r.total_frames != 480) return -1;
    if (r.toc_config != 0 or r.first_granule != 480 or r.last_granule != 480) return -1;
    return 1;
}
