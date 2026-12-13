//! v90 PHASE 1 step A — the runtime LayoutTable.
//!
//! The engine's flat map is COMPTIME-derived from the build profile
//! (`core.zig` + `engine_config.zig`). This module gives the same map a
//! runtime shape: named regions with exact base/length pairs, so a later
//! step can compute them from the `.libyte` header capacities instead of
//! the profile constants, and the SimArena/OutArena split has one table to
//! carve.
//!
//! STATUS: additive. Nothing in the engine consumes this table yet — the
//! loader wiring lands only with the engine suites restored (they are absent
//! from this zip; see WORKLOG.md). `legacyDefault()` is therefore pinned to
//! the current constants by a comptime block: if `core.zig`'s map moves, this
//! module fails to compile rather than silently drifting.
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

pub fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf2_9ce4_8422_2325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x0000_0100_0000_01b3;
    }
    return h;
}

pub const LayoutTable = struct {
    /// the whole flat image (`c.mem`)
    mem_size: u32,
    /// the capacities this table was derived from
    params: Params,

    // ---- simulation regions (candidates for the hashed SimArena) ----
    globals: Region,
    entities: Region,
    arrays: Region,
    pools: Region,
    audio_triggers: Region,

    // ---- transient output regions (candidates for the OutArena) ----
    code: Region,
    extra: Region,
    stream: Region,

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
            .arrays = .{ .base = c.ADDR_GARR, .len = c.GARR_BYTES + c.EARR_BYTES },
            .pools = .{ .base = c.ADDR_POOLPLANE, .len = c.MEM_SIZE - c.ADDR_POOLPLANE },
            .audio_triggers = .{ .base = c.ADDR_AUDIO, .len = c.AUDIO_BYTES },
            .code = .{ .base = c.ADDR_CODE, .len = c.MAX_INSTR * c.INSTR_SIZE },
            .extra = .{ .base = c.ADDR_EXTRA, .len = c.EXTRA_BYTES },
            .stream = .{ .base = c.ADDR_STREAM, .len = 4 + c.MAX_VERTS * 14 },
        };
    }

    /// The named regions, in address order (for overlap proofs).
    pub fn regions(self: *const LayoutTable) [8]Region {
        return .{
            self.globals, self.entities, self.code, self.extra, self.stream,
            self.audio_triggers, self.arrays, self.pools,
        };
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
}
