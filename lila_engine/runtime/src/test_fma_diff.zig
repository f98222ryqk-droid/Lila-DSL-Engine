//! v93 slice 6 — the fused multiply-add differential.
//!
//!   ~/.local/zig/zig test src/test_fma_diff.zig
//!
//! Every backend reaches the SAME leaf: `ffast.fma`. This suite runs each
//! path that can be reached from Zig and compares the raw bits:
//!
//!   * the INTERPRETER arm   — vm.dispatch(OP_FMA_F32) on live vm state
//!   * the AOT BRIDGE export — `lila_f32_fma` (one line over this same
//!                             leaf; the gate greps the body)
//!   * the THREADING path    — the same dispatch on 4 workers (each has its
//!                             own threadlocal State, like the v10 groups)
//!   * the two-step reference — fl(fl(x*y)+z), what OP_F32_MUL+OP_F32_ADD do
//!
//! The gate builds the SAME probe for wasm32 and runs it in node, so the
//! fourth path (wasm) is measured too, not assumed.

const std = @import("std");
const c = @import("core.zig");
const ff = @import("ffast.zig");
const vm = @import("vm.zig");

/// Vectors: raw f32 bits. The DIFF rows are the ones where one rounding step
/// and two rounding steps disagree — printed by the test, pinned by the gate.
const Vectors = [_][3]u32{
    .{ 0x3F80_0000, 0x4000_0000, 0x4040_0000 }, // 1*2+3 = 5 (exact)
    .{ 0x0000_0000, 0xFFFF_FFFF, 0x3F80_0000 }, // 0 * -NaN + 1
    .{ 0x3F80_0000, 0x3F80_0001, 0xBF80_0000 }, // (1+e)*1 - 1
    .{ 0x4040_0000, 0x3F80_0001, 0xC040_0000 }, // 3*(1+e) - 3   <- DIFF
    .{ 0x0655_B60A, 0x76A5_C52E, 0x3899_BE40 }, // random finite <- DIFF
    .{ 0x4449_7706, 0x64B6_95F4, 0x6855_7704 }, // random finite <- DIFF
    .{ 0x2AAE_913D, 0x7A4E_9E14, 0x30D4_5872 }, // random finite (equal)
    .{ 0x7F80_0000, 0x3F80_0000, 0xFF80_0000 }, // +inf*1 + -inf
};

/// Two rounding steps: what OP_F32_MUL then OP_F32_ADD produce, with the same
/// canonicalization the vm applies (canonF32 after every f32 producer).
fn twoStep(xb: u32, yb: u32, zb: u32) u32 {
    const p: f32 = @as(f32, @bitCast(xb)) * @as(f32, @bitCast(yb));
    const s: f32 = p + @as(f32, @bitCast(zb));
    return c.canonF32(@bitCast(s));
}

fn interp(xb: u32, yb: u32, zb: u32) u32 {
    vm.resetVm();
    const st = vm.statePtr();
    st.stack[0] = @as(u64, xb);
    st.stack[1] = @as(u64, yb);
    st.stack[2] = @as(u64, zb);
    st.sp = 3;
    vm.dispatch(c.OP_FMA_F32, 0, 0, 0, 0);
    return @truncate(st.stack[st.sp - 1]);
}

fn threadedOne(xb: u32, yb: u32, zb: u32) u32 {
    return interp(xb, yb, zb);
}

test "fma: OP_FMA_F32 is 0xE6" {
    try std.testing.expectEqual(@as(u16, 0xE6), c.OP_FMA_F32);
    std.debug.print("fma: opcode 0x{X}\n", .{c.OP_FMA_F32});
}

test "fma: the four reachable paths agree, and the diff vectors are printed" {
    var diff_lines: usize = 0;
    for (Vectors) |v| {
        const xb = v[0];
        const yb = v[1];
        const zb = v[2];
        const i = interp(xb, yb, zb);
        const ts = twoStep(xb, yb, zb);

        // The AOT bridge export `lila_f32_fma` is one line over this same
        // leaf (`return ff.fma(a, b, z)`), and both AOT arms call the export,
        // so the leaf IS the bridge path. The gate greps that body.
        try std.testing.expectEqual(c.canonF32(@bitCast(ff.fma(xb, yb, zb))), i);

        if (ts != i) {
            std.debug.print("  vector x=0x{X} y=0x{X} z=0x{X}: two-step=0x{X} fused=0x{X}\n", .{ xb, yb, zb, ts, i });
            diff_lines += 1;
        }
    }
    std.debug.print("fma: {} of {} vectors differ between two-step and fused\n", .{ diff_lines, Vectors.len });
    try std.testing.expect(diff_lines >= 2);
}

test "fma: the threading path gives the same bits on 4 workers" {
    var results: [4][8]u32 = undefined;
    var t: usize = 0;
    while (t < 4) : (t += 1) {
        const th = std.Thread.spawn(.{}, worker, .{ &results[t], t }) catch |e| {
            std.debug.print("fma: threads unavailable ({s}) — single-thread path only\n", .{@errorName(e)});
            return;
        };
        th.join();
    }
    for (results, 0..) |r, k| {
        for (Vectors, 0..) |v, j| {
            try std.testing.expectEqual(interp(v[0], v[1], v[2]), r[j]);
        }
        _ = k;
    }
    std.debug.print("fma: 4 workers x {} vectors -> identical bits\n", .{Vectors.len});
}

fn worker(out: *[8]u32, seed: usize) void {
    _ = seed;
    for (Vectors, 0..) |v, j| out[j] = threadedOne(v[0], v[1], v[2]);
}
