//! Slice 14c-2: C ABI wrapper for `lilac forge ogg --decode`.
//! Linked statically into the Rust compiler binary by compiler/build.rs.
//! Only the whole-file decode entry point is exposed; the streaming decoder
//! lives in vorbis.zig and the fixed tables in vorbis_twiddle.zig.

const std = @import("std");
const v = @import("vorbis.zig");

var err_buf: [128]u8 = [_]u8{0} ** 128;

fn setErr(name: []const u8) void {
    const n = @min(name.len, err_buf.len - 1);
    @memcpy(err_buf[0..n], name[0..n]);
    err_buf[n] = 0;
}

pub export fn lila_vorbis_decode_wav(
    data: [*]const u8,
    len: usize,
    path: [*]const u8,
    path_len: usize,
    frames_out: *u64,
    channels_out: *u32,
    rate_out: *u32,
) callconv(.c) i32 {
    const st = v.decodeOggToWav(std.heap.page_allocator, data[0..len], path[0..path_len]) catch |e| {
        setErr(v.errorName(e));
        return -1;
    };
    frames_out.* = st.frames;
    channels_out.* = st.channels;
    rate_out.* = st.sample_rate;
    return 0;
}

pub export fn lila_vorbis_last_error() callconv(.c) [*:0]const u8 {
    return @ptrCast(&err_buf);
}
