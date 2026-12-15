//! S2 textures unit pins: atlas geometry, default checker sampling, mip
//! layout, TEX_SET scaling and the hash-blind texmap plane.

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");
const ta = @import("texatlas.zig");
const tm = @import("texmap.zig");

test "texture atlas geometry and mip offsets are exact" {
    try std.testing.expectEqual(@as(u32, 512), ta.ATLAS_W);
    try std.testing.expectEqual(@as(u32, 512), ta.ATLAS_H);
    try std.testing.expectEqual(@as(u32, 128), ta.TILE);
    try std.testing.expectEqual(@as(u32, 16), ta.MAX_TILES);
    try std.testing.expectEqual(@as(u32, 8), ta.LEVELS);
    try std.testing.expectEqual(@as(u32, 1_398_080), ta.ATLAS_BYTES);
    try std.testing.expectEqual(@as(u32, 65536), ta.levelOffset(1, 0) - ta.levelOffset(0, 0));
    try std.testing.expectEqual(@as(u32, 1_048_576), ta.levelOffset(0, 1));
    try std.testing.expectEqual(@as(u32, 1_398_016), ta.levelOffset(0, 7));
    try std.testing.expectEqual(@as(u32, 1_398_016 + 64), ta.levelOffset(15, 7) + ta.levelBytes(7));
}

test "texture nearest sampling and default checker colors are exact" {
    ta.reset();
    try std.testing.expectEqual(@as(u8, 208), ta.defaultCheckerGrey(0, 0));
    try std.testing.expectEqual(@as(u8, 64), ta.defaultCheckerGrey(32, 0));
    try std.testing.expectEqual(@as(u8, 64), ta.defaultCheckerGrey(0, 32));
    try std.testing.expectEqual(@as(u8, 208), ta.defaultCheckerGrey(32, 32));
    try std.testing.expectEqual(@as(u32, 0xD0D0D0FF), ta.sampleNearest(0, 0, 0, false));
    try std.testing.expectEqual(@as(u32, 0x404040FF), ta.sampleNearest(0, 64, 0, false));
    try std.testing.expectEqual(@as(u32, 0x404040FF), ta.sampleNearest(0, 0, 64, false));
    try std.testing.expectEqual(@as(u32, 0xD0D0D0FF), ta.sampleNearest(0, 64, 64, false));
    // Clamp vs repeat at the UV seam.
    try std.testing.expectEqual(@as(u32, 0x404040FF), ta.sampleNearest(0, -1, 0, true));
    try std.testing.expectEqual(@as(u32, 0xD0D0D0FF), ta.sampleNearest(0, -1, 0, false));
    const t = ta.nearestTexel(255, 255, false, 128);
    try std.testing.expectEqual(@as(u32, 127), t.x);
    try std.testing.expectEqual(@as(u32, 127), t.y);
    try std.testing.expectEqual(@as(u32, 1792), ta.lodQ8(1 << 20, 0, 0, 0));
    try std.testing.expectEqual(@as(u32, 0xFF0000FF), ta.sampleNearest(99, 0, 0, false));
}

test "TEX_SET scales a global array cell and preserves other tiles" {
    ta.reset();
    layout.installLegacy();
    c.n_arrs = 1;
    c.arr_ent[0] = 0xFF;
    c.arr_cap[0] = 4;
    c.arr_base[0] = 0;
    c.wr32(0, 0x11223344);
    ta.setTile(3, 0, 0, 1, 1);
    try std.testing.expectEqual(@as(u32, 0x11223344), ta.sampleNearest(3, 0, 0, false));
    try std.testing.expectEqual(@as(u32, 0x11223344), ta.sampleNearest(3, 127, 127, false));
    try std.testing.expectEqual(@as(u32, 0xD0D0D0FF), ta.sampleNearest(2, 0, 0, false));
    // Invalid dimensions are a soft no-op.
    ta.setTile(3, 0, 0, 0, 1);
    try std.testing.expectEqual(@as(u32, 0x11223344), ta.sampleNearest(3, 0, 0, false));
}

test "texmap install, overwrite, bounds and reset are exact" {
    tm.reset();
    try std.testing.expectEqual(@as(u32, 0), tm.count());
    try std.testing.expectEqual(@as(i32, 0), tm.install(5, 10, 20, 30, 40));
    const r = tm.rect(5).?;
    try std.testing.expectEqual(@as(u16, 10), r.x);
    try std.testing.expectEqual(@as(u16, 20), r.y);
    try std.testing.expectEqual(@as(u16, 30), r.w);
    try std.testing.expectEqual(@as(u16, 40), r.h);
    try std.testing.expectEqual(@as(u32, 1), tm.count());
    try std.testing.expectEqual(@as(i32, 0), tm.install(5, 1, 2, 3, 4));
    try std.testing.expectEqual(@as(u32, 1), tm.count());
    try std.testing.expectEqual(@as(u16, 1), tm.rect(5).?.x);
    try std.testing.expectEqual(@as(i32, -1), tm.install(@intCast(c.MAX_SPRITES), 0, 0, 1, 1));
    try std.testing.expect(tm.rect(6) == null);
    tm.reset();
    try std.testing.expectEqual(@as(u32, 0), tm.count());
    try std.testing.expect(tm.rect(5) == null);
}
