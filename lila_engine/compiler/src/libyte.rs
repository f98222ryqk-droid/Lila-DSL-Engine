//! .libyte binary format emitter (and the Huffman bitstream packer).
//! Layout documented in docs/SPEC.md — Zig loader (runtime/src/loader.zig)
//! and disasm.rs must parse in EXACTLY this order.

use crate::checker::{Ctx, FnKind, GLOBAL_ENT, TableInfo};
use crate::codegen::{self, Code, OpK};
use crate::huffman;

pub struct BitWriter {
    pub bytes: Vec<u8>,
    bit: u32, // 0..7
}

impl BitWriter {
    pub fn new() -> Self { BitWriter { bytes: Vec::new(), bit: 0 } }
    pub fn write_bit(&mut self, b: bool) {
        if self.bit == 0 { self.bytes.push(0); }
        if b {
            let last = self.bytes.len() - 1;
            self.bytes[last] |= 1u8 << self.bit;
        }
        self.bit = (self.bit + 1) % 8;
    }
    /// Write `len` bits of `code`, MSB of the code FIRST (sequential order).
    pub fn write_code(&mut self, code: u16, len: u8) {
        for i in (0..len).rev() {
            self.write_bit(((code >> i) & 1) != 0);
        }
    }
    pub fn write_u(&mut self, v: u32, bits: u8) {
        for i in 0..bits {
            self.write_bit(((v >> i) & 1) != 0);
        }
    }
    pub fn write_s(&mut self, v: i32, bits: u8) {
        let u = v as u32;
        self.write_u(u, bits);
    }
    pub fn total_bits(&self) -> u32 {
        (self.bytes.len() as u32).saturating_sub(1) * 8 + self.bit
    }
}

struct Bw {
    buf: Vec<u8>,
}

impl Bw {
    fn new() -> Self { Bw { buf: Vec::new() } }
    fn u8(&mut self, v: u8) { self.buf.push(v); }
    fn u16(&mut self, v: u16) { self.buf.extend_from_slice(&v.to_le_bytes()); }
    fn u32(&mut self, v: u32) { self.buf.extend_from_slice(&v.to_le_bytes()); }
    fn i16(&mut self, v: i16) { self.buf.extend_from_slice(&v.to_le_bytes()); }
    fn i32(&mut self, v: i32) { self.buf.extend_from_slice(&v.to_le_bytes()); }
    fn bytes(&mut self, v: &[u8]) { self.buf.extend_from_slice(v); }
}

pub struct EmitResult {
    pub bytes: Vec<u8>,
    pub code_uncompressed: usize, // bytes if 1 byte per opcode + operands
    pub code_packed: usize,       // packed bitstream bytes
    pub text_uncompressed: usize, // raw text payload bytes (0 if not packed)
    pub text_packed: usize,       // entropy-coded payload bytes
}

/// v3 = the OPTIMIZER format: FSM bit-plane tables (subsystem 5) and/or
/// fitted sfx programs (subsystem 4). A v3 header ALWAYS carries the v2
/// capacity/world block (linear parsing); v1/v2 files are byte-identical to
/// the pre-optimizer compiler (legacy contract).
///
/// v4 = the v17 EXPRESSION-LANGUAGE format: the bytecode contains one of the
/// appended opcodes (RET_V/RET_GET/ITER_POP/KEY_EDGE/DIST_NEAR/M4_LOOK).
/// Runtimes built before v17 reject the version loudly (ERR_VERSION) instead
/// of misdecoding the stream — a v4 file is a CONTRACT, not a suggestion.
/// Everything else v17 adds (break/continue/ternary/switch/min/max/clamp/
/// lerp/2-D arrays/includes) lowers to v1..v3 opcodes, so games that don't
/// use the new opcodes keep their exact legacy bytes.
/// E10.3c: v21 emission is OPT-IN. Set `LILA_WIRE_V21=1` (or true/yes/on)
/// to emit v21; an ordinary build with the switch off stays on the legacy
/// feature-driven wire versions v1..v20 and keeps the shipped artifact
/// unchanged. Reading old carts and the lossless lift stay always on.
pub fn wire_v21_enabled() -> bool {
    std::env::var("LILA_WIRE_V21")
        .map(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes" | "on"))
        .unwrap_or(false)
}

pub fn emitted_version(ctx: &Ctx, fsm_tables: &[Vec<u8>], has_parallel: bool, code: Option<&Code>) -> u16 {
    if wire_v21_enabled() {
        crate::gen_spec_registry::WIRE_VERSION_LATEST
    } else {
        legacy_feature_version(ctx, fsm_tables, has_parallel, code)
    }
}

/// The pre-v21 feature-driven version floor (v1..v20). Kept verbatim so the
/// existing v1..v20 contract stays documented and source-pinned.
pub fn legacy_feature_version(ctx: &Ctx, fsm_tables: &[Vec<u8>], has_parallel: bool, code: Option<&Code>) -> u16 {
    // v78 OPT_RENDER STAGED-B (v79's token arity): v18 = any drawq call.
    // The .libyte gains the DRAWQ slot-table trailer (flags bit 9, the LAST
    // trailer after the asset trailer: [n_slots u8][per slot: kind u8 |
    // cap u16], declaration order) and OP_DRAWQ (0xE5) rows popping SIX
    // values (x, y, z, r, tok, rgba — the v79 arity). Pre-v18 runtimes
    // reject the header loudly (ERR_VERSION) instead of parsing a cart
    // whose render block silently vanishes (the silent-data-loss class —
    // one law, three fires). ver 17 is REFUSED on sight (the retired v78
    // 5-pop arity would misexecute: silent geometry corruption). The
    // ZERO-BYTES law survives: declarations without a call stay on the
    // pre-v78 format (the version is the CODE's property).
    if let Some(code) = code {
        // v1.0 B: the 0xFE escape prefix (OP_EXT + u8 sub) opens the
        // 0xFE00..=0xFEFF logical opcode space. Any extended opcode makes
        // the cart wire v20; pre-v20 carts keep their exact bytes/version.
        if code.instrs.iter().any(|i| i.op >= crate::codegen::OP_EXT_BASE) {
            return 20;
        }
        // v93 render slice: a drawq with an EXPLICIT row kind rides the
        // high bits of the slot byte (k+1, 0 = the 6-arg form). Any such
        // site makes the cart v19: the trailer gains a row-abi byte and
        // the runtime uses the 64 B spec row. Kind-less carts stay v18
        // (the legacy 24 B row, byte-identical).
        if code.instrs.iter().any(|i| i.op == crate::codegen::OP_DRAWQ && ((i.a >> 4) & 7) != 0) {
            return 19;
        }
        if code.instrs.iter().any(|i| i.op == crate::codegen::OP_DRAWQ) {
            return 18;
        }
    }
    // v56 (P26.4 rung 4, the LAST audit item) THE LOC-READY TEXT TABLE:
    // v16 = any text locale variant (`#a@N: "..."`). The variants ride
    // the LOCALE TRAILER (flags bit 8, parsed immediately after the texts
    // section): [n_locales u8] then per locale 1..n [n_entries u8]
    // [handle u8][len u8][bytes]. Locale 0 — the un-suffixed default AND
    // the fallback — stays in the unchanged texts section, so a cart
    // without variants compiles to its exact pre-v56 bytes (the additive
    // claim). The version is the LOUD gate: a pre-v16 runtime rejects the
    // header (ERR_VERSION) instead of parsing the cart with the variants
    // silently missing — which would strand every locale-1+ draw on the
    // default string (the silent-data-loss class). The flags bit is the
    // tamper floor: the loader enforces ver == 16 <=> bit 8 in BOTH
    // directions (one law, three fires — the v55 pattern). Checked FIRST:
    // a v16 header carries every earlier block, wide dispatch included
    // (bit 7 may ride a v16 header or not — the v55 floor was widened
    // from `ver == 15` to `ver >= 15` for exactly this case).
    if !ctx.text_variants.is_empty() {
        return 16;
    }
    // v55 (P26.4 rung 3) DISPATCH TABLES ABOVE THE 255-ENTRY CAP: v15 = any
    // table key above 255 OR any table with more than 255 entries. Those
    // entries ride the WIDE DISPATCH TRAILER (flags bit 7, parsed between
    // the legacy tables section and the scenes section): per wide table
    // [table u8][n u16][entries (key u16, fn u16)]. The legacy section is
    // untouched — narrow-only tables with <= 255 entries compile to the
    // exact pre-v55 bytes (the additive claim). The version is the LOUD
    // gate: a pre-v15 runtime rejects the header (ERR_VERSION) instead of
    // parsing the cart with the wide dispatch silently missing — which
    // would strand every wide-keyed behavior call on an unmapped key (the
    // silent-data-loss class). The flags bit is the tamper floor: the
    // loader enforces ver == 15 <=> bit 7 in BOTH directions, so a header
    // downgraded to 14 with the bit still set fires ERR_BAD_HEADER, and
    // downgrading with the bit cleared leaves orphan bytes in the stream
    // that the trailing-consumption gate rejects. Checked FIRST: a v15
    // header carries every earlier block.
    if ctx.tables.iter().any(|t| t.entries.len() > 255 || t.entries.iter().any(|(k, _)| *k > 255)) {
        return 15;
    }
    // v54 (P26.4 rung 2) THE 64-BIT INTEGER SCALARS: v14 = the i64/u64
    // opcode family (0xC6..0xE4 — wrapping add/sub/mul, the _S/_U divide/
    // mod/compare/shift pairs, the conversions) AND/OR an i64/u64 TYPED
    // FIELD (schema vt tag 8/9, a 64-bit window = TWO stack cells) AND/OR
    // an i64/u64 POOL FIELD (pool schema vt tag 8/9, two cell planes).
    // The opcodes are BRAND-NEW no-operand stack ops: a pre-v14 loader
    // would decode them fine SHAPE-wise but soft-land them as silent no-ops
    // — arithmetic would LIE silently (the SEL_W hazard class, applied to
    // semantics instead of stream sync). A pre-v14 reader would also fall
    // the unknown tags 8/9 through to `ang` (3) in the tf registry — a
    // 16-bit scalar read of a 64-bit window's low bits. ANY cart carrying
    // any of the three forces v14 — pre-v14 runtimes reject the header
    // loudly (the loader allowlists versions). Checked FIRST: a v14 header
    // carries every earlier block.
    if code.map(|c| c.instrs.iter().any(|i| (crate::codegen::OP_I64_ADD..=crate::codegen::OP_F642U64).contains(&i.op))).unwrap_or(false)
        || ctx.typed_fields.iter().any(|t| matches!(t.vt, crate::checker::VT::I64 | crate::checker::VT::U64))
        || ctx.pools.iter().any(|p| p.fields.iter().any(|f| matches!(f.vt, crate::checker::VT::I64 | crate::checker::VT::U64)))
        || ctx.arrays.iter().any(|a| matches!(a.elem, crate::checker::VT::I64 | crate::checker::VT::U64))
    {
        return 14;
    }
    // v32 TEXTURED MESH PASS: v13 = OP_DRAW3DIT (0xC5, the textured
    // indexed mesh draw — three U8 array-id operands + the tex/rgba stack
    // args). The opcode is BRAND-NEW with a 3-operand shape: a pre-v13
    // loader's unknown-op arm decodes it operand-free and silently
    // desyncs the instruction stream (the SEL_W hazard class). ANY cart
    // containing it forces v13 — pre-v32 runtimes reject the header
    // loudly (the loader allowlists versions). Checked FIRST: a v13
    // header carries every earlier block, including v11's mandatory
    // asset-trailer count.
    if code.map(|c| c.instrs.iter().any(|i| i.op == codegen::OP_DRAW3DIT)).unwrap_or(false)
    {
        return 13;
    }
    // v31 MERGED COLLIDE PASS: v12 = OP_SPATSCAN_MERGED (0xC4, N same-A
    // rows as one pass; 4 + 6*rows extra words). The opcode is BRAND-NEW:
    // a pre-v31 loader's unknown-op arm decodes it as no-operand and
    // silently desyncs the instruction stream (the SEL_W hazard class).
    // ANY cart containing it forces v12 — pre-v31 runtimes reject the
    // header loudly (the loader allowlists versions). Checked FIRST: a
    // v12 header carries every earlier block, including v11's mandatory
    // asset-trailer count.
    if code.map(|c| c.instrs.iter().any(|i| i.op == codegen::OP_SPATSCAN_MERGED)).unwrap_or(false)
    {
        return 12;
    }
    // v24 PLANE SPLIT (P24): v11 = OP_AREAD (0xC3, the asset-plane word
    // read) and/or an embedded ASSET trailer (u32 byte count + raw bytes)
    // and/or — the deferred floor fix — OP_SPATSCAN (0xC2).
    // 0xC2/0xC3 are BRAND-NEW opcodes: a pre-v24 loader's unknown-op arm
    // decodes them as no-operand ops and silently desyncs the instruction
    // stream (the SEL_W hazard class); the asset trailer would be read as
    // trailing garbage. ANY cart containing either op or an embedded asset
    // forces v11 — pre-v11 runtimes reject the header loudly (the loader
    // allowlists versions). Checked FIRST: a v11 header carries every
    // earlier block. (v11 carts ALWAYS carry the asset trailer — count
    // 0 when nothing is embedded — so the loader's parse stays linear.)
    if code.map(|c| c.instrs.iter().any(|i| i.op == codegen::OP_SPATSCAN || i.op == codegen::OP_AREAD)).unwrap_or(false)
        || !ctx.assets.is_empty()
    {
        return 11;
    }
    // v23.7 Gate 1: v10 = a vec4fixed POOL FIELD (schema vt tag 7, FOUR cell
    // planes) and/OR a whole-vector pool op (PL_LD4/PL_ST4). Both are
    // BRAND-NEW shapes: a pre-v10 loader derives 1 cell per field from the
    // pool schema tags it knows (the column prefix sum would misplace every
    // field after a vec4 — silent row corruption across the whole pool
    // plane), and an unknown 0xC0/0xC1 opcode would desync the instruction
    // stream (the SEL_W hazard class). ANY cart containing either forces
    // v10 — pre-v10 runtimes reject the header loudly (ERR_VERSION).
    // Checked FIRST: a v10 header carries every earlier block.
    if ctx.pools.iter().any(|p| p.fields.iter().any(|f| f.vt == crate::checker::VT::Vec4Fixed))
        || code.map(|c| c.instrs.iter().any(|i| i.op == codegen::OP_PL_LD4 || i.op == codegen::OP_PL_ST4)).unwrap_or(false)
    {
        return 10;
    }
    // v23.7: v9 = OP_VEC4F_DIV (0xBF, lane-wise divide) AND/OR a vec4fixed
    // TYPED FIELD (schema vt tag 7, the four bit-plane columns). Both are
    // BRAND-NEW shapes: an old loader would decode 0xBF as a no-operand op
    // and desync the stream SILENTLY (the SEL_W hazard class), and a tag-7
    // tf record would fall through every old vt match to `ang` (3) — a
    // scalar 32-bit read of lane 0 while the game pushes four cells. ANY
    // cart containing either forces v9 — pre-v9 runtimes reject the header
    // loudly (ERR_VERSION) instead. Checked FIRST: a v9 header carries every
    // earlier block; the loader gates each trailer on its own ver floor.
    if code.map(|c| c.instrs.iter().any(|i| i.op == codegen::OP_VEC4F_DIV)).unwrap_or(false)
        || ctx.typed_fields.iter().any(|t| t.vt == crate::checker::VT::Vec4Fixed)
    {
        return 9;
    }
    // v23.7: v8 = OP_SEL_W (the multi-cell branchless select, 0xBE). The
    // opcode is BRAND-NEW: an old loader's unknown-opcode arm would decode
    // it as a no-operand op and desync the whole instruction stream
    // SILENTLY (the same hazard class as the v7 PL_PUSH reshuffle), so ANY
    // cart containing a SEL_W forces v8 — pre-v8 runtimes reject the header
    // loudly (ERR_VERSION) instead. Checked FIRST: a SEL_W forces 8 even
    // when pools/baked data would force 7/6/5 (a v8 header carries every
    // earlier block; the loader gates each trailer on its own ver floor).
    if code.map(|c| c.instrs.iter().any(|i| i.op == codegen::OP_SEL_W)).unwrap_or(false) {
        return 8;
    }
    // v23.6: v7 = f64 POOL FIELDS (the pool schema vt tag gains 5 = f64,
    // a two-cell field; PL_LD64/PL_ST64 ride it). Old runtimes reject v7
    // loudly (ERR_VERSION) — a v6 reader would silently treat tag 5 as a
    // 1-cell int field and corrupt every pool row, so the bump is loud by
    // design. Checked FIRST: an f64 pool field forces 7 even when baked
    // data / f64 arrays would force 6 (a v7 header carries every earlier
    // block; the loader gates each trailer on its own ver floor).
    // v23.7 Gate 1: v10 = a vec4fixed POOL FIELD (schema vt tag 7, FOUR cell
    // planes) and/OR a whole-vector pool op (PL_LD4/PL_ST4). Both are
    // BRAND-NEW shapes: a pre-v10 loader derives 1 cell per field from the
    // pool schema tags it knows (the column prefix sum would misplace every
    // field after a vec4 — silent row corruption across the whole pool
    // plane), and an unknown 0xC0/0xC1 opcode would desync the instruction
    // stream (the SEL_W hazard class). ANY cart containing either forces
    // v10 — pre-v10 runtimes reject the header loudly (ERR_VERSION).
    // (The v10 check lives at the TOP of this fn — a v10 header carries
    // every earlier block, so it must outrank the v9/v8/v7 floors.)
    if ctx.pools.iter().any(|p| p.fields.iter().any(|f| f.vt == crate::checker::VT::F64)) {
        return 7;
    }
    // v23.6: the OP_PL_PUSH encoding changed (c = listed-field count, b =
    // cells) — ANY cart containing a push forces v7 so old loaders (which
    // read the list length from b) reject loudly instead of desyncing.
    if code.map(|c| c.instrs.iter().any(|i| i.op == codegen::OP_PL_PUSH)).unwrap_or(false) {
        return 7;
    }
    // v23.5: v6 = the BAKED COLD-DATA format (mesh import) + the arrays
    // schema's elem-width byte (f64 array elements = 2 cells). Old runtimes
    // reject v6 loudly (ERR_VERSION), the same contract as every prior wire
    // bump. Checked FIRST: baked/f64-arrays force 6 even when pools/dicts
    // would force 5 (a v6 header always carries the v5 block; the loader
    // gates the pool/dict trailers on ver>=5, so both parse).
    if !ctx.baked.is_empty() || ctx.arrays.iter().any(|a| a.elem == crate::checker::VT::F64) {
        return 6;
    }
    if let Some(c) = code {
        // v20: any appended opcode past v17's 0x65, a pool decl, or a
        // declared memory tier forces the v5 contract (pool schema trailer,
        // mem_mb header word). Pre-v20 runtimes reject v5 loudly.
        // v21: dict decls ride the same contract (dict schema trailer,
        // flags bit 6).
        if c.instrs.iter().any(|i| i.op > codegen::OP_M4_LOOK) || !ctx.pools.is_empty()
            || ctx.game.mem_mb.is_some() || !ctx.dicts.is_empty() {
            return 5;
        }
        if c.instrs.iter().any(|i| i.op > codegen::OP_DRAW3DI) {
            return 4;
        }
    } else if !ctx.pools.is_empty() || ctx.game.mem_mb.is_some() || !ctx.dicts.is_empty() {
        return 5;
    }
    let has_fitted = ctx.sfx.iter().any(|p| p.kind >= 4);
    // v11: arrays force v3 (their schema table rides the v3 trailer)
    if !fsm_tables.is_empty() || has_fitted || has_parallel || !ctx.arrays.is_empty() {
        3
    } else {
        legacy_version(ctx)
    }
}

fn legacy_version(ctx: &Ctx) -> u16 {
    let has_v2 = ctx.game.capacity.is_some()
        || ctx.game.world_w.is_some() || ctx.game.world_h.is_some();
    if has_v2 { 2 } else { 1 }
}

/// E10.3c wire encoding for one planned storage width: bit 7 = signed,
/// bits 0..6 = 8/16/32/64.
pub fn encode_storage_width(w: crate::opt::q32_storage::StorageWidth) -> u8 {
    (if w.signed { 0x80 } else { 0 }) | (w.bits & 0x7f)
}

pub fn emit(
    ctx: &Ctx,
    code: &Code,
    fsm_tables: &[Vec<u8>],
    par_groups: &[Vec<u16>],
    storage_widths: &[(u16, u8)],
) -> EmitResult {
    let mut w = Bw::new();

    // ---- header ----
    // v1: fixed limits (512 entity slots implied).
    // v2: game-declared capacity + world dims — emitted ONLY when the game
    // declares one of them, so default games stay byte-identical to v1 files.
    // The v2 "reserved" u32 now carries the world: (world_w | world_h << 16)
    // in effective pixels (world defaults to the screen — packed value then
    // equals width|height<<16, never 0 for sane games; old v2 files with
    // reserved=0 fall back to world == screen in the loader).
    // v3: optimizer format — ALWAYS includes the v2 block, then (after the
    // code section) the FSM bit-plane tables; fitted sfx extend their base
    // records in place. See emitted_version().
    let cap = ctx.game.capacity;
    let world_w = ctx.game.world_w.unwrap_or(ctx.game.width);
    let world_h = ctx.game.world_h.unwrap_or(ctx.game.height);
    let ver: u16 = emitted_version(ctx, fsm_tables, !par_groups.is_empty(), Some(code));
    w.bytes(b"LIBY");
    w.u16(ver);
    let mut flags = 0u16;
    if ctx.game.wrap { flags |= 1; }
    // bit 1: texts shipped entropy-coded with a per-game canonical Huffman
    // dictionary (dictionary synthesis; loader inflates with the same
    // canonical decoder it uses for opcodes)
    let pack_texts = ctx.game.optimize && !ctx.texts.is_empty();
    if pack_texts { flags |= 2; }
    // bit 2: v10 parallel-systems trailer present (subsystem 10 — compile-
    // proven disjoint update groups the runtime may execute concurrently)
    if !par_groups.is_empty() { flags |= 4; }
    // bit 3: v11 arrays schema table present (fixed-capacity arrays with
    // their kind/entity/capacity geometry)
    if !ctx.arrays.is_empty() { flags |= 8; }
    // bit 4: v20 pool schema table present (dynamic side tables: capacity,
    // field cell types + defaults — the loader derives the pool plane layout)
    if !ctx.pools.is_empty() { flags |= 16; }
    // bit 6: v21 dict schema table present (u32->u32 tables: slot counts —
    // the loader assigns the image-tail bases after the pools)
    if !ctx.dicts.is_empty() { flags |= 64; }
    // bit 5: v20 names trailer present (entity/field/fn/pool names —
    // host-side reflection labels; gameplay never reads it)
    if ctx.game.reflection { flags |= 32; }
    // bit 7: v55 wide dispatch trailer present (tables with keys above 255
    // or more than 255 entries — the section rides between the legacy
    // tables section and the scenes section). The loader enforces the
    // ver >= 15 <=> bit 7 law in both directions (tamper floor).
    let has_wide_tables = ctx.tables.iter()
        .any(|t| t.entries.len() > 255 || t.entries.iter().any(|(k, _)| *k > 255));
    if has_wide_tables { flags |= 128; }
    // bit 8: v56 locale trailer present (text locale variants — the
    // section rides immediately after the texts section). The loader
    // enforces ver == 16 <=> bit 8 in both directions (tamper floor).
    if !ctx.text_variants.is_empty() { flags |= 256; }
    // bit 9: v78 STAGED-B drawq slot-table trailer present (the LAST
    // trailer after the asset trailer). The loader enforces ver >= 17 <=>
    // bit 9 in both directions (tamper floor) and REFUSES ver 17 (the
    // retired 5-pop arity). Present ONLY when the code carries OP_DRAWQ —
    // a render/style declaration alone stays zero bytes (the sdf posture).
    let has_drawq = code.instrs.iter().any(|i| i.op == crate::codegen::OP_DRAWQ || i.op == crate::codegen::OP_DRAWQ_OBOX || i.op == crate::codegen::OP_DRAWQ_TMESH || i.op == crate::codegen::OP_DRAWQ_TERRAIN || i.op == crate::codegen::OP_DRAWQ_LIGHT || i.op == crate::codegen::OP_DRAWQ_SPOT || i.op == crate::codegen::OP_DRAWQ_SUN);
    if has_drawq { flags |= 512; }
    // bit 10: E10.3c v21 storage-width trailer (always present on native v21;
    // the lossless legacy wrapper uses bit 15 and carries an embedded v1..v20
    // cart instead). The loader enforces ver >= 21 <=> bit 10.
    if ver >= 21 { flags |= 1024; }
    w.u16(flags);
    w.u16(ctx.game.width as u16);
    w.u16(ctx.game.height as u16);
    w.u8(ctx.entities.len() as u8);
    w.u16(ctx.fns.len() as u16);
    w.u8(ctx.tables.len() as u8);
    w.u8(ctx.scenes.len() as u8);
    match ver {
        1 => {}
        2 => {
            w.u32(cap.unwrap_or(512)); // capacity: entity slots per type
            w.u32(world_w | (world_h << 16)); // world dims (v7; was reserved=0)
        }
        _ => {
            // v3: the v2 block is ALWAYS present (defaults fill in) so the
            // loader parse stays linear: ver>=2 -> read cap+world.
            w.u32(cap.unwrap_or(512));
            w.u32(world_w | (world_h << 16));
            // v5: the memory tier the game is built for (flat image size,
            // MB). 0 = the engine default (2MB). The loader validates it
            // against the build profile (ERR_LIMIT_MEM) — the same loud
            // capacity contract as entities.
            if ver >= 5 {
                w.u32(ctx.game.mem_mb.unwrap_or(0));
            }
        }
    }

    // ---- atom name table (disasm/debug only; runtime ignores) ----
    w.u16(ctx.atom_names.len() as u16);
    for n in &ctx.atom_names {
        w.u8(n.len() as u8);
        w.bytes(n.as_bytes());
    }

    // ---- domain atom-id lists (disasm/debug; runtime ignores) ----
    let text_atom_ids: Vec<u16> = ctx.texts.iter().map(|(a, _)| *a).collect();
    let doms: [&Vec<u16>; 7] = [
        &ctx.sound, &ctx.keys, &text_atom_ids,
        &ctx.scene_atom_ids, &ctx.sprite_atoms, &ctx.music_atoms, &ctx.anim_atoms,
    ];
    for d in doms {
        w.u16(d.len() as u16);
        for a in d.iter() { w.u16(*a); }
    }

    // ---- texts (runtime) ----
    // SUBSYSTEM 9 — DICTIONARY SYNTHESIS (information theory): the text
    // payload's byte entropy is swept at BUILD time and a canonical Huffman
    // dictionary UNIQUE to this game ships inline with the payload. The
    // runtime's shared ~40-line canonical decoder (the same one that
    // inflates opcodes) is the only decompressor in the engine — there is no
    // generic inflate/LZ4/Zstd library anywhere in the footprint.
    w.u16(ctx.texts.len() as u16);
    let (mut text_raw, mut text_packed) = (0usize, 0usize);
    if pack_texts {
        // payload = the raw layout itself (u8 len + bytes per text) so the
        // loader's post-decode parse is IDENTICAL in both modes
        let mut payload: Vec<u8> = Vec::new();
        for (_, s) in &ctx.texts {
            payload.push(s.len() as u8);
            payload.extend_from_slice(s.as_bytes());
        }
        text_raw = payload.len();
        let mut tfreq = [0u32; 256];
        for b in &payload { tfreq[*b as usize] += 1; }
        let ttable = huffman::build(&tfreq);
        let tcodes = huffman::canonical_codes(&ttable);
        let tnsyms = ttable.lens.iter().filter(|&&l| l > 0).count();
        w.u16(tnsyms as u16);
        for s in 0..256 {
            if ttable.lens[s] > 0 { w.u8(s as u8); w.u8(ttable.lens[s]); }
        }
        w.u32(payload.len() as u32);
        let mut tbw = BitWriter::new();
        for b in &payload {
            let (cv, l) = tcodes[*b as usize];
            if l == 0 { tbw.write_u(*b as u32, 8); } else { tbw.write_code(cv, l); }
        }
        text_packed = tbw.bytes.len();
        w.u32(text_packed as u32);
        w.bytes(&tbw.bytes);
    } else {
        for (_, s) in &ctx.texts {
            w.u8(s.len() as u8);
            w.bytes(s.as_bytes());
        }
    }

    // ---- v56 LOCALE TRAILER (flags bit 8, ver 16) ----
    // The loc-ready half of the text table: per-locale overrides keyed by
    // text HANDLE (the index into the texts section above — locale 0 IS
    // that section, the un-suffixed default AND the fallback). Layout:
    //   [n_locales u8]                      (1 + the highest locale id;
    //                                        locale 0 always exists)
    //   per locale L = 1 .. n_locales-1:
    //     [n_entries u8]                    (sparse: only overridden handles)
    //     per entry (handle-ascending, the loader's order/dup door):
    //       [handle u8][len u8][bytes]     (the same 64-byte row shape the
    //                                        texts section writes — len
    //                                        byte + up to 62 chars)
    // Raw, never entropy-packed: variants are sparse short lists (the
    // packed texts section earns its dictionary over the dense locale-0
    // payload; the trailer's entropy would never pay for its own decoder
    // fork — the loader's post-decode parse stays IDENTICAL in both text
    // modes either way, and the trailer parse stays byte-linear).
    if !ctx.text_variants.is_empty() {
        // text_variants arrived from the checker sorted by (locale, handle)
        let n_locales = 1 + ctx.text_variants.iter().map(|(_, l, _)| *l).max().unwrap();
        w.u8(n_locales);
        for l in 1..n_locales {
            let entries: Vec<&(u16, u8, String)> =
                ctx.text_variants.iter().filter(|(_, vl, _)| *vl == l).collect();
            w.u8(entries.len() as u8);
            for (h, _, s) in entries {
                w.u8(*h as u8);
                w.u8(s.len() as u8);
                w.bytes(s.as_bytes());
            }
        }
    }

    // ---- entity schemas + auto-integration pairs ----
    // Per entity: layout + (pos_tf, vel_tf, mask) pairs for x/vx, y/vy.
    // mask = (dim<<8)-1 when game.wrap (bitwise AND wrap), else 0 (no mask).
    // This is the manual's "metaprogrammed context-driven physics": the
    // compiler emits bespoke integration, the runtime executes 2 ops per axis.
    for (ent_pos, e) in ctx.entities.iter().enumerate() {
        w.u16(e.row_bytes);
        w.u16(e.cold_bytes);
        w.u16(e.max_live as u16);
        // integration pairs: x/vx and y/vy when both exist as dense fixed fields
        let field_tf = |name: &str| -> Option<u16> {
            let fi = e.fields.iter().position(|f| {
                f.name == name && f.vt == crate::checker::VT::Fixed && !f.cold
            })?;
            ctx.typed_fields.iter().position(|t| {
                t.ent as usize == ent_pos && t.field as usize == fi
            }).map(|p| p as u16)
        };
        let mut pairs: Vec<(u16, u16, i32)> = Vec::new();
        if let (Some(xt), Some(vxt)) = (field_tf("x"), field_tf("vx")) {
            // v7: wrap domain is the WORLD (defaults to the screen)
            let mask = if ctx.game.wrap { ((world_w as i64) << 8) - 1 } else { 0 };
            pairs.push((xt, vxt, mask as i32));
        }
        if let (Some(yt), Some(vyt)) = (field_tf("y"), field_tf("vy")) {
            let mask = if ctx.game.wrap { ((world_h as i64) << 8) - 1 } else { 0 };
            pairs.push((yt, vyt, mask as i32));
        }
        w.u8(pairs.len() as u8);
        for (p, v, m) in pairs {
            w.u16(p);
            w.u16(v);
            w.i32(m);
        }
    }

    // ---- typed-field registry ----
    w.u16(ctx.typed_fields.len() as u16);
    for tf in &ctx.typed_fields {
        w.u8(tf.ent);
        w.u16(tf.off_bits);
        w.u16(tf.c_off_bits);
        // v23.7 (wire v9): a vec4fixed field is FOUR 32-bit bit-planes. The
        // internal width is 128 (row accounting), but the tf record's width
        // byte carries the width of ONE plane (32): 128 = 0x80 would collide
        // with the sign flag, and a 128 width would fail the loader's
        // i32-payload geometry check. The vt tag (7) tells the loader to
        // validate all four planes at off + 0/32/64/96 and the runtime to
        // route LD/ST through the whole-vector path.
        let (bits_byte, vt) = match tf.vt {
            crate::checker::VT::Vec4Fixed => (32u8, 7u8),
            // v54: the 64-bit integer fields — dedicated tags 8 (i64) / 9
            // (u64), appended never renumbered (the tag-5 law). The bits
            // byte carries 64 (the width cap since v23.1's f64 fields);
            // i64 sets the 0x80 sign flag (inert for the 64-bit raw loads,
            // honest for host readers), u64 clears it.
            crate::checker::VT::I64 => (64u8 | 0x80, 8u8),
            crate::checker::VT::U64 => (64u8, 9u8),
            _ => (
                tf.bits | if tf.signed { 0x80 } else { 0 },
                match tf.vt {
                    crate::checker::VT::Fixed => 0u8,
                    crate::checker::VT::Int => 1u8,
                    crate::checker::VT::Bool => 2u8,
                    crate::checker::VT::F32 => 4u8, // v20: soft-float cell
                    // v23.1: f64 fields carry a DEDICATED wire tag (they were
                    // mislabeled `ang` (3) by the v23 scaffolding, which would have
                    // made any host-side lane generator treat a 64-bit field as a
                    // 16-bit angle). Tag 5 is appended — never renumbered.
                    crate::checker::VT::F64 => 5u8,
                    // v23.1: vec4u8 (four u8 lanes in one cell) — dedicated tag so
                    // host lane generators never mistake it for an angle.
                    crate::checker::VT::Vec4U8 => 6u8,
                    _ => 3u8, // ang
                },
            ),
        };
        w.u8(bits_byte);
        w.u8(vt);
        w.u8(tf.cold as u8);
        let default = if tf.ent == GLOBAL_ENT {
            ctx.globals[tf.field as usize].default
        } else {
            ctx.entities[tf.ent as usize].fields[tf.field as usize].default
        };
        w.i32(default);
    }

    // ---- sprites (14B vertices) ----
    w.u16(ctx.sprites.len() as u16);
    for s in &ctx.sprites {
        w.u16(s.verts.len() as u16);
        for v in &s.verts {
            w.i16(v.x);
            w.i16(v.y);
            w.u16(v.u);
            w.u16(v.v);
            w.u32(v.rgba);
            w.u16(v.tok);
        }
    }

    // ---- music ----
    w.u16(ctx.music.len() as u16);
    for m in &ctx.music {
        w.u16(m.bpm as u16);
        w.u8(m.voices.len() as u8);
        for v in &m.voices {
            w.u8(v.wave);
            w.u8(v.vol);
            w.u8(v.rows.len() as u8);
            for r in &v.rows { w.u16(*r); }
        }
    }

    // ---- sfx programs, in SOUND DOMAIN ORDER ----
    // (runtime indexes programs by sound-atom domain position)
    // v8 SUBSYSTEM 4: kind >= 4 = build-time fitted voice. The BASE record
    // keeps the legacy 8-byte shape (kind in the wave byte, zeros elsewhere);
    // v3 files EXTEND it in place with the fitted parameters, so a v3 loader
    // branches once per record and v1/v2 files stay byte-identical.
    w.u16(ctx.sound.len() as u16);
    for atom in &ctx.sound {
        let prog = ctx.sfx.iter().find(|p| &p.atom == atom);
        match prog {
            Some(p) => {
                w.u8(p.wave);
                w.u16(p.freq.max(0).min(65535) as u16);
                w.i16(p.sweep.clamp(-32768, 32767) as i16);
                w.u8(p.decay.clamp(1, 255) as u8);
                w.u8(p.vol as u8);
                if ver >= 3 {
                    match &p.fitted {
                        Some(crate::opt::audio::FittedModel::Fm(m)) => {
                            // FM: out(t) = env(t)·sin(φc + I·sin(φm)) [+ noise]
                            w.u16(m.f0);
                            w.i16(m.sweep);
                            w.u8(m.ratio_q4);
                            w.u8(m.index_q4);
                            w.u8(m.decay);
                            w.u8(m.vol);
                            w.u8(m.noise);
                        }
                        Some(crate::opt::audio::FittedModel::Add(m)) => {
                            // ADD: out(t) = env(t)·Σ aᵢ·sin(2π rᵢ f0 t + φᵢ)
                            w.u16(m.f0);
                            w.u8(m.decay);
                            w.u8(m.vol);
                            w.u8(m.partials.len() as u8);
                            for (r, a, ph) in &m.partials {
                                w.u8(*r); w.u8(*a); w.u8(*ph);
                            }
                        }
                        None => {}
                    }
                }
            }
            None => {
                // undeclared program: silence
                w.u8(2); w.u16(0); w.i16(0); w.u8(1); w.u8(0);
            }
        }
    }

    // ---- anims ----
    w.u16(ctx.anims.len() as u16);
    for a in &ctx.anims {
        w.u16(a.duration);
        w.u8(a.segs.len() as u8);
        for s in &a.segs {
            w.u16(s.t0);
            w.i32(s.p0);
            w.i32(s.m0);
            w.i32(s.p1);
            w.i32(s.m1);
        }
    }

    // ---- fn table ----
    for f in &code.fns {
        let kind = match f.kind {
            FnKind::Init => 0u8,
            FnKind::Update0 => 1,
            FnKind::FsmUpdate => 8,
            FnKind::UpdateEnt => 2,
            FnKind::Draw0 => 3,
            FnKind::DrawEnt => 4,
            FnKind::Helper => 5,
            FnKind::Scene => 6,
            FnKind::Table => 7,
        };
        w.u8(kind);
        w.u8(f.entity);
        w.u8(f.nparams);
        w.u8(f.nlocals);
        w.u32(f.start);
        w.u32(f.len);
    }

    // ---- dispatch tables ----
    // v55: the legacy section carries ONLY the first 255 NARROW entries
    // (sorted order — deterministic which 255). Narrow entries beyond
    // that (the 256-distinct-narrow-keys case) and every wide-key entry
    // ride the wide dispatch trailer below. Carts with narrow-only tables
    // of <= 255 entries emit the exact pre-v55 bytes here.
    for t in &ctx.tables {
        let narrow: Vec<&(u16, u16)> = t.entries.iter()
            .filter(|(k, _)| *k <= 255).take(255).collect();
        w.u8(narrow.len() as u8);
        for (k, fi) in narrow {
            w.u8(*k as u8);
            w.u16(*fi);
        }
    }
    // ---- v55: wide dispatch trailer (flags bit 7, wire v15) ----
    // Emitted ONLY when some table has a key above 255 or more than 255
    // entries (the same condition that forces the v15 header + bit 7).
    // Layout, parsed between the legacy tables section and the scenes
    // section: [n_wide u8] then per wide table [table u8][n u16]
    // [entries: (key u16, fn u16)...]. A narrow key MAY appear here (the
    // 256th narrow entry) — the loader routes it to the same direct-map
    // slot the legacy section fills. Keys are unique per table (the
    // checker's loud dup gate), so legacy-first + wide-overflow never
    // double-writes a slot with two different fns.
    if has_wide_tables {
        let wide: Vec<(usize, &TableInfo)> = ctx.tables.iter().enumerate()
            .filter(|(_, t)| t.entries.len() > 255 || t.entries.iter().any(|(k, _)| *k > 255))
            .collect();
        w.u8(wide.len() as u8);
        for (ti, t) in wide {
            // every entry NOT already carried by the legacy section:
            // wide keys in full + narrow entries past the first 255
            let carried: std::collections::HashSet<u16> = t.entries.iter()
                .filter(|(k, _)| *k <= 255).take(255).map(|(k, _)| *k).collect();
            let rest: Vec<&(u16, u16)> = t.entries.iter()
                .filter(|(k, _)| !carried.contains(k)).collect();
            w.u8(ti as u8);
            w.u16(rest.len() as u16);
            for (k, fi) in rest {
                w.u16(*k);
                w.u16(*fi);
            }
        }
    }
    // scenes (scene-domain order -> fn index)
    for (_, fi) in &ctx.scenes {
        w.u16(*fi);
    }

    // ---- pool ----
    w.u16(code.pool.len() as u16);
    for v in &code.pool { w.i32(*v); }

    // ---- huffman table ----
    let mut freqs = [0u32; 256];
    let wire_sym = |op: u16| -> u8 { if op >= crate::codegen::OP_EXT_BASE { 0xFE } else { op as u8 } };
    for ins in &code.instrs { freqs[wire_sym(ins.op) as usize] += 1; }
    let table = huffman::build(&freqs);
    let codes = huffman::canonical_codes(&table);
    let nsyms = table.lens.iter().filter(|&&l| l > 0).count();
    w.u16(nsyms as u16);
    for s in 0..256 {
        if table.lens[s] > 0 {
            w.u8(s as u8);
            w.u8(table.lens[s]);
        }
    }

    // ---- code bitstream ----
    let mut bw = BitWriter::new();
    let mut uncompressed = 0usize;
    for (i, ins) in code.instrs.iter().enumerate() {
        let sym = wire_sym(ins.op);
        let (code_val, len) = codes[sym as usize];
        if len == 0 {
            // symbol never in freq (shouldn't happen) — give it 8 bits escape
            bw.write_u(sym as u32, 8);
            uncompressed += 1;
        } else {
            bw.write_code(code_val, len);
            uncompressed += 1;
        }
        if sym == 0xFE {
            // extended opcode: prefix 0xFE + raw 8-bit sub-opcode
            bw.write_u((ins.op & 0xFF) as u32, 8);
            uncompressed += 1;
        }
        let (ka, kb, kc) = codegen::sig(ins.op);
        // jump-class operands are ABSOLUTE instr indices -> convert to relative
        let jump_a = matches!(ins.op,
            codegen::OP_JMP | codegen::OP_JZ | codegen::OP_JNZ
            | codegen::OP_FOR_ADV | codegen::OP_FOR_MASK_ADV | codegen::OP_PL_FOR_ADV);
        let jump_c = ins.op == codegen::OP_FOR_BGN || ins.op == codegen::OP_FOR_MASK_BGN || ins.op == codegen::OP_PL_FOR_BGN;
        for (k, v) in [(ka, ins.a), (kb, ins.b), (kc, ins.c)] {
            match k {
                OpK::None => {}
                OpK::U8 => { bw.write_u(v as u32, 8); uncompressed += 1; }
                OpK::U16 => { bw.write_u(v as u32, 16); uncompressed += 2; }
                OpK::S16 => {
                    // both jump families store pc-relative targets (a/c ops
                    // alike) — the disasm's width-walk mirrors this exactly
                    let rel = if jump_a || jump_c {
                        v - (i as i32 + 1)
                    } else { v };
                    bw.write_s(rel, 16); uncompressed += 2;
                }
                OpK::S8 => { bw.write_s(v, 8); uncompressed += 1; }
                OpK::PoolU16 => { bw.write_u(v as u32, 16); uncompressed += 2; }
            }
        }
        // SPAWN extra tf list; COLLIDE_MASK extra [x_tf, y_tf] (subsystem 3);
        // v17 DIST_NEAR extra [x_tf, y_tf] (nearest-entity query);
        // v20 PL_PUSH extra = the pushed field indices (local, count in b)
        // v24 SPATSCAN extra = [rad_lo, rad_hi, enter_fn, exit_fn, ax, ay, bx, by]
        // v31 SPATSCAN_MERGED extra = [rad_lo, rad_hi, ax, ay, then per row
        //   (b_type, touch_tf, enter_fn, exit_fn, bx_tf, by_tf) — 4 + 6*rows,
        //   the count rides operand b]
        if ins.op == codegen::OP_SPAWN || ins.op == codegen::OP_COLLIDE_MASK || ins.op == codegen::OP_DIST_NEAR || ins.op == codegen::OP_PL_PUSH
            || ins.op == codegen::OP_AGG || ins.op == codegen::OP_SPATSCAN || ins.op == codegen::OP_SPATSCAN_MERGED {
            for tf in &ins.extra {
                bw.write_u(*tf as u32, 16);
                uncompressed += 2;
            }
        }
    }

    w.u32(code.instrs.len() as u32);
    w.u32(bw.total_bits());
    w.u32(bw.bytes.len() as u32);
    w.bytes(&bw.bytes);

    // ---- v3: FSM bit-plane transition tables (subsystem 5) ----
    // T[state * span + events] = next state; span = 2^max_guards (<= 2^4).
    // The runtime consults the table with ONE shift+mask (OP_FSM_NEXT);
    // guard priority was precomputed here by opt::fsm::build_table.
    if ver >= 3 {
        w.u8(fsm_tables.len() as u8);
        for (f, t) in ctx.fsms.iter().zip(fsm_tables) {
            let max_g = f.guards.iter().map(|g| g.len()).max().unwrap_or(0);
            let span: u8 = if max_g == 0 { 1 } else { 1u8 << max_g };
            w.u16(f.atom);
            w.u8(f.states.len() as u8);
            w.u8(span);
            w.bytes(t);
        }
    }

    // ---- v10: parallel-system groups (subsystem 10) ----
    // Groups of UpdateEnt fn indices the compiler PROVED mutually data-
    // disjoint and side-effect free. The runtime executes each group's
    // members on concurrent workers — no scheduler, no locks, no speculation:
    // the proof is the whole mechanism, and it was free (build-time).
    if !par_groups.is_empty() && ver >= 3 {
        w.u8(par_groups.len() as u8);
        for g in par_groups {
            w.u8(g.len() as u8);
            for &fi in g {
                w.u16(fi);
            }
        }
    }

    // ---- v11: arrays schema table (flags bit 3) ----
    // One descriptor per array, in id order (globals first, then per-entity
    // in entity order). The runtime derives the flat-memory plane layout
    // from these: global arrays pack a 4B/cell region; entity arrays pack
    // max_live(type) rows of cap*4B. Sizes are compile-time constants, so
    // the loader can reject a game whose arrays exceed the build profile
    // LOUDLY (ERR_LIMIT_ARRAYS) instead of clipping silently.
    if !ctx.arrays.is_empty() && ver >= 3 {
        w.u8(ctx.arrays.len() as u8);
        for a in &ctx.arrays {
            w.u8(if a.ent == GLOBAL_ENT { 0 } else { 1 }); // kind
            w.u8(a.ent);
            w.u16(a.cap as u16);
            // v23.5 (v6 wire): cells per element — 2 for f64 arrays, 1 for
            // everything else. v1..v5 files stop at cap (the loader
            // defaults width to 1), so legacy bytes are unchanged.
            if ver >= 6 {
                w.u8(if matches!(a.elem, crate::checker::VT::F64 | crate::checker::VT::I64 | crate::checker::VT::U64) { 2 } else { 1 }); // v54: i64/u64 elements carry two cells
            }
        }
    }

    // ---- v20: pool schema table (flags bit 4) ----
    // One descriptor per pool, in id order. The runtime derives the pool
    // plane layout (per pool: count u32 | gens u16[cap] (4-aligned) | field
    // cell planes) and rejects a game whose pools exceed the image tail
    // LOUDLY (ERR_LIMIT_POOLS). Defaults are raw cell values (fixed = Q24.8).
    if !ctx.pools.is_empty() && ver >= 5 {
        w.u8(ctx.pools.len() as u8);
        for p in &ctx.pools {
            w.u16(p.cap as u16);
            w.u8(p.fields.len() as u8);
            for f in &p.fields {
                let vt = match f.vt {
                    crate::checker::VT::Fixed => 0u8,
                    crate::checker::VT::Int => 1,
                    crate::checker::VT::Bool => 2,
                    crate::checker::VT::Ang => 3,
                    crate::checker::VT::F32 => 4, // v20: soft-float cell
                    // v23.6 (wire v7): f64 = TWO cell planes (lo, hi). The
                    // width is DERIVED from the tag — no trailer shape change.
                    crate::checker::VT::F64 => 5,
                    // v23.7 Gate 1 (wire v10): vec4fixed = FOUR cell planes
                    // (x, y, z, w). Width derived from the tag, same rule.
                    crate::checker::VT::Vec4Fixed => 7,
                    // v23.7 part 5: vec4u8 = ONE cell (the packed u8x4, tag
                    // 6 — the SAME tag entity fields have used since v23.1).
                    // No width change for old readers (their else-1 rule
                    // already derives 1), so NO wire bump — a pre-v23.1
                    // runtime fails loudly on the VEC4U_ADD opcode instead.
                    crate::checker::VT::Vec4U8 => 6,
                    // v54: i64/u64 pool fields — TWO cell planes, tags 8/9
                    // (the tag-5 f64 law, appended never renumbered).
                    // Defaults are 0 (the checker's one-cell law).
                    crate::checker::VT::I64 => 8,
                    crate::checker::VT::U64 => 9,
                    _ => 1, // unreachable: pool fields are scalar-checked
                };
                w.u8(vt);
                w.i32(f.default);
            }
        }
    }

    // ---- v20: names trailer (flags bit 5) — System.Reflection, LILA way ----
    // Entity names (type order), field names (typed-field registry order),
    // fn names (fn table order), then per pool: name + field names. All
    // str8. Gameplay NEVER reads this; host editors map typed-field ids to
    // real labels through lila_name(). Old loaders stop before it.
    if ctx.game.reflection {
        for e in &ctx.entities { w_str8(&mut w, &e.name); }
        for tf in &ctx.typed_fields {
            let name = if tf.ent == GLOBAL_ENT {
                ctx.globals[tf.field as usize].name.clone()
            } else {
                ctx.entities[tf.ent as usize].fields[tf.field as usize].name.clone()
            };
            w_str8(&mut w, &name);
        }
        for f in &ctx.fns { w_str8(&mut w, &f.name); }
        for p in &ctx.pools {
            w_str8(&mut w, &p.name);
            w.u8(p.fields.len() as u8);
            for f in &p.fields { w_str8(&mut w, &f.name); }
        }
        for d in &ctx.dicts { w_str8(&mut w, &d.name); }
    }

    // ---- v21: dict schema table (flags bit 6) ----
    // One u16 slot count per dict, in id order. The loader assigns each
    // dict a base in the image tail AFTER the pools (layout per dict:
    // [count u32][slots: cap * 8B of (key u32, val u32)] — key 0xFFFFFFFF
    // is the reserved EMPTY marker) and rejects overflow LOUDLY.
    if !ctx.dicts.is_empty() && ver >= 5 {
        w.u8(ctx.dicts.len() as u8);
        for d in &ctx.dicts {
            w.u16(d.cap as u16);
        }
    }

    // ---- v6: baked cold-data trailer (v23.5 mesh import) ----
    // Global-array initial contents, keyed by array id: the loader copies
    // each payload straight into the array's GARR plane base AFTER the
    // schema tables assign bases, BEFORE init() runs — byte-for-byte the
    // same plane state the old init-store path produced, at zero
    // instruction cost. Count is ALWAYS present for v6 (0 = none), so the
    // loader's parse stays linear.
    if ver >= 6 {
        w.u16(ctx.baked.len() as u16);
        for (arr_id, cells) in &ctx.baked {
            w.u16(*arr_id as u16);
            w.u32(cells.len() as u32);
            for v in cells { w.i32(*v); }
        }
    }

    // ---- v11: ASSET trailer (v24 plane split) ----
    // ONE anonymous blob: [u32 byte count][raw bytes]. The loader copies it
    // to the ASSET plane (outside c.mem — never hashed, never snapshotted,
    // never rolled back) BEFORE init() runs; the game reads words with
    // asset(i). Count is ALWAYS present for v11 (0 = none) so the parse
    // stays linear. Bounds are the loader's job (ERR_LIMIT_ASSET when the
    // blob exceeds the profile's asset plane).
    if ver >= 11 {
        w.u32(ctx.assets.len() as u32);
        w.bytes(&ctx.assets);
    }

    // ---- v78 STAGED-B: DRAWQ slot-table trailer (flags bit 9, wire v18) ----
    // [n_slots u8][per slot: kind u8 | cap u16], declaration order. The
    // loader configures the analytic plane's per-archetype rings from it
    // (max 16 slots, ring sum <= 2048 — the checker mirrors the same law
    // at compile time; ERR_LIMIT_DRAWQ is the load-time twin). The token
    // is the CODE's property: a render block with NO drawq call ships the
    // exact pre-v78 bytes (zero-bytes law, the sdf posture).
    if has_drawq {
        w.u8(ctx.drawq_wire.len() as u8);
        // v19: the row-abi byte (1 = the spec's 64 B row). v18 carts have
        // no such byte (their trailer shape is unchanged).
        if ver >= 19 {
            w.u8(1);
        }
        for (kind, cap) in &ctx.drawq_wire {
            w.u8(*kind);
            w.u16(*cap);
        }
    }

    // ---- E10.3c v21 STORAGE-WIDTH TRAILER (flags bit 10, ALWAYS present) ----
    // [n_slots u16] then per Q32.32 storage slot [tf u16][width u8]. Width
    // byte: bit 7 signed, bits 0..6 = 8/16/32/64. Missing slots mean the
    // lossless full-width 64-bit fallback. The planner output is carried
    // verbatim; a range that cannot be proven stays at 64 bits.
    if ver >= 21 {
        w.u16(storage_widths.len() as u16);
        for (tf, width) in storage_widths {
            w.u16(*tf);
            w.u8(*width);
        }
    }

    EmitResult {
        bytes: w.buf,
        code_uncompressed: uncompressed,
        code_packed: bw.bytes.len(),
        text_uncompressed: text_raw,
        text_packed,
    }
}

fn w_str8(w: &mut Bw, s: &str) {
    w.u8(s.len() as u8);
    w.bytes(s.as_bytes());
}

/// E10.3c: lossless legacy lift. A v1..v20 cart is wrapped in a v21 envelope
/// (`LIBY` + u16 21 + u16 0x8000) followed by the exact original cart bytes.
/// The loader unwraps and runs the original parser, so every draw, state byte
/// and report value stays identical. Cost is 8 bytes on the lifted cart.
pub const V21_LEGACY_WRAPPER_FLAG: u16 = 0x8000;

pub fn upgrade_to_v21(bytes: &[u8]) -> Result<Vec<u8>, String> {
    if bytes.len() < 8 || &bytes[0..4] != b"LIBY" {
        return Err("not a .libyte cart".into());
    }
    let ver = u16::from_le_bytes([bytes[4], bytes[5]]);
    let min = crate::gen_spec_registry::WIRE_VERSION_LEGACY_MIN;
    let max = crate::gen_spec_registry::WIRE_VERSION_LEGACY_MAX;
    if ver < min || ver > max {
        return Err(format!("legacy lift expects v{}..v{}, got v{}", min, max, ver));
    }
    let latest = crate::gen_spec_registry::WIRE_VERSION_LATEST;
    let mut out = Vec::with_capacity(bytes.len() + 8);
    out.extend_from_slice(b"LIBY");
    out.extend_from_slice(&latest.to_le_bytes());
    out.extend_from_slice(&V21_LEGACY_WRAPPER_FLAG.to_le_bytes());
    out.extend_from_slice(bytes);
    Ok(out)
}

pub fn is_v21_legacy_wrapper(bytes: &[u8]) -> bool {
    bytes.len() >= 8
        && &bytes[0..4] == b"LIBY"
        && u16::from_le_bytes([bytes[4], bytes[5]]) == crate::gen_spec_registry::WIRE_VERSION_LATEST
        && u16::from_le_bytes([bytes[6], bytes[7]]) == V21_LEGACY_WRAPPER_FLAG
}
