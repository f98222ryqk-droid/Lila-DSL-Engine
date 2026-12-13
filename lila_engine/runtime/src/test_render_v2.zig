//! test_render_v2.zig — the generated render plan's own gate.
//!
//! NEWLY WRITTEN for Mosaic slice 3 (the old `test_render_v2.zig` never
//! existed in this repository: `git log --all` has no history for it).
//! It pins what `gen_render_plan.zig` really declares: the analysis
//! version, the layer table's index widths, the pass list, the grid and
//! tile constants, and that every style node name is non-empty. These are
//! the invariants the plan is synthesized from, checked where they land.
//!
//! The gate copies the fresh plan to `render_plan_fixture.zig` before this
//! runs; the fixture is in the tree, so the import resolves.
//!
//! Run: cd lila_engine/runtime && $ZIG test src/test_render_v2.zig

const std = @import("std");
const plan = @import("render_plan_fixture.zig");

test "plan: the analysis and synthesis versions are the ones the gate expects" {
    try std.testing.expectEqual(@as(u32, 2), plan.ANALYZER_VERSION);
    try std.testing.expect(plan.SYNTH_VERSION.len > 0);
    try std.testing.expect(plan.TOPOLOGY.len > 0);
    try std.testing.expect(plan.CAMERA_DOF.len > 0);
    std.debug.print("RENDER_V2 plan: analyzer v{d}, synth {s}, topology {s}, camera {s}\n", .{
        plan.ANALYZER_VERSION,
        plan.SYNTH_VERSION,
        plan.TOPOLOGY,
        plan.CAMERA_DOF,
    });
}

test "plan: every layer's index width holds its declared capacity" {
    try std.testing.expect(plan.LAYERS.len > 0);
    for (plan.LAYERS) |l| {
        try std.testing.expect(l.name.len > 0);
        try std.testing.expect(l.class.len > 0);
        try std.testing.expect(l.max_n > 0);
        // index_bits must address max_n rows (2^bits >= max_n)
        const cap: u64 = if (l.index_bits >= 63) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(l.index_bits));
        try std.testing.expect(cap >= l.max_n);
    }
    std.debug.print("RENDER_V2 plan: {d} layers, all index widths hold their capacity\n", .{plan.LAYERS.len});
}

test "plan: the pass list is non-empty and starts from a real stage" {
    try std.testing.expect(plan.PASSES.len > 0);
    for (plan.PASSES) |p| try std.testing.expect(p.kernel.len > 0);
    // the bake stage is load-time work; the last pass is the epilogue
    try std.testing.expectEqual(plan.PassKind.epilogue, plan.PASSES[plan.PASSES.len - 1].kind);
}

test "plan: the grid, the mosaic plane and the tile are the pinned numbers" {
    try std.testing.expectEqual(@as(u32, 128), plan.GRID_W);
    try std.testing.expectEqual(@as(u32, 96), plan.GRID_H);
    try std.testing.expectEqual(@as(u32, 24), plan.GRID_D);
    try std.testing.expectEqual(@as(u32, 224), plan.MOSAIC_PLANE);
    try std.testing.expectEqual(@as(u32, 32), plan.MOSAIC_TILE);
    try std.testing.expectEqual(@as(u32, 2048), plan.BAKE_ROWS);
}

test "plan: style nodes and cel bands are well formed" {
    try std.testing.expect(plan.STYLE_NODES.len > 0);
    for (plan.STYLE_NODES) |n| try std.testing.expect(n.len > 0);
    try std.testing.expect(plan.CEL_N > 0);
    try std.testing.expectEqual(plan.CEL_N, plan.CEL_T.len);
    // ascending thresholds in (0,1), and TSQ is the square of T
    var i: usize = 1;
    while (i < plan.CEL_N) : (i += 1) {
        try std.testing.expect(plan.CEL_T[i] > plan.CEL_T[i - 1]);
    }
    for (plan.CEL_T, plan.CEL_TSQ) |t, sq| {
        try std.testing.expect(t > 0.0 and t < 1.0);
        try std.testing.expect(@abs(t * t - sq) < 1e-5);
    }
    std.debug.print("RENDER_V2 plan: {d} style nodes, {d} cel bands\n", .{ plan.STYLE_NODES.len, plan.CEL_N });
}
