//! Deterministic time travel: snapshot / restore / state-hash primitives.
//!
//! The whole engine state is ONE flat memory image (entities, globals, FSM
//! tables, SRAM, audio voices, ADPCM ring, music phase — everything lives
//! inside c.mem) plus a handful of host-side scalars. Therefore:
//!
//!   snapshot = memcpy(2MB)          restore = memcpy back + vm.resetVm()
//!
//! Bit-exact by construction — there is no hidden state to miss, no
//! serialization to get wrong. This is what "deterministic fantasy console"
//! buys you: rewind (Braid), rollback netcode (GGPO), TAS-grade replay
//! verification and 2MB instant save states are all the SAME 30-line
//! primitive. Unreal needs a replication graph; Unity needs Float order
//! audits; we need @memcpy.

const std = @import("std");
const c = @import("core.zig");
const layout = @import("layout.zig");
const vm = @import("vm.zig");
const drawlist = @import("drawlist.zig");
const phys3d = @import("phys3d.zig");

/// v1.0 S1: the ONLY hashed simulation boundary is SimArena[0..sim_used].
/// CODE/EXTRA/STREAM live in the OutArena and are never touched by the hash.
fn activePages() u32 {
    const used = layout.simUsed();
    const n = (used + c.HASH_PAGE - 1) >> c.HASH_PAGE_SHIFT;
    return @max(@as(u32, 1), @min(c.HASH_PAGES, n));
}
fn activeL1() u32 {
    return (activePages() + c.HASH_GROUP - 1) / c.HASH_GROUP;
}
fn pageBytes(p: u32, used: u32) usize {
    const start = p << c.HASH_PAGE_SHIFT;
    if (start >= used) return 0;
    return @min(c.HASH_PAGE, used - start);
}

pub const SNAP_MAGIC: u32 = 0x3153414C; // "LSA1"
pub const SNAP_VERSION: u32 = 1;

// ---------------- G0.3: format versioning + migration scaffold ----------
//
// Every persisted format the engine owns now carries an enforced version:
//   LSA1 save-states  — magic + u32 version (this file)
//   LDL1 deltas       — magic + u32 version (hostopt.zig), pairs with an LSA1
//   LIR2 movies       — magic + u32 version (runner.zig); LIR1 = the legacy
//                       pre-version layout, read forever via the compat shim
//   LIZ1 rANS movies  — magic + u32 version (movie_codec.zig); the decoded
//                       input-mask stream is the version-neutral layer
//
// The migration doctrine: files move FORWARD only. A file older than the
// engine's native version is walked up the registered chain until it can be
// parsed; a file NEWER than native is from a future engine and rejects.
// Today the chain is empty (v1 is native everywhere) — the first real
// consumer is the P24 plane split (v1 flat image -> v2 state/asset planes),
// which registers its step here and re-proofs this suite untouched.

/// Host-side scalars that live OUTSIDE c.mem (core.zig module vars).
pub const Scalars = struct {
    spawn_denied_total: u32,
    stream_drop_total: u32,
    sram_dirty: u32,
};

pub fn readScalars() Scalars {
    return .{
        .spawn_denied_total = c.spawn_denied_total,
        .stream_drop_total = c.stream_drop_total,
        .sram_dirty = c.sram_dirty,
    };
}

pub fn writeScalars(s: Scalars) void {
    c.spawn_denied_total = s.spawn_denied_total;
    c.stream_drop_total = s.stream_drop_total;
    c.sram_dirty = s.sram_dirty;
}

/// v26.2: arm the delta-tracking epoch — called at every full-image
/// capture (Snapshot.capture AND the ABI's lila_snapshot_save: both are
/// moments a delta base is born). Clearing the bitmap is the "nothing
/// differs from this base yet" reset; the frame gates deltaSave.
pub fn armDeltaTracking(frame: u32) void {
    if (c.delta_tracking) {
        @memset(&c.snap_page_dirty, 0);
        c.delta_track_frame = frame;
        c.delta_track_valid = true;
    }
}

/// One full engine state, captured at a frame boundary (the VM interpreter
/// is quiescent there: no live frames, empty stack, no iterators).
pub const Snapshot = struct {
    frame: u32,
    mem: []u8,
    scalars: Scalars = .{ .spawn_denied_total = 0, .stream_drop_total = 0, .sram_dirty = 0 },

    /// Deep-copy the entire engine state. alloc must outlive the snapshot.
    /// v26.2: a capture is the moment a DELTA BASE is born — arm the
    /// opt-in tracking epoch here (clear the snap bitmap: nothing differs
    /// from this base yet; record the frame for deltaSave's gate). Hosts
    /// that never enabled delta tracking pay one branch.
    pub fn capture(alloc: std.mem.Allocator, frame: u32) !Snapshot {
        const buf = try alloc.alloc(u8, c.MEM_SIZE);
        @memcpy(buf, c.mem[0..]);
        armDeltaTracking(frame);
        return .{ .frame = frame, .mem = buf };
    }

    /// Restore: memcpy back + reset the quiescent interpreter. Every byte
    /// of game state (including audio phase + RNG) returns to the captured
    /// instant; the next engine.frame() continues as if nothing happened.
    /// v27: the draw-list capture of the partially-built frame is VOID —
    /// it was drawn by a timeline that no longer exists. It refills on the
    /// next frame's draws either way; this closes the restore->read window.
    pub fn restore(self: Snapshot) void {
        @memcpy(c.mem[0..], self.mem);
        c.invalidateHashAll(); // v25: bulk memcpy is invisible to write tracking
        writeScalars(self.scalars);
        vm.resetVm();
        drawlist.invalidate();
        // v88 T1: the rewind landed the timeline somewhere else — the
        // present tail's temporal tile cache would skip tiles against the
        // FUTURE's signatures (the state lives outside c.mem, so the
        // memcpy above did not touch it). RG7 + the replay chain stay
        // bit-identical to rendering every tile from scratch.
        @import("present.zig").clearTileHashes();
        @import("dom_2d.zig").resetHostAudio();
    }
};

/// Wyhash over the full state image + scalars + frame counter. Pure integer
/// math — identical on every platform, every run, forever.
///
/// v25: this is now the INCREMENTAL two-level Merkle chain (see the v25
/// block in core.zig — write-side dirty-page tracking, per-page cached
/// Wyhash, 32-page L1 folds, in-order root chain). The VALUES differ from
/// the v1-v24 full-image Wyhash by design: a stream hash cannot be updated
/// in place for arbitrary scattered stores, so the chain definition moved.
/// Movies record the definition they were hashed with (LIR3 = this; LIR1/
/// LIR2 = stateHashLegacy below, verified forever by the G0.3 doctrine).
///
/// Cost: O(dirty pages) to settle + O(HASH_L1) to chain — a few us at the
/// default profile vs 122us for the legacy full pass. When nearly every
/// page is dirty (restore-then-hash, "everything moves" stress carts) it
/// falls back to ONE streaming pass over c.mem — the legacy cost, never
/// worse than v24.
pub fn stateHash(frame: u32) u64 {
    settlePages();
    var h = std.hash.Wyhash.init(0x6C696C61); // "lila"
    h.update(std.mem.asBytes(&frame));
    const l1 = activeL1();
    var g: u32 = 0;
    while (g < l1) : (g += 1) h.update(std.mem.asBytes(&c.l1_hash[g]));
    const s = readScalars();
    h.update(std.mem.asBytes(&s));
    phys3d.hashState(&h);
    return h.final();
}

const PAGE_SEED: u32 = 0x6C6D3170; // "lm1p" — page level
const L1_SEED: u32 = 0x6C6D314C; // "lm1L" — L1 level

/// Rehash every dirty page into page_hash, refold dirty L1 groups.
/// Public for the suite's cold-path differential; stateHash calls it
/// implicitly (settling is idempotent — a second call is a no-op scan).
pub fn settlePages() void {
    if (!c.hash_ready) c.invalidateHashAll(); // module-start garbage
    const used = layout.simUsed();
    const pages = activePages();

    // count ACTIVE dirty pages first: the "nearly everything" case takes the
    // single-streaming-pass fallback (never worse than v24).
    var n_dirty: u32 = 0;
    var p: u32 = 0;
    while (p < pages) : (p += 1) {
        if (c.page_dirty[p] != 0) n_dirty += 1;
    }
    const fallback = n_dirty > (pages * 3) / 4;

    if (fallback) {
        p = 0;
        while (p < pages) : (p += 1) {
            var ph = std.hash.Wyhash.init(PAGE_SEED);
            const start = p << c.HASH_PAGE_SHIFT;
            ph.update(c.mem[start..][0..pageBytes(p, used)]);
            c.page_hash[p] = ph.final();
        }
        // Clear only the pages just hashed. Pages above the active heap may
        // become active later (dynamic SimArena growth); keeping them dirty
        // guarantees they are hashed on first use instead of inheriting a
        // stale page_hash from an earlier session.
        var q: u32 = 0;
        while (q < pages) : (q += 1) c.page_dirty[q] = 0;
        @memset(&c.l1_dirty, 1);
    } else {
        p = 0;
        while (p < pages) : (p += 1) {
            if (c.page_dirty[p] == 0) continue;
            c.page_dirty[p] = 0;
            var ph = std.hash.Wyhash.init(PAGE_SEED);
            const start = p << c.HASH_PAGE_SHIFT;
            ph.update(c.mem[start..][0..pageBytes(p, used)]);
            c.page_hash[p] = ph.final();
            c.l1_dirty[p / c.HASH_GROUP] = 1;
        }
    }
    const l1 = activeL1();
    var g: u32 = 0;
    while (g < l1) : (g += 1) {
        if (c.l1_dirty[g] == 0) continue;
        c.l1_dirty[g] = 0;
        var lh = std.hash.Wyhash.init(L1_SEED);
        const n = @min(c.HASH_GROUP, pages - g * c.HASH_GROUP);
        lh.update(std.mem.sliceAsBytes(c.page_hash[g * c.HASH_GROUP ..][0..n]));
        c.l1_hash[g] = lh.final();
    }
}

/// The v1-v24 chain definition: full-image Wyhash. KEPT FOREVER — LIR1 and
/// LIR2 movies store per-frame hashes computed by THIS function, and the
/// replay doctrine ("every movie ever recorded stays replayable") verifies
/// them against it. Slow by design (one 2MB pass); only the legacy replay
/// path calls it.
pub fn stateHashLegacy(frame: u32) u64 {
    var h = std.hash.Wyhash.init(0x6C696C61); // "lila"
    h.update(std.mem.asBytes(&frame));
    const used = layout.simUsed();
    h.update(c.mem[0..used]);
    const s = readScalars();
    h.update(std.mem.asBytes(&s));
    phys3d.hashState(&h);
    return h.final();
}

/// Serialize a snapshot to an LSA1 save-state file image.
/// Layout (header = 44B): magic u32 | version u32 | frame u32 |
///   mem_size u32 | schema_sig u64 | spawn_denied u32 | stream_drop u32 |
///   sram_dirty u32 | pad u32 | mem bytes
///
/// The schema sig comes straight from the engine (single source of truth,
/// same value the C/wasm ABIs bake): a file saved by cartridge X loads
/// only while X (or an identical-schema hot-swap) is the live cartridge.
pub fn serialize(alloc: std.mem.Allocator, snap: Snapshot) ![]u8 {
    const extra_n = phys3d.snapshotSize();
    const out = try alloc.alloc(u8, 44 + c.MEM_SIZE + extra_n);
    @memset(out[0..44], 0);
    std.mem.writeInt(u32, out[0..4], SNAP_MAGIC, .little);
    std.mem.writeInt(u32, out[4..8], SNAP_VERSION, .little);
    std.mem.writeInt(u32, out[8..12], snap.frame, .little);
    std.mem.writeInt(u32, out[12..16], c.MEM_SIZE, .little);
    std.mem.writeInt(u64, out[16..24], @import("engine.zig").computeSchemaSig(), .little);
    const s = snap.scalars;
    std.mem.writeInt(u32, out[24..28], s.spawn_denied_total, .little);
    std.mem.writeInt(u32, out[28..32], s.stream_drop_total, .little);
    std.mem.writeInt(u32, out[32..36], s.sram_dirty, .little);
    @memcpy(out[44 .. 44 + c.MEM_SIZE], snap.mem[0..]);
    if (extra_n != 0) {
        if (phys3d.writeSnapshot(out[44 + c.MEM_SIZE ..]) != extra_n) return error.BadSize;
    }
    return out;
}

pub const DeserError = error{ BadMagic, BadVersion, BadSize, BadSchema };

/// One step of the save-state migration chain. `migrate` receives an image
/// laid out for version `from` and returns an image laid out for version
/// `to`, preserving: the magic, the frame number, the schema sig, the
/// scalars and the state bytes (semantics — offsets may change freely).
pub const SnapMigration = struct {
    from: u32,
    to: u32,
    migrate: *const fn (alloc: std.mem.Allocator, image: []const u8) anyerror![]u8,
};

/// Registered migrations, ascending. A loadable file must be at most
/// SNAP_VERSION old and every gap on its path to native must have a step
/// registered here. Empty today; the P24 plane split registers v1 -> v2.
pub const SNAP_MIGRATIONS: []const SnapMigration = &.{};

/// Walk `image` up the chain until it reaches `native`. Returns null when
/// the image already IS native — the zero-alloc fast path every load takes
/// while the chain is empty (history seek / GGPO rollback hot paths).
/// Returns an owned slice the caller must free when migrations ran.
/// BadVersion = file from a future engine, or a missing chain step.
pub fn walkMigrations(
    alloc: std.mem.Allocator,
    chain: []const SnapMigration,
    native: u32,
    image: []const u8,
) DeserError!?[]u8 {
    if (image.len < 44) return DeserError.BadMagic;
    if (std.mem.readInt(u32, image[0..4], .little) != SNAP_MAGIC) return DeserError.BadMagic;
    const ver = std.mem.readInt(u32, image[4..8], .little);
    if (ver == native) return null;
    if (ver > native) return DeserError.BadVersion; // future engine wrote this
    var cur: []const u8 = image;
    var owned: ?[]u8 = null;
    errdefer if (owned) |o| alloc.free(o);
    var v = ver;
    while (v != native) {
        var found: ?SnapMigration = null;
        for (chain) |m| {
            if (m.from == v) {
                found = m;
                break;
            }
        }
        const step = found orelse return DeserError.BadVersion; // gap in the chain
        const next = step.migrate(alloc, cur) catch return DeserError.BadVersion;
        if (owned) |o| alloc.free(o);
        owned = next;
        cur = next;
        v = step.to;
    }
    return owned;
}

/// Parse + restore a NATIVE-version image (the v1 layout: 44B header +
/// MEM_SIZE state bytes). Public so migration tests drive it directly;
/// when the plane split bumps SNAP_VERSION this becomes the v2 parser and
/// the v1->v2 step feeds it.
pub fn parseAndRestore(image: []const u8) DeserError!u32 {
    if (image.len < 44) return DeserError.BadMagic;
    if (std.mem.readInt(u32, image[0..4], .little) != SNAP_MAGIC) return DeserError.BadMagic;
    if (std.mem.readInt(u32, image[4..8], .little) != SNAP_VERSION) return DeserError.BadVersion;
    const frame = std.mem.readInt(u32, image[8..12], .little);
    const mem_size = std.mem.readInt(u32, image[12..16], .little);
    if (mem_size != c.MEM_SIZE or image.len < 44 + mem_size) return DeserError.BadSize;
    // G0.3 schema gate: the restore is a BLIND memcpy, so the sig is the
    // only defense. A save-state from a different cartridge (or from before
    // a layout-changing hot-swap) is uninterpretable bytes for THIS memory
    // map — before this check it loaded silently as corrupt state.
    const sig = std.mem.readInt(u64, image[16..24], .little);
    if (sig != @import("engine.zig").computeSchemaSig()) return DeserError.BadSchema;
    const s = Scalars{
        .spawn_denied_total = std.mem.readInt(u32, image[24..28], .little),
        .stream_drop_total = std.mem.readInt(u32, image[28..32], .little),
        .sram_dirty = std.mem.readInt(u32, image[32..36], .little),
    };
    @memcpy(c.mem[0..], image[44 .. 44 + mem_size]);
    c.invalidateHashAll(); // v25: bulk memcpy is invisible to write tracking
    writeScalars(s);
    const base_len = 44 + mem_size;
    if (image.len > base_len) {
        if (!phys3d.restoreSnapshot(image[base_len..])) return DeserError.BadSize;
    }
    vm.resetVm();
    drawlist.invalidate(); // v27: same restore contract as Snapshot.restore
    @import("present.zig").clearTileHashes(); // v88 T1: same rewind law
    return frame;
}

/// Slice 2: current LSA1 image size (header + memory + optional physics trailer).
pub fn imageSize() usize {
    return 44 + @as(usize, c.MEM_SIZE) + phys3d.snapshotSize();
}

/// Current size of the optional physics trailer (0 for non-physics carts).
pub fn extraSize() usize {
    return phys3d.snapshotSize();
}

/// Write the optional physics trailer after the 44 + MEM_SIZE image bytes.
pub fn writeExtra(dst: []u8) usize {
    return phys3d.writeSnapshot(dst);
}

/// Load any LSA image the migration chain can bring home. The fast path
/// (native file, empty chain) allocates nothing.
pub fn deserializeInto(image: []const u8) DeserError!u32 {
    const owned = try walkMigrations(std.heap.page_allocator, SNAP_MIGRATIONS, SNAP_VERSION, image);
    defer if (owned) |o| std.heap.page_allocator.free(o);
    return parseAndRestore(owned orelse image);
}
