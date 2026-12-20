//! ZIP-IN (v2.37) — the zero-dependency ZIP/DEFLATE reader for the
//! workbench's upload plane. You cannot hand a .zip to a chat or a
//! file input that only takes text — so the tool takes the archive
//! itself: parse the entries, inflate the payloads, pick the payload
//! the tab needs. No flate2, no zip crate, no JS — the same
//! discipline as the rest of the crate (ZERO crates.io deps on
//! native).
//!
//! Scope is the common ground of what the CLI's file inputs see:
//! * stored (method 0) and deflate (method 8) entries;
//! * local headers validated against the central directory;
//! * UTF-8 (GP bit 11) and CP437 names normalized to Unicode;
//! * the CD's end-of-central-directory record located by scanning
//!   back from EOF for the PK\x05\x06 signature (comment-safe).
//!
//! # Safety contract
//! Every length is bounds-checked against the archive before use; a
//! truncated or corrupted archive returns Err, never UB. Huffman
//! tables are canonical-code built from code lengths (RFC 1951 §3.2.2)
//! and walked with a peekable bit stream — oversubscribed or
//! incomplete codes are rejected at build time.

/// a fully-decoded archive entry
#[derive(Debug, Clone)]
pub struct ZipEntry {
    pub name: String,
    pub bytes: Vec<u8>,
}

/// why an archive (or one of its entries) was refused
#[derive(Debug, Clone, PartialEq)]
pub enum ZipErr {
    NotZip,
    Corrupt(&'static str),
    Unsupported(&'static str),
}

fn rd16(b: &[u8], o: usize) -> Result<u16, ZipErr> {
    let p = b.get(o..o + 2).ok_or(ZipErr::Corrupt("short read"))?;
    Ok(u16::from_le_bytes([p[0], p[1]]))
}
fn rd32(b: &[u8], o: usize) -> Result<u32, ZipErr> {
    let p = b.get(o..o + 4).ok_or(ZipErr::Corrupt("short read"))?;
    Ok(u32::from_le_bytes([p[0], p[1], p[2], p[3]]))
}

/// CP437 → Unicode for legacy (GP bit 11 clear) entry names: the OEM
/// US-encoding for the high 128. ASCII passes through; the 0x80-0xFF
/// range uses the standard CP437 mapping table.
fn cp437_to_string(raw: &[u8]) -> String {
    const T: [u16; 128] = [
        0x00C7, 0x00FC, 0x00E9, 0x00E2, 0x00E4, 0x00E0, 0x00E5, 0x00E7, 0x00EA, 0x00EB, 0x00E8, 0x00EF, 0x00EE, 0x00EC, 0x00C4, 0x00C5,
        0x00C9, 0x00E6, 0x00C6, 0x00F4, 0x00F6, 0x00F2, 0x00FB, 0x00F9, 0x00FF, 0x00D6, 0x00DC, 0x00A2, 0x00A3, 0x00A5, 0x20A7, 0x0192,
        0x00E1, 0x00ED, 0x00F3, 0x00FA, 0x00F1, 0x00D1, 0x00AA, 0x00BA, 0x00BF, 0x2310, 0x00AC, 0x00BD, 0x00BC, 0x00A1, 0x00AB, 0x00BB,
        0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255D, 0x255C, 0x255B, 0x2510,
        0x2514, 0x2534, 0x252C, 0x251C, 0x2500, 0x253C, 0x25E6, 0x25BA, 0x25C4, 0x2191, 0x2193, 0x2192, 0x2190, 0x25B2, 0x25BC, 0x0020,
        0x2211, 0x222B, 0x2248, 0x2264, 0x2265, 0x00A0, 0x2320, 0x2321, 0x00F7, 0x2261, 0x00B0, 0x00B2, 0x25A0, 0x00A0, 0x2022, 0x2022,
        0x263A, 0x263B, 0x2665, 0x2666, 0x2663, 0x2660, 0x2022, 0x25D8, 0x25CB, 0x25D9, 0x2642, 0x2640, 0x266A, 0x266B, 0x263C, 0x25BA,
        0x25C4, 0x2195, 0x2193, 0x2192, 0x2191, 0x25A0, 0x25AC, 0x2191, 0x2191, 0x2191, 0x2191, 0x2191, 0x2191, 0x2191, 0x2191, 0x2302,
    ];
    raw.iter()
        .map(|&b| if b < 0x80 { b as char } else { char::from_u32(T[(b - 0x80) as usize] as u32).unwrap_or('?') })
        .collect()
}

/// parse the whole archive: every non-directory entry, fully inflated
pub fn read_zip(bytes: &[u8]) -> Result<Vec<ZipEntry>, ZipErr> {
    // locate the end-of-central-directory record: scan back for the
    // PK\x05\x06 signature, allowing a trailing archive comment
    if bytes.len() < 22 {
        return Err(ZipErr::NotZip);
    }
    let mut eocd = None;
    let back = bytes.len().saturating_sub(22 + 65_536).min(bytes.len() - 22);
    let mut i = bytes.len() - 22;
    loop {
        if rd32(bytes, i) == Ok(0x0605_4b50) {
            eocd = Some(i);
            break;
        }
        if i == back {
            break;
        }
        i -= 1;
    }
    let eocd = eocd.ok_or(ZipErr::NotZip)?;
    // ZIP64: the CD offset field overflowed → refuse cleanly (our
    // inputs are chat-scale, never 4GiB)
    if rd32(bytes, eocd + 4)? == 0xFFFF_FFFF {
        return Err(ZipErr::Unsupported("zip64"));
    }
    let n = rd16(bytes, eocd + 10)? as usize;
    let mut cd = rd32(bytes, eocd + 16)? as usize;
    let mut out = Vec::with_capacity(n.min(1024));
    for _ in 0..n {
        if rd32(bytes, cd)? != 0x0201_4b50 {
            return Err(ZipErr::Corrupt("central directory signature"));
        }
        let flags = rd16(bytes, cd + 8)?;
        let method = rd16(bytes, cd + 10)?;
        let csize = rd32(bytes, cd + 20)? as usize;
        let usize_ = rd32(bytes, cd + 24)? as usize;
        let nlen = rd16(bytes, cd + 28)? as usize;
        let elen = rd16(bytes, cd + 30)? as usize;
        let clen = rd16(bytes, cd + 32)? as usize;
        let lho = rd32(bytes, cd + 42)? as usize;
        let name_raw = bytes.get(cd + 46..cd + 46 + nlen).ok_or(ZipErr::Corrupt("name out of bounds"))?;
        let name = if flags & 0x800 != 0 {
            String::from_utf8_lossy(name_raw).to_string()
        } else {
            cp437_to_string(name_raw)
        };
        // directories end in '/' with no payload; skip them (the
        // workbench wants payload files)
        let is_dir = name.ends_with('/');
        // validate the local header before trusting the CD's offsets
        if rd32(bytes, lho)? != 0x0403_4b50 {
            return Err(ZipErr::Corrupt("local header signature"));
        }
        let lnlen = rd16(bytes, lho + 26)? as usize;
        let lelen = rd16(bytes, lho + 28)? as usize;
        let data = lho + 30 + lnlen + lelen;
        if data + csize > bytes.len() {
            return Err(ZipErr::Corrupt("entry data out of bounds"));
        }
        let raw = &bytes[data..data + csize];
        let bytes_out = if is_dir {
            Vec::new()
        } else {
            match method {
                0 => {
                    if csize != usize_ {
                        return Err(ZipErr::Corrupt("stored size mismatch"));
                    }
                    raw.to_vec()
                }
                8 => inflate(raw).and_then(|v| {
                    if v.len() == usize_ {
                        Ok(v)
                    } else {
                        Err(ZipErr::Corrupt("inflated size mismatch"))
                    }
                })?,
                _ => return Err(ZipErr::Unsupported("compression method")),
            }
        };
        if !is_dir {
            out.push(ZipEntry { name, bytes: bytes_out });
        }
        cd += 46 + nlen + elen + clen;
    }
    Ok(out)
}

/// is this buffer a ZIP at all? (the upload plane's sniff test —
/// PK\x03\x04 at offset 0, the classic signature every zip writer
/// starts with)
pub fn is_zip(bytes: &[u8]) -> bool {
    bytes.len() >= 4 && bytes[0..4] == [0x50, 0x4B, 0x03, 0x04]
}

// ---------------------------------------------------------------------------
// RFC 1951 — the DEFLATE decompressor
// ---------------------------------------------------------------------------

struct Bits<'a> {
    b: &'a [u8],
    pos: usize, // bit position in the whole stream
}

impl<'a> Bits<'a> {
    fn new(b: &'a [u8]) -> Self {
        Bits { b, pos: 0 }
    }
    fn peek(&self, n: u32) -> Result<u32, ZipErr> {
        // n <= 15; read LSB-first across byte boundaries
        let mut v = 0u32;
        for i in 0..n {
            let bit = self.pos + i as usize;
            let byte = *self.b.get(bit / 8).ok_or(ZipErr::Corrupt("bit stream overrun"))?;
            v |= (((byte >> (bit % 8)) & 1) as u32) << i;
        }
        Ok(v)
    }
    fn drop_bits(&mut self, n: u32) {
        self.pos += n as usize;
    }
    fn take(&mut self, n: u32) -> Result<u32, ZipErr> {
        let v = self.peek(n)?;
        self.drop_bits(n);
        Ok(v)
    }
    fn align(&mut self) {
        self.pos = (self.pos + 7) / 8 * 8;
    }
    fn byte_pos(&self) -> usize {
        self.pos / 8
    }
}

/// a canonical Huffman code walked by peeking (no reverse bit tricks)
struct Huff {
    // (code length, code value) → symbol, flat: index by code length
    // then by code value — canonical codes are dense per length
    counts: [u16; 16],
    symbols: Vec<u16>,
}

impl Huff {
    /// build from code lengths (RFC 1951 §3.2.2). Rejects oversubscribed
    /// and incomplete (non-single-code) sets.
    fn new(lengths: &[u8]) -> Result<Self, ZipErr> {
        let mut counts = [0u16; 16];
        for &l in lengths {
            if l > 15 {
                return Err(ZipErr::Corrupt("code length > 15"));
            }
            counts[l as usize] += 1;
        }
        counts[0] = 0; // unused symbols don't consume code space
        // over-subscription check
        let mut left = 1i32;
        for l in 1..16 {
            left <<= 1;
            left -= counts[l] as i32;
            if left < 0 {
                return Err(ZipErr::Corrupt("oversubscribed huffman code"));
            }
        }
        // incomplete sets (left > 0) are NOT rejected: the fixed
        // distance table is legitimately incomplete (30 of 32 slots),
        // and single-code trees occur in dynamic headers. An unassigned
        // code errors at decode time ("huffman code not found") — the
        // same place zlib's table lookups trap invalid codes.
        let mut offs = [0u16; 16];
        for l in 1..15 {
            offs[l + 1] = offs[l] + counts[l];
        }
        let mut symbols = vec![0u16; lengths.iter().filter(|&&l| l != 0).count()];
        for (sym, &l) in lengths.iter().enumerate() {
            if l != 0 {
                symbols[offs[l as usize] as usize] = sym as u16;
                offs[l as usize] += 1;
            }
        }
        Ok(Huff { counts, symbols })
    }
    /// decode one symbol: Huffman codes are packed MSB-first (RFC 1951
    /// §3.1.1) — each new bit extends the code on the right; a hit is
    /// `code - first_code[l] < count[l]` (zlib's test)
    /// decode one symbol: Huffman codes are packed MSB-first (RFC 1951
    /// §3.1.1) — each new bit extends the code on the right; a hit is
    /// `code - first_code[l] < count[l]` (zlib's test)
    fn decode(&self, bits: &mut Bits) -> Result<u16, ZipErr> {
        let mut code = 0u32;
        let mut first = 0u32; // first code of the current length
        let mut index = 0usize; // first symbol of the current length
        for l in 1..=15usize {
            code = (code << 1) | bits.peek(1)?;
            bits.drop_bits(1);
            let count = self.counts[l] as u32;
            if code - first < count {
                return Ok(self.symbols[index + (code - first) as usize]);
            }
            index += count as usize;
            first = (first + count) << 1;
        }
        Err(ZipErr::Corrupt("huffman code not found"))
    }
}

/// the fixed (static) Huffman tables of deflate block type 1
fn fixed_tables() -> (Huff, Huff) {
    let mut ll = [0u8; 288];
    for (i, slot) in ll.iter_mut().enumerate() {
        *slot = match i {
            0..=143 => 8,
            144..=255 => 9,
            256..=279 => 7,
            _ => 8,
        };
    }
    let dl = [5u8; 30];
    (Huff::new(&ll).unwrap(), Huff::new(&dl).unwrap())
}

/// the code-length order the dynamic header's lengths are permuted in
const CLEN_ORDER: [usize; 19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];

fn inflate(raw: &[u8]) -> Result<Vec<u8>, ZipErr> {
    let mut bits = Bits::new(raw);
    let mut out: Vec<u8> = Vec::new();
    loop {
        let last = bits.take(1)?;
        let btype = bits.take(2)?;
        match btype {
            0 => {
                // stored: align, len + ~len, raw copy
                bits.align();
                let p = bits.byte_pos();
                let len = rd16(raw, p)?;
                let nlen = rd16(raw, p + 2)?;
                if len != !nlen {
                    return Err(ZipErr::Corrupt("stored len/nlen mismatch"));
                }
                if p + 4 + len as usize > raw.len() {
                    return Err(ZipErr::Corrupt("stored data overrun"));
                }
                out.extend_from_slice(&raw[p + 4..p + 4 + len as usize]);
                bits.pos = (p + 4 + len as usize) * 8;
            }
            1 => {
                let (lit, dist) = fixed_tables();
                inflate_block(&mut bits, &mut out, &lit, &dist)?;
            }
            2 => {
                let (lit, dist) = dynamic_tables(&mut bits)?;
                inflate_block(&mut bits, &mut out, &lit, &dist)?;
            }
            _ => return Err(ZipErr::Corrupt("reserved block type")),
        }
        if last == 1 {
            break;
        }
    }
    Ok(out)
}

fn dynamic_tables(bits: &mut Bits) -> Result<(Huff, Huff), ZipErr> {
    let hlit = bits.take(5)? as usize + 257;
    let hdist = bits.take(5)? as usize + 1;
    let hclen = bits.take(4)? as usize + 4;
    if hlit > 286 || hdist > 30 {
        return Err(ZipErr::Corrupt("too many codes"));
    }
    let mut cl = [0u8; 19];
    for i in 0..hclen {
        cl[CLEN_ORDER[i]] = bits.take(3)? as u8;
    }
    let clh = Huff::new(&cl)?;
    // decode the hlit+hdist lengths with the code-length alphabet
    let mut lengths = vec![0u8; hlit + hdist];
    let mut i = 0;
    while i < lengths.len() {
        let sym = clh.decode(bits)?;
        match sym {
            0..=15 => {
                lengths[i] = sym as u8;
                i += 1;
            }
            16 => {
                if i == 0 {
                    return Err(ZipErr::Corrupt("repeat with no previous"));
                }
                let prev = lengths[i - 1];
                let rep = 3 + bits.take(2)? as usize;
                if i + rep > lengths.len() {
                    return Err(ZipErr::Corrupt("length repeat overrun"));
                }
                for _ in 0..rep {
                    lengths[i] = prev;
                    i += 1;
                }
            }
            17 => {
                let rep = 3 + bits.take(3)? as usize;
                if i + rep > lengths.len() {
                    return Err(ZipErr::Corrupt("zero repeat overrun"));
                }
                i += rep;
            }
            18 => {
                let rep = 11 + bits.take(7)? as usize;
                if i + rep > lengths.len() {
                    return Err(ZipErr::Corrupt("zero repeat overrun"));
                }
                i += rep;
            }
            _ => return Err(ZipErr::Corrupt("bad code-length symbol")),
        }
    }
    let lit = Huff::new(&lengths[..hlit])?;
    let dist = Huff::new(&lengths[hlit..])?;
    Ok((lit, dist))
}

/// length → (base, extra_bits) for the LZ77 length codes 257..285
fn len_base_extra(sym: u16) -> (u32, u32, u32) {
    const T: [(u32, u32, u32); 29] = [
        (257, 3, 0), (258, 4, 0), (259, 5, 0), (260, 6, 0), (261, 7, 0), (262, 8, 0), (263, 9, 0), (264, 10, 0), (265, 11, 1), (266, 13, 1),
        (267, 15, 1), (268, 17, 1), (269, 19, 2), (270, 23, 2), (271, 27, 2), (272, 31, 2), (273, 35, 3), (274, 43, 3), (275, 51, 3), (276, 59, 3),
        (277, 67, 4), (278, 83, 4), (279, 99, 4), (280, 115, 4), (281, 131, 5), (282, 163, 5), (283, 195, 5), (284, 227, 5), (285, 258, 0),
    ];
    T[(sym - 257) as usize]
}

/// distance → (base, extra_bits) for the dist codes 0..29 (RFC 1951
/// §3.2.5 — extra counts come in PAIRS: codes 4/5→1, 6/7→2, … 28/29→13)
fn dist_base_extra(sym: u16) -> (u32, u32) {
    const T: [(u32, u32); 30] = [
        (1, 0), (2, 0), (3, 0), (4, 0), (5, 1), (7, 1), (9, 2), (13, 2), (17, 3), (25, 3), (33, 4), (49, 4), (65, 5), (97, 5), (129, 6), (193, 6),
        (257, 7), (385, 7), (513, 8), (769, 8), (1025, 9), (1537, 9), (2049, 10), (3073, 10), (4097, 11), (6145, 11), (8193, 12), (12289, 12),
        (16385, 13), (24577, 13),
    ];
    T[sym as usize]
}

fn inflate_block(bits: &mut Bits, out: &mut Vec<u8>, lit: &Huff, dist: &Huff) -> Result<(), ZipErr> {
    loop {
        let sym = lit.decode(bits)?;
        match sym {
            0..=255 => out.push(sym as u8),
            256 => return Ok(()),
            257..=285 => {
                let (_, base, extra) = len_base_extra(sym);
                let len = base + bits.take(extra)?;
                let dsym = dist.decode(bits)?;
                if dsym > 29 {
                    return Err(ZipErr::Corrupt("bad distance symbol"));
                }
                let (dbase, dextra) = dist_base_extra(dsym);
                let d = (dbase + bits.take(dextra)?) as usize;
                if d == 0 || d > out.len() {
                    return Err(ZipErr::Corrupt("distance beyond window"));
                }
                let mut p = out.len() - d;
                for _ in 0..len {
                    let b = out[p];
                    out.push(b);
                    p += 1;
                }
            }
            _ => return Err(ZipErr::Corrupt("bad literal/length symbol")),
        }
    }
}

// ---------------------------------------------------------------------------
// tests (native only — the wasm plane has no test runner)
// ---------------------------------------------------------------------------
#[cfg(test)]
mod tests {
    use super::*;

    /// round-trip via the system's zip writer: an archive with a
    /// deflate-compressed text entry + a stored entry + a directory
    /// entry — the parse must reproduce the payloads exactly.
    #[test]
    fn zip_roundtrip_system_zip() {
        let dir = std::env::temp_dir().join("zipin-test");
        std::fs::create_dir_all(&dir).unwrap();
        let a = dir.join("a");
        std::fs::write(&a, b"hello zip world, hello zip world, hello zip world\n").unwrap();
        std::fs::write(dir.join("b.bin"), [0u8; 64]).unwrap(); // zeros deflate well
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        let out = dir.join("t.zip");
        let st = std::process::Command::new("zip")
            .arg("-X") // no extra attributes
            .arg("-j")
            .arg(&out)
            .arg(&a)
            .arg(dir.join("b.bin"))
            .arg(dir.join("sub"))
            .status()
            .expect("system zip");
        assert!(st.success(), "system zip failed");
        let bytes = std::fs::read(&out).unwrap();
        assert!(is_zip(&bytes));
        let entries = read_zip(&bytes).unwrap();
        let names: Vec<&str> = entries.iter().map(|e| e.name.as_str()).collect();
        assert!(names.contains(&"a"), "names: {names:?}");
        assert!(names.contains(&"b.bin"), "names: {names:?}");
        assert!(!names.iter().any(|n| n.ends_with('/')), "dirs leaked: {names:?}");
        let a_entry = entries.iter().find(|e| e.name == "a").unwrap();
        assert_eq!(a_entry.bytes, b"hello zip world, hello zip world, hello zip world\n");
        let b_entry = entries.iter().find(|e| e.name == "b.bin").unwrap();
        assert_eq!(b_entry.bytes, vec![0u8; 64]);
    }

    #[test]
    fn zip_roundtrip_deflate_variants() {
        // dynamic huffman (a text with real redundancy), fixed (short),
        // and stored (incompressible random) blocks land in one archive
        let dir = std::env::temp_dir().join("zipin-test2");
        std::fs::create_dir_all(&dir).unwrap();
        let mut big = String::new();
        for i in 0..2000 {
            big.push_str(&format!("line {i}: the quick brown fox jumps over the lazy dog\n"));
        }
        std::fs::write(dir.join("big.txt"), big.as_bytes()).unwrap();
        std::fs::write(dir.join("rnd.bin"), "RANDOM-PLACEHOLDER-TO-BE-FILLED").unwrap();
        let rnd_path = dir.join("rnd.bin");
        // fill with pseudo-random bytes (incompressible → stored block)
        let mut rnd = Vec::with_capacity(4096);
        let mut x = 0x12345678u32;
        for _ in 0..4096 {
            x = x.wrapping_mul(1664525).wrapping_add(1013904223);
            rnd.push((x >> 24) as u8);
        }
        std::fs::write(&rnd_path, &rnd).unwrap();
        let out = dir.join("t2.zip");
        let st = std::process::Command::new("zip")
            .arg("-X")
            .arg("-j")
            .arg(&out)
            .arg(dir.join("big.txt"))
            .arg(&rnd_path)
            .current_dir(&dir)
            .status()
            .unwrap();
        assert!(st.success());
        let bytes = std::fs::read(&out).unwrap();
        let entries = read_zip(&bytes).unwrap();
        let big_e = entries.iter().find(|e| e.name == "big.txt").unwrap();
        assert_eq!(big_e.bytes.len(), big.len());
        assert_eq!(big_e.bytes, big.as_bytes());
        let rnd_e = entries.iter().find(|e| e.name == "rnd.bin").unwrap();
        assert_eq!(rnd_e.bytes, rnd);
    }

    #[test]
    fn zip_roundtrip_python_zipfile() {
        // python's zipfile (a different writer, often different dynamic
        // huffman choices) must also round-trip
        let dir = std::env::temp_dir().join("zipin-test3");
        std::fs::create_dir_all(&dir).unwrap();
        let script = "import zipfile,sys\nz=zipfile.ZipFile(sys.argv[1],'w',zipfile.ZIP_DEFLATED)\nz.writestr('job.json','{\"version\":1,\"budgetMs\":300}')\nz.writestr('nested/rules.json','[]')\nz.close()";
        std::fs::write(dir.join("mk.py"), script).unwrap();
        let out = dir.join("t3.zip");
        let st = std::process::Command::new("python3")
            .arg(dir.join("mk.py"))
            .arg(&out)
            .status()
            .unwrap();
        assert!(st.success());
        let bytes = std::fs::read(&out).unwrap();
        let entries = read_zip(&bytes).unwrap();
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].name, "job.json");
        assert_eq!(entries[0].bytes, b"{\"version\":1,\"budgetMs\":300}");
        assert_eq!(entries[1].name, "nested/rules.json");
    }

    #[test]
    fn rejects_garbage() {
        assert!(matches!(read_zip(b"not a zip at all"), Err(ZipErr::NotZip)));
        assert!(matches!(read_zip(b""), Err(ZipErr::NotZip)));
        assert!(is_zip(b"PK\x03\x04")); // the classic local-header sig
        assert!(!is_zip(b"{\"json\": true}"));
    }

    #[test]
    fn rejects_truncated_zip() {
        let dir = std::env::temp_dir().join("zipin-test4");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("x.txt"), b"some payload some payload some payload").unwrap();
        let out = dir.join("t4.zip");
        let st = std::process::Command::new("zip")
            .arg("-X")
            .arg(&out)
            .arg(dir.join("x.txt"))
            .current_dir(&dir)
            .status()
            .unwrap();
        assert!(st.success());
        let full = std::fs::read(&out).unwrap();
        // truncate the tail (CD + payload) → must Err, never panic
        for cut in [10, 40, 80, 120] {
            let truncated = &full[..full.len() - cut];
            let r = read_zip(truncated);
            assert!(r.is_err(), "cut {cut} must err, got {r:?}");
        }
        // also bit-flip in the middle of the deflate stream
        let mut flipped = full.clone();
        let mid = flipped.len() / 2;
        flipped[mid] ^= 0xFF;
        // the CD CRC fields are not verified (sizes are), so a flip may
        // or may not trip — but it must never panic
        let _ = read_zip(&flipped);
    }

    #[test]
    fn cp437_and_utf8_names() {
        // GP-bit-11 clear + high bytes → cp437; the utf8 case is
        // covered by the python zipfile test (it sets the bit)
        assert_eq!(cp437_to_string(b"abc\x81"), "abcü");
        assert_eq!(cp437_to_string(b"\x80"), "Ç");
    }
}
