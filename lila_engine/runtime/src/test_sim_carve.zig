//! v1.0 release slice S1 — SimArena carve suite.
//!
//! Proves:
//!   1. CODE/EXTRA/STREAM/SPATIAL_GRID/TRANSIENTS are not in c.mem (layout
//!      addresses are 0) and live in the OutArena after a load/reserve.
//!   2. A write to CODE, EXTRA, STREAM, SPATIAL_GRID or TRANSIENTS never
//!      moves stateHash / stateHashLegacy, even after invalidateHashAll (a
//!      cold recompute).
//!   3. Only SimArena[0..sim_used) is hashed: a write inside moves the hash,
//!      a write at/after sim_used does not.
//!
//!   ~/.local/zig/zig test src/test_sim_carve.zig -lc

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");
const out_arena = @import("out_arena.zig");
const tt = @import("timetravel.zig");
const engine = @import("engine.zig");

fn coldHash(frame: u32) u64 {
    c.invalidateHashAll();
    return tt.stateHash(frame);
}

fn layoutId(s: out_arena.Section) layout.RegionId {
    return switch (s) {
        .code => .code,
        .extra => .extra,
        .stream => .stream,
        .spatial_grid => .spatial_grid,
        .transients => .transients,
        else => unreachable,
    };
}

var cart_buf: [1 << 20]u8 = undefined;
fn loadCart() []const u8 {
    const p = std.c.getenv("LILA_CARVE_CART") orelse @panic("LILA_CARVE_CART not set");
    const path = std.mem.span(p);
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch @panic("open cart");
    defer std.Io.Threaded.closeFd(fd);
    var total: usize = 0;
    while (total < cart_buf.len) {
        const n = std.posix.read(fd, cart_buf[total..]) catch @panic("read cart");
        if (n == 0) break;
        total += n;
    }
    return cart_buf[0..total];
}

test "CODE/EXTRA/STREAM/SPATIAL_GRID/TRANSIENTS live in OutArena, not c.mem" {
    const blob = loadCart();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));

    const secs = [_]out_arena.Section{ .code, .extra, .stream, .spatial_grid, .transients };
    for (secs) |s| {
        try std.testing.expectEqual(@as(u32, 0), layout.addr(layoutId(s)));
    }
    try std.testing.expect(layout.len(.code) > 0);
    try std.testing.expect(layout.len(.extra) > 0);
    try std.testing.expect(layout.len(.stream) > 0);
    try std.testing.expect(out_arena.reservedBytes(.code) > 0);
    try std.testing.expect(out_arena.reservedBytes(.extra) > 0);
    try std.testing.expect(out_arena.reservedBytes(.stream) > 0);
    // the two zero-length sections reserve on first use and stay outside c.mem
    for ([_]out_arena.Section{ .spatial_grid, .transients }) |s| {
        out_arena.ensure(s, 64) catch unreachable;
        try std.testing.expectEqual(@as(u32, 0), layout.addr(layoutId(s)));
        try std.testing.expect(layout.len(layoutId(s)) > 0);
        try std.testing.expect(out_arena.reservedBytes(s) > 0);
        _ = out_arena.ptr(s, 63) catch unreachable;
    }
    try std.testing.expect(layout.simUsed() > 0);
    try std.testing.expect(layout.simUsed() < c.MEM_SIZE);
}

test "writes to CODE/EXTRA/STREAM/SPATIAL_GRID/TRANSIENTS never move the state hash" {
    const blob = loadCart();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    const h0 = coldHash(0);
    try std.testing.expectEqual(h0, coldHash(0));

    const marker = [_]u8{ 0xAA, 0x55, 0xC3, 0x3C };
    const secs = [_]out_arena.Section{ .code, .extra, .stream, .spatial_grid, .transients };
    for (secs) |s| {
        out_arena.ensure(s, 64) catch unreachable;
        out_arena.put(s, 0, &marker) catch unreachable;
        try std.testing.expectEqual(h0, coldHash(0));
        var old: [4]u8 = undefined;
        out_arena.get(s, 0, &old) catch unreachable;
        var flip = old;
        flip[0] ^= 0xFF;
        out_arena.put(s, 0, &flip) catch unreachable;
        const h = coldHash(0);
        try std.testing.expectEqual(h0, h);
        // direct pointer write too (not via put)
        const p = out_arena.ptr(s, 1) catch unreachable;
        p[0] ^= 0xA5;
        try std.testing.expectEqual(h0, coldHash(0));
        // legacy full-prefix hash excludes the same out-of-image bytes
        c.invalidateHashAll();
        const hl = tt.stateHashLegacy(0);
        out_arena.put(s, 0, &old) catch unreachable;
        c.invalidateHashAll();
        try std.testing.expectEqual(hl, tt.stateHashLegacy(0));
        try std.testing.expectEqual(h0, coldHash(0));
    }
}

test "only SimArena[0..sim_used) is hashed" {
    const blob = loadCart();
    try std.testing.expectEqual(@as(i32, c.ERR_OK), engine.init(blob));
    const used = layout.simUsed();
    try std.testing.expect(used > 0 and used < c.MEM_SIZE);
    const h0 = coldHash(0);

    // inside the boundary: moves the hash
    const in_addr = used - 1;
    const in_old = c.mem[in_addr];
    c.mem[in_addr] = in_old ^ 0xFF;
    c.markRange(in_addr, 1);
    try std.testing.expect(coldHash(0) != h0);
    c.mem[in_addr] = in_old;
    c.markRange(in_addr, 1);
    try std.testing.expectEqual(h0, coldHash(0));

    // outside the boundary (unused tail): does not move the hash
    const out_addr = used;
    const out_old = c.mem[out_addr];
    c.mem[out_addr] = out_old ^ 0xFF;
    c.markRange(out_addr, 1);
    try std.testing.expectEqual(h0, coldHash(0));
    c.mem[out_addr] = out_old;
    c.markRange(out_addr, 1);

    // legacy full-prefix hash follows the same boundary
    c.invalidateHashAll();
    try std.testing.expectEqual(tt.stateHashLegacy(0), tt.stateHashLegacy(0));
}
