//! Slice 14c-3: live output sink for the 48 kHz Q1.15 mixer.
//!
//! The runner feeds each 256-frame block copied from the mixer to one sink:
//!   null            consumes the samples and discards them
//!   capture:<path>  writes the exact WAV bytes `--audio-render` produces
//!   alsa            writes 48 kHz stereo S16_LE to ALSA behind AUDIO_SINK
//!
//! The ALSA path is loaded dynamically (libasound.so.2) and compiled only when
//! the AUDIO_SINK profile knob is on. Missing library/symbol/device returns the
//! named E_AUDIO_NO_DEVICE error; the runner keeps the game running.

const std = @import("std");
const engine_config = @import("engine_config.zig");

pub const NO_DEVICE = "E_AUDIO_NO_DEVICE";
pub const BAD_SPEC = "E_AUDIO_SINK_BAD_SPEC";
pub const FILE_ERROR = "E_AUDIO_SINK_FILE";
pub const WRITE_ERROR = "E_AUDIO_SINK_WRITE";

const AlsaOut = struct {
    lib: std.DynLib,
    handle: ?*anyopaque,
    writei: *const fn (?*anyopaque, [*]const u8, c_ulong) callconv(.c) c_long,
    prepare: ?*const fn (?*anyopaque) callconv(.c) c_int,
    drain: ?*const fn (?*anyopaque) callconv(.c) c_int,
    close_fn: *const fn (?*anyopaque) callconv(.c) c_int,
};

pub const AudioSink = struct {
    kind: enum { null_sink, capture, alsa },
    path: []const u8 = "",
    file: ?std.Io.File = null,
    alsa: ?AlsaOut = null,
    frames: u64 = 0,
    bytes: u64 = 0,

    /// Consume one 256-frame stereo block using the exact same integer sample
    /// packing as `--audio-render`. Returns false on a write/device failure.
    pub fn writeBlock(self: *AudioSink, io: StdIo, al: []const i16, ar: []const i16) bool {
        const n: usize = @min(@min(al.len, ar.len), 256);
        var ab: [1024]u8 = undefined;
        var ak: usize = 0;
        while (ak < n) : (ak += 1) {
            std.mem.writeInt(i16, ab[ak * 4 ..][0..2], al[ak], .little);
            std.mem.writeInt(i16, ab[ak * 4 + 2 ..][0..2], ar[ak], .little);
        }
        switch (self.kind) {
            .null_sink => {
                self.frames += n;
                return true;
            },
            .capture => {
                const f = self.file orelse return false;
                if (!writeBytes(f, io, ab[0 .. n * 4])) return false;
                self.frames += n;
                self.bytes += n * 4;
                return true;
            },
            .alsa => {
                if (self.alsa == null) return false;
                const a = &self.alsa.?;
                const base: [*]const u8 = ab[0..].ptr;
                var done: usize = 0;
                while (done < n) {
                    const rc = a.writei(a.handle, base + done * 4, @intCast(n - done));
                    if (rc > 0) {
                        done += @intCast(rc);
                    } else if (rc == -32) { // -EPIPE: underrun, prepare and retry
                        if (a.prepare) |pf| _ = pf(a.handle);
                    } else {
                        return false;
                    }
                }
                self.frames += n;
                return true;
            },
        }
    }

    pub fn close(self: *AudioSink, io: StdIo) void {
        switch (self.kind) {
            .null_sink => {},
            .capture => {
                if (self.file) |f| f.close(io);
                self.file = null;
            },
            .alsa => {
                if (self.alsa) |*a| {
                    if (a.drain) |df| _ = df(a.handle);
                    _ = a.close_fn(a.handle);
                    a.lib.close();
                }
                self.alsa = null;
            },
        }
    }
};

const StdIo = std.Io;

fn writeBytes(f: std.Io.File, io: StdIo, bytes: []const u8) bool {
    var wbuf: [1024]u8 = undefined;
    var fw = f.writerStreaming(io, &wbuf);
    fw.interface.writeAll(bytes) catch return false;
    fw.interface.flush() catch return false;
    return true;
}

fn wavHeaderStereo48(buf: *[44]u8, n_frames: u64) void {
    @memset(buf, 0);
    const data_bytes: u32 = @intCast(n_frames * 4);
    @memcpy(buf[0..4], "RIFF");
    std.mem.writeInt(u32, buf[4..8], 36 + data_bytes, .little);
    @memcpy(buf[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, buf[16..20], 16, .little);
    std.mem.writeInt(u16, buf[20..22], 1, .little);
    std.mem.writeInt(u16, buf[22..24], 2, .little);
    std.mem.writeInt(u32, buf[24..28], 48000, .little);
    std.mem.writeInt(u32, buf[28..32], 48000 * 4, .little);
    std.mem.writeInt(u16, buf[32..34], 4, .little);
    std.mem.writeInt(u16, buf[34..36], 16, .little);
    @memcpy(buf[36..40], "data");
    std.mem.writeInt(u32, buf[40..44], data_bytes, .little);
}

fn openAlsa(device: []const u8) ?AlsaOut {
    if (comptime engine_config.AUDIO_SINK) {
        var lib = std.DynLib.open("libasound.so.2") catch return null;
        const OpenFn = *const fn ([*:0]const u8, *?*anyopaque, c_int, c_int) callconv(.c) c_int;
        const SetFn = *const fn (?*anyopaque, c_int, c_int, c_uint, c_uint, c_int, c_uint) callconv(.c) c_int;
        const WriteFn = *const fn (?*anyopaque, [*]const u8, c_ulong) callconv(.c) c_long;
        const CloseFn = *const fn (?*anyopaque) callconv(.c) c_int;
        const PrepFn = *const fn (?*anyopaque) callconv(.c) c_int;
        const open_f = lib.lookup(OpenFn, "snd_pcm_open") orelse {
            lib.close();
            return null;
        };
        const set_f = lib.lookup(SetFn, "snd_pcm_set_params") orelse {
            lib.close();
            return null;
        };
        const write_f = lib.lookup(WriteFn, "snd_pcm_writei") orelse {
            lib.close();
            return null;
        };
        const close_f = lib.lookup(CloseFn, "snd_pcm_close") orelse {
            lib.close();
            return null;
        };
        var handle: ?*anyopaque = null;
        var dev_buf: [128]u8 = undefined;
        const dev_len = @min(device.len, dev_buf.len - 1);
        @memcpy(dev_buf[0..dev_len], device[0..dev_len]);
        dev_buf[dev_len] = 0;
        const dev_z: [*:0]const u8 = @ptrCast(&dev_buf);
        // SND_PCM_STREAM_PLAYBACK = 0, blocking mode = 0.
        const orc = open_f(dev_z, &handle, 0, 0);
        if (orc < 0 or handle == null) {
            lib.close();
            return null;
        }
        // SND_PCM_FORMAT_S16_LE = 2, SND_PCM_ACCESS_RW_INTERLEAVED = 3,
        // 2 channels, 48000 Hz, soft_resample = 1, latency 100 ms.
        const src = set_f(handle, 2, 3, 2, 48000, 1, 100000);
        if (src < 0) {
            _ = close_f(handle);
            lib.close();
            return null;
        }
        return .{
            .lib = lib,
            .handle = handle,
            .writei = write_f,
            .prepare = lib.lookup(PrepFn, "snd_pcm_prepare"),
            .drain = lib.lookup(PrepFn, "snd_pcm_drain"),
            .close_fn = close_f,
        };
    }
    return null;
}

pub const Opened = union(enum) {
    sink: AudioSink,
    err: []const u8,
};

pub fn open(io: StdIo, spec: []const u8, total_frames: u64) Opened {
    if (std.mem.eql(u8, spec, "null")) {
        return .{ .sink = .{ .kind = .null_sink } };
    }
    if (std.mem.startsWith(u8, spec, "capture:")) {
        const path = spec["capture:".len..];
        if (path.len == 0) return .{ .err = BAD_SPEC };
        const file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return .{ .err = FILE_ERROR };
        var hdr: [44]u8 = undefined;
        wavHeaderStereo48(&hdr, total_frames);
        if (!writeBytes(file, io, hdr[0..])) {
            file.close(io);
            return .{ .err = FILE_ERROR };
        }
        return .{ .sink = .{ .kind = .capture, .path = path, .file = file, .bytes = 44 } };
    }
    if (std.mem.eql(u8, spec, "alsa")) {
        if (openAlsa("default")) |a| {
            return .{ .sink = .{ .kind = .alsa, .alsa = a } };
        }
        return .{ .err = NO_DEVICE };
    }
    if (std.mem.startsWith(u8, spec, "alsa:")) {
        const dev = spec["alsa:".len..];
        if (dev.len == 0) return .{ .err = BAD_SPEC };
        if (openAlsa(dev)) |a| {
            return .{ .sink = .{ .kind = .alsa, .alsa = a } };
        }
        return .{ .err = NO_DEVICE };
    }
    return .{ .err = BAD_SPEC };
}
