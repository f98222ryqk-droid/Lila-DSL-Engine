//! ============================================================================
//! LILA AOT BRIDGE — Zig-side runtime for AOT-compiled functions (v23.5)
//! ============================================================================
//!
//! The C-ABI surface between AOT-compiled Tier-0 functions (the `lilac aot`
//! C output and the `lilac aot-llvm` IR output) and the existing Zig
//! runtime. Every exported symbol either
//!
//!   1. calls the REAL leaf service the interpreter's opcode handler calls
//!      (audio.triggerSfx, render.drawSprite, c.sinA, ... — the handlers are
//!      one-liners over these, so the AOT path is bit-identical by
//!      construction), or
//!   2. routes through `lila_interpreter_step`, which executes the REAL
//!      decoded instruction at `pc` (vm.dispatchAt) on the live state.
//!      This is the universal mechanism for every machinery opcode (spawn,
//!      for-loops, pools, signals, swept collision, aggregates, ...) — the
//!      AOT path CANNOT drift from the interpreter because it IS the
//!      interpreter.
//!
//! ## v23.5 ABI v2 — SHARED STATE, NO MIRROR
//!
//! v23.2 kept a C-visible `LilaState` MIRROR and copied the whole
//! stack+frames (~6 KB) in and out on every Tier-0 call and every machinery
//! opcode — the last ~15% of AOT overhead. ABI v2 removes it: vm.zig's
//! `State` is now an extern struct whose leading fields ARE the C
//! `LilaState` (comptime-asserted both sides), and compiled functions
//! receive a pointer to the LIVE interpreter state (vm.statePtr()). A C fn
//! writing `st->stack[st->sp]` writes the interpreter's stack directly.
//! There is nothing to sync — the sync calls were the overhead.
//!
//! The state is THREADLOCAL on native builds, so an AOT fn invoked from a
//! v10 parallel worker touches that worker's state automatically (the v23.2
//! static mirror was shared across workers — a latent race this removes).
//! Iterators and try/catch handler stacks remain vm-internal (below the C
//! prefix): only the bridge calls mutate them, on the live state.
//!
//! ## Build + link (unchanged shape, one init call added)
//!
//!   cc -O2 -c lila_aot.c -o lila_aot.o
//!   zig build-lib src/lila_aot_bridge.zig -dynamic -O ReleaseFast
//!   cc lila_aot.o -llila_aot_bridge -o my_game
//!
//! The host must call `lila_bridge_init()` ONCE after the cartridge is
//! loaded (it aims the exported lila_code / lila_pool / lila_globals
//! pointers into the flat image) and `lila_bridge_frame_sync()` once per
//! frame after the host writes input (it refreshes the input/frame/camera
//! mirrors). Both are idempotent and cheap.
//!
//! See lila_aot_runtime.h for the C-side declarations and the opcode stack-
//! order table the AOT C emitter follows.

const std = @import("std");
const dd = @import("ddmath.zig"); // F3: double-double leaves
const q32 = @import("q32.zig"); // F5b: Q32.32 fixed-point leaves
const c = @import("core.zig");
const vm = @import("vm.zig");
const ent = @import("entity.zig");
const render = @import("render.zig");
const render3d = @import("render3d.zig");
const audio = @import("audio.zig");
const ff = @import("ffast.zig"); // v23.8: native IEEE fast path (softfloat fallback; bit-identical, see ffast.zig)
const fm2 = @import("fmath64.zig"); // F2: bit-exact transcendental kernels
const fpenv = @import("fpenv.zig"); // F1: RAII FP lock at the AOT call boundary
const vm21 = @import("vm21.zig");
const vm22 = @import("vm22.zig");
const drawq_plane = @import("drawq_plane.zig"); // v78 Staged-B: the analytic draw plane (the one leaf appends to)
const rotor = @import("rotor.zig"); // Slice 3b: oriented box Euler -> rotor math

// ============================================================================
// ABI MIRRORS — must stay structurally identical to lila_aot_runtime.h
// ============================================================================

/// One decoded instruction (core.zig INSTR_SIZE layout: op u16, pad u16,
/// a/b/c i32, extra_off u32 — 20 bytes).
pub const LilaInstr = extern struct {
    op: u16,
    _pad: u16 = 0,
    a: i32,
    b: i32,
    c: i32,
    extra_off: u32,
};

comptime {
    if (@sizeOf(LilaInstr) != c.INSTR_SIZE)
        @compileError("LilaInstr mirror size != core INSTR_SIZE — the decoded-stream ABI drifted");
}

pub const LilaFrame = extern struct {
    ret_pc: u32,
    fn_idx: u32,
    locals: [vm.MAX_LOCALS]u64,
};

/// C view of the interpreter state. v23.5 ABI v2: this is a PREFIX of
/// vm.State (same fields, same order, extern layout both sides) — not a
/// copy. Comptime asserts below fail the build if the layouts drift.
pub const LilaState = extern struct {
    stack: [vm.STACK_SIZE]u64,
    sp: u32,
    frames: [vm.MAX_FRAMES]LilaFrame,
    fp: u32,
    pc: u32,
    ret_val: u64,
};

comptime {
    // ---- F4 ABI v3 layout contract: LilaState is a prefix of vm.State ----
    if (@sizeOf(LilaFrame) != 264) @compileError("LilaFrame ABI v3 size != 264");
    if (@sizeOf(LilaFrame) != @sizeOf(vm.Frame))
        @compileError("LilaFrame != vm.Frame — the C frame ABI drifted");
    if (@offsetOf(LilaFrame, "ret_pc") != 0) @compileError("LilaFrame.ret_pc offset");
    if (@offsetOf(LilaFrame, "fn_idx") != 4) @compileError("LilaFrame.fn_idx offset");
    if (@offsetOf(LilaFrame, "locals") != 8) @compileError("LilaFrame.locals offset");
    if (@offsetOf(LilaState, "stack") != 0) @compileError("LilaState.stack offset");
    if (@offsetOf(LilaState, "sp") != 4096) @compileError("LilaState.sp offset");
    if (@offsetOf(LilaState, "frames") != 4104) @compileError("LilaState.frames offset");
    if (@offsetOf(LilaState, "fp") != 12552) @compileError("LilaState.fp offset");
    if (@offsetOf(LilaState, "pc") != 12556) @compileError("LilaState.pc offset");
    if (@offsetOf(LilaState, "ret_val") != 12560) @compileError("LilaState.ret_val offset");
    if (@sizeOf(LilaState) != 12568) @compileError("LilaState ABI v3 size != 12568");
    if (@offsetOf(LilaState, "stack") != @offsetOf(vm.State, "stack") or
        @offsetOf(LilaState, "sp") != @offsetOf(vm.State, "sp") or
        @offsetOf(LilaState, "frames") != @offsetOf(vm.State, "frames") or
        @offsetOf(LilaState, "fp") != @offsetOf(vm.State, "fp") or
        @offsetOf(LilaState, "pc") != @offsetOf(vm.State, "pc") or
        @offsetOf(LilaState, "ret_val") != @offsetOf(vm.State, "ret_val"))
        @compileError("LilaState is not a layout prefix of vm.State — resize/reorder both sides together");
    if (@sizeOf(LilaState) > @sizeOf(vm.State))
        @compileError("LilaState larger than vm.State — the C view overruns the interpreter");
}

// ============================================================================
// EXPORTED IMAGE VIEWS — self-aiming accessors into the flat image
// ============================================================================
//
// v23.2 ABI NOTE: these are exposed to C through ACCESSOR FUNCTIONS, not
// `export var` data symbols. Executable-side copy relocations (the classic
// non-PIC data-symbol footgun) give the executable its OWN copy of an
// exported variable while the library writes its internal one — the exact
// split-brain the first probe build hit (C read NULL forever). Functions
// are immune; the header re-exposes the names as macros so C sources read
// naturally: lila_code[pc].op, lila_pool[i], ...
//
// v23.5 ABI v2: the accessors aim THEMSELVES into the live image on every
// call — no init contract to forget. The input/frame/camera reads are LIVE
// (the interpreter reads the same cells), so an AOT fn and the interpreter
// can never disagree about input mid-frame; the v23.2 per-frame mirror
// refresh contract is gone.

pub fn lila_bridge_init() callconv(.c) void {
    // Kept for source compatibility — the accessors self-aim, nothing to do.
}

pub fn lila_bridge_frame_sync() callconv(.c) void {
    // Kept for source compatibility — reads are live, nothing to refresh.
}

pub fn lila_code_ptr() callconv(.c) [*]const LilaInstr {
    // v1.0 S1: CODE lives in the OutArena. Native mmap mode is one
    // contiguous mapping, which is the AOT tier's contract.
    const p = @import("out_arena.zig").ptr(.code, 0) catch return @as([*]const LilaInstr, @ptrFromInt(@alignOf(LilaInstr)));
    return @ptrCast(@alignCast(p));
}

pub fn lila_pool_ptr() callconv(.c) [*]const i32 {
    return @ptrCast(@alignCast(&c.mem[c.ADDR_POOL]));
}

pub fn lila_globals_ptr() callconv(.c) [*]i32 {
    return @ptrCast(@alignCast(&c.mem[@import("layout.zig").addr(.globals)]));
}

// ---- typed global access ---------------------------------------------------
//
// v23.5: `a` in LD_GLBL/ST_GLBL is a TYPED-FIELD index (bit-packed global
// plane) — NOT a word index. The v23.2 C snippets wrote lila_globals_[a] —
// a raw word store at the wrong cell (the image bisector caught the score
// landing at byte 0). The correct handlers are ent.globalLoad/globalStore,
// which the engine C API ALREADY exports as lila_global_read/lila_global_write
// (lila_c.zig) — the AOT code calls those directly; nothing new to export
// here. 32-bit fields only: f64 globals are Tier-1 and never reach AOT code.

pub fn lila_input_read() callconv(.c) u32 {
    return c.rd32(c.ADDR_INPUT);
}

pub fn lila_frame_read() callconv(.c) u32 {
    return c.rd32(c.ADDR_FRAME);
}

pub fn lila_cam_x_read() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_CAM_X));
}

pub fn lila_cam_y_read() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_CAM_Y));
}

/// v23.5 ABI v2: the shared interpreter state, as the C LilaState view.
/// This is the EXACT pointer aot_invoke passes to compiled fns — a C body
/// (or a host tool) can obtain it to inspect/seed the live state. Threadlocal
/// on native builds: each v10 parallel worker sees its own state.
pub fn lila_state_ptr() callconv(.c) *LilaState {
    return @ptrCast(vm.statePtr());
}

/// C calling convention entry for a compiled fn: `void lila_fn_X(LilaState*)`.
pub const LilaFn = *const fn (st: *LilaState) callconv(.c) void;

// ============================================================================
// AOT DISPATCH — the host installs its compiled-fn table here
// ============================================================================

var aot_table: ?[*]const ?LilaFn = null; // NULL entries = Tier-1 (interpreter)
var aot_len: usize = 0;
/// v26.5: the image hash the table was installed FOR. 0 = raw install
/// (lila_aot_install — the caller owns the pairing contract); nonzero =
/// guarded install (lila_aot_install_for_cart), which engine.hotSwap
/// auto-invalidates when the loaded image changes under it.
var aot_stamp: u64 = 0;

/// Install the compiled Tier-0 fn table (generated by `lilac aot`) and arm
/// the VM dispatch hook. From this point every fn call routes through
/// aot_invoke: table entries run as native code, NULL entries (Tier-1) run
/// under the interpreter. Pass len = the fn count the table was generated with.
///
/// RAW variant: no pairing checks, stamp left at 0 — the caller guarantees
/// the table matches the loaded image (the whole-game runner does its own
/// hash+count checks; expert hosts may too). Hot-swap will NOT auto-clear
/// a raw install.
pub fn lila_aot_install(t: [*]const ?LilaFn, len: u32) callconv(.c) void {
    aot_table = t;
    aot_len = len;
    aot_stamp = 0;
    vm.aot_invoke = &aot_invoke;
}

/// v26.5 GUARDED install — the .so-host path (Unity P/Invoke, the dlopen
/// AOT loader, bench_host --aot). Verifies the table was emitted for the
/// EXACT loaded image before arming the VM hook:
///   rc > 0   installed; rc = number of native (non-NULL) entries
///   rc == 0  installed, but the table has no native fns (harmless)
///   rc = -1  fn-count mismatch (table len != the cart's fn table size)
///   rc = -2  cart-hash mismatch (table built for a DIFFERENT image)
///   rc = -3  no image loaded
/// Refusal installs NOTHING — silent fallback would hide a stale build.
/// Guarded installs carry the stamp, so a later engine.hotSwap to a
/// different image auto-uninstalls (fn indices are image-relative).
pub fn lila_aot_install_for_cart(t: [*]const ?LilaFn, len: u32, cart_hash: u64) callconv(.c) i32 {
    if (c.n_fns == 0) return -3;
    if (len != c.n_fns) return -1;
    if (cart_hash != c.cart_hash) return -2;
    var native: u32 = 0;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        if (t[i] != null) native += 1;
    }
    aot_table = t;
    aot_len = len;
    aot_stamp = cart_hash;
    vm.aot_invoke = &aot_invoke;
    return @intCast(native);
}

/// v26.5: how many native fns are armed right now (0 = pure interpreter).
/// Hosts poll this to observe the hot-swap auto-uninstall.
pub fn lila_aot_installed() callconv(.c) u32 {
    const t = aot_table orelse return 0;
    var native: u32 = 0;
    var i: usize = 0;
    while (i < aot_len) : (i += 1) {
        if (t[i] != null) native += 1;
    }
    return native;
}

/// v26.5: engine.hotSwap/init calls this whenever the loader accepts an
/// image. A GUARDED table whose stamp no longer matches is stale — fn
/// indices/pool/tf ids are image-relative, and running it against the new
/// image is silent corruption, so it comes out. Same-image reloads (watch
/// mode re-emitting identical bytes) keep the table. Raw installs (stamp
/// 0) are the caller's contract and pass through untouched.
pub fn imageChanged(new_hash: u64) void {
    if (aot_table != null and aot_stamp != 0 and aot_stamp != new_hash) {
        aot_table = null;
        aot_len = 0;
        aot_stamp = 0;
        vm.aot_invoke = null;
    }
}

/// Uninstall (hot-swap back to the pure interpreter without reloading).
pub fn lila_aot_uninstall() callconv(.c) void {
    aot_table = null;
    aot_len = 0;
    aot_stamp = 0;
    vm.aot_invoke = null;
}

fn aot_invoke(fi: u32) callconv(.c) void {
    const s = vm.statePtr();
    const entry_fp = s.fp;
    if (aot_table) |t| {
        if (fi < aot_len) {
            if (t[fi]) |f| {
                // ABI v2: the compiled body works DIRECTLY on the live
                // interpreter state — the pointer it receives IS vm's state.
                // No mirror, no copies. One pop_frame on completion.
                f(@ptrCast(s));
                vm.pop_frame();
                return;
            }
        }
    }
    // Tier-1 (or beyond the table): interpreter loop to completion. The
    // callee's own OP_RET pops its frame inside dispatch — do NOT pop again
    // (the v23.2 hook double-popped here; the LLVM path exposed it because
    // an un-populated table entry routes every fn through this loop).
    // entry_fp is the live frame COUNT at hook entry — the callee's frame
    // is frames[entry_fp - 1] and the loop ends when ITS ret pops the count
    // below it (the v23.2 `<=` test broke before running a single
    // instruction, because the hook is entered AFTER callFn pushed the
    // callee's frame).
    while (true) {
        const s2 = vm.statePtr();
        if (s2.fp < entry_fp or s2.halted) break;
        vm.dispatchAt(s2.pc);
    }
}

/// v23.10 whole-game AOT: run fn `fi` to completion under the interpreter,
/// with its frame ALREADY pushed (the C fn's stack-headroom prologue calls
/// this when st->sp is too close to the ceiling for the compiled body's
/// unguarded pushes — the interpreter's per-push guard is the soft-land).
/// Same loop shape as aot_invoke's Tier-1 path.
pub fn lila_run_interpreted(st: *LilaState, fi: i32) callconv(.c) void {
    _ = st;
    const s = vm.statePtr();
    const entry_fp = s.fp;
    s.pc = c.fnStart(@intCast(fi));
    while (true) {
        const s2 = vm.statePtr();
        if (s2.fp < entry_fp or s2.halted) break;
        vm.dispatchAt(s2.pc);
    }
}

/// v23.5: AOT -> any-fn calls from generated code. Matches the
/// header/emitter contract `lila_call_fn(fi, n, st)`: runs the REAL
/// OP_CALL_FN handler through dispatch (guarded arg pops, baked-table
/// probe, coverage edge, frame push) and the AOT hook runs the callee to
/// completion + pops. One mechanism, zero drift — the v23.2 export had a
/// 2-arg signature that MISREAD the caller's registers (the C emitter
/// passes three arguments); ABI v2 makes the contract real.
/// `st` is the shared state pointer (kept in the signature for source
/// compatibility with existing generated C).
pub fn lila_call_fn(fi: i32, n: i32, st: *LilaState) callconv(.c) void {
    _ = st;
    // F1: RAII FP lock — save the host MXCSR/FPCR, force FTZ=0/DAZ=0/RNE,
    // restore the host value on every exit path.
    const fp_guard = fpenv.guard();
    defer fp_guard.restore();
    vm.dispatch(c.OP_CALL_FN, fi, n, 0, 0);
}

// ============================================================================
// STATE — ABI v2: nothing to sync (see the header of this file)
// ============================================================================
//
// v23.2's syncIn/syncOut (the full stack+frames memcpy per call) and the
// static `aot_state` mirror are GONE. Compiled code operates on the live
// interpreter state through lila_state_ptr(); every bridge helper below
// reads/writes vm.statePtr() directly. The comptime layout asserts at the
// top of this file keep the C view and the Zig state structurally glued.

// ============================================================================
// THE UNIVERSAL FALLBACK — execute the REAL instruction at pc
// ============================================================================

/// Run the decoded instruction at `pc` through the interpreter (debugger
/// hooks included — an AOT frame is still a LILA frame) on the LIVE state.
/// The AOT code ignores the resulting pc (it owns control flow) and reads
/// results / pops operands from st->stack. Handlers that read iExtra(pc)
/// (spawn tf lists, dist-near fields) or cover.branch(pc) see the REAL
/// instruction — this is why `pc` must be the instruction's actual index in
/// the shared stream.
///
/// ABI v2: `st` IS the shared live state pointer (what aot_invoke handed
/// the compiled body) — there is nothing to sync, the v23.2 mirror copies
/// are gone. The parameter stays for source compatibility with existing
/// generated C.
pub fn lila_interpreter_step(st: *LilaState, pc: u32) callconv(.c) void {
    _ = st;
    vm.dispatchAt(pc);
}

// ---- loop machinery: branch-decision helpers -------------------------------
//
// The interpreter lowers loop control with relative jumps inside the handler;
// AOT code owns its control flow, so these return the BRANCH DECISION and
// the jump is suppressed (rel operand 0 -> any handler jump lands at pc+1,
// which the caller ignores). The iterator stack lives in the live
// interpreter state across calls, so nested loops work unchanged. The
// entered/continue decisions compare the live iterator count before and
// after the dispatch — plain locals, so parallel workers are safe by
// construction (the v23.2 module-level prev_itr was shared state).

/// OP_FOR_BGN semantics. Returns 1 = iterator pushed (run the body), 0 = no
/// live entity (skip to the loop's exit label). The first handle was written
/// into frame local `slot` exactly like the interpreter does.
pub fn lila_for_bgn(st: *LilaState, typ: i32, slot: i32, pc: u32) callconv(.c) i32 {
    _ = st;
    const pre = vm.statePtr().itr;
    vm.dispatch(c.OP_FOR_BGN, typ, slot, 0, pc + 1);
    return @intFromBool(vm.statePtr().itr == pre + 1);
}

/// OP_FOR_ADV semantics. Returns 1 = next entity written into `slot`
/// (continue the body), 0 = iterator exhausted and popped (exit).
pub fn lila_for_adv(st: *LilaState, pc: u32) callconv(.c) i32 {
    _ = st;
    const pre = vm.statePtr().itr;
    vm.dispatch(c.OP_FOR_ADV, 0, 0, 0, pc + 1);
    return @intFromBool(vm.statePtr().itr == pre);
}

/// OP_FOR_MASK_BGN semantics: the caller pushes the lane mask first (stack),
/// then calls this. Returns 1 = body runs (first candidate in `slot`),
/// 0 = exit.
pub fn lila_for_mask_bgn(st: *LilaState, slot: i32, type_base: i32, mask: u32, pc: u32) callconv(.c) i32 {
    _ = st;
    const s = vm.statePtr();
    const pre = s.itr;
    if (s.sp < vm.STACK_SIZE) {
        s.stack[s.sp] = @as(u64, mask);
        s.sp += 1;
    }
    vm.dispatch(c.OP_FOR_MASK_BGN, slot, type_base, 0, pc + 1);
    return @intFromBool(vm.statePtr().itr == pre + 1);
}

/// OP_FOR_MASK_ADV semantics: 1 = continue (next candidate in `slot`).
pub fn lila_for_mask_adv(st: *LilaState, pc: u32) callconv(.c) i32 {
    _ = st;
    const pre = vm.statePtr().itr;
    vm.dispatch(c.OP_FOR_MASK_ADV, 0, 0, 0, pc + 1);
    return @intFromBool(vm.statePtr().itr == pre);
}

/// OP_PL_FOR_BGN semantics: 1 = body runs (first pool row handle in `slot`).
pub fn lila_pl_for_bgn(st: *LilaState, pool: i32, slot: i32, pc: u32) callconv(.c) i32 {
    _ = st;
    const pre = vm.statePtr().itr;
    vm.dispatch(c.OP_PL_FOR_BGN, pool, slot, 0, pc + 1);
    return @intFromBool(vm.statePtr().itr == pre + 1);
}

/// OP_PL_FOR_ADV semantics: 1 = continue (next row handle in `slot`).
pub fn lila_pl_for_adv(st: *LilaState, pc: u32) callconv(.c) i32 {
    _ = st;
    const pre = vm.statePtr().itr;
    vm.dispatch(c.OP_PL_FOR_ADV, 0, 0, 0, pc + 1);
    return @intFromBool(vm.statePtr().itr == pre);
}

/// OP_ITER_POP semantics (break out of an entity for-loop).
pub fn lila_iter_pop(st: *LilaState) callconv(.c) void {
    _ = st;
    vm.dispatch(c.OP_ITER_POP, 0, 0, 0, vm.statePtr().pc +% 1);
}

// ============================================================================
// DIRECT LEAF SERVICES — the exact calls the opcode handlers make
// ============================================================================

// ---- Trig + math (LUT-driven, integer-exact) -------------------------------

pub fn lila_sin(ang: i32) callconv(.c) i32 {
    return c.sinA(ang);
}

pub fn lila_cos(ang: i32) callconv(.c) i32 {
    return c.cosA(ang);
}

/// v23.7: the scalar fixed divide contract (OP_DIV_F / one VEC4F_DIV lane):
/// b == 0 soft-lands to 0, else trunc((i64(a) << 8) / b). The LLVM backend
/// routes VEC4F_DIV lanes here — an IR `select` cannot guard an sdiv (div
/// by zero is UB in SSA even when unselected), and the helper carries the
/// soft-land contract in one call.
pub fn lila_div_f(a: i32, b: i32) callconv(.c) i32 {
    return c.divF(a, b);
}

/// C order (dx, dy); the interpreter stack pops dx then dy and calls
/// atan2ang(dy, dx) — same argument roles.
pub fn lila_atan2(dx: i32, dy: i32) callconv(.c) i32 {
    return c.atan2ang(dy, dx);
}

pub fn lila_dist(x1: i32, y1: i32, x2: i32, y2: i32) callconv(.c) i32 {
    return c.distF(x1, y1, x2, y2);
}

pub fn lila_rand_max(n: i32) callconv(.c) i32 {
    return c.randMax(n);
}

pub fn lila_anim(anim_id: i32, t: i32) callconv(.c) i32 {
    return vm.evalAnim(@as(u32, @bitCast(anim_id)) & 0xFFFF, t);
}

// ---- Input ------------------------------------------------------------------

/// OP_KEY_EDGE semantics: mode 0 = pressed (rising), 1 = released (falling).
pub fn lila_key_edge(bit: i32, mode: i32) callconv(.c) i32 {
    const k: u5 = @intCast(@as(u32, @bitCast(bit)) & 31);
    const rel = (@as(u32, @bitCast(mode)) & 0xFF) != 0;
    const reg = if (rel) c.rd32(c.ADDR_INPUT_REL) else c.rd32(c.ADDR_INPUT_PRESS);
    return @intFromBool((reg >> k) & 1 != 0);
}

// ---- Entity fields + lifecycle (HANDLE convention, gen<<20 | idx) ----------

pub fn lila_ent_field(handle: i32, tf_idx: i32) callconv(.c) i32 {
    return ent.fieldLoad(@as(u32, @bitCast(tf_idx)), @as(u32, @bitCast(handle)));
}

pub fn lila_ent_set_field(handle: i32, tf_idx: i32, value: i32) callconv(.c) void {
    // (a v23.5 debug print lived here through v23.9 — every AOT entity-field
    // store paid a formatted stderr write; the whole-game benchmarks found
    // it in minutes. The differential caught nothing because stderr is not
    // part of the state hash. Lesson: perf work finds what correctness
    // gates cannot.)
    ent.fieldStore(@as(u32, @bitCast(tf_idx)), @as(u32, @bitCast(handle)), value);
}

pub fn lila_count(type_id: i32) callconv(.c) i32 {
    return @intCast(ent.count(@as(u32, @bitCast(type_id)) & 0xFF));
}

pub fn lila_kill(type_id: i32, handle: i32) callconv(.c) void {
    const h: u32 = @bitCast(handle);
    ent.kill(@as(u32, @bitCast(type_id)) & 0xFF, h & 0xFFFFF);
}

// ---- Audio + screen ---------------------------------------------------------

pub fn lila_sfx(atom: i32) callconv(.c) void {
    audio.triggerSfx(@as(u32, @bitCast(atom)) & 0xFFFF);
}

pub fn lila_music(atom: i32) callconv(.c) void {
    audio.startMusic(@as(u32, @bitCast(atom)) & 0xFFFF);
}

pub fn lila_stop_music() callconv(.c) void {
    audio.stopMusic();
}

pub fn lila_music_vol(v: i32) callconv(.c) void {
    audio.setMusicVol(@as(u32, @bitCast(v)) & 0xFF);
}

/// OP_SHAKE semantics: overlapping shakes take the max, never cancel.
pub fn lila_shake(amp: i32) callconv(.c) void {
    const a: u32 = @as(u32, @bitCast(amp)) & 0xFF;
    if (a > c.rd32(c.ADDR_SHAKE)) c.wr32(c.ADDR_SHAKE, a);
}

/// OP_CAMERA semantics: clamp so the viewport stays inside the world.
pub fn lila_camera(x: i32, y: i32) callconv(.c) void {
    const cl = c.clampCam(x, y);
    c.wr32(c.ADDR_CAM_X, @bitCast(cl.x));
    c.wr32(c.ADDR_CAM_Y, @bitCast(cl.y));
}

// ---- SRAM persistence --------------------------------------------------------

pub fn lila_save(ix: i32, value: i32) callconv(.c) void {
    const slot: u32 = @as(u32, @bitCast(ix)) % c.SRAM_SLOTS;
    c.wr32(c.ADDR_SRAM + slot * 4, @bitCast(value));
    c.sram_dirty = 1;
}

pub fn lila_saved(ix: i32) callconv(.c) i32 {
    const slot: u32 = @as(u32, @bitCast(ix)) % c.SRAM_SLOTS;
    return @bitCast(c.rd32(c.ADDR_SRAM + slot * 4));
}

// ---- Draw calls (render stream emit) ----------------------------------------

pub fn lila_draw(sprite: i32, x: i32, y: i32, rot: i32, scale: i32, rgba: i32) callconv(.c) void {
    render.drawSprite(@as(u32, @bitCast(sprite)) & 0xFFFF, x, y, rot, scale, @bitCast(rgba));
}

pub fn lila_draw_text(atom: i32, x: i32, y: i32, rgba: i32) callconv(.c) void {
    render.drawText(@as(u32, @bitCast(atom)) & 0xFFFF, x, y, @bitCast(rgba));
}

pub fn lila_draw_num(v: i32, x: i32, y: i32, rgba: i32) callconv(.c) void {
    render.drawNum(v, x, y, @bitCast(rgba));
}

pub fn lila_draw_numz(v: i32, digits: i32, x: i32, y: i32, rgba: i32) callconv(.c) void {
    render.drawNumZ(v, @as(u32, @bitCast(digits)), x, y, @bitCast(rgba));
}

// ---- 3D pipeline ------------------------------------------------------------

pub fn lila_proj3(x: i32, y: i32, z: i32) callconv(.c) i32 {
    const p = c.proj3(x, y, z);
    c.wr32(c.ADDR_PROJ_X, @bitCast(p.sx));
    c.wr32(c.ADDR_PROJ_Y, @bitCast(p.sy));
    c.wr32(c.ADDR_PROJ_OK, @intFromBool(p.ok));
    return p.scale;
}

pub fn lila_proj_x() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_PROJ_X));
}

pub fn lila_proj_y() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_PROJ_Y));
}

pub fn lila_proj_ok() callconv(.c) i32 {
    return @intFromBool(c.rd32(c.ADDR_PROJ_OK) != 0);
}

// OP_DRAW3D / OP_DRAW3DI keep the FULL pipeline through the interpreter
// fallback (cull/sort/raster touch engine-wide state): the C emitter pushes
// n,x,y,z,yaw,rgba (source order) and calls lila_interpreter_step(st, pc).

// ---- Quat / mat4 rig math (pure register-plane transforms) -------------------

pub fn lila_quat_aa(q: i32, off: i32, ax: i32, ay: i32, az: i32, ang: i32) callconv(.c) void {
    render3d.quatAA(@as(u32, @bitCast(q)), off, ax, ay, az, ang);
}

pub fn lila_q_mul(d: i32, doff: i32, a: i32, aoff: i32, b: i32, boff: i32) callconv(.c) void {
    render3d.qMul(@as(u32, @bitCast(d)), doff, @as(u32, @bitCast(a)), aoff, @as(u32, @bitCast(b)), boff);
}

pub fn lila_rotor_mul(d: i32, doff: i32, a: i32, aoff: i32, b: i32, boff: i32) callconv(.c) void {
    render3d.rotorMul(@as(u32, @bitCast(d)), doff, @as(u32, @bitCast(a)), aoff, @as(u32, @bitCast(b)), boff);
}

pub fn lila_rotor_pt(d: i32, doff: i32, q: i32, qoff: i32, x: i32, y: i32, z: i32) callconv(.c) void {
    render3d.rotorPt(@as(u32, @bitCast(d)), doff, @as(u32, @bitCast(q)), qoff, x, y, z);
}

pub fn lila_rotor_nrm(d: i32, doff: i32, q: i32, qoff: i32, x: i32, y: i32, z: i32) callconv(.c) void {
    render3d.rotorNrm(@as(u32, @bitCast(d)), doff, @as(u32, @bitCast(q)), qoff, x, y, z);
}

pub fn lila_m4_qt(m: i32, moff: i32, q: i32, qoff: i32, tx: i32, ty: i32, tz: i32) callconv(.c) void {
    render3d.m4QT(@as(u32, @bitCast(m)), moff, @as(u32, @bitCast(q)), qoff, tx, ty, tz);
}

pub fn lila_m4_mul(d: i32, doff: i32, a: i32, aoff: i32, b: i32, boff: i32) callconv(.c) void {
    render3d.m4Mul(@as(u32, @bitCast(d)), doff, @as(u32, @bitCast(a)), aoff, @as(u32, @bitCast(b)), boff);
}

pub fn lila_skin3(v: i32, voff: i32, m: i32, moff: i32, x: i32, y: i32, z: i32) callconv(.c) void {
    render3d.skin3(@as(u32, @bitCast(v)), voff, @as(u32, @bitCast(m)), moff, x, y, z);
}

pub fn lila_m4_look(m: i32, moff: i32, ex: i32, ey: i32, ez: i32, tx: i32, ty: i32, tz: i32) callconv(.c) void {
    render3d.m4Look(@as(u32, @bitCast(m)), moff, ex, ey, ez, tx, ty, tz);
}

// ---- FSM bit-plane transitions (image-only table read, same soft-lands) -----

pub fn lila_fsm_next(fsm_id: i32, state: i32, event_mask: i32) callconv(.c) i32 {
    const ti: u32 = @as(u32, @bitCast(fsm_id)) & 0xFFFF;
    if (ti >= c.n_fsms) return 0;
    const base = c.ADDR_FSM + ti * c.FSM_STRIDE;
    const nstates: u32 = c.mem[base + 2];
    const span: u32 = c.mem[base + 3];
    if (nstates == 0 or span == 0) return 0;
    const su: u32 = @as(u32, @bitCast(state)) % nstates;
    const eu: u32 = @as(u32, @bitCast(event_mask)) & (span - 1);
    return c.mem[base + 4 + su * span + eu];
}

/// v23.5: swept Minkowski interval test (OP_SWEPT) — the VM handler's body
/// verbatim (vm.zig OP_SWEPT): pure i64 math, no state, no pc dependence,
/// so a leaf helper is exact. The C emitter pops hh hw by bx avy avx ay ax
/// (VM order) and passes them here; return 1/0 = hit.
pub fn lila_swept(hw: i32, hh: i32, ax: i32, ay: i32, avx: i32, avy: i32, bx: i32, by: i32) callconv(.c) i32 {
    const dx: i64 = @as(i64, bx) - @as(i64, ax);
    const dy: i64 = @as(i64, by) - @as(i64, ay);
    const r1x: i64 = dx - @as(i64, avx);
    const r1y: i64 = dy - @as(i64, avy);
    const hitx = (dx * r1x < 0) or (@min(@abs(dx), @abs(r1x)) < @as(i64, hw));
    const hity = (dy * r1y < 0) or (@min(@abs(dy), @abs(r1y)) < @as(i64, hh));
    return @intFromBool(hitx and hity);
}

// ---- v78 OPT_RENDER STAGED-B: the ONE drawq leaf ----------------------------
// The interpreter (vm.zig OP_DRAWQ) AND both AOT tiers (cbackend's and
// llvm_backend's OP_DRAWQ arms) append through THIS function — the plane
// is tier-identical by construction, and `runner --dump-drawq` proves it
// as a byte differential (the movie's c.mem chain cannot see the plane).
// Values arrive as raw VM i32 cells: x/y/z/r/tok are Q24.8 fixed (the
// exact /256 scale — @floatFromInt then divide, the fixed->f32 law),
// rgba is a u32 bit pattern, tok clamps to the row's u16 payload
// [0, 65535] (the v79 token arity; per-kind meaning by the manifest's
// contract: capsule Q8.8 half-length, sphere/glow/box ignored).

pub fn lila_drawq(pslot: i32, x: i32, y: i32, z: i32, r: i32, tok: i32, rgba: i32) callconv(.c) void {
    // a = slot (4 bits) | kind code (high bits): 0 = the 6-arg form (inherit
    // the slot's declared kind), k+1 = the spec row kind k. v18 carts carry
    // a plain slot, so the mask keeps them byte-identical.
    const pk: u32 = @bitCast(pslot);
    const s: u32 = pk & 0xF;
    const kc: u8 = @truncate((pk >> 4) & 0x7);
    const kind: u8 = if (kc == 0) drawq_plane.KIND_INHERIT else kc - 1;
    // v88 T4: a SoA-BOUND slot reads its rows straight from the DENSE
    // entity plane at render time (lila_mosaic.buildFromSoa) — the ring
    // row would be redundant: skip it (the leaf's cost is one slice scan
    // of at most a few entries; the plane's row count stays 0 for the
    // slot, the memory and the copy are gone)
    if (@import("lila_mosaic.zig").soaSkipSlot(s)) return;
    const fx: f32 = @as(f32, @floatFromInt(x)) / 256.0;
    const fy: f32 = @as(f32, @floatFromInt(y)) / 256.0;
    const fz: f32 = @as(f32, @floatFromInt(z)) / 256.0;
    const fr: f32 = @as(f32, @floatFromInt(r)) / 256.0;
    const t: i32 = @min(@max(tok, 0), 65535);
    drawq_plane.append(s, kind, .{
        .cx = fx,
        .cy = fy,
        .cz = fz,
        .r = fr,
        .rgba = @as(u32, @bitCast(rgba)),
        .token = @as(u16, @intCast(t)),
    });
}

/// Slice 3b: oriented box leaf. x/y/z and hx/hy/hz are Q24.8 fixed cells;
/// rx/ry/rz are `ang` cells (4096 per turn, fixed-axis X then Y then Z);
/// rgba is the u32 colour. The Euler angles become one unit quaternion via
/// the engine's rotor math (same sense as the scene's ang cells) and land in
/// the Row64 orientation fields; p0..p2 carry reciprocal half extents.
/// Slice 11: baked triangle mesh leaf. Carries mesh slot, node translation,
/// material index and Euler XYZ angles; stores them in a 64 B row kind 5 with
/// flags 0x80 so the new mesh draw path picks it up.
pub fn lila_drawq_tmesh(pslot: i32, x: i32, y: i32, z: i32, mesh: i32, mat: i32, rx: i32, ry: i32, rz: i32, rgba: i32) callconv(.c) void {
    @setFloatMode(.strict);
    const pk: u32 = @bitCast(pslot);
    const s: u32 = pk & 0xF;
    const kc: u8 = @truncate((pk >> 4) & 0x7);
    const kind: u8 = if (kc == 0) drawq_plane.KIND_INHERIT else kc - 1;
    const fx: f32 = @as(f32, @floatFromInt(x)) / 256.0;
    const fy: f32 = @as(f32, @floatFromInt(y)) / 256.0;
    const fz: f32 = @as(f32, @floatFromInt(z)) / 256.0;
    const rad_per_unit: f32 = 6.283185307179586476925286766559 / 4096.0;
    drawq_plane.append(s, kind, .{
        .cx = fx, .cy = fy, .cz = fz, .r = 1.0,
        .rgba = @as(u32, @bitCast(rgba)), .token = 0, .flags = 0x80,
        .qx = @as(f32, @floatFromInt(rx)) * rad_per_unit,
        .qy = @as(f32, @floatFromInt(ry)) * rad_per_unit,
        .qz = @as(f32, @floatFromInt(rz)) * rad_per_unit,
        .qw = 1.0,
        .p0 = @as(f32, @floatFromInt(mesh)),
        .p1 = @as(f32, @floatFromInt(mat)),
        .p2 = 0.0, .p3 = 0.0,
    });
}

/// Slice 12a-1: point light scene row. flags 0x82, kind 8.
pub fn lila_drawq_light(pslot: i32, lk: i32, x: i32, y: i32, z: i32, fall: i32, inten: i32, rgba: i32) callconv(.c) void {
    @setFloatMode(.strict);
    const s: u32 = @as(u32, @bitCast(pslot)) & 0xF;
    if (lk == 768) {
        // Slice 13a: 2D light row (flag on DRAWQ_LIGHT), fields x,y,radius,intensity,rgba.
        @import("drawlist.zig").addLight2D(x, y, z, inten, @as(u32, @bitCast(rgba)));
        return;
    }
    const fx: f32 = @as(f32, @floatFromInt(x)) / 256.0;
    const fy: f32 = @as(f32, @floatFromInt(y)) / 256.0;
    const fz: f32 = @as(f32, @floatFromInt(z)) / 256.0;
    drawq_plane.append(s, drawq_plane.KIND_INHERIT, .{
        .cx = fx, .cy = fy, .cz = fz, .r = 0.0,
        .rgba = @as(u32, @bitCast(rgba)), .token = 0, .flags = 0x82,
        .p0 = @as(f32, @floatFromInt(fall)),
        .p1 = @as(f32, @floatFromInt(inten)),
        .p2 = @as(f32, @floatFromInt(lk)),
        .p3 = 0.0,
    });
}

/// Slice 12a-3a: spot light data row. flags 0x83. Data only; shading is not implemented yet.
fn isqrt64(v: u64) u64 {
    if (v == 0) return 0;
    var x: u64 = v; var y: u64 = (x + 1) / 2;
    while (y < x) { x = y; y = (x + v / x) / 2; }
    return x;
}
/// Slice 12b-1: sun light row. flags 0x84; q = unit aim, p0 = intensity Q24.8.
pub fn lila_drawq_sun(pslot: i32, ax: i32, ay: i32, az: i32, inten: i32, rgba: i32) callconv(.c) void {
    @setFloatMode(.strict);
    const s: u32 = @as(u32, @bitCast(pslot)) & 0xF;
    const ux: i64 = ax; const uy: i64 = ay; const uz: i64 = az;
    const len2: u64 = @intCast(ux * ux + uy * uy + uz * uz);
    const ln: f32 = @floatFromInt(isqrt64(len2));
    const nx: f32 = if (ln > 0) @as(f32, @floatFromInt(ux)) / ln else 0;
    const ny: f32 = if (ln > 0) @as(f32, @floatFromInt(uy)) / ln else 0;
    const nz: f32 = if (ln > 0) @as(f32, @floatFromInt(uz)) / ln else 0;
    drawq_plane.append(s, drawq_plane.KIND_INHERIT, .{
        .cx = 0, .cy = 0, .cz = 0, .r = 0,
        .rgba = @as(u32, @bitCast(rgba)), .token = 0, .flags = 0x84,
        .qx = nx, .qy = ny, .qz = nz, .qw = 0.0,
        .p0 = @as(f32, @floatFromInt(inten)), .p1 = 0, .p2 = 0, .p3 = 0,
    });
}

pub fn lila_drawq_spot(pslot: i32, lk: i32, x: i32, y: i32, z: i32, ax: i32, ay: i32, az: i32, range: i32, inner: i32, outer: i32, fall: i32, inten: i32, rgba: i32) callconv(.c) void {
    @setFloatMode(.strict);
    const s: u32 = @as(u32, @bitCast(pslot)) & 0xF;
    const ux: i64 = ax; const uy: i64 = ay; const uz: i64 = az;
    const len2: u64 = @intCast(ux * ux + uy * uy + uz * uz);
    const ln: f32 = @floatFromInt(isqrt64(len2));
    const nx: f32 = if (ln > 0) @as(f32, @floatFromInt(ux)) / ln else 0;
    const ny: f32 = if (ln > 0) @as(f32, @floatFromInt(uy)) / ln else 0;
    const nz: f32 = if (ln > 0) @as(f32, @floatFromInt(uz)) / ln else 0;
    drawq_plane.append(s, drawq_plane.KIND_INHERIT, .{
        .cx = @as(f32, @floatFromInt(x)) / 256.0,
        .cy = @as(f32, @floatFromInt(y)) / 256.0,
        .cz = @as(f32, @floatFromInt(z)) / 256.0,
        .r = @as(f32, @floatFromInt(range)),
        .rgba = @as(u32, @bitCast(rgba)), .token = 0, .flags = 0x83,
        .qx = nx, .qy = ny, .qz = nz, .qw = 0.0,
        .p0 = @as(f32, @floatFromInt(inner)), .p1 = @as(f32, @floatFromInt(outer)),
        .p2 = @as(f32, @floatFromInt(fall)), .p3 = @as(f32, @floatFromInt(inten)),
    });
    _ = lk;
}

/// Slice 11b: baked heightmap terrain leaf. `arr` is Q24.8 fixed array id
/// (arr_id * 256); the row stores the raw id in p0, flags 0x81, kind 5.
pub fn lila_drawq_terrain(pslot: i32, x: i32, y: i32, z: i32, arr: i32, mat: i32, rx: i32, ry: i32, rz: i32, rgba: i32) callconv(.c) void {
    @setFloatMode(.strict);
    const pk: u32 = @bitCast(pslot);
    const s: u32 = pk & 0xF;
    const kc: u8 = @truncate((pk >> 4) & 0x7);
    const kind: u8 = if (kc == 0) drawq_plane.KIND_INHERIT else kc - 1;
    const fx: f32 = @as(f32, @floatFromInt(x)) / 256.0;
    const fy: f32 = @as(f32, @floatFromInt(y)) / 256.0;
    const fz: f32 = @as(f32, @floatFromInt(z)) / 256.0;
    const rad_per_unit: f32 = 6.283185307179586476925286766559 / 4096.0;
    drawq_plane.append(s, kind, .{
        .cx = fx, .cy = fy, .cz = fz, .r = 1.0,
        .rgba = @as(u32, @bitCast(rgba)), .token = 0, .flags = 0x81,
        .qx = @as(f32, @floatFromInt(rx)) * rad_per_unit,
        .qy = @as(f32, @floatFromInt(ry)) * rad_per_unit,
        .qz = @as(f32, @floatFromInt(rz)) * rad_per_unit,
        .qw = 1.0,
        .p0 = @as(f32, @floatFromInt(@divTrunc(arr, 256))),
        .p1 = @as(f32, @floatFromInt(mat)),
        .p2 = 0.0, .p3 = 0.0,
    });
}

pub fn lila_drawq_obox(pslot: i32, x: i32, y: i32, z: i32, hx: i32, hy: i32, hz: i32, rx: i32, ry: i32, rz: i32, rgba: i32) callconv(.c) void {
    @setFloatMode(.strict);
    const pk: u32 = @bitCast(pslot);
    const s: u32 = pk & 0xF;
    const kc: u8 = @truncate((pk >> 4) & 0x7);
    const kind: u8 = if (kc == 0) drawq_plane.KIND_INHERIT else kc - 1;
    if (@import("lila_mosaic.zig").soaSkipSlot(s)) return;
    const fx: f32 = @as(f32, @floatFromInt(x)) / 256.0;
    const fy: f32 = @as(f32, @floatFromInt(y)) / 256.0;
    const fz: f32 = @as(f32, @floatFromInt(z)) / 256.0;
    const ax: f32 = @as(f32, @floatFromInt(@max(hx, 1))) / 256.0;
    const ay: f32 = @as(f32, @floatFromInt(@max(hy, 1))) / 256.0;
    const az: f32 = @as(f32, @floatFromInt(@max(hz, 1))) / 256.0;
    const rad_per_unit: f32 = 6.283185307179586476925286766559 / 4096.0;
    const qx = rotor.fromAxisAngle(1.0, 0.0, 0.0, @as(f32, @floatFromInt(rx)) * rad_per_unit);
    const qy = rotor.fromAxisAngle(0.0, 1.0, 0.0, @as(f32, @floatFromInt(ry)) * rad_per_unit);
    const qz = rotor.fromAxisAngle(0.0, 0.0, 1.0, @as(f32, @floatFromInt(rz)) * rad_per_unit);
    // active rotation R = Rz * Ry * Rx (fixed-axis X then Y then Z)
    const q = rotor.compose(qz, rotor.compose(qy, qx));
    drawq_plane.append(s, kind, .{
        .cx = fx,
        .cy = fy,
        .cz = fz,
        .r = @sqrt(ax * ax + ay * ay + az * az),
        .rgba = @as(u32, @bitCast(rgba)),
        .token = 0,
        .flags = 0,
        .qx = q[1],
        .qy = q[2],
        .qz = q[3],
        .qw = q[0],
        .p0 = 1.0 / ax,
        .p1 = 1.0 / ay,
        .p2 = 1.0 / az,
        .p3 = 0,
    });
}

// ---- A2: the 3D collision world opcodes ------------------------------------
// The VM (runtime/src/vm.zig), the C backend, the LLVM backend and the wasm
// twin all call these leaves. Arguments arrive as raw VM i32 cells: f32
// arguments are IEEE bit patterns, a rotor is (global array id, offset) over
// four Q24.8 cells in quat_aa order (x,y,z,w). Output arrays hold seven f32
// cells; a miss/out-of-range sentinel id is -1.0.

inline fn physF32(v: i32) f32 {
    return @bitCast(v);
}

inline fn physCellAddr(id: u32, idx: i32) u32 {
    return c.arr_base[id] + c.arrIndex(id, idx) * 4;
}

fn physReadRotor(aid_raw: i32, off: i32) ?[4]f32 {
    const id: u32 = @as(u32, @bitCast(aid_raw)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return null;
    var cell: [4]f32 = undefined;
    var k: i32 = 0;
    while (k < 4) : (k += 1) {
        const raw: i32 = @bitCast(c.rd32(physCellAddr(id, off +% k)));
        const f = @as(f32, @floatFromInt(raw)) / 256.0;
        if (!std.math.isFinite(f)) return null;
        cell[@intCast(k)] = f;
    }
    // cart cells are (x,y,z,w); phys3d's rotor.Rotor is (w,x,y,z)
    return .{ cell[3], cell[0], cell[1], cell[2] };
}

fn physWrite7(out_arr: i32, off: i32, vals: [7]f32) void {
    const id: u32 = @as(u32, @bitCast(out_arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) {
        @import("phys3d.zig").markBad();
        return;
    }
    var k: i32 = 0;
    while (k < 7) : (k += 1) {
        c.wr32(physCellAddr(id, off +% k), @bitCast(vals[@intCast(k)]));
    }
}

pub fn lila_phys_reset() callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").reset();
}

/// B1 texture atlas leaves (shared by interpreter, AOT C and LLVM).
pub fn lila_tex_set(tile: i32, src: i32, off: i32, w: i32, h: i32) callconv(.c) void {
    @import("texatlas.zig").setTile(tile, src, off, w, h);
}

pub fn lila_mesh_tile(verts: i32, tile: i32, repeat: i32) callconv(.c) void {
    @import("texatlas.zig").bindMaterial(verts, tile, repeat);
}

/// Slice C1 dynamic text leaves (shared by interpreter, AOT C and LLVM).
pub fn lila_str_set(id: i32, src: i32, off: i32, len: i32) callconv(.c) void {
    @import("strings.zig").set(id, src, off, len);
}

pub fn lila_str_append(id: i32, src: i32, off: i32, len: i32) callconv(.c) void {
    @import("strings.zig").append(id, src, off, len);
}

pub fn lila_str_clear(id: i32) callconv(.c) void {
    @import("strings.zig").clear(id);
}

pub fn lila_str_int(id: i32, value: i32, slot: i32, width: i32) callconv(.c) void {
    @import("strings.zig").putInt(id, value, slot, width);
}

/// Slice D1 deterministic mixer leaves (shared by interpreter, AOT C and LLVM).
pub fn lila_audio_reset() callconv(.c) void {
    @import("audio.zig").d1Reset();
}

pub fn lila_audio_load(id: i32, src: i32, off: i32, len: i32, rate: i32) callconv(.c) void {
    @import("audio.zig").d1Load(id, src, off, len, rate);
}

pub fn lila_audio_play(sample: i32, gain: i32, pan: i32, loop: i32) callconv(.c) i32 {
    return @import("audio.zig").d1Play(sample, gain, pan, loop);
}

pub fn lila_audio_stop(voice: i32) callconv(.c) void {
    @import("audio.zig").d1Stop(voice);
}

pub fn lila_audio_gain(voice: i32, gain: i32) callconv(.c) void {
    @import("audio.zig").d1Gain(voice, gain);
}

pub fn lila_audio_mix(frames: i32) callconv(.c) void {
    @import("audio.zig").d1Mix(frames);
}

pub fn lila_audio_play_at(sample: i32, gain: i32, pan: i32, loop: i32, x: i32, y: i32, z: i32, occlude: i32) callconv(.c) i32 {
    return @import("audio.zig").d2PlayAt(sample, gain, pan, loop, x, y, z, occlude);
}

pub fn lila_audio_listener(px: i32, py: i32, pz: i32, fx: i32, fy: i32, fz: i32, rx: i32, ry: i32, rz: i32) callconv(.c) void {
    @import("audio.zig").d2SetListener(px, py, pz, fx, fy, fz, rx, ry, rz);
}

/// Slice E1: soft-shadow config leaves (module state outside c.mem).
pub fn lila_light_radius(raw: i32) callconv(.c) void {
    @import("softshadow.zig").setLightRadiusRaw(raw);
}

pub fn lila_shadow_pcss(on: i32) callconv(.c) void {
    @import("softshadow.zig").setPcss(on);
}

pub fn lila_shadow_casters(on: i32) callconv(.c) void {
    @import("softshadow.zig").setCasters(on);
}

pub fn lila_phys_add_box(cx: i32, cy: i32, cz: i32, hx: i32, hy: i32, hz: i32, q: i32, qoff: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    const r = physReadRotor(q, qoff) orelse {
        phys.markBad();
        return;
    };
    phys.cartAddBox(phys.vec3(physF32(cx), physF32(cy), physF32(cz)), phys.vec3(physF32(hx), physF32(hy), physF32(hz)), r);
}

pub fn lila_phys_add_sphere(cx: i32, cy: i32, cz: i32, r: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").cartAddSphere(.{ .x = physF32(cx), .y = physF32(cy), .z = physF32(cz) }, physF32(r));
}

pub fn lila_phys_add_capsule(ax: i32, ay: i32, az: i32, bx: i32, by: i32, bz: i32, r: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").cartAddCapsule(
        .{ .x = physF32(ax), .y = physF32(ay), .z = physF32(az) },
        .{ .x = physF32(bx), .y = physF32(by), .z = physF32(bz) },
        physF32(r),
    );
}

pub fn lila_phys_overlap(cx: i32, cy: i32, cz: i32, r: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    return @import("phys3d.zig").cartOverlap(.{ .x = physF32(cx), .y = physF32(cy), .z = physF32(cz) }, physF32(r));
}

pub fn lila_phys_hit(out_arr: i32, off: i32, index: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    if (phys.cartHit(index)) |h| {
        physWrite7(out_arr, off, .{
            @floatFromInt(h.id),
            h.aabb_min.x, h.aabb_min.y, h.aabb_min.z,
            h.aabb_max.x, h.aabb_max.y, h.aabb_max.z,
        });
    } else {
        physWrite7(out_arr, off, .{ phys.CART_ID_NONE, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 });
    }
}

pub fn lila_phys_ray(ox: i32, oy: i32, oz: i32, dx: i32, dy: i32, dz: i32, maxd: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    const t = @import("phys3d.zig").cartRay(
        .{ .x = physF32(ox), .y = physF32(oy), .z = physF32(oz) },
        .{ .x = physF32(dx), .y = physF32(dy), .z = physF32(dz) },
        physF32(maxd),
    );
    return @bitCast(t);
}

pub fn lila_phys_ray_hit(out_arr: i32, off: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    if (phys.cartRayHit()) |h| {
        physWrite7(out_arr, off, .{
            @floatFromInt(h.id),
            h.point.x, h.point.y, h.point.z,
            h.normal.x, h.normal.y, h.normal.z,
        });
    } else {
        physWrite7(out_arr, off, .{ phys.CART_ID_NONE, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 });
    }
}

pub fn lila_phys_status() callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    return @import("phys3d.zig").cartStatus();
}

// ---- A3: dynamic bodies ----------------------------------------------------
fn physWrite3(out_arr: i32, off: i32, vals: [3]f32) void {
    const id: u32 = @as(u32, @bitCast(out_arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) {
        @import("phys3d.zig").markBad();
        return;
    }
    var k: i32 = 0;
    while (k < 3) : (k += 1) {
        c.wr32(physCellAddr(id, off +% k), @bitCast(vals[@intCast(k)]));
    }
}

pub fn lila_phys_gravity(x: i32, y: i32, z: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").cartSetGravity(.{ .x = physF32(x), .y = physF32(y), .z = physF32(z) });
}

pub fn lila_phys_add_body_box(cx: i32, cy: i32, cz: i32, hx: i32, hy: i32, hz: i32, q: i32, qoff: i32, mass: i32, rest: i32, fric: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    const r = physReadRotor(q, qoff) orelse {
        phys.markBad();
        return -1;
    };
    return phys.cartAddBodyBox(
        phys.vec3(physF32(cx), physF32(cy), physF32(cz)),
        phys.vec3(physF32(hx), physF32(hy), physF32(hz)),
        r,
        physF32(mass),
        physF32(rest),
        physF32(fric),
    );
}

pub fn lila_phys_add_body_sphere(cx: i32, cy: i32, cz: i32, r: i32, mass: i32, rest: i32, fric: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    return @import("phys3d.zig").cartAddBodySphere(
        .{ .x = physF32(cx), .y = physF32(cy), .z = physF32(cz) },
        physF32(r),
        physF32(mass),
        physF32(rest),
        physF32(fric),
    );
}

pub fn lila_phys_add_body_capsule(ax: i32, ay: i32, az: i32, bx: i32, by: i32, bz: i32, r: i32, mass: i32, rest: i32, fric: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    return @import("phys3d.zig").cartAddBodyCapsule(
        .{ .x = physF32(ax), .y = physF32(ay), .z = physF32(az) },
        .{ .x = physF32(bx), .y = physF32(by), .z = physF32(bz) },
        physF32(r),
        physF32(mass),
        physF32(rest),
        physF32(fric),
    );
}

pub fn lila_phys_add_body_aabb(cx: i32, cy: i32, cz: i32, hx: i32, hy: i32, hz: i32, mass: i32, rest: i32, fric: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    return @import("phys3d.zig").cartAddBodyAabb(
        .{ .x = physF32(cx), .y = physF32(cy), .z = physF32(cz) },
        .{ .x = physF32(hx), .y = physF32(hy), .z = physF32(hz) },
        physF32(mass),
        physF32(rest),
        physF32(fric),
    );
}

pub fn lila_phys_set_body_vel(id: i32, vx: i32, vy: i32, vz: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").cartSetBodyVel(id, .{ .x = physF32(vx), .y = physF32(vy), .z = physF32(vz) });
}

pub fn lila_phys_get_body_pos(id: i32, out_arr: i32, off: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    if (phys.cartBodyPos(id)) |p| {
        physWrite3(out_arr, off, .{ p.x, p.y, p.z });
    } else {
        physWrite3(out_arr, off, .{ phys.BODY_MISS_F32, phys.BODY_MISS_F32, phys.BODY_MISS_F32 });
    }
}

pub fn lila_phys_get_body_vel(id: i32, out_arr: i32, off: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    if (phys.cartBodyVel(id)) |v| {
        physWrite3(out_arr, off, .{ v.x, v.y, v.z });
    } else {
        physWrite3(out_arr, off, .{ phys.BODY_MISS_F32, phys.BODY_MISS_F32, phys.BODY_MISS_F32 });
    }
}

pub fn lila_phys_body_grounded(id: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    return @import("phys3d.zig").cartBodyGrounded(id);
}

fn physWrite4(out_arr: i32, off: i32, vals: [4]f32) void {
    const id: u32 = @as(u32, @bitCast(out_arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) {
        @import("phys3d.zig").markBad();
        return;
    }
    var k: i32 = 0;
    while (k < 4) : (k += 1) {
        c.wr32(physCellAddr(id, off +% k), @bitCast(vals[@intCast(k)]));
    }
}

pub fn lila_phys_set_body_ang_vel(id: i32, wx: i32, wy: i32, wz: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").cartSetBodyAngVel(id, .{ .x = physF32(wx), .y = physF32(wy), .z = physF32(wz) });
}

pub fn lila_phys_get_body_ang_vel(id: i32, out_arr: i32, off: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    if (phys.cartBodyAngVel(id)) |w| {
        physWrite3(out_arr, off, .{ w.x, w.y, w.z });
    } else {
        physWrite3(out_arr, off, .{ phys.BODY_MISS_F32, phys.BODY_MISS_F32, phys.BODY_MISS_F32 });
    }
}

pub fn lila_phys_get_body_rot(id: i32, out_arr: i32, off: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    if (phys.cartBodyRot(id)) |q| {
        // cells are (x, y, z, w), matching the rotor layout add_body_box reads.
        physWrite4(out_arr, off, .{ q[1], q[2], q[3], q[0] });
    } else {
        physWrite4(out_arr, off, .{ phys.BODY_MISS_F32, phys.BODY_MISS_F32, phys.BODY_MISS_F32, phys.BODY_MISS_F32 });
    }
}

pub fn lila_phys_apply_impulse(id: i32, ix: i32, iy: i32, iz: i32, px: i32, py: i32, pz: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").cartApplyImpulse(
        id,
        .{ .x = physF32(ix), .y = physF32(iy), .z = physF32(iz) },
        .{ .x = physF32(px), .y = physF32(py), .z = physF32(pz) },
    );
}

pub fn lila_phys_apply_torque_impulse(id: i32, tx: i32, ty: i32, tz: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    @import("phys3d.zig").cartApplyTorqueImpulse(id, .{ .x = physF32(tx), .y = physF32(ty), .z = physF32(tz) });
}

pub fn lila_phys_set_solver(iterations: i32, slop: i32, threshold: i32) callconv(.c) void {
    if (comptime !bridge_phys3d) unreachable;
    _ = @import("phys3d.zig").cartSetSolver(iterations, physF32(slop), physF32(threshold));
}

pub fn lila_phys_step(dt: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    return @import("phys3d.zig").cartStep(physF32(dt));
}

pub fn lila_phys_add_joint(kind: i32, a: i32, b: i32,
    ax: i32, ay: i32, az: i32, bx: i32, by: i32, bz: i32,
    ux: i32, uy: i32, uz: i32, lower: i32, upper: i32,
    motor_speed: i32, motor_force: i32, stiffness: i32, damping: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    return phys.cartAddJoint(kind, a, b,
        .{ .x = physF32(ax), .y = physF32(ay), .z = physF32(az) },
        .{ .x = physF32(bx), .y = physF32(by), .z = physF32(bz) },
        .{ .x = physF32(ux), .y = physF32(uy), .z = physF32(uz) },
        physF32(lower), physF32(upper), physF32(motor_speed), physF32(motor_force),
        physF32(stiffness), physF32(damping));
}

pub fn lila_phys_joint_read(id: i32, out_arr: i32, off: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    var v: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 };
    const ok = phys.cartJointRead(id, &v);
    physWrite4(out_arr, off, v);
    return if (ok) 0 else -1;
}

pub fn lila_phys_add_trigger(x: i32, y: i32, z: i32, hx: i32, hy: i32, hz: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    return phys.cartAddTrigger(
        .{ .x = physF32(x), .y = physF32(y), .z = physF32(z) },
        .{ .x = physF32(hx), .y = physF32(hy), .z = physF32(hz) });
}

pub fn lila_phys_trigger_read(id: i32, out_arr: i32, off: i32) callconv(.c) i32 {
    if (comptime !bridge_phys3d) unreachable;
    const phys = @import("phys3d.zig");
    var v: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 };
    const ok = phys.cartTriggerRead(id, &v);
    physWrite4(out_arr, off, v);
    return if (ok) 0 else -1;
}

// ---- Slice 8b: runtime NavMesh path finding / following ----
pub fn lila_nav_load(cols: i32, rows: i32, ox: i32, oz: i32, cell: i32, radius: i32, height: i32, slope: i32, n: i32, cells_arr: i32, state_arr: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").NAVMESH) {
        return @import("navmesh.zig").load(cols, rows, ox, oz, cell, radius, height, slope, n, cells_arr, state_arr);
    }
    return -1;
}

pub fn lila_nav_agent_init(id: i32, x: i32, z: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").NAVMESH) return @import("navmesh.zig").agentInit(id, x, z);
    return -1;
}

pub fn lila_nav_set_goal(id: i32, x: i32, z: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").NAVMESH) return @import("navmesh.zig").setGoal(id, x, z);
    return -1;
}

pub fn lila_nav_path_len(id: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").NAVMESH) return @import("navmesh.zig").pathLen(id);
    return -1;
}

pub fn lila_nav_agent_read(id: i32, k: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").NAVMESH) return @import("navmesh.zig").agentRead(id, k);
    return -1;
}

pub fn lila_nav_avoid_step() callconv(.c) i32 {
    if (comptime @import("engine_config.zig").NAVMESH) return @import("navmesh.zig").avoidStep();
    return -1;
}

// ---- Slice 9: skeletal blending and 2-bone IK ----
pub fn lila_skel_load(data_arr: i32, state_arr: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").SKEL_ANIM) return @import("skel.zig").load(data_arr, state_arr);
    return -1;
}

pub fn lila_skel_step(mode: i32, ca: i32, cb: i32, w: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").SKEL_ANIM) return @import("skel.zig").skelStep(mode, ca, cb, w);
    return -1;
}

pub fn lila_ik_two_bone(root: i32, mid: i32, end: i32, tx: i32, ty: i32, tz: i32, w: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").SKEL_ANIM) return @import("skel.zig").ikTwoBone(root, mid, end, tx, ty, tz, w);
    return -1;
}

// ---- Slice 10: baked glTF mesh load/transform ----
pub fn lila_gltf_load(data_arr: i32, state_arr: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").GLTF_MESH) return @import("gltfmesh.zig").load(data_arr, state_arr);
    return -1;
}

// ---- Slice 13b: auto-tile TileMap load / collision query / tile draw ----
pub fn lila_tile_load(data_arr: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").TILEMAP) return @import("tilemap.zig").load(data_arr);
    return 0;
}

pub fn lila_tile_solid_at(x: i32, y: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").TILEMAP) return @import("tilemap.zig").solidAt(x, y);
    return 0;
}

pub fn lila_tile_draw(ox: i32, oy: i32, rgba: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").TILEMAP) return @import("tilemap.zig").draw(ox, oy, rgba);
    return 0;
}

// ---- Slice 13c: 2D particle emitter registration (drawq emitter form) ----
pub fn lila_emitter_setup(x: i32, y: i32, dir: i32, spread: i32, speed: i32, rate: i32, life: i32, size0: i32, size1: i32, col0: i32, col1: i32, grav: i32, max_count: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").PARTICLES) return @import("particles.zig").setup(x, y, dir, spread, speed, rate, life, size0, size1, col0, col1, grav, max_count);
    return 0;
}

// ---- Slice 14a: 48 kHz mixer / buses / voices (AUDIO knob) ----
pub fn lila_audio14_clip_load(clip: i32, data_arr: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").AUDIO) return @import("audio.zig").audioClipLoad(clip, data_arr);
    return 0;
}
pub fn lila_audio14_bus(bus: i32, gain: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").AUDIO) return @import("audio.zig").audioBus(bus, gain);
    return 0;
}
pub fn lila_audio14_play(bus: i32, clip: i32, gain: i32, loop: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").AUDIO) return @import("audio.zig").audioPlay(bus, clip, gain, loop);
    return -1;
}
pub fn lila_audio14_stop(voice: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").AUDIO) return @import("audio.zig").audioStop(voice);
    return 0;
}
// Slice 14b: per-bus DSP effects (AUDIO + AUDIO_FX knobs). Selector 33/34.
pub fn lila_audio14_fx_add(bus: i32, kind: i32, p0: i32, p1: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").AUDIO and @import("engine_config.zig").AUDIO_FX) return @import("audio.zig").audioFxAdd(bus, kind, p0, p1);
    return 0;
}
pub fn lila_audio14_fx_clear(bus: i32) callconv(.c) i32 {
    if (comptime @import("engine_config.zig").AUDIO and @import("engine_config.zig").AUDIO_FX) return @import("audio.zig").audioFxClear(bus);
    return 0;
}

// ---- Slice 14c-1: Ogg container reader (OGG knob, default off) ----
// The export exists only when OGG is true. With OGG off, no symbol and no
// ogg.zig code reach the Wasm image (unreferenced function is not analyzed).
comptime {
    if (@import("engine_config.zig").OGG) {
        @export(&@import("ogg.zig").abiProbe, .{ .name = "lila_ogg_probe" });
    }
    // Slice 14d-1: Opus header/TOC parse export (OPUS knob, default off).
    // Off links no opus.zig code and exports no symbol.
    if (@import("engine_config.zig").OPUS) {
        @export(&@import("opus.zig").abiProbe, .{ .name = "lila_opus_probe" });
    }
    // Slice 14c-2: Vorbis PCM decode exports are native-only. With OGG off a
    // native stub keeps AOT link closure happy and returns -1 without touching
    // the decoder source; the Wasm image stays byte-identical (14c-1 pins).
    if (!@import("builtin").cpu.arch.isWasm()) {
        if (@import("engine_config.zig").OGG) {
            _ = @import("vorbis_rt.zig");
        } else {
            const Stub = struct {
                fn decode(data_arr: i32) callconv(.c) i32 { _ = data_arr; return -1; }
                fn setPath(ptr: [*]const u8, len: i32) callconv(.c) void { _ = ptr; _ = len; }
            };
            @export(&Stub.decode, .{ .name = "lila_ogg_decode_load" });
            @export(&Stub.setPath, .{ .name = "lila_ogg_set_out_path" });
        }
    }
}

// ---- v11 ARRAYS (the interpreter's exact mask/mod indexing) -----------------
// v23.5: element addressing scales by c.arr_wide[id] (1 cell, or 2 for f64
// arrays). The 64-bit helpers below move the (lo, hi) pair as ONE u64 —
// the AOT emitters pick the 64-bit form for f64 arrays (statically typed)
// and the 32-bit form otherwise; the schema decides the cells, so the two
// views can never disagree.

pub fn lila_ld_garr(arr: i32, idx: i32) callconv(.c) i32 {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return 0;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    return @bitCast(c.rd32(c.garrElem(id, i)));
}

pub fn lila_st_garr(arr: i32, idx: i32, value: i32) callconv(.c) void {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    c.wr32(c.garrElem(id, i), @bitCast(value));
}

/// v23.5: f64 global-array element as ONE u64 (hi << 32 | lo).
pub fn lila_ld_garr64(arr: i32, idx: i32) callconv(.c) u64 {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return 0;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    return c.loadWide(.{ .words = .{ .lo = c.garrElem(id, i), .hi = c.garrElem(id, i + 1) } });
}

pub fn lila_st_garr64(arr: i32, idx: i32, v: u64) callconv(.c) void {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    c.storeWide(.{ .words = .{ .lo = c.garrElem(id, i), .hi = c.garrElem(id, i + 1) } }, v);
}

/// Entity-array access takes the packed HANDLE directly (the C body loads
/// it from its frame local, exactly like the handler reads the slot).
pub fn lila_ld_earr(handle: i32, arr: i32, idx: i32) callconv(.c) i32 {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] == 0xFF) return 0;
    const h: u32 = @bitCast(handle);
    const t: u32 = c.arr_ent[id];
    const sidx = h & 0xFFFFF;
    const gen = (h >> 20) & 0xFFF;
    if (sidx >= c.maxLive(t) or ent.genOf(t, sidx) != gen or !ent.isAlive(t, sidx)) return 0;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    return @bitCast(c.rd32(c.earrRow(id, sidx) + i * 4));
}

pub fn lila_st_earr(handle: i32, arr: i32, idx: i32, value: i32) callconv(.c) void {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] == 0xFF) return;
    const h: u32 = @bitCast(handle);
    const t: u32 = c.arr_ent[id];
    const sidx = h & 0xFFFFF;
    const gen = (h >> 20) & 0xFFF;
    if (sidx >= c.maxLive(t) or ent.genOf(t, sidx) != gen or !ent.isAlive(t, sidx)) return;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    c.wr32(c.earrRow(id, sidx) + i * 4, @bitCast(value));
}

/// v23.5: f64 entity-array element as ONE u64 (hi << 32 | lo).
pub fn lila_ld_earr64(handle: i32, arr: i32, idx: i32) callconv(.c) u64 {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] == 0xFF) return 0;
    const h: u32 = @bitCast(handle);
    const t: u32 = c.arr_ent[id];
    const sidx = h & 0xFFFFF;
    const gen = (h >> 20) & 0xFFF;
    if (sidx >= c.maxLive(t) or ent.genOf(t, sidx) != gen or !ent.isAlive(t, sidx)) return 0;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    return c.loadWide(.{ .words = .{ .lo = c.earrRow(id, sidx) + i * 4, .hi = c.earrRow(id, sidx) + (i + 1) * 4 } });
}

pub fn lila_st_earr64(handle: i32, arr: i32, idx: i32, v: u64) callconv(.c) void {
    const id: u32 = @as(u32, @bitCast(arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] == 0xFF) return;
    const h: u32 = @bitCast(handle);
    const t: u32 = c.arr_ent[id];
    const sidx = h & 0xFFFFF;
    const gen = (h >> 20) & 0xFFF;
    if (sidx >= c.maxLive(t) or ent.genOf(t, sidx) != gen or !ent.isAlive(t, sidx)) return;
    const i = c.arrIndex(id, @bitCast(idx)) * c.arr_wide[id];
    c.storeWide(.{ .words = .{ .lo = c.earrRow(id, sidx) + i * 4, .hi = c.earrRow(id, sidx) + (i + 1) * 4 } }, v);
}

// ---- v21 sort + dicts + ray + astar ------------------------------------------

pub fn lila_psort(pool: i32, pfield: i32, dir: i32) callconv(.c) void {
    vm21.psort(@as(u32, @bitCast(pool)) & 0xFF, @as(u32, @bitCast(pfield)) & 0xFFFF, @as(u32, @bitCast(dir)) & 0xFF);
}

pub fn lila_m_put(dict: i32, key: i32, value: i32) callconv(.c) void {
    vm21.mapPut(@as(u32, @bitCast(dict)) & 0xFF, @as(u32, @bitCast(key)), @as(u32, @bitCast(value)));
}

pub fn lila_m_get(dict: i32, key: i32) callconv(.c) i32 {
    return @bitCast(vm21.mapGet(@as(u32, @bitCast(dict)) & 0xFF, @as(u32, @bitCast(key))));
}

pub fn lila_m_del(dict: i32, key: i32) callconv(.c) void {
    vm21.mapDel(@as(u32, @bitCast(dict)) & 0xFF, @as(u32, @bitCast(key)));
}

pub fn lila_m_len(dict: i32) callconv(.c) i32 {
    const d: u32 = @as(u32, @bitCast(dict)) & 0xFF;
    if (d < c.n_dicts) return @bitCast(c.rd32(c.dict_base[d]));
    return 0;
}

/// Next live dict key from `cursor` (or -1). VALUE and NEXT CURSOR are
/// stashed at the engine's MN registers — read them with lila_m_next_v/_c
/// (exactly what the interpreter's OP_M_NEXTV / OP_M_NEXTC do).
pub fn lila_m_next(dict: i32, cursor: i32) callconv(.c) i32 {
    return vm22.mnext(@as(u32, @bitCast(dict)) & 0xFF, @as(u32, @bitCast(cursor)));
}

pub fn lila_m_next_v() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_MN_VAL));
}

pub fn lila_m_next_c() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_MN_CUR));
}

/// DDA raycast through a grid array. Returns the hit distance in fixed point
/// (or maxd when nothing hit); hit cell packs into lila_ray_x()/_y().
pub fn lila_ray(grid: i32, gw: i32, gh: i32, x: i32, y: i32, ang: i32, maxd: i32) callconv(.c) i32 {
    return vm21.ray(@as(u32, @bitCast(grid)) & 0xFF, gw, gh, x, y, ang, maxd);
}

pub fn lila_ray_x() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_RAY_CELL) >> 16);
}

pub fn lila_ray_y() callconv(.c) i32 {
    return @bitCast(c.rd32(c.ADDR_RAY_CELL) & 0xFFFF);
}

pub fn lila_astar(grid: i32, path: i32, gw: i32, gh: i32, sx: i32, sy: i32, tx: i32, ty: i32) callconv(.c) i32 {
    return vm21.astar(@as(u32, @bitCast(grid)) & 0xFF, @as(u32, @bitCast(path)) & 0xFF, gw, gh, sx, sy, tx, ty);
}

// ---- v22 queues / stacks / arrays / noise (ring + plane ops) -----------------

pub fn lila_qpush(arr: i32, value: i32) callconv(.c) void {
    vm22.qpush(@as(u32, @bitCast(arr)) & 0xFF, @as(u32, @bitCast(value)));
}

pub fn lila_qpop(arr: i32) callconv(.c) i32 {
    return @bitCast(vm22.qpop(@as(u32, @bitCast(arr)) & 0xFF));
}

pub fn lila_qlen(arr: i32) callconv(.c) i32 {
    return @intCast(vm22.ringLen(@as(u32, @bitCast(arr)) & 0xFF));
}

pub fn lila_spush(arr: i32, value: i32) callconv(.c) void {
    vm22.spush(@as(u32, @bitCast(arr)) & 0xFF, @as(u32, @bitCast(value)));
}

pub fn lila_spop(arr: i32) callconv(.c) i32 {
    return @bitCast(vm22.spop(@as(u32, @bitCast(arr)) & 0xFF));
}

pub fn lila_slen(arr: i32) callconv(.c) i32 {
    return @intCast(vm22.ringLen(@as(u32, @bitCast(arr)) & 0xFF));
}

pub fn lila_speek(arr: i32) callconv(.c) i32 {
    return @bitCast(vm22.speek(@as(u32, @bitCast(arr)) & 0xFF));
}

pub fn lila_afill(arr: i32, value: i32) callconv(.c) void {
    vm22.afill(@as(u32, @bitCast(arr)) & 0xFF, @as(u32, @bitCast(value)));
}

pub fn lila_acopy(dst: i32, src: i32, n: i32) callconv(.c) void {
    vm22.acopy(@as(u32, @bitCast(dst)) & 0xFF, @as(u32, @bitCast(src)) & 0xFF, n);
}

pub fn lila_ashuf(arr: i32, n: i32) callconv(.c) void {
    vm22.ashuffle(@as(u32, @bitCast(arr)) & 0xFF, n);
}

pub fn lila_afind(arr: i32, value: i32) callconv(.c) i32 {
    return vm22.afind(@as(u32, @bitCast(arr)) & 0xFF, @as(u32, @bitCast(value)));
}

pub fn lila_acount(arr: i32, value: i32) callconv(.c) i32 {
    return @intCast(vm22.acount(@as(u32, @bitCast(arr)) & 0xFF, @as(u32, @bitCast(value))));
}

pub fn lila_noise1(t: i32) callconv(.c) i32 {
    return vm22.noise1(t);
}

pub fn lila_noise2(x: i32, y: i32) callconv(.c) i32 {
    return vm22.noise2(x, y);
}

// ---- v20 f32 software-IEEE ops (v69: routed to ffast.zig, the ONE float
// surface — the shipped engine carries no softfloat; opaque calls, so no
// host compiler flag can reassociate or contract them — see
// test_fassoc.zig for the ordering proof) ---------------

// THE CANON LAW AT THE C BOUNDARY. Every vm.zig f32 handler is
// `push(@bitCast(c.canonF32(@bitCast(ff.<op>(...)))))`: ffast folds NaN
// payloads, and canonF32 additionally folds -0.0 to +0.0. The leaves below
// must apply the SAME fold or the AOT tier can store a bit the interpreter
// never stores — the exact divergence `demo/test_fassoc_fixture.lila`
// caught at frame 6 (`negz = -1.0f * 0.0f` was -0 under AOT, +0 under the
// interpreter, and `1.0f / negz < 0.0f` then flipped cmp by 32).

pub fn lila_f32_add(a: u32, b: u32) callconv(.c) u32 {
    return c.canonF32(ff.add(a, b));
}

pub fn lila_f32_sub(a: u32, b: u32) callconv(.c) u32 {
    return c.canonF32(ff.sub(a, b));
}

pub fn lila_f32_mul(a: u32, b: u32) callconv(.c) u32 {
    return c.canonF32(ff.mul(a, b));
}

pub fn lila_f32_div(a: u32, b: u32) callconv(.c) u32 {
    return c.canonF32(ff.div(a, b));
}

// v93 slice 6: the fused multiply-add leaf. Every backend (interpreter,
// the AOT C inline arm, the AOT LLVM arm, wasm) reaches these SAME bits.
pub fn lila_f32_fma(a: u32, b: u32, z: u32) callconv(.c) u32 {
    return c.canonF32(ff.fma(a, b, z));
}

pub fn lila_f32_sqrt(a: u32) callconv(.c) u32 {
    return c.canonF32(ff.sqrt(a));
}

pub fn lila_f32_eq(a: u32, b: u32) callconv(.c) i32 {
    return @intFromBool(ff.eq(a, b));
}

/// IEEE unordered: NaN != everything (the interpreter's convention).
pub fn lila_f32_ne(a: u32, b: u32) callconv(.c) i32 {
    return if (ff.eq(a, b)) 0 else 1;
}

pub fn lila_f32_lt(a: u32, b: u32) callconv(.c) i32 {
    return @intFromBool(ff.lt(a, b));
}

pub fn lila_f32_gt(a: u32, b: u32) callconv(.c) i32 {
    return @intFromBool(ff.lt(b, a));
}

pub fn lila_f32_le(a: u32, b: u32) callconv(.c) i32 {
    return @intFromBool(ff.le(a, b));
}

pub fn lila_f32_ge(a: u32, b: u32) callconv(.c) i32 {
    return @intFromBool(ff.le(b, a));
}

pub fn lila_i2f32(v: i32) callconv(.c) u32 {
    return c.canonF32(ff.fromI32(v)); // vm.zig OP_I2F32 wraps the same way
}

pub fn lila_f322i(f: u32) callconv(.c) i32 {
    return ff.toI32(f);
}

pub fn lila_fix2f32(q: i32) callconv(.c) u32 {
    return c.canonF32(ff.fromFix(q)); // vm.zig OP_FIX2F32 wraps the same way
}

pub fn lila_f322fix(f: u32) callconv(.c) i32 {
    return ff.toFix(f);
}

// F1: the 0xFE11 MATH_EXT family bridge leaves (f32). Every one applies
// canonF32 exactly like the vm.zig handler so interpreter and AOT store the
// same bits. They resolve through ffast.zig (locked hardware by default,
// softfloat oracle with fp_native=0).
pub fn lila_f32_min(a: u32, b: u32) callconv(.c) u32 {
    return c.canonF32(@bitCast(ff.fmin(@bitCast(a), @bitCast(b))));
}
pub fn lila_f32_max(a: u32, b: u32) callconv(.c) u32 {
    return c.canonF32(@bitCast(ff.fmax(@bitCast(a), @bitCast(b))));
}
pub fn lila_f32_abs(a: u32) callconv(.c) u32 {
    return c.canonF32(@bitCast(ff.fabs32(@bitCast(a))));
}
pub fn lila_f32_floor(a: u32) callconv(.c) u32 {
    return c.canonF32(@bitCast(ff.ffloor(@bitCast(a))));
}
pub fn lila_f32_ceil(a: u32) callconv(.c) u32 {
    return c.canonF32(@bitCast(ff.fceil(@bitCast(a))));
}
pub fn lila_f32_trunc(a: u32) callconv(.c) u32 {
    return c.canonF32(@bitCast(ff.ftrunc(@bitCast(a))));
}
pub fn lila_f32_round(a: u32) callconv(.c) u32 {
    return c.canonF32(@bitCast(ff.fround(@bitCast(a))));
}

/// v23.6: schema-width-aware ENTITY field access for the AOT path — an
/// f64 field (tf bits > 32) moves a (lo, hi) pair, like LD/ST_ENT.
pub fn lila_ent_field64(handle: i32, tf: i32) callconv(.c) u64 {
    return ent.fieldLoad64(@intCast(@as(u32, @bitCast(tf)) & 0xFFFF), @bitCast(handle));
}
pub fn lila_ent_set_field64(handle: i32, tf: i32, v: u64) callconv(.c) void {
    ent.fieldStore64(@intCast(@as(u32, @bitCast(tf)) & 0xFFFF), @bitCast(handle), v);
}

/// v23.6: schema-width-aware global access for the AOT path — an f64
/// global (tf bits > 32) moves a (lo, hi) cell pair exactly like the
/// interpreter's OP_LD_GLBL/OP_ST_GLBL (ent.globalLoad64/Store64).
pub fn lila_global_read64(tf: u32) callconv(.c) u64 {
    return ent.globalLoad64(tf);
}
pub fn lila_global_write64(tf: u32, v: u64) callconv(.c) void {
    ent.globalStore64(tf, v);
}

// ---------------- v23.7: whole-vector row pointers (tag-7 vec4fixed) -------
//
// A vec4fixed field is FOUR 32-bit bit-planes at off + 32k bits; the layout
// guarantees off % 128 == 0, so the four lanes are one 16-BYTE window at
// `row_base + off/8` and a whole-vector load/store is a single SIMD move
// (movdqu / <4 x i32> — unaligned is REQUIRED: the row base itself carries
// no alignment promise). The helpers NEVER return null: a live field yields
// the row bytes; a stale/dead/out-of-registry access yields a per-thread
// 16-byte scratch RE-ZEROED on that call. Both backends therefore emit an
// unconditional move —
//   LD: reads 16 zero bytes        = the interpreter's stale contract
//       (fieldLoad128 zeroes every lane)
//   ST: writes 16 bytes to scratch = a discarded no-op
//       (fieldStore128's stale contract)
// — with no branch in the generated code. The scratch is consumed
// immediately by the one instruction that requested it, so re-zeroing on
// every stale call keeps LD-after-ST reads correct; threadlocal keeps
// parallel workers off each other's scratch, and the scratch never enters
// hashed memory (determinism untouched).
//
// v25: the *_wr twins mark the target page dirty for the incremental chain
// hash BEFORE handing the pointer out — compiled stores through a raw
// pointer are invisible to the write-tracking helpers, so the STORE
// emissions call these instead (loads keep the plain forms; a store to the
// stale scratch marks nothing — the scratch is not hashed memory). The
// 16B window is 16B-aligned within a >=256B-aligned block (off % 128 == 0
// and rows are rowBytes/coldBytes multiples), so one page is always
// enough — markRange covers the boundary case anyway.

threadlocal var vec_row_scratch: [16]u8 = [_]u8{0} ** 16;

inline fn vecScratch() [*]u8 {
    @memset(&vec_row_scratch, 0);
    return &vec_row_scratch;
}

/// Shared row-pointer resolution: null = stale/out-of-registry (caller
/// adapts to the scratch or the soft-land contract). Returns the flat
/// ADDRESS — the callers adapt it to the pointer form they need.
inline fn entRowAddrImpl(handle: i32, tf: i32) ?u32 {
    const t: u32 = @as(u32, @bitCast(tf)) & 0xFFFF;
    if (t >= c.n_tfs) return null;
    const te: u32 = c.tfEnt(t);
    if (te >= c.MAX_TYPES) return null; // defensive: globals carry 0xFF
    const hu: u32 = @bitCast(handle);
    const idx: u32 = hu & 0xFFFFF;
    const gen: u32 = (hu >> 20) & 0xFFF;
    if (idx >= c.MAX_ENT) return null;
    if (ent.genOf(te, idx) != gen) return null;
    if (!ent.isAlive(te, idx)) return null;
    const off: u32 = c.tfOff(t);
    const base = if (c.tfCold(t) != 0)
        ent.coldBase(te) + idx * c.coldBytes(te)
    else
        ent.denseBase(te) + idx * c.rowBytes(te);
    return base + (off >> 3);
}

/// Byte pointer of a tag-7 entity field's lane 0 (handle: gen<<20|idx).
/// LOAD form: no dirty marking.
pub fn lila_ent_row_ptr(handle: i32, tf: i32) callconv(.c) [*]u8 {
    const addr = entRowAddrImpl(handle, tf) orelse return vecScratch();
    return c.mem[addr..].ptr;
}

/// STORE form of lila_ent_row_ptr (v25): marks the target page dirty for
/// the incremental chain hash before the caller's raw store lands.
pub fn lila_ent_row_ptr_wr(handle: i32, tf: i32) callconv(.c) [*]u8 {
    const addr = entRowAddrImpl(handle, tf) orelse return vecScratch();
    c.markRange(addr, 16);
    return c.mem[addr..].ptr;
}

/// Byte pointer of a tag-7 global's lane 0 in the bit-packed globals plane.
/// LOAD form: no dirty marking.
pub fn lila_global_row_ptr(tf: i32) callconv(.c) [*]u8 {
    const t: u32 = @as(u32, @bitCast(tf)) & 0xFFFF;
    if (t >= c.n_tfs) return vecScratch();
    const off: u32 = c.tfOff(t);
    return c.mem[@import("layout.zig").addr(.globals) + (off >> 3) ..].ptr;
}

/// STORE form of lila_global_row_ptr (v25): marks the globals plane's page
/// dirty before the caller's raw store lands.
pub fn lila_global_row_ptr_wr(tf: i32) callconv(.c) [*]u8 {
    const t: u32 = @as(u32, @bitCast(tf)) & 0xFFFF;
    if (t >= c.n_tfs) return vecScratch();
    const off: u32 = c.tfOff(t);
    const addr: u32 = @import("layout.zig").addr(.globals) + (off >> 3);
    c.markRange(addr, 16);
    return c.mem[addr..].ptr;
}

// ---------------- v23.7 M3: native inline pool addressing ------------------
//
// The pool surface (PL_LEN/LD/ST/LD64/ST64/PUSH/REM) previously fell back
// to lila_interpreter_step — a fetch/decode round-trip per field access.
// These helpers are the handler bodies with the handle ALREADY dereferenced
// by the generated code (the frame-local read the handler does itself is
// one less round-trip here). Bodies mirror vm.zig verbatim: stale handles
// read 0 / write no-op; the width tests drain exactly what was pushed.

pub fn lila_pl_len(pool: i32) callconv(.c) i32 {
    const t: u32 = @as(u32, @bitCast(pool)) & 0xFF;
    return if (t < c.n_pools) @as(i32, @bitCast(c.rd32(c.pool_base[t]))) else 0;
}

pub fn lila_pl_ld(pf: i32, handle: i32) callconv(.c) i32 {
    const p: u32 = @as(u32, @bitCast(pf)) & 0xFFFF;
    const t = p >> 4;
    const f = p & 15;
    const h: u32 = @bitCast(handle);
    var v: i32 = 0;
    if (t < c.n_pools) {
        const count = c.rd32(c.pool_base[t]);
        const idx = h & 0xFFFFF;
        const gen = (h >> 20) & 0xFFF;
        if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen)
            v = @bitCast(c.rd32(c.poolFieldBase(t, f) + idx * 4));
    }
    return v; // stale handle reads 0 — the entity-field contract
}

pub fn lila_pl_st(pf: i32, handle: i32, v: i32) callconv(.c) void {
    const p: u32 = @as(u32, @bitCast(pf)) & 0xFFFF;
    const t = p >> 4;
    const f = p & 15;
    const h: u32 = @bitCast(handle);
    if (t < c.n_pools) {
        const count = c.rd32(c.pool_base[t]);
        const idx = h & 0xFFFFF;
        const gen = (h >> 20) & 0xFFF;
        if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen)
            c.wr32(c.poolFieldBase(t, f) + idx * 4, @bitCast(v));
    }
    // stale handle or bad pool: no-op (the CALLER already popped the value)
}

pub fn lila_pl_ld64(pf: i32, handle: i32) callconv(.c) u64 {
    const p: u32 = @as(u32, @bitCast(pf)) & 0xFFFF;
    const t = p >> 4;
    const f = p & 15;
    const h: u32 = @bitCast(handle);
    if (t < c.n_pools and c.pool_fw[t][f] == 2) {
        const count = c.rd32(c.pool_base[t]);
        const idx = h & 0xFFFFF;
        const gen = (h >> 20) & 0xFFF;
        if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
            // F5c: one shared wide path (lane 0 = lo, lane 1 = hi).
            return c.loadWide(.{ .words = .{
                .lo = c.poolLaneBase(t, f, 0) + idx * 4,
                .hi = c.poolLaneBase(t, f, 1) + idx * 4,
            } });
        }
    }
    return 0; // stale / wrong width: soft-land +0.0
}

pub fn lila_pl_st64(pf: i32, handle: i32, v: u64) callconv(.c) void {
    const p: u32 = @as(u32, @bitCast(pf)) & 0xFFFF;
    const t = p >> 4;
    const f = p & 15;
    const h: u32 = @bitCast(handle);
    if (t < c.n_pools and c.pool_fw[t][f] == 2) {
        const count = c.rd32(c.pool_base[t]);
        const idx = h & 0xFFFFF;
        const gen = (h >> 20) & 0xFFF;
        if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
            // F5c: one shared wide path (lane 0 = lo, lane 1 = hi).
            c.storeWide(.{ .words = .{
                .lo = c.poolLaneBase(t, f, 0) + idx * 4,
                .hi = c.poolLaneBase(t, f, 1) + idx * 4,
            } }, v);
        }
    }
}

/// v23.7 Gate 1: whole-vector pool field access (schema fw 4) — four lane
/// cells move in ONE call. Width test first: every path (live, stale,
/// wrong width) drains exactly what was pushed.
pub fn lila_pl_ld4(pf: i32, handle: i32, out: [*]i32) callconv(.c) void {
    const p: u32 = @as(u32, @bitCast(pf)) & 0xFFFF;
    const t = p >> 4;
    const f = p & 15;
    const h: u32 = @bitCast(handle);
    var lane: u32 = 0;
    while (lane < 4) : (lane += 1) out[lane] = 0;
    if (t < c.n_pools and c.pool_fw[t][f] == 4) {
        const count = c.rd32(c.pool_base[t]);
        const idx = h & 0xFFFFF;
        const gen = (h >> 20) & 0xFFF;
        if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
            // v23.7 part 3 FIX: lane l reads lane l's COLUMN (the old
            // fb+lane*4 read row idx+lane of lane 0's column).
            lane = 0;
            while (lane < 4) : (lane += 1) out[lane] = @bitCast(c.rd32(c.poolLaneBase(t, f, lane) + idx * 4));
        }
    }
}

pub fn lila_pl_st4(pf: i32, handle: i32, x: i32, y: i32, z: i32, w: i32) callconv(.c) void {
    const p: u32 = @as(u32, @bitCast(pf)) & 0xFFFF;
    const t = p >> 4;
    const f = p & 15;
    const h: u32 = @bitCast(handle);
    if (t < c.n_pools and c.pool_fw[t][f] == 4) {
        const count = c.rd32(c.pool_base[t]);
        const idx = h & 0xFFFFF;
        const gen = (h >> 20) & 0xFFF;
        if (idx < count and (c.rd16(c.poolGens(t) + idx * 2) & 0xFFF) == gen) {
            // v23.7 part 3 FIX: lane l stores into lane l's column.
            c.wr32(c.poolLaneBase(t, f, 0) + idx * 4, @bitCast(x));
            c.wr32(c.poolLaneBase(t, f, 1) + idx * 4, @bitCast(y));
            c.wr32(c.poolLaneBase(t, f, 2) + idx * 4, @bitCast(z));
            c.wr32(c.poolLaneBase(t, f, 3) + idx * 4, @bitCast(w));
        }
    }
    // stale handle or bad pool: no-op (the CALLER already popped the lanes)
}

/// OP_PL_PUSH semantics — the FUSED push+init (count check + defaults +
/// init list + count++ in one call). Runs the REAL handler with the baked
/// operands; `pc` aims the handler's iExtra read at the instruction's own
/// listed-field list (the dispatch contract: st().pc must point at the
/// instruction being executed). The handler carries the v23.7 M4 all-listed
/// fast path, so the interpreter and this path share it bit-for-bit.
pub fn lila_pl_push(st: *LilaState, pool: i32, cells: i32, nf_listed: i32, pc: u32) callconv(.c) void {
    _ = st;
    const s = vm.statePtr();
    s.pc = pc;
    vm.dispatch(c.OP_PL_PUSH, pool, cells, nf_listed, pc + 1);
}

/// OP_PL_REM semantics — swap-remove with both generation bumps; the
/// handle arrives already dereferenced from the frame local. Stale handles
/// and bad pools are no-ops (soft-land, like kill).
pub fn lila_pl_rem(handle: i32, pool: i32) callconv(.c) void {
    const h: u32 = @bitCast(handle);
    const t: u32 = @as(u32, @bitCast(pool)) & 0xFF;
    if (t >= c.n_pools) return;
    const base = c.pool_base[t];
    const count = c.rd32(base);
    const idx = h & 0xFFFFF;
    const gen = (h >> 20) & 0xFFF;
    const gens = c.poolGens(t);
    if (idx >= count or (c.rd16(gens + idx * 2) & 0xFFF) != gen) return;
    const last = count - 1;
    const nf = @as(u32, c.pool_nfields[t]);
    if (idx != last) {
        // swap-remove: the last row moves into the hole; both gens bump so
        // stale handles to either index die. Width-aware: an f64 field
        // copies both cells, a vec4fixed field all four — v23.7 part 3 FIX:
        // per-LANE columns (the old fb+lane*4 moved lane l onto row+l of
        // lane 0's column, and fw>2 fields were not moved at all here).
        var f: u32 = 0;
        while (f < nf) : (f += 1) {
            const w: u32 = c.pool_fw[t][f];
            var lane: u32 = 0;
            while (lane < w) : (lane += 1) {
                const fb = c.poolLaneBase(t, f, lane);
                c.wr32(fb + idx * 4, c.rd32(fb + last * 4));
            }
            // multi-cell fields zero the vacated LAST row of their own
            // columns — the SAME contract as the VM's OP_PL_REM (a 1-cell
            // field's neighbors own the bytes past lane 0: never touched).
            if (w > 1) {
                lane = 0;
                while (lane < w) : (lane += 1) c.wr32(c.poolLaneBase(t, f, lane) + last * 4, 0);
            }
        }
        c.wr16(gens + last * 2, (c.rd16(gens + last * 2) + 1) & 0xFFF);
    }
    c.wr16(gens + idx * 2, (c.rd16(gens + idx * 2) + 1) & 0xFFF);
    c.wr32(base, last);
}

/// v23.6 f64 software-IEEE ops (softfloat.zig, F64 = raw u64) -------------
// Both AOT backends lower the 0xA0–0xB0 f64 family to these helpers, so
// native f64 math is bit-identical to the interpreter BY CONSTRUCTION (the
// exact same correctly-rounded binary64 routines run in both tiers).

pub fn lila_f64_add(a: u64, b: u64) callconv(.c) u64 {
    return ff.f64_add(a, b);
}

pub fn lila_f64_sub(a: u64, b: u64) callconv(.c) u64 {
    return ff.f64_sub(a, b);
}

pub fn lila_f64_mul(a: u64, b: u64) callconv(.c) u64 {
    return ff.f64_mul(a, b);
}

pub fn lila_f64_div(a: u64, b: u64) callconv(.c) u64 {
    return ff.f64_div(a, b);
}

pub fn lila_f64_sqrt(a: u64) callconv(.c) u64 {
    return ff.f64_sqrt(a);
}

pub fn lila_f64_sin(a: u64) callconv(.c) u64 {
    return c.canonF64(fm2.f64_sin(a));
}

pub fn lila_f64_cos(a: u64) callconv(.c) u64 {
    return c.canonF64(fm2.f64_cos(a));
}

pub fn lila_f64_eq(a: u64, b: u64) callconv(.c) i32 {
    return @intFromBool(ff.f64_eq(a, b));
}

/// IEEE unordered: NaN != everything (the interpreter's convention).
pub fn lila_f64_ne(a: u64, b: u64) callconv(.c) i32 {
    return if (ff.f64_eq(a, b)) 0 else 1;
}

pub fn lila_f64_lt(a: u64, b: u64) callconv(.c) i32 {
    return @intFromBool(ff.f64_lt(a, b));
}

pub fn lila_f64_gt(a: u64, b: u64) callconv(.c) i32 {
    return @intFromBool(ff.f64_lt(b, a));
}

pub fn lila_f64_le(a: u64, b: u64) callconv(.c) i32 {
    return @intFromBool(ff.f64_le(a, b));
}

pub fn lila_f64_ge(a: u64, b: u64) callconv(.c) i32 {
    return @intFromBool(ff.f64_ge(a, b));
}

pub fn lila_i2f64(v: i32) callconv(.c) u64 {
    return ff.i2f64(v);
}

/// f64 -> int: truncate toward zero, NaN -> 0, saturate (the interpreter's
/// exact convention — NOT x86 cvttsd2si's INT_MIN sentinel).
pub fn lila_f642i(f: u64) callconv(.c) i32 {
    return ff.f642i(f);
}

pub fn lila_fix2f64(q: i32) callconv(.c) u64 {
    return ff.fix2f64(q);
}

/// f64 -> Q24.8: round-to-nearest-even + saturate (the interpreter's contract).
pub fn lila_f642fix(f: u64) callconv(.c) i32 {
    return ff.f642fix(f);
}

pub fn lila_f322f64(x: u32) callconv(.c) u64 {
    return ff.f322f64(x);
}

pub fn lila_f642f32(f: u64) callconv(.c) u32 {
    return ff.f642f32(f);
}

// F1: the 0xFE11 MATH_EXT family bridge leaves (f64), bit-identical to the
// vm.zig handlers (canonF64 folds every NaN payload to 0x7FF8000000000000).
pub fn lila_f64_fma(a: u64, b: u64, d: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_fma(a, b, d));
}
pub fn lila_f64_min(a: u64, b: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_fmin(a, b));
}
pub fn lila_f64_max(a: u64, b: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_fmax(a, b));
}
pub fn lila_f64_abs(a: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_fabs(a));
}
pub fn lila_f64_floor(a: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_floor(a));
}
pub fn lila_f64_ceil(a: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_ceil(a));
}
pub fn lila_f64_trunc(a: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_trunc(a));
}
pub fn lila_f64_round(a: u64) callconv(.c) u64 {
    return c.canonF64(ff.f64_round(a));
}

// F2: 0xFE11 MATH_EXT transcendental bridge leaves. Every backend (VM via
// vm.zig, C AOT and LLVM AOT via these leaves, Wasm via the same Zig source)
// runs the same fmath64 kernels, so bits agree by construction.
pub fn lila_f32_sin(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_sin(a)); }
pub fn lila_f32_cos(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_cos(a)); }
pub fn lila_f32_tan(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_tan(a)); }
pub fn lila_f32_asin(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_asin(a)); }
pub fn lila_f32_acos(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_acos(a)); }
pub fn lila_f32_exp(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_exp(a)); }
pub fn lila_f32_exp2(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_exp2(a)); }
pub fn lila_f32_log(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_log(a)); }
pub fn lila_f32_log2(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_log2(a)); }
pub fn lila_f32_sinh(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_sinh(a)); }
pub fn lila_f32_cosh(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_cosh(a)); }
pub fn lila_f32_tanh(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_tanh(a)); }
pub fn lila_f32_cbrt(a: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_cbrt(a)); }
pub fn lila_f32_atan2(a: u32, b: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_atan2(a, b)); }
pub fn lila_f32_pow(a: u32, b: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_pow(a, b)); }
pub fn lila_f32_hypot(a: u32, b: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_hypot(a, b)); }
pub fn lila_f32_fmod(a: u32, b: u32) callconv(.c) u32 { return c.canonF32(fm2.f32_fmod(a, b)); }
pub fn lila_f64_tan(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_tan(a)); }
pub fn lila_f64_asin(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_asin(a)); }
pub fn lila_f64_acos(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_acos(a)); }
pub fn lila_f64_exp(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_exp(a)); }
pub fn lila_f64_exp2(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_exp2(a)); }
pub fn lila_f64_log(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_log(a)); }
pub fn lila_f64_log2(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_log2(a)); }
pub fn lila_f64_sinh(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_sinh(a)); }
pub fn lila_f64_cosh(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_cosh(a)); }
pub fn lila_f64_tanh(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_tanh(a)); }
pub fn lila_f64_cbrt(a: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_cbrt(a)); }
pub fn lila_f64_atan2(a: u64, b: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_atan2(a, b)); }
pub fn lila_f64_pow(a: u64, b: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_pow(a, b)); }
pub fn lila_f64_hypot(a: u64, b: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_hypot(a, b)); }
pub fn lila_f64_fmod(a: u64, b: u64) callconv(.c) u64 { return c.canonF64(fm2.f64_fmod(a, b)); }

// ============================================================================
// MACHINERY OPS WITH NO DIRECT HELPER (deliberate — one mechanism, no drift)
// ============================================================================
//
// The C emitter lowers these by pushing operands in the interpreter's stack
// order and calling lila_interpreter_step(st, pc_of_that_instruction), then
// reading results from st->stack. The pc is REQUIRED: spawn/dist-near read
// their extra tf/field lists through it, and coverage sites key on it.
//
//   OP_SPAWN      a=type b=cells | stack: init cells (schema-width walk)
//                 | extra: U16 tf list          | result: none (statement)
//   OP_KILL       a=slot b=type  | frame local slot holds the handle
//                 (or use lila_kill(type, handle) directly)
//   OP_SWEPT      stack: hw,hh,ax,ay,avx,avy,bx,by (source order)
//                 | result: overlap fixed amount
//   OP_COLLIDE_MASK a=type b=hw_pool c=hh_pool | stack: cx, cy | result: mask
//   OP_DIST_NEAR  a=type | stack: x, y | extra: U16 x_tf, U16 y_tf
//                 | result: distance (0x7FFFFFFF when none)
//   OP_AGG        a=type b=mode(0 sum 1 min 2 max) | extra: U16 tf | result
//   OP_LD_GARR/OP_ST_GARR  a=arr | stack: idx (then val for ST)
//   OP_LD_EARR/OP_ST_EARR  a=handle-slot b=arr | stack: idx (then val)
//   OP_PL_PUSH    a=pool b=cells | stack: init cells | extra: U16 pf list
//   OP_PL_REM     a=slot b=pool  | frame local slot holds the row handle
//   OP_PL_LD/OP_PL_ST      a=slot b=(pool<<4|field) | ST pops value
//   OP_CALL_TBL   a=table b=ent-slot | stack: key
//   OP_CALL_FN    a=fn_idx b=arg cells | stack: args -> land in locals[0..]
//   OP_SIGNAL     a=n b/cc args     | stack: args
//   OP_LD_TF/OP_ST_TF      a=slot b=tf | LD pushes field, ST pops value
//   OP_CAM3       stack: x,y,z,yaw,pitch (source order)
//   OP_DRAW3D     a=arr | stack: n,x,y,z,yaw,rgba
//   OP_DRAW3DI    a=varr b=iarr | stack: nv,ni,x,y,z,yaw,rgba
//   OP_TRY/OP_THROW/OP_TRY_END — Tier-1 fns run under the interpreter
//   wholesale (their dispatch-table entry is NULL); no AOT lowering.
//
// Every other opcode in the stream is pure stack arithmetic the C emitter
// inlines (integer + fixed + f32 + f64 + compares + jumps), so it never
// reaches the bridge.

// ============================================================================
// SELF-CHECK
// ============================================================================

test "bridge ABI mirrors are structurally sound" {
    // The decoded-stream view must alias the image exactly.
    try std.testing.expectEqual(@sizeOf(LilaInstr), c.INSTR_SIZE);
    try std.testing.expectEqual(@sizeOf(LilaState), 512 * 8 + 4 + 4 + 32 * (8 + 256) + 4 + 4 + 8);
    // The engine services this bridge re-implements must exist at the exact
    // names the opcode handlers call (compile-time linkage check).
    _ = c.sinA;
    _ = c.cosA;
    _ = c.atan2ang;
    _ = c.distF;
    _ = c.randMax;
    _ = c.proj3;
    _ = c.clampCam;
    _ = vm.evalAnim;
    _ = vm21.psort;
    _ = vm21.mapPut;
    _ = vm21.ray;
    _ = vm21.astar;
    _ = vm22.mnext;
    _ = vm22.qpush;
    _ = vm22.afill;
    _ = vm22.ashuffle;
    _ = vm22.noise1;
    _ = audio.triggerSfx;
    _ = audio.startMusic;
    _ = render.drawSprite;
    _ = render.drawText;
    _ = render.drawNumZ;
    _ = render3d.quatAA;
    _ = render3d.m4Mul;
    _ = ent.fieldLoad;
    _ = ent.fieldStore;
    _ = ent.count;
    _ = ent.kill;
}

// F3: double-double bridge leaves. A dd value is the pair (hi, lo), two raw
// f64 bit patterns. C/LLVM pass/return them as the 16-byte extern struct
// LilaDD { uint64_t hi, lo; } (C ABI); the VM calls ddmath.zig directly.
// Slot order on the 32-bit stack: hi f64 pair (lo,hi cells), then lo f64 pair.
pub const LilaDD = extern struct { hi: u64, lo: u64 };
inline fn ddIn(h: u64, l: u64) dd.DD {
    return dd.DD{ .hi = @bitCast(h), .lo = @bitCast(l) };
}
inline fn ddOut(x: dd.DD) LilaDD {
    const y = dd.canon(x);
    return LilaDD{ .hi = @bitCast(y.hi), .lo = @bitCast(y.lo) };
}
pub fn lila_dd_add(ah: u64, al: u64, bh: u64, bl: u64) callconv(.c) LilaDD { return ddOut(dd.add(ddIn(ah, al), ddIn(bh, bl))); }
// F6: single-rounded fmaDD leaf and two-cell dd return low register.
pub fn lila_dd_fma(ah: u64, al: u64, bh: u64, bl: u64, ch: u64, cl: u64) callconv(.c) LilaDD {
    return ddOut(dd.fmaDD(ddIn(ah, al), ddIn(bh, bl), ddIn(ch, cl)));
}
pub fn lila_ret_dd_lo_set(v: u64) callconv(.c) void { vm.setRetDdLo(v); }
pub fn lila_ret_dd_lo_get() callconv(.c) u64 { return vm.getRetDdLo(); }
pub fn lila_dd_sub(ah: u64, al: u64, bh: u64, bl: u64) callconv(.c) LilaDD { return ddOut(dd.sub(ddIn(ah, al), ddIn(bh, bl))); }
pub fn lila_dd_mul(ah: u64, al: u64, bh: u64, bl: u64) callconv(.c) LilaDD { return ddOut(dd.mul(ddIn(ah, al), ddIn(bh, bl))); }
pub fn lila_dd_div(ah: u64, al: u64, bh: u64, bl: u64) callconv(.c) LilaDD { return ddOut(dd.div(ddIn(ah, al), ddIn(bh, bl))); }
pub fn lila_dd_sqrt(ah: u64, al: u64) callconv(.c) LilaDD { return ddOut(dd.sqrt(ddIn(ah, al))); }
pub fn lila_dd_neg(ah: u64, al: u64) callconv(.c) LilaDD { return ddOut(dd.negDD(ddIn(ah, al))); }
pub fn lila_dd_abs(ah: u64, al: u64) callconv(.c) LilaDD { return ddOut(dd.absDD(ddIn(ah, al))); }
pub fn lila_dd_cmp(ah: u64, al: u64, bh: u64, bl: u64) callconv(.c) i32 { return dd.cmp(ddIn(ah, al), ddIn(bh, bl)); }
pub fn lila_dd_from_f64(a: u64) callconv(.c) LilaDD { return ddOut(dd.fromF64(@bitCast(a))); }
pub fn lila_dd_to_f64(ah: u64, al: u64) callconv(.c) u64 { return @bitCast(dd.toF64(ddIn(ah, al))); }
pub fn lila_dd_from_i64(v: i64) callconv(.c) LilaDD { return ddOut(dd.fromI64(v)); }
pub fn lila_dd_to_i64(ah: u64, al: u64) callconv(.c) i64 { return dd.toI64(ddIn(ah, al)); }
pub fn lila_dd_from_f32(x: u32) callconv(.c) LilaDD { return ddOut(dd.fromF32(x)); }
pub fn lila_dd_to_f32(ah: u64, al: u64) callconv(.c) u32 { return dd.toF32(ddIn(ah, al)); }
pub fn lila_dd_print(ah: u64, al: u64) callconv(.c) void { dd.print(ddIn(ah, al)); }
// F6c: direct dd <-> Q32.32 leaves (exact Q32.32->dd; single-rounded
// truncation dd->Q32.32; out-of-range dd->Q32.32 rejects with a panic).
pub fn lila_dd_from_q32(raw: i64) callconv(.c) LilaDD { return ddOut(dd.fromQ32(raw)); }
pub fn lila_q32_from_dd(ah: u64, al: u64) callconv(.c) i64 {
    return dd.toQ32(ddIn(ah, al)) orelse @panic("q32_from_dd: dd value out of Q32.32 range [-2147483648, 2147483648)");
}

// F5b: Q32.32 bridge exports (raw signed i64 bits; all tiers call these).
pub fn lila_q32_add(a: i64, b: i64) callconv(.c) i64 { return q32.rawAdd(a, b); }
pub fn lila_q32_sub(a: i64, b: i64) callconv(.c) i64 { return q32.rawSub(a, b); }
pub fn lila_q32_mul(a: i64, b: i64) callconv(.c) i64 { return q32.rawMul(a, b); }
pub fn lila_q32_div(a: i64, b: i64) callconv(.c) i64 { return q32.rawDiv(a, b); }
pub fn lila_q32_sqrt(a: i64) callconv(.c) i64 { return q32.rawSqrt(a); }
pub fn lila_q32_eq(a: i64, b: i64) callconv(.c) i32 { return q32.rawEq(a, b); }
pub fn lila_q32_ne(a: i64, b: i64) callconv(.c) i32 { return q32.rawNe(a, b); }
pub fn lila_q32_lt(a: i64, b: i64) callconv(.c) i32 { return q32.rawLt(a, b); }
pub fn lila_q32_gt(a: i64, b: i64) callconv(.c) i32 { return q32.rawGt(a, b); }
pub fn lila_q32_le(a: i64, b: i64) callconv(.c) i32 { return q32.rawLe(a, b); }
pub fn lila_q32_ge(a: i64, b: i64) callconv(.c) i32 { return q32.rawGe(a, b); }

// F5c: conversion-matrix bridge leaves (same kernels for VM/C/LLVM/Wasm).
pub fn lila_conv_q32_from_i64(v: i64) callconv(.c) i64 { return q32.rawFromI64(v); }
pub fn lila_conv_q32_to_i64(raw: i64) callconv(.c) i64 { return q32.rawToI64(raw); }
pub fn lila_conv_q32_from_f64(bits: u64) callconv(.c) i64 { return q32.rawFromF64(bits); }
pub fn lila_conv_q32_to_f64(raw: i64) callconv(.c) u64 { return q32.rawToF64(raw); }
pub fn lila_conv_q32_from_fixed(v: i32) callconv(.c) i64 { return q32.rawFromFixed(v); }
pub fn lila_conv_q32_to_fixed(raw: i64) callconv(.c) i32 { return q32.rawToFixed(raw); }

/// v54 (P26.4 rung 2): the i64/u64 family's bridge exports -----------------
// Both AOT backends lower the 0xC6..0xE4 family to these helpers, so the
// compiled tiers are bit-identical to the interpreter BY CONSTRUCTION —
// the semantics live in core.zig (single source) and every tier calls the
// SAME functions (the f64/softfloat law, applied to exact integer math).
// Conventions: arithmetic ops move raw u64 bit patterns; compares return
// 0/1; the f64 conversions take/return raw IEEE bits.

pub fn lila_i64_add(a: u64, b: u64) callconv(.c) u64 { return c.i64Add(a, b); }
pub fn lila_i64_sub(a: u64, b: u64) callconv(.c) u64 { return c.i64Sub(a, b); }
pub fn lila_i64_mul(a: u64, b: u64) callconv(.c) u64 { return c.i64Mul(a, b); }
pub fn lila_i64_div_s(a: u64, b: u64) callconv(.c) u64 { return c.i64DivS(a, b); }
pub fn lila_i64_div_u(a: u64, b: u64) callconv(.c) u64 { return c.i64DivU(a, b); }
pub fn lila_i64_mod_s(a: u64, b: u64) callconv(.c) u64 { return c.i64ModS(a, b); }
pub fn lila_i64_mod_u(a: u64, b: u64) callconv(.c) u64 { return c.i64ModU(a, b); }
pub fn lila_i64_neg(a: u64) callconv(.c) u64 { return c.i64Neg(a); }
pub fn lila_i64_shl(a: u64, n: u64) callconv(.c) u64 { return c.i64Shl(a, n); }
pub fn lila_i64_shr_s(a: u64, n: u64) callconv(.c) u64 { return c.i64ShrS(a, n); }
pub fn lila_i64_shr_u(a: u64, n: u64) callconv(.c) u64 { return c.i64ShrU(a, n); }
pub fn lila_i64_and(a: u64, b: u64) callconv(.c) u64 { return c.i64And(a, b); }
pub fn lila_i64_or(a: u64, b: u64) callconv(.c) u64 { return c.i64Or(a, b); }
pub fn lila_i64_xor(a: u64, b: u64) callconv(.c) u64 { return c.i64Xor(a, b); }
pub fn lila_i64_eq(a: u64, b: u64) callconv(.c) i32 { return c.i64Eq(a, b); }
pub fn lila_i64_ne(a: u64, b: u64) callconv(.c) i32 { return c.i64Ne(a, b); }
pub fn lila_i64_lt_s(a: u64, b: u64) callconv(.c) i32 { return c.i64LtS(a, b); }
pub fn lila_i64_lt_u(a: u64, b: u64) callconv(.c) i32 { return c.i64LtU(a, b); }
pub fn lila_i64_gt_s(a: u64, b: u64) callconv(.c) i32 { return c.i64GtS(a, b); }
pub fn lila_i64_gt_u(a: u64, b: u64) callconv(.c) i32 { return c.i64GtU(a, b); }
pub fn lila_i64_le_s(a: u64, b: u64) callconv(.c) i32 { return c.i64LeS(a, b); }
pub fn lila_i64_le_u(a: u64, b: u64) callconv(.c) i32 { return c.i64LeU(a, b); }
pub fn lila_i64_ge_s(a: u64, b: u64) callconv(.c) i32 { return c.i64GeS(a, b); }
pub fn lila_i64_ge_u(a: u64, b: u64) callconv(.c) i32 { return c.i64GeU(a, b); }
pub fn lila_i2i64(v: i32) callconv(.c) u64 { return c.i2i64(v); }
pub fn lila_i64_from_fixed(v: i32) callconv(.c) u64 { return c.i64FromFixed(v); }
pub fn lila_i642i(a: u64) callconv(.c) i32 { return c.i642i(a); }
pub fn lila_u2i64(v: i32) callconv(.c) u64 { return c.u2i64(v); }
pub fn lila_f642i64(f: u64) callconv(.c) i64 { return ff.f642i64(f); }
pub fn lila_i642f64(v: i64) callconv(.c) u64 { return ff.i642f64(v); }
pub fn lila_u642f64(v: u64) callconv(.c) u64 { return ff.u642f64(v); }
pub fn lila_f642u64(f: u64) callconv(.c) u64 { return ff.f642u64(f); }

// ============================================================================
// O1: bridge export table
// ----------------------------------------------------------------------------
// Every function above is `pub fn ... callconv(.c)` and exported through the
// explicit table below. A normal build exports all 336 symbols exactly as the
// old `export fn` declarations did. The AOT Wasm build sets
// engine_config.AOT_WASM_MIN_BRIDGE = true: only the helpers the linked cart's
// C objects import stay exported, so `--gc-sections` drops the rest of the
// bridge glue and every engine subsystem reachable only through it.
// ============================================================================
const bridge_cfg = @import("engine_config.zig");
const bridge_min_exports: bool = if (@hasDecl(bridge_cfg, "AOT_WASM_MIN_BRIDGE")) bridge_cfg.AOT_WASM_MIN_BRIDGE else false;
const bridge_phys3d: bool = if (@hasDecl(bridge_cfg, "PHYS3D")) bridge_cfg.PHYS3D else true;
const AOT_WASM_BRIDGE_EXPORTS = [_][]const u8{
    "lila_bridge_init",
    "lila_bridge_frame_sync",
    "lila_code_ptr",
    "lila_pool_ptr",
    "lila_globals_ptr",
    "lila_input_read",
    "lila_frame_read",
    "lila_cam_x_read",
    "lila_cam_y_read",
    "lila_state_ptr",
    "lila_aot_install",
    "lila_aot_install_for_cart",
    "lila_aot_installed",
    "lila_aot_uninstall",
    "lila_run_interpreted",
    "lila_call_fn",
    "lila_interpreter_step",
    "lila_for_bgn",
    "lila_for_adv",
    "lila_for_mask_bgn",
    "lila_for_mask_adv",
    "lila_pl_for_bgn",
    "lila_pl_for_adv",
    "lila_iter_pop",
    "lila_sin",
    "lila_cos",
    "lila_div_f",
    "lila_atan2",
    "lila_dist",
    "lila_rand_max",
    "lila_anim",
    "lila_key_edge",
    "lila_ent_field",
    "lila_ent_set_field",
    "lila_count",
    "lila_kill",
    "lila_sfx",
    "lila_music",
    "lila_stop_music",
    "lila_music_vol",
    "lila_shake",
    "lila_camera",
    "lila_save",
    "lila_saved",
    "lila_draw",
    "lila_draw_text",
    "lila_draw_num",
    "lila_draw_numz",
    "lila_proj3",
    "lila_proj_x",
    "lila_proj_y",
    "lila_proj_ok",
    "lila_quat_aa",
    "lila_q_mul",
    "lila_rotor_mul",
    "lila_rotor_pt",
    "lila_rotor_nrm",
    "lila_m4_qt",
    "lila_m4_mul",
    "lila_skin3",
    "lila_m4_look",
    "lila_fsm_next",
    "lila_swept",
    "lila_drawq",
    "lila_drawq_tmesh",
    "lila_drawq_light",
    "lila_drawq_sun",
    "lila_drawq_spot",
    "lila_drawq_terrain",
    "lila_drawq_obox",
    "lila_phys_reset",
    "lila_tex_set",
    "lila_mesh_tile",
    "lila_str_set",
    "lila_str_append",
    "lila_str_clear",
    "lila_str_int",
    "lila_audio_reset",
    "lila_audio_load",
    "lila_audio_play",
    "lila_audio_stop",
    "lila_audio_gain",
    "lila_audio_mix",
    "lila_audio_play_at",
    "lila_audio_listener",
    "lila_light_radius",
    "lila_shadow_pcss",
    "lila_shadow_casters",
    "lila_phys_add_box",
    "lila_phys_add_sphere",
    "lila_phys_add_capsule",
    "lila_phys_overlap",
    "lila_phys_hit",
    "lila_phys_ray",
    "lila_phys_ray_hit",
    "lila_phys_status",
    "lila_phys_gravity",
    "lila_phys_add_body_box",
    "lila_phys_add_body_sphere",
    "lila_phys_add_body_capsule",
    "lila_phys_add_body_aabb",
    "lila_phys_set_body_vel",
    "lila_phys_get_body_pos",
    "lila_phys_get_body_vel",
    "lila_phys_body_grounded",
    "lila_phys_set_body_ang_vel",
    "lila_phys_get_body_ang_vel",
    "lila_phys_get_body_rot",
    "lila_phys_apply_impulse",
    "lila_phys_apply_torque_impulse",
    "lila_phys_set_solver",
    "lila_phys_step",
    "lila_phys_add_joint",
    "lila_phys_joint_read",
    "lila_phys_add_trigger",
    "lila_phys_trigger_read",
    "lila_nav_load",
    "lila_nav_agent_init",
    "lila_nav_set_goal",
    "lila_nav_path_len",
    "lila_nav_agent_read",
    "lila_nav_avoid_step",
    "lila_skel_load",
    "lila_skel_step",
    "lila_ik_two_bone",
    "lila_gltf_load",
    "lila_tile_load",
    "lila_tile_solid_at",
    "lila_tile_draw",
    "lila_emitter_setup",
    "lila_audio14_clip_load",
    "lila_audio14_bus",
    "lila_audio14_play",
    "lila_audio14_stop",
    "lila_audio14_fx_add",
    "lila_audio14_fx_clear",
    "lila_ld_garr",
    "lila_st_garr",
    "lila_ld_garr64",
    "lila_st_garr64",
    "lila_ld_earr",
    "lila_st_earr",
    "lila_ld_earr64",
    "lila_st_earr64",
    "lila_psort",
    "lila_m_put",
    "lila_m_get",
    "lila_m_del",
    "lila_m_len",
    "lila_m_next",
    "lila_m_next_v",
    "lila_m_next_c",
    "lila_ray",
    "lila_ray_x",
    "lila_ray_y",
    "lila_astar",
    "lila_qpush",
    "lila_qpop",
    "lila_qlen",
    "lila_spush",
    "lila_spop",
    "lila_slen",
    "lila_speek",
    "lila_afill",
    "lila_acopy",
    "lila_ashuf",
    "lila_afind",
    "lila_acount",
    "lila_noise1",
    "lila_noise2",
    "lila_f32_add",
    "lila_f32_sub",
    "lila_f32_mul",
    "lila_f32_div",
    "lila_f32_fma",
    "lila_f32_sqrt",
    "lila_f32_eq",
    "lila_f32_ne",
    "lila_f32_lt",
    "lila_f32_gt",
    "lila_f32_le",
    "lila_f32_ge",
    "lila_i2f32",
    "lila_f322i",
    "lila_fix2f32",
    "lila_f322fix",
    "lila_f32_min",
    "lila_f32_max",
    "lila_f32_abs",
    "lila_f32_floor",
    "lila_f32_ceil",
    "lila_f32_trunc",
    "lila_f32_round",
    "lila_ent_field64",
    "lila_ent_set_field64",
    "lila_global_read64",
    "lila_global_write64",
    "lila_ent_row_ptr",
    "lila_ent_row_ptr_wr",
    "lila_global_row_ptr",
    "lila_global_row_ptr_wr",
    "lila_pl_len",
    "lila_pl_ld",
    "lila_pl_st",
    "lila_pl_ld64",
    "lila_pl_st64",
    "lila_pl_ld4",
    "lila_pl_st4",
    "lila_pl_push",
    "lila_pl_rem",
    "lila_f64_add",
    "lila_f64_sub",
    "lila_f64_mul",
    "lila_f64_div",
    "lila_f64_sqrt",
    "lila_f64_sin",
    "lila_f64_cos",
    "lila_f64_eq",
    "lila_f64_ne",
    "lila_f64_lt",
    "lila_f64_gt",
    "lila_f64_le",
    "lila_f64_ge",
    "lila_i2f64",
    "lila_f642i",
    "lila_fix2f64",
    "lila_f642fix",
    "lila_f322f64",
    "lila_f642f32",
    "lila_f64_fma",
    "lila_f64_min",
    "lila_f64_max",
    "lila_f64_abs",
    "lila_f64_floor",
    "lila_f64_ceil",
    "lila_f64_trunc",
    "lila_f64_round",
    "lila_f32_sin",
    "lila_f32_cos",
    "lila_f32_tan",
    "lila_f32_asin",
    "lila_f32_acos",
    "lila_f32_exp",
    "lila_f32_exp2",
    "lila_f32_log",
    "lila_f32_log2",
    "lila_f32_sinh",
    "lila_f32_cosh",
    "lila_f32_tanh",
    "lila_f32_cbrt",
    "lila_f32_atan2",
    "lila_f32_pow",
    "lila_f32_hypot",
    "lila_f32_fmod",
    "lila_f64_tan",
    "lila_f64_asin",
    "lila_f64_acos",
    "lila_f64_exp",
    "lila_f64_exp2",
    "lila_f64_log",
    "lila_f64_log2",
    "lila_f64_sinh",
    "lila_f64_cosh",
    "lila_f64_tanh",
    "lila_f64_cbrt",
    "lila_f64_atan2",
    "lila_f64_pow",
    "lila_f64_hypot",
    "lila_f64_fmod",
    "lila_dd_add",
    "lila_dd_fma",
    "lila_ret_dd_lo_set",
    "lila_ret_dd_lo_get",
    "lila_dd_sub",
    "lila_dd_mul",
    "lila_dd_div",
    "lila_dd_sqrt",
    "lila_dd_neg",
    "lila_dd_abs",
    "lila_dd_cmp",
    "lila_dd_from_f64",
    "lila_dd_to_f64",
    "lila_dd_from_i64",
    "lila_dd_to_i64",
    "lila_dd_from_f32",
    "lila_dd_to_f32",
    "lila_dd_print",
    "lila_dd_from_q32",
    "lila_q32_from_dd",
    "lila_q32_add",
    "lila_q32_sub",
    "lila_q32_mul",
    "lila_q32_div",
    "lila_q32_sqrt",
    "lila_q32_eq",
    "lila_q32_ne",
    "lila_q32_lt",
    "lila_q32_gt",
    "lila_q32_le",
    "lila_q32_ge",
    "lila_conv_q32_from_i64",
    "lila_conv_q32_to_i64",
    "lila_conv_q32_from_f64",
    "lila_conv_q32_to_f64",
    "lila_conv_q32_from_fixed",
    "lila_conv_q32_to_fixed",
    "lila_i64_add",
    "lila_i64_sub",
    "lila_i64_mul",
    "lila_i64_div_s",
    "lila_i64_div_u",
    "lila_i64_mod_s",
    "lila_i64_mod_u",
    "lila_i64_neg",
    "lila_i64_shl",
    "lila_i64_shr_s",
    "lila_i64_shr_u",
    "lila_i64_and",
    "lila_i64_or",
    "lila_i64_xor",
    "lila_i64_eq",
    "lila_i64_ne",
    "lila_i64_lt_s",
    "lila_i64_lt_u",
    "lila_i64_gt_s",
    "lila_i64_gt_u",
    "lila_i64_le_s",
    "lila_i64_le_u",
    "lila_i64_ge_s",
    "lila_i64_ge_u",
    "lila_i2i64",
    "lila_i64_from_fixed",
    "lila_i642i",
    "lila_u2i64",
    "lila_f642i64",
    "lila_i642f64",
    "lila_u642f64",
    "lila_f642u64",
};
const AOT_WASM_BRIDGE_KEEP = [_][]const u8{
    "lila_aot_table_len",
    "lila_call_fn",
    "lila_f64_abs",
    "lila_f64_cos",
    "lila_f64_sin",
    "lila_global_read",
    "lila_global_write",
    "lila_interpreter_step",
    "lila_ld_garr",
    "lila_ld_garr64",
    "lila_pool_ptr",
    "lila_run_interpreted",
    "lila_st_garr",
    "lila_st_garr64",
};
fn bridgeExportWanted(name: []const u8) bool {
    @setEvalBranchQuota(10000);
    if (!bridge_min_exports) return true;
    for (AOT_WASM_BRIDGE_KEEP) |keep_name| {
        if (std.mem.eql(u8, name, keep_name)) return true;
    }
    return false;
}
comptime {
    @setEvalBranchQuota(100000);
    for (AOT_WASM_BRIDGE_EXPORTS) |name| {
        if (bridgeExportWanted(name)) {
            @export(&@field(@This(), name), .{ .name = name });
        }
    }
}
