//! v93 slice 3 — dynamic SimArena carve + the frame-history ring.
//!
//! THE CARVE. A monotonic bump allocator over the UNUSED TAIL of the pool
//! span (`layout.addr(.pools) + c.pool_len` to the end of the image). A span
//! is handed out at a frame boundary; the cursor only ever grows, so two
//! spans can never overlap. Running out returns `core.ERR_SIM_ARENA_FULL`
//! (-35) — never a crash, never a write past the end.
//!
//! TRANSIENTS. Spans allocated between `beginFrame` and `endFrame` are
//! called transient: `resetTransients` ZEROES them and rewinds the cursor.
//! That matters because the pool span is HASHED state — leaving a scratch
//! value in it would move the state hash between two otherwise identical
//! frames. Zeroing restores the exact bytes the arena had before the carve.
//!
//! THE RING. A fixed 64-entry ring of frame records (frame id, root, byte
//! count). Lookup inside the window returns the record; outside it returns
//! `error.OutsideWindow`. No list grows at runtime.

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");

pub const Error = error{SimArenaFull};

pub const Carve = struct {
    base: u32,
    len: u32,

    pub fn end(self: Carve) u32 {
        return self.base +| self.len;
    }
};

pub var cursor: u32 = 0; // next free byte (absolute address)
pub var limit: u32 = 0; // one past the last byte the arena owns
pub var frame_start: u32 = 0; // cursor at the last beginFrame
pub var carves: u32 = 0;
pub var transient_now: u32 = 0;
pub var transient_max: u32 = 0;

/// The arena lives in the unused tail of the pool span. `c.pool_len` is the
/// loader's pool cursor, so everything past it is unreferenced today.
pub fn init() void {
    const base = layout.addr(.pools) + c.pool_len;
    cursor = std.mem.alignForward(u32, base, 64);
    limit = layout.addr(.pools) + layout.len(.pools);
    frame_start = cursor;
    carves = 0;
    transient_now = 0;
    transient_max = 0;
}

/// Allocate `bytes` (rounded up to `align`, 64 by default). Monotonic: the
/// returned span starts at or after every earlier span's end.
pub fn carve(bytes: u32, alignment: u32) Error!Carve {
    if (limit == 0) init();
    const a = if (alignment == 0) 64 else alignment;
    const base = std.mem.alignForward(u32, cursor, a);
    const end = base +| bytes;
    if (end > limit or end < base) return Error.SimArenaFull;
    cursor = end;
    carves += 1;
    const live = cursor - frame_start;
    if (live > transient_now) transient_now = live;
    if (transient_now > transient_max) transient_max = transient_now;
    return .{ .base = base, .len = bytes };
}

pub fn beginFrame() void {
    frame_start = cursor;
    transient_now = 0;
}

/// End a frame: zero every transient byte and rewind the cursor.
pub fn resetTransients() void {
    if (cursor > frame_start) {
        @memset(c.mem[frame_start..cursor], 0);
        c.invalidateHashRange(frame_start, cursor - frame_start);
    }
    cursor = frame_start;
    transient_now = 0;
}

pub fn used() u32 {
    return cursor - frame_start;
}

pub fn free() u32 {
    return limit -| cursor;
}

// ---------------- SimHistory: the frame-record ring ----------------

pub const RING: u32 = 64;

pub const Record = struct {
    frame: u32,
    root: u64,
    bytes: u32,
};

pub const HistoryError = error{OutsideWindow};

pub var ring: [RING]Record = [_]Record{.{ .frame = 0, .root = 0, .bytes = 0 }} ** RING;
pub var ring_head: u32 = 0; // next slot to write
pub var ring_n: u32 = 0; // records currently held

pub fn recordPush(frame: u32, root: u64, bytes: u32) void {
    ring[ring_head] = .{ .frame = frame, .root = root, .bytes = bytes };
    ring_head = (ring_head + 1) % RING;
    if (ring_n < RING) ring_n += 1;
}

/// The oldest frame still in the window, or null when empty.
pub fn windowFirst() ?u32 {
    if (ring_n == 0) return null;
    return ring[(ring_head + RING - ring_n) % RING].frame;
}

pub fn windowLast() ?u32 {
    if (ring_n == 0) return null;
    return ring[(ring_head + RING - 1) % RING].frame;
}

pub fn recordGet(frame: u32) HistoryError!Record {
    var i: u32 = 0;
    while (i < ring_n) : (i += 1) {
        const r = ring[(ring_head + RING - 1 - i) % RING];
        if (r.frame == frame) return r;
        // frames are pushed in order; the first one older than the query
        // means the query fell out of the window
        if (r.frame < frame) break;
    }
    return HistoryError.OutsideWindow;
}

pub fn recordReset() void {
    ring_head = 0;
    ring_n = 0;
}
