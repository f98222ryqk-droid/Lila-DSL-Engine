//! v93 slice 3 — standalone suite: dynamic SimArena carve, the 4 KiB dirty
//! root, the history ring and the layout swap.
//!
//!   ~/.local/zig/zig test src/test_sim_dynamic.zig -lc

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");
const sa = @import("sim_arena.zig");
const sr = @import("sim_root.zig");
const tt = @import("timetravel.zig");
const engine = @import("engine.zig");

test "a carve returns a valid span and two carves never overlap" {
    layout.installLegacy();
    sa.init();
    const a = try sa.carve(4096, 64);
    const b = try sa.carve(4096, 64);
    try std.testing.expectEqual(@as(u32, 4096), a.len);
    try std.testing.expectEqual(@as(u32, 0), a.base % 64);
    try std.testing.expect(a.end() <= b.base); // no overlap, ever
    try std.testing.expect(b.end() <= sa.limit);
}

test "a full arena returns the clean error and writes nothing past the end" {
    layout.installLegacy();
    sa.init();
    const keep = sa.limit;
    sa.limit = sa.cursor + 100; // only 100 bytes left
    try std.testing.expectError(error.SimArenaFull, sa.carve(4096, 64));
    try std.testing.expect(sa.cursor <= sa.limit);
    sa.limit = keep;
    sa.init();
}

test "transients reset to the exact bytes and the cursor rewinds" {
    layout.installLegacy();
    sa.init();
    const before = sa.cursor;
    const span = try sa.carve(256, 64);
    @memset(c.mem[span.base .. span.base + span.len], 0xAB);
    sa.resetTransients();
    try std.testing.expectEqual(before, sa.cursor);
    for (c.mem[span.base .. span.base + span.len]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

test "the 4 KiB dirty root equals a full recompute" {
    layout.installLegacy();
    sr.invalidateAll();
    const r1 = sr.root(7);
    try std.testing.expectEqual(sr.fullRoot(7), r1);
    // entities (0..172) + audio/arrays/pools (384..512) = 300 windows here
    try std.testing.expect(sr.windowCount() >= 250);

    const p = layout.addr(.garr) + 100;
    const old = c.mem[p];
    c.mem[p] = old ^ 0xFF;
    c.markRange(p, 1); // the engine write surface marks the 4 KiB window too
    const r2 = sr.root(7);
    try std.testing.expect(r2 != r1);
    try std.testing.expectEqual(sr.fullRoot(7), r2);

    c.mem[p] = old;
    c.markRange(p, 1);
    try std.testing.expectEqual(r1, sr.root(7));
}

test "the history window holds 64 frames and refuses an older lookup" {
    sa.recordReset();
    var f: u32 = 0;
    while (f < 100) : (f += 1) sa.recordPush(f, @as(u64, f) * 3, 100 + f);
    try std.testing.expectEqual(sa.RING, sa.ring_n);
    try std.testing.expectEqual(@as(u32, 36), sa.windowFirst().?);
    try std.testing.expectEqual(@as(u32, 99), sa.windowLast().?);
    const r = try sa.recordGet(99);
    try std.testing.expectEqual(@as(u64, 297), r.root);
    try std.testing.expectEqual(@as(u32, 199), r.bytes);
    try std.testing.expectError(error.OutsideWindow, sa.recordGet(10));
    try std.testing.expectError(error.OutsideWindow, sa.recordGet(1000));
}

test "a layout swap changes the signature and refuses the old snapshot" {
    layout.installLegacy();
    const sig_before = engine.computeSchemaSig();

    // A swap that only MOVES a region (same capacities): the schema sig
    // alone would not notice, which is why the fingerprint rides along.
    var t = layout.LayoutTable.legacyDefault();
    t.pools.base += 64;
    t.pools.len -= 64;
    try std.testing.expectEqual(@as(i32, c.ERR_OK), layout.swapTo(t));
    try std.testing.expect(!layout.isLegacy());
    const sig_after = engine.computeSchemaSig();
    try std.testing.expect(sig_before != sig_after);

    // An LSA1 image carrying the OLD sig must be refused, not loaded.
    const img = try std.heap.page_allocator.alloc(u8, 44 + c.MEM_SIZE);
    defer std.heap.page_allocator.free(img);
    @memset(img, 0);
    std.mem.writeInt(u32, img[0..4], tt.SNAP_MAGIC, .little);
    std.mem.writeInt(u32, img[4..8], tt.SNAP_VERSION, .little);
    std.mem.writeInt(u32, img[8..12], 42, .little);
    std.mem.writeInt(u32, img[12..16], c.MEM_SIZE, .little);
    std.mem.writeInt(u64, img[16..24], sig_before, .little);
    try std.testing.expectError(tt.DeserError.BadSchema, tt.parseAndRestore(img));

    // Back to the legacy map: the old signature (and old images) work again.
    layout.installLegacy();
    try std.testing.expectEqual(sig_before, engine.computeSchemaSig());
    const frame = try tt.parseAndRestore(img);
    try std.testing.expectEqual(@as(u32, 42), frame);
}
