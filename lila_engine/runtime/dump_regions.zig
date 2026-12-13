const std = @import("std");
const c = @import("src/core.zig");
const layout = @import("src/layout.zig");
pub fn main() void {
    const t = layout.LayoutTable.legacyDefault();
    std.debug.print("MEM_SIZE {d} types {d} ent {d}\n", .{ c.MEM_SIZE, c.MAX_TYPES, c.MAX_ENT });
    std.debug.print("globals {d} {d}\nentities {d} {d}\ncode {d} {d}\nextra {d} {d}\nstream {d} {d}\naudio {d} {d}\narrays {d} {d}\npools {d} {d}\n",
        .{ t.globals.base, t.globals.len, t.entities.base, t.entities.len, t.code.base, t.code.len, t.extra.base, t.extra.len, t.stream.base, t.stream.len, t.audio_triggers.base, t.audio_triggers.len, t.arrays.base, t.arrays.len, t.pools.base, t.pools.len });
    std.debug.print("entities.end {d} code.base {d} pad {d}\n", .{ t.entities.end(), t.code.base, t.code.base - t.entities.end() });
    std.debug.print("parent_ids {d} {d}\n", .{ t.parent_ids.base, t.parent_ids.len });
    std.debug.print("parent_ids.end {d} code.base {d}\n", .{ t.parent_ids.end(), t.code.base });
}
