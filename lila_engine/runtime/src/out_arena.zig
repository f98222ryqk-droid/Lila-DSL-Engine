//! v93 slice 2 / v1.0 S1 — the OutArena storage.
//!
//! Every section of the OutArena (see `Section`) that needs real memory
//! outside `c.mem` gets it here:
//!
//! - NATIVE: one `mmap` per section (`PROT_READ|PROT_WRITE`, `MAP_PRIVATE|`
//!   `MAP_ANONYMOUS`). The kernel maps address space, not pages — untouched
//!   bytes cost nothing until they are written.
//! - WASM: a chain of 64 KiB slabs per section, grown on demand. There is no
//!   fixed `[N]u8` anywhere: the storage is a linked list of separately
//!   allocated blocks.
//!
//! Both paths stop at `CAP_BYTES` per section and return `OutArenaCap`
//! (`core.ERR_LIMIT_OUT_ARENA`, -34 at the API boundary). No silent clamp.
//!
//! This module is pure storage: it imports neither `core.zig` nor
//! `layout.zig` (so `core.zig` may read CODE/EXTRA through it without an
//! import cycle). The layout metadata reads `reservedBytes()` live.

const std = @import("std");
const builtin = @import("builtin");

const engine_config = @import("engine_config.zig");
const trace_sec = engine_config.DOMJS_TRACE;
pub const Section = if (trace_sec) enum { code, extra, stream, spatial_grid, transients, drawq, atlas, strings, ui, particles, audio, gltrace } else enum { code, extra, stream, spatial_grid, transients, drawq, atlas, strings, ui, particles, audio };
pub const SECTION_COUNT = if (trace_sec) 12 else 11;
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
    base: usize = 0, // mmap base (native) or linear pointer (contiguous wasm)
    len: usize = 0, // committed bytes
    used: usize = 0, // high-water bytes actually written
    first: ?*Slab = null, // slab chain head (wasm + the slab test)
    slabs: u32 = 0,
    cap: usize = CAP_BYTES,
    contig: bool = false, // wasm contiguous allocation (STREAM host pointer)
};

pub var arenas: [SECTION_COUNT]Arena = [_]Arena{.{}} ** SECTION_COUNT;

fn slabMode() bool {
    return builtin.target.cpu.arch.isWasm();
}

/// Sections that must be one contiguous block on wasm: STREAM (exported to
/// hosts as a pointer) and ATLAS (the shade path reads its texels through a
/// raw pointer on every sample; a slab walk per sample is too slow).
fn contigOnWasm(s: Section) bool {
    return s == .stream or s == .particles or s == .audio or (slabMode() and (s == .atlas or s == .ui or (trace_sec and s == .gltrace)));
}

/// Reserve `bytes` for a section (rounded up to a slab in slab mode).
/// Native: one mmap. Wasm: `bytes` worth of slabs, committed now.
pub fn reserve(s: Section, bytes: usize) Error!void {
    const a = &arenas[index(s)];
    if (bytes > a.cap) return Error.OutArenaCap;
    if (contigOnWasm(s)) {
        return ensureContig(s, bytes);
    }
    if (slabMode()) {
        try commit(s, bytes);
        return;
    }
    if (a.base != 0) return; // already mapped (fixed-size native sections)
    if (builtin.target.os.tag == .freestanding) return Error.OutArenaCap;
    // native: address space only; pages fault in on first write
    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const n = std.mem.alignForward(usize, bytes, std.heap.pageSize());
    const mem = std.posix.mmap(null, n, prot, flags, -1, 0) catch return Error.OutArenaCap;
    a.base = @intFromPtr(mem.ptr);
    a.len = n;
}

fn ensureContig(s: Section, bytes: usize) Error!void {
    const a = &arenas[index(s)];
    if (bytes > a.cap) return Error.OutArenaCap;
    if (a.base != 0 and a.len >= bytes) return;
    if (builtin.target.os.tag == .freestanding and !slabMode()) return Error.OutArenaCap;
    if (slabMode()) {
        var want = std.mem.alignForward(usize, @max(bytes, 4 * SLAB_BYTES), std.heap.pageSize());
        if (want > a.cap) want = a.cap;
        while (want < bytes and want < a.cap) want = @min(a.cap, want * 2);
        if (want < bytes) return Error.OutArenaCap;
        const mem = std.heap.page_allocator.alloc(u8, want) catch return Error.OutArenaCap;
        const old = if (a.base != 0) @as([*]u8, @ptrFromInt(a.base))[0..a.len] else null;
        if (old) |o| {
            const used = @min(a.used, @min(o.len, want));
            if (used > 0) @memcpy(mem[0..used], o[0..used]);
            std.heap.page_allocator.free(o);
        }
        a.base = @intFromPtr(mem.ptr);
        a.len = want;
        a.contig = true;
        return;
    }
    // native: one mmap for the whole cap (address space only)
    if (builtin.target.os.tag == .freestanding) return Error.OutArenaCap;
    const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
    const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const n = std.mem.alignForward(usize, a.cap, std.heap.pageSize());
    const mem = std.posix.mmap(null, n, prot, flags, -1, 0) catch return Error.OutArenaCap;
    a.base = @intFromPtr(mem.ptr);
    a.len = n;
    a.contig = true;
}

/// Make sure `bytes` are addressable. Native maps the section's full CAP
/// (address space, not pages); wasm commits only the slabs this needs and
/// lets `put` grow the chain on demand (STREAM grows one contiguous block).
pub fn ensure(s: Section, bytes: usize) Error!void {
    const a = &arenas[index(s)];
    if (bytes > a.cap) return Error.OutArenaCap;
    if (contigOnWasm(s)) return ensureContig(s, bytes);
    if (slabMode()) {
        if (a.len >= bytes) return;
        return commit(s, bytes);
    }
    if (a.len >= bytes) return;
    return reserve(s, a.cap);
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
    if (a.contig and off + data.len > a.len) {
        try ensureContig(s, off + data.len);
    } else if (a.base == 0 and off + data.len > a.len) {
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

/// Copy `dst.len` bytes out at `off` (safe across slab boundaries).
pub fn get(s: Section, off: usize, dst: []u8) Error!void {
    var i: usize = 0;
    var remaining = dst.len;
    var at = off;
    while (remaining > 0) {
        const chunk = @min(remaining, SLAB_BYTES - (at % SLAB_BYTES));
        const p = try ptr(s, at);
        @memcpy(dst[i..][0..chunk], p[0..chunk]);
        i += chunk;
        at += chunk;
        remaining -= chunk;
    }
}

pub fn readByte(s: Section, off: usize) u8 {
    const p = ptr(s, off) catch return 0;
    return p[0];
}

pub fn readU16(s: Section, off: usize) u16 {
    const b0: u16 = readByte(s, off);
    const b1: u16 = readByte(s, off + 1);
    return b0 | (b1 << 8);
}

pub fn readU32(s: Section, off: usize) u32 {
    var buf: [4]u8 = undefined;
    get(s, off, &buf) catch return 0;
    return @as(u32, buf[0]) | (@as(u32, buf[1]) << 8) | (@as(u32, buf[2]) << 16) | (@as(u32, buf[3]) << 24);
}

pub fn writeU16(s: Section, off: usize, v: u16) Error!void {
    const buf = [2]u8{ @truncate(v), @truncate(v >> 8) };
    try put(s, off, &buf);
}

pub fn writeU32(s: Section, off: usize, v: u32) Error!void {
    const buf = [4]u8{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16), @truncate(v >> 24) };
    try put(s, off, &buf);
}

/// Reset the used-byte counter of one section without freeing storage.
pub fn resetUsed(s: Section) void {
    arenas[index(s)].used = 0;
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
        if (a.contig and a.base != 0 and slabMode()) {
            const mem = @as([*]u8, @ptrFromInt(a.base))[0..a.len];
            std.heap.page_allocator.free(mem);
        }
        a.* = .{};
    }
}
