//! v93 slice 8 — TAIL CALLS.
//!
//! A call in LAST POSITION (the instruction right after OP_CALL_FN is OP_RET)
//! does not need a new frame: the callee's frame can REPLACE the caller's,
//! because the caller has nothing left to do but return. The VM's `callTail`
//! does exactly that — it rewrites the current frame's `fn_idx`/`locals` and
//! points `pc` at the callee's body, keeping the caller's `ret_pc`. The
//! frame depth therefore stays FLAT over a loop of tail calls.
//!
//! TWO HANDLER TABLES, chosen ONCE at load (`select`):
//!   .base — today's behaviour: every call pushes a frame.
//!   .tail — a last-position call reuses the frame.
//! Nothing else differs between the tables. A cart that never makes a
//! last-position call produces the same bytes on both (measured by the gate
//! on the three golden carts).
//!
//! The counters below are HOST DIAGNOSTICS: they never touch c.mem, so no
//! state hash or snapshot can see them.

pub const Table = enum(u8) {
    base = 0,
    tail = 1,
};

/// The table in use. Set once at load; the dispatch arm reads it every call.
pub var table: Table = .base;

/// High-water mark of the frame depth seen since the last `resetStats`.
pub var peak_depth: u32 = 0;
/// Last observed depth (not a max).
pub var last_depth: u32 = 0;
/// Calls pushed as frames (base path or tail-table non-last-position calls).
pub var pushed: u64 = 0;
/// Calls that REUSED the current frame (tail table, last position only).
pub var reused: u64 = 0;

pub fn select(t: Table) void {
    table = t;
}

pub fn observe(depth: u32) void {
    last_depth = depth;
    if (depth > peak_depth) peak_depth = depth;
}

pub fn onPush(depth: u32) void {
    pushed +%= 1;
    observe(depth);
}

pub fn onReuse(depth: u32) void {
    reused +%= 1;
    observe(depth);
}

pub fn resetStats() void {
    peak_depth = 0;
    last_depth = 0;
    pushed = 0;
    reused = 0;
}
