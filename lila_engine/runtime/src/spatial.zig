//! LILA SPATIAL HASH — v24 collide broadphase (P24 scale gate).
//!
//! THE PROBLEM: the synthesized collide pair scan is a nested entity loop —
//! O(|A| x |B|) dist tests per scan per frame. Measured: 85 ms/frame at
//! 8,192 entities, 1,082 ms/frame at 32,768 (62.9M pair checks, ~17ns/pair).
//! Movement at the same population costs 3.6 ms — the pair scan is ~300x
//! the sim itself and THE wall between this engine and the 20K-entity
//! P24 gate.
//!
//! THE FIX — one deterministic host service (this module) that performs the
//! whole merged enter/exit edge scan for one collide group:
//!
//!   1. BUILD a uniform-grid hash over B's live entities (slot-ascending
//!      walk; per-cell chains stay slot-ascending by construction).
//!      v26.4: cell = radius EXACTLY (was: next power of two >= radius — a
//!      6px radius paid an 8px cell and a 24px window for an 18px need,
//!      4.45 candidates/A where 2.5 suffice). Coarsened by doubling while
//!      cols*rows > MAX_CELLS. Positions are read AT BUILD TIME (the
//!      "broadphase snapshot"); the grid itself is engine-owned scratch —
//!      never in c.mem, never hashed, never snapshotted.
//!   2. WALK A live (slot-ascending, exactly like the For loop it replaces,
//!      including entities spawned earlier in the same frame).
//!   3. QUERY the 3x3 neighborhood of a's cell. Because cell >= radius,
//!      every true pair is in the window; chain order gives the candidates.
//!   4. TEST each candidate with the EXACT c.distF (bit-identical to
//!      OP_DIST) after re-checking liveness (a partner killed by an
//!      earlier enter handler drops out of the count, same as the old
//!      bitmap iterator skipping it).
//!   5. FIRE the edges with the merged scan's exact contract:
//!        n           = number of touching (live) partners
//!        enter(a, b) = fires iff touch==0 && n>0, b = the LOWEST-SLOT
//!                      touching partner (the old loop's "first partner"
//!                      under its slot-ascending iteration)
//!        exit(a)     = fires iff touch!=0 && n==0
//!        a.touch     = n (saturating u16 semantics; n <= MAX_ENT < 65536)
//!      Handler calls go through vm.runValueCells — the same reentrant
//!      frame discipline the table baker and spot-verifier use.
//!
//! DETERMINISM: every step is a pure integer function of c.mem at scan
//! start (grid sizing depends only on radius + world dims; candidate order
//! is (row, col, chain=slot-asc); argmin is order-free). The interp, the
//! wasm build, and BOTH AOT backends call THIS SAME code (the C backend
//! lowers OP_SPATSCAN to a lila_spat_scan bridge call), so cross-backend
//! bit-identity holds by construction.
//!
//! SEMANTIC CONTRACT vs the old nested loop (documented divergences, all
//! in the "handler mutates the world mid-scan" class):
//!   - partner-type entities spawned by an enter handler are not seen by
//!     the SAME scan's candidate set (they were slot-allocation-dependent
//!     in the old loop anyway); later scans in the same frame see them.
//!   - an enter handler fires after ALL of a's candidates are tested (was:
//!     at the first touching partner mid-test). Partner choice and count
//!     are unchanged.
//!   - a's own candidates are selected from a's position at query time;
//!     each exact test re-reads live field values (fresh a/b rows), same
//!     as the old loop's per-pair re-reads.

const std = @import("std");
const c = @import("core.zig");
const ent = @import("entity.zig");
const vm = @import("vm.zig");

// ---------------- v30 probe instrumentation (comptime-gated) ----------------
// Arms ONLY when the ROOT file declares `pub const SPAT_STATS = true;`
// (runtime/src/probe_pair.zig — the pair@64K wall attribution probe). Every
// shipping build (runner, wasm, .so, all 28 suites) sees stats_on == false
// at comptime: the increment sites below compile out entirely, the counters
// sit unreferenced in .bss, zero frame-path cost. The probe needs per-unit
// VOLUMES (A-walks, candidates, touches, enter/exit events) and per-section
// TIMES (grid build / walk+handlers / handler-only) to attribute the
// pair@64K wall MEASURED, not guessed — the same probe-first discipline as
// probe_mut (v26.5.1). The nested handler timer's read overhead sits
// OUTSIDE each measured window (reset before, read after), so ns_handlers
// is honest; the probe's own wall clock just carries the ~2 rdtsc/call.
const root = @import("root");
const stats_on = if (@hasDecl(root, "SPAT_STATS")) root.SPAT_STATS == true else false;

/// v30 probe clock — the engine profiler's nowNs pattern verbatim (wasm
/// degrades to 0; native reads MONOTONIC via vDSO, ~20ns). ALWAYS-CALLED
/// inline hooks below keep shipping builds free of unused-local traps:
/// when stats_on the branch folds to nothing.
inline fn spNowNs() u64 {
    if (@import("builtin").cpu.arch.isWasm()) return 0;
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
inline fn spEnter() u64 {
    return if (stats_on) spNowNs() else 0;
}
inline fn spAccum(counter: *u64, t0: u64) void {
    if (stats_on) counter.* +%= spNowNs() -| t0;
}

pub const SpatStats = struct {
    scans: u64 = 0,       // runScan calls that passed the guards
    build_steps: u64 = 0, // B entities chained into the grid
    walks: u64 = 0,       // A entities walked
    candidates: u64 = 0,  // candidates popped from the window min-merge
    live_tests: u64 = 0,  // candidates passing the mid-scan liveness re-check
    touches: u64 = 0,     // candidates passing the exact d2 touch test
    touching_a: u64 = 0,  // A entities whose settled n > 0
    enters: u64 = 0,      // enter handler invocations
    exits: u64 = 0,       // exit handler invocations
    ns_build: u64 = 0,    // wall ns: sizing + resolve + grid build
    ns_walk: u64 = 0,     // wall ns: A-walk INCLUDING handler time
    ns_handlers: u64 = 0, // wall ns: handler bodies only (nested timer)
    // v31 merged-pass counters (the probe's verification of the two cuts)
    m_passes: u64 = 0,    // runScanMerged calls that passed the guards
    m_rows: u64 = 0,      // rows executed across merged passes (row-multiplicity)
    m_walks: u64 = 0,     // A-walks INSIDE merged passes (vs st_walks = solo)
    m_candidates: u64 = 0, // candidate pops inside merged passes
    m_drops: u64 = 0,     // window cells dropped by the tight r-box test
};

threadlocal var st_scans: u64 = 0;
threadlocal var st_build_steps: u64 = 0;
threadlocal var st_walks: u64 = 0;
threadlocal var st_candidates: u64 = 0;
threadlocal var st_live_tests: u64 = 0;
threadlocal var st_touches: u64 = 0;
threadlocal var st_touching_a: u64 = 0;
threadlocal var st_enters: u64 = 0;
threadlocal var st_exits: u64 = 0;
threadlocal var st_ns_build: u64 = 0;
threadlocal var st_ns_walk: u64 = 0;
threadlocal var st_ns_handlers: u64 = 0;
threadlocal var st_m_passes: u64 = 0;
threadlocal var st_m_rows: u64 = 0;
threadlocal var st_m_walks: u64 = 0;
threadlocal var st_m_candidates: u64 = 0;
threadlocal var st_m_drops: u64 = 0;

pub fn statsReset() void {
    if (!stats_on) return;
    st_scans = 0; st_build_steps = 0; st_walks = 0; st_candidates = 0;
    st_live_tests = 0; st_touches = 0; st_touching_a = 0;
    st_enters = 0; st_exits = 0;
    st_ns_build = 0; st_ns_walk = 0; st_ns_handlers = 0;
    st_m_passes = 0; st_m_rows = 0; st_m_walks = 0;
    st_m_candidates = 0; st_m_drops = 0;
}

pub fn statsSnapshot() SpatStats {
    if (!stats_on) return .{};
    return .{
        .scans = st_scans,
        .build_steps = st_build_steps,
        .walks = st_walks,
        .candidates = st_candidates,
        .live_tests = st_live_tests,
        .touches = st_touches,
        .touching_a = st_touching_a,
        .enters = st_enters,
        .exits = st_exits,
        .ns_build = st_ns_build,
        .ns_walk = st_ns_walk,
        .ns_handlers = st_ns_handlers,
        .m_passes = st_m_passes,
        .m_rows = st_m_rows,
        .m_walks = st_m_walks,
        .m_candidates = st_m_candidates,
        .m_drops = st_m_drops,
    };
}

/// threadlocal scratch — ENGINE-OWNED, like the VM stack: never in c.mem,
/// never part of the state hash, never snapshotted. Sized once per profile.
const MAX_CELLS: usize = 8192; // LEGACY runScan coarsen cap (v26.4 semantics)
/// v31.2: the merged pass's FINE-grid coarsen cap — and the heads/tails
/// CAPACITY. The merged pass runs cellpx = ceil(rpx/2) (the v31 probe
/// falsified the tight window at cellpx == r: cell granularity limited it
/// to -9.5% candidates; half-size cells make the box filter bite), which
/// quadruples the cell count: the 512px/r6 yardstick needs 171x171 =
/// 29,241 <= 32768 — the fine geometry lands there with NO coarsen.
/// Anything larger (bigger worlds, tinier radii) doubles back up until it
/// fits, and the doubled cellpx keeps the +-2 window SOUND (the window
/// sufficiency invariant is cellpx >= ceil(rpx/2) — doubling only widens
/// the effective window, never loses a pair; proof at makeGeoFine). The
/// legacy path keeps the 8192 cap and its byte-frozen v26.4 geometry —
/// the mutation-net cart and the sealed goldens depend on it.
/// Scratch cost: heads+tails = 2 x 32768 x 4B = 256KB threadlocal BSS,
/// lazily paged (only [0..ncells] is ever touched); mnext/bcxy dwarf it.
const MAX_CELLS_FINE: usize = 32768;

const NO_IDX: u32 = 0xFFFFFFFF;
const NONE_FN: i32 = -1;

// v69 ZERO-INIT DOCTRINE: these planes used to carry static [-1] ** N
// initializers — 293 KB of literal sentinel bytes the wasm had to SHIP in
// its .data segment (59% of the whole module) and the native runner carried
// as file-backed .tdata. The fills were provably DEAD: every read of
// heads/tails happens after this scan's own `@memset(heads[0..ncells], -1)`
// (runScan + runScanMerged both clear the used prefix before building),
// every read of next[] indexes a slot this scan inserted (insert writes
// next[b] = -1; chains only reference in-grid slots), and every reachable
// mnext[slot][k] is written by the merged build before any pop reads it
// (see mnext's own proof comment). Zero-filled statics land in BSS: no
// shipped bytes on any target, pages materialize on first touch. Behavior
// is byte-identical by construction — the gates prove it.
threadlocal var heads: [MAX_CELLS_FINE]i32 = [_]i32{0} ** MAX_CELLS_FINE;
threadlocal var tails: [MAX_CELLS_FINE]i32 = [_]i32{0} ** MAX_CELLS_FINE;
threadlocal var next: [c.MAX_ENT]i32 = [_]i32{0} ** @as(usize, c.MAX_ENT);

/// The merged enter/exit edge scan for one collide group.
/// All operands are resolved indices (entity types, typed fields, fn ids);
/// NONE_FN = "no handler". Deterministic, reentrant-safe (handlers run via
/// runValueCells with the caller's frames live).
pub fn runScan(
    a_type: u32,
    b_type: u32,
    radius_raw: i32,
    touch_tf: u32,
    ax_tf: u32,
    ay_tf: u32,
    bx_tf: u32,
    by_tf: u32,
    enter_fn: i32,
    exit_fn: i32,
) void {
    if (a_type >= c.n_entities or b_type >= c.n_entities) return;
    if (radius_raw <= 0) return;

    if (stats_on) st_scans += 1;
    const t_scan = spEnter();

    // ---- grid sizing: v26.4 cell = radius EXACTLY, coarsened to fit ----
    // (cell >= radius is the window-sufficiency invariant: a true pair at
    // distance < r has |dx_px| < r <= cellpx, so the partner's cell is
    // within +-1 of A's on each axis and the 3x3 window always contains
    // it. Exact cell = minimal window = fewest false candidates per A:
    // measured 4.45 cands/A at the pow2 cell -> ~2.5 at exact for the
    // 6px/512px/2048-B yardstick — the merge and the per-candidate body
    // scale with it.)
    // v30: the geometry rides Geo — a per-scan MAGIC-RECIPROCAL divider
    // replacing the ~245K hardware-idiv @divFloor sites the pair@64K
    // probe attributed (2 per build step + 2 per A-walk per scan per
    // frame). Bit-exact for the scan domain (proof at Geo).
    const g = makeGeo(radius_raw);
    const cols = g.cols;
    const rows = g.rows;
    const ncells = cols * rows;

    // ---- v26: resolve the field descriptors + liveness bases ONCE per scan.
    // The old code paid ~10 registry/schema reads inside EVERY fieldLoad/
    // fieldStore call — measured 63-74ns per field read at 32K entities, of
    // which the actual bit extraction is ~5ns. Handlers CANNOT invalidate any
    // of this (the TF registry and per-type row geometry are fixed at load;
    // liveness/generation WORDS are still read per candidate below), so the
    // semantics are fieldLoad/fieldStore's, bit for bit.
    const ax_d = ent.resolveTf(ax_tf);
    const ay_d = ent.resolveTf(ay_tf);
    const bx_d = ent.resolveTf(bx_tf);
    const by_d = ent.resolveTf(by_tf);
    const touch_d = ent.resolveTf(touch_tf);
    // v30: one pairOk proof per scan; the walk/build/re-read loops then
    // halve their fastLoad count when the (x,y) fields are provably
    // adjacent 32-bit row fields (bit-exact by construction — entity.zig).
    const a_pair = ent.pairOk(ax_d, ay_d);
    const b_pair = ent.pairOk(bx_d, by_d);
    const a_gen_base = ent.genBase(a_type);
    const b_gen_base = ent.genBase(b_type);
    const b_bm_base = ent.bitmapBase(b_type);

    // v26.3: the touch test's squared radius, hoisted per scan. The per-
    // candidate test below is the algebraic rewrite of
    //     distF(ax, ay, bx2, by2) < radius_raw
    // with the sqrt REMOVED — see the comment at the test site.
    const rr2: u64 = @as(u64, @intCast(radius_raw)) * @as(u64, @intCast(radius_raw));

    // ---- build: B's chains, slot-ascending (append via tails) ----
    @memset(heads[0..ncells], -1);
    @memset(tails[0..ncells], -1);
    var b: u32 = ent.nextLive(b_type, 0);
    while (b != NO_IDX) : (b = ent.nextLive(b_type, b + 1)) {
        if (stats_on) st_build_steps += 1;
        const bh = (@as(u32, ent.genOf(b_type, b)) << 20) | b;
        const bxy: ent.Pair = if (b_pair) ent.fastLoadPair(bx_d, by_d, bh)
            else .{ .x = ent.fastLoad(bx_d, bh), .y = ent.fastLoad(by_d, bh) };
        const ci = cellIndex(bxy.x, bxy.y, g);
        if (heads[ci] < 0) heads[ci] = @bitCast(b) else next[@as(usize, @intCast(tails[ci]))] = @bitCast(b);
        tails[ci] = @bitCast(b);
        next[b] = -1;
    }
    spAccum(&st_ns_build, t_scan);
    const t_walk = spEnter();

    // ---- scan A live, slot-ascending (spawns mid-scan included, like For) ----
    var a: u32 = ent.nextLive(a_type, 0);
    while (a != NO_IDX) : (a = ent.nextLive(a_type, a + 1)) {
        if (stats_on) st_walks += 1;
        const ah = (@as(u32, ent.genAtBase(a_gen_base, a)) << 20) | a;
        const axy: ent.Pair = if (a_pair) ent.fastLoadPair(ax_d, ay_d, ah)
            else .{ .x = ent.fastLoad(ax_d, ah), .y = ent.fastLoad(ay_d, ah) };
        const ax = axy.x;
        const ay = axy.y;
        const touch_prev = ent.fastLoad(touch_d, ah);

        // gather the neighborhood chain heads, skipping EMPTY cells — the
        // merge below only ever pops non-empty chains, so dropping them now
        // costs nothing and shrinks the per-pop scan. Duplicated cells would
        // double-count their chains, and clamping FIRES at world borders
        // even on fine grids (an edge-of-world A maps rows -1,0,+1 to
        // 0,0,1 — two of its nine window slots hit the same cell), so the
        // dedupe-free fast path requires a fully INTERIOR window. The
        // suite's border-cluster test is the proof burden for this claim.
        var chain_cur: [9]i32 = undefined;
        var chain: [9]usize = undefined; // flat cell ids — border (dedupe) path only
        var hn: u32 = 0;
        const ac = colOf(ax, g);
        const ar = rowOf(ay, g);
        const dedupe_free = ac >= 1 and ar >= 1 and ac + 2 <= cols - 1 and ar + 2 <= rows - 1;
        // v30.1: clamp the 3 window rows/cols ONCE — 6 clamps instead of 18
        // (the old loop re-clamped ar-1+dy/ac-1+dx for all 9 pairs). Same
        // cells, same dy-outer/dx-inner gather order; on the interior fast
        // path the clamps are identity wraps, on borders they merge exactly
        // like the old per-pair clamps did (identical clampTo inputs per
        // row/col — the 9 pairs share rows/cols by construction).
        const wr = [3]u32{
            clampTo(@as(i64, ar) - 1, rows),
            clampTo(@as(i64, ar), rows),
            clampTo(@as(i64, ar) + 1, rows),
        };
        const wc = [3]u32{
            clampTo(@as(i64, ac) - 1, cols),
            clampTo(@as(i64, ac), cols),
            clampTo(@as(i64, ac) + 1, cols),
        };
        if (dedupe_free) {
            inline for (wr) |row| {
                inline for (wc) |col| {
                    const h = heads[@as(usize, row) * cols + col];
                    if (h >= 0) {
                        chain_cur[hn] = h;
                        hn += 1;
                    }
                }
            }
        } else {
            var dy: u32 = 0;
            while (dy < 3) : (dy += 1) {
                const row = wr[dy];
                var dx: u32 = 0;
                while (dx < 3) : (dx += 1) {
                    const col = wc[dx];
                    const flat: usize = @as(usize, row) * cols + col;
                    var dup = false;
                    var j: u32 = 0;
                    while (j < hn) : (j += 1) {
                        if (chain[j] == flat) { dup = true; break; }
                    }
                    if (!dup and heads[flat] >= 0) {
                        chain[hn] = flat;
                        chain_cur[hn] = heads[flat];
                        hn += 1;
                    }
                }
            }
        }

        // LAZY 9-WAY MERGE: candidates in EXACT slot-ascending order — the
        // same order the old nested For walked B. This reproduces the old
        // interleaving exactly: an enter handler fired at the first touching
        // partner mutates the world BEFORE later candidates are tested, and
        // a partner it killed is skipped (liveness re-check), bit-identical
        // to the old FOR_ADV skipping it.
        var n: u32 = 0;
        while (true) {
            var best: i32 = -1;
            var best_chain: u32 = 0;
            var j: u32 = 0;
            while (j < hn) : (j += 1) {
                const cur = chain_cur[j];
                if (cur >= 0 and (best < 0 or cur < best)) {
                    best = cur;
                    best_chain = j;
                }
            }
            if (best < 0) break;
            chain_cur[best_chain] = next[@as(usize, @intCast(best))];
            if (stats_on) st_candidates += 1;

            const slot: u32 = @bitCast(best);
            if (!ent.aliveAtBase(b_bm_base, slot)) continue; // killed mid-scan
            if (stats_on) st_live_tests += 1;
            const bh = (@as(u32, ent.genAtBase(b_gen_base, slot)) << 20) | slot;
            const bxy2: ent.Pair = if (b_pair) ent.fastLoadPair(bx_d, by_d, bh)
                else .{ .x = ent.fastLoad(bx_d, bh), .y = ent.fastLoad(by_d, bh) };
            const bx2 = bxy2.x;
            const by2 = bxy2.y;
            // v26.3 sqrt-free touch test. TOTAL equivalence, u64 domain:
            // for integer r > 0, isqrt64(d2) < r  <=>  d2 < r*r (floor
            // sqrt vs integer compare). One bitcast corner must be kept:
            // distF returns @bitCast(isqrt64(d2)) as i32, and d2 >= 2^62
            // makes isqrt64 >= 2^31 — the bitcast goes NEGATIVE, which is
            // strictly < any positive radius in the old comparison. So the
            // "absurdly far apart" corner TOUCHES in the old code and is
            // preserved here explicitly (reachable only with positions
            // ~2^31 fixed units apart — fields are user data, not clamped
            // to world bounds). d2 itself is the same u64 expression
            // distF computes (wrap corners included), so both build modes
            // behave identically to the old path. Proof burden: the
            // boundary lattice in test_spatial (r*r-1 touches, r*r does
            // not) + test_v7's isqrt differential.
            const dx: i64 = @as(i64, bx2) - @as(i64, ax);
            const dy: i64 = @as(i64, by2) - @as(i64, ay);
            const d2: u64 = @abs(dx) * @abs(dx) + @abs(dy) * @abs(dy);
            const touch = d2 >= 0x4000_0000_0000_0000 or d2 < rr2;
            if (touch) {
                if (stats_on) st_touches += 1;
                // fire enter INLINE at the first touching candidate — the
                // old loop's exact position (its "__n==0 && touch==0" gate)
                if (enter_fn != NONE_FN and n == 0 and touch_prev == 0) {
                    if (stats_on) st_enters += 1;
                    const h0 = spEnter();
                    _ = vm.runValueCells(@intCast(enter_fn), &[2]i32{ @bitCast(ah), @bitCast(bh) });
                    spAccum(&st_ns_handlers, h0);
                }
                n += 1;
            }
        }

        // ---- edges: the merged scan's exact contract ----
        if (exit_fn != NONE_FN and touch_prev != 0 and n == 0) {
            if (stats_on) st_exits += 1;
            const h0 = spEnter();
            _ = vm.runValueCells(@intCast(exit_fn), &[1]i32{@bitCast(ah)});
            spAccum(&st_ns_handlers, h0);
        }
        if (stats_on) {
            if (n > 0) st_touching_a += 1;
        }
        ent.fastStore(touch_d, ah, @intCast(n));
    }
    spAccum(&st_ns_walk, t_walk);
}

// ============================================================================
// v31: THE MERGED SAME-A PASS + THE TIGHT TRUE-r WINDOW (OP_SPATSCAN_MERGED)
// ============================================================================
// One opcode performs N adjacent same-(A, radius) collide rows as ONE
// A-walk against ONE shared uniform grid. The COMPILER proved the two
// properties the engine cannot check itself (collide_class.rs):
//
//   1. ORDER-INVARIANCE (every row's handlers Pure or Add): no entity
//      writes at all, at most additive wrapping RMW on integer globals —
//      a multiset of ring increments sums identically in any order, so
//      the A-major handler interleaving the merge introduces (vs the old
//      scan-major) is unobservable. Pure handlers have no output channel
//      at all. Handler reads are covered too: no global that any Add fn
//      RMWs, no touch-field read through a non-arg base (engine mid-pass
//      writes are exactly the touch fields; per-A row order is preserved,
//      so own-arg reads stay consistent).
//   2. B-POSITION-WRITE-FREEDOM (spawn inits included): a candidate
//      dropped by the TIGHT window is one whose stale grid position lies
//      outside the r-ball — and with no B-position writes its live
//      position equals the stale one, so it cannot touch. This is the
//      pos_free proof; a Mut-class row earns it SOLO (count 1: no
//      reordering, exactly the tight window).
//
// MECHANICS. One grid, chains slot-major across rows (SLOT ASCENDING
// inside every row's run — NOT row-major runs: a small-slot candidate of
// a later row hiding behind a large-slot earlier-row candidate in the
// same cell would break the per-scan slot order under the min-pop;
// slot-major chains make every row's popped subsequence slot-ascending
// by construction, which is the exact legacy candidate order). Chain
// entries are packed (row << 24) | slot — slots are per-type spaces, the
// row index disambiguates. ONE window gather per A (the v31.2 FINE 5x5:
// 25 clamped cells at cellpx = ceil(rpx/2), the tight r-box filter
// dropping every cell whose box cannot hold a touching partner), ONE A field-load set, ONE pop loop dispatching each
// pop to its row's exact-test state (n, first-touch enter, the row's own
// bx/by descriptors). The per-candidate body is the legacy algebra
// verbatim: liveness re-check, fresh position re-read, the sqrt-free
// d2 < r*r test with the d2 >= 2^62 corner preserved.
//
// THE TIGHT WINDOW (v31.2: now over the FINE 5x5): for each of the 25
// window cells, the cell's TRUE px
// extent (edge cells clamp to unbounded: col 0 holds every px < cellpx,
// the last col every px >= (cols-1)*cellpx — exactly what colOf maps
// there) is tested against the r-ball around A's CACHED position: drop
// iff min box distance^2 >= r*r (the exact touch-test boundary: a
// candidate at exactly d2 == r*r does NOT touch). The center cell (A's
// own clamped cell) is kept unconditionally — conservative, and it
// matches the legacy enumeration for out-of-world A. i64 math throughout
// (dx up to 2^31, squares up to 2^62 — SATURATED at r in the hoisted
// per-axis precompute, see the gather site). At cellpx == r this filter
// was cell-granularity-limited (v31 measured -9.5% candidates); at
// ceil(rpx/2) the ring cells drop on real positions (v31.2).

/// Max rows per merged op — mirrors the compiler's gameplay cap.
pub const MAX_MERGED_ROWS: usize = 15;
const MR_MASK: u32 = 0xF; // row bits of the packed chain handle

comptime {
    // the packed (slot<<4)|row handle needs slot < 2^27 (i32-positive)
    if (c.MAX_ENT > 1 << 27) @compileError("spatial.zig v31: MAX_ENT exceeds the packed chain handle");
}

/// One collide row of a merged pass, as the VM parsed it from the extra
/// words (all resolved ids, NONE_FN = "no handler").
pub const MRow = struct {
    b_type: u32,
    touch_tf: u32,
    enter_fn: i32,
    exit_fn: i32,
    bx_tf: u32,
    by_tf: u32,
};

/// per-(slot, row) chain storage — the merged grid's next pointers, SLOT-
/// MAJOR so the 15 rows' links at one slot share a cache line (60B). The
/// pop sequence interleaves rows; a k-major layout would touch a different
/// 16KB region per row switch (huge profile: 15 rows x 16KB stride) and
/// thrash L1. [MAX_ENT][15]i32: 30KB default, 245KB huge — engine-owned
/// threadlocal scratch, never hashed, never snapshotted (same doctrine
/// as next[]). v69: ZERO-filled (the old [-1] init was 30KB of dead
/// shipped bytes — no reachable entry is ever read before this op's build
/// writes it, the proof one comment down).
var mnext: [c.MAX_ENT][MAX_MERGED_ROWS]i32 =
    [_][MAX_MERGED_ROWS]i32{[_]i32{0} ** MAX_MERGED_ROWS} ** @as(usize, c.MAX_ENT);

/// v31.1: the merged pass's candidate position cache. The build already
/// loads every B position to place it in the grid; the pop then re-derived
/// it from c.mem per candidate (genAtBase + fastLoadPair + the handle
/// address math). For every row the compiler admits to a 0xC4 op that
/// re-read is provably redundant: Pure/Add rows have NO writes at all, and
/// a solo-tight row's handler is pos_free(B) — no store/spawn-init write
/// to B.x/B.y through ANY path (collide_class.rs, call-transitive). So the
/// build-time value IS the pop-time value, for both row classes the wire
/// can carry. Layout is SLOT-MAJOR like mnext: one slot's 15 rows occupy
/// 120 contiguous bytes, so the slot-major pop reads the same cache lines
/// mnext already warmed (a k-major layout would touch a different 32KB
/// region per row switch — the exact thrash mnext's comment describes).
/// Two things are deliberately NOT cached here:
///   - LIVENESS. A solo-tight (Mut+pos_free) handler may KILL partners
///     mid-scan — the corpus's kill-inside-enter rows exercise exactly
///     that — and the engine cannot see class bits (the wire has none):
///     the per-pop aliveAtBase stays for every 0xC4 row.
///   - The handler-arg handle bh. It is recomputed lazily at fire time
///     (proof at the fire site): a LIVE slot's generation can only change
///     via a kill of that slot (dead -> never fired) or a spawn into B's
///     type (spawn-init writes B.x/B.y -> pos_free(B) false -> that row
///     cannot be 0xC4; Pure/Add rows spawn nothing). Fire-time gen ==
///     build-time gen for every fired pop.
/// Engine-owned threadlocal scratch: never in c.mem, never hashed, never
/// snapshotted (the same doctrine as mnext/next[]). No memset needed —
/// every reachable (slot,row) entry is written by this op's build before
/// any pop can read it; stale entries from earlier frames are unreachable
/// because no chain references them.
/// [MAX_ENT][15]u64: 60KB default, 480KB huge — same order as mnext.
var bcxy: [c.MAX_ENT][MAX_MERGED_ROWS]u64 =
    [_][MAX_MERGED_ROWS]u64{[_]u64{0} ** MAX_MERGED_ROWS} ** @as(usize, c.MAX_ENT);

inline fn packXY(x: i32, y: i32) u64 {
    return @as(u64, @as(u32, @bitCast(x))) | (@as(u64, @as(u32, @bitCast(y))) << 32);
}

/// The merged enter/exit edge scan for N same-(A, radius) collide rows.
/// Deterministic, reentrant-safe — the same contract as runScan, with the
/// two v31 proofs substituting for the per-scan A-walk repetition.
pub fn runScanMerged(
    a_type: u32,
    radius_raw: i32,
    ax_tf: u32,
    ay_tf: u32,
    rows_in: []const MRow,
) void {
    if (a_type >= c.n_entities) return;
    if (radius_raw <= 0) return;
    if (rows_in.len == 0 or rows_in.len > MAX_MERGED_ROWS) return;

    if (stats_on) {
        st_m_passes += 1;
        st_m_rows += rows_in.len;
    }
    const t_scan = spEnter();

    const g = makeGeoFine(radius_raw); // v31.2: the merged pass's fine grid (cellpx = ceil(rpx/2), +-2 window)
    const cols = g.cols;
    const rows = g.rows;
    const ncells = cols * rows;

    // per-row resolved descriptors (the v26 hoist, per row). Only rows with
    // a valid b_type survive (defensive — codegen validated every type).
    const ax_d = ent.resolveTf(ax_tf);
    const ay_d = ent.resolveTf(ay_tf);
    const a_pair = ent.pairOk(ax_d, ay_d);
    const a_gen_base = ent.genBase(a_type);
    var b_types: [MAX_MERGED_ROWS]u32 = undefined;
    var touch_d: [MAX_MERGED_ROWS]ent.FieldDesc = undefined;
    var enter_f: [MAX_MERGED_ROWS]i32 = undefined;
    var exit_f: [MAX_MERGED_ROWS]i32 = undefined;
    var bx_d: [MAX_MERGED_ROWS]ent.FieldDesc = undefined;
    var by_d: [MAX_MERGED_ROWS]ent.FieldDesc = undefined;
    var b_pairs: [MAX_MERGED_ROWS]bool = undefined;
    var b_gen: [MAX_MERGED_ROWS]u32 = undefined;
    var b_bm: [MAX_MERGED_ROWS]u32 = undefined;
    var live_rows: u32 = 0;
    for (rows_in) |r| {
        if (r.b_type >= c.n_entities) continue;
        const k = live_rows;
        b_types[k] = r.b_type;
        touch_d[k] = ent.resolveTf(r.touch_tf);
        enter_f[k] = r.enter_fn;
        exit_f[k] = r.exit_fn;
        bx_d[k] = ent.resolveTf(r.bx_tf);
        by_d[k] = ent.resolveTf(r.by_tf);
        b_pairs[k] = ent.pairOk(bx_d[k], by_d[k]);
        b_gen[k] = ent.genBase(r.b_type);
        b_bm[k] = ent.bitmapBase(r.b_type);
        live_rows += 1;
    }
    if (live_rows == 0) return;
    const nr: u32 = live_rows;

    const rr2: u64 = @as(u64, @intCast(radius_raw)) * @as(u64, @intCast(radius_raw));

    // ---- build: B's chains, SLOT-MAJOR across rows ----
    // For slot ascending, each row chains its live entity at that slot.
    // Per-cell chains come out globally slot-ascending (row order breaks
    // ties), which keeps every row's popped subsequence in the exact
    // legacy slot order under the min-pop — the pop compares the
    // PACKED (slot<<4)|row handles, so the SLOT dominates (see the
    // order-soundness note at the pop loop). Chain entries advance via
    // mnext[row][slot]. Liveness probes are per (row, slot) bitmap tests —
    // nr*MAX_ENT total, the same order of work as the legacy per-scan
    // builds summed.
    // v31.2: only heads is cleared — the merged build PREPENDS
    // (mnext[slot][k] = heads[ci]) and never touches tails (the legacy
    // runScan build's append-via-tails is the sole tails user); at the
    // fine grid's 29,241 cells that halves the per-pass clear.
    @memset(heads[0..ncells], -1);
    var slot: u32 = 0;
    while (slot < c.MAX_ENT) : (slot += 1) {
        var k: u32 = 0;
        while (k < nr) : (k += 1) {
            if (!ent.aliveAtBase(b_bm[k], slot)) continue;
            if (stats_on) st_build_steps += 1;
            const bh: u32 = (@as(u32, @intCast(ent.genAtBase(b_gen[k], slot))) << 20) | slot;
            const bxy: ent.Pair = if (b_pairs[k]) ent.fastLoadPair(bx_d[k], by_d[k], bh)
                else .{ .x = ent.fastLoad(bx_d[k], bh), .y = ent.fastLoad(by_d[k], bh) };
            // v31.1: the position is already in hand — cache it for the pop
            // (the re-read it replaces was provably redundant; soundness at
            // the bcxy declaration).
            bcxy[slot][k] = packXY(bxy.x, bxy.y);
            const ci = cellIndex(bxy.x, bxy.y, g);
            const pk: i32 = @bitCast((slot << 4) | k);
            // PREPEND: slots are visited ascending, so the head is always
            // the smallest unvisited slot and the chain pops ascending.
            // mnext[k][slot] = the old head (-1 when the cell was empty =
            // the terminator; every PUSHED (k, slot) gets its link this
            // frame — dead slots are never popped, so their stale links
            // from an earlier frame are unreachable).
            mnext[slot][k] = heads[ci];
            heads[ci] = pk;
        }
    }
    spAccum(&st_ns_build, t_scan);
    const t_walk = spEnter();

    // ---- the per-row state carried across the A-walk ----
    var n: [MAX_MERGED_ROWS]u32 = undefined;
    var touch_prev: [MAX_MERGED_ROWS]i32 = undefined;

    // ---- scan A live, slot-ascending (spawns mid-scan included, like For) ----
    var a: u32 = ent.nextLive(a_type, 0);
    while (a != NO_IDX) : (a = ent.nextLive(a_type, a + 1)) {
        if (stats_on) st_m_walks += 1;
        const ah: u32 = (@as(u32, @intCast(ent.genAtBase(a_gen_base, a))) << 20) | a;
        const axy: ent.Pair = if (a_pair) ent.fastLoadPair(ax_d, ay_d, ah)
            else .{ .x = ent.fastLoad(ax_d, ah), .y = ent.fastLoad(ay_d, ah) };
        const ax = axy.x;
        const ay = axy.y;

        // per-row touch_prev (each row reads its OWN touch field — the
        // per-(A,row) order is preserved, so these are exactly the legacy
        // values; see the contract comment above)
        var k: u32 = 0;
        while (k < nr) : (k += 1) {
            touch_prev[k] = ent.fastLoad(touch_d[k], ah);
            n[k] = 0;
        }

        // ---- ONE window gather: the v31.2 FINE 5x5 + the TIGHT r-box filter ----
        // (v31.2: cellpx = ceil(rpx/2) — the window is +-2 cells, and the
        // box filter finally BITES: at cellpx == r only a whole-cell extent
        // >= r can drop (at most the 4 corners, A leeward); at r/2 the 8
        // ring cells drop on real positions. Kept area ~140px2 vs ~301px2
        // effective before, on the 512/r6 yardstick.)
        // Per-axis hoist: the box distance is a per-ROW quantity in y and a
        // per-COL quantity in x — 10 three-way maxes + 10 squares, then each
        // of the 25 window cells costs one compare pair + add + compare
        // (the v30.1 clamp-hoist pattern, extended to the axis decomposition
        // ddx2+ddy2 of the v31 box test).
        // SATURATED SQUARES: the pre-square clamp to r keeps every stored
        // square <= r2 < 2^62 — i64-safe for ANY radius and ANY in- or
        // out-of-world A; a cell with an axis distance >= r is dropped by
        // the axis compare before its square is ever summed, so the clamp
        // is unobservable, and the sum (evaluated only when both axes < r)
        // stays < 2*r2 < 2^63 — the v31 saturated-compare doctrine, hoisted.
        var chain_cur: [25]i32 = undefined;
        var chain: [25]usize = undefined; // flat cell ids — border (dedupe) path only
        var hn: u32 = 0;
        const ac = colOf(ax, g);
        const ar = rowOf(ay, g);
        const dedupe_free = ac >= 2 and ar >= 2 and ac + 2 <= cols - 1 and ar + 2 <= rows - 1;
        const wr = [5]u32{
            clampTo(@as(i64, ar) - 2, rows),
            clampTo(@as(i64, ar) - 1, rows),
            clampTo(@as(i64, ar), rows),
            clampTo(@as(i64, ar) + 1, rows),
            clampTo(@as(i64, ar) + 2, rows),
        };
        const wc = [5]u32{
            clampTo(@as(i64, ac) - 2, cols),
            clampTo(@as(i64, ac) - 1, cols),
            clampTo(@as(i64, ac), cols),
            clampTo(@as(i64, ac) + 1, cols),
            clampTo(@as(i64, ac) + 2, cols),
        };
        const SAT: i64 = 1 << 40; // > any i32 fixed by 2^9 (border swallow)
        const r64: i64 = radius_raw;
        var cdy: [5]i64 = undefined;
        var cdy2: [5]i64 = undefined;
        var cdx: [5]i64 = undefined;
        var cdx2: [5]i64 = undefined;
        {
            var i: u32 = 0;
            while (i < 5) : (i += 1) {
                const row = wr[i];
                var by_lo: i64 = @as(i64, row) * @as(i64, g.cellpx) << 8;
                var by_hi: i64 = (@as(i64, row) + 1) * @as(i64, g.cellpx) << 8;
                if (row == 0) by_lo = -SAT;
                if (row == rows - 1) by_hi = SAT;
                const d: i64 = @max(by_lo - @as(i64, ay), @as(i64, 0), @as(i64, ay) - (by_hi - 1));
                cdy[i] = d;
                cdy2[i] = @min(d, r64) * @min(d, r64);
            }
            i = 0;
            while (i < 5) : (i += 1) {
                const col = wc[i];
                var bx_lo: i64 = @as(i64, col) * @as(i64, g.cellpx) << 8;
                var bx_hi: i64 = (@as(i64, col) + 1) * @as(i64, g.cellpx) << 8;
                if (col == 0) bx_lo = -SAT;
                if (col == cols - 1) bx_hi = SAT;
                const d: i64 = @max(bx_lo - @as(i64, ax), @as(i64, 0), @as(i64, ax) - (bx_hi - 1));
                cdx[i] = d;
                cdx2[i] = @min(d, r64) * @min(d, r64);
            }
        }
        var dy: u32 = 0;
        while (dy < 5) : (dy += 1) {
            const row = wr[dy];
            const bdy = cdy[dy];
            const bdy2 = cdy2[dy];
            var dx: u32 = 0;
            while (dx < 5) : (dx += 1) {
                const col = wc[dx];
                // keep the center cell without testing (conservative; A is
                // in it in the common case, and the legacy enumeration
                // must survive out-of-world A)
                if (!(dy == 2 and dx == 2)) {
                    // cell (row, col) TRUE px extent -> box-vs-r-ball test,
                    // from the per-axis distances. Edge cells swallow
                    // unbounded positions (col 0 holds every px < cellpx,
                    // the last col every px beyond — exactly what colOf
                    // maps there): the SAT sentinels make the border cell's
                    // axis distance 0 for every A the border could still
                    // pair with. An axis >= r drops the cell outright
                    // (before any sum); else the saturated-square sum >=
                    // r*r drops at the EXACT touch boundary (a candidate at
                    // exactly d2 == r*r does NOT touch — the same boundary
                    // the per-candidate test uses, so the filter can never
                    // drop a toucher).
                    if (bdy >= r64 or cdx[dx] >= r64 or
                        @as(u64, @intCast(bdy2 + cdx2[dx])) >= rr2)
                    {
                        if (stats_on) st_m_drops += 1;
                        continue;
                    }
                }
                const flat: usize = @as(usize, row) * cols + col;
                if (dedupe_free) {
                    const h = heads[flat];
                    if (h >= 0) {
                        chain_cur[hn] = h;
                        hn += 1;
                    }
                } else {
                    var dup = false;
                    var j: u32 = 0;
                    while (j < hn) : (j += 1) {
                        if (chain[j] == flat) { dup = true; break; }
                    }
                    if (!dup and heads[flat] >= 0) {
                        chain[hn] = flat;
                        chain_cur[hn] = heads[flat];
                        hn += 1;
                    }
                }
            }
        }

        // ---- ONE pop loop, min over the packed chain heads (<= 25) ----
        // The pop compares (slot<<4)|row handles — SLOT-MAJOR, row only
        // breaks ties. ORDER SOUNDNESS: a row-k entry hidden in its cell
        // behind an earlier-slot blocker pops the blocker first (the
        // blocker's slot byte is smaller than ANY later same-row entry,
        // so nothing of row k can pop while one of row k's smaller slots
        // is still hidden) — every row's popped subsequence is strictly
        // slot-ascending, which is the exact legacy candidate order: the
        // first touching candidate of a row IS its lowest-slot touching
        // partner, the enter argmin's exact answer.
        // v31.2 CHAIN COMPACTION: a DRAINED chain (mnext < 0) swaps with
        // the last active slot and hn shrinks — the min-scan stays
        // proportional to the LIVE chains across the fine window's 25
        // gather slots (without it, every pop scans all gathered slots:
        // the fine window starts ~15 non-empty chains but drains to 0,
        // and the measured cost of the extra dead slots ate the whole
        // candidate win — probe A/B, the first fine build). The min is
        // SET-BASED (the packed handles are unique — one (slot,row) lives
        // in exactly one chain), so swapping array order cannot change
        // which handle pops next: identical pops, identical order, just a
        // shorter scan. chain[] (border flat-ids) is gather-only — the
        // swap does not need to touch it.
        while (true) {
            var best: i32 = -1;
            var best_chain: u32 = 0;
            var j: u32 = 0;
            while (j < hn) : (j += 1) {
                const cur = chain_cur[j];
                if (cur >= 0 and (best < 0 or cur < best)) {
                    best = cur;
                    best_chain = j;
                }
            }
            if (best < 0) break;
            const pk: u32 = @bitCast(best);
            const rk: u32 = pk & MR_MASK; // live row index
            const sl: u32 = pk >> 4; // slot
            const nxt: i32 = mnext[sl][rk];
            if (nxt >= 0) {
                chain_cur[best_chain] = nxt;
            } else {
                chain_cur[best_chain] = chain_cur[hn - 1];
                hn -= 1;
            }
            if (stats_on) st_m_candidates += 1;

            if (!ent.aliveAtBase(b_bm[rk], sl)) continue; // killed mid-scan (solo-tight rows may kill; liveness is NOT cached — see bcxy)
            if (stats_on) st_live_tests += 1;
            // v31.1: the position comes from the build-time cache. The old
            // pop re-derived it per candidate (genAtBase + fastLoadPair) —
            // provably redundant for every row class the wire can carry
            // (Pure/Add: no writes; solo-tight: pos_free(B)). Soundness
            // proof at the bcxy declaration.
            const bp = bcxy[sl][rk];
            const bxy2: ent.Pair = .{
                .x = @bitCast(@as(u32, @truncate(bp))),
                .y = @bitCast(@as(u32, @truncate(bp >> 32))),
            };
            // v26.3 sqrt-free touch test (the legacy algebra verbatim)
            const ddx: i64 = @as(i64, bxy2.x) - @as(i64, ax);
            const ddy: i64 = @as(i64, bxy2.y) - @as(i64, ay);
            const d2: u64 = @abs(ddx) * @abs(ddx) + @abs(ddy) * @abs(ddy);
            const touch = d2 >= 0x4000_0000_0000_0000 or d2 < rr2;
            if (touch) {
                if (stats_on) st_touches += 1;
                // fire enter INLINE at the row's first touching candidate —
                // the legacy loop's exact position (its "__n==0 && touch==0")
                if (enter_f[rk] != NONE_FN and n[rk] == 0 and touch_prev[rk] == 0) {
                    if (stats_on) st_enters += 1;
                    // v31.1: bh lazily at FIRE time — the pop no longer pays
                    // genAtBase for the ~99% of candidates that never fire.
                    // Sound: a live slot's gen changes only via a kill of
                    // that slot (dead -> never fired) or a spawn into B's
                    // type (spawn-init writes B.x/B.y -> not pos_free ->
                    // cannot be a 0xC4 row; Pure/Add spawn nothing), so
                    // fire-time gen == the build-time gen for every fired
                    // pop — the exact handle the legacy pop computed.
                    const bh: u32 = (@as(u32, @intCast(ent.genAtBase(b_gen[rk], sl))) << 20) | sl;
                    const h0 = spEnter();
                    _ = vm.runValueCells(@intCast(enter_f[rk]), &[2]i32{ @bitCast(ah), @bitCast(bh) });
                    spAccum(&st_ns_handlers, h0);
                }
                n[rk] += 1;
            }
        }

        // ---- edges: the exact legacy contract, per row in row order ----
        k = 0;
        while (k < nr) : (k += 1) {
            if (exit_f[k] != NONE_FN and touch_prev[k] != 0 and n[k] == 0) {
                if (stats_on) st_exits += 1;
                const h0 = spEnter();
                _ = vm.runValueCells(@intCast(exit_f[k]), &[1]i32{@bitCast(ah)});
                spAccum(&st_ns_handlers, h0);
            }
            if (stats_on and n[k] > 0) st_touching_a += 1;
            ent.fastStore(touch_d[k], ah, @intCast(n[k]));
        }
    }
    spAccum(&st_ns_walk, t_walk);
}

pub inline fn clampTo(v: i64, n: u32) u32 {
    if (v <= 0) return 0;
    if (v >= @as(i64, n)) return n - 1;
    return @intCast(v);
}

// ---------------- v30: Geo — grid geometry + magic reciprocal ----------------
// The pair@64K probe attributed the scan wall to ~19.3ns/candidate and
// ~75ns/walk fixed (ReleaseSafe, huge profile, r6 yardstick); the single
// largest fixed share was @divFloor by the RUNTIME cellpx — a hardware
// idiv at every geometry site (2 per build step, 2 per A-walk; ~245K
// per frame on the pair@64K cart). Geo precomputes, once per scan, a
// round-up magic reciprocal so each site is one mulhi + shift:
//
//   m = ceil(2^40 / cellpx),  e = m*cellpx - 2^40  ∈ [0, cellpx)
//   floor(n/cellpx) == (n * m) >> 40   for every n with n*e < 2^40
//
// (Granlund-Montgomery / Ridiculous Fish, "Division by Invariant Integers
// Using Multiplication" — the round-up variant needs no fixup add.)
// DOMAIN (and why it holds here, with margin):
//   - the unsigned branch sees n = x >> 8 for x: i32 >= 0 → n <= 2^23-1
//   - cellpx <= 2^16 (makeGeo guards; larger falls back to plain
//     @divFloor — correct, unreachable for sane worlds)
//   - n*e <= (2^23-1)(2^16-1) < 2^39 < 2^40  ✓ (2x margin)
// The suite sweeps the ACTUAL domain exhaustively (cellpx 1..1024 x n
// 0..65535 full; adversarial lattices above) — the pin is empirical as
// well as proven.
pub const Geo = struct {
    cols: u32,
    rows: u32,
    cellpx: u32,
    magic_m: u64, // ceil(2^40/cellpx); 0 = out of magic domain -> @divFloor
};

/// v26.4 legacy sizing — BYTE-FROZEN geometry (cellpx = rpx exactly,
/// coarsen under the 8192 cap): the sealed goldens and the mutation-net
/// corpus ride this ladder; the fine-grid change may never move it. Pub
/// so the suite pins the freeze directly.
pub fn makeGeo(radius_raw: i32) Geo {
    const rpx: u32 = @intCast(@max(1, (radius_raw + 255) >> 8)); // ceil to px
    var cellpx: u32 = rpx;
    var cols: u32 = (c.game_world_w + cellpx - 1) / cellpx;
    var rows: u32 = (c.game_world_h + cellpx - 1) / cellpx;
    if (cols == 0) cols = 1;
    if (rows == 0) rows = 1;
    while (@as(u64, cols) * @as(u64, rows) > MAX_CELLS) {
        cellpx *= 2; // coarsen by doubling (deterministic; rare: tiny radii on big worlds)
        cols = (c.game_world_w + cellpx - 1) / cellpx;
        rows = (c.game_world_h + cellpx - 1) / cellpx;
        if (cols == 0) cols = 1;
        if (rows == 0) rows = 1;
    }
    var magic_m: u64 = 0;
    if (cellpx <= 0x10000) magic_m = magicFor(cellpx);
    return .{ .cols = cols, .rows = rows, .cellpx = cellpx, .magic_m = magic_m };
}

/// ceil(2^40/cellpx) — the round-up reciprocal; 0 marks "out of magic
/// domain" (cellpx 0 or > 2^16) and callers fall back to @divFloor. Pub so
/// the suite can construct adversarial Geos directly.
pub fn magicFor(cellpx: u32) u64 {
    if (cellpx == 0 or cellpx > 0x10000) return 0;
    return @divTrunc((@as(u64, 1) << 40) + @as(u64, cellpx) - 1, @as(u64, cellpx));
}

/// v31.2: the merged pass's FINE grid — cellpx = ceil(rpx/2), coarsened by
/// doubling under MAX_CELLS_FINE. WHY: the v31 tight r-box window is
/// CELL-GRANULARITY-LIMITED at cellpx == r (measured -9.5% candidates, not
/// the modeled -57%: only cells whose ENTIRE extent is >= r away can drop,
/// and at cell == r that is at most the 4 corner cells, only when A sits
/// leeward). Half-size cells shrink the window's kept area toward the r-ball:
/// the 5x5 keep set is the plus-arms (9 cells, always kept: one axis
/// overlaps A's own row/col) + the 4 diagonal-adjacent cells (both axes
/// <= s, d2 <= 2s2 < r2 = 4s2, always kept) + 8 conditional ring cells —
/// measured-model kept area ~140px2 vs ~301px2 effective at cellpx == r
/// on the 512/r6 yardstick (cand/A 70.30 -> ~33 predicted; the probe
/// measures the truth).
///
/// WINDOW SOUNDNESS (the +-2 window, ANY cellpx >= ceil(rpx/2), borders
/// included): a true pair satisfies d2 < radius2, so |dx_fixed| < R and
/// |dy_fixed| < R strictly, R = radius_raw. With cell fixed size
/// C = cellpx << 8 >= ceil(R/512) << 8 >= R/2 (cellpx >= ceil(rpx/2)):
///   |bx - ax| < R <= 2C  =>  |floor(bx/C) - floor(ax/C)| <= 2
/// (floor diff: bx < ax + 2C; with ax in [kC, (k+1)C), bx < (k+3)C gives
/// floor <= k+2; symmetric below). Clamping only MERGES cells: a partner
/// with bx < 0 clamps to col 0, and A's clamped window [ac-2, ac+2] ->
/// [0, ...] contains col 0 whenever the pair can be true (ac >= 3 puts A
/// >= 3C >= 1.5R px from the border — every bx < 0 partner is then > R
/// away in x alone, not a pair); the last-column swallow is symmetric.
/// Doubling (coarsening) only RAISES C — the inequality R <= 2C keeps
/// holding, so the coarsened geometry stays sound (just wider).
/// The kept-center rule (A's own clamped cell never dropped: A's position
/// lies inside its colOf/rowOf swallow extent, per-axis distance 0) and
/// the box-drop exactness (drop iff min box dist2 >= r2 — the exact touch
/// boundary) carry over verbatim from v31.
/// Pub so the suite can pin the sizing ladder directly (test_spatial).
pub fn makeGeoFine(radius_raw: i32) Geo {
    const rpx: u32 = @intCast(@max(1, (radius_raw + 255) >> 8)); // ceil to px
    var cellpx: u32 = @max(1, (rpx + 1) / 2); // ceil(rpx/2)
    var cols: u32 = (c.game_world_w + cellpx - 1) / cellpx;
    var rows: u32 = (c.game_world_h + cellpx - 1) / cellpx;
    if (cols == 0) cols = 1;
    if (rows == 0) rows = 1;
    while (@as(u64, cols) * @as(u64, rows) > MAX_CELLS_FINE) {
        cellpx *= 2; // coarsen by doubling — sound at every landing (above)
        cols = (c.game_world_w + cellpx - 1) / cellpx;
        rows = (c.game_world_h + cellpx - 1) / cellpx;
        if (cols == 0) cols = 1;
        if (rows == 0) rows = 1;
    }
    var magic_m: u64 = 0;
    if (cellpx <= 0x10000) magic_m = magicFor(cellpx);
    return .{ .cols = cols, .rows = rows, .cellpx = cellpx, .magic_m = magic_m };
}

/// cell column of a FIXED Q24.8 x: fixed->px is the >>8, then EXACT floor
/// division by the cell (v26.4: was a shift on pow2 cells — the pow2
/// rounding is what over-widened the window; floor is the exact semantics).
/// With cell >= radius, clamping can only MERGE cells, so every true pair
/// stays inside the 3x3 window. (v24 bugfix note kept: the first build
/// shifted the RAW fixed value — every entity clamped into a border cell
/// and each query walked the whole type; positions were uniform all
/// along.)
/// v30 EQUIVALENCE PROOF (vs the old clampTo(@divFloor(...)) — the suite
/// pins this at the lattice level):
///   x < 0:  x>>8 is <= -1 by arithmetic-shift floor, @divFloor(neg, d)
///           is <= -1, clampTo clamps <= -1 to 0 — so the negative branch
///           returning 0 is IDENTICAL for every negative i32.
///   x >= 0: n = x>>8 in [0, 2^23); magic division is floor(n/d) exactly
///           (proof at Geo); min(q, cols-1) is clampTo's positive arm.
/// SEMANTIC NOTE (documented divergence class): grid geometry is observable
/// when a mid-scan enter handler mutates partner positions — the set of
/// not-yet-tested candidates differs between window sizes. True pairs,
/// counts, and the first-touching partner (argmin over true pairs) are
/// UNAFFECTED; only the mutate-candidates stream narrows. Handlerless scans
/// and mutation-free handlers are bit-identical either way. (v30 did NOT
/// change any window size: cellpx/cols/rows are byte-for-byte the sizing
/// v26.4 produced — only the arithmetic computing them got faster.)
pub inline fn colOf(x_fixed: i32, g: Geo) u32 {
    if (x_fixed < 0) return 0;
    const n: u32 = @as(u32, @intCast(x_fixed >> 8)); // [0, 2^23)
    const q: u32 = if (g.magic_m != 0)
        @intCast((@as(u64, n) * g.magic_m) >> 40)
    else
        @intCast(@divFloor(@as(i64, n), @as(i64, g.cellpx)));
    return if (q >= g.cols) g.cols - 1 else q;
}
pub inline fn rowOf(y_fixed: i32, g: Geo) u32 {
    if (y_fixed < 0) return 0;
    const n: u32 = @as(u32, @intCast(y_fixed >> 8)); // [0, 2^23)
    const q: u32 = if (g.magic_m != 0)
        @intCast((@as(u64, n) * g.magic_m) >> 40)
    else
        @intCast(@divFloor(@as(i64, n), @as(i64, g.cellpx)));
    return if (q >= g.rows) g.rows - 1 else q;
}
inline fn cellIndex(x_fixed: i32, y_fixed: i32, g: Geo) usize {
    return @as(usize, rowOf(y_fixed, g)) * g.cols + colOf(x_fixed, g);
}

// ---------------- tests live in test_spatial.zig (grid math is pub there) ----------------
