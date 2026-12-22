//! Slice 14d-2a: integer range decoder and checked-in CELT tables.
//! The range decoder is checked against a pinned libopus reference trace on
//! the first audio packet of tests/audio/opus_music.opus. No floating point.

const std = @import("std");
const range = @import("opus_range.zig");
const t = @import("opus_celt_tables.zig");

fn extractPacket(data: []const u8, want: usize, out: []u8) !usize {
    var p: usize = 0;
    var idx: usize = 0;
    var cur_len: usize = 0;
    while (p + 27 <= data.len) {
        if (!std.mem.eql(u8, data[p .. p + 4], "OggS")) return error.BadOgg;
        const nseg: usize = data[p + 26];
        if (p + 27 + nseg > data.len) return error.BadOgg;
        const segs = data[p + 27 .. p + 27 + nseg];
        var b = p + 27 + nseg;
        for (segs) |seg| {
            const n: usize = seg;
            if (b + n > data.len or cur_len + n > out.len) return error.BadOgg;
            @memcpy(out[cur_len .. cur_len + n], data[b .. b + n]);
            cur_len += n;
            b += n;
            if (n < 255) {
                if (idx == want) return cur_len;
                idx += 1;
                cur_len = 0;
            }
        }
        p = b;
    }
    return error.PacketMissing;
}

test "range decoder matches libopus on fixture packet prefix" {
    const alloc = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const data = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/audio/opus_music.opus",
        alloc,
        .limited(20_000),
    );
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 7295), data.len);

    var packet: [1024]u8 = undefined;
    const plen = try extractPacket(data, 2, &packet);
    try std.testing.expectEqual(@as(usize, 469), plen);

    const prefix = [_]u8{
        252, 181, 63,  49,  81,  170, 204, 52,  36,  134, 17,  43,
        102, 126, 25,  75,  195, 14,  209, 226, 170, 134, 186, 74,
    };
    try std.testing.expectEqualSlices(u8, &prefix, packet[0..prefix.len]);

    var dec = range.Dec.init(packet[0..plen]);
    try std.testing.expectEqual(@as(i32, 1), dec.tell());
    const bits = [_]u8{ 1, 1, 1, 1, 1, 1, 0, 0, 1, 0, 1, 1 };
    for (bits) |b| {
        try std.testing.expectEqual(b == 1, dec.bitLogp(1));
    }
    try std.testing.expectEqual(@as(u32, 2), dec.icdf(&t.spreadIcdf, 5));
    try std.testing.expectEqual(@as(i32, 14), dec.tell());
}

test "CELT table invariants" {
    try std.testing.expectEqual(@as(usize, 22), t.eBands.len);
    try std.testing.expectEqual(@as(i16, 100), t.eBands[21]);
    try std.testing.expectEqual(@as(usize, 21), t.eMeansQ4.len);
    try std.testing.expect(t.window120Q15[0] > 0);
    try std.testing.expectEqual(@as(i32, 32767), t.window120Q15[119]);
    try std.testing.expectEqual(@as(usize, 1272), t.celtPvqUData.len);
    try std.testing.expectEqual(@as(u32, 0), t.celtPvqURow[0]);
    try std.testing.expectEqual(@as(u32, 1257), t.celtPvqURow[14]);
    try std.testing.expectEqual(@as(i16, 16384), t.exp2Table8[0]);
    try std.testing.expectEqual(@as(i16, 30048), t.exp2Table8[7]);
}
