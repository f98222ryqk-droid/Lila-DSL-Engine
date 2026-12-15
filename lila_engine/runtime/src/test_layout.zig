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
    try std.testing.expectEqual(@as(u32, 0), t.code.base);
    try std.testing.expectEqual(@as(u32, 0), t.extra.base);
    try std.testing.expectEqual(@as(u32, 0), t.stream.base);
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
    // v1.0 S1: CODE/EXTRA/STREAM are out-of-image (OutArena, base 0);
    // the single hashed SimArena span is [0, sim_used).
    try std.testing.expectEqual(@as(u32, 0), t.code.base);
    try std.testing.expectEqual(@as(u32, 0), t.extra.base);
    try std.testing.expectEqual(@as(u32, 0), t.stream.base);
    const hr = sim.hashRegion();
    try std.testing.expectEqual(@as(u32, 0), hr.base);
    try std.testing.expectEqual(layout.simUsed(), hr.len);
}

test "the signature is pinned to a literal" {
    // A silent change of the map or its hash must fail here, not surface as
    // a hotSwap accepting an incompatible image.
    const t = layout.LayoutTable.legacyDefault();
    // v93 slice 1: re-pinned after `engine_config.zig` was regenerated to
    // the REAL default profile (MEM_MB 8 -> 2, MAX_INSTR 24576 -> 8192).
    // The old literal described a map no golden was ever recorded on.
    try std.testing.expectEqual(@as(u64, 0xAB60_9D11_1AFE_5A62), t.schemaSig());
}

test "the entity sub-planes tile the entity span exactly" {
    const t = layout.LayoutTable.legacyDefault();
    try std.testing.expectEqual(t.entities.base, t.meta.base);
    // meta -> dense carries the 32 KB alignment pad (core.zig aligns DENSE)
    try std.testing.expect(t.meta.end() <= t.dense.base);
    try std.testing.expectEqual(t.dense.end(), t.cold.base);
    try std.testing.expectEqual(t.cold.end(), t.coldgen.base);
    try std.testing.expectEqual(t.entities.end(), t.coldgen.end());
    try std.testing.expectEqual(t.garr.end(), t.earr.base);
    try std.testing.expectEqual(t.arrays.end(), t.earr.end());
}

test "every region base and per-type column is 64-byte aligned" {
    // v93 slice 1: the cache-line contract for a DYNAMIC table. The legacy
    // map already holds it — and no offset above moved to get there.
    const t = layout.LayoutTable.legacyDefault();
    try std.testing.expect(t.aligned());
    try std.testing.expectEqual(@as(u32, 0), t.dense.base % 64);
    try std.testing.expectEqual(@as(u32, 0), t.cold.base % 64);
    try std.testing.expectEqual(@as(u32, 0), t.garr.base % 64);
    try std.testing.expectEqual(@as(u32, 0), t.earr.base % 64);
}

test "addr and len read the LIVE table, not a constant" {
    layout.installLegacy();
    const before = layout.addr(.meta);
    layout.current.meta.base = before + 64;
    try std.testing.expectEqual(before + 64, layout.addr(.meta));
    layout.current.earr.len = 4096;
    try std.testing.expectEqual(@as(u32, 4096), layout.len(.earr));
    layout.installLegacy();
    try std.testing.expectEqual(before, layout.addr(.meta));
}

test "the OutArena has five named sections, all reachable through the table" {
    // v93 slice 2: CODE/EXTRA/STREAM point at their legacy spans; the two
    // reserved sections start empty (out_arena.zig fills their length).
    const t = layout.LayoutTable.legacyDefault();
    const oa = layout.OutArena.from(&t);
    try std.testing.expectEqual(@as(u32, 0), oa.region(.code).base);
    try std.testing.expectEqual(@as(u32, 0), oa.region(.extra).base);
    try std.testing.expectEqual(@as(u32, 0), oa.region(.stream).base);
    try std.testing.expectEqual(@as(u32, 0), oa.region(.spatial_grid).len);
    try std.testing.expectEqual(@as(u32, 0), oa.region(.transients).len);
    try std.testing.expect(oa.budget() > 0);
    try std.testing.expectEqual(oa.stream.base, layout.addr(.stream));
    try std.testing.expectEqual(oa.code.len, layout.len(.code));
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
