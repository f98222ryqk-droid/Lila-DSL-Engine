//! .libyte loader: parses the binary into flat-memory structures and decodes
//! the Huffman bitstream into the instruction array (decode-once; index-based
//! jumps at runtime). Mirrors compiler/src/libyte.rs EXACTLY.

const std = @import("std");
const c = @import("core.zig");
const ent = @import("entity.zig");
const asset = @import("asset.zig"); // v24: the no-hash content plane (P24 plane split)
const texmap = @import("texmap.zig"); // v29: sprite->atlas-rect host plane — cleared per load (ids are cart-local)
const pak = @import("pak.zig"); // v49: the .lilapak plane — cleared per load (the manifest pins the cart)
const drawq_plane = @import("drawq_plane.zig"); // v78 Staged-B: the analytic draw plane — rings configured per load
const layout = @import("layout.zig");
const out_arena = @import("out_arena.zig");

/// v1.0 S1: EXTRA operand words live in the OutArena, not c.mem.
fn exWr16(off: u32, v: u16) void {
    out_arena.writeU16(.extra, off, v) catch unreachable; // capacity pre-checked
}

/// scratch for entropy-coded text payloads (MAX_TEXTS x (1 + TEXT_STRIDE))
var text_buf: [4608]u8 = undefined;

/// Byte reader with truncation detection. The v1 reader returned 0 for
/// reads past EOF, which let a truncated file decode to garbage with
/// ERR_OK. Now any read that walks off the end sets `truncated`, and the
/// section loops check it — a short file fails loudly as ERR_TRUNCATED.
const Br = struct {
    b: []const u8,
    pos: usize,
    truncated: bool = false,

    fn u8r(r: *Br) u8 {
        if (r.pos >= r.b.len) {
            r.truncated = true;
            return 0;
        }
        const v = r.b[r.pos];
        r.pos += 1;
        return v;
    }
    fn u16r(r: *Br) u16 {
        return @as(u16, r.u8r()) | (@as(u16, r.u8r()) << 8);
    }
    fn u32r(r: *Br) u32 {
        return @as(u32, r.u16r()) | (@as(u32, r.u16r()) << 16);
    }
    fn i32r(r: *Br) i32 { return @bitCast(r.u32r()); }
    fn take(r: *Br, n: usize) []const u8 {
        if (r.pos + n > r.b.len) {
            // clamp AND flag: callers that need the exact length check
            // `truncated` or compare the slice length
            const s = r.b[r.pos..];
            r.pos = r.b.len;
            r.truncated = true;
            return s;
        }
        const s = r.b[r.pos .. r.pos + n];
        r.pos += n;
        return s;
    }
    fn str8(r: *Br) []const u8 {
        const n = r.u8r();
        return r.take(n);
    }
};

/// Load and decode. Returns 0 on success or negative error code.
/// v6 contract: over-limit games fail LOUDLY with a specific ERR_LIMIT_*
/// code (silent clamping was a toy-engine behavior — it corrupted games
/// that outgrew the engine build without telling anyone).
///
/// Transactional (v14 hardening): a failed load leaves the engine counts
/// zeroed, so a host that ignores the error code runs an empty game
/// instead of executing a half-parsed schema. `c.last_error` carries the
/// code either way.
pub fn load(blob: []const u8) i32 {
    // v17: edge-register maintenance is gated on the game actually using
    // OP_KEY_EDGE (detected during decode below). Reset every load — a
    // hot-swap to an edge-free game must stop maintaining the registers.
    c.uses_edges = false;
    const rc = loadInner(blob);
    // v25: every load path (success AND failed parse) rewrote flat memory
    // through raw stores/memcpys that bypass write tracking — invalidate
    // the whole cached-page set. ~1us; correctness before speed.
    c.invalidateHashAll();
    if (rc != c.ERR_OK) {
        // roll back the section counts a partial parse had published —
        // every runtime accessor gates on these, so the soft-landing
        // contract holds even for hosts that soldier on after failure
        c.n_tfs = 0; c.n_entities = 0; c.n_fns = 0; c.n_tables = 0; c.n_scenes = 0;
        c.n_sprites = 0; c.n_tracks = 0; c.n_sfx = 0; c.n_anims = 0; c.n_texts = 0;
        c.n_keys = 0; c.pool_len = 0; c.instr_count = 0;
        c.n_fsms = 0;
        c.n_arrs = 0;
        c.n_par_groups = 0;
        c.n_pools = 0;
        c.n_dicts = 0;
        // v56: the loc surface rolls back with the section counts — a
        // failed load must leave no selectable locale (n_locales 0, every
        // accessor gates on it)
        c.n_locales = 0;
        c.loc_active = 0;
        // v23.9: disarm the pre-decoded cache — a failed load must not
        // leave a stale decode arming the fast path against the old code.
        c.code_dec_n = 0;
    }
    // v23.9: success — decode the (immutable) code section into the
    // native-word cache. From here until the next load, every interpreter
    // fetch is one struct load instead of a 13-byte assembly.
    // v69: fuse UNLESS the debugger already has a hook armed (a breakpoint
    // set before load must see every pc; recompute_hook re-decodes on
    // every later transition, so this is the one load-time crossing).
    if (rc == c.ERR_OK) {
        const dbg = @import("lila_debug.zig");
        c.decodeCode(!dbg.hook_enabled);
    }
    c.last_error = rc;
    return rc;
}

fn loadInner(blob: []const u8) i32 {
    // E10.3c v21 LEGACY WRAPPER: [LIBY][u16 21][u16 0x8000] + exact original
    // v1..v20 cart. Unwrap and run the original parser — the lossless lift.
    if (blob.len >= 8 and std.mem.eql(u8, blob[0..4], "LIBY")) {
        const pv: u16 = @as(u16, blob[4]) | (@as(u16, blob[5]) << 8);
        const pf: u16 = @as(u16, blob[6]) | (@as(u16, blob[7]) << 8);
        if (pv == 21 and pf == 0x8000) return loadInner(blob[8..]);
    }
    // reset engine-global state
    c.n_tfs = 0; c.n_entities = 0; c.n_fns = 0; c.n_tables = 0; c.n_scenes = 0;
    c.n_sprites = 0; c.n_tracks = 0; c.n_sfx = 0; c.n_anims = 0; c.n_texts = 0;
    c.n_keys = 0; c.pool_len = 0; c.instr_count = 0;
    // v1.0 S1: CODE/EXTRA/STREAM live in the OutArena; reserve and reset the
    // simulation hash boundary to the fixed map end before parsing.
    out_arena.ensure(.code, @as(usize, c.MAX_INSTR) * c.INSTR_SIZE) catch return c.ERR_LIMIT_OUT_ARENA;
    out_arena.ensure(.extra, c.EXTRA_BYTES) catch return c.ERR_LIMIT_OUT_ARENA;
    out_arena.ensure(.stream, 4 + @as(usize, c.MAX_VERTS) * 14) catch return c.ERR_LIMIT_OUT_ARENA;
    layout.setSimUsed(c.ADDR_POOLPLANE);
    // v29: a fresh cart invalidates the texture mapping plane — sprite ids
    // are cart-local; a stale rect would map the new cart's sprites onto
    // the old atlas silently. Hosts re-install from the new manifest.
    texmap.reset();
    // v49: the pack plane falls with it — the pak's manifest pins the
    // PREVIOUS cart's libyte sha256; views into a stale pairing are a
    // silent content bug (the same rule, one line down).
    pak.reset();
    // v78 Staged-B: the analytic draw plane resets with every load — the
    // rings are the CART's (the drawq slot table), never the frame's; a
    // hot-swap must never see the previous cart's rows or configuration
    // (the texmap/pak reset class, one plane down).
    drawq_plane.resetOnLoad();
    // v23.9: disarm the pre-decoded cache for the duration of the parse —
    // decodeCode() re-arms it on the success path in load().
    c.code_dec_n = 0;
    c.n_fsms = 0;
    c.n_arrs = 0;
    c.n_pools = 0;
    c.n_dicts = 0;
    // v8 regions zero every load (fitted-kind 0 = absent, span 0 = no table)
    @memset(c.mem[c.ADDR_FSM..c.MAP_END], 0);
    // v55: dispatch plane zero EVERY load. The tables loop below writes
    // only the cart's mapped keys — a previous cart's entries SURVIVED a
    // reload (stale dispatch: cart A's key 5 -> fn 9 silently applied to
    // cart B — the v29 texmap reset class, found by this rung's recon).
    // [ADDR_TABLES, ADDR_SCENES) is inside the hashed image; a fresh boot
    // already has zeros here (byte-neutral for every banked hash), a
    // reload now cleans. The fn/scene/pool sections need no such memset —
    // the loader rewrites every slot they use; the tables plane was the
    // one sparse-written section.
    @memset(c.mem[c.ADDR_TABLES..c.ADDR_SCENES], 0);
    // v55: wide dispatch plane reset (sentinel fill — see core.zig), the
    // same reload law one plane down. Module state, so nothing hashed moves.
    c.tblWideReset();
    // v56: the loc plane falls with it — selection, count, and every
    // variant row (a previous cart's French surviving into the next
    // cart's load is the v29 texmap / v55 stale-dispatch class, one plane
    // down). Module state, so nothing hashed moves.
    c.locReset();
    // v11: array planes zero every load (fresh-game semantics; entity slots
    // additionally zero their array rows at spawn). NOT inside the FSM range:
    // arrays live after MAP_END and must not perturb legacy memory hashes.
    // v93 slice 1: base+length from the runtime LayoutTable.
    const arr_base = @import("layout.zig").addr(.arrays);
    const arr_len = @import("layout.zig").len(.arrays);
    @memset(c.mem[arr_base .. arr_base + arr_len], 0);
    // v20: pool plane zero every load (counts/gens/cells). Legacy games
    // never address the tail (it is beyond every v1..v17 region) so this
    // memset is byte-neutral for them — the hash chain stays identical.
    // v90: the pool plane base+end read from the runtime LayoutTable
    const pool_base = @import("layout.zig").addr(.pools);
    const pool_len = @import("layout.zig").len(.pools);
    @memset(c.mem[pool_base .. pool_base + pool_len], 0);
    c.n_pools = 0;
    c.pool_denied_total = 0; // per-game diagnostic (module state, never hashed)

    var r = Br{ .b = blob, .pos = 0 };
    if (r.take(4).len < 4 or !std.mem.eql(u8, blob[0..4], "LIBY")) return c.ERR_MAGIC;
    const ver = r.u16r();
    // v3 = the optimizer format (v8): FSM bit-plane tables + fitted sfx.
    // v17: v4 = the expression-language format (appended opcodes 0x60..0x65:
    // RET_V/RET_GET/ITER_POP/KEY_EDGE/DIST_NEAR/M4_LOOK). Layout is v3's.
    // v20: v5 = the pools + memory-tier format (appended opcodes 0x76..;
    // pool schema trailer flags bit 4; mem_mb header word after the v2
    // block). Pre-v20 runtimes reject v5 by version, never by misdecode.
    // v23.5: v6 = the baked cold-data format (mesh import) — the v6 trailer
    // (u16 count, then per entry [arr_id u16][n_cells u32][cells i32]) is
    // parsed at the very end of load(), after the array schema assigned
    // plane bases. Pre-v23.5 runtimes reject v6 by version.
    // v24 PLANE SPLIT: v11 = OP_AREAD (0xC3) and/or an embedded ASSET
    // trailer ([u32 byte count][raw bytes] at the very end of the file,
    // count ALWAYS present) and/or OP_SPATSCAN (0xC2 — the deferred floor
    // fix; pre-v11 loaders decoded both ops as no-operand and silently
    // desynced). Pre-v24 runtimes reject v11 by version, loudly.
    // v31 MERGED COLLIDE PASS: v12 = OP_SPATSCAN_MERGED (0xC4, N same-A
    // rows in one pass; 4 + 6*count extra words, the count rides operand b).
    // A pre-v31 loader's unknown-op arm decodes it as no-operand and
    // SILENTLY DESYNCS the instruction stream (the SEL_W hazard class),
    // so any file carrying it is written v12 and rejected loudly by
    // every older runtime. v12 files carry every v11 block (including
    // the mandatory asset-trailer count).
    // v54 (P26.4 rung 2): v14 = the i64/u64 opcode family + schema tags.
    // v55 (P26.4 rung 3): v15 = the wide dispatch trailer (flags bit 7) —
    // tables with keys above 255 or more than 255 entries. A pre-v15
    // runtime rejects the header loudly instead of parsing the cart with
    // the wide dispatch silently missing (every wide-keyed behavior call
    // would strand on an unmapped key — the silent-data-loss class).
    // v56 (P26.4 rung 4, the LAST audit item): v16 = the locale trailer
    // (flags bit 8) — text locale variants (`#a@N`). A pre-v16 runtime
    // rejects the header loudly instead of parsing the cart with the
    // variants silently missing (every locale-1+ draw would strand on the
    // default string — the same silent-data-loss class, one domain down).
    if (ver != 1 and ver != 2 and ver != 3 and ver != 4 and ver != 5 and ver != 6 and ver != 7 and ver != 8 and ver != 9 and ver != 10 and ver != 11 and ver != 12 and ver != 13 and ver != 14 and ver != 15 and ver != 16 and ver != 18 and ver != 19 and ver != 20 and ver != 21) return c.ERR_VERSION;
    // v79: ver 17 is REFUSED ON SIGHT — the retired v78 5-pop drawq arity.
    // A v17 cart would MISEXECUTE on this runtime (five pops against the
    // leaf's six: the stack desyncs and every row after the first lands
    // on garbage — silent geometry corruption, the worst class). Loud,
    // never a downgrade-and-pray: ERR_VERSION names the dead wire.
    if (ver == 17) return c.ERR_VERSION;
    const flags = r.u16r();
    // v55 TAMPER FLOOR: bit 7 set requires ver >= 15; ver == 15 requires
    // bit 7 (v15 is emitted only for wide tables — a v15 header without
    // the trailer is a lie about the layout). BOTH directions fire
    // ERR_BAD_HEADER. v56 note: the law was widened from `ver == 15` to
    // `ver >= 15` — as written at v55 it would have rejected every FUTURE
    // version that carries wide tables (a v16 cart with bit 7 is legal:
    // both trailers, ver 16 > ver 15's floor). The v55 fires keep their
    // codes: ver 14 + bit 7 -> -6, ver 15 + bit 7 cleared -> -6, and the
    // full tamper-down leaves orphan bytes the trailing-consumption gate
    // rejects.
    if ((flags & 128 != 0) and ver < 15) return c.ERR_BAD_HEADER;
    if ((flags & 128 == 0) and ver == 15) return c.ERR_BAD_HEADER;
    // v56 TAMPER FLOOR: ver 16 <=> flags bit 8, BOTH directions (v16 is
    // emitted only when locale variants exist — the same total law v55
    // had at its own ceiling). A v16 header with the bit cleared, or the
    // bit set on a pre-v16 header, is a lie about the section layout: the
    // trailer's bytes would be misparsed as entity-schema bytes (or,
    // tampered down with the bit cleared, stranded as orphans the
    // trailing-consumption gate rejects). One law, three fires.
    // E10.3c note: widened from the exact `ver == 16` ceiling law to the
    // forward-compatible floor law (bit 8 requires ver >= 16; ver 16 still
    // requires the bit), matching the v55 bit-7 pattern so v21 can carry
    // locale variants and other later trailers together.
    if ((flags & 256 != 0) and ver < 16) return c.ERR_BAD_HEADER;
    if ((flags & 256 == 0) and ver == 16) return c.ERR_BAD_HEADER;
    // E10.3c STORAGE-WIDTH TAMPER FLOOR: bit 10 (the v21 storage-width
    // trailer) requires ver >= 21, and a native v21 cart requires the bit
    // (legacy wrappers were unwrapped at the top of loadInner).
    if ((flags & 1024 != 0) and ver < 21) return c.ERR_BAD_HEADER;
    if ((flags & 1024 == 0) and ver == 21) return c.ERR_BAD_HEADER;
    // v78 STAGED-B TAMPER FLOOR: bit 9 (the drawq slot-table trailer, the
    // LAST trailer after the asset trailer) requires ver >= 17, and a v18
    // header (the only live drawq wire — 17 is refused above) requires the
    // bit. BOTH directions fire ERR_BAD_HEADER: a tampered-down header
    // strands the trailer's bytes for the trailing-consumption gate, a
    // tampered-up bit misparses entity-schema bytes as the slot table —
    // one law, three fires (the v55/v56 pattern).
    if ((flags & 512 != 0) and ver < 17) return c.ERR_BAD_HEADER;
    // v20 (extended opcode escape) may omit the drawq trailer; v18/v19 are
    // drawq-only wires and still require bit 9.
    if ((flags & 512 == 0) and (ver == 18 or ver == 19)) return c.ERR_BAD_HEADER;
    c.game_w = r.u16r();
    c.game_h = r.u16r();
    c.game_wrap = (flags & 1) != 0;
    c.n_entities = r.u8r();
    const n_fns = r.u16r();
    c.n_fns = n_fns;
    const n_tables = r.u8r();
    c.n_tables = n_tables;
    const n_scenes = r.u8r();
    c.n_scenes = n_scenes;

    // v2 capacity + world header: the game declares the entity slots it
    // needs and (v7) its simulation bounds; the engine build must provide
    // them (ERR_LIMIT_ENTITIES / world defaults to screen otherwise).
    // v1 files carry no capacity: they need the default 512, world = screen.
    var cap_ent: u32 = 512;
    if (ver >= 2) {
        cap_ent = r.u32r();
        const world_packed = r.u32r(); // v7: world_w | world_h << 16 (0 = screen)
        const pw: u32 = world_packed & 0xFFFF;
        const ph: u32 = (world_packed >> 16) & 0xFFFF;
        // world defaults to the screen per axis (old v2 files: reserved=0)
        c.game_world_w = if (pw != 0) pw else c.game_w;
        c.game_world_h = if (ph != 0) ph else c.game_h;
        // v5: the memory tier word. 0 = engine default. A game built for a
        // bigger flat image than this build profile is a LOUD load error —
        // the same capacity contract as entities (never silent clipping).
        if (ver >= 5) {
            const game_mem_mb = r.u32r();
            if (game_mem_mb != 0 and game_mem_mb > c.MEM_SIZE / (1024 * 1024)) {
                return c.ERR_LIMIT_MEM;
            }
        }
    } else {
        c.game_world_w = c.game_w;
        c.game_world_h = c.game_h;
    }
    if (cap_ent > c.MAX_ENT) return c.ERR_LIMIT_ENTITIES;
    if (c.n_entities > c.MAX_TYPES) return c.ERR_LIMIT_TYPES; // more entity types than this build's profile
    if (n_fns > c.MAX_FNS) return c.ERR_LIMIT_FNS;
    if (n_tables > c.MAX_TABLES) return c.ERR_LIMIT_TABLES;
    if (n_scenes > c.MAX_SCENES) return c.ERR_LIMIT_SCENES;

    // atom name table (skip — debug only)
    const n_atoms = r.u16r();
    var i: u32 = 0;
    while (i < n_atoms) : (i += 1) { _ = r.str8(); }
    if (r.truncated) return c.ERR_TRUNCATED;

    // domain lists (skip — operands embed domain positions)
    var d: u32 = 0;
    while (d < 7) : (d += 1) {
        const n = r.u16r();
        var k: u32 = 0;
        while (k < n) : (k += 1) { _ = r.u16r(); }
    }
    if (r.truncated) return c.ERR_TRUNCATED;

    // texts
    const n_texts = r.u16r();
    if (r.truncated) return c.ERR_TRUNCATED;
    if (n_texts > c.MAX_TEXTS) return c.ERR_LIMIT_TEXTS;
    c.n_texts = n_texts;
    if (flags & 2 != 0) {
        // dictionary synthesis (v8): text payload entropy-coded with a
        // per-game canonical Huffman dictionary shipped inline. The decode
        // LUT builder is IDENTICAL to the opcode one — one tiny decoder
        // serves every packed section; no generic inflate library exists.
        const n_dict = r.u16r();
        var dlens = [_]u8{0} ** 256;
        var dcodes = [_]u16{0} ** 256;
        var k: u32 = 0;
        while (k < n_dict) : (k += 1) {
            const sym = r.u8r();
            const l = r.u8r();
            dlens[sym] = l;
            // canonical code assignment mirrors huffman.canonical_codes:
            // syms arrive sorted by (len, sym); assign sequential codes
        }
        // recompute canonical codes from lengths
        {
            var code: u16 = 0;
            var l: u8 = 1;
            while (l <= 8) : (l += 1) {
                var s: u32 = 0;
                while (s < 256) : (s += 1) {
                    if (dlens[s] == l) {
                        dcodes[s] = code;
                        code += 1;
                    }
                }
                code <<= 1;
            }
        }
        const total = r.u32r();
        const packed_len = r.u32r();
        const packed_bytes = r.take(packed_len);
        if (total > text_buf.len) return c.ERR_HUFF;
        // decode (MSB-first bit peek, 8-bit LUT — same as opcodes)
        var bitpos: u32 = 0;
        var tdec: u32 = 0;
        var tdec_lut = [_]u16{0} ** 256;
        {
            var s: u32 = 0;
            while (s < 256) : (s += 1) {
                const l = dlens[s];
                if (l == 0 or l > 8) continue;
                var base: u32 = 0;
                var b: u32 = 0;
                while (b < l) : (b += 1) {
                    base |= ((@as(u32, dcodes[s]) >> @intCast(l - 1 - b)) & 1) << @intCast(b);
                }
                var j: u32 = 0;
                const span = @as(u32, 1) << @intCast(8 - l);
                while (j < span) : (j += 1) {
                    tdec_lut[base + (j << @intCast(l))] = (@as(u16, @intCast(s)) << 8) | l;
                }
            }
        }
        // a truncated entropy payload would decode to garbage zeros: reject
        // when the packed bytes are shorter than the file promised
        if (packed_bytes.len < packed_len) return c.ERR_TRUNCATED;
        while (tdec < total) : (tdec += 1) {
            var peek: u32 = 0;
            var b: u32 = 0;
            while (b < 8) : (b += 1) {
                const byte = (bitpos + b) >> 3;
                if (byte < packed_bytes.len) {
                    peek |= @as(u32, (packed_bytes[byte] >> @intCast((bitpos + b) & 7)) & 1) << @intCast(b);
                }
            }
            const entry = tdec_lut[peek];
            const oplen: u8 = @intCast(entry & 0xFF);
            if (oplen == 0) return c.ERR_HUFF;
            bitpos += oplen;
            text_buf[tdec] = @intCast(entry >> 8);
        }
        // parse the decoded payload exactly like the raw layout
        var tr: Br = .{ .b = text_buf[0..total], .pos = 0 };
        i = 0;
        while (i < n_texts) : (i += 1) {
            const s = tr.str8();
            const dst = c.ADDR_TEXTS + i * c.TEXT_STRIDE;
            const n = @min(s.len, c.TEXT_STRIDE - 2);
            c.mem[dst] = @intCast(n);
            @memcpy(c.mem[dst + 1 .. dst + 1 + n], s[0..n]);
        }
    } else {
        i = 0;
        while (i < n_texts) : (i += 1) {
            const s = r.str8();
            const dst = c.ADDR_TEXTS + i * c.TEXT_STRIDE;
            const n = @min(s.len, c.TEXT_STRIDE - 2);
            c.mem[dst] = @intCast(n);
            @memcpy(c.mem[dst + 1 .. dst + 1 + n], s[0..n]);
        }
    }

    // v56 LOCALE TRAILER (flags bit 8, ver 16 — the symmetric gate at the
    // top of this parse already proved the pair). Rides immediately after
    // the texts section, in emit order: [n_locales u8] then per locale
    // L = 1..n_locales-1 [n_entries u8] then per entry (handle-ascending)
    // [handle u8][len u8][bytes]. Locale 0 IS the texts section (the
    // default AND the fallback) — every load carries it, trailer or not.
    // The plane lives module-side (core.zig loc_texts — never hashed, the
    // texmap doctrine); rows mirror the ADDR_TEXTS shape with the same
    // 62-byte clamp as crafted-cart defense-in-depth. Bounds are LOUD:
    // a locale count past this build's MAX_LOCALES is ERR_LIMIT_LOCALES
    // (the arrays/pools law — never a silent clip); a handle past the
    // cart's n_texts, or a non-ascending handle sequence (the loader's
    // dup/order door — the v55 adjacent-scan law) is ERR_BAD_HEADER.
    c.n_locales = 1; // locale 0 always exists
    if (flags & 256 != 0) {
        const nl = r.u8r();
        if (r.truncated) return c.ERR_TRUNCATED;
        if (nl < 2) return c.ERR_BAD_HEADER; // the trailer exists only to spell variants
        if (nl > c.MAX_LOCALES) return c.ERR_LIMIT_LOCALES;
        c.n_locales = nl;
        var l: u32 = 1;
        while (l < nl) : (l += 1) {
            const ne = r.u8r();
            var k: u32 = 0;
            var prev: i32 = -1;
            while (k < ne) : (k += 1) {
                const h = r.u8r();
                const s = r.str8();
                if (r.truncated) return c.ERR_TRUNCATED;
                if (h >= n_texts) return c.ERR_BAD_HEADER; // not this cart's handle
                if (h <= prev) return c.ERR_BAD_HEADER; // dup or unsorted: one handle, one entry
                prev = h;
                const dst = &c.loc_texts[l][h];
                const n = @min(s.len, c.TEXT_STRIDE - 2);
                dst[0] = @intCast(n);
                @memcpy(dst[1 .. 1 + n], s[0..n]);
            }
        }
        if (r.truncated) return c.ERR_TRUNCATED;
    }

    // entity schemas + integration pairs
    i = 0;
    while (i < c.n_entities) : (i += 1) {
        const rb = r.u16r();
        const cb = r.u16r();
        const ml = r.u16r();
        const n_integ = r.u8r();
        // validate BEFORE writing: a crafted schema row must not reach the
        // entity accessors (rowBytes/coldBytes are derived from these).
        // v23.7: caps raised 32->64 / 8->16 — a vec4fixed field is 16B on
        // its own (four 32-bit lane planes), so ordinary entities exceed
        // the old scalar-era caps; the strides (MAX_ENT*64 / *16) are
        // sized for these maxima, so the caps stay OOB-tight.
        if (rb > 64 or cb > 16) return c.ERR_BAD_HEADER;
        c.wr16(c.ENT_SCHEMA_BASE + i * 6 + 0, rb);
        c.wr16(c.ENT_SCHEMA_BASE + i * 6 + 2, cb);
        c.wr16(c.ENT_SCHEMA_BASE + i * 6 + 4, ml);
        c.wr8(c.INTEG_BASE + i * c.INTEG_STRIDE, @min(n_integ, 8));
        var k: u32 = 0;
        while (k < n_integ and k < 8) : (k += 1) {
            const off = c.INTEG_BASE + i * c.INTEG_STRIDE + 4 + k * 10;
            c.wr16(off, r.u16r());
            c.wr16(off + 2, r.u16r());
            c.wr32(off + 4, @bitCast(r.i32r()));
        }
        while (k < n_integ) : (k += 1) { _ = r.u16r(); _ = r.u16r(); _ = r.i32r(); }
    }
    if (r.truncated) return c.ERR_TRUNCATED;

    // typed fields
    const n_tf = r.u16r();
    if (r.truncated) return c.ERR_TRUNCATED;
    if (n_tf > c.MAX_TF) return c.ERR_LIMIT_TF;
    c.n_tfs = n_tf;
    i = 0;
    while (i < n_tf) : (i += 1) {
        const ent_b = r.u8r();
        const off = r.u16r();
        const coff = r.u16r();
        const bits = r.u8r();
        const vt = r.u8r();
        const cold = r.u8r();
        const default = r.i32r();
        // v14 hardening — the tf registry drives raw bit-offset addressing
        // in entity.zig; a crafted record could reach outside the flat
        // buffer. Validate the geometry BEFORE it lands in TF_BASE:
        //   - ent must be a declared entity type or the globals sentinel
        //   - width must fit an i32 payload (0x80 is the sign flag)
        //   - off+width must land inside the storage the record targets
        const width: u32 = bits & 0x7F;
        // v23.1: width cap raised 32 -> 64 for f64 fields. The bounds math
        // below is width-aware and unchanged — a crafted record still
        // cannot reach outside the storage it declares (the extract/deposit
        // helpers are u64-wide and clamp identically).
        if (width == 0 or width > 64) return c.ERR_BAD_HEADER;
        // v23.7 (wire v9): vt tag 7 = vec4fixed — FOUR 32-bit bit-planes at
        // off + 0/32/64/96. The width byte carries ONE plane (32); the
        // record is valid only if the FULL 128-bit window fits and is
        // byte-aligned (the AOT SIMD path addresses row_base + off/8).
        // Tag 7 rides v9+ files only — a v8 reader would treat the field as
        // a plain 32-bit scalar (silent lane-0 corruption), so the version
        // gate rejects before any schema byte is interpreted.
        if (vt == 7) {
            if (ver < 9) return c.ERR_BAD_HEADER;
            if (off % 8 != 0) return c.ERR_BAD_HEADER;
        }
        // v54: tags 8 (i64) / 9 (u64) ride v14+ only — a pre-v14 reader's
        // vt dispatch would fall them to `ang` (3), a 16-bit scalar read of
        // a 64-bit window's low bits (the tag-5 mislabel hazard class).
        if ((vt == 8 or vt == 9) and ver < 14) return c.ERR_BAD_HEADER;
        if (ent_b == 0xFF) {
            if (off + width > c.GLOBALS_BYTES * 8) return c.ERR_BAD_HEADER;
            if (vt == 7 and off + 128 > c.GLOBALS_BYTES * 8) return c.ERR_BAD_HEADER;
        } else {
            if (ent_b >= c.n_entities) return c.ERR_BAD_HEADER;
            // the schema stores ROW BYTES (rb) / COLD BYTES (cb)
            const sb = c.ENT_SCHEMA_BASE + @as(u32, ent_b) * 6;
            const row_bits: u32 = @as(u32, c.rd16(sb)) * 8;
            const cold_bits: u32 = @as(u32, c.rd16(sb + 2)) * 8;
            const storage_bits = if (cold != 0) cold_bits else row_bits;
            if (storage_bits == 0 or off + width > storage_bits) return c.ERR_BAD_HEADER;
            if (vt == 7 and off + 128 > storage_bits) return c.ERR_BAD_HEADER;
        }
        const base = c.TF_BASE + i * c.TF_SIZE;
        c.mem[base] = ent_b;
        c.wr16(base + 2, off);
        c.wr16(base + 2 + 2, coff); // note: unused by runtime (slot-indexed cold)
        c.mem[base + 4] = bits;
        c.mem[base + 5] = vt;
        c.mem[base + 6] = cold;
        c.wr32(base + 8, @bitCast(default));
    }
    if (r.truncated) return c.ERR_TRUNCATED;

    // sprites
    const n_sprites = r.u16r();
    if (n_sprites > c.MAX_SPRITES) return c.ERR_LIMIT_SPRITES;
    c.n_sprites = n_sprites;
    i = 0;
    while (i < n_sprites) : (i += 1) {
        const nv = r.u16r();
        if (nv > c.MAX_SPR_VERTS) return c.ERR_LIMIT_SPR_VERTS;
        var j: u32 = 0;
        const dst = c.ADDR_SPRITES + i * c.SPRITE_STRIDE;
        c.wr16(dst, @intCast(nv));
        while (j < nv) : (j += 1) {
            const x = r.u16r();
            const y = r.u16r();
            const u = r.u16r();
            const v = r.u16r();
            const rgba = r.u32r();
            const tok = r.u16r();
            const vd = dst + 2 + j * 14;
            c.wr16(vd, x);
            c.wr16(vd + 2, y);
            c.wr16(vd + 4, u);
            c.wr16(vd + 6, v);
            c.wr32(vd + 8, rgba);
            c.wr16(vd + 12, tok);
        }
    }

    // music
    const n_music = r.u16r();
    if (r.truncated) return c.ERR_TRUNCATED;
    if (n_music > c.MAX_TRACKS) return c.ERR_LIMIT_MUSIC;
    c.n_tracks = n_music;
    // per-voice stride inside MUSIC_STRIDE: 4B header + 40B per voice
    // (16 steps x 2B + 8B headroom). A crafted nv would write through the
    // NEXT track's record (v14: validate against the stride, loudly).
    const MAX_VOICES: u32 = (c.MUSIC_STRIDE - 4) / 40;
    const MAX_STEPS: u32 = 16;
    i = 0;
    while (i < n_music) : (i += 1) {
        const bpm = r.u16r();
        const nv = r.u8r();
        if (nv > MAX_VOICES) return c.ERR_LIMIT_MUSIC;
        const base = c.ADDR_MUSIC + i * c.MUSIC_STRIDE;
        c.wr16(base, bpm);
        c.mem[base + 2] = nv;
        var v: u32 = 0;
        while (v < nv) : (v += 1) {
            const wave = r.u8r();
            const vol = r.u8r();
            const nsteps = r.u8r();
            if (nsteps > MAX_STEPS) return c.ERR_LIMIT_MUSIC; // steps live in the 40B voice slot
            const voff = base + 4 + v * 40; // 16 steps * 2B + 8 headroom
            c.mem[voff] = wave;
            c.mem[voff + 1] = vol;
            c.mem[voff + 2] = nsteps;
            var s: u32 = 0;
            while (s < nsteps) : (s += 1) {
                c.wr16(voff + 4 + s * 2, r.u16r());
            }
        }
    }
    if (r.truncated) return c.ERR_TRUNCATED;

    // sfx programs (sound domain order)
    const n_sfx = r.u16r();
    if (n_sfx > c.MAX_SFX) return c.ERR_LIMIT_SFX;
    c.n_sfx = n_sfx;
    i = 0;
    while (i < n_sfx) : (i += 1) {
        const base = c.ADDR_SFX + i * 8;
        c.mem[base] = r.u8r();       // wave
        c.wr16(base + 1, r.u16r());  // freq
        const sw = r.u16r();
        c.wr16(base + 3, sw);        // sweep (raw bits; i16)
        c.mem[base + 5] = r.u8r();   // decay
        c.mem[base + 6] = r.u8r();   // vol
        // v8 SUBSYSTEM 4: fitted synthesis programs ride in v3 files as an
        // in-place extension of the base record. Kind byte >= 4 marks them
        // (4 = FM, 5 = additive); the compiler zero-pads nothing — the fit
        // region stays zeroed for legacy wave programs.
        const wave_b = c.mem[base];
        if (ver >= 3 and wave_b >= 4) {
            const fb = c.ADDR_SFX_FIT + i * c.SFX_FIT_STRIDE;
            c.mem[fb] = wave_b;
            const f0 = r.u16r();
            c.wr16(fb + 4, f0);
            if (wave_b == 4) {
                // FM: f0 u16, sweep i16, ratio_q4, index_q4, decay, vol, noise
                const sweep16 = r.u16r();
                c.wr16(fb + 8, sweep16);
                c.mem[fb + 10] = r.u8r(); // ratio_q4
                c.mem[fb + 11] = r.u8r(); // index_q4
                c.mem[fb + 12] = r.u8r(); // decay
                c.mem[fb + 13] = r.u8r(); // vol
                c.mem[fb + 14] = r.u8r(); // noise mix 0..16
            } else {
                // ADD: f0 u16, decay, vol, npart, then 3B per partial.
                // Partials pack 3 bytes each at fb+16 (12B total) — the
                // old pk*4 stride overflowed the 28B record into the next
                // sfx fit slot (partial 4's ratio got clobbered by the
                // neighbor's kind byte; deterministic but WRONG audio).
                c.mem[fb + 12] = r.u8r(); // decay
                c.mem[fb + 13] = r.u8r(); // vol
                const npart = r.u8r();
                // compiler contract: 1..=4 partials (opt/audio.rs truncates);
                // a bigger count would desync the whole section stream
                if (npart < 1 or npart > 4) return c.ERR_BAD_HEADER;
                c.mem[fb + 15] = npart;
                var pk: u32 = 0;
                while (pk < npart) : (pk += 1) {
                    const po = fb + 16 + pk * 3;
                    c.mem[po] = r.u8r();     // ratio_q6
                    c.mem[po + 1] = r.u8r(); // amp 0..16
                    c.mem[po + 2] = r.u8r(); // phase 0..255
                }
            }
        }
    }
    if (r.truncated) return c.ERR_TRUNCATED;

    // anims
    const n_anim = r.u16r();
    if (r.truncated) return c.ERR_TRUNCATED;
    if (n_anim > c.MAX_ANIMS) return c.ERR_LIMIT_ANIMS;
    c.n_anims = n_anim;
    i = 0;
    while (i < n_anim) : (i += 1) {
        const dur = r.u16r();
        const nseg = r.u8r();
        // ANIM_STRIDE = 4 + MAX_SEGS*20: a crafted nseg would write 8x
        // past the record into the text region (v14: loud, like the rest)
        if (nseg > c.MAX_SEGS) return c.ERR_LIMIT_ANIMS;
        const base = c.ADDR_ANIM + i * c.ANIM_STRIDE;
        c.wr16(base, dur);
        c.mem[base + 2] = nseg;
        var s: u32 = 0;
        while (s < nseg) : (s += 1) {
            const t0 = r.u16r();
            const p0 = r.i32r();
            const m0 = r.i32r();
            const p1 = r.i32r();
            const m1 = r.i32r();
            const off = base + 4 + s * 20;
            c.wr16(off, t0);
            c.wr32(off + 2, @bitCast(p0));
            c.wr32(off + 6, @bitCast(m0));
            c.wr32(off + 10, @bitCast(p1));
            c.wr32(off + 14, @bitCast(m1));
        }
    }

    // fn table
    i = 0;
    while (i < n_fns) : (i += 1) {
        const kind = r.u8r();
        const entity = r.u8r();
        const nparams = r.u8r();
        const nlocals = r.u8r();
        const start = r.u32r();
        const len = r.u32r();
        // v14: kind drives fnKind dispatch (0..7); start/len address the
        // decoded instruction array — validate both against MAX_INSTR
        if (kind > 8) return c.ERR_BAD_HEADER; // 8 = FN_FSMUPDATE (Slice 6a)
        if (start > c.MAX_INSTR or len > c.MAX_INSTR or start + len > c.MAX_INSTR)
            return c.ERR_LIMIT_INSTR;
        const base = c.ADDR_FNS + i * c.FN_SIZE;
        c.mem[base] = kind;
        c.mem[base + 1] = entity;
        c.mem[base + 2] = nparams;
        c.mem[base + 3] = nlocals;
        c.wr32(base + 4, start);
        c.wr32(base + 8, len);
    }
    if (r.truncated) return c.ERR_TRUNCATED;

    // tables
    i = 0;
    while (i < n_tables) : (i += 1) {
        const ne = r.u8r();
        const base = c.ADDR_TABLES + i * c.TABLE_STRIDE;
        var k: u32 = 0;
        while (k < ne) : (k += 1) {
            const key = r.u8r();
            const fi = r.u16r();
            if (fi >= n_fns) return c.ERR_BAD_HEADER;
            c.wr16(base + @as(u32, key) * 2, fi);
        }
    }
    // v55: the WIDE DISPATCH TRAILER (flags bit 7, ver 15 — the symmetric
    // gate at the top of this parse already proved the pair). Rides between
    // the legacy tables section and the scenes section, in emit order:
    // [n_wide u8] then per wide table [table u8][n u16][entries (key u16,
    // fn u16)...]. Narrow keys here route to the SAME direct-map slot the
    // legacy section fills (the 256th narrow entry — keys are unique, the
    // checker's loud dup gate, so no double-write with two fns can occur);
    // wide keys fill the module-side sparse plane (bounds-checked LOUDLY
    // against the build profile's MAX_WIDE_TBL — the arrays/pools law: a
    // game needing more than the profile provides is ERR_LIMIT_TABLES,
    // never a silent clip).
    if (flags & 128 != 0) {
        const n_wide = r.u8r();
        var wi: u32 = 0;
        while (wi < n_wide) : (wi += 1) {
            const ti = r.u8r();
            const ne = r.u16r();
            if (ti >= n_tables) return c.ERR_BAD_HEADER;
            var k: u32 = 0;
            while (k < ne) : (k += 1) {
                const key = r.u16r();
                const fi = r.u16r();
                if (fi >= n_fns) return c.ERR_BAD_HEADER;
                if (key <= 255) {
                    c.wr16(c.ADDR_TABLES + @as(u32, ti) * c.TABLE_STRIDE + @as(u32, key) * 2, fi);
                } else if (!c.tblWideInsert(ti, key, fi)) {
                    return c.ERR_LIMIT_TABLES;
                }
            }
        }
        if (r.truncated) return c.ERR_TRUNCATED;
    }
    // scenes
    i = 0;
    while (i < n_scenes) : (i += 1) {
        const fi = r.u16r();
        if (fi >= n_fns) return c.ERR_BAD_HEADER;
        c.wr16(c.ADDR_SCENES + i * 2, fi);
    }
    if (r.truncated) return c.ERR_TRUNCATED;

    // pool
    const n_pool = r.u16r();
    if (n_pool > c.MAX_POOL) return c.ERR_LIMIT_POOL;
    c.pool_len = n_pool;
    i = 0;
    while (i < c.pool_len) : (i += 1) {
        c.wr32(c.ADDR_POOL + i * 4, @bitCast(r.i32r()));
    }

    // huffman table -> decode LUT
    var lens = [_]u8{0} ** 256;
    const n_huff = r.u16r();
    i = 0;
    while (i < n_huff) : (i += 1) {
        const sym = r.u8r();
        const len = r.u8r();
        // v14 hardening: a crafted len byte > 8 previously reached the
        // canonical shift math below as a negative/overflowing shift and
        // trapped in ReleaseSafe. Zero it here — the symbol decodes as
        // "invalid code" (oplen 0) exactly like an unused symbol.
        lens[sym] = if (len <= 8) len else 0;
    }
    // canonical codes (mirror of Rust canonical_codes)
    var codes = [_]u16{0} ** 256;
    {
        // symbols sorted by (len, sym)
        var order: [256]u8 = undefined;
        var n_syms: u32 = 0;
        var s: u32 = 0;
        while (s < 256) : (s += 1) {
            if (lens[s] > 0) { order[n_syms] = @intCast(s); n_syms += 1; }
        }
        // insertion sort by (len, sym) — syms already ascending within equal len
        var a: u32 = 1;
        while (a < n_syms) : (a += 1) {
            var ka: u32 = a;
            while (ka > 0 and lens[order[ka]] < lens[order[ka - 1]]) {
                const tmp = order[ka];
                order[ka] = order[ka - 1];
                order[ka - 1] = tmp;
                ka -= 1;
            }
        }
        var code: u32 = 0;
        var prev_len: u8 = 0;
        var first = true;
        for (order[0..n_syms]) |sym| {
            const l = lens[sym];
            if (first) {
                first = false;
            } else {
                code = (code + 1) << @intCast(l - prev_len);
            }
            // pathological (over-subscribed) tables can walk code past u16;
            // legit trees never do — reject loudly instead of trapping
            if (code > 65535) return c.ERR_HUFF;
            codes[sym] = @intCast(code);
            prev_len = l;
        }
    }
    // decode table (256 entries)
    var decode = [_]u16{0} ** 256; // packed: sym << 8 | len (0 len = invalid)
    {
        var s: u32 = 0;
        while (s < 256) : (s += 1) {
            const l = lens[s];
            if (l == 0 or l > 8) continue;
            var base: u32 = 0;
            var b: u32 = 0;
            while (b < l) : (b += 1) {
                base |= ((codes[s] >> @intCast(l - 1 - b)) & 1) << @intCast(b);
            }
            var j: u32 = 0;
            const span = @as(u32, 1) << @intCast(8 - l);
            while (j < span) : (j += 1) {
                decode[base + (j << @intCast(l))] = (@as(u16, @intCast(s)) << 8) | l;
            }
        }
    }

    // code bitstream
    const n_instr = r.u32r();
    _ = r.u32r(); // total bits (informational)
    const byte_len = r.u32r();
    const code_bytes = r.take(byte_len);
    if (n_instr > c.MAX_INSTR) return c.ERR_LIMIT_INSTR;
    // v14: a short entropy section used to decode to zero-opcode garbage
    // with ERR_OK; now the truncation is loud
    if (code_bytes.len < byte_len) return c.ERR_TRUNCATED;

    var bitpos: u32 = 0;
    var extra_off: u32 = 0;
    var ii: u32 = 0;
    while (ii < n_instr) : (ii += 1) {
        // decode opcode via LUT
        var peek: u32 = 0;
        var b: u32 = 0;
        while (b < 8) : (b += 1) {
            const byte = (bitpos + b) >> 3;
            if (byte < code_bytes.len) {
                peek |= @as(u32, (code_bytes[byte] >> @intCast((bitpos + b) & 7)) & 1) << @intCast(b);
            }
        }
        const entry = decode[peek];
        const oplen: u8 = @intCast(entry & 0xFF);
        if (oplen == 0) return c.ERR_HUFF;
        bitpos += oplen;
        const sym: u8 = @intCast(entry >> 8);
        if (sym == 0xFF) return c.ERR_BAD_HEADER; // fused marker is never on the wire
        var op: u16 = sym;
        if (sym == c.OP_EXT) {
            // v20: 0xFE escape prefix + raw 8-bit sub-opcode
            if (ver < 20) return c.ERR_BAD_HEADER;
            const sub: u16 = @intCast(rdU(code_bytes, &bitpos, 8));
            op = c.OP_EXT_BASE | (sub & 0xFF);
            if (c.opName(op) == null) return c.ERR_BAD_HEADER;
        }

        // v54 (P26.4 rung 2): the i64/u64 family (0xC6..0xE4) rides v14+
        // only. The opcodes are no-operand (the default arm would decode
        // the SHAPE fine), but a pre-v14 runtime soft-lands them as silent
        // no-ops — arithmetic would LIE silently. The loud gate beats the
        // silent lie (the SEL_W hazard class, applied to semantics).
        if (op >= 0xC6 and op <= 0xE4 and ver < 14) return c.ERR_BAD_HEADER;

        var a: i32 = 0;
        var bb: i32 = 0;
        var cc: i32 = 0;
        // operand signatures (mirror compiler codegen.sig)
        const OP_PUSH_S8: u16 = 0x01;
        const OP_PUSH_POOL: u16 = 0x02;
        const OP_LD_LOCAL: u16 = 0x03; const OP_ST_LOCAL: u16 = 0x04;
        const OP_KILL: u16 = 0x32;
        const OP_LD_GLBL: u16 = 0x05; const OP_ST_GLBL: u16 = 0x06;
        const OP_LD_ENT: u16 = 0x07; const OP_ST_ENT: u16 = 0x08;
        const OP_JMP: u16 = 0x2C; const OP_JZ: u16 = 0x2D; const OP_JNZ: u16 = 0x2E;
        const OP_FOR_BGN: u16 = 0x2F; const OP_FOR_ADV: u16 = 0x30;
        const OP_SPAWN: u16 = 0x31;
        const OP_TRY: u16 = 0xB8; // v23.1: (S16, U8, None) — catch rel + slot
        const OP_CALL_FN: u16 = 0x3D; const OP_CALL_TBL: u16 = 0x3A;
        const OP_COUNT: u16 = 0x3B;
        const OP_SHAKE: u16 = 0x40;
        const OP_MUSIC_VOL: u16 = 0x42; // v7: u8 master volume operand
        // v8 optimizer opcodes (mirror compiler codegen.sig)
        const OP_SWEPT: u16 = 0x49;         // (None, None, None)
        const OP_COLLIDE_MASK: u16 = 0x4A;  // (U8, PoolU16, PoolU16) + extra
        const OP_FOR_MASK_BGN: u16 = 0x4B;  // (U8, U8, S16)
        const OP_FOR_MASK_ADV: u16 = 0x4C;  // (S16, None, None)
        const OP_FSM_NEXT: u16 = 0x4D;      // (U16, None, None)
        const OP_SEL: u16 = 0x4E;           // (None, None, None) — branchless cond-move
        const OP_SEL_W: u16 = 0xBE;         // v23.7: (U8, None, None) — a = cells per value
        // v11 arrays + 3D (mirror compiler codegen.sig)
        const OP_LD_GARR: u16 = 0x4F;       // (U8, None, None)
        const OP_ST_GARR: u16 = 0x50;       // (U8, None, None)
        const OP_LD_EARR: u16 = 0x51;       // (U8, U8, None)
        const OP_ST_EARR: u16 = 0x52;       // (U8, U8, None)
        const OP_DUP: u16 = 0x53;           // (None, None, None)
        const OP_CAM3: u16 = 0x54;          // (None, None, None)
        const OP_PROJ3: u16 = 0x55;         // (None, None, None)
        const OP_PROJ_X: u16 = 0x56;        // (None, None, None)
        const OP_PROJ_Y: u16 = 0x57;        // (None, None, None)
        const OP_PROJ_OK: u16 = 0x58;       // (None, None, None)
        const OP_DRAW3D: u16 = 0x59;        // (U8, None, None)
        // v12 articulation (mirror compiler codegen.sig)
        const OP_QUAT_AA: u16 = 0x5A;       // (None, None, None) — stack args only
        const OP_Q_MUL: u16 = 0x5B;         // (None, None, None)
        const OP_M4_QT: u16 = 0x5C;         // (None, None, None)
        const OP_M4_MUL: u16 = 0x5D;        // (None, None, None)
        const OP_SKIN3: u16 = 0x5E;         // (None, None, None)
        const OP_DRAW3DI: u16 = 0x5F;       // (U8, U8, None) — vert + idx arr ids
        // Mosaic slice 2 rotors (mirror compiler codegen.sig)
        const OP_ROTOR_MUL: u16 = 0xE7;     // (None, None, None) — stack args only
        const OP_ROTOR_PT: u16 = 0xE8;      // (None, None, None)
        const OP_ROTOR_NRM: u16 = 0xE9;     // (None, None, None)
        // A2 collision world opcodes (stack args only)
        const OP_PHYS_RESET: u16 = 0xEA;
        const OP_PHYS_ADD_BOX: u16 = 0xEB;
        const OP_PHYS_ADD_SPHERE: u16 = 0xEC;
        const OP_PHYS_ADD_CAPSULE: u16 = 0xED;
        const OP_PHYS_OVERLAP: u16 = 0xEE;
        const OP_PHYS_RAY: u16 = 0xEF;
        const OP_PHYS_HIT: u16 = 0x9B;
        const OP_PHYS_RAY_HIT: u16 = 0x9C;
        const OP_PHYS_STATUS: u16 = 0x9D;
        const OP_PHYS_GRAVITY: u16 = 0x9E;
        const OP_PHYS_ADD_BODY: u16 = 0x9F;
        const OP_PHYS_BODY: u16 = 0x75;
        // v17 expression language (mirror compiler codegen.sig)
        const OP_RET_V: u16 = 0x60;         // (None, None, None)
        const OP_RET_GET: u16 = 0x61;       // (None, None, None)
        const OP_ITER_POP: u16 = 0x62;      // (None, None, None)
        const OP_KEY_EDGE: u16 = 0x63;      // (U8, U8, None)
        const OP_DIST_NEAR: u16 = 0x64;     // (U8, None, None) + extra [x_tf, y_tf]
        const OP_M4_LOOK: u16 = 0x65;       // (None, None, None) - stack args only
        // v20 pools (mirror compiler codegen.sig)
        const OP_PL_PUSH: u16 = 0x76;      // (U8, U8, U8) + extra field idx list; b=cells, c=list len (v23.6)
        const OP_PL_REM: u16 = 0x77;      // (U8, U8, None)
        const OP_PL_LEN: u16 = 0x78;      // (U8, None, None)
        const OP_PL_LD: u16 = 0x79;        // (U8, U16, None)
        const OP_PL_ST: u16 = 0x7A;        // (U8, U16, None)
        const OP_PL_LD64: u16 = 0xBC;      // v23.6 (U8, U16, None)
        const OP_PL_ST64: u16 = 0xBD;      // v23.6 (U8, U16, None)
        const OP_PL_LD4: u16 = 0xC0;       // v23.7 Gate 1 (U8, U16, None) — four lane cells
        const OP_PL_ST4: u16 = 0xC1;       // v23.7 Gate 1 (U8, U16, None)
        const OP_PL_FOR_BGN: u16 = 0x7B;  // (U8, U8, S16)
        const OP_PL_FOR_ADV: u16 = 0x7C;  // (S16, None, None)
        const OP_AGG: u16 = 0x7D;      // (U8, U8, None) + extra [tf]
        // v24 spatial collide scan (mirror compiler codegen.sig)
        const OP_SPATSCAN: u16 = 0xC2;  // (U8, U8, U16) + extra [rad_lo, rad_hi, enter_fn, exit_fn, ax_tf, ay_tf, bx_tf, by_tf]
        const OP_SPATSCAN_MERGED: u16 = 0xC4; // (U8, U8, U16) + extra [rad_lo, rad_hi, ax_tf, ay_tf, (b_type, touch_tf, enter_fn, exit_fn, bx_tf, by_tf) x b] — v31
        const OP_DRAW3DIT: u16 = 0xC5;      // (U8, U8, U8) — a=vert arr, b=idx arr, c=uv arr; pops rgba, tex, yaw, z, y, x, ni, nv — v32
        const OP_AREAD: u16 = 0xC3;     // (None, None, None) — v24 asset-plane word read (v11 floor)
        // v21 engine fundamentals (mirror compiler codegen.sig)
        const OP_PSORT: u16 = 0x7F;     // (U8, U16, U8)
        const OP_M_PUT: u16 = 0x80;     // (U8, None, None)
        const OP_M_GET: u16 = 0x81;     // (U8, None, None)
        const OP_M_DEL: u16 = 0x82;     // (U8, None, None)
        const OP_M_LEN: u16 = 0x83;     // (U8, None, None)
        const OP_RAY: u16 = 0x84;      // (U8, None, None)
        const OP_RAY_X: u16 = 0x85;    // (None, None, None)
        const OP_RAY_Y: u16 = 0x86;    // (None, None, None)
        const OP_ASTAR: u16 = 0x87;    // (U8, U8, None)
        const OP_FRAME: u16 = 0x88;    // (None, None, None)
        const OP_DRAW_NUMZ: u16 = 0x89; // (U8, None, None)
        // v22: deterministic collections (mirror compiler codegen.sig)
        const OP_NOISE1: u16 = 0x8A;   // (None, None, None)
        const OP_NOISE2: u16 = 0x8B;   // (None, None, None)
        const OP_M_NEXT: u16 = 0x8C;  // (U8, None, None)
        const OP_M_NEXT_V: u16 = 0x8D; // (None, None, None)
        const OP_M_NEXT_C: u16 = 0x8E; // (None, None, None)
        const OP_QPUSH: u16 = 0x8F;   // (U8, None, None)
        const OP_QPOP: u16 = 0x90;    // (U8, None, None)
        const OP_QLEN: u16 = 0x91;    // (U8, None, None)
        const OP_SPUSH: u16 = 0x92;   // (U8, None, None)
        const OP_SPOP: u16 = 0x93;    // (U8, None, None)
        const OP_SLEN: u16 = 0x94;    // (U8, None, None)
        const OP_SPEEK: u16 = 0x95;   // (U8, None, None)
        const OP_AFILL: u16 = 0x96;   // (U8, None, None)
        const OP_ACOPY: u16 = 0x97;   // (U8, U8, None)
        const OP_ASHUF: u16 = 0x98;   // (U8, None, None)
        const OP_AFIND: u16 = 0x99;   // (U8, None, None)
        const OP_ACOUNT: u16 = 0x9A;  // (U8, None, None)
        const OP_DRAWQ: u16 = 0xE5; // v78 STAGED-B: (U8, None, None) — a = the archetype slot
        const domops = [_]u16{ 0x33, 0x34, 0x36, 0x37, 0x38, 0x2A, 0x2B }; // SFX MUSIC GOTO DRAW DRAW_TEXT ANIM KEY

        const sig_op: u16 = if (comptime c.LUA) (if (op == c.OP_LUA_OP) 0xFFFF else op) else op;
        if (comptime c.LUA) {
            if (op == c.OP_LUA_OP) {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
                cc = @bitCast(rdU(code_bytes, &bitpos, 8));
            }
        }
        switch (sig_op) {
            OP_PUSH_S8 => a = rdS(code_bytes, &bitpos, 8),
            OP_PUSH_POOL => a = @bitCast(rdU(code_bytes, &bitpos, 16)),
            c.OP_PUSH64 => a = @bitCast(rdU(code_bytes, &bitpos, 16)),
            OP_LD_LOCAL, OP_ST_LOCAL, OP_COUNT => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            OP_KILL => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_LD_GLBL, OP_ST_GLBL => a = @bitCast(rdU(code_bytes, &bitpos, 16)),
            // Slice 2: liblila_sim extended opcodes (0xFE prefix)
            c.OP_SIM_CLOCK, c.OP_SIM_MATH => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            // F1: extended math family — sub-opcode id in `a` (u8)
            c.OP_MATH_EXT => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            c.OP_SIM_GRID, c.OP_DOM_OP => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
                cc = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            c.OP_DRAWQ_OBOX => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            c.OP_DRAWQ_TMESH => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            c.OP_DRAWQ_TERRAIN => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            c.OP_DRAWQ_LIGHT => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            c.OP_DRAWQ_SPOT => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            c.OP_DRAWQ_SUN => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_LD_ENT, OP_ST_ENT => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 16));
            },
            OP_JMP, OP_JZ, OP_JNZ, OP_FOR_ADV => a = rdS(code_bytes, &bitpos, 16),
            OP_FOR_BGN => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
                cc = rdS(code_bytes, &bitpos, 16);
            },
            OP_CALL_FN => {
                a = @bitCast(rdU(code_bytes, &bitpos, 16));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_CALL_TBL => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_SPAWN => {
                // v23.1: b = stack cells (f64 fields carry two) — the VM
                // width-walks the tf list, so legacy carts (one cell per
                // field) encode byte-identically.
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_TRY => {
                // v23.7 part 5 FIX: the packer encodes TRY as (S16) ONLY —
                // the catch-var binding lives in the LANDING PAD (the
                // unwinder pushes the error, the pad's ST_L stores it), and
                // the VM's try_slot register is write-only. The old decode
                // over-read an 8-bit catch-var byte the packer never wrote,
                // so EVERY try/catch cart desynced the bitstream right
                // after its first TRY (the init fn derailed into the next
                // fn's code; the orphaned v23.1 fixture class).
                a = rdS(code_bytes, &bitpos, 16);
                bb = 0;
            },
            OP_SHAKE, OP_MUSIC_VOL => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            OP_SWEPT => {},
            OP_COLLIDE_MASK => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 16)); // pool hw
                cc = @bitCast(rdU(code_bytes, &bitpos, 16)); // pool hh
            },
            OP_SPATSCAN => {
                if (ver < 11) return c.ERR_BAD_HEADER; // v24: the deferred floor fix (pre-v11 files never carry 0xC2)
                a = @bitCast(rdU(code_bytes, &bitpos, 8));  // A type
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));  // B type
                cc = @bitCast(rdU(code_bytes, &bitpos, 16)); // touch tf
            },
            OP_SPATSCAN_MERGED => {
                // v31: the merged same-A pass — a=A type, b=row count,
                // c=0 reserved; extras = 4 + 6*count words
                if (ver < 12) return c.ERR_BAD_HEADER; // pre-v31 files never carry 0xC4
                a = @bitCast(rdU(code_bytes, &bitpos, 8));  // A type
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));  // row count
                cc = @bitCast(rdU(code_bytes, &bitpos, 16)); // reserved
            },
            OP_DRAW3DIT => {
                // v32: the textured indexed mesh pass — a=vert arr, b=idx
                // arr, c=uv arr (three array-id operands, the BRAND-NEW
                // shape that forces the v13 floor)
                if (ver < 13) return c.ERR_BAD_HEADER; // pre-v32 files never carry 0xC5
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
                cc = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_AREAD => {
                // v24 asset-plane word read: operand-free (index pops from
                // the value stack at run time). v11 floor enforced.
                if (ver < 11) return c.ERR_BAD_HEADER;
            },
            OP_FOR_MASK_BGN => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
                cc = rdS(code_bytes, &bitpos, 16);
            },
            OP_FOR_MASK_ADV => a = rdS(code_bytes, &bitpos, 16),
            OP_SEL => {}, // (None, None, None): pure stack op, no operands
            OP_SEL_W => a = @bitCast(rdU(code_bytes, &bitpos, 8)), // v23.7: a = cells per value
            OP_FSM_NEXT => a = @bitCast(rdU(code_bytes, &bitpos, 16)),
            // v11: arrays + 3D
            OP_LD_GARR, OP_ST_GARR, OP_DRAW3D => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            OP_LD_EARR, OP_ST_EARR, OP_DRAW3DI => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_DUP, OP_CAM3, OP_PROJ3, OP_PROJ_X, OP_PROJ_Y, OP_PROJ_OK => {},
            OP_QUAT_AA, OP_Q_MUL, OP_M4_QT, OP_M4_MUL, OP_SKIN3 => {},
            OP_ROTOR_MUL, OP_ROTOR_PT, OP_ROTOR_NRM => {},
            OP_PHYS_RESET, OP_PHYS_ADD_BOX, OP_PHYS_ADD_SPHERE, OP_PHYS_ADD_CAPSULE,
            OP_PHYS_OVERLAP, OP_PHYS_RAY, OP_PHYS_HIT, OP_PHYS_RAY_HIT, OP_PHYS_STATUS,
            OP_PHYS_GRAVITY => {},
            OP_PHYS_ADD_BODY, OP_PHYS_BODY => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            // v17
            OP_RET_V, OP_RET_GET, OP_ITER_POP, OP_M4_LOOK => {},
            OP_KEY_EDGE => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_DIST_NEAR => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            // v20 pools
            OP_PL_PUSH => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
                // v23.6: c = the listed-field count (rides v7+ files only —
                // v23.6 forces v7 for any cart containing a push; legacy
                // files keep the (U8, U8, None) shape).
                if (ver >= 7) cc = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_PL_REM => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_PL_LEN => a = @bitCast(rdU(code_bytes, &bitpos, 8)),
            OP_PL_LD, OP_PL_ST, OP_PL_LD64, OP_PL_ST64, OP_PL_LD4, OP_PL_ST4 => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 16));
            },
            OP_PL_FOR_BGN => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
                cc = rdS(code_bytes, &bitpos, 16);
            },
            OP_PL_FOR_ADV => a = rdS(code_bytes, &bitpos, 16),
            OP_AGG => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            // v21 engine fundamentals
            OP_PSORT => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 16));
                cc = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_M_PUT, OP_M_GET, OP_M_DEL, OP_M_LEN, OP_RAY, OP_DRAW_NUMZ => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_RAY_X, OP_RAY_Y, OP_FRAME => {},
            OP_ASTAR => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            // v22: deterministic collections
            OP_M_NEXT, OP_QPUSH, OP_QPOP, OP_QLEN, OP_SPUSH, OP_SPOP,
            OP_SLEN, OP_SPEEK, OP_AFILL, OP_ASHUF, OP_AFIND, OP_ACOUNT => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_ACOPY => {
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
                bb = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            OP_NOISE1, OP_NOISE2, OP_M_NEXT_V, OP_M_NEXT_C => {},
            // v78 STAGED-B: the analytic draw plane's feed — a = the
            // archetype SLOT (u8), no other operands (the six values ride
            // the value stack). The v18 floor is the loud gate: only the
            // token-arity wire (six pops) carries 0xE5 — a crafted header
            // claiming an older version with DRAWQ bytes is a lie about
            // the arity (the retired v17 five-pop class).
            OP_DRAWQ => {
                if (ver < 18) return c.ERR_BAD_HEADER;
                a = @bitCast(rdU(code_bytes, &bitpos, 8));
            },
            else => {
                if (std.mem.indexOfScalar(u16, &domops, op) != null) {
                    a = @bitCast(rdU(code_bytes, &bitpos, 16));
                }
            },
        }

        // write decoded instruction (v1.0 S1: CODE is an OutArena section)
        var ins = [_]u8{0} ** c.INSTR_SIZE;
        std.mem.writeInt(u16, ins[0..2], op, .little);
        std.mem.writeInt(i32, ins[4..8], a, .little);
        std.mem.writeInt(i32, ins[8..12], bb, .little);
        std.mem.writeInt(i32, ins[12..16], cc, .little);
        // v17: the game uses input edge detection -> engine.frame() must
        // maintain the press/release registers (legacy games stay untouched)
        if (op == OP_KEY_EDGE) c.uses_edges = true;

        // SPAWN extra tf list; COLLIDE_MASK extra [x_tf, y_tf] (v8 subsystem 3)
        if (op == OP_SPAWN) {
            // v23.1 FIX (v23.7 part 5): b = STACK CELLS (a 64-bit field
            // carries two, a vec4fixed four) while the extra tf list is
            // per-FIELD. The old decode read `b` u16s unconditionally — any
            // cart with a wide spawn field over-read the bitstream and
            // DESYNCED EVERY INSTRUCTION AFTER THE SPAWN (the init fn
            // silently turned to garbage past its first f64 spawn; the
            // interpreter's saturating stack hid the worst of it). Walk the
            // list the same way the VM's spawn walk does: read a tf id,
            // add its schema width (tag 7 = 4 cells, >32 bits = 2, else 1)
            // until the cell budget is exhausted. Legacy carts (one cell
            // per field, b = field count) walk identically.
            var cells_left: u32 = @intCast(bb);
            var wrote: u32 = 0;
            while (cells_left > 0) {
                if (extra_off + wrote >= c.EXTRA_BYTES / 2) return c.ERR_LIMIT_EXTRA;
                const tf = rdU(code_bytes, &bitpos, 16);
                const w: u32 = if (tf < c.n_tfs and c.tfVt(tf) == 7)
                    4
                else if (tf < c.n_tfs and (c.tfBits(tf) & 0x7F) > 32)
                    2
                else
                    1;
                exWr16((extra_off + wrote) * 2, @intCast(tf));
                wrote += 1;
                cells_left -|= w;
            }
            std.mem.writeInt(u32, ins[16..20], extra_off, .little);
            extra_off += wrote;
        } else if (op == OP_COLLIDE_MASK) {
            if (extra_off + 2 > c.EXTRA_BYTES / 2) return c.ERR_LIMIT_EXTRA;
            const ex = extra_off * 2;
            exWr16(ex, @intCast(rdU(code_bytes, &bitpos, 16)));     // x_tf
            exWr16(ex + 2, @intCast(rdU(code_bytes, &bitpos, 16))); // y_tf
            std.mem.writeInt(u32, ins[16..20], extra_off, .little);
            extra_off += 2;
        } else if (op == OP_DIST_NEAR) {
            // v17: nearest-entity query carries its position typed fields
            if (extra_off + 2 > c.EXTRA_BYTES / 2) return c.ERR_LIMIT_EXTRA;
            const ex = extra_off * 2;
            exWr16(ex, @intCast(rdU(code_bytes, &bitpos, 16)));     // x_tf
            exWr16(ex + 2, @intCast(rdU(code_bytes, &bitpos, 16))); // y_tf
            std.mem.writeInt(u32, ins[16..20], extra_off, .little);
            extra_off += 2;
        } else if (op == OP_PL_PUSH) {
            // v20: pool push carries its field index list (local field ids).
            // v23.6 (v7+): c = the LISTED-FIELD count (b counts CELLS — f64
            // fields carry two). Legacy files encoded the count in b.
            const n: u32 = if (ver >= 7) @intCast(cc) else @intCast(bb);
            if (extra_off + n > c.EXTRA_BYTES / 2) return c.ERR_LIMIT_EXTRA;
            const ex = extra_off * 2;
            var j: u32 = 0;
            while (j < n) : (j += 1) {
                exWr16(ex + j * 2, @intCast(rdU(code_bytes, &bitpos, 16)));
            }
            std.mem.writeInt(u32, ins[16..20], extra_off, .little);
            extra_off += n;
        } else if (op == OP_AGG) {
            if (extra_off + 1 > c.EXTRA_BYTES / 2) return c.ERR_LIMIT_EXTRA;
            const ex = extra_off * 2;
            exWr16(ex, @intCast(rdU(code_bytes, &bitpos, 16)));
            std.mem.writeInt(u32, ins[16..20], extra_off, .little);
            extra_off += 1;
        } else if (op == OP_SPATSCAN) {
            // v24: [rad_lo, rad_hi, enter_fn, exit_fn, ax_tf, ay_tf, bx_tf, by_tf]
            if (extra_off + 8 > c.EXTRA_BYTES / 2) return c.ERR_LIMIT_EXTRA;
            const ex = extra_off * 2;
            var j: u32 = 0;
            while (j < 8) : (j += 1) {
                exWr16(ex + j * 2, @intCast(rdU(code_bytes, &bitpos, 16)));
            }
            std.mem.writeInt(u32, ins[16..20], extra_off, .little);
            extra_off += 8;
        } else if (op == OP_SPATSCAN_MERGED) {
            // v31: [rad_lo, rad_hi, ax_tf, ay_tf, then per row
            //       (b_type, touch_tf, enter_fn, exit_fn, bx_tf, by_tf)]
            // count rides operand b (1..=15 — the compiler caps runs)
            const n: u32 = @as(u32, @intCast(bb)) * 6 + 4;
            if (n < 4 or n > 15 * 6 + 4 or extra_off + n > c.EXTRA_BYTES / 2) return c.ERR_LIMIT_EXTRA;
            const ex = extra_off * 2;
            var j: u32 = 0;
            while (j < n) : (j += 1) {
                exWr16(ex + j * 2, @intCast(rdU(code_bytes, &bitpos, 16)));
            }
            std.mem.writeInt(u32, ins[16..20], extra_off, .little);
            extra_off += n;
        } else {
            std.mem.writeInt(u32, ins[16..20], 0, .little);
        }
        out_arena.put(.code, @as(usize, ii) * c.INSTR_SIZE, &ins) catch return c.ERR_LIMIT_EXTRA;
    }
    c.instr_count = n_instr;
    // v93 slice 2: the EXTRA section's live cursor, for `map_print`'s
    // per-section used-bytes line (never hashed; pure reporting).
    c.extra_used = extra_off * 2;

    // v3 trailer: FSM bit-plane transition tables (v8 subsystem 5)
    if (ver >= 3) {
        const n_fsm = r.u8r();
        if (n_fsm > c.MAX_FSM) return c.ERR_LIMIT_FSM;
        c.n_fsms = n_fsm;
        var fi: u32 = 0;
        while (fi < n_fsm) : (fi += 1) {
            _ = r.u16r(); // atom (the table is addressed by FSM-domain position)
            const nstates = r.u8r();
            const span = r.u8r();
            const dst = c.ADDR_FSM + fi * c.FSM_STRIDE;
            c.mem[dst + 2] = @min(nstates, c.FSM_MAX_STATES);
            c.mem[dst + 3] = span;
            const tlen: u32 = @as(u32, @min(nstates, c.FSM_MAX_STATES)) * @as(u32, span);
            if (tlen > c.FSM_MAX_STATES * c.FSM_MAX_STATES) return c.ERR_BAD_HEADER;
            const tbytes = r.take(tlen);
            // v14: a truncated trailer made tbytes[0..tlen] an out-of-bounds
            // slice — the single clearest crafted-file crash. Take() clamps;
            // verify the promised length actually arrived.
            if (tbytes.len < tlen) return c.ERR_TRUNCATED;
            @memcpy(c.mem[dst + 4 .. dst + 4 + tlen], tbytes[0..tlen]);
        }
    }

    // v10 trailer: compile-proven parallel-system groups (flags bit 2).
    // Zeroed on every load BEFORE parsing so a re-load with a plain binary
    // never inherits the previous game's groups (hot-swap safety).
    c.n_par_groups = 0;
    c.par_groups = [_]u16{0} ** (c.MAX_PAR_GROUPS * c.PAR_MAX_MEMBERS);
    c.par_group_len = [_]u8{0} ** c.MAX_PAR_GROUPS;
    if (flags & 4 != 0) {
        const n_groups = r.u8r();
        if (n_groups > c.MAX_PAR_GROUPS) return c.ERR_BAD_HEADER;
        var g: u32 = 0;
        while (g < n_groups) : (g += 1) {
            const n_members = r.u8r();
            if (n_members == 0 or n_members > c.PAR_MAX_MEMBERS) return c.ERR_BAD_HEADER;
            c.par_group_len[g] = n_members;
            var m: u32 = 0;
            while (m < n_members) : (m += 1) {
                const fi = r.u16r();
                if (fi >= n_fns) return c.ERR_BAD_HEADER;
                c.par_groups[g * c.PAR_MAX_MEMBERS + m] = fi;
            }
        }
        c.n_par_groups = n_groups;
    }

    // v11 trailer: arrays schema (flags bit 3). Bases are derived in id order:
    // global arrays pack the GARR plane; entity arrays pack max_live(type)
    // rows of cap*4 into the EARR plane. Overflow = LOUD load error.
    c.arr_ent = [_]u8{0xFF} ** c.MAX_ARRS;
    c.arr_cap = [_]u16{0} ** c.MAX_ARRS;
    c.arr_base = [_]u32{0} ** c.MAX_ARRS;
    c.arr_wide = [_]u8{1} ** c.MAX_ARRS;
    if (flags & 8 != 0) {
        const n = r.u8r();
        if (n > c.MAX_ARRS) return c.ERR_LIMIT_ARRAYS;
        // v93 slice 1: both array plane cursors and their ceilings come
        // from the runtime LayoutTable, never from the constants.
        var gcur: u32 = @import("layout.zig").addr(.garr);
        var ecur: u32 = @import("layout.zig").addr(.earr);
        const gend = @import("layout.zig").addr(.garr) + @import("layout.zig").len(.garr);
        const eend = @import("layout.zig").addr(.earr) + @import("layout.zig").len(.earr);
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            const kind = r.u8r();
            const et = r.u8r();
            const cap = r.u16r();
            // v23.5 (v6 wire): one width byte per array — cells per element
            // (1 = every legacy array, 2 = f64). v1..v5 files carry no byte
            // and default to 1, so legacy carts parse byte-identically.
            var wide: u32 = 1;
            if (ver >= 6) {
                wide = r.u8r();
                if (wide != 1 and wide != 2) return c.ERR_BAD_HEADER;
            }
            if (cap == 0) return c.ERR_BAD_HEADER;
            c.arr_ent[k] = et;
            c.arr_cap[k] = cap;
            c.arr_wide[k] = @intCast(wide);
            if (kind == 0) {
                c.arr_base[k] = gcur;
                gcur +%= @as(u32, cap) * 4 * wide;
                if (gcur > gend) return c.ERR_LIMIT_ARRAYS;
            } else {
                if (et >= c.n_entities) return c.ERR_BAD_HEADER;
                c.arr_base[k] = ecur;
                ecur +%= c.maxLive(et) * @as(u32, cap) * 4 * wide;
                if (ecur > eend) return c.ERR_LIMIT_ARRAYS;
            }
        }
        c.n_arrs = n;
    }

    // v20 trailer: pool schema (flags bit 4). Bases derive in id order from
    // the image tail: per pool [count u32][gens u16[cap] 4-aligned][field
    // planes]. Overflow of the pool plane = LOUD load error (the same
    // contract as arrays). Defaults are module state (hash-neutral).
    c.n_pools = 0;
    if (flags & 16 != 0) {
        if (ver < 5) return c.ERR_BAD_HEADER; // pools only ride v5+ files
        const n = r.u8r();
        if (n > c.MAX_POOLS) return c.ERR_LIMIT_POOLS;
        var cur: u32 = @import("layout.zig").addr(.pools);
        var k: u32 = 0;
        while (k < n) : (k += 1) {
            const cap = r.u16r();
            const nf = r.u8r();
            if (cap == 0 or nf == 0 or nf > c.MAX_PFIELDS) return c.ERR_BAD_HEADER;
            c.pool_cap[k] = cap;
            c.pool_nfields[k] = nf;
            // v23.6 (wire v7): the vt tag carries the field width — tag 5
            // (f64) = TWO cell planes (lo, hi); every other tag = 1. Column
            // offsets are the prefix sum of the widths, so legacy pools
            // (all width 1) get fcol[f] == f and byte-identical addresses.
            var col: u32 = 0;
            var f: u32 = 0;
            while (f < nf) : (f += 1) {
                const vt = r.u8r();
                // v23.6 (wire v7): tag 5 = f64 = TWO cell planes. v23.7
                // Gate 1 (wire v10): tag 7 = vec4fixed = FOUR cell planes
                // (x, y, z, w). Width DERIVED from the tag — the column
                // prefix sum lays the planes out in the pool plane.
                // v23.7 part 5: tag 6 = vec4u8 = ONE cell (the packed
                // u8x4) — the else-1 rule already derives it, and old
                // readers derive the same 1, so unlike tags 5/7 there is
                // NO version floor here (nothing to misdecode; a runtime
                // too old for the packed ops fails loudly at dispatch).
                const w: u8 = if (vt == 5) 2 else if (vt == 7) 4 else if (vt == 8 or vt == 9) 2 else 1;
                if (vt == 5 and ver < 7) return c.ERR_BAD_HEADER; // tag 5 only rides v7+
                if (vt == 7 and ver < 10) return c.ERR_BAD_HEADER; // tag 7 only rides v10+
                // v54: tags 8 (i64) / 9 (u64) = TWO cell planes, v14+ only —
                // a pre-v14 reader would fall them through to the else-1 rule
                // and corrupt every pool row after the field (the tag-5 law).
                if ((vt == 8 or vt == 9) and ver < 14) return c.ERR_BAD_HEADER;
                c.pool_fw[k][f] = w;
                c.pool_fvt[k][f] = vt; // v23.7 part 3: host ABI exposes the tag
                c.pool_fcol[k][f] = col;
                col += w;
                c.pool_defaults[k][f] = r.i32r();
                // f64 defaults are +0.0 by contract: the hi cell stays 0.
                // vec4fixed defaults are all-zero lanes by contract: the
                // y/z/w cells stay 0.
            }
            c.pool_base[k] = cur;
            cur +%= c.poolPlaneBytes(k);
            if (cur > c.MEM_SIZE) return c.ERR_LIMIT_POOLS;
        }
        c.n_pools = n;
    }

    // v21 trailer: dict schema (flags bit 6). Bases derive in id order
    // AFTER the pools in the image tail: per dict [count u32][cap slots of
    // (key u32, val u32), key 0xFFFFFFFF = EMPTY]. Overflow of the tail =
    // LOUD load error (the same contract as pools). The count word starts
    // zero (empty) — the plane memset above already cleared the slots.
    c.n_dicts = 0;
    if (flags & 64 != 0) {
        if (ver < 5) return c.ERR_BAD_HEADER; // dicts only ride v5+ files
        const n = r.u8r();
        if (n > c.MAX_DICTS) return c.ERR_LIMIT_DICTS;
        var cur: u32 = @import("layout.zig").addr(.pools);
        var k: u32 = 0;
        while (k < c.n_pools) : (k += 1) {
            cur +%= c.poolPlaneBytes(k);
        }
        k = 0;
        while (k < n) : (k += 1) {
            const cap = r.u16r();
            if (cap == 0 or (cap & (cap - 1)) != 0) return c.ERR_BAD_HEADER;
            c.dict_cap[k] = cap;
            c.dict_base[k] = cur;
            cur +%= c.dictPlaneBytes(k);
            if (cur > c.MEM_SIZE) return c.ERR_LIMIT_DICTS;
            // every slot starts EMPTY (key 0xFFFFFFFF is the reserved marker;
            // the plane memset above left zeros, which are VALID keys)
            var s: u32 = 0;
            while (s < cap) : (s += 1) c.wr32(c.dictKey(k, s), c.DICT_EMPTY);
        }
        c.n_dicts = n;
    }

    // v1.0 S1: publish the live SimArena boundary — the exact end of the
    // pool/dict planes (never past the arrays, never the whole image).
    {
        var top: u32 = layout.addr(.pools);
        var sk: u32 = 0;
        while (sk < c.n_pools) : (sk += 1) top +%= c.poolPlaneBytes(sk);
        sk = 0;
        while (sk < c.n_dicts) : (sk += 1) top +%= c.dictPlaneBytes(sk);
        layout.setSimUsed(top);
    }

    // v20 trailer: names (flags bit 5) — reflection labels for hosts.
    // Entity names (type order), field names (tf order), fn names, then
    // per pool: name, nfields, field names. All str8 into a static buffer
    // with offset tables (hash-neutral module state).
    // v69: the reachable [0..n_*) slots take their 0xFFFF "no name yet"
    // sentinel HERE (the arrays are zero-filled statics now — the old
    // 2.1KB sentinel fill left the shipped image; see namesReset). An id
    // whose name does not fit NAMES_BYTES keeps the sentinel, identical to
    // a first load's answer (and a hot-swap's stale-label leak closes).
    c.names_len = 0;
    c.namesReset();
    if (flags & 32 != 0) {
        var cur: u32 = 0;
        var k: u32 = 0;
        while (k < c.n_entities) : (k += 1) {
            const s = r.str8();
            if (s.len <= 255 and cur + 1 + s.len <= c.NAMES_BYTES) {
                c.names_buf[cur] = @intCast(s.len);
                @memcpy(c.names_buf[cur + 1 .. cur + 1 + s.len], s);
                c.name_ent[k] = @intCast(cur);
                cur += @intCast(1 + s.len);
            }
        }
        k = 0;
        while (k < c.n_tfs and k < 512) : (k += 1) {
            const s = r.str8();
            if (s.len <= 255 and cur + 1 + s.len <= c.NAMES_BYTES) {
                c.names_buf[cur] = @intCast(s.len);
                @memcpy(c.names_buf[cur + 1 .. cur + 1 + s.len], s);
                c.name_tf[k] = @intCast(cur);
                cur += @intCast(1 + s.len);
            }
        }
        k = 0;
        while (k < c.n_fns) : (k += 1) {
            const s = r.str8();
            if (s.len <= 255 and cur + 1 + s.len <= c.NAMES_BYTES) {
                c.names_buf[cur] = @intCast(s.len);
                @memcpy(c.names_buf[cur + 1 .. cur + 1 + s.len], s);
                c.name_fn[k] = @intCast(cur);
                cur += @intCast(1 + s.len);
            }
        }
        k = 0;
        while (k < c.n_pools) : (k += 1) {
            {
                const s = r.str8();
                if (s.len <= 255 and cur + 1 + s.len <= c.NAMES_BYTES) {
                    c.names_buf[cur] = @intCast(s.len);
                    @memcpy(c.names_buf[cur + 1 .. cur + 1 + s.len], s);
                    c.name_pool[k] = @intCast(cur);
                    cur += @intCast(1 + s.len);
                }
            }
            const nf = r.u8r();
            var fi: u32 = 0;
            while (fi < nf and fi < c.MAX_PFIELDS) : (fi += 1) {
                const s = r.str8();
                if (s.len <= 255 and cur + 1 + s.len <= c.NAMES_BYTES) {
                    c.names_buf[cur] = @intCast(s.len);
                    @memcpy(c.names_buf[cur + 1 .. cur + 1 + s.len], s);
                    c.name_pf[k][fi] = @intCast(cur);
                    cur += @intCast(1 + s.len);
                }
            }
        }
        // v21: dict names (id order, one str8 each)
        k = 0;
        while (k < c.n_dicts) : (k += 1) {
            const s = r.str8();
            if (s.len <= 255 and cur + 1 + s.len <= c.NAMES_BYTES) {
                c.names_buf[cur] = @intCast(s.len);
                @memcpy(c.names_buf[cur + 1 .. cur + 1 + s.len], s);
                c.name_dict[k] = @intCast(cur);
                cur += @intCast(1 + s.len);
            }
        }
        c.names_len = cur;
    }

    // runtime state init
    c.wr32(c.ADDR_INPUT, 0);
    c.wr32(c.ADDR_FRAME, 0);
    c.wr32(c.ADDR_RAND, 0x12345678);
    c.wr32(c.ADDR_SCENE, 0);
    c.wr32(c.ADDR_SHAKE, 0);
    // v7: camera starts at the world origin (viewport shows the top-left
    // corner of the world; world == screen games get offset 0 — v1 behavior)
    c.wr32(c.ADDR_CAM_X, 0);
    c.wr32(c.ADDR_CAM_Y, 0);
    // NOTE: sram_dirty is intentionally NOT cleared here — a save() that
    // happened right before a re-init must still reach the host's persist
    // poll (lila_sram_dirty reads-and-clears; only the host consumes it).

    // zero entity storage + defaults
    ent.resetAll();
    // v93 slice 4: the ONE free list is per-cart state — a previous cart's
    // freed slots must never be handed to the new one (module state).
    ent.freeReset();
    ent.globalsReset();

    // final truncation sweep: any section read that walked off the end set
    // the flag; a file that ends mid-section must not load as "valid but
    // empty" (silent data loss). Valid files end with pos == len, flag clear.

    // v6 trailer: baked cold-data (mesh import, v23.5). Parsed LAST so the
    // array schema has already assigned plane bases; each payload copies
    // straight into its array's cells — the exact bytes the old per-cell
    // init-store path produced, at zero instruction cost. Bounds-checked
    // LOUDLY (bad id, cell overflow, truncation) like every other section.
    if (ver >= 6) {
        const nb = r.u16r();
        var bi: u32 = 0;
        while (bi < nb) : (bi += 1) {
            const arr_id = r.u16r();
            const ncells = r.u32r();
            if (arr_id >= c.n_arrs) return c.ERR_BAD_HEADER;
            // payload cells are PLANE cells (4B): bound = logical cap * width
            const plane_cap: u32 = @as(u32, c.arr_cap[arr_id]) * c.arr_wide[arr_id];
            if (ncells > plane_cap) return c.ERR_LIMIT_ARRAYS;
            var ci: u32 = 0;
            while (ci < ncells) : (ci += 1) {
                const v = r.i32r();
                if (ci < c.arr_cap[arr_id]) c.wr32(c.arr_base[arr_id] + ci * 4, @bitCast(v));
            }
        }
    }

    // v24 PLANE SPLIT: the ASSET trailer — [u32 n_bytes][raw bytes], count
    // ALWAYS present on v11 files (0 = none) so the parse stays linear.
    // The loader ZEROES the plane first (a cart reload must never see the
    // previous cart's bytes — reads past n_bytes are deterministically 0),
    // then copies the blob. The plane lives outside c.mem: never hashed,
    // never snapshotted, never rolled back (see asset.zig).
    if (ver >= 11) {
        const n = r.u32r();
        if (r.truncated) return c.ERR_TRUNCATED;
        if (n > asset.PLANE_SIZE) return c.ERR_LIMIT_ASSET;
        const asset_blob = r.take(n);
        if (r.truncated) return c.ERR_TRUNCATED;
        const rc = asset.load(asset_blob);
        if (rc != 0) return rc;
    }

    // v78 STAGED-B: the DRAWQ slot-table trailer (flags bit 9; v18) —
    // the LAST trailer: [n_slots u8][per slot: kind u8 | cap u16],
    // declaration order. v19 inserts a row-abi byte after n_slots
    // (0 = the legacy 24 B row, 1 = the spec's 64 B row). The loader is
    // the SLOT authority (max 16 — ERR_LIMIT_DRAWQ); the ROW capacity is
    // the OutArena's size at load, so there is no ring-sum law any more.
    // Kind bytes are foreign data on the wire: a byte the plane has no
    // kind for is ERR_BAD_HEADER (never a silent misrender). The engine
    // reads rows back per slot in DECLARATION order — the same order the
    // checker's slot table was written in.
    if (flags & 512 != 0) {
        const n_slots = r.u8r();
        if (r.truncated) return c.ERR_TRUNCATED;
        if (n_slots > drawq_plane.MAX_SLOTS) return c.ERR_LIMIT_DRAWQ;
        var row_abi: u8 = 0;
        if (ver >= 19) {
            row_abi = r.u8r();
            if (r.truncated) return c.ERR_TRUNCATED;
            if (row_abi > 1) return c.ERR_BAD_HEADER;
        }
        var kinds: [16]u8 = undefined;
        var caps: [16]u16 = undefined;
        var s: usize = 0;
        while (s < n_slots) : (s += 1) {
            const k = r.u8r();
            const cap = r.u16r();
            if (r.truncated) return c.ERR_TRUNCATED;
            // the six spec kinds' manifest wire bytes:
            // 0 sphere, 1 cylinder, 5 box, 7 glow, 8 capsule, 9 mesh
            switch (k) {
                0, 1, 5, 7, 8, 9 => {},
                else => return c.ERR_BAD_HEADER,
            }
            if (cap == 0) return c.ERR_BAD_HEADER; // an empty slot is a lie
            kinds[s] = k;
            caps[s] = cap;
        }
        drawq_plane.configure(kinds[0..n_slots], caps[0..n_slots], row_abi);
    }

    // E10.3c: v21 STORAGE-WIDTH TRAILER (flags bit 10, ALWAYS present) —
    // [n_slots u16] then per slot [tf u16][width u8]. Width byte: bit 7
    // signed, bits 0..6 = 8/16/32/64. Missing slots are the lossless
    // full-width 64-bit fallback. Validate the shape here; runtime cell
    // layout stays the legacy layout (no state/hash movement).
    if (flags & 1024 != 0) {
        const n_slots = r.u16r();
        if (r.truncated) return c.ERR_TRUNCATED;
        var si: u32 = 0;
        while (si < n_slots) : (si += 1) {
            _ = r.u16r(); // tf
            const w = r.u8r();
            if (r.truncated) return c.ERR_TRUNCATED;
            const bits = w & 0x7F;
            if (bits != 8 and bits != 16 and bits != 32 and bits != 64) return c.ERR_BAD_HEADER;
        }
    }

    if (r.truncated) return c.ERR_TRUNCATED;
    // v55: the TRAILING-CONSUMPTION GATE — a valid cart is consumed
    // EXACTLY. The loader had no "unexpected trailing data" arm: orphan
    // bytes after the asset trailer were silently ignored. That gap was
    // the tamper-down soft-landing for every trailer-bearing format — a
    // v15 cart with its header downgraded to 14 AND bit 7 cleared strands
    // the wide trailer's bytes in the stream, and the misparse now ends
    // here at a position != len instead of soft-landing (compiler-built
    // carts consume exactly; every leg in the battery re-proves it).
    if (r.pos != blob.len) return c.ERR_BAD_HEADER;
    // v90 PHASE 1 step B: publish the runtime LayoutTable. READ-ONLY
    // metadata — no address moves, no new indexing, so the state hash and
    // the snapshot bytes are unchanged (scripts/test_state_gate.sh proves
    // it against the golden). A failed load never reaches here, so the
    // previous cartridge's table survives a rollback.
    layout.installLegacy();
    return c.ERR_OK;
}


// ---------------- bit-level readers (file scope; Zig has no closures) ----------------

fn rdBit(cb: []const u8, bp: *u32) u1 {
    const byte = bp.* >> 3;
    if (byte >= cb.len) {
        bp.* += 1;
        return 0;
    }
    const v: u1 = @intCast((cb[byte] >> @intCast(bp.* & 7)) & 1);
    bp.* += 1;
    return v;
}

fn rdU(cb: []const u8, bp: *u32, bits: u5) u32 {
    var v: u32 = 0;
    var i: u32 = 0;
    while (i < bits) : (i += 1) {
        v |= @as(u32, rdBit(cb, bp)) << @intCast(i);
    }
    return v;
}

fn rdS(cb: []const u8, bp: *u32, bits: u5) i32 {
    const v = rdU(cb, bp, bits);
    if (bits < 32 and (v >> @intCast(bits - 1)) & 1 == 1) {
        return @bitCast(v | (@as(u32, 0xFFFFFFFF) << @intCast(bits)));
    }
    return @bitCast(v);
}
