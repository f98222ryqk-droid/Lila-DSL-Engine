//! v93 slice 2 — standalone suite for the OutArena reserve (2b).
//!
//!   ~/.local/zig/zig test src/test_out_arena.zig

const std = @import("std");
const oa = @import("out_arena.zig");
const layout = @import("layout.zig");

test "native reserve maps address space and stores/reads across it" {
    oa.reset();
    try oa.reserve(.transients, 3 * oa.SLAB_BYTES);
    const a = &oa.arenas[@intFromEnum(layout.Section.transients)];
    try std.testing.expect(a.base != 0);
    try std.testing.expect(a.len >= 3 * oa.SLAB_BYTES);
    // no paging cost claim here: only that the bytes round-trip
    const head = [_]u8{ 1, 2, 3, 4 };
    try oa.put(.transients, 0, &head);
    const tail = [_]u8{ 9, 8, 7, 6 };
    try oa.put(.transients, 2 * oa.SLAB_BYTES + 8, &tail);
    try std.testing.expectEqualSlices(u8, &head, (try oa.ptr(.transients, 0))[0..4]);
    try std.testing.expectEqualSlices(u8, &tail, (try oa.ptr(.transients, 2 * oa.SLAB_BYTES + 8))[0..4]);
    try std.testing.expectEqual(@as(usize, 2 * oa.SLAB_BYTES + 12), oa.usedBytes(.transients));
    // the length is published into the live table; the base cannot be an
    // in-image offset, so addr() stays 0 and ptr() is the access path
    try std.testing.expectEqual(@as(u32, 0), layout.addr(.transients));
    try std.testing.expect(layout.len(.transients) >= 3 * oa.SLAB_BYTES);
    oa.reset();
    try std.testing.expectEqual(@as(u32, 0), layout.len(.transients));
}

test "slab mode: a 64 KiB chain with no fixed array" {
    oa.reset();
    // force slab mode for this section (base 0 is the slab marker)
    oa.arenas[@intFromEnum(layout.Section.spatial_grid)] = .{};
    try oa.commit(.spatial_grid, oa.SLAB_BYTES + 1);
    const a = &oa.arenas[@intFromEnum(layout.Section.spatial_grid)];
    try std.testing.expectEqual(@as(u32, 2), a.slabs);
    try std.testing.expectEqual(@as(usize, 2 * oa.SLAB_BYTES), a.len);
    // write a marker at the end of the FIRST slab and at the start of the second
    const m1 = [_]u8{0xAA} ** 4;
    const m2 = [_]u8{0xBB} ** 4;
    try oa.put(.spatial_grid, oa.SLAB_BYTES - 4, &m1);
    try oa.put(.spatial_grid, oa.SLAB_BYTES, &m2);
    try std.testing.expectEqualSlices(u8, &m1, (try oa.ptr(.spatial_grid, oa.SLAB_BYTES - 4))[0..4]);
    try std.testing.expectEqualSlices(u8, &m2, (try oa.ptr(.spatial_grid, oa.SLAB_BYTES))[0..4]);
    oa.reset();
}

test "the hard cap returns a clean error, never a clamp or a panic" {
    oa.reset();
    oa.arenas[@intFromEnum(layout.Section.code)] = .{ .cap = oa.SLAB_BYTES };
    try std.testing.expectError(error.OutArenaCap, oa.commit(.code, oa.SLAB_BYTES + 1));
    try std.testing.expectError(error.OutArenaCap, oa.put(.code, oa.SLAB_BYTES - 2, &[_]u8{ 1, 2, 3, 4 }));
    oa.reset();
}

test "default cap is 8 MiB per section" {
    try std.testing.expectEqual(@as(usize, 8 * 1024 * 1024), oa.CAP_BYTES);
    for (oa.arenas) |a| try std.testing.expectEqual(oa.CAP_BYTES, a.cap);
}
