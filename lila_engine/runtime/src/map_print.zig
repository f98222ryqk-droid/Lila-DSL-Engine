//! `scripts/build_engine.sh`'s final step — print the derived flat memory map.
//!
//! Read-only: the numbers come from `layout.zig`, the same table the engine
//! addresses memory through, so this print cannot drift from the engine.
//! `scripts/build_engine.sh --map` and `scripts/dump_regions.sh` use it too.

const std = @import("std");
const layout = @import("layout.zig");
const cfg = @import("engine_config.zig");
const c = @import("core.zig");

pub fn main(init: std.process.Init) void {
    const t = layout.LayoutTable.legacyDefault();
    std.debug.print("LILA memory map — profile {s}, {d} bytes\n", .{ cfg.PROFILE_NAME, t.mem_size });
    std.debug.print("  {s:<14} {s:>9} {s:>9} {s:>10}\n", .{ "region", "base", "end", "bytes" });
    const rows = [_]struct { name: []const u8, r: layout.Region }{
        .{ .name = "globals", .r = t.globals },
        .{ .name = "meta", .r = t.meta },
        .{ .name = "dense", .r = t.dense },
        .{ .name = "cold", .r = t.cold },
        .{ .name = "coldgen", .r = t.coldgen },
        .{ .name = "parent_ids", .r = t.parent_ids },
        .{ .name = "code", .r = t.code },
        .{ .name = "extra", .r = t.extra },
        .{ .name = "stream", .r = t.stream },
        .{ .name = "audio", .r = t.audio_triggers },
        .{ .name = "garr", .r = t.garr },
        .{ .name = "earr", .r = t.earr },
        .{ .name = "pools", .r = t.pools },
    };
    for (rows) |row| {
        std.debug.print("  {s:<14} {d:>9} {d:>9} {d:>10}\n", .{
            row.name, row.r.base, row.r.end(), row.r.len,
        });
    }
    std.debug.print("fits={} aligned64={}\n", .{ t.fits(), t.aligned() });

    // v93 slice 2: the OutArena, section by section, with used bytes.
    const oa = layout.OutArena.from(&t);
    const oa_mod = @import("out_arena.zig");
    const sv = c.rd32(layout.addr(.stream));
    std.debug.print("\nOutArena (not simulation state):\n", .{});
    std.debug.print("  {s:<14} {s:>9} {s:>9} {s:>10} {s:>10}\n", .{ "section", "base", "end", "bytes", "used" });
    const oa_rows = [_]struct { name: []const u8, r: layout.Region, used: u32 }{
        .{ .name = "CODE", .r = oa.code, .used = c.instr_count * c.INSTR_SIZE },
        .{ .name = "EXTRA", .r = oa.extra, .used = c.extra_used },
        .{ .name = "STREAM", .r = oa.stream, .used = if (sv == 0) 0 else 4 + sv * 14 },
        .{ .name = "spatial_grid", .r = oa.spatial_grid, .used = @intCast(oa_mod.usedBytes(.spatial_grid)) },
        .{ .name = "transients", .r = oa.transients, .used = @intCast(oa_mod.usedBytes(.transients)) },
    };
    for (oa_rows) |row| {
        std.debug.print("  {s:<14} {d:>9} {d:>9} {d:>10} {d:>10}\n", .{
            row.name, row.r.base, row.r.end(), row.r.len, row.used,
        });
    }
    // v93 slice 3: the SimArena bump carve, the 4 KiB page count and the
    // history ring — all three are reporting only.
    const sa = @import("sim_arena.zig");
    const sr = @import("sim_root.zig");
    sa.init();
    sr.invalidateAll();
    std.debug.print("\nSimArena carve:\n", .{});
    std.debug.print("  base={d} cursor={d} limit={d} used={d} free={d} carves={d}\n", .{
        sa.frame_start, sa.cursor, sa.limit, sa.used(), sa.free(), sa.carves,
    });
    std.debug.print("  4 KiB windows={d} (dirty now {d})\n", .{ sr.windowCount(), sr.dirtyCount() });
    std.debug.print("  history ring={d} records\n", .{sa.RING});

    // v93 slice 4: handle health. `live` sums the existence bitmap, `free`
    // is the ONE free list, `max_gen` is the highest generation on a LIVE
    // slot. With no cartridge loaded (this tool), all three are 0.
    const ent = @import("entity.zig");
    var live: u32 = 0;
    var max_gen: u32 = 0;
    var ty: u32 = 0;
    while (ty < c.n_entities) : (ty += 1) {
        live += ent.count(ty);
        var i: u32 = 0;
        while (i < c.maxLive(ty)) : (i += 1) {
            if (ent.isAlive(ty, i)) max_gen = @max(max_gen, ent.genOf(ty, i));
        }
    }
    // v93 slice 5: the float environment and the SIMD path that is active.
    const fpenv = @import("fpenv.zig");
    const bits = @import("bits.zig");
    std.debug.print("\nEnvironment:\n", .{});
    std.debug.print("  float mode: {s} (MXCSR=0x{X}, FTZ {s}, DAZ {s})\n", .{
        if (fpenv.isLocked()) "locked" else "UNLOCKED",
        fpenv.bits(),
        if ((fpenv.bits() & fpenv.FTZ_BIT) == 0) "off" else "ON",
        if ((fpenv.bits() & fpenv.DAZ_BIT) == 0) "off" else "ON",
    });
    std.debug.print("  simd path: {s}\n", .{bits.pathName()});
    // v93 slice 6: the FMA opcode and the Auto-FMA build flag. The pass is a
    // COMPILE-time switch (LILA_AUTO_FMA), so this prints the value this
    // process sees; off is the default and the shipped posture.
    // The pass is a COMPILE-time switch, so this printer takes it from its
    // own command line: `map_print.zig -- auto-fma-on` reports the flag-on
    // build, no argument reports the shipped default (off).
    const fma_on = blk: {
        const arena = init.arena.allocator();
        const args = init.minimal.args.toSlice(arena) catch break :blk false;
        for (args) |a| {
            if (std.mem.eql(u8, a, "auto-fma-on")) break :blk true;
        }
        break :blk false;
    };
    std.debug.print("  fma: opcode 0x{X}, auto-fma pass: {s}\n", .{
        c.OP_FMA_F32, if (fma_on) "on (per-build flag)" else "off (default)",
    });
    // v93 slice 7: the sector grid, the sub-step default and the compensated
    // sum. None of these is reachable from an existing cart.
    const sector = @import("sector.zig");
    const substep = @import("substep.zig");
    const ksum = @import("ksum.zig");
    var kacc = ksum.Kahan{};
    kacc.add(1.0);
    std.debug.print("  sector: {d} sectors per turn (angle = sector + fraction)\n", .{sector.SECTORS});
    std.debug.print("  substep: default {d} (max {d}, dt = {d}/N Q24.8)\n", .{
        substep.DEFAULT_N, substep.MAX_N, substep.DT_ONE,
    });
    std.debug.print("  kahan: on for new accumulators ({s} path)\n", .{
        if (kacc.value() == 1.0) "f64 compensated" else "broken",
    });

    // v93 slice 8: which handler table is loaded, the alpha rate, and the
    // audio v2 queue depth. All three are host choices, none is cart data.
    const tailcall = @import("tailcall.zig");
    const alpha = @import("alpha.zig");
    const aq = @import("audio_queue.zig");
    std.debug.print("  handler table: {s} (tail = a last-position call reuses the frame)\n", .{@tagName(tailcall.table)});
    std.debug.print("  alpha rate: {d} Hz (blend q8 {d}; 0 = off, today's stream)\n", .{ alpha.rate, alpha.alpha_q8 });
    std.debug.print("  audio queue: depth {d}/{d} {s} (full drops the oldest, dropped={d})\n", .{
        aq.depth(), aq.CAP, if (aq.enabled) "v2 on" else "v1 (old path)", aq.dropped,
    });

    std.debug.print("\nHandles:\n", .{});
    std.debug.print("  live={d} free_list={d} max_live_gen={d} (slots/type cap {d})\n", .{
        live, ent.free_n, max_gen, c.MAX_ENT,
    });

    // the two sections outside the image: their base is a real pointer, not
    // an in-image offset (0 = not reserved yet)
    for ([_]layout.Section{ .spatial_grid, .transients }) |s| {
        const a = &oa_mod.arenas[@intFromEnum(s)];
        std.debug.print("  {s:<14} base=0x{X} bytes={d} used={d} (outside c.mem)\n", .{
            @tagName(s), a.base, oa_mod.reservedBytes(s), oa_mod.usedBytes(s),
        });
    }
}
