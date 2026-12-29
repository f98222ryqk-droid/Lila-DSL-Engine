//! C7b — the runtime wire between chunk sources and `engine.frame()`.
//!
//! This module is the boundary `docs/WORLD_STREAMING_C7.md` left open: it
//! feeds the shipped `world_stream.Manager` from real content planes and
//! advances it once per engine frame.
//!
//! Sources (both parsed by the same `LWCH` reader, no heap):
//!   * `.lilapak` — a verified region tagged `CHNK` (index selects among
//!     several CHNK regions). The pak plane must already be loaded through
//!     `pak.load`; the adapter serves a view into the borrowed pak buffer
//!     and copies the chunk records into the fixed spec table once.
//!   * asset plane — an `LWCH` blob inside `asset.plane` starting at a byte
//!     offset (the v11 ASSET trailer / host-fed content plane).
//!
//! `LWCH` blob (little-endian, exact length, no trailing bytes):
//!   0   "LWCH" magic
//!   4   u32 version = 1
//!   8   u32 n_chunks (1..=256)
//!   12  f32 world_w
//!   16  f32 world_h
//!   20  f32 chunk_size
//!   24  f32 load_radius
//!   28  f32 unload_radius
//!   32  u32 frame_budget
//!   36  u32 max_resident
//!   40  u32 priority (0 = lowest_id, 1 = nearest)
//!   44  u32 reserved = 0
//!   48  n_chunks x 168-byte records:
//!         u32 id, u32 build_cost,
//!         VisibleChunk placeholder (80 B), VisibleChunk content (80 B)
//!
//! Everything lives OUTSIDE `c.mem`: the manager and the spec table are
//! module statics, never hashed, snapshotted or rolled back (the asset/pak
//! plane doctrine). `engine.frame()` calls `frameTick()` once per frame; the
//! engine knob `WORLD_STREAM` compiles this wire out of default builds.
//!
//! A failed configure leaves the stream UNCONFIGURED (loud, installs no
//! half-valid manager), matching the pak plane's door rule.

const std = @import("std");
const ws = @import("world_stream.zig");
const pak = @import("pak.zig");
const asset = @import("asset.zig");

pub const BLOB_MAGIC = "LWCH";
pub const BLOB_VERSION: u32 = 1;
pub const BLOB_HEADER: usize = 48;
pub const RECORD_BYTES: usize = 168;
pub const CHUNK_TAG = "CHNK";

/// The runtime error codes start at -20 so the `world_stream.zig` codes
/// (-1..-7) pass through unchanged when the manager rejects options/specs.
pub const ERR_OK: i32 = 0;
pub const ERR_NOT_CONFIGURED: i32 = -20;
pub const ERR_BAD_SOURCE: i32 = -21;
pub const ERR_CHUNK_COUNT: i32 = -22;
pub const ERR_PAK_NOT_LOADED: i32 = -23;
pub const ERR_PAK_REGION: i32 = -24;
pub const ERR_BAD_PRIORITY: i32 = -25;

const RT_NAMES = [_][]const u8{
    "world stream runtime: not configured",
    "world stream runtime: bad source blob (magic, version, length or reserved field)",
    "world stream runtime: chunk count is zero or over 256",
    "world stream runtime: no .lilapak region is loaded",
    "world stream runtime: no CHNK region with that index",
    "world stream runtime: priority must be 0 (lowest_id) or 1 (nearest)",
};

pub fn errorName(code: i32) []const u8 {
    if (code <= -20 and code >= -20 - @as(i32, @intCast(RT_NAMES.len)) + 1) {
        return RT_NAMES[@intCast(-20 - code)];
    }
    if (code <= 0) return ws.errorName(code);
    return "world stream runtime: unknown error";
}

// ---------------- module state (outside c.mem) ----------------

pub var manager: ws.Manager = .{};
pub var specs: [ws.MAX_CHUNKS]ws.ChunkSpec = undefined;

var configured: bool = false;
var cam_x: f32 = 0;
var cam_y: f32 = 0;
var tick_count: u64 = 0;
var load_count: u64 = 0;
var unload_count: u64 = 0;
var event_count: u64 = 0;
var last_status: i32 = ERR_OK;
var logged: [4096]ws.Event = undefined;
var logged_n: u32 = 0;

/// Clear the wire. Called by `engine.init` on every cart load so a new cart
/// starts unconfigured; a host configures after init and before the first
/// frame (the tables contract).
pub fn reset() void {
    configured = false;
    manager = .{};
    cam_x = 0;
    cam_y = 0;
    tick_count = 0;
    load_count = 0;
    unload_count = 0;
    event_count = 0;
    last_status = ERR_OK;
    logged_n = 0;
}

pub fn enabled() bool {
    return configured;
}

pub fn setCamera(x: f32, y: f32) void {
    cam_x = x;
    cam_y = y;
}

/// Advance the stream by one frame. `engine.frame()` calls this once per
/// frame when the wire is configured; the camera is the host-fed position
/// from `setCamera`. Events are counted and kept in a bounded module log.
pub fn frameTick() void {
    if (!configured) return;
    var evbuf: [ws.MAX_EVENTS_PER_TICK]ws.Event = undefined;
    const r = ws.tick(&manager, cam_x, cam_y, &evbuf);
    last_status = r.status;
    tick_count += 1;
    var i: u32 = 0;
    while (i < r.n_events) : (i += 1) {
        const ev = evbuf[i];
        if (ev.kind == .load) load_count += 1 else unload_count += 1;
        event_count += 1;
        if (logged_n < logged.len) {
            logged[logged_n] = ev;
            logged_n += 1;
        }
    }
}

pub fn tickCount() u64 {
    return tick_count;
}
pub fn loadCount() u64 {
    return load_count;
}
pub fn unloadCount() u64 {
    return unload_count;
}
pub fn eventCount() u64 {
    return event_count;
}
pub fn lastStatus() i32 {
    return last_status;
}
pub fn eventSlice() []const ws.Event {
    return logged[0..logged_n];
}
pub fn specSlice() []const ws.ChunkSpec {
    if (!configured) return &.{};
    return specs[0..@intCast(ws.chunkCount(&manager))];
}

// ---------------- blob reader ----------------

fn u32at(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}
fn f32at(b: []const u8, o: usize) f32 {
    return @as(f32, @bitCast(u32at(b, o)));
}

fn readVisible(b: []const u8, o: usize) ws.VisibleChunk {
    var v = ws.VisibleChunk{
        .terrain = u32at(b, o),
        .rgba = u32at(b, o + 4),
        .flags = u32at(b, o + 8),
        .height = f32at(b, o + 12),
    };
    var fi: usize = 0;
    while (fi < 4) : (fi += 1) {
        const fo = o + 16 + fi * 16;
        v.features[fi] = .{
            .x = f32at(b, fo),
            .y = f32at(b, fo + 4),
            .kind = u32at(b, fo + 8),
            .param = u32at(b, fo + 12),
        };
    }
    return v;
}

/// Parse one `LWCH` blob into `specs` and initialize the manager from its
/// options. Returns 0 or a named negative code. On failure the wire stays
/// unconfigured.
pub fn parseBlob(bytes: []const u8) i32 {
    reset();
    if (bytes.len < BLOB_HEADER) return ERR_BAD_SOURCE;
    if (!std.mem.eql(u8, bytes[0..4], BLOB_MAGIC)) return ERR_BAD_SOURCE;
    if (u32at(bytes, 4) != BLOB_VERSION) return ERR_BAD_SOURCE;
    if (u32at(bytes, 44) != 0) return ERR_BAD_SOURCE;
    const n: u32 = u32at(bytes, 8);
    if (n == 0 or n > ws.MAX_CHUNKS) return ERR_CHUNK_COUNT;
    const want: u64 = BLOB_HEADER + @as(u64, n) * RECORD_BYTES;
    if (@as(u64, bytes.len) != want) return ERR_BAD_SOURCE;
    const prio_raw = u32at(bytes, 40);
    if (prio_raw > 1) return ERR_BAD_PRIORITY;
    const opts = ws.Options{
        .world_w = f32at(bytes, 12),
        .world_h = f32at(bytes, 16),
        .chunk_size = f32at(bytes, 20),
        .load_radius = f32at(bytes, 24),
        .unload_radius = f32at(bytes, 28),
        .frame_budget = u32at(bytes, 32),
        .max_resident = u32at(bytes, 36),
    };
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const ro = BLOB_HEADER + i * RECORD_BYTES;
        specs[i] = .{
            .id = u32at(bytes, ro),
            .build_cost = u32at(bytes, ro + 4),
            .placeholder = readVisible(bytes, ro + 8),
            .content = readVisible(bytes, ro + 88),
        };
    }
    const rc = ws.init(&manager, opts, specs[0..n]);
    if (rc != ERR_OK) {
        manager = .{};
        return rc;
    }
    manager.priority = if (prio_raw == 1) .nearest else .lowest_id;
    configured = true;
    return ERR_OK;
}

/// Configure from a verified `.lilapak` region tagged `CHNK` with the given
/// per-tag index. The pak is served zero-copy and copied into the spec table
/// once, so later pak lifetime follows the pak plane's usual contract.
pub fn configureFromPak(region_index: u32) i32 {
    reset();
    if (!pak.loaded()) return ERR_PAK_NOT_LOADED;
    const count = pak.regionCount();
    if (count < 0) return ERR_PAK_NOT_LOADED;
    var i: u32 = 0;
    while (i < @as(u32, @intCast(count))) : (i += 1) {
        var tag: [4]u8 = undefined;
        var idx: u32 = 0;
        var len: u32 = 0;
        if (pak.region(i, &tag, &idx, &len) != 0) continue;
        if (!std.mem.eql(u8, &tag, CHUNK_TAG)) continue;
        if (idx != region_index) continue;
        const ptr = pak.regionPtr(i) orelse return ERR_PAK_REGION;
        return parseBlob(ptr[0..len]);
    }
    return ERR_PAK_REGION;
}

/// Configure from an `LWCH` blob inside the asset plane at `offset` bytes,
/// read up to the loaded extent `asset.n_bytes`.
pub fn configureFromAsset(offset: u32) i32 {
    reset();
    const end: usize = @min(@as(usize, asset.n_bytes), @as(usize, asset.PLANE_SIZE));
    if (@as(usize, offset) >= end) return ERR_BAD_SOURCE;
    return parseBlob(asset.plane[offset..end]);
}
