//! `scripts/build_engine.sh`'s final step — print the derived flat memory map.
//!
//! Read-only: the numbers come from `layout.zig`, the same table the engine
//! addresses memory through, so this print cannot drift from the engine.
//! `scripts/build_engine.sh --map` and `scripts/dump_regions.sh` use it too.

const std = @import("std");
const layout = @import("layout.zig");
const cfg = @import("engine_config.zig");

pub fn main() void {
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
}
