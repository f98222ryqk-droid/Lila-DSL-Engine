//! Render-overhaul slice 3 — the drawq arena gate.
//!
//! The plane's rows live in the OutArena, NOT in `c.mem`: appending >10,000
//! rows in one frame must leave the state-hash chain bit-identical. This
//! suite proves that directly on the engine's own `stateHash`, and stores
//! one row of each of the spec's six kinds.

const std = @import("std");
const c = @import("core.zig");
const tt = @import("timetravel.zig");
const plane = @import("drawq_plane.zig");

test "stateHash is identical with and without 10,002 plane rows" {
    c.invalidateHashAll();
    const h0 = tt.stateHash(0);

    plane.configure(&[_]u8{0}, &[_]u16{10002}, 1);
    plane.beginFrame();
    var i: u32 = 0;
    while (i < 10002) : (i += 1) {
        plane.append(0, @intCast(i % 6), .{
            .cx = @as(f32, @floatFromInt(i % 96)),
            .cy = @as(f32, @floatFromInt((i / 96) % 64)),
            .cz = 0,
            .r = 1,
            .rgba = 0xFF00FFFF,
            .token = @as(u16, @intCast(i % 65536)),
        });
    }
    try std.testing.expectEqual(@as(u32, 10002), plane.totalRows());
    try std.testing.expect(!plane.overflowed());

    const h1 = tt.stateHash(0);
    try std.testing.expectEqual(h0, h1);
    std.debug.print(
        "PLANE rows={d} bytes={d} capacity={d} row={d} stateHash={x} identical\n",
        .{ plane.totalRows(), plane.arenaBytes(), plane.arenaCapacityRows(), plane.rowBytes(), h1 },
    );
    plane.resetOnLoad();
}

test "one row of each of the six spec kinds keeps its kind" {
    plane.configure(&[_]u8{0}, &[_]u16{6}, 1);
    plane.beginFrame();
    for (0..6) |k| {
        plane.append(0, @intCast(k), .{
            .cx = @as(f32, @floatFromInt(k)),
            .cy = 0,
            .cz = 0,
            .r = 1,
            .rgba = 0xFFFFFFFF,
            .token = 0,
        });
    }
    var k: u32 = 0;
    while (k < 6) : (k += 1) {
        try std.testing.expectEqual(@as(u8, @intCast(k)), plane.kindAt(0, k));
    }
    std.debug.print("KINDS sphere=0 glow=1 box=2 cylinder=3 capsule=4 mesh=5 intact\n", .{});
    plane.resetOnLoad();
}
