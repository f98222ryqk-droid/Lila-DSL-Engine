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
    @memset(sa.spanBytes(span), 0xAB);
    sa.resetTransients();
    try std.testing.expectEqual(before, sa.cursor);
    for (sa.spanBytes(span)) |b| try std.testing.expectEqual(@as(u8, 0), b);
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

// ============================================================================
// v93 slice 4 (Sanad part 3 / Slice 1): generational SimArena handle ABI
// ============================================================================

test "10,000 generational handle alloc/free cycles leak nothing" {
    sa.handleReset();
    var i: u32 = 0;
    while (i < 10_000) : (i += 1) {
        const h = try sa.handleAlloc(64);
        try std.testing.expect(sa.handleValid(h));
        try std.testing.expectEqual(@as(u32, 0), sa.handleIndex(h));
        try std.testing.expectEqual(i, sa.handleGen(h));
        try sa.handleWriteU32(h, 0, i);
        try std.testing.expectEqual(i, try sa.handleReadU32(h, 0));
        try sa.handleFree(h);
        try std.testing.expect(!sa.handleValid(h));
    }
    try std.testing.expectEqual(@as(u32, 0), sa.h_live);
    // slot 0 was reused every cycle; its 16-bit generation counts the frees.
    const h2 = try sa.handleAlloc(64);
    try std.testing.expectEqual(@as(u32, 10_000), sa.handleGen(h2));
    try sa.handleFree(h2);
    std.debug.print("lila_ssa_abi: handle_cycles=10000 live={d} gen0={d} slots={d} max_alloc={d}\n", .{
        sa.h_live, sa.handleSlotGen(0), sa.HANDLE_SLOTS, sa.HANDLE_MAX_ALLOC,
    });
}

test "stale handles, table bounds and byte bounds fail cleanly" {
    sa.handleReset();
    const h = try sa.handleAlloc(64);
    try sa.handleWriteU32(h, 0, 0xDEAD_BEEF);
    try sa.handleFree(h);
    try std.testing.expect(!sa.handleValid(h));
    try std.testing.expectError(error.InvalidHandle, sa.handleFree(h));
    try std.testing.expectError(error.InvalidHandle, sa.handleReadU32(h, 0));
    const h2 = try sa.handleAlloc(64);
    try std.testing.expect(h2 != h);
    try std.testing.expect(sa.handleValid(h2));
    try std.testing.expectEqual(@as(u32, 0), try sa.handleReadU32(h2, 0)); // zeroed on alloc
    try std.testing.expectError(error.HandleBounds, sa.handleAlloc(0));
    try std.testing.expectError(error.HandleBounds, sa.handleAlloc(sa.HANDLE_MAX_ALLOC + 1));
    try std.testing.expectError(error.HandleBounds, sa.handleReadU32(h2, 62));
    try std.testing.expectError(error.HandleBounds, sa.handleWriteU32(h2, 64, 1));
    var n: u32 = 1;
    while (n < sa.HANDLE_SLOTS) : (n += 1) {
        _ = try sa.handleAlloc(8);
    }
    try std.testing.expectEqual(sa.HANDLE_SLOTS, sa.h_live);
    try std.testing.expectError(error.HandleTableFull, sa.handleAlloc(8));
    sa.handleReset();
    try std.testing.expectEqual(@as(u32, 0), sa.h_live);
    std.debug.print("lila_ssa_abi: stale_rejected=1 byte_bounds_rejected=1 table_full_rejected=1\n", .{});
}

fn handleRollbackRunDirty(snap: *const sa.HandleSnapshot, steps: u32) !u64 {
    sa.handleRestore(snap);
    // root is slot 0 (live in the saved snapshot)
    const root = sa.packHandle(snap.gen[0], 0);
    var t: u32 = 0;
    while (t < steps) : (t += 1) {
        // mutate root state
        const w = try sa.handleReadU32(root, 0);
        try sa.handleWriteU32(root, 0, w *% 1664525 +% 1013904223);
        // allocate a transient handle, write it, free it
        const tmp = try sa.handleAlloc(64);
        try sa.handleWriteU32(tmp, 0, t *% 2654435761);
        try sa.handleFree(tmp);
        // every 7th step hold two slots for a few steps, then release
        if (t % 7 == 0) {
            const a = try sa.handleAlloc(96);
            try sa.handleWriteU32(a, 0, t ^ 0xA5A5_5A5A);
            try sa.handleWriteU32(a, 4, t +% 17);
            const b = try sa.handleAlloc(128);
            try sa.handleWriteU32(b, 0, t ^ 0x5A5A_A5A5);
            try sa.handleFree(a);
            try sa.handleWriteU32(b, 0, try sa.handleReadU32(b, 0) +% 1);
            try sa.handleFree(b);
        }
    }
    // FNV-1a over live-slot metadata and payload words: full handle-state digest.
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    const mix = struct {
        fn byte(x: *u64, b: u8) void {
            x.* ^= b;
            x.* *%= 0x0000_0100_0000_01b3;
        }
        fn word(x: *u64, v: u32) void {
            byte(x, @truncate(v));
            byte(x, @truncate(v >> 8));
            byte(x, @truncate(v >> 16));
            byte(x, @truncate(v >> 24));
        }
    };
    mix.word(&h, sa.h_live);
    for (0..sa.HANDLE_SLOTS) |i| {
        const iu: u32 = @intCast(i);
        const live = sa.handleSlotLive(iu);
        mix.byte(&h, if (live) 1 else 0);
        mix.byte(&h, @truncate(sa.handleSlotGen(iu)));
        if (live) {
            const len = sa.handleSlotLen(iu);
            mix.word(&h, len);
            const hh = sa.packHandle(@truncate(sa.handleSlotGen(iu)), iu);
            var off: u32 = 0;
            while (off + 4 <= len) : (off += 4) {
                mix.word(&h, try sa.handleReadU32(hh, off));
            }
        }
    }
    return h;
}

test "handle rollback snapshot parity: save->step 60->load->step 60 == step 60" {
    sa.handleReset();
    const root = try sa.handleAlloc(128);
    try sa.handleWriteU32(root, 0, 0x5EED_0001);
    try sa.handleWriteU32(root, 4, 0x0BAD_F00D);

    // SAVE at frame 0
    const snap0 = sa.handleSnapshot();

    // step 60 -> state A
    const digest_a = try handleRollbackRunDirty(&snap0, 60);
    const snap_a = sa.handleSnapshot();

    // LOAD snapshot, step 60 -> state B
    const digest_b = try handleRollbackRunDirty(&snap0, 60);
    const snap_b = sa.handleSnapshot();

    try std.testing.expectEqual(digest_a, digest_b);
    try std.testing.expectEqual(snap_a.live, snap_b.live);
    try std.testing.expectEqualSlices(u16, &snap_a.gen, &snap_b.gen);
    try std.testing.expectEqualSlices(u64, &snap_a.alive, &snap_b.alive);
    try std.testing.expectEqualSlices(u32, &snap_a.off, &snap_b.off);
    try std.testing.expectEqualSlices(u32, &snap_a.len, &snap_b.len);

    // anti-vacuous: one extra step must move the digest
    const digest_c = try handleRollbackRunDirty(&snap0, 61);
    try std.testing.expect(digest_a != digest_c);
    std.debug.print("lila_ssa_abi: rollback_digest=0x{x:0>16} parity=1 corrupt_step61_differs=1\n", .{digest_a});
}
