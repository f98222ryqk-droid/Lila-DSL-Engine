//! ============================================================================
//! drawq_plane.zig — v78 OPT_RENDER STAGED-B: the VM-side analytic draw plane
//! ============================================================================
//!
//! THE DOCTRINE (docs/OPT_RENDER.md section 8): the draw fns stream
//! `drawq(#arch, x, y, z, r, tok, rgba);` rows — one packed row per
//! archetype, appended to a per-archetype RING on this plane. The plane is
//! the texmap/drawlist doctrine applied to geometry: OUTSIDE c.mem — never
//! hashed (the movie's chain cannot see it), never snapshotted (rewind
//! never restores it), wiped on load and per frame. The rows ARE the
//! frame's prim table; the bridge stages them into the generated module
//! (lila_mosaic.buildFromDrawq) with zero host code.
//!
//! THE ONE-LEAF LAW: the interpreter AND both AOT tiers append through the
//! ONE lila_drawq leaf (lila_aot_bridge.zig) — the plane is tier-identical
//! by construction, and `runner --dump-drawq` proves it as a byte
//! differential (the movie chain covers only c.mem).
//!
//! CAPACITIES ARE HARD RING LIMITS: the ::render block's per-slot `cap` is
//! a ceiling the checker AND the loader both validate (max 16 slots, ring
//! sum <= 2048 — ERR_LIMIT_DRAWQ). Overflow is LOUD, never a silent drop:
//! the plane latches the offending slot (overflowSlot(); -1 = clean) and
//! the host fails the run — dropped draws are corruption, not degradation.
//!
//! DETERMINISM: rows append in draw order (the VM's execution order); the
//! counting sort downstream is integer-keyed — the whole-loop determinism
//! proofs extend the v27 drawlist law unchanged. No allocation anywhere;
//! all state is static (module state, per-game, never hashed).
//!
//! THE ROW ABI (SPEC-3, pinned in gen_gates.zig + gen_spec_registry.zig):
//! 24 B packed — cx/cy/cz: f32, r: f32, rgba: u32, token: u16 (+2 pad).
//! token is the row's u16 PAYLOAD, clamped to [0, 65535] on append;
//! per-kind meaning by the manifest's contract (capsule: the Q8.8
//! half-length; sphere/glow/box: ignored).
//!
//! v87 R3 — THE DEAD-FIELD ELIMINATION: when the synthesized module (the
//! staged tree's mosaic.zig) exports DQ_CONSTS — the folded per-slot
//! constants the collect-time analysis proved — a slot whose r/rgba/token
//! are ALL baked non-null stores 12 B rows (cx, cy, cz only — the folded
//! fields never touch memory); every reader reconstitutes the full 24 B
//! view via rowFull()/rowFullAt() (the baked constants re-injected — the
//! values are the ones the VM leaf received, so the DQPL dump and the
//! staged specs are byte-identical to the 24 B path; the e2e's compares
//! stay green by construction). A slot with a VARYING field (DQ_CONSTS
//! entry carries a null — e.g. drawq(#orbs, ..., e.r, ...) with a
//! field-read radius) KEEPS the full 24 B row: the null is the module's
//! own "not folded" mark (RG-DQ's law — "no fold, the row keeps every
//! field"), and the varying value rides the row. v89 FIX: the fold used
//! to drop the varying fields of a partially-folded slot silently
//! (r=0 spheres in the render_demo e2e's record leg); the per-slot
//! stride below is the loud, correct form. The unstaged engine links the
//! GENERIC mosaic (no DQ_CONSTS -> @hasDecl false) and keeps the 24 B
//! row everywhere: the default path is unchanged, the split is the
//! synthesized module's own.

const std = @import("std");
const mosaic = @import("mosaic.zig");

/// True when the linked module is a SYNTHESIZED renderer with folded
/// drawq constants (the staged --render tree swaps mosaic.zig).
pub const FOLDED_RING: bool = @hasDecl(mosaic, "DQ_CONSTS");

/// The slot ceiling (the loader + the checker mirror this number).
pub const MAX_SLOTS: u32 = 16;

/// The ring POOL: the sum of all slots' capacities (the plane's total row
/// budget — the loader + the checker mirror this number; it matches
/// mosaic.MOSAIC_MAX_PRIMS, the module's 2K content cap).
pub const MAX_RING_ROWS: u32 = 2048;

/// The STORED ring row: ALWAYS the 24 B SPEC-3 ABI shape (cx, cy, cz, r,
/// rgba, token) — the type is the ABI; the per-slot STRIDE decides how
/// much of it a slot actually stores (12 B when the module's DQ_CONSTS
/// baked r/rgba/token all non-null, 24 B otherwise).
pub const Row = extern struct {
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
        @compileError("drawq.Row must be 24 bytes (the Staged-B packed row ABI — SPEC-3)");
    if (@offsetOf(Row, "token") != 20)
        @compileError("drawq.Row.token must sit at offset 20 (the Staged-B packed row ABI — SPEC-3)");
    if (@sizeOf(RowFull) != 24)
        @compileError("drawq.RowFull must be 24 bytes (the SPEC-3 view ABI)");
}

/// The per-slot row stride, derived from the linked module's DQ_CONSTS at
/// COMPILE time: 12 iff the module is synthesized AND the slot's
/// r/rgba/token are all baked non-null (provably constant — dropping them
/// is bit-safe); 24 otherwise (generic engine, a varying field, a
/// no-call-site slot, or a slot beyond the manifest's table — the safe
/// default keeps every field).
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

/// The byte budget of the ring pool (the hard memory bound; the row
/// COUNT ceiling stays MAX_RING_ROWS — the loader's ERR_LIMIT_DRAWQ law).
const POOL_BYTES: u32 = MAX_RING_ROWS * 24;

/// The FULL 24 B row view (the SPEC-3 ABI shape — the dump format and the
/// staged specs' field set). On the folded ring the folded fields come
/// from the module's baked DQ_CONSTS; on the generic ring the view IS the
/// stored row.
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
    if (@sizeOf(RowFull) != 24)
        @compileError("drawq.RowFull must be 24 bytes (the SPEC-3 view ABI)");
}

/// One row's full view from a STORED row value (the folded constants
/// re-injected from the linked module's table for every non-null field —
/// the values the VM leaf received, so the bytes match the 24 B path
/// exactly; a null field means "not folded" and the row's own value
/// rides through). The stored-row reader is rowFullAt (the per-slot
/// stride walks the byte pool); this value-form is the RG-DQ round-trip
/// surface.
pub fn rowFull(slot: u32, row: Row) RowFull {
    var rf: RowFull = .{
        .cx = row.cx,
        .cy = row.cy,
        .cz = row.cz,
        .r = row.r,
        .rgba = row.rgba,
        .token = row.token,
    };
    if (FOLDED_RING) {
        if (slot < mosaic.DQ_CONSTS.len) {
            const bc = mosaic.DQ_CONSTS[slot];
            if (bc.r != null) rf.r = bc.r.?;
            if (bc.rgba != null) rf.rgba = bc.rgba.?;
            if (bc.token != null) rf.token = bc.token.?;
        }
    }
    return rf;
}

/// One row's full view, read from the ring at (slot, idx) — THE unified
/// reader for both layouts: a 24 B slot reads every field from the pool,
/// a 12 B slot reads cx/cy/cz and re-injects the baked constants (all
/// three are non-null by the stride's own definition). Byte-identical to
/// what the 24 B uniform ring would have staged.
pub fn rowFullAt(slot: u32, idx: u32) RowFull {
    if (slot >= n_slots or idx >= counts[slot]) return .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0, .token = 0, ._pad = 0 };
    const st = SLOT_STRIDES[slot];
    const off = bases[slot] + idx * st;
    var rf: RowFull = .{ .cx = rdF32(off), .cy = rdF32(off + 4), .cz = rdF32(off + 8), .r = 0, .rgba = 0, .token = 0 };
    if (st == 24) {
        rf.r = rdF32(off + 12);
        rf.rgba = rdU32(off + 16);
        rf.token = @truncate(rdU32(off + 20));
    }
    if (FOLDED_RING) {
        if (slot < mosaic.DQ_CONSTS.len) {
            const bc = mosaic.DQ_CONSTS[slot];
            if (bc.r != null) rf.r = bc.r.?;
            if (bc.rgba != null) rf.rgba = bc.rgba.?;
            if (bc.token != null) rf.token = bc.token.?;
        }
    }
    return rf;
}

// ---------------- the byte pool's little readers/writers ----------------

inline fn rdF32(off: u32) f32 {
    return @bitCast(std.mem.readInt(u32, pool[off..][0..4], .little));
}
inline fn rdU32(off: u32) u32 {
    return std.mem.readInt(u32, pool[off..][0..4], .little);
}
inline fn wrF32(off: u32, v: f32) void {
    std.mem.writeInt(u32, pool[off..][0..4], @bitCast(v), .little);
}
inline fn wrU32(off: u32, v: u32) void {
    std.mem.writeInt(u32, pool[off..][0..4], v, .little);
}
inline fn wrU16(off: u32, v: u16) void {
    std.mem.writeInt(u16, pool[off..][0..2], v, .little);
}

// ---------------- the plane state (all static; never hashed) ----------------

var n_slots: u32 = 0;
var kinds: [MAX_SLOTS]u8 = @splat(0);
var caps: [MAX_SLOTS]u16 = @splat(0);
var counts: [MAX_SLOTS]u32 = @splat(0);
/// bases[s] = the BYTE offset of slot s's ring in the pool; the
/// prefix-sum makes every append O(1) with zero searching. Rows are
/// addressed as bases[s] + idx * SLOT_STRIDES[s] (12 B or 24 B per slot).
var bases: [MAX_SLOTS + 1]u32 = @splat(0);
/// The ring pool, as BYTES: at most 2048 rows of 24 B (the worst case);
/// a fully-folded slot's rows touch only the first 12 B each. 4-aligned
/// so the uniform-ring typed reader can cast rows in place.
var pool: [POOL_BYTES]u8 align(4) = undefined;
/// -1 = clean frame; >= 0 = the slot whose ring overflowed (a HAND-CRAFTED
/// cart appending to a foreign slot latches here too — contract loudness);
/// the host reads it through engine.zig (c.drawq_overflow_slot) and fails
/// the run.
var overflow_slot: i32 = -1;

/// Configure the rings from the .libyte's DRAWQ slot-table trailer (the
/// loader's call — kinds/caps in DECLARATION order). The loader validates
/// the ceilings (n <= MAX_SLOTS, sum <= MAX_RING_ROWS -> ERR_LIMIT_DRAWQ)
/// BEFORE this runs; a host calling configure directly owns the same law
/// (defensively, caps beyond the ROW ceiling and the byte pool are
/// clamped into them — never a write out of bounds). Resets the plane to
/// the load-time posture.
pub fn configure(new_kinds: []const u8, new_caps: []const u16) void {
    n_slots = @min(@as(u32, @intCast(new_kinds.len)), @as(u32, @intCast(new_caps.len)));
    if (n_slots > MAX_SLOTS) n_slots = MAX_SLOTS;
    var acc_rows: u32 = 0; // the ROW ceiling (the loader's ERR_LIMIT_DRAWQ law)
    var acc_bytes: u32 = 0; // the pool's hard byte bound
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) {
        const k = new_kinds[s];
        var cp: u32 = new_caps[s];
        kinds[s] = k;
        const st = SLOT_STRIDES[s];
        if (acc_rows + cp > MAX_RING_ROWS) cp = if (acc_rows < MAX_RING_ROWS) MAX_RING_ROWS - acc_rows else 0;
        // 12 B strides can fit MORE rows than the 24 B pool would — the
        // byte bound is the memory's own law (a lying table gets the
        // clamp, never an out-of-bounds write)
        if (acc_bytes + cp * st > POOL_BYTES) {
            const room: u32 = if (acc_bytes < POOL_BYTES) (POOL_BYTES - acc_bytes) / st else 0;
            cp = @min(cp, room);
        }
        caps[s] = @intCast(@min(cp, std.math.maxInt(u16)));
        bases[s] = acc_bytes;
        acc_rows += caps[s];
        acc_bytes += caps[s] * st;
        counts[s] = 0;
    }
    bases[n_slots] = acc_bytes;
    overflow_slot = -1;
}

/// The per-frame wipe (engine.zig calls it at frame start — the plane is a
/// per-frame sibling of the sprite stream). Counts and the overflow latch
/// clear; the ring configuration survives (it is the cart's, not the
/// frame's).
pub fn beginFrame() void {
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) counts[s] = 0;
    overflow_slot = -1;
}

/// The load-time wipe (a cart reload must never see the previous cart's
/// rings — the same zeroing law the asset plane honors). Clears the whole
/// configuration; the next configure() rebuilds it.
pub fn resetOnLoad() void {
    n_slots = 0;
    overflow_slot = -1;
}

/// Append one row to slot `slot`. LOUD overflow: a full ring or a foreign
/// slot latches (never a silent drop, never an out-of-bounds write). The
/// row literal may omit `token` (defaults 0) — the interpreter leaf and
/// the AOT snippets both fill it. The slot's stride decides what lands in
/// the pool: 12 B (the folded fields live in the module's DQ_CONSTS —
/// the values the caller passed are provably the baked ones) or the full
/// 24 B (a varying field rides the row).
pub fn append(slot: u32, row: anytype) void {
    if (slot >= n_slots) {
        // contract loudness: the checker resolves #arch against the slot
        // table, so only a hand-crafted cart lands here — latch it
        overflow_slot = @intCast(slot);
        return;
    }
    const cnt = counts[slot];
    if (cnt >= caps[slot]) {
        overflow_slot = @intCast(slot);
        return;
    }
    const st = SLOT_STRIDES[slot];
    const off = bases[slot] + cnt * st;
    wrF32(off, row.cx);
    wrF32(off + 4, row.cy);
    wrF32(off + 8, row.cz);
    if (st == 24) {
        // the un-folded (or generic) row: every field is stored — the
        // varying ones are read back by rowFullAt, the baked ones are
        // re-injected bit-identically
        wrF32(off + 12, row.r);
        wrU32(off + 16, row.rgba);
        wrU16(off + 20, if (@hasField(@TypeOf(row), "token")) row.token else 0);
    }
    counts[slot] = cnt + 1;
}

/// The number of configured slots (the --dump-drawq header field).
pub fn slotCount_all() u32 {
    return n_slots;
}

/// The slot's ring kind byte (the manifest's wire byte — SPEC-4 reads it
/// back after configure to prove the round-trip).
pub fn slotKind(slot: u32) u8 {
    if (slot >= n_slots) return 0;
    return kinds[slot];
}

/// The slot's resident row count (append order — declaration order across
/// slots, draw order within a slot; the bridge walks exactly this).
pub fn slotCount(slot: u32) u32 {
    if (slot >= n_slots) return 0;
    return counts[slot];
}

/// The slot's rows as STORED values (append order = draw order = the
/// deterministic law). THE UNIFORM-RING READER: valid on the generic
/// engine (every slot strides 24 B); the folded tree strides rows per
/// slot (12 B / 24 B) so a typed slice cannot span them — it refuses to
/// COMPILE there, and every folded-tree reader goes through rowFullAt
/// (the reconstituting reader). In-file/generic-tree callers (the plane's
/// own gate, gen_gates' SPEC-4, test_render_demo) keep this typed path.
pub fn slotRows(slot: u32) []const Row {
    if (FOLDED_RING) @compileError("drawq.slotRows is the uniform 24 B ring's typed reader; the folded tree strides rows per slot (SLOT_STRIDES) — read through rowFullAt(slot, idx)");
    if (slot >= n_slots) return &[_]Row{};
    const n = counts[slot];
    const off = bases[slot];
    return @as([*]const Row, @ptrCast(@alignCast(pool[off..].ptr)))[0..n];
}

/// Total rows across all slots (engine.zig's zero-work fast path).
pub fn totalRows() u32 {
    var total: u32 = 0;
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) total += counts[s];
    return total;
}

/// True when any append latched this frame (the LOUD error — engine.zig
/// surfaces it; the host fails the run).
pub fn overflowed() bool {
    return overflow_slot >= 0;
}

/// The latched slot (-1 = clean). A foreign-slot append latches its slot
/// index; a ring overflow latches the ring's slot.
pub fn overflowSlot() i32 {
    return overflow_slot;
}

// ---------------- the plane's own gate (SPEC-4's law, host-side twin) ----------------

test "the plane's rings hold append order and latch loudly" {
    const kinds_t = [2]u8{ 0, 7 };
    const caps_t = [2]u16{ 2, 1 };
    configure(&kinds_t, &caps_t);
    beginFrame();
    append(0, .{ .cx = 1, .cy = 2, .cz = 3, .r = 4, .rgba = 0xAABBCCDD, .token = 640 });
    append(0, .{ .cx = 5, .cy = 6, .cz = 7, .r = 8, .rgba = 0x11223344 }); // token defaults 0
    append(1, .{ .cx = 9, .cy = 0, .cz = 0, .r = 1, .rgba = 2, .token = 3 });
    try std.testing.expectEqual(@as(u32, 3), totalRows());
    const rows0 = slotRows(0);
    try std.testing.expectEqual(@as(usize, 2), rows0.len);
    try std.testing.expectEqual(@as(f32, 1), rows0[0].cx);
    try std.testing.expectEqual(@as(u16, 640), rows0[0].token);
    try std.testing.expectEqual(@as(u16, 0), rows0[1].token);
    try std.testing.expectEqual(@as(u32, 1), slotCount(1));
    try std.testing.expect(!overflowed());
    // both overflow classes latch: full ring, foreign slot
    append(1, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 }); // ring 1 is full (cap 1)
    try std.testing.expect(overflowed());
    try std.testing.expectEqual(@as(i32, 1), overflowSlot());
    beginFrame();
    try std.testing.expect(!overflowed());
    append(9, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 }); // foreign slot
    try std.testing.expectEqual(@as(i32, 9), overflowSlot());
    // counts never exceed caps; a reset rebuilds cleanly
    try std.testing.expectEqual(@as(u32, 0), slotCount(9));
    resetOnLoad();
    try std.testing.expectEqual(@as(u32, 0), slotCount_all());
    try std.testing.expectEqual(@as(u32, 0), totalRows());
    // restore the gate's posture for any test that runs after this one
    configure(&kinds_t, &caps_t);
    beginFrame();
    resetOnLoad();
}

test "configure clamps a lying table into the pool (never OOB)" {
    var big_kinds: [MAX_SLOTS + 4]u8 = @splat(0);
    var big_caps: [MAX_SLOTS + 4]u16 = @splat(4096);
    configure(&big_kinds, &big_caps);
    try std.testing.expectEqual(MAX_SLOTS, slotCount_all());
    // the pool law: slot 0 swallows the whole 2048-row budget, every later
    // slot clamps to an empty ring — the loader would have refused this
    // table outright (ERR_LIMIT_DRAWQ); a host bypassing it gets the clamp,
    // never an out-of-bounds write
    try std.testing.expectEqual(@as(u16, 2048), caps[0]);
    var s: u32 = 1;
    while (s < MAX_SLOTS) : (s += 1) try std.testing.expectEqual(@as(u16, 0), caps[s]);
    s = 0;
    while (s < MAX_SLOTS) : (s += 1) {
        const rows = slotRows(s);
        try std.testing.expect(rows.len == 0); // empty frame after configure
        append(s, .{ .cx = 0, .cy = 0, .cz = 0, .r = 1, .rgba = 0xFFFFFFFF, .token = 1 });
    }
    // slot 0's row landed; the empty rings latched their overflow (loud)
    try std.testing.expectEqual(@as(u32, 1), totalRows());
    try std.testing.expect(overflowed());
    resetOnLoad();
}
