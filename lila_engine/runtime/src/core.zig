//! LILA runtime core: config-derived flat memory map, Q24.8 fixed-point,
//! comptime trig LUTs (CTFE), and shared constants. Pure data + functions —
//! no std.Io, no allocation — identical code paths on native and
//! wasm32-freestanding.

const std = @import("std");
const cfg = @import("engine_config.zig");

// ---------------- memory map (comptime-derived, per docs/SPEC.md) ----------------
// The map is GENERATED from the build profile (engine_config.zig) at comptime:
// regions grow with their pools, anchors are preserved at the default profile,
// and the total size is asserted to fit. Default profile = byte-identical to
// the fixed v1 map (see test "default map matches v1 layout" in test_map.zig).

fn alignUp(v: u32, a: u32) u32 {
    return (v + a - 1) & ~(a - 1);
}

pub const MEM_SIZE: u32 = cfg.MEM_MB * 1024 * 1024;

pub const ADDR_INPUT: u32 = 0x0000; // u32 bitmask, written by host
pub const ADDR_FRAME: u32 = 0x0004; // u32 frame counter
pub const ADDR_RAND: u32 = 0x0008; // u32 LCG state
pub const ADDR_SCENE: u32 = 0x000C; // u32 scene domain pos + 1 (0 = none)

// v17 INPUT EDGE REGISTERS (page 0, snapshot/rewind-safe). Written by the
// engine at the top of frame() ONLY when the loaded game contains an
// OP_KEY_EDGE opcode (c.uses_edges — set by the loader): a legacy game's
// bytes 0x10..0x1C stay zero forever, so its hash chain and recorded movies
// replay bit-identically on the new runtime. First frame after init reads
// every held key as "pressed" (prev starts 0) — the standard convention.
pub const ADDR_INPUT_PREV: u32 = 0x0010; // u32 bitmask from the previous frame
pub const ADDR_INPUT_PRESS: u32 = 0x0014; // u32 rising edge  (input & ~prev)
pub const ADDR_INPUT_REL: u32 = 0x0018;  // u32 falling edge (~input & prev)
/// set by the loader when the decoded stream contains OP_KEY_EDGE
pub var uses_edges: bool = false;

pub const ADDR_SHAKE: u32 = 0x0050; // u32 screen-shake amplitude (px), decays per frame

// v7: camera registers (Q24.8 world-space viewport CENTER, clamped to the
// world by OP_CAMERA). Render subtracts them from world-layer draws; the
// starfield parallaxes against them. cam = 0 keeps v1 screen-space behavior
// for games that never call camera().
pub const ADDR_CAM_X: u32 = 0x0054;
pub const ADDR_CAM_Y: u32 = 0x0058;

// ---------------- v11: 3D camera + projection stash (page 0) ----------------
// All inside 0x00..0xFF so hot-swap page-0 backup captures them (state
// continuity) and the rewind/rollback 2MB memcpy covers them automatically.
pub const ADDR_CAM3_X: u32 = 0x005C;     // Q24.8 world position
pub const ADDR_CAM3_Y: u32 = 0x0060;
pub const ADDR_CAM3_Z: u32 = 0x0064;
pub const ADDR_CAM3_YAW: u32 = 0x0068;   // ang units (4096 = 360 deg)
pub const ADDR_CAM3_PITCH: u32 = 0x006C; // ang units
pub const ADDR_PROJ_X: u32 = 0x0070;     // last proj3 screen x (Q24.8)
pub const ADDR_PROJ_Y: u32 = 0x0074;     // last proj3 screen y (Q24.8)
pub const ADDR_PROJ_OK: u32 = 0x0078;    // last proj3 ok flag (0/1: in front)

// 3D camera convention (matches the 2D screen convention's handedness):
//   +X right, +Y forward (yaw 0 looks along +Y), +Z up.
// yaw rotates around Z (clockwise seen from above), pitch tilts the forward
// axis up (positive pitch looks up). fov is fixed at 90 degrees:
// focal = half screen width (Q24.8), so scale = focal / view_forward.

// v13: the globals block moved from 0x10 to 0x80. It always ended at 0x50,
// but nothing stopped a game from DECLARING more than 512 bits — the spill
// silently overwrote the engine's own registers (shake 0x50, 2D cam 0x54,
// cam3 0x5C..0x6C, proj stash 0x70..0x7C). The block now spans the reserved
// register-free gap 0x80..0x100 (META base): 128 bytes = 1024 bits, still
// inside PAGE0_BYTES (hot-swap/rewind capture it with the standard memcpy).
// Bytecode field offsets are relative to this base, so old .libyte files
// load unchanged. The checker now rejects overflow loudly (see checker.rs).
pub const ADDR_GLOBALS: u32 = 0x0080; // bit-packed globals block
pub const GLOBALS_BYTES: u32 = 128;

// ---------------- flat memory (the engine buffer; wasm exports it) ----------------

pub var mem: [MEM_SIZE]u8 align(16) = [_]u8{0} ** MEM_SIZE;

// entity meta: per type: gens u16[MAX_ENT] + existence bitmap u64[BM_WORDS]
// meta stride = MAX_ENT*2 + BM_WORDS*8
// v7: MAX_TYPES is a build-profile knob (default 16 = v1 layout).
pub const MAX_TYPES: u32 = cfg.MAX_TYPES;
pub const MAX_ENT: u32 = cfg.MAX_ENT;
pub const BM_WORDS: u32 = (MAX_ENT + 63) / 64; // u64 words in the existence bitmap

pub const ADDR_META: u32 = 0x0100;
pub const META_STRIDE: u32 = MAX_ENT * 2 + BM_WORDS * 8; // gens + bitmap

// dense rows: MAX_TYPES * MAX_ENT slots * 64B (max row 64B).
// v23.7: raised from 32B — a vec4fixed field is 16B on its own (four 32-bit
// lane planes), so an ordinary entity (two vec4 fields + scalars) legitimately
// exceeds the old 32B dense row. MAX_ENT*64 = 32768 stays a multiple of 64,
// so every per-type dense plane keeps its cache-line-aligned base.
pub const ADDR_DENSE: u32 = alignUp(ADDR_META + MAX_TYPES * META_STRIDE, 0x8000);
pub const DENSE_TYPE_STRIDE: u32 = MAX_ENT * 64; // max row 64B

// ---- cache-line alignment contract (v8 subsystem 1, memory topology) ----
// Every entity row plane begins on a 64-byte L1 line boundary:
//   - ADDR_DENSE is aligned to 32KB (well past one cache line),
//   - DENSE_TYPE_STRIDE = MAX_ENT*64 = 32768 is a multiple of 64, so every
//     per-type dense plane starts line-aligned — a scan loop over one type
//     never shares a cache line with a foreign type's rows,
//   - cold planes ride the same multiples.
// opt::soa re-proves the per-type row geometry in the Zig manifest at engine
// build time; this block proves the FLAT MEMORY MAP can never drift from the
// contract. If any constant above changes, the engine refuses to compile.
comptime {
    if (ADDR_DENSE % 64 != 0) @compileError("dense plane base not 64B cache-line aligned");
    if (DENSE_TYPE_STRIDE % 64 != 0) @compileError("dense type stride not 64B aligned");
    if (ADDR_COLD % 64 != 0) @compileError("cold plane base not 64B aligned");
    if (COLD_TYPE_STRIDE % 64 != 0) @compileError("cold type stride not 64B aligned");
}

// cold rows: MAX_TYPES * MAX_ENT * 16 (max cold row 16B — a cold vec4fixed
// field is 16B; v23.7 raised the cap from 8B)
pub const ADDR_COLD: u32 = ADDR_DENSE + MAX_TYPES * DENSE_TYPE_STRIDE;
pub const COLD_TYPE_STRIDE: u32 = MAX_ENT * 16;

// cold side-table gens: MAX_TYPES * MAX_ENT * 2
pub const ADDR_COLDGEN: u32 = ADDR_COLD + MAX_TYPES * COLD_TYPE_STRIDE;

// v1.0 S1: CODE and EXTRA moved permanently out of c.mem into the OutArena
// (out_arena.zig). The map compacts: TF_BASE follows parent_ids directly.
pub const MAX_INSTR: u32 = cfg.MAX_INSTR;
pub const INSTR_SIZE: u32 = 20; // op u16, pad u16, a,b,c i32, extra_off u32
// spawn tf-list pool: worst case 1 u16 per instruction
pub const EXTRA_BYTES: u32 = MAX_INSTR * 2;

// typed-field registry: MAX_TF * 16B
pub const ADDR_PARENT_IDS: u32 = ADDR_COLDGEN + MAX_TYPES * MAX_ENT * 2;
pub const PARENT_IDS_BYTES: u32 = MAX_TYPES * MAX_ENT * 2;
pub const TF_BASE: u32 = ADDR_PARENT_IDS + PARENT_IDS_BYTES;
pub const MAX_TF: u32 = 512;
pub const TF_SIZE: u32 = 16;

// entity schemas: MAX_TYPES * 6B, then integration pairs MAX_TYPES * 84B
pub const ENT_SCHEMA_BASE: u32 = TF_BASE + MAX_TF * TF_SIZE;
pub const INTEG_BASE: u32 = alignUp(ENT_SCHEMA_BASE + MAX_TYPES * 6, 0x200);
pub const INTEG_STRIDE: u32 = 84; // n u8 + pad[3] + 8 pairs × 10B

// fn records: MAX_FNS * 16B
pub const ADDR_FNS: u32 = alignUp(INTEG_BASE + MAX_TYPES * INTEG_STRIDE, 0x1000);
pub const MAX_FNS: u32 = cfg.MAX_FNS;
pub const FN_SIZE: u32 = 16; // kind u8, entity u8, nparams u8, nlocals u8, start u32, len u32, pad u32

// dispatch tables: MAX_TABLES * 256 * 2
pub const ADDR_TABLES: u32 = alignUp(ADDR_FNS + MAX_FNS * FN_SIZE, 0x1000);
pub const MAX_TABLES: u32 = 8;
pub const TABLE_SLOTS: u32 = 256; // key -> fn u16
pub const TABLE_STRIDE: u32 = TABLE_SLOTS * 2;

// v55 WIDE DISPATCH (wire v15): the module-side sparse plane for keys above
// 255 (and a table's entries past the legacy 255). The direct-map above is
// FROZEN — its flat-memory address and 256-slot stride are banked-hash
// territory (moving or growing it inside c.mem would break every recorded
// state hash), so the wide keys live OUTSIDE c.mem in engine module state,
// the texmap/asset doctrine: never hashed, never snapshotted, never rolled
// back. Loader-fed at cart load; host-grown at runtime (lila_table_set —
// the audit 26.4 "runtime-resizable" surface). Lookup is a binary search
// over the per-table sorted key array. 0xFFFF is the UNMAPPED sentinel —
// unreachable as a fn index (the wire's fn count is u16 and every profile
// caps MAX_FNS far below), so a wide miss is distinguishable from fn 0.
pub const MAX_WIDE_TBL: u32 = cfg.MAX_WIDE_TBL;
pub const TBL_MISS: u16 = 0xFFFF;
pub var tbl_wide_n: [MAX_TABLES]u16 = [_]u16{0} ** MAX_TABLES;
pub var tbl_wide_keys: [MAX_TABLES][MAX_WIDE_TBL]u16 = [_][MAX_WIDE_TBL]u16{[_]u16{0} ** MAX_WIDE_TBL} ** MAX_TABLES;
// v69 ZERO-INIT DOCTRINE: the TBL_MISS fill here was 4KB of literal shipped
// .data bytes, and provably dead — every reader is bounded by tbl_wide_n[t]
// (tblWideLookup's binary search spans [0, n); tblWideInsert shifts and
// writes within [0, n]); entries at or beyond n are unreachable. The
// loader/host write [0..n) before any lookup can see them.
pub var tbl_wide_fns: [MAX_TABLES][MAX_WIDE_TBL]u16 = [_][MAX_WIDE_TBL]u16{[_]u16{0} ** MAX_WIDE_TBL} ** MAX_TABLES;
/// v55 diagnostic: dispatch calls on an unmapped WIDE key (skipped, not
/// fired). The pool_denied_total pattern — host-readable, never hashed,
/// reset at load. The NARROW miss law stays "call fn 0" (the legacy
/// zero-fill, frozen: pre-filling the hashed direct-map with sentinels
/// would break every banked state hash).
pub var tbl_miss_total: u32 = 0;

// v56 LOCALE VARIANTS (wire v16): the module-side loc plane — the
// "loc-ready text table keyed by handle" the audit's 26.4 line names.
// Locale 0 IS the texts section in c.mem (ADDR_TEXTS — the un-suffixed
// default AND the fallback: every handle resolves at every locale); the
// per-locale OVERRIDES live here, OUTSIDE c.mem in engine module state —
// the texmap/asset/wide-dispatch doctrine: never hashed, never
// snapshotted, never rolled back. A locale switch must not move a state
// hash through the texts region; only the legitimately-hashed vertex
// stream a different string draws (locale is presentation, not
// simulation — the v29 texmap class). Row shape mirrors ADDR_TEXTS
// exactly: [len u8][bytes .. TEXT_STRIDE) with the same 62-byte clamp,
// so the draw-site resolution reads either plane through one code shape.
// Loader-fed at cart load; host-selected at runtime (lila_loc_set).
pub const MAX_LOCALES: u32 = cfg.MAX_LOCALES;
pub var loc_active: u8 = 0;
/// the cart's declared locale count (1 = locale 0 only, no trailer).
/// Locale 0 always exists; n_locales-1 is the highest declared id.
pub var n_locales: u8 = 0;
pub var loc_texts: [MAX_LOCALES][MAX_TEXTS][TEXT_STRIDE]u8 =
    [_][MAX_TEXTS][TEXT_STRIDE]u8{[_][TEXT_STRIDE]u8{[_]u8{0} ** TEXT_STRIDE} ** MAX_TEXTS} ** MAX_LOCALES;

pub fn locReset() void {
    // every load: the plane, the selection, and the count all fall — a
    // previous cart's variants surviving a reload would silently override
    // the new cart's strings (the v29 texmap / v55 stale-dispatch class).
    loc_active = 0;
    n_locales = 0;
    // the plane's element type is a row, not an int — clear the BYTES
    @memset(std.mem.sliceAsBytes(&loc_texts), 0);
}

pub fn tblWideReset() void {
    // v69: counts-only. The [0..n) entries were the only reachable ones and
    // n falls to 0 here, so every slot becomes unreachable before it can be
    // read again; the wide plane's full-array sentinel re-fill (4KB of
    // writes per load) retired with the static TBL_MISS fill above. The
    // zero static init is safe for the same reason: lookups span [0, n).
    @memset(&tbl_wide_n, 0);
    tbl_miss_total = 0;
}

/// Binary search the sorted key array. TBL_MISS when unmapped.
pub fn tblWideLookup(table: u32, key: u16) u16 {
    const n = tbl_wide_n[table];
    var lo: u32 = 0;
    var hi: u32 = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (tbl_wide_keys[table][mid] == key) return tbl_wide_fns[table][mid];
        if (tbl_wide_keys[table][mid] < key) lo = mid + 1 else hi = mid;
    }
    return TBL_MISS;
}

/// Sorted insert-or-replace (the loader's append path and the host's
/// lila_table_set share it). Returns false when the plane is full — the
/// caller decides the loud code (loader: ERR_LIMIT_TABLES; host API: the
/// same, surfaced to the caller).
pub fn tblWideInsert(table: u32, key: u16, fi: u16) bool {
    const n = tbl_wide_n[table];
    var lo: u32 = 0;
    var hi: u32 = n;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (tbl_wide_keys[table][mid] == key) {
            tbl_wide_fns[table][mid] = fi; // replace in place (host rebind)
            return true;
        }
        if (tbl_wide_keys[table][mid] < key) lo = mid + 1 else hi = mid;
    }
    if (n >= MAX_WIDE_TBL) return false;
    // insert at `lo`, shifting the tail right one slot
    var i: u32 = n;
    while (i > lo) : (i -= 1) {
        tbl_wide_keys[table][i] = tbl_wide_keys[table][i - 1];
        tbl_wide_fns[table][i] = tbl_wide_fns[table][i - 1];
    }
    tbl_wide_keys[table][lo] = key;
    tbl_wide_fns[table][lo] = fi;
    tbl_wide_n[table] = n + 1;
    return true;
}

// scenes: MAX_SCENES * 2, then constant pool MAX_POOL * 4
pub const ADDR_SCENES: u32 = ADDR_TABLES + MAX_TABLES * TABLE_STRIDE;
pub const MAX_SCENES: u32 = 32;

pub const ADDR_POOL: u32 = alignUp(ADDR_SCENES + MAX_SCENES * 2, 0x100);
pub const MAX_POOL: u32 = cfg.MAX_POOL;

// sprites: MAX_SPRITES * 128 verts * 14B
pub const ADDR_SPRITES: u32 = alignUp(ADDR_POOL + MAX_POOL * 4, 0x4000);
pub const MAX_SPRITES: u32 = cfg.MAX_SPRITES;
pub const MAX_SPR_VERTS: u32 = 128; // per sprite
pub const SPRITE_STRIDE: u32 = MAX_SPR_VERTS * 14;

// music: MAX_TRACKS * 1024, then sfx MAX_SFX * 8
pub const ADDR_MUSIC: u32 = ADDR_SPRITES + MAX_SPRITES * SPRITE_STRIDE;
pub const MAX_TRACKS: u32 = cfg.MAX_TRACKS;
pub const MUSIC_STRIDE: u32 = 1024;

pub const ADDR_SFX: u32 = ADDR_MUSIC + MAX_TRACKS * MUSIC_STRIDE;
pub const MAX_SFX: u32 = cfg.MAX_SFX;

// anims: MAX_ANIMS * (4 + 32*20)
pub const ADDR_ANIM: u32 = alignUp(ADDR_SFX + MAX_SFX * 8, 0x400);
pub const MAX_ANIMS: u32 = cfg.MAX_ANIMS;
pub const MAX_SEGS: u32 = 32;
pub const ANIM_STRIDE: u32 = 4 + MAX_SEGS * 20;

// texts: MAX_TEXTS * 64B
pub const ADDR_TEXTS: u32 = alignUp(ADDR_ANIM + MAX_ANIMS * ANIM_STRIDE, 0x1000);
pub const MAX_TEXTS: u32 = cfg.MAX_TEXTS;
pub const TEXT_STRIDE: u32 = 64;

// vertex stream: v1.0 S1 moved permanently to the OutArena (STREAM section).
pub const MAX_VERTS: u32 = cfg.MAX_VERTS;
/// v27: draw-list instance budget (drawlist.zig — the P25 GPU feed)
pub const MAX_INSTANCES: u32 = cfg.MAX_INSTANCES;

// audio subsystem state (follows the mapped regions; no legacy floor)
pub const ADDR_AUDIO: u32 = alignUp(ADDR_TEXTS + MAX_TEXTS * TEXT_STRIDE, 0x10000);
pub const AUDIO_BYTES: u32 = 0x8000;

// v7: battery-backed SRAM — 64 raw 32-bit save slots. Survives engine
// re-init (init skips this range), so hi-scores/progress persist across
// in-game restarts; hosts persist it to localStorage / files.
pub const SRAM_BYTES: u32 = 256;
pub const SRAM_SLOTS: u32 = SRAM_BYTES / 4;
pub const ADDR_SRAM: u32 = alignUp(ADDR_AUDIO + AUDIO_BYTES, 0x100);

// v8 OPTIMIZER tail: FSM bit-plane transition tables (subsystem 5) + fitted
// sfx synthesis programs (subsystem 4). Written ONLY by the v3 loader for
// v3 .libyte files; every v1/v6 anchor above is untouched. Both regions are
// zero on init — kind byte 0 = "no fitted program".
pub const ADDR_FSM: u32 = alignUp(ADDR_SRAM + SRAM_BYTES, 0x100);
pub const MAX_FSM: u32 = 16;
pub const FSM_MAX_STATES: u32 = 16;
// header: atom u16, nstates u8, span u8 — then T[state*span + events] bytes
pub const FSM_STRIDE: u32 = 4 + FSM_MAX_STATES * FSM_MAX_STATES;

// fitted sfx programs, parallel to the ADDR_SFX base records (same sound-
// domain position index). One 28B record per program, all zero when absent:
//   fb+0  kind u8 (0 none, 4 = FM, 5 = additive)
//   fb+4  f0 u16 (Hz)
//   FM:   fb+8 sweep i16 (Hz/s), fb+10 ratio_q4, fb+11 index_q4,
//         fb+12 decay (ticks), fb+13 vol (0..15), fb+14 noise (0..16)
//   ADD:  fb+12 decay, fb+13 vol, fb+15 npart (1..4),
//         fb+16+i*4 (ratio_q6 u8, amp u8, phase u8, pad u8)
pub const ADDR_SFX_FIT: u32 = ADDR_FSM + MAX_FSM * FSM_STRIDE;
pub const SFX_FIT_STRIDE: u32 = 28;

// v10 SUBSYSTEM 10: compile-proven parallel systems. The .libyte ships the
// DISJOINT GROUPS (UpdateEnt fn indices the compiler proved side-effect-free
// and data-disjoint); the engine may run each group's members on concurrent
// workers — bit-identical to any sequential order by the interchange law.
pub const MAX_PAR_GROUPS: u32 = 8;
pub const PAR_MAX_MEMBERS: u32 = 8;
pub var n_par_groups: u32 = 0;
pub var par_groups: [MAX_PAR_GROUPS * PAR_MAX_MEMBERS]u16 = [_]u16{0} ** (MAX_PAR_GROUPS * PAR_MAX_MEMBERS);
pub var par_group_len: [MAX_PAR_GROUPS]u8 = [_]u8{0} ** MAX_PAR_GROUPS;

pub inline fn parMember(g: u32, m: u32) u16 {
    return par_groups[g * PAR_MAX_MEMBERS + m];
}

pub const MAP_END: u32 = ADDR_SFX_FIT + cfg.MAX_SFX * SFX_FIT_STRIDE;
comptime {
    if (MEM_SIZE < MAP_END)
        @compileError("LILA engine profile too small: memory map needs " ++
            "at least " ++ std.fmt.comptimePrint("{d}", .{(MAP_END + 1024 * 1024 - 1) / (1024 * 1024)}) ++
            " MB (profile '" ++ cfg.PROFILE_NAME ++ "' declares " ++
            std.fmt.comptimePrint("{d}", .{cfg.MEM_MB}) ++ " MB)");
}

// ---------------- v26.5: the loaded-image pairing stamp ----------------
// FNV-1a 64 over the raw cart blob, stamped by engine.init/hotSwap the
// moment an image loads. The AOT install guard (lila_aot_install_for_cart)
// refuses a compiled fn table whose compiler stamp differs: fn indices,
// pool layout, and typed-field ids are all image-RELATIVE, so a table built
// for one image must never execute against another. ONE copy of the hash
// now lives here — the compiler's fnv1a64 (lib.rs) and this must stay in
// lockstep (the old runner-local mirror documented the same rule).
pub fn fnv1a64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}
/// Hash of the image the loader last accepted (0 before the first load).
pub var cart_hash: u64 = 0;

// ---------------- v90 PHASE 2: the float store rules ----------------
// Two IEEE edge cases must never reach the hashed simulation arena with
// more than one bit pattern:
//   * -0.0 and +0.0 compare equal but hash differently -> +
//   * a NaN payload is host-dependent -> the quiet 0x7FC00000
// The helper is pure and tested (test_state.zig). SimArena stores do NOT
// route through it yet — that wiring changes bytes for carts that produce
// these values and waits for the store-site audit (see WORKLOG.md).
pub fn canonF32(bits: u32) u32 {
    if (bits == 0x8000_0000) return 0; // -0.0 -> +0.0
    const f: f32 = @bitCast(bits);
    if (f != f) return 0x7FC0_0000; // NaN (any payload) -> the quiet one
    return bits;
}

/// F1: the f64 boundary canonicalizer. Any NaN payload becomes the one
/// canonical quiet NaN 0x7FF8000000000000. Signed zeros are NOT folded for
/// f64 (existing f64 goldens depend on the raw IEEE sign); NaN folding is
/// what the boundary contract requires.
pub fn canonF64(bits: u64) u64 {
    const f: f64 = @bitCast(bits);
    if (f != f) return 0x7FF8_0000_0000_0000;
    return bits;
}

// FTZ/DAZ: Zig compiles IEEE arithmetic by default (fast math is opt-in per
// scope via @setFloatMode, which the fp-rules gate forbids). Since v93 slice 5
// the one module allowed to touch the x86 control register is `fpenv.zig`,
// which clears FTZ (bit 15) and DAZ (bit 6) and restores the old value on
// exit; wasm32 has no such state and needs no lock. `scripts/test_fp_rules.sh`
// enforces all of that by source audit.
pub const FP_RULES_NOTE = "IEEE default; no fast-math, no FTZ/DAZ, no implicit contraction";

// ---------------- v11: ARRAYS ----------------
// Fixed-capacity arrays live in their own planes AFTER the v8 map tail, so
// every v1..v10 anchor is untouched and legacy memory hashes are stable.
//   global arrays: cap*4 bytes each, packed in id order
//   entity arrays: max_live(type) rows of cap*4 bytes, per array
// Cells are raw 32-bit words (the VM value model): one load/store path,
// zero bit-twiddling on the hot path. Width sub-word packing is a future
// optimizer concern, not a runtime one.
pub const MAX_ARRS: u32 = 64;
pub const ADDR_GARR: u32 = alignUp(MAP_END, 0x1000);
pub const GARR_BYTES: u32 = 0x20000; // 128 KB global array plane
pub const ADDR_EARR: u32 = ADDR_GARR + GARR_BYTES;
pub const EARR_BYTES: u32 = 0x40000; // 256 KB entity array plane
comptime {
    if (ADDR_EARR + EARR_BYTES > MEM_SIZE)
        @compileError("arrays planes exceed the memory map: raise mem_mb or shrink garr/earr planes");
}

// ---------------- v20: POOLS — dynamic append-only side tables ----------------
// The C# List<T> / C++ std::vector analog, the LILA way. Each pool occupies
// a region of the image tail INSIDE c.mem:
//     [count u32][gens u16[cap], 4-aligned][field planes: cap * 4 bytes each]
// so snapshots, rewind, the wyhash chain and rollback capture pool state
// with the same flat-image memcpy as everything else. Handles are u32
// (gen<<20 | idx) exactly like entities; stale reads soft-land to 0 and
// stale removes are no-ops. The schema (base/cap/nfields/defaults) is
// loader-written module state — hash-neutral, like the arrays schema.
pub const MAX_POOLS: u32 = 32;
pub const MAX_PFIELDS: u32 = 16;
pub const ADDR_POOLPLANE: u32 = alignUp(ADDR_EARR + EARR_BYTES, 0x1000);
pub const POOLPLANE_BYTES: u32 = MEM_SIZE - ADDR_POOLPLANE;
comptime {
    if (POOLPLANE_BYTES < 256)
        @compileError("pool plane needs room after the arrays planes: raise mem_mb (the v20 memory tier)");
}

// schema written by the loader from the .libyte pool table (id order)
pub var n_pools: u32 = 0;
pub var pool_cap: [MAX_POOLS]u16 = [_]u16{0} ** MAX_POOLS;
pub var pool_nfields: [MAX_POOLS]u8 = [_]u8{0} ** MAX_POOLS;
pub var pool_base: [MAX_POOLS]u32 = [_]u32{0} ** MAX_POOLS;
pub var pool_defaults: [MAX_POOLS][MAX_PFIELDS]i32 =
    [_][MAX_PFIELDS]i32{[_]i32{0} ** MAX_PFIELDS} ** MAX_POOLS;
/// v23.6 (wire v7): per-field width in cells — 1 (scalar) or 2 (f64, the
/// (lo, hi) pair). Derived by the loader from the schema vt tag (5 = f64).
pub var pool_fw: [MAX_POOLS][MAX_PFIELDS]u8 = [_][MAX_PFIELDS]u8{[_]u8{1} ** MAX_PFIELDS} ** MAX_POOLS;
/// v23.6: per-field COLUMN offset in cells within a pool's field plane
/// (prefix sum of pool_fw). f64 fields occupy two consecutive columns.
pub var pool_fcol: [MAX_POOLS][MAX_PFIELDS]u32 = [_][MAX_PFIELDS]u32{[_]u32{0} ** MAX_PFIELDS} ** MAX_POOLS;
/// v23.7 part 3 (wasm ABI 5 / C ABI 6): the schema vt tag per pool field,
/// exactly as shipped in the .libyte pool trailer (0=fixed 1=int 2=bool
/// 3=ang 4=f32 5=f64 7=vec4fixed). pool_fw is derivable from the tag
/// (5→2, 7→4, else 1), but hosts LABEL lanes with the tag, not the width —
/// a lane generator that misreads an f64 plane as an angle was the exact
/// v23.1 typed-field hazard, so the tag rides along verbatim.
/// Hash-neutral module state (the pool_fw class): gameplay never reads it.
pub var pool_fvt: [MAX_POOLS][MAX_PFIELDS]u8 = [_][MAX_PFIELDS]u8{[_]u8{0} ** MAX_PFIELDS} ** MAX_POOLS;

/// push-denial diagnostics counter (module-level, NEVER hashed — adding a
/// hash scalar would fork every legacy chain).
pub var pool_denied_total: u64 = 0;

// ---------------- v20: NAMES (host reflection labels) ----------------
// Parsed from the names trailer (flags bit 5) into a static buffer with
// per-id offset tables. Hash-neutral module state: gameplay never reads
// it, snapshots never carry it, hot-swap re-derives it from the cartridge.
// v69 ZERO-INIT DOCTRINE: the 0xFFFF sentinel fills (2.1KB of shipped .data
// bytes) moved to the LOADER — namesReset() writes 0xFFFF into [0..n_*)
// on every load (bounded, once), so the static arrays can live in BSS.
// This also closes a latent leak the static fill hid: on hot-swap, an id
// whose new-cart name did not fit NAMES_BYTES used to keep the PREVIOUS
// cart's offset (stale label); it now reads 0xFFFF = "no name", the
// same answer a first load gives.
pub const NAMES_BYTES: u32 = 16384;
pub var names_buf: [NAMES_BYTES]u8 = [_]u8{0} ** NAMES_BYTES;
pub var names_len: u32 = 0;
pub var name_ent: [MAX_TYPES]u16 = [_]u16{0} ** MAX_TYPES;
pub var name_tf: [512]u16 = [_]u16{0} ** 512;
pub var name_fn: [MAX_FNS]u16 = [_]u16{0} ** MAX_FNS;
pub var name_pool: [MAX_POOLS]u16 = [_]u16{0} ** MAX_POOLS;
pub var name_pf: [MAX_POOLS][MAX_PFIELDS]u16 =
    [_][MAX_PFIELDS]u16{[_]u16{0} ** MAX_PFIELDS} ** MAX_POOLS;
/// v21: dict names (id order)
pub var name_dict: [MAX_DICTS]u16 = [_]u16{0} ** MAX_DICTS;

/// Per-load sentinel reset: 0xFFFF into every [0..n_*) slot the readers
/// can reach (nameCopy bounds-checks by the same n_* before every array
/// read — the ranges beyond are unreachable). Called by the loader right
/// before the names trailer parse, whether or not the cart carries one:
/// a no-names cart has names_len = 0, so nameCopy's `off >= names_len`
/// guard answers -1 for every id, sentinel or not.
pub fn namesReset() void {
    @memset(name_ent[0..@min(n_entities, MAX_TYPES)], 0xFFFF);
    @memset(name_tf[0..@min(n_tfs, 512)], 0xFFFF);
    @memset(name_fn[0..@min(n_fns, MAX_FNS)], 0xFFFF);
    @memset(name_pool[0..@min(n_pools, MAX_POOLS)], 0xFFFF);
    const np: u32 = @min(n_pools, MAX_POOLS);
    for (0..np) |p| {
        @memset(name_pf[p][0..MAX_PFIELDS], 0xFFFF);
    }
    @memset(name_dict[0..@min(n_dicts, MAX_DICTS)], 0xFFFF);
}

/// Copy the name for (kind, a[, b]) into out; returns its length or -1.
/// kind: 0=entity(a=type) 1=field(a=tf) 2=fn(a=fi) 3=pool(a=pi)
///       4=pool field(a=pi,b=field) 5=dict(a=di)  [v21]
pub fn nameCopy(kind: u8, a: u32, b: u32, out: []u8) i32 {
    const off: u16 = switch (kind) {
        0 => if (a < n_entities) name_ent[a] else 0xFFFF,
        1 => if (a < n_tfs and a < 512) name_tf[a] else 0xFFFF,
        2 => if (a < n_fns) name_fn[a] else 0xFFFF,
        3 => if (a < n_pools) name_pool[a] else 0xFFFF,
        4 => if (a < n_pools and b < MAX_PFIELDS) name_pf[a][b] else 0xFFFF,
        5 => if (a < n_dicts) name_dict[a] else 0xFFFF,
        else => 0xFFFF,
    };
    if (off == 0xFFFF or off >= names_len) return -1;
    const len = names_buf[off];
    if (out.len == 0) return len;
    const n: u32 = @min(@as(u32, len), @as(u32, @intCast(out.len - 1)));
    @memcpy(out[0..n], names_buf[off + 1 .. off + 1 + n]);
    out[n] = 0;
    return len;
}

pub inline fn poolCount(i: u32) u32 {
    return rd32(pool_base[i]);
}
pub inline fn poolGens(i: u32) u32 {
    return pool_base[i] + 4;
}
/// Base of field f's cell plane in pool i. v23.6: width-aware — field f's
/// column starts after every narrower field's columns (pool_fcol is the
/// prefix sum of pool_fw, written by the loader; legacy pools are all
/// width 1, so pool_fcol[i][f] == f and the address matches v20 exactly).
pub inline fn poolFieldBase(i: u32, f: u32) u32 {
    const cap: u32 = pool_cap[i];
    const gens_bytes: u32 = (cap * 2 + 3) & ~@as(u32, 3);
    const col: u32 = if (i < MAX_POOLS and f < MAX_PFIELDS) pool_fcol[i][f] else f;
    return pool_base[i] + 4 + gens_bytes + col * cap * 4;
}
/// v23.7 part 3 FIX: byte address of lane `lane` of field f's plane. The
/// loader's column prefix sum allocates a width-w field w COLUMNS
/// (fcol .. fcol+w-1); lane l of row r lives in column fcol+l — the same
/// SoA grid the schema math and poolPlaneBytes describe. The pre-fix
/// formula (`poolFieldBase + row*4 + lane*4`) kept the lanes inside the
/// field's FIRST column, so lane l landed on ROW r+l's cell: hue[0].y
/// clobbered hue[1].x's cell, row 7's lanes ran off the column into the
/// next field's plane, and every wide pool field was scramble-addressed.
pub inline fn poolLaneBase(i: u32, f: u32, lane: u32) u32 {
    return poolFieldBase(i, f) + lane * @as(u32, pool_cap[i]) * 4;
}

/// v23.7 part 3: checked host-side pool cell addressing — the wasm ABI 5
/// and C ABI 6 pool surfaces share this ONE validator so every host tier
/// addresses the exact byte the VM's PL_LD/ST/PL_LD64/PL_ST64/PL_LD4/
/// PL_ST4 family reads and writes: poolLaneBase(p, f, lane) + row*4.
/// Null = the tuple does not address a LIVE cell: pool/field outside the
/// schema, row past the live count (freed rows hold swap-remove garbage —
/// hosts address live rows the way `for (g: Pool)` does), or lane past
/// the field width (1 scalar / 2 f64 / 4 vec4fixed lanes).
pub fn poolCellAddr(p: u32, f: u32, row: u32, lane: u32) ?u32 {
    if (p >= n_pools or f >= pool_nfields[p]) return null;
    if (row >= rd32(pool_base[p])) return null;
    if (lane >= pool_fw[p][f]) return null;
    return poolLaneBase(p, f, lane) + row * 4;
}

/// Total plane bytes pool i occupies (schema-derived, checked at load).
/// v23.6: the row is Σ field widths cells (was nfields cells).
pub inline fn poolPlaneBytes(i: u32) u32 {
    const cap: u32 = pool_cap[i];
    const gens_bytes: u32 = (cap * 2 + 3) & ~@as(u32, 3);
    var row_cells: u32 = 0;
    if (i < MAX_POOLS) {
        const nf: u32 = pool_nfields[i];
        var f: u32 = 0;
        while (f < nf and f < MAX_PFIELDS) : (f += 1) row_cells += pool_fw[i][f];
    } else {
        row_cells = pool_nfields[i];
    }
    return 4 + gens_bytes + row_cells * cap * 4;
}

// schema written by the loader from the .libyte arrays table (id order)
pub var n_arrs: u32 = 0;
pub var arr_ent: [MAX_ARRS]u8 = [_]u8{0xFF} ** MAX_ARRS; // 0xFF = global
pub var arr_cap: [MAX_ARRS]u16 = [_]u16{0} ** MAX_ARRS;
pub var arr_base: [MAX_ARRS]u32 = [_]u32{0} ** MAX_ARRS; // element 0 (entity: slot 0 row)
/// v23.5: cells per ELEMENT (1 = every legacy array; 2 = f64 arrays, whose
/// elements are two 4B cells lo/hi). The v6 wire's arrays trailer carries
/// one width byte per array; v1..v5 carts default to 1. The LOGICAL cap is
/// unchanged — mask/mod wrap semantics, plane bytes = cap*4*width.
pub var arr_wide: [MAX_ARRS]u8 = [_]u8{1} ** MAX_ARRS;

/// Address of element `i` of global array `id` (i = PLANE CELL index; the
/// caller scales by elem width).
pub inline fn garrElem(id: u32, i: u32) u32 {
    return arr_base[id] + i * 4;
}

/// Bytes per entity-array row (the width-aware row stride).
pub inline fn earrRowBytes(id: u32) u32 {
    return @as(u32, arr_cap[id]) * 4 * arr_wide[id];
}

/// Base address of entity-array `id` for slot `idx` (the entity ROW index).
pub inline fn earrRow(id: u32, idx: u32) u32 {
    return arr_base[id] + idx * earrRowBytes(id);
}

/// Bounds safety net: power-of-two capacities mask (one AND), everything
/// else modulo-wraps. Negative (wrapped-huge) indices wrap to the top —
/// deterministic, allocation-free, trap-free, exactly like SRAM slots.
pub inline fn arrIndex(id: u32, idx: i32) u32 {
    const cap: u32 = arr_cap[id];
    const iu: u32 = @bitCast(idx);
    if (cap == 0) return 0;
    if ((cap & (cap - 1)) == 0) return iu & (cap - 1);
    return iu % cap;
}

// ---------------- v11: 3D projection (fixed-point, pure) ----------------

pub const PROJ_NEAR: i32 = 64; // Q24.8: 0.25 world units — behind => !ok

pub const ProjResult = struct { sx: i32, sy: i32, scale: i32, ok: bool };

/// Perspective-project a world point (Q24.8 xyz) through the cam3 registers.
/// Pure integer math + the shared ang LUT: bit-identical on every runtime,
/// and stashable in page 0 so rewind/rollback capture it for free.
///   view: un-rotate yaw, un-rotate pitch -> (right, forward, up)
///   screen: sx = cx + right*focal/fwd; sy = cy - up*focal/fwd
///   scale = focal/fwd (feed it to draw() scale for billboard sprites)
pub fn proj3(px: i32, py: i32, pz: i32) ProjResult {
    const cx: i32 = @bitCast(rd32(ADDR_CAM3_X));
    const cy: i32 = @bitCast(rd32(ADDR_CAM3_Y));
    const cz: i32 = @bitCast(rd32(ADDR_CAM3_Z));
    const yaw: i32 = @bitCast(rd32(ADDR_CAM3_YAW));
    const pitch: i32 = @bitCast(rd32(ADDR_CAM3_PITCH));
    const dx = px -% cx;
    const dy = py -% cy;
    const dz = pz -% cz;
    const syaw = sinA(yaw);
    const cyaw = cosA(yaw);
    // un-yaw (R(-yaw)): right = dx*cos - dy*sin; fwd0 = dx*sin + dy*cos
    const right = mulF(dx, cyaw) -% mulF(dy, syaw);
    const fwd0 = mulF(dx, syaw) +% mulF(dy, cyaw);
    // un-pitch: fwd = fwd0*cos + dz*sin; up = dz*cos - fwd0*sin
    const spit = sinA(pitch);
    const cpit = cosA(pitch);
    const fwd = mulF(fwd0, cpit) +% mulF(dz, spit);
    const up = mulF(dz, cpit) -% mulF(fwd0, spit);
    if (fwd < PROJ_NEAR) {
        return .{ .sx = 0, .sy = 0, .scale = 0, .ok = false };
    }
    const focal: i32 = @intCast((game_w / 2) << 8); // fov 90 degrees
    const half_w: i32 = @intCast((game_w / 2) << 8);
    const half_h: i32 = @intCast((game_h / 2) << 8);
    const sx = half_w +% divF(mulF(right, focal), fwd);
    const sy = half_h -% divF(mulF(up, focal), fwd);
    const scale = divF(focal, fwd);
    return .{ .sx = sx, .sy = sy, .scale = scale, .ok = true };
}

// ---------------- v25: dirty-page tracking for incremental state hashing ---
//
// The chain hash (timetravel.stateHash) used to Wyhash the whole 2MB image
// every frame — measured 122us/frame at the default profile, 48% of a tick,
// scaling linearly with MEM_MB. But only a few percent of words change per
// frame (the hostopt delta machinery's 2.63% worst case). This is the
// write-side tracking that makes the hash O(changed pages):
//
//   * Every store into c.mem marks its 256B page dirty: the wr8/16/32
//     helpers below, entity.zig's depositBits (the hot bit-packed field
//     store path — a raw 8B window write), and the AOT bridge's
//     row_ptr_wr variants (compiled game code writes through raw pointers).
//   * Restore/load paths (snapshot restore, LSA1 load, delta load, dream
//     boot restore, hot-swap rollbacks) call invalidateHashAll — a flat
//     memcpy is invisible to write tracking by definition.
//   * stateHash then rehashes ONLY dirty pages into a per-page hash array,
//     folds 32 page hashes per L1 node, and chains the L1 roots — the
//     order-sensitive two-level Merkle. Position sensitivity comes from
//     the in-order chain, exactly like a Merkle tree.
//
// Missed-write RISK is the design's only hazard (a stale page hash = a
// WRONG chain value, not a slower one), so the write surface is audited
// exhaustively (see test_merkle's canary: the cold-vs-incremental
// differential catches any site that escapes) and restore paths
// conservatively invalidate everything. Marking is a plain byte store —
// no read-modify-write, no branch on the common single-page path, safe
// even if parallel FORGE workers store concurrently (byte stores to
// different addresses never race; a mark can never be lost).

pub const HASH_PAGE_SHIFT: u32 = 8; // 256B pages: 4 x 64B dense rows each
pub const HASH_PAGE: u32 = 1 << HASH_PAGE_SHIFT;
pub const HASH_PAGES: u32 = MEM_SIZE >> HASH_PAGE_SHIFT;
pub const HASH_GROUP: u32 = 32; // pages per L1 node (L1 input = 32 x u64)
pub const HASH_L1: u32 = (HASH_PAGES + HASH_GROUP - 1) / HASH_GROUP;

/// One dirty flag per page. All-ones = rehash everything (cold start /
/// after restores). Written by markRange, cleared by timetravel's settle.
pub var page_dirty: [HASH_PAGES]u8 = undefined;
/// Cached Wyhash of each page's 256 bytes (valid iff page_dirty == 0 and
/// hash_ready — see timetravel.stateHash for the settle discipline).
pub var page_hash: [HASH_PAGES]u64 = undefined;
/// L1 node dirty flags + cached hashes (valid iff !l1_dirty and the pages
/// beneath are settled).
pub var l1_dirty: [HASH_L1]u8 = undefined;
pub var l1_hash: [HASH_L1]u64 = undefined;
/// False until the first invalidateHashAll: module-start garbage in
/// page_hash must never be treated as valid.
pub var hash_ready: bool = false;

// ---------------- v26.2: OPT-IN delta tracking ----------------
/// Delta snapshots vs an LSA1 base can restrict the word-diff to pages
/// changed SINCE that base — but only if the engine tracks them across
/// settles (the Merkle marks drain every hash). This second bitmap rides
/// the SAME markRange write surface (so it inherits the Merkle invariant:
/// every engine store marks, proven by the chain canaries), drains ONLY
/// at a full-image capture (the moment a new base is born) and is
/// invalidated by every image-jump path (restores call invalidateHashAll).
/// OFF by default: hosts pay one extra byte store per store-span only if
/// they opt in (lila_delta_tracking_enable) — a pure netcode feature must
/// not tax every tick.
pub var delta_tracking: bool = false;
/// True from the first capture after enable() — gates the tracked path.
pub var delta_track_valid: bool = false;
/// The frame the current tracking epoch was armed at (the base's frame).
/// deltaSave's fast path engages ONLY when base.frame == this: any other
/// pairing (older checkpoint, interleaved ring saves, post-restore state)
/// silently takes the exact full-scan fallback — correct, never stale.
pub var delta_track_frame: u32 = 0;
pub var snap_page_dirty: [HASH_PAGES]u8 = undefined;

/// Mark the pages covering mem[addr .. addr+len). len >= 1; the span of
/// any single engine store crosses at most one page boundary, so the
/// general loop below collapses to "maybe two byte stores" in practice.
pub inline fn markRange(addr: u32, len: u32) void {
    var p = addr >> HASH_PAGE_SHIFT;
    const end = (addr +% (len - 1)) >> HASH_PAGE_SHIFT;
    page_dirty[p] = 1;
    if (delta_tracking) snap_page_dirty[p] = 1;
    while (p != end) {
        p +%= 1;
        page_dirty[p] = 1;
        if (delta_tracking) snap_page_dirty[p] = 1;
    }
    // v93 slice 3: the 4 KiB SimArena root rides the same write surface, so
    // a store the 256 B chain sees can never be missed by the 4 KiB root.
    @import("sim_root.zig").mark(addr, len);
}

/// Rehash everything on the next stateHash: restore/load paths call this
/// after bulk memcpys into c.mem. ~1us at the default profile (8KB memset).
/// v26.2: also disarms delta tracking — after an image jump the "pages
/// changed since the base" set is meaningless until the next capture
/// re-arms it (deltaSave's frame gate keeps any stale pairing on the
/// exact full-scan fallback in the meantime).
pub fn invalidateHashAll() void {
    @memset(&page_dirty, 1);
    @memset(&l1_dirty, 1);
    hash_ready = true;
    delta_track_valid = false;
}

/// Invalidate one range (post-restore partial images). Rounds outward to
/// whole pages so any store overlapping the range is covered.
/// v26.2: the range is also snap-marked — restored bytes may differ from
/// the delta base, and marking is a SUPERSET (pages whose restored bytes
/// happen to equal the base compare equal and emit nothing; unmarked
/// pages would be a silent miss, the one forbidden outcome).
pub fn invalidateHashRange(addr: u32, len: u32) void {
    hash_ready = true;
    var p = addr >> HASH_PAGE_SHIFT;
    const end = (addr +% @max(len, 1) -% 1) >> HASH_PAGE_SHIFT;
    while (true) {
        page_dirty[p] = 1;
        l1_dirty[p / HASH_GROUP] = 1;
        if (delta_tracking) snap_page_dirty[p] = 1;
        if (p == end) break;
        p +%= 1;
    }
}

/// Diagnostics for the suite + runner DIAG: live dirty-page count.
pub fn dirtyPageCount() u32 {
    var n: u32 = 0;
    for (&page_dirty) |d| {
        if (d != 0) n += 1;
    }
    return n;
}

// ---------------- flat memory access ----------------

pub inline fn rd32(addr: u32) u32 {
    return std.mem.readInt(u32, mem[addr..][0..4], .little);
}
pub inline fn wr32(addr: u32, v: u32) void {
    std.mem.writeInt(u32, mem[addr..][0..4], v, .little);
    markRange(addr, 4);
}
pub inline fn rd16(addr: u32) u16 {
    return std.mem.readInt(u16, mem[addr..][0..2], .little);
}
pub inline fn wr16(addr: u32, v: u16) void {
    std.mem.writeInt(u16, mem[addr..][0..2], v, .little);
    markRange(addr, 2);
}
pub inline fn rd8(addr: u32) u8 {
    return mem[addr];
}
pub inline fn wr8(addr: u32, v: u8) void {
    mem[addr] = v;
    markRange(addr, 1);
}

// ---------------- F5c unified wide (64-bit) memory access ----------------
// One code path for globals, entity fields, arrays, and pools. Bit-packed
// fields use the 8-byte window at an arbitrary bit offset; word-addressed
// two-cell formats (f64/i64 array elements and pool lanes) use the lo/hi
// address pair. Both forms pack/unpack through the same u64 value here.
pub const WideLoc = union(enum) {
    bits: struct { base: u32, off: u32 },
    words: struct { lo: u32, hi: u32 },
};

pub inline fn loadWide(loc: WideLoc) u64 {
    switch (loc) {
        .bits => |b| {
            const byte = b.base + (b.off >> 3);
            const window = std.mem.readInt(u64, mem[byte..][0..8], .little);
            const sh: u6 = @intCast(b.off & 7);
            return window >> sh;
        },
        .words => |w| {
            const lo: u64 = rd32(w.lo);
            const hi: u64 = rd32(w.hi);
            return (hi << 32) | lo;
        },
    }
}

pub inline fn storeWide(loc: WideLoc, val: u64) void {
    switch (loc) {
        .bits => |b| {
            const byte = b.base + (b.off >> 3);
            var window = std.mem.readInt(u64, mem[byte..][0..8], .little);
            const sh: u6 = @intCast(b.off & 7);
            const mask: u64 = if (sh == 0) 0xFFFFFFFFFFFFFFFF else (~@as(u64, 0)) << sh;
            window &= ~mask;
            window |= val << sh;
            std.mem.writeInt(u64, mem[byte..][0..8], window, .little);
            markRange(byte, 8);
        },
        .words => |w| {
            wr32(w.lo, @truncate(val));
            wr32(w.hi, @truncate(val >> 32));
        },
    }
}

// ---------------- typed-field registry access ----------------
// tf records (at TF_BASE, derived from the profile): ent u8, pad u8,
// off_bits u16, bits u8, vt u8, cold u8, pad[2], default i32 — MAX_TF x TF_SIZE

pub var n_tfs: u32 = 0;
pub var n_entities: u32 = 0;
pub var n_fns: u32 = 0;
pub var n_tables: u32 = 0;
pub var n_scenes: u32 = 0;
pub var n_sprites: u32 = 0;
pub var n_tracks: u32 = 0;
pub var n_sfx: u32 = 0;
pub var n_anims: u32 = 0;
pub var n_texts: u32 = 0;
pub var n_keys: u32 = 0;
pub var game_w: u32 = 512;
pub var game_h: u32 = 512;
pub var game_wrap: bool = false;
// v7: simulation bounds (world > screen = scrolling world). Loader sets
// these from the v2 header; default = screen (v1 behavior).
pub var game_world_w: u32 = 512;
pub var game_world_h: u32 = 512;
pub var pool_len: u32 = 0;
pub var instr_count: u32 = 0;
/// v93 slice 2: bytes the loader wrote into the OutArena EXTRA section.
/// Reporting only (map_print); never read by the engine.
pub var extra_used: u32 = 0;
pub var n_fsms: u32 = 0; // v8: bit-plane transition tables loaded from a v3 file

pub inline fn tfEnt(i: u32) u8 {
    return rd8(TF_BASE + i * TF_SIZE);
}
pub inline fn tfOff(i: u32) u16 {
    return rd16(TF_BASE + i * TF_SIZE + 2);
}
pub inline fn tfBits(i: u32) u8 {
    return rd8(TF_BASE + i * TF_SIZE + 4);
}
pub inline fn tfVt(i: u32) u8 {
    return rd8(TF_BASE + i * TF_SIZE + 5);
}
pub inline fn tfCold(i: u32) u8 {
    return rd8(TF_BASE + i * TF_SIZE + 6);
}

// ---------------- entity schema (per type) ----------------
// per .libyte entity: row_bytes u16, cold_bytes u16, max_live u16 at
// ENT_SCHEMA_BASE (profile-derived); integration pairs at INTEG_BASE.

pub inline fn integCount(t: u32) u8 {
    return rd8(INTEG_BASE + t * INTEG_STRIDE);
}
pub inline fn integPos(t: u32, k: u32) u16 {
    return rd16(INTEG_BASE + t * INTEG_STRIDE + 4 + k * 10);
}
pub inline fn integVel(t: u32, k: u32) u16 {
    return rd16(INTEG_BASE + t * INTEG_STRIDE + 4 + k * 10 + 2);
}
pub inline fn integMask(t: u32, k: u32) i32 {
    return @bitCast(rd32(INTEG_BASE + t * INTEG_STRIDE + 4 + k * 10 + 4));
}

pub inline fn rowBytes(t: u32) u32 {
    return rd16(ENT_SCHEMA_BASE + t * 6);
}
pub inline fn coldBytes(t: u32) u32 {
    return rd16(ENT_SCHEMA_BASE + t * 6 + 2);
}
pub inline fn maxLive(t: u32) u32 {
    const v = rd16(ENT_SCHEMA_BASE + t * 6 + 4);
    return @min(v, MAX_ENT);
}

// decoded instruction access — CODE lives in the OutArena (out_arena.zig).
const out_arena = @import("out_arena.zig");
pub inline fn iOp(i: u32) u16 {
    return out_arena.readU16(.code, @as(usize, i) * INSTR_SIZE);
}
pub inline fn iA(i: u32) i32 {
    return @bitCast(out_arena.readU32(.code, @as(usize, i) * INSTR_SIZE + 4));
}
pub inline fn iB(i: u32) i32 {
    return @bitCast(out_arena.readU32(.code, @as(usize, i) * INSTR_SIZE + 8));
}
pub inline fn iC(i: u32) i32 {
    return @bitCast(out_arena.readU32(.code, @as(usize, i) * INSTR_SIZE + 12));
}
pub inline fn iExtra(i: u32) u32 {
    return out_arena.readU32(.code, @as(usize, i) * INSTR_SIZE + 16);
}
/// EXTRA operand words (the OutArena extra section, offset in bytes).
pub inline fn extraU16(off: u32) u16 {
    return out_arena.readU16(.extra, off);
}

// ---------------- v23.9: pre-decoded instruction cache ----------------
// The interpreter's fetch phase used to re-assemble every operand from
// the flat byte array on EVERY execution: iOp + iA + iB + iC = 13 byte
// loads plus a shift/or chain, all through the 2MB mem image. The code
// section is immutable once the loader finishes (audited: loader.zig is
// the only writer of ADDR_CODE), so the operands can be decoded ONCE
// into native-word form at load time and the per-instruction fetch
// collapses to a single 20-byte struct load.
//
// GATING: `code_dec_n == instr_count` arms the fast path in vm.step().
// The loader clears code_dec_n before parsing and calls decodeCode() on
// the success path, so a loaded cartridge always runs pre-decoded, while
// a test or probe that hand-writes code bytes straight into mem (never
// through the loader) keeps the legacy byte fetch — identical semantics,
// just slower. The decoded cache is a pure function of the code bytes:
// op/a/b/c/extra are copied verbatim, so dispatch() and every handler
// behave bit-identically on both paths.
pub const DecodedInstr = extern struct {
    op: u16,
    _pad: u16 = 0,
    a: i32,
    b: i32,
    c: i32,
    extra: u32,
};

comptime {
    // The cache mirrors the 20-byte wire layout exactly — native words,
    // no reinterpretation. A change to INSTR_SIZE's field layout must
    // break here, not silently misdecode.
    if (@sizeOf(DecodedInstr) != INSTR_SIZE)
        @compileError("DecodedInstr must mirror the 20-byte instruction layout");
}

pub var code_dec: [MAX_INSTR]DecodedInstr = std.mem.zeroes([MAX_INSTR]DecodedInstr);
pub var code_dec_n: u32 = 0;

// ---------------- v69: decode-time superoperator fusion ----------------
// The measured fact this is built on (pairstat over the 23-cart corpus,
// static pair frequency): the stream is dominated by fixed-point
// expression micro-sequences — RAND_MAX+I2F 8.6% of all adjacent pairs,
// I2F+push 9.0%, push+ALU ~25%, ALU+push ~20%, push+push ~9%. Fusing the
// top 16 pairs covers ~53% of the static stream (higher dynamically on
// the expression-heavy bench carts).
//
// THE DESIGN: fused opcodes exist ONLY in code_dec — the wire's byte
// stream is untouched (the legacy byte-fetch path, the AOT bridge, the
// disassembler and the differential gates all see the original ops).
// decodeCode decodes every slot VERBATIM first (so a jump into the middle
// of a fused pair lands on the raw decode — exact semantics), then a
// peephole pass replaces code_dec[i].op with FUSE0+k for the k-th pair
// when raw[i],raw[i+1] match, packing the second instr's operands into
// the fields the pair needs (a stays a1, b stays b1, c takes a2, extra
// takes b2 — only push/ALU/store pairs fuse, none of which read the
// wire's extra-words offset). Pairs are consumed NON-OVERLAPPING (after
// fusing (i,i+1) the pass resumes at i+2).
//
// THE SAFETY PROOFS:
//   1. pc-neutrality: every fused op's BOTH halves are pc-neutral
//      handlers (pushes, ALU, stores, RAND_MAX, I2F) — no jumps, calls,
//      rets, iterators, spawns. The fused arm is literally the two
//      handler bodies run back-to-back; st().pc advances by 2.
//   2. stack-exactness: same handlers, same order, same operands => the
//      same stack/locals/globals effects => bit-identical state hashes
//      (test_predecode's armed-vs-disarmed differential now covers this).
//   3. debugger exactness: breakpoints are (fn_idx, pc) and fire in
//      step() per instruction. A fused op would skip pc=i+1's check, so
//      the debug module re-decodes UNFUSED whenever a hook arms
//      (recompute_hook is the single choke point) and re-fuses when the
//      last hook disarms. dbgStepOne and breakpoints see every pc.
//   4. hot-swap: decodeCode runs per load with the new cart's stream.

/// 0xFE on the wire is the two-byte escape prefix: symbol 0xFE followed by
/// one raw u8 sub-opcode. Logical extended ops are 0xFE00 | sub, opening
/// 0xFE00..0xFEFF while the hot 0x00..0x7F instructions stay single-byte.
pub const OP_EXT: u16 = 0xFE;
pub const OP_EXT_BASE: u16 = 0xFE00;
/// Fused-op base. 0xFF is the fused-only range (FUSE0 + pair id), never a
/// wire byte. A loud comptime guard pins single-byte ops below OP_EXT and
/// extended ops inside the escape namespace.
pub const FUSE0: u16 = 0xFF;
comptime {
    if (OP_EXT + 1 != FUSE0) @compileError("escape prefix must sit directly below FUSE0");
    if (OP_SHADOW_CASTERS < OP_EXT_BASE or OP_SHADOW_CASTERS > OP_EXT_BASE + 255)
        @compileError("extended opcode outside the 0xFE00..0xFEFF escape space");
}

/// The 16 measured pairs, coverage-ordered (decode scans the table; a
/// given op can open at most one pair, so order only affects which pair
/// wins when two share a first op — impossible by construction here, but
/// the invariant is asserted at comptime anyway).
pub const FusePair = struct { a: u16, b: u16 };
pub const FUSE_PAIRS = [_]FusePair{
    .{ .a = OP_RAND_MAX, .b = OP_I2F }, // 8.61% — the noise idiom rand(0..n) in Q24.8
    // E1 freed 0xFC/0xFD for LIGHT_RADIUS/SHADOW_PCSS: cut the last two
    // pairs (I2F+PUSH_S8 4.44%, PUSH_POOL+ADD_F 4.43%). E2 freed 0xFE for
    // SHADOW_CASTERS: cut I2F+PUSH_POOL (4.51%).
};
comptime {
    // fused ops can never appear in the table (the peephole reads raw
    // decodes only); both halves must be single-byte ops (< 0xFE).
    for (FUSE_PAIRS) |p| {
        if (p.b >= OP_EXT) @compileError("fuse table: fused op as second half");
        if (p.a >= OP_EXT) @compileError("fuse table: fused op as first half");
    }
    if (FUSE_PAIRS.len > 1) @compileError("fuse table exceeds the 0xFF range");
}

/// The pair index for (a, b), or null. Comptime-unrolled over the 16-entry
/// table (decode-time only — once per load, never per step).
pub inline fn fuseIndex(a: u16, b: u16) ?u8 {
    inline for (0..FUSE_PAIRS.len) |k| {
        if (a == FUSE_PAIRS[k].a and b == FUSE_PAIRS[k].b) return @intCast(k);
    }
    return null;
}

/// Decode the code section into the native-word cache. Call after the
/// loader has finished writing instructions and set instr_count. O(n)
/// over the code bytes (~200us worst case at 8192 instrs), paid once
/// per load; the interpreter then never byte-assembles an operand again.
/// v69: `fuse` runs the superoperator peephole pass after the verbatim
/// decode (the loader passes true; the debugger re-decodes with false
/// while hooks are armed — see lila_debug.recompute_hook).
pub fn decodeCode(fuse: bool) void {
    const n = @min(instr_count, MAX_INSTR);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const base = @as(usize, i) * INSTR_SIZE;
        code_dec[i] = .{
            .op = out_arena.readU16(.code, base),
            .a = @bitCast(out_arena.readU32(.code, base + 4)),
            .b = @bitCast(out_arena.readU32(.code, base + 8)),
            .c = @bitCast(out_arena.readU32(.code, base + 12)),
            .extra = out_arena.readU32(.code, base + 16),
        };
    }
    code_dec_n = n;

    // v69 peephole: non-overlapping superoperator fusion. Slot i+1 KEEPS
    // its verbatim decode — it is the jump-into-the-middle landing pad (a
    // JMP/JZ landing there executes raw[i+1] exactly as the legacy path
    // would); slot i becomes the fused op, with the second instr's
    // operands packed into the pair-inert fields (c = a2, extra = b2 —
    // the wire extra-words offset is only read by SPAWN-class ops, none
    // of which fuse). Pairs consume non-overlapping: after fusing
    // (i, i+1) the pass resumes at i+2.
    if (!fuse) return;
    i = 0;
    while (i + 1 < n) : (i += 1) {
        const k = fuseIndex(code_dec[i].op, code_dec[i + 1].op) orelse continue;
        code_dec[i].op = FUSE0 + @as(u16, k);
        code_dec[i].c = code_dec[i + 1].a;
        code_dec[i].extra = @bitCast(code_dec[i + 1].b);
        i += 1; // consume i+1; the loop increment resumes the scan at i+2
    }
}

// fn record access
pub inline fn fnKind(i: u32) u8 {
    return rd8(ADDR_FNS + i * FN_SIZE);
}
pub inline fn fnEntity(i: u32) u8 {
    return rd8(ADDR_FNS + i * FN_SIZE + 1);
}
pub inline fn fnParams(i: u32) u8 {
    return rd8(ADDR_FNS + i * FN_SIZE + 2);
}
pub inline fn fnLocals(i: u32) u8 {
    return rd8(ADDR_FNS + i * FN_SIZE + 3);
}
/// v93 slice 8: offset arithmetic for hand-built code images. v1.0 S1:
/// CODE is an OutArena section, so this is an offset into `.code`.
pub inline fn instrAddr(idx: u32) u32 {
    return idx * INSTR_SIZE;
}
pub inline fn fnDescAddr(fi: u32) u32 {
    return ADDR_FNS + fi * FN_SIZE;
}

pub inline fn fnStart(i: u32) u32 {
    return rd32(ADDR_FNS + i * FN_SIZE + 4);
}
pub inline fn fnLen(i: u32) u32 {
    return rd32(ADDR_FNS + i * FN_SIZE + 8);
}

// ---------------- Q24.8 fixed point ----------------

pub inline fn mulF(a: i32, b: i32) i32 {
    const r: i64 = @as(i64, a) * @as(i64, b);
    return @as(i32, @truncate(r >> 8));
}
pub inline fn divF(a: i32, b: i32) i32 {
    if (b == 0) return 0;
    const r: i64 = (@as(i64, a) << 8);
    return @as(i32, @truncate(@divTrunc(r, @as(i64, b))));
}

// ---------------- trig LUTs (v64.2: FROZEN BYTES) ----------------
// 4096-entry sine table in Q15 (i16), 360 degrees = 4096 ang units.
// v64.2: the table is COMMITTED BYTES now — luts_frozen.zig, generated by
// scripts/gen_frozen_luts.zig (which preserves the original comptime @sin
// math as the provenance/regeneration check). Cross-build determinism by
// construction: the engine evaluates NO float at comptime anymore. The
// canary (test_lut_canary.zig) pins this table's Wyhash.

pub const SIN_LUT: [4096]i16 = @import("luts_frozen.zig").SIN_LUT;

pub inline fn sinA(ang: i32) i32 {
    // bitCast (not intCast): negative angles wrap two's-complement-style —
    // sin(-1 ang) == sin(4095 ang), exactly. For 0 <= ang < 2^31 the bit
    // pattern is identical, so v1..v10 outputs are bit-unchanged.
    const idx: u32 = @as(u32, @bitCast(ang)) & 0xFFF;
    return @as(i32, SIN_LUT[idx]) >> 7; // Q15 -> Q24.8
}
pub inline fn cosA(ang: i32) i32 {
    const idx: u32 = (@as(u32, @bitCast(ang)) +% 1024) & 0xFFF;
    return @as(i32, SIN_LUT[idx]) >> 7;
}

// ---------------- deterministic LCG ----------------

pub inline fn randNext() u32 {
    const s = rd32(ADDR_RAND);
    const n = s *% 1664525 +% 1013904223;
    wr32(ADDR_RAND, n);
    return n;
}
pub inline fn randMax(maxv: i32) i32 {
    if (maxv <= 0) return 0;
    const r = randNext() >> 8; // 24-bit
    return @intCast(r % @as(u32, @intCast(maxv)));
}

// ---------------- error codes ----------------

pub const ERR_OK: i32 = 0;
pub const ERR_MAGIC: i32 = -1;
pub const ERR_VERSION: i32 = -2;
pub const ERR_TOO_BIG: i32 = -3; // blob larger than the staging buffer
pub const ERR_TRUNCATED: i32 = -4;
pub const ERR_HUFF: i32 = -5;
pub const ERR_BAD_HEADER: i32 = -6;

// limit errors (v6): a production engine fails LOUDLY with a precise code
// instead of silently clamping a game that outgrew its build profile.
pub const ERR_LIMIT_ENTITIES: i32 = -7; // game needs more entity slots than MAX_ENT
pub const ERR_LIMIT_FNS: i32 = -8;
pub const ERR_LIMIT_TABLES: i32 = -9;
pub const ERR_LIMIT_SCENES: i32 = -10;
pub const ERR_LIMIT_TEXTS: i32 = -11;
pub const ERR_LIMIT_SPRITES: i32 = -12;
pub const ERR_LIMIT_SPR_VERTS: i32 = -13;
pub const ERR_LIMIT_MUSIC: i32 = -14;
pub const ERR_LIMIT_SFX: i32 = -15;
pub const ERR_LIMIT_ANIMS: i32 = -16;
pub const ERR_LIMIT_TF: i32 = -17;
pub const ERR_LIMIT_POOL: i32 = -18;
pub const ERR_LIMIT_INSTR: i32 = -19;
pub const ERR_LIMIT_EXTRA: i32 = -20;
pub const ERR_LIMIT_TYPES: i32 = -21; // more than 16 entity types (structural)
pub const ERR_LIMIT_FSM: i32 = -22; // more FSM tables than this build carries (v8)
pub const ERR_LIMIT_ARRAYS: i32 = -23; // arrays exceed this build's planes (v11)
pub const ERR_LIMIT_MEM: i32 = -24; // game needs a bigger memory tier than this build (v20)
pub const ERR_LIMIT_LOCALES: i32 = -25; // cart declares more locales than this build's MAX_LOCALES (v56)

// G0.3 snapshot-load rejection codes (lila_snapshot_load / wasm twin return
// -1; lila_last_error carries one of these — distinct from the loader range).
pub const ERR_SNAP_MAGIC: i32 = -30; // not an LSA image
pub const ERR_SNAP_VERSION: i32 = -31; // future format (or missing migration step)
pub const ERR_SNAP_SIZE: i32 = -32; // wrong memory tier / truncated image
pub const ERR_SNAP_SCHEMA: i32 = -33; // saved by a DIFFERENT cartridge
// v93 slice 1: this used to be -25, the same value as ERR_LIMIT_LOCALES, so
// a host could not tell the two apart. Pools now own -29 (the first free
// code after ERR_LIMIT_DRAWQ). -25 stays ERR_LIMIT_LOCALES, unchanged.
pub const ERR_LIMIT_POOLS: i32 = -29; // pools exceed the image tail / count limits (v20)
pub const ERR_LIMIT_DICTS: i32 = -26; // dicts exceed the image tail / count limits (v21)
pub const ERR_LIMIT_ASSET: i32 = -27; // v24: embedded asset blob exceeds the profile's asset plane
pub const ERR_LIMIT_DRAWQ: i32 = -28; // v78: drawq ring table exceeds the plane / slot limits (Staged-B)
/// v93 slice 2: an OutArena section hit its hard cap (out_arena.zig).
pub const ERR_LIMIT_OUT_ARENA: i32 = -34;
/// v93 slice 3: the SimArena bump carve has no room left (sim_arena.zig).
pub const ERR_SIM_ARENA_FULL: i32 = -35;
/// v93 slice 3: a history lookup fell outside the ring window.
pub const ERR_HISTORY_WINDOW: i32 = -36;
/// v93 slice 3: a layout swap produced a table that does not fit the image.
pub const ERR_LAYOUT_SWAP: i32 = -37;

// ---------------- engine diagnostics (v6) ----------------
// Runtime counters surfaced to hosts via wasm exports — the same class of
// telemetry a native engine logs. Reset only by engine re-init.
pub var last_error: i32 = 0; // loader rc of the most recent load attempt
// v78 OPT_RENDER: the analytic leg's diagnostics (module state — never
// hashed, never snapshotted). drawq_overflow_slot: -1 = clean, >= 0 = the
// archetype slot that overflowed its ring, -3 = the bridge answered a named
// error (drawq_bridge_rc carries it). The host surfaces these LOUDLY.
pub var drawq_overflow_slot: i32 = -1;
pub var drawq_bridge_rc: i32 = 0;
/// v97: the flat solids list's overflow latch. 0 = clean; else the number of
/// solids the frame asked for (more than engine.solidCap()). Module state —
/// never hashed, never snapshotted; the host surfaces it and fails the run.
pub var solids_overflow: u32 = 0;
/// v97 Q8c: the interpreter's value-stack law. `stack_cap` is the highest cell
/// `push` may write (512 = STACK_SIZE, unless the runner's `--stack-cap` lever
/// lowers it for one run); `stack_overflow` is the latch — 0 = clean, else the
/// sp at the FIRST refused push. Module state, never hashed, never snapshotted.
pub var stack_cap: u32 = 512;
pub var stack_overflow: u32 = 0;
/// v97 Q9: the area pass's overflow latch. 0 = clean; else the number of area
/// BOXES the frame found (more than engine.areaCap()). The inside latch is one
/// bit per box, so a box beyond the cap would never fire enter/leave. Module
/// state — never hashed, never snapshotted; the host surfaces it.
pub var area_overflow: u32 = 0;
pub var stream_drop_total: u32 = 0; // vertices dropped: vertex budget exceeded
pub var spawn_denied_total: u32 = 0; // spawns dropped: entity pool / cap full
/// Slice 2b: control kind (1 scroll, 2 text, 3 rich, 4 select, 5 slider,
/// 6 tabs) and stable control id, per (type, slot). Module state — never
/// hashed; the live control data lives in the OutArena `.ui` section.
pub var ui_control: [MAX_TYPES * MAX_ENT]u8 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_ctl_id: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
/// v92 6.4: spawns whose `parent:` handle was dead at spawn time (the child
/// was kept and made a ROOT; the host surfaces the count as a DIAG line).
pub var dead_parent_total: u32 = 0;
/// v92 6.7: last draw coordinates after the world offset (x,y per kind:
/// 0 sprite, 1 text, 2 number, 3 3D). Probe only; never hashed.
pub var draw_probe: [10]i32 = .{0} ** 10; // [8]=sprite scale, [9] spare
/// v92 6.9: last ANIM sample per curve (value + t). Probe only, never hashed.
pub var anim_probe_v: [32]i32 = .{0} ** 32;
pub var anim_probe_t: [32]i32 = .{0} ** 32;
pub var anim_probe_seen: [32]bool = .{false} ** 32;
/// v92 6.11 UI layout directives, per (type, slot). kind: 0 none,
/// 1 vbox, 2 hbox, 3 anchor. gap/margin in pixels, anchor 0..8.
pub var ui_kind: [MAX_TYPES * MAX_ENT]u8 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_gap: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_anchor: [MAX_TYPES * MAX_ENT]u8 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_margin: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_w: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_h: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_bar: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_label: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
/// Slice C2 label presentation flags, per (type, slot): bit0 = kerning,
/// bit1 = screen-space (skip cam3 projection). 0 keeps legacy labels.
pub var ui_label_flags: [MAX_TYPES * MAX_ENT]u8 = .{0} ** (MAX_TYPES * MAX_ENT);
/// Slice C2 label scale in Q24.8 fixed point (256 = 1.0); 0 means 1.0.
pub var ui_label_scale: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
/// v92 6.19: collision flags (0/1), per (type, slot).
pub var ui_solid: [MAX_TYPES * MAX_ENT]u8 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_slide: [MAX_TYPES * MAX_ENT]u8 = .{0} ** (MAX_TYPES * MAX_ENT);
/// grounded result, recomputed every frame by the collision pass.
pub var ui_grounded: [MAX_TYPES * MAX_ENT]u8 = .{0} ** (MAX_TYPES * MAX_ENT);
/// v92 6.20: slope rise in pixels (0 = flat) and the mover's climb limit
/// in percent of rise/width (default 100 = 45 degrees).
pub var ui_slope: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_slope_limit: [MAX_TYPES * MAX_ENT]i32 = .{100} ** (MAX_TYPES * MAX_ENT);
/// v92 6.20: raycast request (origin, direction, max distance) and the
/// last result (hit packed type*512+slot or -1, distance in px).
pub var ui_ray: [MAX_TYPES * MAX_ENT][5]i32 = .{.{0} ** 5} ** (MAX_TYPES * MAX_ENT);
pub var ui_ray_hit: [MAX_TYPES * MAX_ENT]i32 = .{-1} ** (MAX_TYPES * MAX_ENT);
pub var ui_ray_dist: [MAX_TYPES * MAX_ENT]i32 = .{-1} ** (MAX_TYPES * MAX_ENT);
/// v92 6.21 layout cells: one dedicated cell group per directive. Never
/// shared with bar/label/slope, so directives cannot overwrite each other.
pub var ui_gravity: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_area_w: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_area_h: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_on_enter: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);
pub var ui_on_leave: [MAX_TYPES * MAX_ENT]i32 = .{0} ** (MAX_TYPES * MAX_ENT);

// v7: set by OP_SAVE, read-and-cleared by the host via lila_sram_dirty()
// (hosts persist the SRAM block only when it actually changed).
pub var sram_dirty: u32 = 0;

// ---------------- v7 camera clamping ----------------

/// Convert a requested viewport CENTER (Q24.8 world coords, as written by
/// camera(x, y)) into the viewport TOP-LEFT register value the renderer
/// offsets by. world == screen pins the camera at (0, 0) — bit-exact v1
/// screen-space behavior even if the game calls camera(). cam_x/cam_y
/// expressions expose this top-left (spawn-relative-to-view math).
pub fn clampCam(cx: i32, cy: i32) struct { x: i32, y: i32 } {
    const sw: i32 = @intCast(game_w);
    const sh: i32 = @intCast(game_h);
    const ww: i32 = @intCast(game_world_w);
    const wh: i32 = @intCast(game_world_h);
    // requested top-left = center - half viewport
    var lx = cx -% (sw << 7);
    var ly = cy -% (sh << 7);
    if (ww <= sw) {
        lx = 0; // world == screen (or smaller): fixed viewport, offset 0
    } else {
        lx = @min(@max(lx, 0), (ww << 8) -% (sw << 8));
    }
    if (wh <= sh) {
        ly = 0;
    } else {
        ly = @min(@max(ly, 0), (wh << 8) -% (sh << 8));
    }
    return .{ .x = lx, .y = ly };
}

/// Camera top-left in integer screen pixels (render offset).
pub inline fn camPx() struct { x: i32, y: i32 } {
    return .{ .x = @as(i32, @bitCast(rd32(ADDR_CAM_X))) >> 8, .y = @as(i32, @bitCast(rd32(ADDR_CAM_Y))) >> 8 };
}

// ---------------- v7 integer math: CORDIC atan2 + isqrt ----------------

/// atan(2^-i) in ang units (4096 = 360 degrees).
/// v64.2: frozen bytes (luts_frozen.zig) — see SIN_LUT's note above.
pub const ATAN_TAB: [15]i32 = @import("luts_frozen.zig").ATAN_TAB;

/// Screen-convention atan2: returns the ang (0 = up, clockwise, 4096 = 360
/// degrees) whose sin/cos match the direction vector (dx, dy) under the
/// engine's screen convention (vx = sin(rot), vy = -cos(rot)). The angle of
/// the math vector (x = -dy, y = dx), computed by pure integer CORDIC
/// vectoring — deterministic, no libm. Inputs are pre-scaled to ~2^24 so all
/// 15 micro-rotations are effective (sub-ang-unit accuracy for any world).
pub fn atan2ang(dy: i32, dx: i32) i32 {
    if (dx == 0 and dy == 0) return 0;
    // math vector: cos-side = -dy, sin-side = dx
    var x: i32 = -%dy;
    var y: i32 = dx;
    // scale up so the larger component sits near bit 24 (shifts in the
    // CORDIC loop then never truncate to zero before iteration 14)
    const m: u32 = @max(@abs(x), @abs(y));
    const shift: u5 = @intCast(@max(0, 24 - @as(i32, @intCast(32 - @clz(m)))));
    x <<= shift;
    y <<= shift;
    var ang: i32 = 0;
    if (x < 0) {
        x = -%x;
        y = -%y;
        ang = 2048; // rotated by 180 degrees
    }
    var i: u5 = 0;
    while (i < 15) : (i += 1) {
        const xs = x >> i;
        const ys = y >> i;
        if (y > 0) {
            x = x +% ys;
            y = y -% xs;
            ang +%= ATAN_TAB[i];
        } else if (y < 0) {
            x = x -% ys;
            y = y +% xs;
            ang -%= ATAN_TAB[i];
        }
        // y == 0: residual angle is exactly zero (x >= 0 half-plane) — no
        // rotation needed; further iterations would only oscillate.
    }
    return ang & 0xFFF;
}

/// v26.3 SQRT gate: the f64-estimate path runs on the same hard-IEEE target
/// set as ffast (x86-64 SSE2 sqrtsd / aarch64 fsqrt / wasm f64.sqrt — all
/// correctly rounded per IEEE 754, single instruction). v69: the
/// float_native knob retired with the shipped softfloat — this gate is
/// target-only now (the comptime wall in ffast.zig already rejects
/// non-IEEE targets at build time, so the paranoid build is a PORT, not
/// a knob). FP-environment-independent either way (no subnormals can
/// occur: v >= 1 implies sqrt(v) >= 1, and v = 0 short-circuits before
/// any FP op).
const SQRT_NATIVE: bool = switch (@import("builtin").cpu.arch) {
    .x86_64, .aarch64, .wasm32, .wasm64 => true,
    else => false,
};

/// Integer square root of a u64 — exact floor(sqrt), the internal for dist().
///
/// NATIVE PATH (v26.3): one hardware f64 sqrt + the classical ±1 fixup.
/// The fixup makes the result the EXACT integer floor regardless of the
/// estimate's rounding. Error budget, full u64 range: double(v) rounds the
/// input to 53 bits (input error <= ulp(v)/2 <= 2^10 at the very top),
/// IEEE sqrt rounds the result to 53 bits (result error <= ulp(r)/2 <=
/// 2^-21 of an integer at r ~ 2^31); together the double estimate sits
/// within 2^-20 of an INTEGER of sqrt(v), so truncating it lands within 1
/// of floor(sqrt(v)) and one correction step in each direction reaches the
/// exact floor. This is a mathematical identity — the same unique integer
/// the digit-by-digit method computes — NOT a hardware-matching argument:
/// the value is exact on any correctly-rounded sqrt, immune to FTZ/DAZ
/// (no subnormals in range) and to rounding-mode (the fixup absorbs ±1).
/// ~25 data-dependent branches per call become sqrtsd + a branch-free
/// tail; the collide scan pays this per candidate (measured: the residual
/// scan cost after v26 was isqrt, not merge work).
///
/// REFERENCE PATH: the classic digit-by-digit loop, unchanged — kept as
/// the differential oracle for test_v7 and used by non-IEEE / paranoid
/// (float_native=0) builds.
pub fn isqrt64(v_in: u64) u32 {
    if (SQRT_NATIVE) {
        if (v_in == 0) return 0;
        // est <= 2^32 for any v < 2^64 (sqrt of < 2^64); the 2^32 corner
        // (v near 2^64 rounding the double up) clamps to the true max
        // answer 0xFFFFFFFF, from which the fixups reach the exact floor.
        var y: u64 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(v_in))));
        if (y > 0xFFFF_FFFF) y = 0xFFFF_FFFF;
        while (y > 0 and y * y > v_in) y -= 1; // y*y: y <= 2^32-1, no u64 wrap
        while (y < 0xFFFF_FFFF and (y + 1) * (y + 1) <= v_in) y += 1;
        return @intCast(y);
    }
    return isqrt64Digits(v_in);
}

/// The digit-by-digit reference (exact, no FP) — test_v7's oracle.
pub fn isqrt64Digits(v_in: u64) u32 {
    var v = v_in;
    var res: u64 = 0;
    var bit: u64 = @as(u64, 1) << 62; // highest power of four <= 2^63
    while (bit > v) bit >>= 2;
    while (bit != 0) {
        if (v >= res + bit) {
            v -= res + bit;
            res = (res >> 1) + bit;
        } else {
            res >>= 1;
        }
        bit >>= 2;
    }
    return @intCast(res);
}

/// Q24.8 euclidean distance. THE FAR-CORNER BITCAST CONTRACT (v26.3,
/// pinned by test_spatial): the u32 isqrt result bit-casts through i32 —
/// d2 >= 2^62 makes it read NEGATIVE, and `dist(a,b) < r` touches. The
/// math is panic-free for ANY i32 positions now: an i32 pair differs by
/// up to 2^32-1, whose square overflows even u64 when both axes are
/// extreme, so each |delta| clamps to 2^31 (the clamp is UNOBSERVABLE —
/// a clamped axis contributes the same d2 >= 2^62 corner the pinned test
/// exercises) and the sum rides u64 where 2*2^62 = 2^63 fits. Inputs
/// that never panicked before return exactly the same bits.
pub fn distF(x1: i32, y1: i32, x2: i32, y2: i32) i32 {
    var dx: i64 = @as(i64, x2) - @as(i64, x1);
    var dy: i64 = @as(i64, y2) - @as(i64, y1);
    if (dx > 2147483648) dx = 2147483648 else if (dx < -2147483648) dx = -2147483648;
    if (dy > 2147483648) dy = 2147483648 else if (dy < -2147483648) dy = -2147483648;
    const ax: u64 = @intCast(@abs(dx));
    const ay: u64 = @intCast(@abs(dy));
    const d = isqrt64(ax * ax + ay * ay);
    return @bitCast(d);
}

// ---------------- opcodes ----------------

pub const OP_MESH_TILE: u16 = 0x00;
pub const OP_PUSH_S8: u16 = 0x01;
pub const OP_PUSH_POOL: u16 = 0x02;
pub const OP_LD_LOCAL: u16 = 0x03;
pub const OP_ST_LOCAL: u16 = 0x04;
pub const OP_LD_GLBL: u16 = 0x05;
pub const OP_ST_GLBL: u16 = 0x06;
pub const OP_LD_ENT: u16 = 0x07;
pub const OP_ST_ENT: u16 = 0x08;
pub const OP_ADD_F: u16 = 0x09;
pub const OP_SUB_F: u16 = 0x0A;
pub const OP_MUL_F: u16 = 0x0B;
pub const OP_DIV_F: u16 = 0x0C;
pub const OP_ADD_I: u16 = 0x0D;
pub const OP_SUB_I: u16 = 0x0E;
pub const OP_MUL_I: u16 = 0x0F;
pub const OP_DIV_I: u16 = 0x10;
pub const OP_MOD_I: u16 = 0x11;
pub const OP_AND_I: u16 = 0x12;
pub const OP_OR_I: u16 = 0x13;
pub const OP_XOR_I: u16 = 0x14;
pub const OP_SHL: u16 = 0x15;
pub const OP_SHR: u16 = 0x16;
pub const OP_AND_B: u16 = 0x17;
pub const OP_OR_B: u16 = 0x18;
pub const OP_NOT_B: u16 = 0x19;
pub const OP_NEG: u16 = 0x1A;
pub const OP_EQ_F: u16 = 0x1B;
pub const OP_NE_F: u16 = 0x1C;
pub const OP_LT_F: u16 = 0x1D;
pub const OP_GT_F: u16 = 0x1E;
pub const OP_LE_F: u16 = 0x1F;
pub const OP_GE_F: u16 = 0x20;
pub const OP_EQ_I: u16 = 0x21;
pub const OP_NE_I: u16 = 0x22;
pub const OP_LT_I: u16 = 0x23;
pub const OP_GT_I: u16 = 0x24;
pub const OP_LE_I: u16 = 0x25;
pub const OP_GE_I: u16 = 0x26;
pub const OP_SIN: u16 = 0x27;
pub const OP_COS: u16 = 0x28;
pub const OP_RAND_MAX: u16 = 0x29;
pub const OP_ANIM: u16 = 0x2A;
pub const OP_KEY: u16 = 0x2B;
pub const OP_JMP: u16 = 0x2C;
pub const OP_JZ: u16 = 0x2D;
pub const OP_JNZ: u16 = 0x2E;
pub const OP_FOR_BGN: u16 = 0x2F;
pub const OP_FOR_ADV: u16 = 0x30;
pub const OP_SPAWN: u16 = 0x31;
pub const OP_KILL: u16 = 0x32;
pub const OP_SFX: u16 = 0x33;
pub const OP_MUSIC: u16 = 0x34;
pub const OP_STOP_MUSIC: u16 = 0x35;
pub const OP_GOTO: u16 = 0x36;
pub const OP_DRAW: u16 = 0x37;
pub const OP_DRAW_TEXT: u16 = 0x38;
pub const OP_DRAW_NUM: u16 = 0x39;
pub const OP_CALL_TBL: u16 = 0x3A;
pub const OP_COUNT: u16 = 0x3B;
pub const OP_RET: u16 = 0x3C;
pub const OP_CALL_FN: u16 = 0x3D;
pub const OP_I2F: u16 = 0x3E;
pub const OP_F2I: u16 = 0x3F;
pub const OP_SHAKE: u16 = 0x40;

// ---- v7 opcodes: camera / persistence / aim math / music volume ----
pub const OP_CAMERA: u16 = 0x41;    // pops y, x (fixed) -> clamped camera center
pub const OP_MUSIC_VOL: u16 = 0x42; // u8 master music volume 0..16
pub const OP_SAVE: u16 = 0x43;      // pops v, ix -> SRAM slot (ix & 63)
pub const OP_SAVED: u16 = 0x44;     // pops ix -> pushes slot value (raw i32)
pub const OP_DIST: u16 = 0x45;     // pops y2 x2 y1 x1 -> pushes Q24.8 distance
pub const OP_ATAN2: u16 = 0x46;    // pops dx, dy -> pushes screen-convention ang
pub const OP_CAM_X: u16 = 0x47;    // pushes camera center x (fixed)
pub const OP_CAM_Y: u16 = 0x48;    // pushes camera center y (fixed)

// ---- v8 opcodes: optimizer-baked physics / AI (the compiler emits these;
// user code never writes them directly) ----
pub const OP_SWEPT: u16 = 0x49;         // pops hh hw by bx avy avx ay ax -> bool swept Minkowski interval
pub const OP_COLLIDE_MASK: u16 = 0x4A;  // pops cy cx -> u32 live-slot bitmask (Galois 32 lanes); a=type, b/c=pool hw/hh, extra=[x_tf,y_tf]
pub const OP_FOR_MASK_BGN: u16 = 0x4B;  // pops mask -> iterate set slots (a=local slot, b=type, c=exit rel)
pub const OP_FOR_MASK_ADV: u16 = 0x4C;  // advance ctz scan (a=body rel)
pub const OP_FSM_NEXT: u16 = 0x4D;      // pops s, em -> next = T[s*span + em] (bit-plane transition; a=table)
pub const OP_SEL: u16 = 0x4E;           // pops else, then, cond -> branchless conditional move

// ---- v11 opcodes: arrays + 3D ----
pub const OP_LD_GARR: u16 = 0x4F;       // a=arr id; pops idx -> pushes elem (global)
pub const OP_ST_GARR: u16 = 0x50;       // a=arr id; pops val, idx -> store (mask|mod bounds)
pub const OP_LD_EARR: u16 = 0x51;       // a=slot, b=arr id; pops idx -> pushes elem
pub const OP_ST_EARR: u16 = 0x52;       // a=slot, b=arr id; pops val, idx -> store
pub const OP_DUP: u16 = 0x53;           // duplicate top of stack
pub const OP_CAM3: u16 = 0x54;          // pops pitch, yaw, z, y, x -> cam3 registers
pub const OP_PROJ3: u16 = 0x55;         // pops z, y, x -> scale (+ stash x/y/ok)
pub const OP_PROJ_X: u16 = 0x56;        // pushes stashed screen x
pub const OP_PROJ_Y: u16 = 0x57;        // pushes stashed screen y
pub const OP_PROJ_OK: u16 = 0x58;       // pushes stashed ok flag
pub const OP_DRAW3D: u16 = 0x59;        // a=arr id; pops rgba, yaw, z, y, x, n -> mesh pass

// ---- v12 opcodes: articulated 3D (mat4/quat over arrays + indexed meshes) ----
pub const OP_QUAT_AA: u16 = 0x5A;       // pops ang, az, ay, ax, off, q_aid -> q[off..+3] = axis-angle quat
pub const OP_Q_MUL: u16 = 0x5B;         // pops boff,b_aid,aoff,a_aid,doff,d_aid -> d = a*b (Hamilton)
pub const OP_M4_QT: u16 = 0x5C;         // pops tz,ty,tx,q_off,q_aid,m_off,m_aid -> M = T(t)*R(q)
pub const OP_M4_MUL: u16 = 0x5D;        // pops boff,b_aid,aoff,a_aid,doff,d_aid -> D = A*B (alias-safe)
pub const OP_SKIN3: u16 = 0x5E;         // pops z,y,x,m_off,m_aid,v_off,v_aid -> verts[voff..+2] = M*(x,y,z,1)
pub const OP_DRAW3DI: u16 = 0x5F;       // a=vert arr, b=idx arr; pops rgba, yaw, z, y, x, ni, nv -> indexed mesh pass

// ---- v17 opcodes: expression language + engine services ----
// Appended after v16's 0x5F; a file using any of them carries a v4 header
// (pre-v17 runtimes reject the version loudly instead of misdecoding).
pub const OP_RET_V: u16 = 0x60;      // pops v -> threadlocal ret register, then pops the frame
pub const OP_RET_GET: u16 = 0x61;    // pushes the threadlocal ret register (read right after a call)
pub const OP_ITER_POP: u16 = 0x62;   // pops one entity-iterator (break out of a for-loop)
pub const OP_KEY_EDGE: u16 = 0x63;   // a=key bit 0..31, b=0 pressed | 1 released -> bool
pub const OP_DIST_NEAR: u16 = 0x64;  // a=type, extra=[x_tf,y_tf]; pops y, x -> nearest Q24.8 dist (0x7FFFFFFF if none)
pub const OP_M4_LOOK: u16 = 0x65;    // pops tz,ty,tx,ez,ey,ex,m_off,m_aid -> M = aim (eye->target, +Z up)

// ---- v20 opcodes: f32 — software IEEE binary32 (deterministic float) ----
// Pure stack ops: operands and results are raw f32 bit patterns; the
// runtime decodes through softfloat.zig (correctly-rounded pure integer
// math — bit-exact on every platform, no libm, no FPU, no FTZ flags).
pub const OP_F32_ADD: u16 = 0x66;
pub const OP_F32_SUB: u16 = 0x67;
pub const OP_F32_MUL: u16 = 0x68;
pub const OP_F32_DIV: u16 = 0x69;
pub const OP_F32_SQRT: u16 = 0x6A;
pub const OP_F32_EQ: u16 = 0x6B;
pub const OP_F32_NE: u16 = 0x6C;
pub const OP_F32_LT: u16 = 0x6D;
pub const OP_F32_GT: u16 = 0x6E;
pub const OP_F32_LE: u16 = 0x6F;
pub const OP_F32_GE: u16 = 0x70;
pub const OP_I2F32: u16 = 0x71;   // int -> f32 (correctly rounded)
pub const OP_F322I: u16 = 0x72;   // f32 -> int (truncate toward zero; NaN->0; saturate)
pub const OP_FIX2F32: u16 = 0x73; // Q24.8 -> f32 (value / 256)
pub const OP_F322FIX: u16 = 0x74; // f32 -> Q24.8 (round(x*256) ties-to-even; saturate)

// ---- v93 slice 6: the fused multiply-add ----
// Pops z, y, x and pushes fl(x*y + z) with ONE rounding step. This is the
// only place a fused result is produced; the exact path (two-step) is what
// OP_F32_MUL followed by OP_F32_ADD still does. Emitted only by the
// Auto-FMA pass (off by default) — see WORKLOG.md, slice 6.
pub const OP_FMA_F32: u16 = 0xE6;

// ---- Mosaic slice 2: rotors -------------------------------------------------
// A rotor is a UNIT QUATERNION in four Q24.8 cells (x,y,z,w) — the same cell
// layout quat_aa writes, so a rotor expands to a draw matrix with m4_qt.
// ROTOR_MUL composes two rotors and RENORMALISES the product in the one op,
// so a long composition chain stays a rotation without a drift step;
// ROTOR_PT/ROTOR_NRM apply the rotor to a point/normal and write three cells.
pub const OP_ROTOR_MUL: u16 = 0xE7;
pub const OP_ROTOR_PT: u16 = 0xE8;
pub const OP_ROTOR_NRM: u16 = 0xE9;

// ---- A2: 3D collision world opcodes (mirror compiler/src/gen_opcodes.rs) ----
pub const OP_PHYS_RESET: u16 = 0xEA;
pub const OP_PHYS_ADD_BOX: u16 = 0xEB;
pub const OP_PHYS_ADD_SPHERE: u16 = 0xEC;
pub const OP_PHYS_ADD_CAPSULE: u16 = 0xED;
pub const OP_PHYS_OVERLAP: u16 = 0xEE;
pub const OP_TEX_SET: u16 = 0x7E;
pub const OP_PHYS_RAY: u16 = 0xEF;
pub const OP_PHYS_HIT: u16 = 0x9B;
pub const OP_PHYS_RAY_HIT: u16 = 0x9C;
pub const OP_PHYS_STATUS: u16 = 0x9D;
// A3 dynamic bodies: 3 wire bytes (0xF0..0xFF is the fused-op range).
pub const OP_PHYS_GRAVITY: u16 = 0x9E;
pub const OP_PHYS_ADD_BODY: u16 = 0x9F;
pub const OP_PHYS_BODY: u16 = 0x75;
// Selectors in the u8 `a` operand.
pub const PHYS_BODY_SHAPE_BOX: i32 = 0;
pub const PHYS_BODY_SHAPE_SPHERE: i32 = 1;
pub const PHYS_BODY_SHAPE_CAPSULE: i32 = 2;
pub const PHYS_BODY_SHAPE_AABB: i32 = 3;
pub const PHYS_OP_SET_VEL: i32 = 0;
pub const PHYS_OP_GET_POS: i32 = 1;
pub const PHYS_OP_GET_VEL: i32 = 2;
pub const PHYS_OP_GROUNDED: i32 = 3;
pub const PHYS_OP_STEP: i32 = 4;
pub const PHYS_OP_SET_ANG_VEL: i32 = 5;
pub const PHYS_OP_GET_ANG_VEL: i32 = 6;
pub const PHYS_OP_GET_ROT: i32 = 7;
pub const PHYS_OP_APPLY_IMPULSE: i32 = 8;
pub const PHYS_OP_APPLY_TORQUE_IMPULSE: i32 = 9;
pub const PHYS_OP_SET_SOLVER: i32 = 10;

// ---- v20 opcodes: pools (dynamic side tables) ----
// Appended after v17's 0x65; a file using any of them (or declaring pools,
// or a memory tier) carries a v5 header. Pre-v20 runtimes reject v5 loudly.
pub const OP_PL_PUSH: u16 = 0x76;    // a=pool, b=n, extra=[field idx]; pops n values -> append row (defaults fill)
pub const OP_PL_REM: u16 = 0x77;    // a=slot, b=pool; gen-checked swap-remove (stale = no-op)
pub const OP_PL_LEN: u16 = 0x78;    // a=pool -> live row count (int)
pub const OP_PL_LD: u16 = 0x79;      // a=slot, b=pfield(pool*16+f) -> cell value (stale reads 0)
pub const OP_PL_LD64: u16 = 0xBC;     // v23.6: a=slot, b=pfield -> (lo, hi) f64 pair (stale reads +0.0)
pub const OP_PL_ST64: u16 = 0xBD;     // v23.6: a=slot, b=pfield; pops (lo, hi) -> two-cell store
pub const OP_SEL_W: u16 = 0xBE;       // v23.7: a=cells (2=f64, 4=vec4fixed); pops else(N), then(N), cond -> N-cell branchless select
pub const OP_PL_ST: u16 = 0x7A;      // a=slot, b=pfield; pops value -> cell store (stale no-op)
pub const OP_PL_FOR_BGN: u16 = 0x7B; // a=pool, b=slot, c=exit rel; iterates 0..count in push order
pub const OP_PL_FOR_ADV: u16 = 0x7C; // a=body rel (the FOR_BGN's bgn+1)
pub const OP_AGG: u16 = 0x7D;      // a=type, b=mode 0=sum/1=min/2=max, extra=[tf]; engine-side live scan -> value
// 0x7E: RESERVED (signals compile to CALL_FN chains — nothing to execute)

// ---- v21 opcodes: engine fundamentals (C++/C# game-dev parity, round 2) ----
// Same v5 contract as pools: any file that emits one of these carries the
// v5 header, so pre-v20 runtimes reject it by version, never by misdecode.
pub const OP_PSORT: u16 = 0x7F;    // a=pool, b=pfield, c=dir — stable radix sort of live rows by key
pub const OP_M_PUT: u16 = 0x80;    // a=dict; pops val, key -> insert/overwrite (splitmix + linear probe)
pub const OP_M_GET: u16 = 0x81;    // a=dict; pops key -> value (0 if absent)
pub const OP_M_DEL: u16 = 0x82;    // a=dict; pops key -> backward-shift delete
pub const OP_M_LEN: u16 = 0x83;    // a=dict -> live entry count
pub const OP_RAY: u16 = 0x84;     // a=grid arr; pops maxd, ang, y, x -> Q24.8 dist (0x7FFFFFFF miss)
pub const OP_RAY_X: u16 = 0x85;   // pushes last ray hit cell x (int)
pub const OP_RAY_Y: u16 = 0x86;   // pushes last ray hit cell y (int)
pub const OP_ASTAR: u16 = 0x87;    // a=grid arr, b=path arr; pops ty tx sy sx -> waypoint count
pub const OP_FRAME: u16 = 0x88;    // pushes the 60Hz frame counter (page-0 read)
pub const OP_DRAW_NUMZ: u16 = 0x89; // a=digits; pops rgba, y, x, val -> zero-padded integer draw

// ---------------- v22: deterministic collections (C++/C# parity round 3) ----------------
pub const OP_NOISE1: u16 = 0x8A;   // pops t (fixed) -> Q24.8 lattice noise in [0,1)
pub const OP_NOISE2: u16 = 0x8B;   // pops y, x (fixed) -> Q24.8 lattice noise in [0,1)
pub const OP_M_NEXT: u16 = 0x8C;  // a=dict; pops cursor -> next key or -1 (stashes val + cursor)
pub const OP_M_NEXT_V: u16 = 0x8D; // pushes the last mnext entry's value
pub const OP_M_NEXT_C: u16 = 0x8E; // pushes the next mnext cursor (0xFFFFFFFF at end)
pub const OP_QPUSH: u16 = 0x8F;   // a=arr; pops val -> FIFO ring append (full: drop)
pub const OP_QPOP: u16 = 0x90;    // a=arr -> oldest entry (0 when empty)
pub const OP_QLEN: u16 = 0x91;    // a=arr -> entry count
pub const OP_SPUSH: u16 = 0x92;   // a=arr; pops val -> LIFO append (full: drop)
pub const OP_SPOP: u16 = 0x93;    // a=arr -> newest entry (0 when empty)
pub const OP_SLEN: u16 = 0x94;    // a=arr -> entry count
pub const OP_SPEEK: u16 = 0x95;   // a=arr -> top entry without popping (0 when empty)
pub const OP_AFILL: u16 = 0x96;   // a=arr; pops val -> fill the whole array
pub const OP_ACOPY: u16 = 0x97;   // a=dst, b=src; pops n -> copy first n cells (clamped)
pub const OP_ASHUF: u16 = 0x98;   // a=arr; pops n -> Fisher-Yates via the LCG chain
pub const OP_AFIND: u16 = 0x99;   // a=arr; pops val -> first index or -1
pub const OP_ACOUNT: u16 = 0x9A;  // a=arr; pops val -> match count

// v22: mnext result stash — two free page-0 u32s in the 0x1C..0x4C gap
// (v17 wrote only 0x10-0x18; shake/cam start at 0x50). The value of the
// entry mnext just returned, and the cursor to feed back. Snapshot/rewind
// capture them with the standard page-0 memcpy — free.
pub const ADDR_MN_VAL: u32 = 0x001C;
pub const ADDR_MN_CUR: u32 = 0x0020;
// Slice 2 — SplitMix64 state for the deterministic simulation bridge. Page 0
// so the state hash, snapshot and rollback cover it for free. Old carts
// leave these bytes zero (the generator self-seeds with TEST_SEED on first use).
pub const ADDR_SIM_RNG_LO: u32 = 0x0028;
pub const ADDR_SIM_RNG_HI: u32 = 0x002C;

// v21: ray hit-cell stash — the ONE free page-0 u32 before GLOBALS (0x80).
// Packed u16: (x << 16) | y. Written by OP_RAY, read by rayx()/rayy().
// Snapshot/rewind capture it with the standard page-0 memcpy — free.
pub const ADDR_RAY_CELL: u32 = 0x007C;

// ---------------- v21: DICTS — deterministic u32->u32 tables ----------------
// The C# Dictionary / C++ unordered_map analog, LILA style: power-of-two
// slot count, linear probing, splitmix32 hashing, backward-shift deletion
// (no tombstones — probe chains stay dense forever). Layout per dict in the
// image tail AFTER the pools:
//     [count u32][cap slots of (key u32, val u32)]
// key 0xFFFFFFFF is the reserved EMPTY marker (documented: games never
// store that key). All of it inside c.mem -> snapshots/rewind/hash chain
// carry dicts with the same 2MB memcpy as everything else.
pub const MAX_DICTS: u32 = 16;
pub var n_dicts: u32 = 0;
pub var dict_cap: [MAX_DICTS]u16 = [_]u16{0} ** MAX_DICTS;
pub var dict_base: [MAX_DICTS]u32 = [_]u32{0} ** MAX_DICTS;

/// Address of slot i's key in dict d.
pub inline fn dictKey(d: u32, i: u32) u32 {
    return dict_base[d] + 4 + i * 8;
}
/// Address of slot i's value in dict d (key+4).
pub inline fn dictVal(d: u32, i: u32) u32 {
    return dict_base[d] + 4 + i * 8 + 4;
}
/// Total plane bytes dict d occupies (schema-derived, checked at load).
pub inline fn dictPlaneBytes(d: u32) u32 {
    return 4 + @as(u32, dict_cap[d]) * 8;
}
/// splitmix32 finalizer — the deterministic hash (no tables, no seeding:
/// identical on every runtime, every build).
pub inline fn mix32(k: u32) u32 {
    var h: u32 = k;
    h ^= h >> 16;
    h *%= 0x7FEB352D;
    h ^= h >> 15;
    h *%= 0x846CA68B;
    h ^= h >> 16;
    return h;
}
pub const DICT_EMPTY: u32 = 0xFFFFFFFF;

// ---------------- v21: PSORT / ASTAR scratch ----------------
// ENGINE-OWNED threadlocal scratch (like the VM's stack/frames — never in
// c.mem, never hashed: it is write-before-read within one opcode). Native
// workers each get a copy via threadlocal; wasm keeps the single static.
pub const MAX_PSORT: u32 = 8192; // pools larger than this ignore psort (soft-land)
pub const MAX_ASTAR_NODES: u32 = 16384; // grids up to 128x128

// v12 PROFILE KNOB (runtime mirror of engine_config.ZBUFFER3D): false =
// painter's algorithm (v11 default); true = per-pixel Z-buffer. Engine
// config, NOT game state: it lives outside c.mem, so rewind/rollback/
// snapshots/hot-swap are untouched and a given binary stays deterministic.
pub var zbuf3d: bool = cfg.ZBUFFER3D;

// v15 PROFILE KNOB (runtime mirror of engine_config.GAMMA_BLEND): false =
// blend directly in 8-bit sRGB (legacy, pixel-identical to v14); true =
// gamma-correct blending — RGB is linearized before mixing and re-encoded
// after. v66: fb-only HOST-ABI state (the retired CPU raster applied it
// with its S2L/L2S LUT pair; GPU hosts now select their own linear-light
// shader arms through lila_render_knobs).
// Pixel-output-only: the knob never writes c.mem, so the state-hash
// chain is identical either way and determinism guarantees are unchanged.
pub var gamma_blend: bool = cfg.GAMMA_BLEND;

// v16 PROFILE KNOBS (runtime mirrors of engine_config.LIGHT3D/FOG3D/
// SKY_DUSK/DITHER/VIGNETTE). light3d/fog3d are STREAM-content knobs: the
// emitted vertex colors change, so the state hash chain changes when they
// are on (the same policy as the v15 depthShade recalibration — the golden
// regression runs with them off and reproduces the v15 chain bit-for-bit).
// sky_dusk/dither/vignette are framebuffer-only: they never touch c.mem,
// so determinism/replay/rollback are identical either way.
pub var light3d: bool = cfg.LIGHT3D;
pub var fog3d: bool = cfg.FOG3D;
pub var starfield: bool = cfg.STARFIELD; // v17: the background star layer (day scenes compile it out)
pub var sky_dusk: bool = cfg.SKY_DUSK;
pub var dither: bool = cfg.DITHER;
pub var vignette: bool = cfg.VIGNETTE;

pub const FN_INIT: u8 = 0;
pub const FN_UPDATE0: u8 = 1;
pub const FN_UPDATEENT: u8 = 2;
pub const FN_DRAW0: u8 = 3;
pub const FN_DRAWENT: u8 = 4;
pub const FN_HELPER: u8 = 5;
pub const FN_SCENE: u8 = 6;
pub const FN_TABLE: u8 = 7;
pub const FN_FSMUPDATE: u8 = 8; // generated FSM tick: sim update, skipped while paused

// ---------------- v23.1: f64 compute, vec4, try/catch, drop ----------------
// (0xA0..0xB0 were reserved by the v23 tiered roadmap for f64; 0xB1..0xB7
// for vec4. The runtime implements them as of v23.1. 0xB8.. is new here.)
pub const OP_F64_ADD: u16 = 0xA0;
pub const OP_F64_SUB: u16 = 0xA1;
pub const OP_F64_MUL: u16 = 0xA2;
pub const OP_F64_DIV: u16 = 0xA3;
pub const OP_F64_SQRT: u16 = 0xA4;
pub const OP_F64_SIN: u16 = 0xFE0F;
pub const OP_F64_COS: u16 = 0xFE10;
// F1 — extended math family (0xFE prefix + sub-opcode 0x11). The sub-opcode
// id rides the instruction's `a` field; see the secondary switch in vm.zig,
// cbackend.rs and llvm_backend.rs. Keep in sync with compiler/src/codegen.rs.
pub const OP_MATH_EXT: u16 = 0xFE11;
// F6 — Lane A extended window 0xFE20..0xFE3F: single-rounded dd FMA and
// two-cell dd function return channel.
pub const OP_DD_FMA: u16 = 0xFE20;
pub const OP_RET_DD: u16 = 0xFE21;
pub const OP_RET_GET_DD: u16 = 0xFE22;
// F6b — Lane A window 0xFE23: direct i64(Q24.8 fixed) conversion.
pub const OP_I64_FROM_FIXED: u16 = 0xFE23;
pub const OP_DD_FROM_Q32: u16 = 0xFE24;
pub const OP_Q32_FROM_DD: u16 = 0xFE25;
pub const OP_PUSH64: u16 = 0xFE12; // F4: pool_u16 -> one 64-bit cell (two pool u32 words: lo, hi)
pub const MATH_F64_FMA: i32 = 0;
pub const MATH_F32_MIN: i32 = 1;
pub const MATH_F32_MAX: i32 = 2;
pub const MATH_F32_ABS: i32 = 3;
pub const MATH_F32_FLOOR: i32 = 4;
pub const MATH_F32_CEIL: i32 = 5;
pub const MATH_F32_TRUNC: i32 = 6;
pub const MATH_F32_ROUND: i32 = 7;
pub const MATH_F64_MIN: i32 = 8;
pub const MATH_F64_MAX: i32 = 9;
pub const MATH_F64_ABS: i32 = 10;
pub const MATH_F64_FLOOR: i32 = 11;
pub const MATH_F64_CEIL: i32 = 12;
pub const MATH_F64_TRUNC: i32 = 13;
pub const MATH_F64_ROUND: i32 = 14;
pub const MATH_EXT_LAST: i32 = 14; // F1 base set (kept for the F1 gate pin)
pub const MATH_F32_SIN: i32 = 15;
pub const MATH_F32_COS: i32 = 16;
pub const MATH_F32_TAN: i32 = 17;
pub const MATH_F32_ASIN: i32 = 18;
pub const MATH_F32_ACOS: i32 = 19;
pub const MATH_F32_ATAN2: i32 = 20;
pub const MATH_F32_EXP: i32 = 21;
pub const MATH_F32_EXP2: i32 = 22;
pub const MATH_F32_LOG: i32 = 23;
pub const MATH_F32_LOG2: i32 = 24;
pub const MATH_F32_POW: i32 = 25;
pub const MATH_F32_SINH: i32 = 26;
pub const MATH_F32_COSH: i32 = 27;
pub const MATH_F32_TANH: i32 = 28;
pub const MATH_F32_HYPOT: i32 = 29;
pub const MATH_F32_CBRT: i32 = 30;
pub const MATH_F32_FMOD: i32 = 31;
pub const MATH_F64_SIN: i32 = 32;
pub const MATH_F64_COS: i32 = 33;
pub const MATH_F64_TAN: i32 = 34;
pub const MATH_F64_ASIN: i32 = 35;
pub const MATH_F64_ACOS: i32 = 36;
pub const MATH_F64_ATAN2: i32 = 37;
pub const MATH_F64_EXP: i32 = 38;
pub const MATH_F64_EXP2: i32 = 39;
pub const MATH_F64_LOG: i32 = 40;
pub const MATH_F64_LOG2: i32 = 41;
pub const MATH_F64_POW: i32 = 42;
pub const MATH_F64_SINH: i32 = 43;
pub const MATH_F64_COSH: i32 = 44;
pub const MATH_F64_TANH: i32 = 45;
pub const MATH_F64_HYPOT: i32 = 46;
pub const MATH_F64_CBRT: i32 = 47;
pub const MATH_F64_FMOD: i32 = 48;
pub const MATH_EXT_LAST_F2: i32 = 48; // F2: last MATH_EXT sub-opcode id
// F3: double-double sub-opcodes on the SAME 0xFE11 opcode (spec [[dd_math]]).
pub const DD_ADD: i32 = 49;
pub const DD_SUB: i32 = 50;
pub const DD_MUL: i32 = 51;
pub const DD_DIV: i32 = 52;
pub const DD_SQRT: i32 = 53;
pub const DD_NEG: i32 = 54;
pub const DD_ABS: i32 = 55;
pub const DD_CMP: i32 = 56;
pub const DD_FROM_F64: i32 = 57;
pub const DD_TO_F64: i32 = 58;
pub const DD_FROM_I64: i32 = 59;
pub const DD_TO_I64: i32 = 60;
pub const DD_FROM_F32: i32 = 61;
pub const DD_TO_F32: i32 = 62;
pub const DD_PRINT: i32 = 63;
pub const DD_MAX_SUB: i32 = 63;
// F5b: Q32.32 sub-opcodes on the SAME 0xFE11 opcode (spec [[q32_math]]).
pub const Q32_ADD: i32 = 64;
pub const Q32_SUB: i32 = 65;
pub const Q32_MUL: i32 = 66;
pub const Q32_DIV: i32 = 67;
pub const Q32_SQRT: i32 = 68;
pub const Q32_EQ: i32 = 69;
pub const Q32_NE: i32 = 70;
pub const Q32_LT: i32 = 71;
pub const Q32_GT: i32 = 72;
pub const Q32_LE: i32 = 73;
pub const Q32_GE: i32 = 74;
pub const Q32_MAX_SUB: i32 = 74;
// F5c: conversion-matrix sub-opcodes on the SAME 0xFE11 opcode (spec [[conv_math]]).
pub const CONV_Q32_FROM_I64: i32 = 75;
pub const CONV_Q32_TO_I64: i32 = 76;
pub const CONV_Q32_FROM_F64: i32 = 77;
pub const CONV_Q32_TO_F64: i32 = 78;
pub const CONV_Q32_FROM_FIXED: i32 = 79;
pub const CONV_Q32_TO_FIXED: i32 = 80;
pub const CONV_MAX_SUB: i32 = 80;
pub const OP_F64_EQ: u16 = 0xA5;
pub const OP_F64_NE: u16 = 0xA6;
pub const OP_F64_LT: u16 = 0xA7;
pub const OP_F64_GT: u16 = 0xA8;
pub const OP_F64_LE: u16 = 0xA9;
pub const OP_F64_GE: u16 = 0xAA;
pub const OP_I2F64: u16 = 0xAB;
pub const OP_F642I: u16 = 0xAC;
pub const OP_FIX2F64: u16 = 0xAD;
pub const OP_F642FIX: u16 = 0xAE;
pub const OP_F322F64: u16 = 0xAF;
pub const OP_F642F32: u16 = 0xB0;
pub const OP_VEC4F_ADD: u16 = 0xB1;
pub const OP_VEC4F_SUB: u16 = 0xB2;
pub const OP_VEC4F_MUL: u16 = 0xB3;
pub const OP_VEC4F_DOT: u16 = 0xB4;
pub const OP_VEC4F_DIV: u16 = 0xBF; // v23.7 (wire v9): lane-wise Q24.8 divide — divF contract per lane (0 divisor soft-lands to 0)
// v23.7 Gate 1 (wire v10): whole-vector pool field access (schema fw 4).
pub const OP_PL_LD4: u16 = 0xC0;    // a=slot, b=pfield -> four lane cells x,y,z,w (stale handle reads 0,0,0,0)
pub const OP_PL_ST4: u16 = 0xC1;    // a=slot, b=pfield; pops four (top = w) -> whole-vector store
/// v24 SPATIAL COLLIDE SCAN: a=A_type, b=B_type, c=touch_tf; extra words at
/// ADDR_EXTRA+extra*2: [rad_lo, rad_hi, enter_fn(0xFFFF=none), exit_fn,
/// ax_tf, ay_tf, bx_tf, by_tf]. One deterministic host service performs the
/// merged enter/exit edge scan (see spatial.zig) — the O(n^2) synthesized
/// pair loop collapses to a uniform-grid broadphase at P24 scale.
pub const OP_SPATSCAN: u16 = 0xC2;
/// v31 MERGED COLLIDE PASS: a=A_type, b=row count (1..=15), c=0 reserved;
/// extra words: [rad_lo, rad_hi, ax_tf, ay_tf, then per row (b_type,
/// touch_tf, enter_fn, exit_fn, bx_tf, by_tf)] — 4 + 6*b words. One
/// deterministic host service performs N adjacent same-(A,radius) rows as
/// ONE A-walk against ONE shared uniform grid (spatial.runScanMerged) —
/// the compiler PROVED the handlers order-invariant (collide_class:
/// Pure/Add) and the B-position-write-freedom that makes the tight true-r
/// window sound. v12 wire floor (see loader.zig); OP_SPATSCAN keeps the
/// exact legacy semantics for everything the proof rejects.
pub const OP_SPATSCAN_MERGED: u16 = 0xC4;
/// v32 TEXTURED INDEXED MESH PASS: a=vert arr, b=idx arr, c=uv arr;
/// pops rgba, tex, yaw, z, y, x, ni, nv -> render3d.draw3dit. draw3di's
/// pipeline with per-vertex UVs (2 int cells per vertex, 0..65535
/// sprite-local normalized — the v29 atlas convention) riding the 14B
/// stream's u,v slots (inert to the engine — no CPU renderer anymore —
/// content to GPU hosts,
/// hash-visible exactly like sprite u,v) and a texture id (sprite-domain
/// atlas rect) captured for the draw-list GPU feed. v13 wire floor (see
/// loader.zig): a pre-v13 loader would decode the 3-operand shape
/// operand-free and desync the stream SILENTLY (the SEL_W hazard class).
pub const OP_DRAW3DIT: u16 = 0xC5;
/// v24 PLANE SPLIT (P24): read one u32 word from the ASSET plane (asset.zig)
/// by word index. Operand-free — pops the i32 index, pushes the u32 word.
/// The plane is load-time constant content OUTSIDE c.mem: never hashed,
/// never snapshotted, never rolled back (the spatial-grid doctrine extended
/// to bulk assets). Reads past the loaded extent soft-land to 0, so the op
/// is PURE and hoistable. v11 wire floor (see loader.zig).
pub const OP_AREAD: u16 = 0xC3;
pub const OP_VEC4U_ADD: u16 = 0xB5;
pub const OP_VEC4U_PACK: u16 = 0xB6;
pub const OP_VEC4U_UNPACK: u16 = 0xB7;
pub const OP_TRY: u16 = 0xB8;      // a=rel offset to catch, b=catch-var slot
pub const OP_TRY_END: u16 = 0xB9;  // normal end of try body: drop handler
pub const OP_THROW: u16 = 0xBA;    // pops error value, unwinds to handler
pub const OP_DROP: u16 = 0xBB;     // pops and discards one cell

// ---------------- v54 (P26.4 rung 2): the i64/u64 opcode family ----------------
// The 64-bit integer scalars — pure no-operand stack ops on the two-cell
// convention (lo first, hi second — the f64 family's law). The SEMANTICS
// live HERE as pub fns (the single source): the VM's hot handlers call
// them AND the AOT bridge exports wrappers, so the interpreter and both
// AOT backends are bit-identical BY CONSTRUCTION (the f64/softfloat law,
// applied to exact integer math). Contracts mirror the 32-bit DIV_I/MOD_I
// law: y == 0 -> 0; i64::MIN / -1 -> i64::MIN (the wrap); i64::MIN % -1
// -> 0; shift counts mask & 63. Compares: signed (i64) vs unsigned (u64).
pub const OP_I64_ADD: u16 = 0xC6;
pub const OP_I64_SUB: u16 = 0xC7;
pub const OP_I64_MUL: u16 = 0xC8;
pub const OP_I64_DIV_S: u16 = 0xC9;
pub const OP_I64_DIV_U: u16 = 0xCA;
pub const OP_I64_MOD_S: u16 = 0xCB;
pub const OP_I64_MOD_U: u16 = 0xCC;
pub const OP_I64_NEG: u16 = 0xCD;
pub const OP_I64_SHL: u16 = 0xCE;
pub const OP_I64_SHR_S: u16 = 0xCF;
pub const OP_I64_SHR_U: u16 = 0xD0;
pub const OP_I64_AND: u16 = 0xD1;
pub const OP_I64_OR: u16 = 0xD2;
pub const OP_I64_XOR: u16 = 0xD3;
pub const OP_I64_EQ: u16 = 0xD4;
pub const OP_I64_NE: u16 = 0xD5;
pub const OP_I64_LT_S: u16 = 0xD6;
pub const OP_I64_LT_U: u16 = 0xD7;
pub const OP_I64_GT_S: u16 = 0xD8;
pub const OP_I64_GT_U: u16 = 0xD9;
pub const OP_I64_LE_S: u16 = 0xDA;
pub const OP_I64_LE_U: u16 = 0xDB;
pub const OP_I64_GE_S: u16 = 0xDC;
pub const OP_I64_GE_U: u16 = 0xDD;
pub const OP_I2I64: u16 = 0xDE;   // i32 -> i64 sign-extend
pub const OP_I642I: u16 = 0xDF;   // i64 -> i32 (low cell, wrap)
pub const OP_U2I64: u16 = 0xE0;   // i32 -> u64 zero-extend
pub const OP_F642I64: u16 = 0xE1; // f64 -> i64 (trunc toward zero, NaN->0, saturate)
pub const OP_I642F64: u16 = 0xE2; // i64 -> f64 (exact <= 2^53, RNE beyond)
pub const OP_U642F64: u16 = 0xE3; // u64 -> f64 (RNE)
pub const OP_F642U64: u16 = 0xE4; // f64 -> u64 (trunc toward zero, NaN->0, saturate [0, MAX])
// v78 OPT_RENDER Staged-B: the analytic draw plane (docs/OPT_RENDER.md
// section 8) — a = archetype slot; pops rgba, r, z, y, x; appends one packed
// 24 B row to the per-archetype ring outside c.mem.
pub const OP_DRAWQ: u16 = 0xE5;
// Slice C1 runtime string buffer opcodes (stack-form, no wire operands).
pub const OP_STR_SET: u16 = 0xF0;
pub const OP_STR_APPEND: u16 = 0xF1;
pub const OP_STR_CLEAR: u16 = 0xF2;
pub const OP_STR_INT: u16 = 0xF3;
pub const OP_AUDIO_RESET: u16 = 0xF4;
pub const OP_AUDIO_LOAD: u16 = 0xF5;
pub const OP_AUDIO_PLAY: u16 = 0xF6;
pub const OP_AUDIO_STOP: u16 = 0xF7;
pub const OP_AUDIO_GAIN: u16 = 0xF8;
pub const OP_AUDIO_MIX: u16 = 0xF9;
pub const OP_AUDIO_PLAY_AT: u16 = 0xFA;
pub const OP_AUDIO_LISTENER: u16 = 0xFB;
// Slice E1 soft shadows
pub const OP_LIGHT_RADIUS: u16 = 0xFC;
pub const OP_SHADOW_PCSS: u16 = 0xFD;
// Slice E2 all-caster opt-in
pub const OP_SHADOW_CASTERS: u16 = 0xFE00; // extended: 0xFE prefix + sub-op 0x00
// Slice 2 — deterministic simulation bridge opcodes (0xFE escape space)
pub const OP_SIM_SEED: u16 = 0xFE01;
pub const OP_SIM_RANDOM: u16 = 0xFE02;
pub const OP_SIM_RNG_U32: u16 = 0xFE03;
pub const OP_SIM_CLOCK: u16 = 0xFE04;
pub const OP_SIM_MATH: u16 = 0xFE05;
pub const OP_SIM_GRID: u16 = 0xFE06;
// Slice 4 — liblila_dom WebGL->Mosaic bridge
pub const OP_DOM_OP: u16 = 0xFE07;
// Slice 3b — oriented, non-uniformly scaled analytic box
pub const OP_DRAWQ_OBOX: u16 = 0xFE08;
pub const OP_DRAWQ_TMESH: u16 = 0xFE09;
pub const OP_DRAWQ_TERRAIN: u16 = 0xFE0A;
pub const OP_DRAWQ_LIGHT: u16 = 0xFE0B;
pub const OP_DRAWQ_SPOT: u16 = 0xFE0C;
pub const OP_DRAWQ_SUN: u16 = 0xFE0D;
pub const LUA: bool = cfg.LUA;
// Slice 15a — Lua runtime bridge (only linked when engine_config.LUA)
pub const OP_LUA_OP: u16 = 0xFE0E;
comptime {
    if (OP_SIM_SEED < OP_EXT_BASE or OP_LUA_OP > OP_EXT_BASE + 255)
        @compileError("sim bridge opcode outside the 0xFE00..0xFEFF escape space");
}

/// v54: the family's single-source semantics. Every fn is pure and exact
/// (deterministic integer math — no rounding, no UB: the divide guards
/// encode the wrap/soft-land contracts the 32-bit opcodes already follow).
pub fn i64Add(a: u64, b: u64) u64 {
    return a +% b;
}
pub fn i64Sub(a: u64, b: u64) u64 {
    return a -% b;
}
pub fn i64Mul(a: u64, b: u64) u64 {
    return a *% b;
}
pub fn i64DivS(a: u64, b: u64) u64 {
    const x: i64 = @bitCast(a);
    const y: i64 = @bitCast(b);
    if (y == 0) return 0;
    if (y == -1 and x == std.math.minInt(i64)) return a; // the wrap (x86 idiv's result)
    return @bitCast(@divTrunc(x, y));
}
pub fn i64DivU(a: u64, b: u64) u64 {
    if (b == 0) return 0;
    return a / b;
}
pub fn i64ModS(a: u64, b: u64) u64 {
    const x: i64 = @bitCast(a);
    const y: i64 = @bitCast(b);
    if (y == 0) return 0;
    if (y == -1) return 0; // MIN % -1 == 0 mathematically; the explicit guard avoids the overflow check
    return @bitCast(@rem(x, y));
}
pub fn i64ModU(a: u64, b: u64) u64 {
    if (b == 0) return 0;
    return a % b;
}
pub fn i64Neg(a: u64) u64 {
    return 0 -% a;
}
pub fn i64Shl(a: u64, count: u64) u64 {
    const sh: u6 = @intCast(count & 63);
    return a << sh;
}
pub fn i64ShrS(a: u64, count: u64) u64 {
    const sh: u6 = @intCast(count & 63);
    const x: i64 = @bitCast(a);
    return @bitCast(x >> sh);
}
pub fn i64ShrU(a: u64, count: u64) u64 {
    const sh: u6 = @intCast(count & 63);
    return a >> sh;
}
pub fn i64And(a: u64, b: u64) u64 {
    return a & b;
}
pub fn i64Or(a: u64, b: u64) u64 {
    return a | b;
}
pub fn i64Xor(a: u64, b: u64) u64 {
    return a ^ b;
}
pub fn i64Eq(a: u64, b: u64) i32 {
    return @intFromBool(a == b);
}
pub fn i64Ne(a: u64, b: u64) i32 {
    return @intFromBool(a != b);
}
pub fn i64LtS(a: u64, b: u64) i32 {
    const x: i64 = @bitCast(a);
    const y: i64 = @bitCast(b);
    return @intFromBool(x < y);
}
pub fn i64LtU(a: u64, b: u64) i32 {
    return @intFromBool(a < b);
}
pub fn i64GtS(a: u64, b: u64) i32 {
    const x: i64 = @bitCast(a);
    const y: i64 = @bitCast(b);
    return @intFromBool(x > y);
}
pub fn i64GtU(a: u64, b: u64) i32 {
    return @intFromBool(a > b);
}
pub fn i64LeS(a: u64, b: u64) i32 {
    const x: i64 = @bitCast(a);
    const y: i64 = @bitCast(b);
    return @intFromBool(x <= y);
}
pub fn i64LeU(a: u64, b: u64) i32 {
    return @intFromBool(a <= b);
}
pub fn i64GeS(a: u64, b: u64) i32 {
    const x: i64 = @bitCast(a);
    const y: i64 = @bitCast(b);
    return @intFromBool(x >= y);
}
pub fn i64GeU(a: u64, b: u64) i32 {
    return @intFromBool(a >= b);
}
pub fn i2i64(v: i32) u64 {
    return @bitCast(@as(i64, v));
}
/// F6b: Q24.8 raw cell -> full i64 value. Sign-extend, arithmetic shift by 8
/// (exact; identical to i64(int(x))). The result is i64, so it cannot be out
/// of range.
pub fn i64FromFixed(v: i32) u64 {
    return @bitCast(@as(i64, v) >> 8);
}
pub fn i642i(a: u64) i32 {
    return @truncate(@as(i64, @bitCast(a)));
}
pub fn u2i64(v: i32) u64 {
    return @as(u64, @bitCast(@as(i64, v))) & 0xFFFFFFFF;
}


/// EXPERIMENT-adjacent (v23.9): dynamic-opcode histogram names.
/// Generated mechanically from the OP_* constants above — keep in sync
/// via the comptime count check below.
pub fn opName(op: u16) ?[]const u8 {
    if (comptime LUA) {
        if (op == OP_LUA_OP) return "LUA_OP";
    }
    return switch (op) {
        OP_MESH_TILE => "MESH_TILE",
        OP_PUSH_S8 => "PUSH_S8",
        OP_PUSH_POOL => "PUSH_POOL",
        OP_PUSH64 => "PUSH64",
        OP_LD_LOCAL => "LD_LOCAL",
        OP_ST_LOCAL => "ST_LOCAL",
        OP_LD_GLBL => "LD_GLBL",
        OP_ST_GLBL => "ST_GLBL",
        OP_LD_ENT => "LD_ENT",
        OP_ST_ENT => "ST_ENT",
        OP_ADD_F => "ADD_F",
        OP_SUB_F => "SUB_F",
        OP_MUL_F => "MUL_F",
        OP_DIV_F => "DIV_F",
        OP_ADD_I => "ADD_I",
        OP_SUB_I => "SUB_I",
        OP_MUL_I => "MUL_I",
        OP_DIV_I => "DIV_I",
        OP_MOD_I => "MOD_I",
        OP_AND_I => "AND_I",
        OP_OR_I => "OR_I",
        OP_XOR_I => "XOR_I",
        OP_SHL => "SHL",
        OP_SHR => "SHR",
        OP_AND_B => "AND_B",
        OP_OR_B => "OR_B",
        OP_NOT_B => "NOT_B",
        OP_NEG => "NEG",
        OP_EQ_F => "EQ_F",
        OP_NE_F => "NE_F",
        OP_LT_F => "LT_F",
        OP_GT_F => "GT_F",
        OP_LE_F => "LE_F",
        OP_GE_F => "GE_F",
        OP_EQ_I => "EQ_I",
        OP_NE_I => "NE_I",
        OP_LT_I => "LT_I",
        OP_GT_I => "GT_I",
        OP_LE_I => "LE_I",
        OP_GE_I => "GE_I",
        OP_SIN => "SIN",
        OP_COS => "COS",
        OP_RAND_MAX => "RAND_MAX",
        OP_ANIM => "ANIM",
        OP_KEY => "KEY",
        OP_JMP => "JMP",
        OP_JZ => "JZ",
        OP_JNZ => "JNZ",
        OP_FOR_BGN => "FOR_BGN",
        OP_FOR_ADV => "FOR_ADV",
        OP_SPAWN => "SPAWN",
        OP_KILL => "KILL",
        OP_SFX => "SFX",
        OP_MUSIC => "MUSIC",
        OP_STOP_MUSIC => "STOP_MUSIC",
        OP_GOTO => "GOTO",
        OP_DRAW => "DRAW",
        OP_DRAW_TEXT => "DRAW_TEXT",
        OP_DRAW_NUM => "DRAW_NUM",
        OP_CALL_TBL => "CALL_TBL",
        OP_COUNT => "COUNT",
        OP_RET => "RET",
        OP_CALL_FN => "CALL_FN",
        OP_I2F => "I2F",
        OP_F2I => "F2I",
        OP_SHAKE => "SHAKE",
        OP_CAMERA => "CAMERA",
        OP_MUSIC_VOL => "MUSIC_VOL",
        OP_SAVE => "SAVE",
        OP_SAVED => "SAVED",
        OP_DIST => "DIST",
        OP_ATAN2 => "ATAN2",
        OP_CAM_X => "CAM_X",
        OP_CAM_Y => "CAM_Y",
        OP_SWEPT => "SWEPT",
        OP_COLLIDE_MASK => "COLLIDE_MASK",
        OP_FOR_MASK_BGN => "FOR_MASK_BGN",
        OP_FOR_MASK_ADV => "FOR_MASK_ADV",
        OP_FSM_NEXT => "FSM_NEXT",
        OP_SEL => "SEL",
        OP_LD_GARR => "LD_GARR",
        OP_ST_GARR => "ST_GARR",
        OP_LD_EARR => "LD_EARR",
        OP_ST_EARR => "ST_EARR",
        OP_DUP => "DUP",
        OP_CAM3 => "CAM3",
        OP_PROJ3 => "PROJ3",
        OP_PROJ_X => "PROJ_X",
        OP_PROJ_Y => "PROJ_Y",
        OP_PROJ_OK => "PROJ_OK",
        OP_DRAW3D => "DRAW3D",
        OP_QUAT_AA => "QUAT_AA",
        OP_Q_MUL => "Q_MUL",
        OP_M4_QT => "M4_QT",
        OP_M4_MUL => "M4_MUL",
        OP_SKIN3 => "SKIN3",
        OP_DRAW3DI => "DRAW3DI",
        OP_RET_V => "RET_V",
        OP_RET_GET => "RET_GET",
        OP_ITER_POP => "ITER_POP",
        OP_KEY_EDGE => "KEY_EDGE",
        OP_DIST_NEAR => "DIST_NEAR",
        OP_M4_LOOK => "M4_LOOK",
        OP_F32_ADD => "F32_ADD",
        OP_F32_SUB => "F32_SUB",
        OP_F32_MUL => "F32_MUL",
        OP_F32_DIV => "F32_DIV",
        OP_F32_SQRT => "F32_SQRT",
        OP_F32_EQ => "F32_EQ",
        OP_F32_NE => "F32_NE",
        OP_F32_LT => "F32_LT",
        OP_F32_GT => "F32_GT",
        OP_F32_LE => "F32_LE",
        OP_F32_GE => "F32_GE",
        OP_I2F32 => "I2F32",
        OP_F322I => "F322I",
        OP_FIX2F32 => "FIX2F32",
        OP_F322FIX => "F322FIX",
        OP_FMA_F32 => "FMA_F32",
        OP_ROTOR_MUL => "ROTOR_MUL",
        OP_ROTOR_PT => "ROTOR_PT",
        OP_ROTOR_NRM => "ROTOR_NRM",
        OP_PHYS_RESET => "PHYS_RESET",
        OP_PHYS_ADD_BOX => "PHYS_ADD_BOX",
        OP_PHYS_ADD_SPHERE => "PHYS_ADD_SPHERE",
        OP_PHYS_ADD_CAPSULE => "PHYS_ADD_CAPSULE",
        OP_PHYS_OVERLAP => "PHYS_OVERLAP",
        OP_PHYS_RAY => "PHYS_RAY",
        OP_PHYS_HIT => "PHYS_HIT",
        OP_PHYS_RAY_HIT => "PHYS_RAY_HIT",
        OP_TEX_SET => "TEX_SET",
        OP_PHYS_STATUS => "PHYS_STATUS",
        OP_PHYS_GRAVITY => "PHYS_GRAVITY",
        OP_PHYS_ADD_BODY => "PHYS_ADD_BODY",
        OP_PHYS_BODY => "PHYS_BODY",
        OP_PL_PUSH => "PL_PUSH",
        OP_PL_REM => "PL_REM",
        OP_PL_LEN => "PL_LEN",
        OP_PL_LD => "PL_LD",
        OP_PL_LD64 => "PL_LD64",
        OP_PL_ST64 => "PL_ST64",
        OP_SEL_W => "SEL_W",
        OP_PL_ST => "PL_ST",
        OP_PL_FOR_BGN => "PL_FOR_BGN",
        OP_PL_FOR_ADV => "PL_FOR_ADV",
        OP_AGG => "AGG",
        OP_PSORT => "PSORT",
        OP_M_PUT => "M_PUT",
        OP_M_GET => "M_GET",
        OP_M_DEL => "M_DEL",
        OP_M_LEN => "M_LEN",
        OP_RAY => "RAY",
        OP_RAY_X => "RAY_X",
        OP_RAY_Y => "RAY_Y",
        OP_ASTAR => "ASTAR",
        OP_FRAME => "FRAME",
        OP_DRAW_NUMZ => "DRAW_NUMZ",
        OP_STR_SET => "STR_SET",
        OP_STR_APPEND => "STR_APPEND",
        OP_STR_CLEAR => "STR_CLEAR",
        OP_STR_INT => "STR_INT",
        OP_AUDIO_RESET => "AUDIO_RESET",
        OP_AUDIO_LOAD => "AUDIO_LOAD",
        OP_AUDIO_PLAY => "AUDIO_PLAY",
        OP_AUDIO_STOP => "AUDIO_STOP",
        OP_AUDIO_GAIN => "AUDIO_GAIN",
        OP_AUDIO_MIX => "AUDIO_MIX",
        OP_AUDIO_PLAY_AT => "AUDIO_PLAY_AT",
        OP_AUDIO_LISTENER => "AUDIO_LISTENER",
        OP_LIGHT_RADIUS => "LIGHT_RADIUS",
        OP_SHADOW_PCSS => "SHADOW_PCSS",
        OP_SHADOW_CASTERS => "SHADOW_CASTERS",
        OP_SIM_SEED => "SIM_SEED",
        OP_SIM_RANDOM => "SIM_RANDOM",
        OP_SIM_RNG_U32 => "SIM_RNG_U32",
        OP_SIM_CLOCK => "SIM_CLOCK",
        OP_SIM_MATH => "SIM_MATH",
        OP_SIM_GRID => "SIM_GRID",
        OP_DOM_OP => "DOM_OP",
        OP_DRAWQ_OBOX => "DRAWQ_OBOX",
        OP_DRAWQ_TMESH => "DRAWQ_TMESH",
        OP_DRAWQ_TERRAIN => "DRAWQ_TERRAIN",
        OP_DRAWQ_LIGHT => "DRAWQ_LIGHT",
        OP_DRAWQ_SPOT => "DRAWQ_SPOT",
        OP_DRAWQ_SUN => "DRAWQ_SUN",
        OP_NOISE1 => "NOISE1",
        OP_NOISE2 => "NOISE2",
        OP_M_NEXT => "M_NEXT",
        OP_M_NEXT_V => "M_NEXT_V",
        OP_M_NEXT_C => "M_NEXT_C",
        OP_QPUSH => "QPUSH",
        OP_QPOP => "QPOP",
        OP_QLEN => "QLEN",
        OP_SPUSH => "SPUSH",
        OP_SPOP => "SPOP",
        OP_SLEN => "SLEN",
        OP_SPEEK => "SPEEK",
        OP_AFILL => "AFILL",
        OP_ACOPY => "ACOPY",
        OP_ASHUF => "ASHUF",
        OP_AFIND => "AFIND",
        OP_ACOUNT => "ACOUNT",
        OP_F64_ADD => "F64_ADD",
        OP_F64_SUB => "F64_SUB",
        OP_F64_MUL => "F64_MUL",
        OP_F64_DIV => "F64_DIV",
        OP_F64_SQRT => "F64_SQRT",
        OP_F64_SIN => "F64_SIN",
        OP_F64_COS => "F64_COS",
        OP_MATH_EXT => "MATH_EXT",
        OP_DD_FMA => "DD_FMA",
        OP_RET_DD => "RET_DD",
        OP_RET_GET_DD => "RET_GET_DD",
        OP_I64_FROM_FIXED => "I64_FROM_FIXED",
        OP_DD_FROM_Q32 => "DD_FROM_Q32",
        OP_Q32_FROM_DD => "Q32_FROM_DD",
        OP_F64_EQ => "F64_EQ",
        OP_F64_NE => "F64_NE",
        OP_F64_LT => "F64_LT",
        OP_F64_GT => "F64_GT",
        OP_F64_LE => "F64_LE",
        OP_F64_GE => "F64_GE",
        OP_I2F64 => "I2F64",
        OP_F642I => "F642I",
        OP_FIX2F64 => "FIX2F64",
        OP_F642FIX => "F642FIX",
        OP_F322F64 => "F322F64",
        OP_F642F32 => "F642F32",
        OP_VEC4F_ADD => "VEC4F_ADD",
        OP_VEC4F_SUB => "VEC4F_SUB",
        OP_VEC4F_MUL => "VEC4F_MUL",
        OP_VEC4F_DOT => "VEC4F_DOT",
        OP_VEC4F_DIV => "VEC4F_DIV",
        OP_PL_LD4 => "PL_LD4",
        OP_PL_ST4 => "PL_ST4",
        OP_SPATSCAN => "SPATSCAN",
        OP_AREAD => "AREAD",
        OP_SPATSCAN_MERGED => "SPATSCAN_MERGED",
        OP_DRAW3DIT => "DRAW3DIT",
        OP_VEC4U_ADD => "VEC4U_ADD",
        OP_VEC4U_PACK => "VEC4U_PACK",
        OP_VEC4U_UNPACK => "VEC4U_UNPACK",
        OP_TRY => "TRY",
        OP_TRY_END => "TRY_END",
        OP_THROW => "THROW",
        OP_DROP => "DROP",
        OP_I64_ADD => "I64_ADD",
        OP_I64_SUB => "I64_SUB",
        OP_I64_MUL => "I64_MUL",
        OP_I64_DIV_S => "I64_DIV_S",
        OP_I64_DIV_U => "I64_DIV_U",
        OP_I64_MOD_S => "I64_MOD_S",
        OP_I64_MOD_U => "I64_MOD_U",
        OP_I64_NEG => "I64_NEG",
        OP_I64_SHL => "I64_SHL",
        OP_I64_SHR_S => "I64_SHR_S",
        OP_I64_SHR_U => "I64_SHR_U",
        OP_I64_AND => "I64_AND",
        OP_I64_OR => "I64_OR",
        OP_I64_XOR => "I64_XOR",
        OP_I64_EQ => "I64_EQ",
        OP_I64_NE => "I64_NE",
        OP_I64_LT_S => "I64_LT_S",
        OP_I64_LT_U => "I64_LT_U",
        OP_I64_GT_S => "I64_GT_S",
        OP_I64_GT_U => "I64_GT_U",
        OP_I64_LE_S => "I64_LE_S",
        OP_I64_LE_U => "I64_LE_U",
        OP_I64_GE_S => "I64_GE_S",
        OP_I64_GE_U => "I64_GE_U",
        OP_I2I64 => "I2I64",
        OP_I642I => "I642I",
        OP_U2I64 => "U2I64",
        OP_F642I64 => "F642I64",
        OP_I642F64 => "I642F64",
        OP_U642F64 => "U642F64",
        OP_F642U64 => "F642U64",
        OP_DRAWQ => "DRAWQ",
        else => null,
    };
}
