//! v93 slice 4 — generational handles, one free list, u64 bitset iteration.
//!
//!   ~/.local/zig/zig test src/test_gen_handles.zig -lc

const std = @import("std");
const c = @import("core.zig");
const ent = @import("entity.zig");
const layout = @import("layout.zig");

/// A one-type world with 512 slots and no dense/cold rows: enough to drive
/// spawn/kill/validate and the bitmap iterators without a cartridge.
fn boot() void {
    layout.installLegacy();
    c.n_entities = 1;
    c.n_arrs = 0;
    c.n_tfs = 0;
    c.wr16(c.ENT_SCHEMA_BASE, 0); // rowBytes
    c.wr16(c.ENT_SCHEMA_BASE + 2, 0); // coldBytes
    c.wr16(c.ENT_SCHEMA_BASE + 4, 512); // maxLive
    ent.resetAll();
    ent.freeReset();
}

test "a fresh handle is valid" {
    boot();
    const h = ent.spawn(0);
    try std.testing.expect(h != 0xFFFFFFFF);
    try std.testing.expectEqual(@as(u32, 0), ent.handleIndex(h));
    try std.testing.expectEqual(@as(u32, 0), ent.handleGen(h));
    try std.testing.expect(ent.isValid(0, h));
    try std.testing.expectEqual(@as(u32, 0), try ent.validate(0, h));
    std.debug.print("gen_handles: fresh handle=0x{X} idx={d} gen={d}\n", .{ h, ent.handleIndex(h), ent.handleGen(h) });
}

test "a freed handle is refused" {
    boot();
    const h = ent.spawn(0);
    ent.kill(0, ent.handleIndex(h));
    try std.testing.expect(!ent.isValid(0, h));
    try std.testing.expectError(error.StaleHandle, ent.validate(0, h));
    try std.testing.expectEqual(@as(u32, 1), ent.free_n);
}

test "a reused slot has a new generation and the old handle is refused" {
    boot();
    const h1 = ent.spawn(0);
    const idx = ent.handleIndex(h1);
    ent.kill(0, idx);
    const h2 = ent.spawn(0);
    // the free list is popped FIRST, so the slot comes back, not a new one
    try std.testing.expectEqual(idx, ent.handleIndex(h2));
    try std.testing.expect(ent.handleGen(h2) != ent.handleGen(h1));
    try std.testing.expectEqual(ent.handleGen(h1) + 1, ent.handleGen(h2));
    // ABA: the old handle must not reach the new occupant
    try std.testing.expectError(error.StaleHandle, ent.validate(0, h1));
    try std.testing.expect(!ent.isValid(0, h1));
    // and the new one works
    try std.testing.expectEqual(idx, try ent.validate(0, h2));
    std.debug.print("gen_handles: reuse idx={d} gen {d} -> {d}, old refused, new ok\n", .{ idx, ent.handleGen(h1), ent.handleGen(h2) });
}

test "the u64 bitset visits exactly the live set, in ascending order" {
    boot();
    // spawn 200 slots, kill every third one
    var i: u32 = 0;
    while (i < 200) : (i += 1) _ = ent.spawn(0);
    while (i > 0) {
        i -= 1;
        if (i % 3 == 0) ent.kill(0, i);
    }
    const live = ent.count(0);
    var seen: u32 = 0;
    var prev: i64 = -1;
    var idx = ent.nextLive(0, 0);
    while (idx != 0xFFFFFFFF) {
        try std.testing.expect(@as(i64, idx) > prev);
        try std.testing.expect(ent.isAlive(0, idx));
        prev = idx;
        seen += 1;
        idx = ent.nextLive(0, idx + 1);
    }
    try std.testing.expectEqual(live, seen);
    // the fast path and the pre-slice-4 path agree from EVERY start slot
    var from: u32 = 0;
    while (from <= 512) : (from += 1) {
        try std.testing.expectEqual(ent.nextLiveLegacy(0, from), ent.nextLive(0, from));
    }
    std.debug.print("gen_handles: live={d} visited={d} (ascending, all 513 start points agree)\n", .{ live, seen });
}

test "a full word boundary works (slots 63 and 64)" {
    boot();
    var i: u32 = 0;
    while (i < 130) : (i += 1) _ = ent.spawn(0);
    // leave ONLY slot 63 live (the last bit of word 0)
    i = 0;
    while (i < 63) : (i += 1) ent.kill(0, i);
    i = 64;
    while (i < 130) : (i += 1) ent.kill(0, i);
    try std.testing.expectEqual(@as(u32, 63), ent.nextLive(0, 0)); // last of word 0
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), ent.nextLive(0, 64)); // word 1 empty
    // the free list is LIFO: the newest freed slot (129) comes back first
    const h = ent.spawn(0);
    try std.testing.expectEqual(@as(u32, 129), ent.handleIndex(h));
    try std.testing.expectEqual(@as(u32, 63), ent.nextLive(0, 0));
    try std.testing.expectEqual(@as(u32, 129), ent.nextLive(0, 64)); // crossed the boundary
    try std.testing.expectEqual(@as(u32, 129), ent.nextLive(0, 129));
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), ent.nextLive(0, 130));
    std.debug.print("gen_handles: word boundary 63 | 129 exact, free_n={d}\n", .{ent.free_n});
}

test "handle packing round-trips the 20/12 split" {
    const h = ent.packHandle(0xABC, 0x12345);
    try std.testing.expectEqual(@as(u32, 0x12345), ent.handleIndex(h));
    try std.testing.expectEqual(@as(u32, 0xABC), ent.handleGen(h));
    try std.testing.expectEqual(h, ent.packHandle(ent.handleGen(h), ent.handleIndex(h)));
}
