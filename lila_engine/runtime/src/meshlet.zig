//! Mosaic slice 2 — THE 10-BYTE MESHLET.
//!
//! The spec row [[meshlet_row]] m10 (spec/render_spec.toml; generated
//! constants meshlet_row_bytes = 10, meshlet_row_align = 1, and the field
//! list in gen_spec_registry.zig) says a meshlet takes EXACTLY ten bytes in
//! the stream. This module is that row and its pack/unpack.
//!
//! ## The 10 bytes
//!
//!   off  width  field         why
//!   ---  -----  ------------  ---------------------------------------------
//!    0     2    id            the meshlet's stream identity (round-trips)
//!    2     2    vert_first    where its vertices start (12 B per vertex)
//!    4     1    vert_count    how many vertices it owns (<= 255)
//!    5     1    tri_count     how many triangles it owns (<= 255)
//!    6     3    center q2     the bound centre, 0.25-unit grid, signed
//!    9     1    radius q2     the bound radius, 0.25-unit grid, rounded UP
//!
//! Why these fields. A meshlet is the unit of culling: the draw needs to ask
//! "is this 64-vertex patch on screen?" before it touches the vertex stream,
//! so the row must carry a bound. The bound is a SPHERE (centre + radius)
//! because one distance test is the cheapest reject the renderer has, and a
//! sphere needs no orientation (a box would need 6 more bytes to be honest
//! after rotation). The bounds are quantized to a 0.25-unit grid: the centre
//! rounds to NEAREST, the radius rounds UP, so the decoded sphere still
//! contains every vertex the meshlet owns. The id, the vertex slice and the
//! triangle count are exact — they are indices, not measurements.
//!
//! 2 + 2 + 1 + 1 + 3 + 1 = 10, and `@sizeOf(Row10) == 10` is asserted at
//! comptime against the spec constant below.

const std = @import("std");

/// Q2: one grid step is a quarter of a world unit.
pub const STEP: f32 = 0.25;
/// The largest radius the one byte can carry.
pub const MAX_RADIUS: f32 = 255.0 * STEP;

/// The spec's [[meshlet_row]] m10 says 10 bytes (build.rs refuses any other
/// value, and gen_spec_registry.zig carries the same number). Kept as a
/// literal here so this module has no generated-code dependency; the
/// comptime pin below makes the two agree in this file.
pub const ROW_BYTES = 10;

pub const Row10 = extern struct {
    id: u16,
    vert_first: u16,
    vert_count: u8,
    tri_count: u8,
    /// bound centre, Q2 (0.25 unit), signed
    center: [3]i8,
    /// bound radius, Q2 (0.25 unit), rounded UP
    radius: u8,

    comptime {
        if (@sizeOf(Row10) != ROW_BYTES)
            @compileError("meshlet.Row10 drifted from the spec's 10-byte meshlet_row");
        if (@offsetOf(Row10, "id") != 0) @compileError("Row10.id must sit at offset 0");
        if (@offsetOf(Row10, "vert_first") != 2) @compileError("Row10.vert_first must sit at offset 2");
        if (@offsetOf(Row10, "vert_count") != 4) @compileError("Row10.vert_count must sit at offset 4");
        if (@offsetOf(Row10, "tri_count") != 5) @compileError("Row10.tri_count must sit at offset 5");
        if (@offsetOf(Row10, "center") != 6) @compileError("Row10.center must sit at offset 6");
        if (@offsetOf(Row10, "radius") != 9) @compileError("Row10.radius must sit at offset 9");
    }
};

fn quantCenter(v: f32) i8 {
    const q = @round(v / STEP);
    return @intFromFloat(std.math.clamp(q, -128.0, 127.0));
}

/// The decoded bound: a sphere around the quantized centre.
pub const Bound = struct { center: [3]f32, radius: f32 };

/// Pack one meshlet row from its identity, its slice, and its vertices.
/// The bound is derived here (the caller has no say in it — same law as
/// mosaic's bounding radius): the centre is the midpoint of the vertex
/// box, quantized to the nearest grid step; the radius is the largest
/// vertex distance from that QUANTIZED centre, rounded UP, so the decoded
/// sphere contains every vertex.
pub fn pack(id: u16, vert_first: u16, vert_count: u8, tri_count: u8, verts: []const [3]f32) Row10 {
    var row = Row10{
        .id = id,
        .vert_first = vert_first,
        .vert_count = vert_count,
        .tri_count = tri_count,
        .center = .{ 0, 0, 0 },
        .radius = 0,
    };
    if (verts.len == 0) return row;

    var mn = verts[0];
    var mx = verts[0];
    for (verts[1..]) |v| {
        mn[0] = @min(mn[0], v[0]);
        mn[1] = @min(mn[1], v[1]);
        mn[2] = @min(mn[2], v[2]);
        mx[0] = @max(mx[0], v[0]);
        mx[1] = @max(mx[1], v[1]);
        mx[2] = @max(mx[2], v[2]);
    }
    row.center = .{
        quantCenter((mn[0] + mx[0]) * 0.5),
        quantCenter((mn[1] + mx[1]) * 0.5),
        quantCenter((mn[2] + mx[2]) * 0.5),
    };
    const c: [3]f32 = .{
        @as(f32, @floatFromInt(row.center[0])) * STEP,
        @as(f32, @floatFromInt(row.center[1])) * STEP,
        @as(f32, @floatFromInt(row.center[2])) * STEP,
    };
    var r2: f32 = 0;
    for (verts) |v| {
        const dx = v[0] - c[0];
        const dy = v[1] - c[1];
        const dz = v[2] - c[2];
        r2 = @max(r2, dx * dx + dy * dy + dz * dz);
    }
    // ceil to the next grid step (a radius never shrinks below the vertices)
    const steps = @ceil(@sqrt(r2) / STEP);
    row.radius = @intFromFloat(std.math.clamp(steps, 0.0, 255.0));
    return row;
}

/// The decoded bound of a row.
pub fn unpack(row: Row10) Bound {
    return .{
        .center = .{
            @as(f32, @floatFromInt(row.center[0])) * STEP,
            @as(f32, @floatFromInt(row.center[1])) * STEP,
            @as(f32, @floatFromInt(row.center[2])) * STEP,
        },
        .radius = @as(f32, @floatFromInt(row.radius)) * STEP,
    };
}

/// A point is inside the decoded bound (the culling predicate).
pub fn contains(row: Row10, p: [3]f32) bool {
    const b = unpack(row);
    const dx = p[0] - b.center[0];
    const dy = p[1] - b.center[1];
    const dz = p[2] - b.center[2];
    return dx * dx + dy * dy + dz * dz <= b.radius * b.radius;
}

test "the meshlet row is exactly 10 bytes" {
    try std.testing.expectEqual(@as(usize, 10), @sizeOf(Row10));
    try std.testing.expectEqual(@as(usize, 10), ROW_BYTES);
    const cube = [_][3]f32{
        .{ -1, -1, -1 }, .{ 1, -1, -1 }, .{ 1, 1, -1 }, .{ -1, 1, -1 },
        .{ -1, -1, 1 },  .{ 1, -1, 1 },  .{ 1, 1, 1 },  .{ -1, 1, 1 },
    };
    const row = pack(7, 0, 36, 12, &cube);
    const b = unpack(row);
    for (cube) |v| try std.testing.expect(contains(row, v));
    try std.testing.expectEqual(@as(u16, 7), row.id);
    try std.testing.expectEqual(@as(f32, 1.75), b.radius); // ceil(sqrt(3)/0.25)*0.25
}
