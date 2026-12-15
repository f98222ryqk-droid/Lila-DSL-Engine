//! v90 PHASE 1 step A — the runtime LayoutTable.
//!
//! The engine's flat map is COMPTIME-derived from the build profile
//! (`core.zig` + `engine_config.zig`). This module gives the same map a
//! runtime shape: named regions with exact base/length pairs, so a later
//! step can compute them from the `.libyte` header capacities instead of
//! the profile constants, and the SimArena/OutArena split has one table to
//! carve.
//!
//! STATUS: live. The loader publishes `current` on every boot, every
//! entity/arrays/globals/audio/pools read site goes through `addr()` /
//! `len()`, and `engine.sceneParentOf` reads `current.parent_ids`.
//! `legacyDefault()` is pinned to the current constants by a comptime block:
//! if `core.zig`'s map moves, this module fails to compile rather than
//! silently drifting.
//!
//! THE HARD RULE (Phase 1): for existing carts the state hash and the
//! snapshot bytes must not change. This file only READS the map, so the rule
//! holds by construction for this step.

const std = @import("std");
const cfg = @import("engine_config.zig");
const c = @import("core.zig");

pub const Region = struct {
    base: u32,
    len: u32,

    pub fn end(self: Region) u32 {
        return self.base +| self.len;
    }

    pub fn overlaps(self: Region, other: Region) bool {
        return self.base < other.end() and other.base < self.end();
    }
};

/// Serialized ABI-5 schema signature inputs: the capacities a cartridge's
/// layout depends on. FNV-1a 64 — the same hash the compiler stamps
/// (`lib.rs :: fnv1a64`) and the AOT install guard compares.
pub const Params = struct {
    mem_size: u32,
    n_types: u32,
    ent_per_type: u32,
    max_verts: u32,
    max_instr: u32,
    max_sprites: u32,
    max_texts: u32,
    max_anims: u32,
    max_fns: u32,
    max_pool: u32,
    max_tracks: u32,
    max_sfx: u32,

    pub fn fromProfile() Params {
        return .{
            .mem_size = c.MEM_SIZE,
            .n_types = c.MAX_TYPES,
            .ent_per_type = c.MAX_ENT,
            .max_verts = c.MAX_VERTS,
            .max_instr = c.MAX_INSTR,
            .max_sprites = c.MAX_SPRITES,
            .max_texts = c.MAX_TEXTS,
            .max_anims = c.MAX_ANIMS,
            .max_fns = c.MAX_FNS,
            .max_pool = c.MAX_POOL,
            .max_tracks = c.MAX_TRACKS,
            .max_sfx = c.MAX_SFX,
        };
    }
};

/// One copy of the hash: core.zig's. A second implementation is a lockstep
/// surface waiting to drift.
pub const fnv1a64 = c.fnv1a64;

pub const LayoutTable = struct {
    /// the whole flat image (`c.mem`)
    mem_size: u32,
    /// the capacities this table was derived from
    params: Params,

    // ---- simulation regions (candidates for the hashed SimArena) ----
    globals: Region,
    entities: Region,

    // ---- v93 slice 1: the entity sub-planes ----
    // Each of the four is its own region, so a per-plane base can move
    // without the composite `entities` span changing. They overlap
    // `entities`, so they stay out of `regions()` (the overlap proof).
    meta: Region,
    dense: Region,
    cold: Region,
    coldgen: Region,

    arrays: Region,
    /// the two halves of `arrays` (global plane, then entity plane)
    garr: Region,
    earr: Region,
    pools: Region,
    audio_triggers: Region,

    // ---- transient output regions: the OutArena (v93 slice 2) ----
    code: Region,
    extra: Region,
    stream: Region,
    /// v93 slice 2: the two sections that have no home in `c.mem`. They are
    /// ZERO-LENGTH in the legacy map (no byte moves); `out_arena.zig`
    /// publishes their real base/length here when it reserves them.
    spatial_grid: Region = .{ .base = 0, .len = 0 },
    transients: Region = .{ .base = 0, .len = 0 },

    /// v92 PHASE 6.2: the scene-tree parent index plane, one u16 per
    /// (type, slot), 0 = root. It sits in the 16 KB alignment pad between
    /// `entities.end()` and `code.base` (exactly MAX_TYPES*MAX_ENT*2), so
    /// NO existing base or length moves and MEM_SIZE stays 8 MB.
    parent_ids: Region,

    /// The analytic drawq plane's arena (v93 render slice: OUTSIDE c.mem).
    /// base stays 0 — the memory is an OutArena reservation, not an image
    /// offset. `len` is published when the section is reserved.
    drawq: Region,
    /// B1 texture atlas: 512x512 RGBA8 (1 MiB), reserved on demand outside
    /// c.mem. base stays 0; len is published by the OutArena.
    atlas: Region = .{ .base = 0, .len = 0 },
    /// Slice C1 runtime string buffer: 64 rows x 49 B = 3,136 B outside
    /// c.mem, reserved in the OutArena on engine.init.
    strings: Region = .{ .base = 0, .len = 0 },

    /// The current profile's map, base-for-base. Pinned below at comptime.
    pub fn legacyDefault() LayoutTable {
        return .{
            .mem_size = c.MEM_SIZE,
            .params = Params.fromProfile(),
            .globals = .{ .base = c.ADDR_GLOBALS, .len = c.GLOBALS_BYTES },
            // meta + dense + cold + cold-gen: the exact span before the
            // 64 KB code alignment padding
            .entities = .{
                .base = c.ADDR_META,
                .len = (c.ADDR_COLDGEN + c.MAX_TYPES * c.MAX_ENT * 2) - c.ADDR_META,
            },
            .meta = .{ .base = c.ADDR_META, .len = c.MAX_TYPES * c.META_STRIDE },
            .dense = .{ .base = c.ADDR_DENSE, .len = c.MAX_TYPES * c.DENSE_TYPE_STRIDE },
            .cold = .{ .base = c.ADDR_COLD, .len = c.MAX_TYPES * c.COLD_TYPE_STRIDE },
            .coldgen = .{ .base = c.ADDR_COLDGEN, .len = c.MAX_TYPES * c.MAX_ENT * 2 },
            .arrays = .{ .base = c.ADDR_GARR, .len = c.GARR_BYTES + c.EARR_BYTES },
            .garr = .{ .base = c.ADDR_GARR, .len = c.GARR_BYTES },
            .earr = .{ .base = c.ADDR_EARR, .len = c.EARR_BYTES },
            .pools = .{ .base = c.ADDR_POOLPLANE, .len = c.MEM_SIZE - c.ADDR_POOLPLANE },
            .audio_triggers = .{ .base = c.ADDR_AUDIO, .len = c.AUDIO_BYTES },
            .code = .{ .base = c.ADDR_CODE, .len = c.MAX_INSTR * c.INSTR_SIZE },
            .extra = .{ .base = c.ADDR_EXTRA, .len = c.EXTRA_BYTES },
            .stream = .{ .base = c.ADDR_STREAM, .len = 4 + c.MAX_VERTS * 14 },
            .parent_ids = .{
                .base = c.ADDR_COLDGEN + c.MAX_TYPES * c.MAX_ENT * 2,
                .len = c.MAX_TYPES * c.MAX_ENT * 2,
            },
            .drawq = .{ .base = 0, .len = 0 },
            .atlas = .{ .base = 0, .len = 0 },
            .strings = .{ .base = 0, .len = 0 },
        };
    }

    /// The named regions, in address order (for overlap proofs).
    pub fn regions(self: *const LayoutTable) [9]Region {
        return .{
            self.globals, self.entities, self.parent_ids, self.code, self.extra,
            self.stream, self.audio_triggers, self.arrays, self.pools,
        };
    }

    /// The 64-byte cache-line contract for a DYNAMIC table: every region
    /// base and every per-type SoA column start lands on a line, so a scan
    /// over one type never shares a line with a foreign type. The legacy map
    /// already satisfies it (`core.zig`'s comptime block); a from-cart table
    /// must pass this before it is installed. `legacyDefault()` is NOT
    /// realigned by any of this — its offsets stay byte-identical.
    pub fn aligned(self: *const LayoutTable) bool {
        const rows = [_]Region{
            self.globals, self.meta, self.dense, self.cold, self.coldgen,
            self.code, self.extra, self.stream, self.audio_triggers,
            self.garr, self.earr, self.pools,
        };
        for (rows) |r| {
            if (r.base % 64 != 0) return false;
        }
        // per-type column strides: a column is one type's plane start
        if (c.META_STRIDE % 64 != 0) return false;
        if (c.DENSE_TYPE_STRIDE % 64 != 0) return false;
        if (c.COLD_TYPE_STRIDE % 64 != 0) return false;
        if ((c.MAX_ENT * 2) % 64 != 0) return false;
        return true;
    }

    /// True when every region lies inside the flat image.
    pub fn fits(self: *const LayoutTable) bool {
        for (self.regions()) |r| {
            if (r.base > self.mem_size) return false;
            if (r.len > self.mem_size - r.base) return false;
        }
        return true;
    }

    /// ABI-5 schema signature over the capacities. Two carts that would
    /// address memory differently cannot share a signature; the hotSwap
    /// guard will compare this before preserving entity/globals state.
    pub fn schemaSig(self: *const LayoutTable) u64 {
        var buf: [Params_fmt_bytes]u8 = undefined;
        const p = self.params;
        const fields = [_]u32{
            p.mem_size, p.n_types, p.ent_per_type, p.max_verts,
            p.max_instr, p.max_sprites, p.max_texts, p.max_anims,
            p.max_fns, p.max_pool, p.max_tracks, p.max_sfx,
        };
        var w: usize = 0;
        for (fields) |v| {
            std.mem.writeInt(u32, buf[w..][0..4], v, .little);
            w += 4;
        }
        return fnv1a64(buf[0..w]);
    }
};

const Params_fmt_bytes = @sizeOf(Params) * 4;

/// The LIVE table, published by `loader.load` on every boot (read-only
/// metadata: nothing indexes memory through it yet, so the state hash and
/// the snapshot bytes cannot move).
pub var current: LayoutTable = LayoutTable.legacyDefault();

// ---- comptime SPANS the engine keeps as static backup buffers ----
// The three `engine.zig` hot-swap buffers are sized at comptime (bss). These
// are SIZES, not read sites: the bases they start from come from `addr()` at
// run time, so a moved region still backs up the same span.
pub const PAGE0_BYTES: u32 = c.ADDR_META;
pub const ENTITY_BACKUP_LEN: u32 = c.ADDR_CODE - c.ADDR_META;
pub const DATA_TAIL_LEN: u32 = c.MEM_SIZE - c.ADDR_GARR;

/// v92 PHASE 6.2 — the parent_ids cell format.
/// One u16 per (type, slot): 0 = root, otherwise ((type << 9) | slot) + 1.
/// 16 types x 512 slots = 8192 values, so the +1 bias fits u16 and keeps
/// 0 free for "root" exactly as the row contract says.
pub const ParentIdx = struct {
    pub const ROOT: u16 = 0;
    pub fn pack(t: u32, slot: u32) u16 {
        return @intCast(((t << 9) | (slot & 511)) + 1);
    }
    pub fn typeOf(v: u16) u32 {
        return (@as(u32, v) - 1) >> 9;
    }
    pub fn slotOf(v: u16) u32 {
        return (@as(u32, v) - 1) & 511;
    }
    pub fn isRoot(v: u16) bool {
        return v == ROOT;
    }
};

pub const RegionId = enum {
    globals, entities, arrays, pools, audio_triggers, code, extra, stream,
    meta, dense, cold, coldgen, garr, earr, spatial_grid, transients,
};

/// The base address of a region, read from the LIVE table at RUN TIME.
/// `current` is a `var`, so this is a load, not a constant — the first
/// region to use it (`audio_triggers`) can move without touching a constant.
pub fn addr(id: RegionId) u32 {
    return switch (id) {
        .globals => current.globals.base,
        .entities => current.entities.base,
        .arrays => current.arrays.base,
        .pools => current.pools.base,
        .audio_triggers => current.audio_triggers.base,
        .code => current.code.base,
        .extra => current.extra.base,
        .stream => current.stream.base,
        .meta => current.meta.base,
        .dense => current.dense.base,
        .cold => current.cold.base,
        .coldgen => current.coldgen.base,
        .garr => current.garr.base,
        .earr => current.earr.base,
        .spatial_grid => current.spatial_grid.base,
        .transients => current.transients.base,
    };
}

/// The length of a region, same rule.
pub fn len(id: RegionId) u32 {
    return switch (id) {
        .globals => current.globals.len,
        .entities => current.entities.len,
        .arrays => current.arrays.len,
        .pools => current.pools.len,
        .audio_triggers => current.audio_triggers.len,
        .code => current.code.len,
        .extra => current.extra.len,
        .stream => current.stream.len,
        .meta => current.meta.len,
        .dense => current.dense.len,
        .cold => current.cold.len,
        .coldgen => current.coldgen.len,
        .garr => current.garr.len,
        .earr => current.earr.len,
        .spatial_grid => current.spatial_grid.len,
        .transients => current.transients.len,
    };
}

/// Publish the legacy table. The loader calls this on every successful load;
/// a future from-cart derivation replaces the body, not the call site.
pub fn installLegacy() void {
    current = LayoutTable.legacyDefault();
}

/// v93 slice 3 — a fingerprint of the ACTUAL bases and lengths, so a swap
/// that only moves a region is still detectable (schemaSig covers the
/// capacities, not where they land).
pub fn fingerprint(t: *const LayoutTable) u64 {
    var h = std.hash.Wyhash.init(0x6C61796F); // "layo"
    for (t.regions()) |r| {
        h.update(std.mem.asBytes(&r.base));
        h.update(std.mem.asBytes(&r.len));
    }
    return h.final();
}

/// True when the LIVE table is bit-for-bit the legacy map. Every path that
/// must stay byte-identical for old carts asks this first.
pub fn isLegacy() bool {
    return fingerprint(&current) == fingerprint(&LayoutTable.legacyDefault());
}

/// Swap the live table at runtime (v93 slice 3). Rejects a table that does
/// not fit the image, so a bad swap can never address outside c.mem.
pub fn swapTo(t: LayoutTable) i32 {
    if (!t.fits() or !t.aligned()) return c.ERR_LAYOUT_SWAP;
    current = t;
    return c.ERR_OK;
}

/// Bookkeeping view of the hashed simulation spans, in the order they are
/// HASHED (not the order they are laid out — CODE sits between the cold
/// planes and GARR). Sizes only; the byte-moving carve is deliberately not
/// here yet (see WORKLOG.md: it needs the suite matrix to prove the hash).
pub const SimArena = struct {
    globals: Region,
    entities: Region,
    arrays: Region,
    pools: Region,
    audio_triggers: Region,

    pub fn from(table: *const LayoutTable) SimArena {
        return .{
            .globals = table.globals,
            .entities = table.entities,
            .arrays = table.arrays,
            .pools = table.pools,
            .audio_triggers = table.audio_triggers,
        };
    }

    /// Bytes in the simulation spans (sum, not span — the map is not one run).
    pub fn used(self: SimArena) u32 {
        return self.globals.len +| self.entities.len +| self.arrays.len +|
            self.pools.len +| self.audio_triggers.len;
    }

    /// One past the highest simulation byte.
    pub fn top(self: SimArena) u32 {
        return @max(@max(self.globals.end(), self.entities.end()), @max(self.arrays.end(), @max(self.pools.end(), self.audio_triggers.end())));
    }

    /// True when every region is inside `mem_size` (the admission check a
    /// future bump allocator will run before it carves).
    pub fn fits(self: SimArena, mem_size: u32) bool {
        return self.top() <= mem_size;
    }
};

/// v93 slice 2 — the OutArena: five sections that are NOT simulation state.
/// Base and length live in `LayoutTable`; every access asks the table
/// (`addr()` / `len()`), never a constant. Used bytes are reported by the
/// section owner (see `usedOf`), because only it knows the live cursor.
pub const Section = enum { code, extra, stream, spatial_grid, transients, drawq, atlas, strings };

pub const OutArena = struct {
    code: Region,
    extra: Region,
    stream: Region,
    spatial_grid: Region,
    transients: Region,
    drawq: Region,
    atlas: Region,
    strings: Region,

    pub fn from(table: *const LayoutTable) OutArena {
        return .{
            .code = table.code,
            .extra = table.extra,
            .stream = table.stream,
            .spatial_grid = table.spatial_grid,
            .transients = table.transients,
            .drawq = table.drawq,
            .atlas = table.atlas,
            .strings = table.strings,
        };
    }

    pub fn region(self: OutArena, s: Section) Region {
        return switch (s) {
            .code => self.code,
            .extra => self.extra,
            .stream => self.stream,
            .spatial_grid => self.spatial_grid,
            .transients => self.transients,
            .drawq => self.drawq,
            .atlas => self.atlas,
            .strings => self.strings,
        };
    }

    pub fn budget(self: OutArena) u32 {
        return self.code.len +| self.extra.len +| self.stream.len +|
            self.spatial_grid.len +| self.transients.len +| self.drawq.len +|
            self.atlas.len +| self.strings.len;
    }
};

// ---- comptime pin: legacyDefault() IS the current map, base for base ----
comptime {
    const t = LayoutTable.legacyDefault();
    if (t.globals.base != c.ADDR_GLOBALS) @compileError("layout: globals base drifted");
    if (t.entities.base != c.ADDR_META) @compileError("layout: entity base drifted");
    if (t.entities.end() != c.ADDR_COLDGEN + c.MAX_TYPES * c.MAX_ENT * 2)
        @compileError("layout: entity region end drifted");
    if (t.code.base != c.ADDR_CODE) @compileError("layout: code base drifted");
    if (t.code.len != c.MAX_INSTR * c.INSTR_SIZE) @compileError("layout: code length drifted");
    if (t.extra.base != c.ADDR_EXTRA) @compileError("layout: extra base drifted");
    if (t.stream.base != c.ADDR_STREAM) @compileError("layout: stream base drifted");
    if (t.arrays.base != c.ADDR_GARR) @compileError("layout: array plane base drifted");
    if (t.pools.base != c.ADDR_POOLPLANE) @compileError("layout: pool plane base drifted");
    if (t.audio_triggers.base != c.ADDR_AUDIO) @compileError("layout: audio base drifted");
    if (t.mem_size != c.MEM_SIZE) @compileError("layout: mem size drifted");
    // v93 slice 1: the entity sub-planes, base for base
    if (t.meta.base != c.ADDR_META) @compileError("layout: meta base drifted");
    if (t.dense.base != c.ADDR_DENSE) @compileError("layout: dense base drifted");
    if (t.cold.base != c.ADDR_COLD) @compileError("layout: cold base drifted");
    if (t.coldgen.base != c.ADDR_COLDGEN) @compileError("layout: coldgen base drifted");
    if (t.dense.len != c.MAX_TYPES * c.DENSE_TYPE_STRIDE) @compileError("layout: dense len drifted");
    if (t.cold.len != c.MAX_TYPES * c.COLD_TYPE_STRIDE) @compileError("layout: cold len drifted");
    if (t.garr.base != c.ADDR_GARR) @compileError("layout: garr base drifted");
    if (t.earr.base != c.ADDR_EARR) @compileError("layout: earr base drifted");
    if (t.garr.end() != t.earr.base) @compileError("layout: array halves are not adjacent");
    if (t.garr.len + t.earr.len != t.arrays.len) @compileError("layout: array span drifted");
    if (!t.aligned()) @compileError("layout: legacy map is not 64-byte aligned");
    // v93 slice 2: the OutArena sections are the same spans, five names.
    const oa = OutArena.from(&t);
    if (oa.code.base != c.ADDR_CODE) @compileError("layout: OutArena CODE drifted");
    if (oa.extra.base != c.ADDR_EXTRA) @compileError("layout: OutArena EXTRA drifted");
    if (oa.stream.base != c.ADDR_STREAM) @compileError("layout: OutArena STREAM drifted");
    if (oa.spatial_grid.len != 0 or oa.transients.len != 0)
        @compileError("layout: the reserved OutArena sections must start empty");
}
