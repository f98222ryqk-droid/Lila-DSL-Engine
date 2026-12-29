//! Field layout: bit-width inference and dense/cold row packing.
//! (split out of the checker monolith — the layout math is testable on its own)

use super::*;

// ---------------- field layout ----------------

pub(crate) fn bits_for_uint(v: u64) -> u8 {
    let mut w = 4u8;
    while w < 16 && v >= (1u64 << w) { w += 1; }
    w
}

/// Rewrite bare identifiers that name fields of entity `ei` into
/// `__ent.<field>` accesses (used to type-check fsm guards against a
/// synthetic parameter). Globals and builtins stay untouched.
pub(crate) fn wrap_entity_fields(e: &Expr, ei: usize, entities: &[EntityInfo]) -> Expr {
    match e {
        Expr::Ident(name) => {
            let is_field = entities[ei].fields.iter().any(|f| &f.name == name);
            if is_field {
                Expr::Field(Box::new(Expr::Ident("__ent".into())), name.clone())
            } else {
                e.clone()
            }
        }
        Expr::Unary(op, a) => Expr::Unary(*op, Box::new(wrap_entity_fields(a, ei, entities))),
        Expr::Binary(op, a, b) => Expr::Binary(
            *op,
            Box::new(wrap_entity_fields(a, ei, entities)),
            Box::new(wrap_entity_fields(b, ei, entities)),
        ),
        Expr::Call(name, args) => Expr::Call(
            name.clone(),
            args.iter().map(|a| wrap_entity_fields(a, ei, entities)).collect(),
        ),
        other => other.clone(),
    }
}

pub(crate) fn bits_for_sint(v: i64) -> u8 {
    let mut w = 4;
    loop {
        let min = -(1i64 << (w - 1));
        let max = (1i64 << (w - 1)) - 1;
        if v >= min && v <= max { break; }
        w += 1;
        if w > 16 { break; }
    }
    w.min(16)
}

pub(crate) fn build_fields(fields: &[FieldDecl], _ent: Option<&str>, what: &str, cap_ent: u32, cap_override: Option<u32>) -> Result<(EntityInfo, u32), String> {
    let mut out: Vec<FieldInfo> = Vec::new();
    let mut dense_bits: u32 = 0;
    let mut cold_bits: u32 = 0;
    for fd in fields {
        let (vt, bits, default) = match &fd.ty {
            Ty::Struct(_) => return Err(format!("internal: struct type survived lowering (field '{}') — a lilac bug, please report it", fd.name)),
            Ty::Fixed => {
                // Int literal defaults are whole units: `x: fixed = 256` means
                // 256 pixels -> 256 << 8 in Q24.8. Fixed literals (`= 1.0`) are
                // already Q24.8.
                // The int->fixed widening is CHECKED: the old `(v * 256) as i32`
                // wrapped silently for |v| > 8388607 (`x: fixed = 10000000`
                // defaulted to -1734967296). The Q24.8 cell holds
                // -8388608..8388607 whole units — anything else fires.
                if let Some(v) = fd.default_int {
                    if v < -8388608 || v > 8388607 {
                        return Err(format!("{} field '{}': fixed default {} is outside the Q24.8 range (whole units -8388608..8388607) — assign in init() instead", what, fd.name, v));
                    }
                }
                let d = fd.default_fix
                    .or(fd.default_int.map(|v| (v * 256) as i32))
                    .unwrap_or(0);
                (VT::Fixed, 32u8, d)
            }
            Ty::Bool => {
                let d = if fd.default_bool.unwrap_or(false) { 1 } else { 0 };
                (VT::Bool, 1u8, d)
            }
            Ty::Ang => {
                // ang is a raw u16 cell (4096 units = 360°): a default outside
                // 0..65535 would wrap on the first masked load — loud, never
                // silent.
                if let Some(v) = fd.default_int {
                    if v < 0 || v > 65535 {
                        return Err(format!("{} field '{}': ang default {} is outside 0..65535 — fix the value or assign in init()", what, fd.name, v));
                    }
                }
                let d = fd.default_int.unwrap_or(0) as i32;
                (VT::Ang, 16u8, d)
            }
            Ty::UInt(w) => {
                let w = if *w == 0 {
                    match fd.default_int {
                        Some(v) if v >= 0 => bits_for_uint(v as u64),
                        Some(_) => return Err(format!("{} field '{}': unsigned default must be >= 0", what, fd.name)),
                        None => 8,
                    }
                } else { *w };
                // The default must be REPRESENTABLE in the resolved width:
                // every load masks to the schema width, so an out-of-range
                // default silently read back as a different number
                // (u8 = 300 loaded as 44). Inferred widths fit by
                // construction; this check catches both paths anyway.
                if let Some(v) = fd.default_int {
                    if v < 0 || v >= (1i64 << w) {
                        return Err(format!("{} field '{}': default {} does not fit u{} (0..{}) — widen the type or fix the value", what, fd.name, v, w, (1i64 << w) - 1));
                    }
                }
                let d = fd.default_int.unwrap_or(0) as i32;
                (VT::Int, w, d)
            }
            Ty::SInt(w) => {
                let w = if *w == 0 {
                    match fd.default_int {
                        Some(v) => bits_for_sint(v),
                        None => 8,
                    }
                } else { *w };
                if let Some(v) = fd.default_int {
                    let lo = -(1i64 << (w - 1));
                    let hi = (1i64 << (w - 1)) - 1;
                    if v < lo || v > hi {
                        return Err(format!("{} field '{}': default {} does not fit s{} ({}..{}) — widen the type or fix the value", what, fd.name, v, w, lo, hi));
                    }
                }
                let d = fd.default_int.unwrap_or(0) as i32;
                (VT::Int, w, d)
            }
            Ty::Entity(tname) => {
                return Err(format!("{} field '{}': entity refs cannot be stored fields (handle-free design) — if '{}' is meant as a record, declare `struct {} {{ ... }}` BEFORE this use", what, fd.name, tname, tname));
            }
            Ty::F32 => {
                // v20: software-IEEE binary32 cell — 32 bits, no sign-ext,
                // default = raw IEEE bits (parser put them in default_int)
                (VT::F32, 32u8, fd.default_int.unwrap_or(0) as i32)
            }
            Ty::F64 => {
                // v23 TIER-1: software-IEEE binary64 cell — 64 bits stored
                // as two 32-bit cells.
                // v54 BUG CLOSE: an explicit non-+0.0 f64 default used to
                // flow SILENTLY through here — the parser parks the full
                // 64 literal bits in default_int, this arm truncated to the
                // low i32, and the field defaulted to a denormal lie. The
                // one-cell record can only ever carry +0.0 correctly, so
                // that is now the ONLY explicit default it accepts (the
                // pool-field law, on the entity/global plane too).
                if fd.default_fix.is_some() || fd.default_bool.is_some()
                    || (fd.default_int.is_some() && fd.default_int.unwrap() != 0)
                {
                    return Err(format!("{} field '{}': f64 fields default to +0.0 (explicit defaults are one 32-bit cell wide by design — assign in init() instead)", what, fd.name));
                }
                (VT::F64, 64u8, 0)
            }
            // v54 (P26.4 rung 2): the 64-bit integer scalars — 64-bit
            // field windows, the schema-width law routes LD/ST through the
            // two-cell helpers. EXPLICIT defaults fire loudly: the tf
            // record's default field is one i32 cell wide (the f64
            // pool-field law, extended honestly to the entity/global plane
            // — an ungated `x: f64 = 1.5d` would silently default to +0.0
            // because only the low literal bits can ride the record).
            Ty::I64 | Ty::U64 => {
                if fd.default_fix.is_some() || fd.default_bool.is_some()
                    || (fd.default_int.is_some() && fd.default_int.unwrap() != 0)
                {
                    return Err(format!("{} field '{}': i64/u64 fields default to 0 (explicit defaults are one 32-bit cell wide by design — assign in init() instead)", what, fd.name));
                }
                (if matches!(fd.ty, Ty::I64) { VT::I64 } else { VT::U64 }, 64u8, 0)
            }
            Ty::DD => return Err(format!("{} field '{}': dd fields are not supported (pass dd as function params/returns or use locals)", what, fd.name)),
            Ty::Vec4Fixed => {
                // v23 STEP 5: SIMD vector — 4 × Q24.8 = 128 bits (one SSE reg).
                // Tier-0 type — the SoA repacker can pack 4 consecutive fixed
                // fields into a vec4 layout for SSE/NEON AOT compilation.
                (VT::Vec4Fixed, 128u8, fd.default_int.unwrap_or(0) as i32)
            }
            Ty::Vec4U8 => {
                // v23 STEP 5: SIMD vector — 4 × u8 = 32 bits (packed in one i32).
                // Tier-0 type — the hot-segment form for the SoA repacker.
                (VT::Vec4U8, 32u8, fd.default_int.unwrap_or(0) as i32)
            }
            Ty::Thread(_) => {
                // v23 STEP 7: thread<T> as an entity field is a 32-bit
                // handle (the host thread id). Tier-1 type.
                (VT::Thread(0), 32u8, fd.default_int.unwrap_or(0) as i32)
            }
        };
        // v23.7 (wire v9): a vec4fixed field is FOUR 32-bit BIT-PLANES — the
        // whole-vector store path reads/writes lane k at off + 32k. Align the
        // field start to a 128-bit boundary so the four planes are also a
        // 16-BYTE-aligned window: the AOT backends lower a whole-vector move
        // to a single SIMD load/store (movdqu / <4 x i32>) aimed at
        // row_base + off/8. vec4fixed is a v23-only type, so no legacy cart
        // layout changes — every cart that hits this alignment is new.
        let (vt, bits, default) = if vt == VT::Vec4Fixed {
            if fd.cold {
                cold_bits = (cold_bits + 127) & !127u32;
            } else {
                dense_bits = (dense_bits + 127) & !127u32;
            }
            (vt, bits, default)
        } else {
            (vt, bits, default)
        };
        // The schema's field offsets are u16 BIT offsets on the wire
        // (off_bits / c_off_bits): a field starting past bit 65535 used to
        // WRAP its offset silently and ALIAS an earlier field (field 257
        // landed on field 1's bits — a corrupt cart, zero diagnostics).
        // Name the offending field instead. Globals carry their own louder
        // budget (GLOBALS_BYTES at page-0, checked by the caller); this is
        // the per-row law for every other build_fields user.
        if dense_bits > 65535 || cold_bits > 65535 {
            return Err(format!(
                "{} field '{}': row offset {} bits exceeds the schema's u16 bit-offset limit (65535 bits = 8191 bytes per row) — split the entity, move bulk data into arrays, or mark seldom-read fields cold",
                what, fd.name, if fd.cold { cold_bits } else { dense_bits }
            ));
        }
        let off_bits = if fd.cold { cold_bits as u16 } else { dense_bits as u16 };
        let c_off_bits = if fd.cold { cold_bits as u16 } else { 0 };
        if fd.cold {
            cold_bits += bits as u32;
        } else {
            dense_bits += bits as u32;
        }
        let signed = matches!(&fd.ty, Ty::SInt(_));
        out.push(FieldInfo {
            name: fd.name.clone(), vt, signed, bits, cold: fd.cold,
            off_bits, c_off_bits, default,
            private: fd.private, // v53: the visibility marker rides to the checker
        });
    }
    let row_bytes = dense_bits.div_ceil(8) as u16;
    let cold_bytes = cold_bits.div_ceil(8) as u16;
    // per-type live cap: particles pools override; else game-declared
    // capacity (v2) or the engine default. The runtime enforces this at
    // spawn time AND validates it at load.
    let max_live = if what == "global" { 0 } else { cap_override.unwrap_or(cap_ent) };
    Ok((EntityInfo {
        name: what.to_string(),
        fields: out, row_bytes, cold_bytes, max_live,
        ns: None, // v53: the caller (check) fills the declaring namespace
    }, dense_bits))
}

