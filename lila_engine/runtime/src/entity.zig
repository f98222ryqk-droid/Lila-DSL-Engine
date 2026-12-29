//! LILA entity system (manual section 2):
//! - u32 handle = (12-bit generation << 20) | 20-bit index
//! - dense SoA rows: entity index = row coordinate
//! - 1-bit existence bitmaps in u64 blocks, ctz scan iteration
//! - bit-packed fields (arbitrary bit boundaries, RMW via 8-byte windows)
//! - cold fields in separate slot-indexed arrays with side-table gens

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");
const bitops = @import("bits.zig");

// v93 slice 1: every entity-plane base is a RUNTIME read from the live
// LayoutTable, not a comptime constant. `current` holds the legacy bases, so
// the bytes are identical (both goldens prove it); a later from-cart table
// can move a plane without touching these functions.
pub inline fn genBase(t: u32) u32 {
    return layout.addr(.meta) + t * c.META_STRIDE;
}
pub inline fn bitmapBase(t: u32) u32 {
    return genBase(t) + c.MAX_ENT * 2;
}
pub inline fn denseBase(t: u32) u32 {
    return layout.addr(.dense) + t * c.DENSE_TYPE_STRIDE;
}
pub inline fn coldBase(t: u32) u32 {
    return layout.addr(.cold) + t * c.COLD_TYPE_STRIDE;
}
pub inline fn coldGenBase(t: u32) u32 {
    return layout.addr(.coldgen) + t * c.MAX_ENT * 2;
}

pub fn resetAll() void {
    const base = layout.addr(.entities);
    @memset(c.mem[base .. base + layout.len(.entities)], 0);
}

pub fn genOf(t: u32, idx: u32) u16 {
    return genAtBase(genBase(t), idx);
}

/// v26: genOf with a precomputed base (the hot passes hoist genBase once —
/// the word read is still per-call, so mid-pass kills/spawns are seen).
pub inline fn genAtBase(gen_base: u32, idx: u32) u16 {
    return c.rd16(gen_base + idx * 2);
}

pub fn isAlive(t: u32, idx: u32) bool {
    return aliveAtBase(bitmapBase(t), idx);
}

/// v26: isAlive with a precomputed base (see genAtBase).
pub inline fn aliveAtBase(bm_base: u32, idx: u32) bool {
    const w = idx >> 6;
    const bit = idx & 63;
    const word = if (bit < 32) c.rd32(bm_base + w * 8) else c.rd32(bm_base + w * 8 + 4);
    return (word >> @intCast(bit & 31)) & 1 != 0;
}

// ---------------- v93 slice 4: generational handles + ONE free list ----------------
//
// HANDLE SPLIT (chosen, and why): 20-bit INDEX + 12-bit GENERATION, in the
// existing layout `(gen << 20) | idx`. It is not a new split: every shipped
// .libyte, every recorded movie and both goldens already use it, so changing
// it would move the goldens for no gain. 20 bits covers 1,048,576 slots (the
// profile caps MAX_ENT at 512 today, and the huge profile at 4096); 12 bits
// gives 4096 generations before a wrap. A wrap needs 4096 kill/spawn cycles
// on the SAME slot, and only then can an ABA alias appear.

pub const HandleError = error{ StaleHandle, DeadEntity, BadHandle };

pub inline fn packHandle(gen: u32, idx: u32) u32 {
    return ((gen & 0xFFF) << 20) | (idx & 0xFFFFF);
}
pub inline fn handleIndex(h: u32) u32 {
    return h & 0xFFFFF;
}
pub inline fn handleGen(h: u32) u32 {
    return (h >> 20) & 0xFFF;
}

/// The ONE validity check: a handle is good only when its index is in range,
/// its generation matches the slot's CURRENT generation, and the slot is
/// alive. A reused slot has a newer generation, so an old handle fails with
/// `StaleHandle` — the ABA case returns a clean error instead of reading the
/// new occupant's data.
pub fn validate(t: u32, h: u32) HandleError!u32 {
    if (t >= c.n_entities) return HandleError.BadHandle;
    const idx = handleIndex(h);
    if (idx >= c.maxLive(t)) return HandleError.BadHandle;
    if (handleGen(h) != genOf(t, idx)) return HandleError.StaleHandle;
    if (!isAlive(t, idx)) return HandleError.DeadEntity;
    return idx;
}

pub fn isValid(t: u32, h: u32) bool {
    _ = validate(t, h) catch return false;
    return true;
}

/// ONE free list, shared by every type: a LIFO of `(t << 9) | idx` entries.
/// Module state (outside c.mem), so it is never hashed; reset by the loader.
pub const FREE_CAP: u32 = c.MAX_TYPES * c.MAX_ENT;
pub var free_stack: [FREE_CAP]u32 = undefined;
pub var free_n: u32 = 0;

pub fn freeReset() void {
    free_n = 0;
}

pub fn freePush(t: u32, idx: u32) void {
    if (free_n >= FREE_CAP) return; // full list: the bitmap scan still finds the slot
    free_stack[free_n] = (t << 9) | (idx & 511);
    free_n += 1;
}

/// Newest free slot of type `t`, or null. Removal is a swap with the top, so
/// the list stays compact and the order stays deterministic.
fn freePop(t: u32) ?u32 {
    var i = free_n;
    while (i > 0) {
        i -= 1;
        const e = free_stack[i];
        if (e >> 9 == t) {
            free_n -= 1;
            free_stack[i] = free_stack[free_n];
            return e & 511;
        }
    }
    return null;
}

/// Turn a free slot into a live one: set the bit, zero every row, mirror the
/// cold generation, and return the handle. Shared by both allocation paths.
fn activate(t: u32, idx: u32) u32 {
    const bm = bitmapBase(t);
    const w = idx >> 6;
    const bit = idx & 63;
    const g = genOf(t, idx);
    if (bit < 32) {
        const v = c.rd32(bm + w * 8);
        c.wr32(bm + w * 8, v | (@as(u32, 1) << @intCast(bit)));
    } else {
        const v = c.rd32(bm + w * 8 + 4);
        c.wr32(bm + w * 8 + 4, v | (@as(u32, 1) << @intCast(bit - 32)));
    }
    const rb = c.rowBytes(t);
    if (rb > 0) @memset(c.mem[denseBase(t) + idx * rb .. denseBase(t) + idx * rb + rb], 0);
    const cb = c.coldBytes(t);
    if (cb > 0) @memset(c.mem[coldBase(t) + idx * cb .. coldBase(t) + idx * cb + cb], 0);
    var ka: u32 = 0;
    while (ka < c.n_arrs) : (ka += 1) {
        if (c.arr_ent[ka] == t) {
            const row = c.earrRow(ka, idx);
            const row_bytes = c.earrRowBytes(ka);
            @memset(c.mem[row .. row + row_bytes], 0);
        }
    }
    c.wr16(coldGenBase(t) + idx * 2, g);
    return packHandle(g, idx);
}

/// Spawn: pop the ONE free list first (a freed slot is reused before a new
/// one is touched), then fall back to the complement-bitmap ctz scan. Returns
/// 0xFFFFFFFF when the type is full; a denied spawn is COUNTED.
pub fn spawn(t: u32) u32 {
    if (t >= c.n_entities) return 0xFFFFFFFF;
    if (freePop(t)) |idx| {
        if (idx < c.maxLive(t) and !isAlive(t, idx)) return activate(t, idx);
        // a stale entry (slot already live or out of cap) is dropped silently
    }
    const bm = bitmapBase(t);
    var w: u32 = 0;
    while (w < c.BM_WORDS) : (w += 1) {
        const live = c.rd32(bm + w * 8) | (@as(u64, c.rd32(bm + w * 8 + 4)) << 32);
        const free = ~live;
        if (free != 0) {
            const bit: u32 = @ctz(free);
            const idx = w * 64 + bit;
            if (idx >= c.maxLive(t)) continue; // respect per-type cap
            // v93 slice 4: ONE activation path for both allocation routes
            // (the free list and this scan) — same bytes, same order.
            return activate(t, idx);
        }
    }
    c.spawn_denied_total +%= 1;
    return 0xFFFFFFFF;
}

/// Kill: clear existence bit + increment slot generation (12-bit wrap).
/// Stale handles referencing the old generation fail their gen check for free.
pub fn kill(t: u32, idx: u32) void {
    if (t >= c.MAX_TYPES) return; // v14: crafted tf/table operands — never a trap
    if (idx >= c.MAX_ENT) return;
    const w = idx >> 6;
    const bit = idx & 63;
    const addr = bitmapBase(t) + w * 8 + (if (bit < 32) @as(u32, 0) else @as(u32, 4));
    const sh: u5 = @intCast(bit & 31);
    const v = c.rd32(addr);
    if ((v >> sh) & 1 == 0) return; // already dead
    c.wr32(addr, v & ~(@as(u32, 1) << sh));
    const g = (genOf(t, idx) +% 1) & 0xFFF;
    c.wr16(genBase(t) + idx * 2, g);
    c.wr16(coldGenBase(t) + idx * 2, g);
    // v93 slice 4: the slot joins the ONE free list, so the next spawn of
    // this type reuses it rather than scanning past it.
    freePush(t, idx);
}

pub fn count(t: u32) u32 {
    if (t >= c.MAX_TYPES) return 0; // v14: soft-land out-of-range types
    var n: u32 = 0;
    const bm = bitmapBase(t);
    var w: u32 = 0;
    while (w < c.BM_WORDS) : (w += 1) {
        const lo = c.rd32(bm + w * 8);
        const hi = c.rd32(bm + w * 8 + 4);
        // widen BEFORE adding: @popCount(u32) is u6, and 32+32=64 overflows
        // u6 — latent until a fully-populated bitmap word exists (>512 live
        // entities), which the v6 capacity knob just made reachable
        n += bitops.popcount32(lo) + bitops.popcount32(hi);
    }
    return n;
}

/// Iterator: find next live index >= `from`; returns 0xFFFFFFFF at end.
/// v93 slice 4: ONE 64-bit word load + ONE mask + ONE ctz per word (one
/// branch per word, not per element). Order is still ASCENDING SLOT INDEX —
/// the same order the two-dword version produced, which is what every gate
/// cart and the goldens depend on. `nextLiveLegacy` keeps the old code so
/// the suite can prove the two iterators agree everywhere.
pub fn nextLive(t: u32, from: u32) u32 {
    if (t >= c.MAX_TYPES) return 0xFFFFFFFF; // v14: soft-land out-of-range types
    const bm = bitmapBase(t);
    var w: u32 = from >> 6;
    if (w >= c.BM_WORDS) return 0xFFFFFFFF;
    while (w < c.BM_WORDS) : (w += 1) {
        var word = std.mem.readInt(u64, c.mem[bm + w * 8 ..][0..8], .little);
        if (w == from >> 6) {
            const bit: u6 = @intCast(from & 63);
            word &= ~((@as(u64, 1) << bit) - 1);
        }
        // v93 slice 5: the ctz helper from bits.zig (same instruction)
        if (word != 0) return w * 64 + bitops.ctz64(word);
    }
    return 0xFFFFFFFF;
}

/// The pre-slice-4 iterator, kept verbatim as the differential reference.
pub fn nextLiveLegacy(t: u32, from: u32) u32 {
    if (t >= c.MAX_TYPES) return 0xFFFFFFFF; // v14: soft-land out-of-range types
    const bm = bitmapBase(t);
    var w: u32 = from >> 6;
    if (w >= c.BM_WORDS) return 0xFFFFFFFF;
    while (w < c.BM_WORDS) : (w += 1) {
        const lo = c.rd32(bm + w * 8);
        const hi = c.rd32(bm + w * 8 + 4);
        var mask_lo: u32 = 0;
        var mask_hi: u64 = 0;
        if (w == from >> 6) {
            const bit = from & 63;
            if (bit < 32) {
                mask_lo = ~((@as(u32, 1) << @intCast(bit)) -% 1);
                mask_hi = 0xFFFFFFFF;
            } else {
                // v25.1 FIX (caught by test_pullbatch at 2048-slot scale):
                // the high-dword mask must be in hi's OWN 32-bit domain
                // (shift by bit&31, not bit). The old u64-domain mask
                // zero-extended hi into the LOW half and ANDed it against
                // the HIGH half -> livehi was ALWAYS zero -> every resume
                // with `from` inside [32,63] skipped the word's remaining
                // slots. A saturated type lost slots [32..63] of every
                // 64-slot word to: For loops, per-entity draws, the
                // integration pass, overlays, spatial scans, host walks —
                // on EVERY backend (AOT routes for_adv through this same
                // handler, so interpreter/AOT stayed bit-identical while
                // both skipped: deterministic, semantically halved). All
                // 600-frame corpus proofs stayed green because no sealed
                // cart exceeds ~32 live slots per type.
                mask_hi = ~((@as(u64, 1) << @intCast(bit & 31)) -% 1);
            }
        } else {
            mask_lo = 0xFFFFFFFF;
            mask_hi = 0xFFFFFFFF;
        }
        const livelo = lo & mask_lo;
        if (livelo != 0) {
            return w * 64 + @ctz(livelo);
        }
        const livehi: u32 = @truncate((@as(u64, hi) & mask_hi));
        if (livehi != 0) {
            return w * 64 + 32 + @ctz(livehi);
        }
    }
    return 0xFFFFFFFF;
}

// ---------------- bit-packed field access ----------------
// Read/extract a field of `bits` at `off_bits` bit offset from a row base.
// Uses an unaligned 8-byte window + shift + mask. Sign-extends for vt=1 with
// top bit set (compiler marks signed via bits high-bit convention: sN fields
// get bits | 0x80 in the tf registry — see loader).
// v23: pub — the pointer-overlay flush (overlay.zig) extracts through the
// SAME primitive the VM uses, so lane values are identical by construction.

pub inline fn extractBits(base: u32, off_bits: u32, bits: u8) u64 {
    if (bits >= 64) return c.loadWide(.{ .bits = .{ .base = base, .off = off_bits } });
    const byte = base + (off_bits >> 3);
    const window = std.mem.readInt(u64, c.mem[byte..][0..8], .little);
    const sh: u6 = @intCast(off_bits & 7);
    const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
    return (window >> sh) & mask;
}

inline fn depositBits(base: u32, off_bits: u32, bits: u8, val: u64) void {
    if (bits >= 64) { c.storeWide(.{ .bits = .{ .base = base, .off = off_bits } }, val); return; }
    const byte = base + (off_bits >> 3);
    var window = std.mem.readInt(u64, c.mem[byte..][0..8], .little);
    const sh: u6 = @intCast(off_bits & 7);
    const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
    window &= ~(mask << sh);
    window |= (val & mask) << sh;
    std.mem.writeInt(u64, c.mem[byte..][0..8], window, .little);
    // v25: this is the HOTTEST raw store path in the engine (every bit-packed
    // entity field write lands here, bypassing the wr helpers) — mark the 8B
    // window's page(s) so the incremental chain hash cannot go stale.
    c.markRange(byte, 8);
}

pub fn fieldLoad(tf: u32, handle: u32) i32 {
    if (tf >= c.n_tfs) return 0; // v14: VM masks tf to u16 — soft-land reads
    const t: u32 = c.tfEnt(tf);
    const idx: u32 = handle & 0xFFFFF;
    const gen: u32 = (handle >> 20) & 0xFFF;
    if (idx >= c.MAX_ENT) return 0;
    // generation check: stale reference reads as 0 (never crashes)
    if (genOf(t, idx) != gen) return 0;
    if (!isAlive(t, idx)) return 0;

    const bits = c.tfBits(tf) & 0x7F;
    const signed = (c.tfBits(tf) & 0x80) != 0;
    const off: u32 = c.tfOff(tf);
    const base = if (c.tfCold(tf) != 0)
        coldBase(t) + idx * c.coldBytes(t)
    else
        denseBase(t) + idx * c.rowBytes(t);

    const raw = extractBits(base, off, bits);
    if (signed) {
        // sign-extend from `bits`
        const sh: u6 = @intCast(64 - bits);
        return @as(i32, @truncate((@as(i64, @bitCast(raw)) << sh) >> sh));
    }
    return @bitCast(@as(u32, @truncate(raw)));
}

// ---------------- v26: resolved field descriptors (the per-call registry tax) ----------------
// fieldLoad/fieldStore re-derive ~10 registry/schema reads (tfEnt, tfBits,
// tfOff, tfCold, genOf word, alive bitmap, rowBytes/coldBytes, base) on
// EVERY call. The hot passes (spatial scan, auto-integration) call them with
// the SAME tf values millions of times per frame at 32K entities — measured
// 63-74ns per field read, of which the actual bit extraction is ~5ns.
// resolveTf hoists every invariant ONCE per pass; fastLoad/fastStore then do
// exactly the extractBits/depositBits work fieldLoad/fieldStore would have
// done, with byte-identical results for live handles.
//
// CALLER CONTRACT (the one safety difference): fieldLoad soft-lands stale
// generation / dead handles to 0; fastLoad does NOT re-check (the callers
// built the handle from a live observation — nextLive or an explicit
// isAlive — in the same pass, so fieldLoad's re-checks are tautologies
// there). fastLoad/fastStore stay engine-internal for exactly this reason:
// they are never exported through the C ABI or pointed at host handles.

pub const FieldDesc = struct {
    ok: bool, // false = tf out of registry: reads 0, writes drop (same soft-land)
    bits: u8,
    signed: bool,
    off: u32, // bit offset in the row
    row0: u32, // address of row 0 (dense or cold)
    stride: u32, // bytes per row
};

pub fn resolveTf(tf: u32) FieldDesc {
    if (tf >= c.n_tfs) return .{ .ok = false, .bits = 1, .signed = false, .off = 0, .row0 = 0, .stride = 0 };
    const t: u32 = c.tfEnt(tf);
    const bits = c.tfBits(tf) & 0x7F;
    const cold = c.tfCold(tf) != 0;
    return .{
        .ok = true,
        .bits = bits,
        .signed = (c.tfBits(tf) & 0x80) != 0,
        .off = c.tfOff(tf),
        .row0 = if (cold) coldBase(t) else denseBase(t),
        .stride = if (cold) c.coldBytes(t) else c.rowBytes(t),
    };
}

/// fieldLoad minus the registry walk (see the contract above). The idx bound
/// check stays: a runaway slot index must never escape the type's row area.
pub inline fn fastLoad(d: FieldDesc, handle: u32) i32 {
    if (!d.ok) return 0;
    const idx: u32 = handle & 0xFFFFF;
    if (idx >= c.MAX_ENT) return 0;
    const raw = extractBits(d.row0 + idx * d.stride, d.off, d.bits);
    if (d.signed) {
        const sh: u6 = @intCast(64 - @as(u32, d.bits));
        return @as(i32, @truncate((@as(i64, @bitCast(raw)) << sh) >> sh));
    }
    return @bitCast(@as(u32, @truncate(raw)));
}

/// fieldStore minus the registry walk (same contract). Writes route through
/// depositBits — the Merkle dirty marking is identical to fieldStore's.
pub inline fn fastStore(d: FieldDesc, handle: u32, val: i32) void {
    if (!d.ok) return;
    const idx: u32 = handle & 0xFFFFF;
    if (idx >= c.MAX_ENT) return;
    depositBits(d.row0 + idx * d.stride, d.off, d.bits, @as(u64, @bitCast(@as(i64, val))) & 0xFFFFFFFF);
}

// ---------------- v30: adjacent 32-bit field PAIR loads ----------------
// The spatial scan reads (x, y) for every build step, every A-walk, and
// every candidate re-read — 6 fastLoads/frame-worth of window+shift+mask
// machinery for what is usually TWO ADJACENT 32-BIT ROW FIELDS. When the
// descriptors prove adjacency (same row geometry, x byte-aligned, y at
// x's bit-offset + 32, both 32-bit), ONE u64 window read yields both:
// little-endian low word = x, high word = y. BIT-EXACT BY CONSTRUCTION —
// extractBits(base, off, 32) with off%8==0 reads the low 32 bits of the
// same u64 window this loads once; fastLoad's bits==32 sign handling is
// (raw << 32) >> 32 truncated, which IS @bitCast(@truncate(raw)) — the
// identical expression on the identical word. The probe measured the
// per-candidate body at ~19.3ns; this halves its load share.

/// Do dx,dy describe provably adjacent 32-bit fields of one row?
/// (ok, 32 bits each, same signedness, same row0+stride, dx byte-aligned,
/// dy exactly 32 bits above dx.)
pub fn pairOk(dx: FieldDesc, dy: FieldDesc) bool {
    return dx.ok and dy.ok and
        dx.bits == 32 and dy.bits == 32 and
        dx.signed == dy.signed and
        dx.off % 8 == 0 and
        dy.off == dx.off + 32 and
        dx.row0 == dy.row0 and
        dx.stride == dy.stride;
}

pub const Pair = struct { x: i32, y: i32 };

/// Load two adjacent 32-bit fields in one window read. Caller MUST have
/// proven pairOk (per-scan, not per-call). Same guards as fastLoad x2:
/// out-of-range idx reads (0, 0) — exactly what two fastLoads return.
pub inline fn fastLoadPair(dx: FieldDesc, dy: FieldDesc, handle: u32) Pair {
    if (!dx.ok) return .{ .x = 0, .y = 0 };
    const idx: u32 = handle & 0xFFFFF;
    if (idx >= c.MAX_ENT) return .{ .x = 0, .y = 0 };
    // one unaligned u64 window: bits=64 masks nothing; dx byte-aligned so
    // the shift is 0. dy's 32-bit window at +4 bytes is this window's high
    // half (little-endian) — same memory, same bytes.
    _ = dy;
    const raw = extractBits(dx.row0 + idx * dx.stride, dx.off, 64);
    const lo: i32 = @bitCast(@as(u32, @truncate(raw)));
    const hi: i32 = @bitCast(@as(u32, @truncate(raw >> 32)));
    // For bits==32 the signed path in fastLoad computes (w << 32) >> 32
    // then truncates to i32 — bit-identical to @bitCast(@truncate(w)).
    // The unsigned path is @bitCast(@truncate(w)). Both coincide here.
    return .{ .x = lo, .y = hi };
}

pub fn fieldStore(tf: u32, handle: u32, val: i32) void {
    if (tf >= c.n_tfs) return; // v14: VM masks tf to u16 — soft-land writes
    const t: u32 = c.tfEnt(tf);
    const idx: u32 = handle & 0xFFFFF;
    const gen: u32 = (handle >> 20) & 0xFFF;
    if (idx >= c.MAX_ENT) return;
    if (genOf(t, idx) != gen) return;
    if (!isAlive(t, idx)) return;

    const bits = c.tfBits(tf) & 0x7F;
    const off: u32 = c.tfOff(tf);
    const base = if (c.tfCold(tf) != 0)
        coldBase(t) + idx * c.coldBytes(t)
    else
        denseBase(t) + idx * c.rowBytes(t);
    depositBits(base, off, bits, @as(u64, @bitCast(@as(i64, val))) & 0xFFFFFFFF);
}

// ---------------- v23.1: 64-bit field access (f64) ----------------
// The bit-extraction machinery was already u64-wide; these variants simply
// refuse to truncate. The VM's LD/ST arms consult the schema bit width and
// route 64-bit fields here, pushing/popping TWO stack cells (low first —
// the same convention as the F64Lit two-cell push).

pub fn globalLoad64(tf: u32) u64 {
    if (tf >= c.n_tfs) return 0;
    return extractBits(@import("layout.zig").addr(.globals), c.tfOff(tf), 64);
}

pub fn globalStore64(tf: u32, val: u64) void {
    if (tf >= c.n_tfs) return;
    depositBits(@import("layout.zig").addr(.globals), c.tfOff(tf), 64, val);
}

pub fn fieldLoad64(tf: u32, handle: u32) u64 {
    if (tf >= c.n_tfs) return 0;
    const t: u32 = c.tfEnt(tf);
    const idx: u32 = handle & 0xFFFFF;
    const gen: u32 = (handle >> 20) & 0xFFF;
    if (idx >= c.MAX_ENT) return 0;
    if (genOf(t, idx) != gen) return 0;
    if (!isAlive(t, idx)) return 0;
    const off: u32 = c.tfOff(tf);
    const base = if (c.tfCold(tf) != 0)
        coldBase(t) + idx * c.coldBytes(t)
    else
        denseBase(t) + idx * c.rowBytes(t);
    return extractBits(base, off, 64);
}

pub fn fieldStore64(tf: u32, handle: u32, val: u64) void {
    if (tf >= c.n_tfs) return;
    const t: u32 = c.tfEnt(tf);
    const idx: u32 = handle & 0xFFFFF;
    const gen: u32 = (handle >> 20) & 0xFFF;
    if (idx >= c.MAX_ENT) return;
    if (genOf(t, idx) != gen) return;
    if (!isAlive(t, idx)) return;
    const off: u32 = c.tfOff(tf);
    const base = if (c.tfCold(tf) != 0)
        coldBase(t) + idx * c.coldBytes(t)
    else
        denseBase(t) + idx * c.rowBytes(t);
    depositBits(base, off, 64, val);
}

// ---------------- v23.7: 128-bit field access (vec4fixed) ----------------
// A vec4fixed field is FOUR 32-bit bit-planes at off + 0/32/64/96 (the tf
// record's width byte carries ONE plane; vt tag 7 marks the quad). Lane
// order matches every vec4 value on the stack: x, y, z, w — x lowest.
// extract/deposit are u64-windowed, so each lane is an independent 32-bit
// plane write; the tfVt dispatch (vm.zig) routes whole-vector LD/ST here.
// Soft-land contract identical to the 64-bit variants: stale handles and
// out-of-registry tfs read as zero / store as no-op.

pub fn fieldLoad128(tf: u32, handle: u32, lanes: *[4]i32) void {
    lanes[0] = 0; lanes[1] = 0; lanes[2] = 0; lanes[3] = 0;
    if (tf >= c.n_tfs) return;
    const t: u32 = c.tfEnt(tf);
    const idx: u32 = handle & 0xFFFFF;
    const gen: u32 = (handle >> 20) & 0xFFF;
    if (idx >= c.MAX_ENT) return;
    if (genOf(t, idx) != gen) return;
    if (!isAlive(t, idx)) return;
    const off: u32 = c.tfOff(tf);
    const base = if (c.tfCold(tf) != 0)
        coldBase(t) + idx * c.coldBytes(t)
    else
        denseBase(t) + idx * c.rowBytes(t);
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        lanes[k] = @bitCast(@as(u32, @truncate(extractBits(base, off + k * 32, 32))));
    }
}

pub fn fieldStore128(tf: u32, handle: u32, lanes: *const [4]i32) void {
    if (tf >= c.n_tfs) return;
    const t: u32 = c.tfEnt(tf);
    const idx: u32 = handle & 0xFFFFF;
    const gen: u32 = (handle >> 20) & 0xFFF;
    if (idx >= c.MAX_ENT) return;
    if (genOf(t, idx) != gen) return;
    if (!isAlive(t, idx)) return;
    const off: u32 = c.tfOff(tf);
    const base = if (c.tfCold(tf) != 0)
        coldBase(t) + idx * c.coldBytes(t)
    else
        denseBase(t) + idx * c.rowBytes(t);
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        depositBits(base, off + k * 32, 32, @as(u64, @as(u32, @bitCast(lanes[k]))));
    }
}

pub fn globalLoad128(tf: u32, lanes: *[4]i32) void {
    lanes[0] = 0; lanes[1] = 0; lanes[2] = 0; lanes[3] = 0;
    if (tf >= c.n_tfs) return;
    const off: u32 = c.tfOff(tf);
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        lanes[k] = @bitCast(@as(u32, @truncate(extractBits(@import("layout.zig").addr(.globals), off + k * 32, 32))));
    }
}

pub fn globalStore128(tf: u32, lanes: *const [4]i32) void {
    if (tf >= c.n_tfs) return;
    const off: u32 = c.tfOff(tf);
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        depositBits(@import("layout.zig").addr(.globals), off + k * 32, 32, @as(u64, @as(u32, @bitCast(lanes[k]))));
    }
}

pub fn fieldDefault(tf: u32) i32 {
    return @bitCast(c.rd32(c.TF_BASE + tf * c.TF_SIZE + 8));
}

/// Initialize ALL fields of a freshly spawned entity to schema defaults.
pub fn applyDefaults(t: u32, handle: u32) void {
    var tf: u32 = 0;
    while (tf < c.n_tfs) : (tf += 1) {
        if (c.tfEnt(tf) == t) {
            const d = fieldDefault(tf);
            fieldStore(tf, handle, d);
        }
    }
}

pub fn globalLoad(tf: u32) i32 {
    if (tf >= c.n_tfs) return 0; // v14: soft-land out-of-registry reads
    const bits = c.tfBits(tf) & 0x7F;
    const signed = (c.tfBits(tf) & 0x80) != 0;
    const raw = extractBits(@import("layout.zig").addr(.globals), c.tfOff(tf), bits);
    if (signed) {
        const sh: u6 = @intCast(64 - bits);
        return @as(i32, @truncate((@as(i64, @bitCast(raw)) << sh) >> sh));
    }
    return @bitCast(@as(u32, @truncate(raw)));
}

pub fn globalStore(tf: u32, val: i32) void {
    if (tf >= c.n_tfs) return; // v14: soft-land out-of-registry writes
    const bits = c.tfBits(tf) & 0x7F;
    depositBits(@import("layout.zig").addr(.globals), c.tfOff(tf), bits, @as(u64, @bitCast(@as(i64, val))) & 0xFFFFFFFF);
}

pub fn globalsReset() void {
    const g0 = @import("layout.zig").addr(.globals);
    @memset(c.mem[g0 .. g0 + @import("layout.zig").len(.globals)], 0);
    var tf: u32 = 0;
    while (tf < c.n_tfs) : (tf += 1) {
        if (c.tfEnt(tf) == 0xFF) {
            globalStore(tf, fieldDefault(tf));
        }
    }
}
