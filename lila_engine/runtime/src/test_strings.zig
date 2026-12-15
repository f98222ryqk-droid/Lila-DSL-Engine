//! S2 strings unit pins: OutArena-backed text rows, integer formatting,
//! source-array copy/append/clamp and the length sabotage latch.

const std = @import("std");
const c = @import("core.zig");
const strings = @import("strings.zig");

test "strings geometry and putInt exact output" {
    strings.reset();
    try std.testing.expectEqual(@as(usize, 3136), strings.BYTES);
    try std.testing.expectEqual(@as(usize, 49), strings.ROW);
    strings.clear(0);
    strings.putInt(0, -12, 2, 4);
    try std.testing.expectEqual(@as(usize, 6), strings.visibleLen(0));
    try std.testing.expectEqual(@as(u8, ' '), strings.byteAt(0, 0));
    try std.testing.expectEqual(@as(u8, ' '), strings.byteAt(0, 1));
    try std.testing.expectEqual(@as(u8, '-'), strings.byteAt(0, 2));
    try std.testing.expectEqual(@as(u8, '0'), strings.byteAt(0, 3));
    try std.testing.expectEqual(@as(u8, '1'), strings.byteAt(0, 4));
    try std.testing.expectEqual(@as(u8, '2'), strings.byteAt(0, 5));
    strings.putInt(1, -2147483648, 0, 0);
    try std.testing.expectEqual(@as(usize, 11), strings.visibleLen(1));
    try std.testing.expectEqual(@as(u8, '-'), strings.byteAt(1, 0));
    try std.testing.expectEqual(@as(u8, '2'), strings.byteAt(1, 1));
    strings.putInt(2, 7, 0, 3);
    try std.testing.expectEqual(@as(usize, 3), strings.visibleLen(2));
    try std.testing.expectEqual(@as(u8, '0'), strings.byteAt(2, 0));
    try std.testing.expectEqual(@as(u8, '0'), strings.byteAt(2, 1));
    try std.testing.expectEqual(@as(u8, '7'), strings.byteAt(2, 2));
    try std.testing.expectEqual(@as(usize, 0), strings.visibleLen(99));
    try std.testing.expectEqual(@as(u8, 0), strings.byteAt(99, 0));
}

test "strings set/append from a global byte array and clamp at 48" {
    strings.reset();
    c.n_arrs = 1;
    c.arr_ent[0] = 0xFF;
    c.arr_cap[0] = 60;
    c.arr_base[0] = 0;
    var k: u32 = 0;
    while (k < 60) : (k += 1) {
        c.wr32(k * 4, @as(u32, @intCast('A' + (k % 26))));
    }
    strings.set(5, -1, 0, 3);
    try std.testing.expectEqual(@as(usize, 3), strings.visibleLen(5));
    try std.testing.expectEqual(@as(u8, 'A'), strings.byteAt(5, 0));
    try std.testing.expectEqual(@as(u8, 'B'), strings.byteAt(5, 1));
    try std.testing.expectEqual(@as(u8, 'C'), strings.byteAt(5, 2));
    strings.append(5, -1, 1, 2);
    try std.testing.expectEqual(@as(usize, 5), strings.visibleLen(5));
    try std.testing.expectEqual(@as(u8, 'B'), strings.byteAt(5, 3));
    try std.testing.expectEqual(@as(u8, 'C'), strings.byteAt(5, 4));
    strings.set(6, -1, 0, 60);
    try std.testing.expectEqual(@as(usize, 48), strings.visibleLen(6));
    try std.testing.expectEqual(@as(u8, 0), strings.byteAt(6, 48));
}

test "strings corrupt length sabotage latches and adds 7" {
    strings.reset();
    strings.putInt(7, 123, 0, 0);
    try std.testing.expectEqual(@as(usize, 3), strings.visibleLen(7));
    strings.corrupt_len = true;
    try std.testing.expectEqual(@as(usize, 10), strings.visibleLen(7));
    try std.testing.expect(strings.sabotage_len_landed);
    strings.corrupt_len = false;
    strings.reset();
    try std.testing.expect(!strings.sabotage_len_landed);
}
