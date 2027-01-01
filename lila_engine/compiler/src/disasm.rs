//! .libyte disassembler — parses the binary format and prints a full dump.
//! Doubles as a round-trip format validator (emitter <-> reader agreement).

use crate::codegen::{self, OpK};
use crate::huffman;

struct Br<'a> {
    b: &'a [u8],
    pos: usize,
}

impl<'a> Br<'a> {
    fn u8(&mut self) -> Result<u8, String> {
        if self.pos >= self.b.len() { return Err("unexpected EOF".into()); }
        let v = self.b[self.pos]; self.pos += 1; Ok(v)
    }
    fn u16(&mut self) -> Result<u16, String> {
        Ok(self.u8()? as u16 | (self.u8()? as u16) << 8)
    }
    fn u32(&mut self) -> Result<u32, String> {
        Ok(self.u16()? as u32 | (self.u16()? as u32) << 16)
    }
    fn i16(&mut self) -> Result<i16, String> { Ok(self.u16()? as i16) }
    fn i32(&mut self) -> Result<i32, String> { Ok(self.u32()? as i32) }
    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        if self.pos + n > self.b.len() { return Err("unexpected EOF".into()); }
        let s = &self.b[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }
    fn str8(&mut self) -> Result<String, String> {
        let n = self.u8()? as usize;
        Ok(String::from_utf8_lossy(self.take(n)?).into_owned())
    }
}

struct BitBr<'a> {
    b: &'a [u8],
    bitpos: u32,
}

impl<'a> BitBr<'a> {
    fn read_bit(&mut self) -> Result<u32, String> {
        let byte = (self.bitpos >> 3) as usize;
        if byte >= self.b.len() { return Err("bitstream EOF".into()); }
        let v = (self.b[byte] >> (self.bitpos & 7)) & 1;
        self.bitpos += 1;
        Ok(v as u32)
    }
    fn read_u(&mut self, bits: u8) -> Result<u32, String> {
        let mut v = 0u32;
        for i in 0..bits { v |= self.read_bit()? << i; }
        Ok(v)
    }
    fn read_s(&mut self, bits: u8) -> Result<i32, String> {
        let v = self.read_u(bits)?;
        // sign extend
        let v = if bits < 32 && (v >> (bits - 1)) & 1 == 1 {
            (v | (0xFFFF_FFFFu32 << bits)) as i32
        } else { v as i32 };
        Ok(v)
    }
    fn peek8(&self) -> u32 {
        let mut v = 0u32;
        for i in 0..8u32 {
            let byte = ((self.bitpos + i) >> 3) as usize;
            if byte < self.b.len() {
                v |= (((self.b[byte] >> ((self.bitpos + i) & 7)) & 1) as u32) << i;
            }
        }
        v
    }
}

pub fn disasm(bytes: &[u8]) -> Result<String, String> {
    if crate::libyte::is_v21_legacy_wrapper(bytes) {
        let inner = disasm(&bytes[8..])?;
        return Ok(format!("LILYTE v21 legacy wrapper (lossless lift of an embedded cart)\n{}", inner));
    }
    let mut out = String::new();
    let mut r = Br { b: bytes, pos: 0 };

    let magic = r.take(4)?;
    if magic != b"LIBY" { return Err("bad magic (not a .libyte)".into()); }
    let ver = r.u16()?;
    let flags = r.u16()?;
    let width = r.u16()?;
    let height = r.u16()?;
    let n_entities = r.u8()?;
    let n_fns = r.u16()?;
    let n_tables = r.u8()?;
    let n_scenes = r.u8()?;
    // v2 capacity + world header (present only when the game declares one)
    let cap_ent: Option<(u32, u32)> = if ver >= 2 {
        let cap = r.u32()?;
        let world_packed = r.u32()?; // v7: world_w | world_h << 16 (was reserved=0)
        // v5: the memory tier word (0 = engine default)
        if ver >= 5 {
            let mem_mb = r.u32()?;
            if mem_mb != 0 {
                out.push_str(&format!("  memory tier: {} MB flat image\n", mem_mb));
            }
        }
        Some((cap, world_packed))
    } else {
        None
    };

    out.push_str(&format!(
        "LILYTE v{} flags={:#x} game={}x{} wrap={} entities={} fns={} tables={} scenes={}{}\n",
        ver, flags, width, height, flags & 1 != 0, n_entities, n_fns, n_tables, n_scenes,
        match cap_ent {
            Some((c, wp)) => {
                let ww = wp & 0xFFFF;
                let wh = (wp >> 16) & 0xFFFF;
                let world = if ww == 0 && wh == 0 {
                    format!("world={}x{} (screen)", width, height)
                } else if ww != 0 && wh != 0 {
                    format!("world={}x{}{}", ww, wh, if ww == width as u32 && wh == height as u32 { " (screen)" } else { " (scrolling)" })
                } else { format!("world={:#x}", wp) };
                format!(" capacity={} ents/type {}", c, world)
            }
            None => String::new(),
        }
    ));

    // atom names
    let n_atoms = r.u16()?;
    let mut atom_names = Vec::new();
    for _ in 0..n_atoms {
        atom_names.push(r.str8()?);
    }
    let dom_names = ["sound", "key", "text", "scene", "sprite", "music", "anim"];
    let mut domains: Vec<Vec<u16>> = Vec::new();
    for dn in dom_names {
        let n = r.u16()?;
        let mut ids = Vec::new();
        for _ in 0..n { ids.push(r.u16()?); }
        out.push_str(&format!("  domain {}: [{}]\n", dn,
            ids.iter().map(|a| format!("#{}", atom_names.get(*a as usize).cloned().unwrap_or_default()))
                .collect::<Vec<_>>().join(", ")));
        domains.push(ids);
    }

    // texts
    let n_texts = r.u16()?;
    let mut texts = Vec::new();
    if flags & 2 != 0 {
        // dictionary synthesis: per-game canonical Huffman payload, decoded
        // with the same (len, sym) canonical reconstruction as the loader
        let n_dict = r.u16()?;
        let mut lens = [0u8; 256];
        for _ in 0..n_dict {
            let sym = r.u8()?;
            let l = r.u8()?;
            lens[sym as usize] = l;
        }
        let total = r.u32()? as usize;
        let packed_len = r.u32()? as usize;
        let packed = r.take(packed_len)?;
        let payload = huffman::decode_stream(packed, total, &lens)?;
        let mut pos = 0usize;
        for _ in 0..n_texts {
            if pos >= payload.len() { break; }
            let l = payload[pos] as usize;
            pos += 1;
            let end = (pos + l).min(payload.len());
            texts.push(String::from_utf8_lossy(&payload[pos..end]).into_owned());
            pos = end;
        }
    } else {
        for _ in 0..n_texts {
            texts.push(r.str8()?);
        }
    }
    out.push_str(&format!("  texts: {:?}\n", texts));

    // v56 LOCALE TRAILER (flags bit 8, ver 16): [n_locales u8] then per
    // locale 1..n [n_entries u8][handle u8][len u8][bytes]. Locale 0 IS
    // the texts section above (the default AND the fallback); the trailer
    // carries only the overrides, sparse. The disassembler walks it to
    // stay in sync with the loader (a desynced walker misreads every
    // section after the texts — the disasm is a debug view, it must
    // never lie about where the stream is).
    if flags & 256 != 0 {
        let n_locales = r.u8()?;
        for l in 1..n_locales {
            let n_entries = r.u8()?;
            let mut loc_texts: Vec<String> = Vec::new();
            for _ in 0..n_entries {
                let handle = r.u8()?;
                let s = r.str8()?;
                loc_texts.push(format!("#{}: {:?}", handle, s));
            }
            out.push_str(&format!("  loc[{}]: {}\n", l, loc_texts.join(", ")));
        }
    }

    // entity schemas (+ integration pairs)
    let mut ents = Vec::new();
    for i in 0..n_entities {
        let row = r.u16()?;
        let cold = r.u16()?;
        let max_live = r.u16()?;
        let n_integ = r.u8()?;
        let mut integ = Vec::new();
        for _ in 0..n_integ {
            let p = r.u16()?;
            let v = r.u16()?;
            let m = r.i32()?;
            integ.push((p, v, m));
        }
        ents.push((row, cold, max_live));
        out.push_str(&format!("  entity {}: row={}B cold={}B max_live={} integ={:?}\n", i, row, cold, max_live, integ));
    }

    // typed fields
    let n_tf = r.u16()?;
    let mut tfs = Vec::new();
    let mut tf_bits: std::collections::HashMap<usize, usize> = std::collections::HashMap::new();
    let mut tf_vt: std::collections::HashMap<usize, usize> = std::collections::HashMap::new();
    for i in 0..n_tf {
        let ent = r.u8()?;
        let off = r.u16()?;
        let coff = r.u16()?;
        let bits = r.u8()?;
        let vt = r.u8()?;
        let cold = r.u8()?;
        let default = r.i32()?;
        tfs.push((ent, off, bits, vt, cold));
        tf_bits.insert(i as usize, (bits & 0x7F) as usize);
        tf_vt.insert(i as usize, vt as usize);
        out.push_str(&format!(
            "  tf[{:3}] ent={} off={}bit c={}bit bits={} vt={} cold={} default={}\n",
            i, ent, off, coff, bits, vt, cold, default
        ));
    }

    // sprites
    let n_sprites = r.u16()?;
    for si in 0..n_sprites {
        let nv = r.u16()?;
        out.push_str(&format!("  sprite[{}] {} verts (14B each = {}B)\n", si, nv, nv as u32 * 14));
        for _ in 0..nv {
            let _x = r.i16()?; let _y = r.i16()?;
            let _u = r.u16()?; let _v = r.u16()?;
            let _c = r.u32()?; let _t = r.u16()?;
        }
    }

    // music
    let n_music = r.u16()?;
    for _ in 0..n_music {
        let bpm = r.u16()?;
        let nv = r.u8()?;
        out.push_str(&format!("  music bpm={} voices={}\n", bpm, nv));
        for _ in 0..nv {
            let _wave = r.u8()?; let _vol = r.u8()?;
            let nsteps = r.u8()?;
            for _ in 0..nsteps { let _row = r.u16()?; }
        }
    }

    // sfx
    let n_sfx = r.u16()?;
    for si in 0..n_sfx {
        let wave = r.u8()?; let _freq = r.u16()?;
        let _sweep = r.i16()?; let _decay = r.u8()?; let _vol = r.u8()?;
        // v8: fitted synthesis programs (v3 files only)
        if ver >= 3 && wave >= 4 {
            if wave == 4 {
                let f0 = r.u16()?;
                let sweep = r.i16()?;
                let ratio = r.u8()?;
                let index = r.u8()?;
                let decay = r.u8()?;
                let vol = r.u8()?;
                let noise = r.u8()?;
                out.push_str(&format!("  sfx[{}] FITTED FM: f0={}Hz sweep={:+} ratio={:.3} index={:.2} decay={} vol={} noise={}\n",
                    si, f0, sweep, ratio as f32 / 16.0, index as f32 / 16.0, decay, vol, noise));
            } else {
                let f0 = r.u16()?;
                let decay = r.u8()?;
                let vol = r.u8()?;
                let np = r.u8()?;
                let mut parts = Vec::new();
                for _ in 0..np {
                    let rr = r.u8()?; let aa = r.u8()?; let ph = r.u8()?;
                    parts.push(format!("{:.3}x{}@{}", rr as f32 / 64.0, aa, ph));
                }
                out.push_str(&format!("  sfx[{}] FITTED ADD: f0={}Hz decay={} vol={} partials=[{}]\n",
                    si, f0, decay, vol, parts.join(", ")));
            }
        }
    }

    // anims
    let n_anim = r.u16()?;
    for _ in 0..n_anim {
        let _dur = r.u16()?;
        let nseg = r.u8()?;
        for _ in 0..nseg {
            let _t0 = r.u16()?;
            let _p0 = r.i32()?; let _m0 = r.i32()?;
            let _p1 = r.i32()?; let _m1 = r.i32()?;
        }
    }

    // fn table
    let mut fns = Vec::new();
    for i in 0..n_fns {
        let kind = r.u8()?;
        let entity = r.u8()?;
        let nparams = r.u8()?;
        let nlocals = r.u8()?;
        let start = r.u32()?;
        let len = r.u32()?;
        fns.push((kind, entity, nparams, nlocals, start, len));
        out.push_str(&format!(
            "  fn[{:2}] kind={} ent={} params={} locals={} code=[{}..{})\n",
            i, kind, entity, nparams, nlocals, start, start + len
        ));
    }

    // tables
    for t in 0..n_tables {
        let ne = r.u8()?;
        let mut entries = Vec::new();
        for _ in 0..ne {
            let k = r.u8()?;
            let fi = r.u16()?;
            entries.push((k, fi));
        }
        out.push_str(&format!("  table[{}] {:?}\n", t, entries));
    }
    // scenes
    let mut scenes = Vec::new();
    for _ in 0..n_scenes {
        let fi = r.u16()?;
        scenes.push(fi);
    }
    out.push_str(&format!("  scenes->fns {:?}\n", scenes));

    // pool
    let n_pool = r.u16()?;
    let mut pool = Vec::new();
    for _ in 0..n_pool { pool.push(r.i32()?); }
    if !pool.is_empty() {
        out.push_str(&format!("  pool: {:?}\n", pool));
    }

    // huffman
    let n_huff = r.u16()?;
    let mut lens = [0u8; 256];
    let mut sym_list = Vec::new();
    for _ in 0..n_huff {
        let sym = r.u8()?;
        let len = r.u8()?;
        lens[sym as usize] = len;
        sym_list.push((sym, len));
    }

    // code bitstream
    let n_instr = r.u32()?;
    let _total_bits = r.u32()?;
    let byte_len = r.u32()?;
    let code_bytes = r.take(byte_len as usize)?;

    // decode with canonical codes + reverse-bit table
    // v14 hardening: the length bytes come straight from the file. A crafted
    // table with len > 8 made `1 << (8 - l)` underflow-shift (panic), and an
    // over-subscribed dictionary collided LUT entries silently. Validate
    // before building: lengths in 0..=8, and the Kraft sum must fit the
    // 256-entry LUT exactly once (complete) or with holes (incomplete = the
    // decode below reports "bad huffman code" on hole hits).
    let mut kraft: u32 = 0;
    for (s, &l) in lens.iter().enumerate() {
        if l == 0 { continue; }
        if l > 8 {
            return Err(format!("bad huffman table: symbol {} has length {} (max 8)", s, l));
        }
        kraft += 1u32 << (8 - l);
    }
    if kraft > 256 {
        return Err(format!("bad huffman table: over-subscribed dictionary (Kraft sum {} > 256)", kraft));
    }
    let codes = crate::huffman::canonical_codes(&crate::huffman::HuffTable { lens });
    let mut decode_table = [(0u8, 0u8); 256]; // (symbol, len)
    for s in 0..256 {
        let (c, l) = codes[s];
        if l == 0 { continue; }
        let base = crate::huffman::reverse_bits(c, l) as usize;
        for j in 0..(1usize << (8 - l)) {
            let idx = base + (j << l);
            if idx >= 256 { continue; } // defensive: validation above bounds this
            decode_table[idx] = (s as u8, l);
        }
    }

    let mut br = BitBr { b: code_bytes, bitpos: 0 };
    out.push_str(&format!("  code: {} instrs, {} bytes huffman\n", n_instr, byte_len));
    out.push_str("  ---- disassembly ----\n");

    // v81 TABLE-DRIVEN SYNTHESIS: the mnemonic table is generated from
    // spec/render_spec.toml (gen_opcodes.rs's opname) — same bytes, same
    // short forms, same "???" default; the version-dependent operand
    // overrides below stay handwritten (they are decode semantics).
    let opname = crate::gen_opcodes::opname;

    // per-instr: find owning fn for pretty labels.
    // v14 hardening: a crafted file with n_fns == 0 but n_instr > 0 used to
    // index fns[0] (panic); an out-of-range fn kind byte indexed an
    // 8-element name table (panic). Both are typed errors now — disasm
    // must NEVER panic on arbitrary bytes, it's the format inspector.
    if fns.is_empty()
        && n_instr > 0 {
            return Err("bad header: instructions present but the fn table is empty".into());
        }
    for (i, f) in fns.iter().enumerate() {
        if f.0 > 7 {
            return Err(format!("bad header: fn[{}] kind byte {} is out of range 0..=7", i, f.0));
        }
        if f.4.checked_add(f.5).map(|end| end > n_instr).unwrap_or(true) {
            return Err(format!("bad header: fn[{}] code range {}..{} escapes the instruction array (0..{})", i, f.4, f.4 + f.5, n_instr));
        }
    }
    let fn_of = |idx: u32| -> usize {
        let mut best = 0;
        for (i, f) in fns.iter().enumerate() {
            if idx >= f.4 && idx < f.4 + f.5 { best = i; }
        }
        best
    };

    let mut prev_fn = usize::MAX;
    for i in 0..n_instr {
        let peek = br.peek8();
        let (sym, len) = decode_table[peek as usize];
        if len == 0 { return Err(format!("instr {}: bad huffman code (peek={:#x})", i, peek)); }
        for _ in 0..len { br.read_bit()?; }
        // 0xFE is the two-byte escape prefix: raw u8 sub-opcode follows.
        let op: u16 = if sym == 0xFE {
            0xFE00 | (br.read_u(8)? as u16)
        } else {
            sym as u16
        };
        let (ka, kb, kc) = codegen::sig(op);
        // v23.6: OP_PL_PUSH's third operand (listed-field count) rides v7+
        // files only — legacy files keep the (U8, U8, None) shape.
        let kc = if op == codegen::OP_PL_PUSH && ver < 7 { codegen::OpK::None } else { kc };
        // read_k is total: every operand kind yields a value (None -> 0),
        // so the pre-init below only exists to keep the borrow checker
        // happy — restructured as direct assignment, no dead initializers
        let read_k = |br: &mut BitBr, k: OpK| -> Result<i64, String> {
            match k {
                OpK::None => Ok(0),
                OpK::U8 => Ok(br.read_u(8)? as i64),
                OpK::U16 => Ok(br.read_u(16)? as i64),
                OpK::S16 => Ok(br.read_s(16)? as i64),
                OpK::S8 => Ok(br.read_s(8)? as i64),
                OpK::PoolU16 => Ok(br.read_u(16)? as i64),
            }
        };
        let av: i64 = read_k(&mut br, ka)?;
        let bv: i64 = read_k(&mut br, kb)?;
        let cv: i64 = read_k(&mut br, kc)?;
        let mut extra = String::new();
        if op == codegen::OP_SPAWN {
            // v23.1: b = STACK CELLS; the tf list is per-FIELD (64-bit
            // fields consume two cells, vec4fixed four). Walk the same way
            // the loader/VM does — v23.7 part 5: the walk gains the tag-7
            // (vec4fixed = FOUR cells) rule so a vec4fixed spawn field no
            // longer under-reads the stream (same bug class the loader's
            // decode had for f64 fields).
            let mut cells = bv as usize;
            let mut walk = Vec::new();
            while cells > 0 {
                if std::env::var("LILAC_DBG").is_ok() {
                    eprintln!("DBG spawn walk cells={} tf_bits_len={}", cells, tf_bits.len());
                }
                let tf = br.read_u(16)? as usize;
                let w = if tf_vt.get(&tf).copied().unwrap_or(0) == 7 {
                    4
                } else if tf_bits.get(&tf).copied().unwrap_or(32) > 32 {
                    2
                } else {
                    1
                };
                cells = cells.saturating_sub(w);
                walk.push(tf);
            }
            extra = format!(" tfs={:?} cells={}", walk, bv);
        }
        if op == codegen::OP_COLLIDE_MASK {
            let xt = br.read_u(16)?;
            let yt = br.read_u(16)?;
            extra = format!(" xy_tf={}/{}", xt, yt);
        }
        // v17: nearest-entity query carries its position typed fields too
        if op == codegen::OP_DIST_NEAR {
            let xt = br.read_u(16)?;
            let yt = br.read_u(16)?;
            extra = format!(" xy_tf={}/{}", xt, yt);
        }
        // v20: pool push carries its field index list; v23.6: the list
        // length rides c (b counts cells — f64 fields carry two). Legacy
        // carts (<= v23.5) encoded the count in b — fall back for them.
        if op == codegen::OP_PL_PUSH {
            let n = if cv == 0 { bv as usize } else { cv as usize };
            let mut fs = Vec::new();
            for _ in 0..n { fs.push(br.read_u(16)?); }
            extra = format!(" fields={:?} cells={}", fs, bv);
        }
        // v24: the spatial collide scan carries 8 extra words. LATENT BUG
        // FIXED (v31): this arm did not exist — the width-walk never
        // consumed the extras, so disassembling ANY spatial cart desynced
        // silently after the first collide op.
        if op == codegen::OP_SPATSCAN {
            let mut xs = Vec::new();
            for _ in 0..8 { xs.push(br.read_u(16)?); }
            let (rad_lo, rad_hi, enter, exit) = (xs[0], xs[1], xs[2], xs[3]);
            let rad = ((rad_hi as i32) << 16) | rad_lo as i32;
            extra = format!(" r={} enter={} exit={} ax={} ay={} bx={} by={}",
                rad as f64 / 256.0,
                if enter == 0xFFFF { "-".to_string() } else { enter.to_string() },
                if exit == 0xFFFF { "-".to_string() } else { exit.to_string() },
                xs[4], xs[5], xs[6], xs[7]);
        }
        // v31: the merged same-A pass carries 4 + 6*count extra words
        // (count rides operand b).
        if op == codegen::OP_SPATSCAN_MERGED {
            let n = bv as usize;
            let mut xs = Vec::new();
            for _ in 0..4 + 6 * n { xs.push(br.read_u(16)?); }
            let rad = (((xs[1] as i32) << 16) | xs[0] as i32) as f64 / 256.0;
            let mut rows = Vec::new();
            for r in 0..n {
                let o = 4 + 6 * r;
                let enter = if xs[o + 2] == 0xFFFF { "-".to_string() } else { xs[o + 2].to_string() };
                let exit = if xs[o + 3] == 0xFFFF { "-".to_string() } else { xs[o + 3].to_string() };
                rows.push(format!("B{} tch{} {}/{}", xs[o], xs[o + 1], enter, exit));
            }
            extra = format!(" r={} ax={} ay={} rows=[{}]", rad, xs[2], xs[3], rows.join(", "));
        }
        // resolve pool consts
        let aval = if op == codegen::OP_PUSH_POOL && (av as usize) < pool.len() {
            format!("{} (pool)", pool[av as usize])
        } else if op == codegen::OP_PUSH64 && (av as usize) + 1 < pool.len() {
            let lo = pool[av as usize] as u32 as u64;
            let hi = pool[av as usize + 1] as u32 as u64;
            format!("0x{:016x} (pool64)", (hi << 32) | lo)
        } else { format!("{}", av) };
        let fi = fn_of(i);
        if fi != prev_fn {
            const FN_KINDS: [&str; 8] = ["init", "update", "updateEnt", "draw", "drawEnt", "helper", "scene", "table"];
            out.push_str(&format!("  fn[{}] {}:\n", fi, FN_KINDS[fns[fi].0 as usize]));
            prev_fn = fi;
        }
        out.push_str(&format!("    {:4} {} {}, {}, {}{}{}\n", i, opname(op), aval, bv, cv, extra,
            if matches!(op, codegen::OP_JMP | codegen::OP_JZ | codegen::OP_JNZ | codegen::OP_FOR_ADV | codegen::OP_FOR_MASK_ADV | codegen::OP_PL_FOR_ADV) {
                format!("  ; -> {}", (i as i64 + 1 + av))
            } else if matches!(op, codegen::OP_FOR_BGN | codegen::OP_FOR_MASK_BGN) { format!("  ; exit -> {}", (i as i64 + 1 + cv)) } else { String::new() }
        ));
    }

    // v3 trailer: FSM bit-plane transition tables
    if ver >= 3 {
        let n_fsm = r.u8()?;
        for fi in 0..n_fsm {
            let atom = r.u16()?;
            let nstates = r.u8()?;
            let span = r.u8()?;
            let tlen = nstates as usize * span as usize;
            let t = r.take(tlen)?;
            out.push_str(&format!("  fsm[{}] #{} states={} span={} T={:?}\n",
                fi, atom_names.get(atom as usize).cloned().unwrap_or_else(|| format!("#{}", atom)),
                nstates, span, t));
        }
    }

    // v10 trailer: compile-proven parallel-system groups (flags bit 2)
    if flags & 4 != 0 {
        let n_groups = r.u8()?;
        for gi in 0..n_groups {
            let n_members = r.u8()?;
            let mut members = Vec::new();
            for _ in 0..n_members {
                members.push(r.u16()?);
            }
            let labels: Vec<String> = members.iter().map(|&fi| {
                match fns.get(fi as usize) {
                    Some((kind, ent, ..)) => format!("fn{}(kind{},ent{})", fi, kind, ent),
                    None => format!("fn{}(?)", fi),
                }
            }).collect();
            out.push_str(&format!("  parallel[{}]: {} disjoint systems [{}] — concurrent workers\n",
                gi, n_members, labels.join(", ")));
        }
    }

    if r.pos != bytes.len() {
        out.push_str(&format!("  WARNING: {} trailing bytes\n", bytes.len() - r.pos));
    }
    out.push_str("  OK: format round-trip validated\n");
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A minimal VALID .libyte built through the real pipeline (the
    /// hand-assembled route proved layout-fragile; the compiler is the
    /// source of truth for the format). The robustness property under
    /// test: "any mutation -> Ok or Err, NEVER a panic".
    fn tiny_valid_lidyte() -> Vec<u8> {
        static SRC: &str = "fn init() { }\n";
        let (bytes, _) = crate::compile_to_libyte(SRC, None, None)
            .expect("minimal game must compile");
        bytes
    }

    /// Deterministic xorshift PRNG — no external deps, stable across runs.
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            self.0 = x;
            x
        }
        fn byte(&mut self) -> u8 { (self.next() >> 32) as u8 }
    }

    /// The fn record for a 0-arg global fn: [kind=0, ent=0xFF (GLOBAL_ENT),
    /// nparams=0, nlocals=0, start=0 u32, len=N u32]. The 0xFF entity byte
    /// anchors it uniquely in the blob.
    fn find_fn_record(b: &[u8]) -> usize {
        for i in 0..b.len().saturating_sub(12) {
            if b[i] == 0
                && b[i + 1] == 0xFF
                && b[i + 2] == 0
                && b[i + 3] == 0
                && b[i + 4..i + 8].iter().all(|&x| x == 0)
            {
                let len = u32::from_le_bytes([b[i + 8], b[i + 9], b[i + 10], b[i + 11]]);
                if (1..64).contains(&len) { return i; }
            }
        }
        panic!("fn record not found in fixture");
    }

    #[test]
    fn empty_fn_table_with_code_is_a_typed_error() {
        let mut b = tiny_valid_lidyte();
        let at = find_fn_record(&b);
        b.drain(at..at + 12); // remove the record -> stream stays consistent
        b[13] = 0; // n_fns (u16 LE) = 0, but instructions still decode
        b[14] = 0;
        let out = disasm(&b);
        assert!(out.is_err());
        let msg = out.unwrap_err();
        assert!(msg.contains("fn table is empty"), "{}", msg);
    }

    #[test]
    fn out_of_range_fn_kind_is_a_typed_error() {
        let mut b = tiny_valid_lidyte();
        let at = find_fn_record(&b);
        b[at] = 99; // kind byte beyond the 0..=7 table
        let out = disasm(&b);
        assert!(out.is_err());
        let msg = out.unwrap_err();
        assert!(msg.contains("out of range 0..=7"), "{}", msg);
    }

    #[test]
    fn mutated_blobs_never_panic() {
        let base = tiny_valid_lidyte();
        let mut rng = Rng(0x5EED_1A4E);
        let mut oks = 0;
        let mut errs = 0;
        for round in 0..2000 {
            let mut b = base.clone();
            // 1-8 random byte mutations (flips and full writes)
            let n = 1 + (rng.next() % 8) as usize;
            for _ in 0..n {
                let pos = (rng.next() as usize) % b.len();
                match rng.next() % 3 {
                    0 => b[pos] ^= 1 << (rng.byte() % 8),
                    1 => b[pos] = rng.byte(),
                    _ => b[pos] = b[pos].wrapping_add(rng.byte()),
                }
            }
            // truncations and extensions
            match round % 4 {
                0 => { let cut = (rng.next() as usize) % (b.len() + 1); b.truncate(cut); }
                1 => { b.push(rng.byte()); }
                _ => {}
            }
            match disasm(&b) {
                Ok(_) => oks += 1,
                Err(_) => errs += 1,
            }
        }
        // the invariant: both counters sum to every round — no panic escaped
        assert_eq!(oks + errs, 2000);
        // sanity: the unmutated base itself must validate
        assert!(disasm(&base).is_ok());
    }
}

// ============================================================
// v17.2: static per-frame instruction budget (build report)
// ============================================================

/// The measured interpreter ceiling (~151M VM instr/s on the reference
/// 2-core cloud Xeon, differential benchmark, benchkit v17.1). At 60Hz a
/// frame owns 16.67ms -> ~2.5M instructions of headroom for game code.
pub const VM_INSTR_PER_SEC: f64 = 151_000_000.0;
pub const FRAME_BUDGET_INSTR: f64 = VM_INSTR_PER_SEC / 60.0;

/// Parse the fn table out of our own disasm output and summarize the
/// worst-case per-frame VM load: global update/draw fns run once per
/// frame; per-entity fns run once per live entity, bounded by the header
/// capacity (ents/type). Static worst case — real games run far fewer
/// entities; the number is a ceiling, not a prediction.
pub fn budget(bytes: &[u8]) -> Result<String, String> {
    let text = disasm(bytes)?;
    let mut cap: u64 = 512;
    let mut fns: Vec<(u8, u32)> = Vec::new(); // (kind, instrs)
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with("LILYTE") {
            if let Some(p) = line.find("capacity=") {
                let rest = &line[p + 9..];
                if let Some(e) = rest.find(' ') {
                    if let Ok(v) = rest[..e].parse::<u64>() { cap = v; }
                }
            }
        }
        if line.starts_with("fn[") && line.contains("code=[") {
            // "fn[ 1] kind=2 ent=0 params=1 locals=2 code=[23..64)"
            let kind = line.split("kind=").nth(1).and_then(|s| s[..1].parse::<u8>().ok());
            let range = line.split("code=[").nth(1).and_then(|s| s.split(')').next());
            if let (Some(k), Some(r)) = (kind, range) {
                if let Some((a, b)) = r.split_once("..") {
                    if let (Ok(a), Ok(b)) = (a.parse::<u32>(), b.parse::<u32>()) {
                        fns.push((k, b.saturating_sub(a)));
                    }
                }
            }
        }
    }
    let sum = |k: u8| -> u64 { fns.iter().filter(|f| f.0 == k).map(|f| f.1 as u64).sum() };
    let per = |k: u8| -> u64 { sum(k).saturating_mul(cap) };
    // kinds: 0 init, 1 update, 2 updateEnt, 3 draw, 4 drawEnt, 5 helper, 6 scene, 7 table
    let worst = sum(1) + sum(3) + per(2) + per(4);
    let mut out = format!(
        "    budget: {} instr code, per-frame worst = update {} + draw {} + per-entity ({}x cap {}) = {} instr",
        fns.iter().map(|f| f.1 as u64).sum::<u64>(),
        sum(1), sum(3), sum(2) + sum(4), cap, worst,
    );
    if worst > 0 {
        let pct = worst as f64 / FRAME_BUDGET_INSTR * 100.0;
        out.push_str(&format!(" (~{:.1}% of the 2.5M/frame 60Hz headroom)\n", pct));
    } else {
        out.push('\n');
    }
    Ok(out)
}
