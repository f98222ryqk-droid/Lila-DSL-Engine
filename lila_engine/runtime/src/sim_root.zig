//! v93 slice 3 — the 4 KiB dirty-page root over the SimArena.
//!
//! The hashed SimArena spans (globals, entities, arrays, pools, audio) are
//! split into 4 KiB windows. A window's digest is Wyhash over its bytes;
//! the ROOT is Wyhash over the digests in span order. A window is rehashed
//! only when it is marked dirty, so a quiet frame folds cached digests and
//! touches nothing.
//!
//! HONEST NOTE (WORKLOG): this ROOT is a TREE hash. `timetravel.stateHashLegacy`
//! is a STREAMING hash (frame || every byte of the image || scalars) and no
//! fold of per-window digests can reproduce a streaming value. The root is
//! therefore proven against its own full recomputation (`fullRoot`), never
//! claimed equal to the legacy stream. The goldens keep using the existing
//! 256 B chain (`timetravel.stateHash`) and are untouched.

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");

pub const PAGE_SHIFT: u32 = 12;
pub const PAGE: u32 = 1 << PAGE_SHIFT; // 4 KiB
pub const PAGE_COUNT: u32 = c.MEM_SIZE >> PAGE_SHIFT;

const ROOT_SEED: u64 = 0x73696D61; // "sima"

/// One dirty flag per 4 KiB window of the image.
pub var page_dirty: [PAGE_COUNT]u8 = undefined;
pub var page_hash: [PAGE_COUNT]u64 = undefined;
pub var ready: bool = false;

pub fn invalidateAll() void {
    @memset(&page_dirty, 1);
    ready = true;
}

/// Mark the windows covering [addr, addr+len). Writes to bytes outside the
/// SimArena mark too; the fold simply never reads those windows.
pub inline fn mark(addr: u32, len: u32) void {
    const last = @max(len, 1) - 1;
    var p = addr >> PAGE_SHIFT;
    const end = (addr +| last) >> PAGE_SHIFT;
    page_dirty[p] = 1;
    while (p != end) {
        p +%= 1;
        if (p >= PAGE_COUNT) break;
        page_dirty[p] = 1;
    }
}

fn digest(addr: u32, len: u32) u64 {
    var h = std.hash.Wyhash.init(ROOT_SEED);
    h.update(c.mem[addr..][0..len]);
    return h.final();
}

fn spanOrder() [5]layout.Region {
    const t = &layout.current;
    return .{ t.globals, t.entities, t.arrays, t.pools, t.audio_triggers };
}

/// One window = one absolute 4 KiB page of the image that INTERSECTS a
/// SimArena span. Absolute pages keep the mapping one-to-one (a span-relative
/// chunk index would collide where two spans share a page — globals and
/// entities both touch page 0).
inline fn pageIsSim(p: u32) bool {
    const lo = p << PAGE_SHIFT;
    const hi = lo + PAGE;
    for (spanOrder()) |r| {
        if (r.len == 0) continue;
        if (r.base < hi and lo < r.end()) return true;
    }
    return false;
}

/// The root over the cached window digests, rehashing only dirty windows.
pub fn root(frame: u32) u64 {
    if (!ready) invalidateAll();
    var h = std.hash.Wyhash.init(ROOT_SEED);
    h.update(std.mem.asBytes(&frame));
    var p: u32 = 0;
    while (p < PAGE_COUNT) : (p += 1) {
        if (!pageIsSim(p)) continue;
        if (page_dirty[p] != 0) {
            page_dirty[p] = 0;
            page_hash[p] = digest(p << PAGE_SHIFT, PAGE);
        }
        h.update(std.mem.asBytes(&page_hash[p]));
    }
    return h.final();
}

/// Recompute EVERY window from the live bytes — the reference the cached
/// root is checked against (same fold, no cache).
pub fn fullRoot(frame: u32) u64 {
    var h = std.hash.Wyhash.init(ROOT_SEED);
    h.update(std.mem.asBytes(&frame));
    var p: u32 = 0;
    while (p < PAGE_COUNT) : (p += 1) {
        if (!pageIsSim(p)) continue;
        const d = digest(p << PAGE_SHIFT, PAGE);
        h.update(std.mem.asBytes(&d));
    }
    return h.final();
}

/// Windows the root actually folds. Reported by map_print.
pub fn windowCount() u32 {
    var n: u32 = 0;
    var p: u32 = 0;
    while (p < PAGE_COUNT) : (p += 1) {
        if (pageIsSim(p)) n += 1;
    }
    return n;
}

pub fn dirtyCount() u32 {
    var n: u32 = 0;
    for (&page_dirty) |d| {
        if (d != 0) n += 1;
    }
    return n;
}
