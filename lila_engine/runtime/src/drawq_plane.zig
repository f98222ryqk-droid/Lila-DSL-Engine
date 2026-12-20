//! ============================================================================
//! drawq_plane.zig — the VM-side analytic draw plane (OutArena-backed)
//! ============================================================================
//!
//! THE DOCTRINE (docs/OPT_RENDER.md section 8): the draw fns stream
//! `drawq(#arch, [kind,] x, y, z, r, tok, rgba);` rows — one packed row per
//! call, appended to a per-slot ring on this plane. The plane is OUTSIDE
//! c.mem: never hashed (the movie's chain cannot see it), never snapshotted,
//! wiped on load and per frame. The rows ARE the frame's prim table; the
//! bridge stages them into the generated module (lila_mosaic.buildFromDrawq).
//!
//! TWO ROW SHAPES (both spec-owned; spec/render_spec.toml [[drawq_row]]):
//!
//!   * LEGACY 24 B (wire < 19): cx/cy/cz/r f32, rgba u32, token u16, pad.
//!     This is the shape every existing cart carries, bit for bit. A
//!     slot's stride is 12 B when the staged module folded r/rgba/token
//!     (the v87 dead-field elimination), 24 B otherwise.
//!   * ROW64 (wire >= 19): the spec's [[drawq_row]] shape — 64 B, 64-byte
//!     aligned, with a `kind` byte at offset 22 (at compile-time pinned to
//!     gen_spec_registry.zig's DRAWQ_ROW_BYTES/ALIGN). The kind vocabulary
//!     is spec-emitted ([[drawq_kind]]): sphere, glow, box, cylinder,
//!     capsule, mesh. The extra fields (identity quat, four params) are
//!     reserved for the per-kind solvers.
//!
//! STORAGE is the OutArena's DRAWQ section (mmap native / slab chain wasm).
//! There is NO fixed row ceiling: `configure` asks the arena for its size
//! and derives the row capacity from it. A full arena is LOUD: the append
//! latches `ERR_LIMIT_OUT_ARENA` (-34) and `overflowSlot()`, never a silent
//! drop. The .libyte trailer's per-slot caps remain the author's declared
//! ceilings; the loader/checker no longer sum them against a 2048 law.
//!
//! DETERMINISM: rows append in draw order (the VM's execution order); the
//! counting sort downstream is integer-keyed. No allocation here beyond the
//! arena reserve; every byte lives outside c.mem, so the SimArena snapshot
//! hash cannot move.

const std = @import("std");
const mosaic = @import("mosaic.zig");
const out_arena = @import("out_arena.zig");
const layout = @import("layout.zig");
const c = @import("core.zig");

/// True when the linked module is a SYNTHESIZED renderer with folded
/// drawq constants (the staged --render tree swaps mosaic.zig).
pub const FOLDED_RING: bool = @hasDecl(mosaic, "DQ_CONSTS");

/// The slot ceiling (the loader + the checker mirror this number).
pub const MAX_SLOTS: u32 = 16;

/// The row kind that means "inherit the slot's declared kind" (the 6-arg
/// legacy draw form inside a v19 cart).
pub const KIND_INHERIT: u8 = 0xFF;

/// The legacy 24 B SPEC-3 row (unchanged; every existing cart reads this).
pub const Row = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    r: f32,
    rgba: u32,
    token: u16,
    _pad: u16 = 0,
};

/// The spec's 64 B row ([[drawq_row]] row64). The zero-sized 64-aligned
/// field forces @alignOf == 64 without changing the size.
pub const Row64 = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    r: f32,
    rgba: u32,
    token: u16,
    kind: u8,
    flags: u8,
    qx: f32,
    qy: f32,
    qz: f32,
    qw: f32,
    p0: f32,
    p1: f32,
    p2: f32,
    p3: f32,
    _reserved: [8]u8,
};

/// The 24 B view (the dump format and the staged specs' field set).
pub const RowFull = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    r: f32,
    rgba: u32,
    token: u16,
    _pad: u16 = 0,
};

comptime {
    if (@sizeOf(Row) != 24)
        @compileError("drawq.Row must stay 24 bytes (the legacy SPEC-3 row)");
    if (@sizeOf(RowFull) != 24)
        @compileError("drawq.RowFull must be 24 bytes (the SPEC-3 view ABI)");
    // The spec owns these numbers: gen_spec_registry.zig pins
    // DRAWQ_ROW_BYTES/ALIGN against this struct at comptime.
    if (@sizeOf(Row64) != 64)
        @compileError("drawq.Row64 must be 64 bytes (the spec's drawq_row)");
    if (@sizeOf(Row64) % 64 != 0)
        @compileError("drawq.Row64's size must be a multiple of 64");
    if (@offsetOf(Row64, "kind") != 22)
        @compileError("drawq.Row64.kind must sit at offset 22");
}

/// The per-slot row stride for the LEGACY shape, derived from the linked
/// module's DQ_CONSTS at COMPILE time: 12 iff the module is synthesized AND
/// the slot's r/rgba/token are all baked non-null; 24 otherwise.
pub const SLOT_STRIDES: [MAX_SLOTS]u32 = blk: {
    var t: [MAX_SLOTS]u32 = @splat(24);
    if (FOLDED_RING) {
        var i: usize = 0;
        while (i < mosaic.DQ_CONSTS.len and i < MAX_SLOTS) : (i += 1) {
            const dc = mosaic.DQ_CONSTS[i];
            if (dc.r != null and dc.rgba != null and dc.token != null) t[i] = 12;
        }
    }
    break :blk t;
};

// ---------------- the plane state (all static; never hashed) ----------------

const Mode = enum { legacy24, row64 };

var mode: Mode = .legacy24;
var n_slots: u32 = 0;
var kinds: [MAX_SLOTS]u8 = @splat(0);
var caps: [MAX_SLOTS]u32 = @splat(0);
var counts: [MAX_SLOTS]u32 = @splat(0);
/// Diagnostic counters (never hashed, never snapshotted, wiped per frame):
/// appends ATTEMPTED and REFUSED per slot. `counts` stays what landed, so
/// `attempts == counts + refusals` is the plane's own law.
var attempts: [MAX_SLOTS]u32 = @splat(0);
var refusals: [MAX_SLOTS]u32 = @splat(0);
/// bases[s] = the BYTE offset of slot s's ring in the DRAWQ section.
var bases: [MAX_SLOTS + 1]u32 = @splat(0);
var pool_bytes: u32 = 0;
/// 0 = clean; ERR_LIMIT_OUT_ARENA (-34) = the arena is full.
var error_code: i32 = 0;
/// -1 = clean frame; >= 0 = the slot whose ring overflowed.
var overflow_slot: i32 = -1;

inline fn fail(code: i32, slot: u32) void {
    error_code = code;
    overflow_slot = @intCast(slot);
}

/// A refused append: latch the code AND count the slot's refusal.
inline fn refuse(code: i32, slot: u32) void {
    if (slot < MAX_SLOTS) refusals[slot] +%= 1;
    fail(code, slot);
}

fn sectionBytes() u32 {
    const n = out_arena.reservedBytes(.drawq);
    return @intCast(@min(n, std.math.maxInt(u32)));
}

/// Reserve the DRAWQ section (once per load) and publish its length.
/// `want` is the cart's declared need (sum of cap*stride); the SECTION's
/// size is the capacity, and the OutArena's hard cap is the only ceiling.
fn ensureArena(want: u64) i32 {
    if (sectionBytes() == 0) {
        if (want == 0) return c.ERR_LIMIT_OUT_ARENA;
        const n: usize = @intCast(@min(want, @as(u64, out_arena.CAP_BYTES)));
        out_arena.reserve(.drawq, n) catch return c.ERR_LIMIT_OUT_ARENA;
    }
    pool_bytes = sectionBytes();
    if (pool_bytes == 0) return c.ERR_LIMIT_OUT_ARENA;
    return 0;
}

inline fn stride(slot: u32) u32 {
    return if (mode == .row64) 64 else SLOT_STRIDES[slot];
}

// ---------------- the section's little readers/writers ----------------

inline fn rdU32(off: u32) u32 {
    const p = out_arena.ptr(.drawq, off) catch return 0;
    return std.mem.readInt(u32, p[0..4], .little);
}
inline fn rdF32(off: u32) f32 {
    return @bitCast(rdU32(off));
}
inline fn rdU16(off: u32) u16 {
    const p = out_arena.ptr(.drawq, off) catch return 0;
    return std.mem.readInt(u16, p[0..2], .little);
}
inline fn rdU8(off: u32) u8 {
    const p = out_arena.ptr(.drawq, off) catch return 0;
    return p[0];
}

// ---------------- the plane API ----------------

/// Configure the rings from the .libyte's DRAWQ slot-table trailer.
/// `row_abi` is 0 for the legacy 24 B row and 1 for the spec's 64 B row.
/// The capacity comes from the OutArena's DRAWQ section at load — there is
/// no fixed row count. Resets the plane to the load-time posture.
pub fn configure(new_kinds: []const u8, new_caps: []const u16, row_abi: u8) void {
    mode = if (row_abi == 1) .row64 else .legacy24;
    n_slots = @min(@as(u32, @intCast(new_kinds.len)), @as(u32, @intCast(new_caps.len)));
    if (n_slots > MAX_SLOTS) n_slots = MAX_SLOTS;
    error_code = 0;
    overflow_slot = -1;
    // the cart's declared need decides the section's size (bounded by the
    // OutArena's hard cap) — never a fixed row count
    var want: u64 = 0;
    var wi: u32 = 0;
    while (wi < n_slots) : (wi += 1) want += @as(u64, new_caps[wi]) * stride(wi);
    if (ensureArena(want) != 0) {
        n_slots = 0;
        return;
    }
    var acc_bytes: u32 = 0;
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) {
        kinds[s] = new_kinds[s];
        const st = stride(s);
        var cp: u32 = new_caps[s];
        // the arena is the only ceiling: a slot may claim at most the
        // room that is left (the loader's ERR_LIMIT_DRAWQ law is gone)
        if (acc_bytes + cp * st > pool_bytes) {
            const room: u32 = if (acc_bytes < pool_bytes) (pool_bytes - acc_bytes) / st else 0;
            cp = @min(cp, room);
        }
        caps[s] = cp;
        bases[s] = acc_bytes;
        acc_bytes += cp * st;
        counts[s] = 0;
        attempts[s] = 0;
        refusals[s] = 0;
    }
    bases[n_slots] = acc_bytes;
}

/// The per-frame wipe (engine.zig calls it at frame start).
pub fn beginFrame() void {
    var s: u32 = 0;
    while (s < MAX_SLOTS) : (s += 1) {
        counts[s] = 0;
        attempts[s] = 0;
        refusals[s] = 0;
    }
    error_code = 0;
    overflow_slot = -1;
}

/// The load-time wipe.
pub fn resetOnLoad() void {
    n_slots = 0;
    error_code = 0;
    overflow_slot = -1;
    @memset(&attempts, 0);
    @memset(&refusals, 0);
}

/// Append one row to slot `slot`. `kind` is the spec's row kind (or
/// KIND_INHERIT for the 6-arg draw form). LOUD overflow: a full ring or a
/// full arena latches ERR_LIMIT_OUT_ARENA; never a silent drop and never an
/// out-of-bounds write.
pub fn append(slot: u32, kind: u8, row: anytype) void {
    if (slot < MAX_SLOTS) attempts[slot] +%= 1;
    if (slot >= n_slots) {
        refuse(c.ERR_LIMIT_OUT_ARENA, slot);
        return;
    }
    const cnt = counts[slot];
    if (cnt >= caps[slot]) {
        refuse(c.ERR_LIMIT_OUT_ARENA, slot);
        return;
    }
    const st = stride(slot);
    const off = bases[slot] + cnt * st;
    if (off + st > pool_bytes) {
        refuse(c.ERR_LIMIT_OUT_ARENA, slot);
        return;
    }
    var buf: [64]u8 = [_]u8{0} ** 64;
    std.mem.writeInt(u32, buf[0..4], @bitCast(@as(f32, row.cx)), .little);
    std.mem.writeInt(u32, buf[4..8], @bitCast(@as(f32, row.cy)), .little);
    std.mem.writeInt(u32, buf[8..12], @bitCast(@as(f32, row.cz)), .little);
    if (st == 64) {
        std.mem.writeInt(u32, buf[12..16], @bitCast(@as(f32, row.r)), .little);
        const rgba: u32 = row.rgba;
        const tok: u16 = if (@hasField(@TypeOf(row), "token")) row.token else 0;
        const k: u8 = if (kind == KIND_INHERIT) kinds[slot] else kind;
        std.mem.writeInt(u32, buf[16..20], rgba, .little);
        std.mem.writeInt(u16, buf[20..22], tok, .little);
        buf[22] = k;
        buf[23] = if (@hasField(@TypeOf(row), "flags")) row.flags else 0;
        // q at 24..40 (identity unless the row carries one), p at 40..56
        std.mem.writeInt(u32, buf[24..28], @bitCast(@as(f32, 0.0)), .little);
        std.mem.writeInt(u32, buf[28..32], @bitCast(@as(f32, 0.0)), .little);
        std.mem.writeInt(u32, buf[32..36], @bitCast(@as(f32, 0.0)), .little);
        std.mem.writeInt(u32, buf[36..40], @bitCast(@as(f32, 1.0)), .little);
        if (@hasField(@TypeOf(row), "qx")) {
            std.mem.writeInt(u32, buf[24..28], @bitCast(@as(f32, row.qx)), .little);
            std.mem.writeInt(u32, buf[28..32], @bitCast(@as(f32, row.qy)), .little);
            std.mem.writeInt(u32, buf[32..36], @bitCast(@as(f32, row.qz)), .little);
            std.mem.writeInt(u32, buf[36..40], @bitCast(@as(f32, row.qw)), .little);
        }
        if (@hasField(@TypeOf(row), "p0")) {
            std.mem.writeInt(u32, buf[40..44], @bitCast(@as(f32, row.p0)), .little);
            std.mem.writeInt(u32, buf[44..48], @bitCast(@as(f32, row.p1)), .little);
            std.mem.writeInt(u32, buf[48..52], @bitCast(@as(f32, row.p2)), .little);
            std.mem.writeInt(u32, buf[52..56], @bitCast(@as(f32, row.p3)), .little);
        }
    } else {
        if (st == 24) {
            std.mem.writeInt(u32, buf[12..16], @bitCast(@as(f32, row.r)), .little);
            const rgba: u32 = row.rgba;
            const tok: u16 = if (@hasField(@TypeOf(row), "token")) row.token else 0;
            std.mem.writeInt(u32, buf[16..20], rgba, .little);
            std.mem.writeInt(u16, buf[20..22], tok, .little);
        }
    }
    out_arena.put(.drawq, off, buf[0..st]) catch {
        fail(c.ERR_LIMIT_OUT_ARENA, slot);
        return;
    };
    counts[slot] = cnt + 1;
}

pub fn slotCount_all() u32 {
    return n_slots;
}

pub fn slotKind(slot: u32) u8 {
    if (slot >= n_slots) return 0;
    return kinds[slot];
}

pub fn slotCount(slot: u32) u32 {
    if (slot >= n_slots) return 0;
    return counts[slot];
}

/// Appends ATTEMPTED to slot `slot` this frame (landed + refused).
pub fn slotAttempts(slot: u32) u32 {
    if (slot >= MAX_SLOTS) return 0;
    return attempts[slot];
}

/// Appends REFUSED on slot `slot` this frame (ring full or arena full).
pub fn slotRefusals(slot: u32) u32 {
    if (slot >= MAX_SLOTS) return 0;
    return refusals[slot];
}

/// The legacy uniform-ring typed reader. The row64 plane refuses to compile
/// it (stride 64 cannot be read as a 24 B slice); folded rings refuse too.
pub fn slotRows(slot: u32) []const Row {
    if (FOLDED_RING) @compileError("drawq.slotRows is the uniform 24 B ring's typed reader — read through rowFullAt(slot, idx)");
    if (mode == .row64) return &[_]Row{};
    if (slot >= n_slots) return &[_]Row{};
    const n = counts[slot];
    const off = bases[slot];
    const p = out_arena.ptr(.drawq, off) catch return &[_]Row{};
    return @as([*]const Row, @ptrCast(@alignCast(p)))[0..n];
}

/// One row's full 24 B view from the stored row.
pub fn rowFullAt(slot: u32, idx: u32) RowFull {
    if (slot >= n_slots or idx >= counts[slot]) return .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0, .token = 0, ._pad = 0 };
    const st = stride(slot);
    const off = bases[slot] + idx * st;
    var rf: RowFull = .{ .cx = rdF32(off), .cy = rdF32(off + 4), .cz = rdF32(off + 8), .r = 0, .rgba = 0, .token = 0 };
    if (st >= 24) {
        rf.r = rdF32(off + 12);
        rf.rgba = rdU32(off + 16);
        rf.token = rdU16(off + 20);
    }
    if (st == 64) {
        if (FOLDED_RING) {
            if (slot < mosaic.DQ_CONSTS.len) {
                const bc = mosaic.DQ_CONSTS[slot];
                if (bc.r != null) rf.r = bc.r.?;
                if (bc.rgba != null) rf.rgba = bc.rgba.?;
                if (bc.token != null) rf.token = bc.token.?;
            }
        }
    } else if (FOLDED_RING) {
        if (slot < mosaic.DQ_CONSTS.len) {
            const bc = mosaic.DQ_CONSTS[slot];
            if (bc.r != null) rf.r = bc.r.?;
            if (bc.rgba != null) rf.rgba = bc.rgba.?;
            if (bc.token != null) rf.token = bc.token.?;
        }
    }
    return rf;
}

/// One row's full 64 B view (row64 only; null for the legacy shape).
pub fn row64At(slot: u32, idx: u32) ?Row64 {
    if (mode != .row64 or slot >= n_slots or idx >= counts[slot]) return null;
    const off = bases[slot] + idx * 64;
    const tok_kind_flags = rdU32(off + 20);
    return .{
        .cx = rdF32(off),
        .cy = rdF32(off + 4),
        .cz = rdF32(off + 8),
        .r = rdF32(off + 12),
        .rgba = rdU32(off + 16),
        .token = @truncate(tok_kind_flags),
        .kind = @truncate(tok_kind_flags >> 16),
        .flags = @truncate(tok_kind_flags >> 24),
        .qx = rdF32(off + 24),
        .qy = rdF32(off + 28),
        .qz = rdF32(off + 32),
        .qw = rdF32(off + 36),
        .p0 = rdF32(off + 40),
        .p1 = rdF32(off + 44),
        .p2 = rdF32(off + 48),
        .p3 = rdF32(off + 52),
        ._reserved = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    };
}

/// The row's kind byte (row64 only; the legacy shape reports the slot kind).
pub fn kindAt(slot: u32, idx: u32) u8 {
    if (slot >= n_slots or idx >= counts[slot]) return 0;
    if (mode == .row64) return rdU8(bases[slot] + idx * 64 + 22);
    return kinds[slot];
}

pub fn totalRows() u32 {
    var total: u32 = 0;
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) total += counts[s];
    return total;
}

pub fn overflowed() bool {
    return error_code != 0;
}

pub fn overflowSlot() i32 {
    return overflow_slot;
}

/// The error code an append latched (0 = clean; ERR_LIMIT_OUT_ARENA = full).
pub fn errorCode() i32 {
    return error_code;
}

/// The row shape in force: 24 or 64.
pub fn rowBytes() u32 {
    return if (mode == .row64) 64 else 24;
}

/// The OutArena DRAWQ section's size in bytes.
pub fn arenaBytes() u32 {
    return pool_bytes;
}

/// How many rows of the current shape the arena holds.
pub fn arenaCapacityRows() u32 {
    return if (mode == .row64) pool_bytes / 64 else if (pool_bytes >= 24) pool_bytes / 24 else 0;
}

// ---------------- the plane's own gate ----------------

test "the plane's rings hold append order and latch loudly (legacy 24 B)" {
    configure(&[_]u8{ 0, 7 }, &[_]u16{ 2, 1 }, 0);
    beginFrame();
    append(0, KIND_INHERIT, .{ .cx = 1, .cy = 2, .cz = 3, .r = 4, .rgba = 0xAABBCCDD, .token = 640 });
    append(0, KIND_INHERIT, .{ .cx = 5, .cy = 6, .cz = 7, .r = 8, .rgba = 0x11223344 });
    append(1, KIND_INHERIT, .{ .cx = 9, .cy = 0, .cz = 0, .r = 1, .rgba = 2, .token = 3 });
    try std.testing.expectEqual(@as(u32, 3), totalRows());
    try std.testing.expectEqual(@as(u32, 24), rowBytes());
    const rows0 = slotRows(0);
    try std.testing.expectEqual(@as(usize, 2), rows0.len);
    try std.testing.expectEqual(@as(f32, 1), rows0[0].cx);
    try std.testing.expectEqual(@as(u16, 640), rows0[0].token);
    try std.testing.expect(!overflowed());
    append(1, KIND_INHERIT, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });
    try std.testing.expect(overflowed());
    try std.testing.expectEqual(@as(i32, c.ERR_LIMIT_OUT_ARENA), errorCode());
    beginFrame();
    try std.testing.expect(!overflowed());
    append(9, KIND_INHERIT, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });
    try std.testing.expectEqual(@as(i32, 9), overflowSlot());
    resetOnLoad();
    try std.testing.expectEqual(@as(u32, 0), slotCount_all());
    try std.testing.expectEqual(@as(u32, 0), totalRows());
}

test "the 64 B row carries its kind and starts 64-byte aligned" {
    configure(&[_]u8{ 0, 1 }, &[_]u16{ 4, 4 }, 1);
    beginFrame();
    try std.testing.expectEqual(@as(u32, 64), rowBytes());
    append(0, 0, .{ .cx = 1, .cy = 0, .cz = 0, .r = 1, .rgba = 0xFF0000FF, .token = 0 });
    append(0, 2, .{ .cx = 2, .cy = 0, .cz = 0, .r = 1, .rgba = 0x00FF00FF, .token = 0 });
    append(0, 5, .{ .cx = 3, .cy = 0, .cz = 0, .r = 1, .rgba = 0x0000FFFF, .token = 0 });
    try std.testing.expectEqual(@as(u32, 3), totalRows());
    try std.testing.expectEqual(@as(u8, 0), kindAt(0, 0));
    try std.testing.expectEqual(@as(u8, 2), kindAt(0, 1));
    try std.testing.expectEqual(@as(u8, 5), kindAt(0, 2));
    const rf = rowFullAt(0, 2);
    try std.testing.expectEqual(@as(f32, 3), rf.cx);
    // the arena base is page-aligned, and every 64 B stride keeps alignment
    const base = @intFromPtr((out_arena.ptr(.drawq, 0) catch unreachable));
    try std.testing.expectEqual(@as(usize, 0), base % 64);
    // 6-arg draws inside a v19 cart inherit the slot kind
    append(1, KIND_INHERIT, .{ .cx = 0, .cy = 0, .cz = 0, .r = 1, .rgba = 0, .token = 0 });
    try std.testing.expectEqual(@as(u8, 1), kindAt(1, 0));
    resetOnLoad();
}

test "all six spec kinds survive the row store with their token" {
    configure(&[_]u8{0}, &[_]u16{6}, 1);
    beginFrame();
    var k: u8 = 0;
    while (k < 6) : (k += 1) {
        append(0, k, .{
            .cx = @as(f32, @floatFromInt(k)),
            .cy = 0,
            .cz = 0,
            .r = 1,
            .rgba = 0xFFFFFFFF,
            .token = @as(u16, k) * 640,
        });
    }
    try std.testing.expectEqual(@as(u32, 6), totalRows());
    k = 0;
    while (k < 6) : (k += 1) {
        try std.testing.expectEqual(k, kindAt(0, k));
        try std.testing.expectEqual(@as(u16, @as(u16, k) * 640), rowFullAt(0, k).token);
    }
    // the arena's rows are the ONLY ceiling: the 7th row latches -34
    append(0, 0, .{ .cx = 0, .cy = 0, .cz = 0, .r = 1, .rgba = 0, .token = 0 });
    try std.testing.expectEqual(@as(i32, c.ERR_LIMIT_OUT_ARENA), errorCode());
    resetOnLoad();
}
