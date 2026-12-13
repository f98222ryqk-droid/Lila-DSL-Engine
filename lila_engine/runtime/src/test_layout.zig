//! Standalone suite for `layout.zig` (Phase 1 step A).
//!
//! Run directly — it does not depend on the engine test suites, which are
//! absent from this zip:
//!
//!   ~/.local/zig/zig test src/test_layout.zig
//!
//! What it proves:
//!   1. `legacyDefault()` reproduces the current map, base for base.
//!   2. Every named region fits inside `mem_size` and no two overlap.
//!   3. `schemaSig()` is deterministic and capacity-sensitive (the ABI-5
//!      property the hotSwap guard needs).

const std = @import("std");
const layout = @import("layout.zig");
const c = @import("core.zig");

test "legacyDefault reproduces the current map base for base" {
    const t = layout.LayoutTable.legacyDefault();
    try std.testing.expectEqual(c.ADDR_GLOBALS, t.globals.base);
    try std.testing.expectEqual(c.GLOBALS_BYTES, t.globals.len);
    try std.testing.expectEqual(c.ADDR_META, t.entities.base);
    try std.testing.expectEqual(c.ADDR_CODE, t.code.base);
    try std.testing.expectEqual(c.ADDR_EXTRA, t.extra.base);
    try std.testing.expectEqual(c.ADDR_STREAM, t.stream.base);
    try std.testing.expectEqual(c.ADDR_GARR, t.arrays.base);
    try std.testing.expectEqual(c.ADDR_POOLPLANE, t.pools.base);
    try std.testing.expectEqual(c.ADDR_AUDIO, t.audio_triggers.base);
    try std.testing.expectEqual(c.MEM_SIZE, t.mem_size);
}

test "every region fits and no two overlap" {
    const t = layout.LayoutTable.legacyDefault();
    try std.testing.expect(t.fits());

    const rs = t.regions();
    for (rs, 0..) |a, i| {
        for (rs[i + 1 ..]) |b| {
            try std.testing.expect(!a.overlaps(b));
            try std.testing.expect(!b.overlaps(a));
        }
    }
}

test "schemaSig is deterministic" {
    const t = layout.LayoutTable.legacyDefault();
    try std.testing.expectEqual(t.schemaSig(), t.schemaSig());
}

test "schemaSig changes when a capacity changes" {
    // ABI-5: two layouts that address memory differently must not share a
    // signature. One changed capacity is enough to separate them.
    const a = layout.LayoutTable.legacyDefault();
    var b = layout.LayoutTable.legacyDefault();
    b.params.max_verts += 1;
    try std.testing.expect(a.schemaSig() != b.schemaSig());

    var d = layout.LayoutTable.legacyDefault();
    d.params.ent_per_type += 1;
    try std.testing.expect(a.schemaSig() != d.schemaSig());
}

test "installLegacy publishes the legacy table" {
    layout.current.params.max_verts = 1; // dirty it, then reinstall
    layout.installLegacy();
    const t = layout.LayoutTable.legacyDefault();
    try std.testing.expectEqual(t.schemaSig(), layout.current.schemaSig());
}

test "the SimArena/OutArena views cover only in-image spans" {
    const t = layout.LayoutTable.legacyDefault();
    const sim = layout.SimArena.from(&t);
    try std.testing.expect(sim.fits(t.mem_size));
    try std.testing.expect(sim.used() > 0);
    const out = layout.OutArena.from(&t);
    try std.testing.expect(out.budget() > 0);
    // the views must not overlap each other: STREAM is NOT sim state
    try std.testing.expect(!t.stream.overlaps(sim.globals));
}

test "the signature is pinned to a literal" {
    // A silent change of the map or its hash must fail here, not surface as
    // a hotSwap accepting an incompatible image.
    const t = layout.LayoutTable.legacyDefault();
    try std.testing.expectEqual(@as(u64, 0x334E_ABCE_E1CD_99C2), t.schemaSig());
}

test "parent index packing keeps 0 for root and round-trips type+slot" {
    const P = layout.ParentIdx;
    try std.testing.expectEqual(@as(u16, 0), P.ROOT);
    try std.testing.expect(P.isRoot(0));
    try std.testing.expectEqual(@as(u16, 1), P.pack(0, 0));
    try std.testing.expectEqual(@as(u32, 0), P.typeOf(1));
    try std.testing.expectEqual(@as(u32, 0), P.slotOf(1));
    const v = P.pack(15, 511);
    try std.testing.expectEqual(@as(u32, 15), P.typeOf(v));
    try std.testing.expectEqual(@as(u32, 511), P.slotOf(v));
    try std.testing.expect(!P.isRoot(v));
}
