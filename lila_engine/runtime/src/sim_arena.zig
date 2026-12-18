//! v93 slice 3 / v1.0 S1 — dynamic SimArena carve + the frame-history ring.
//!
//! THE CARVE. A monotonic bump allocator over the OutArena `.transients`
//! section (`out_arena.Section.transients`), which lives OUTSIDE `c.mem` on
//! both native (mmap) and wasm (slabs). A span is handed out at a frame
//! boundary; the cursor only ever grows, so two spans can never overlap.
//! Running out returns `Error.SimArenaFull` (`core.ERR_SIM_ARENA_FULL`, -35)
//! — never a crash, never a write past the end. The arena is never part of
//! the hashed 2 MB SimArena image, so a scratch write cannot move stateHash.
//!
//! TRANSIENTS. Spans allocated between `beginFrame` and `endFrame` are
//! called transient: `resetTransients` ZEROES them and rewinds the cursor.
//! Zeroing keeps the scratch bytes deterministic for the next frame. Fresh
//! carves are zeroed on hand-out, so a span is always defined memory.
//!
//! THE RING. A fixed 64-entry ring of frame records (frame id, root, byte
//! count). Lookup inside the window returns the record; outside it returns
//! `error.OutsideWindow`. No list grows at runtime.

const std = @import("std");
const out_arena = @import("out_arena.zig");

pub const Error = error{SimArenaFull};

pub const Carve = struct {
    /// Byte offset relative to the start of OutArena `.transients`.
    base: u32,
    len: u32,

    pub fn end(self: Carve) u32 {
        return self.base +| self.len;
    }
};

pub var cursor: u32 = 0; // next free byte (offset into .transients)
pub var limit: u32 = 0; // one past the last byte the arena owns
pub var frame_start: u32 = 0; // cursor at the last beginFrame
pub var carves: u32 = 0;
pub var transient_now: u32 = 0;
pub var transient_max: u32 = 0;

/// The arena is the whole OutArena `.transients` section. `init()` resets
/// the bump state; the backing memory is reserved lazily by `carve()`.
pub fn init() void {
    cursor = 0;
    limit = @intCast(out_arena.CAP_BYTES);
    frame_start = 0;
    carves = 0;
    transient_now = 0;
    transient_max = 0;
    handleReset();
}

/// The backing slice for a previously carved span.
pub fn spanBytes(span: Carve) []u8 {
    const p = out_arena.ptr(.transients, span.base) catch unreachable;
    return p[0..span.len];
}

/// Allocate `bytes` (rounded up to `align`, 64 by default). Monotonic: the
/// returned span starts at or after every earlier span's end.
pub fn carve(bytes_in: u32, alignment: u32) Error!Carve {
    if (limit == 0) init();
    const alignment_eff = if (alignment == 0) 64 else alignment;
    const base = std.mem.alignForward(u32, cursor, alignment_eff);
    const end = base +| bytes_in;
    if (end > limit or end < base) return Error.SimArenaFull;
    out_arena.ensure(.transients, end) catch return Error.SimArenaFull;
    const p = out_arena.ptr(.transients, base) catch return Error.SimArenaFull;
    @memset(p[0..bytes_in], 0);
    cursor = end;
    carves += 1;
    const live = cursor - frame_start;
    if (live > transient_now) transient_now = live;
    if (transient_now > transient_max) transient_max = transient_now;
    return .{ .base = base, .len = bytes_in };
}

pub fn beginFrame() void {
    frame_start = cursor;
    transient_now = 0;
}

/// End a frame: zero every transient byte and rewind the cursor.
pub fn resetTransients() void {
    if (cursor > frame_start) {
        const p = out_arena.ptr(.transients, frame_start) catch unreachable;
        @memset(p[0 .. cursor - frame_start], 0);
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

// ---------------- SimHistory: the frame-record ring ---------------- //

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

// ============================================================================
// v93 slice 4 (Sanad part 3 / Slice 1): bounded generational u32 handles.
// ============================================================================
//
// Mirror of the LILA-SSA handle ABI (compiler/src/lila_ssa.rs):
//   handle = (gen << 16) | idx,  idx < HANDLE_SLOTS (4096), gen is u16.
//
// The handle table is a fixed array — zero heap allocation, zero GC. Slot
// allocation is first-fit on the lowest free index (deterministic), free
// zeroes the payload and bumps the slot's 16-bit generation so every stale
// handle is refused. Payload memory lives in a fixed region of the OutArena
// `.transients` section (second half; the bump carve owns the first half on
// demand), so handles are outside the hashed SimArena image.
//
// HandleSnapshot is a fixed-size value (8 KiB + bitset + live count):
// save/restore are bounded O(1) copies with no dynamic storage.
//
// A 10,000-cycle alloc/free loop ends with live == 0 and no cursor growth.

pub const HANDLE_SLOTS: u32 = 4096;
pub const HANDLE_INDEX_BITS: u32 = 16;
pub const HANDLE_GEN_BITS: u32 = 16;
pub const HANDLE_INDEX_MASK: u32 = (1 << HANDLE_INDEX_BITS) - 1;
pub const HANDLE_GEN_MASK: u32 = (1 << HANDLE_GEN_BITS) - 1;
pub const HANDLE_INVALID: u32 = 0xFFFF_FFFF;
pub const HANDLE_MAX_ALLOC: u32 = 65536;
const HANDLE_ALIGN: u32 = 64;

pub const HandleError = error{
    HandleTableFull,
    SimArenaFull,
    InvalidHandle,
    HandleBounds,
};

/// Fixed-size handle payload region (the top 1 MiB of `.transients`).
pub const HANDLE_REGION_BYTES: u32 = 1 << 20;

pub const HandleSnapshot = struct {
    gen: [HANDLE_SLOTS]u16,
    alive: [HANDLE_SLOTS / 64]u64,
    off: [HANDLE_SLOTS]u32,
    len: [HANDLE_SLOTS]u32,
    live: u32,
    /// Fixed-size image of the handle payload region (O(1) bounded copy).
    payload: [HANDLE_REGION_BYTES]u8,
};

var h_alive: [HANDLE_SLOTS]bool = [_]bool{false} ** HANDLE_SLOTS;
var h_gen: [HANDLE_SLOTS]u16 = [_]u16{0} ** HANDLE_SLOTS;
var h_off: [HANDLE_SLOTS]u32 = [_]u32{0} ** HANDLE_SLOTS;
var h_len: [HANDLE_SLOTS]u32 = [_]u32{0} ** HANDLE_SLOTS;
pub var h_live: u32 = 0;

fn handleRegionStart() u32 {
    const cap: u32 = @intCast(out_arena.CAP_BYTES);
    return cap - HANDLE_REGION_BYTES;
}

fn handleRegionEnd() u32 {
    const cap: u32 = @intCast(out_arena.CAP_BYTES);
    return cap;
}

pub fn packHandle(gen: u16, idx: u32) u32 {
    return (@as(u32, gen) << HANDLE_INDEX_BITS) | (idx & HANDLE_INDEX_MASK);
}

pub fn handleIndex(h: u32) u32 {
    return h & HANDLE_INDEX_MASK;
}

pub fn handleGen(h: u32) u32 {
    return (h >> HANDLE_INDEX_BITS) & HANDLE_GEN_MASK;
}

/// Reset the handle table (fresh simulation): all slots free, generation 0.
pub fn handleReset() void {
    for (0..HANDLE_SLOTS) |i| {
        h_alive[i] = false;
        h_gen[i] = 0;
        h_off[i] = 0;
        h_len[i] = 0;
    }
    h_live = 0;
}

/// Allocate `bytes` and return a fresh generational handle. Deterministic:
/// lowest free slot index, first-fit inside the handle region aligned to 64.
pub fn handleAlloc(bytes_in: u32) HandleError!u32 {
    if (bytes_in == 0 or bytes_in > HANDLE_MAX_ALLOC) return HandleError.HandleBounds;
    var slot: u32 = HANDLE_SLOTS;
    for (0..HANDLE_SLOTS) |i| {
        if (!h_alive[i]) {
            slot = @intCast(i);
            break;
        }
    }
    if (slot == HANDLE_SLOTS) return HandleError.HandleTableFull;

    const bytes = bytes_in;
    var cand: u32 = std.mem.alignForward(u32, handleRegionStart(), HANDLE_ALIGN);
    const end_limit = handleRegionEnd();
    while (true) {
        if (cand > end_limit or bytes > end_limit - cand) return HandleError.SimArenaFull;
        var collided = false;
        for (0..HANDLE_SLOTS) |i| {
            if (!h_alive[i]) continue;
            const b = h_off[i];
            const e = b + h_len[i];
            if (cand < e and cand + bytes > b) {
                cand = std.mem.alignForward(u32, e, HANDLE_ALIGN);
                collided = true;
                break;
            }
        }
        if (!collided) break;
    }
    const end = cand + bytes;
    out_arena.ensure(.transients, end) catch return HandleError.SimArenaFull;
    const p = out_arena.ptr(.transients, cand) catch return HandleError.SimArenaFull;
    @memset(p[0..bytes], 0);
    h_alive[slot] = true;
    h_off[slot] = cand;
    h_len[slot] = bytes;
    h_live += 1;
    return packHandle(h_gen[slot], slot);
}

/// True iff `h` names a live slot with the current generation.
pub fn handleValid(h: u32) bool {
    if (h == HANDLE_INVALID) return false;
    const idx = handleIndex(h);
    if (idx >= HANDLE_SLOTS) return false;
    if (!h_alive[idx]) return false;
    return h_gen[idx] == @as(u16, @truncate(handleGen(h)));
}

/// Free `h`: zero the payload, bump the 16-bit generation, reject stale handles.
pub fn handleFree(h: u32) HandleError!void {
    if (!handleValid(h)) return HandleError.InvalidHandle;
    const idx = handleIndex(h);
    const p = out_arena.ptr(.transients, h_off[idx]) catch return HandleError.InvalidHandle;
    @memset(p[0..h_len[idx]], 0);
    h_alive[idx] = false;
    h_gen[idx] +%= 1;
    h_off[idx] = 0;
    h_len[idx] = 0;
    h_live -= 1;
}

/// Payload byte slice for a live handle (bounds are the slot's allocation).
pub fn handleBytes(h: u32) HandleError![]u8 {
    if (!handleValid(h)) return HandleError.InvalidHandle;
    const idx = handleIndex(h);
    const p = out_arena.ptr(.transients, h_off[idx]) catch return HandleError.InvalidHandle;
    return p[0..h_len[idx]];
}

pub fn handleWriteU32(h: u32, off: u32, v: u32) HandleError!void {
    const bytes = try handleBytes(h);
    if (@as(u64, off) + 4 > bytes.len) return HandleError.HandleBounds;
    std.mem.writeInt(u32, bytes[off..][0..4], v, .little);
}

pub fn handleReadU32(h: u32, off: u32) HandleError!u32 {
    const bytes = try handleBytes(h);
    if (@as(u64, off) + 4 > bytes.len) return HandleError.HandleBounds;
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

/// O(1) bounded copy of the handle table state (all fixed-size arrays).
pub fn handleSnapshot() HandleSnapshot {
    var s: HandleSnapshot = .{
        .gen = undefined,
        .alive = [_]u64{0} ** (HANDLE_SLOTS / 64),
        .off = undefined,
        .len = undefined,
        .live = h_live,
        .payload = undefined,
    };
    for (0..HANDLE_SLOTS) |i| {
        s.gen[i] = h_gen[i];
        s.off[i] = h_off[i];
        s.len[i] = h_len[i];
        if (h_alive[i]) s.alive[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }
    if (out_arena.ensure(.transients, handleRegionEnd())) |_| {
        if (out_arena.ptr(.transients, handleRegionStart())) |p| {
            @memcpy(&s.payload, p[0..HANDLE_REGION_BYTES]);
        } else |_| {
            @memset(&s.payload, 0);
        }
    } else |_| {
        @memset(&s.payload, 0);
    }
    return s;
}

/// Restore a HandleSnapshot: table state (liveness, generations, spans, live
/// count) and handle payload bytes are exact.
pub fn handleRestore(s: *const HandleSnapshot) void {
    h_live = s.live;
    for (0..HANDLE_SLOTS) |i| {
        h_gen[i] = s.gen[i];
        h_off[i] = s.off[i];
        h_len[i] = s.len[i];
        h_alive[i] = (s.alive[i / 64] >> @intCast(i % 64)) & 1 != 0;
    }
    if (out_arena.ensure(.transients, handleRegionEnd())) |_| {
        if (out_arena.ptr(.transients, handleRegionStart())) |p| {
            @memcpy(p[0..HANDLE_REGION_BYTES], &s.payload);
        } else |_| {}
    } else |_| {}
}

pub fn handleSlotLive(i: u32) bool {
    return i < HANDLE_SLOTS and h_alive[i];
}

pub fn handleSlotGen(i: u32) u32 {
    return if (i < HANDLE_SLOTS) h_gen[i] else 0;
}

pub fn handleSlotLen(i: u32) u32 {
    return if (i < HANDLE_SLOTS) h_len[i] else 0;
}
