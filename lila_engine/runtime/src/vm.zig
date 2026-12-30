//! LILA bytecode VM: decoded-instruction interpreter with i32 value stack,
//! frame stack, entity-iterator stack. Runs game logic at 60Hz.

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");
const ff = @import("ffast.zig"); // v23.8: native IEEE fast path (softfloat fallback; bit-identical, see ffast.zig)
const fm2 = @import("fmath64.zig");
const f2 = @import("f2_ids.zig"); // F2: bit-exact f32/f64 transcendental kernels
const cfg = @import("engine_config.zig");
const dd = @import("ddmath.zig"); // F3: double-double (only linked when DD_KERNELS)
const ent = @import("entity.zig");
const asset = @import("asset.zig"); // v24: the no-hash content plane (P24 plane split)
const spatial = @import("spatial.zig");
const render = @import("render.zig");
const render3d = @import("render3d.zig");
const audio = @import("audio.zig");
const tables = @import("tables.zig");
const tailcall = @import("tailcall.zig"); // v93 slice 8: tail calls + table choice
const audio_queue = @import("audio_queue.zig"); // v93 slice 8: audio v2 one-way queue
const vm21 = @import("vm21.zig");
const vm22 = @import("vm22.zig");
const cover = @import("cover.zig");
const aot_bridge = @import("lila_aot_bridge.zig");
const q32 = @import("q32.zig");
const sim_shim = @import("sim_shim.zig"); // v78 Staged-B: the one lila_drawq leaf (tier-identical plane)
const dom_webgl = @import("dom_webgl.zig"); // Slice 4: liblila_dom WebGL->Mosaic bridge


// v23.2: pub — the AOT bridge comptime-asserts its C-side LilaState mirror
// against these (a profile change that resizes the interpreter state must
// fail the bridge build, not silently corrupt AOT frames).
pub const STACK_SIZE: u32 = 512;
pub const MAX_FRAMES: u32 = 32;
// v12: 32 slots (was 16 — real articulated rigs need more scratch locals).
// The compiler enforces the same limit at build time with a loud error, so
// a game that outgrows the frame is rejected, never silently miscompiled
// (slots >= the limit would drop writes and hang loops).
pub const MAX_LOCALS: u32 = 32;
pub const MAX_ITERS: u32 = 8;
const NO_IDX: u32 = 0xFFFFFFFF;

// v23.5 ABI v2: Frame is part of the C-visible state prefix (LilaFrame in
// lila_aot_runtime.h) — extern layout, field order is the ABI.
pub const Frame = extern struct {
    ret_pc: u32,
    fn_idx: u32,
    locals: [MAX_LOCALS]u64,
};

pub const Iter = extern struct {
    typ: u32,
    next_bit: u32,
    slot: u32,
    mask: u32 = 0,
    base: u32 = 0,
    /// v20 POOLS: this iterator walks a pool (count-ordered) instead of an
    /// entity type's live bitmap (slot-ordered). The is_pool flag keeps
    /// OP_FOR_ADV/OP_PL_FOR_ADV from cross-decoding an iterator.
    is_pool: bool = false,
};

/// The entire interpreter state. On native builds this is THREADLOCAL so the
/// v10 parallel systems can run proven-disjoint update groups on concurrent
/// workers — each worker gets its own stack/frames/iterators automatically.
/// On wasm32-freestanding (single-threaded host) it is a plain static.
/// v23.5 ABI v2: State is an extern struct whose C-VISIBLE PREFIX (stack /
/// sp / frames / fp / pc / ret_val) is field-for-field identical to
/// lila_aot_runtime.h's LilaState (comptime-asserted in lila_aot_bridge.zig).
/// AOT-compiled functions operate DIRECTLY on this live state — the v23.2
/// per-call mirror sync (a ~6 KB stack+frames memcpy on every Tier-0 call
/// and every machinery opcode) is gone. The vm-internal tail (iterators,
/// try/catch, ret_hi) sits BELOW the prefix and is never touched by C code.
pub const State = extern struct {
    // ---- C ABI prefix (lila_aot_runtime.h LilaState) — DO NOT REORDER ----
    stack: [STACK_SIZE]u64 = undefined,
    sp: u32 = 0,
    frames: [MAX_FRAMES]Frame = undefined,
    fp: u32 = 0, // number of live frames
    pc: u32 = 0,
    /// v17 RETURN VALUES: the last OP_RET_V's value. THREADLOCAL (part of
    /// the interpreter state, NOT the flat memory image) so it never touches
    /// the snapshot hash chain, and every v10 parallel worker owns one.
    /// Codegen always pairs CALL_FN with an immediate RET_GET in expression
    /// contexts, so the register is consumed before any nested call writes it.
    ret_val: u64 = 0,
    // ---- vm-internal tail (invisible to the C ABI) ----
    iters: [MAX_ITERS]Iter = undefined,
    itr: u32 = 0, // number of live iterators
    halted: bool = false,
    /// v92 6.7: the entity context inherited by nested calls from a
    /// per-entity draw fn (type + handle). THREADLOCAL state, never hashed.
    draw_t: u32 = 0,
    draw_h: u32 = 0xFFFFFFFF,
    /// v23.1 TRY/CATCH: handler stack (catch pc, saved sp, saved fp, catch
    /// local slot). THREADLOCAL interpreter state — control-flow metadata
    /// re-derivable from the pc; never part of the flat image, so the
    /// snapshot hash chain is untouched.
    try_sp: u32 = 0,
    try_catch_pc: [8]u32 = .{0} ** 8,
    try_stack_sp: [8]u32 = .{0} ** 8,
    try_frame_fp: [8]u32 = .{0} ** 8,
    try_slot: [8]u32 = .{0} ** 8,
    /// F6: low cell of a two-cell dd return. Sits in the vm-internal tail
    /// (invisible to the C ABI prefix, never hashed); the high cell rides
    /// the existing ret_val register. Threadlocal with the rest of State.
    ret_dd_lo: u64 = 0,
};

const IS_WASM = @import("builtin").cpu.arch.isWasm();
threadlocal var st_thread: State = .{};
var st_single: State = .{};

inline fn st() *State {
    if (IS_WASM) return &st_single;
    return &st_thread;
}

/// v23.5 ABI v2 — the shared-state accessor. AOT-compiled code receives THIS
/// pointer (viewed as the C LilaState struct) and works on the live
/// interpreter state directly; there is no mirror copy anywhere. Threadlocal
/// on native builds, so an AOT fn invoked from a v10 parallel worker touches
/// that worker's state (the v23.2 static mirror was shared across workers —
/// a latent race this design removes by construction).
pub fn dbgInfo(k: u32) i32 {
    const stt = st();
    return switch (k) {
        0 => @intFromBool(stt.halted),
        1 => @intCast(stt.fp),
        2 => @bitCast(stt.pc),
        3 => c.last_error,
        4 => @intCast(c.n_fns),
        5 => @intCast(stt.sp),
        6 => @intCast(stt.frames[@min(stt.fp, MAX_FRAMES - 1)].fn_idx),
        7 => @bitCast(stt.frames[@min(stt.fp, MAX_FRAMES - 1)].ret_pc),
        else => 0,
    };
}

pub fn statePtr() *State {
    return st();
}

comptime {
    // F4 ABI v3: every widened field's exact C-visible offset (the bridge
    // asserts the same numbers against its extern LilaState).
    if (@sizeOf(Frame) != 264) @compileError("vm.Frame ABI v3 size != 264");
    if (@offsetOf(Frame, "ret_pc") != 0) @compileError("Frame.ret_pc offset");
    if (@offsetOf(Frame, "fn_idx") != 4) @compileError("Frame.fn_idx offset");
    if (@offsetOf(Frame, "locals") != 8) @compileError("Frame.locals offset");
    if (@sizeOf(State) < 12568) @compileError("vm.State ABI v3 prefix too small");
    if (@offsetOf(State, "stack") != 0) @compileError("State.stack offset");
    if (@offsetOf(State, "sp") != 4096) @compileError("State.sp offset");
    if (@offsetOf(State, "frames") != 4104) @compileError("State.frames offset");
    if (@offsetOf(State, "fp") != 12552) @compileError("State.fp offset");
    if (@offsetOf(State, "pc") != 12556) @compileError("State.pc offset");
    if (@offsetOf(State, "ret_val") != 12560) @compileError("State.ret_val offset");
    if (@offsetOf(State, "iters") != 12568) @compileError("State.iters offset");
}

// ---------------- F4 ABI v3: 64-bit cells ----------------
inline fn i32ToCell(v: i32) u64 {
    return @bitCast(@as(i64, v));
}
inline fn cellI32(v: u64) i32 {
    return @bitCast(@as(u32, @truncate(v)));
}
inline fn push64(v: u64) void {
    pushWide(v);
}
inline fn f64cmp(comptime f: fn (ff.F64, ff.F64) bool) bool {
    const b: ff.F64 = popWide();
    const a: ff.F64 = popWide();
    return f(a, b);
}
inline fn popU64() u64 {
    return popWide();
}
inline fn i64bin(comptime f: fn (u64, u64) u64) void {
    const b = popU64();
    const a = popU64();
    push64(f(a, b));
}
inline fn i64cmp(comptime f: fn (u64, u64) i32) void {
    const b = popU64();
    const a = popU64();
    push(f(a, b));
}
inline fn fmulLane(a: i32, b: i32) i32 {
    return @truncate((@as(i64, a) * @as(i64, b)) >> 8);
}

/// Relative jump with wrap-safe semantics: a 16-bit sign-extended offset
/// can push the target below 0 (crafted bytecode). The old @intCast
/// panicked in ReleaseSafe (and was UB in ReleaseFast); the hardened
/// contract wraps to a huge pc, which the step() prologue treats as
/// off-the-end -> implicit RET. Deterministic, never a trap — the same
/// soft-landing contract as every other operand mask.
inline fn jumpRel(next: u32, rel: i32) u32 {
    return next +% @as(u32, @bitCast(rel));
}

pub fn resetVm() void {
    st().sp = 0;
    st().fp = 0;
    st().itr = 0;
    st().halted = false;
    if (comptime c.LUA) @import("lua_rt.zig").resetStrPool();
}

// ---------------- v10: VM state snapshots ----------------
// The interpreter state is threadlocal on native builds, so parallel-system
// workers own their state by construction — no save/restore needed. This
// API remains for hosts/tools that want a full interpreter copy.

pub const VmSnapshot = State;

pub fn snapshot() State {
    return st().*;
}

pub fn restore(s: State) void {
    st().* = s;
}

/// Peak stack depth of the current process (instrumentation for the
/// spawn-handle change; never hashed, never snapshotted).
pub var peak_sp: u32 = 0;

/// Where each live frame found the value stack, recorded by `callFn`.
/// `popFrame` restores it, so a callee's leftover cells (an OP_SPAWN handle
/// whose statement does not drop it, a value a Tail-1 fn leaves behind)
/// never leak into the caller. Without this, the leak grew by one cell per
/// spawn statement per call: the stack hit its 512-cell cap and `push`
/// silently dropped live values, while the C tier's vreg epilogue
/// (`st->sp = sp0 + net`) already trimmed the same cells — the two tiers
/// then disagreed on the entity rows. vm-internal: NOT part of the C ABI
/// prefix, never hashed, never snapshotted.
var sp_base: [MAX_FRAMES]u32 = .{0} ** MAX_FRAMES;

inline fn pushWide(v: u64) void {
    // v97 Q8c: 512 cells (or the runner's `--stack-cap` lever, always clamped
    // to STACK_SIZE so a lever can only shrink the stack).
    const cap: u32 = if (c.stack_cap < STACK_SIZE) c.stack_cap else STACK_SIZE;
    if (st().sp < cap) {
        st().stack[st().sp] = v;
        st().sp += 1;
        if (st().sp > peak_sp) peak_sp = st().sp;
    } else if (c.stack_overflow == 0) {
        // A full stack used to DROP the value in silence: a spawn inside a long
        // loop then read cells nobody wrote, and the tray/ray arguments came
        // out as stale numbers while the run exited 0. Latch the first refusal;
        // engine.frame() stops and the runner fails the run by name.
        c.stack_overflow = st().sp;
    }
}
inline fn push(v: i32) void {
    pushWide(i32ToCell(v));
}
inline fn popWide() u64 {
    if (st().sp > 0) {
        st().sp -= 1;
        return st().stack[st().sp];
    }
    return 0;
}
inline fn pop() i32 {
    return cellI32(popWide());
}

/// Call a function: args land in locals[0..n]. NOTE: this only PUSHES the
/// frame — running the body goes through `aot_invoke` (installed by the AOT
/// bridge) at the five dispatch sites, or the plain step() loop.
fn callFn(fi: u32, args: anytype) bool {
    if (st().fp >= MAX_FRAMES) return false;
    if (st().sp + 4 > STACK_SIZE) return false;
    const f = &st().frames[st().fp];
    f.ret_pc = st().pc;
    f.fn_idx = fi;
    f.locals = [_]u64{0} ** MAX_LOCALS;
    for (args, 0..) |a, i| {
        if (i < MAX_LOCALS) {
            const T = @TypeOf(a);
            f.locals[i] = if (T == u64) a else i32ToCell(@as(i32, @intCast(a)));
        }
    }
    // Remember the caller's stack depth for popFrame's restore.
    sp_base[st().fp] = st().sp;
    st().fp += 1;
    st().pc = c.fnStart(fi);
    tailcall.onPush(st().fp);
    return true;
}

/// v23.2 AOT dispatch hook — installed by lila_aot_bridge.zig (see
/// lila_aot_install). Contract: fn `fi`'s frame is ALREADY pushed; run it
/// TO COMPLETION (callees included) and pop it. Tier-1 fns route back to
/// the interpreter loop inside the hook. Null = pure interpreter.
pub var aot_invoke: ?*const fn (fi: u32) callconv(.c) void = null;

/// AOT host hook support: pop the frame the hook's fn just completed.
pub fn pop_frame() void {
    popFrame();
}

/// AOT host hook support: push a call frame from the bridge
/// (lila_call_fn's C-side entry for AOT -> any-fn calls).
pub fn call_fn(fi: u32, args: []const i32) bool {
    return callFn(fi, args);
}
/// F4 ABI v3: wide-cell call entry (i64/f64/dd params cross intact).
pub fn call_fn_cells(fi: u32, args: []const u64) bool {
    return callFn(fi, args);
}

/// F6: two-cell dd return register accessors (low cell in the state tail).
pub fn getRetDdLo() u64 { return st().ret_dd_lo; }
pub fn setRetDdLo(v: u64) void { st().ret_dd_lo = v; }

/// v93 slice 8: one dispatch step, for tests that drive the VM by hand.
pub fn stepOnce() void {
    step();
}

/// v93 slice 8: decode a hand-built code image (tests write instructions
/// into c.mem directly). The dispatcher runs from the DECODED cache, so a
/// raw write is invisible until this call.
pub fn decodeForTest() void {
    c.decodeCode(false);
}

/// v93 slice 8 TAIL CALL: replace the CURRENT frame with `fi` instead of
/// pushing a new one. The caller's `ret_pc` is kept, so when the callee
/// returns it goes straight back to the caller's caller — exactly what a
/// call in last position means. Depth does not grow.
/// Returns false when there is no current frame to reuse.
pub fn callTail(fi: u32, args: []const u64) bool {
    if (st().fp == 0) return false;
    const f = &st().frames[st().fp - 1];
    f.fn_idx = fi;
    f.locals = [_]u64{0} ** MAX_LOCALS;
    for (args, 0..) |a, i| {
        if (i < MAX_LOCALS) f.locals[i] = a;
    }
    st().pc = c.fnStart(fi);
    tailcall.onReuse(st().fp);
    return true;
}

const LuaExecResult = struct { ok: bool, rv: i32 };

fn luaProtectedExec(fi: u32, args: []const i32) LuaExecResult {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        const saved_pc = st().pc;
        const saved_fp = st().fp;
        const saved_sp = st().sp;
        const saved_halted = st().halted;
        const saved_ret = st().ret_val;
        lr.clearError();
        if (!callFn(fi, args)) {
            lr.setError(3, 0, 0, 0, 0, 1);
            st().halted = true;
            return .{ .ok = false, .rv = 0 };
        }
        st().frames[st().fp - 1].ret_pc = 0xFFFFFFFE;
        if (aot_invoke) |inv| {
            inv(fi);
        } else {
            while (st().fp > saved_fp and !st().halted) step();
        }
        if (lr.errorActive()) {
            st().fp = saved_fp;
            st().sp = saved_sp;
            st().pc = saved_pc;
            st().ret_val = saved_ret;
            st().halted = true;
            return .{ .ok = false, .rv = 0 };
        }
        const rv: i32 = cellI32(st().ret_val);
        st().fp = saved_fp;
        st().sp = saved_sp;
        st().pc = saved_pc;
        st().ret_val = saved_ret;
        st().halted = saved_halted;
        return .{ .ok = true, .rv = rv };
    } else {
        return .{ .ok = true, .rv = 0 };
    }
}

fn luaRetModeTag(mode: u32) u32 {
    return switch (mode) {
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 4,
        else => 0,
    };
}

fn luaBuildOkResult(mode: u32, rv: i32, want: u32) void {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if (mode == 5) {
            lr.resPrepend(2, 1);
        } else {
            lr.resReset();
            lr.resPush(2, 1);
            if (mode != 0) lr.resPush(luaRetModeTag(mode), @bitCast(rv));
        }
        lr.resPad(want);
    }
}

fn luaPcallOp(fi: u32, args: []const i32, mode: u32, want: u32) bool {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        lr.coroPcallEnter();
        const r = luaProtectedExec(fi, args);
        lr.coroPcallLeave();
        if (r.ok) {
            luaBuildOkResult(mode, r.rv, want);
            return true;
        }
        const etag = lr.errTag();
        const epay = lr.errPay();
        lr.clearError();
        st().halted = false;
        lr.resReset();
        lr.resPush(2, 0);
        lr.resPush(etag, epay);
        lr.resPad(want);
        return false;
    } else {
        return false;
    }
}

fn luaXpcallOp(tfn: u32, tmode: u32, hfn: u32, hmode: u32, want: u32, args: []const i32) bool {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        lr.coroPcallEnter();
        const r = luaProtectedExec(tfn, args);
        lr.coroPcallLeave();
        if (r.ok) {
            luaBuildOkResult(tmode, r.rv, want);
            return true;
        }
        const etag = lr.errTag();
        const epay = lr.errPay();
        lr.clearError();
        st().halted = false;
        var hargs = [2]i32{ @bitCast(epay), @intCast(etag) };
        lr.coroPcallEnter();
        const hr = luaProtectedExec(hfn, &hargs);
        lr.coroPcallLeave();
        if (!hr.ok) {
            st().halted = true;
            return false;
        }
        if (hmode == 5) {
            lr.resPrepend(2, 0);
        } else {
            lr.resReset();
            lr.resPush(2, 0);
            if (hmode != 0) lr.resPush(luaRetModeTag(hmode), @bitCast(hr.rv));
        }
        lr.resPad(want);
        return false;
    } else {
        return false;
    }
}

const LuaMtPair = struct { tag: u32, pay: u32 };

fn luaMtErr(code: u32, line: u32, col: u32) LuaMtPair {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        lr.setError(code, 0, 0, line, col, 1);
    }
    st().halted = true;
    return .{ .tag = 0, .pay = 0 };
}

fn luaCallMetaFn(fn_pay: u32, cells: []const i32, line: u32, col: u32) LuaMtPair {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if ((fn_pay & 0x40000000) == 0) return luaMtErr(5, line, col);
        const fi = fn_pay & 0x3FFFFFFF;
        lr.resReset();
        const r = luaProtectedExec(fi, cells);
        if (!r.ok) return .{ .tag = 0, .pay = 0 };
        return .{ .tag = lr.resGetTag(0), .pay = lr.resGetPay(0) };
    }
    return .{ .tag = 0, .pay = 0 };
}

fn luaMtSetMeta(t_tag: u32, t_pay: u32, mt_tag: u32, mt_pay: u32, line: u32, col: u32) void {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if (t_tag != 3) { _ = luaMtErr(4, line, col); return; }
        if (mt_tag != 3 and mt_tag != 0) { _ = luaMtErr(5, line, col); return; }
        lr.mtLinkSet(t_pay, if (mt_tag == 3) mt_pay else 0xFFFFFFFF);
    }
}

fn luaMtGetMeta(t_tag: u32, t_pay: u32, line: u32, col: u32) LuaMtPair {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if (t_tag != 3) return luaMtErr(4, line, col);
        const mt = lr.mtLinkGet(t_pay);
        if (mt == 0xFFFFFFFF) return .{ .tag = 0, .pay = 0 };
        return .{ .tag = 3, .pay = mt };
    }
    return .{ .tag = 0, .pay = 0 };
}

fn luaMtRawGet(t_tag: u32, t_pay: u32, str_key: bool, key_bits: u32, line: u32, col: u32) LuaMtPair {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if (t_tag != 3) return luaMtErr(4, line, col);
        return .{ .tag = lr.tableGetTag(t_pay, str_key, key_bits), .pay = lr.tableGetPay(t_pay, str_key, key_bits) };
    }
    return .{ .tag = 0, .pay = 0 };
}

fn luaMtRawSet(t_tag: u32, t_pay: u32, str_key: bool, key_bits: u32, v_tag: u32, v_pay: u32, line: u32, col: u32) void {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if (t_tag != 3) { _ = luaMtErr(4, line, col); return; }
        lr.tableSetTag(t_pay, str_key, key_bits, v_tag, v_pay);
    }
}

fn luaMtGet(h_in: u32, str_key: bool, key_bits: u32, line: u32, col: u32) LuaMtPair {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        var h = h_in;
        var depth: u32 = 0;
        while (true) {
            const rt = lr.tableGetTag(h, str_key, key_bits);
            if (rt != 0) return .{ .tag = rt, .pay = lr.tableGetPay(h, str_key, key_bits) };
            const mt = lr.mtLinkGet(h);
            if (mt == 0xFFFFFFFF) return .{ .tag = 0, .pay = 0 };
            depth += 1;
            if (depth > 8) return luaMtErr(7, line, col);
            const fidx = lr.mtKeyIndex();
            const ft = lr.tableGetTag(mt, true, fidx);
            if (ft == 0) return .{ .tag = 0, .pay = 0 };
            if (ft == 3) { h = lr.tableGetPay(mt, true, fidx); continue; }
            if (ft == 5) {
                const fp = lr.tableGetPay(mt, true, fidx);
                var cells = [4]i32{ @bitCast(h), 3, @bitCast(key_bits), if (str_key) 4 else 1 };
                return luaCallMetaFn(fp, &cells, line, col);
            }
            return luaMtErr(5, line, col);
        }
    }
    return .{ .tag = 0, .pay = 0 };
}

fn luaMtSet(h_in: u32, str_key: bool, key_bits: u32, v_tag: u32, v_pay: u32, line: u32, col: u32) void {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        var h = h_in;
        var depth: u32 = 0;
        while (true) {
            if (lr.tableGetTag(h, str_key, key_bits) != 0) {
                lr.tableSetTag(h, str_key, key_bits, v_tag, v_pay);
                return;
            }
            const mt = lr.mtLinkGet(h);
            if (mt == 0xFFFFFFFF) {
                lr.tableSetTag(h, str_key, key_bits, v_tag, v_pay);
                return;
            }
            depth += 1;
            if (depth > 8) { _ = luaMtErr(7, line, col); return; }
            const fidx = lr.mtKeyNewindex();
            const ft = lr.tableGetTag(mt, true, fidx);
            if (ft == 0) {
                lr.tableSetTag(h, str_key, key_bits, v_tag, v_pay);
                return;
            }
            if (ft == 3) { h = lr.tableGetPay(mt, true, fidx); continue; }
            if (ft == 5) {
                const fp = lr.tableGetPay(mt, true, fidx);
                var cells = [6]i32{ @bitCast(h), 3, @bitCast(key_bits), if (str_key) 4 else 1, @bitCast(v_pay), @intCast(v_tag) };
                _ = luaCallMetaFn(fp, &cells, line, col);
                return;
            }
            _ = luaMtErr(5, line, col);
            return;
        }
    }
}

// ---------------- Slice 15f: coroutine execution (saved resume point + static frame) ----------------
// The compiler lowers each yield statement to a LUA_OP selector carrying its
// 1-based source position and a per-body site id. At yield the runtime saves
// the body's VM frame + fixed SSA register region outside c.mem, clears the
// hashed register region, and records the next instruction pc as the resume
// point for that yield site. Resume restores the frame/registers and enters the
// interpreter at the saved pc; there is no second interpreter and no AST
// pattern matching.
fn luaCoroResumeOp(tag: u32, pay: u32, cells: []const i32, nargs: u32, line: u32, col: u32, wrap: bool) void {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        lr.clearError();
        lr.resReset();
        const slot = lr.coroLookup(tag, pay) orelse {
            lr.setError(9, 0, 0, line, col, 1);
            st().halted = true;
            return;
        };
        const stv = lr.coro_state[slot];
        if (stv == lr.CORO_DEAD) {
            lr.setError(10, 0, 0, line, col, 1);
            st().halted = true;
            return;
        }
        if (stv == lr.CORO_RUNNING) {
            lr.setError(12, 0, 0, line, col, 1);
            st().halted = true;
            return;
        }
        if (stv == lr.CORO_NORMAL) {
            lr.setError(11, 0, 0, line, col, 1);
            st().halted = true;
            return;
        }
        const saved_pc = st().pc;
        const saved_fp = st().fp;
        const saved_sp = st().sp;
        const saved_halted = st().halted;
        const saved_ret = st().ret_val;
        const prev: ?u32 = if (lr.coro_stack_len > 0) lr.coro_stack[lr.coro_stack_len - 1] else null;
        const was_started = lr.coro_started[slot];
        if (!was_started) {
            lr.coro_started[slot] = true;
            lr.coro_pcall_depth[slot] = 0;
        } else {
            const n = @min(nargs, lr.MAX_CORO_ARGS);
            lr.coro_arg_len[slot] = n;
            var ai: u32 = 0;
            while (ai < n) : (ai += 1) {
                lr.coro_arg_pay[slot][ai] = @bitCast(cells[ai * 2]);
                lr.coro_arg_tag[slot][ai] = @bitCast(cells[ai * 2 + 1]);
            }
        }
        if (prev) |p| lr.coro_state[p] = lr.CORO_NORMAL;
        lr.coro_stack[lr.coro_stack_len] = slot;
        lr.coro_stack_len += 1;
        lr.coro_state[slot] = lr.CORO_RUNNING;
        const fi = lr.coro_fn[slot];
        const fs = lr.coro_frame_size[slot];
        if (!was_started) {
            const base0 = lr.coroReadFp();
            lr.coro_base[slot] = base0;
            var body_cells: [64]i32 = [_]i32{0} ** 64;
            const np = lr.coro_nparams[slot];
            var i: u32 = 0;
            while (i < np and i < nargs and i * 2 + 1 < 64) : (i += 1) {
                body_cells[i * 2] = cells[i * 2];
                body_cells[i * 2 + 1] = cells[i * 2 + 1];
            }
            const ncell: usize = @intCast(@min(np * 2, 64));
            if (!callFn(fi, body_cells[0..ncell])) {
                lr.setError(3, 0, 0, line, col, 1);
                st().halted = true;
                lr.coro_stack_len -= 1;
                if (prev) |p| lr.coro_state[p] = lr.CORO_RUNNING;
                st().fp = saved_fp;
                st().sp = saved_sp;
                st().pc = saved_pc;
                st().ret_val = saved_ret;
                return;
            }
            st().frames[st().fp - 1].ret_pc = 0xFFFFFFFE;
        } else {
            const new_base = lr.coroReadFp();
            lr.coro_base[slot] = new_base;
            lr.coroSpillIn(slot, new_base, fs);
            lr.coroWriteFp(new_base + fs);
            if (st().fp >= MAX_FRAMES) {
                lr.setError(3, 0, 0, line, col, 1);
                st().halted = true;
                lr.coro_stack_len -= 1;
                if (prev) |p| lr.coro_state[p] = lr.CORO_RUNNING;
                st().fp = saved_fp;
                st().sp = saved_sp;
                st().pc = saved_pc;
                st().ret_val = saved_ret;
                return;
            }
            const fr = &st().frames[st().fp];
            fr.ret_pc = 0xFFFFFFFE;
            fr.fn_idx = fi;
            var ci: usize = 0;
            while (ci < MAX_LOCALS) : (ci += 1) fr.locals[ci] = i32ToCell(lr.coro_locals[slot][ci]);
            fr.locals[31] = @as(u64, new_base);
            sp_base[st().fp] = st().sp;
            st().fp += 1;
            st().pc = lr.coro_pc[slot];
            tailcall.onPush(st().fp);
        }
        lr.coroSetYieldPending(false);
        while (st().fp > saved_fp and !st().halted and !lr.coroYieldPending()) {
            step();
        }
        if (lr.coroYieldPending()) {
            lr.coroSetYieldPending(false);
            const fr = &st().frames[st().fp - 1];
            const base: u32 = @intCast(fr.locals[31]);
            var ci: usize = 0;
            while (ci < MAX_LOCALS) : (ci += 1) lr.coro_locals[slot][ci] = cellI32(fr.locals[ci]);
            lr.coro_base[slot] = base;
            lr.coro_pc[slot] = st().pc;
            lr.coroSpillOut(slot, base, fs);
            lr.coroWriteFp(base);
            lr.coro_state[slot] = lr.CORO_SUSPENDED;
            st().fp = saved_fp;
            st().sp = saved_sp;
            st().pc = saved_pc;
            st().ret_val = saved_ret;
            st().halted = saved_halted;
            lr.coro_stack_len -= 1;
            if (prev) |p| lr.coro_state[p] = lr.CORO_RUNNING;
            if (wrap) lr.resDropFirst();
            return;
        }
        if (lr.errorActive()) {
            const ec = lr.errCode();
            const etag = lr.errTag();
            const epay = lr.errPay();
            lr.coroZeroRegion(lr.coro_base[slot], fs);
            lr.coroWriteFp(lr.coro_base[slot]);
            lr.coro_state[slot] = lr.CORO_DEAD;
            lr.coro_stack_len -= 1;
            if (prev) |p| lr.coro_state[p] = lr.CORO_RUNNING;
            st().fp = saved_fp;
            st().sp = saved_sp;
            st().pc = saved_pc;
            st().ret_val = saved_ret;
            if (ec >= 8) {
                st().halted = true;
                return;
            }
            lr.clearError();
            st().halted = saved_halted;
            lr.resReset();
            lr.resPush(2, 0);
            lr.resPush(etag, epay);
            lr.resPad(3);
            if (wrap) {
                lr.setError(0, etag, epay, line, col, 1);
                st().halted = true;
            }
            return;
        }
        const rv: i32 = cellI32(st().ret_val);
        const rcount = lr.coro_ret_count[slot];
        const rmode = lr.coro_ret_mode[slot];
        if (rcount >= 2 or rmode == 5) {
            lr.resPrepend(2, 1);
        } else if (rmode != 0) {
            lr.resReset();
            lr.resPush(2, 1);
            lr.resPush(luaRetModeTag(rmode), @bitCast(rv));
        } else {
            lr.resReset();
            lr.resPush(2, 1);
        }
        lr.coroZeroRegion(lr.coro_base[slot], fs);
        lr.coroWriteFp(lr.coro_base[slot]);
        lr.coro_state[slot] = lr.CORO_DEAD;
        st().fp = saved_fp;
        st().sp = saved_sp;
        st().pc = saved_pc;
        st().ret_val = saved_ret;
        st().halted = saved_halted;
        lr.coro_stack_len -= 1;
        if (prev) |p| lr.coro_state[p] = lr.CORO_RUNNING;
        if (wrap) lr.resDropFirst();
    }
}

fn luaCoroYieldOp(cells: []const i32, nargs: u32, line: u32, col: u32, site: u32) void {
    _ = site;
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if (lr.coro_stack_len == 0) {
            lr.setError(13, 0, 0, line, col, 1);
            st().halted = true;
            return;
        }
        const slot = lr.coro_stack[lr.coro_stack_len - 1];
        if (lr.coro_pcall_depth[slot] > 0) {
            lr.setError(11, 0, 0, line, col, 1);
            st().halted = true;
            return;
        }
        if (st().fp == 0 or st().frames[st().fp - 1].fn_idx != lr.coro_fn[slot]) {
            lr.setError(13, 0, 0, line, col, 1);
            st().halted = true;
            return;
        }
        lr.resReset();
        lr.resPush(2, 1);
        const n = @min(nargs, lr.MAX_CORO_ARGS);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            lr.resPush(@bitCast(cells[i * 2 + 1]), @bitCast(cells[i * 2]));
        }
        lr.coroSetYieldPending(true);
    }
}

fn luaCoroResumeSelector(tag: u32, pay: u32, cells: []const i32, nargs: u32, line: u32, col: u32, mode: u8) void {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        if (mode == 1) { // wrap call: re-raise body failure
            luaCoroResumeOp(tag, pay, cells, nargs, line, col, true);
            if (!lr.errorActive()) push(1) else push(0);
            return;
        }
        if (mode == 2) { // pcall(wrap, ...)
            const saved_halted = st().halted;
            luaCoroResumeOp(tag, pay, cells, nargs, line, col, false);
            if (lr.errorActive()) {
                const etag = lr.errTag();
                const epay = lr.errPay();
                lr.clearError();
                st().halted = false;
                lr.resReset();
                lr.resPush(2, 0);
                lr.resPush(etag, epay);
                lr.resPad(3);
                push(0);
                return;
            }
            st().halted = saved_halted;
            const ok = lr.resGetTag(0) == 2 and lr.resGetPay(0) != 0;
            push(if (ok) 1 else 0);
            return;
        }
        luaCoroResumeOp(tag, pay, cells, nargs, line, col, false);
        if (!lr.errorActive()) {
            const ok = lr.resGetTag(0) == 2 and lr.resGetPay(0) != 0;
            push(if (ok) 1 else 0);
        } else push(0);
    }
}

pub fn luaErrorPending() bool {
    if (comptime c.LUA) return @import("lua_rt.zig").errorActive();
    return false;
}

pub fn reportUncaughtLuaError() void {
    if (comptime c.LUA) {
        const lr = @import("lua_rt.zig");
        lr.printUncaughtError();
        lr.clearError();
    }
}

/// Run a function to completion (used by engine for scheduled fns).
pub fn run(fi: u32) void {
    if (st().halted) return;
    st().draw_t = 0;
    st().draw_h = 0xFFFFFFFF;
    const saved_pc = st().pc;
    if (!callFn(fi, &[_]u64{})) { st().pc = saved_pc; return; }
    // sentinel: mark this base frame by ret_pc = 0xFFFFFFFE
    st().frames[st().fp - 1].ret_pc = 0xFFFFFFFE;
    // v23.2 AOT: the installed hook runs the fn to completion (C body or
    // bridged interpreter) and pops the frame.
    if (aot_invoke) |inv| {
        inv(fi);
        st().pc = saved_pc;
        return;
    }
    // execute until that frame is popped
    while (st().fp > 0 and !st().halted) {
        step();
    }
    st().pc = saved_pc;
}

/// v19: run a (pure) fn to completion with explicit args and return its
/// value — the TABLE BAKER's engine. The same frame discipline as run():
/// pc saved/restored, sentinel base frame, loop until popped. Reentrancy is
/// the point: the baker calls this at install time AND the spot-verifier
/// calls it from inside probe() mid-frame; both are safe because a pure fn
/// balances the threadlocal stack exactly like every scheduled call does.
pub fn runValue(fi: u32, a0: i32, a1: i32, n: u32) i32 {
    var args: [4]i32 = .{ a0, a1, 0, 0 };
    return @truncate(runValueCells(fi, args[0..@min(n, 4)]));
}

/// v23.7 Gate C: the CELL-WINDOW form of the baker's engine — an f64 param
/// is TWO stack cells, so a mined value-list bake re-runs the real fn with
/// the full observed arg-cell window (the same cells OP_CALL_FN popped).
/// Same frame discipline as runValue (which delegates here).
pub fn runValueCells(fi: u32, cells: anytype) u64 {
    if (st().halted) return st().ret_val;
    const saved_pc = st().pc;
    var argc: [16]u64 = [_]u64{0} ** 16;
    const nc = @min(cells.len, 16);
    var ci: usize = 0;
    while (ci < nc) : (ci += 1) {
        const T = @TypeOf(cells[0]);
        argc[ci] = if (T == u64) cells[ci] else i32ToCell(cells[ci]);
    }
    const entry_fp = st().fp;
    if (!callFn(fi, argc[0..nc])) {
        st().pc = saved_pc;
        return st().ret_val;
    }
    st().frames[st().fp - 1].ret_pc = 0xFFFFFFFE;
    if (aot_invoke) |inv| {
        inv(fi);
        st().pc = saved_pc;
        return st().ret_val;
    }
    while (st().fp > entry_fp and !st().halted) {
        step();
    }
    st().pc = saved_pc;
    return st().ret_val;
}

/// Run an entity fn for one entity handle.
pub fn runEntity(fi: u32, handle: i32) void {
    if (st().halted) return;
    st().draw_t = c.fnEntity(fi);
    st().draw_h = @bitCast(handle);
    const saved_pc = st().pc;
    if (!callFn(fi, &[1]i32{handle})) { st().pc = saved_pc; return; }
    st().frames[st().fp - 1].ret_pc = 0xFFFFFFFE;
    // v23.2 AOT hook (see run())
    if (aot_invoke) |inv| {
        inv(fi);
        st().pc = saved_pc;
        return;
    }
    while (st().fp > 0 and !st().halted) {
        step();
    }
    st().pc = saved_pc;
}

/// One decoded instruction.
// ---------------- v23.1: debugger accessors (read-only unless written) ----
pub fn dbgReadLocal(slot: u8) i32 {
    if (st().fp == 0) return 0;
    if (slot >= MAX_LOCALS) return 0;
    return cellI32(st().frames[st().fp - 1].locals[slot]);
}

pub fn dbgWriteLocal(slot: u8, value: i32) void {
    if (st().fp == 0) return;
    if (slot >= MAX_LOCALS) return;
    st().frames[st().fp - 1].locals[slot] = i32ToCell(value);
}

/// Single-step for host debuggers: run ONE instruction, return the new pc
/// (or -1 when the VM halted).
pub fn dbgStepOne() i32 {
    step();
    if (st().halted or st().fp == 0) return -1;
    return @intCast(st().pc);
}

/// v23.9: pre-decoded fetch + dispatch, one instruction. This is step()
/// with the legacy byte-assembly fetch replaced by a single native-word
/// struct load from core.code_dec (decoded once at load time; the gate
/// `code_dec_n == instr_count` proves the cache matches the loaded code
/// section). Kept as a separate function so the two fetch paths stay
/// individually readable and the differential tests can drive either.
inline fn stepFast() void {
    const di = &c.code_dec[st().pc];
    const next = st().pc + 1;
    // v23.9 hot switch: the ops that dominate dynamic frequency (measured:
    // LD_LOCAL 38% + ST_LOCAL 15% of bench_f32; top-10 ≈ 85%; demo19's mix
    // is flatter but the same set covers ~80%) execute WITHOUT the dispatch
    // call — the handler bodies are the same inline fns dispatch() uses, so
    // the two paths cannot drift. Everything else falls through to dispatch.
    switch (di.op) {
        c.OP_PUSH_S8 => hPushS8(di.a),
        c.OP_PUSH_POOL => hPushPool(di.a),
        c.OP_PUSH64 => hPush64(di.a),
        c.OP_LD_LOCAL => hLdLocal(di.a),
        c.OP_ST_LOCAL => hStLocal(di.a),
        c.OP_LD_GLBL => hLdGlbl(di.a),
        c.OP_ST_GLBL => hStGlbl(di.a),
        c.OP_LD_ENT => hLdEnt(di.a, di.b),
        c.OP_ST_ENT => hStEnt(di.a, di.b),
        c.OP_LD_GARR => hLdGarr(di.a),
        c.OP_ST_GARR => hStGarr(di.a),
        c.OP_ADD_F, c.OP_ADD_I => hAdd(),
        c.OP_SUB_F, c.OP_SUB_I => hSub(),
        c.OP_MUL_F => hMulF(),
        c.OP_MUL_I => hMulI(),
        c.OP_MOD_I => hModI(),
        c.OP_EQ_F, c.OP_EQ_I => hCmp(.eq),
        c.OP_NE_F, c.OP_NE_I => hCmp(.ne),
        c.OP_LT_F, c.OP_LT_I => hCmp(.lt),
        c.OP_GT_F, c.OP_GT_I => hCmp(.gt),
        c.OP_LE_F, c.OP_LE_I => hCmp(.le),
        c.OP_GE_F, c.OP_GE_I => hCmp(.ge),
        c.OP_DUP => hDup(),
        c.OP_I2F => hI2F(),
        c.OP_F2I => hF2I(),
        c.OP_F32_ADD => hF32Add(),
        c.OP_F32_SUB => hF32Sub(),
        c.OP_F32_MUL => hF32Mul(),
        c.OP_F64_ADD => hF64Add(),
        c.OP_F64_SUB => hF64Sub(),
        c.OP_F64_MUL => hF64Mul(),
        // v54: the i64/u64 hot three (the same frequency class as the f64
        // trio — everything else in the family falls through to dispatch).
        c.OP_I64_ADD => i64bin(c.i64Add),
        c.OP_I64_SUB => i64bin(c.i64Sub),
        c.OP_I64_MUL => i64bin(c.i64Mul),
        c.OP_JMP => { st().pc = hJmp(next, di.a); return; },
        c.OP_JZ => { st().pc = hJz(next, di.a); return; },
        c.OP_JNZ => { st().pc = hJnz(next, di.a); return; },

        // ---------------- v69: fused superoperators ----------------
        // Each arm is EXACTLY the two shared handler bodies run
        // back-to-back (the same inline fns dispatch calls — the two
        // paths cannot drift), then pc advances by TWO (this slot covers
        // i and i+1; slot i+1 keeps its verbatim decode as the
        // jump-into-the-middle landing pad). di.a/di.b are the first
        // instr's operands (verbatim); di.c/di.extra are the second's
        // (a2, b2) — packed by decodeCode's peephole. Order = FUSE_PAIRS.
        c.FUSE0 + 0 => { hRandMax(); hI2F(); st().pc = next + 1; return; },
        // E1 cut pairs 2/3 to free 0xFC/0xFD for LIGHT_RADIUS/SHADOW_PCSS.


        // dispatch owns st().pc completely: its fall-through tail stores
        // next, and its early-return arms (RET / CALL_FN / jumps / ...) set
        // the pc themselves. Returning here is MANDATORY — falling through
        // to the trailing store would clobber a restored ret_pc.
        else => { dispatch(di.op, di.a, di.b, di.c, next); return; },
    }
    st().pc = next;
}

/// v23.9 step(): bounds + debug hook (identical contract), then the
/// pre-decoded fetch when armed, else the legacy byte fetch. The gate is
/// one compare of two globals already loaded for the bounds check —
/// well-predicted, ~free. Hand-built code (tests writing code bytes
/// directly into mem) never arms the cache and keeps exact old behavior.
fn step() void {
    comptime @setEvalBranchQuota(30000); // v11: the opcode switch grew past the 1000 default
    if (st().pc >= c.instr_count) {
        // ran off the end: implicit RET
        popFrame();
        return;
    }
    // v23.1: debugger hot path — ONE well-predicted branch when idle. When
    // a breakpoint is armed it fires on the (fn_idx, pc) pair; trace events
    // are emitted at fn entry. Neither touches the flat image (the hash
    // chain is untouched — breakpoints are read-only; pausing is the
    // host's job via dbgStepOne).
    const dbg = @import("lila_debug.zig");
    if (dbg.hook_enabled) {
        const cur_fn: u32 = if (st().fp > 0) st().frames[st().fp - 1].fn_idx else 0;
        if (dbg.check_breakpoint_hit(cur_fn, st().pc)) {
            dbg.paused = true;
        }
        if (dbg.trace_callback != null and !dbg.was_in_fn(cur_fn)) {
            var name_buf: [16]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "fn{d}", .{cur_fn}) catch "fn";
            dbg.emit_trace(.begin, name);
            dbg.note_fn_entry(cur_fn);
        }
    }
    if (c.code_dec_n == c.instr_count) {
        stepFast();
        return;
    }
    const op = c.iOp(st().pc);
    const a = c.iA(st().pc);
    const b = c.iB(st().pc);
    const cc = c.iC(st().pc);
    const next = st().pc + 1;
    dispatch(op, a, b, cc, next);
}

// ---------------- v23.9: hot handler bodies (single source of truth) ----------------
// Each hot opcode's body lives HERE exactly once, as a private inline fn.
// dispatch() — the semantic table the AOT bridge and the differential
// tests share — calls these; stepFast()'s inlined switch calls them too,
// so the fast path executes hot ops with zero call overhead while the
// two paths stay drift-proof BY CONSTRUCTION (same function, two sites).
// Bodies are verbatim copies of the pre-v23.9 arms; any semantic change
// must edit the handler, never one of the call sites.

inline fn hPushS8(a: i32) void {
    push(a);
}
inline fn hPushPool(a: i32) void {
    const pi = @as(u32, @bitCast(a)) & 0xFFFF;
    push(@bitCast(c.rd32(c.ADDR_POOL + pi * 4)));
}
inline fn hPush64(a: i32) void {
    const pi = @as(u32, @bitCast(a)) & 0xFFFF;
    if (pi + 1 < c.pool_len) {
        const lo: u64 = c.rd32(c.ADDR_POOL + pi * 4);
        const hi: u64 = c.rd32(c.ADDR_POOL + (pi + 1) * 4);
        pushWide((hi << 32) | lo);
    } else pushWide(0);
}
inline fn hLdLocal(a: i32) void {
    const fr = &st().frames[st().fp - 1];
    const slot: u32 = @intCast(@as(u32, @bitCast(a)) & 0xFF);
    pushWide(if (slot < MAX_LOCALS) fr.locals[slot] else 0);
}
inline fn hStLocal(a: i32) void {
    const fr = &st().frames[st().fp - 1];
    const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
    const v = popWide();
    if (slot < MAX_LOCALS) fr.locals[slot] = v;
}
inline fn hLdGlbl(a: i32) void {
    // v23.1: schema-width-aware — a 64-bit field (f64) pushes TWO
    // cells (low first, matching the F64Lit two-cell convention).
    // v23.7 (wire v9): a vec4fixed global (vt tag 7) pushes FOUR
    // cells x,y,z,w — x deepest, the v4f constructor order.
    const tf: u32 = @intCast(@as(u32, @bitCast(a)));
    if (tf < c.n_tfs and c.tfVt(tf) == 7) {
        var lanes: [4]i32 = undefined;
        ent.globalLoad128(tf, &lanes);
        push(lanes[0]); push(lanes[1]); push(lanes[2]); push(lanes[3]);
    } else if (tf < c.n_tfs and (c.tfBits(tf) & 0x7F) > 32) {
        pushWide(ent.globalLoad64(tf));
    } else {
        push(ent.globalLoad(tf));
    }
}
inline fn hStGlbl(a: i32) void {
    // v23.1: 64-bit counterpart — pops TWO cells (top = high).
    // v23.7 (wire v9): a vec4fixed global pops FOUR (top = w).
    const tf: u32 = @intCast(@as(u32, @bitCast(a)));
    if (tf < c.n_tfs and c.tfVt(tf) == 7) {
        var lanes: [4]i32 = undefined;
        lanes[3] = pop(); lanes[2] = pop(); lanes[1] = pop(); lanes[0] = pop();
        ent.globalStore128(tf, &lanes);
    } else if (tf < c.n_tfs and (c.tfBits(tf) & 0x7F) > 32) {
        ent.globalStore64(tf, popWide());
    } else {
        const v = pop();
        ent.globalStore(tf, v);
    }
}
inline fn hLdEnt(a: i32, b: i32) void {
    const fr = &st().frames[st().fp - 1];
    const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
    const tf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
    const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
    // v23.1: 64-bit fields (f64) push TWO cells (low first).
    // v23.7 (wire v9): a vec4fixed field (vt tag 7) pushes FOUR
    // cells x,y,z,w — x deepest, the v4f constructor order.
    if (tf < c.n_tfs and c.tfVt(tf) == 7) {
        var lanes: [4]i32 = undefined;
        ent.fieldLoad128(tf, @bitCast(handle), &lanes);
        push(lanes[0]); push(lanes[1]); push(lanes[2]); push(lanes[3]);
    } else if (tf < c.n_tfs and (c.tfBits(tf) & 0x7F) > 32) {
        pushWide(ent.fieldLoad64(tf, @bitCast(handle)));
    } else {
        push(ent.fieldLoad(tf, @bitCast(handle)));
    }
}
inline fn hStEnt(a: i32, b: i32) void {
    const fr = &st().frames[st().fp - 1];
    const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
    const tf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
    // v23.1: 64-bit counterpart — pops TWO cells (top = high).
    // v23.7 (wire v9): a vec4fixed field pops FOUR (top = w).
    if (tf < c.n_tfs and c.tfVt(tf) == 7) {
        var lanes: [4]i32 = undefined;
        lanes[3] = pop(); lanes[2] = pop(); lanes[1] = pop(); lanes[0] = pop();
        const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
        ent.fieldStore128(tf, @bitCast(handle), &lanes);
    } else if (tf < c.n_tfs and (c.tfBits(tf) & 0x7F) > 32) {
        const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
        ent.fieldStore64(tf, @bitCast(handle), popWide());
    } else {
        const v = pop();
        const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
        ent.fieldStore(tf, @bitCast(handle), v);
    }
}
inline fn hLdGarr(a: i32) void {
    // a = array id; pop idx (wrapped by mask|mod), push the raw cell.
    // v23.5: f64 arrays (arr_wide == 2) push TWO cells (lo, hi) —
    // the same pair order as every f64 value on the stack.
    const id: u32 = @as(u32, @bitCast(a)) & 0xFF;
    const idx = pop();
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) { push(0); }
    else {
        const w: u32 = c.arr_wide[id];
        const i = c.arrIndex(id, idx) * w;
        if (w == 2) {
            pushWide(c.loadWide(.{ .words = .{ .lo = c.garrElem(id, i), .hi = c.garrElem(id, i + 1) } }));
        } else {
            push(@bitCast(c.rd32(c.garrElem(id, i))));
        }
    }
}
inline fn hStGarr(a: i32) void {
    const id: u32 = @as(u32, @bitCast(a)) & 0xFF;
    // stack: idx pushed, then val -> top is val. v23.5: f64 arrays
    // carry a (lo, hi) pair (top = hi) — the WIDTH TEST comes first
    // so every path drains exactly what was pushed.
    const wide = id < c.n_arrs and c.arr_ent[id] == 0xFF and c.arr_wide[id] == 2;
    if (wide) {
        const val = popWide(); const idx = pop();
        const i = c.arrIndex(id, idx) * 2;
        c.storeWide(.{ .words = .{ .lo = c.garrElem(id, i), .hi = c.garrElem(id, i + 1) } }, val);
    } else {
        const v = pop();
        const idx = pop();
        if (id < c.n_arrs and c.arr_ent[id] == 0xFF) {
            const i = c.arrIndex(id, idx);
            c.wr32(c.garrElem(id, i), @bitCast(v));
        }
    }
}
inline fn hAdd() void { const y = pop(); const x = pop(); push(x +% y); }
inline fn hSub() void { const y = pop(); const x = pop(); push(x -% y); }
inline fn hMulF() void { const y = pop(); const x = pop(); push(c.mulF(x, y)); }
inline fn hMulI() void { const y = pop(); const x = pop(); push(x *% y); }
inline fn hModI() void {
    const y = pop(); const x = pop();
    if (y == 0) { push(0); } else { push(@rem(x, y)); }
}
inline fn hCmp(comptime pred: enum { eq, ne, lt, gt, le, ge }) void {
    const y = pop(); const x = pop();
    const r = switch (pred) {
        .eq => x == y, .ne => x != y, .lt => x < y,
        .gt => x > y, .le => x <= y, .ge => x >= y,
    };
    push(@intFromBool(r));
}
inline fn hDup() void {
    // duplicate top of stack (compound array assigns keep the index
    // under the element without re-evaluating it)
    if (st().sp > 0 and st().sp < STACK_SIZE) {
        st().stack[st().sp] = st().stack[st().sp - 1];
        st().sp += 1;
    }
}

/// v69: RAND_MAX lifted to the shared-handler form (the single source of
/// truth doctrine — dispatch and the fused arms call the same body; it is
/// also the single most common ALU op in the corpus's noise idioms).
inline fn hRandMax() void {
    const m = pop();
    push(c.randMax(m));
}
inline fn hI2F() void { const x = pop(); push(x *% 256); }
inline fn hF2I() void { const x = pop(); push(x >> 8); }
// v93 slice 5: every f32 RESULT is canonical before it can reach memory, so
// -0.0 never lands as 0x80000000 and a NaN payload never depends on the
// host. Carts that produce neither value see identical bits (goldens hold).
inline fn hF32Add() void { const yv = pop(); const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.add(@bitCast(xv), @bitCast(yv)))))); }
inline fn hF32Sub() void { const yv = pop(); const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.sub(@bitCast(xv), @bitCast(yv)))))); }
inline fn hF32Mul() void { const yv = pop(); const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.mul(@bitCast(xv), @bitCast(yv)))))); }
inline fn hF64Add() void {
    const vb: ff.F64 = popWide(); const va: ff.F64 = popWide();
    push64(ff.f64_add(va, vb));
}
inline fn hF64Sub() void {
    const vb: ff.F64 = popWide(); const va: ff.F64 = popWide();
    push64(ff.f64_sub(va, vb));
}
inline fn hF64Mul() void {
    const vb: ff.F64 = popWide(); const va: ff.F64 = popWide();
    push64(ff.f64_mul(va, vb));
}
inline fn popF64() ff.F64 {
    return popWide();
}
inline fn pushF64(v: ff.F64) void {
    push64(c.canonF64(v));
}
// F3/F4: dd slot helpers. A dd value is (hi, lo), two f64 components. The
// F3 32-bit-cell stack used FOUR cells, pushed bottom-to-top as:
//   hi.lo32, hi.hi32, lo.lo32, lo.hi32
// (hi first, lo second, each f64 low-cell-first). F4 ABI v3 keeps that
// hi-first / lo-top order but each f64 is now ONE 64-bit cell:
//   hi (cell n), lo (cell n+1, top) -- pushF64(hi) then pushF64(lo).
// pop is the exact reverse. The components live in DD{hi,lo} (comptime
// offsets checked below).
comptime {
    if (@sizeOf(dd.DD) != 16) @compileError("dd.DD must be two f64 = 16 bytes");
    if (@offsetOf(dd.DD, "hi") != 0) @compileError("dd hi must be first");
    if (@offsetOf(dd.DD, "lo") != 8) @compileError("dd lo must be second");
}
inline fn popDD() dd.DD {
    const lo: ff.F64 = popWide();
    const hi: ff.F64 = popWide();
    return dd.DD{ .hi = @bitCast(hi), .lo = @bitCast(lo) };
}
inline fn pushDD(v: dd.DD) void {
    const x = dd.canon(v);
    pushWide(@bitCast(x.hi));
    pushWide(@bitCast(x.lo));
}
inline fn hDD(sub: i32) void {
    switch (sub) {
        c.DD_ADD => { const b = popDD(); const a = popDD(); pushDD(dd.add(a, b)); },
        c.DD_SUB => { const b = popDD(); const a = popDD(); pushDD(dd.sub(a, b)); },
        c.DD_MUL => { const b = popDD(); const a = popDD(); pushDD(dd.mul(a, b)); },
        c.DD_DIV => { const b = popDD(); const a = popDD(); pushDD(dd.div(a, b)); },
        c.DD_SQRT => { const a = popDD(); pushDD(dd.sqrt(a)); },
        c.DD_NEG => { const a = popDD(); pushDD(dd.negDD(a)); },
        c.DD_ABS => { const a = popDD(); pushDD(dd.absDD(a)); },
        c.DD_CMP => { const b = popDD(); const a = popDD(); push(dd.cmp(a, b)); },
        c.DD_FROM_F64 => { const x = popF64(); pushDD(dd.fromF64(@bitCast(x))); },
        c.DD_TO_F64 => { const a = popDD(); pushF64(@bitCast(dd.toF64(a))); },
        c.DD_FROM_I64 => { const v = popU64(); pushDD(dd.fromI64(@bitCast(v))); },
        c.DD_TO_I64 => { const a = popDD(); push64(@bitCast(dd.toI64(a))); },
        c.DD_FROM_F32 => { const xv: u32 = @bitCast(pop()); pushDD(dd.fromF32(xv)); },
        c.DD_TO_F32 => { const a = popDD(); push(@bitCast(dd.toF32(a))); },
        c.DD_PRINT => { const a = popDD(); dd.print(a); },
        else => @panic("MATH_EXT: unknown dd sub-opcode"),
    }
}
/// F5b: Q32.32 fixed-point ops on 0xFE11 sub-ops 64..74. Raw values ride
/// one 64-bit cell; the arithmetic never touches f64.
inline fn hQ32(sub: i32) void {
    switch (sub) {
        c.Q32_ADD => { const b = popU64(); const a = popU64(); push64(@bitCast(q32.rawAdd(@bitCast(a), @bitCast(b)))); },
        c.Q32_SUB => { const b = popU64(); const a = popU64(); push64(@bitCast(q32.rawSub(@bitCast(a), @bitCast(b)))); },
        c.Q32_MUL => { const b = popU64(); const a = popU64(); push64(@bitCast(q32.rawMul(@bitCast(a), @bitCast(b)))); },
        c.Q32_DIV => { const b = popU64(); const a = popU64(); push64(@bitCast(q32.rawDiv(@bitCast(a), @bitCast(b)))); },
        c.Q32_SQRT => { const a = popU64(); push64(@bitCast(q32.rawSqrt(@bitCast(a)))); },
        c.Q32_EQ => { const b = popU64(); const a = popU64(); push(q32.rawEq(@bitCast(a), @bitCast(b))); },
        c.Q32_NE => { const b = popU64(); const a = popU64(); push(q32.rawNe(@bitCast(a), @bitCast(b))); },
        c.Q32_LT => { const b = popU64(); const a = popU64(); push(q32.rawLt(@bitCast(a), @bitCast(b))); },
        c.Q32_GT => { const b = popU64(); const a = popU64(); push(q32.rawGt(@bitCast(a), @bitCast(b))); },
        c.Q32_LE => { const b = popU64(); const a = popU64(); push(q32.rawLe(@bitCast(a), @bitCast(b))); },
        c.Q32_GE => { const b = popU64(); const a = popU64(); push(q32.rawGe(@bitCast(a), @bitCast(b))); },
        else => @panic("MATH_EXT: unknown q32 sub-opcode"),
    }
}
/// F5c: conversion-matrix sub-ops 75..80 (raw i64 Q32.32 boundary calls).
inline fn hConv(sub: i32) void {
    switch (sub) {
        c.CONV_Q32_FROM_I64 => { const x = popU64(); push64(@bitCast(q32.rawFromI64(@bitCast(x)))); },
        c.CONV_Q32_TO_I64 => { const x = popU64(); push64(@bitCast(q32.rawToI64(@bitCast(x)))); },
        c.CONV_Q32_FROM_F64 => { const bits = popWide(); push64(@bitCast(q32.rawFromF64(bits))); },
        c.CONV_Q32_TO_F64 => { const x = popU64(); pushF64(@bitCast(q32.rawToF64(@bitCast(x)))); },
        c.CONV_Q32_FROM_FIXED => { const fx = pop(); push64(@bitCast(q32.rawFromFixed(fx))); },
        c.CONV_Q32_TO_FIXED => { const x = popU64(); push(q32.rawToFixed(@bitCast(x))); },
        else => @panic("MATH_EXT: unknown conv sub-opcode"),
    }
}
/// F1: the 0xFE11 MATH_EXT family. The sub-opcode id rides `a`; every result
/// goes through the boundary canonicalizer (canonF32 / canonF64) before it
/// can reach memory or a hash. Hardware paths live in ffast.zig; with the
/// fp_native=0 profile the same calls resolve to the softfloat oracle.
inline fn hMathExt(sub: i32) void {
    switch (sub) {
        c.MATH_F64_FMA => { const z = popF64(); const y = popF64(); const x = popF64(); pushF64(ff.f64_fma(x, y, z)); },
        c.MATH_F32_MIN => { const yv = pop(); const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fmin(@bitCast(xv), @bitCast(yv)))))); },
        c.MATH_F32_MAX => { const yv = pop(); const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fmax(@bitCast(xv), @bitCast(yv)))))); },
        c.MATH_F32_ABS => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fabs32(@bitCast(xv)))))); },
        c.MATH_F32_FLOOR => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.ffloor(@bitCast(xv)))))); },
        c.MATH_F32_CEIL => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fceil(@bitCast(xv)))))); },
        c.MATH_F32_TRUNC => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.ftrunc(@bitCast(xv)))))); },
        c.MATH_F32_ROUND => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fround(@bitCast(xv)))))); },
        c.MATH_F64_MIN => { const y = popF64(); const x = popF64(); pushF64(ff.f64_fmin(x, y)); },
        c.MATH_F64_MAX => { const y = popF64(); const x = popF64(); pushF64(ff.f64_fmax(x, y)); },
        c.MATH_F64_ABS => { const x = popF64(); pushF64(ff.f64_fabs(x)); },
        c.MATH_F64_FLOOR => { const x = popF64(); pushF64(ff.f64_floor(x)); },
        c.MATH_F64_CEIL => { const x = popF64(); pushF64(ff.f64_ceil(x)); },
        c.MATH_F64_TRUNC => { const x = popF64(); pushF64(ff.f64_trunc(x)); },
        c.MATH_F64_ROUND => { const x = popF64(); pushF64(ff.f64_round(x)); },
        f2.f2_32_sin => { const xv = pop(); push(@bitCast(fm2.f32_sin(@bitCast(xv)))); },
        f2.f2_32_cos => { const xv = pop(); push(@bitCast(fm2.f32_cos(@bitCast(xv)))); },
        f2.f2_32_tan => { const xv = pop(); push(@bitCast(fm2.f32_tan(@bitCast(xv)))); },
        f2.f2_32_asin => { const xv = pop(); push(@bitCast(fm2.f32_asin(@bitCast(xv)))); },
        f2.f2_32_acos => { const xv = pop(); push(@bitCast(fm2.f32_acos(@bitCast(xv)))); },
        f2.f2_32_exp => { const xv = pop(); push(@bitCast(fm2.f32_exp(@bitCast(xv)))); },
        f2.f2_32_exp2 => { const xv = pop(); push(@bitCast(fm2.f32_exp2(@bitCast(xv)))); },
        f2.f2_32_log => { const xv = pop(); push(@bitCast(fm2.f32_log(@bitCast(xv)))); },
        f2.f2_32_log2 => { const xv = pop(); push(@bitCast(fm2.f32_log2(@bitCast(xv)))); },
        f2.f2_32_sinh => { const xv = pop(); push(@bitCast(fm2.f32_sinh(@bitCast(xv)))); },
        f2.f2_32_cosh => { const xv = pop(); push(@bitCast(fm2.f32_cosh(@bitCast(xv)))); },
        f2.f2_32_tanh => { const xv = pop(); push(@bitCast(fm2.f32_tanh(@bitCast(xv)))); },
        f2.f2_32_cbrt => { const xv = pop(); push(@bitCast(fm2.f32_cbrt(@bitCast(xv)))); },
        f2.f2_32_atan2 => { const yv = pop(); const xv = pop(); push(@bitCast(fm2.f32_atan2(@bitCast(xv), @bitCast(yv)))); },
        f2.f2_32_pow => { const yv = pop(); const xv = pop(); push(@bitCast(fm2.f32_pow(@bitCast(xv), @bitCast(yv)))); },
        f2.f2_32_hypot => { const yv = pop(); const xv = pop(); push(@bitCast(fm2.f32_hypot(@bitCast(xv), @bitCast(yv)))); },
        f2.f2_32_fmod => { const yv = pop(); const xv = pop(); push(@bitCast(fm2.f32_fmod(@bitCast(xv), @bitCast(yv)))); },
        f2.f2_64_sin => { const x = popF64(); pushF64(fm2.f64_sin(x)); },
        f2.f2_64_cos => { const x = popF64(); pushF64(fm2.f64_cos(x)); },
        f2.f2_64_tan => { const x = popF64(); pushF64(fm2.f64_tan(x)); },
        f2.f2_64_asin => { const x = popF64(); pushF64(fm2.f64_asin(x)); },
        f2.f2_64_acos => { const x = popF64(); pushF64(fm2.f64_acos(x)); },
        f2.f2_64_exp => { const x = popF64(); pushF64(fm2.f64_exp(x)); },
        f2.f2_64_exp2 => { const x = popF64(); pushF64(fm2.f64_exp2(x)); },
        f2.f2_64_log => { const x = popF64(); pushF64(fm2.f64_log(x)); },
        f2.f2_64_log2 => { const x = popF64(); pushF64(fm2.f64_log2(x)); },
        f2.f2_64_sinh => { const x = popF64(); pushF64(fm2.f64_sinh(x)); },
        f2.f2_64_cosh => { const x = popF64(); pushF64(fm2.f64_cosh(x)); },
        f2.f2_64_tanh => { const x = popF64(); pushF64(fm2.f64_tanh(x)); },
        f2.f2_64_cbrt => { const x = popF64(); pushF64(fm2.f64_cbrt(x)); },
        f2.f2_64_atan2 => { const y = popF64(); const x = popF64(); pushF64(fm2.f64_atan2(x, y)); },
        f2.f2_64_pow => { const y = popF64(); const x = popF64(); pushF64(fm2.f64_pow(x, y)); },
        f2.f2_64_hypot => { const y = popF64(); const x = popF64(); pushF64(fm2.f64_hypot(x, y)); },
        f2.f2_64_fmod => { const y = popF64(); const x = popF64(); pushF64(fm2.f64_fmod(x, y)); },
        else => {
            if (sub >= c.DD_ADD and sub <= c.DD_MAX_SUB) {
                if (comptime cfg.DD_KERNELS) {
                    hDD(sub);
                } else @panic("MATH_EXT: dd kernels disabled (DD_KERNELS=false)");
            } else if (sub >= c.Q32_ADD and sub <= c.Q32_MAX_SUB) {
                hQ32(sub);
            } else if (sub >= c.CONV_Q32_FROM_I64 and sub <= c.CONV_MAX_SUB) {
                hConv(sub);
            } else @panic("MATH_EXT: unknown sub-opcode");
        },
    }
}
/// Control-flow handlers return the NEXT pc (the caller stores it).
/// cover.branch keys off st().pc, which still points at the CURRENT
/// instruction in both dispatch() and stepFast() contexts.
inline fn hJmp(next: u32, a: i32) u32 {
    return jumpRel(next, a);
}
inline fn hJz(next: u32, a: i32) u32 {
    const v = pop();
    cover.branch(st().pc, v == 0);
    return if (v == 0) jumpRel(next, a) else next;
}
inline fn hJnz(next: u32, a: i32) u32 {
    const v = pop();
    cover.branch(st().pc, v != 0);
    return if (v != 0) jumpRel(next, a) else next;
}

/// Execute ONE instruction with explicit operands. This is the interpreter's
/// opcode handler table, callable from outside the fetch/decode loop:
///
///   * The AOT bridge (lila_aot_bridge.zig) routes every machinery opcode
///     (spawn / for-loops / pools / signals / dist-near / ...) through here
///     after syncing the C-side LilaState mirror, so the AOT path can never
///     drift from the interpreter's semantics — it IS the interpreter.
///   * Differential tests drive both paths with the same operands and
///     compare the full State.
///
/// CONTRACT: st().pc must point at the instruction being executed BEFORE the
/// call — handlers read iExtra(st().pc) (spawn tf lists, dist-near fields),
/// cover.branch() sites, and jump-relative targets off it. Handlers that
/// jump set st().pc themselves and return early; all others fall through to
/// `st().pc = next` at the end.
pub fn dispatch(op: u16, a: i32, b: i32, cc: i32, next: u32) void {
    comptime @setEvalBranchQuota(30000); // the opcode switch grew past the 1000 default
    // v69: fused ops live ONLY in code_dec (stepFast owns them). One
    // cheap compare turns a would-be silent no-op (the legacy `else => {}`
    // arm) into a loud trap — the safe-mode panics the doctrine demands.
    if (op >= c.FUSE0 and op < c.OP_EXT_BASE) @panic("fused op reached dispatch (decoder bug)");
    switch (op) {
        c.OP_MESH_TILE => {
            const repeat = pop();
            const tile = pop();
            const verts = pop();
            aot_bridge.lila_mesh_tile(verts, tile, repeat);
        },
        c.OP_TEX_SET => {
            const h = pop();
            const w = pop();
            const off = pop();
            const src = pop();
            const tile = pop();
            aot_bridge.lila_tex_set(tile, src, off, w, h);
        },
        c.OP_STR_SET => {
            const len = pop();
            const off = pop();
            const src = pop();
            const id = pop();
            aot_bridge.lila_str_set(id, src, off, len);
        },
        c.OP_STR_APPEND => {
            const len = pop();
            const off = pop();
            const src = pop();
            const id = pop();
            aot_bridge.lila_str_append(id, src, off, len);
        },
        c.OP_STR_CLEAR => {
            const id = pop();
            aot_bridge.lila_str_clear(id);
        },
        c.OP_STR_INT => {
            const width = pop();
            const slot = pop();
            const value = pop();
            const id = pop();
            aot_bridge.lila_str_int(id, value, slot, width);
        },
        c.OP_AUDIO_RESET => {
            aot_bridge.lila_audio_reset();
        },
        c.OP_AUDIO_LOAD => {
            const rate = pop();
            const len = pop();
            const off = pop();
            const src = pop();
            const id = pop();
            aot_bridge.lila_audio_load(id, src, off, len, rate);
        },
        c.OP_AUDIO_PLAY => {
            const loop = pop();
            const pan = pop();
            const gain = pop();
            const sample = pop();
            push(aot_bridge.lila_audio_play(sample, gain, pan, loop));
        },
        c.OP_AUDIO_STOP => {
            const voice = pop();
            aot_bridge.lila_audio_stop(voice);
        },
        c.OP_AUDIO_GAIN => {
            const gain = pop();
            const voice = pop();
            aot_bridge.lila_audio_gain(voice, gain);
        },
        c.OP_AUDIO_MIX => {
            const frames = pop();
            aot_bridge.lila_audio_mix(frames);
        },
        c.OP_AUDIO_PLAY_AT => {
            const occlude = pop();
            const z = pop();
            const y = pop();
            const x = pop();
            const loop = pop();
            const pan = pop();
            const gain = pop();
            const sample = pop();
            push(aot_bridge.lila_audio_play_at(sample, gain, pan, loop, x, y, z, occlude));
        },
        c.OP_AUDIO_LISTENER => {
            const rz = pop();
            const ry = pop();
            const rx = pop();
            const fz = pop();
            const fy = pop();
            const fx = pop();
            const pz = pop();
            const py = pop();
            const px = pop();
            aot_bridge.lila_audio_listener(px, py, pz, fx, fy, fz, rx, ry, rz);
        },
        c.OP_LIGHT_RADIUS => {
            const raw = pop();
            aot_bridge.lila_light_radius(raw);
        },
        c.OP_SHADOW_PCSS => {
            const on = pop();
            aot_bridge.lila_shadow_pcss(on);
        },
        c.OP_SHADOW_CASTERS => {
            const on = pop();
            aot_bridge.lila_shadow_casters(on);
        },
        // ---------------- Slice 2: liblila_sim deterministic bridge ----------------
        c.OP_SIM_SEED => {
            const s = pop();
            push(sim_shim.seed(s));
        },
        c.OP_SIM_RANDOM => {
            const r = sim_shim.randomF32();
            push(@bitCast(r));
        },
        c.OP_SIM_RNG_U32 => push(sim_shim.rngU32()),
        c.OP_SIM_CLOCK => {
            const sel: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const r = sim_shim.clock(sel);
            push(@bitCast(r));
        },
        c.OP_SIM_MATH => {
            const sel: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const bb = if (sel == 2 or sel == 4) pop() else 0;
            const aa = pop();
            push(sim_shim.math(sel, aa, bb));
        },
        c.OP_SIM_GRID => {
            const pos_id: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const out_id: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const kind: u32 = @as(u32, @bitCast(cc)) & 0xFF;
            var args = [5]i32{ 0, 0, 0, 0, 0 };
            if (kind == 0) {
                args[3] = pop();
                args[2] = pop();
                args[1] = pop();
                args[0] = pop();
            } else {
                args[4] = pop();
                args[3] = pop();
                args[2] = pop();
                args[1] = pop();
                args[0] = pop();
            }
            push(sim_shim.grid(pos_id, out_id, kind, args, if (kind == 0) 4 else 5));
        },
        c.OP_LUA_OP => {
            if (comptime c.LUA) {
                const lua_rt = @import("lua_rt.zig");
                const sel: u8 = @truncate(@as(u32, @bitCast(a)) & 0xFF);
                const imm_b: u32 = @as(u32, @bitCast(b)) & 0xFF;
                const imm_c: u32 = @as(u32, @bitCast(cc)) & 0xFF;
                switch (sel) {
                    0 => {
                        const n: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.arenaAlloc(n)));
                    },
                    1 => {
                        const h: u32 = @bitCast(pop());
                        lua_rt.arenaFree(h);
                    },
                    2 => {
                        const v = pop();
                        const k = pop();
                        const h: u32 = @bitCast(pop());
                        lua_rt.tableSet(h, imm_b != 0, @bitCast(k), @bitCast(v));
                    },
                    3 => {
                        const k = pop();
                        const h: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.tableGet(h, imm_b != 0, @bitCast(k))));
                    },
                    4 => {
                        const h: u32 = @bitCast(pop());
                        push(@bitCast(@as(f32, @floatFromInt(lua_rt.tableLen(h)))));
                    },
                    5 => {
                        const h: u32 = @bitCast(pop());
                        push(@bitCast(@as(f32, @floatFromInt(lua_rt.tableCount(h)))));
                    },
                    6 => {
                        const idx: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.tableKeyAt(h, idx)));
                    },
                    7 => {
                        const idx: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.tableValAt(h, idx)));
                    },
                    8 => {
                        const v: u32 = @bitCast(pop());
                        lua_rt.printNum(v);
                    },
                    9 => {
                        const v = pop();
                        lua_rt.printBool(v);
                    },
                    10 => {
                        const ti: u32 = @bitCast(pop());
                        lua_rt.printStr(ti);
                    },
                    11 => lua_rt.printNl(),
                    12 => {
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.floorBits(x)));
                    },
                    13 => {
                        const y: u32 = @bitCast(pop());
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.floorDiv(x, y)));
                    },
                    14 => {
                        const y: u32 = @bitCast(pop());
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.floorMod(x, y)));
                    },
                    15 => {
                        const y: u32 = @bitCast(pop());
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.powBits(x, y)));
                    },
                    16 => {
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.sqrtBits(x)));
                    },
                    17 => {
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.sinBits(x)));
                    },
                    18 => {
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.cosBits(x)));
                    },
                    19 => {
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.absBits(x)));
                    },
                    20 => {
                        const y: u32 = @bitCast(pop());
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.minBits(x, y)));
                    },
                    21 => {
                        const y: u32 = @bitCast(pop());
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.maxBits(x, y)));
                    },
                    22 => {
                        const x: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.ceilBits(x)));
                    },
                    23 => {
                        const tag: u32 = @bitCast(pop());
                        const v = pop();
                        const k = pop();
                        const h: u32 = @bitCast(pop());
                        lua_rt.tableSetTag(h, imm_b != 0, @bitCast(k), tag, @bitCast(v));
                    },
                    24 => {
                        const k = pop();
                        const h: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.tableGetPay(h, imm_b != 0, @bitCast(k))));
                    },
                    25 => {
                        const k = pop();
                        const h: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.tableGetTag(h, imm_b != 0, @bitCast(k))));
                    },
                    26 => {
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        lua_rt.printValue(tag, pay);
                    },
                    27 => {
                        const x = pop();
                        push(x);
                    },
                    28 => {
                        const pay = pop();
                        const tag: u32 = @bitCast(pop());
                        push(if (tag == 1) pay else 0);
                    },
                    29 => {
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        push(@intCast(lua_rt.truthy(tag, pay)));
                    },
                    30 => {
                        const tag: u32 = @bitCast(pop());
                        if (tag != 3) {
                            lua_rt.setError(if (tag == 0) 1 else 2, 0, 0, imm_b, imm_c, 1);
                            st().halted = true;
                        }
                    },
                    31 => {
                        const tag: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.typeIndex(tag)));
                    },
                    32 => {
                        const bpay: u32 = @bitCast(pop());
                        const btag: u32 = @bitCast(pop());
                        const apay: u32 = @bitCast(pop());
                        const atag: u32 = @bitCast(pop());
                        push(lua_rt.strIndexCmp(atag, apay, btag, bpay));
                    },
                    33 => {
                        const pay: u32 = @bitCast(pop());
                        _ = pop();
                        push(@bitCast(@as(f32, @floatFromInt(lua_rt.strLen(pay)))));
                    },
                    34 => {
                        const bpay: u32 = @bitCast(pop());
                        const btag: u32 = @bitCast(pop());
                        const apay: u32 = @bitCast(pop());
                        const atag: u32 = @bitCast(pop());
                        push(@intCast(lua_rt.valEq(atag, apay, btag, bpay)));
                    },
                    35 => {
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        const n: u32 = if (tag == 4) lua_rt.strLen(pay) else if (tag == 3) lua_rt.tableLen(pay) else 0;
                        push(@bitCast(@as(f32, @floatFromInt(n))));
                    },
                    36 => {},
                    37 => {
                        const nargs: u32 = @bitCast(pop());
                        var cells: [32]i32 = [_]i32{0} ** 32;
                        var j: u32 = nargs;
                        while (j > 0) : (j -= 1) { cells[j - 1] = pop(); }
                        const want: u32 = @bitCast(pop());
                        const mode: u32 = @bitCast(pop());
                        const fi: u32 = @bitCast(pop());
                        const ok = luaPcallOp(fi, cells[0..@min(nargs, 32)], mode, want);
                        push(@intCast(@intFromBool(ok)));
                    },
                    38 => {
                        const nargs: u32 = @bitCast(pop());
                        var cells: [32]i32 = [_]i32{0} ** 32;
                        var j: u32 = nargs;
                        while (j > 0) : (j -= 1) { cells[j - 1] = pop(); }
                        const want: u32 = @bitCast(pop());
                        const hmode: u32 = @bitCast(pop());
                        const hfn: u32 = @bitCast(pop());
                        const tmode: u32 = @bitCast(pop());
                        const tfn: u32 = @bitCast(pop());
                        const ok = luaXpcallOp(tfn, tmode, hfn, hmode, want, cells[0..@min(nargs, 32)]);
                        push(@intCast(@intFromBool(ok)));
                    },
                    39 => {
                        const level: i32 = pop();
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        lua_rt.setError(0, tag, pay, imm_b, imm_c, level);
                        st().halted = true;
                    },
                    40 => lua_rt.resReset(),
                    41 => {
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        lua_rt.resPush(tag, pay);
                    },
                    42 => {
                        const idx: u32 = @bitCast(pop());
                        push(@bitCast(lua_rt.resGetPay(idx)));
                    },
                    43 => {
                        const idx: u32 = @bitCast(pop());
                        push(@intCast(lua_rt.resGetTag(idx)));
                    },
                    44 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        if (tag != 3) {
                            lua_rt.setError(if (tag == 0) 1 else 2, 0, 0, line, col, 1);
                            st().halted = true;
                        }
                    },
                    45 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const level: i32 = pop();
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        lua_rt.setError(0, tag, pay, line, col, level);
                        st().halted = true;
                    },
                    46 => {
                        _ = pop();
                        _ = pop();
                        lua_rt.setError(3, 0, 0, imm_b, imm_c, 1);
                        st().halted = true;
                    },
                    47 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        _ = pop();
                        _ = pop();
                        lua_rt.setError(3, 0, 0, line, col, 1);
                        st().halted = true;
                    },
                    48 => {
                        const arr = pop();
                        lua_rt.mtSetRegs(arr);
                    },
                    49 => {
                        const nidx: u32 = @bitCast(pop());
                        const idx: u32 = @bitCast(pop());
                        lua_rt.mtSetKeys(idx, nidx);
                    },
                    50 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const mp: u32 = @bitCast(pop());
                        const mtg: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        luaMtSetMeta(tt, tp, mtg, mp, line, col);
                    },
                    51 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        const r = luaMtGetMeta(tt, tp, line, col);
                        push(@intCast(r.tag));
                    },
                    52 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        const r = luaMtGetMeta(tt, tp, line, col);
                        push(@bitCast(r.pay));
                    },
                    53 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        const r = luaMtRawGet(tt, tp, true, key, line, col);
                        push(@intCast(r.tag));
                    },
                    54 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        const r = luaMtRawGet(tt, tp, true, key, line, col);
                        push(@bitCast(r.pay));
                    },
                    55 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        const r = luaMtRawGet(tt, tp, false, key, line, col);
                        push(@intCast(r.tag));
                    },
                    56 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        const r = luaMtRawGet(tt, tp, false, key, line, col);
                        push(@bitCast(r.pay));
                    },
                    57 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const vp: u32 = @bitCast(pop());
                        const vt: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        luaMtRawSet(tt, tp, true, key, vt, vp, line, col);
                    },
                    58 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const vp: u32 = @bitCast(pop());
                        const vt: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const tp: u32 = @bitCast(pop());
                        const tt: u32 = @bitCast(pop());
                        luaMtRawSet(tt, tp, false, key, vt, vp, line, col);
                    },
                    59 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        const r = luaMtGet(h, true, key, line, col);
                        push(@bitCast(r.pay));
                    },
                    60 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        const r = luaMtGet(h, true, key, line, col);
                        push(@intCast(r.tag));
                    },
                    61 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        const r = luaMtGet(h, false, key, line, col);
                        push(@bitCast(r.pay));
                    },
                    62 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        const r = luaMtGet(h, false, key, line, col);
                        push(@intCast(r.tag));
                    },
                    63 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const vp: u32 = @bitCast(pop());
                        const vt: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        luaMtSet(h, true, key, vt, vp, line, col);
                    },
                    64 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const vp: u32 = @bitCast(pop());
                        const vt: u32 = @bitCast(pop());
                        const key: u32 = @bitCast(pop());
                        const h: u32 = @bitCast(pop());
                        luaMtSet(h, false, key, vt, vp, line, col);
                    },
                    65 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        if (tag != 3) {
                            lua_rt.setError(6, 0, 0, line, col, 1);
                            st().halted = true;
                        }
                    },
                    66 => {
                        const tf: u32 = @bitCast(pop());
                        const arr: u32 = @bitCast(pop());
                        lua_rt.coroSetRegs(@bitCast(arr), @bitCast(tf));
                    },
                    67 => {
                        const dead: u32 = @bitCast(pop());
                        const normal: u32 = @bitCast(pop());
                        const running: u32 = @bitCast(pop());
                        const susp: u32 = @bitCast(pop());
                        lua_rt.coroSetKeys(susp, running, normal, dead);
                    },
                    68 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const rmode: u32 = @bitCast(pop());
                        const rcount: u32 = @bitCast(pop());
                        const np: u32 = @bitCast(pop());
                        const fs: u32 = @bitCast(pop());
                        const fi: u32 = @bitCast(pop());
                        const h = lua_rt.coroAlloc(fi, fs, np, rcount, rmode, line, col);
                        if (lua_rt.errorActive()) {
                            st().halted = true;
                            push(@bitCast(@as(f32, 0)));
                        } else push(@bitCast(@as(f32, @floatFromInt(h))));
                    },
                    69, 77, 78 => {
                        const nargs: u32 = @bitCast(pop());
                        var cells: [32]i32 = [_]i32{0} ** 32;
                        var j: u32 = @min(nargs, 16);
                        while (j > 0) : (j -= 1) {
                            cells[(j - 1) * 2 + 1] = pop();
                            cells[(j - 1) * 2] = pop();
                        }
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        const mode: u8 = if (sel == 77) 1 else if (sel == 78) 2 else 0;
                        luaCoroResumeSelector(tag, pay, cells[0..@min(nargs * 2, 32)], nargs, line, col, mode);
                    },
                    70 => {
                        const nargs: u32 = @bitCast(pop());
                        var cells: [32]i32 = [_]i32{0} ** 32;
                        var j: u32 = @min(nargs, 16);
                        while (j > 0) : (j -= 1) {
                            cells[(j - 1) * 2 + 1] = pop();
                            cells[(j - 1) * 2] = pop();
                        }
                        const site: u32 = @bitCast(pop());
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        luaCoroYieldOp(cells[0..@min(nargs * 2, 32)], nargs, line, col, site);
                    },
                    71 => {
                        const idx: u32 = @bitCast(pop());
                        if (lua_rt.coroActiveSlot()) |slot| {
                            if (idx < lua_rt.coro_arg_len[slot]) push(@bitCast(lua_rt.coro_arg_pay[slot][idx])) else push(0);
                        } else push(0);
                    },
                    72 => {
                        const idx: u32 = @bitCast(pop());
                        if (lua_rt.coroActiveSlot()) |slot| {
                            if (idx < lua_rt.coro_arg_len[slot]) push(@intCast(lua_rt.coro_arg_tag[slot][idx])) else push(0);
                        } else push(0);
                    },
                    73 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        if (lua_rt.coroLookup(tag, pay)) |slot| {
                            const stv = lua_rt.coro_state[slot];
                            const idx: u32 = switch (stv) {
                                lua_rt.CORO_SUSPENDED => lua_rt.coro_status_idx[0],
                                lua_rt.CORO_RUNNING => lua_rt.coro_status_idx[1],
                                lua_rt.CORO_NORMAL => lua_rt.coro_status_idx[2],
                                else => lua_rt.coro_status_idx[3],
                            };
                            push(@bitCast(idx));
                        } else {
                            lua_rt.setError(9, 0, 0, line, col, 1);
                            st().halted = true;
                            push(0);
                        }
                    },
                    74 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        if (lua_rt.coroLookup(tag, pay)) |_| {
                            push(4);
                        } else {
                            lua_rt.setError(9, 0, 0, line, col, 1);
                            st().halted = true;
                            push(0);
                        }
                    },
                    75 => {
                        const yieldable = lua_rt.coroActiveSlot() != null and lua_rt.coroActivePcallDepth() == 0;
                        push(@intFromBool(yieldable));
                    },
                    76 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        if (lua_rt.coroLookup(tag, pay)) |slot| {
                            const stv = lua_rt.coro_state[slot];
                            if (stv == lua_rt.CORO_DEAD) {
                                push(1);
                            } else if (stv == lua_rt.CORO_SUSPENDED) {
                                lua_rt.coroZeroRegion(lua_rt.coro_base[slot], lua_rt.coro_frame_size[slot]);
                                lua_rt.coroWriteFp(lua_rt.coro_base[slot]);
                                lua_rt.coro_state[slot] = lua_rt.CORO_DEAD;
                                push(1);
                            } else {
                                lua_rt.setError(9, 0, 0, line, col, 1);
                                st().halted = true;
                                push(0);
                            }
                        } else {
                            lua_rt.setError(9, 0, 0, line, col, 1);
                            st().halted = true;
                            push(0);
                        }
                    },
                    79 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const bp: u32 = @bitCast(pop());
                        const bt: u32 = @bitCast(pop());
                        const ap: u32 = @bitCast(pop());
                        const at: u32 = @bitCast(pop());
                        const r = lua_rt.strConcat(at, ap, bt, bp, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    80 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const src: u32 = @bitCast(pop());
                        const r = lua_rt.strUpper(src, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    81 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const src: u32 = @bitCast(pop());
                        const r = lua_rt.strLower(src, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    82 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const src: u32 = @bitCast(pop());
                        const r = lua_rt.strReverse(src, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    83 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const cnt: u32 = @bitCast(pop());
                        const src: u32 = @bitCast(pop());
                        const r = lua_rt.strRep(src, cnt, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    84 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const has_j: u32 = @bitCast(pop());
                        const j: u32 = @bitCast(pop());
                        const i: u32 = @bitCast(pop());
                        const src: u32 = @bitCast(pop());
                        const r = lua_rt.strSub(src, i, j, has_j, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    85 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const has_i: u32 = @bitCast(pop());
                        const idx: u32 = @bitCast(pop());
                        const src: u32 = @bitCast(pop());
                        const r = lua_rt.strByteAt(src, idx, has_i, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    86 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const cnt: u32 = @bitCast(pop());
                        const v3: u32 = @bitCast(pop());
                        const v2: u32 = @bitCast(pop());
                        const v1: u32 = @bitCast(pop());
                        const v0: u32 = @bitCast(pop());
                        const r = lua_rt.strChar4(v0, v1, v2, v3, cnt, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    87 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const p2: u32 = @bitCast(pop());
                        const t2: u32 = @bitCast(pop());
                        const p1: u32 = @bitCast(pop());
                        const t1: u32 = @bitCast(pop());
                        const p0: u32 = @bitCast(pop());
                        const t0: u32 = @bitCast(pop());
                        const fmt: u32 = @bitCast(pop());
                        const r = lua_rt.strFormat3(fmt, t0, p0, t1, p1, t2, p2, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    88 => {
                        const col: u32 = @bitCast(pop());
                        const line: u32 = @bitCast(pop());
                        const pay: u32 = @bitCast(pop());
                        const tag: u32 = @bitCast(pop());
                        const r = lua_rt.strTostring(tag, pay, line, col);
                        if (lua_rt.errorActive()) st().halted = true;
                        push(@bitCast(r));
                    },
                    else => {},
                }
            }
        },
        c.OP_DOM_OP => {
            const sel: u8 = @truncate(@as(u32, @bitCast(a)) & 0xFF);
            const sid: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const extra: u8 = @truncate(@as(u32, @bitCast(cc)) & 0xFF);
            const n = dom_webgl.argCount(sel);
            var dargs: [6]i32 = .{ 0, 0, 0, 0, 0, 0 };
            var di: usize = 0;
            while (di < n) : (di += 1) {
                dargs[n - 1 - di] = pop();
            }
            const dres = dom_webgl.exec(sel, sid, extra, dargs[0..n]);
            if (dom_webgl.returnsValue(sel)) push(dres);
        },
        c.OP_PUSH_S8 => hPushS8(a),
        c.OP_PUSH_POOL => hPushPool(a),
        c.OP_PUSH64 => hPush64(a),
        c.OP_LD_LOCAL => hLdLocal(a),
        c.OP_ST_LOCAL => hStLocal(a),
        c.OP_LD_GLBL => hLdGlbl(a),
        c.OP_ST_GLBL => hStGlbl(a),
        c.OP_LD_ENT => hLdEnt(a, b),
        c.OP_ST_ENT => hStEnt(a, b),
        c.OP_ADD_F, c.OP_ADD_I => hAdd(),
        c.OP_SUB_F, c.OP_SUB_I => hSub(),
        c.OP_MUL_F => hMulF(),
        c.OP_MUL_I => hMulI(),
        c.OP_DIV_F => {
            const y = pop(); const x = pop();
            push(c.divF(x, y));
        },
        c.OP_DIV_I => {
            const y = pop(); const x = pop();
            // v23.2: INT_MIN / -1 overflowed @divTrunc's safety check
            // (ReleaseSafe panic — the soft-land contract says crafted OR
            // GAME-DRIVEN values never trap). Wrap convention: the quotient
            // stays INT_MIN, matching x86 idiv's two's-complement result.
            if (y == 0) {
                push(0);
            } else if (y == -1 and x == std.math.minInt(i32)) {
                push(x);
            } else {
                push(@divTrunc(x, y));
            }
        },
        c.OP_MOD_I => hModI(),
        c.OP_AND_I => { const y = pop(); const x = pop(); push(x & y); },
        c.OP_OR_I => { const y = pop(); const x = pop(); push(x | y); },
        c.OP_XOR_I => { const y = pop(); const x = pop(); push(x ^ y); },
        c.OP_SHL => {
            const y = pop(); const x = pop();
            const sh: u5 = @intCast(@as(u32, @bitCast(y)) & 31);
            push(x << sh);
        },
        c.OP_SHR => {
            const y = pop(); const x = pop();
            const sh: u5 = @intCast(@as(u32, @bitCast(y)) & 31);
            push(x >> sh);
        },
        c.OP_AND_B => { const y = pop(); const x = pop(); push(@intFromBool((x != 0) and (y != 0))); },
        c.OP_OR_B => { const y = pop(); const x = pop(); push(@intFromBool((x != 0) or (y != 0))); },
        c.OP_NOT_B => { const x = pop(); push(@intFromBool(x == 0)); },
        c.OP_NEG => { const x = pop(); push(-%x); },
        c.OP_EQ_F, c.OP_EQ_I => hCmp(.eq),
        c.OP_NE_F, c.OP_NE_I => hCmp(.ne),
        c.OP_LT_F, c.OP_LT_I => hCmp(.lt),
        c.OP_GT_F, c.OP_GT_I => hCmp(.gt),
        c.OP_LE_F, c.OP_LE_I => hCmp(.le),
        c.OP_GE_F, c.OP_GE_I => hCmp(.ge),
        c.OP_SIN => { const x = pop(); push(c.sinA(x)); },
        c.OP_COS => { const x = pop(); push(c.cosA(x)); },
        c.OP_RAND_MAX => hRandMax(),
        // v24 plane split: word i of the asset plane. Pure, bounds-checked
        // (a runaway index can never read adjacent memory), past-extent
        // reads soft-land to 0 — deterministic everywhere.
        c.OP_AREAD => {
            const i = pop();
            push(@bitCast(asset.word(@bitCast(i))));
        },
        c.OP_ANIM => {
            const t = pop();
            const curve: u32 = @as(u32, @bitCast(a)) & 0xFFFF;
            const av = evalAnim(curve, t);
            if (curve < 32) {
                c.anim_probe_v[curve] = av;
                c.anim_probe_t[curve] = t;
                c.anim_probe_seen[curve] = true;
            }
            push(av);
        },
        c.OP_KEY => {
            const input = c.rd32(c.ADDR_INPUT);
            const k: u5 = @intCast(@as(u32, @bitCast(a)) & 31);
            push(@intFromBool((input >> k) & 1 != 0));
        },
        c.OP_JMP => { st().pc = hJmp(next, a); return; },
        c.OP_JZ => { st().pc = hJz(next, a); return; },
        c.OP_JNZ => { st().pc = hJnz(next, a); return; },
        c.OP_FOR_BGN => {
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const slot: u32 = @as(u32, @bitCast(b)) & 0xFF;
            if (st().itr >= MAX_ITERS) {
                cover.branch(st().pc, false);
                st().pc = jumpRel(next, cc);
                return;
            }
            const idx = ent.nextLive(t, 0);
            if (idx == NO_IDX) {
                cover.branch(st().pc, false);
                st().pc = jumpRel(next, cc);
                return;
            }
            cover.branch(st().pc, true);
            st().iters[st().itr] = .{ .typ = t, .next_bit = idx + 1, .slot = slot };
            st().itr += 1;
            const fr = &st().frames[st().fp - 1];
            if (slot < MAX_LOCALS) fr.locals[slot] = i32ToCell(@bitCast((@as(u32, ent.genOf(t, idx)) << 20) | idx));
        },
        c.OP_FOR_ADV => {
            if (st().itr == 0) { cover.branch(st().pc, false); st().pc = jumpRel(next, a); return; }
            const it = &st().iters[st().itr - 1];
            const idx = ent.nextLive(it.typ, it.next_bit);
            if (idx == NO_IDX) {
                st().itr -= 1; // loop done: fall through (exit)
            } else {
                cover.branch(st().pc, true);
                it.next_bit = idx + 1;
                // find the FOR_BGN's slot operand: stored in the b of the loop head.
                // We re-derive: the local slot was set by FOR_BGN; keep a parallel
                // slot record in the iterator.
                const fr = &st().frames[st().fp - 1];
                if (it.slot < MAX_LOCALS) {
                    fr.locals[it.slot] = i32ToCell(@bitCast((@as(u32, ent.genOf(it.typ, idx)) << 20) | idx));
                }
                st().pc = jumpRel(next, a);
                return;
            }
        },
        c.OP_SPAWN => {
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            // v92 6.5: b is the TRUE cell count again. A `parent:` init is
            // a synthetic first cell described by the pseudo-tf 0x3FFF in
            // the tf list — the loader walks that list by b, so no flag bit
            // may ever hide cells from it (6.4's bug: b|0x80 desynced every
            // instruction after the first parented spawn).
            const n: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const PARENT_TF: u16 = 0x3FFF;
            const handle = ent.spawn(t);
            var parent_handle: u32 = 0xFFFFFFFF;
            var saw_parent = false;
            if (handle != NO_IDX) {
                ent.applyDefaults(t, handle);
                // extra tf list at extra.base + extra_off*2
                const ex: u32 = c.iExtra(st().pc) * 2;
                // v23.1: the stack payload is per-CELL (b = total cells —
                // a 64-bit field consumes TWO, lo then hi) while the tf
                // list is per-FIELD. The walk consumes 1 or 2 cells per
                // field by schema width; legacy carts (one cell per field)
                // encode and behave identically.
                var cells: u32 = 0;
                var k: u32 = 0;
                // v14: a crafted arg count could read below the stack base
                // (u32 wrap -> OOB panic) — reads index from a SATURATING
                // base instead (in-bounds garbage for crafted counts, the
                // same soft-land philosophy).
                const base: u32 = st().sp -| n;
                while (cells < n) : (k += 1) {
                    const tf = c.extraU16(ex + k * 2);
                    if (tf == PARENT_TF) {
                        parent_handle = @bitCast(cellI32(st().stack[base + cells]));
                        saw_parent = true;
                        cells += 1;
                        continue;
                    }
                    // v92 6.11 UI directives: one cell each, no field store.
                    // Slice 2b extends the pseudo-tf band down to 0x3FE3.
                    if (tf >= 0x3FE3 and tf <= 0x3FFE) {
                        const slot: u32 = handle & 511;
                        const at = t * c.MAX_ENT + slot;
                        const v = cellI32(st().stack[base + cells]);
                        if (tf == 0x3FF8) { c.ui_kind[at] = 4; }
                        if (tf == 0x3FFE) { c.ui_kind[at] = 1; c.ui_gap[at] = v; }
                        if (tf == 0x3FFD) { c.ui_kind[at] = 2; c.ui_gap[at] = v; }
                        if (tf == 0x3FFC) { c.ui_kind[at] = 3; c.ui_anchor[at] = @intCast(@as(u32, @bitCast(v)) & 0xFF); }
                        if (tf == 0x3FFB) { c.ui_margin[at] = v; }
                        if (tf == 0x3FFA) { c.ui_w[at] = v; }
                        if (tf == 0x3FF9) { c.ui_h[at] = v; }
                        if (tf == 0x3FF8) { c.ui_bar[at] = v; }
                        if (tf == 0x3FF7) { c.ui_label[at] = v + 1; } // +1: 0 means no label
                        if (tf == 0x3FE8) { c.ui_label[at] = -(v + 1); } // negative: string-buffer id
                        if (tf == 0x3FE7) { if (v != 0) c.ui_label_flags[at] |= 1 else c.ui_label_flags[at] &= ~@as(u8, 1); }
                        if (tf == 0x3FE6) { c.ui_label_scale[at] = v; } // Q24.8; 0 means 1.0
                        if (tf == 0x3FE5) { if (v != 0) c.ui_label_flags[at] |= 2 else c.ui_label_flags[at] &= ~@as(u8, 2); }
                        if (tf == 0x3FE4) { c.ui_control[at] = @intCast(@as(u32, @bitCast(v)) & 0xFF); }
                        if (tf == 0x3FE3) { c.ui_ctl_id[at] = v; }
                        if (tf == 0x3FF6) { c.ui_solid[at] = if (v != 0) 1 else 0; }
                        if (tf == 0x3FF5) { c.ui_slide[at] = if (v != 0) 1 else 0; }
                        if (tf == 0x3FF4) { c.ui_slope[at] = v; }
                        if (tf == 0x3FF3) { c.ui_slope_limit[at] = v; }
                        if (tf >= 0x3FEE and tf <= 0x3FF2) { c.ui_ray[at][0x3FF2 - tf] = v; }
                        if (tf == 0x3FED) { c.ui_area_w[at] = v; }
                        if (tf == 0x3FEC) { c.ui_area_h[at] = v; }
                        if (tf == 0x3FEB) { c.ui_on_enter[at] = v; }
                        if (tf == 0x3FEA) { c.ui_on_leave[at] = v; }
                        if (tf == 0x3FE9) { c.ui_gravity[at] = v; }
                        cells += 1;
                        continue;
                    }
                    // v23.7 (wire v9): a vec4fixed field consumes FOUR cells
                    // (x, y, z, w) — dispatched by schema vt before the
                    // 64-bit width test (tag-7 records carry width 32).
                    if (tf < c.n_tfs and c.tfVt(tf) == 7) {
                        var lanes: [4]i32 = undefined;
                        lanes[0] = if (cells + 0 < n) cellI32(st().stack[base + cells]) else 0;
                        lanes[1] = if (cells + 1 < n) cellI32(st().stack[base + cells + 1]) else 0;
                        lanes[2] = if (cells + 2 < n) cellI32(st().stack[base + cells + 2]) else 0;
                        lanes[3] = if (cells + 3 < n) cellI32(st().stack[base + cells + 3]) else 0;
                        ent.fieldStore128(tf, handle, &lanes);
                        cells += 4;
                    } else if (tf < c.n_tfs and (c.tfBits(tf) & 0x7F) > 32) {
                        // F4 ABI v3: a 64-bit field is ONE wide stack cell.
                        const raw: u64 = if (cells < n) st().stack[base + cells] else 0;
                        ent.fieldStore64(tf, handle, raw);
                        cells += 1;
                    } else {
                        const v: i32 = cellI32(st().stack[base + cells]);
                        ent.fieldStore(tf, handle, v);
                        cells += 1;
                    }
                }
                st().sp -|= n;
            } else {
                st().sp -|= n;
            }
            // v92 6.5: write the child's ParentIdx (0 = root). A dead or
            // denied parent handle leaves the child a root.
            if (handle != NO_IDX) {
                var pv: u16 = layout.ParentIdx.ROOT;
                if (saw_parent) {
                    const pslot: u32 = parent_handle & 0xFFFFF;
                    const live = parent_handle != 0xFFFFFFFF and pslot < 512 and
                        ent.genOf(t, pslot) == @as(u16, @truncate(parent_handle >> 20));
                    if (live) {
                        pv = layout.ParentIdx.pack(t, pslot);
                    } else {
                        c.dead_parent_total +%= 1;
                    }
                }
                const off = layout.current.parent_ids.base + (t * 512 + (handle & 511)) * 2;
                c.mem[off] = @intCast(pv & 0xFF);
                c.mem[off + 1] = @intCast(pv >> 8);
            }
            // v92 6.2f: OP_SPAWN leaves its handle on the stack (or -1 when
            // the spawn was denied). The statement form does NOT drop it yet
            // (the DROP insertion is a separate, open engine issue — see
            // WORKLOG 6.2e); a frame boundary resets sp, so the stale cell
            // cannot accumulate across frames.
            push(if (handle != NO_IDX) @bitCast(handle) else -1);
        },
        c.OP_KILL => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const t: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            ent.kill(t, h & 0xFFFFF);
        },
        // ---------------- v20: f32 (software IEEE binary32) ----------------
        // Values are raw bit patterns on the stack; softfloat.zig does the
        // correctly-rounded integer math. NaN is canonical (0x7FC00000),
        // comparisons follow IEEE unordered semantics.
        c.OP_F32_ADD => hF32Add(),
        c.OP_F32_SUB => hF32Sub(),
        c.OP_F32_MUL => hF32Mul(),
        c.OP_F32_DIV => { const yv = pop(); const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.div(@bitCast(xv), @bitCast(yv)))))); },
        // v93 slice 6: pops z, y, x -> fl(x*y + z), ONE rounding step.
        c.OP_FMA_F32 => { const zv = pop(); const yv = pop(); const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fma(@bitCast(xv), @bitCast(yv), @bitCast(zv)))))); },
        c.OP_F32_SQRT => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.sqrt(@bitCast(xv)))))); },
        c.OP_F32_EQ => { const yv = pop(); const xv = pop(); push(if (ff.eq(@bitCast(xv), @bitCast(yv))) 1 else 0); },
        c.OP_F32_NE => { const yv = pop(); const xv = pop(); push(if (ff.eq(@bitCast(xv), @bitCast(yv))) 0 else 1); },
        c.OP_F32_LT => { const yv = pop(); const xv = pop(); push(if (ff.lt(@bitCast(xv), @bitCast(yv))) 1 else 0); },
        c.OP_F32_GT => { const yv = pop(); const xv = pop(); push(if (ff.lt(@bitCast(yv), @bitCast(xv))) 1 else 0); },
        c.OP_F32_LE => { const yv = pop(); const xv = pop(); push(if (ff.le(@bitCast(xv), @bitCast(yv))) 1 else 0); },
        c.OP_F32_GE => { const yv = pop(); const xv = pop(); push(if (ff.le(@bitCast(yv), @bitCast(xv))) 1 else 0); },
        c.OP_I2F32 => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fromI32(xv))))); },
        c.OP_F322I => { const xv = pop(); push(ff.toI32(@bitCast(xv))); },
        c.OP_FIX2F32 => { const xv = pop(); push(@bitCast(c.canonF32(@bitCast(ff.fromFix(xv))))); },
        c.OP_F322FIX => { const xv = pop(); push(ff.toFix(@bitCast(xv))); },

        // ---------------- v23.1: f64 (two-cell convention, low first) --------
        // Every operand pops (hi, lo); every result pushes (lo, hi). The
        // binary64 softfloat core is correctly rounded (RNE, subnormals
        // exact, canonical NaN), so these ops are bit-identical to hardware
        // IEEE on every conformant target.
        c.OP_F64_ADD => hF64Add(),
        c.OP_F64_SUB => hF64Sub(),
        c.OP_F64_MUL => hF64Mul(),
        c.OP_F64_DIV => {
            const vb: ff.F64 = popWide(); const va: ff.F64 = popWide();
            push64(ff.f64_div(va, vb));
        },
        c.OP_F64_SQRT => {
            const va: ff.F64 = popWide();
            push64(ff.f64_sqrt(va));
        },
        c.OP_F64_SIN => {
            const va: ff.F64 = popWide();
            push64(fm2.f64_sin(va));
        },
        c.OP_F64_COS => {
            const va: ff.F64 = popWide();
            push64(fm2.f64_cos(va));
        },
        // F1: extended math family (0xFE11) — secondary switch on `a`.
        c.OP_MATH_EXT => hMathExt(a),
        c.OP_F64_EQ => push(if (f64cmp(ff.f64_eq)) 1 else 0),
        c.OP_F64_NE => push(if (f64cmp(ff.f64_ne)) 1 else 0),
        c.OP_F64_LT => push(if (f64cmp(ff.f64_lt)) 1 else 0),
        c.OP_F64_GT => push(if (f64cmp(ff.f64_gt)) 1 else 0),
        c.OP_F64_LE => push(if (f64cmp(ff.f64_le)) 1 else 0),
        c.OP_F64_GE => push(if (f64cmp(ff.f64_ge)) 1 else 0),
        c.OP_I2F64 => { const xv = pop(); push64(ff.i2f64(xv)); },
        c.OP_F642I => { push(ff.f642i(popWide())); },
        c.OP_FIX2F64 => { const xv = pop(); push64(ff.fix2f64(xv)); },
        c.OP_F642FIX => { push(ff.f642fix(popWide())); },
        c.OP_F322F64 => { const xv: u32 = @bitCast(pop()); push64(ff.f322f64(xv)); },
        c.OP_F642F32 => { push(@bitCast(ff.f642f32(popWide()))); },

        // ---------------- v54: the i64/u64 family (0xC6..0xE4) --------
        // Pure no-operand stack ops; semantics live in core.zig (the
        // single source the AOT bridge also calls — bit-identity by
        // construction). Two-cell convention: lo first, hi on top.
        c.OP_I64_ADD => i64bin(c.i64Add),
        c.OP_I64_SUB => i64bin(c.i64Sub),
        c.OP_I64_MUL => i64bin(c.i64Mul),
        c.OP_I64_DIV_S => i64bin(c.i64DivS),
        c.OP_I64_DIV_U => i64bin(c.i64DivU),
        c.OP_I64_MOD_S => i64bin(c.i64ModS),
        c.OP_I64_MOD_U => i64bin(c.i64ModU),
        c.OP_I64_NEG => { const v = popU64(); push64(c.i64Neg(v)); },
        c.OP_I64_SHL => i64bin(c.i64Shl),
        c.OP_I64_SHR_S => i64bin(c.i64ShrS),
        c.OP_I64_SHR_U => i64bin(c.i64ShrU),
        c.OP_I64_AND => i64bin(c.i64And),
        c.OP_I64_OR => i64bin(c.i64Or),
        c.OP_I64_XOR => i64bin(c.i64Xor),
        c.OP_I64_EQ => i64cmp(c.i64Eq),
        c.OP_I64_NE => i64cmp(c.i64Ne),
        c.OP_I64_LT_S => i64cmp(c.i64LtS),
        c.OP_I64_LT_U => i64cmp(c.i64LtU),
        c.OP_I64_GT_S => i64cmp(c.i64GtS),
        c.OP_I64_GT_U => i64cmp(c.i64GtU),
        c.OP_I64_LE_S => i64cmp(c.i64LeS),
        c.OP_I64_LE_U => i64cmp(c.i64LeU),
        c.OP_I64_GE_S => i64cmp(c.i64GeS),
        c.OP_I64_GE_U => i64cmp(c.i64GeU),
        c.OP_I2I64 => { const xv = pop(); push64(c.i2i64(xv)); },
        // F6b: direct i64(Q24.8 fixed): sign-extend raw cell, arithmetic >> 8.
        c.OP_I64_FROM_FIXED => { const xv = pop(); push64(c.i64FromFixed(xv)); },
        c.OP_I642I => { const v = popU64(); push(c.i642i(v)); },
        c.OP_U2I64 => { const xv = pop(); push64(c.u2i64(xv)); },
        c.OP_F642I64 => { const r: i64 = ff.f642i64(popWide()); push64(@bitCast(r)); },
        c.OP_I642F64 => { const v = popU64(); push64(ff.i642f64(@bitCast(v))); },
        c.OP_U642F64 => { const v = popU64(); push64(ff.u642f64(v)); },
        c.OP_F642U64 => { push64(ff.f642u64(popWide())); },

        // ---------------- v23.1: vec4 (v23 STEP 5 opcodes, now wired) --------
        // vec4u8 lanes pack into ONE cell: x | y<<8 | z<<16 | w<<24.
        // vec4fixed lanes are FOUR stacked Q24.8 cells pushed x,y,z,w (x
        // deepest). Lane math wraps exactly like the scalar ops.
        c.OP_VEC4F_ADD => {
            const w2 = pop(); const z2 = pop(); const y2 = pop(); const x2 = pop();
            const w1 = pop(); const z1 = pop(); const y1 = pop(); const x1 = pop();
            push(x1 +% x2); push(y1 +% y2); push(z1 +% z2); push(w1 +% w2);
        },
        c.OP_VEC4F_SUB => {
            const w2 = pop(); const z2 = pop(); const y2 = pop(); const x2 = pop();
            const w1 = pop(); const z1 = pop(); const y1 = pop(); const x1 = pop();
            push(x1 -% x2); push(y1 -% y2); push(z1 -% z2); push(w1 -% w2);
        },
        c.OP_VEC4F_MUL => {
            // per-lane Q24.8 multiply: (a * b) >> 8 on i64, wrapping cast
            const w2 = pop(); const z2 = pop(); const y2 = pop(); const x2 = pop();
            const w1 = pop(); const z1 = pop(); const y1 = pop(); const x1 = pop();
            push(fmulLane(x1, x2)); push(fmulLane(y1, y2));
            push(fmulLane(z1, z2)); push(fmulLane(w1, w2));
        },
        c.OP_VEC4F_DOT => {
            // sum of per-lane Q24.8 products -> one fixed cell
            const w2 = pop(); const z2 = pop(); const y2 = pop(); const x2 = pop();
            const w1 = pop(); const z1 = pop(); const y1 = pop(); const x1 = pop();
            const acc: i64 =
                (@as(i64, x1) * @as(i64, x2)) +
                (@as(i64, y1) * @as(i64, y2)) +
                (@as(i64, z1) * @as(i64, z2)) +
                (@as(i64, w1) * @as(i64, w2));
            push(@truncate(acc >> 8));
        },
        c.OP_VEC4F_DIV => {
            // v23.7 (wire v9): lane-wise Q24.8 divide — the same divF
            // contract as the scalar OP_DIV_F on every lane: a 0 divisor
            // soft-lands to 0 (game-reachable, never traps), the quotient
            // is trunc((i64(a) << 8) / b) so negative lanes divide exactly
            // like scalar fixed math. Wrapping casts keep the soft-land
            // contract (a crafted lane never panics the VM).
            const w2 = pop(); const z2 = pop(); const y2 = pop(); const x2 = pop();
            const w1 = pop(); const z1 = pop(); const y1 = pop(); const x1 = pop();
            push(c.divF(x1, x2)); push(c.divF(y1, y2));
            push(c.divF(z1, z2)); push(c.divF(w1, w2));
        },
        c.OP_VEC4U_ADD => {
            // per-lane u8 wrapping add on the packed cell
            const vb = pop(); const va = pop();
            const ax: u32 = @bitCast(va); const bx: u32 = @bitCast(vb);
            const r: u32 =
                (((ax & 0xFF) +% (bx & 0xFF)) & 0xFF) |
                ((((ax >> 8) & 0xFF) +% ((bx >> 8) & 0xFF)) & 0xFF) << 8 |
                ((((ax >> 16) & 0xFF) +% ((bx >> 16) & 0xFF)) & 0xFF) << 16 |
                ((((ax >> 24) & 0xFF) +% ((bx >> 24) & 0xFF)) & 0xFF) << 24;
            push(@bitCast(r));
        },
        c.OP_VEC4U_PACK => {
            // stack pushes x,y,z,w -> top is w
            const w = pop(); const z = pop(); const y = pop(); const x = pop();
            const r: u32 = (@as(u32, @bitCast(x)) & 0xFF) |
                (@as(u32, @bitCast(y)) & 0xFF) << 8 |
                (@as(u32, @bitCast(z)) & 0xFF) << 16 |
                (@as(u32, @bitCast(w)) & 0xFF) << 24;
            push(@bitCast(r));
        },
        c.OP_VEC4U_UNPACK => {
            // pops the packed cell, pushes x,y,z,w (x deepest)
            const v: u32 = @bitCast(pop());
            push(@bitCast(v & 0xFF));
            push(@bitCast((v >> 8) & 0xFF));
            push(@bitCast((v >> 16) & 0xFF));
            push(@bitCast((v >> 24) & 0xFF));
        },
        c.OP_DROP => { _ = pop(); },

        // ---------------- v23.1: try/catch/throw ----------------
        c.OP_TRY => {
            // a = ABSOLUTE catch-pad instruction index — the packer's
            // jump-rel conversion deliberately EXCLUDES TRY (the pad index
            // ships as-is; the loader comment documents the same contract).
            // The old handler ran the pad index through jumpRel, so every
            // throw unwound to next + pad (a wild pc past the fn) and the
            // catch never fired — the orphaned v23.1 fixture class, live
            // since the try/catch feature shipped. b is a write-only
            // leftover (the landing pad binds the error via ST_L).
            if (st().try_sp < 8) {
                st().try_catch_pc[st().try_sp] = @as(u32, @bitCast(a));
                st().try_stack_sp[st().try_sp] = st().sp;
                st().try_frame_fp[st().try_sp] = st().fp;
                st().try_slot[st().try_sp] = @as(u32, @bitCast(b)) & 0xFF;
                st().try_sp += 1;
            }
        },
        c.OP_TRY_END => {
            // normal completion of a try body: drop the handler
            if (st().try_sp > 0) st().try_sp -= 1;
        },
        c.OP_THROW => {
            // pop the error value; unwind to the nearest handler (restoring
            // sp/fp discards any partial state the try body left behind),
            // land on the catch pc with the error pushed for ST_LOCAL.
            // No handler anywhere: soft-land as an early fn return.
            const err = pop();
            if (st().try_sp > 0) {
                st().try_sp -= 1;
                st().sp = st().try_stack_sp[st().try_sp];
                st().fp = st().try_frame_fp[st().try_sp];
                st().pc = st().try_catch_pc[st().try_sp];
                push(err);
                return; // pc set above — skip the default pc = next
            }
            cover.edge(st().pc, 0);
            popFrame();
            return; // st().pc set by popFrame
        },

        // ---------------- v20: aggregates + signals ----------------
        c.OP_AGG => {
            // LINQ Sum/Min/Max as one engine-side scan: no per-entity VM
            // dispatch, i64 accumulate, deterministic slot order. Empty set:
            // sum 0, min 0x7FFFFFFF, max -2147483648 (sentinel convention).
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const mode: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const ex: u32 = c.iExtra(st().pc) * 2;
            const tf = c.extraU16(ex);
            var acc: i64 = switch (mode) {
                1 => 0x7FFFFFFF, // min sentinel
                2 => -2147483648, // max sentinel
                else => 0, // sum
            };
            var idx = ent.nextLive(t, 0);
            while (idx != NO_IDX) {
                const h: u32 = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
                const v: i32 = ent.fieldLoad(tf, h);
                switch (mode) {
                    0 => acc += v,
                    1 => { if (v < acc) acc = v; },
                    else => { if (v > acc) acc = v; },
                }
                idx = ent.nextLive(t, idx + 1);
            }
            // Saturate into the i32 cell the stack carries: a sum over live
            // entities can legitimately exceed the rail (thousands of
            // entities at extreme positions), and the old @intCast trapped
            // in safe builds / wrapped in fast ones. Min/max ride i32
            // sentinels by construction — the clamp is a no-op for them.
            const sat: i64 = @max(@min(acc, 0x7FFFFFFF), -0x80000000);
            push(@intCast(sat));
        },
        // ---------------- v21: engine fundamentals ----------------
        c.OP_PSORT => {
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
            const dir: u32 = @as(u32, @bitCast(cc)) & 0xFF;
            vm21.psort(t, pf, dir);
        },
        c.OP_M_PUT => {
            // stack: key, val (pushed in source order)
            const d: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const val: u32 = @bitCast(pop());
            const key: u32 = @bitCast(pop());
            vm21.mapPut(d, key, val);
        },
        c.OP_M_GET => {
            const d: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const key: u32 = @bitCast(pop());
            push(@bitCast(vm21.mapGet(d, key)));
        },
        c.OP_M_DEL => {
            const d: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const key: u32 = @bitCast(pop());
            vm21.mapDel(d, key);
        },
        c.OP_M_LEN => {
            const d: u32 = @as(u32, @bitCast(a)) & 0xFF;
            push(if (d < c.n_dicts) @bitCast(c.rd32(c.dict_base[d])) else 0);
        },
        c.OP_RAY => {
            // a = grid array id; stack: gw, gh, x, y, ang, maxd (pops reversed)
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const maxd = pop();
            const ang = pop();
            const y = pop();
            const x = pop();
            const gh = pop();
            const gw = pop();
            push(vm21.ray(gid, gw, gh, x, y, ang, maxd));
        },
        c.OP_RAY_X => {
            const packed_cell = c.rd32(c.ADDR_RAY_CELL);
            push(@bitCast(packed_cell >> 16));
        },
        c.OP_RAY_Y => {
            const packed_cell = c.rd32(c.ADDR_RAY_CELL);
            push(@bitCast(packed_cell & 0xFFFF));
        },
        c.OP_ASTAR => {
            // a = grid array, b = path array; stack: gw, gh, sx, sy, tx, ty
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pid: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const ty = pop();
            const tx = pop();
            const sy = pop();
            const sx = pop();
            const gh = pop();
            const gw = pop();
            push(vm21.astar(gid, pid, gw, gh, sx, sy, tx, ty));
        },
        c.OP_FRAME => {
            push(@bitCast(c.rd32(c.ADDR_FRAME)));
        },
        c.OP_DRAW_NUMZ => {
            const rgba = pop();
            const y = pop();
            const x = pop();
            const val = pop();
            render.drawNumZ(val, @as(u32, @bitCast(a)) & 0xF, x, y, @bitCast(rgba));
        },

        // ---------------- v22: deterministic collections ----------------
        c.OP_NOISE1 => {
            const t = pop();
            push(vm22.noise1(t));
        },
        c.OP_NOISE2 => {
            // stack: x, y (pops reversed)
            const y = pop();
            const x = pop();
            push(vm22.noise2(x, y));
        },
        c.OP_M_NEXT => {
            const d: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const cursor: u32 = @bitCast(pop());
            push(vm22.mnext(d, cursor));
        },
        c.OP_M_NEXT_V => {
            push(@bitCast(c.rd32(c.ADDR_MN_VAL)));
        },
        c.OP_M_NEXT_C => {
            push(@bitCast(c.rd32(c.ADDR_MN_CUR)));
        },
        c.OP_QPUSH => {
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const val: u32 = @bitCast(pop());
            vm22.qpush(gid, val);
        },
        c.OP_QPOP => {
            push(@bitCast(vm22.qpop(@as(u32, @bitCast(a)) & 0xFF)));
        },
        c.OP_QLEN => {
            push(@bitCast(vm22.ringLen(@as(u32, @bitCast(a)) & 0xFF)));
        },
        c.OP_SPUSH => {
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const val: u32 = @bitCast(pop());
            vm22.spush(gid, val);
        },
        c.OP_SPOP => {
            push(@bitCast(vm22.spop(@as(u32, @bitCast(a)) & 0xFF)));
        },
        c.OP_SLEN => {
            push(@bitCast(vm22.ringLen(@as(u32, @bitCast(a)) & 0xFF)));
        },
        c.OP_SPEEK => {
            push(@bitCast(vm22.speek(@as(u32, @bitCast(a)) & 0xFF)));
        },
        c.OP_AFILL => {
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const val: u32 = @bitCast(pop());
            vm22.afill(gid, val);
        },
        c.OP_ACOPY => {
            const dst: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const src: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const n = pop();
            vm22.acopy(dst, src, n);
        },
        c.OP_ASHUF => {
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const n = pop();
            vm22.ashuffle(gid, n);
        },
        c.OP_AFIND => {
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const val: u32 = @bitCast(pop());
            push(vm22.afind(gid, val));
        },
        c.OP_ACOUNT => {
            const gid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const val: u32 = @bitCast(pop());
            push(@bitCast(vm22.acount(gid, val)));
        },

        // ---------------- v20: pools (dynamic side tables) ----------------
        c.OP_PL_PUSH => {
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            // v23.6: b counts CELLS (f64 fields carry two) — the drain and
            // the defensive sp math use it; c is the LISTED-FIELD count
            // (the extra word list length). For legacy 1-cell fields
            // cells == values, so the encoding is byte-identical.
            const n: u32 = @as(u32, @bitCast(b)) & 0xFF;
            // v23.6: c = the LISTED-FIELD count. Legacy carts (<= v23.5)
            // encoded the count in b and left c = 0 — fall back for them.
            const nf_listed: u32 = blk: {
                const cc_v: u32 = @as(u32, @bitCast(cc)) & 0xFF;
                break :blk if (cc_v == 0) n else cc_v;
            };
            if (t >= c.n_pools) {
                st().sp -|= n; // defensive: schema guarantees the pool exists
            } else {
                const base = c.pool_base[t];
                const cap: u32 = c.pool_cap[t];
                const count = c.rd32(base);
                if (count >= cap) {
                    // deny like an entity spawn budget: drop the row, count it
                    c.pool_denied_total += 1;
                    st().sp -|= n;
                } else {
                    const ex: u32 = c.iExtra(st().pc) * 2;
                    const nf = @as(u32, c.pool_nfields[t]);
                    // v23.7 M4 (fused push+init): the ALL-LISTED fast path —
                    // when the init list names every field, the defaults
                    // pass and the listed-bitmask scan are dead weight and
                    // are skipped outright. codegen lists each field at most
                    // once, so nf_listed == nf implies the set covers every
                    // field; the bridge's lila_pl_push routes through THIS
                    // handler, so the interpreter and the AOT path share the
                    // fast path bit-for-bit.
                    var listed: u32 = 0;
                    var j: u32 = 0;
                    if (nf_listed != nf) {
                        while (j < nf_listed) : (j += 1) {
                            const pf = c.extraU16(ex + j * 2);
                            if (pf < 16) listed |= @as(u32, 1) << @intCast(pf & 15);
                        }
                        // v23.7 Gate 1: width-aware defaults — a vec4fixed
                        // field zeroes all FOUR of its cell planes.
                        var f: u32 = 0;
                        while (f < nf) : (f += 1) {
                            if (listed & (@as(u32, 1) << @intCast(f)) == 0) {
                                const w: u32 = c.pool_fw[t][f];
                                // v23.7 part 3 FIX: lanes ride the field's
                                // own columns (poolLaneBase) — the old
                                // fb+z*4 wrote lane z onto ROW count+z of
                                // lane 0's column.
                                c.wr32(c.poolLaneBase(t, f, 0) + count * 4, @bitCast(c.pool_defaults[t][f]));
                                var z: u32 = 1;
                                while (z < w) : (z += 1) c.wr32(c.poolLaneBase(t, f, z) + count * 4, 0); // f64 hi (+0.0) / vec4 lanes y,z,w
                            }
                        }
                    }
                    // init values (source order, guarded pops mirror SPAWN).
                    // v23.6: walk the listed fields with a running CELL offset
                    // — an f64 field consumes (lo, hi) from the block, and a
                    // vec4fixed field consumes FOUR (x, y, z, w) — Gate 1.
                    // The block's bottom sits at sp - n (push order = field
                    // order), so field j's lo cell is at sp - n + off; for
                    // legacy 1-cell fields off == j and the address matches
                    // v20.
                    var off: u32 = 0;
                    j = 0;
                    while (j < nf_listed) : (j += 1) {
                        const pf = c.extraU16(ex + j * 2);
                        // pf is a raw u16 from the cart's extra plane: the
                        // compiler only ever lists fields below the pool's
                        // schema count, but a crafted cart can list anything.
                        // The old code fell through to poolLaneBase with the
                        // raw index — for pf >= MAX_PFIELDS the column fell
                        // back to `pf` itself and `col * cap * 4` overflowed
                        // the u32 address math (panic in safe builds, OOB
                        // write in fast ones). poolCellAddr's law applies at
                        // dispatch too: an out-of-schema field soft-lands
                        // (writes nothing; the lane loop still consumes its
                        // stack cells so the pop count stays consistent).
                        const pf_ok = pf < c.pool_nfields[t];
                        const w: u32 = if (pf_ok) c.pool_fw[t][pf] else 1;
                        // F4 ABI v3: an f64 field (pool width 2 = two memory
                        // lanes lo/hi) is ONE wide stack cell; vec4fixed
                        // (width 4) is still FOUR lane cells.
                        if (w == 2) {
                            const cell: u64 = if (st().sp >= n and off < n) st().stack[st().sp - n + off] else 0;
                            if (pf_ok) {
                                c.wr32(c.poolLaneBase(t, pf, 0) + count * 4, @bitCast(@as(u32, @truncate(cell))));
                                c.wr32(c.poolLaneBase(t, pf, 1) + count * 4, @bitCast(@as(u32, @truncate(cell >> 32))));
                            }
                            off += 1;
                        } else {
                            var lane: u32 = 0;
                            while (lane < w) : (lane += 1) {
                                const cell: i32 = if (st().sp >= n and off < n) cellI32(st().stack[st().sp - n + off]) else 0;
                                if (pf_ok) c.wr32(c.poolLaneBase(t, pf, lane) + count * 4, @bitCast(cell));
                                off += 1;
                            }
                        }
                    }
                    st().sp -|= n;
                    c.wr32(base, count + 1);
                }
            }
        },
        c.OP_PL_REM => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const t: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            if (t < c.n_pools) {
                const base = c.pool_base[t];
                const count = c.rd32(base);
                const idx = h & 0xFFFFF;
                const gen = (h >> 20) & 0xFFF;
                const gens = c.poolGens(t);
                if (idx < count and (c.rd16(gens + idx * 2) & 0xFFF) == gen) {
                    const last = count - 1;
                    const nf = @as(u32, c.pool_nfields[t]);
                    if (idx != last) {
                        // swap-remove: the last row moves into the hole; both
                        // gens bump so stale handles to either index die.
                        // Width-aware (v23.6 f64 = 2 cells; v23.7 Gate 1
                        // vec4fixed = 4 cells): every live cell copies.
                        var f: u32 = 0;
                        while (f < nf) : (f += 1) {
                            const w: u32 = c.pool_fw[t][f];
                            // v23.7 part 3 FIX: per-LANE columns — the old
                            // fb+lane*4 moved lane l onto row+l of lane 0's
                            // column.
                            var lane: u32 = 0;
                            while (lane < w) : (lane += 1) {
                                const fb = c.poolLaneBase(t, f, lane);
                                c.wr32(fb + idx * 4, c.rd32(fb + last * 4));
                            }
                            // multi-cell fields zero the vacated LAST row of
                            // their OWN columns (a 1-cell field's neighbors
                            // own the bytes past lane 0 — never touch them).
                            if (w > 1) {
                                lane = 0;
                                while (lane < w) : (lane += 1) {
                                    c.wr32(c.poolLaneBase(t, f, lane) + last * 4, 0);
                                }
                            }
                        }
                        c.wr16(gens + last * 2, (c.rd16(gens + last * 2) + 1) & 0xFFF);
                    }
                    c.wr16(gens + idx * 2, (c.rd16(gens + idx * 2) + 1) & 0xFFF);
                    c.wr32(base, last);
                }
                // stale handle or bad pool: no-op (soft-land, like kill)
            }
        },
        c.OP_PL_LEN => {
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const v: i32 = if (t < c.n_pools) @bitCast(c.rd32(c.pool_base[t])) else 0;
            push(v);
        },
        c.OP_PL_LD => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            const t = pf >> 4;
            const f = pf & 15;
            var v: i32 = 0;
            if (t < c.n_pools) {
                const base = c.pool_base[t];
                const count = c.rd32(base);
                const idx = h & 0xFFFFF;
                const gen = (h >> 20) & 0xFFF;
                if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen)
                    v = @bitCast(c.rd32(c.poolFieldBase(t, f) + idx * 4));
            }
            push(v); // stale handle reads 0 — the entity-field contract
        },
        c.OP_PL_ST => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            const t = pf >> 4;
            const f = pf & 15;
            if (t < c.n_pools) {
                const base = c.pool_base[t];
                const count = c.rd32(base);
                const idx = h & 0xFFFFF;
                const gen = (h >> 20) & 0xFFF;
                if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
                    const v = pop();
                    c.wr32(c.poolFieldBase(t, f) + idx * 4, @bitCast(v));
                } else {
                    _ = pop(); // stale: value still popped (stack discipline)
                }
            } else {
                _ = pop();
            }
        },
        // ---------------- v23.6: f64 pool fields (wire v7) ----------------
        // Same operand encoding as PL_LD/PL_ST (a=handle slot, b=pfield);
        // the field's width comes from the pool schema (tag 5 = f64, two
        // cell planes). The WIDTH TEST comes first so every path drains
        // exactly what was pushed — the same discipline as ST_GARR wide.
        c.OP_PL_LD64 => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            const t = pf >> 4;
            const f = pf & 15;
            if (t < c.n_pools and c.pool_fw[t][f] == 2) {
                const base = c.pool_base[t];
                const count = c.rd32(base);
                const idx = h & 0xFFFFF;
                const gen = (h >> 20) & 0xFFF;
                if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
                    // v23.7 part 3 FIX: the hi cell rides lane 1's OWN
                    // column — the old fb+4 read row idx+1 of lane 0's
                    // column (the next row's lo cell).
                    pushWide(c.loadWide(.{ .words = .{
                        .lo = c.poolLaneBase(t, f, 0) + idx * 4,
                        .hi = c.poolLaneBase(t, f, 1) + idx * 4,
                    } }));
                } else {
                    pushWide(0); // stale handle reads +0.0
                }
            } else {
                pushWide(0); // wrong-width/absent pool: soft-land +0.0
            }
        },
        c.OP_PL_ST64 => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            const t = pf >> 4;
            const f = pf & 15;
            // F4 ABI v3: the f64 is ONE wide cell. Width test first: every
            // path (live, stale, wrong width) drains exactly one cell.
            const val = popWide();
            if (t < c.n_pools and c.pool_fw[t][f] == 2) {
                const base = c.pool_base[t];
                const count = c.rd32(base);
                const idx = h & 0xFFFFF;
                const gen = (h >> 20) & 0xFFF;
                if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
                    // v23.7 part 3 FIX: hi into lane 1's column (the old
                    // fb+4 wrote the next row's lo cell).
                    c.storeWide(.{ .words = .{
                        .lo = c.poolLaneBase(t, f, 0) + idx * 4,
                        .hi = c.poolLaneBase(t, f, 1) + idx * 4,
                    } }, val);
                }
            }
        },
        // ---------------- v23.7 Gate 1 (wire v10): whole-vector pool fields
        // Same operand encoding as PL_LD/PL_ST (a=handle slot, b=pfield);
        // the field's width comes from the pool schema (tag 7 = vec4fixed,
        // FOUR cell planes). The WIDTH TEST comes first so every path
        // drains exactly what was pushed — the PL_LD64 discipline.
        c.OP_PL_LD4 => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            const t = pf >> 4;
            const f = pf & 15;
            if (t < c.n_pools and c.pool_fw[t][f] == 4) {
                const base = c.pool_base[t];
                const count = c.rd32(base);
                const idx = h & 0xFFFFF;
                const gen = (h >> 20) & 0xFFF;
                if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
                    // v23.7 part 3 FIX: lane l reads lane l's COLUMN — the
                    // old fb+lane*4 read row idx+lane of lane 0's column.
                    var lane: u32 = 0;
                    while (lane < 4) : (lane += 1)
                        push(@bitCast(c.rd32(c.poolLaneBase(t, f, lane) + idx * 4)));
                } else {
                    push(0); push(0); push(0); push(0); // stale handle: all-zero lanes
                }
            } else {
                push(0); push(0); push(0); push(0); // wrong-width/absent pool: soft-land zeros
            }
        },
        c.OP_PL_ST4 => {
            const fr = &st().frames[st().fp - 1];
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const pf: u32 = @as(u32, @bitCast(b)) & 0xFFFF;
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            const h: u32 = @bitCast(handle);
            const t = pf >> 4;
            const f = pf & 15;
            // stack: (x, y, z, w) pushed — top is w. Width test first: every
            // path drains exactly four cells.
            const w = pop();
            const z = pop();
            const y = pop();
            const x = pop();
            if (t < c.n_pools and c.pool_fw[t][f] == 4) {
                const base = c.pool_base[t];
                const count = c.rd32(base);
                const idx = h & 0xFFFFF;
                const gen = (h >> 20) & 0xFFF;
                if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
                    // v23.7 part 3 FIX: lane l stores into lane l's column
                    // (was fb+lane*4 = row idx+lane of lane 0's column).
                    c.wr32(c.poolLaneBase(t, f, 0) + idx * 4, @bitCast(x));
                    c.wr32(c.poolLaneBase(t, f, 1) + idx * 4, @bitCast(y));
                    c.wr32(c.poolLaneBase(t, f, 2) + idx * 4, @bitCast(z));
                    c.wr32(c.poolLaneBase(t, f, 3) + idx * 4, @bitCast(w));
                }
            }
        },
        c.OP_PL_FOR_BGN => {
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const slot: u32 = @as(u32, @bitCast(b)) & 0xFF;
            if (st().itr >= MAX_ITERS or t >= c.n_pools or c.rd32(c.pool_base[t]) == 0) {
                st().pc = jumpRel(next, cc);
                return;
            }
            st().iters[st().itr] = .{ .typ = t, .next_bit = 1, .slot = slot, .is_pool = true };
            st().itr += 1;
            const fr = &st().frames[st().fp - 1];
            const g = c.rd16(c.poolGens(t)) & 0xFFF;
            if (slot < MAX_LOCALS) fr.locals[slot] = i32ToCell(@bitCast((@as(u32, g) << 20) | 0));
        },
        c.OP_PL_FOR_ADV => {
            if (st().itr == 0) { st().pc = jumpRel(next, a); return; }
            const it = &st().iters[st().itr - 1];
            if (!it.is_pool or it.typ >= c.n_pools) {
                st().itr -= 1; // defensive: not a pool iterator — treat as done
            } else {
                const count = c.rd32(c.pool_base[it.typ]);
                if (it.next_bit >= count) {
                    st().itr -= 1; // loop done: fall through (exit)
                } else {
                    const idx = it.next_bit;
                    it.next_bit = idx + 1;
                    const fr = &st().frames[st().fp - 1];
                    if (it.slot < MAX_LOCALS) {
                        const g = c.rd16(c.poolGens(it.typ) + idx * 2) & 0xFFF;
                        fr.locals[it.slot] = i32ToCell(@bitCast((@as(u32, g) << 20) | idx));
                    }
                    st().pc = jumpRel(next, a);
                    return;
                }
            }
        },
        // v93 slice 8 AUDIO v2: when the host turned the one-way queue on,
        // the game only PUSHES (~20 cycles, never blocks, never allocates)
        // and the mixer pulls later. OFF = today's immediate path, untouched.
        c.OP_SFX => {
            const prog: u32 = @as(u32, @bitCast(a)) & 0xFFFF;
            if (audio_queue.enabled) {
                audio_queue.push(prog, 255);
            } else {
                audio.triggerSfx(prog);
            }
        },
        c.OP_MUSIC => audio.startMusic(@as(u32, @bitCast(a)) & 0xFFFF),
        c.OP_STOP_MUSIC => audio.stopMusic(),
        c.OP_SHAKE => {
            // bump amplitude (overlapping shakes take the max, never cancel)
            const amp: u32 = @as(u32, @bitCast(a)) & 0xFF;
            if (amp > c.rd32(c.ADDR_SHAKE)) c.wr32(c.ADDR_SHAKE, amp);
        },
        // ---------------- v7: camera / persistence / aim math / music vol ----------------
        c.OP_CAMERA => {
            // pop y, x (fixed) — clamp so the viewport stays inside the world
            const y = pop();
            const x = pop();
            const cl = c.clampCam(x, y);
            c.wr32(c.ADDR_CAM_X, @bitCast(cl.x));
            c.wr32(c.ADDR_CAM_Y, @bitCast(cl.y));
        },
        c.OP_MUSIC_VOL => audio.setMusicVol(@as(u32, @bitCast(a)) & 0xFF),
        c.OP_SAVE => {
            // pop value, then slot index — raw 32-bit store, host persists
            const v = pop();
            const ix = pop();
            const slot: u32 = @as(u32, @bitCast(ix)) % c.SRAM_SLOTS;
            c.wr32(c.ADDR_SRAM + slot * 4, @bitCast(v));
            c.sram_dirty = 1;
        },
        c.OP_SPATSCAN => {
            // v24: the whole merged enter/exit edge scan as one deterministic
            // host service (see spatial.zig). No stack effect; all operands
            // and the 8 extra words ride in the instruction stream.
            const ex: u32 = c.iExtra(st().pc) * 2;
            const rad_lo: i32 = @as(i32, c.extraU16(ex));
            const rad_hi: i32 = @as(i32, c.extraU16(ex + 2));
            const radius_raw: i32 = rad_lo | (rad_hi << 16);
            const enter_fn: i32 = @as(i32, c.extraU16(ex + 4));
            const exit_fn: i32 = @as(i32, c.extraU16(ex + 6));
            const ax_tf = c.extraU16(ex + 8);
            const ay_tf = c.extraU16(ex + 10);
            const bx_tf = c.extraU16(ex + 12);
            const by_tf = c.extraU16(ex + 14);
            const a_type: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const b_type: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const touch_tf: u32 = @as(u32, @bitCast(cc)) & 0xFFFF;
            spatial.runScan(a_type, b_type, radius_raw, touch_tf,
                ax_tf, ay_tf, bx_tf, by_tf,
                if (enter_fn == 0xFFFF) -1 else enter_fn,
                if (exit_fn == 0xFFFF) -1 else exit_fn);
        },
        c.OP_SPATSCAN_MERGED => {
            // v31: N adjacent same-(A, radius) rows as ONE A-walk against
            // ONE shared grid — the same-A fixed cost amortized N-way, the
            // tight true-r window, handler order proven invariant by the
            // compiler (collide_class). Extra words: [rad_lo, rad_hi, ax_tf,
            // ay_tf, then per row (b_type, touch_tf, enter_fn, exit_fn,
            // bx_tf, by_tf)]; the row count rides operand b (1..=15).
            const n_rows: u32 = @as(u32, @bitCast(b)) & 0xFF;
            if (n_rows >= 1 and n_rows <= spatial.MAX_MERGED_ROWS) {
                const ex: u32 = c.iExtra(st().pc) * 2;
                const rad_lo: i32 = @as(i32, c.extraU16(ex));
                const rad_hi: i32 = @as(i32, c.extraU16(ex + 2));
                const radius_raw: i32 = rad_lo | (rad_hi << 16);
                const ax_tf = c.extraU16(ex + 4);
                const ay_tf = c.extraU16(ex + 6);
                var rows: [spatial.MAX_MERGED_ROWS]spatial.MRow = undefined;
                var ri: u32 = 0;
                while (ri < n_rows) : (ri += 1) {
                    const ro = ex + 8 + ri * 12;
                    const e16 = c.extraU16(ro + 4);
                    const x16 = c.extraU16(ro + 6);
                    rows[ri] = .{
                        .b_type = @as(u32, c.extraU16(ro)),
                        .touch_tf = @as(u32, c.extraU16(ro + 2)),
                        .enter_fn = if (e16 == 0xFFFF) -1 else @as(i32, e16),
                        .exit_fn = if (x16 == 0xFFFF) -1 else @as(i32, x16),
                        .bx_tf = c.extraU16(ro + 8),
                        .by_tf = c.extraU16(ro + 10),
                    };
                }
                const a_type: u32 = @as(u32, @bitCast(a)) & 0xFF;
                spatial.runScanMerged(a_type, radius_raw, ax_tf, ay_tf, rows[0..n_rows]);
            }
            // a malformed count cannot come from the compiler (gameplay
            // caps runs at 15); soft-land like every other guard
        },
        c.OP_SAVED => {
            const ix = pop();
            const slot: u32 = @as(u32, @bitCast(ix)) % c.SRAM_SLOTS;
            push(@bitCast(c.rd32(c.ADDR_SRAM + slot * 4)));
        },
        c.OP_DIST => {
            // st().stack: x1 y1 x2 y2 (fixed) -> pop y2 x2 y1 x1
            const y2 = pop();
            const x2 = pop();
            const y1 = pop();
            const x1 = pop();
            push(c.distF(x1, y1, x2, y2));
        },
        c.OP_ATAN2 => {
            // st().stack: dy dx (fixed) -> pop dx then dy
            const dx = pop();
            const dy = pop();
            push(c.atan2ang(dy, dx));
        },
        c.OP_CAM_X => push(@bitCast(c.rd32(c.ADDR_CAM_X))),
        c.OP_CAM_Y => push(@bitCast(c.rd32(c.ADDR_CAM_Y))),
        // ---------------- v8: optimizer-baked physics / AI ----------------
        c.OP_SWEPT => {
            // swept Minkowski interval test (subsystem 3): A moves by
            // (avx, avy) over the frame step, B static. Relative position
            // per axis is linear in t in [0,1]; the axis is hit iff the
            // segment CROSSES zero (r0·r1 < 0) or an endpoint already sits
            // inside (min(|r0|,|r1|) < h) — exact continuous 1D solve,
            // unit-tested against sub-step sampling in opt::physics.
            const hh = pop();
            const hw = pop();
            const by = pop();
            const bx = pop();
            const avy = pop();
            const avx = pop();
            const ay = pop();
            const ax = pop();
            const dx: i64 = @as(i64, bx) - @as(i64, ax);
            const dy: i64 = @as(i64, by) - @as(i64, ay);
            const r1x: i64 = dx - @as(i64, avx);
            const r1y: i64 = dy - @as(i64, avy);
            const hitx = (dx * r1x < 0) or (@min(@abs(dx), @abs(r1x)) < @as(i64, hw));
            const hity = (dy * r1y < 0) or (@min(@abs(dy), @abs(r1y)) < @as(i64, hh));
            push(@intFromBool(hitx and hity));
        },
        c.OP_COLLIDE_MASK => {
            // Galois 32-lane collision mask (subsystem 3): ONE pass over a
            // 32-slot WINDOW of the type, per-lane Chebyshev box test in pure
            // ALU — the resulting immediate bitmask feeds a ctz candidate
            // scan (OP_FOR_MASK_BGN). The exact dist() test still runs on
            // candidates; the mask is a provable SUPERSET of the disk.
            // v9 multi-window: a = type | (window_base/32 << 8); windows
            // tile capacities up to 128 slots (4 windows).
            const cy = pop();
            const cx = pop();
            const au = @as(u32, @bitCast(a));
            const t: u32 = au & 0xFF;
            const base: u32 = ((au >> 8) & 0xFF) * 32;
            const hw: i32 = @bitCast(c.rd32(c.ADDR_POOL + (@as(u32, @bitCast(b)) & 0xFFFF) * 4));
            const hh: i32 = @bitCast(c.rd32(c.ADDR_POOL + (@as(u32, @bitCast(cc)) & 0xFFFF) * 4));
            const ex: u32 = c.iExtra(st().pc) * 2;
            const x_tf: u32 = c.extraU16(ex);
            const y_tf: u32 = c.extraU16(ex + 2);
            var mask: u32 = 0;
            const top = @min(base + 32, c.maxLive(t));
            var idx: u32 = base;
            while (idx < top) : (idx += 1) {
                if (!ent.isAlive(t, idx)) continue;
                const h: u32 = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
                const x = ent.fieldLoad(x_tf, h);
                const y = ent.fieldLoad(y_tf, h);
                const dx = x -% cx;
                const dy = y -% cy;
                // strict |dx| < hw && |dy| < hh — the SAME L-inf guard the
                // compiler proves sound against the retained exact test
                if (dx < hw and dx > -%hw and dy < hh and dy > -%hh) {
                    mask |= @as(u32, 1) << @intCast(idx - base);
                }
            }
            push(@bitCast(mask));
        },
        c.OP_FOR_MASK_BGN => {
            // ctz-scan entry over an immediate lane mask: pop mask; first set
            // bit = the first candidate slot. mask == 0 -> exit (c is rel).
            // v9: b = type | (window_base/32 << 8) — handles offset by base.
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const bu = @as(u32, @bitCast(b));
            const t: u32 = bu & 0xFF;
            const base: u32 = ((bu >> 8) & 0xFF) * 32;
            const mask: u32 = @bitCast(pop());
            if (st().itr >= MAX_ITERS or mask == 0) {
                cover.branch(st().pc, false);
                st().pc = jumpRel(next, cc);
                return;
            }
            const idx: u32 = base + @ctz(mask);
            cover.branch(st().pc, true);
            st().iters[st().itr] = .{ .typ = t, .next_bit = 0, .slot = slot, .mask = mask & (mask - 1), .base = base };
            st().itr += 1;
            const fr = &st().frames[st().fp - 1];
            if (slot < MAX_LOCALS) fr.locals[slot] = i32ToCell(@bitCast((@as(u32, ent.genOf(t, idx)) << 20) | idx));
        },
        c.OP_FOR_MASK_ADV => {
            // next candidate: lowest remaining set bit; jump back to the body
            // while any remain, otherwise pop the iterator and fall through.
            if (st().itr == 0) { cover.branch(st().pc, false); st().pc = jumpRel(next, a); return; }
            const it = &st().iters[st().itr - 1];
            if (it.mask == 0) {
                st().itr -= 1; // scan complete: exit the loop
            } else {
                cover.branch(st().pc, true);
                const idx: u32 = it.base + @ctz(it.mask);
                it.mask &= it.mask - 1;
                const fr = &st().frames[st().fp - 1];
                if (it.slot < MAX_LOCALS) {
                    fr.locals[it.slot] = i32ToCell(@bitCast((@as(u32, ent.genOf(it.typ, idx)) << 20) | idx));
                }
                st().pc = jumpRel(next, a);
                return;
            }
        },
        c.OP_FSM_NEXT => {
            // bit-plane transition (subsystem 5): next = T[s * span + em].
            // Guard priority was PRECOMPUTED into the table by the compiler;
            // the runtime is one shift + mask + load. Stack: em pushed first,
            // s second -> pop s then em.
            // v23.1: `ti` was masked to 0xFFFF but never bounded by the
            // loaded-table count — a crafted operand reached
            // ADDR_FSM + 65535*260 (~17MB) against the 2MB image (ReleaseSafe
            // panic / ReleaseFast OOB read), violating the soft-land contract.
            const s = pop();
            const em = pop();
            const ti: u32 = @as(u32, @bitCast(a)) & 0xFFFF;
            if (ti >= c.n_fsms) {
                push(0); // unloaded/crafted table: stay in the current state
            } else {
                const base = c.ADDR_FSM + ti * c.FSM_STRIDE;
                const nstates: u32 = c.mem[base + 2];
                const span: u32 = c.mem[base + 3];
                if (nstates == 0 or span == 0) { push(0); } // no table loaded: stay
                else {
                    const su: u32 = @as(u32, @bitCast(s)) % nstates;
                    const eu: u32 = @as(u32, @bitCast(em)) & (span - 1);
                    push(c.mem[base + 4 + su * span + eu]);
                }
            }
        },
        c.OP_SEL => {
            // branchless conditional move (subsystem 6): a DATA edge, not a
            // control edge — the PC never jumps, execution time is constant
            // whatever the condition. Stack: cond, then, else pushed in that
            // order -> pop else, then, cond. Values are raw i32 payloads, so
            // bool/int/fixed all select bit-exactly.
            const elsev = pop();
            const thenv = pop();
            const cond = pop();
            push(if (cond != 0) thenv else elsev);
        },
        c.OP_SEL_W => {
            // v23.7: multi-cell branchless select — a = cells per value
            // (2 = f64 lo/hi, 4 = vec4fixed x/y/z/w). Stack: cond, then(N),
            // else(N) pushed in that order. Cell-wise selection pairs the
            // i-th-pushed cell of each arm, so lane order is preserved
            // bit-exactly; every selected cell comes from ONE arm, which is
            // exactly what makes a multi-cell value select coherent.
            // Soft-landing: pop() drains to 0 on underflow; a crafted width
            // outside 1..8 (codegen emits only 2 and 4) no-ops instead of
            // touching the stack.
            const n: u32 = @as(u32, @bitCast(a)) & 0xFF;
            if (n >= 1 and n <= 8) {
                var elsev: [8]u64 = undefined;
                var thenv: [8]u64 = undefined;
                var i: u32 = 0;
                while (i < n) : (i += 1) { elsev[i] = popWide(); } // top-first: last-pushed cell of else
                i = 0;
                while (i < n) : (i += 1) { thenv[i] = popWide(); }
                const cond = pop();
                i = n;
                while (i > 0) {
                    i -= 1; // bottom-first restore: first-pushed cell of the winner
                    pushWide(if (cond != 0) thenv[i] else elsev[i]);
                }
            }
        },
        // ---------------- v11: arrays ----------------
        c.OP_LD_GARR => hLdGarr(a),
        c.OP_ST_GARR => hStGarr(a),
        c.OP_LD_EARR => {
            // a = local slot holding the entity handle, b = array id; pop idx.
            // Stale handles read 0 (same contract as fieldLoad).
            // v23.5: f64 arrays (arr_wide == 2) push TWO cells (lo, hi).
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const id: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const idx = pop();
            const fr = &st().frames[st().fp - 1];
            const handle: u32 = @bitCast(if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0);
            if (id >= c.n_arrs or c.arr_ent[id] == 0xFF) { push(0); }
            else {
                const t: u32 = c.arr_ent[id];
                const sidx = handle & 0xFFFFF;
                const gen = (handle >> 20) & 0xFFF;
                if (sidx >= c.maxLive(t) or ent.genOf(t, sidx) != gen or !ent.isAlive(t, sidx)) {
                    push(0);
                } else {
                    const w: u32 = c.arr_wide[id];
                    const i = c.arrIndex(id, idx) * w;
                    if (w == 2) {
                        pushWide(c.loadWide(.{ .words = .{
                            .lo = c.earrRow(id, sidx) + i * 4,
                            .hi = c.earrRow(id, sidx) + (i + 1) * 4,
                        } }));
                    } else {
                        push(@bitCast(c.rd32(c.earrRow(id, sidx) + i * 4)));
                    }
                }
            }
        },
        c.OP_ST_EARR => {
            const slot: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const id: u32 = @as(u32, @bitCast(b)) & 0xFF;
            // stack: idx pushed, then val -> top is val. v23.5: the WIDTH
            // TEST comes first so every path (live, stale handle, wrong
            // kind) drains exactly what was pushed.
            const wide = id < c.n_arrs and c.arr_ent[id] != 0xFF and c.arr_wide[id] == 2;
            if (wide) {
                const val = popWide(); const idx = pop();
                if (id < c.n_arrs and c.arr_ent[id] != 0xFF) {
                    const t: u32 = c.arr_ent[id];
                    const fr = &st().frames[st().fp - 1];
                    const handle: u32 = @bitCast(if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0);
                    const sidx = handle & 0xFFFFF;
                    const gen = (handle >> 20) & 0xFFF;
                    if (sidx < c.maxLive(t) and ent.genOf(t, sidx) == gen and ent.isAlive(t, sidx)) {
                        const i = c.arrIndex(id, idx) * 2;
                        c.storeWide(.{ .words = .{
                            .lo = c.earrRow(id, sidx) + i * 4,
                            .hi = c.earrRow(id, sidx) + (i + 1) * 4,
                        } }, val);
                    }
                }
            } else {
                const v = pop();
                const idx = pop();
                if (id < c.n_arrs and c.arr_ent[id] != 0xFF) {
                    const t: u32 = c.arr_ent[id];
                    const fr = &st().frames[st().fp - 1];
                    const handle: u32 = @bitCast(if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0);
                    const sidx = handle & 0xFFFFF;
                    const gen = (handle >> 20) & 0xFFF;
                    if (sidx < c.maxLive(t) and ent.genOf(t, sidx) == gen and ent.isAlive(t, sidx)) {
                        const i = c.arrIndex(id, idx);
                        c.wr32(c.earrRow(id, sidx) + i * 4, @bitCast(v));
                    }
                }
            }
        },
        c.OP_DUP => hDup(),
        // ---------------- v11: 3D camera + projection ----------------
        c.OP_CAM3 => {
            // pop pitch, yaw, z, y, x -> page-0 registers (snapshot-safe)
            const pitch = pop();
            const yaw = pop();
            const z = pop();
            const y = pop();
            const x = pop();
            c.wr32(c.ADDR_CAM3_X, @bitCast(x));
            c.wr32(c.ADDR_CAM3_Y, @bitCast(y));
            c.wr32(c.ADDR_CAM3_Z, @bitCast(z));
            c.wr32(c.ADDR_CAM3_YAW, @bitCast(yaw));
            c.wr32(c.ADDR_CAM3_PITCH, @bitCast(pitch));
        },
        c.OP_PROJ3 => {
            const z = pop();
            const y = pop();
            const x = pop();
            const p = c.proj3(x, y, z);
            c.wr32(c.ADDR_PROJ_X, @bitCast(p.sx));
            c.wr32(c.ADDR_PROJ_Y, @bitCast(p.sy));
            c.wr32(c.ADDR_PROJ_OK, @intFromBool(p.ok));
            push(p.scale);
        },
        c.OP_PROJ_X => push(@bitCast(c.rd32(c.ADDR_PROJ_X))),
        c.OP_PROJ_Y => push(@bitCast(c.rd32(c.ADDR_PROJ_Y))),
        c.OP_PROJ_OK => push(@intFromBool(c.rd32(c.ADDR_PROJ_OK) != 0)),
        c.OP_DRAW3D => {
            // a = global array id (mesh); stack: n, x, y, z, yaw, rgba pushed
            // in that order -> pop rgba, yaw, z, y, x, n. render3d owns the
            // whole transform/view/project/cull/sort/raster pipeline.
            const rgba = pop();
            const yaw = pop();
            const z = pop();
            var y = pop();
            var x = pop();
            const n = pop();
            const off = drawParentOffset();
            x +%= off[0]; y +%= off[1];
            c.draw_probe[6] = x; c.draw_probe[7] = y;
            const id: u32 = @as(u32, @bitCast(a)) & 0xFF;
            render3d.draw3d(id, n, x, y, z, yaw, @bitCast(rgba));
        },
        c.OP_DRAWQ => {
            // v78 OPT_RENDER STAGED-B: a = the archetype SLOT; stack: x, y,
            // z, r, tok, rgba pushed in source order -> pop rgba, tok, r,
            // z, y, x. The ONE lila_drawq leaf owns the /256 fixed->f32
            // law and the u16 token clamp — the interpreter AND both AOT
            // tiers append through it, so the plane is tier-identical by
            // construction (the --dump-drawq byte differential proves it).
            const rgba = pop();
            const tok = pop();
            const r = pop();
            const z = pop();
            var y = pop();
            var x = pop();
            const off = drawParentOffset();
            x +%= off[0]; y +%= off[1];
            c.draw_probe[0] = x; c.draw_probe[1] = y;
            // a = slot (4 bits) | kind code (high bits, 0 = the 6-arg form).
            // The ONE leaf decodes it; v18 carts carry a plain slot.
            aot_bridge.lila_drawq(a, x, y, z, r, tok, rgba);
        },
        c.OP_DRAWQ_TMESH => {
            const rgba = pop();
            const rz = pop();
            const ry = pop();
            const rx = pop();
            const mat = pop();
            const mesh = pop();
            const z = pop();
            const y = pop();
            const x = pop();
            aot_bridge.lila_drawq_tmesh(a, x, y, z, mesh, mat, rx, ry, rz, rgba);
        },
        c.OP_DRAWQ_SUN => {
            const rgba = pop(); const inten = pop(); const az = pop(); const ay = pop(); const ax = pop();
            aot_bridge.lila_drawq_sun(a, ax, ay, az, inten, rgba);
        },
        c.OP_DRAWQ_SPOT => {
            const rgba = pop(); const inten = pop(); const fall = pop(); const outer = pop(); const inner = pop(); const range = pop();
            const az = pop(); const ay = pop(); const ax = pop(); const z = pop(); const y = pop(); const x = pop(); const lk = pop();
            aot_bridge.lila_drawq_spot(a, lk, x, y, z, ax, ay, az, range, inner, outer, fall, inten, rgba);
        },
        c.OP_DRAWQ_LIGHT => {
            const rgba = pop();
            const inten = pop();
            const fall = pop();
            const z = pop();
            const y = pop();
            const x = pop();
            const lk = pop();
            aot_bridge.lila_drawq_light(a, lk, x, y, z, fall, inten, rgba);
        },
        c.OP_DRAWQ_TERRAIN => {
            const rgba = pop();
            const rz = pop();
            const ry = pop();
            const rx = pop();
            const mat = pop();
            const arr = pop();
            const z = pop();
            const y = pop();
            const x = pop();
            aot_bridge.lila_drawq_terrain(a, x, y, z, arr, mat, rx, ry, rz, rgba);
        },
        c.OP_DRAWQ_OBOX => {
            // Slice 3b: oriented box. Source push order is x, y, z, hx, hy,
            // hz, rx, ry, rz, rgba -> pop reverse. rx/ry/rz are raw ang cells.
            const rgba = pop();
            const rz = pop();
            const ry = pop();
            const rx = pop();
            const hz = pop();
            const hy = pop();
            const hx = pop();
            const z = pop();
            var y = pop();
            var x = pop();
            const off = drawParentOffset();
            x +%= off[0]; y +%= off[1];
            c.draw_probe[0] = x; c.draw_probe[1] = y;
            aot_bridge.lila_drawq_obox(a, x, y, z, hx, hy, hz, rx, ry, rz, rgba);
        },
        // ---------------- v12: articulated 3D (mat4/quat over arrays) ----
        c.OP_QUAT_AA => {
            // stack: q_aid, off, ax, ay, az, ang pushed in source order
            const ang = pop();
            const az = pop();
            const ay = pop();
            const ax = pop();
            const off = pop();
            const qid: u32 = @bitCast(pop());
            render3d.quatAA(qid, off, ax, ay, az, ang);
        },
        c.OP_Q_MUL => {
            // stack: d_aid, doff, a_aid, aoff, b_aid, boff
            const boff = pop();
            const bid: u32 = @bitCast(pop());
            const aoff = pop();
            const aid: u32 = @bitCast(pop());
            const doff = pop();
            const did: u32 = @bitCast(pop());
            render3d.qMul(did, doff, aid, aoff, bid, boff);
        },
        // ---- A2: the 3D collision world (all through the one bridge leaf) ----
        c.OP_PHYS_RESET => aot_bridge.lila_phys_reset(),
        c.OP_PHYS_ADD_BOX => {
            const qoff = pop();
            const qid = pop();
            const hz = pop();
            const hy = pop();
            const hx = pop();
            const cz = pop();
            const cy = pop();
            const cx = pop();
            aot_bridge.lila_phys_add_box(cx, cy, cz, hx, hy, hz, qid, qoff);
        },
        c.OP_PHYS_ADD_SPHERE => {
            const r = pop();
            const cz = pop();
            const cy = pop();
            const cx = pop();
            aot_bridge.lila_phys_add_sphere(cx, cy, cz, r);
        },
        c.OP_PHYS_ADD_CAPSULE => {
            const r = pop();
            const bz = pop();
            const by = pop();
            const bx = pop();
            const az = pop();
            const ay = pop();
            const ax = pop();
            aot_bridge.lila_phys_add_capsule(ax, ay, az, bx, by, bz, r);
        },
        c.OP_PHYS_OVERLAP => {
            const r = pop();
            const cz = pop();
            const cy = pop();
            const cx = pop();
            push(aot_bridge.lila_phys_overlap(cx, cy, cz, r));
        },
        c.OP_PHYS_HIT => {
            const index = pop();
            const off = pop();
            const out_arr = pop();
            aot_bridge.lila_phys_hit(out_arr, off, index);
        },
        c.OP_PHYS_RAY => {
            const maxd = pop();
            const dz = pop();
            const dy = pop();
            const dx = pop();
            const oz = pop();
            const oy = pop();
            const ox = pop();
            push(aot_bridge.lila_phys_ray(ox, oy, oz, dx, dy, dz, maxd));
        },
        c.OP_PHYS_RAY_HIT => {
            const off = pop();
            const out_arr = pop();
            aot_bridge.lila_phys_ray_hit(out_arr, off);
        },
        c.OP_PHYS_STATUS => push(aot_bridge.lila_phys_status()),
        // ---- A3 dynamic bodies (all through the bridge leaves) ----
        c.OP_PHYS_GRAVITY => {
            const z = pop();
            const y = pop();
            const x = pop();
            aot_bridge.lila_phys_gravity(x, y, z);
        },
        c.OP_PHYS_ADD_BODY => {
            // a = shape selector: 0 box, 1 sphere, 2 capsule, 3 aabb
            const fric = pop();
            const rest = pop();
            const mass = pop();
            switch (a) {
                0 => {
                    const qoff = pop();
                    const q = pop();
                    const hz = pop();
                    const hy = pop();
                    const hx = pop();
                    const cz = pop();
                    const cy = pop();
                    const cx = pop();
                    push(aot_bridge.lila_phys_add_body_box(cx, cy, cz, hx, hy, hz, q, qoff, mass, rest, fric));
                },
                1 => {
                    const r = pop();
                    const cz = pop();
                    const cy = pop();
                    const cx = pop();
                    push(aot_bridge.lila_phys_add_body_sphere(cx, cy, cz, r, mass, rest, fric));
                },
                2 => {
                    const r = pop();
                    const bz = pop();
                    const by = pop();
                    const bx = pop();
                    const az = pop();
                    const ay = pop();
                    const ax = pop();
                    push(aot_bridge.lila_phys_add_body_capsule(ax, ay, az, bx, by, bz, r, mass, rest, fric));
                },
                else => {
                    const hz = pop();
                    const hy = pop();
                    const hx = pop();
                    const cz = pop();
                    const cy = pop();
                    const cx = pop();
                    push(aot_bridge.lila_phys_add_body_aabb(cx, cy, cz, hx, hy, hz, mass, rest, fric));
                },
            }
        },
        c.OP_PHYS_BODY => {
            // a = 0 set_vel, 1 get_pos, 2 get_vel, 3 grounded, 4 step,
            // 5 set_ang_vel, 6 get_ang_vel, 7 get_rot, 8 apply_impulse,
            // 9 apply_torque_impulse, 10 set_solver
            switch (a) {
                0 => {
                    const vz = pop();
                    const vy = pop();
                    const vx = pop();
                    const id = pop();
                    aot_bridge.lila_phys_set_body_vel(id, vx, vy, vz);
                },
                1 => {
                    const off = pop();
                    const out_arr = pop();
                    const id = pop();
                    aot_bridge.lila_phys_get_body_pos(id, out_arr, off);
                },
                2 => {
                    const off = pop();
                    const out_arr = pop();
                    const id = pop();
                    aot_bridge.lila_phys_get_body_vel(id, out_arr, off);
                },
                3 => {
                    const id = pop();
                    push(aot_bridge.lila_phys_body_grounded(id));
                },
                4 => {
                    const dt = pop();
                    push(aot_bridge.lila_phys_step(dt));
                },
                5 => {
                    const wz = pop();
                    const wy = pop();
                    const wx = pop();
                    const id = pop();
                    aot_bridge.lila_phys_set_body_ang_vel(id, wx, wy, wz);
                },
                6 => {
                    const off = pop();
                    const out_arr = pop();
                    const id = pop();
                    aot_bridge.lila_phys_get_body_ang_vel(id, out_arr, off);
                },
                7 => {
                    const off = pop();
                    const out_arr = pop();
                    const id = pop();
                    aot_bridge.lila_phys_get_body_rot(id, out_arr, off);
                },
                8 => {
                    const pz = pop();
                    const py = pop();
                    const px = pop();
                    const iz = pop();
                    const iy = pop();
                    const ix = pop();
                    const id = pop();
                    aot_bridge.lila_phys_apply_impulse(id, ix, iy, iz, px, py, pz);
                },
                9 => {
                    const tz = pop();
                    const ty = pop();
                    const tx = pop();
                    const id = pop();
                    aot_bridge.lila_phys_apply_torque_impulse(id, tx, ty, tz);
                },
                10 => {
                    const th = pop();
                    const slop = pop();
                    const iters = pop();
                    aot_bridge.lila_phys_set_solver(iters, slop, th);
                },
                11 => {
                    const damping = pop();
                    const stiffness = pop();
                    const motor_force = pop();
                    const motor_speed = pop();
                    const upper = pop();
                    const lower = pop();
                    const uz = pop();
                    const uy = pop();
                    const ux = pop();
                    const bz = pop();
                    const by = pop();
                    const bx = pop();
                    const az = pop();
                    const ay = pop();
                    const ax = pop();
                    const body_b = pop();
                    const body_a = pop();
                    const kind = pop();
                    push(aot_bridge.lila_phys_add_joint(kind, body_a, body_b, ax, ay, az, bx, by, bz, ux, uy, uz, lower, upper, motor_speed, motor_force, stiffness, damping));
                },
                12 => {
                    const off = pop();
                    const out_arr = pop();
                    const id = pop();
                    push(aot_bridge.lila_phys_joint_read(id, out_arr, off));
                },
                13 => {
                    const hz = pop();
                    const hy = pop();
                    const hx = pop();
                    const z = pop();
                    const y = pop();
                    const x = pop();
                    push(aot_bridge.lila_phys_add_trigger(x, y, z, hx, hy, hz));
                },
                14 => {
                    const off = pop();
                    const out_arr = pop();
                    const id = pop();
                    push(aot_bridge.lila_phys_trigger_read(id, out_arr, off));
                },
                15 => {
                    const z = pop();
                    const x = pop();
                    const id = pop();
                    push(aot_bridge.lila_nav_agent_init(id, x, z));
                },
                16 => {
                    const z = pop();
                    const x = pop();
                    const id = pop();
                    push(aot_bridge.lila_nav_set_goal(id, x, z));
                },
                17 => {
                    const id = pop();
                    push(aot_bridge.lila_nav_path_len(id));
                },
                18 => {
                    const k = pop();
                    const id = pop();
                    push(aot_bridge.lila_nav_agent_read(id, k));
                },
                19 => {
                    const state_arr = pop();
                    const cells = pop();
                    const n = pop();
                    const slope = pop();
                    const height = pop();
                    const radius = pop();
                    const cell = pop();
                    const oz = pop();
                    const ox = pop();
                    const rows = pop();
                    const cols = pop();
                    push(aot_bridge.lila_nav_load(cols, rows, ox, oz, cell, radius, height, slope, n, cells, state_arr));
                },
                20 => {
                    push(aot_bridge.lila_nav_avoid_step());
                },
                21 => {
                    const state_arr = pop();
                    const data_arr = pop();
                    push(aot_bridge.lila_skel_load(data_arr, state_arr));
                },
                22 => {
                    const w = pop();
                    const cb = pop();
                    const ca = pop();
                    const mode = pop();
                    push(aot_bridge.lila_skel_step(mode, ca, cb, w));
                },
                23 => {
                    const w = pop();
                    const tz = pop();
                    const ty = pop();
                    const tx = pop();
                    const end = pop();
                    const mid = pop();
                    const root = pop();
                    push(aot_bridge.lila_ik_two_bone(root, mid, end, tx, ty, tz, w));
                },
                24 => {
                    const state_arr = pop();
                    const data_arr = pop();
                    push(aot_bridge.lila_gltf_load(data_arr, state_arr));
                },
                25 => {
                    const data_arr = pop();
                    push(aot_bridge.lila_tile_load(data_arr));
                },
                26 => {
                    const y = pop();
                    const x = pop();
                    push(aot_bridge.lila_tile_solid_at(x, y));
                },
                27 => {
                    const rgba = pop();
                    const oy = pop();
                    const ox = pop();
                    push(aot_bridge.lila_tile_draw(ox, oy, rgba));
                },
                28 => {
                    const max_count = pop();
                    const grav = pop();
                    const col1: i32 = @bitCast(pop());
                    const col0: i32 = @bitCast(pop());
                    const size1 = pop();
                    const size0 = pop();
                    const life = pop();
                    const rate = pop();
                    const speed = pop();
                    const spread = pop();
                    const dir = pop();
                    const y = pop();
                    const x = pop();
                    push(aot_bridge.lila_emitter_setup(x, y, dir, spread, speed, rate, life, size0, size1, col0, col1, grav, max_count));
                },
                29 => {
                    const gain = pop();
                    const bus = pop();
                    push(aot_bridge.lila_audio14_bus(bus, gain));
                },
                30 => {
                    const loop = pop();
                    const gain = pop();
                    const clip = pop();
                    const bus = pop();
                    push(aot_bridge.lila_audio14_play(bus, clip, gain, loop));
                },
                31 => {
                    const voice = pop();
                    push(aot_bridge.lila_audio14_stop(voice));
                },
                32 => {
                    const data_arr = pop();
                    const clip = pop();
                    push(aot_bridge.lila_audio14_clip_load(clip, data_arr));
                },
                33 => {
                    const p1 = pop();
                    const p0 = pop();
                    const kind = pop();
                    const bus = pop();
                    push(aot_bridge.lila_audio14_fx_add(bus, kind, p0, p1));
                },
                34 => {
                    const bus = pop();
                    push(aot_bridge.lila_audio14_fx_clear(bus));
                },
                else => {
                    if (comptime @import("engine_config.zig").OGG and !@import("builtin").cpu.arch.isWasm()) {
                        if (a == 35) {
                            const data_arr = pop();
                            push(@import("vorbis_rt.zig").lila_ogg_decode_load(data_arr));
                        }
                    }
                },
            }
        },
        c.OP_ROTOR_MUL => {
            // stack: d_aid, doff, a_aid, aoff, b_aid, boff
            const boff = pop();
            const bid: u32 = @bitCast(pop());
            const aoff = pop();
            const aid: u32 = @bitCast(pop());
            const doff = pop();
            const did: u32 = @bitCast(pop());
            aot_bridge.lila_rotor_mul(@bitCast(did), doff, @bitCast(aid), aoff, @bitCast(bid), boff);
        },
        c.OP_ROTOR_PT => {
            // stack: d_aid, doff, q_aid, qoff, x, y, z
            const z = pop();
            const y = pop();
            const x = pop();
            const qoff = pop();
            const qid: u32 = @bitCast(pop());
            const doff = pop();
            const did: u32 = @bitCast(pop());
            aot_bridge.lila_rotor_pt(@bitCast(did), doff, @bitCast(qid), qoff, x, y, z);
        },
        c.OP_ROTOR_NRM => {
            // stack: d_aid, doff, q_aid, qoff, x, y, z
            const z = pop();
            const y = pop();
            const x = pop();
            const qoff = pop();
            const qid: u32 = @bitCast(pop());
            const doff = pop();
            const did: u32 = @bitCast(pop());
            aot_bridge.lila_rotor_nrm(@bitCast(did), doff, @bitCast(qid), qoff, x, y, z);
        },
        c.OP_M4_QT => {
            // stack: m_aid, moff, q_aid, qoff, tx, ty, tz
            const tz = pop();
            const ty = pop();
            const tx = pop();
            const qoff = pop();
            const qid: u32 = @bitCast(pop());
            const moff = pop();
            const mid: u32 = @bitCast(pop());
            render3d.m4QT(mid, moff, qid, qoff, tx, ty, tz);
        },
        c.OP_M4_MUL => {
            // stack: d_aid, doff, a_aid, aoff, b_aid, boff (D = A*B)
            const boff = pop();
            const bid: u32 = @bitCast(pop());
            const aoff = pop();
            const aid: u32 = @bitCast(pop());
            const doff = pop();
            const did: u32 = @bitCast(pop());
            render3d.m4Mul(did, doff, aid, aoff, bid, boff);
        },
        c.OP_SKIN3 => {
            // stack: v_aid, voff, m_aid, moff, x, y, z -> verts[voff..+2]
            const z = pop();
            const y = pop();
            const x = pop();
            const moff = pop();
            const mid: u32 = @bitCast(pop());
            const voff = pop();
            const vid: u32 = @bitCast(pop());
            render3d.skin3(vid, voff, mid, moff, x, y, z);
        },
        c.OP_DRAW3DI => {
            // a = vertex buffer id, b = index buffer id; stack: nv, ni, x,
            // y, z, yaw, rgba -> pop rgba, yaw, z, y, x, ni, nv.
            const rgba = pop();
            const yaw = pop();
            const z = pop();
            var y = pop();
            var x = pop();
            const ni = pop();
            const nv = pop();
            const off = drawParentOffset();
            x +%= off[0]; y +%= off[1];
            const vid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const iid: u32 = @as(u32, @bitCast(b)) & 0xFF;
            render3d.draw3di(vid, iid, nv, ni, x, y, z, yaw, @bitCast(rgba));
        },
        c.OP_DRAW3DIT => {
            // v32: a = vertex buffer id, b = index buffer id, c = uv buffer
            // id; stack: nv, ni, x, y, z, yaw, tex, rgba -> pop rgba, tex,
            // yaw, z, y, x, ni, nv (tex one below the color — the exact
            // push order the checker+codegen contract pins).
            const rgba = pop();
            const tex = pop();
            const yaw = pop();
            const z = pop();
            var y = pop();
            var x = pop();
            const ni = pop();
            const nv = pop();
            const off = drawParentOffset();
            x +%= off[0]; y +%= off[1];
            const vid: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const iid: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const uid: u32 = @as(u32, @bitCast(cc)) & 0xFF;
            render3d.draw3dit(vid, uid, iid, nv, ni, x, y, z, yaw, tex, @bitCast(rgba));
        },
        c.OP_GOTO => {
            const scene: u32 = @as(u32, @bitCast(a)) & 0xFFFF;
            c.wr32(c.ADDR_SCENE, scene + 1);
            cover.branch(st().pc, scene < c.n_scenes);
            if (scene < c.n_scenes) {
                const fi = c.rd16(c.ADDR_SCENES + scene * 2);
                st().pc = next;
                _ = callFn(fi, &[_]u64{});
                // v23.2 AOT hook (see OP_CALL_FN)
                if (aot_invoke) |inv| { inv(fi); }
                return;
            }
        },
        c.OP_DRAW => {
            const rgba = pop();
            const scale = pop();
            const rot = pop();
            var y = pop();
            var x = pop();
            // v92 6.6: a parented entity draws at its WORLD position. The
            // offset is the sum of every live ancestor's local position;
            // a root entity adds nothing and its stream bytes are unchanged.
            const off = drawParentOffset();
            x +%= off[0];
            y +%= off[1];
            c.draw_probe[0] = x; c.draw_probe[1] = y; c.draw_probe[8] = scale;
            render.drawSprite(@as(u32, @bitCast(a)) & 0xFFFF, x, y, rot, scale, @bitCast(rgba));
        },
        c.OP_DRAW_TEXT => {
            const rgba = pop();
            var y = pop();
            var x = pop();
            const off = drawParentOffset();
            x +%= off[0]; y +%= off[1];
            c.draw_probe[2] = x; c.draw_probe[3] = y;
            render.drawText(@as(u32, @bitCast(a)) & 0xFFFF, x, y, @bitCast(rgba));
        },
        c.OP_DRAW_NUM => {
            const rgba = pop();
            var y = pop();
            var x = pop();
            const val = pop();
            const off = drawParentOffset();
            x +%= off[0]; y +%= off[1];
            c.draw_probe[4] = x; c.draw_probe[5] = y;
            render.drawNum(val, x, y, @bitCast(rgba));
        },
        c.OP_CALL_TBL => {
            const fr = &st().frames[st().fp - 1];
            const table: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const slot: u32 = @as(u32, @bitCast(b)) & 0xFF;
            const key = pop();
            // v55: the key is a u16 VALUE — the cell's high 16 bits are
            // masked (the one documented truncation: an int key outside
            // 0..65535 wraps modulo 2^16; negative keys land on their
            // two's-complement low half). <= 255 rides the legacy
            // direct-map (unchanged bytes, unchanged hot path — the
            // narrow law is frozen); > 255 rides the module-side sparse
            // plane (wire v15's wide dispatch trailer).
            const ku: u32 = @as(u32, @bitCast(key)) & 0xFFFF;
            var fi: u32 = undefined;
            if (ku > 255) {
                fi = c.tblWideLookup(table, @intCast(ku));
                if (fi == c.TBL_MISS) {
                    // v55 WIDE MISS LAW: skip the dispatch, bump the
                    // diagnostic (lila_table_misses reads it — the
                    // pool_denied_total pattern: loud by documentation +
                    // probe, soft-landing by design). The NARROW miss law
                    // stays "call fn 0" (the legacy zero-fill) — making it
                    // skip would require sentinel-filling the HASHED
                    // direct-map plane, breaking every banked state hash.
                    c.tbl_miss_total += 1;
                    st().pc = next;
                    return;
                }
            } else {
                const base = c.ADDR_TABLES + table * c.TABLE_STRIDE;
                fi = c.rd16(base + ku * 2); // narrow miss -> fn 0 (frozen)
            }
            const handle: i32 = if (slot < MAX_LOCALS) cellI32(fr.locals[slot]) else 0;
            cover.edge(st().pc, @as(u32, fi) + 1);
            st().pc = next;
            _ = callFn(fi, &[1]i32{handle});
            // v23.2 AOT hook (see OP_CALL_FN)
            if (aot_invoke) |inv| { inv(fi); }
            return;
        },
        c.OP_COUNT => {
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            push(@intCast(ent.count(t)));
        },
        c.OP_RET => {
            cover.edge(st().pc, 0);
            popFrame();
            return; // st().pc set by popFrame — must NOT fall through to st().pc = next
        },
        c.OP_CALL_FN => {
            const fi: u32 = @as(u32, @bitCast(a)) & 0xFFFF;
            const n: u32 = @as(u32, @bitCast(b)) & 0xFF;
            // args: last n st().stack values in source order
            // v14: guard the underflow a crafted count could cause (the
            // old u32 wrap indexed ~4 billion -> OOB panic)
            // v23.5: the arg window widened from 8 to 16 cells so f64
            // params (2 cells each) fit; the checker caps total arg cells
            // at 16. Legacy carts (<=8 cells) encode identical bytes.
            var args: [16]u64 = [_]u64{0} ** 16;
            var j: u32 = 0;
            while (j < n and j < 16) : (j += 1) {
                args[j] = if (st().sp >= n) st().stack[st().sp - n + j] else 0;
            }
            // v19 mining: record empirical argument domains (host-side
            // diagnostics only — nothing hashed sees this)
            if (n >= 1) tables.mineCall(fi, args[0..@min(n, 8)], @min(n, 8));
            st().sp -|= n;
            st().pc = next;
            // v19 TABLES: if a baked table covers this (fn, args) pair, the
            // call becomes a load. The probe performs the same stack pops
            // (done above) and the same ret_val store the real call's OP_RET_V
            // would; a pure fn touches nothing else, so the hashed image is
            // bit-identical to the real-call path (proved by corpus replay).
            // v23.7 Gate C: the probe sees the FULL cell window (an f64 param
            // is two cells) plus the fn's PARAM count (range tables key
            // args[0..2] and match on params; list tables match the window).
            if (n >= 1) {
                const n_params: u32 = c.rd8(c.ADDR_FNS + fi * c.FN_SIZE + 2);
                if (tables.probe(fi, args[0..@min(n, 8)], @min(n, 8), n_params)) |v| {
                    st().ret_val = v;
                    return;
                }
            }
            // v93 slice 8 TAIL CALL. A call in LAST POSITION — the very next
            // instruction is OP_RET — has nothing left to do after the
            // callee returns, so the callee's frame can REPLACE the current
            // one (callTail keeps ret_pc). Depth stays flat. This branch is
            // dead unless the `.tail` handler table was selected at load.
            if (tailcall.table == .tail and st().fp > 0 and next < c.code_dec_n and
                c.code_dec[next].op == c.OP_RET)
            {
                cover.edge(st().pc, fi + 1);
                _ = callTail(fi, args[0..@min(n, 16)]);
                return;
            }
            cover.edge(st().pc, fi + 1);
            _ = callFn(fi, args[0..@min(n, 16)]);
            // v23.2 AOT: the hook (if installed) runs the callee to
            // completion and pops the frame; otherwise the step() loop
            // enters it at fnStart.
            if (aot_invoke) |inv| { inv(fi); }
            return;
        },
        // ---------------- v17: expression language + engine services ----------------
        c.OP_RET_V => {
            // valued return: park the top of stack in the threadlocal ret
            // register, then pop the frame exactly like OP_RET. Statement-
            // form callers never read the register, so both call shapes share
            // one convention.
            cover.edge(st().pc, 0);
            st().ret_val = popWide();
            popFrame();
            return; // st().pc set by popFrame
        },
        c.OP_RET_GET => {
            // fetch the ret register onto the stack (always emitted right
            // after an OP_CALL_FN in expression context)
            pushWide(st().ret_val);
        },
        c.OP_RET_DD => {
            // F6 two-cell dd return: stack has hi then lo (lo on top).
            // High cell rides ret_val; low cell rides the state-tail register.
            cover.edge(st().pc, 0);
            const lo = popWide();
            const hi = popWide();
            st().ret_val = hi;
            st().ret_dd_lo = lo;
            popFrame();
            return;
        },
        c.OP_RET_GET_DD => {
            // F6: push the dd return pair in canonical stack order (hi, lo).
            pushWide(st().ret_val);
            pushWide(st().ret_dd_lo);
        },
        c.OP_DD_FMA => {
            if (comptime cfg.DD_KERNELS) {
                const cv = popDD();
                const bv = popDD();
                const av = popDD();
                pushDD(dd.fmaDD(av, bv, cv));
            } else @panic("DD_FMA: dd kernels disabled (DD_KERNELS=false)");
        },
        c.OP_DD_FROM_Q32 => {
            if (comptime cfg.DD_KERNELS) {
                const raw = popU64();
                pushDD(dd.fromQ32(@bitCast(raw)));
            } else @panic("DD_FROM_Q32: dd kernels disabled (DD_KERNELS=false)");
        },
        c.OP_Q32_FROM_DD => {
            if (comptime cfg.DD_KERNELS) {
                const av = popDD();
                const r = dd.toQ32(av) orelse @panic("q32_from_dd: dd value out of Q32.32 range [-2147483648, 2147483648)");
                push64(@bitCast(r));
            } else @panic("Q32_FROM_DD: dd kernels disabled (DD_KERNELS=false)");
        },
        c.OP_ITER_POP => {
            // break out of an entity for-loop: drop the innermost iterator.
            // FOR_ADV would otherwise pop it at loop end; breaking past it
            // would leak the slot and desync nested loops (MAX_ITERS = 8).
            if (st().itr > 0) st().itr -= 1;
        },
        c.OP_KEY_EDGE => {
            // v17 input edge test: a = key bit 0..31, b = 0 (pressed, rising
            // edge) | 1 (released, falling edge). The edge registers are
            // maintained by engine.frame() when c.uses_edges — which is
            // exactly when this opcode can exist in the stream.
            const k: u5 = @intCast(@as(u32, @bitCast(a)) & 31);
            const rel = (@as(u32, @bitCast(b)) & 0xFF) != 0;
            const reg = if (rel) c.rd32(c.ADDR_INPUT_REL) else c.rd32(c.ADDR_INPUT_PRESS);
            push(@intFromBool((reg >> k) & 1 != 0));
        },
        c.OP_DIST_NEAR => {
            // v17 nearest-entity query: scan the type's live slots, i64
            // distance math (the OP_DIST internals), minimum on the stack.
            // No live entities -> 0x7FFFFFFF ("infinitely far"). Square-
            // distance comparison (one sqrt for the WINNER only, never
            // per slot; the sentinel avoids best*best overflow entirely).
            const y = pop();
            const x = pop();
            const t: u32 = @as(u32, @bitCast(a)) & 0xFF;
            const ex: u32 = c.iExtra(st().pc) * 2;
            const x_tf: u32 = c.extraU16(ex);
            const y_tf: u32 = c.extraU16(ex + 2);
            var best_d2: i64 = -1; // no live entity seen yet
            var idx = ent.nextLive(t, 0);
            while (idx != 0xFFFFFFFF) {
                const h: u32 = (@as(u32, ent.genOf(t, idx)) << 20) | idx;
                const px = ent.fieldLoad(x_tf, h);
                const py = ent.fieldLoad(y_tf, h);
                var dx: i64 = @as(i64, px) - @as(i64, x);
                var dy: i64 = @as(i64, py) - @as(i64, y);
                // SATURATED SQUARES (the spatial-scan doctrine, scalar form):
                // an i32 pair differs by up to 2^32-1, whose square overflows
                // i64 — clamp each |delta| to 2^31-1 so the sum stays < 2^63
                // for ANY positions. Unobservable inside the 32768px world
                // cap; extreme separations return the clamped distance
                // instead of trapping.
                if (dx > 2147483647) dx = 2147483647 else if (dx < -2147483647) dx = -2147483647;
                if (dy > 2147483647) dy = 2147483647 else if (dy < -2147483647) dy = -2147483647;
                const d2 = dx * dx + dy * dy;
                if (best_d2 < 0 or d2 < best_d2) best_d2 = d2;
                idx = ent.nextLive(t, idx + 1);
            }
            if (best_d2 < 0) {
                push(0x7FFFFFFF);
            } else {
                // saturate at the i32 rail — the "none alive" sentinel value,
                // so a beyond-rail distance reads as infinitely far
                push(@intCast(@min(c.isqrt64(@intCast(best_d2)), @as(u32, 0x7FFFFFFF))));
            }
        },
        c.OP_M4_LOOK => {
            // v17 look-at matrix: stack m_aid, moff, ex, ey, ez, tx, ty, tz
            // (source order) -> pops reversed.
            const tz = pop();
            const ty = pop();
            const tx = pop();
            const ez = pop();
            const ey = pop();
            const ex = pop();
            const moff = pop();
            const mid: u32 = @bitCast(pop());
            render3d.m4Look(mid, moff, ex, ey, ez, tx, ty, tz);
        },
        c.OP_I2F => hI2F(),
        c.OP_F2I => hF2I(),
        else => {},
    }
    st().pc = next;
}

/// Decode + execute ONE instruction at an explicit pc (the bridge's
/// interpreter-fallback entry). Includes the debugger hook — an AOT fallback
/// frame is still a LILA frame, so breakpoints/tracing fire identically.
/// Off-the-end pcs keep the implicit-RET soft-landing.
pub fn dispatchAt(pc: u32) void {
    st().pc = pc;
    step();
}

fn popFrame() void {
    if (st().fp == 0) {
        st().halted = true;
        return;
    }
    st().fp -= 1;
    // Free the callee's stack window: a fn may leave cells behind (the
    // statement spawn's handle is one) and they must not reach the caller.
    st().sp = sp_base[st().fp];
    // v23.1: prune exception handlers registered by the frames being
    // popped — a `return` from inside a try body must not leave a stale
    // handler pointing into an abandoned frame (the compiler unwinds
    // handlers lexically for break/continue; returns unwind HERE).
    while (st().try_sp > 0 and st().try_frame_fp[st().try_sp - 1] > st().fp) {
        st().try_sp -= 1;
    }
    const ret = st().frames[st().fp].ret_pc;
    if (ret == 0xFFFFFFFE) {
        st().halted = false; // base frame — caller loop stops on st().fp==0
        return;
    }
    st().pc = ret;
}

/// Cubic Hermite evaluation of an anim curve at integer frame t (wraps at
/// duration). All math in Q24.8 with i64 intermediates. O(#segs) segment scan.
pub fn evalAnim(curve: u32, t: i32) i32 {
    if (curve >= c.n_anims) return 0;
    const base = c.ADDR_ANIM + curve * c.ANIM_STRIDE;
    const dur: u32 = c.rd16(base);
    const nseg: u32 = c.mem[base + 2];
    if (nseg == 0 or dur == 0) return @bitCast(c.rd32(base + 4 + 2));
    const tt: u32 = @as(u32, @bitCast(t)) % dur;
    // find segment
    var s: u32 = 0;
    while (s < nseg) : (s += 1) {
        const off = base + 4 + s * 20;
        const t0: u32 = c.rd16(off);
        const t1: u32 = if (s + 1 < nseg) c.rd16(base + 4 + (s + 1) * 20) else dur;
        if (tt >= t0 and tt < t1) {
            const p0: i32 = @bitCast(c.rd32(off + 2));
            const m0: i32 = @bitCast(c.rd32(off + 6));
            const p1: i32 = @bitCast(c.rd32(off + 10));
            const m1: i32 = @bitCast(c.rd32(off + 14));
            const dt: i32 = @intCast(t1 - t0);
            // s in Q8: 0..256
            const sq8: i32 = @intCast(@divTrunc(@as(i64, @as(i32, @intCast(tt - t0))) << 8, @as(i64, dt)));
            const s2: i32 = @intCast(@divTrunc(@as(i64, sq8) * sq8, 256));
            const s3: i32 = @intCast(@divTrunc(@as(i64, s2) * sq8, 256));
            const h00: i32 = 256 + 2 * s3 - 3 * s2;
            const h01: i32 = 256 - h00;
            const h10: i32 = s3 - 2 * s2 + sq8;
            const h11: i32 = s3 - s2;
            const v: i64 = @as(i64, h00) * p0 + @as(i64, h10) * dt * m0 +
                @as(i64, h01) * p1 + @as(i64, h11) * dt * m1;
            return @intCast(@divTrunc(v, 256));
        }
    }
    // t == dur edge: clamp to last segment end
    const off = base + 4 + (nseg - 1) * 20;
    return @bitCast(c.rd32(off + 10));
}

/// v92 6.6: sum of the current draw entity's live ancestors' LOCAL positions
/// (0,0 for a root or when the current fn is not a per-entity draw fn).
fn drawParentOffset() [2]i32 {
    if (st().draw_h == 0xFFFFFFFF) return .{ 0, 0 };
    const t: u32 = st().draw_t;
    if (t >= c.MAX_TYPES or c.integCount(t) < 2) return .{ 0, 0 };
    const h: u32 = st().draw_h;
    // v92 6.17: an anchored entity draws AT its anchor world point; the
    // offset is (anchor - local x/y), so the draw lands on the anchor.
    if (c.ui_kind[t * c.MAX_ENT + (h & 511)] == 3) {
        const a: u32 = c.ui_anchor[t * c.MAX_ENT + (h & 511)] % 9;
        const m: i32 = c.ui_margin[t * c.MAX_ENT + (h & 511)] * 256;
        const w: i32 = @as(i32, @intCast(c.game_w)) * 256;
        const hh: i32 = @as(i32, @intCast(c.game_h)) * 256;
        const col = a % 3; const row = a / 3;
        const ax = if (col == 0) m else if (col == 1) @divTrunc(w, 2) else w - m;
        const ay = if (row == 0) m else if (row == 1) @divTrunc(hh, 2) else hh - m;
        const lx = ent.fastLoad(ent.resolveTf(c.integPos(t, 0)), h);
        const ly = ent.fastLoad(ent.resolveTf(c.integPos(t, 1)), h);
        return .{ ax -% lx, ay -% ly };
    }
    var pv: u16 = c.rd16(layout.current.parent_ids.base + (t * 512 + (h & 511)) * 2);
    var dx: i32 = 0;
    var dy: i32 = 0;
    var depth: u32 = 0;
    while (pv != 0 and depth < 16) : (depth += 1) {
        const pt = layout.ParentIdx.typeOf(pv);
        const ps = layout.ParentIdx.slotOf(pv);
        if (pt >= c.n_entities or ps >= c.MAX_ENT) break;
        if (!ent.isAlive(pt, ps)) break;
        if (c.integCount(pt) < 2) break;
        const ph = (@as(u32, ent.genOf(pt, ps)) << 20) | ps;
        dx +%= ent.fastLoad(ent.resolveTf(c.integPos(pt, 0)), ph);
        dy +%= ent.fastLoad(ent.resolveTf(c.integPos(pt, 1)), ph);
        pv = c.rd16(layout.current.parent_ids.base + (pt * 512 + ps) * 2);
    }
    return .{ dx, dy };
}
