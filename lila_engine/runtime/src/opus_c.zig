//! Slice 14d-1: C ABI wrapper for `lilac forge opus --info` and the
//! `opus_file` bake validation. Linked statically into the Rust compiler by
//! compiler/build.rs. The parser lives in opus.zig and reuses ogg.zig.

const std = @import("std");
const o = @import("opus.zig");

var err_buf: [128]u8 = [_]u8{0} ** 128;

fn setErr(name: []const u8) void {
    const n = @min(name.len, err_buf.len - 1);
    @memcpy(err_buf[0..n], name[0..n]);
    err_buf[n] = 0;
}

pub const COpusInfo = extern struct {
    version: u64 = 0,
    channels: u64 = 0,
    pre_skip: u64 = 0,
    input_sample_rate: u64 = 0,
    output_gain: i64 = 0,
    mapping_family: u64 = 0,
    stream_count: u64 = 0,
    coupled_count: u64 = 0,
    vendor_len: u64 = 0,
    comment_count: u64 = 0,
    pages: u64 = 0,
    packets: u64 = 0,
    total_frames: u64 = 0,
    toc_config: u64 = 0,
    first_granule: u64 = 0,
    last_granule: u64 = 0,
};

pub export fn lila_opus_parse(data: [*]const u8, len: usize, out: *COpusInfo) callconv(.c) i32 {
    const r = o.parse(data[0..len]) catch |e| {
        setErr(o.errorName(e));
        return -1;
    };
    out.* = .{
        .version = r.version,
        .channels = r.channels,
        .pre_skip = r.pre_skip,
        .input_sample_rate = r.input_rate,
        .output_gain = r.output_gain,
        .mapping_family = r.mapping_family,
        .stream_count = r.stream_count,
        .coupled_count = r.coupled_count,
        .vendor_len = r.vendor_len,
        .comment_count = r.comment_count,
        .pages = r.pages,
        .packets = r.packets,
        .total_frames = r.total_frames,
        .toc_config = r.toc_config,
        .first_granule = r.first_granule,
        .last_granule = r.last_granule,
    };
    return 0;
}

pub export fn lila_opus_last_error() callconv(.c) [*:0]const u8 {
    return @ptrCast(&err_buf);
}
