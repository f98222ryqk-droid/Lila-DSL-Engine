//! v93 slice 2 — the OutArena RESERVE.
//!
//! Every section of the OutArena (see `layout.Section`) that needs real
//! memory outside `c.mem` gets it here:
//!
//! - NATIVE: one `mmap` per section (`PROT_READ|PROT_WRITE`, `MAP_PRIVATE|
//!   MAP_ANONYMOUS`). The kernel maps address space, not pages — untouched
//!   bytes cost nothing until they are written.
//! - WASM: a chain of 64 KiB slabs per section, grown on demand. There is no
//!   fixed `[N]u8` anywhere: the storage is a linked list of separately
//!   allocated blocks.
//!
//! Both paths stop at `CAP_BYTES` per section and return
//! `core.ERR_LIMIT_OUT_ARENA` (`-34`). No silent clamp, no OOM panic.
//!
//! SLICE STATE: the reserve is standalone. Nothing in the engine points at
//! it yet (2c moves the vertex overflow here); `layout.current.spatial_grid`
//! and `.transients` are published only when a section is reserved.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");
const layout = @import("layout.zig");

pub const Section = layout.Section;
pub const SECTION_COUNT = 8;
/// Hard cap per section. A section past this is a loud load-time error.
pub const CAP_BYTES: usize = 8 * 1024 * 1024;
pub const SLAB_BYTES: usize = 64 * 1024;

pub const Error = error{OutArenaCap};

fn index(s: Section) usize {
    return @intFromEnum(s);
}

/// One 64 KiB block in a section's chain. `bytes` is the block; the header
/// lives in its own allocation so a slab is exactly SLAB_BYTES of payload.
const Slab = struct {
    next: ?*Slab = null,
    bytes: [SLAB_BYTES]u8 = undefined,
};

pub const Arena = struct {
    base: usize = 0, // mmap base (native); 0 in slab mode
    len: usize = 0, // committed bytes
    used: usize = 0, // high-water bytes actually written
    first: ?*Slab = null, // slab chain head (wasm + the slab test)
    slabs: u32 = 0,
    cap: usize = CAP_BYTES,
};

pub var arenas: [SECTION_COUNT]Arena = [_]Arena{.{}} ** SECTION_COUNT;

fn slabMode() bool {
    return builtin.target.cpu.arch.isWasm();
}

/// Reserve `bytes` for a section (rounded up to a slab in slab mode).
/// Native: one mmap. Wasm: `bytes` worth of slabs, committed now.
pub fn reserve(s: Section, bytes: usize) Error!void {
    const a = &arenas[index(s)];
    if (bytes > a.cap) return Error.OutArenaCap;
    if (slabMode()) {
        try commit(s, bytes);
        return;
    }
    if (@import("builtin").target.os.tag == .freestanding) return Error.OutArenaCap;
    // native: address space only; pages fault in on first write
    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const n = std.mem.alignForward(usize, bytes, std.heap.pageSize());
    const mem = std.posix.mmap(null, n, prot, flags, -1, 0) catch return Error.OutArenaCap;
    a.base = @intFromPtr(mem.ptr);
    a.len = n;
    publish(s);
}

/// Grow the slab chain until `bytes` are committed (slab mode, and the
/// standalone test). One 64 KiB block per step; the cap is checked first.
pub fn commit(s: Section, bytes: usize) Error!void {
    const a = &arenas[index(s)];
    if (bytes > a.cap) return Error.OutArenaCap;
    const need_slabs: u32 = @intCast((bytes + SLAB_BYTES - 1) / SLAB_BYTES);
    while (a.slabs < need_slabs) : (a.slabs += 1) {
        const slab = std.heap.page_allocator.create(Slab) catch return Error.OutArenaCap;
        slab.* = .{};
        slab.next = a.first;
        a.first = slab;
        a.len += SLAB_BYTES;
    }
    publish(s);
}

/// Publish a reserved section's LENGTH into the live layout table.
///
/// The base stays 0 on purpose: a `Region` holds an OFFSET into `c.mem`
/// (u32), and an mmap address (or a slab chain) is a 64-bit pointer that no
/// offset can describe. `layout.addr(.spatial_grid)` therefore means "not in
/// the image"; the access path is `ptr(section, off)` below. `layout.len()`
/// carries the reserved size so `map_print` and the admission checks can see
/// how much a section owns.
fn publish(s: Section) void {
    const a = &arenas[index(s)];
    if (a.len > std.math.maxInt(u32)) return;
    const r = layout.Region{ .base = 0, .len = @intCast(a.len) };
    switch (s) {
        .spatial_grid => layout.current.spatial_grid = r,
        .transients => layout.current.transients = r,
        .drawq => layout.current.drawq = r,
        .atlas => layout.current.atlas = r,
        .strings => layout.current.strings = r,
        .code, .extra, .stream => {},
    }
}

/// Linear pointer for byte `off` of a section. Mmap mode: base + off.
/// Slab mode: walk the chain (chains are built newest-first, so the walk
/// goes from the tail: block k of the file order is the (n-1-k)th node).
pub fn ptr(s: Section, off: usize) Error![*]u8 {
    const a = &arenas[index(s)];
    if (a.base != 0) {
        if (off >= a.len) return Error.OutArenaCap;
        return @ptrFromInt(a.base + off);
    }
    const blk = off / SLAB_BYTES;
    if (blk >= a.slabs) return Error.OutArenaCap;
    // rebuild file order: newest node is the LAST block
    var node = a.first orelse return Error.OutArenaCap;
    var want = a.slabs - 1 - @as(u32, @intCast(blk));
    while (want > 0) : (want -= 1) node = node.next orelse return Error.OutArenaCap;
    return @ptrCast(&node.bytes[off % SLAB_BYTES]);
}

/// Write `data` at byte `off`, growing the slab chain if needed.
pub fn put(s: Section, off: usize, data: []const u8) Error!void {
    const a = &arenas[index(s)];
    if (off + data.len > a.cap) return Error.OutArenaCap;
    if (a.base == 0 and off + data.len > a.len) {
        try commit(s, off + data.len);
    }
    var i: usize = 0;
    var remaining = data.len;
    var at = off;
    while (remaining > 0) {
        const chunk = @min(remaining, SLAB_BYTES - (at % SLAB_BYTES));
        const p = try ptr(s, at);
        @memcpy(p[0..chunk], data[i..][0..chunk]);
        i += chunk;
        at += chunk;
        remaining -= chunk;
    }
    const end = off + data.len;
    if (end > a.used) a.used = end;
}

pub fn usedBytes(s: Section) usize {
    return arenas[index(s)].used;
}

pub fn reservedBytes(s: Section) usize {
    return arenas[index(s)].len;
}

/// Drop every reservation (test/ boot helper). Slab chains are freed.
pub fn reset() void {
    for (&arenas) |*a| {
        var node = a.first;
        while (node) |n| {
            const next = n.next;
            std.heap.page_allocator.destroy(n);
            node = next;
        }
        a.* = .{};
    }
    layout.current.spatial_grid = .{ .base = 0, .len = 0 };
    layout.current.transients = .{ .base = 0, .len = 0 };
    layout.current.drawq = .{ .base = 0, .len = 0 };
    layout.current.atlas = .{ .base = 0, .len = 0 };
    layout.current.strings = .{ .base = 0, .len = 0 };
}
