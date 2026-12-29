//! C8b stream framing for netcode packets.
//!
//! One frame on a byte stream (TCP) or one binary WebSocket message is:
//!
//!   0  payload_len u16 LE   2  checksum u16 LE   4  payload bytes
//!
//! `payload` is one `LC8N` packet from `netcode.zig`. The checksum is the
//! low 16 bits of FNV-1a-32 over the payload. The module is socket-free and
//! builds for wasm32-freestanding, so the browser WebSocket code and the
//! native TCP transport share the same wire format.
//!
//! Errors are negative `i32` values in the C8b frame range (-30..-35); core
//! error codes stay -1..-21.

const std = @import("std");
const nc = @import("netcode.zig");

pub const FRAME_HEADER: usize = 4;
pub const MAX_FRAME_PAYLOAD: usize = nc.MAX_PACKET_BYTES;
pub const MAX_FRAME_BYTES: usize = FRAME_HEADER + MAX_FRAME_PAYLOAD;
/// Two maximum frames plus one header so a partial tail always fits.
pub const DECODER_BUFFER: usize = 2 * MAX_FRAME_BYTES;

pub const ERR_OK: i32 = nc.ERR_OK;
pub const ERR_FRAME_BAD_ARG: i32 = -30;
pub const ERR_FRAME_CAP: i32 = -31;
pub const ERR_FRAME_LENGTH: i32 = -32;
pub const ERR_FRAME_CHECKSUM: i32 = -33;
pub const ERR_FRAME_OVERFLOW: i32 = -34;
pub const ERR_FRAME_EMPTY: i32 = -35;

pub fn errorName(code: i32) []const u8 {
    if (code >= -35 and code <= -30) {
        return switch (code) {
            ERR_FRAME_BAD_ARG => "frame: bad argument",
            ERR_FRAME_CAP => "frame: output buffer too small",
            ERR_FRAME_LENGTH => "frame: length out of range",
            ERR_FRAME_CHECKSUM => "frame: checksum mismatch",
            ERR_FRAME_OVERFLOW => "frame: decoder buffer overflow",
            ERR_FRAME_EMPTY => "frame: empty payload",
            else => "frame: unknown error",
        };
    }
    return nc.errorName(code);
}

/// FNV-1a-32 folded to 16 bits.
pub fn checksum(payload: []const u8) u16 {
    var h: u32 = 0x811C_9DC5;
    for (payload) |b| {
        h ^= b;
        h *%= 0x0100_0193;
    }
    return @truncate((h ^ (h >> 16)) & 0xFFFF);
}

fn putU16(out: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, out[off..][0..2], v, .little);
}
fn getU16(in: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, in[off..][0..2], .little);
}

/// Encode one frame. Returns the frame length (>= 4), or a negative error.
pub fn encodeFrame(payload: []const u8, out: []u8) i32 {
    if (payload.len == 0) return ERR_FRAME_EMPTY;
    if (payload.len > MAX_FRAME_PAYLOAD) return ERR_FRAME_LENGTH;
    const need = FRAME_HEADER + payload.len;
    if (out.len < need) return ERR_FRAME_CAP;
    putU16(out, 0, @intCast(payload.len));
    putU16(out, 2, checksum(payload));
    @memcpy(out[FRAME_HEADER..need], payload);
    return @intCast(need);
}

/// Stream decoder. Feed bytes in any chunk size; pull complete frames out.
pub const Decoder = struct {
    buf: [DECODER_BUFFER]u8 = undefined,
    len: usize = 0,
    frames: u32 = 0,
    length_errors: u32 = 0,
    checksum_errors: u32 = 0,
    overflow_errors: u32 = 0,

    pub fn reset(self: *Decoder) void {
        self.len = 0;
    }

    /// Append bytes. Returns ERR_OK or ERR_FRAME_OVERFLOW (data is dropped
    /// and the buffer is reset; the caller should close the connection).
    pub fn feed(self: *Decoder, bytes: []const u8) i32 {
        if (bytes.len > DECODER_BUFFER - self.len) {
            self.overflow_errors += 1;
            self.len = 0;
            return ERR_FRAME_OVERFLOW;
        }
        @memcpy(self.buf[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
        return nc.ERR_OK;
    }

    fn consume(self: *Decoder, n: usize) void {
        const rest = self.len - n;
        std.mem.copyForwards(u8, self.buf[0..rest], self.buf[n..self.len]);
        self.len = rest;
    }

    /// Take the next complete frame. Returns:
    ///   > 0  payload length copied to `out`
    ///     0  no complete frame yet
    ///   < 0  malformed frame (the header is consumed; the decoder stays usable)
    pub fn next(self: *Decoder, out: []u8) i32 {
        if (self.len < FRAME_HEADER) return 0;
        const plen: usize = getU16(&self.buf, 0);
        if (plen == 0 or plen > MAX_FRAME_PAYLOAD) {
            self.length_errors += 1;
            self.consume(FRAME_HEADER);
            return ERR_FRAME_LENGTH;
        }
        if (out.len < plen) return ERR_FRAME_CAP;
        if (self.len < FRAME_HEADER + plen) return 0;
        const want = getU16(&self.buf, 2);
        const got = checksum(self.buf[FRAME_HEADER .. FRAME_HEADER + plen]);
        if (want != got) {
            self.checksum_errors += 1;
            self.consume(FRAME_HEADER + plen);
            return ERR_FRAME_CHECKSUM;
        }
        @memcpy(out[0..plen], self.buf[FRAME_HEADER .. FRAME_HEADER + plen]);
        self.consume(FRAME_HEADER + plen);
        self.frames += 1;
        return @intCast(plen);
    }

    /// Bytes still buffered as a partial frame.
    pub fn pending(self: *const Decoder) usize {
        return self.len;
    }
};

/// Error name covering both frame codes and core codes.
pub fn nameFor(code: i32) []const u8 {
    if (code >= ERR_FRAME_EMPTY and code <= ERR_FRAME_BAD_ARG) return errorName(code);
    return nc.errorName(code);
}
