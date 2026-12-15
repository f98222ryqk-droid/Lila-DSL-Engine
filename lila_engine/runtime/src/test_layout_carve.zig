//! S2 layout-carve unit pins: SimArena/OutArena spans, alignment and exact
//! error behavior of carve().

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");
const sa = @import("sim_arena.zig");

test "layout carve returns aligned non-overlapping spans" {
    layout.installLegacy();
    sa.init();
    const a = try sa.carve(4096, 64);
    const b = try sa.carve(4096, 64);
    try std.testing.expectEqual(@as(u32, 4096), a.len);
    try std.testing.expectEqual(@as(u32, 0), a.base % 64);
    try std.testing.expectEqual(a.end(), b.base);
    try std.testing.expect(b.end() <= sa.limit);
    try std.testing.expectEqual(a.end() - a.base, @as(u32, 4096));
    try std.testing.expectEqual(c.MEM_SIZE, layout.simUsed());
}

test "layout carve refuses a full arena without writing past limit" {
    layout.installLegacy();
    sa.init();
    const keep = sa.limit;
    sa.limit = sa.cursor + 100;
    try std.testing.expectError(error.SimArenaFull, sa.carve(4096, 64));
    try std.testing.expect(sa.cursor <= sa.limit);
    sa.limit = keep;
    try std.testing.expectEqual(@as(u32, 0), sa.cursor % 64);
}
