//! hostopt.zig — v17.2 HOST SERVICES: the "make the host fast" layer.
//!
//! Everything here lives OUTSIDE the hashed 2MB flat memory, so it can
//! never fork a timeline: these are read-side accelerators for the engine
//! that embeds LILA (Unity / Unreal / custom C). The simulation core
//! (core.zig / vm.zig / engine.zig) is NOT modified — old games' hash
//! chains are bit-identical by construction.
//!
//!   1. BATCHED RENDER FEED  — the game's vert stream, grouped by token
//!      into first-appearance-ordered batches. One instanced draw per
//!      sprite instead of per-vert work; painter's order preserved both
//!      across batches (first-appearance) and within (stable sort).
//!   2. DELTA SNAPSHOTS      — LSA1 minus the unchanged bytes: regions of
//!      differing words vs a base snapshot. Rollback rings stop costing
//!      9 x 2MB; the wire format for netcode falls out for free.
//!   3. HISTORY RING         — opt-in built-in recorder: every frame is
//!      delta-captured into a 512-slot ring with a keyframe every 64
//!      frames. lila_history_seek() is instant rewind for any host
//!      (the Braid/GGPO primitive, engine-side, three calls to wire).
//!   4. SPRITE MANIFEST      — the sprite table the loader already placed
//!      in flat memory, exposed for Path-B hosts so they can build
//!      procedural placeholder meshes/textures at boot, per game, with
//!      zero game-specific host code.

const std = @import("std");
const c = @import("core.zig");
const tt = @import("timetravel.zig");

// ============================================================
// 1. BATCHED RENDER FEED
// ============================================================

/// One instancing batch: verts [first, first+count) of the sorted stream
/// all carry this token (sprite/text/... domain index). Batches are
/// ordered by FIRST APPEARANCE in the game's draw order — rendering
/// batches in order and verts within a batch in order reproduces the
/// painter's-algorithm result exactly (matters for additive blending).
pub const CBatch = extern struct {
    token: u16,
    pad: u16 = 0,
    first: u32,
    count: u32,
};

pub const MAX_BATCHES: u32 = 4096;

var sorted_verts: [c.MAX_VERTS * 14]u8 = undefined;
var batches: [MAX_BATCHES]CBatch = undefined;
var n_batches: u32 = 0;
var cached_frame: u32 = 0xFFFFFFFF;

// v67 COMPACT TOKEN MAP — the counting sort used to histogram the whole
// 16-bit token space: two [65536]u32 arrays = 512KB of statics plus a
// 256KB memset on EVERY rebuild (every frame a C host renders). Tokens
// actually present are bounded by MAX_BATCHES, so the histogram is an
// open-addressed map keyed by token, sized 2x that bound:
//
//   tm_key   [8192]u16 — the token a slot serves
//   tm_batch [8192]u16 — the batch index that token got (first-appearance)
//   tm_used  [8192]u8  — slot occupancy
//   tm_cursor[MAX_BATCHES]u32 — per-batch write cursor into sorted_verts
//
// ~56KB total (−456KB) and O(verts + distinct) work with NO bulk memset:
// the map is cleared by walking the inserted slots at the end of the
// rebuild (<= n_batches byte clears). Same outputs: batches still appear
// in first-appearance order, counts/prefixes are the same numbers, the
// stable scatter lands the same verts at the same offsets — the hash
// equality is pinned by bench_mosaic's hbatch oracle.
const TM_CAP: u32 = MAX_BATCHES * 2; // power of two, load <= 0.5
const TM_MASK: u32 = TM_CAP - 1;
var tm_key: [TM_CAP]u16 = undefined;
var tm_batch: [TM_CAP]u16 = undefined;
var tm_used: [TM_CAP]u8 = undefined;
var tm_cursor: [MAX_BATCHES]u32 = undefined;
/// statics start undefined — the first rebuild zeroes the occupancy map
/// once (8KB, once per process; keys in unused slots may stay garbage:
/// every probe checks tm_used BEFORE comparing keys, so garbage keys
/// can never hijack a lookup or a clear).
var tm_seeded: bool = false;

inline fn tmSlot(tok: u32) u32 {
    return ((tok *% 0x9E3779B1) >> 17) & TM_MASK;
}

/// Find or insert `tok`; returns its batch index (a fresh batch is opened
/// in first-appearance order exactly like the old histogram pass).
inline fn tmFindOrInsert(tok: u32, counts_budget: *bool) u16 {
    var s = tmSlot(tok);
    while (tm_used[s] != 0) {
        if (tm_key[s] == tok) return tm_batch[s];
        s = (s + 1) & TM_MASK;
    }
    if (n_batches >= MAX_BATCHES) {
        counts_budget.* = false; // pathological token soup: same fallback
        return 0xFFFF;
    }
    tm_used[s] = 1;
    tm_key[s] = @truncate(tok);
    tm_batch[s] = @intCast(n_batches);
    batches[n_batches] = .{ .token = @truncate(tok), .first = 0, .count = 0 };
    n_batches += 1;
    return tm_batch[s];
}

/// Rebuild the batch table if the frame advanced. O(verts + distinct)
/// counting sort over the stream; the stream itself is never touched
/// (read-only).
const out_arena = @import("out_arena.zig");

fn rebuildBatches() void {
    const n = out_arena.readU32(.stream, 0);
    n_batches = 0;
    if (n == 0 or n > c.MAX_VERTS) return;
    if (!tm_seeded) {
        @memset(&tm_used, 0);
        tm_seeded = true;
    }

    // pass 1: count tokens in first-appearance order
    var i: u32 = 0;
    var budget_ok = true;
    while (i < n) : (i += 1) {
        const tok: u32 = out_arena.readU16(.stream, 4 + @as(usize, i) * 14 + 12);
        const bi = tmFindOrInsert(tok, &budget_ok);
        if (bi != 0xFFFF) batches[bi].count += 1;
        if (!budget_ok) break;
    }
    if (!budget_ok) {
        tmClear();
        return; // host falls back to the raw stream
    }

    // prefix: batch.first = running total in first-appearance order;
    // the cursor starts at the same offset (one array serves both)
    var run: u32 = 0;
    var b: u32 = 0;
    while (b < n_batches) : (b += 1) {
        batches[b].first = run;
        tm_cursor[b] = run;
        run += batches[b].count;
    }

    // pass 2: stable scatter (verts of one token keep draw order)
    i = 0;
    while (i < n) : (i += 1) {
        const s = 4 + @as(usize, i) * 14;
        const tok: u32 = out_arena.readU16(.stream, s + 12);
        const bi = tmLookup(tok);
        const dst = @as(usize, tm_cursor[bi]) * 14;
        out_arena.get(.stream, s, sorted_verts[dst .. dst + 14]) catch {};
        tm_cursor[bi] += 1;
    }
    tmClear();
}

/// Map lookup for an ALREADY-SEEN token (scatter pass). Same probe
/// discipline as insertion — skip unused slots (their keys are stale
/// garbage), match on key among the used ones. The token was inserted
/// this rebuild, so the walk always lands.
inline fn tmLookup(tok: u32) u16 {
    var s = tmSlot(tok);
    while (tm_used[s] == 0 or tm_key[s] != tok) s = (s + 1) & TM_MASK;
    return tm_batch[s];
}

/// Release the map slots this rebuild inserted (<= n_batches clears —
/// no bulk memset, the old path paid 64K words per frame). Same probe
/// discipline: skip unused slots, clear the first used slot whose key
/// matches (only this rebuild's insertions carry that key).
inline fn tmClear() void {
    var b: u32 = 0;
    while (b < n_batches) : (b += 1) {
        const tok: u32 = batches[b].token;
        var s = tmSlot(tok);
        while (tm_used[s] == 0 or tm_key[s] != tok) s = (s + 1) & TM_MASK;
        tm_used[s] = 0;
    }
}

/// The batch table for THIS frame (rebuilt lazily, cached per frame).
/// Returns the batch array; *out_count == 0 means "no batches — use the
/// raw stream" (empty frame, or > MAX_BATCHES distinct tokens).
pub fn streamBatches(out_count: *i32) [*]const CBatch {
    const f = c.rd32(c.ADDR_FRAME);
    if (f != cached_frame) {
        rebuildBatches();
        cached_frame = f;
    }
    out_count.* = @intCast(n_batches);
    return &batches;
}

/// The token-grouped verts (14B each, same layout as the raw stream).
/// Valid only when the batch count > 0; only the first
/// sum(batch.count) * 14 bytes are meaningful.
pub fn streamSortedPtr() [*]const u8 {
    return &sorted_verts;
}

// ============================================================
// 2. DELTA SNAPSHOTS  ("LDL1")
// ============================================================

pub const DELTA_MAGIC: u32 = 0x314C444C; // "LDL1"
pub const DELTA_VERSION: u32 = 1;
/// header: magic u32 | version u32 | frame u32 | nregions u32 |
///         spawn_denied u32 | stream_drop u32 | sram_dirty u32 | pad u32
/// regions: (start_word u32, count u32, count x u32) — absolute word
/// indices into the 2MB image, so a delta pairs with ANY full LSA1 base
/// the host saved (the host must keep the pairing, documented).
pub const DELTA_HEADER: u32 = 32;

/// Worst-case delta size (everything changed): header + one region
/// covering all words.
pub fn deltaMax() usize {
    return DELTA_HEADER + 8 + @as(usize, c.MEM_SIZE);
}

inline fn rdU32(p: [*]const u8) u32 {
    return @as(*align(1) const u32, @ptrCast(p)).*;
}
inline fn wrU32(p: [*]u8, v: u32) void {
    @as(*align(1) u32, @ptrCast(p)).* = v;
}

/// Compare the live engine against a full LSA1 base image; encode the
/// differing regions (plus the host scalars, which live outside mem but
/// inside the LSA1 header) as an LDL1 delta. Returns bytes written,
/// or 0 if dst is too small / base is malformed.
///
/// v26.1: was two full u32 passes over the image (count regions, then
/// write) — at the 8MB profile that is 2 x 2M word compares against both
/// images, pure memory bandwidth, measured 2.38ms (3x a full LSA1 save).
/// Every real caller sizes dst with lila_delta_max() (the ABI documents
/// exactly that), so the fast path is ONE pass: regions are emitted
/// directly and nreg is back-patched, with the upfront worst-case check
/// that makes overflow impossible. The region scan walks u64 units and
/// descends to u32 only inside differing u64s — the emitted format is
/// byte-identical to the old two-pass (regions are u32-word-indexed
/// greedy maximal runs, exactly as before; proven by differential test).
/// A tight dst smaller than delta_max() takes the legacy conservative
/// two-pass (kept for API honesty, exercised by the suite).
pub fn deltaSave(base: [*]const u8, base_len: usize, dst: [*]u8, dst_len: usize) usize {
    if (base_len < 44 + @as(usize, c.MEM_SIZE)) return 0;
    if (rdU32(base[0..4].ptr) != tt.SNAP_MAGIC) return 0;

    // v26.2: the tracked path — only pages snap-marked since THIS base was
    // captured carry differences. The frame gate is the whole safety story:
    // the base's LSA1 header must name the frame the tracking epoch was
    // armed at; any other pairing (older checkpoint base, interleaved ring
    // saves, post-restore state, tracking disabled) takes the exact
    // full-scan paths below. A SUPERSET of marked pages is always safe
    // (equal words emit nothing); a missing mark is the one forbidden
    // outcome, and markRange's write-surface completeness — the same
    // invariant the Merkle chain canaries enforce — precludes it.
    if (c.delta_tracking and c.delta_track_valid) {
        const base_frame = rdU32(base + 8);
        if (base_frame == c.delta_track_frame) {
            delta_tracked_hits += 1;
            return deltaSaveTracked(base, dst, dst_len);
        }
    }

    // fast path: dst guaranteed to hold the worst case
    if (dst_len >= deltaMax()) return deltaSaveFast(base, dst);

    // legacy conservative two-pass (tight buffers): count first
    const words = c.MEM_SIZE / 4;
    const cur: [*]align(1) const u32 = @ptrCast(&c.mem);
    const ref: [*]align(1) const u32 = @ptrCast(base + 44);
    var nreg: u32 = 0;
    var need: usize = DELTA_HEADER;
    {
        var i: u32 = 0;
        while (i < words) {
            if (cur[i] != ref[i]) {
                var j = i;
                while (j < words and cur[j] != ref[j]) j += 1;
                nreg += 1;
                need += 8 + @as(usize, j - i) * 4;
                i = j;
            } else i += 1;
        }
    }
    if (dst_len < need) return 0;

    wrU32(dst + 0, DELTA_MAGIC);
    wrU32(dst + 4, DELTA_VERSION);
    wrU32(dst + 8, c.rd32(c.ADDR_FRAME));
    wrU32(dst + 12, nreg);
    wrU32(dst + 16, c.spawn_denied_total);
    wrU32(dst + 20, c.stream_drop_total);
    wrU32(dst + 24, c.sram_dirty);
    wrU32(dst + 28, 0);

    var w: usize = DELTA_HEADER;
    {
        var i: u32 = 0;
        while (i < words) {
            if (cur[i] != ref[i]) {
                var j = i;
                while (j < words and cur[j] != ref[j]) j += 1;
                wrU32(dst + w, i);
                wrU32(dst + w + 4, j - i);
                w += 8;
                var k = i;
                while (k < j) : (k += 1) {
                    wrU32(dst + w, cur[k]);
                    w += 4;
                }
                i = j;
            } else i += 1;
        }
    }
    return w;
}

fn deltaSaveFast(base: [*]const u8, dst: [*]u8) usize {
    const words = c.MEM_SIZE / 4;
    const qwords = words / 2; // MEM_SIZE is a power-of-two MB — always even
    const cur64: [*]align(1) const u64 = @ptrCast(&c.mem);
    const ref64: [*]align(1) const u64 = @ptrCast(base + 44);
    const cur: [*]align(1) const u32 = @ptrCast(&c.mem);
    const ref: [*]align(1) const u32 = @ptrCast(base + 44);

    wrU32(dst + 0, DELTA_MAGIC);
    wrU32(dst + 4, DELTA_VERSION);
    wrU32(dst + 8, c.rd32(c.ADDR_FRAME));
    // nreg back-patched after the walk (worst case cannot overflow dst:
    // every u32 region costs 8B header + 4B/word <= delta_max)
    wrU32(dst + 12, 0);
    wrU32(dst + 16, c.spawn_denied_total);
    wrU32(dst + 20, c.stream_drop_total);
    wrU32(dst + 24, c.sram_dirty);
    wrU32(dst + 28, 0);

    var w: usize = DELTA_HEADER;
    var nreg: u32 = 0;
    var consumed: u32 = 0; // words below this were already emitted by a run
    var q: usize = 0;
    while (q < qwords) : (q += 1) {
        if (cur64[q] == ref64[q]) continue;
        // descend into the two u32s of this differing u64. A run emitted
        // from an earlier u64 may have stitched through this one — its
        // words are in `consumed` and must not be re-emitted (the old
        // emitter never produced overlapping regions; neither may this).
        const i: u32 = @intCast(q * 2);
        if (i + 2 <= consumed) continue; // fully covered by a prior run
        var k: u32 = if (i >= consumed) i else consumed;
        while (k < i + 2) : (k += 1) {
            if (cur[k] == ref[k]) continue;
            // greedy maximal run from k (stitching across u64 boundaries —
            // runs are word-exact, not u64-quantized)
            var j = k;
            while (j < words and cur[j] != ref[j]) j += 1;
            wrU32(dst + w, k);
            wrU32(dst + w + 4, j - k);
            w += 8;
            var m = k;
            while (m < j) : (m += 1) {
                wrU32(dst + w, cur[m]);
                w += 4;
            }
            nreg += 1;
            consumed = j;
            k = j;
        }
    }
    wrU32(dst + 12, nreg);
    return w;
}

/// v26.2 diagnostics: how many deltaSave calls took the tracked path
/// (the runner DIAG + the suite assert the gate actually engages).
pub var delta_tracked_hits: u64 = 0;

/// v26.2: the tracked emitter — the greedy maximal-run algorithm restricted
/// to snap-marked pages. Byte-identical to the reference emitter by
/// construction: all differing words live in marked pages (markRange
/// completeness), the walk visits marked pages in ascending order with
/// the same consumed-cursor stitching, and runs may cross page lines
/// freely (the pages they enter are marked by the same invariant).
/// Tight dst is honored with a count pass over the (few) marked pages —
/// the history ring's 64KB slots ride this path too, and its
/// slot-overflow degradation (return 0 -> promote slot to keyframe)
/// is preserved exactly.
fn deltaSaveTracked(base: [*]const u8, dst: [*]u8, dst_len: usize) usize {
    const words = c.MEM_SIZE / 4;
    const words_per_page = c.HASH_PAGE / 4; // 64
    const npages = c.HASH_PAGES;
    const cur: [*]align(1) const u32 = @ptrCast(&c.mem);
    const ref: [*]align(1) const u32 = @ptrCast(base + 44);

    // count pass: marked pages only (a few hundred typical; worst case all)
    var need: usize = DELTA_HEADER;
    {
        var consumed_c: u32 = 0;
        var p: u32 = 0;
        while (p < npages) : (p += 1) {
            if (c.snap_page_dirty[p] == 0) continue;
            const pg_w0: u32 = p * words_per_page;
            if (pg_w0 + words_per_page <= consumed_c) continue;
            var k: u32 = if (pg_w0 >= consumed_c) pg_w0 else consumed_c;
            while (k < pg_w0 + words_per_page) : (k += 1) {
                if (cur[k] == ref[k]) continue;
                var j = k;
                while (j < words and cur[j] != ref[j]) j += 1;
                need += 8 + @as(usize, j - k) * 4;
                consumed_c = j;
                k = j;
            }
        }
    }
    if (dst_len < need) return 0;

    wrU32(dst + 0, DELTA_MAGIC);
    wrU32(dst + 4, DELTA_VERSION);
    wrU32(dst + 8, c.rd32(c.ADDR_FRAME));
    wrU32(dst + 12, 0); // nreg back-patch
    wrU32(dst + 16, c.spawn_denied_total);
    wrU32(dst + 20, c.stream_drop_total);
    wrU32(dst + 24, c.sram_dirty);
    wrU32(dst + 28, 0);

    var w: usize = DELTA_HEADER;
    var nreg: u32 = 0;
    var consumed: u32 = 0; // words below this were already emitted
    var p: u32 = 0;
    while (p < npages) : (p += 1) {
        if (c.snap_page_dirty[p] == 0) continue;
        const pg_w0: u32 = p * words_per_page;
        if (pg_w0 + words_per_page <= consumed) continue; // covered by a prior run
        var k: u32 = if (pg_w0 >= consumed) pg_w0 else consumed;
        while (k < pg_w0 + words_per_page) : (k += 1) {
            if (cur[k] == ref[k]) continue;
            var j = k;
            // the run may stitch past the page line into later marked pages
            while (j < words and cur[j] != ref[j]) j += 1;
            wrU32(dst + w, k);
            wrU32(dst + w + 4, j - k);
            w += 8;
            var m = k;
            while (m < j) : (m += 1) {
                wrU32(dst + w, cur[m]);
                w += 4;
            }
            nreg += 1;
            consumed = j;
            k = j;
        }
    }
    wrU32(dst + 12, nreg);
    return w;
}

/// Reconstruct (base + delta) and restore the engine through the same
/// verified LSA1 path. Returns the frame number, or -1 on any mismatch.
var delta_scratch: [44 + c.MEM_SIZE]u8 = undefined;

pub fn deltaLoad(base: [*]const u8, base_len: usize, delta: [*]const u8, delta_len: usize) i32 {
    if (base_len < 44 + @as(usize, c.MEM_SIZE)) return -1;
    if (delta_len < DELTA_HEADER) return -1;
    if (rdU32(base[0..4].ptr) != tt.SNAP_MAGIC) return -1;
    if (rdU32(delta[0..4].ptr) != DELTA_MAGIC) return -1;
    if (rdU32(delta[4..8].ptr) != DELTA_VERSION) return -1;

    const frame = rdU32(delta[8..12].ptr);
    const nreg = rdU32(delta[12..16].ptr);

    // scratch = base, then patch header fields the delta owns. The schema
    // sig is NOT touched: the base's sig flows through and G0.3 validates
    // it in deserializeInto — a base from a different cartridge now rejects
    // exactly like a full foreign save-state would (before, it loaded the
    // pairing-blind bytes silently).
    @memcpy(delta_scratch[0 .. 44 + c.MEM_SIZE], base[0 .. 44 + c.MEM_SIZE]);
    wrU32(delta_scratch[8..12].ptr, frame);
    wrU32(delta_scratch[24..28].ptr, rdU32(delta[16..20].ptr)); // spawn_denied
    wrU32(delta_scratch[28..32].ptr, rdU32(delta[20..24].ptr)); // stream_drop
    wrU32(delta_scratch[32..36].ptr, rdU32(delta[24..28].ptr)); // sram_dirty

    // apply regions (bounds-checked against the image)
    var w: usize = DELTA_HEADER;
    var r: u32 = 0;
    while (r < nreg) : (r += 1) {
        if (w + 8 > delta_len) return -1;
        const start = rdU32(delta + w);
        const count = rdU32(delta + w + 4);
        w += 8;
        if (@as(usize, start) + count > c.MEM_SIZE / 4) return -1;
        if (w + @as(usize, count) * 4 > delta_len) return -1;
        var k: u32 = 0;
        while (k < count) : (k += 1) {
            wrU32(delta_scratch[44 + (start + k) * 4 ..].ptr, rdU32(delta + w));
            w += 4;
        }
    }

    const f = tt.deserializeInto(delta_scratch[0 .. 44 + c.MEM_SIZE]) catch return -1;
    return @intCast(f);
}

// ============================================================
// 3. HISTORY RING — engine-side rewind recorder
// ============================================================

const HIST_SLOTS: u32 = 512;
const SLOT_BYTES: u32 = 64 * 1024; // worst measured game churn: ~50KB/63f
const KEY_EVERY: u32 = 64;
const N_KEYS: u32 = HIST_SLOTS / KEY_EVERY; // 8

const Slot = struct {
    kind: u8 = 0, // 0 empty, 1 keyframe, 2 delta
    key_group: u16 = 0, // for deltas: which key image it is against
    frame: u32 = 0, // stored post-frame counter
    bytes: u32 = 0, // payload size (deltas)
    data: [SLOT_BYTES]u8 = undefined,
};

var hist_slots: [HIST_SLOTS]Slot = undefined;
var hist_keys: [N_KEYS][44 + c.MEM_SIZE]u8 = undefined;
var hist_on: bool = false;
var hist_saved_tracking: bool = false; // v26.2: the host's flag, restored on stop
var hist_abs: u32 = 0; // absolute captures taken (slot = abs % SLOTS)
var hist_start_abs: u32 = 0; // oldest LIVE capture (key images behind it die)
var hist_last: i64 = -1; // frame of the previous capture (continuity check)
var hist_prev_input: u32 = 0; // input word as observed at the LAST capture —
// the canonical value for THIS capture: hash(F-1) was taken while the input
// word still held the PREVIOUS frame's mask (the host writes the next mask
// before calling lila_frame). The ring images must match that, or a
// post-seek hash check diverges by exactly one word at address 0x00.

/// Begin recording. `frames` is clamped to the ring size (512). The ring
/// fills as lila_frame() runs; audio stays on the host contract. Returns
/// the slots actually reserved, or -1 if frames == 0.
pub fn historyStart(frames: u32) i32 {
    if (frames == 0) return -1;
    hist_on = true;
    // v26.2: the ring's own pattern IS the canonical tracked pattern
    // (per-frame deltas against a recent key) — it takes over the tracking
    // epoch while recording, restoring the host's flag on stop. Correctness
    // is unaffected: every path is exact; tracking only picks which emitter
    // runs, and the frame gate refuses stale pairings.
    hist_saved_tracking = c.delta_tracking;
    c.delta_tracking = true;
    hist_abs = 0;
    hist_start_abs = 0;
    hist_last = -1;
    hist_prev_input = c.rd32(c.ADDR_INPUT);
    const reserved = @min(frames, HIST_SLOTS);
    var i: u32 = 0;
    while (i < reserved) : (i += 1) hist_slots[i].kind = 0;
    return @intCast(reserved);
}

pub fn historyStop() void {
    hist_on = false;
    c.delta_tracking = hist_saved_tracking;
    c.delta_track_valid = false; // the epoch belonged to the ring
}

/// Oldest buffered frame (-1 when empty).
pub fn historyBegin() i32 {
    if (hist_abs <= hist_start_abs) return -1;
    return @intCast(hist_slots[hist_start_abs % HIST_SLOTS].frame);
}

/// Number of buffered frames (post-frame images).
pub fn historyFrames() i32 {
    return @intCast(hist_abs - hist_start_abs);
}

/// Called at the START of lila_frame() (and lazily from historySeek):
/// captures the CURRENT state — the previous frame's settled post-audio-pull
/// image, the exact state the hash chain hashes. ~one 2MB diff per frame
/// (opt-in only).
pub fn historyTick() void {
    if (!hist_on) return;
    const f = c.rd32(c.ADDR_FRAME);

    // continuity: the legal advances from hist_last are +1 (a frame ran and
    // settled) or +0 (just restored / just lazily captured — already have it).
    // Anything else is an external snapshot_load (host rollback): the
    // buffered timeline is dead — restart the ring.
    if (hist_last >= 0) {
        const fl: u64 = @intCast(hist_last);
        if (fl == f) return; // nothing new since the last capture
        if (fl + 1 != f) {
            hist_abs = 0;
            hist_start_abs = 0;
            hist_last = -1;
        }
    }
    hist_last = f;

    const pos = hist_abs % HIST_SLOTS;
    const group = hist_abs / KEY_EVERY;
    const key_idx = group % N_KEYS;
    const slot = &hist_slots[pos];

    // Canonical input word: the state being captured (post-frame f-1) was
    // hashed while the input word held the PREVIOUS mask — but the host has
    // already written THIS frame's mask by now. Patch it for the capture,
    // restore immediately (the mutation is transient between frames and
    // invisible to both the host and the hash chain).
    const input_now = c.rd32(c.ADDR_INPUT);
    c.wr32(c.ADDR_INPUT, hist_prev_input);
    defer {
        c.wr32(c.ADDR_INPUT, input_now);
        hist_prev_input = input_now;
    }

    if (hist_abs % KEY_EVERY == 0) {
        // keyframe: full image into the key store; slot just marks it.
        // KEY-LIFETIME FIX: the ring spans up to ceil(SLOTS/KEY_EVERY)+1 = 9
        // groups when the oldest live slot is not group-aligned. Writing key
        // for group g invalidates every live capture in groups <= g-8 (same
        // key slot) — retire them instead of leaving dangling references.
        const g = hist_abs / KEY_EVERY;
        const img: [*]u8 = &hist_keys[key_idx];
        if (lilaSnapshotSaveRaw(img) != 0) return; // cannot happen; keep type honest
        if (g >= N_KEYS) {
            const first_valid = (g - N_KEYS + 1) * KEY_EVERY;
            if (hist_start_abs < first_valid) hist_start_abs = first_valid;
        }
        slot.* = .{ .kind = 1, .key_group = @intCast(key_idx), .frame = f, .bytes = 0 };
    } else {
        const base: [*]const u8 = &hist_keys[key_idx];
        const n = deltaSave(base, 44 + @as(usize, c.MEM_SIZE), &slot.data, SLOT_BYTES);
        if (n == 0) {
            // Slot overflow (>64KB churn in one frame — scene changes,
            // full-screen effects). SAFE degradation: this slot becomes a
            // NEW KEY for its group and the group's EARLIER slots retire
            // (they reference the key we are about to overwrite). Slots in
            // EARLIER groups keep their own (untouched) keys. Future
            // captures in this group diff against the new key. Worst cost:
            // up to 63 frames of rewind depth — never a corrupt restore.
            const img: [*]u8 = &hist_keys[key_idx];
            if (lilaSnapshotSaveRaw(img) != 0) return;
            const gstart = group * KEY_EVERY;
            if (hist_start_abs < gstart) hist_start_abs = gstart;
            slot.* = .{ .kind = 1, .key_group = @intCast(key_idx), .frame = f, .bytes = 0 };
        } else {
            slot.* = .{ .kind = 2, .key_group = @intCast(key_idx), .frame = f, .bytes = @intCast(n) };
        }
    }
    hist_abs += 1;
}

/// Rewind the engine to a buffered post-frame state. Returns the frame
/// (>= 0) or -1 (not buffered / corrupt). Recording resumes from there:
/// the buffered future is truncated (GGPO semantics).
pub fn historySeek(frame: u32) i32 {
    // lazy capture: the CURRENT state (post-pull of the last frame) is
    // exactly what the next lila_frame() would capture — do it now so the
    // newest frame is always rewindable. If the host externally rolled
    // back (counter jump), historyTick's continuity check resets instead.
    historyTick();

    var abs = hist_start_abs;
    while (abs < hist_abs) : (abs += 1) {
        const slot = &hist_slots[abs % HIST_SLOTS];
        if (slot.kind == 0 or slot.frame != frame) continue;

        var rc: i32 = -1;
        var key_frame: u32 = 0;
        if (slot.kind == 1) {
            const img: [*]const u8 = &hist_keys[slot.key_group];
            key_frame = rdU32(img + 8);
            rc = lilaSnapshotLoadRaw(img);
        } else {
            const base: [*]const u8 = &hist_keys[slot.key_group];
            key_frame = rdU32(base + 8);
            rc = deltaLoad(base, 44 + @as(usize, c.MEM_SIZE), &slot.data, slot.bytes);
        }
        if (rc < 0) return -1;

        // v26.2: the restore invalidated the tracking epoch (image jump).
        // RE-ARM it by diffing the restored state against the group key
        // once — one full compare per SEEK instead of one per resimmed
        // frame. Marks = exactly the pages where the restored image
        // differs from the key (byte equality = no misses, memcmp is the
        // ground truth, not a hash); the resim frames' deltas against the
        // key then ride the tracked path.
        reArmTrackingByDiff(&hist_keys[slot.key_group], key_frame);

        // truncate the future, continue recording from here; the restored
        // image's input word IS the canonical value for the next capture.
        hist_abs = abs + 1;
        hist_last = frame;
        hist_prev_input = c.rd32(c.ADDR_INPUT);
        return @intCast(slot.frame);
    }
    return -1;
}

/// v26.2: re-arm the delta-tracking epoch from a byte-diff against a base
/// image (the history-seek path). Marks every page where the live image
/// differs from the base, then names the epoch after the base's frame —
/// subsequent deltaSave calls against that base engage the tracked path.
fn reArmTrackingByDiff(base: [*]const u8, base_frame: u32) void {
    if (!c.delta_tracking) return; // ring sets it at historyStart
    tt.armDeltaTracking(base_frame); // clears the bitmap
    const npages = c.HASH_PAGES;
    const pbytes = c.HASH_PAGE;
    const ref: [*]const u8 = base + 44;
    var p: u32 = 0;
    while (p < npages) : (p += 1) {
        const a: usize = @as(usize, p) * pbytes;
        if (!std.mem.eql(u8, c.mem[a .. a + pbytes], ref[a .. a + pbytes])) {
            c.snap_page_dirty[p] = 1;
        }
    }
}

// internal: LSA1 save/load without going through the export layer's
// pointer types (identical bytes — this is the same 44B header + mem).
fn lilaSnapshotSaveRaw(dst: [*]u8) i32 {
    // v26.2: a raw save is still a capture — arm the tracking epoch so the
    // ring's own per-frame deltas against this key take the tracked path
    // (the recording-overhead lever: O(changed pages) per frame).
    tt.armDeltaTracking(c.rd32(c.ADDR_FRAME));
    const out = dst[0 .. 44 + c.MEM_SIZE];
    @memset(out[0..44], 0);
    std.mem.writeInt(u32, out[0..4], tt.SNAP_MAGIC, .little);
    std.mem.writeInt(u32, out[4..8], tt.SNAP_VERSION, .little);
    std.mem.writeInt(u32, out[8..12], c.rd32(c.ADDR_FRAME), .little);
    std.mem.writeInt(u32, out[12..16], c.MEM_SIZE, .little);
    std.mem.writeInt(u64, out[16..24], @import("engine.zig").computeSchemaSig(), .little);
    std.mem.writeInt(u32, out[24..28], c.spawn_denied_total, .little);
    std.mem.writeInt(u32, out[28..32], c.stream_drop_total, .little);
    std.mem.writeInt(u32, out[32..36], c.sram_dirty, .little);
    @memcpy(out[44..], c.mem[0..]);
    return 0;
}

fn lilaSnapshotLoadRaw(src: [*]const u8) i32 {
    const f = tt.deserializeInto(src[0 .. 44 + c.MEM_SIZE]) catch return -1;
    return @intCast(f);
}

// ============================================================
// 4. SPRITE MANIFEST (Path B asset discovery)
// ============================================================

/// Sprites the loader placed in flat memory (same 14B vert layout as the
/// render stream: i16 x, i16 y, u16 uv, u32 rgba, u16 token). A host
/// rasterizes these once at boot into textures, or builds meshes from
/// them — per game, zero game-specific host code.
pub fn spriteCount() i32 {
    return @intCast(c.n_sprites);
}

pub fn spriteVertCount(i: u32) i32 {
    if (i >= c.n_sprites) return -1;
    return @intCast(c.rd16(c.ADDR_SPRITES + i * c.SPRITE_STRIDE));
}

pub fn spriteVerts(i: u32) ?[*]const u8 {
    if (i >= c.n_sprites) return null;
    return c.mem[c.ADDR_SPRITES + i * c.SPRITE_STRIDE + 2 ..].ptr;
}

// ============================================================
// v67 differential test: the compact token map vs the RETIRED
// 65536-slot histogram, on the same stream — batches and the
// sorted scatter must be byte-identical in every case the host
// can observe (normal, single-token, empty, overflow fallback).
// ============================================================

const testing = std.testing;

/// The old algorithm, verbatim (histogram over the full u16 token space).
fn legacyRebuildBatches(
    n: u32,
    out_batches: []CBatch,
    out_n_batches: *u32,
    out_sorted: []u8,
    tok_counts: *[65536]u32,
    tok_cursor: *[65536]u32,
) void {
    out_n_batches.* = 0;
    if (n == 0 or n > c.MAX_VERTS) return;
    @memset(tok_counts, 0);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const tok = out_arena.readU16(.stream, 4 + @as(usize, i) * 14 + 12);
        tok_counts[tok] += 1;
        if (tok_counts[tok] == 1) {
            if (out_n_batches.* >= MAX_BATCHES) {
                @memset(tok_counts, 0);
                return;
            }
            out_batches[out_n_batches.*] = .{ .token = tok, .first = 0, .count = 0 };
            out_n_batches.* += 1;
        }
    }
    var run: u32 = 0;
    var b: u32 = 0;
    while (b < out_n_batches.*) : (b += 1) {
        const t = out_batches[b].token;
        out_batches[b].first = run;
        out_batches[b].count = tok_counts[t];
        tok_cursor[t] = run;
        run += tok_counts[t];
    }
    i = 0;
    while (i < n) : (i += 1) {
        const s = 4 + @as(usize, i) * 14;
        const tok = out_arena.readU16(.stream, s + 12);
        const dst = @as(usize, tok_cursor[tok]) * 14;
        out_arena.get(.stream, s, out_sorted[dst .. dst + 14]) catch {};
        tok_cursor[tok] += 1;
    }
}

fn expectLegacyEquivalence(n_verts: u32, token_of: *const fn (u32) u32) !void {
    out_arena.ensure(.stream, 4 + @as(usize, n_verts) * 14) catch unreachable;
    out_arena.writeU32(.stream, 0, n_verts) catch unreachable;
    defer out_arena.writeU32(.stream, 0, 0) catch unreachable;
    var i: u32 = 0;
    while (i < n_verts) : (i += 1) {
        const base = 4 + @as(usize, i) * 14;
        out_arena.writeU16(.stream, base, @truncate(i)) catch unreachable;
        out_arena.writeU16(.stream, base + 2, @truncate(i >> 3)) catch unreachable;
        out_arena.writeU16(.stream, base + 4, @truncate(i *% 7)) catch unreachable;
        out_arena.writeU16(.stream, base + 6, @truncate(i *% 11)) catch unreachable;
        out_arena.writeU32(.stream, base + 8, 0x01020304 ^ i) catch unreachable;
        out_arena.writeU16(.stream, base + 12, @truncate(token_of(i))) catch unreachable;
    }
    // legacy pass
    var legacy_counts: [65536]u32 = undefined;
    var legacy_cursor: [65536]u32 = undefined;
    var legacy_batches: [MAX_BATCHES]CBatch = undefined;
    var legacy_n: u32 = 0;
    var legacy_sorted: [c.MAX_VERTS * 14]u8 = undefined;
    legacyRebuildBatches(n_verts, &legacy_batches, &legacy_n, &legacy_sorted, &legacy_counts, &legacy_cursor);
    // new pass (fresh frame -> forced rebuild)
    cached_frame = 0xFFFFFFFF;
    var out_count: i32 = 0;
    _ = streamBatches(&out_count);

    try testing.expectEqual(legacy_n, @as(u32, @intCast(out_count)));
    try testing.expectEqualSlices(CBatch, legacy_batches[0..legacy_n], batches[0..legacy_n]);
    const total: usize = @as(usize, n_verts) * 14;
    try testing.expectEqualSlices(u8, legacy_sorted[0..total], sorted_verts[0..total]);
}

test "hostopt v67: compact map is byte-identical to the retired histogram" {
    // mixed tokens with duplicates, first-appearance ordering
    try expectLegacyEquivalence(997, struct {
        fn f(i: u32) u32 {
            return (i *% 31) % 17;
        }
    }.f);
    // single token
    try expectLegacyEquivalence(512, struct {
        fn f(i: u32) u32 {
            _ = i;
            return 5;
        }
    }.f);
    // every vert its own token (many batches, still under the cap)
    try expectLegacyEquivalence(1024, struct {
        fn f(i: u32) u32 {
            return i +% 0xF000;
        }
    }.f);
    // sparse high tokens (hash distribution + stale-slot discipline)
    try expectLegacyEquivalence(300, struct {
        fn f(i: u32) u32 {
            return 0xFF00 +% (i *% 7919) % 251;
        }
    }.f);
    // empty stream
    try expectLegacyEquivalence(0, struct {
        fn f(i: u32) u32 {
            _ = i;
            return 0;
        }
    }.f);
}
