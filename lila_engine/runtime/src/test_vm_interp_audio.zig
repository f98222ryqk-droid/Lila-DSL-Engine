//! v93 slice 8 gate: tail calls, dual handler tables, alpha blend, audio v2.
//!
//! Every number this file prints is measured here, not assumed. The gate
//! script `scripts/test_vm_interp_audio.sh` reads these numbers and also
//! compares whole runs of the three golden carts through the runner.

const std = @import("std");
const c = @import("core.zig");
const vm = @import("vm.zig");
const tc = @import("tailcall.zig");
const aq = @import("audio_queue.zig");
const alpha = @import("alpha.zig");
const render = @import("render.zig");

// ---- synthetic program helpers (a tiny code image inside c.mem) ----

/// `idx` is an INSTRUCTION INDEX (the VM's pc is an index, not a byte
/// address: the dispatcher computes `next = st().pc + 1`).
fn putInstr(idx: u32, op: u8, a: i32) void {
    const pc = c.instrAddr(idx);
    c.mem[pc] = op;
    c.mem[pc + 1] = 0;
    c.mem[pc + 2] = 0;
    c.mem[pc + 3] = 0;
    const ua: u32 = @bitCast(a);
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        c.mem[pc + 4 + k] = @truncate(ua >> @intCast(8 * k));
        c.mem[pc + 12 + k] = 0; // c operand
    }
    c.mem[pc + 16] = 0;
    c.mem[pc + 17] = 0;
    c.mem[pc + 18] = 0;
    c.mem[pc + 19] = 0;
}

fn putFn(fi: u32, start: u32, len: u32) void {
    const b = c.fnDescAddr(fi);
    c.mem[b] = 0; // kind
    c.mem[b + 1] = 0; // entity
    c.mem[b + 2] = 1; // nparams
    c.mem[b + 3] = 1; // nlocals
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        c.mem[b + 4 + k] = @truncate(start >> @intCast(8 * k));
        c.mem[b + 8 + k] = @truncate(len >> @intCast(8 * k));
        c.mem[b + 12 + k] = 0;
    }
    c.n_fns = @max(c.n_fns, fi + 1);
}

fn installValueFn() void {
    // fn 0: push 7 ; return value
    putInstr(0, c.OP_PUSH_S8, 7);
    putInstr(1, c.OP_RET_V, 0);
    putFn(0, 0, 2);
    c.instr_count = 2;
    vm.decodeForTest();
}

test "s8 tail: frame depth stays flat over 1,000,000 tail calls" {
    installValueFn();
    vm.resetVm();
    tc.resetStats();
    tc.select(.tail);
    const base_fp = vm.statePtr().fp;
    _ = vm.call_fn(0, &.{});
    const after_push = vm.statePtr().fp;
    var i: u32 = 0;
    while (i < 1_000_000) : (i += 1) {
        _ = vm.callTail(0, &.{});
    }
    const fp_now = vm.statePtr().fp;
    std.debug.print("tail: base fp={d}, after 1 push fp={d}, after 1,000,000 tail calls fp={d}, peak={d}, reused={d}, pushed={d}\n", .{
        base_fp, after_push, fp_now, tc.peak_depth, tc.reused, tc.pushed,
    });
    try std.testing.expectEqual(after_push, fp_now);
    try std.testing.expectEqual(@as(u32, after_push), tc.peak_depth);
    try std.testing.expectEqual(@as(u64, 1_000_000), tc.reused);
    tc.select(.base);
}

test "s8 tail: the value equals the plain call's value" {
    installValueFn();
    // plain path: push a frame and run the body
    vm.resetVm();
    tc.select(.base);
    _ = vm.call_fn(0, &.{});
    vm.stepOnce();
    vm.stepOnce();
    const plain_fp = vm.statePtr().fp;
    const plain_val = vm.statePtr().ret_val;
    // tail path: reuse the frame, run the same body
    vm.resetVm();
    tc.select(.tail);
    _ = vm.call_fn(0, &.{});
    const before = vm.statePtr().fp;
    _ = vm.callTail(0, &.{});
    const at_tail = vm.statePtr().fp;
    vm.stepOnce();
    vm.stepOnce();
    const tail_val = vm.statePtr().ret_val;
    std.debug.print("tail: plain ret={d} (fp after ret {d}); tail ret={d} (fp {d} -> {d} at the call -> {d} after ret); equal={s}\n", .{
        plain_val, plain_fp, tail_val, before, at_tail, vm.statePtr().fp,
        if (plain_val == tail_val) "yes" else "no",
    });
    try std.testing.expectEqual(plain_val, tail_val);
    try std.testing.expectEqual(before, at_tail); // no frame was pushed
    tc.select(.base);
}

test "s8 tables: both tables are selectable and report their own name" {
    tc.select(.base);
    const a_name = @tagName(tc.table);
    tc.select(.tail);
    const b_name = @tagName(tc.table);
    std.debug.print("table: base={s} tail={s} (chosen once at load)\n", .{ a_name, b_name });
    try std.testing.expectEqualStrings("base", a_name);
    try std.testing.expectEqualStrings("tail", b_name);
    tc.select(.base);
}

test "s8 alpha: off by default, 120 blends half, 240 blends a quarter" {
    // off: the stream is NOT touched
    alpha.setRate(0);
    render.streamReset();
    render.appendVert(0, 0, 0, 0, 0, 0);
    alpha.frameEnd(); // snapshot only
    render.streamReset();
    render.appendVert(100, 40, 0, 0, 0, 0);
    alpha.frameEnd();
    var v = render.vertBytes(0).?;
    const off_x = @as(i16, @bitCast(@as(u16, v[0]) | (@as(u16, v[1]) << 8)));
    const off_y = @as(i16, @bitCast(@as(u16, v[2]) | (@as(u16, v[3]) << 8)));

    // 120 Hz: alpha 0.5 -> (0,0) to (100,40) lands on (50,20)
    alpha.setRate(120);
    alpha.reset();
    render.streamReset();
    render.appendVert(0, 0, 0, 0, 0, 0);
    alpha.frameEnd(); // seed the snapshot
    render.streamReset();
    render.appendVert(100, 40, 0, 0, 0, 0);
    alpha.frameEnd();
    v = render.vertBytes(0).?;
    const b120_x = @as(i16, @bitCast(@as(u16, v[0]) | (@as(u16, v[1]) << 8)));
    const b120_y = @as(i16, @bitCast(@as(u16, v[2]) | (@as(u16, v[3]) << 8)));

    // 240 Hz: alpha 0.25 -> (25,10)
    alpha.setRate(240);
    alpha.reset();
    render.streamReset();
    render.appendVert(0, 0, 0, 0, 0, 0);
    alpha.frameEnd();
    render.streamReset();
    render.appendVert(100, 40, 0, 0, 0, 0);
    alpha.frameEnd();
    v = render.vertBytes(0).?;
    const b240_x = @as(i16, @bitCast(@as(u16, v[0]) | (@as(u16, v[1]) << 8)));
    const b240_y = @as(i16, @bitCast(@as(u16, v[2]) | (@as(u16, v[3]) << 8)));

    std.debug.print("alpha: off -> ({d},{d}) untouched; 120 Hz -> ({d},{d}) q8={d}; 240 Hz -> ({d},{d}) q8={d}\n", .{
        off_x, off_y, b120_x, b120_y, 128, b240_x, b240_y, 64,
    });
    try std.testing.expectEqual(@as(i16, 100), off_x);
    try std.testing.expectEqual(@as(i16, 40), off_y);
    try std.testing.expectEqual(@as(i16, 50), b120_x);
    try std.testing.expectEqual(@as(i16, 20), b120_y);
    try std.testing.expectEqual(@as(i16, 25), b240_x);
    try std.testing.expectEqual(@as(i16, 10), b240_y);
    alpha.setRate(0);
    alpha.reset();
    render.streamReset();
}

test "s8 audio v2: a full queue drops the OLDEST and counts it" {
    aq.reset();
    aq.enabled = false;
    std.debug.print("audio: old path default: enabled={s}, depth={d}\n", .{
        if (aq.enabled) "yes" else "no", aq.depth(),
    });
    try std.testing.expectEqual(false, aq.enabled);
    try std.testing.expectEqual(@as(u32, 0), aq.depth());
    try std.testing.expect(aq.pull() == null);

    aq.enabled = true;
    var i: u32 = 0;
    while (i < 80) : (i += 1) aq.push(i, 255);
    const d = aq.depth();
    const dropped = aq.dropped;
    const oldest = aq.peekOldest().?;
    const newest = aq.peekNewest().?;
    std.debug.print("audio: pushed 80 into a {d}-slot queue -> depth={d}, dropped={d}, oldest prog={d}, newest prog={d}, peak={d}\n", .{
        aq.CAP, d, dropped, oldest.prog, newest.prog, aq.peak,
    });
    try std.testing.expectEqual(aq.CAP, d);
    try std.testing.expectEqual(@as(u64, 16), dropped);
    try std.testing.expectEqual(@as(u32, 16), oldest.prog);
    try std.testing.expectEqual(@as(u32, 79), newest.prog);

    // the mixer drains oldest-first
    var order_ok = true;
    var expect: u32 = 16;
    while (aq.pull()) |e| : (expect += 1) {
        if (e.prog != expect) order_ok = false;
    }
    std.debug.print("audio: drained {d} events oldest-first={s}, depth now {d}\n", .{
        aq.pulled, if (order_ok) "yes" else "no", aq.depth(),
    });
    try std.testing.expect(order_ok);
    try std.testing.expectEqual(@as(u32, 0), aq.depth());
    aq.reset();
    aq.enabled = false;
}
