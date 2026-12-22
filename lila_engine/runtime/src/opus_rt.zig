//! Slice 14d-2c: native-only Ogg Opus clip decode into the bounded 48 kHz
//! mixer clip store. Imported only under the native+OPUS comptime guard in
//! audio.zig; the Wasm build never analyzes this file.
//!
//! Packets are decoded one at a time straight into the caller's bounded i16
//! slice. No whole-stream PCM buffer is allocated. Return values map to the
//! clip API: 0 on success, -2 E_AUDIO_CLIP_CAP on overflow, -3 on decode
//! failure (the named E_OPUS_* error is printed).

const std = @import("std");
const opus = @import("opus.zig");
const ogg = @import("ogg.zig");
const celt = @import("opus_celt.zig");

pub const Error = error{ ClipCap, DecodeFailed };

pub const Stats = struct {
    frames: u64,
    channels: u32,
    sample_rate: u32 = 48_000,
};

var last_msg_buf: [96]u8 = undefined;
var last_msg_len: usize = 0;

fn setLast(msg: []const u8) void {
    const n = @min(msg.len, last_msg_buf.len);
    @memcpy(last_msg_buf[0..n], msg[0..n]);
    last_msg_len = n;
}

pub fn lastErrorMessage() []const u8 {
    return last_msg_buf[0..last_msg_len];
}

/// Decode an Ogg Opus stream (mapping family 0, mono/stereo, CELT configs
/// 16..31) straight into `out`, which is the remaining bounded mixer clip
/// store. The natural output length is last_granule - pre_skip frames.
pub fn decodeOggToSamples(bytes: []const u8, out: []i16) Error!Stats {
    const info = opus.parse(bytes) catch |e| {
        setLast(opus.errorName(e));
        return error.DecodeFailed;
    };
    if (info.mapping_family != 0 or info.channels == 0 or info.channels > 2) {
        setLast("E_OPUS_BAD_CHANNELS");
        return error.DecodeFailed;
    }
    const out_frames: u64 = if (info.last_granule > info.pre_skip) info.last_granule - info.pre_skip else 0;
    if (out_frames == 0) {
        setLast("E_OPUS_BAD_PACKET");
        return error.DecodeFailed;
    }
    const ch: u64 = info.channels;
    const nsamp: u64 = out_frames * ch;
    if (nsamp > out.len) {
        setLast("E_AUDIO_CLIP_CAP");
        return error.ClipCap;
    }
    const target: usize = @intCast(nsamp);

    var dec = celt.Decoder.init(info.channels, info.pre_skip, out_frames);
    var r = ogg.Reader.init(bytes);
    var pkt_buf: [ogg.MAX_PACKET]u8 = undefined;
    var hi: usize = 0;
    while (hi < 2) : (hi += 1) {
        _ = r.nextPacket(pkt_buf[0..]) catch {
            setLast("E_OGG_TRUNCATED");
            return error.DecodeFailed;
        };
    }
    var written: usize = 0;
    while (true) {
        const maybe = r.nextPacket(pkt_buf[0..]) catch {
            setLast("E_OGG_TRUNCATED");
            return error.DecodeFailed;
        };
        const pkt = maybe orelse break;
        if (pkt.len == 0) continue;
        const n = dec.decodePacket(pkt, out[written..target]) catch |e| {
            var ebuf: [96]u8 = undefined;
            setLast(celt.errorMessage(e, dec.last_config, &ebuf));
            return error.DecodeFailed;
        };
        written += n;
    }
    if (written < target) @memset(out[written..target], 0);
    return .{ .frames = out_frames, .channels = @intCast(ch), .sample_rate = 48_000 };
}
