//! Slice 14c-1: streaming, integer-only Ogg container reader.
//!
//! The reader consumes an Ogg byte stream sequentially from a slice. It finds
//! page boundaries, reads each page header and segment table, verifies the
//! standard Ogg CRC32 (polynomial 0x04c11db7, initial value 0, checksum field
//! zeroed), and joins the at-most-255-byte lacing segments into packets.
//! Packets may span pages (continued header flag 0x01) and may end mid-page.
//! No PCM decode and no floating point live here.
//!
//! Error names are stable strings for probes and gates:
//!   E_OGG_BAD_CAPTURE, E_OGG_BAD_VERSION, E_OGG_BAD_SERIAL,
//!   E_OGG_TRUNCATED, E_OGG_BAD_CRC, E_OGG_BAD_CONTINUATION,
//!   E_OGG_PACKET_CAP.

pub const Error = error{
    BadCapture,
    BadVersion,
    BadSerial,
    Truncated,
    BadCrc,
    BadContinuation,
    PacketCap,
};

pub const OGG_CRC_POLY: u32 = 0x04c1_1db7;
pub const MAX_PACKET: usize = 65_536;

pub fn errorName(err: Error) []const u8 {
    return switch (err) {
        error.BadCapture => "E_OGG_BAD_CAPTURE",
        error.BadVersion => "E_OGG_BAD_VERSION",
        error.BadSerial => "E_OGG_BAD_SERIAL",
        error.Truncated => "E_OGG_TRUNCATED",
        error.BadCrc => "E_OGG_BAD_CRC",
        error.BadContinuation => "E_OGG_BAD_CONTINUATION",
        error.PacketCap => "E_OGG_PACKET_CAP",
    };
}

pub const Page = struct {
    header_type: u8,
    granule: u64,
    serial: u32,
    sequence: u32,
    checksum: u32,
    segment_count: u8,
    /// Lacing values (bytes into the source slice).
    segments: []const u8,
    /// Page body (bytes into the source slice).
    body: []const u8,
};

pub const Stats = struct {
    pages: usize = 0,
    packets: usize = 0,
    packet_bytes: usize = 0,
    max_packet: usize = 0,
    continued_pages: usize = 0,
    split_packets: usize = 0,
    mid_page_ends: usize = 0,
};

fn rd32(b: []const u8, o: usize) u32 {
    return @as(u32, b[o]) |
        (@as(u32, b[o + 1]) << 8) |
        (@as(u32, b[o + 2]) << 16) |
        (@as(u32, b[o + 3]) << 24);
}

fn rd64(b: []const u8, o: usize) u64 {
    return @as(u64, rd32(b, o)) | (@as(u64, rd32(b, o + 4)) << 32);
}

/// Ogg CRC32: polynomial 0x04c11db7, initial value 0, no final xor, MSB-first.
/// Bytes 22..26 (the stored checksum field) are treated as zero.
pub fn oggCrc(bytes: []const u8) u32 {
    var crc: u32 = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const raw = bytes[i];
        const b: u8 = if (i >= 22 and i < 26) 0 else raw;
        crc ^= @as(u32, b) << 24;
        var bit: u8 = 0;
        while (bit < 8) : (bit += 1) {
            crc = if ((crc & 0x8000_0000) != 0)
                (crc << 1) ^ OGG_CRC_POLY
            else
                crc << 1;
        }
    }
    return crc;
}

/// Sequential Ogg reader. The same Reader exposes both `nextPage` (page view)
/// and `nextPacket` (packet view over the page stream). `nextPacket` owns the
/// page cursor; use one Reader per view.
pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,
    serial: u32 = 0,
    serial_known: bool = false,
    stats: Stats = .{},

    // Packet-view cursor into the current page.
    page_active: bool = false,
    page: Page = undefined,
    seg_index: usize = 0,
    body_index: usize = 0,

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    /// Read and validate the next Ogg page. Returns null at clean end of input.
    pub fn nextPage(self: *Reader) Error!?Page {
        if (self.pos >= self.data.len) return null;
        const start = self.pos;
        const d = self.data;
        if (d.len - start < 27) return error.Truncated;
        if (d[start] != 'O' or d[start + 1] != 'g' or d[start + 2] != 'g' or d[start + 3] != 'S')
            return error.BadCapture;
        if (d[start + 4] != 0) return error.BadVersion;

        const page_segments: usize = d[start + 26];
        const header_end = start + 27 + page_segments;
        if (header_end > d.len) return error.Truncated;
        const segments = d[start + 27 .. header_end];
        var body_len: usize = 0;
        for (segments) |s| body_len += s;
        const total = header_end + body_len;
        if (total > d.len) return error.Truncated;

        const page_bytes = d[start..total];
        const stored_crc = rd32(page_bytes, 22);
        const calc_crc = oggCrc(page_bytes);
        const crc_enable: bool = true; // OGG_CRC_ENABLE
        if (crc_enable and calc_crc != stored_crc) return error.BadCrc;

        const serial = rd32(page_bytes, 14);
        if (self.serial_known) {
            if (serial != self.serial) return error.BadSerial;
        } else {
            self.serial = serial;
            self.serial_known = true;
        }

        const page = Page{
            .header_type = page_bytes[5],
            .granule = rd64(page_bytes, 6),
            .serial = serial,
            .sequence = rd32(page_bytes, 18),
            .checksum = stored_crc,
            .segment_count = @intCast(page_segments),
            .segments = segments,
            .body = page_bytes[header_end - start ..],
        };
        self.pos = total;
        self.stats.pages += 1;
        if ((page.header_type & 1) != 0) self.stats.continued_pages += 1;
        return page;
    }

    /// Assemble and return the next packet into `out`. Segments of length 255
    /// continue the packet; a segment below 255 ends it. A packet that starts
    /// on one page and ends on a later page is joined here; a packet that ends
    /// before the last segment of its page leaves `seg_index` mid-page for the
    /// next call. Returns null after a clean end of the stream.
    pub fn nextPacket(self: *Reader, out: []u8) Error!?[]const u8 {
        var out_len: usize = 0;
        var in_packet = false;
        var packet_page: usize = 0;

        while (true) {
            if (!self.page_active) {
                const p = (try self.nextPage()) orelse {
                    if (in_packet) return error.Truncated;
                    return null;
                };
                const cont = (p.header_type & 1) != 0;
                if (cont != in_packet) return error.BadContinuation;
                self.page = p;
                self.page_active = true;
                self.seg_index = 0;
                self.body_index = 0;
                if (p.segments.len == 0) {
                    self.page_active = false;
                    continue;
                }
            }

            if (self.seg_index >= self.page.segments.len) {
                self.page_active = false;
                continue;
            }

            const seg_len: usize = self.page.segments[self.seg_index];
            if (!in_packet) {
                in_packet = true;
                packet_page = self.stats.pages;
                out_len = 0;
            }
            self.seg_index += 1;
            if (out_len + seg_len > out.len or out_len + seg_len > MAX_PACKET)
                return error.PacketCap;

            const body_start = self.body_index;
            if (seg_len != 0) {
                @memcpy(out[out_len .. out_len + seg_len], self.page.body[body_start .. body_start + seg_len]);
            }
            self.body_index += seg_len;
            out_len += seg_len;

            if (seg_len < 255) {
                if (packet_page != self.stats.pages) self.stats.split_packets += 1;
                if (self.seg_index < self.page.segments.len) self.stats.mid_page_ends += 1;
                self.stats.packets += 1;
                self.stats.packet_bytes += out_len;
                if (out_len > self.stats.max_packet) self.stats.max_packet = out_len;
                return out[0..out_len];
            }
        }
    }
};

/// Tiny reachable entry point for the OGG-gated bridge export. It parses one
/// built-in page through the real page/CRC/packet path, so enabling the knob
/// links the reader and disabling it links nothing from this file.
pub fn abiProbe() callconv(.c) i32 {
    var buf: [29]u8 = [_]u8{0} ** 29;
    buf[0] = 'O';
    buf[1] = 'g';
    buf[2] = 'g';
    buf[3] = 'S';
    buf[4] = 0; // version
    buf[5] = 0; // header type
    buf[14] = 1; // stream serial = 1
    buf[26] = 1; // one segment
    buf[27] = 1; // segment length = 1
    buf[28] = 'X';
    const crc = oggCrc(buf[0..]);
    buf[22] = @truncate(crc);
    buf[23] = @truncate(crc >> 8);
    buf[24] = @truncate(crc >> 16);
    buf[25] = @truncate(crc >> 24);
    var r = Reader.init(buf[0..]);
    var out: [8]u8 = undefined;
    const p = (r.nextPacket(out[0..]) catch return -1) orelse return -1;
    if (p.len != 1 or p[0] != 'X' or r.stats.pages != 1) return -1;
    return 1;
}

