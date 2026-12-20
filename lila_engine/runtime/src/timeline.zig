//! Slice 4: compact 64-frame time-travel ring for the editor debugger.
//!
//! The existing `sim_arena.zig` ring stores only frame/root/bytes metadata.
//! Restoring a frame needs the hashed gameplay bytes, so this module keeps a
//! fixed, bounded ring of byte-level deltas instead of 64 x 2 MB snapshots.
//!
//! Layout and cost (all static, outside c.mem):
//!   - 64 slots x 8 B                         =   512 B
//!   - delta pool                             = 8,192 B
//!   - two sparse working shadows             = 10,240 B
//!   total Storage                            = 18,944 B (< 1% of 2 MiB)
//!
//! A slot for frame F stores the change from F-1 to F as records
//!   addr u32 | len u16 | (old u8, new u8) * len
//! Only bytes that differ are stored. Restoring applies the inverse records
//! down to an older frame or the forward records up to a newer frame, writing
//! every restored byte through `c.markRange` so the state hash sees it.
//!
//! Exactness limits are explicit: if the current nonzero state exceeds the
//! sparse shadow buffer, or a frame patch does not fit the pool even after
//! dropping old slots, the ring rebases at the live state and drops history.
//! Retained frames are always exact copies of the hashed SimArena.

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");

pub const RING: u32 = 64;
pub const POOL_BYTES: u32 = 8 * 1024;
pub const SPARSE_BYTES: u32 = 5 * 1024;
const REC_HDR: u32 = 6; // addr u32 + len u16
const MAX_BUDGET: u32 = 20 * 1024; // hard ceiling below 1% of 2 MiB

const Slot = struct {
    frame: u32 = 0,
    pool_off: u16 = 0,
    pool_len: u16 = 0,
};

const Storage = struct {
    slots: [RING]Slot = [_]Slot{.{}} ** RING,
    pool: [POOL_BYTES]u8 = undefined,
    sparse_a: [SPARSE_BYTES]u8 = undefined,
    sparse_b: [SPARSE_BYTES]u8 = undefined,
};

comptime {
    if (@sizeOf(Storage) > MAX_BUDGET) @compileError("timeline ring storage exceeds the 1% budget");
}

var store: Storage = undefined;

var active: bool = false;
var paused_flag: bool = false;
var step_request: bool = false;
var pending_scrub_delta: i32 = 0;
var overlay_flag: bool = false;
var live_f: u32 = 0; // live frame is separate from c.ADDR_FRAME during scrub
var view_frame: u32 = 0;
var ring_head: u32 = 0; // next slot to write
var ring_n: u32 = 0; // live slots
var pool_used: u32 = 0;
var prev_is_a: bool = true;
var prev_len: u32 = 0;
var shadow_valid: bool = false;

fn liveFrame() u32 {
    return c.rd32(c.ADDR_FRAME);
}

fn prevBuf() []u8 {
    return if (prev_is_a) store.sparse_a[0..] else store.sparse_b[0..];
}

fn otherBuf() []u8 {
    return if (prev_is_a) store.sparse_b[0..] else store.sparse_a[0..];
}

// ---------------- sparse run iteration ----------------

const RunIter = struct {
    buf: []const u8,
    off: usize = 0,
    addr: u32 = 0,
    len: u32 = 0,
    data: usize = 0,

    fn next(self: *RunIter) bool {
        while (self.off + REC_HDR <= self.buf.len) {
            const a = std.mem.readInt(u32, self.buf[self.off..][0..4], .little);
            const l: u32 = std.mem.readInt(u16, self.buf[self.off + 4 ..][0..2], .little);
            const d = self.off + REC_HDR;
            self.off = d + l;
            if (l == 0) continue;
            if (self.off > self.buf.len) break;
            self.addr = a;
            self.len = l;
            self.data = d;
            return true;
        }
        self.len = 0;
        return false;
    }

    inline fn byteAt(self: *RunIter, addr: u32) u8 {
        while (self.len == 0) {
            if (!self.next()) return 0;
        }
        while (addr >= self.addr + self.len) {
            if (!self.next()) return 0;
        }
        if (addr < self.addr) return 0;
        return self.buf[self.data + (addr - self.addr)];
    }
};

const ScanResult = struct {
    ok: bool,
    diff_len: u32,
    sparse_len: u32,
};

fn putU16(dst: []u8, off: u32, v: u16) void {
    std.mem.writeInt(u16, dst[off..][0..2], v, .little);
}
fn putU32(dst: []u8, off: u32, v: u32) void {
    std.mem.writeInt(u32, dst[off..][0..4], v, .little);
}

/// One pass: build the sparse image of the current hashed state into `cur`,
/// and count the encoded size of the diff against `prev`.
fn scanBuildAndCount(prev: []const u8, cur: []u8) ScanResult {
    const used: u32 = layout.simUsed();
    var it = RunIter{ .buf = prev };
    var out: u32 = 0;
    var run_active = false;
    var run_hdr: u32 = 0;
    var run_len: u32 = 0;
    var diff_len: u32 = 0;
    var diff_active = false;
    var diff_run: u32 = 0;

    var addr: u32 = 0;
    while (addr < used) : (addr += 1) {
        const old = it.byteAt(addr);
        const new = c.mem[addr];
        if (old != new) {
            if (!diff_active) {
                diff_active = true;
                diff_run = 0;
                diff_len +|= REC_HDR;
            }
            diff_run += 1;
            diff_len +|= 2;
        } else if (diff_active) {
            if (diff_run != 0) diff_len +|= 0;
            diff_active = false;
        }
        if (new != 0) {
            if (!run_active) {
                if (out + REC_HDR > SPARSE_BYTES) return .{ .ok = false, .diff_len = diff_len, .sparse_len = out };
                run_hdr = out;
                out += REC_HDR;
                putU32(cur, run_hdr, addr);
                run_len = 0;
                run_active = true;
            }
            if (out + 1 > SPARSE_BYTES) return .{ .ok = false, .diff_len = diff_len, .sparse_len = out };
            cur[out] = new;
            out += 1;
            run_len += 1;
            if (run_len == 65535) {
                putU16(cur, run_hdr + 4, @intCast(run_len));
                run_active = false;
            }
        } else if (run_active) {
            putU16(cur, run_hdr + 4, @intCast(run_len));
            run_active = false;
        }
    }
    if (run_active) putU16(cur, run_hdr + 4, @intCast(run_len));
    return .{ .ok = true, .diff_len = diff_len, .sparse_len = out };
}

/// Write the diff records for the current hashed state against `prev` into
/// `dst[start..]`. Caller has already verified `diff_len` fits.
fn scanWriteDiff(prev: []const u8, dst: []u8, start: u32) u32 {
    const used: u32 = layout.simUsed();
    var it = RunIter{ .buf = prev };
    var pos = start;
    var in_run = false;
    var hdr: u32 = 0;
    var len: u32 = 0;
    var addr: u32 = 0;
    while (addr < used) : (addr += 1) {
        const old = it.byteAt(addr);
        const new = c.mem[addr];
        if (old != new) {
            if (!in_run) {
                in_run = true;
                hdr = pos;
                putU32(dst, hdr, addr);
                putU16(dst, hdr + 4, 0);
                pos += REC_HDR;
                len = 0;
            }
            dst[pos] = old;
            dst[pos + 1] = new;
            pos += 2;
            len += 1;
        } else if (in_run) {
            putU16(dst, hdr + 4, @intCast(len));
            in_run = false;
        }
    }
    if (in_run) putU16(dst, hdr + 4, @intCast(len));
    return pos;
}

fn hasChanged(prev: []const u8) bool {
    const used: u32 = layout.simUsed();
    var it = RunIter{ .buf = prev };
    var addr: u32 = 0;
    while (addr < used) : (addr += 1) {
        if (it.byteAt(addr) != c.mem[addr]) return true;
    }
    return false;
}

fn buildSparse(dst: []u8) struct { ok: bool, len: u32 } {
    const used: u32 = layout.simUsed();
    var out: u32 = 0;
    var run_active = false;
    var run_hdr: u32 = 0;
    var run_len: u32 = 0;
    var addr: u32 = 0;
    while (addr < used) : (addr += 1) {
        const b = c.mem[addr];
        if (b != 0) {
            if (!run_active) {
                if (out + REC_HDR > SPARSE_BYTES) return .{ .ok = false, .len = out };
                run_hdr = out;
                out += REC_HDR;
                putU32(dst, run_hdr, addr);
                run_len = 0;
                run_active = true;
            }
            if (out + 1 > SPARSE_BYTES) return .{ .ok = false, .len = out };
            dst[out] = b;
            out += 1;
            run_len += 1;
            if (run_len == 65535) {
                putU16(dst, run_hdr + 4, @intCast(run_len));
                run_active = false;
            }
        } else if (run_active) {
            putU16(dst, run_hdr + 4, @intCast(run_len));
            run_active = false;
        }
    }
    if (run_active) putU16(dst, run_hdr + 4, @intCast(run_len));
    return .{ .ok = true, .len = out };
}

// ---------------- ring bookkeeping ----------------

fn clearRing() void {
    ring_head = 0;
    ring_n = 0;
    pool_used = 0;
}

fn compactPool() void {
    const count = ring_n;
    if (count == 0) {
        pool_used = 0;
        return;
    }
    const first = (ring_head + RING - count) % RING;
    var total: u32 = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const idx = (first + i) % RING;
        const off: u32 = store.slots[idx].pool_off;
        const len: u32 = store.slots[idx].pool_len;
        if (len > 0 and total != off) {
            std.mem.copyForwards(u8, store.pool[total .. total + len], store.pool[off .. off + len]);
        }
        store.slots[idx].pool_off = @intCast(total);
        total += len;
    }
    pool_used = total;
}

fn dropOldest() void {
    if (ring_n == 0) return;
    ring_n -= 1;
}

fn makeRoom(need: u32) bool {
    if (ring_n == RING) dropOldest();
    compactPool();
    while (pool_used + need > POOL_BYTES and ring_n > 0) {
        dropOldest();
        compactPool();
    }
    return pool_used + need <= POOL_BYTES;
}

fn rebaseToCurrent() void {
    clearRing();
    const dst = prevBuf();
    const res = buildSparse(dst);
    prev_len = res.len;
    shadow_valid = res.ok;
    // The live frame stays as the ring's base slot (zero-length delta).
    store.slots[0] = .{ .frame = live_f, .pool_off = 0, .pool_len = 0 };
    ring_head = 1;
    ring_n = 1;
    view_frame = live_f;
    step_request = false;
    pending_scrub_delta = 0;
}

fn findSlot(frame: u32) ?*Slot {
    var i: u32 = 0;
    while (i < ring_n) : (i += 1) {
        const idx = (ring_head + RING - 1 - i) % RING;
        if (store.slots[idx].frame == frame) return &store.slots[idx];
    }
    return null;
}

fn applySlot(slot: *const Slot, forward: bool) void {
    const start: u32 = slot.pool_off;
    const end: u32 = start + slot.pool_len;
    var pos: u32 = start;
    while (pos + REC_HDR <= end) {
        const addr = std.mem.readInt(u32, store.pool[pos..][0..4], .little);
        const len: u32 = std.mem.readInt(u16, store.pool[pos + 4 ..][0..2], .little);
        pos += REC_HDR;
        var i: u32 = 0;
        while (i < len and pos + 2 <= end) : (i += 1) {
            const old = store.pool[pos];
            const new = store.pool[pos + 1];
            pos += 2;
            const v = if (forward) new else old;
            const a = addr + i;
            if (a < c.mem.len) {
                c.mem[a] = v;
                c.markRange(a, 1);
            }
        }
    }
}

fn rangeHasSlots(from_excl: u32, to_incl: u32) bool {
    var f = from_excl + 1;
    while (f <= to_incl) : (f += 1) {
        if (findSlot(f) == null) return false;
        if (f == std.math.maxInt(u32)) break;
    }
    return true;
}

// ---------------- public control ----------------

pub fn enable() void {
    active = true;
    live_f = c.rd32(c.ADDR_FRAME);
    paused_flag = false;
    step_request = false;
    pending_scrub_delta = 0;
    overlay_flag = false;
    ring_head = 0;
    ring_n = 0;
    pool_used = 0;
    prev_is_a = true;
    rebaseToCurrent();
    paused_flag = false;
    overlay_flag = false;
}

pub fn disable() void {
    active = false;
    paused_flag = false;
    step_request = false;
    pending_scrub_delta = 0;
    overlay_flag = false;
    clearRing();
}

pub fn isEnabled() bool {
    return active;
}
pub fn isPaused() bool {
    return paused_flag;
}
pub fn isReadOnly() bool {
    return active and paused_flag and view_frame != live_f;
}
pub fn view() u32 {
    return if (active) view_frame else live_f;
}
pub fn live() u32 {
    return live_f;
}
pub fn depth() u32 {
    return ring_n;
}
pub fn windowFirst() u32 {
    if (ring_n == 0) return live_f;
    const idx = (ring_head + RING - ring_n) % RING;
    return store.slots[idx].frame;
}
pub fn poolUsed() u32 {
    return pool_used;
}
pub fn storageBytes() u32 {
    return @sizeOf(Storage);
}
pub fn poolBytes() u32 {
    return POOL_BYTES;
}
pub fn sparseBytes() u32 {
    return SPARSE_BYTES;
}

pub fn overlayOn() bool {
    return overlay_flag;
}

pub fn toggleOverlay() bool {
    overlay_flag = !overlay_flag;
    return overlay_flag;
}

pub fn setOverlay(on: bool) void {
    overlay_flag = on;
}

pub fn setPaused(on: bool) void {
    if (!active) return;
    if (on) {
        if (!paused_flag) {
            paused_flag = true;
            view_frame = live_f;
        }
    } else {
        restoreLive();
        paused_flag = false;
        view_frame = live_f;
    }
}

pub fn togglePaused() bool {
    if (!active) return false;
    setPaused(!paused_flag);
    return paused_flag;
}

pub fn requestStep() void {
    if (active and paused_flag) step_request = true;
}

pub fn takeStepRequest() bool {
    const r = step_request;
    step_request = false;
    return r;
}

pub fn requestScrubDelta(delta: i32) void {
    if (!active or !paused_flag) return;
    pending_scrub_delta += delta;
}

pub fn takeScrubDelta() i32 {
    const d = pending_scrub_delta;
    pending_scrub_delta = 0;
    return d;
}

pub fn captureFrame(frame: u32) void {
    if (!active) return;
    live_f = frame;
    if (!shadow_valid) {
        rebaseToCurrent();
        return;
    }
    const prev = prevBuf()[0..prev_len];
    const cur = otherBuf();
    const scan = scanBuildAndCount(prev, cur);
    if (!scan.ok or scan.diff_len > POOL_BYTES) {
        rebaseToCurrent();
        return;
    }
    if (!makeRoom(scan.diff_len)) {
        rebaseToCurrent();
        return;
    }
    const new_end = scanWriteDiff(prev, store.pool[0..], pool_used);
    const slot_len = new_end - pool_used;
    if (slot_len > 65535) {
        rebaseToCurrent();
        return;
    }
    store.slots[ring_head] = .{
        .frame = frame,
        .pool_off = @intCast(pool_used),
        .pool_len = @intCast(slot_len),
    };
    ring_head = (ring_head + 1) % RING;
    if (ring_n < RING) ring_n += 1;
    pool_used = new_end;
    prev_is_a = !prev_is_a;
    prev_len = scan.sparse_len;
    view_frame = frame;
}

/// Called after a paused presentation tick at live frame. A real state edit
/// (inspector field, undo/redo, etc.) starts a new branch; history before the
/// edit is dropped so no retained slot can disagree with the live bytes.
pub fn notePausedState() void {
    if (!active or !paused_flag) return;
    if (view_frame != live_f) return;
    if (!shadow_valid) {
        rebaseToCurrent();
        return;
    }
    const prev = prevBuf()[0..prev_len];
    if (hasChanged(prev)) rebaseToCurrent();
}

pub fn scrubTo(target: u32) i32 {
    if (!active or !paused_flag) return -1;
    const oldest = windowFirst();
    if (target < oldest or target > live_f) return -1;
    if (target == view_frame) return @intCast(target);
    if (target < view_frame) {
        if (!rangeHasSlots(target, view_frame - 1)) return -1;
        var f = view_frame;
        while (f > target) : (f -= 1) {
            const s = findSlot(f) orelse return -1;
            applySlot(s, false);
        }
    } else {
        if (!rangeHasSlots(view_frame, target - 1)) return -1;
        var f = view_frame + 1;
        while (f <= target) : (f += 1) {
            const s = findSlot(f) orelse return -1;
            applySlot(s, true);
        }
    }
    view_frame = target;
    return @intCast(target);
}

pub fn restoreLive() void {
    if (!active) return;
    if (view_frame == live_f) return;
    if (view_frame < live_f) {
        if (rangeHasSlots(view_frame, live_f - 1)) {
            var f = view_frame + 1;
            while (f <= live_f) : (f += 1) {
                if (findSlot(f)) |s| applySlot(s, true);
                if (f == std.math.maxInt(u32)) break;
            }
        }
    }
    view_frame = live_f;
}
